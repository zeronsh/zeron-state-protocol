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

@(private)
test_rounds :: proc(t: ^testing.T, round, most: int, what: string, loc := #caller_location) {
	if round >= most {
		testing.fail_now(t, what, loc)
	}
}

@(private)
test_sized :: proc(t: ^testing.T, sized: bool, defines: string, loc := #caller_location) -> bool {
	return testing.expectf(t, sized, "sized for small stores, as ./x test builds them: build with %s", defines, loc = loc)
}

@(private)
test_halt :: proc(t: ^testing.T, loc := #caller_location) {
	if t.error_count > 0 {
		testing.fail_now(t, "stopped at the first failure", loc)
	}
}

@(private)
test_work :: proc(t: ^testing.T, s: ^Store, loc := #caller_location) {
	for round := 0; store_work(s); round += 1 {
		test_rounds(t, round, 100_000, "the store never rests", loc)
	}
}

@(private)
test_retry :: proc(t: ^testing.T, n: ^Node, loc := #caller_location) {
	for round := 0; node_retry(n); round += 1 {
		test_rounds(t, round, 100_000, "the node never stops retrying", loc)
	}
}

@(private)
test_retain :: proc(t: ^testing.T, n: ^Node, loc := #caller_location) {
	for round := 0; node_retain(n); round += 1 {
		test_rounds(t, round, 100_000, "the node never stops letting go", loc)
	}
}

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
		test_halt(t)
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
			continue
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		cell.body = log_bytes(s, at.off, at.len)
		c.cells.print += cell_print(&cell)
		if reader != nil {
			_ = cell_open(&reader.keys, &reader.node.roster, &cell)
		}
		c.bodies += xxhash.XXH64(cell.body) * cell.stamp.salt
		c.cells.count += 1
	}
	return
}

