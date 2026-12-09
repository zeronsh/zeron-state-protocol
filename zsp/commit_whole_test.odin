#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private = "file")
Run :: struct {
	s:       Sim,
	a, b:    ^Sim_Node,
	relay:   ^Sim_Node,
	ui:      ^Session,
	commits: [dynamic][dynamic]Key,
	first:   map[Key]int,
	frames:  int,
	torn:    int,
	authors: map[u64]bool,
	unknown: int,
}

@(private = "file")
LIST :: List{1 << 32 | 3, 77}

@(private = "file")
OTHER :: List{1 << 32 | 4, 77}

@(private = "file")
run_init :: proc(t: ^testing.T, r: ^Run, lazy: Sim_Storage, ring := 256, full := 2, authors := false, watcher := 1, list := LIST) {
	r.s.lazy = lazy
	sim_init(t, &r.s, full, 0, 1, ring)
	r.a, r.b, r.relay = r.s.nodes[0], r.s.nodes[watcher], r.s.nodes[full]
	if r.relay.remote != nil {
		r.relay.remote.host.fail = 0
	}
	for i in 0 ..< full {
		sim_link(&r.s, i, full)
	}
	sim_settle(&r.s)
	r.ui = session_open(&r.b.node, .Open, false)
	hello: [dynamic]byte
	defer delete(hello)
	at := frame_begin(&hello, .Hello)
	append(&hello, VERSION, 4 if authors else 0)
	zero: Key32
	append(&hello, ..zero[:])
	write_varint(&hello, 0)
	write_bytes(&hello, transmute([]byte)string("let me in"))
	frame_end(&hello, at)
	testing.expect(t, session_input(r.ui, hello[:]))
	sim_watch(r.ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&r.s)
	sim_settle(&r.s)
	r.authors[0] = true
	run_shown(r)
	r.frames = 0
	clear(&r.first)
}

@(private = "file")
run_destroy :: proc(r: ^Run) {
	for c in r.commits {
		delete(c)
	}
	delete(r.commits)
	delete(r.first)
	delete(r.authors)
	sim_destroy(&r.s)
}

@(private = "file")
place_in :: proc(list: List, order: u64) -> []byte {
	b := make([]byte, 24, context.temp_allocator)
	put_u64(b[:], list[0])
	put_u64(b[8:], list[1])
	put_u64(b[16:], order)
	return b
}

@(private = "file")
filled :: proc(n: int, tag: byte) -> []byte {
	b := make([]byte, n, context.temp_allocator)
	for &x, i in b {
		x = tag + byte(i % 7)
	}
	return b
}

@(private = "file")
run_write :: proc(r: ^Run, x: ^Sim_Node, cells: []Cell) {
	r.s.now += 7
	x.node.now = sim_now(&r.s, x)
	keys: [dynamic]Key
	for &c in cells {
		c.stamp = node_stamp(&x.node)
		append(&keys, cell_key(c.row, c.slot, c.kind, c.stamp))
	}
	testing.expect(r.s.t, node_write(&x.node, cells))
	append(&r.commits, keys)
}

@(private = "file")
drive :: proc(x: ^Sim_Node) {
	for _ in 0 ..< 10_000 {
		busy := false
		if x.remote != nil {
			busy |= model_tick(&x.remote.host, &x.remote.remote, 1 << 20) > 0
			busy |= node_retry(&x.node)
			busy |= remote_work(&x.remote.remote)
			remote_ops(&x.remote.remote)
			busy |= len(x.remote.host.ops) > 0
		}
		if x.slow != nil {
			busy |= slow_fetch(x.slow, all = true) > 0
			busy |= node_retry(&x.node)
		}
		if !busy {
			return
		}
	}
}

@(private = "file")
take :: proc(x: ^Sim_Node, from: ^Session, most := max(int)) -> (taken: [dynamic]byte) {
	for len(taken) < most {
		drive(x)
		out := session_output(from)
		if len(out) == 0 {
			drive(x)
			if len(session_output(from)) == 0 {
				break
			}
			continue
		}
		append(&taken, ..out)
		session_sent(from, len(out))
	}
	return
}

@(private = "file")
frames_in :: proc(out: []byte) -> (frames: [dynamic][]byte) {
	frames = make([dynamic][]byte, context.temp_allocator)
	for at := 0; at < len(out); {
		r := Reader{buf = out[at:]}
		n := int(read_varint(&r))
		assert(!r.bad)
		append(&frames, out[at:][:r.pos + n])
		at += r.pos + n
	}
	return
}

