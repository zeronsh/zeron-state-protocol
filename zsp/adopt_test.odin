#+build !js
package zsp

import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"

// A roster taken is the node's only once it is kept: until the host says so (node_saved), the node goes by the one it
// kept last, says nothing that counts on the one it took but passes it on, takes nothing from whoever may count on it,
// answers no local client that brought it, and says nothing more to whoever it would allow less. These hold a host's
// saves until the test answers them, as a host that keeps them on another thread does.

@(private = "file")
Adopt_Ask :: struct {
	x:      ^Sim_Node,
	token:  u64,
	roster: []byte, // owned
	keys:   []byte, // owned
}

@(private = "file", thread_local)
asks: [dynamic]Adopt_Ask

// The node's saves are asked, and kept only once answered.
@(private = "file")
saves_later :: proc(x: ^Sim_Node) {
	x.node.host.save = proc(data: rawptr, token: u64, roster, keys: []byte) -> Save {
		append(&asks, Adopt_Ask{(^Sim_Node)(data), token, slice.clone(roster), slice.clone(keys)})
		return .Asked
	}
}

// How many of the node's saves are asked and not answered.
@(private = "file")
asked :: proc(x: ^Sim_Node) -> (n: int) {
	for a in asks {
		n += int(a.x == x)
	}
	return
}

// Answers the first of the node's saves asked, as kept or as failed.
@(private = "file")
answer :: proc(x: ^Sim_Node, ok := true) {
	for a, i in asks {
		if a.x != x {
			continue
		}
		ordered_remove(&asks, i)
		if ok {
			delete(x.roster_old)
			x.roster_old = x.roster
			x.roster = a.roster
			if a.keys != nil {
				delete(x.kept)
				x.kept = a.keys
			}
		} else {
			delete(a.roster)
			delete(a.keys)
		}
		node_saved(&x.node, a.token, ok)
		return
	}
}

@(private = "file")
asks_reset :: proc() {
	for a in asks {
		delete(a.roster)
		delete(a.keys)
	}
	delete(asks)
	asks = {}
}

// The space's owner, the first node, draws up the next roster from the one it holds, as `change` says.
@(private = "file")
next_roster :: proc(s: ^Sim, change: proc(s: ^Sim, d: ^Draft)) -> []byte {
	a := s.nodes[0]
	s.now += 1000
	for x in s.nodes {
		x.node.now = sim_now(s, x)
	}
	d := draft_from(node_newest(&a.node), max(a.node.clock, a.node.now << 16) + 1 << 16)
	d.random = sim_random
	change(s, &d)
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	assert(ok)
	return bytes
}

// A scope, for all three to write in: new keys for each.
@(private = "file")
with_scope :: proc(s: ^Sim, d: ^Draft) {
	scope := draft_scope(d)
	for x in s.nodes[1:] {
		if !x.relay {
			draft_grant(d, x.keys.device, x.keys.signer, scope, {.Write})
		}
	}
}

// The scopes a local client was told of, by the Roster frames in what it was said.
@(private = "file")
told_scopes :: proc(said: []byte) -> (scopes: [dynamic]Scope) {
	scopes = make([dynamic]Scope, context.temp_allocator)
	r := Reader{buf = said}
	for r.pos < len(r.buf) && !r.bad {
		frame := read_bytes(&r)
		if r.bad || len(frame) == 0 || Message(frame[0]) != .Roster {
			continue
		}
		f := Reader{buf = frame[1:]}
		_ = read_u64(&f)
		for f.pos < len(f.buf) && !f.bad {
			scope := Scope(read_varint(&f))
			_ = read_u8(&f)
			_ = read_take(&f, 32)
			if !f.bad {
				append(&scopes, scope)
			}
		}
	}
	return
}

// What a local client has been said since it was last asked, taken.
@(private = "file")
said :: proc(ui: ^Session) -> []byte {
	out := slice.clone(session_output(ui), context.temp_allocator)
	session_sent(ui, len(out))
	return out
}

// A roster a peer passed on is passed on at once, and not gone by until it is kept: the peers that have it are heard
// from only then, and are neither refused meanwhile nor heard under the roster before; a local client is told of its
// scope only then.
@(test)
adopt_passed_roster_waits_to_be_kept :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 1)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	ui := sim_client(&s, b)
	defer session_close(ui)
	_ = said(ui)
	saves_later(b)
	kept := b.node.roster.serial
	r2 := next_roster(&s, with_scope)
	testing.expect(t, node_adopt(&a.node, r2))
	scope := a.node.roster.scopes[len(a.node.roster.scopes) - 1].id
	sim_settle(&s)
	testing.expect_value(t, asked(b), 1)
	testing.expect(t, b.node.roster.serial == kept && b.node.staged != nil, "b went by the roster before it was kept")
	testing.expect(t, c.node.roster.serial == a.node.roster.serial, "b did not pass the roster on at once")
	b_to_c, a_to_b := s.links[1].a, s.links[0].b
	testing.expect(t, session_held(b_to_c) && session_held(a_to_b), "b hears from peers that have the roster it has yet to keep")
	// c writes in the new scope, under its new key: b takes none of it, and refuses nothing, until it has kept the roster.
	id := node_id(&c.node, scope)
	place: [24]byte
	put_u64(place[:], u64(scope) << 32 | 5)
	put_u64(place[8:], 5)
	testing.expect(t, node_write(&c.node, {{id, PLACE, .Place, node_stamp(&c.node), place[:]}}))
	sim_settle(&s)
	testing.expect(t, row_places(&b.node.store, id).count == 0, "b took a cell sealed under a key it has yet to keep")
	testing.expect(t, len(b_to_c.input) > 0, "b took in what c said, under the roster before, while keeping the one c has")
	testing.expect(t, b_to_c.fault == .None && !b_to_c.closing, "b refused a peer that has the roster it has yet to keep")
	testing.expect(t, !slice.contains(told_scopes(said(ui))[:], scope), "b told its client of a scope by a roster it has yet to keep")
	answer(b)
	sim_settle(&s)
	testing.expect(t, b.node.roster.serial == a.node.roster.serial && b.node.staged == nil, "b did not go by the roster once kept")
	testing.expect(t, row_places(&b.node.store, id).count > 0, "b did not take what waited, once it kept the roster")
	testing.expect(t, slice.contains(told_scopes(said(ui))[:], scope), "b did not tell its client of the new scope once kept")
	testing.expect(t, !b.node.failed && b_to_c.ready && a_to_b.ready)
}

// One that greets while a roster is yet to be kept, saying it holds that one, is not refused for what it says next:
// its frames wait, and it is heard, and judged, once the roster is kept. However what it says comes: in pieces of 8
// bytes, a frame after its roster begun and not whole was not known to wait, and the peer was denied as one that
// sends no roster first (Neon 3).
@(test)
adopt_greeting_with_the_roster_taken_waits :: proc(t: ^testing.T) {
	greeting_with_the_roster_taken(t, 0)
	greeting_with_the_roster_taken(t, 8)
}

