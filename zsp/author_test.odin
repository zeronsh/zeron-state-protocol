#+build !js
package zsp

import "core:math/rand"
import "core:strings"
import "core:testing"

// A local client that is told who wrote what.
@(private)
Reader_Client :: struct {
	s:       ^Session,
	authors: map[u32]string, // subjects, owned
	devices: map[u32]Key32,
	by:      map[Id]u32, // who wrote what is in slot 16
	body:    map[Id]string,
	refused: [dynamic]u64, // Cells Acks said were not taken, by their sequence
	seq:     u64, // of the last Cells it sent
	acked:   u64, // all up to which an Ack said was durable, or refused
	rights:  map[Scope]Rights, // as the latest Roster said
}

@(private)
reader_open :: proc(x: ^Sim_Node, credential: string, authors := true) -> (c: Reader_Client) {
	c.s = session_open(&x.node, .Open, false)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Hello)
	append(&w, VERSION, u8(Hello_Flags{authors = authors}))
	resize(&w, len(w) + 32)
	write_varint(&w, 0)
	write_bytes(&w, transmute([]byte)credential)
	frame_end(&w, at)
	session_input(c.s, w[:])
	return
}

@(private)
reader_close :: proc(c: ^Reader_Client) {
	session_close(c.s)
	for _, a in c.authors {
		delete(a)
	}
	for _, b in c.body {
		delete(b)
	}
	delete(c.authors)
	delete(c.devices)
	delete(c.by)
	delete(c.body)
	delete(c.refused)
	delete(c.rights)
	c^ = {}
}

@(private)
reader_hear :: proc(t: ^testing.T, c: ^Reader_Client) {
	out := session_output(c.s)
	r := Reader{buf = out}
	for r.pos < len(out) {
		frame := read_bytes(&r)
		f := Reader{buf = frame[1:]}
		#partial switch Message(frame[0]) {
		case .Roster:
			clear(&c.rights)
			_ = read_u64(&f)
			for f.pos < len(f.buf) && !f.bad {
				scope := Scope(read_varint(&f))
				c.rights[scope] = transmute(Rights)(read_u8(&f) & ~u8(SAYS_WHOSE))
				_ = read_key32(&f)
			}
			testing.expect(t, read_done(&f))
		case .Author:
			number := u32(read_varint(&f))
			c.devices[number] = read_key32(&f)
			if old, had := c.authors[number]; had {
				delete(old)
			}
			c.authors[number] = strings.clone(string(read_bytes(&f)))
			testing.expect(t, read_done(&f))
		case .Ack:
			c.acked = read_varint(&f)
			for f.pos < len(f.buf) && !f.bad {
				seq := read_varint(&f)
				testing.expectf(t, seq <= c.acked, "an Ack up to %v named %v", c.acked, seq)
				append(&c.refused, seq)
			}
			testing.expect(t, read_done(&f))
		case .Cells:
			_ = read_varint(&f)
			row: Id
			for f.pos < len(f.buf) {
				tag := f.buf[f.pos]
				f.buf[f.pos] &= ~u8(0x40)
				cell, ok := read_cell(&f, row)
				testing.expect(t, ok)
				row = cell.row
				if cell.slot == 16 {
					if old, had := c.body[row]; had {
						delete(old)
					}
					c.body[row] = strings.clone(string(cell.body))
					delete_key(&c.by, row)
				}
				if tag & 0x40 != 0 {
					number := u32(read_varint(&f))
					testing.expect(t, number in c.authors)
					if cell.slot == 16 {
						c.by[row] = number
					}
				}
			}
		}
	}
	session_sent(c.s, len(out))
}

@(private)
reader_write :: proc(x: ^Sim_Node, c: ^Reader_Client, scope: Scope, text: string, again: Id = {}) -> Id {
	x.node.now += 1000
	row := again if again != {} else node_id(&x.node, scope)
	body: [24]byte
	list := list_tag(keyring_scope(&x.keys, scope), "a")
	put_u64(body[:], list[0])
	put_u64(body[8:], list[1])
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Cells)
	c.seq += 1
	write_varint(&w, c.seq)
	place := Cell{row, 1, .Place, node_stamp(&x.node), body[:]}
	value := Cell{row, 16, .Value, node_stamp(&x.node), transmute([]byte)text}
	write_cell(&w, &place, false)
	write_cell(&w, &value, true)
	frame_end(&w, at)
	session_input(c.s, w[:])
	return row
}

