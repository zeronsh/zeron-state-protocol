#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private = "file")
LIST :: List{1 << 32 | 5, 5}

@(private = "file")
type :: proc(ui: ^Session, row: Id, offset: u64, body: string, piece: u64 = 7) {
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Live)
	write_pair(&f, row)
	write_u8(&f, u8(DATA))
	write_u64(&f, piece)
	write_varint(&f, offset)
	write_stamp(&f, {})
	append(&f, ..transmute([]byte)body)
	frame_end(&f, at)
	session_input(ui, f[:])
}

@(private = "file")
Seen :: map[^Session][dynamic]byte

@(private = "file")
take :: proc(seen: ^Seen, uis: ..^Session) {
	for ui in uis {
		out := session_output(ui)
		if ui not_in seen {
			seen[ui] = {}
		}
		append(&seen[ui], ..out)
		session_sent(ui, len(out))
	}
}

@(private = "file")
settle :: proc(s: ^Sim, seen: ^Seen, uis: ..^Session) {
	for _ in 0 ..< 20 {
		sim_settle(s)
		before := 0
		for _, b in seen {
			before += len(b)
		}
		take(seen, ..uis)
		after := 0
		for _, b in seen {
			after += len(b)
		}
		if after == before {
			return
		}
	}
}

@(private = "file")
seen_destroy :: proc(seen: ^Seen) {
	for _, b in seen {
		delete(b)
	}
	delete(seen^)
}

@(private = "file")
read :: proc(seen: ^Seen, ui: ^Session, row: Id, piece: u64 = 7) -> string {
	have := make([dynamic]byte, context.temp_allocator)
	held := false
	out := seen[ui][:]
	rd := Reader{buf = out}
	for rd.pos < len(out) {
		frame := read_bytes(&rd)
		f := Reader{buf = frame[1:]}
		#partial switch Message(frame[0]) {
		case .Cells:
			_ = read_varint(&f)
			prev: Id
			for f.pos < len(f.buf) {
				c, ok := read_cell(&f, prev)
				if !ok {
					break
				}
				prev = c.row
				held ||= c.row == row
			}
		case .Live:
			if read_pair(&f, Id) != row || Slot(read_u8(&f)) != DATA || read_u64(&f) != piece || !held {
				continue
			}
			offset := int(read_varint(&f))
			_ = read_stamp(&f)
			body := f.buf[f.pos:]
			if offset <= len(have) && offset + len(body) > len(have) {
				append(&have, ..body[len(have) - offset:])
			}
		}
	}
	return string(have[:])
}

@(private = "file")
put :: proc(x: ^Sim_Node, order: u64 = 1, data := 0) -> Id {
	place: [24]byte
	put_u64(place[:], LIST[0])
	put_u64(place[8:], LIST[1])
	put_u64(place[16:], order)
	row := node_id(&x.node, 1)
	node_write(&x.node, {{row, PLACE, .Place, node_stamp(&x.node), place[:]}})
	if data > 0 {
		node_write(&x.node, {{row, DATA + 1, .Value, node_stamp(&x.node), make([]byte, data, context.temp_allocator)}})
	}
	return row
}