@(private = "file")
greeting_with_the_roster_taken :: proc(t: ^testing.T, piece: int) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	saves_later(b)
	r2 := next_roster(&s, with_scope)
	testing.expect(t, node_adopt(&a.node, r2))
	testing.expect(t, node_adopt(&c.node, r2))
	sim_settle(&s)
	testing.expect(t, b.node.staged != nil)
	sim_link(&s, 2, 1) // c, ready at its end (b says it holds the roster before), says what it likes at once
	c_to_b, b_from_c := s.links[1].a, s.links[1].b
	for piece > 0 && !b_from_c.closing {
		// Each way, a piece at a time, until neither has more to say.
		moved := false
		for way in 0 ..< 2 {
			from, to := c_to_b, b_from_c
			if way == 1 {
				from, to = b_from_c, c_to_b
			}
			out := session_output(from)
			if len(out) == 0 {
				continue
			}
			n := min(piece, len(out))
			bytes := slice.clone(out[:n], context.temp_allocator)
			session_sent(from, n)
			session_input(to, bytes)
			moved = true
		}
		if !moved {
			break
		}
	}
	sim_settle(&s)
	testing.expectf(t, b_from_c.fault == .None && !b_from_c.closing, "b refused one that greeted with the roster it has yet to keep, in pieces of %d: %v", piece, b_from_c.fault)
	testing.expect(t, !b_from_c.ready && session_held(b_from_c))
	answer(b)
	sim_settle(&s)
	testing.expect(t, b_from_c.ready && c_to_b.ready && b_from_c.fault == .None, "b did not hear the one that waited once the roster was kept")
}

// A local client that hands over a roster, as zspd's admin commands do, Hello and Roster at once, is told nothing at all
// until it is kept: the Scopes its Hello was answered with included, which it would take for the answer to the roster,
// and read the roster from disk on. One that hands it over again meanwhile waits likewise. One the node will not take
// is answered at once.
@(test)
adopt_local_change_answered_once_kept :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	b := s.nodes[1]
	saves_later(b)
	r2 := next_roster(&s, with_scope)
	speak :: proc(s: ^Sim, x: ^Sim_Node, roster: []byte) -> ^Session {
		ui := session_open(&x.node, .Open, false)
		f := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&f, .Hello)
		append(&f, VERSION, 0)
		zero: Key32
		append(&f, ..zero[:])
		write_varint(&f, 0)
		write_bytes(&f, transmute([]byte)string("let me in"))
		frame_end(&f, at)
		at = frame_begin(&f, .Roster)
		append(&f, ..roster)
		frame_end(&f, at)
		testing.expect(s.t, session_input(ui, f[:]))
		return ui
	}
	first := speak(&s, b, r2)
	defer session_close(first)
	again := speak(&s, b, r2)
	defer session_close(again)
	stale := speak(&s, b, s.roster)
	defer session_close(stale)
	testing.expect(t, b.node.staged != nil)
	testing.expect(t, len(session_output(first)) == 0 && len(session_queued(first)) == 0, "a client that brought a roster was answered before it was kept")
	testing.expect(t, len(session_output(again)) == 0, "a client that brought the roster again was answered before it was kept")
	testing.expect(t, len(told_scopes(said(stale))) > 0, "a client whose roster was not taken was not answered at once")
	answer(b)
	testing.expect(t, len(told_scopes(said(first))) > 0 && len(told_scopes(said(again))) > 0, "the clients were not answered once it was kept")
}

// One the roster taken would allow less is said nothing more until it is kept: what this node writes meanwhile does not
// reach a peer it revokes.
@(test)
adopt_narrowed_peer_told_nothing_more :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	saves_later(a)
	r2 := next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[2].keys.device)
	})
	testing.expect(t, node_adopt(&a.node, r2)) // made here: it goes nowhere until kept
	a_to_c := s.links[0].a
	testing.expect(t, a.node.staged != nil && a_to_c.narrowed)
	id := node_id(&a.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	testing.expect(t, node_write(&a.node, {{id, PLACE, .Place, node_stamp(&a.node), place[:]}}))
	sim_settle(&s)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a peer the roster taken revokes was sent what was written meanwhile")
	// Nor live text, which goes by its own way, as a datagram, or past what was made for it before.
	before := len(a_to_c.out)
	l := Live{row = id, slot = DATA, piece = 7, stamp = node_stamp(&a.node), body = transmute([]byte)string("typed")}
	_ = send_live(a_to_c, &l, true)
	testing.expect(t, len(a_to_c.out) == before, "live text was made for a peer the roster taken revokes")
	// And whatever else is made for it meanwhile, by whatever way, waits: only what was made before goes.
	may := len(session_queued(a_to_c))
	at := frame_begin(&a_to_c.out, .Presence)
	frame_end(&a_to_c.out, at)
	testing.expect(t, len(session_queued(a_to_c)) == may && len(session_output(a_to_c)) == may, "what was made for a narrowed peer after the roster was taken would go before it was kept")
	answer(a)
	testing.expect(t, a_to_c.fault == .Denied && a_to_c.closing, "the revoked peer was not let go of once the roster was kept")
	// What is said to it now, its last: nothing of what was written meanwhile.
	_ = session_input(s.links[0].b, session_output(a_to_c))
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a peer the roster revokes was sent what was written while it was being kept")
}

// A device that has only joined, and holds no roster, is not judged a non-member by none while the first roster it is
// brought is being kept: it does not turn away the relay that brought it.
@(test)
adopt_bare_device_keeps_its_relay_while_keeping :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	b := s.nodes[1]
	node_destroy(&b.node)
	memory_disk_destroy(&b.disk)
	b.disk = {}
	delete(b.roster)
	delete(b.roster_old)
	b.roster, b.roster_old = nil, nil
	b.bare = true
	sim_boot(&s, b)
	saves_later(b)
	sim_link(&s, 1, 2) // b dials the relay, before anyone who has the roster does
	sim_settle(&s)
	sim_link(&s, 0, 2) // a brings the roster to the relay, which passes it to b
	sim_settle(&s)
	b_to_relay := s.links[0].a
	testing.expect(t, b.node.staged != nil && b.node.roster.serial == 0)
	testing.expectf(t, b_to_relay.fault == .None && !b_to_relay.closing, "b turned its relay away while keeping its first roster: %v", b_to_relay.fault)
	answer(b)
	sim_settle(&s)
	testing.expect(t, b_to_relay.ready && node_member(&b.node), "b was not admitted once it kept its first roster")
}

// A roster taken while another is yet to be kept stands in for it: that one's saves are let finish, and only the newer
// is gone by, once kept. One that could not be kept fails the node, and nothing that counted on it was said.
@(test)
adopt_newer_stands_in_and_failure_fails :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	saves_later(b)
	kept := b.node.roster.serial
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s)
	// The next, by its embedder: from a it would wait behind what a said after the first, which waits to be heard.
	r3 := next_roster(&s, with_scope)
	testing.expect(t, node_adopt(&a.node, r3) && node_adopt(&b.node, r3))
	testing.expect_value(t, asked(b), 2)
	answer(b)
	testing.expect(t, b.node.roster.serial == kept && b.node.staged != nil, "b went by a roster that the newer stood in for")
	answer(b)
	testing.expect(t, b.node.roster.serial == a.node.roster.serial && b.node.staged == nil, "b did not go by the newer once kept")
	testing.expect(t, keyring_scope(&b.keys, a.node.roster.scopes[len(a.node.roster.scopes) - 1].id) != nil, "b lacks the newer's keys")
	// And one that cannot be kept.
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s)
	b_to_a := s.links[0].b
	answer(b, ok = false)
	testing.expect(t, b.node.failed, "a roster that could not be kept did not fail the node")
	testing.expect(t, session_output(b_to_a) == nil, "a failed node said more")
}

