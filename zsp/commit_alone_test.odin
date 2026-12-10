#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private = "file")
SEEN :: List{1 << 32 | 3, 77}
@(private = "file")
SIGNED :: List{2 << 32 | 3, 77}
@(private = "file")
SIGNED_AWAY :: List{2 << 32 | 4, 77}
@(private = "file")
UNSEEN :: List{1 << 32 | 4, 77}

@(private = "file")
place_at :: proc(list: List, order: u64) -> []byte {
	b := make([]byte, 24, context.temp_allocator)
	put_u64(b[:], list[0])
	put_u64(b[8:], list[1])
	put_u64(b[16:], order)
	return b
}

@(private = "file")
bytes_of :: proc(n: int, tag: byte) -> []byte {
	b := make([]byte, n, context.temp_allocator)
	for &x, i in b {
		x = tag + byte(i % 7)
	}
	return b
}

@(private = "file")
Viewer :: struct {
	s:       Sim,
	x:       ^Sim_Node,
	ui:      ^Session,
	commits: [dynamic][dynamic]Key,
	first:   map[Key]int,
	sent:    map[Key]int,
	frames:  int,
	said:    u64,
}

@(private = "file")
viewer_write :: proc(z: ^Viewer, cells: []Cell) {
	z.s.now += 7
	z.x.node.now = sim_now(&z.s, z.x)
	keys: [dynamic]Key
	for &c in cells {
		c.stamp = node_stamp(&z.x.node)
		append(&keys, cell_key(c.row, c.slot, c.kind, c.stamp))
	}
	testing.expect(z.s.t, node_write(&z.x.node, cells))
	append(&z.commits, keys)
}

@(private = "file")
viewer_shown :: proc(z: ^Viewer) {
	for {
		out := session_output(z.ui)
		if len(out) == 0 {
			return
		}
		for at := 0; at < len(out); {
			r := Reader{buf = out[at:]}
			n := int(read_varint(&r))
			f := out[at:][:r.pos + n]
			at += r.pos + n
			rd := Reader{buf = f}
			_ = read_varint(&rd)
			if Message(read_u8(&rd)) != .Cells {
				continue
			}
			z.frames += 1
			_ = read_varint(&rd)
			row: Id
			for rd.pos < len(rd.buf) && !rd.bad {
				tag := read_u8(&rd)
				if tag & 0x80 == 0 {
					row = read_pair(&rd, Id)
				}
				slot := Slot(read_u8(&rd))
				stamp := read_stamp(&rd)
				_ = read_bytes(&rd)
				if tag & 0x40 != 0 {
					_ = read_varint(&rd)
				}
				k := cell_key(row, slot, Kind(tag & 0x3f), stamp)
				if k not_in z.first {
					z.first[k] = z.frames
				}
				if z.first[k] == z.frames {
					z.sent[k] += 1
				}
			}
		}
		session_sent(z.ui, len(out))
	}
}

@(private = "file")
viewer_split :: proc(z: ^Viewer, from: int, to := max(int)) -> (n: int) {
	for c in z.commits[from:min(to, len(z.commits))] {
		at := -1
		for k in c {
			if f, ok := z.first[k]; ok {
				if at == -1 {
					at = f
				} else if at != f {
					n += 1
					break
				}
			}
		}
	}
	return
}

@(private = "file")
viewer_destroy :: proc(z: ^Viewer) {
	for c in z.commits {
		delete(c)
	}
	delete(z.commits)
	delete(z.first)
	delete(z.sent)
	sim_destroy(&z.s)
}

@(private = "file")
viewer_init :: proc(t: ^testing.T, z: ^Viewer, list := SEEN) {
	sim_init(t, &z.s, 1, 0, 0, 256)
	z.x = z.s.nodes[0]
	z.ui = session_open(&z.x.node, .Open, false)
	hello: [dynamic]byte
	defer delete(hello)
	at := frame_begin(&hello, .Hello)
	append(&hello, VERSION, 0)
	zero: Key32
	append(&hello, ..zero[:])
	write_varint(&hello, 0)
	write_bytes(&hello, transmute([]byte)string("let me in"))
	frame_end(&hello, at)
	testing.expect(t, session_input(z.ui, hello[:]))
	sim_watch(z.ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	viewer_shown(z)
}

@(test)
a_row_come_into_view_brings_what_was_written_while_away :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	X, R, Y := node_id(&z.x.node, 1), node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(&z, {{X, PLACE, .Place, {}, place_at(SEEN, 1)}, {X, DATA, .Value, {}, bytes_of(10, 0)}})
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(&z, {{Y, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_shown(&z)
	z.frames = 0
	clear(&z.first)
	from := len(z.commits)
	viewer_write(&z, {{Y, DATA, .Value, {}, bytes_of(12 << 10, 1)}})
	viewer_write(&z, {{X, DATA, .Value, {}, bytes_of(10, 1)}})
	viewer_write(&z, {{R, DATA + 1, .Value, {}, bytes_of(118 << 10, 1)}})
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 3)}, {X, DATA, .Value, {}, bytes_of(10, 2)}})
	viewer_shown(&z)
	testing.expectf(t, viewer_split(&z, from) == 0, "the client was sent %d commits in part, in %d frames", viewer_split(&z, from), z.frames)
	testing.expectf(t, z.first[z.commits[from + 2][0]] == z.first[z.commits[from + 3][0]], "R's value written out of view came in frame %d, and the place that brought R into view in frame %d", z.first[z.commits[from + 2][0]], z.first[z.commits[from + 3][0]])
}

