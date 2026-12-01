#+build !js
package zsp

import "base:runtime"
import "core:hash/xxhash"
import "core:math/rand"
import "core:slice"
import "core:testing"

@(private)
random_id :: proc(space: int) -> Id {
	return {1 << 32, u64(rand.int_max(space)) + 1}
}

@(private)
seeded :: proc(seed: u64) -> rand.Default_Random_State {
	return rand.create(seed)
}

// Keys put in order before others already there, as the end of a list had first and then all that comes before it, fill
// their pages, as keys put at the end do: not each page left half empty, as splitting in halves would leave it.
@(test)
tree_runs_fill_their_pages :: proc(t: ^testing.T) {
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	defer store_close(&s)
	tr: Tree
	N :: 100_000
	for i in N ..< N + 50 {
		tree_put(&s, &tr, Key{u64(i), 0, 0, 0, 0}, {})
	}
	for i in 0 ..< N {
		tree_put(&s, &tr, Key{u64(i), 0, 0, 0, 0}, {})
	}
	// Pages of each level, the leaves first.
	pages :: proc(p: ^Pager, no: Page_No, count: ^[8]int) {
		pg := page(p, no)
		count[pg.level] += 1
		if pg.level > 0 {
			for b in pg.branch[:pg.count] {
				pages(p, b.child, count)
			}
		}
	}
	scan := tree_scan(&s, tr, KEY_MIN, KEY_MAX)
	want := u64(0)
	for leaf in tree_next(&scan) {
		testing.expect_value(t, leaf.key[0], want)
		want += 1
	}
	testing.expect_value(t, want, N + 50)
	count: [8]int
	pages(&s, tr.root, &count)
	least := (N + 50 + LEAF_CAP - 1) / LEAF_CAP
	testing.expectf(t, count[0] <= least + 2, "%d leaves, where %d would hold them", count[0], least)
	above := (count[0] + BRANCH_CAP - 1) / BRANCH_CAP
	testing.expectf(t, count[1] <= above + 2, "%d branches above the leaves, where %d would hold them", count[1], above)
}

@(test)
tree_matches_model :: proc(t: ^testing.T) {
	state := seeded(1)
	context.random_generator = rand.default_random_generator(&state)
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	defer store_close(&s)

	model: map[Key]Print
	defer delete(model)
	tr: Tree
	for round in 0 ..< 40_000 {
		k := Key{u64(rand.int_max(40)), 0, u64(rand.int_max(200)), 0, 1}
		if rand.float32() < (0.6 if round < 25_000 else 0.3) {
			v := Print{rand.uint64(), rand.uint64()}
			tree_put(&s, &tr, k, v)
			model[k] = v
		} else {
			testing.expect_value(t, tree_delete(&s, &tr, k), k in model)
			delete_key(&model, k)
		}
		if round % 1000 != 0 {
			continue
		}
		keys, _ := slice.map_keys(model, context.temp_allocator)
		slice.sort_by(keys, proc(a, b: Key) -> bool {return key_less(a, b)})
		scan := tree_scan(&s, tr, KEY_MIN, KEY_MAX)
		for want, i in keys {
			got, ok := tree_next(&scan)
			testing.expect(t, ok && got.key == want && got.val == model[want])
			if i % 97 == 0 {
				at, found := tree_select(&s, tr, i)
				testing.expect(t, found && at == want)
			}
		}
		_, more := tree_next(&scan)
		testing.expect(t, !more)

		lo, hi := Key{0 = u64(rand.int_max(40))}, Key{0 = u64(rand.int_max(40))}
		want: Sum
		for k2 in keys {
			if !key_less(k2, lo) && key_less(k2, hi) {
				want.count += 1
				want.print += model[k2]
			}
		}
		testing.expect_value(t, tree_range(&s, tr, lo, hi), want)
		free_all(context.temp_allocator)
	}
}

@(private)
random_cell :: proc(rows, times: int) -> (c: Cell) {
	body := make([]byte, 40, context.temp_allocator)
	for &b in body {
		b = byte(rand.uint32())
	}
	c = {row = random_id(rows), stamp = {u64(rand.int_max(times)) + 1, rand.uint64() % 4}, body = body}
	switch r := rand.int_max(100); {
	case r < 1:
		c.kind, c.slot, c.body = .Grave, GRAVE, body[:16]
	case r < 30:
		c.kind, c.slot = .Place, PLACE + Slot(rand.int_max(3))
		put_u64(body, 1 << 32 | u64(rand.int_max(5)))
		put_u64(body[8:], 1)
		put_u64(body[16:], u64(rand.int_max(10)))
	case r < 60:
		c.kind, c.slot = .Value, DATA + Slot(rand.int_max(3))
	case:
		c.kind, c.slot = .Piece, DATA + Slot(rand.int_max(3))
	}
	return
}

@(private)
Census :: struct {
	shelf, cells: Sum,
	bodies:       u64,
}