// A roster that claims the serial of the one taken, and is not it, as one forged or drawn up beside it, is not taken
// for it: it neither holds the session that brought it nor counts as its peer holding the one taken.
@(test)
adopt_same_serial_is_not_the_roster_taken :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a := s.nodes[0]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	saves_later(a)
	now := max(a.node.clock, a.node.now << 16) + 1 << 16
	draw :: proc(s: ^Sim, now: u64, scopes: int) -> []byte {
		d := draft_from(&s.nodes[0].node.roster, now)
		d.random = proc(into: []byte) {
			for &b in into {
				b = 7 // and so the same serial, which is salted
			}
		}
		for _ in 0 ..< scopes {
			draft_scope(&d)
		}
		bytes, ok := roster_sign(&s.nodes[0].keys, s.root, &d, context.temp_allocator)
		assert(ok)
		return bytes
	}
	mine, theirs := draw(&s, now, 1), draw(&s, now, 2)
	ms, _ := roster_claims(mine, s.space)
	ts, _ := roster_claims(theirs, s.space)
	testing.expect_value(t, ms, ts)
	testing.expect(t, node_adopt(&a.node, mine))
	a_to_c := s.links[0].a
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..theirs)
	frame_end(&f, at)
	testing.expect(t, session_input(a_to_c, f[:]))
	testing.expect(t, !session_held(a_to_c) && a_to_c.peer_serial < ms, "a roster with the serial of the one taken was taken for it")
	testing.expect(t, node_staged_is(&a.node, mine))
	answer(a)
}

// No session sleeps while a roster taken is yet to be kept: it would wake with neither it nor what it held, judged by
// the one before.
@(test)
adopt_no_sleep_while_keeping :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	b := s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b_to_a := s.links[0].b
	buf: [dynamic]byte
	defer delete(buf)
	testing.expect(t, session_save(b_to_a, &buf), "an idle session would not sleep at all")
	clear(&buf)
	saves_later(b)
	testing.expect(t, node_adopt(&b.node, next_roster(&s, with_scope))) // made here: no peer has it, nor is held
	testing.expect(t, b.node.staged != nil && !session_held(b_to_a))
	testing.expect(t, !session_save(b_to_a, &buf), "a session was saved to sleep while a roster was yet to be kept")
	answer(b)
}

@(private = "file", thread_local)
heard: struct {
	calls:  [dynamic]u64,
	data:   [dynamic]byte,
	faults: int,
}

// What a call says while a roster that would end it is being kept is kept with it: never said, once the roster that
// ends it is kept; and said, in order, of one that goes on.
@(test)
adopt_call_ended_by_the_roster_taken_says_no_more :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	defer {
		delete(heard.calls)
		delete(heard.data)
		heard = {}
	}
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
		append(&heard.calls, call)
		return nil
	}
	b.node.host.flow = proc(_: rawptr, _: u64, kind: Flow, payload: []byte) {
		#partial switch kind {
		case .Data:
			append(&heard.data, ..payload)
		case .Fault:
			heard.faults += 1
		}
	}
	call := node_call_method(&a.node, b.keys.device, 1, "x", nil)
	testing.expect(t, call != 0)
	sim_settle(&s)
	testing.expect_value(t, len(heard.calls), 1)
	saves_later(a)
	// b may call in scope 1 no longer: the call is to end once that is kept.
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
	})))
	testing.expect(t, a.node.staged != nil)
	node_flow(&a.node, call, .Data, transmute([]byte)string("meanwhile"))
	sim_settle(&s)
	testing.expect(t, len(heard.data) == 0, "what a call said while the roster ending it was kept went before it was kept")
	answer(a)
	sim_settle(&s)
	testing.expectf(t, len(heard.data) == 0, "what a call said while the roster ending it was kept went once it was: %q", string(heard.data[:]))
	testing.expect_value(t, heard.faults, 1)
}

// And one that goes on, as a newer roster stood in for the one that would have ended it: what it said meanwhile is said
// once the newer is kept, and before what it says after.
@(test)
adopt_call_that_goes_on_says_what_it_held :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	defer {
		delete(heard.calls)
		delete(heard.data)
		heard = {}
	}
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
		append(&heard.calls, call)
		return nil
	}
	b.node.host.flow = proc(_: rawptr, _: u64, kind: Flow, payload: []byte) {
		#partial switch kind {
		case .Data:
			append(&heard.data, ..payload)
		case .Fault:
			heard.faults += 1
		}
	}
	call := node_call_method(&a.node, b.keys.device, 1, "x", nil)
	sim_settle(&s)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
	})))
	node_flow(&a.node, call, .Data, transmute([]byte)string("one,"))
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write, .Call})
	})))
	node_flow(&a.node, call, .Data, transmute([]byte)string("two,"))
	sim_settle(&s)
	testing.expect(t, len(heard.data) == 0, "what a call said while a roster ending it was kept went before it was kept")
	answer(a)
	answer(a)
	node_flow(&a.node, call, .Data, transmute([]byte)string("three"))
	sim_settle(&s)
	testing.expectf(t, string(heard.data[:]) == "one,two,three" && heard.faults == 0, "the call that went on said %q, %d faults", string(heard.data[:]), heard.faults)
}

// A live frame that comes by the lossy way, from a peer that has the roster taken, is not taken while it is kept: it
// may be sealed under a key only that one gives. Dropped, as any live frame may be.
@(test)
adopt_datagram_from_a_held_peer_is_dropped :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	row := node_id(&a.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	testing.expect(t, node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), place[:]}}))
	sim_settle(&s)
	saves_later(b)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s)
	b_from_a := s.links[0].b
	testing.expect(t, session_held(b_from_a))
	datagram :: proc(a: ^Sim_Node, row: Id) -> (dg: []byte, salt: u64) {
		l := Live{row = row, slot = DATA, piece = 7, stamp = node_stamp(&a.node), body = transmute([]byte)string("typed")}
		assert(live_seal(&a.node, keyring_scope(a.node.keys, 1), false, &l))
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Live)
		write_pair(&w, l.row)
		write_u8(&w, u8(l.slot))
		write_u64(&w, l.piece)
		write_varint(&w, l.offset)
		write_stamp(&w, l.stamp)
		append(&w, ..l.body)
		frame_end(&w, at)
		return w[:], l.stamp.salt
	}
	dg, salt := datagram(a, row)
	session_datagram(b_from_a, dg)
	testing.expect(t, !slice.contains(b.node.recent[:], salt), "a live frame from a peer that has the roster taken was taken while it was kept")
	answer(b)
	dg, salt = datagram(a, row)
	session_datagram(b_from_a, dg)
	testing.expect(t, slice.contains(b.node.recent[:], salt), "a live frame was not taken once the roster was kept: this says nothing")
}

@(private = "file", thread_local)
lane_calls: int

// A whole call that came on a lane the other end then finished, while the session waits for a roster to be kept, is not
// taken for one cut short and lost: it waits with the rest, and is answered once the roster is kept.
@(test)
adopt_finished_lane_waits_while_held :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	lane_calls = 0
	b.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
		lane_calls += 1
		return nil
	}
	saves_later(b)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s)
	b_from_a := s.links[0].b
	testing.expect(t, b_from_a.ready && session_held(b_from_a))
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Call)
	write_varint(&w, 1)
	append(&w, ..b.keys.device[:])
	write_varint(&w, 1)
	write_bytes(&w, transmute([]byte)string("ping"))
	write_bytes(&w, nil)
	append(&w, "hello")
	frame_end(&w, at)
	at = frame_begin(&w, .Flow)
	write_varint(&w, 1 << 1 | CALLER)
	write_u8(&w, u8(Flow.End))
	frame_end(&w, at)
	testing.expect(t, session_lane_input(b_from_a, 2, URGENCY, w[:]))
	session_lane_heard(b_from_a, 2, given_up = false)
	testing.expect_value(t, lane_calls, 0)
	answer(b)
	testing.expect(t, lane_calls == 1, "a whole call on a lane finished while the session was held was lost")
}