@(test)
a_commit_sent_alone_keeps_a_row_moved_away_and_back :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	R, H := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	B: [3]Id
	for &b in B {
		b = node_id(&z.x.node, 1)
	}
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 1)}, {R, DATA, .Value, {}, bytes_of(10, 0)}})
	viewer_write(&z, {{H, PLACE, .Place, {}, place_at(SEEN, 2)}, {H, DATA, .Value, {}, bytes_of(10, 0)}})
	for b, i in B {
		viewer_write(&z, {{b, PLACE, .Place, {}, place_at(SEEN, u64(3 + i))}, {b, DATA, .Value, {}, bytes_of(10, 0)}})
	}
	viewer_shown(&z)
	z.frames = 0
	clear(&z.first)
	from := len(z.commits)
	viewer_write(&z, {{H, DATA, .Value, {}, bytes_of(10, 1)}, {R, DATA, .Value, {}, bytes_of(17 << 10, 1)}, {B[0], DATA, .Value, {}, bytes_of(36 << 10, 1)}})
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(UNSEEN, 1)}, {B[1], DATA, .Value, {}, bytes_of(36 << 10, 1)}})
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 1)}, {H, DATA, .Value, {}, bytes_of(10, 2)}, {B[2], DATA, .Value, {}, bytes_of(36 << 10, 1)}})
	viewer_shown(&z)
	c := z.commits[from]
	testing.expectf(t, z.first[c[1]] == z.first[c[2]], "the first commit's cell in R came in frame %d and its cell in B0 in frame %d, of %d", z.first[c[1]], z.first[c[2]], z.frames)
}

@(private = "file")
pass_both :: proc(l: Sim_Link) {
	for _ in 0 ..< 100 {
		moved := false
		if out := session_output(l.a); len(out) > 0 {
			c := make([]byte, len(out), context.temp_allocator)
			copy(c, out)
			session_sent(l.a, len(out))
			assert(session_input(l.b, c))
			moved = true
		}
		if back := session_output(l.b); len(back) > 0 {
			c := make([]byte, len(back), context.temp_allocator)
			copy(c, back)
			session_sent(l.b, len(back))
			assert(session_input(l.a, c))
			moved = true
		}
		if !moved {
			return
		}
	}
}

