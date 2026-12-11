#+build !js
package zsp

import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
Adopt_Ask :: struct {
	x:      ^Sim_Node,
	token:  u64,
	roster: []byte,
	keys:   []byte,
}

@(private = "file", thread_local)
asks: [dynamic]Adopt_Ask

@(private = "file")
saves_later :: proc(x: ^Sim_Node) {
	x.node.host.save = proc(data: rawptr, token: u64, roster, keys: []byte) -> Save {
		append(&asks, Adopt_Ask{(^Sim_Node)(data), token, slice.clone(roster), slice.clone(keys)})
		return .Asked
	}
}

@(private = "file")
asked :: proc(x: ^Sim_Node) -> (n: int) {
	for a in asks {
		n += int(a.x == x)
	}
	return
}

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

@(private = "file")
with_scope :: proc(s: ^Sim, d: ^Draft) {
	scope := draft_scope(d)
	for x in s.nodes[1:] {
		if !x.relay {
			draft_grant(d, x.keys.device, x.keys.signer, scope, {.Write})
		}
	}
}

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
			flags := read_u8(&f)
			_ = read_take(&f, 32)
			if flags & FLOORED != 0 {
				_ = read_u64(&f)
			}
			if !f.bad {
				append(&scopes, scope)
			}
		}
	}
	return
}

@(private = "file")
said :: proc(ui: ^Session) -> []byte {
	out := slice.clone(session_output(ui), context.temp_allocator)
	session_sent(ui, len(out))
	return out
}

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
	sim_link(&s, 2, 1)
	c_to_b, b_from_c := s.links[1].a, s.links[1].b
	for turn := 0; piece > 0 && !b_from_c.closing; turn += 1 {
		test_rounds(t, turn, 100_000, "the pieces never all pass")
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
	testing.expect(t, node_adopt(&a.node, r2))
	a_to_c := s.links[0].a
	testing.expect(t, a.node.staged != nil && a_to_c.narrowed)
	id := node_id(&a.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	testing.expect(t, node_write(&a.node, {{id, PLACE, .Place, node_stamp(&a.node), place[:]}}))
	sim_settle(&s)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a peer the roster taken revokes was sent what was written meanwhile")
	before := len(a_to_c.out)
	l := Live{row = id, slot = DATA, piece = 7, stamp = node_stamp(&a.node), body = transmute([]byte)string("typed")}
	_ = send_live(a_to_c, &l, true)
	testing.expect(t, len(a_to_c.out) == before, "live text was made for a peer the roster taken revokes")
	may := len(session_queued(a_to_c))
	at := frame_begin(&a_to_c.out, .Presence)
	frame_end(&a_to_c.out, at)
	testing.expect(t, len(session_queued(a_to_c)) == may && len(session_output(a_to_c)) == may, "what was made for a narrowed peer after the roster was taken would go before it was kept")
	answer(a)
	testing.expect(t, a_to_c.fault == .Denied && a_to_c.closing, "the revoked peer was not let go of once the roster was kept")
	_ = session_input(s.links[0].b, session_output(a_to_c))
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a peer the roster revokes was sent what was written while it was being kept")
}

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
	sim_link(&s, 1, 2)
	sim_settle(&s)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	b_to_relay := s.links[0].a
	testing.expect(t, b.node.staged != nil && b.node.roster.serial == 0)
	testing.expectf(t, b_to_relay.fault == .None && !b_to_relay.closing, "b turned its relay away while keeping its first roster: %v", b_to_relay.fault)
	answer(b)
	sim_settle(&s)
	testing.expect(t, b_to_relay.ready && node_member(&b.node), "b was not admitted once it kept its first roster")
}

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
	r3 := next_roster(&s, with_scope)
	testing.expect(t, node_adopt(&a.node, r3) && node_adopt(&b.node, r3))
	testing.expect_value(t, asked(b), 2)
	answer(b)
	testing.expect(t, b.node.roster.serial == kept && b.node.staged != nil, "b went by a roster that the newer stood in for")
	answer(b)
	testing.expect(t, b.node.roster.serial == a.node.roster.serial && b.node.staged == nil, "b did not go by the newer once kept")
	testing.expect(t, keyring_scope(&b.keys, a.node.roster.scopes[len(a.node.roster.scopes) - 1].id) != nil, "b lacks the newer's keys")
	testing.expect(t, node_adopt(&a.node, next_roster(&s, with_scope)))
	sim_settle(&s)
	b_to_a := s.links[0].b
	answer(b, ok = false)
	testing.expect(t, b.node.failed, "a roster that could not be kept did not fail the node")
	testing.expect(t, session_output(b_to_a) == nil, "a failed node said more")
}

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
				b = 7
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
	testing.expect(t, node_adopt(&b.node, next_roster(&s, with_scope)))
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
	sim_settle(&s)
	testing.expect(t, relay.node.staged != nil && session_held(s.links[0].b))
	testing.expect(t, !node_retry(&relay.node), "a relay said held sessions wait for storage")
	answer(relay)
	sim_settle(&s)
	testing.expect(t, relay.node.staged == nil && relay.node.roster.serial == a.node.roster.serial)
}