@(test)
a_late_watch_is_given_the_open_piece :: proc(t: ^testing.T) {
	Case :: enum {
		Relayed,
		Direct,
		Same_Node,
		Partial,
		Unsent,
		Big,
	}
	for c in Case {
		state := seeded(70)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, 1 if c == .Partial else 2, 1 if c == .Partial else 0, 1 if c == .Relayed else 0, 64)
		defer sim_destroy(&s)
		seen: Seen
		defer seen_destroy(&seen)
		uis: [dynamic]^Session
		defer delete(uis)
		switch c {
		case .Relayed:
			sim_link(&s, 0, 2)
			sim_link(&s, 1, 2)
		case .Direct, .Partial, .Unsent, .Big:
			sim_link(&s, 0, 1)
		case .Same_Node:
		}
		w := s.nodes[0]
		r := s.nodes[0] if c == .Same_Node else s.nodes[1]
		if c == .Big {
			for i in 0 ..< 40 {
				put(w, u64(i) + 10, 512)
			}
		}
		row := put(w, 100 if c == .Big else 1)
		if c != .Unsent {
			settle(&s, &seen, ..uis[:])
		}
		writer := sim_client(&s, w)
		append(&uis, writer)
		defer session_close(writer)
		type(writer, row, 0, "ab")
		if c != .Unsent {
			settle(&s, &seen, ..uis[:])
		}
		reader := sim_client(&s, r)
		append(&uis, reader)
		defer session_close(reader)
		sim_watch(reader, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
		settle(&s, &seen, ..uis[:])
		type(writer, row, 2, "cd")
		settle(&s, &seen, ..uis[:])
		got := read(&seen, reader, row)
		testing.expectf(t, got == "abcd", "%v: the reader has %q of %q", c, got, "abcd")
	}
}

@(test)
typing_is_kept_whole_or_not_at_all :: proc(t: ^testing.T) {
	state := seeded(71)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 0, 0, 64)
	defer sim_destroy(&s)
		seen: Seen
		defer seen_destroy(&seen)
		uis: [dynamic]^Session
		defer delete(uis)
	w := s.nodes[0]
	n := &w.node
	a, b := put(w), put(w)
	writer := sim_client(&s, w)
	append(&uis, writer)
	defer session_close(writer)
	kept :: proc(n: ^Node, row: Id) -> (string, bool) {
		for x in n.typing {
			if x.row == row {
				return string(x.ops[:]), true
			}
		}
		return "", false
	}

	n.now = 1_000_000
	type(writer, a, 0, "a")
	n.now += TYPING_MS / 2
	type(writer, b, 0, "b")
	n.now += TYPING_MS / 2 + 1
	type(writer, b, 1, "c")
	got, ok := kept(n, b)
	testing.expectf(t, ok && got == "bc", "kept %q", got)
	_, ok = kept(n, a)
	testing.expect(t, !ok, "what lay still was kept")

	chunk := make([]byte, TYPING_BYTES / 4, context.temp_allocator)
	for &x in chunk {
		x = 'x'
	}
	at := 2
	for _ in 0 ..< 3 {
		type(writer, b, u64(at), string(chunk))
		at += len(chunk)
	}
	got, ok = kept(n, b)
	testing.expectf(t, ok && len(got) == at, "kept %d of %d", len(got), at)
	type(writer, b, u64(at), string(chunk))
	_, ok = kept(n, b)
	testing.expect(t, !ok, "a piece longer than may be kept was kept")

	type(writer, a, 0, "abcdefgh")
	type(writer, a, 0, "abcdefghij")
	type(writer, a, 4, "efghijkl")
	got, ok = kept(n, a)
	testing.expectf(t, ok && got == "abcdefghijkl", "kept %q", got)
}