@(test)
changes_go_ahead_of_rows_owed :: proc(t: ^testing.T) {
	state := seeded(9)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 256)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	to_relay, to_b: Sim_Link
	for l in s.links {
		if s.nodes[l.an] == a {
			to_relay = l
		}
		if s.nodes[l.an] == b {
			to_b = l
		}
	}
	write :: proc(s: ^Sim, x: ^Sim_Node, cells: []Cell) -> (keys: [dynamic]Key) {
		s.now += 7
		x.node.now = sim_now(s, x)
		keys = make([dynamic]Key, context.temp_allocator)
		for &c in cells {
			c.stamp = node_stamp(&x.node)
			append(&keys, cell_key(c.row, c.slot, c.kind, c.stamp))
		}
		testing.expect(s.t, node_write(&x.node, cells))
		return
	}
	hot := node_id(&a.node, 1)
	_ = write(&s, a, {{hot, PLACE, .Place, {}, place_at(SEEN, 0)}, {hot, DATA, .Value, {}, bytes_of(10, 0)}})
	big: [20]Id
	for &row, i in big {
		row = node_id(&a.node, 1)
		_ = write(&s, a, {{row, PLACE, .Place, {}, place_at(SEEN, u64(1 + i))}, {row, DATA, .Value, {}, bytes_of(30 << 10, byte(i))}})
	}
	sim_settle(&s)
	sim_settle(&s)
	testing.expect(t, window_held(to_b.b))
	for row in big {
		push_row(to_b.b, row, false)
	}
	to_b.b.window.size = 128 << 10
	wire := make([dynamic]byte, context.temp_allocator)
	all := make([dynamic]byte, context.temp_allocator)
	for {
		out := session_output(to_b.b)
		if len(out) == 0 {
			break
		}
		append(&wire, ..out)
		append(&all, ..out)
		session_sent(to_b.b, len(out))
	}
	testing.expectf(t, !window_open(to_b.b), "window open with %d in flight", window_in_flight(to_b.b))
	hot_keys: [dynamic]Key
	for round in 1 ..= 5 {
		k := write(&s, a, {{hot, DATA, .Value, {}, bytes_of(8 << 10, byte(round))}})
		append(&hot_keys, k[0])
		pass_both(to_relay)
	}
	defer delete(hot_keys)
	pass_both(to_relay)
	for _ in 0 ..< 1000 {
		if len(wire) == 0 {
			break
		}
		n := min(len(wire), 8 << 10)
		chunk := make([]byte, n, context.temp_allocator)
		copy(chunk, wire[:n])
		remove_range(&wire, 0, n)
		assert(session_input(to_b.a, chunk))
		if back := session_output(to_b.a); len(back) > 0 {
			c := make([]byte, len(back), context.temp_allocator)
			copy(c, back)
			session_sent(to_b.a, len(back))
			assert(session_input(to_b.b, c))
		}
		to_b.b.window.size = 128 << 10
		for {
			more := session_output(to_b.b)
			if len(more) == 0 {
				break
			}
			append(&wire, ..more)
			append(&all, ..more)
			session_sent(to_b.b, len(more))
		}
	}
	first_hot, last_big, frames := -1, -1, 0
	for at := 0; at < len(all); {
		r := Reader{buf = all[at:]}
		n := int(read_varint(&r))
		f := all[at:][:r.pos + n]
		at += r.pos + n
		rd := Reader{buf = f}
		_ = read_varint(&rd)
		if Message(read_u8(&rd)) != .Cells {
			continue
		}
		frames += 1
		_ = read_varint(&rd)
		row: Id
		for rd.pos < len(rd.buf) && !rd.bad {
			tag := read_u8(&rd)
			if tag & 0x80 == 0 {
				row = read_pair(&rd, Id)
			}
			slot := Slot(read_u8(&rd))
			stamp := read_stamp(&rd)
			_ = read_bytes(&rd)
			k := cell_key(row, slot, Kind(tag & 0x3f), stamp)
			for h in hot_keys {
				if h == k && first_hot == -1 {
					first_hot = frames
				}
			}
			for x in big {
				if x == row {
					last_big = frames
				}
			}
		}
	}
	testing.expectf(t, first_hot != -1 && first_hot < last_big, "five commits on a hot row first went out in Cells frame %d, after the last owed row in frame %d, of %d", first_hot, last_big, frames)
}

@(test)
a_commit_goes_with_the_one_that_overwrote_it_and_no_further :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	R, B := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	C: [3]Id
	for &c in C {
		c = node_id(&z.x.node, 1)
	}
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 1)}, {R, DATA, .Value, {}, bytes_of(10, 0)}})
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 2)}, {B, DATA, .Value, {}, bytes_of(10, 0)}})
	for c, i in C {
		viewer_write(&z, {{c, PLACE, .Place, {}, place_at(SEEN, u64(3 + i))}, {c, DATA, .Value, {}, bytes_of(10, 0)}})
	}
	viewer_shown(&z)
	z.frames = 0
	clear(&z.first)
	from := len(z.commits)
	viewer_write(&z, {{R, DATA, .Value, {}, bytes_of(10, 1)}, {B, DATA, .Value, {}, bytes_of(17 << 10, 1)}})
	viewer_write(&z, {{R, DATA, .Value, {}, bytes_of(10, 2)}})
	for c in C {
		viewer_write(&z, {{c, DATA, .Value, {}, bytes_of(36 << 10, 1)}})
	}
	viewer_write(&z, {{R, DATA + 1, .Value, {}, bytes_of(10, 3)}})
	viewer_shown(&z)
	b, r, tail := z.commits[from][1], z.commits[from + 1][0], z.commits[len(z.commits) - 1][0]
	testing.expectf(t, z.first[b] != 0 && z.first[b] == z.first[r], "a commit whose cell in R a later one overwrote came in frame %d, and what overwrote it in frame %d", z.first[b], z.first[r])
	testing.expectf(t, z.first[tail] > z.first[b], "the last commit on R came in frame %d, with the commit it never had to go with, in frame %d", z.first[tail], z.first[b])
	testing.expectf(t, viewer_split(&z, from) == 0, "%d commits were sent in part", viewer_split(&z, from))
}