@(private = "file", thread_local)
miss_at_switch: ^Slow_Disk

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
	for _ in 0 ..< 200 {
		sim_write(&s, a)
	}
	sim_settle(&s)
	relay.slow.all = true
	testing.expect(t, node_sync(&relay.node) && store_checkpoint(&relay.node.store))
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
	relay.slow.all = true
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
	sim_link(&s, 2, 0)
	sim_settle(&s)
	a_from_c := s.links[0].b
	testing.expect(t, a_from_c.narrowed && !a_from_c.ready, "a let in by the roster before one the roster taken narrows")
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a peer that greeted meanwhile was given what it may no longer read")
	answer(a)
	sim_settle(&s)
	testing.expect(t, a_from_c.ready, "the one that waited was not let in once the roster was kept")
	testing.expect(t, row_places(&c.node.store, id).count == 0, "it was given what it may no longer read")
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
	faults: [dynamic][]byte,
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

@(test)
adopt_what_ends_a_held_call_is_held_too :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer told_reset()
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
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write, .Call})
	})))
	answer(a)
	sim_settle(&s)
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
	_ = place_row(t, a, 2)
	r3 := next_roster(&s, with_scope)
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..r3)
	frame_end(&f, at)
	testing.expect(t, session_input(a_from_b, f[:]))
	sim_settle(&s)
	serial, _ := roster_claims(r3, s.space)
	testing.expectf(t, c.node.roster.serial == serial, "a narrowed peer was not passed the newer roster at once: it holds %x, not %x", c.node.roster.serial, serial)
	answer(a)
	answer(a)
}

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
	session_show(a_to_c, id)
	answer(a)
	testing.expectf(t, a_to_c.fault == .Failed, "a narrowed session given what it may no longer read was not ended: %v", a_to_c.fault)
	_ = session_input(s.links[0].b, session_output(a_to_c))
	testing.expect(t, row_places(&c.node.store, id).count == 0, "what was made for a narrowed session meanwhile went once the roster was kept")
}

@(test)
adopt_call_to_a_narrowed_peer_waits :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer told_reset()
	defer sim_destroy(&s)
	defer asks_reset()
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	hears(c)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[2].keys.device, 2)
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
	append(&a_to_c.tasks, Task{kind = .Row, row = id})
	sim_settle(&s)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a row of a scope the roster taken takes from a peer went to it")
	answer(a)
	sim_settle(&s)
	testing.expectf(t, a_to_c.fault == .None, "a narrowed peer owed rows was ended at the switch: %v", a_to_c.fault)
	testing.expect(t, row_places(&c.node.store, id).count == 0, "a row of a scope the roster kept takes from a peer went to it")
}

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
	emit_row(a_to_c, id)
	testing.expect(t, a_to_c.cells.start != 0)
	answer(a)
	testing.expectf(t, a_to_c.fault == .Failed, "a narrowed session given cells meanwhile, in a frame not closed, was not ended: %v", a_to_c.fault)
	_ = session_input(s.links[0].b, session_queued(a_to_c))
	testing.expect(t, row_places(&c.node.store, id).count == 0, "cells gathered for a narrowed session meanwhile went once the roster was kept")
}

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
	pass(c_from_a, a_to_c)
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
		draft_revoke(d, x.keys.device, 2)
	}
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
	told_reset()
	hears(b)
	ui := sim_client(&s, a)
	_ = said(ui)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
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
		draft_grant(d, r.keys.device, r.keys.signer, 2, {})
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
	scopes:  [dynamic]Scope,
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
	draft_revoke(d, s.nodes[1].keys.device, 2)
}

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
	reentrant.x = node_call_method(&a.node, c.keys.device, 1, "x", nil)
	reentrant.y = node_call_method(&a.node, b.keys.device, 1, "y", nil)
	sim_settle(&s)
	saves_later(a)
	testing.expect(t, node_adopt(&a.node, next_roster(&s, narrow_b_in_2)))
	reentrant.to = c.keys.device
	a.node.host.flow = proc(data: rawptr, call: u64, kind: Flow, _: []byte) {
		x := (^Sim_Node)(data)
		if call == reentrant.y && kind == .Fault {
			reentrant.faults += 1
			node_flow(&x.node, reentrant.x, .Cancel)
			node_flow(&x.node, reentrant.y, .Data, transmute([]byte)string("after"))
			reentrant.z = node_call_method(&x.node, reentrant.to, 1, "z", nil)
		}
	}
	node_flow(&a.node, reentrant.y, .Data, make([]byte, CALL_WINDOW + 1, context.temp_allocator))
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
	testing.expect(t, node_adopt(&a.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
	})))
	testing.expect(t, s.links[0].a.narrowed)
	ui1, ui2 := sim_client(&s, a), sim_client(&s, a)
	_, _ = said(ui1), said(ui2)
	local_call(t, ui1, 1, b.keys.device, 2)
	local_call(t, ui2, 1, b.keys.device, 1)
	session_close(ui1)
	session_close(ui2)
	answer(a)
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
	node_flow(&a.node, call, .Cancel)
	testing.expect(t, len(a.node.calls) == 1 && a.node.calls[0].ending)
	sim_cut(&s, 0)
	testing.expect_value(t, reentrant.faults, 0)
	testing.expect(t, len(a.node.calls) == 0, "a call ending, its kept end lost, was left")
	answer(a)
}

