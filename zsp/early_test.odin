#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private = "file")
outbox_holds :: proc(x: ^Sim_Node, row: Id) -> bool {
	_, ok := tree_get(&x.node, x.node.outbox, {row[0], row[1], 0, 0, 0})
	return ok
}

@(test)
an_early_frame_holds_back_only_itself :: proc(t: ^testing.T) {
	state := seeded(9801)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 1, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	l := s.links[0]
	b.node.now = s.now + SKEW_MS + 60 * 1000
	early := node_id(&b.node, 2)
	testing.expect(t, node_write(&b.node, {{early, PLACE, .Place, node_stamp_row(&b.node, early), bound_place(2, 1)}, {early, DATA, .Value, node_stamp_row(&b.node, early), transmute([]byte)string("early")}}))
	pass_all(&s)
	testing.expect_value(t, len(bound_held(a, early)), 0)
	b.node.now = s.now
	b.node.mine = s.now << 16
	b.node.ahead_row = {}
	later := node_id(&b.node, 2)
	testing.expect(t, node_write(&b.node, {{later, PLACE, .Place, node_stamp_row(&b.node, later), bound_place(2, 2)}, {later, DATA, .Value, node_stamp_row(&b.node, later), transmute([]byte)string("later")}}))
	home := node_id(&b.node, 1)
	testing.expect(t, node_write(&b.node, {{home, DATA, .Value, node_stamp_row(&b.node, home), transmute([]byte)string("home")}}))
	pass_all(&s)
	testing.expect_value(t, l.a.fault, Fault.None)
	testing.expect_value(t, l.b.fault, Fault.None)
	testing.expect_value(t, len(bound_held(a, early)), 0)
	testing.expect_value(t, len(bound_held(a, later)), 2)
	testing.expect_value(t, len(bound_held(a, home)), 1)
	testing.expect(t, outbox_holds(b, early))
	for x in s.nodes {
		x.node.now = s.now + 2 * 60 * 1000
	}
	pass_all(&s)
	testing.expect_value(t, l.a.fault, Fault.None)
	testing.expect_value(t, l.b.fault, Fault.None)
	testing.expect_value(t, len(bound_held(a, early)), 2)
	testing.expect(t, !outbox_holds(b, early))
	testing.expect(t, !outbox_holds(b, later))
	testing.expect(t, !outbox_holds(b, home))
	sim_check(&s)
}

@(test)
an_early_frame_is_judged_once_per_clock_step :: proc(t: ^testing.T) {
	state := seeded(9802)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b.node.now = s.now + SKEW_MS + 60 * 1000
	cells := make([dynamic]Cell, context.temp_allocator)
	rows := 40
	for i in 0 ..< rows {
		row := node_id(&b.node, 2)
		append(&cells, Cell{row, PLACE, .Place, node_stamp_row(&b.node, row), bound_place(2, u64(i + 1))})
		for j in 0 ..< 4 {
			append(&cells, Cell{row, DATA + Slot(j), .Value, node_stamp_row(&b.node, row), transmute([]byte)string("v")})
		}
	}
	testing.expect(t, node_write(&b.node, cells[:]))
	b.node.now = s.now
	timely_work = {}
	pass_all(&s, rounds = 40)
	testing.expect_value(t, timely_work.judged, 1)
	testing.expect_value(t, timely_work.cells, len(cells))
	testing.expect_value(t, timely_work.tops, rows)
	testing.expect_value(t, len(bound_held(a, cells[0].row)), 0)
	for x in s.nodes {
		x.node.now = s.now + 2 * 60 * 1000
	}
	pass_all(&s)
	testing.expect_value(t, timely_work.judged, 2)
	testing.expect_value(t, len(bound_held(a, cells[0].row)), 5)
	testing.expect_value(t, s.links[0].a.fault, Fault.None)
	testing.expect_value(t, s.links[0].b.fault, Fault.None)
}

@(private = "file")
pass_link :: proc(s: ^Sim, at: int, rounds := 6) {
	l := s.links[at]
	for _ in 0 ..< rounds {
		for pair in ([][2]^Session{{l.a, l.b}, {l.b, l.a}}) {
			out := session_output(pair[0])
			copied := make([]byte, len(out), context.temp_allocator)
			copy(copied, out)
			session_sent(pair[0], len(out))
			session_input(pair[1], copied)
		}
		for x in s.nodes {
			node_sync(&x.node)
		}
	}
}