// What a held peer says waits, as much as a stall may hold: past that, the session fails as one that could not be kept
// up with, not as one that said nonsense.
@(test)
adopt_held_input_is_bounded :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	saves_later(b)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s)
	b_from_a := s.links[0].b
	testing.expect(t, session_held(b_from_a))
	// Whole frames, each as large as a frame may be, never read: past what a stall may hold.
	frame := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&frame, .Watch)
	resize(&frame, len(frame) + MAX_FRAME - 16)
	frame_end(&frame, at)
	for _ in 0 ..< MAX_STALLED / MAX_FRAME - 1 {
		_ = session_input(b_from_a, frame[:])
	}
	testing.expectf(t, !b_from_a.closing, "a held session failed, as %v, holding less than a stall may", b_from_a.fault)
	for i := 0; i < 2 && !b_from_a.closing; i += 1 {
		_ = session_input(b_from_a, frame[:])
	}
	testing.expectf(t, b_from_a.fault == .Failed, "a held session past what may be held failed as %v", b_from_a.fault)
}

// A relay whose storage may answer "not yet" retries the sessions that wait for it: not those that wait for a roster to
// be kept, which do not wait for storage, and would have it retry them again and again for nothing.
@(test)
adopt_lazy_relay_does_not_retry_held :: proc(t: ^testing.T) {
	s: Sim
	s.lazy = .Slow
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, relay := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	saves_later(relay)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s) // which retries the relay while anything says it waits, and fails if it never settles
	testing.expect(t, relay.node.staged != nil && session_held(s.links[0].b))
	testing.expect(t, !node_retry(&relay.node), "a relay said held sessions wait for storage")
	answer(relay)
	sim_settle(&s)
	testing.expect(t, relay.node.staged == nil && relay.node.roster.serial == a.node.roster.serial)
}

@(private = "file", thread_local)
miss_at_switch: ^Slow_Disk

// A relay whose storage may answer "not yet" takes a roster within a frame's step, which is undone, and done again,
// should storage answer so anywhere within it. Kept at once, as a relay's roster is, nothing was held meanwhile, and
// taking it takes nobody's input with it: a session that waited for storage, its frame now at hand, is not taken within
// that step, where it would be undone with it and its frame lost. Every peer is passed the roster all the same.
@(test)
adopt_lazy_step_undone_takes_nobody_else :: proc(t: ^testing.T) {
	state := seeded(1966)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Slow
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, c, d, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	sim_link(&s, 0, 3)
	sim_link(&s, 1, 3)
	sim_link(&s, 2, 3)
	sim_settle(&s)
	relay_from_a, relay_from_c := s.links[0].b, s.links[1].b
	pass :: proc(from, to: ^Session) {
		out := session_output(from)
		copied := slice.clone(out, context.temp_allocator)
		session_sent(from, len(out))
		_ = session_input(to, copied)
	}
	// What the relay holds, in trees of their own pages.
	for _ in 0 ..< 200 {
		sim_write(&s, a)
	}
	sim_settle(&s)
	// c writes, and what the relay reads of it is not at hand: it waits. Then it is at hand, and not yet retried.
	relay.slow.all = true
	testing.expect(t, node_sync(&relay.node) && store_checkpoint(&relay.node.store)) // its trees on disk, and off its hands
	relay.slow.all = false
	clear(&relay.slow.pages)
	clear(&relay.slow.blocks)
	id := node_id(&c.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	testing.expect(t, node_write(&c.node, {{id, PLACE, .Place, node_stamp(&c.node), place[:]}}))
	pass(s.links[1].a, relay_from_c)
	testing.expect(t, relay_from_c.stalled && len(relay_from_c.input) > 0, "what c wrote did not wait for the relay's storage")
	waiting := len(relay_from_c.input)
	relay.slow.all = true // all at hand now: taken, it would be taken whole
	// a passes a roster on; storage answers "not yet" within the step that takes it, which is undone.
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	miss_at_switch = relay.slow
	relay.node.host.adopted = proc(_: rawptr) {
		if miss_at_switch != nil {
			slow_miss(miss_at_switch)
			miss_at_switch = nil
		}
	}
	pass(s.links[0].a, relay_from_a)
	testing.expect(t, miss_at_switch == nil && relay_from_a.stalled, "the step that took the roster was not undone")
	testing.expectf(t, len(relay_from_c.input) == waiting, "what waited was taken within the step that took the roster, which was undone: %d bytes of %d left", len(relay_from_c.input), waiting)
	sim_settle(&s)
	serial := a.node.roster.serial
	testing.expect(t, relay.node.roster.serial == serial && c.node.roster.serial == serial && d.node.roster.serial == serial, "a peer was not passed the roster")
	relay.slow.all = true
	testing.expect(t, row_places(&relay.node.store, id).count > 0, "what c wrote was lost at the relay")
}

// A roster drawn up by the owner from the newest the first node has, as `change` says, without the node taking it.
@(private = "file")
revoke_c_from_1 :: proc(s: ^Sim, d: ^Draft) {
	draft_revoke(d, s.nodes[2].keys.device, 1)
}

@(private = "file")
place_row :: proc(t: ^testing.T, x: ^Sim_Node, scope: Scope) -> Id {
	id := node_id(&x.node, scope)
	place: [24]byte
	put_u64(place[:], u64(scope) << 32 | 5)
	put_u64(place[8:], 5)
	testing.expect(t, node_write(&x.node, {{id, PLACE, .Place, node_stamp(&x.node), place[:]}}))
	return id
}

// What a call flushes before it, as being about what was written, is not said to a peer the roster taken narrows: the
// call waits, and so do the changes, and once the roster is kept they are said as it allows. (P115-1)
@(test)
adopt_narrowed_peer_gets_nothing_a_call_flushes :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	c.node.host.method = proc(_: rawptr, _: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {return nil}
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, revoke_c_from_1)))
	a_to_c := s.links[0].a
	testing.expect(t, a_to_c.narrowed)
	id := place_row(t, a, 1)
	testing.expect(t, node_call_method(&a.node, c.keys.device, 1, "ping", nil) != 0)
	sim_settle(&s)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a call flushed to a narrowed peer what it may no longer read")
	answer(a)
	sim_settle(&s)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a call flushed to a narrowed peer, once the roster was kept, what it may no longer read")
}

// One that greets while a roster that would allow it less is being kept is let in only once it is: judged by the one
// before, it would be given what it is to have no more. A peer, and a local client. (P115-2)
@(test)
adopt_greeted_meanwhile_and_narrowed_waits :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, revoke_c_from_1)))
	id := place_row(t, a, 1)
	sim_link(&s, 2, 0) // c, which holds the roster before, dials a
	sim_settle(&s)
	a_from_c := s.links[0].b
	testing.expect(t, a_from_c.narrowed && !a_from_c.ready, "a let in by the roster before one the roster taken narrows")
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a peer that greeted meanwhile was given what it may no longer read")
	answer(a)
	sim_settle(&s)
	testing.expect(t, a_from_c.ready, "the one that waited was not let in once the roster was kept")
	testing.expect(t, row_places(&c.node.store, id).count == 0, "it was given what it may no longer read")
	// A local client of a device whose own rights the roster taken narrows: told of no scope until it is kept.
	saves_later(b)
	testing.expect(t, node_adopt(&b.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device, 2)
	})))
	ui := sim_client(&s, b)
	defer session_close(ui)
	testing.expect(t, ui.narrowed && len(told_scopes(said(ui))) == 0, "a local client let in meanwhile was told of what this device may no longer read")
	answer(b)
	scopes := told_scopes(said(ui))
	testing.expect(t, len(scopes) > 0 && !slice.contains(scopes[:], 2), "the client was not told, once the roster was kept, only what it may read")
}