@(test)
what_is_written_ends_what_was_typed :: proc(t: ^testing.T) {
	How :: enum {
		Sealed,
		Overwritten,
		Bundled,
	}
	for how in How {
		state := seeded(72)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, 2, 0, 0, 64)
		defer sim_destroy(&s)
		seen: Seen
		defer seen_destroy(&seen)
		uis: [dynamic]^Session
		defer delete(uis)
		sim_link(&s, 0, 1)
		w, r := s.nodes[0], s.nodes[1]
		row := put(w)
		settle(&s, &seen, ..uis[:])
		writer := sim_client(&s, w)
		append(&uis, writer)
		defer session_close(writer)
		reader := sim_client(&s, r)
		append(&uis, reader)
		defer session_close(reader)
		sim_watch(reader, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
		settle(&s, &seen, ..uis[:])
		type(writer, row, 0, "old")
		settle(&s, &seen, ..uis[:])
		testing.expect(t, len(w.node.typing) == 1 && len(r.node.typing) == 1, "what is typed is kept where it is typed and where it is read")
		body: [dynamic]byte
		defer delete(body)
		write_u64(&body, 7)
		append(&body, "old")
		if how == .Bundled {
			other: [dynamic]byte
			defer delete(other)
			write_u64(&other, 8)
			append(&other, "x")
			pieces := []Cell{{row, DATA, .Piece, node_stamp(&w.node), body[:]}, {row, DATA, .Piece, node_stamp(&w.node), other[:]}}
			bundle := text_bundle(pieces, context.temp_allocator)
			bundle.stamp = node_stamp(&w.node)
			testing.expect(t, node_write(&w.node, {bundle}))
		} else {
			testing.expect(t, node_write(&w.node, {{row, DATA, .Piece, node_stamp(&w.node), body[:]}}))
		}
		if how == .Overwritten {
			testing.expect(t, node_write(&w.node, {{row, DATA, .Value, node_stamp(&w.node), transmute([]byte)string("new")}}))
		}
		settle(&s, &seen, ..uis[:])
		testing.expectf(t, len(w.node.typing) == 0 && len(r.node.typing) == 0, "%v: kept after it was written: %d and %d", how, len(w.node.typing), len(r.node.typing))
		late := sim_client(&s, r)
		append(&uis, late)
		defer session_close(late)
		sim_watch(late, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
		settle(&s, &seen, ..uis[:])
		testing.expectf(t, read(&seen, late, row) == "", "%v: a late reader was given what was written already as being typed", how)
	}
}

@(test)
pieces_from_peers_are_kept_apart :: proc(t: ^testing.T) {
	state := seeded(73)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
		seen: Seen
		defer seen_destroy(&seen)
		uis: [dynamic]^Session
		defer delete(uis)
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	row := put(a)
	settle(&s, &seen, ..uis[:])
	wa, wb := sim_client(&s, a), sim_client(&s, b)
	append(&uis, wa, wb)
	defer session_close(wa)
	defer session_close(wb)
	first := sim_client(&s, c)
	append(&uis, first)
	defer session_close(first)
	sim_watch(first, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
	settle(&s, &seen, ..uis[:])
	type(wa, row, 0, "ab", 101)
	type(wb, row, 0, "xy", 202)
	settle(&s, &seen, ..uis[:])
	type(wa, row, 2, "cd", 101)
	settle(&s, &seen, ..uis[:])
	late := sim_client(&s, c)
	append(&uis, late)
	defer session_close(late)
	sim_watch(late, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
	settle(&s, &seen, ..uis[:])
	got_a, got_b := read(&seen, late, row, 101), read(&seen, late, row, 202)
	testing.expectf(t, got_a == "abcd" && got_b == "xy", "the late reader has %q and %q of %q and %q", got_a, got_b, "abcd", "xy")

	n := &c.node
	clear_typing :: proc(n: ^Node) {
		for &x in n.typing {
			delete(x.ops)
		}
		clear(&n.typing)
	}
	clear_typing(n)
	one, two := n.sessions[0], n.sessions[len(n.sessions) - 1]
	frame :: proc(n: ^Node, s: ^Session, row: Id, piece, offset: u64, body: string) {
		l := Live{row = row, slot = DATA, piece = piece, offset = offset, body = transmute([]byte)body}
		typing_keep(n, s, &l, false)
	}
	kept :: proc(n: ^Node, piece: u64) -> string {
		for x in n.typing {
			if x.piece == piece {
				return string(x.ops[:])
			}
		}
		return "-"
	}
	frame(n, one, row, 2, 0, "ef")
	frame(n, one, row, 1, 2, "cd")
	frame(n, one, row, 2, 2, "gh")
	testing.expectf(t, kept(n, 2) == "efgh", "out of order: kept %q", kept(n, 2))
	clear_typing(n)
	frame(n, one, row, 3, 0, "ab")
	frame(n, two, row, 3, 2, "cd")
	frame(n, one, row, 3, 6, "gh")
	frame(n, one, row, 3, 4, "ef")
	testing.expectf(t, kept(n, 3) == "abcdef", "by two roads: kept %q", kept(n, 3))
}

@(test)
a_row_moved_into_view_brings_its_open_piece :: proc(t: ^testing.T) {
	for relayed in ([]bool{false, true}) {
		state := seeded(74)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, 2, 0, 1 if relayed else 0, 64)
		defer sim_destroy(&s)
		seen: Seen
		defer seen_destroy(&seen)
		uis: [dynamic]^Session
		defer delete(uis)
		if relayed {
			sim_link(&s, 0, 2)
			sim_link(&s, 1, 2)
		} else {
			sim_link(&s, 0, 1)
		}
		w, r := s.nodes[0], s.nodes[1]
		elsewhere := List{1 << 32 | 6, 6}
		place :: proc(x: ^Sim_Node, row: Id, list: List) {
			body: [24]byte
			put_u64(body[:], list[0])
			put_u64(body[8:], list[1])
			put_u64(body[16:], 1)
			node_write(&x.node, {{row, PLACE, .Place, node_stamp(&x.node), body[:]}})
		}
		row := node_id(&w.node, 1)
		place(w, row, elsewhere)
		settle(&s, &seen, ..uis[:])
		writer := sim_client(&s, w)
		defer session_close(writer)
		reader := sim_client(&s, r)
		defer session_close(reader)
		append(&uis, writer, reader)
		sim_watch(reader, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
		settle(&s, &seen, ..uis[:])
		type(writer, row, 0, "ab")
		settle(&s, &seen, ..uis[:])
		s.now += 3
		w.node.now = sim_now(&s, w)
		place(w, row, LIST)
		settle(&s, &seen, ..uis[:])
		type(writer, row, 2, "cd")
		settle(&s, &seen, ..uis[:])
		got := read(&seen, reader, row)
		testing.expectf(t, got == "abcd", "relayed %v: the reader has %q of %q", relayed, got, "abcd")
	}
}

@(test)
live_overtakes_a_full_pipe :: proc(t: ^testing.T) {
	Case :: enum {
		Relayed,
		Direct,
	}
	for c in Case {
		state := seeded(71)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, 2, 0, 1 if c == .Relayed else 0, 4096)
		defer sim_destroy(&s)
		seen: Seen
		defer seen_destroy(&seen)
		w, r := s.nodes[0], s.nodes[1]
		if c == .Relayed {
			sim_link(&s, 0, 2)
			sim_link(&s, 1, 2)
		} else {
			sim_link(&s, 0, 1)
		}
		row := put(w, 1)
		settle(&s, &seen)
		writer := sim_client(&s, w)
		defer session_close(writer)
		reader := sim_client(&s, r)
		defer session_close(reader)
		sim_watch(reader, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
		settle(&s, &seen, writer, reader)
		ROWS :: 600
		for i in 0 ..< ROWS {
			place: [24]byte
			put_u64(place[:], LIST[0])
			put_u64(place[8:], LIST[1] + 1)
			put_u64(place[16:], u64(i))
			other := node_id(&w.node, 1)
			node_write(&w.node, {{other, PLACE, .Place, node_stamp(&w.node), place[:]}, {other, DATA + 1, .Value, node_stamp(&w.node), make([]byte, 1024, context.temp_allocator)}})
		}
		toward := s.links[0] if c == .Direct else s.links[1]
		from_w := s.links[0]
		if c == .Relayed {
			for _ in 0 ..< 500 {
				test_halt(t)
				out := session_output(from_w.a)
				if len(out) == 0 {
					break
				}
				testing.expect(t, session_input(from_w.b, out))
				session_sent(from_w.a, len(out))
			}
		}
		full := toward.b if c == .Relayed else toward.a
		_ = session_output(full)
		testing.expectf(t, len(full.out) - full.sent > OUT_LIVE, "%v: the pipe is not full: %d", c, len(full.out) - full.sent)
		type(writer, row, 0, "ab")
		if c == .Relayed {
			out := session_output(from_w.a)
			testing.expect(t, session_input(from_w.b, out))
			session_sent(from_w.a, len(out))
		}
		peer := toward.a if c == .Relayed else toward.b
		backlog := List{LIST[0], LIST[1] + 1}
		held_then := -1
		for _ in 0 ..< 2000 {
			test_halt(t)
			out := session_output(full)
			if len(out) == 0 {
				break
			}
			n := min(len(out), 4096)
			testing.expect(t, session_input(peer, out[:n]))
			session_sent(full, n)
			if held_then < 0 {
				for x in r.node.typing {
					if x.row == row && len(x.ops) > 0 {
						held_then = store_range(&r.node.store, list_lo(backlog), list_hi(backlog)).count
					}
				}
			}
		}
		testing.expectf(t, held_then >= 0 && held_then < ROWS, "%v: what was typed came once %d of the %d rows before it had", c, held_then, ROWS)
		settle(&s, &seen, writer, reader)
		got := read(&seen, reader, row)
		testing.expectf(t, got == "ab", "%v: the reader has %q of what was typed, %q", c, got, "ab")
		free_all(context.temp_allocator)
	}
}

@(test)
live_overtakes_a_full_pipe_to_a_client :: proc(t: ^testing.T) {
	state := seeded(72)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 4096)
	defer sim_destroy(&s)
	seen: Seen
	defer seen_destroy(&seen)
	w, r := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	row := put(w, 1)
	settle(&s, &seen)
	writer := sim_client(&s, w)
	defer session_close(writer)
	reader := sim_client(&s, r)
	defer session_close(reader)
	backlog := List{LIST[0], LIST[1] + 1}
	sim_watch(reader, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
	sim_watch(reader, 2, list_lo(backlog), list_hi(backlog), 0, {data = true})
	settle(&s, &seen, writer, reader)
	ROWS :: 600
	for i in 0 ..< ROWS {
		place: [24]byte
		put_u64(place[:], backlog[0])
		put_u64(place[8:], backlog[1])
		put_u64(place[16:], u64(i))
		other := node_id(&w.node, 1)
		node_write(&w.node, {{other, PLACE, .Place, node_stamp(&w.node), place[:]}, {other, DATA + 1, .Value, node_stamp(&w.node), make([]byte, 1024, context.temp_allocator)}})
	}
	sim_settle(&s)
	take(&seen, writer)
	_ = session_output(reader)
	testing.expectf(t, len(reader.out) - reader.sent > OUT_LIVE, "the pipe is not full: %d", len(reader.out) - reader.sent)
	type(writer, row, 0, "ab")
	sim_settle(&s)
	got := make([dynamic]byte, context.temp_allocator)
	rows_then := -1
	for _ in 0 ..< 4000 {
		out := session_output(reader)
		if len(out) == 0 {
			break
		}
		n := min(len(out), 4096)
		append(&got, ..out[:n])
		session_sent(reader, n)
		if rows_then >= 0 {
			continue
		}
		rows := map[Id]bool{}
		defer delete(rows)
		rd := Reader{buf = got[:]}
		for rd.pos < len(got) {
			size := read_varint(&rd)
			if rd.bad || rd.pos + int(size) > len(got) {
				break
			}
			frame := got[rd.pos:][:size]
			rd.pos += int(size)
			f := Reader{buf = frame[1:]}
			#partial switch Message(frame[0]) {
			case .Cells:
				_ = read_varint(&f)
				prev: Id
				for f.pos < len(f.buf) {
					c, ok := read_cell(&f, prev)
					if !ok {
						break
					}
					prev = c.row
					if c.row != row {
						rows[c.row] = true
					}
				}
			case .Live:
				if read_pair(&f, Id) == row && rows_then < 0 {
					rows_then = len(rows)
				}
			}
		}
	}
	testing.expectf(t, rows_then >= 0 && rows_then < ROWS, "what was typed came to the client once %d of the %d rows had", rows_then, ROWS)
	free_all(context.temp_allocator)
}

@(test)
told_waits_for_what_live_text_holds_back :: proc(t: ^testing.T) {
	state := seeded(73)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 256)
	defer sim_destroy(&s)
	desk, laptop := s.nodes[0], s.nodes[1]
	sim_put(&s, desk, 1)
	sim_put(&s, laptop, 2)
	sim_restart(&s, laptop, full = false)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	testing.expect(t, at.told, "never said it had said all it holds")
	at.told = false
	at.typing_due = true
	append(&at.out, ..make([]byte, OUT_LIVE + 1, context.temp_allocator))
	_ = session_output(at)
	testing.expect(t, !at.told, "said it had said all it holds while what had changed waited on live text")
	session_sent(at, len(at.out) - at.sent)
	_ = session_output(at)
	testing.expect(t, at.told, "never said so once there was room")
	free_all(context.temp_allocator)
}

@(test)
live_text_never_starves_the_rest :: proc(t: ^testing.T) {
	state := seeded(74)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 4096)
	defer sim_destroy(&s)
	seen: Seen
	defer seen_destroy(&seen)
	w, r := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	rows: [5]Id
	for &x, i in rows {
		x = put(w, u64(i) + 1)
	}
	settle(&s, &seen)
	writer := sim_client(&s, w)
	defer session_close(writer)
	reader := sim_client(&s, r)
	defer session_close(reader)
	sim_watch(reader, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
	settle(&s, &seen, writer, reader)
	big := make([]byte, 13 << 10, context.temp_allocator)
	for &b in big {
		b = 'x'
	}
	for x in rows {
		type(writer, x, 0, string(big))
	}
	take(&seen, writer)
	for i in 0 ..< 120 {
		place: [24]byte
		put_u64(place[:], LIST[0])
		put_u64(place[8:], LIST[1] + 1)
		put_u64(place[16:], u64(i))
		other := node_id(&w.node, 1)
		node_write(&w.node, {{other, PLACE, .Place, node_stamp(&w.node), place[:]}, {other, DATA + 1, .Value, node_stamp(&w.node), make([]byte, 1024, context.temp_allocator)}})
	}
	full, peer := s.links[0].a, s.links[0].b
	began := full.cursor
	back: [dynamic]byte
	defer delete(back)
	for _ in 0 ..< 200 {
		w.node.now += 40
		r.node.now += 40
		testing.expect(t, session_input(full, back[:]))
		clear(&back)
		if !full.typing_due && len(full.out) - full.sent > OUT_LIVE {
			full.typing_due = true
		}
		out := session_output(full)
		n := min(len(out), 4096)
		testing.expect(t, session_input(peer, out[:n]))
		session_sent(full, n)
		said := session_output(peer)
		append(&back, ..said)
		session_sent(peer, len(said))
	}
	testing.expectf(t, full.window.size > 0 && full.window.size <= WINDOW_START, "the window was not reckoned for a slow way: %d", full.window.size)
	testing.expectf(t, full.cursor > began, "nothing more was made of the rest: %d of %d changes said", full.cursor - began, w.node.store.events.next - began)
	free_all(context.temp_allocator)
}

@(test)
a_relay_keeps_so_much_live_text_at_most :: proc(t: ^testing.T) {
	state := seeded(75)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 0, 1, 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	testing.expect(t, at.node.keys == nil, "not a relay")
	append(&at.out, ..make([]byte, OUT_LIVE + 1, context.temp_allocator))
	body := make([]byte, 20 << 10, context.temp_allocator)
	most, gave_up := 0, false
	for i in 0 ..< 6 {
		l := Live{row = {1, u64(i)}, slot = DATA, piece = 7, body = body}
		was := len(at.live_owed)
		testing.expect(t, send_live(at, &l))
		most = max(most, len(at.live_owed), cap(at.live_owed))
		if len(at.live_owed) == 0 && was > 0 {
			gave_up = true
			testing.expectf(t, cap(at.live_owed) <= 4096, "what was given up is held still: %d", cap(at.live_owed))
		}
	}
	testing.expectf(t, most <= LIVE_OWED + 4096, "kept %d of live text", most)
	testing.expect(t, gave_up, "never gave up")
	l := Live{row = {1, 9}, slot = DATA, piece = 7, body = body[:1024]}
	testing.expect(t, send_live(at, &l) && len(at.live_owed) > 0)
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, !session_save(at, &saved), "a relay would sleep owing live text")
	unwatch :: proc(t: ^testing.T, at: ^Session, id: u64) {
		f: [dynamic]byte
		defer delete(f)
		frame := frame_begin(&f, .Unwatch)
		write_varint(&f, id)
		frame_end(&f, frame)
		testing.expect(t, session_input(at, f[:]))
	}
	unwatch(t, at, 12345)
	testing.expect(t, len(at.live_owed) > 0, "let go of live text for no watch let go of")
	testing.expect(t, len(at.watches) > 0, "the peer watches nothing")
	if len(at.watches) > 0 {
		unwatch(t, at, at.watches[0].id)
	}
	testing.expectf(t, len(at.live_owed) == 0, "kept %d of live text for a watch let go of", len(at.live_owed))
	testing.expect(t, send_live(at, &l) && len(at.live_owed) > 0)
	session_authorize(at)
	testing.expectf(t, len(at.live_owed) == 0, "kept %d of live text through what it may read being judged again", len(at.live_owed))
	clear(&at.out)
	at.sent = 0
	free_all(context.temp_allocator)
}