@(private)
reader_watch :: proc(c: ^Reader_Client, id: u64, scope: Scope) {
	sim_watch(c.s, id, scope_lo(scope), scope_hi(scope), 0, {data = true})
}

// Who wrote something is whom the writer's host said it was for, if the space says to believe it; whoever the roster
// has the device belong to, if it does not; and nobody's to say where everyone writes with one key.
@(test)
authors_are_who_they_are :: proc(t: ^testing.T) {
	state := seeded(31)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	HOME :: Scope(1) // its key is everyone's
	SHOWN :: Scope(2) // signed; the first two write
	a, b, e := s.nodes[0], s.nodes[1], s.nodes[2]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	change :: proc(t: ^testing.T, s: ^Sim, f: proc(s: ^Sim, d: ^Draft)) {
		x := s.nodes[0]
		x.node.now = sim_now(s, x)
		d := draft_from(&x.node.roster, max(x.node.clock, x.node.now << 16))
		d.random = sim_random
		f(s, &d)
		bytes, ok := roster_sign(&x.keys, s.root, &d)
		defer delete(bytes)
		testing.expect(t, ok && node_adopt(&x.node, bytes))
		sim_settle(s)
	}
	subject :: proc(d: ^Draft, device: Key32, name: string) {
		for &m in d.members {
			if m.device == device {
				m.subject = transmute([]byte)name
			}
		}
	}
	change(t, &s, proc(s: ^Sim, d: ^Draft) {
		subject(d, s.nodes[0].keys.device, "ann")
		subject(d, s.nodes[1].keys.device, "server")
	})
	me, other := reader_open(a, "as ann"), reader_open(e, "let me in")
	plain := reader_open(e, "let me in", authors = false)
	gate := reader_open(b, "as zoe")
	defer reader_close(&me)
	defer reader_close(&other)
	defer reader_close(&plain)
	for c in ([]^Reader_Client{&other, &plain}) {
		reader_watch(c, 1, HOME)
		reader_watch(c, 2, SHOWN)
	}
	hear :: proc(t: ^testing.T, s: ^Sim, all: ..^Reader_Client) {
		for _ in 0 ..< 3 {
			sim_settle(s)
			for c in all {
				reader_hear(t, c)
			}
		}
	}
	hear(t, &s, &me, &other, &plain, &gate)
	testing.expect(t, me.authors[0] == "ann" && me.devices[0] == a.keys.device)
	testing.expect_value(t, gate.authors[0], "zoe")
	// And it is told so: it may not write, or call, where it would be believed about for whom, as it would not be.
	testing.expectf(t, .Write not_in gate.rights[SHOWN] && .Call not_in gate.rights[SHOWN] && .Call not_in gate.rights[HOME], "told it may %v, %v", gate.rights[SHOWN], gate.rights[HOME])
	testing.expectf(t, .Write in gate.rights[HOME] && .Read in gate.rights[SHOWN], "told it may %v, %v", gate.rights[SHOWN], gate.rights[HOME])
	testing.expectf(t, .Write in me.rights[SHOWN], "its own told it may %v", me.rights[SHOWN])

	// One's own device says so without a word.
	first := reader_write(a, &me, SHOWN, "mine")
	open := reader_write(a, &me, HOME, "anyone's")
	hear(t, &s, &me, &other, &plain)
	testing.expect_value(t, other.authors[other.by[first]], "ann")
	testing.expect(t, other.devices[other.by[first]] == a.keys.device)
	testing.expect(t, open not_in other.by && other.body[open] == "anyone's")
	testing.expect(t, plain.body[first] == "mine" && len(plain.by) == 0 && len(plain.authors) == 0)

	// A device that may not vouch writes for nobody else, whatever its host says, nor in their name: what it says is
	// refused, and said to be, in one scope; its session goes on, and so does what it writes in another.
	not_yet := reader_write(b, &gate, SHOWN, "not yet")
	hear(t, &s, &gate)
	testing.expect(t, not_yet != {} && !gate.s.closing && len(gate.refused) == 1 && gate.refused[0] == gate.seq)
	forged: Id
	{
		b.node.now += 1000
		forged = node_id(&b.node, SHOWN)
		body: [24]byte
		list := list_tag(keyring_scope(&b.keys, SHOWN), "a")
		put_u64(body[:], list[0])
		put_u64(body[8:], list[1])
		testing.expect(t, node_write(&b.node, {{forged, 1, .Place, node_stamp(&b.node), body[:]}, {forged, 16, .Value, node_stamp(&b.node), transmute([]byte)string("as if")}}, transmute([]byte)string("ann")))
		longest := Cell{forged, 18, .Value, node_stamp(&b.node), make([]byte, MAX_OPEN, context.temp_allocator)}
		testing.expect(t, cell_seal(&b.keys, &b.node.roster, &longest, 0, make([]byte, MAX_AS, context.temp_allocator)) && len(longest.body) <= MAX_CELL)
		testing.expect(t, !node_write(&b.node, {{forged, 17, .Value, node_stamp(&b.node), nil}}, make([]byte, MAX_AS + 1, context.temp_allocator)))
	}
	// Where nobody is told, it is nobody's business.
	fine := reader_write(b, &gate, HOME, "anyone's too")
	hear(t, &s, &other, &gate)
	testing.expect_value(t, other.authors[other.by[forged]], "server")
	testing.expect(t, other.body[fine] == "anyone's too" && !gate.s.closing)
	testing.expect(t, not_yet not_in other.body, "what was refused was written")

	// It is let.
	change(t, &s, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, SHOWN, {.Write, .Vouch})
	})
	zoe := reader_write(b, &gate, SHOWN, "hello")
	max := reader_open(b, "as max")
	hear(t, &s, &max)
	his := reader_write(b, &max, SHOWN, "hello too")
	hear(t, &s, &me, &other, &gate, &max)
	testing.expect_value(t, other.authors[other.by[zoe]], "zoe")
	testing.expect_value(t, other.authors[other.by[his]], "max")
	testing.expectf(t, .Write in gate.rights[SHOWN], "let, and told it may %v", gate.rights[SHOWN])
	testing.expect(t, other.devices[other.by[zoe]] == b.keys.device)
	// Whom one may take the word of, one may take the word of whenever it was given: it could say now what it did then.
	testing.expect_value(t, other.authors[other.by[forged]], "ann")
	again := reader_open(e, "let me in")
	reader_watch(&again, 1, SHOWN)
	hear(t, &s, &again)
	testing.expect_value(t, again.authors[again.by[forged]], "ann")

	// A device is said to be somebody else's, and all who were told are told.
	change(t, &s, proc(s: ^Sim, d: ^Draft) {
		subject(d, s.nodes[0].keys.device, "ann smith")
	})
	hear(t, &s, &other, &me)
	testing.expect_value(t, other.authors[other.by[first]], "ann smith")
	testing.expect_value(t, me.authors[0], "ann") // whom its host says

	// It may no longer vouch. Attribution falls back to its own subject until Vouch is granted again; content stays intact.
	change(t, &s, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, SHOWN, {.Write})
	})
	reader_close(&again)
	again = reader_open(e, "let me in")
	reader_watch(&again, 1, SHOWN)
	hear(t, &s, &again, &other)
	testing.expect_value(t, again.authors[again.by[zoe]], "server")
	testing.expect_value(t, other.authors[other.by[zoe]], "server")
	hear(t, &s, &gate)
	testing.expectf(t, .Write not_in gate.rights[SHOWN], "no longer, and told it may %v", gate.rights[SHOWN])
	_ = reader_write(b, &gate, SHOWN, "no more") // as one would that had not heard
	hear(t, &s, &gate)
	testing.expect(t, !gate.s.closing && gate.refused[len(gate.refused) - 1] == gate.seq)
	// Neither a backdated bundle nor a later one is attributed to another while Vouch is revoked.
	{
		m := roster_member(&e.node.roster, b.keys.device)
		until: u64
		for g in m.grants {
			until = g.until if g.until > until else until
		}
		testing.expect(t, until > 0)
		c := Cell{zoe, 16, .Bundle, {until + 5, 1}, make([]byte, 20, context.temp_allocator)}
		put_u32(c.body, 1)
		for before in 0 ..< 2 {
			put_u64(c.body[4:], until + 1 - u64(before))
			no, _ := author_index(&b.keys, &e.node.roster)
			_, subject, vouched, _ := cell_author(&e.node.roster, &c, {u32(no) + 1, transmute([]byte)string("zoe")})
			testing.expect(t, !vouched && string(subject) == "server")
		}
	}
	// Under a new key it stays intact (attributed to server while Vouch is revoked), and re-granting Vouch restores it.
	change(t, &s, proc(s: ^Sim, d: ^Draft) {
		d.scopes[1].rotate = true
	})
	reader_close(&again)
	again = reader_open(e, "let me in")
	reader_watch(&again, 1, SHOWN)
	hear(t, &s, &again)
	testing.expect(t, again.authors[again.by[his]] == "server" && again.body[his] == "hello too")
	change(t, &s, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, SHOWN, {.Write, .Vouch})
	})
	hear(t, &s, &again)
	testing.expect(t, again.authors[again.by[his]] == "max" && again.authors[again.by[zoe]] == "zoe")
	reader_close(&again)
	reader_close(&gate)
	reader_close(&max)
}