@(private = "file", thread_local)
told: struct {
	data:   [dynamic]byte,
	faults: [dynamic][]byte, // owned
	ends:   int,
	call:   u64,
}

@(private = "file")
told_reset :: proc() {
	delete(told.data)
	for f in told.faults {
		delete(f)
	}
	delete(told.faults)
	told = {}
}

@(private = "file")
hears :: proc(x: ^Sim_Node) {
	x.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
		told.call = call
		return nil
	}
	x.node.host.flow = proc(_: rawptr, _: u64, kind: Flow, payload: []byte) {
		#partial switch kind {
		case .Data:
			append(&told.data, ..payload)
		case .End:
			told.ends += 1
		case .Fault:
			append(&told.faults, slice.clone(payload))
		}
	}
}

// What ends a call that a roster taken would end is kept with it, as all it says is: never said should the roster end
// it, and said in order, and only then the call let go of, should a newer one let it go on. (P115-3)
@(test)
adopt_what_ends_a_held_call_is_held_too :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer told_reset() // last: closing the sessions tells hosts their calls are over
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	hears(b)
	no_call :: proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
	}
	call := node_call_method(&a.node, b.keys.device, 1, "x", nil)
	sim_settle(&s)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, no_call)))
	node_flow(&a.node, call, .Fault, transmute([]byte)string("\x01secret reason"))
	sim_settle(&s)
	answer(a)
	sim_settle(&s)
	for f in told.faults {
		testing.expectf(t, len(f) == 1 && f[0] == u8(Call_Fault.Denied), "a call ended by the roster kept said %q", string(f))
	}
	testing.expect_value(t, len(told.faults), 1)
	told_reset()
	// b calls a, and is done; a answers while a roster that ends the call is kept, then a newer lets it go on.
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write, .Call})
	})))
	answer(a)
	sim_settle(&s) // b has it too: it may call again
	hears(b)
	b.node.host.method = nil
	mine := node_call_method(&b.node, a.keys.device, 1, "x", transmute([]byte)string("q"))
	node_flow(&b.node, mine, .End)
	a.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
		told.call = call
		return nil
	}
	sim_settle(&s)
	theirs := told.call
	testing.expect(t, theirs != 0)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, no_call)))
	node_flow(&a.node, theirs, .Data, transmute([]byte)string("important reply"))
	node_flow(&a.node, theirs, .End)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write, .Call})
	})))
	answer(a)
	answer(a)
	sim_settle(&s)
	testing.expectf(t, string(told.data[:]) == "important reply" && told.ends == 1, "the call that went on said %q and ended %d times", string(told.data[:]), told.ends)
	testing.expect(t, len(a.node.calls) == 0, "the call that went on was not let go of once said")
}

// A held session's lanes hold as much as a ready one's may, past which it fails as one not kept up with.
@(test)
adopt_held_lanes_are_bounded :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	saves_later(b)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s)
	b_from_a := s.links[0].b
	testing.expect(t, session_held(b_from_a))
	bytes := make([]byte, MAX_LANE_HELD + 1, context.temp_allocator)
	_ = session_lane_input(b_from_a, 2, URGENCY, bytes)
	testing.expectf(t, b_from_a.fault == .Failed, "a held session's lanes past what may be held failed as %v", b_from_a.fault)
}

// A newer roster passed on while one taken is kept goes at once to a peer the one taken narrows: ahead of what waits.
@(test)
adopt_newer_roster_reaches_a_narrowed_peer :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 1)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, revoke_c_from_1)))
	a_from_b, a_to_c := s.links[0].b if s.links[0].an == 1 else s.links[0].a, s.links[1].a
	testing.expect(t, a_to_c.narrowed)
	_ = place_row(t, a, 2) // made for c after it was narrowed, and waiting
	r3 := next_roster(&s, with_scope)
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..r3)
	frame_end(&f, at)
	testing.expect(t, session_input(a_from_b, f[:])) // passed on to a, by b
	sim_settle(&s)
	serial, _ := roster_claims(r3, s.space)
	testing.expectf(t, c.node.roster.serial == serial, "a narrowed peer was not passed the newer roster at once: it holds %x, not %x", c.node.roster.serial, serial)
	answer(a)
	answer(a)
}

// Whatever was made for a narrowed session meanwhile, by whatever way, that carries anything of a scope, does not go
// once the roster is kept: the session ends there, and begins again, told by the roster kept.
@(test)
adopt_nothing_made_meanwhile_goes_to_the_narrowed :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, revoke_c_from_1)))
	a_to_c := s.links[0].a
	id := place_row(t, a, 1)
	session_show(a_to_c, id) // as some way of saying things to it might, that waits for nothing
	answer(a)
	testing.expectf(t, a_to_c.fault == .Failed, "a narrowed session given what it may no longer read was not ended: %v", a_to_c.fault)
	_ = session_input(s.links[0].b, session_output(a_to_c))
	testing.expect(t, row_places(&c.node.store, id).count == 0, "what was made for a narrowed session meanwhile went once the roster was kept")
}

// A call the roster taken does not end, to a peer it narrows elsewhere, waits with all else said to it, and goes once
// the roster is kept: made meanwhile, it would be what the session ends for at the switch rather than go.
@(test)
adopt_call_to_a_narrowed_peer_waits :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer told_reset() // last: closing the sessions tells hosts their calls are over
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	hears(c)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[2].keys.device, 2) // what c reads of scope 2: it may still call in scope 1
	})))
	a_to_c := s.links[0].a
	testing.expect(t, a_to_c.narrowed)
	call := node_call_method(&a.node, c.keys.device, 1, "x", transmute([]byte)string("first"))
	testing.expect(t, call != 0)
	node_flow(&a.node, call, .Data, transmute([]byte)string("more"))
	sim_settle(&s)
	testing.expect(t, told.call == 0, "a call reached a narrowed peer before the roster was kept")
	answer(a)
	sim_settle(&s)
	testing.expectf(t, a_to_c.fault == .None && told.call != 0 && string(told.data[:]) == "more", "the call to the narrowed peer did not go on once the roster was kept: fault %v, called %v, said %q", a_to_c.fault, told.call != 0, string(told.data[:]))
}

// What a narrowed peer was owed before, as rows queued for it, waits too, and goes as the roster kept allows: made
// meanwhile, it would be what the session ends for at the switch.
@(test)
adopt_narrowed_peer_tasks_wait :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	saves_later(a)
	id := place_row(t, a, 1)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, revoke_c_from_1)))
	a_to_c := s.links[0].a
	append(&a_to_c.tasks, Task{kind = .Row, row = id}) // owed to it, as by a Want it said before
	sim_settle(&s)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a row of a scope the roster taken takes from a peer went to it")
	answer(a)
	sim_settle(&s)
	testing.expectf(t, a_to_c.fault == .None, "a narrowed peer owed rows was ended at the switch: %v", a_to_c.fault)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a row of a scope the roster kept takes from a peer went to it")
}

// Cells being gathered past the mark, their frame not yet closed, are looked at as the frame they are: not passed over
// as nothing, and so not sent once closed. (P115-4)
@(test)
adopt_cells_gathered_past_the_mark_do_not_go :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	saves_later(a)
	id := place_row(t, a, 1)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, revoke_c_from_1)))
	a_to_c := s.links[0].a
	emit_row(a_to_c, id) // its frame left open, as a batch of cells is until it is full
	testing.expect(t, a_to_c.cells.start != 0)
	answer(a)
	testing.expectf(t, a_to_c.fault == .Failed, "a narrowed session given cells meanwhile, in a frame not closed, was not ended: %v", a_to_c.fault)
	_ = session_input(s.links[0].b, session_queued(a_to_c))
	testing.expect(t, row_places(&c.node.store, id).count == 0, "cells gathered for a narrowed session meanwhile went once the roster was kept")
}