@(test)
merge_is_order_free :: proc(t: ^testing.T) {
	state := seeded(2)
	context.random_generator = rand.default_random_generator(&state)
	for _ in 0 ..< 60 {
		cells := make([]Cell, 300)
		defer delete(cells)
		for &c in cells {
			c = random_cell(6, 50)
			c.stamp.salt = rand.uint64()
		}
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

@(test)
a_value_reaches_the_piece_of_its_own_stamp :: proc(t: ^testing.T) {
	row := Id{1 << 32, 1}
	body := []byte{1, 2, 3, 4, 5, 6, 7, 8, 9}
	older := Cell{row = row, slot = DATA, kind = .Piece, stamp = {4, 9}, body = body}
	piece := Cell{row = row, slot = DATA, kind = .Piece, stamp = {5, 7}, body = body}
	value := Cell{row = row, slot = DATA, kind = .Value, stamp = {5, 7}, body = body}
	later := Cell{row = row, slot = DATA, kind = .Piece, stamp = {6, 1}, body = body}
	orders := [][4]Cell{{older, piece, value, later}, {older, value, piece, later}, {later, value, older, piece}}
	want: Census
	for order, i in orders {
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		s: Store
		testing.expect(t, store_open(&s, memory_disk(&m)))
		defer store_close(&s)
		order := order
		for &c in order {
			_ = store_commit(&s, slice.from_ptr(&c, 1))
		}
		got := census(&s)
		testing.expect_value(t, got.cells.count, 2)
		if i == 0 {
			want = got
		}
		testing.expect_value(t, got, want)
	}
}

@(test)
a_value_outranks_a_bundle_of_its_own_stamp :: proc(t: ^testing.T) {
	row := Id{1 << 32, 1}
	body := []byte{1, 2, 3, 4, 5, 6, 7, 8, 9}
	named: [36]byte
	put_u32(named[:], 2)
	put_u64(named[4:], 3)
	put_u64(named[12:], 1)
	put_u64(named[20:], 4)
	put_u64(named[28:], 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	put_u64(place[16:], 1)
	shelf := Cell{row = row, slot = PLACE, kind = .Place, stamp = {1, 1}, body = place[:]}
	cells := [6]Cell {
		{row = row, slot = DATA, kind = .Value, stamp = {2, 1}, body = body},
		{row = row, slot = DATA, kind = .Piece, stamp = {3, 1}, body = body},
		{row = row, slot = DATA, kind = .Piece, stamp = {4, 1}, body = body},
		{row = row, slot = DATA, kind = .Bundle, stamp = {5, 7}, body = named[:]},
		{row = row, slot = DATA, kind = .Value, stamp = {5, 7}, body = body},
		{row = row, slot = DATA, kind = .Piece, stamp = {6, 1}, body = body},
	}
	want: Census
	for n in 0 ..< 720 {
		test_halt(t)
		left := cells
		order: [6]Cell
		k := n
		for i in 0 ..< 6 {
			j := k % (6 - i)
			k /= 6 - i
			order[i] = left[j]
			left[j] = left[5 - i]
		}
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		s: Store
		testing.expect(t, store_open(&s, memory_disk(&m)))
		_ = store_commit(&s, slice.from_ptr(&shelf, 1))
		for &c in order {
			_ = store_commit(&s, slice.from_ptr(&c, 1))
		}
		got := census(&s)
		testing.expect_value(t, got.cells.count, 3)
		v, ok := store_cell(&s, row, DATA, .Value, {5, 7})
		testing.expect(t, ok && len(v.body) == len(body))
		_, ok = store_cell(&s, row, DATA, .Bundle, {5, 7})
		testing.expect(t, !ok)
		testing.expect(t, !store_news(&s, row, DATA, .Bundle, {5, 7}))
		check_shelf(t, &s)
		if n == 0 {
			want = got
		}
		testing.expect_value(t, got, want)
		store_flush(&s)
		store_close(&s)
		testing.expect(t, store_open(&s, memory_disk(&m)))
		testing.expect_value(t, census(&s), want)
		check_shelf(t, &s)
		check_waste(t, &s, &m)
		store_close(&s)
		free_all(context.temp_allocator)
	}
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	defer store_close(&s)
	_ = store_commit(&s, slice.from_ptr(&cells[3], 1))
	testing.expect(t, store_news(&s, row, DATA, .Value, {5, 7}))
	testing.expect(t, !store_news(&s, row, DATA, .Bundle, {5, 7}))
	_ = store_commit(&s, slice.from_ptr(&cells[4], 1))
	testing.expect(t, !store_news(&s, row, DATA, .Value, {5, 7}))
	testing.expect(t, !apply(&s, &cells[3], store_tail(&s) + 1000, 0, true))
	_, ok := store_cell(&s, row, DATA, .Value, {5, 7})
	testing.expect(t, ok)
}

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
				check_waste(t, &s, &m)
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
	for i in 0 ..< 3000 {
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

@(test)
async_sync_counts_only_what_it_began_with :: proc(t: ^testing.T) {
	Asked :: struct {
		using m: Memory_Disk,
		tokens:  [dynamic]u64,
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
	testing.expect(t, store_flying(&s) && s.synced < first)
	testing.expect(t, store_commit(&s, {cell(2, body[:])}) == 1)
	testing.expect(t, store_sync_start(&s))
	testing.expect_value(t, len(a.tokens), 1)
	testing.expect(t, store_disk_synced(&s, a.tokens[0] + 1000, true))
	testing.expect(t, s.synced < first)
	testing.expect(t, store_disk_synced(&s, pop(&a.tokens), true))
	testing.expect_value(t, s.synced, first)
	testing.expect_value(t, len(a.tokens), 1)
	testing.expect(t, store_disk_synced(&s, pop(&a.tokens), true))
	testing.expect_value(t, s.synced, store_tail(&s))
	testing.expect(t, !store_flying(&s))
	testing.expect(t, store_commit(&s, {cell(3, body[:])}) == 1)
	testing.expect(t, store_sync_start(&s))
	before := s.synced
	testing.expect(t, !store_disk_synced(&s, pop(&a.tokens), false))
	testing.expect(t, s.failed && s.synced == before)
}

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
	ack_write(x, &c, 2)
	testing.expect_value(t, ack_heard(&c), 0)
	testing.expect(t, store_disk_synced(&x.node.store, pop(&tokens), true))
	testing.expect_value(t, ack_heard(&c), 1)
	testing.expect(t, store_sync_start(&x.node.store))
	testing.expect(t, store_disk_synced(&x.node.store, pop(&tokens), true))
	testing.expect_value(t, ack_heard(&c), 2)
}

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
	nowhere := Id{u64(Scope(77)) << 32, 1}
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
	refused(x, &c, nowhere)
	_ = reader_write(x, &other, 1, "another's")
	refused(x, &c, nowhere)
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

@(test)
cells_numbered_out_of_turn_are_malformed :: proc(t: ^testing.T) {
	state := seeded(45)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	x := s.nodes[0]
	nowhere := Id{u64(Scope(77)) << 32, 1}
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
			c.seq = max(u64)
			_ = reader_write(x, &c, 1, "zero")
		case "lower, refused":
			c.seq = 9
			_ = reader_write(x, &c, 1, "ten")
			c.seq = 4
			refused(x, &c, nowhere)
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
			refused(x, &c, nowhere)
		}
		testing.expectf(t, c.s.closing && c.s.fault == .Malformed, "%s: %v, %v", how, c.s.closing, c.s.fault)
	}
}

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
	x.node.failed = true
	testing.expect_value(t, len(session_output(c.s)), 0)
	testing.expect_value(t, len(session_queued(c.s)), 0)
}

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
		ack_write(x, &c, seq)
		testing.expectf(t, ack_heard(&c) == seq - 1, "round %d: what was durable is acknowledged", round)
	}
	testing.expect(t, store_sync(&x.node.store))
	seq += 1
	ack_write(x, &c, seq)
	testing.expect_value(t, ack_heard(&c), seq - 1)
}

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