// And who calls is whom its host says, by the same rule.
@(test)
callers_are_who_they_are :: proc(t: ^testing.T) {
	for relayed in 0 ..< 2 {
		state := seeded(u64(33 + relayed))
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
		defer sim_destroy(&s)
		a, b := s.nodes[0], s.nodes[1]
		if relayed == 1 {
			sim_link(&s, 0, 2)
			sim_link(&s, 1, 2)
		} else {
			sim_link(&s, 0, 1)
		}
		sim_settle(&s)
		grant :: proc(t: ^testing.T, s: ^Sim, rights: Rights) {
			x := s.nodes[0]
			x.node.now = sim_now(s, x) + 1
			d := draft_from(&x.node.roster, max(x.node.clock, x.node.now << 16))
			d.random = sim_random
			draft_grant(&d, x.keys.device, x.keys.signer, 1, rights)
			for &m in d.members {
				if m.device == x.keys.device {
					m.subject = transmute([]byte)string("gateway")
				}
			}
			bytes, ok := roster_sign(&x.keys, s.root, &d)
			defer delete(bytes)
			testing.expect(t, ok && node_adopt(&x.node, bytes))
			sim_settle(s)
		}
		grant(t, &s, {.Write, .Call})
		cb := Caller{s = sim_client(&s, b)}
		defer caller_destroy(&cb)
		caller_serve(&cb, 1, "echo")
		settle(&s, &cb)
		call :: proc(s: ^Sim, x: ^Sim_Node, credential: string, to: Key32, cb: ^Caller, id: u64) -> (who: string, fault: Maybe(Call_Fault)) {
			c := reader_open(x, credential)
			ca := Caller{s = c.s}
			ca.claim = transmute([]byte)string("the president")
			defer caller_destroy(&ca)
			defer delete(c.authors)
			settle(s, &ca)
			calls := len(cb.calls)
			caller_call(&ca, id, to, 1, "echo", "hi")
			settle(s, &ca, cb)
			if len(ca.faults) > 0 {
				fault = ca.faults[0]
			}
			who = strings.clone(cb.who, context.temp_allocator) if len(cb.calls) > calls else "nobody"
			session_close(c.s)
			return
		}
		// It may say nothing but whose it is, and claims are for nothing.
		who, fault := call(&s, a, "let me in", b.keys.device, &cb, 1)
		testing.expect(t, who == "gateway" && fault == nil)
		who, fault = call(&s, a, "as gateway", b.keys.device, &cb, 2)
		testing.expect(t, who == "gateway" && fault == nil)
		who, fault = call(&s, a, "as zoe", b.keys.device, &cb, 3)
		testing.expect(t, who == "nobody" && fault == Call_Fault.Denied)
		if relayed == 0 {
			// One that lies of itself.
			calls := len(cb.calls)
			for p in a.node.sessions {
				if p.ready && p.role == .Peer && p.peer == b.keys.device {
					call_put(&p.out, p, 1 << 20, b.keys.device, 1, "echo", transmute([]byte)string("zoe"), transmute([]byte)string("hi"))
				}
			}
			settle(&s, &cb)
			testing.expect(t, len(cb.calls) == calls + 1 && cb.who == "gateway")
		}
		grant(t, &s, {.Write, .Call, .Vouch})
		who, fault = call(&s, a, "as zoe", b.keys.device, &cb, 4)
		testing.expectf(t, who == "zoe" && fault == nil, "%v %v", who, fault)
		// And on the one device.
		ours := Caller{s = sim_client(&s, a)}
		caller_serve(&ours, 1, "echo")
		settle(&s, &ours)
		who, fault = call(&s, a, "as zoe", a.keys.device, &ours, 5)
		testing.expectf(t, who == "zoe" && fault == nil, "%v %v", who, fault)
		session_close(ours.s)
		caller_destroy(&ours)
		session_close(cb.s)
	}
}