@(private = "file")
place_of :: proc(list: List, order: u64, more: int) -> []byte {
	b := make([]byte, 24 + more, context.temp_allocator)
	copy(b, place_at(list, order))
	return b
}

@(private = "file")
moved_at_the_limit :: proc(t: ^testing.T, gone: int) -> (z: ^Viewer, c: []Key, moved: Key) {
	z = new(Viewer)
	viewer_init(t, z)
	R, Q, S := node_id(&z.x.node, 1), node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(z, {{R, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(z, {{Q, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_write(z, {{S, PLACE, .Place, {}, place_at(SEEN, 3)}})
	viewer_shown(z)
	z.frames = 0
	clear(&z.first)
	viewer_write(z, {{S, DATA, .Value, {}, bytes_of(8 << 10, 1)}})
	seal :: 20
	cells := make([dynamic]Cell, context.temp_allocator)
	append(&cells, Cell{R, PLACE, .Place, {}, place_at(SEEN, 4)}, Cell{R, DATA, .Value, {}, bytes_of(gone, 2)}, Cell{R, DATA + 1, .Value, {}, bytes_of(4 << 10, 2)})
	left := MAX_COMMIT - (1 << 10) - RECORD_EMPTY
	for x in cells {
		left -= record_cost(len(x.body) + seal)
	}
	for slot := DATA; left > record_cost(seal); slot += 1 {
		n := min(left - record_cost(seal), MAX_OPEN)
		append(&cells, Cell{Q, slot, .Value, {}, bytes_of(n, 3)})
		left -= record_cost(n + seal)
	}
	viewer_write(z, cells[:])
	viewer_write(z, {{R, PLACE, .Place, {}, place_of(SEEN, 6, 4 << 10)}, {R, DATA, .Value, {}, bytes_of(10, 4)}})
	viewer_shown(z)
	n := len(z.commits)
	c = z.commits[n - 2][:]
	moved = z.commits[n - 1][0]
	return
}

@(test)
a_commit_sent_alone_brings_the_place_a_row_was_moved_to :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z, c, moved := moved_at_the_limit(t, 8 << 10)
	defer free(z)
	defer viewer_destroy(z)
	testing.expectf(t, viewer_split(z, len(z.commits) - 2, len(z.commits) - 1) == 0, "the commit that brought R into view was sent in part, in %d frames", z.frames)
	testing.expectf(t, z.first[c[2]] != 0 && z.first[moved] == z.first[c[2]], "the place a later commit moved R to came in frame %d, and the commit that brought R into view in frame %d", z.first[moved], z.first[c[2]])
}

@(test)
a_place_that_outgrew_a_full_commit_goes_ahead_of_it :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z, c, moved := moved_at_the_limit(t, 1 << 10)
	defer free(z)
	defer viewer_destroy(z)
	testing.expectf(t, viewer_split(z, len(z.commits) - 2, len(z.commits) - 1) == 0, "the commit that brought R into view was sent in part, in %d frames", z.frames)
	testing.expectf(t, z.first[moved] != 0 && z.first[moved] < z.first[c[2]], "the place a later commit moved R to came in frame %d, and the commit that brought R into view in frame %d", z.first[moved], z.first[c[2]])
}

@(test)
a_commit_sent_alone_keeps_cells_a_sweep_sealed_again :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	R, O, X := node_id(&z.x.node, 1), node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(&z, {{X, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_shown(&z)
	since := z.x.node.clock + 1
	viewer_write(&z, {{O, PLACE, .Place, {}, place_at(UNSEEN, 3)}, {O, DATA, .Value, {}, bytes_of(10, 1)}})
	viewer_shown(&z)
	z.frames = 0
	clear(&z.first)
	from := len(z.commits)
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 4)}, {R, DATA, .Value, {}, bytes_of(10, 1)}, {O, PLACE, .Place, {}, place_at(SEEN, 5)}, {X, DATA, .Value, {}, bytes_of(10, 1)}})
	for i in 0 ..< 3 {
		viewer_write(&z, {{R, DATA + 1, .Value, {}, bytes_of(36 << 10, byte(i))}})
	}
	viewer_rotate(&z, since)
	r := &z.x.node.events
	again := 0
	for i in r.first ..< r.next {
		it := &r.items[i % u64(len(r.items))]
		testing.expectf(t, it.size > 0, "event %d has no size", i)
		again += 1 if it.again else 0
	}
	testing.expectf(t, again >= 4, "the sweep sealed again %d cells", again)
	viewer_shown(&z)
	testing.expectf(t, viewer_split(&z, from) == 0, "%d commits were sent in part, in %d frames", viewer_split(&z, from), z.frames)
	older := z.commits[from - 1][1]
	testing.expectf(t, z.first[older] != 0 && z.first[older] <= z.first[z.commits[from][0]], "O's cell written before the commit that brought O into view came in frame %d, and the commit in frame %d", z.first[older], z.first[z.commits[from][0]])
}

@(private = "file")
viewer_rotate :: proc(z: ^Viewer, since: u64) {
	d := draft_from(&z.x.node.roster, since)
	d.random = sim_random
	for &scope in d.scopes {
		scope.rotate ||= scope.id == 1
	}
	bytes, ok := roster_sign(&z.x.keys, z.s.root, &d)
	defer delete(bytes)
	testing.expect(z.s.t, ok && node_adopt(&z.x.node, bytes))
}

@(private = "file")
viewer_says :: proc(z: ^Viewer, cells: []Cell) {
	z.s.now += 7
	z.x.node.now = sim_now(&z.s, z.x)
	z.said += 1
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Cells)
	write_varint(&w, z.said)
	keys: [dynamic]Key
	for &c, i in cells {
		c.stamp = node_stamp(&z.x.node)
		write_cell(&w, &c, i > 0 && cells[i - 1].row == c.row)
		append(&keys, cell_key(c.row, c.slot, c.kind, c.stamp))
	}
	frame_end(&w, at)
	testing.expect(z.s.t, session_input(z.ui, w[:]))
	append(&z.commits, keys)
}

@(private = "file")
viewer_hold :: proc(z: ^Viewer) {
	W := node_id(&z.x.node, 1)
	viewer_write(z, {{W, PLACE, .Place, {}, place_at(SEEN, 99)}, {W, DATA, .Value, {}, bytes_of(OUT_HIGH + (4 << 10), 7)}})
}

@(private = "file")
viewer_from :: proc(z: ^Viewer) -> int {
	z.frames = 0
	clear(&z.first)
	return len(z.commits)
}

@(test)
a_row_sealed_again_is_grouped_only_to_its_last_write :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	R, B := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	E: [3]Id
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 2)}})
	for &e, i in E {
		e = node_id(&z.x.node, 1)
		viewer_write(&z, {{e, PLACE, .Place, {}, place_at(SEEN, u64(3 + i))}})
	}
	viewer_shown(&z)
	since := z.x.node.clock + 1
	from := viewer_from(&z)
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 9)}, {B, DATA, .Value, {}, bytes_of(17 << 10, 1)}})
	viewer_write(&z, {{R, DATA, .Value, {}, bytes_of(10, 1)}})
	for e in E {
		viewer_write(&z, {{e, DATA, .Value, {}, bytes_of(36 << 10, 1)}})
	}
	viewer_rotate(&z, since)
	viewer_shown(&z)
	c, d := z.commits[from][0], z.commits[from + 1][0]
	testing.expectf(t, z.first[c] != 0 && z.first[c] == z.first[d], "the commit that brought R into view came in frame %d, and the last that wrote in R in frame %d", z.first[c], z.first[d])
}