// One standing by, that a roster taken narrows, promoted while it is being kept, is let in by the roster kept, not by
// the one before: not, so, ended at the switch for what it was given meanwhile. (P115-6)
@(test)
adopt_standby_promoted_meanwhile_waits :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	a_to_c := session_open(&a.node, .Peer, true, x25519_public(c.secret))
	a_to_c.standby = true
	c_from_a := session_open(&c.node, .Peer, false, x25519_public(a.secret))
	pass :: proc(from, to: ^Session) {
		out := session_output(from)
		copied := slice.clone(out, context.temp_allocator)
		session_sent(from, len(out))
		_ = session_input(to, copied)
	}
	pass(c_from_a, a_to_c) // c's hello: standing by, it would be ready but for that
	testing.expect(t, a_to_c.greeted && a_to_c.held && !a_to_c.ready)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, revoke_c_from_1)))
	testing.expect(t, a_to_c.narrowed)
	testing.expect(t, session_promote(a_to_c))
	testing.expect(t, !a_to_c.ready, "promoted while a roster narrowing it was kept, and let in by the one before")
	answer(a)
	for _ in 0 ..< 8 {
		pass(a_to_c, c_from_a)
		pass(c_from_a, a_to_c)
	}
	testing.expectf(t, a_to_c.ready && a_to_c.fault == .None, "the promoted one was not let in once the roster was kept: ready %v, %v", a_to_c.ready, a_to_c.fault)
}

// A call lost, or overrun, whose surviving end is kept what it is said, is told so with the rest, once the roster
// taken is kept: not past what may be said to it now, for which its whole session would be ended at the switch. (P115-7)
@(test)
adopt_lost_and_overrun_calls_wait_with_the_rest :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer told_reset()
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	hears(b)
	a_to_b := s.links[0].a
	narrow_b :: proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_revoke(d, x.keys.device, 2) // b may still call in scope 1
	}
	// Overrun: a's host says more than it may, in a call to b, which a roster taken narrows.
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, narrow_b)))
	testing.expect(t, a_to_b.narrowed)
	call := node_call_method(&a.node, b.keys.device, 1, "x", nil)
	testing.expect(t, call != 0)
	node_flow(&a.node, call, .Data, make([]byte, CALL_WINDOW + 1, context.temp_allocator))
	answer(a)
	testing.expectf(t, a_to_b.fault == .None, "the session of a narrowed peer whose call overran was ended at the switch: %v", a_to_b.fault)
	sim_settle(&s)
	testing.expect(t, len(told.faults) == 1 && len(told.faults[0]) == 1 && told.faults[0][0] == u8(Call_Fault.Overrun), "the overrun call was not said to be so once the roster was kept")
	// Lost: a local client's call to b, the client gone while a roster narrowing b is kept.
	told_reset()
	hears(b)
	ui := sim_client(&s, a)
	_ = said(ui)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write}) // b calls in scope 1 no longer: narrowed
	})))
	testing.expect(t, a_to_b.narrowed)
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Call)
	write_varint(&f, 1)
	device := b.keys.device
	append(&f, ..device[:])
	write_varint(&f, 1)
	write_bytes(&f, transmute([]byte)string("x"))
	write_bytes(&f, nil)
	write_u8(&f, URGENCY)
	frame_end(&f, at)
	testing.expect(t, session_input(ui, f[:]))
	session_close(ui)
	answer(a)
	testing.expectf(t, a_to_b.fault == .None, "the session of a narrowed peer whose caller went was ended at the switch: %v", a_to_b.fault)
}

// A relay that is no member, greeted while a roster that makes it one with less is kept, is judged by what it may do
// now, which is carry everything: narrowed, as one let in by the roster before would be.
@(test)
adopt_relay_greeted_meanwhile_judged_as_trusted :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a := s.nodes[0]
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		r := s.nodes[1]
		draft_grant(d, r.keys.device, r.keys.signer, 2, {}) // a member now, reading the signed scope alone
	})))
	sim_link(&s, 0, 1)
	sim_settle(&s)
	testing.expect(t, s.links[0].a.narrowed, "a relay greeted meanwhile, which the roster taken lets carry less, was let in by the one before")
	answer(a)
}

@(private = "file", thread_local)
reentrant: struct {
	x, y, z: u64,
	to:      Key32,
	faults:  int,
	scopes:  [dynamic]Scope, // of calls a host was called in
}

@(private = "file")
local_call :: proc(t: ^testing.T, ui: ^Session, id: u64, to: Key32, scope: Scope) {
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Call)
	write_varint(&f, id)
	to := to
	append(&f, ..to[:])
	write_varint(&f, u64(scope))
	write_bytes(&f, transmute([]byte)string("x"))
	write_bytes(&f, nil)
	write_u8(&f, URGENCY)
	frame_end(&f, at)
	testing.expect(t, session_input(ui, f[:]))
}

@(private = "file")
narrow_b_in_2 :: proc(s: ^Sim, d: ^Draft) {
	draft_revoke(d, s.nodes[1].keys.device, 2) // b may still call in scope 1
}

// A host told that a call it is an end of is over may, from within being told, end other calls, begin calls, and say
// more in that one: a call kept while a roster is (call_finish) is settled whole before anyone is told, so that what
// the host does moves nothing it still counts on, and what it says in the call is taken for said in one that is over.
// (P115-9)
@(test)
adopt_told_of_a_kept_call_host_may_do_anything :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	defer {
		delete(reentrant.scopes)
		reentrant = {}
	}
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 1)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	for x in ([]^Sim_Node{b, c}) {
		x.node.host.method = proc(_: rawptr, _: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {return nil}
	}
	reentrant.x = node_call_method(&a.node, c.keys.device, 1, "x", nil) // to c, which the roster taken leaves as it is
	reentrant.y = node_call_method(&a.node, b.keys.device, 1, "y", nil) // the last of a's calls
	sim_settle(&s)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, narrow_b_in_2)))
	reentrant.to = c.keys.device
	a.node.host.flow = proc(data: rawptr, call: u64, kind: Flow, _: []byte) {
		x := (^Sim_Node)(data)
		if call == reentrant.y && kind == .Fault {
			reentrant.faults += 1
			node_flow(&x.node, reentrant.x, .Cancel) // which moves the last call into its place
			node_flow(&x.node, reentrant.y, .Data, transmute([]byte)string("after")) // in one that is over
			reentrant.z = node_call_method(&x.node, reentrant.to, 1, "z", nil) // to c: which may move them all
		}
	}
	node_flow(&a.node, reentrant.y, .Data, make([]byte, CALL_WINDOW + 1, context.temp_allocator)) // overrun
	testing.expect_value(t, reentrant.faults, 1)
	ending, x_there, z_there := false, false, false
	for c in a.node.calls {
		ending ||= c.ends[CALLER].id == reentrant.y && c.ending
		x_there ||= c.ends[CALLER].id == reentrant.x
		z_there ||= c.ends[CALLER].id == reentrant.z && !c.ending
	}
	testing.expect(t, ending, "the overrun call, kept, is not said to be ending once its host was told")
	testing.expect(t, !x_there && z_there, "what the host did from within being told was not done")
	answer(a)
	sim_settle(&s)
	testing.expectf(t, s.links[0].a.fault == .None, "the narrowed peer was ended at the switch: %v", s.links[0].a.fault)
}