@(private)
census :: proc(s: ^Store, shelved := false, reader: ^Sim_Node = nil) -> (c: Census) {
	c.shelf = store_range(s, KEY_MIN, KEY_MAX)
	scan := tree_scan(s, s.cells, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		cell, at := cell_unkey(leaf)
		if shelved && row_places(s, cell.row).count == 0 {
			continue // it is nowhere, and may differ there
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		cell.body = log_bytes(s, at.off, at.len)
		c.cells.print += cell_print(&cell)
		if reader != nil {
			_ = cell_open(&reader.keys, &reader.node.roster, &cell) // what it says, however it was sealed
		}
		c.bodies += xxhash.XXH64(cell.body) * cell.stamp.salt
		c.cells.count += 1
	}
	return
}

// Merge is commutative, associative and idempotent: any order, any batching, any repetition.
@(test)
merge_is_order_free :: proc(t: ^testing.T) {
	state := seeded(2)
	context.random_generator = rand.default_random_generator(&state)
	for _ in 0 ..< 60 {
		cells := make([]Cell, 300)
		defer delete(cells)
		for &c in cells {
			c = random_cell(6, 50)
			// Equal identity implies equal content, as stamps guarantee in real use.
			c.stamp.salt = rand.uint64()
		}
		// Bundle some pieces, sometimes twice over.
		pieces: [dynamic]Stamp
		defer delete(pieces)
		for &c, i in cells {
			if i % 10 != 0 || c.kind != .Piece {
				continue
			}
			clear(&pieces)
			for other, j in cells {
				if j % 10 != 0 && other.kind == .Piece && other.row == c.row && other.slot == c.slot && stamp_less(other.stamp, c.stamp) && rand.int_max(2) == 0 {
					append(&pieces, other.stamp)
				}
			}
			if len(pieces) > 0 {
				slice.sort_by(pieces[:], proc(a, b: Stamp) -> bool {return stamp_less(a, b)})
				c.kind = .Bundle
				c.body = make([]byte, 4 + 16 * len(pieces), context.temp_allocator)
				put_u32(c.body, u32(len(pieces)))
				for p, k in pieces {
					put_u64(c.body[4 + k * 16:], p.time)
					put_u64(c.body[12 + k * 16:], p.salt)
				}
			}
		}
		want: Census
		for round in 0 ..< 3 {
			rand.shuffle(cells)
			m: Memory_Disk
			defer memory_disk_destroy(&m)
			s: Store
			testing.expect(t, store_open(&s, memory_disk(&m)))
			defer store_close(&s)
			for i := 0; i < len(cells); {
				n := min(1 + rand.int_max(20), len(cells) - i)
				store_commit(&s, cells[i:][:n])
				i += n
			}
			store_commit(&s, cells)
			testing.expect_value(t, store_commit(&s, cells), 0)
			got := census(&s)
			if round == 0 {
				want = got
			}
			testing.expect_value(t, got, want)
		}
		free_all(context.temp_allocator)
	}
}

// Every shelf entry's fingerprint equals its row's cells, and rows sit exactly where they say.
@(private)
check_shelf :: proc(t: ^testing.T, s: ^Store) {
	expect := 0
	scan := tree_scan(s, s.cells, KEY_MIN, KEY_MAX)
	last: Id
	for leaf in tree_next(&scan) {
		row := Id{leaf.key[0], leaf.key[1]}
		if row == last {
			continue
		}
		last = row
		places := row_places(s, row)
		expect += places.count
		for k in places.keys[:places.count] {
			v, ok := tree_get(s, s.shelf, k)
			testing.expect(t, ok && v == row_print(s, row))
		}
	}
	testing.expect_value(t, store_range(s, KEY_MIN, KEY_MAX).count, expect)
}

@(test)
store_survives_crashes :: proc(t: ^testing.T) {
	FIRST :: #config(ZSP_CRASHES_FIRST, 0)
	for seed in FIRST ..< FIRST + #config(ZSP_CRASHES_SEEDS, 1) {
		sweep_seed(t, "ZSP_CRASHES_FIRST", "ZSP_CRASHES_SEEDS", u64(seed))
		state := seeded(u64(seed) + 3)
		context.random_generator = rand.default_random_generator(&state)
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		s: Store
		testing.expect(t, store_open(&s, memory_disk(&m)))
		for round in 0 ..< 400 {
			cells: [8]Cell
			for &c in cells {
				c = random_cell(400, 1_000_000)
			}
			store_commit(&s, cells[:])
			switch r := rand.int_max(30); {
			case r < 3:
				testing.expect(t, store_checkpoint(&s))
			case r < 6:
				store_flush(&s)
				want := census(&s)
				store_close(&s)
				testing.expect(t, store_open(&s, memory_disk(&m)))
				testing.expect_value(t, census(&s), want)
				check_waste(t, &s, &m) // replayed, and evacuated again what a crash had it evacuate again
			}
			if round % 50 == 0 {
				check_shelf(t, &s)
			}
			free_all(context.temp_allocator)
		}
		store_close(&s)
	}
}

@(test)
torn_tail_is_discarded :: proc(t: ^testing.T) {
	state := seeded(4)
	context.random_generator = rand.default_random_generator(&state)
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	one := random_cell(400, 1000)
	store_commit(&s, {one})
	store_flush(&s)
	want := census(&s)
	two := random_cell(400, 1000)
	two.row = {1 << 32, 999}
	store_commit(&s, {two})
	store_flush(&s)
	store_close(&s)
	seg := &m.log[0]
	resize(seg, len(seg) - 3)
	testing.expect(t, store_open(&s, memory_disk(&m)))
	testing.expect_value(t, census(&s), want)
	// And the store goes on writing where the torn record was.
	store_commit(&s, {two})
	store_flush(&s)
	want = census(&s)
	store_close(&s)
	testing.expect(t, store_open(&s, memory_disk(&m)))
	testing.expect_value(t, census(&s), want)
	store_close(&s)
}