@(test)
a_value_overwritten_within_the_group_takes_in_nothing_more :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	Q, A, B := node_id(&z.x.node, 1), node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	E: [3]Id
	viewer_write(&z, {{Q, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(&z, {{A, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 3)}})
	for &e, i in E {
		e = node_id(&z.x.node, 1)
		viewer_write(&z, {{e, PLACE, .Place, {}, place_at(SEEN, u64(4 + i))}})
	}
	viewer_shown(&z)
	since := z.x.node.clock + 1
	viewer_hold(&z)
	from := viewer_from(&z)
	viewer_write(&z, {{Q, PLACE, .Place, {}, place_at(SEEN, 9)}, {A, DATA, .Value, {}, bytes_of(10, 1)}, {B, DATA, .Value, {}, bytes_of(17 << 10, 1)}})
	viewer_write(&z, {{A, DATA, .Value, {}, bytes_of(10, 2)}})
	viewer_write(&z, {{Q, DATA, .Value, {}, bytes_of(10, 1)}})
	for e in E {
		viewer_write(&z, {{e, DATA, .Value, {}, bytes_of(36 << 10, 1)}})
	}
	viewer_rotate(&z, since)
	viewer_write(&z, {{A, DATA + 1, .Value, {}, bytes_of(10, 3)}})
	viewer_shown(&z)
	c, d, f := z.commits[from][0], z.commits[from + 1][0], z.commits[len(z.commits) - 1][0]
	testing.expectf(t, z.first[c] != 0 && z.first[c] == z.first[d], "the commit came in frame %d, and the one that overwrote its cell in A in frame %d", z.first[c], z.first[d])
	testing.expectf(t, z.first[f] > z.first[c], "a later commit that wrote another cell in A came in frame %d, with the commit in frame %d", z.first[f], z.first[c])
}

@(test)
a_cell_overwritten_again_past_the_group_takes_that_in_too :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	Q, A, B := node_id(&z.x.node, 1), node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(&z, {{Q, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(&z, {{A, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 3)}})
	viewer_shown(&z)
	viewer_hold(&z)
	from := viewer_from(&z)
	viewer_write(&z, {{Q, PLACE, .Place, {}, place_at(SEEN, 9)}, {A, DATA, .Value, {}, bytes_of(10, 1)}, {B, DATA, .Value, {}, bytes_of(17 << 10, 1)}})
	viewer_says(&z, {{A, DATA, .Value, {}, bytes_of(10, 2)}})
	viewer_write(&z, {{Q, DATA, .Value, {}, bytes_of(10, 1)}})
	viewer_write(&z, {{A, DATA, .Value, {}, bytes_of(10, 3)}})
	viewer_shown(&z)
	c, g := z.commits[from][0], z.commits[from + 3][0]
	testing.expectf(t, z.first[c] != 0 && z.first[c] == z.first[g], "the commit came in frame %d, and the first past its group to overwrite its cell in A again in frame %d", z.first[c], z.first[g])
}

@(test)
a_piece_a_later_bundle_took_in_brings_the_bundle :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	A, B := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(&z, {{A, PLACE, .Place, {}, place_at(SEEN, 1)}})
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_shown(&z)
	from := viewer_from(&z)
	viewer_write(&z, {{A, DATA, .Piece, {}, transmute([]byte)string("typed")}, {B, DATA, .Value, {}, bytes_of(17 << 10, 1)}})
	k := z.commits[from][0]
	piece := Stamp{k[3], k[4]}
	body: [dynamic]byte
	defer delete(body)
	resize(&body, 4)
	put_u32(body[:], 1)
	write_stamp(&body, piece)
	write_stamp(&body, piece)
	write_u64(&body, 0)
	write_bytes(&body, transmute([]byte)string("typed"))
	viewer_write(&z, {{A, DATA, .Bundle, {}, body[:]}})
	viewer_shown(&z)
	_, held := tree_get(&z.x.node.store, z.x.node.cells, k)
	testing.expect(t, !held)
	c, b := z.commits[from][1], z.commits[from + 1][0]
	testing.expectf(t, z.first[c] != 0 && z.first[c] == z.first[b], "the commit whose piece a bundle took in came in frame %d, and the bundle in frame %d", z.first[c], z.first[b])
}

@(test)
a_commit_sealed_again_longer_is_counted_as_sent :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z, SIGNED)
	defer viewer_destroy(&z)
	P, R, S := node_id(&z.x.node, 2), node_id(&z.x.node, 2), node_id(&z.x.node, 2)
	viewer_write(&z, {{P, PLACE, .Place, {}, place_at(SIGNED_AWAY, 1)}, {P, DATA, .Value, {}, bytes_of(100, 0)}})
	probe, _ := tree_get(&z.x.node.store, z.x.node.cells, z.commits[0][1])
	seal := place_unpack(probe).len - 100
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SIGNED, 2)}})
	viewer_write(&z, {{S, PLACE, .Place, {}, place_at(SIGNED, 3)}})
	viewer_shown(&z)
	from := viewer_from(&z)
	y := 4 << 10
	viewer_write(&z, {{S, DATA, .Value, {}, bytes_of(y, 1)}})
	k := 40
	left := MAX_COMMIT - RECORD_EMPTY - record_cost(y + seal + 1) - k / 2
	cells := make([dynamic]Cell, context.temp_allocator)
	for i in 0 ..< k {
		n := left / (k - i)
		left -= n
		append(&cells, Cell{R, DATA + Slot(i), .Value, {}, bytes_of(n - record_cost(seal), 2)})
	}
	viewer_write(&z, cells[:])
	sealed := len(cells[0].body)
	d := draft_from(&z.x.node.roster, z.x.node.clock + 1)
	d.random = sim_random
	others := make([dynamic]Member, context.temp_allocator)
	for _ in 0 ..< 130 {
		m: Member
		sim_random(m.device[:])
		sim_random(m.signer[:])
		append(&others, m)
	}
	inject_at(&d.members, 0, ..others[:])
	bytes, ok := roster_sign(&z.x.keys, z.s.root, &d)
	defer delete(bytes)
	testing.expect(t, ok && node_adopt(&z.x.node, bytes))
	c := z.commits[from + 1]
	v, _ := tree_get(&z.x.node.store, z.x.node.cells, c[0])
	testing.expectf(t, place_unpack(v).len == sealed + 1, "a cell sealed %d long was sealed again %d long", sealed, place_unpack(v).len)
	viewer_shown(&z)
	testing.expectf(t, viewer_split(&z, from + 1, from + 2) == 0, "the commit sealed again longer was sent in part, in %d frames", z.frames)
}