// A local client's right to write in one scope ends as it writes there and in another: what it said in that scope, as it
// crossed the new roster, is refused, and named in the Ack; the session goes on, and what it wrote in the other is taken.
// Neither it nor anything else it wrote is refused for good.
@(test)
a_scope_written_in_no_longer_refuses_only_that :: proc(t: ^testing.T) {
	state := seeded(37)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	HOME :: Scope(1)
	SHOWN :: Scope(2) // the first two write
	a, b := s.nodes[0], s.nodes[1]
	for i in 0 ..< 2 {
		sim_link(&s, i, 2)
	}
	sim_settle(&s)
	writer, other := reader_open(b, "let me in"), reader_open(a, "let me in")
	defer reader_close(&writer)
	defer reader_close(&other)
	reader_watch(&other, 1, HOME)
	reader_watch(&other, 2, SHOWN)
	for _ in 0 ..< 3 {
		sim_settle(&s)
		reader_hear(t, &writer)
		reader_hear(t, &other)
	}
	// b may no longer write in SHOWN, and has heard so before what its client wrote there comes.
	{
		a.node.now = sim_now(&s, a)
		d := draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
		d.random = sim_random
		draft_grant(&d, b.keys.device, b.keys.signer, SHOWN, {.Read})
		bytes, ok := roster_sign(&a.keys, s.root, &d)
		defer delete(bytes)
		testing.expect(t, ok && node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes))
	}
	shown := reader_write(b, &writer, SHOWN, "too late")
	late := writer.seq
	testing.expectf(t, !writer.s.closing && writer.s.fault == .None, "a write where it may no longer refused the client: %v", writer.s.fault)
	home := reader_write(b, &writer, HOME, "in time")
	for _ in 0 ..< 3 {
		sim_settle(&s)
		reader_hear(t, &writer)
		reader_hear(t, &other)
	}
	testing.expect(t, !writer.s.closing, "and ended it after")
	testing.expectf(t, len(writer.refused) == 1 && writer.refused[0] == late && writer.acked == writer.seq, "refused %v", writer.refused[:])
	testing.expect(t, other.body[home] == "in time", "what it wrote where it may was not taken")
	testing.expect(t, shown not_in other.body, "what it wrote where it may not was")
}