@(test)
waste_is_reclaimed :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	body: [SEGMENT / 256]byte
	for i in 0 ..< 3000 { // a dozen segments of overwrites of 32 rows
		body[0] = byte(i)
		c := Cell{{1 << 32 | u64(i % 32), 1}, DATA, .Value, {u64(i) + 1, 0}, body[:]}
		store_commit(&s, {c})
		store_flush(&s)
		if store_wants_checkpoint(&s) {
			store_checkpoint(&s)
		}
	}
	store_checkpoint(&s)
	testing.expect(t, len(m.log) <= 4)
	want := census(&s)
	testing.expect_value(t, want.cells.count, 32)
	store_close(&s)
	testing.expect(t, store_open(&s, memory_disk(&m)))
	testing.expect_value(t, census(&s), want)
	store_close(&s)
}

// A store written in an earlier format, whose pages cannot be read as these are, is made again from its log.
@(test)
older_store_is_made_again :: proc(t: ^testing.T) {
	state := seeded(6)
	context.random_generator = rand.default_random_generator(&state)
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	for _ in 0 ..< 300 {
		cells: [8]Cell
		for &c in cells {
			c = random_cell(400, 1_000_000)
		}
		store_commit(&s, cells[:])
		if rand.int_max(20) == 0 {
			testing.expect(t, store_checkpoint(&s))
		}
		free_all(context.temp_allocator)
	}
	testing.expect(t, store_checkpoint(&s))
	want := census(&s)
	store_close(&s)
	// As the last format left it: other magic, and pages laid out otherwise.
	for no, pg in m.pages {
		bytes := ([^]byte)(pg)[:size_of(Page)]
		if no < HEADER_PAGES {
			bytes[7] = '2'
			h := (^Header)(pg)
			h.sum = header_sum(h)
		} else {
			for &b in bytes {
				b = byte(rand.uint32())
			}
		}
	}
	testing.expect(t, store_open(&s, memory_disk(&m)))
	testing.expect_value(t, census(&s), want)
	check_shelf(t, &s)
	testing.expect(t, store_checkpoint(&s))
	store_close(&s)
	testing.expect(t, store_open(&s, memory_disk(&m)))
	testing.expect_value(t, census(&s), want)
	store_close(&s)
}

// Where the disk syncs without the store waiting, a sync counts only what was written before it began, and only once
// the disk says it is done: what is written meanwhile waits for the next, begun as soon as that one is done; and one
// that fails fails the store, counting nothing.
@(test)
async_sync_counts_only_what_it_began_with :: proc(t: ^testing.T) {
	Asked :: struct {
		using m: Memory_Disk,
		tokens:  [dynamic]u64, // begun, not yet answered
	}
	a: Asked
	defer memory_disk_destroy(&a.m)
	defer delete(a.tokens)
	disk := memory_disk(&a.m)
	disk.data = &a
	disk.log_sync_start = proc(data: rawptr, token: u64) -> bool {
		append(&(^Asked)(data).tokens, token)
		return true
	}
	s: Store
	testing.expect(t, store_open(&s, disk))
	defer store_close(&s)
	body := [4]byte{1, 2, 3, 4}
	cell :: proc(n: u64, body: []byte) -> Cell {return {row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {n, 0}, body = body}}
	testing.expect(t, store_commit(&s, {cell(1, body[:])}) == 1)
	testing.expect(t, store_sync_start(&s))
	first := store_tail(&s)
	testing.expect_value(t, len(a.tokens), 1)
	testing.expect(t, store_flying(&s) && s.synced < first) // nothing counted on yet
	testing.expect(t, store_commit(&s, {cell(2, body[:])}) == 1)
	testing.expect(t, store_sync_start(&s)) // one at a time: this waits for the first to be done
	testing.expect_value(t, len(a.tokens), 1)
	testing.expect(t, store_disk_synced(&s, a.tokens[0] + 1000, true)) // another's: passed over
	testing.expect(t, s.synced < first)
	testing.expect(t, store_disk_synced(&s, pop(&a.tokens), true))
	testing.expect_value(t, s.synced, first) // as far as it reached, and no further
	testing.expect_value(t, len(a.tokens), 1) // and the next begun at once
	testing.expect(t, store_disk_synced(&s, pop(&a.tokens), true))
	testing.expect_value(t, s.synced, store_tail(&s))
	testing.expect(t, !store_flying(&s))
	testing.expect(t, store_commit(&s, {cell(3, body[:])}) == 1)
	testing.expect(t, store_sync_start(&s))
	before := s.synced
	testing.expect(t, !store_disk_synced(&s, pop(&a.tokens), false))
	testing.expect(t, s.failed && s.synced == before)
}

// A client's writes are acknowledged as far as a sync under way reaches, once it is done, though more came meanwhile:
@(private = "file")
ack_write :: proc(x: ^Sim_Node, c: ^Reader_Client, seq: u64) {
	x.node.now += 1000
	row := node_id(&x.node, 1)
	body: [24]byte
	list := list_tag(keyring_scope(&x.keys, 1), "a")
	put_u64(body[:], list[0])
	put_u64(body[8:], list[1])
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Cells)
	write_varint(&w, seq)
	place := Cell{row, 1, .Place, node_stamp(&x.node), body[:]}
	write_cell(&w, &place, false)
	frame_end(&w, at)
	session_input(c.s, w[:])
}
@(private = "file")
ack_heard :: proc(c: ^Reader_Client) -> (seq: u64) {
	out := session_output(c.s)
	r := Reader{buf = out}
	for r.pos < len(out) {
		frame := read_bytes(&r)
		if Message(frame[0]) == .Ack {
			f := Reader{buf = frame[1:]}
			seq = read_varint(&f)
		}
	}
	session_sent(c.s, len(out))
	return
}