@(test)
a_cell_sealed_again_within_a_group_is_sent_once :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	Q, A := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(&z, {{Q, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(&z, {{A, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_shown(&z)
	since := z.x.node.clock + 1
	viewer_hold(&z)
	from := viewer_from(&z)
	viewer_write(&z, {{Q, PLACE, .Place, {}, place_at(SEEN, 9)}, {A, DATA, .Value, {}, bytes_of(10, 1)}})
	viewer_rotate(&z, since)
	viewer_write(&z, {{Q, DATA, .Value, {}, bytes_of(10, 1)}})
	viewer_shown(&z)
	q, v, d := z.commits[from][0], z.commits[from][1], z.commits[from + 1][0]
	testing.expectf(t, z.first[q] != 0 && z.first[q] == z.first[d], "the commit came in frame %d, and the last that wrote in Q in frame %d", z.first[q], z.first[d])
	testing.expectf(t, z.sent[v] == 1, "a cell written in the group and sealed again in it came %d times in one frame", z.sent[v])
}

@(test)
a_row_come_into_view_ahead_of_a_commit_caught_up_leaves_it_whole :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	R, B := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 1)}})
	away := make([dynamic]Cell, context.temp_allocator)
	append(&away, Cell{R, PLACE, .Place, {}, place_at(UNSEEN, 2)})
	for left, slot := 10 << 10, DATA; left > 0; slot += 1 {
		n := min(left, MAX_OPEN)
		append(&away, Cell{R, slot, .Value, {}, bytes_of(n, 1)})
		left -= n
	}
	viewer_write(&z, away[:])
	viewer_shown(&z)
	from := viewer_from(&z)
	here := make([dynamic]Cell, context.temp_allocator)
	append(&here, Cell{R, PLACE, .Place, {}, place_at(SEEN, 3)})
	for left, slot := MAX_COMMIT - (8 << 10), DATA; left > 0; slot += 1 {
		n := min(left, MAX_OPEN)
		append(&here, Cell{B, slot, .Value, {}, bytes_of(n, 2)})
		left -= n
	}
	viewer_write(&z, here[:])
	viewer_shown(&z)
	testing.expectf(t, viewer_split(&z, from) == 0, "a commit that brought a row into view behind its older cells was sent in part, in %d frames", z.frames)
}