// Calls kept, their callers let go of (call_finish), are told apart by this node's own number for them, not by their
// callers', which only their callers' sessions told apart: one the roster kept ends is ended, whatever else was kept.
// (P115-10)
@(test)
adopt_kept_calls_told_apart :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	defer {
		delete(reentrant.scopes)
		reentrant = {}
	}
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	// Both may call in both scopes.
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		for x in s.nodes[:2] {
			draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write, .Call})
		}
	})))
	sim_settle(&s)
	b.node.host.method = proc(_: rawptr, _: u64, _: Caller_Info, scope: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
		append(&reentrant.scopes, scope)
		return nil
	}
	saves_later(a)
	// b may call in scope 1 no longer, and in scope 2 still: narrowed.
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
	})))
	testing.expect(t, s.links[0].a.narrowed)
	// Two local clients each call b by their own number 1, one in each scope, and are gone.
	ui1, ui2 := sim_client(&s, a), sim_client(&s, a)
	_, _ = said(ui1), said(ui2)
	local_call(t, ui1, 1, b.keys.device, 2)
	local_call(t, ui2, 1, b.keys.device, 1)
	session_close(ui1)
	session_close(ui2)
	answer(a)
	// What a says to b once the roster is kept: no call in scope 1, which b may call in no longer (and would refuse).
	r := Reader{buf = session_output(s.links[0].a)}
	for r.pos < len(r.buf) && !r.bad {
		frame := read_bytes(&r)
		if r.bad || len(frame) == 0 || Message(frame[0]) != .Call {
			continue
		}
		f := Reader{buf = frame[1:]}
		_ = read_varint(&f)
		_ = read_take(&f, 32)
		testing.expectf(t, Scope(read_varint(&f)) != 1, "a call the roster kept ends was said to b")
	}
	sim_settle(&s)
	testing.expectf(t, !slice.contains(reentrant.scopes[:], 1), "a call the roster kept ends was taken by b: %v", reentrant.scopes[:])
	testing.expectf(t, slice.contains(reentrant.scopes[:], 2), "a call the roster kept lets go on was not said to b: %v", reentrant.scopes[:])
}

// A call already ending, kept, whose kept end is lost before the roster is kept, is over: its other end, told its end
// already, is told nothing more, and nothing is left of it. (P115-11)
@(test)
adopt_ending_call_lost_is_over :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	defer reentrant = {}
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b.node.host.method = proc(_: rawptr, _: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {return nil}
	a.node.host.flow = proc(_: rawptr, _: u64, kind: Flow, _: []byte) {
		reentrant.faults += int(kind == .Fault)
	}
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, narrow_b_in_2)))
	call := node_call_method(&a.node, b.keys.device, 1, "x", nil)
	node_flow(&a.node, call, .Cancel) // ending: what it said last kept with the rest
	testing.expect(t, len(a.node.calls) == 1 && a.node.calls[0].ending)
	sim_cut(&s, 0) // and b's session gone
	testing.expect_value(t, reentrant.faults, 0)
	testing.expect(t, len(a.node.calls) == 0, "a call ending, its kept end lost, was left")
	answer(a)
}

@(private = "file", thread_local)
asked_faults: int

// Nothing is kept for an end that is this node itself, as the questions a node asks another: it is told at once, and
// only once, outside anything kept, whatever roster is being kept. A call of its own that a roster taken would end,
// overrun meanwhile, tells its questions so once, and not again once the roster is kept. (P115-12)
@(test)
adopt_own_call_ended_meanwhile_told_once :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	asked_faults = 0
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b.node.host.questions.called = proc(_: rawptr, _: u64, _: Key32, _: Scope, _: []byte) {}
	a.node.host.questions.flow = proc(_: rawptr, _: u64, kind: Flow, _: []byte) {
		asked_faults += int(kind == .Fault)
	}
	call := node_call(&a.node, b.keys.device, 1, transmute([]byte)string("asked"))
	testing.expect(t, call != 0)
	sim_settle(&s)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device, 1) // b reads scope 1 no longer: the call is to end
	})))
	node_flow(&a.node, call, .Data, make([]byte, CALL_WINDOW + 1, context.temp_allocator)) // overrun, meanwhile
	testing.expect_value(t, asked_faults, 1)
	answer(a)
	sim_settle(&s)
	testing.expect_value(t, asked_faults, 1)
}

// A call a roster taken would end, by what this device may do, both its ends lost in turn while it is being kept, is
// over: nothing is kept for an end let go of, and nothing is left of the call. (P115-12)
@(test)
adopt_ended_call_both_ends_lost_leaves_nothing :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 2, 0)
	sim_settle(&s)
	a.node.host.method = proc(_: rawptr, _: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {return nil}
	ui := sim_client(&s, c)
	_ = said(ui)
	local_call(t, ui, 1, a.keys.device, 1) // c's local client calls a in scope 1
	testing.expect_value(t, len(c.node.calls), 1)
	saves_later(c)
	// c, not a, calls in scope 1 no longer, by the roster it takes from its embedder: the call is to end once it is kept.
	testing.expect(t, node_adopt(&c.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
	})))
	session_close(ui) // one end lost: the other is kept what it is told
	sim_cut(&s, 0) // and then the other
	testing.expect(t, len(c.node.calls) == 0, "a call both of whose ends were lost was left")
	answer(c)
}

// An error said by a peer held while a roster is kept is heard at once: it ends the session, and counts on nothing.
@(test)
adopt_error_heard_while_held :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	defer asks_reset()
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	saves_later(b)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	// a's roster alone, and nothing after it: b holds a from then on, with nothing yet to hold.
	out := session_output(s.links[0].a)
	r := Reader{buf = out}
	_ = read_take(&r, int(read_varint(&r)))
	first := make([]byte, r.pos, context.temp_allocator)
	copy(first, out[:r.pos])
	session_sent(s.links[0].a, r.pos)
	b_from_a := s.links[0].b
	testing.expect(t, session_input(b_from_a, first))
	testing.expect(t, session_held(b_from_a) && len(b_from_a.input) == 0)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Error)
	write_u8(&w, u8(Fault.Failed))
	frame_end(&w, at)
	_ = session_input(b_from_a, w[:])
	testing.expectf(t, b_from_a.fault == .Failed && b_from_a.closing, "an error from a held peer waited: %v", b_from_a.fault)
	answer(b)
}

@(private = "file", thread_local)
miss_once: ^Slow_Disk

// A relay whose storage may answer "not yet" takes a roster within the step of the session that brought it, and judges
// that session by it. Should the step be undone, the session's verdict with it while the roster stays taken, it is
// judged again before anything more it says is taken: a peer the roster revokes stays revoked. (core hunt, HIGH 2)
@(test)
adopt_revocation_outlives_an_undone_step :: proc(t: ^testing.T) {
	state := seeded(77)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Slow
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	relay := s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	relay.slow.all = true // all at hand: nothing undoes a step but what is made to
	relay_from_b := s.links[1].b
	testing.expect(t, relay_from_b.ready)
	// b passes on a roster that revokes b, and storage answers "not yet" within the step that takes it.
	r2 := next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device)
	})
	serial, _ := roster_claims(r2, s.space)
	miss_once = relay.slow
	relay.node.host.adopted = proc(_: rawptr) {
		if miss_once != nil {
			slow_miss(miss_once)
			miss_once = nil
		}
	}
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..r2)
	frame_end(&f, at)
	_ = session_input(relay_from_b, f[:])
	testing.expect(t, miss_once == nil && relay.node.roster.serial == serial, "the relay did not take the roster")
	testing.expect(t, relay_from_b.stalled, "the step that took the roster was not undone")
	// Judged already, outside the step undone: nothing more is made for it meanwhile, nor relayed to it.
	testing.expectf(t, relay_from_b.fault == .Denied && relay_from_b.closing && !relay_from_b.ready, "a peer the roster revokes was let in once the step that judged it was undone: %v, ready %v", relay_from_b.fault, relay_from_b.ready)
	// And a newer roster taken meanwhile, being kept, as the frame is taken again: it stays revoked.
	saves_later(relay)
	defer asks_reset()
	testing.expect(t, node_adopt(&s.nodes[0].node, r2)) // the owner holds it too, and draws up the next from it
	testing.expect(t, node_adopt(&relay.node, next_roster(&s, with_scope)) && relay.node.staged != nil)
	_ = node_retry(&relay.node) // the frame again
	testing.expectf(t, relay_from_b.fault == .Denied && relay_from_b.closing && !relay_from_b.ready, "a peer the roster revokes is let in once its frame is taken again: %v, ready %v", relay_from_b.fault, relay_from_b.ready)
	answer(relay)
}