@(test)
live_offset_beyond_open_is_dropped :: proc(t: ^testing.T) {
	state := seeded(71)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	a, b := s.nodes[0], s.nodes[1]
	row := put(a, 1)
	ui_a := sim_client(&s, a)
	ui_b := sim_client(&s, b)
	defer session_close(ui_a)
	defer session_close(ui_b)
	sim_watch(ui_b, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
	seen: Seen
	defer seen_destroy(&seen)
	settle(&s, &seen, ui_a, ui_b)

	mark := len(seen[ui_b])
	for bad_offset in ([]u64{1 << 53, MAX_OPEN + 1}) {
		a.node.now = sim_now(&s, a)
		l := Live{row = row, slot = DATA, piece = 99, offset = bad_offset, stamp = node_live_stamp(&a.node), body = transmute([]byte)string("x")}
		keys := keyring_scope(&a.keys, 1)
		testing.expect(t, live_seal(&a.node, keys, false, &l))
		f: [dynamic]byte
		defer delete(f)
		at := frame_begin(&f, .Live)
		write_pair(&f, l.row)
		write_u8(&f, u8(l.slot))
		write_u64(&f, l.piece)
		write_varint(&f, l.offset)
		write_stamp(&f, l.stamp)
		append(&f, ..l.body)
		frame_end(&f, at)
		testing.expect(t, session_input(s.links[1].a, f[:]))
		settle(&s, &seen, ui_b)
		r := Reader{buf = seen[ui_b][mark:]}
		for r.pos < len(r.buf) {
			frame := read_bytes(&r)
			testing.expectf(t, len(frame) == 0 || Message(frame[0]) != .Live, "forwarded Live with offset %d to local client", bad_offset)
		}
		mark = len(seen[ui_b])
	}
	type(ui_a, row, 0, "ok")
	settle(&s, &seen, ui_a, ui_b)
	testing.expect_value(t, read(&seen, ui_b, row), "ok")
}