// else, where something more comes before every sync is done, as from a client writing steadily, nothing would be.
@(test)
acknowledged_as_far_as_a_sync_reaches :: proc(t: ^testing.T) {
	state := seeded(41)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	x := s.nodes[0]
	@(static) tokens: [dynamic]u64
	defer delete(tokens)
	x.node.store.disk.log_sync_start = proc(_: rawptr, token: u64) -> bool {
		append(&tokens, token)
		return true
	}
	c := reader_open(x, "as ann")
	defer reader_close(&c)
	_ = ack_heard(&c)
	ack_write(x, &c, 1)
	testing.expect(t, store_sync_start(&x.node.store) && len(tokens) == 1)
	ack_write(x, &c, 2) // while the sync is under way
	testing.expect_value(t, ack_heard(&c), 0)
	testing.expect(t, store_disk_synced(&x.node.store, pop(&tokens), true))
	testing.expect_value(t, ack_heard(&c), 1) // what the sync reached, and not what came after
	testing.expect(t, store_sync_start(&x.node.store))
	testing.expect(t, store_disk_synced(&x.node.store, pop(&tokens), true))
	testing.expect_value(t, ack_heard(&c), 2)
}

// Each of a client's Cells refused is named by the Ack that covers it, and by no other, though an Ack covers what a sync
// under way reaches, and the one after it the rest: two refused for one row, either side of that line, are each named by
// their own. Named by the row once, as the first was, the second would be said to be durable.
@(test)
refused_each_by_the_ack_that_covers_it :: proc(t: ^testing.T) {
	state := seeded(44)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	x := s.nodes[0]
	@(static) tokens: [dynamic]u64
	defer delete(tokens)
	x.node.store.disk.log_sync_start = proc(_: rawptr, token: u64) -> bool {
		append(&tokens, token)
		return true
	}
	c, other := reader_open(x, "as ann"), reader_open(x, "as bob")
	defer reader_close(&c)
	defer reader_close(&other)
	reader_hear(t, &c)
	reader_hear(t, &other)
	nowhere := Id{u64(Scope(77)) << 32, 1} // a scope this node may not write in
	refused :: proc(x: ^Sim_Node, c: ^Reader_Client, row: Id) {
		x.node.now += 1000
		c.seq += 1
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Cells)
		write_varint(&w, c.seq)
		cell := Cell{row, 16, .Value, node_stamp(&x.node), nil}
		write_cell(&w, &cell, false)
		frame_end(&w, at)
		session_input(c.s, w[:])
	}
	_ = reader_write(x, &c, 1, "taken")
	testing.expect(t, store_sync_start(&x.node.store) && len(tokens) == 1)
	refused(x, &c, nowhere) // 2, which that sync makes as durable as all before it
	_ = reader_write(x, &other, 1, "another's") // after it began: so 3, below, waits for the next
	refused(x, &c, nowhere) // 3
	reader_hear(t, &c)
	testing.expect_value(t, c.acked, 0)
	testing.expect(t, store_disk_synced(&x.node.store, pop(&tokens), true))
	reader_hear(t, &c)
	testing.expectf(t, c.acked == 2 && slice.equal(c.refused[:], []u64{2}), "acknowledged %v, refused %v", c.acked, c.refused[:])
	testing.expect(t, store_sync_start(&x.node.store) && store_disk_synced(&x.node.store, pop(&tokens), true))
	reader_hear(t, &c)
	testing.expectf(t, c.acked == 3 && slice.equal(c.refused[:], []u64{2, 3}), "acknowledged %v, refused %v", c.acked, c.refused[:])
	testing.expect(t, !c.s.closing)
}

// A client's Cells are numbered each after the one before, from 1: one numbered otherwise is malformed, and ends its
// session, rather than have an Ack say less than was taken, name what it refused twice, or what an Ack said already.
@(test)
cells_numbered_out_of_turn_are_malformed :: proc(t: ^testing.T) {
	state := seeded(45)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	x := s.nodes[0]
	nowhere := Id{u64(Scope(77)) << 32, 1} // a scope this node may not write in
	refused :: proc(x: ^Sim_Node, c: ^Reader_Client, row: Id) {
		x.node.now += 1000
		c.seq += 1
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Cells)
		write_varint(&w, c.seq)
		cell := Cell{row, 16, .Value, node_stamp(&x.node), nil}
		write_cell(&w, &cell, false)
		frame_end(&w, at)
		session_input(c.s, w[:])
	}
	for how in ([]string{"lower, refused", "the same, refused", "the same, taken", "0", "lower after an Ack"}) {
		c := reader_open(x, "as ann")
		defer reader_close(&c)
		reader_hear(t, &c)
		switch how {
		case "0":
			c.seq = max(u64) // so that it is 0, as one more wraps
			_ = reader_write(x, &c, 1, "zero")
		case "lower, refused":
			c.seq = 9
			_ = reader_write(x, &c, 1, "ten")
			c.seq = 4
			refused(x, &c, nowhere) // 5
		case "the same, refused":
			refused(x, &c, nowhere)
			c.seq -= 1
			refused(x, &c, nowhere)
		case "the same, taken":
			_ = reader_write(x, &c, 1, "one")
			c.seq -= 1
			_ = reader_write(x, &c, 1, "one again")
		case "lower after an Ack":
			c.seq = 19
			_ = reader_write(x, &c, 1, "twenty")
			testing.expect(t, node_sync(&x.node))
			reader_hear(t, &c)
			testing.expect_value(t, c.acked, 20)
			c.seq = 14
			refused(x, &c, nowhere) // 15
		}
		testing.expectf(t, c.s.closing && c.s.fault == .Malformed, "%s: %v, %v", how, c.s.closing, c.s.fault)
	}
}