@(test)
a_group_cut_short_after_a_sweep_is_sent_alone :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	R := node_id(&z.x.node, 1)
	B: [6]Id
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	for &b, i in B {
		b = node_id(&z.x.node, 1)
		viewer_write(&z, {{b, PLACE, .Place, {}, place_at(SEEN, u64(2 + i))}})
	}
	viewer_shown(&z)
	since := z.x.node.clock + 1
	viewer_hold(&z)
	from := viewer_from(&z)
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 9)}, {R, DATA, .Value, {}, bytes_of(10, 1)}})
	for b in B {
		cells := make([dynamic]Cell, context.temp_allocator)
		for left, slot := MAX_COMMIT / 4, DATA; left > 0; slot += 1 {
			n := min(left, MAX_COMMIT / 16, MAX_OPEN)
			append(&cells, Cell{b, slot, .Value, {}, bytes_of(n, 2)})
			left -= n
		}
		viewer_write(&z, cells[:])
	}
	viewer_write(&z, {{R, DATA, .Value, {}, bytes_of(10, 3)}})
	viewer_rotate(&z, since)
	viewer_shown(&z)
	testing.expectf(t, viewer_split(&z, from) == 0, "%d commits were sent in part, in %d frames", viewer_split(&z, from), z.frames)
	c, d := z.commits[from][0], z.commits[len(z.commits) - 1][0]
	testing.expectf(t, z.first[c] != 0 && z.first[c] < z.first[d], "the commit that brought R into view came in frame %d, and the last that wrote in R in frame %d", z.first[c], z.first[d])
}

