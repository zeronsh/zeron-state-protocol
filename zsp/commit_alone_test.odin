#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private = "file")
SEEN :: List{1 << 32 | 3, 77}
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
	frames:  int,
	most:    int,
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
			kept := RECORD_EMPTY
			row: Id
			for rd.pos < len(rd.buf) && !rd.bad {
				tag := read_u8(&rd)
				if tag & 0x80 == 0 {
					row = read_pair(&rd, Id)
				}
				slot := Slot(read_u8(&rd))
				stamp := read_stamp(&rd)
				kept += record_cost(len(read_bytes(&rd)))
				if tag & 0x40 != 0 {
					_ = read_varint(&rd)
				}
				k := cell_key(row, slot, Kind(tag & 0x3f), stamp)
				if k not_in z.first {
					z.first[k] = z.frames
				}
			}
			z.most = max(z.most, kept)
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
	sim_destroy(&z.s)
}

@(private = "file")
viewer_init :: proc(t: ^testing.T, z: ^Viewer) {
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
	sim_watch(z.ui, 1, list_lo(SEEN), list_hi(SEEN), 0, {data = true})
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
	z.frames, z.most = 0, 0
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
	testing.expectf(t, z.most <= MAX_COMMIT, "a frame came to %d, over %d", z.most, MAX_COMMIT)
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
	testing.expectf(t, z.most <= MAX_COMMIT, "a frame came to %d, over %d", z.most, MAX_COMMIT)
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
	d := draft_from(&z.x.node.roster, since)
	d.random = sim_random
	for &scope in d.scopes {
		scope.rotate ||= scope.id == 1
	}
	bytes, ok := roster_sign(&z.x.keys, z.s.root, &d)
	defer delete(bytes)
	testing.expect(t, ok && node_adopt(&z.x.node, bytes))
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