// A local client writes a row, its right to write there ends, and it writes the row again, all under one Ack: what was
// taken before the right ended is durable, and the Ack says so; only what came after is named, by its sequence, as refused.
// Named by its rows, both would be, and what was done said never to be.
@(test)
a_row_written_across_the_end_of_a_right_refuses_only_what_came_after :: proc(t: ^testing.T) {
	state := seeded(41)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	SHOWN :: Scope(2) // the first two write
	a, b := s.nodes[0], s.nodes[1]
	for i in 0 ..< 2 {
		sim_link(&s, i, 2)
	}
	sim_settle(&s)
	writer, mine := reader_open(b, "let me in"), reader_open(b, "let me in")
	defer reader_close(&writer)
	defer reader_close(&mine)
	reader_watch(&mine, 1, SHOWN)
	for _ in 0 ..< 3 {
		sim_settle(&s)
		reader_hear(t, &writer)
		reader_hear(t, &mine)
	}
	row := reader_write(b, &writer, SHOWN, "in time")
	taken := writer.seq
	reader_hear(t, &mine)
	testing.expectf(t, mine.body[row] == "in time", "what was written was not taken: %q", mine.body[row])
	{
		a.node.now = sim_now(&s, a)
		d := draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
		d.random = sim_random
		draft_grant(&d, b.keys.device, b.keys.signer, SHOWN, {.Read})
		bytes, ok := roster_sign(&a.keys, s.root, &d)
		defer delete(bytes)
		testing.expect(t, ok && node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes))
	}
	_ = reader_write(b, &writer, SHOWN, "too late", again = row)
	late := writer.seq
	testing.expect(t, writer.acked < taken, "acknowledged before the second came: not one Ack")
	for _ in 0 ..< 3 {
		sim_settle(&s)
		reader_hear(t, &writer)
		reader_hear(t, &mine)
	}
	testing.expect(t, !writer.s.closing)
	testing.expectf(t, writer.acked == late && len(writer.refused) == 1 && writer.refused[0] == late, "acknowledged %v, refused %v of %v, %v", writer.acked, writer.refused[:], taken, late)
}