@(test)
truncated_tree_fails_cleanly_on_open :: proc(t: ^testing.T) {
	make_tree :: proc(t: ^testing.T, m: ^Memory_Disk) -> Page_No {
		s: Store
		testing.expect(t, store_open(&s, memory_disk(m)))
		defer store_close(&s)
		for i in u64(1) ..= 100 {
			c := Cell{{1, i}, 16, .Value, {i, 1}, transmute([]byte)string("val")}
			testing.expect(t, store_commit(&s, {c}) > 0)
		}
		testing.expect(t, store_checkpoint(&s))
		root := s.cells.root
		testing.expect(t, page(&s, root).level >= 1)
		return root
	}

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

	payload := make([]byte, 4096, context.temp_allocator)
	seq := u64(1)
	for SEGMENT - store_tail(&s) % SEGMENT > 5000 {
		test_halt(t)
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

@(test)
checkpoint_failure_checked_in_retain_and_node_level :: proc(t: ^testing.T) {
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

		x.node.now = t0 + 20_000
		x.disk.fail = true
		testing.expect(t, !node_retain(&x.node))
		testing.expect(t, x.node.failed)
		testing.expect(t, !x.node.retain.running)
		testing.expect_value(t, x.node.forgot, u64(0))
		testing.expect_value(t, node_retain_due(&x.node), u64(0))
	}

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
		x.node.now = t0 + RETAIN_SAVE
		testing.expect(t, !node_retain(&x.node))
		testing.expect(t, !x.node.failed && x.node.retain.unsaved == 0)

		tree_put(&x.node.store, &x.node.used, {other[0], other[1], 0, 0, 0}, {t0, 0})

		x.node.now = t0 + 20_000
		x.disk.fail = true
		test_retain(t, &x.node)
		testing.expect(t, x.node.failed)
		testing.expect_value(t, x.node.retain.due, u64(0))
		_, other_still_there := tree_get(&x.node.store, x.node.used, {other[0], other[1], 0, 0, 0})
		testing.expect(t, other_still_there, "retain_done mutated n.used after store_checkpoint failed")
	}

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