// Once storage has failed, nothing more is said: no acknowledgement, of what was synced before or not, and nothing else,
// whatever path asks, as what was written may be lost.
@(test)
nothing_is_said_once_storage_failed :: proc(t: ^testing.T) {
	state := seeded(42)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	x := s.nodes[0]
	c := reader_open(x, "as ann")
	defer reader_close(&c)
	_ = session_output(c.s)
	session_sent(c.s, len(session_output(c.s)))
	reader_write(x, &c, 1, "one")
	testing.expect(t, store_sync(&x.node.store))
	x.node.failed = true // as a checkpoint after it might find
	testing.expect_value(t, len(session_output(c.s)), 0)
	testing.expect_value(t, len(session_queued(c.s)), 0)
}

// What is durable is acknowledged at the next output, though more came in the meanwhile, as the loop has it: a sync
// done, then what the network brought, then what is said. A writer whose next frame always comes before that is
// acknowledged as each sync is done, never left waiting on one that is overtaken in turn.
@(test)
acknowledged_once_durable_though_more_came :: proc(t: ^testing.T) {
	state := seeded(43)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	x := s.nodes[0]
	@(static) tokens: [dynamic]u64
	defer delete(tokens)
	x.node.store.disk.log_sync_start = proc(_: rawptr, token: u64) -> bool {
		append(&tokens, token)
		return true
	}
	c := reader_open(x, "as ann")
	defer reader_close(&c)
	_ = ack_heard(&c)
	seq := u64(1)
	ack_write(x, &c, seq)
	for round in 0 ..< 10 {
		testing.expect(t, store_sync_start(&x.node.store) && len(tokens) == 1)
		testing.expect(t, store_disk_synced(&x.node.store, pop(&tokens), true))
		seq += 1
		ack_write(x, &c, seq) // before anything is said
		testing.expectf(t, ack_heard(&c) == seq - 1, "round %d: what was durable is acknowledged", round)
	}
	// And so when the sync was one waited for.
	testing.expect(t, store_sync(&x.node.store))
	seq += 1
	ack_write(x, &c, seq)
	testing.expect_value(t, ack_heard(&c), seq - 1)
}

// Mirrors host/disk.odin's mapping contract: pages written by page_write are only visible through disk.page
// once page_sync or page_sync_start succeeds and remaps the file.
@(private)
Mapped_Disk :: struct {
	m:           Memory_Disk,
	mapped:      Page_No,
	fail_start:  bool,
	fail_sync:   bool,
}

@(private)
mapped_disk :: proc(d: ^Mapped_Disk, async: bool) -> Disk {
	disk := memory_disk(&d.m)
	disk.data = d
	disk.log_write = proc(data: rawptr, off: u64, bytes: []byte) -> bool {
		d := (^Mapped_Disk)(data)
		return memory_disk(&d.m).log_write(&d.m, off, bytes)
	}
	disk.log_read = proc(data: rawptr, off: u64, into: []byte) -> Log_Read {
		d := (^Mapped_Disk)(data)
		return memory_disk(&d.m).log_read(&d.m, off, into)
	}
	disk.log_end = proc(data: rawptr) -> (u64, bool) {
		d := (^Mapped_Disk)(data)
		return memory_disk(&d.m).log_end(&d.m)
	}
	disk.log_drop = proc(data: rawptr, seg: u64) {
		d := (^Mapped_Disk)(data)
		memory_disk(&d.m).log_drop(&d.m, seg)
	}
	disk.log_truncate = proc(data: rawptr, off: u64) {
		d := (^Mapped_Disk)(data)
		memory_disk(&d.m).log_truncate(&d.m, off)
	}
	disk.log_sync = proc(data: rawptr) -> bool {
		d := (^Mapped_Disk)(data)
		return memory_disk(&d.m).log_sync(&d.m)
	}
	disk.page = proc(data: rawptr, no: Page_No) -> ^Page {
		d := (^Mapped_Disk)(data)
		if no >= d.mapped {
			return nil
		}
		return d.m.pages[no]
	}
	disk.page_write = proc(data: rawptr, no: Page_No, bytes: []byte) -> bool {
		d := (^Mapped_Disk)(data)
		return memory_disk(&d.m).page_write(&d.m, no, bytes)
	}
	disk.page_sync = proc(data: rawptr) -> bool {
		d := (^Mapped_Disk)(data)
		if d.fail_sync {
			return false
		}
		for no in d.m.pages {
			d.mapped = max(d.mapped, no + 1)
		}
		return true
	}
	if async {
		disk.log_sync_start = proc(_: rawptr, _: u64) -> bool {
			return true
		}
		disk.page_sync_start = proc(data: rawptr, _: u64) -> bool {
			d := (^Mapped_Disk)(data)
			if d.fail_start {
				return false
			}
			for no in d.m.pages {
				d.mapped = max(d.mapped, no + 1)
			}
			return true
		}
	}
	return disk
}