@(test)
a_commit_sealed_again_once_is_counted_from_what_is_kept :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	A, B, E := node_id(&z.x.node, 1), node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	viewer_write(&z, {{A, PLACE, .Place, {}, place_at(SEEN, 1)}})
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 2)}})
	viewer_write(&z, {{E, PLACE, .Place, {}, place_at(SEEN, 3)}})
	viewer_shown(&z)
	viewer_hold(&z)
	from := viewer_from(&z)
	seal :: 20
	cells := make([dynamic]Cell, context.temp_allocator)
	left := MAX_COMMIT - RECORD_EMPTY - 2 * record_cost((17 << 10) + seal) - (2 << 10)
	for slot := DATA; left > record_cost(seal); slot += 1 {
		n := min(left - record_cost(seal), MAX_OPEN, MAX_COMMIT / 8)
		append(&cells, Cell{A, slot, .Value, {}, bytes_of(n, 1)})
		left -= record_cost(n + seal)
	}
	append(&cells, Cell{B, DATA, .Value, {}, bytes_of(17 << 10, 1)})
	viewer_write(&z, cells[:])
	c := z.commits[from]
	b := c[len(c) - 1]
	viewer_rotate(&z, b[3] - 1)
	r := &z.x.node.events
	again := 0
	for i in r.first ..< r.next {
		again += 1 if r.items[i % u64(len(r.items))].again else 0
	}
	testing.expectf(t, again == 1 && r.items[(r.next - 1) % u64(len(r.items))].again, "the sweep sealed again %d cells", again)
	viewer_write(&z, {{A, GRAVE, .Grave, {}, nil}, {E, DATA, .Value, {}, bytes_of(24 << 10, 1)}})
	viewer_shown(&z)
	d := z.commits[len(z.commits) - 1][1]
	testing.expectf(t, z.first[b] != 0 && z.first[b] == z.first[d], "the commit came in frame %d, and the one that buried what it wrote in A in frame %d", z.first[b], z.first[d])
}

@(test)
a_group_an_overwrite_grew_past_the_room_is_not_sent_at_once :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	A, B := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	E: [4]Id
	viewer_write(&z, {{A, PLACE, .Place, {}, place_at(SEEN, 1)}})
	viewer_write(&z, {{B, PLACE, .Place, {}, place_at(SEEN, 2)}})
	for &e, i in E {
		e = node_id(&z.x.node, 1)
		viewer_write(&z, {{e, PLACE, .Place, {}, place_at(SEEN, u64(3 + i))}})
	}
	viewer_shown(&z)
	viewer_hold(&z)
	from := viewer_from(&z)
	viewer_write(&z, {{A, DATA, .Value, {}, bytes_of(10, 1)}, {B, DATA, .Value, {}, bytes_of(17 << 10, 1)}})
	for e in E {
		viewer_write(&z, {{e, DATA, .Value, {}, bytes_of(20 << 10, 1)}})
	}
	viewer_write(&z, {{A, DATA, .Value, {}, bytes_of(10, 2)}})
	viewer_shown(&z)
	b, d := z.commits[from][1], z.commits[len(z.commits) - 1][0]
	testing.expectf(t, viewer_split(&z, from) == 0, "%d commits were sent in part, in %d frames", viewer_split(&z, from), z.frames)
	testing.expectf(t, z.first[b] != 0 && z.first[b] < z.first[d], "a commit whose group came to more than the session may send at once came in frame %d, with the one that overwrote it in frame %d", z.first[b], z.first[d])
}

@(test)
a_group_sealed_again_before_its_stop_is_sent_whole :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	z: Viewer
	viewer_init(t, &z)
	defer viewer_destroy(&z)
	R, A := node_id(&z.x.node, 1), node_id(&z.x.node, 1)
	B: [6]Id
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(UNSEEN, 1)}})
	viewer_write(&z, {{A, PLACE, .Place, {}, place_at(SEEN, 1)}})
	for &b, i in B {
		b = node_id(&z.x.node, 1)
		viewer_write(&z, {{b, PLACE, .Place, {}, place_at(SEEN, u64(2 + i))}})
	}
	viewer_shown(&z)
	since := z.x.node.clock + 1
	viewer_hold(&z)
	from := viewer_from(&z)
	viewer_write(&z, {{R, PLACE, .Place, {}, place_at(SEEN, 9)}, {A, DATA, .Value, {}, bytes_of(10, 1)}})
	viewer_rotate(&z, since)
	for b in B {
		cells := make([dynamic]Cell, context.temp_allocator)
		for left, slot := MAX_COMMIT / 4, DATA; left > 0; slot += 1 {
			n := min(left, MAX_COMMIT / 16, MAX_OPEN)
			append(&cells, Cell{b, slot, .Value, {}, bytes_of(n, 2)})
			left -= n
		}
		viewer_write(&z, cells[:])
	}
	viewer_write(&z, {{R, DATA, .Value, {}, bytes_of(10, 3)}})
	viewer_shown(&z)
	testing.expectf(t, viewer_split(&z, from) == 0, "%d commits of a group sealed again before where it stopped were sent in part, in %d frames", viewer_split(&z, from), z.frames)
}