@(private = "file")
Seen_Cell :: struct {
	key:    Key,
	kind:   Kind,
	body:   []byte,
	author: u64,
	known:  bool,
}

@(private = "file")
cells_in :: proc(frame: []byte) -> (cells: [dynamic]Seen_Cell, kind: Message) {
	r := Reader{buf = frame}
	_ = read_varint(&r)
	kind = Message(read_u8(&r))
	cells = make([dynamic]Seen_Cell, context.temp_allocator)
	if kind != .Cells {
		return
	}
	_ = read_varint(&r)
	row: Id
	for r.pos < len(r.buf) && !r.bad {
		tag := read_u8(&r)
		if tag & 0x80 == 0 {
			row = read_pair(&r, Id)
		}
		slot := Slot(read_u8(&r))
		stamp := read_stamp(&r)
		c := Seen_Cell{kind = Kind(tag & 0x3f), body = read_bytes(&r)}
		c.key = cell_key(row, slot, c.kind, stamp)
		if tag & 0x40 != 0 {
			c.author, c.known = read_varint(&r), true
		}
		append(&cells, c)
	}
	assert(!r.bad)
	return
}

@(private = "file")
run_shown :: proc(r: ^Run) {
	for {
		out := session_output(r.ui)
		if len(out) == 0 {
			return
		}
		for f in frames_in(out) {
			cells, kind := cells_in(f)
			if kind == .Author {
				rd := Reader{buf = f}
				_ = read_varint(&rd)
				_ = read_u8(&rd)
				r.authors[read_varint(&rd)] = true
			}
			if kind != .Cells {
				continue
			}
			r.frames += 1
			for c in cells {
				if c.key not_in r.first {
					r.first[c.key] = r.frames
				}
				if c.known && !r.authors[c.author] {
					r.unknown += 1
				}
			}
		}
		session_sent(r.ui, len(out))
	}
}

@(private = "file")
held_of :: proc(x: ^Sim_Node, keys: []Key) -> (n: int) {
	for k in keys {
		if _, ok := tree_get(&x.node.store, x.node.cells, k); ok {
			n += 1
		}
	}
	return
}

@(private = "file")
run_feed :: proc(r: ^Run, out: []byte) {
	for f in frames_in(out) {
		assert(session_input(s_link(r, r.b).a, f))
		for c in r.commits {
			if h := held_of(r.b, c[:]); h > 0 && h < len(c) {
				r.torn += 1
			}
		}
		run_shown(r)
	}
}

@(private = "file")
s_link :: proc(r: ^Run, x: ^Sim_Node) -> Sim_Link {
	for l in r.s.links {
		if r.s.nodes[l.an] == x && r.s.nodes[l.bn] == r.relay {
			return l
		}
	}
	panic("no link")
}

@(private = "file")
run_pass :: proc(r: ^Run, x: ^Sim_Node) {
	l := s_link(r, x)
	for {
		out := take(x, l.a)
		if len(out) > 0 {
			assert(session_input(l.b, out[:]))
		}
		drive(r.relay)
		back := session_output(l.b)
		if len(back) > 0 {
			copied := make([]byte, len(back), context.temp_allocator)
			copy(copied, back)
			session_sent(l.b, len(back))
			assert(session_input(l.a, copied))
		}
		done := len(out) == 0 && len(back) == 0
		delete(out)
		if done {
			return
		}
	}
}

@(private = "file")
run_deliver :: proc(r: ^Run) {
	out := take(r.relay, s_link(r, r.b).b)
	defer delete(out)
	run_feed(r, out[:])
	sim_settle(&r.s)
	run_shown(r)
}