// When page_sync_start or page_sync fails right after point_write, the mapping does not cover the newly written
// pages yet: s.dirty must still hold them so subsequent page() / tree reads do not return nil.
@(test)
checkpoint_sync_fail_keeps_dirty_pages :: proc(t: ^testing.T) {
	for async in ([]bool{true, false}) {
		d: Mapped_Disk
		defer memory_disk_destroy(&d.m)
		s: Store
		testing.expect(t, store_open(&s, mapped_disk(&d, async)))
		defer store_close(&s)

		row := Id{1, 1}
		cell := Cell{row, 16, .Value, {10, 1}, transmute([]byte)string("val")}
		testing.expect(t, store_commit(&s, {cell}) > 0)
		key := cell_key(row, 16, .Value, {10, 1})
		_, found := tree_get(&s, s.cells, key)
		testing.expect(t, found)

		if async {
			d.fail_start = true
			testing.expect(t, !store_checkpoint_start(&s))
			testing.expect_value(t, s.flight.step, type_of(s.flight.step).None)
		} else {
			d.fail_sync = true
			testing.expect(t, !store_checkpoint(&s))
		}
		testing.expect(t, s.failed)
		testing.expectf(t, page(&s, s.cells.root) != nil, "async=%v: root page nil after sync failure", async)
		_, still_found := tree_get(&s, s.cells, key)
		testing.expectf(t, still_found, "async=%v: tree_get lost key after sync failure", async)
	}
}

// A truncated or corrupted tree page must fail store_open cleanly instead of segfaulting or reading out of bounds
// inside find_free.
@(test)
truncated_tree_fails_cleanly_on_open :: proc(t: ^testing.T) {
	make_tree :: proc(t: ^testing.T, m: ^Memory_Disk) -> Page_No {
		s: Store
		testing.expect(t, store_open(&s, memory_disk(m)))
		defer store_close(&s)
		// Enough cells to make a 2-level tree (root is a branch).
		for i in u64(1) ..= 100 {
			c := Cell{{1, i}, 16, .Value, {i, 1}, transmute([]byte)string("val")}
			testing.expect(t, store_commit(&s, {c}) > 0)
		}
		testing.expect(t, store_checkpoint(&s))
		root := s.cells.root
		testing.expect(t, page(&s, root).level >= 1)
		return root
	}

	// 1. Truncated root page (page() returns nil).
	{
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		root := make_tree(t, &m)
		free(m.pages[root])
		delete_key(&m.pages, root)
		s: Store
		testing.expect(t, !store_open(&s, memory_disk(&m)))
		testing.expect(t, s.failed)
		store_close(&s)
	}

	// 2. Corrupt branch count (> BRANCH_CAP).
	{
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		root := make_tree(t, &m)
		m.pages[root].count = BRANCH_CAP + 10
		s: Store
		testing.expect(t, !store_open(&s, memory_disk(&m)))
		testing.expect(t, s.failed)
		store_close(&s)
	}

	// 3. Corrupt branch level (>= MAX_DEPTH) and cycle (child points back to root).
	for kind in ([]string{"level", "cycle", "header_child", "oob_child", "zero_branch"}) {
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		root := make_tree(t, &m)
		switch kind {
		case "level":
			m.pages[root].level = MAX_DEPTH
		case "cycle":
			m.pages[root].branch[0].child = root
		case "header_child":
			m.pages[root].branch[0].child = 0
		case "oob_child":
			m.pages[root].branch[0].child = 999_999
		case "zero_branch":
			m.pages[root].count = 0
		}
		s: Store
		testing.expectf(t, !store_open(&s, memory_disk(&m)), "%s: store_open should fail", kind)
		testing.expectf(t, s.failed, "%s: s.failed should be set", kind)
		store_close(&s)
	}
}