@(test)
an_early_own_commit_is_sent_in_a_frame_of_its_own :: proc(t: ^testing.T) {
	state := seeded(9803)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 1, 0)
	sim_link(&s, 2, 1)
	sim_settle(&s)
	before := node_id(&c.node, 1)
	testing.expect(t, node_write(&c.node, {{before, DATA, .Value, node_stamp_row(&c.node, before), transmute([]byte)string("before")}}))
	pass_link(&s, 1)
	testing.expect_value(t, len(bound_held(b, before)), 1)
	b.node.now = s.now + SKEW_MS + 60 * 1000
	early := node_id(&b.node, 2)
	testing.expect(t, node_write(&b.node, {{early, PLACE, .Place, node_stamp_row(&b.node, early), bound_place(2, 1)}, {early, DATA, .Value, node_stamp_row(&b.node, early), transmute([]byte)string("early")}}))
	b.node.now = s.now
	after := node_id(&c.node, 1)
	testing.expect(t, node_write(&c.node, {{after, DATA, .Value, node_stamp_row(&c.node, after), transmute([]byte)string("after")}}))
	pass_link(&s, 1)
	testing.expect_value(t, len(bound_held(b, after)), 1)
	testing.expect_value(t, len(bound_held(a, before)), 0)
	pass_link(&s, 0)
	l := s.links[0]
	testing.expect_value(t, l.a.fault, Fault.None)
	testing.expect_value(t, l.b.fault, Fault.None)
	testing.expect_value(t, len(bound_held(a, early)), 0)
	testing.expect_value(t, len(bound_held(a, before)), 1)
	testing.expect_value(t, len(bound_held(a, after)), 1)
	for x in s.nodes {
		x.node.now = s.now + 2 * 60 * 1000
	}
	sim_settle(&s)
	testing.expect_value(t, len(bound_held(a, early)), 2)
}

@(test)
an_early_own_row_is_sent_apart_when_rows_are_compared :: proc(t: ^testing.T) {
	state := seeded(9804)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 2, 1)
	sim_settle(&s)
	rows := make([dynamic]Id, context.temp_allocator)
	for i in 0 ..< 6 {
		row := node_id(&c.node, 1)
		append(&rows, row)
		testing.expect(t, node_write(&c.node, {{row, PLACE, .Place, node_stamp_row(&c.node, row), bound_place(1, u64(10 + i))}, {row, DATA, .Value, node_stamp_row(&c.node, row), transmute([]byte)string("carried")}}))
		if i == 2 {
			b.node.now = s.now + SKEW_MS + 60 * 1000
			early := node_id(&b.node, 2)
			append(&rows, early)
			testing.expect(t, node_write(&b.node, {{early, PLACE, .Place, node_stamp_row(&b.node, early), bound_place(2, 1)}, {early, DATA, .Value, node_stamp_row(&b.node, early), transmute([]byte)string("early")}}))
			b.node.now = s.now
		}
	}
	sim_settle(&s)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	l := s.links[1]
	testing.expect_value(t, l.a.fault, Fault.None)
	testing.expect_value(t, l.b.fault, Fault.None)
	for row, i in rows {
		testing.expect_value(t, len(bound_held(a, row)), 0 if i == 3 else 2)
	}
	for x in s.nodes {
		x.node.now = s.now + 2 * 60 * 1000
	}
	sim_settle(&s)
	testing.expect_value(t, len(bound_held(a, rows[3])), 2)
}

@(test)
what_is_set_aside_and_what_waits_unread_keep_to_one_cap :: proc(t: ^testing.T) {
	state := seeded(9805)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	b := s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	l := s.links[0]
	b.node.now = s.now + SKEW_MS + 60 * 1000
	row := node_id(&b.node, 2)
	value := make([]byte, 32 << 10, context.temp_allocator)
	testing.expect(t, node_write(&b.node, {{row, PLACE, .Place, node_stamp_row(&b.node, row), bound_place(2, 1)}, {row, DATA, .Value, node_stamp_row(&b.node, row), value}}))
	b.node.now = s.now
	out := session_output(l.b)
	cells: []byte
	seq: u64
	r := Reader{buf = out}
	for r.pos < len(r.buf) {
		n := int(read_varint(&r))
		frame := r.buf[r.pos:][:n]
		r.pos += n
		if Message(frame[0]) == .Cells {
			f := Reader{buf = frame[1:]}
			seq = read_varint(&f)
			cells = f.buf[f.pos:]
		}
	}
	testing.expect(t, len(cells) > len(value))
	stream: [dynamic]byte
	defer delete(stream)
	for len(stream) < 3 * MAX_STALLED {
		seq += 1
		head := make([dynamic]byte, context.temp_allocator)
		write_varint(&head, seq)
		write_varint(&stream, u64(1 + len(head) + len(cells)))
		append(&stream, byte(Message.Cells))
		append(&stream, ..head[:])
		append(&stream, ..cells)
	}
	most, sent, aside, stalled := 0, 0, 0, false
	for piece in ([]int{1, MAX_STALLED / 2 + len(cells) / 2}) {
		session_input(l.a, stream[sent:][:piece])
		sent += piece
		testing.expect(t, len(l.a.input) > 0 && !l.a.early && !l.a.closing)
		aside = max(aside, l.a.early_bytes)
		most = max(most, l.a.early_bytes + cap(l.a.input))
	}
	for !l.a.closing && sent < len(stream) {
		piece := min(64 << 10, len(stream) - sent)
		session_input(l.a, stream[sent:][:piece])
		sent += piece
		aside = max(aside, l.a.early_bytes)
		stalled ||= l.a.early && !l.a.closing
		most = max(most, l.a.early_bytes + cap(l.a.input))
	}
	testing.expect(t, stalled, "a full session leaves an early Cells where it is")
	testing.expectf(t, aside > MAX_STALLED / 2, "only %d was set aside", aside)
	testing.expect_value(t, l.a.fault, Fault.Failed)
	testing.expectf(t, most <= MAX_STALLED, "a session held %d set aside and unread, past %d", most, MAX_STALLED)
}