@(private = "file")
split :: proc(r: ^Run) -> (n: int) {
	for c in r.commits {
		at := -1
		for k in c {
			if f, ok := r.first[k]; ok {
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
LAZY := [?]Sim_Storage{.Quick, .Slow, .Remote}

@(test)
a_commit_larger_than_a_frame_of_cells_comes_whole :: proc(t: ^testing.T) {
	for lazy in LAZY {
		for size in ([]int{3 << 10, 9 << 10}) {
			state := seeded(31)
			context.random_generator = rand.default_random_generator(&state)
			r: Run
			run_init(t, &r, lazy)
			defer run_destroy(&r)
			for round in 0 ..< 4 {
				cells := make([dynamic]Cell, context.temp_allocator)
				for i in 0 ..< 3 {
					row := node_id(&r.a.node, 1)
					append(&cells, Cell{row, PLACE, .Place, {}, place_in(LIST, u64(round * 3 + i))})
					for slot in 0 ..< 4 {
						append(&cells, Cell{row, DATA + Slot(slot), .Value, {}, filled(size, byte(round))})
					}
				}
				run_write(&r, r.a, cells[:])
			}
			run_pass(&r, r.a)
			run_deliver(&r)
			testing.expectf(t, r.torn == 0 && split(&r) == 0, "relay %v, cells of %d bytes: b held part of a commit after %d frames, and its client was sent %d commits in part", lazy, size, r.torn, split(&r))
			for c in r.commits {
				testing.expect_value(t, held_of(r.b, c[:]), len(c))
				sent := 0
				for k in c {
					if k in r.first {
						sent += 1
					}
				}
				testing.expectf(t, sent == len(c), "relay %v: the client was sent %d of a commit's %d cells, in %d frames", lazy, sent, len(c), r.frames)
			}
		}
	}
}

@(test)
a_full_pipe_waits_between_commits :: proc(t: ^testing.T) {
	for lazy in LAZY {
		state := seeded(37)
		context.random_generator = rand.default_random_generator(&state)
		r: Run
		run_init(t, &r, lazy)
		defer run_destroy(&r)
		for round in 0 ..< 12 {
			cells := make([dynamic]Cell, context.temp_allocator)
			row := node_id(&r.a.node, 1)
			append(&cells, Cell{row, PLACE, .Place, {}, place_in(LIST, u64(round))})
			for slot in 0 ..< 5 {
				append(&cells, Cell{row, DATA + Slot(slot), .Value, {}, filled(5 << 10, byte(round))})
			}
			run_write(&r, r.a, cells[:])
		}
		run_pass(&r, r.a)
		to_b := s_link(&r, r.b).b
		drive(r.relay)
		first := take(r.relay, to_b, 1)
		paused := to_b.cursor != r.relay.node.events.next
		run_feed(&r, first[:])
		delete(first)
		testing.expectf(t, paused, "relay %v: the pipe to b never filled, so nothing was shown of where it waits", lazy)
		testing.expectf(t, r.torn == 0 && split(&r) == 0, "relay %v: what went before the pipe was full held part of a commit (%d) or showed one in part (%d)", lazy, r.torn, split(&r))
		run_deliver(&r)
		testing.expectf(t, r.torn == 0 && split(&r) == 0, "relay %v: b held part of a commit after %d frames, and its client was sent %d commits in part", lazy, r.torn, split(&r))
		for c in r.commits {
			testing.expect_value(t, held_of(r.b, c[:]), len(c))
		}
	}
}

@(test)
a_commit_of_more_cells_than_the_ring_holds_comes_whole :: proc(t: ^testing.T) {
	for lazy in LAZY {
		state := seeded(41)
		context.random_generator = rand.default_random_generator(&state)
		r: Run
		run_init(t, &r, lazy, ring = 16)
		defer run_destroy(&r)
		cells := make([dynamic]Cell, context.temp_allocator)
		for i in 0 ..< 40 {
			row := node_id(&r.a.node, 1)
			append(&cells, Cell{row, PLACE, .Place, {}, place_in(LIST, u64(i))})
			append(&cells, Cell{row, DATA, .Value, {}, filled(40, byte(i))})
		}
		run_write(&r, r.a, cells[:])
		restarts := 0
		run_pass(&r, r.a)
		out := take(r.relay, s_link(&r, r.b).b)
		defer delete(out)
		for f in frames_in(out[:]) {
			assert(session_input(s_link(&r, r.b).a, f))
			for c in r.commits {
				if h := held_of(r.b, c[:]); h > 0 && h < len(c) {
					r.torn += 1
				}
			}
			shown := session_output(r.ui)
			for g in frames_in(shown) {
				rd := Reader{buf = g}
				_ = read_varint(&rd)
				if Message(read_u8(&rd)) == .Synced {
					_ = read_varint(&rd)
					restarts += int(read_u8(&rd) & 2 != 0)
				}
				cells, kind := cells_in(g)
				if kind == .Cells {
					r.frames += 1
					for c in cells {
						if c.key not_in r.first {
							r.first[c.key] = r.frames
						}
					}
				}
			}
			session_sent(r.ui, len(shown))
		}
		testing.expectf(t, r.torn == 0 && split(&r) == 0 && restarts == 0, "relay %v: a commit of 80 cells, in a ring of 16, was held in part %d times, shown in part %d, and begun again %d", lazy, r.torn, split(&r), restarts)
		testing.expect_value(t, held_of(r.b, r.commits[0][:]), 80)
		testing.expect_value(t, len(r.first), 80)
	}
}

@(test)
a_commit_overtaken_comes_with_what_overtook_it :: proc(t: ^testing.T) {
	for lazy in LAZY {
		state := seeded(43)
		context.random_generator = rand.default_random_generator(&state)
		r: Run
		run_init(t, &r, lazy)
		defer run_destroy(&r)
		row_r, row_s := node_id(&r.a.node, 1), node_id(&r.a.node, 1)
		run_write(&r, r.a, {{row_r, PLACE, .Place, {}, place_in(LIST, 1)}, {row_r, DATA, .Value, {}, filled(10, 0)}})
		run_write(&r, r.a, {{row_s, PLACE, .Place, {}, place_in(LIST, 2)}, {row_s, DATA, .Value, {}, filled(10, 0)}})
		run_pass(&r, r.a)
		run_deliver(&r)
		run_write(&r, r.a, {{row_r, DATA, .Value, {}, filled(20 << 10, 1)}, {row_s, DATA, .Value, {}, filled(20 << 10, 1)}})
		run_write(&r, r.a, {{row_r, DATA, .Value, {}, filled(10, 2)}})
		to_relay := s_link(&r, r.a)
		out := take(r.a, to_relay.a)
		defer delete(out)
		seen := 0
		for f in frames_in(out[:]) {
			assert(session_input(to_relay.b, f))
			drive(r.relay)
			seen += 1
			s_new := held_of(r.relay, r.commits[2][1:2]) == 1
			r_newest := held_of(r.relay, r.commits[3][:]) == 1
			testing.expectf(t, !s_new || r_newest, "relay %v: after frame %d the relay held s as the third commit left it, and r as before it, which no commit left", lazy, seen)
		}
	}
}

@(test)
a_row_come_into_view_comes_whole_with_its_commit :: proc(t: ^testing.T) {
	for lazy in LAZY {
		state := seeded(47)
		context.random_generator = rand.default_random_generator(&state)
		r: Run
		run_init(t, &r, lazy)
		defer run_destroy(&r)
		elsewhere, here := node_id(&r.a.node, 1), node_id(&r.a.node, 1)
		run_write(&r, r.a, {{elsewhere, PLACE, .Place, {}, place_in(OTHER, 1)}, {elsewhere, DATA, .Value, {}, filled(30 << 10, 0)}, {elsewhere, DATA + 1, .Value, {}, filled(30 << 10, 0)}})
		run_write(&r, r.a, {{here, PLACE, .Place, {}, place_in(LIST, 1)}, {here, DATA, .Value, {}, filled(10, 0)}})
		run_pass(&r, r.a)
		run_deliver(&r)
		to_b := s_link(&r, r.b)
		run_write(&r, r.a, {{elsewhere, PLACE, .Place, {}, place_in(LIST, 2)}, {here, DATA, .Value, {}, filled(10, 1)}})
		run_pass(&r, r.a)
		one := take(r.relay, to_b.b)
		run_write(&r, r.a, {{elsewhere, DATA + 1, .Value, {}, filled(10, 2)}, {here, DATA, .Value, {}, filled(10, 2)}})
		run_pass(&r, r.a)
		two := take(r.relay, to_b.b)
		for f in frames_in(one[:]) {
			assert(session_input(to_b.a, f))
		}
		for f in frames_in(two[:]) {
			assert(session_input(to_b.a, f))
		}
		delete(one)
		delete(two)
		View :: struct {
			placed: bool,
			values: map[Slot]byte,
		}
		view: map[Id]View
		defer {
			for _, v in view {
				delete(v.values)
			}
			delete(view)
		}
		out := session_output(r.ui)
		frames := 0
		for f in frames_in(out) {
			cells, kind := cells_in(f)
			if kind != .Cells {
				continue
			}
			frames += 1
			for c in cells {
				row := Id{c.key[0], c.key[1]}
				v := view[row] or_else View{}
				if c.kind == .Place {
					v.placed = get_u64(c.body[0:]) == LIST[0]
				} else if c.kind == .Value {
					if v.values == nil {
						v.values = make(map[Slot]byte)
					}
					v.values[Slot(c.key[2] >> 8)] = c.body[0]
				}
				view[row] = v
			}
			e, h := view[elsewhere], view[here]
			if e.placed {
				testing.expectf(t, len(e.values) == 2, "relay %v: the row come into view was shown with %d of its 2 values", lazy, len(e.values))
				testing.expectf(t, (h.values[DATA] == 2 && e.values[DATA + 1] == 2) || (h.values[DATA] == 1 && e.values[DATA + 1] == 0), "relay %v: shown a row come into view at %d beside its neighbour at %d", lazy, e.values[DATA + 1], h.values[DATA])
			}
		}
		session_sent(r.ui, len(out))
		testing.expectf(t, view[elsewhere].placed && view[elsewhere].values[DATA + 1] == 2 && view[here].values[DATA] == 2, "relay %v: the client was not shown where it all ended", lazy)
	}
}

@(test)
an_author_told_within_a_frame_goes_before_it :: proc(t: ^testing.T) {
	state := seeded(53)
	context.random_generator = rand.default_random_generator(&state)
	r: Run
	shown := List{2 << 32 | 3, 77}
	run_init(t, &r, .Quick, full = 3, authors = true, watcher = 2, list = shown)
	defer run_destroy(&r)
	c := r.s.nodes[1]
	to_b := s_link(&r, r.b)
	ra, rc := node_id(&r.a.node, 2), node_id(&c.node, 2)
	run_write(&r, r.a, {{ra, PLACE, .Place, {}, place_in(shown, 1)}, {ra, DATA, .Value, {}, filled(100, 1)}})
	run_pass(&r, r.a)
	one := take(r.relay, to_b.b)
	run_write(&r, c, {{rc, PLACE, .Place, {}, place_in(shown, 2)}, {rc, DATA, .Value, {}, filled(100, 2)}})
	run_pass(&r, c)
	two := take(r.relay, to_b.b)
	for f in frames_in(one[:]) {
		assert(session_input(to_b.a, f))
	}
	for f in frames_in(two[:]) {
		assert(session_input(to_b.a, f))
	}
	delete(one)
	delete(two)
	run_shown(&r)
	testing.expectf(t, r.frames == 1 && split(&r) == 0, "two commits by two writers were sent in %d frames, %d of them in part", r.frames, split(&r))
	testing.expectf(t, r.unknown == 0 && len(r.authors) == 3, "the client was sent %d cells by an author it had not been told of, and told of %d", r.unknown, len(r.authors))
}

@(test)
a_link_behind_by_more_than_the_ring_still_gets_each_commit_whole :: proc(t: ^testing.T) {
	for lazy in LAZY {
		state := seeded(53)
		context.random_generator = rand.default_random_generator(&state)
		r: Run
		run_init(t, &r, lazy, ring = 16)
		defer run_destroy(&r)
		for round in 0 ..< 40 {
			cells := make([dynamic]Cell, context.temp_allocator)
			row := node_id(&r.a.node, 1)
			append(&cells, Cell{row, PLACE, .Place, {}, place_in(LIST, u64(round))})
			for slot in 0 ..< 3 {
				append(&cells, Cell{row, DATA + Slot(slot), .Value, {}, filled(4 << 10, byte(round))})
			}
			run_write(&r, r.a, cells[:])
		}
		run_pass(&r, r.a)
		to_b := s_link(&r, r.b).b
		events := &r.relay.node.store.events
		behind := events.next - to_b.cursor
		testing.expectf(t, behind > 16 && !to_b.missed && to_b.cursor >= events.first, "relay %v: the link to b was %d events behind, missed %v, and the ring kept from %d where it stood at %d", lazy, behind, to_b.missed, events.first, to_b.cursor)
		run_deliver(&r)
		testing.expectf(t, r.torn == 0 && split(&r) == 0, "relay %v: b held part of a commit after %d frames, and its client was sent %d commits in part", lazy, r.torn, split(&r))
		for c in r.commits {
			testing.expect_value(t, held_of(r.b, c[:]), len(c))
			sent := 0
			for k in c {
				if k in r.first {
					sent += 1
				}
			}
			testing.expectf(t, sent == len(c), "relay %v: the client was sent %d of a commit's %d cells", lazy, sent, len(c))
		}
		grown := len(events.items)
		testing.expectf(t, grown > 16, "relay %v: the ring never grew past 16 for the link behind", lazy)
		for round in 0 ..< 3 * grown {
			row := node_id(&r.a.node, 1)
			run_write(&r, r.a, {{row, PLACE, .Place, {}, place_in(LIST, u64(100 + round))}})
			run_pass(&r, r.a)
			run_deliver(&r)
		}
		testing.expectf(t, len(events.items) == 16, "relay %v: once no link was behind the ring of %d stayed at %d", lazy, grown, len(events.items))
	}
}