// A truncated leaf or corrupted page reached during tree reads/writes must fail the store cleanly instead of
// segfaulting or panicking out of bounds.
@(test)
corrupt_or_truncated_tree_ops_fail_cleanly :: proc(t: ^testing.T) {
	for kind in ([]string{"missing_leaf", "bad_leaf_count", "bad_child_level", "bad_branch_count", "cycle_branch"}) {
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		s: Store
		testing.expect(t, store_open(&s, memory_disk(&m)))
		for i in u64(1) ..= 100 {
			c := Cell{{1, i}, 16, .Value, {i, 1}, transmute([]byte)string("val")}
			testing.expect(t, store_commit(&s, {c}) > 0)
		}
		testing.expect(t, store_checkpoint(&s))
		root := s.cells.root
		testing.expect(t, page(&s, root).level >= 1)
		child := page(&s, root).branch[0].child
		first_key := cell_key({1, 1}, 16, .Value, {1, 1})

		switch kind {
		case "missing_leaf":
			free(m.pages[child])
			delete_key(&m.pages, child)
		case "bad_leaf_count":
			m.pages[child].count = LEAF_CAP + 20
		case "bad_child_level":
			m.pages[child].level = 5
		case "bad_branch_count":
			m.pages[root].count = BRANCH_CAP + 20
		case "cycle_branch":
			m.pages[root].branch[0].child = root
		}

		s.failed = false
		_, _ = tree_get(&s, s.cells, first_key)
		testing.expectf(t, s.failed, "%s: tree_get did not fail", kind)

		s.failed = false
		_ = tree_prefix(&s, s.cells, first_key)
		testing.expectf(t, s.failed, "%s: tree_prefix did not fail", kind)

		s.failed = false
		_, _ = tree_select(&s, s.cells, 0)
		testing.expectf(t, s.failed, "%s: tree_select did not fail", kind)

		s.failed = false
		cur := tree_scan(&s, s.cells, KEY_MIN, KEY_MAX)
		for _, ok := tree_next(&cur); ok; _, ok = tree_next(&cur) {}
		testing.expectf(t, s.failed, "%s: tree_scan/tree_next did not fail", kind)

		s.failed = false
		tree_put(&s, &s.cells, first_key, {99, 99})
		testing.expectf(t, s.failed, "%s: tree_put did not fail", kind)

		s.failed = false
		_ = tree_delete(&s, &s.cells, first_key)
		testing.expectf(t, s.failed, "%s: tree_delete did not fail", kind)

		store_close(&s)
	}

	// Specifically exercise tree_next stepping onto a missing second leaf after tree_scan succeeded on the first.
	{
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		s: Store
		testing.expect(t, store_open(&s, memory_disk(&m)))
		defer store_close(&s)
		for i in u64(1) ..= 100 {
			c := Cell{{1, i}, 16, .Value, {i, 1}, transmute([]byte)string("val")}
			testing.expect(t, store_commit(&s, {c}) > 0)
		}
		testing.expect(t, store_checkpoint(&s))
		root := s.cells.root
		testing.expect(t, page(&s, root).level >= 1 && page(&s, root).count >= 2)
		second := page(&s, root).branch[1].child
		free(m.pages[second])
		delete_key(&m.pages, second)

		cur := tree_scan(&s, s.cells, KEY_MIN, KEY_MAX)
		testing.expect(t, !s.failed)
		seen := 0
		for _, ok := tree_next(&cur); ok; _, ok = tree_next(&cur) {
			seen += 1
		}
		testing.expect(t, seen > 0)
		testing.expect(t, s.failed)
	}
}


// Once a store has failed, store_flush and store_sync must return false even when caught up,
// and store_commit must refuse new cells without mutating the buffer or trees.
@(test)
store_commit_and_sync_fail_when_store_failed :: proc(t: ^testing.T) {
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	defer store_close(&s)

	first := Cell{{1, 1}, 16, .Value, {10, 1}, transmute([]byte)string("one")}
	testing.expect_value(t, store_commit(&s, {first}), 1)
	testing.expect(t, store_sync(&s))

	s.failed = true
	testing.expect(t, !store_flush(&s), "store_flush returned true while s.failed")
	testing.expect(t, !store_sync(&s), "store_sync returned true while s.failed")

	tail_before := store_tail(&s)
	buf_before := len(s.buf)
	root_before := s.cells.root
	second := Cell{{1, 2}, 16, .Value, {20, 1}, transmute([]byte)string("two")}
	testing.expect_value(t, store_commit(&s, {second}), 0)
	testing.expect_value(t, store_tail(&s), tail_before)
	testing.expect_value(t, len(s.buf), buf_before)
	testing.expect_value(t, s.cells.root, root_before)
	_, found := tree_get(&s, s.cells, cell_key({1, 2}, 16, .Value, {20, 1}))
	testing.expect(t, !found)
}

// If flushing the ROLLED marker fails inside log_roll, the marker must not stay dangling in s.buf.
@(test)
log_roll_flush_failure_leaves_no_dangling_rolled :: proc(t: ^testing.T) {
	Roll_Disk :: struct {
		m:          Memory_Disk,
		fail_write: bool,
	}
	rd: Roll_Disk
	defer memory_disk_destroy(&rd.m)
	disk := memory_disk(&rd.m)
	disk.data = &rd
	disk.log_write = proc(data: rawptr, off: u64, bytes: []byte) -> bool {
		d := (^Roll_Disk)(data)
		if d.fail_write {
			return false
		}
		return memory_disk(&d.m).log_write(&d.m, off, bytes)
	}
	disk.log_read = proc(data: rawptr, off: u64, into: []byte) -> Log_Read {
		d := (^Roll_Disk)(data)
		return memory_disk(&d.m).log_read(&d.m, off, into)
	}
	disk.log_end = proc(data: rawptr) -> (u64, bool) {
		d := (^Roll_Disk)(data)
		return memory_disk(&d.m).log_end(&d.m)
	}
	disk.log_drop = proc(data: rawptr, seg: u64) {
		d := (^Roll_Disk)(data)
		memory_disk(&d.m).log_drop(&d.m, seg)
	}
	disk.log_truncate = proc(data: rawptr, off: u64) {
		d := (^Roll_Disk)(data)
		memory_disk(&d.m).log_truncate(&d.m, off)
	}
	disk.log_sync = proc(data: rawptr) -> bool {
		d := (^Roll_Disk)(data)
		return memory_disk(&d.m).log_sync(&d.m)
	}
	disk.page = proc(data: rawptr, no: Page_No) -> ^Page {
		return (^Roll_Disk)(data).m.pages[no]
	}
	disk.page_write = proc(data: rawptr, no: Page_No, bytes: []byte) -> bool {
		d := (^Roll_Disk)(data)
		return memory_disk(&d.m).page_write(&d.m, no, bytes)
	}
	disk.page_sync = proc(data: rawptr) -> bool {
		d := (^Roll_Disk)(data)
		return memory_disk(&d.m).page_sync(&d.m)
	}

	s: Store
	testing.expect(t, store_open(&s, disk))
	defer store_close(&s)

	// Fill segment 0 until fewer than 200 bytes remain, leaving room for RECORD_HEAD (8 bytes) so log_roll appends ROLLED.
	payload := make([]byte, 4096, context.temp_allocator)
	seq := u64(1)
	for SEGMENT - store_tail(&s) % SEGMENT > 5000 {
		c := Cell{{1, seq}, 16, .Value, {seq, 1}, payload}
		testing.expect_value(t, store_commit(&s, {c}), 1)
		seq += 1
	}
	testing.expect(t, store_flush(&s))
	rem := SEGMENT - store_tail(&s) % SEGMENT
	testing.expect(t, rem >= RECORD_HEAD)

	tail_before := store_tail(&s)
	buf_before := len(s.buf)
	rd.fail_write = true
	big := make([]byte, int(rem) + 128, context.temp_allocator)
	c := Cell{{1, seq}, 16, .Value, {seq, 1}, big}
	testing.expect_value(t, store_commit(&s, {c}), 0)
	testing.expect(t, s.failed)
	testing.expect_value(t, len(s.buf), buf_before)
	testing.expect_value(t, store_tail(&s), tail_before)
}