// A lazy relay, two peers, all at hand, and a roster for b to bring, which storage answers "not yet" within the step
// that takes it: the step undone once.
@(private = "file")
undone_with :: proc(t: ^testing.T, s: ^Sim, change: proc(s: ^Sim, d: ^Draft), prepare: proc(t: ^testing.T, s: ^Sim) = nil) -> (relay_from_b: ^Session) {
	s.lazy = .Slow
	sim_init(t, s, full = 2, partial = 0, relays = 1, ring = 64)
	relay := s.nodes[2]
	sim_link(s, 0, 2)
	sim_link(s, 1, 2)
	sim_settle(s)
	if prepare != nil {
		prepare(t, s)
		sim_settle(s)
	}
	relay.slow.all = true
	relay_from_b = s.links[1].b
	r2 := next_roster(s, change)
	miss_once = relay.slow
	relay.node.host.adopted = proc(_: rawptr) {
		if miss_once != nil {
			slow_miss(miss_once)
			miss_once = nil
		}
	}
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..r2)
	frame_end(&f, at)
	_ = session_input(relay_from_b, f[:])
	testing.expect(t, miss_once == nil && relay_from_b.stalled, "the step that took the roster was not undone")
	return
}

// A peer judged by a roster taken within a step that is undone is judged whole: a watch the roster ends is ended, and
// the peer told so, not one without the other. (core hunt HIGH 2, Neon 2's MEDIUM 2a)
@(test)
adopt_judged_whole_where_undone_watch :: proc(t: ^testing.T) {
	state := seeded(79)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	defer sim_destroy(&s)
	relay_from_b := undone_with(t, &s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device, 1) // b reads scope 1 no longer
	})
	watching, told := false, false
	for w in relay_from_b.watches {
		watching ||= key_scope(w.lo) == 1
	}
	for t in relay_from_b.tasks {
		told ||= t.kind == .Synced && t.denied && key_scope(t.lo) == 1
	}
	_ = node_retry(&s.nodes[2].node)
	r := Reader{buf = session_output(relay_from_b)}
	for r.pos < len(r.buf) && !r.bad {
		frame := read_bytes(&r)
		told ||= !r.bad && len(frame) > 0 && Message(frame[0]) == .Synced
	}
	testing.expectf(t, !watching && told, "a watch the roster ends, judged within a step undone: still watched %v, its end told %v", watching, told)
}

// And a peer a roster lets read more is asked, by the relay, for what is watched there through it: as a partial
// replica's client watches. (core hunt HIGH 2, Neon 2's MEDIUM 2b)
@(test)
adopt_judged_whole_where_undone_interest :: proc(t: ^testing.T) {
	state := seeded(80)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Slow
	sim_init(t, &s, full = 3, partial = 1, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, p, relay := s.nodes[0], s.nodes[3], s.nodes[4]
	// A scope c, no admin, may not read, and the partial replica may.
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		scope := draft_scope(d)
		x := s.nodes[3]
		draft_grant(d, x.keys.device, x.keys.signer, scope, {.Write})
	})))
	scope := a.node.roster.scopes[len(a.node.roster.scopes) - 1].id
	sim_link(&s, 0, 4)
	sim_link(&s, 2, 4)
	sim_link(&s, 3, 4)
	sim_settle(&s)
	ui := sim_client(&s, p)
	defer session_close(ui)
	sim_watch(ui, 1, scope_lo(scope), scope_hi(scope), 0, {data = true, live = true})
	sim_settle(&s)
	_ = said(ui)
	relay.slow.all = true
	relay_from_c := s.links[1].b
	// c brings a roster that lets it read the scope, and storage answers "not yet" within the step that takes it.
	r2 := next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, s.nodes[0].node.roster.scopes[len(s.nodes[0].node.roster.scopes) - 1].id, {.Write})
	})
	miss_once = relay.slow
	relay.node.host.adopted = proc(_: rawptr) {
		if miss_once != nil {
			slow_miss(miss_once)
			miss_once = nil
		}
	}
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..r2)
	frame_end(&f, at)
	_ = session_input(relay_from_c, f[:])
	testing.expect(t, miss_once == nil && relay_from_c.stalled, "the step that took the roster was not undone")
	_ = node_retry(&relay.node)
	sim_settle(&s)
	asked := false
	for w in s.links[1].a.watches {
		asked ||= key_scope(w.lo) == scope
	}
	testing.expectf(t, asked && relay_from_c.ready, "a peer a roster lets read more, judged within a step undone, was never asked for what is watched there (ready %v)", relay_from_c.ready)
}

// One waiting for a roster, that brings it itself, is let in by it once the step that took it is over, and only then:
// what it was to say on being let in, as calls a host began on it meanwhile, is said then, and not within the step,
// whose undoing would lose it. (core hunt HIGH 2, Neon 2's last)
@(test)
adopt_bringer_let_in_after_its_step :: proc(t: ^testing.T) {
	state := seeded(81)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Slow
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	b, relay := s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	relay.slow.all = true
	r2 := next_roster(&s, with_scope)
	testing.expect(t, node_adopt(&b.node, r2))
	// b greets the relay saying it holds the roster, and its Hello alone is taken: it waits there for it.
	b_to_relay := session_open(&b.node, .Peer, true, x25519_public(relay.secret), relay = true)
	relay_from_b := session_open(&relay.node, .Peer, false, x25519_public(b.secret))
	defer session_close(b_to_relay)
	defer session_close(relay_from_b)
	out := session_output(b_to_relay)
	r := Reader{buf = out}
	_ = read_take(&r, int(read_varint(&r)))
	hello := slice.clone(out[:r.pos], context.temp_allocator)
	session_sent(b_to_relay, r.pos)
	testing.expect(t, session_input(relay_from_b, hello) && !relay_from_b.ready)
	append(&relay_from_b.calls_held, "SENTL") // what is to be said to it once it is let in
	// b brings the roster, and storage answers "not yet" within the step that takes it.
	miss_once = relay.slow
	relay.node.host.adopted = proc(_: rawptr) {
		if miss_once != nil {
			slow_miss(miss_once)
			miss_once = nil
		}
	}
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..r2)
	frame_end(&f, at)
	_ = session_input(relay_from_b, f[:])
	testing.expect(t, miss_once == nil, "the step that took the roster was not undone")
	_ = node_retry(&relay.node)
	said := string(relay_from_b.out[relay_from_b.sent:])
	testing.expectf(t, relay_from_b.ready && strings.contains(said, "SENTL"), "what was to be said on b's being let in was lost with the step undone (ready %v)", relay_from_b.ready)
}