@(private = "file", thread_local)
asked_faults: int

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
		draft_revoke(d, s.nodes[1].keys.device, 1)
	})))
	node_flow(&a.node, call, .Data, make([]byte, CALL_WINDOW + 1, context.temp_allocator))
	testing.expect_value(t, asked_faults, 1)
	answer(a)
	sim_settle(&s)
	testing.expect_value(t, asked_faults, 1)
}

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
	local_call(t, ui, 1, a.keys.device, 1)
	testing.expect_value(t, len(c.node.calls), 1)
	saves_later(c)
	testing.expect(t, node_adopt(&c.node, next_roster(&s, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 1, {.Write})
	})))
	session_close(ui)
	sim_cut(&s, 0)
	testing.expect(t, len(c.node.calls) == 0, "a call both of whose ends were lost was left")
	answer(c)
}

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
	relay.slow.all = true
	relay_from_b := s.links[1].b
	testing.expect(t, relay_from_b.ready)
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
	testing.expectf(t, relay_from_b.fault == .Denied && relay_from_b.closing && !relay_from_b.ready, "a peer the roster revokes was let in once the step that judged it was undone: %v, ready %v", relay_from_b.fault, relay_from_b.ready)
	saves_later(relay)
	defer asks_reset()
	testing.expect(t, node_adopt(&s.nodes[0].node, r2))
	testing.expect(t, node_adopt(&relay.node, next_roster(&s, with_scope)) && relay.node.staged != nil)
	_ = node_retry(&relay.node)
	testing.expectf(t, relay_from_b.fault == .Denied && relay_from_b.closing && !relay_from_b.ready, "a peer the roster revokes is let in once its frame is taken again: %v, ready %v", relay_from_b.fault, relay_from_b.ready)
	answer(relay)
}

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

@(test)
adopt_judged_whole_where_undone_watch :: proc(t: ^testing.T) {
	state := seeded(79)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	defer sim_destroy(&s)
	relay_from_b := undone_with(t, &s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device, 1)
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

@(test)
adopt_judged_whole_where_undone_interest :: proc(t: ^testing.T) {
	state := seeded(80)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Slow
	sim_init(t, &s, full = 3, partial = 1, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, p, relay := s.nodes[0], s.nodes[3], s.nodes[4]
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
	append(&relay_from_b.calls_held, "SENTL")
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

@(test)
adopt_narrowed_device_echoes_its_relay :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	defer asks_reset()
	b := m.s.nodes[1]
	saves_later(b)
	r2 := next_roster(&m.s, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device)
	})
	testing.expect(t, node_adopt(&b.node, r2))
	testing.expect(t, b.node.staged != nil && m.from_b.narrowed)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Mark)
	write_u64(&w, 7)
	frame_end(&w, at)
	testing.expect(t, session_input(m.from_b, w[:]))
	answer(b)
	testing.expectf(t, m.from_b.fault != .Failed, "a Mark echoed while the device kept a roster failed its session with its relay")
}