// Vouch's `as` is UTF-8 on write: invalid sequences (like 616cff or 616cfe) are refused at session_accept and
// node_write, while legacy sealed cells carrying non-UTF-8 `as` still open via cell_open as opaque bytes and
// survive re-sealing and bundling unchanged.
@(test)
vouch_refuses_invalid_utf8_as :: proc(t: ^testing.T) {
	state := seeded(47)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	SHOWN :: Scope(2)
	a, b := s.nodes[0], s.nodes[1]
	// Grant b Write and Vouch in SHOWN.
	{
		a.node.now = sim_now(&s, a)
		d := draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
		d.random = sim_random
		draft_grant(&d, b.keys.device, b.keys.signer, SHOWN, {.Write, .Vouch})
		bytes, ok := roster_sign(&a.keys, s.root, &d)
		defer delete(bytes)
		testing.expect(t, ok && node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	bad_as := []byte{0x61, 0x6c, 0xff}
	bad_str := string(bad_as)
	good_as := []byte{0x61, 0x6c, 0xef, 0xbf, 0xbd} // "al\uFFFD"

	// 1. session_accept refuses invalid UTF-8 `as`.
	bad_s := session_open(&b.node, .Open, false)
	defer session_close(bad_s)
	session_accept(bad_s, {{SHOWN, {.Read, .Write, .Call}, 0}}, bad_str)
	testing.expect_value(t, bad_s.fault, Fault.Denied)

	// 2. node_write refuses invalid UTF-8 `as`.
	row := node_id(&b.node, SHOWN)
	body: [24]byte
	list := list_tag(keyring_scope(&b.keys, SHOWN), "a")
	put_u64(body[:], list[0])
	put_u64(body[8:], list[1])
	testing.expect(t, !node_write(&b.node, {{row, 16, .Value, node_stamp(&b.node), transmute([]byte)string("hi")}}, bad_as))

	// 3. A legacy sealed+signed cell carrying non-UTF-8 `as` still opens cleanly, preserving its raw bytes.
	forge_as :: proc(k: ^Keyring, r: ^Roster, c: Cell, as_bytes: []byte) -> (out: Cell, ok: bool) {
		out = c
		scope := row_scope(c.row)
		keys := keyring_scope(k, scope)
		author := author_index(k, r) or_return
		iv := aead_nonce(c.stamp, c.slot, u8(c.kind))
		w := make([dynamic]byte, context.temp_allocator)
		write_varint(&w, author)
		plain := make([dynamic]byte, context.temp_allocator)
		write_bytes(&plain, as_bytes)
		append(&plain, ..c.body)
		seal_append(&w, keys, &iv, cell_bind(&out), plain[:], 0)
		sign_append(&w, k, cell_signed(&out, w[:])) or_return
		out.body = w[:]
		return out, true
	}
	for bad in ([][]byte{{0x61, 0x6c, 0xff}, {0x61, 0x6c, 0xfe}}) {
		raw := Cell{row, 16, .Value, node_stamp(&b.node), transmute([]byte)string("legacy")}
		forged, ok := forge_as(&b.keys, &b.node.roster, raw, bad)
		testing.expect(t, ok)
		testing.expect(t, cell_authentic(&a.node.roster, &forged))
		opened := forged
		by: By
		testing.expectf(t, cell_open(&a.keys, &a.node.roster, &opened, &by), "cell_open refused legacy non-UTF-8 as %x", bad)
		testing.expect(t, string(by.as) == string(bad))
		testing.expect_value(t, string(opened.body), "legacy")
	}

	// Valid UTF-8 `as` ("al\uFFFD") opens and writes cleanly.
	raw_ok := Cell{row, 16, .Value, node_stamp(&b.node), transmute([]byte)string("ok")}
	sealed_ok, ok := forge_as(&b.keys, &b.node.roster, raw_ok, good_as)
	testing.expect(t, ok)
	by: By
	testing.expect(t, cell_open(&a.keys, &a.node.roster, &sealed_ok, &by))
	testing.expect_value(t, string(by.as), "al\uFFFD")
}

// A legacy cell whose `as` is not valid UTF-8 must not be dropped on epoch rotation (re-seal) and must still be
// bundled by text_tidy with its `as` bytes preserved unchanged.
@(test)
legacy_non_utf8_as_survives_reseal_and_tidy :: proc(t: ^testing.T) {
	state := seeded(48)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	SHOWN :: Scope(2)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	// Grant b Write+Vouch and c Read+Write in SHOWN (epoch 1).
	{
		a.node.now = sim_now(&s, a)
		d := draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
		d.random = sim_random
		draft_grant(&d, b.keys.device, b.keys.signer, SHOWN, {.Write, .Vouch})
		draft_grant(&d, c.keys.device, c.keys.signer, SHOWN, {.Write})
		bytes, ok := roster_sign(&a.keys, s.root, &d)
		defer delete(bytes)
		testing.expect(t, ok && node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes) && node_adopt(&c.node, bytes))
	}

	forge_as :: proc(k: ^Keyring, r: ^Roster, cell: Cell, as_bytes: []byte) -> (out: Cell, ok: bool) {
		out = cell
		scope := row_scope(cell.row)
		keys := keyring_scope(k, scope)
		author := author_index(k, r) or_return
		iv := aead_nonce(cell.stamp, cell.slot, u8(cell.kind))
		w := make([dynamic]byte, context.temp_allocator)
		write_varint(&w, author)
		plain := make([dynamic]byte, context.temp_allocator)
		write_bytes(&plain, as_bytes)
		append(&plain, ..cell.body)
		seal_append(&w, keys, &iv, cell_bind(&out), plain[:], 0)
		sign_append(&w, k, cell_signed(&out, w[:])) or_return
		out.body = w[:]
		return out, true
	}

	legacy_as := []byte{0x61, 0x6c, 0xff}

	// 1. Two competing rotations of SHOWN to epoch 2 (different random epoch-2 keys): b holds a legacy cell sealed
	// under the losing epoch-2 key with non-UTF-8 `as`, then adopts the higher-serial roster, forcing sweep_step
	// to re-seal the cell under the winning epoch-2 key.
	a.node.now = sim_now(&s, a)
	base_t := max(a.node.clock, a.node.now << 16)
	d1 := draft_from(&a.node.roster, base_t)
	d1.random = sim_random
	draft_revoke(&d1, c.keys.device, SHOWN)
	r_losing, ok1 := roster_sign(&a.keys, s.root, &d1)
	defer delete(r_losing)
	d2 := draft_from(&a.node.roster, base_t)
	d2.random = sim_random
	draft_revoke(&d2, c.keys.device, SHOWN)
	r_winning, ok2 := roster_sign(&a.keys, s.root, &d2)
	defer delete(r_winning)
	testing.expect(t, ok1 && ok2)
	p1, pok1 := roster_parse(r_losing, s.space)
	p2, pok2 := roster_parse(r_winning, s.space)
	defer roster_destroy(&p1)
	defer roster_destroy(&p2)
	testing.expect(t, pok1 && pok2)
	if p1.serial > p2.serial {
		r_losing, r_winning = r_winning, r_losing
	}
	testing.expect(t, node_adopt(&b.node, r_losing))

	row := node_id(&b.node, SHOWN)
	place_body: [24]byte
	list := list_tag(keyring_scope(&b.keys, SHOWN), "a")
	put_u64(place_body[:], list[0])
	put_u64(place_body[8:], list[1])
	put_u64(place_body[16:], 1)
	p_cell, pok := forge_as(&b.keys, &b.node.roster, Cell{row, PLACE, .Place, node_stamp(&b.node), place_body[:]}, legacy_as)
	v_cell, vok := forge_as(&b.keys, &b.node.roster, Cell{row, 16, .Value, node_stamp(&b.node), transmute([]byte)string("legacy-val")}, legacy_as)
	testing.expect(t, pok && vok)
	node_commit(&b.node, {p_cell, v_cell}, nil)

	// Adopting the winning epoch-2 roster forces sweep_step to re-seal both cells under the new epoch-2 key.
	testing.expect(t, node_adopt(&b.node, r_winning))
	testing.expect_value(t, roster_scope(&b.node.roster, SHOWN).epoch, u32(2))

	found_val := false
	scan := row_scan(&b.node.store, row, 16, 16)
	for got in row_next(&b.node.store, &scan) {
		got := got
		testing.expect(t, cell_lawful(&b.node.roster, &got))
		by: By
		testing.expect(t, cell_open(&b.keys, &b.node.roster, &got, &by))
		testing.expect(t, string(by.as) == string(legacy_as))
		testing.expect_value(t, string(got.body), "legacy-val")
		found_val = true
	}
	testing.expect(t, found_val, "legacy non-UTF-8 cell was dropped during epoch rotation re-seal")

	// 2. text_tidy must bundle LOOSE legacy pieces carrying non-UTF-8 `as` and preserve `as` on the resulting bundle.
	txt: Text
	defer text_destroy(&txt)
	last_piece: Cell
	for i in 0 ..< LOOSE {
		st := node_stamp(&b.node)
		st.salt = 0 if i == LOOSE - 1 else u64(i + 1) // ensure last piece triggers tidy's modulo gate
		text_insert(&txt, text_len(&txt), transmute([]byte)string("a"), u64(i + 1))
		body, _ := text_close(&txt, st)
		sealed, sok := forge_as(&b.keys, &b.node.roster, Cell{row, 17, .Piece, st, body}, legacy_as)
		testing.expect(t, sok)
		node_commit(&b.node, {sealed}, nil)
		last_piece = sealed
	}
	text_tidy(&b.node, last_piece, legacy_as)

	found_bundle := false
	scan2 := row_scan(&b.node.store, row, 17, 17)
	for got in row_next(&b.node.store, &scan2) {
		got := got
		if got.kind != .Bundle {
			continue
		}
		by: By
		testing.expect(t, cell_open(&b.keys, &b.node.roster, &got, &by))
		testing.expect(t, string(by.as) == string(legacy_as))
		found_bundle = true
	}
	testing.expect(t, found_bundle, "text_tidy skipped bundling legacy non-UTF-8 pieces")
}