// store_checkpoint failures in node_retain, retain_done, and node_level must not be ignored.
@(test)
checkpoint_failure_checked_in_retain_and_node_level :: proc(t: ^testing.T) {
	// 1. node_retain: if the unsaved-ages checkpoint fails, do not proceed to prune data.
	{
		state := seeded(61)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 0, partial = 1, relays = 0, ring = 64)
		defer sim_destroy(&s)
		x := s.nodes[0]
		t0 := x.node.now
		node_keep(&x.node, {age = 10_000, bytes = 1 << 20})

		list := List{1 << 32, 7}
		row := Id{1 << 32, 1}
		body: [24]byte
		put_u64(body[0:], list[0])
		put_u64(body[8:], list[1])
		put_u64(body[16:], 1)
		cell := Cell{row, PLACE, .Place, {t0, 1}, body[:]}
		testing.expect_value(t, store_commit(&x.node.store, {cell}), 1)
		used_now(&x.node, list)
		testing.expect(t, x.node.retain.unsaved != 0)

		// Advance past both RETAIN_SAVE and keep.age, then fail disk syncs.
		x.node.now = t0 + 20_000
		x.disk.fail = true
		testing.expect(t, !node_retain(&x.node))
		testing.expect(t, x.node.failed)
		testing.expect(t, !x.node.retain.running)
		testing.expect_value(t, x.node.forgot, u64(0))
		testing.expect_value(t, node_retain_due(&x.node), u64(0))
	}

	// 2. retain_done: if the post-prune checkpoint fails, do not clear n.used or schedule another due time.
	{
		state := seeded(62)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 0, partial = 1, relays = 0, ring = 64)
		defer sim_destroy(&s)
		x := s.nodes[0]
		t0 := x.node.now
		node_keep(&x.node, {age = 10_000, bytes = 0})

		list := List{1 << 32, 9}
		other := List{1 << 32, 10}
		row := Id{1 << 32, 2}
		body: [24]byte
		put_u64(body[0:], list[0])
		put_u64(body[8:], list[1])
		put_u64(body[16:], 1)
		cell := Cell{row, PLACE, .Place, {t0, 1}, body[:]}
		testing.expect_value(t, store_commit(&x.node.store, {cell}), 1)
		used_now(&x.node, list)
		// Save used ages cleanly first so node_retain proceeds to retain_by_age -> retain_done.
		x.node.now = t0 + RETAIN_SAVE
		testing.expect(t, !node_retain(&x.node))
		testing.expect(t, !x.node.failed && x.node.retain.unsaved == 0)

		// Add an empty list in n.used that retain_done would delete if it continued past the failed checkpoint.
		tree_put(&x.node.store, &x.node.used, {other[0], other[1], 0, 0, 0}, {t0, 0})

		// Now expire list and make the checkpoint in retain_done fail.
		x.node.now = t0 + 20_000
		x.disk.fail = true
		for node_retain(&x.node) {}
		testing.expect(t, x.node.failed)
		testing.expect_value(t, x.node.retain.due, u64(0))
		_, other_still_there := tree_get(&x.node.store, x.node.used, {other[0], other[1], 0, 0, 0})
		testing.expect(t, other_still_there, "retain_done mutated n.used after store_checkpoint failed")
	}

	// 3. node_level: if store_checkpoint fails, n.whole must revert to n.whole_kept.
	{
		state := seeded(63)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 0, partial = 1, relays = 0, ring = 64)
		defer sim_destroy(&s)
		x := s.nodes[0]
		x.node.whole = false
		x.node.whole_kept = false
		sess := session_open(&x.node, .Open, false)
		defer session_close(sess)
		sess.level_at = 1
		sess.acked_out = 1

		x.disk.fail = true
		node_level(sess)
		testing.expect(t, x.node.failed)
		testing.expect(t, !x.node.whole, "node_level left n.whole=true after store_checkpoint failed")
	}
}

