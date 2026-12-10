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
