#+build !js
package zsp

import "core:crypto/ed25519"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:slice"
import "core:testing"

@(private)
bound_world :: proc(s: ^Sim) {
	sim_level(s)
	for i in 0 ..< 3 {
		sim_link(s, i, 3)
	}
	testing.expect(s.t, test_amend(s, s.nodes[0], proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write})
	}))
	sim_settle(s)
}

@(private)
bound_tick :: proc(s: ^Sim, ms: u64) {
	s.now += ms
	for x in s.nodes {
		x.node.now = s.now
	}
}

@(private)
bound_place :: proc(scope: Scope, order: u64) -> []byte {
	place := make([]byte, 24, context.temp_allocator)
	put_u64(place, u64(scope) << 32 | 5)
	put_u64(place[8:], 5)
	put_u64(place[16:], order)
	return place
}

@(private)
bound_put :: proc(s: ^Sim, x: ^Sim_Node, value: string, scope := Scope(2)) -> Id {
	bound_tick(s, 10)
	row := node_id(&x.node, scope)
	append(&s.rows, row)
	cells := make([]Cell, 2, context.temp_allocator)
	cells[0] = {row, PLACE, .Place, node_stamp_row(&x.node, row), bound_place(scope, u64(len(s.rows)))}
	cells[1] = {row, DATA, .Value, node_stamp_row(&x.node, row), clone_bytes(transmute([]byte)value)}
	testing.expect(s.t, node_write(&x.node, cells))
	return row
}

@(private)
bound_held :: proc(x: ^Sim_Node, row: Id) -> [dynamic]Cell {
	cells := make([dynamic]Cell, context.temp_allocator)
	scan := row_scan(&x.node.store, row)
	for leaf in tree_next(&scan) {
		c, at := cell_unkey(leaf)
		c.body = clone_bytes(log_bytes(&x.node.store, at.off, at.len))
		append(&cells, c)
	}
	return cells
}

@(private)
bound_value :: proc(x: ^Sim_Node, row: Id) -> (c: Cell) {
	for h in bound_held(x, row) {
		if h.kind == .Value {
			c = h
		}
	}
	return
}

@(private)
bound_holds :: proc(x: ^Sim_Node, c: Cell) -> bool {
	v, ok := tree_get(&x.node.store, x.node.cells, cell_key(c.row, c.slot, c.kind, c.stamp))
	if !ok {
		return false
	}
	return string(body_at(&x.node.store, v)) == string(c.body)
}

@(private)
bound_voids :: proc(x: ^Sim_Node, scope := Scope(2)) -> (n: int) {
	scan := tree_scan(&x.node.store, x.node.store.voids, scope_lo(scope), scope_hi(scope))
	for _ in tree_next(&scan) {
		n += 1
	}
	return
}

@(private)
bound_number :: proc(x: ^Sim_Node, c: Cell) -> Number {
	c := c
	g, _ := cell_signing(roster_scope(&x.node.roster, row_scope(c.row)), &c)
	return g.number
}

@(private)
bound_grant :: proc(x, who: ^Sim_Node, scope := Scope(2)) -> (g: Grant) {
	m := roster_member(&x.node.roster, who.keys.device)
	if m == nil {
		return
	}
	for h in m.grants {
		if h.scope == scope && .Write in h.rights && h.until != 0 {
			g = h
		}
	}
	return
}

@(private)
bound_demote :: proc(s: ^Sim, by, who: ^Sim_Node) -> bool {
	d := node_draft(&by.node)
	draft_grant(&d, who.keys.device, who.keys.signer, 2, {.Read})
	root: Maybe(Key32)
	if by == s.nodes[0] {
		root = s.root
	}
	bytes, ok := roster_sign(&by.keys, root, &d, context.temp_allocator)
	return ok && node_adopt(&by.node, bytes)
}

@(private)
bound_forge :: proc(x: ^Sim_Node, row: Id, slot: Slot, kind: Kind, stamp: Stamp, body: []byte, number: Number) -> (c: Cell, ok: bool) {
	c = {row, slot, kind, stamp, clone_bytes(body)}
	ok = cell_seal(&x.keys, &x.node.roster, &c, 0, nil, number)
	return
}

@(private)
bound_link :: proc(s: ^Sim, a, b: int) -> int {
	for l, i in s.links {
		if (l.an == a && l.bn == b) || (l.an == b && l.bn == a) {
			return i
		}
	}
	return -1
}

@(private)
test_first :: proc(bytes: []byte, seed: Key32) -> []byte {
	rd := Reader{buf = bytes[:len(bytes) - 64]}
	w := make([dynamic]byte)
	_ = read_take(&rd, 6)
	append(&w, ROSTER_FIRST)
	space := read_key32(&rd)
	append(&w, ..space[:])
	write_bytes(&w, read_bytes(&rd))
	serial := read_varint(&rd)
	base := read_varint(&rd)
	basis := read_varint(&rd)
	for _ in 0 ..< basis {
		_, _, _ = read_varint(&rd), read_varint(&rd), read_u8(&rd)
	}
	write_varint(&w, serial_term(serial) << TERM_SHIFT | (base + serial_count(serial)) << FIRST_COUNT_SHIFT | serial & (1 << COUNT_SHIFT - 1))
	scopes := read_varint(&rd)
	write_varint(&w, scopes)
	for _ in 0 ..< scopes {
		write_varint(&w, read_varint(&rd))
		write_u8(&w, read_u8(&rd))
		_ = read_varint(&rd)
		epoch := read_varint(&rd)
		write_varint(&w, epoch)
		for _ in 1 ..< epoch {
			write_varint(&w, read_varint(&rd))
		}
		append(&w, ..read_take(&rd, 32 * int(epoch)))
	}
	members := read_varint(&rd)
	write_varint(&w, members)
	for _ in 0 ..< members {
		append(&w, ..read_take(&rd, 64))
		write_bytes(&w, read_bytes(&rd))
		grants := read_varint(&rd)
		write_varint(&w, grants)
		for _ in 0 ..< grants {
			write_varint(&w, read_varint(&rd))
			write_u8(&w, read_u8(&rd))
			write_varint(&w, read_varint(&rd))
			assert(read_varint(&rd) == 0)
		}
	}
	assert(!rd.bad)
	append(&w, ..rd.buf[rd.pos:])
	seed := seed
	sk: ed25519.Private_Key
	assert(ed25519.private_key_set_bytes(&sk, seed[:]))
	sig: [64]byte
	ed25519.sign(&sk, w[:], sig[:])
	append(&w, ..sig[:])
	return w[:]
}

@(test)
revoked_writers_cannot_backdate :: proc(t: ^testing.T) {
	state := seeded(301)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	rows: [3]Id
	for &r in rows {
		r = bound_put(&s, c, "kept")
	}
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	g := bound_grant(a, c)
	testing.expect(t, g.until != 0 && len(g.held) == 1)
	if len(g.held) != 1 {
		return
	}
	testing.expect_value(t, g.held[0].last - g.held[0].first, 5)
	for x in s.nodes {
		for r in rows {
			testing.expect_value(t, len(bound_held(x, r)), 2)
		}
	}
	born := s.now - 5000
	row := Id{2 << 32 | born / 1000, 77}
	place := bound_place(2, 9)
	next, made := bound_forge(c, row, PLACE, .Place, {born << 16, 9}, place, {g.held[0].run, g.held[0].last + 1})
	below, _ := bound_forge(c, row, PLACE, .Place, {born << 16, 10}, place, {g.held[0].run ~ 0x5555, g.held[0].first})
	later, _ := bound_forge(c, row, PLACE, .Place, {born << 16, 11}, place, {c.node.run ~ 0xaaaa, 1})
	ahead, _ := bound_forge(c, row, PLACE, .Place, {g.until + 1, 12}, place, {g.held[0].run, g.held[0].first})
	testing.expect(t, made)
	forged := []Cell{next, below, later, ahead}
	for &f in forged {
		testing.expect(t, cell_authentic(&c.node.roster, &f) || !cell_lawful(&c.node.roster, &f))
		testing.expect(t, !cell_lawful(&a.node.roster, &f))
	}
	testing.expect(t, !node_write(&c.node, {{row, PLACE, .Place, {born << 16, 13}, place}}))
	_ = node_commit(&c.node, forged, nil)
	sim_settle(&s)
	for x in ([]^Sim_Node{a, b, relay}) {
		for f in forged {
			testing.expect(t, !bound_holds(x, f))
		}
		testing.expect_value(t, census(&x.node.store), census(&a.node.store))
	}
}

@(test)
writes_the_revoker_never_had_are_refused :: proc(t: ^testing.T) {
	state := seeded(302)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	seen := bound_put(&s, c, "seen")
	sim_settle(&s)
	sim_cut(&s, bound_link(&s, 0, 3))
	unseen := bound_put(&s, c, "unseen")
	sim_settle(&s)
	testing.expect_value(t, len(bound_held(s.nodes[1], unseen)), 2)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_link(&s, 0, 3)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, seen)), 2)
		testing.expect_value(t, len(bound_held(x, unseen)), 0)
	}
	sim_check(&s)
}

@(test)
a_value_forged_over_a_bundle_voids_alike_everywhere :: proc(t: ^testing.T) {
	for order in 0 ..< 3 {
		state := seeded(9801 + u64(order))
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, 3, 0, 1, 64)
		defer sim_destroy(&s)
		bound_world(&s)
		a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
		row := bound_put(&s, c, "bundled")
		other := bound_put(&s, c, "lent")
		body := []byte{1, 2, 3, 4}
		first, second := node_stamp_row(&c.node, row), node_stamp_row(&c.node, row)
		testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Piece, first, clone_bytes(body)}}))
		testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Piece, second, clone_bytes(body)}}))
		named := make([dynamic]byte, context.temp_allocator)
		write_u32(&named, 2)
		write_stamp(&named, first)
		write_stamp(&named, second)
		for stamp in ([]Stamp{first, second}) {
			write_stamp(&named, stamp)
			write_u64(&named, 0)
			write_bytes(&named, body)
		}
		shared := node_stamp_row(&c.node, row)
		testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Bundle, shared, named[:]}}))
		sim_settle(&s)
		bundle, held := store_cell(&a.node.store, row, DATA + 1, .Bundle, shared)
		lent := bound_value(a, other)
		testing.expect(t, held)
		if !held {
			return
		}
		bundle.body = clone_bytes(bundle.body)
		bound_tick(&s, 1000)
		testing.expect(t, bound_demote(&s, a, c))
		sim_settle(&s)
		plain, opened := forge_plain(c, &a.node.roster, &bundle)
		testing.expect(t, opened)
		twin_body := clone_bytes(plain)
		twin_body[len(twin_body) - 1] ~= 1
		twin, made_twin := bound_forge(c, row, DATA + 1, .Bundle, shared, twin_body, bound_number(a, bundle))
		value, made_value := bound_forge(c, row, DATA + 1, .Value, shared, transmute([]byte)string("over the bundle"), bound_number(a, lent))
		testing.expect(t, made_twin && made_value)
		for &f in ([]Cell{twin, value}) {
			testing.expect(t, cell_lawful(&a.node.roster, &f) && cell_authentic(&a.node.roster, &f))
		}
		sim_cut(&s, bound_link(&s, 0, 3))
		sim_cut(&s, bound_link(&s, 1, 3))
		first_at, then_at := a, b
		if order == 1 {
			first_at, then_at = b, a
		}
		_ = node_commit(&first_at.node, {value}, nil)
		if order < 2 {
			_ = node_commit(&first_at.node, {twin}, nil)
			_ = node_commit(&then_at.node, {twin}, nil)
		}
		_ = node_commit(&then_at.node, {value}, nil)
		sim_link(&s, 0, 3)
		sim_link(&s, 1, 3)
		sim_settle(&s)
		want := bound_void_set(a)
		for x in s.nodes[:4] {
			testing.expect(t, bound_holds(x, bundle) == (order == 2) && !bound_holds(x, twin) && !bound_holds(x, value) && !bound_holds(x, lent))
			testing.expect(t, slice.equal(bound_void_set(x)[:], want[:]))
		}
		sim_check(&s)
	}
}

@(test)
a_bundle_is_no_kin_of_the_value_over_it :: proc(t: ^testing.T) {
	state := seeded(9811)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 1, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	for i in 0 ..< 4 {
		sim_link(&s, i, 4)
	}
	a, c, phone := s.nodes[0], s.nodes[2], s.nodes[3]
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write})
	}))
	sim_settle(&s)
	row := bound_put(&s, c, "bundled")
	other := bound_put(&s, c, "lent")
	body := []byte{1, 2, 3, 4}
	first := node_stamp_row(&c.node, row)
	testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Piece, first, clone_bytes(body)}}))
	named := make([dynamic]byte, context.temp_allocator)
	write_u32(&named, 1)
	write_stamp(&named, first)
	write_stamp(&named, first)
	write_u64(&named, 0)
	write_bytes(&named, body)
	shared := node_stamp_row(&c.node, row)
	testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Bundle, shared, named[:]}}))
	sim_settle(&s)
	bundle, held := store_cell(&a.node.store, row, DATA + 1, .Bundle, shared)
	testing.expect(t, held)
	if !held {
		return
	}
	bundle.body = clone_bytes(bundle.body)
	lent := bound_value(a, other)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	testing.expect(t, author_bounded(&phone.node.roster, 2, 2) && !bound_holds(phone, lent) && !bound_holds(phone, bundle))
	value, made := bound_forge(c, row, DATA + 1, .Value, shared, transmute([]byte)string("over the bundle"), bound_number(a, lent))
	testing.expect(t, made && cell_lawful(&phone.node.roster, &value))
	_ = node_commit(&phone.node, {value}, nil)
	_ = node_commit(&phone.node, {bundle}, nil)
	testing.expect(t, bound_holds(phone, value) && !bound_holds(phone, bundle))
	testing.expect_value(t, len(store_void_cells(&phone.node.store, row, DATA + 1, .Bundle, shared)), 0)
	testing.expect_value(t, len(store_void_cells(&phone.node.store, row, DATA + 1, .Value, shared)), 0)
}

@(test)
forgeries_void_alike_everywhere :: proc(t: ^testing.T) {
	state := seeded(303)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	sim_cut(&s, bound_link(&s, 1, 3))
	one := bound_put(&s, c, "one")
	two := bound_put(&s, c, "two")
	sim_settle(&s)
	testing.expect_value(t, len(bound_held(b, one)), 0)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	held := bound_held(a, one)
	testing.expect_value(t, len(held), 2)
	if len(held) != 2 {
		return
	}
	born := s.now - 5000
	row := Id{2 << 32 | born / 1000, 99}
	x, made_x := bound_forge(c, row, held[0].slot, held[0].kind, {born << 16, 1}, bound_place(2, 77), bound_number(a, held[0]))
	y, made_y := bound_forge(c, row, DATA, .Value, {born << 16 | 1, 2}, transmute([]byte)string("forged"), bound_number(a, held[1]))
	v := bound_value(a, two)
	twin, made_twin := bound_forge(c, v.row, v.slot, v.kind, v.stamp, transmute([]byte)string("TWO"), bound_number(a, v))
	testing.expect(t, made_x && made_y && made_twin)
	for &f in ([]Cell{x, y, twin}) {
		testing.expect(t, cell_lawful(&a.node.roster, &f) && cell_authentic(&a.node.roster, &f))
	}
	_ = node_commit(&b.node, {x, y}, nil)
	testing.expect(t, bound_holds(b, x) && bound_holds(b, y))
	_ = node_commit(&relay.node, {twin}, nil)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	gone := []Cell{held[0], held[1], x, y, v, twin}
	for n, i in s.nodes {
		for f in gone {
			testing.expectf(t, !bound_holds(n, f), "a node holds a cell whose number was spent twice: %v", f.stamp)
		}
		testing.expectf(t, bound_voids(n) == 6, "node %d holds %d void, not 6", i, bound_voids(n))
		testing.expect_value(t, len(bound_held(n, two)), 1)
	}
	sim_check(&s)
}

@(test)
a_number_once_seen_stays_spent :: proc(t: ^testing.T) {
	state := seeded(304)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_cut(&s, bound_link(&s, 1, 3))
	row := bound_put(&s, c, "first")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	v := bound_value(a, row)
	spent := bound_number(a, v)
	testing.expect(t, spent != {})
	bound_tick(&s, 10)
	testing.expect(t, node_write(&a.node, {{row, DATA, .Value, node_stamp_row(&a.node, row), transmute([]byte)string("over")}}))
	sim_settle(&s)
	for n in ([]^Sim_Node{a, c, s.nodes[3]}) {
		testing.expect(t, !bound_holds(n, v))
		testing.expect_value(t, bound_voids(n), 1)
	}
	born := s.now - 5000
	again, made := bound_forge(c, {2 << 32 | born / 1000, 31}, DATA, .Value, {born << 16, 3}, transmute([]byte)string("again"), spent)
	testing.expect(t, made && cell_lawful(&a.node.roster, &again))
	_ = node_commit(&b.node, {again}, nil)
	testing.expect(t, bound_holds(b, again))
	sim_link(&s, 1, 3)
	sim_settle(&s)
	for n in s.nodes {
		testing.expect(t, !bound_holds(n, again) && !bound_holds(n, v))
	}
	sim_check(&s)
}

@(test)
numbers_are_never_used_twice :: proc(t: ^testing.T) {
	state := seeded(305)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a := s.nodes[0]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	runs := make([dynamic]u64, context.temp_allocator)
	for round in 0 ..< 6 {
		testing.expect_value(t, a.node.run, 0)
		bound_put(&s, a, "x")
		append(&runs, a.node.run)
		if round % 3 == 0 {
			sim_settle(&s)
		} else {
			for _ in 0 ..< 8 {
				sim_pass(&s, s.links[0].a, s.links[0].b)
				sim_pass(&s, s.links[0].b, s.links[0].a)
			}
		}
		if round % 3 == 1 {
			store_checkpoint(&a.node.store)
		}
		sim_cut(&s, 0)
		node_destroy(&a.node)
		m := &a.disk
		if end := memory_disk_end(m); end > m.kept && m.kept / SEGMENT == end / SEGMENT {
			d := memory_disk(m)
			d.log_truncate(m, m.kept)
		}
		keyring_destroy(&a.keys)
		keyring_init(&a.keys, a.secret)
		if a.kept != nil {
			testing.expect(t, keyring_load(&a.keys, a.kept))
		}
		sim_boot(&s, a)
		sim_link(&s, 0, 1)
		sim_settle(&s)
	}
	for i in 1 ..< len(runs) {
		testing.expect(t, !slice.contains(runs[:i], runs[i]))
	}
	numbers := make(map[Number]Key, context.temp_allocator)
	me, _ := author_index(&a.keys, &a.node.roster)
	for x in s.nodes {
		scan := tree_scan(&x.node.store, x.node.cells, scope_lo(2), scope_hi(2))
		for leaf in tree_next(&scan) {
			c, at := cell_unkey(leaf)
			c.body = log_bytes(&x.node.store, at.off, at.len)
			g, ok := cell_signing(roster_scope(&x.node.roster, 2), &c)
			if !ok || g.author != me {
				continue
			}
			if was, had := numbers[g.number]; had {
				testing.expectf(t, was == leaf.key, "a number was used twice: %x", g.number)
			}
			numbers[g.number] = leaf.key
		}
	}
	testing.expect(t, len(numbers) >= 4)
}

@(test)
a_run_used_up_is_followed_by_another :: proc(t: ^testing.T) {
	state := seeded(310)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a := s.nodes[0]
	before := bound_put(&s, a, "before")
	was := a.node.run
	a.node.numbering[2] = max(u32)
	a.node.numbering[3] = 7
	after := bound_put(&s, a, "after")
	testing.expect(t, a.node.run != 0 && a.node.run != was)
	testing.expect_value(t, a.node.numbering[3], 0)
	info := roster_scope(&a.node.roster, 2)
	for row, i in ([]Id{before, after}) {
		for c in bound_held(a, row) {
			c := c
			g, ok := cell_signing(info, &c)
			testing.expect(t, ok)
			testing.expect_value(t, g.number.run, was if i == 0 else a.node.run)
		}
	}
}

@(test)
a_cell_written_again_is_not_its_own_twin :: proc(t: ^testing.T) {
	state := seeded(311)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	c := s.nodes[2]
	bound_tick(&s, 10)
	row := node_id(&c.node, 2)
	open := []Cell{{row, PLACE, .Place, node_stamp_row(&c.node, row), bound_place(2, 1)}, {row, DATA, .Value, node_stamp_row(&c.node, row), transmute([]byte)string("once")}}
	first := slice.clone(open, context.temp_allocator)
	testing.expect(t, node_write(&c.node, first))
	sim_settle(&s)
	testing.expect(t, test_amend(&s, s.nodes[0], proc(s: ^Sim, d: ^Draft) {
		for &z in d.scopes {
			z.rotate ||= z.id == 2
		}
	}))
	sim_settle(&s)
	again := slice.clone(open, context.temp_allocator)
	testing.expect(t, node_write(&c.node, again))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, bound_voids(x), 0)
		testing.expect(t, bound_holds(x, bound_value(c, row)))
		testing.expect_value(t, len(bound_held(x, row)), 2)
	}
	testing.expect_value(t, bound_number(c, again[1]), bound_number(c, first[1]))
}

@(test)
a_stamp_ahead_in_one_scope_moves_no_stamp_in_another :: proc(t: ^testing.T) {
	state := seeded(306)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	far := u64(LEAP_MS - 1000)
	b.node.now = s.now + far
	relay.node.now = s.now + far - SKEW_MS + 1000
	ahead := node_id(&b.node, 2)
	testing.expect(t, node_write(&b.node, {{ahead, PLACE, .Place, node_stamp_row(&b.node, ahead), bound_place(2, 1)}, {ahead, DATA, .Value, node_stamp_row(&b.node, ahead), transmute([]byte)string("ahead")}}))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, ahead)), 2)
	}
	testing.expect(t, a.node.clock >> 16 >= s.now + far)
	testing.expect_value(t, node_stamp(&a.node).time >> 16, s.now)
	other := node_id(&a.node, 1)
	testing.expect_value(t, row_born(other) >> 16, s.now / 1000 * 1000)
	testing.expect_value(t, node_stamp_row(&a.node, other).time >> 16, s.now)
	plain := node_id(&a.node, 2)
	testing.expect_value(t, node_stamp_row(&a.node, plain).time >> 16, s.now)
	into := node_stamp_row(&a.node, ahead)
	testing.expect(t, into.time > row_top(&a.node.store, ahead).time)
	testing.expect(t, node_write(&a.node, {{ahead, DATA + 1, .Value, into, transmute([]byte)string("into")}}))
	testing.expect(t, node_write(&a.node, {{plain, PLACE, .Place, node_stamp_row(&a.node, plain), bound_place(2, 2)}}))
	sim_settle(&s)
	testing.expect_value(t, len(bound_held(c, ahead)), 3)
	testing.expect_value(t, len(bound_held(c, plain)), 1)
	testing.expect_value(t, node_stamp_row(&c.node, plain).time >> 16, s.now)
	testing.expect(t, node_stamp_row(&c.node, ahead).time > into.time)
	sim_check(&s)
}

@(test)
a_lagging_peer_is_not_kicked_for_a_third_members_cell :: proc(t: ^testing.T) {
	state := seeded(312)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	b.node.now = s.now + SKEW_MS - 1000
	a.node.now = s.now - (LEAP_MS - SKEW_MS) + 1000
	ahead := node_id(&b.node, 2)
	testing.expect(t, node_write(&b.node, {{ahead, PLACE, .Place, node_stamp_row(&b.node, ahead), bound_place(2, 1)}, {ahead, DATA, .Value, node_stamp_row(&b.node, ahead), transmute([]byte)string("ahead")}}))
	sim_settle(&s)
	for l in s.links {
		testing.expect_value(t, l.a.fault, Fault.None)
		testing.expect_value(t, l.b.fault, Fault.None)
	}
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, ahead)), 2)
		scan := tree_scan(&x.node.store, x.node.cells, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&scan) {
			testing.expect(t, stamp_timely({leaf.key[3], leaf.key[4]}, a.node.now))
		}
	}
	follow := node_stamp_row(&a.node, ahead)
	testing.expect(t, follow.time >> 16 > a.node.now + SKEW_MS)
	testing.expect(t, node_write(&a.node, {{ahead, DATA + 1, .Value, follow, transmute([]byte)string("follow")}}))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, ahead)), 3)
	}
	testing.expect_value(t, node_stamp_row(&c.node, node_id(&c.node, 2)).time >> 16, s.now)
	b.node.now = s.now + SKEW_MS + 60 * 1000
	fresh := node_id(&b.node, 2)
	testing.expect(t, node_write(&b.node, {{fresh, PLACE, .Place, node_stamp_row(&b.node, fresh), bound_place(2, 3)}}))
	pass_all(&s)
	for l in s.links {
		testing.expect_value(t, l.a.fault, Fault.None)
		testing.expect_value(t, l.b.fault, Fault.None)
	}
	for x in ([]^Sim_Node{a, c, relay}) {
		testing.expect_value(t, len(bound_held(x, fresh)), 0)
	}
	for x in s.nodes {
		x.node.now += 60 * 1000
	}
	sim_settle(&s)
	for l in s.links {
		testing.expect_value(t, l.a.fault, Fault.None)
		testing.expect_value(t, l.b.fault, Fault.None)
	}
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, fresh)), 1)
	}
}

@(test)
cells_from_before_numbers_keep_their_rules :: proc(t: ^testing.T) {
	state := seeded(307)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	testing.expect(t, a.node.roster.serial & SERIAL_R2 == 0 && roster_scope(&a.node.roster, 2).numbered == NEVER)
	testing.expect_value(t, b.node.run, 0)
	old := bound_put(&s, b, "legacy")
	sim_settle(&s)
	legacy := bound_value(a, old)
	testing.expect_value(t, bound_number(a, legacy), Number{})
	bound_tick(&s, 1000)
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write})
	}))
	sim_settle(&s)
	began := roster_scope(&a.node.roster, 2).numbered
	testing.expect(t, a.node.roster.serial & SERIAL_R2 != 0 && began != NEVER && began > legacy.stamp.time)
	testing.expect_value(t, b.node.run, 0)
	testing.expect(t, !node_adopt(&c.node, s.roster))
	numbered := bound_put(&s, b, "numbered")
	sim_settle(&s)
	testing.expect(t, bound_number(a, bound_value(a, numbered)) != {})
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, b))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, old)), 2)
		testing.expect_value(t, len(bound_held(x, numbered)), 2)
	}
	window, made := bound_forge(b, old, DATA + 1, .Value, {legacy.stamp.time + 1, 5}, transmute([]byte)string("window"), {})
	testing.expect(t, made && cell_lawful(&a.node.roster, &window))
	_, unnumbered := bound_forge(b, old, DATA + 1, .Value, {began + 1, 6}, transmute([]byte)string("after"), {})
	testing.expect(t, !unnumbered)
	_ = node_commit(&b.node, {window}, nil)
	sim_settle(&s)
	testing.expect(t, bound_holds(a, window))
	sim_check(&s)
}

@(test)
graves_from_before_numbers_reach_nothing_new :: proc(t: ^testing.T) {
	state := seeded(321)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[3]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	row := bound_put(&s, a, "old")
	gone := bound_put(&s, b, "gone")
	sim_settle(&s)
	grave := Cell{gone, GRAVE, .Grave, node_stamp_row(&b.node, gone), nil}
	testing.expect(t, node_write(&b.node, {grave}))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, gone)), 1)
	}
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, b))
	sim_settle(&s)
	numbered := roster_scope(&a.node.roster, 2).numbered
	g := bound_grant(a, b)
	testing.expect(t, a.node.roster.serial & SERIAL_R2 != 0 && numbered != NEVER && g.until == numbered && len(g.held) == 0)
	later := node_stamp_row(&a.node, row)
	testing.expect(t, later.time >= numbered)
	testing.expect(t, node_write(&a.node, {{row, DATA + 1, .Value, later, transmute([]byte)string("new")}}))
	sim_settle(&s)
	forged, made := bound_forge(b, row, GRAVE, .Grave, {numbered - 1, 7}, nil, {})
	testing.expect(t, made && !cell_lawful(&a.node.roster, &forged))
	_ = node_commit(&b.node, {forged}, nil)
	sim_settle(&s)
	for x in ([]^Sim_Node{a, s.nodes[2], relay}) {
		testing.expect_value(t, len(bound_held(x, row)), 3)
		testing.expect(t, !bound_holds(x, forged))
		held := bound_held(x, gone)
		for h in held {
			testing.expect(t, h.kind != .Grave)
		}
		testing.expect_value(t, census(&x.node.store), census(&a.node.store))
	}
}

@(test)
a_borrowed_number_voids_alike_everywhere :: proc(t: ^testing.T) {
	state := seeded(9303)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_cut(&s, bound_link(&s, 1, 3))
	one := bound_put(&s, c, "one")
	two := bound_put(&s, c, "two")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	x := bound_value(a, one)
	y := bound_value(a, two)
	evil, made := bound_forge(c, x.row, x.slot, x.kind, x.stamp, transmute([]byte)string("evil"), bound_number(a, y))
	testing.expect(t, made && cell_lawful(&a.node.roster, &evil))
	_ = node_commit(&b.node, {evil}, nil)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	voids := bound_voids(a)
	testing.expect(t, voids > 0)
	for n in s.nodes {
		testing.expect(t, !bound_holds(n, x) && !bound_holds(n, y) && !bound_holds(n, evil))
		testing.expect_value(t, bound_voids(n), voids)
	}
	sim_check(&s)
}

@(test)
a_borrowed_number_stays_void_once_its_writer_may_write_again :: proc(t: ^testing.T) {
	state := seeded(9304)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	one := bound_put(&s, c, "one")
	two := bound_put(&s, c, "two")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	x := bound_value(a, one)
	y := bound_value(a, two)
	evil, made := bound_forge(c, x.row, x.slot, x.kind, x.stamp, transmute([]byte)string("evil"), bound_number(a, y))
	testing.expect(t, made)
	sim_cut(&s, bound_link(&s, 1, 3))
	_ = node_commit(&a.node, {evil}, nil)
	sim_settle(&s)
	testing.expect(t, !bound_holds(a, x) && !bound_holds(a, y))
	testing.expect(t, bound_holds(b, x) && bound_holds(b, y))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Write})
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&a.node, bytes))
	sim_settle(&s)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	voids := bound_voids(a)
	testing.expect_value(t, voids, 2)
	for n in s.nodes {
		testing.expect(t, !bound_holds(n, x) && !bound_holds(n, evil) && bound_holds(n, y))
		testing.expect_value(t, bound_voids(n), voids)
	}
	sim_check(&s)
}

@(test)
a_value_released_over_a_bundle_takes_its_key_as_it_would_arriving :: proc(t: ^testing.T) {
	state := seeded(9806)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	row := bound_put(&s, c, "bundled")
	other := bound_put(&s, c, "lent")
	body := []byte{1, 2, 3, 4}
	first := node_stamp_row(&c.node, row)
	testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Piece, first, clone_bytes(body)}}))
	named := make([dynamic]byte, context.temp_allocator)
	write_u32(&named, 1)
	write_stamp(&named, first)
	write_stamp(&named, first)
	write_u64(&named, 0)
	write_bytes(&named, body)
	shared := node_stamp_row(&c.node, row)
	testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Bundle, shared, named[:]}}))
	sim_settle(&s)
	bundle, held := store_cell(&a.node.store, row, DATA + 1, .Bundle, shared)
	testing.expect(t, held)
	if !held {
		return
	}
	bundle.body = clone_bytes(bundle.body)
	lent := bound_value(a, other)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	value, made := bound_forge(c, row, DATA + 1, .Value, shared, transmute([]byte)string("over the bundle"), bound_number(a, lent))
	testing.expect(t, made && cell_lawful(&a.node.roster, &value) && cell_authentic(&a.node.roster, &value))
	sim_cut(&s, bound_link(&s, 1, 3))
	_ = node_commit(&a.node, {value}, nil)
	sim_settle(&s)
	testing.expect(t, bound_holds(a, bundle) && !bound_holds(a, value) && !bound_holds(a, lent))
	testing.expect(t, bound_holds(b, bundle) && bound_holds(b, lent))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Write})
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes))
	sim_settle(&s)
	testing.expect(t, !author_bounded(&a.node.roster, 2, 2) && !author_bounded(&b.node.roster, 2, 2))
	_ = node_commit(&b.node, {value}, nil)
	testing.expect(t, bound_holds(b, value) && !bound_holds(b, bundle))
	sim_link(&s, 1, 3)
	sim_settle(&s)
	for x, i in s.nodes[:3] {
		testing.expectf(t, bound_holds(x, value) && !bound_holds(x, bundle) && bound_holds(x, lent), "node %d holds the bundle the value outranks", i)
	}
	sim_check(&s)
}

@(test)
a_value_revived_over_a_bundle_takes_its_key_as_it_would_arriving :: proc(t: ^testing.T) {
	state := seeded(9807)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 1, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	for i in 0 ..< 4 {
		sim_link(&s, i, 4)
	}
	a, c, phone := s.nodes[0], s.nodes[2], s.nodes[3]
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write})
	}))
	sim_settle(&s)
	row := bound_put(&s, c, "bundled")
	other := bound_put(&s, c, "lent")
	body := []byte{1, 2, 3, 4}
	first := node_stamp_row(&c.node, row)
	testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Piece, first, clone_bytes(body)}}))
	named := make([dynamic]byte, context.temp_allocator)
	write_u32(&named, 1)
	write_stamp(&named, first)
	write_stamp(&named, first)
	write_u64(&named, 0)
	write_bytes(&named, body)
	shared := node_stamp_row(&c.node, row)
	testing.expect(t, node_write(&c.node, {{row, DATA + 1, .Bundle, shared, named[:]}}))
	sim_settle(&s)
	bundle, held := store_cell(&a.node.store, row, DATA + 1, .Bundle, shared)
	testing.expect(t, held)
	if !held {
		return
	}
	bundle.body = clone_bytes(bundle.body)
	lent := bound_value(a, other)
	places := make([dynamic]Number, context.temp_allocator)
	for r in ([]Id{row, other}) {
		for h in bound_held(a, r) {
			if h.kind == .Place {
				append(&places, bound_number(a, h))
			}
		}
	}
	testing.expect_value(t, len(places), 2)
	if len(places) != 2 {
		return
	}
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	testing.expect(t, author_bounded(&phone.node.roster, 2, 2) && !bound_holds(phone, lent) && !bound_holds(phone, bundle))
	value, made := bound_forge(c, row, DATA + 1, .Value, shared, transmute([]byte)string("over the bundle"), bound_number(a, lent))
	testing.expect(t, made && cell_lawful(&phone.node.roster, &value))
	twins: [2]Cell
	for &twin, i in twins {
		for try in 0 ..< 64 {
			f, ok := bound_forge(c, lent.row, lent.slot, lent.kind, lent.stamp, transmute([]byte)fmt.tprintf("twin %d %d", i, try), places[i])
			if ok && string(f.body) < string(lent.body) && cell_lawful(&phone.node.roster, &f) {
				twin = f
				break
			}
		}
		testing.expect(t, twin.body != nil)
		if twin.body == nil {
			return
		}
	}
	sim_cut(&s, bound_link(&s, 3, 4))
	_ = node_commit(&phone.node, {bundle}, nil)
	_ = node_commit(&phone.node, {lent}, nil)
	_ = node_commit(&phone.node, {value}, nil)
	testing.expect(t, bound_holds(phone, bundle) && !bound_holds(phone, lent) && !bound_holds(phone, value))
	testing.expect_value(t, len(store_void_cells(&phone.node.store, row, DATA + 1, .Value, shared)), 1)
	_ = node_commit(&phone.node, {twins[0]}, nil)
	_ = node_commit(&phone.node, {twins[1]}, nil)
	sim_settle(&s)
	testing.expect_value(t, len(store_void_cells(&phone.node.store, lent.row, lent.slot, lent.kind, lent.stamp)), 2)
	testing.expect(t, bound_holds(phone, value) && !bound_holds(phone, bundle))
}

@(test)
forgeries_crowding_one_identity_void_alike_everywhere :: proc(t: ^testing.T) {
	for round in 0 ..< 8 {
		state := seeded(9310 + u64(round))
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, 3, 0, 1, 64)
		defer sim_destroy(&s)
		bound_world(&s)
		a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
		one := bound_put(&s, c, "one")
		two := bound_put(&s, c, "two")
		three := bound_put(&s, c, "three")
		sim_settle(&s)
		bound_tick(&s, 1000)
		testing.expect(t, bound_demote(&s, a, c))
		sim_settle(&s)
		sim_cut(&s, bound_link(&s, 1, 3))
		x, y, z := bound_value(a, one), bound_value(a, two), bound_value(a, three)
		borrowed, made := bound_forge(c, x.row, x.slot, x.kind, x.stamp, transmute([]byte)string("borrowed"), bound_number(a, y))
		testing.expect(t, made)
		twin, twinned := bound_forge(c, x.row, x.slot, x.kind, x.stamp, transmute([]byte)string("twin"), bound_number(a, x))
		testing.expect(t, twinned)
		moved, moving := bound_forge(c, z.row, z.slot, z.kind, z.stamp, transmute([]byte)string("moved"), bound_number(a, y))
		testing.expect(t, moving)
		_ = node_commit(&a.node, {borrowed}, nil)
		_ = node_commit(&a.node, {twin}, nil)
		_ = node_commit(&b.node, {moved}, nil)
		_ = node_commit(&b.node, {twin}, nil)
		sim_link(&s, 1, 3)
		sim_settle(&s)
		voids := bound_voids(a)
		for n in s.nodes {
			testing.expect_value(t, bound_voids(n), voids)
		}
		sim_check(&s)
		sim_bound_check(&s)
	}
}

@(test)
a_lagging_peer_takes_a_followed_row_once_it_catches_up :: proc(t: ^testing.T) {
	state := seeded(9312)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 3)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	ahead := node_id(&a.node, 2)
	testing.expect(t, node_write(&a.node, {{ahead, PLACE, .Place, node_stamp_row(&a.node, ahead), bound_place(2, 1)}}))
	sim_settle(&s)
	b.node.now = s.now + SKEW_MS - 1000
	testing.expect(t, node_write(&b.node, {{ahead, DATA, .Value, node_stamp_row(&b.node, ahead), transmute([]byte)string("ahead")}}))
	sim_settle(&s)
	testing.expect_value(t, len(bound_held(a, ahead)), 2)
	testing.expect(t, node_write(&a.node, {{ahead, DATA, .Value, node_stamp_row(&a.node, ahead), transmute([]byte)string("over")}}))
	sim_settle(&s)
	c.node.now = s.now - 2 * 60 * 1000
	sim_link(&s, 0, 2)
	pass_all(&s)
	l := s.links[bound_link(&s, 0, 2)]
	testing.expect_value(t, l.a.fault, Fault.None)
	testing.expect_value(t, l.b.fault, Fault.None)
	testing.expect_value(t, len(bound_held(c, ahead)), 0)
	c.node.now = s.now
	sim_settle(&s)
	testing.expect_value(t, l.a.fault, Fault.None)
	testing.expect_value(t, l.b.fault, Fault.None)
	testing.expect_value(t, len(bound_held(c, ahead)), len(bound_held(a, ahead)))
}

@(test)
an_ended_grant_moves_no_clock :: proc(t: ^testing.T) {
	state := seeded(9401)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	sim_settle(&s)
	mine := b.node.mine
	b.node.now = s.now + LEAP_MS - 30 * 1000
	ahead := node_id(&b.node, 2)
	cells := []Cell{{ahead, PLACE, .Place, node_stamp_row(&b.node, ahead), bound_place(2, 1)}}
	testing.expect(t, node_seal(&b.node, &cells[0], 0, nil))
	b.node.now, b.node.mine = s.now, mine
	_ = node_commit(&relay.node, cells, nil)
	sim_settle(&s)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect(t, x.node.mine >> 16 <= s.now)
	}
	fresh := node_id(&b.node, 2)
	testing.expect(t, node_write(&b.node, {{fresh, PLACE, .Place, node_stamp_row(&b.node, fresh), bound_place(2, 2)}}))
	pass_all(&s)
	for l in s.links {
		testing.expect_value(t, l.a.fault, Fault.None)
		testing.expect_value(t, l.b.fault, Fault.None)
	}
	for x in s.nodes {
		testing.expect_value(t, len(bound_held(x, fresh)), 1)
	}
}

@(test)
a_newer_bound_replaces_an_older :: proc(t: ^testing.T) {
	state := seeded(9501)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	status := bound_put(&s, c, "status")
	for i in 0 ..< 1500 {
		test_halt(t)
		bound_put(&s, c, "row")
		bound_tick(&s, 1)
		testing.expect(t, node_write(&c.node, {{status, DATA, .Value, node_stamp_row(&c.node, status), clone_bytes(transmute([]byte)string("s"))}}))
		if i % 100 == 0 {
			sim_settle(&s)
			free_all(context.temp_allocator)
		}
	}
	sim_settle(&s)
	first: int
	for cycle in 0 ..< 6 {
		bound_tick(&s, 1000)
		testing.expect(t, bound_demote(&s, a, c))
		sim_settle(&s)
		if cycle == 0 {
			first = len(a.node.roster.bytes)
			testing.expect(t, first > 2048)
		}
		testing.expect(t, len(a.node.roster.bytes) <= first + 64 * cycle)
		for x in s.nodes {
			testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		}
		bound_tick(&s, 1000)
		d := node_draft(&a.node)
		draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Write})
		bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
		testing.expect(t, ok && node_adopt(&a.node, bytes))
		sim_settle(&s)
		free_all(context.temp_allocator)
	}
}

@(test)
a_completion_that_replaces_a_bound_still_completes_its_draft :: proc(t: ^testing.T) {
	state := seeded(9502)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	bound_put(&s, c, "first")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	testing.expect(t, len(bound_grant(a, c).held) > 0)
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Write})
	again, granted := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, granted && node_adopt(&a.node, again))
	sim_settle(&s)
	bound_put(&s, c, "second")
	sim_settle(&s)
	bound_tick(&s, 1000)
	plain := draft_from(&a.node.roster, a.node.now << 16)
	draft_grant(&plain, c.keys.device, c.keys.signer, 2, {.Read})
	bytes, signed := roster_sign(&a.keys, s.root, &plain, context.temp_allocator)
	testing.expect(t, signed)
	adopt, completes := node_complete(&a.node, bytes)
	testing.expect(t, completes && string(adopt) != string(bytes))
	if !completes {
		return
	}
	drafted, sound := roster_parse(bytes, s.space)
	completed, taken := roster_parse(adopt, s.space)
	testing.expect(t, sound && taken)
	if !sound || !taken {
		return
	}
	defer roster_destroy(&drafted)
	defer roster_destroy(&completed)
	emptied := false
	for g, i in roster_member(&drafted, c.keys.device).grants {
		h := roster_member(&completed, c.keys.device).grants[i]
		emptied ||= g.until != 0 && len(g.held) > 0 && len(h.held) == 0
	}
	testing.expect(t, emptied)
	testing.expect(t, roster_completes(&completed, &drafted))
	testing.expect(t, node_adopt(&a.node, adopt))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
	}
	sim_check(&s)
}

@(test)
a_number_whose_cell_died_unbounded_is_not_bound_again :: proc(t: ^testing.T) {
	state := seeded(9701)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	one := bound_put(&s, c, "one")
	two := bound_put(&s, c, "two")
	sim_settle(&s)
	x, y := bound_value(a, one), bound_value(a, two)
	dead, kept := bound_number(a, x), bound_number(a, y)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	testing.expect(t, numbers_have(bound_grant(a, c).held, dead) && numbers_have(bound_grant(a, c).held, kept))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Write})
	again, granted := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, granted && node_adopt(&a.node, again))
	sim_settle(&s)
	bound_tick(&s, 10)
	testing.expect(t, node_write(&a.node, {{one, x.slot, .Value, node_stamp_row(&a.node, one), clone_bytes(transmute([]byte)string("over"))}}))
	sim_settle(&s)
	testing.expect(t, !bound_holds(a, x))
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	g := bound_grant(a, c)
	testing.expect(t, !numbers_have(g.held, dead) && numbers_have(g.held, kept))
	row := Id{2 << 32 | (x.stamp.time >> 16) / 1000, 4242}
	forged, made := bound_forge(c, row, PLACE, .Place, {x.stamp.time + 5, 77}, bound_place(2, 99), dead)
	testing.expect(t, made && !cell_lawful(&a.node.roster, &forged))
	_ = node_commit(&b.node, {forged}, nil)
	sim_settle(&s)
	for n in s.nodes {
		testing.expect(t, bound_holds(n, y) && (n == b || !bound_holds(n, forged)))
	}
}

@(test)
a_void_tells_where_its_row_was :: proc(t: ^testing.T) {
	state := seeded(310)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Remote
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	row := bound_put(&s, c, "gone")
	sim_settle(&s)
	grave := Cell{row, GRAVE, .Grave, node_stamp_row(&c.node, row), nil}
	testing.expect(t, node_write(&c.node, {grave}))
	sim_settle(&s)
	held := bound_held(a, row)
	testing.expect(t, len(held) == 1 && held[0].kind == .Grave)
	if len(held) != 1 {
		return
	}
	g := held[0]
	twin := Cell{row, GRAVE, .Grave, g.stamp, nil}
	testing.expect(t, cell_seal(&c.keys, &c.node.roster, &twin, 0, transmute([]byte)string("twin"), bound_number(a, g)))
	_ = node_commit(&b.node, {twin}, nil)
	told := ring_at(&b.node.events, b.node.events.next - 1)
	testing.expect(t, told.row == row && len(told.before) == 1 && len(told.after) == 0)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect(t, !bound_holds(x, g) && !bound_holds(x, twin))
		testing.expect_value(t, len(bound_held(x, row)), 0)
	}
	sim_check(&s)
}

@(test)
an_upgraded_admin_numbers_its_scopes_from_its_own_clock :: proc(t: ^testing.T) {
	state := seeded(311)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	a.keys.root = s.root
	testing.expect(t, a.node.roster.serial & SERIAL_R2 == 0)
	testing.expect(t, !node_renew(&c.node))
	a.node.clock = (s.now + LEAP_MS - 1000) << 16
	floor := node_floor(&a.node)
	testing.expect(t, node_renew(&a.node))
	testing.expect(t, !node_renew(&a.node))
	numbered := roster_scope(&a.node.roster, 2).numbered
	testing.expect(t, a.node.roster.serial & SERIAL_R2 != 0 && numbered > floor && numbered <= floor + 1)
	sim_settle(&s)
	for x in ([]^Sim_Node{b, c}) {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
	}
}

@(test)
only_the_signer_of_a_first_roster_renews_it_once_it_has_compared :: proc(t: ^testing.T) {
	state := seeded(9611)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	a.keys.root = s.root
	b.keys.root = s.root
	testing.expect(t, !node_renew(&a.node))
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	testing.expect(t, a.node.roster.serial & SERIAL_R2 == 0 && keyring_rules(&b.keys, &b.node.roster))
	testing.expect(t, !node_renew(&b.node))
	d := node_draft(&b.node)
	draft_grant(&d, s.nodes[2].keys.device, s.nodes[2].keys.signer, 2, {.Write})
	signed, ok := roster_sign(&b.keys, nil, &d, context.temp_allocator)
	legacy := test_first(signed, b.keys.seed)
	defer delete(legacy)
	testing.expect(t, ok && node_adopt(&b.node, legacy))
	sim_settle(&s)
	held := a.node.roster.serial
	testing.expect(t, held & SERIAL_R2 == 0 && held == b.node.roster.serial)
	testing.expect(t, !node_renew(&a.node))
	testing.expect(t, node_renew(&b.node))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, b.node.roster.serial)
	}
	testing.expect(t, b.node.roster.serial & SERIAL_R2 != 0 && b.node.roster.base == serial_count(held))
}

@(test)
a_stale_admin_cannot_undo_a_revocation :: proc(t: ^testing.T) {
	state := seeded(9601)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	a.keys.root = s.root
	first :: proc(s: ^Sim, a, c: ^Sim_Node, rights: Rights) -> bool {
		d := node_draft(&a.node)
		draft_grant(&d, c.keys.device, c.keys.signer, 2, rights)
		signed := roster_sign(&a.keys, s.root, &d, context.temp_allocator) or_return
		legacy := test_first(signed, s.root)
		defer delete(legacy)
		return node_adopt(&a.node, legacy)
	}
	if !testing.expect(t, first(&s, a, c, {.Write})) {
		return
	}
	sim_settle(&s)
	me, _ := author_index(&c.keys, &a.node.roster)
	sim_cut(&s, bound_link(&s, 1, 3))
	bound_tick(&s, 1000)
	if !testing.expect(t, first(&s, a, c, {.Read})) {
		return
	}
	sim_settle(&s)
	ended := a.node.roster.serial
	if !testing.expect(t, !author_allowed(&a.node.roster, me, 2, max(u64) - 1) && author_allowed(&b.node.roster, me, 2, max(u64) - 1)) {
		return
	}
	bound_tick(&s, 1000)
	if !testing.expect(t, !node_renew(&b.node)) {
		return
	}
	stale := node_draft(&b.node)
	draft_grant(&stale, b.keys.device, b.keys.signer, 1, {.Write, .Call, .Vouch})
	bytes, made := roster_sign(&b.keys, nil, &stale, context.temp_allocator)
	if !testing.expect(t, made && node_adopt(&b.node, bytes)) || !testing.expect(t, b.node.roster.serial & SERIAL_R2 != 0 && b.node.roster.serial > ended) {
		return
	}
	sim_link(&s, 1, 3)
	sim_settle(&s)
	testing.expect(t, b.node.roster.serial & SERIAL_R2 != 0 && b.node.roster.base >= serial_count(ended) && b.node.roster.serial > bytes_serial(bytes))
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, b.node.roster.serial)
		testing.expect(t, !author_allowed(&x.node.roster, me, 2, max(u64) - 1))
		testing.expect(t, x.node.lost.serial == 0)
	}
	testing.expect(t, !node_renew(&a.node))
	sim_check(&s)
}

@(test)
an_admin_on_a_stale_first_roster_cannot_drop_a_revocation :: proc(t: ^testing.T) {
	state := seeded(9621)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	a.keys.root = s.root
	sim_cut(&s, bound_link(&s, 1, 3))
	sim_cut(&s, bound_link(&s, 2, 3))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_revoke(&d, c.keys.device, 2)
	signed, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	legacy := test_first(signed, s.root)
	defer delete(legacy)
	testing.expect(t, ok && node_adopt(&a.node, legacy))
	sim_settle(&s)
	revoked := a.node.roster.serial
	testing.expect(t, revoked & SERIAL_R2 == 0 && s.nodes[3].node.roster.serial == revoked)
	e := node_draft(&b.node)
	scope := draft_scope(&e, {.Signed})
	bytes, made := roster_sign(&b.keys, nil, &e, context.temp_allocator)
	testing.expect(t, made && node_adopt(&b.node, bytes))
	testing.expect(t, b.node.roster.serial & SERIAL_R2 != 0 && b.node.roster.base < serial_count(revoked))
	testing.expect(t, !node_adopt(&s.nodes[3].node, bytes) && !node_adopt(&a.node, bytes))
	sim_link(&s, 1, 3)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect(t, roster_scope(&b.node.roster, scope) != nil)
	row := bound_put(&s, b, "secret after c was revoked")
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, b.node.roster.serial)
		m := roster_member(&x.node.roster, c.keys.device)
		testing.expect(t, m != nil && member_rights(m, 2) == {})
	}
	testing.expect(t, b.node.roster.base >= serial_count(revoked))
	held := bound_value(a, row)
	testing.expect(t, held.stamp != {} && cell_open(&a.keys, &a.node.roster, &held))
	for h in bound_held(c, row) {
		h := h
		testing.expect(t, !cell_open(&c.keys, &c.node.roster, &h))
	}
	testing.expect_value(t, census(&b.node.store, shelved = true, reader = a), census(&a.node.store, shelved = true, reader = a))
}

@(private)
stale_first_world :: proc(s: ^Sim, apart: []int) -> (revoked: u64) {
	t := s.t
	sim_level(s)
	for i in 0 ..< 4 {
		sim_link(s, i, 4)
	}
	sim_settle(s)
	a, v := s.nodes[0], s.nodes[3]
	a.keys.root = s.root
	#reverse for l, i in s.links {
		if slice.contains(apart, l.an) || slice.contains(apart, l.bn) {
			sim_cut(s, i)
		}
	}
	bound_tick(s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, v.keys.device, v.keys.signer, 2, {.Read})
	signed, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	legacy := test_first(signed, s.root)
	defer delete(legacy)
	testing.expect(t, ok && node_adopt(&a.node, legacy))
	sim_settle(s)
	revoked = a.node.roster.serial
	testing.expect(t, revoked & SERIAL_R2 == 0 && v.node.roster.serial == revoked && s.nodes[4].node.roster.serial == revoked)
	return
}

@(private)
stale_govern :: proc(s: ^Sim, x: ^Sim_Node, root: Maybe(Key32), times := 1) {
	for i in 0 ..< times {
		bound_tick(s, 10)
		d := node_draft(&x.node)
		draft_grant(&d, s.nodes[3].keys.device, s.nodes[3].keys.signer, 1, {.Read, .Write} if i % 2 == 0 else {.Read, .Write, .Call})
		bytes, ok := roster_sign(&x.keys, root, &d, context.temp_allocator)
		testing.expect(s.t, ok && node_adopt(&x.node, bytes))
	}
}

@(private)
stale_converged :: proc(s: ^Sim, revoked: u64, apart := -1) {
	t := s.t
	want: u64
	for x, i in s.nodes {
		if i == apart {
			continue
		}
		want = x.node.roster.serial if want == 0 else want
		testing.expect_value(t, x.node.roster.serial, want)
		testing.expect(t, x.node.roster.serial & SERIAL_R2 != 0 && x.node.roster.base >= serial_count(revoked) && x.node.lost.serial == 0)
		m := roster_member(&x.node.roster, s.nodes[3].keys.device)
		testing.expect(t, m != nil && .Write not_in member_rights(m, 2))
	}
}

@(test)
two_admins_on_stale_first_rosters_keep_a_revocation :: proc(t: ^testing.T) {
	state := seeded(9631)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 4, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	b, c := s.nodes[1], s.nodes[2]
	c.keys.root = s.root
	revoked := stale_first_world(&s, {1, 2})
	stale_govern(&s, b, nil)
	stale_govern(&s, c, s.root)
	testing.expect(t, b.node.roster.serial != c.node.roster.serial && b.node.roster.base < serial_count(revoked) && c.node.roster.base < serial_count(revoked))
	sim_link(&s, 1, 4)
	sim_link(&s, 2, 4)
	sim_settle(&s)
	stale_converged(&s, revoked)
	sim_check(&s)
}

@(test)
a_revocation_holds_though_its_signer_never_returns :: proc(t: ^testing.T) {
	state := seeded(9641)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 4, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	revoked := stale_first_world(&s, {1})
	sim_cut(&s, bound_link(&s, 0, 4))
	for x in s.nodes {
		testing.expect(t, !node_renew(&x.node))
	}
	stale_govern(&s, b, nil)
	sim_link(&s, 1, 4)
	sim_settle(&s)
	testing.expect_value(t, a.node.roster.serial, revoked)
	stale_converged(&s, revoked, apart = 0)
}

@(test)
a_merge_that_loses_to_a_busier_roster_is_made_again :: proc(t: ^testing.T) {
	state := seeded(9651)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 4, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	b, c := s.nodes[1], s.nodes[2]
	c.keys.root = s.root
	revoked := stale_first_world(&s, {1, 2})
	stale_govern(&s, b, nil)
	sim_link(&s, 1, 4)
	sim_settle(&s)
	merged := b.node.roster.serial
	testing.expect(t, b.node.roster.base >= serial_count(revoked) && s.nodes[4].node.roster.serial == merged)
	stale_govern(&s, c, s.root, 6)
	testing.expect(t, c.node.roster.serial > merged && c.node.roster.base < serial_count(revoked))
	sim_link(&s, 2, 4)
	sim_settle(&s)
	stale_converged(&s, revoked)
	sim_check(&s)
}

@(test)
a_member_a_first_roster_revokes_loses_every_scope_in_the_merge :: proc(t: ^testing.T) {
	state := seeded(9661)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	d := node_draft(&a.node)
	draft_revoke(&d, c.keys.device)
	signed, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	legacy := test_first(signed, s.root)
	defer delete(legacy)
	first, sound := roster_parse(legacy, s.space, nil)
	defer roster_destroy(&first)
	testing.expect(t, ok && sound && !member_active(roster_member(&first, c.keys.device)))
	e := node_draft(&b.node)
	scope := draft_scope(&e, {.Signed})
	draft_grant(&e, c.keys.device, c.keys.signer, scope, {.Read, .Write})
	bytes, made := roster_sign(&b.keys, nil, &e, context.temp_allocator)
	testing.expect(t, made && node_adopt(&b.node, bytes))
	m := node_draft(&b.node)
	testing.expect(t, draft_merge(&m, &first, m.basis))
	for x in m.members {
		if x.device == c.keys.device {
			x := x
			testing.expect(t, !member_active(&x) && member_rights(&x, scope) == {} && member_rights(&x, 1) == {})
		}
	}
	for z in m.scopes {
		testing.expect(t, z.rotate || z.id == scope && !z.known)
	}
}

@(test)
a_new_charter_signed_in_the_first_version_is_merged_on_top :: proc(t: ^testing.T) {
	state := seeded(9671)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 4, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	for i in 0 ..< 4 {
		sim_link(&s, i, 4)
	}
	sim_settle(&s)
	a, b, c, v := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	a.keys.root = s.root
	sim_cut(&s, bound_link(&s, 1, 4))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, v.keys.device, v.keys.signer, 2, {.Read})
	for &m in d.members {
		if m.device == c.keys.device {
			m.admin = true
		}
	}
	signed, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	legacy := test_first(signed, s.root)
	defer delete(legacy)
	testing.expect(t, ok && node_adopt(&a.node, legacy))
	sim_settle(&s)
	chartered := a.node.roster.term
	testing.expect(t, chartered > b.node.roster.term && keyring_rules(&c.keys, &c.node.roster) && a.node.roster.serial & SERIAL_R2 == 0)
	stale_govern(&s, b, nil)
	testing.expect(t, b.node.roster.serial & SERIAL_R2 != 0 && b.node.roster.term < chartered)
	sim_link(&s, 1, 4)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, b.node.roster.serial)
		testing.expect(t, x.node.roster.serial & SERIAL_R2 != 0 && x.node.roster.term == chartered && x.node.lost.serial == 0)
		testing.expect(t, slice.contains(x.node.roster.admins, c.keys.signer))
		m := roster_member(&x.node.roster, v.keys.device)
		testing.expect(t, m != nil && .Write not_in member_rights(m, 2))
	}
	sim_check(&s)
}

@(test)
an_owner_begins_a_term_when_its_count_runs_out :: proc(t: ^testing.T) {
	state := seeded(9681)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	held := a.node.roster.serial
	testing.expect(t, held & SERIAL_R2 != 0)
	d := node_draft(&a.node)
	d.last = held & ~(COUNT_MOST << COUNT_SHIFT) | COUNT_MOST << COUNT_SHIFT
	_, fault := roster_sign_fault(&b.keys, nil, &d, context.temp_allocator)
	testing.expect_value(t, fault, Sign_Fault.Serial_Exhausted)
	d = node_draft(&a.node)
	d.last = held & ~(COUNT_MOST << COUNT_SHIFT) | COUNT_MOST << COUNT_SHIFT
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	l, sound := roster_lineage(bytes, s.space)
	testing.expect(t, ok && sound && serial_term(l.serial) == serial_term(held) + 1 && serial_count(l.serial) == 1)
	d = node_draft(&a.node)
	d.last = held & ~(COUNT_MOST << COUNT_SHIFT) | (COUNT_MOST - 1) << COUNT_SHIFT
	most, signed := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	m, read := roster_lineage(most, s.space)
	testing.expect(t, signed && read && serial_term(m.serial) == serial_term(held) && serial_count(m.serial) == COUNT_MOST)
	testing.expect(t, node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes))
}

@(test)
a_first_roster_of_any_count_is_renewed :: proc(t: ^testing.T) {
	state := seeded(9691)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	a := s.nodes[0]
	a.keys.root = s.root
	d := node_draft(&a.node)
	d.absorb = 1 << 22
	signed, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok)
	if !ok {
		return
	}
	legacy := test_first(signed, s.root)
	defer delete(legacy)
	testing.expect(t, ok && node_adopt(&a.node, legacy))
	for i in 0 ..< 2 {
		sim_link(&s, i, 2)
	}
	sim_settle(&s)
	count := serial_count(a.node.roster.serial)
	testing.expect(t, count > 4096 && a.node.roster.serial & SERIAL_R2 == 0)
	testing.expect(t, node_renew(&a.node))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		testing.expect(t, x.node.roster.serial & SERIAL_R2 != 0 && x.node.roster.base == count)
	}
}

@(private)
first_adopt :: proc(s: ^Sim, x: ^Sim_Node, d: ^Draft) {
	signed, ok := roster_sign(&x.keys, s.root, d, context.temp_allocator)
	if !testing.expect(s.t, ok) {
		return
	}
	legacy := test_first(signed, s.root)
	defer delete(legacy)
	testing.expect(s.t, node_adopt(&x.node, legacy))
}

@(private)
stale_edit :: proc(t: ^testing.T, seed: u64, write, adds: bool) {
	state := seeded(seed)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	a.keys.root = s.root
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read, .Write, .Call})
	first_adopt(&s, a, &d)
	sim_settle(&s)
	sim_cut(&s, bound_link(&s, 1, 3))
	sim_cut(&s, bound_link(&s, 2, 3))
	bound_tick(&s, 1000)
	d = node_draft(&a.node)
	if write {
		draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read, .Call})
	} else {
		draft_revoke(&d, c.keys.device, 2)
	}
	first_adopt(&s, a, &d)
	sim_settle(&s)
	revoked := a.node.roster.serial
	kept := member_rights(roster_member(&a.node.roster, c.keys.device), 2)
	if !testing.expect(t, revoked & SERIAL_R2 == 0 && s.nodes[3].node.roster.serial == revoked && kept == (Rights{.Read, .Call} if write else {})) {
		return
	}
	e := node_draft(&b.node)
	had := member_rights(roster_member(&b.node.roster, c.keys.device), 2)
	draft_grant(&e, c.keys.device, c.keys.signer, 2, had + {.Vouch} if adds else had - {.Call})
	bytes, made := roster_sign(&b.keys, nil, &e, context.temp_allocator)
	if !testing.expect(t, made && node_adopt(&b.node, bytes)) {
		return
	}
	edited := member_rights(roster_member(&b.node.roster, c.keys.device), 2)
	testing.expect(t, had == {.Read, .Write, .Call} && .Write in edited && edited != had && b.node.roster.base < serial_count(revoked))
	sim_link(&s, 1, 3)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	row := bound_put(&s, b, "written after the revocation")
	sim_settle(&s)
	merged := Rights{} if !write else Rights{.Read, .Call, .Vouch} if adds else Rights{.Read}
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, b.node.roster.serial)
		testing.expect(t, x.node.roster.base >= serial_count(revoked) && x.node.lost.serial == 0)
		m := roster_member(&x.node.roster, c.keys.device)
		testing.expect(t, m != nil && member_rights(m, 2) == merged)
	}
	held := bound_value(a, row)
	testing.expect(t, held.stamp != {} && cell_open(&a.keys, &a.node.roster, &held))
	if !write {
		for h in bound_held(c, row) {
			h := h
			testing.expect(t, !cell_open(&c.keys, &c.node.roster, &h))
		}
	}
}

@(test)
a_read_revoked_in_the_first_version_holds_though_a_stale_admin_adds_a_right :: proc(t: ^testing.T) {
	stale_edit(t, 9701, write = false, adds = true)
}

@(test)
a_read_revoked_in_the_first_version_holds_though_a_stale_admin_takes_a_right :: proc(t: ^testing.T) {
	stale_edit(t, 9702, write = false, adds = false)
}

@(test)
a_write_ended_in_the_first_version_holds_though_a_stale_admin_adds_a_right :: proc(t: ^testing.T) {
	stale_edit(t, 9703, write = true, adds = true)
}

@(test)
a_write_ended_in_the_first_version_holds_though_a_stale_admin_takes_a_right :: proc(t: ^testing.T) {
	stale_edit(t, 9704, write = true, adds = false)
}

@(private)
stale_split :: proc(s: ^Sim) -> (revoked: u64) {
	t := s.t
	s.denied = true
	sim_level(s)
	for i in 0 ..< 4 {
		sim_link(s, i, 4)
	}
	sim_settle(s)
	a, b, w, v := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	a.keys.root = s.root
	#reverse for l, i in s.links {
		if l.an != 0 && l.bn != 0 {
			sim_cut(s, i)
		}
	}
	bound_tick(s, 1000)
	d := node_draft(&a.node)
	draft_revoke(&d, v.keys.device)
	first_adopt(s, a, &d)
	sim_settle(s)
	revoked = a.node.roster.serial
	testing.expect(t, revoked & SERIAL_R2 == 0 && s.nodes[4].node.roster.serial == revoked && !member_active(roster_member(&a.node.roster, v.keys.device)))
	stale_govern(s, b, nil, 2)
	sim_link(s, 1, 2)
	sim_link(s, 1, 3)
	sim_settle(s)
	testing.expect(t, w.node.roster.serial == b.node.roster.serial && v.node.roster.serial == b.node.roster.serial && b.node.roster.base < serial_count(revoked))
	#reverse for l, i in s.links {
		if l.an == 1 || l.bn == 1 {
			sim_cut(s, i)
		}
	}
	return
}

@(private)
stale_healed :: proc(s: ^Sim, revoked: u64, before: Id) {
	t := s.t
	a, w, v := s.nodes[0], s.nodes[2], s.nodes[3]
	row := bound_put(s, w, "written once healed", 1)
	sim_settle(s)
	for x, i in s.nodes {
		if i == 1 || i == 3 {
			continue
		}
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		testing.expect(t, x.node.roster.serial & SERIAL_R2 != 0 && x.node.roster.base >= serial_count(revoked) && x.node.lost.serial == 0)
		m := roster_member(&x.node.roster, v.keys.device)
		testing.expect(t, m == nil || !member_active(m))
	}
	for id in ([]Id{before, row}) {
		held := bound_value(a, id)
		testing.expect(t, held.stamp != {} && cell_open(&a.keys, &a.node.roster, &held))
	}
	for h in bound_held(v, row) {
		h := h
		testing.expect(t, !cell_open(&v.keys, &v.node.roster, &h))
	}
}

@(test)
a_revoked_device_stops_reading_once_an_admin_is_reachable :: proc(t: ^testing.T) {
	state := seeded(9711)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 4, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	revoked := stale_split(&s)
	before := bound_put(&s, s.nodes[2], "written while apart", 1)
	sim_link(&s, 2, 4)
	sim_link(&s, 2, 3)
	sim_settle(&s)
	stale_healed(&s, revoked, before)
}

@(test)
a_roster_refused_is_offered_again_once_the_peer_moves :: proc(t: ^testing.T) {
	state := seeded(9721)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 4, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	revoked := stale_split(&s)
	a, w, relay := s.nodes[0], s.nodes[2], s.nodes[4]
	sim_cut(&s, bound_link(&s, 0, 4))
	before := bound_put(&s, w, "written while apart", 1)
	sim_link(&s, 2, 4)
	sim_link(&s, 2, 3)
	sim_settle(&s)
	stale := w.node.roster.serial
	if !testing.expect(t, relay.node.roster.serial == revoked && relay.node.lost.serial == stale) {
		return
	}
	d := node_draft(&a.node)
	renewed, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	l, read := roster_lineage(renewed, s.space)
	if !testing.expect(t, ok && read && l.serial < stale && node_adopt(&a.node, renewed) && node_adopt(&relay.node, renewed)) {
		return
	}
	sim_settle(&s)
	testing.expect(t, relay.node.roster.serial == stale && relay.node.lost.serial == l.serial)
	sim_link(&s, 0, 4)
	sim_settle(&s)
	stale_healed(&s, revoked, before)
}

@(private)
Merged :: struct {
	device: Key32,
	scope:  Scope,
	rights: Rights,
}

@(private)
merged_check :: proc(s: ^Sim, by: ^Sim_Node, want: []Merged, loc := #caller_location) {
	for x, i in s.nodes {
		testing.expect_value(s.t, x.node.roster.serial, by.node.roster.serial, loc = loc)
		testing.expect(s.t, x.node.roster.serial & SERIAL_R2 != 0 && x.node.lost.serial == 0, loc = loc)
		for w, j in want {
			m := roster_member(&x.node.roster, w.device)
			held := member_rights(m, w.scope) if m != nil else Rights{}
			testing.expectf(s.t, m != nil && held == w.rights, "node %d holds %v in scope %d, not %v, for the %d wanted (member %v)", i, held, w.scope, w.rights, j, m != nil, loc = loc)
		}
	}
}

@(private)
merge_world :: proc(t: ^testing.T, s: ^Sim, seed: u64) -> (a, b, c: ^Sim_Node) {
	sim_init(t, s, 3, 0, 1, 64, first = true)
	sim_level(s)
	for i in 0 ..< 3 {
		sim_link(s, i, 3)
	}
	sim_settle(s)
	a, b, c = s.nodes[0], s.nodes[1], s.nodes[2]
	a.keys.root = s.root
	return
}

@(test)
a_grant_and_a_member_a_stale_admin_adds_outlast_an_unrelated_first_version_change :: proc(t: ^testing.T) {
	state := seeded(9771)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	a, b, c := merge_world(t, &s, 9771)
	defer sim_destroy(&s)
	y, z := test_keyring(), test_keyring()
	defer keyring_destroy(&y)
	defer keyring_destroy(&z)
	sim_cut(&s, bound_link(&s, 1, 3))
	bound_tick(&s, 1000)
	e := node_draft(&b.node)
	draft_grant(&e, c.keys.device, c.keys.signer, 2, {.Read, .Write})
	draft_grant(&e, y.device, y.signer, 1, {.Read, .Write})
	stale, made := roster_sign(&b.keys, nil, &e, context.temp_allocator)
	testing.expect(t, made && node_adopt(&b.node, stale))
	d := node_draft(&a.node)
	draft_grant(&d, z.device, z.signer, 1, {.Read, .Write})
	first_adopt(&s, a, &d)
	sim_settle(&s)
	testing.expect(t, a.node.roster.serial & SERIAL_R2 == 0 && b.node.roster.serial & SERIAL_R2 != 0)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	merged_check(&s, b, {{c.keys.device, 2, {.Read, .Write}}, {y.device, 1, {.Read, .Write}}, {z.device, 1, {.Read, .Write}}})
}

@(test)
a_grant_and_a_member_the_first_version_adds_outlast_an_unrelated_stale_change :: proc(t: ^testing.T) {
	state := seeded(9772)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	a, b, c := merge_world(t, &s, 9772)
	defer sim_destroy(&s)
	y, z := test_keyring(), test_keyring()
	defer keyring_destroy(&y)
	defer keyring_destroy(&z)
	sim_cut(&s, bound_link(&s, 1, 3))
	bound_tick(&s, 1000)
	e := node_draft(&b.node)
	draft_grant(&e, y.device, y.signer, 1, {.Read, .Write})
	stale, made := roster_sign(&b.keys, nil, &e, context.temp_allocator)
	testing.expect(t, made && node_adopt(&b.node, stale))
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read, .Write})
	draft_grant(&d, z.device, z.signer, 1, {.Read, .Write})
	first_adopt(&s, a, &d)
	sim_settle(&s)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	merged_check(&s, b, {{c.keys.device, 2, {.Read, .Write}}, {y.device, 1, {.Read, .Write}}, {z.device, 1, {.Read, .Write}}})
}

@(private)
legacy_sign :: proc(s: ^Sim, chain: ^Roster, d: ^Draft) -> []byte {
	signed, ok := roster_sign(&s.nodes[0].keys, s.root, d, context.temp_allocator)
	assert(ok)
	legacy := test_first(signed, s.root)
	roster_destroy(chain)
	sound: bool
	chain^, sound = roster_parse(legacy, s.space, nil)
	assert(sound)
	return legacy
}

@(test)
grants_of_this_version_outlast_every_roster_a_first_version_owner_keeps_signing :: proc(t: ^testing.T) {
	state := seeded(9773)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	a, b, c := merge_world(t, &s, 9773)
	defer sim_destroy(&s)
	chain, sound := roster_parse(a.node.roster.bytes, s.space, nil)
	defer roster_destroy(&chain)
	testing.expect(t, sound && chain.serial & SERIAL_R2 == 0)
	bound_tick(&s, 1000)
	e := node_draft(&b.node)
	draft_grant(&e, c.keys.device, c.keys.signer, 2, {.Read, .Write})
	granted, made := roster_sign(&b.keys, nil, &e, context.temp_allocator)
	testing.expect(t, made && node_adopt(&b.node, granted))
	sim_settle(&s)
	phantoms: [3]Keyring
	want := make([dynamic]Merged, context.temp_allocator)
	append(&want, Merged{c.keys.device, 2, {.Read, .Write}})
	for &p, i in phantoms {
		p = test_keyring()
		bound_tick(&s, 1000)
		d := draft_from(&chain, node_floor(&a.node) + 1)
		if i < len(phantoms) - 1 {
			draft_grant(&d, p.device, p.signer, 1, {.Read, .Write})
			append(&want, Merged{p.device, 1, {.Read, .Write}})
		} else {
			draft_revoke(&d, c.keys.device, 2)
			want[0].rights = {}
		}
		legacy := legacy_sign(&s, &chain, &d)
		defer delete(legacy)
		l, _ := roster_lineage(legacy, s.space)
		testing.expect(t, node_lose(&b.node, legacy, l))
		sim_settle(&s)
		testing.expect(t, b.node.roster.base == serial_count(chain.serial))
		merged_check(&s, b, want[:])
	}
	for &p in phantoms {
		keyring_destroy(&p)
	}
}

@(private)
test_framed :: proc(bytes: []byte) -> []byte {
	f := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&f, .Roster)
	append(&f, ..bytes)
	frame_end(&f, at)
	return f[:]
}

@(test)
a_lower_serial_is_sent_to_once_and_only_from_a_roster_that_verifies :: proc(t: ^testing.T) {
	state := seeded(9761)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	a := s.nodes[0]
	old := slice.clone(a.node.roster.bytes, context.temp_allocator)
	mid: []byte
	for i in 0 ..< 2 {
		d := node_draft(&a.node)
		bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
		testing.expect(t, ok && node_adopt(&a.node, bytes))
		mid = bytes if i == 0 else mid
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	a_from_b := s.links[0].a
	size := len(a.node.roster.bytes)
	start := len(a_from_b.out)
	for _ in 0 ..< 100 {
		testing.expect(t, session_input(a_from_b, test_framed(old)))
	}
	resent := len(a_from_b.out) - start
	testing.expectf(t, resent >= size && resent < 2 * size, "a roster sent again 100 times made %d bytes, not one roster's %d", resent, size)
	forged := slice.clone(mid, context.temp_allocator)
	forged[len(forged) - 1] ~= 1
	start = len(a_from_b.out)
	for _ in 0 ..< 100 {
		_ = session_input(a_from_b, test_framed(forged))
	}
	testing.expectf(t, a_from_b.fault == .Malformed && len(a_from_b.out) - start < size, "100 forged rosters made %d bytes and %v", len(a_from_b.out) - start, a_from_b.fault)
}

@(private)
test_rebase :: proc(bytes: []byte, seed: Key32, base: u64) -> []byte {
	rd := Reader{buf = bytes[:len(bytes) - 64]}
	w := make([dynamic]byte)
	append(&w, ..read_take(&rd, 6 + 32))
	write_bytes(&w, read_bytes(&rd))
	write_varint(&w, read_varint(&rd))
	_ = read_varint(&rd)
	write_varint(&w, base)
	assert(!rd.bad)
	append(&w, ..rd.buf[rd.pos:])
	seed := seed
	sk: ed25519.Private_Key
	assert(ed25519.private_key_set_bytes(&sk, seed[:]))
	sig: [64]byte
	ed25519.sign(&sk, w[:], sig[:])
	append(&w, ..sig[:])
	return w[:]
}

@(test)
a_base_beyond_any_first_count_is_refused :: proc(t: ^testing.T) {
	state := seeded(9731)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	d := node_draft(&a.node)
	d.absorb = FIRST_COUNT_MOST + 1
	_, fault := roster_sign_fault(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect_value(t, fault, Sign_Fault.Serial_Exhausted)
	d = node_draft(&a.node)
	d.absorb = FIRST_COUNT_MOST
	most, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	if !testing.expect(t, ok) {
		return
	}
	beyond := test_rebase(most, s.root, FIRST_COUNT_MOST + 1)
	defer delete(beyond)
	same := test_rebase(most, s.root, FIRST_COUNT_MOST)
	defer delete(same)
	_, claims := roster_lineage(beyond, s.space)
	r, sound := roster_parse(beyond, s.space, nil)
	defer roster_destroy(&r)
	testing.expect(t, !claims && !sound && !node_adopt(&b.node, beyond))
	testing.expect(t, node_adopt(&b.node, same) && b.node.roster.base == FIRST_COUNT_MOST)
}

@(test)
a_lost_roster_sent_again_is_not_verified_again :: proc(t: ^testing.T) {
	state := seeded(9741)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 4, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	revoked := stale_split(&s)
	a, w := s.nodes[0], s.nodes[2]
	newer := roster_lineage_of(&a.node.roster)
	older, read := roster_lineage(s.roster, s.space)
	testing.expect(t, read && newer.serial == revoked && lineage_kept(node_lineage(&w.node), newer))
	testing.expect(t, node_lose(&w.node, a.node.roster.bytes, newer) && w.node.lost.serial == revoked)
	verified := roster_work.verified
	for _ in 0 ..< 8 {
		testing.expect(t, node_lose(&w.node, a.node.roster.bytes, newer) && node_lose(&w.node, s.roster, older))
	}
	testing.expect_value(t, roster_work.verified, verified)
	testing.expect_value(t, w.node.lost.serial, revoked)
}

@(test)
a_signer_missing_a_cell_an_older_bound_held_may_not_end_its_writer_again :: proc(t: ^testing.T) {
	state := seeded(9751)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	kept := bound_put(&s, c, "held by all")
	sim_settle(&s)
	sim_cut(&s, bound_link(&s, 0, 3))
	gone := bound_put(&s, c, "held by all but the owner")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, b, c))
	sim_settle(&s)
	first := bound_grant(relay, c)
	testing.expect(t, first.until != 0 && len(first.held) == 1 && len(bound_held(relay, gone)) > 0 && len(bound_held(a, gone)) == 0)
	testing.expect(t, node_adopt(&a.node, b.node.roster.bytes))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Write})
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&a.node, bytes))
	bound_tick(&s, 1000)
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Read}), Sign_Fault.Behind)
	sim_link(&s, 0, 3)
	sim_settle(&s)
	testing.expect(t, len(bound_held(a, gone)) > 0)
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Read}), Sign_Fault.None)
	sim_settle(&s)
	last := bound_grant(a, c)
	testing.expect(t, last.until > first.until && len(last.held) > 0)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		testing.expect(t, len(bound_held(x, kept)) > 0 && len(bound_held(x, gone)) > 0)
	}
	sim_bound_check(&s)
	sim_check(&s)
}

@(test)
a_replica_that_skips_the_restoring_roster_lets_go_of_a_cell_the_new_bound_leaves_out :: proc(t: ^testing.T) {
	state := seeded(9752)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	row := bound_put(&s, c, "first")
	sim_settle(&s)
	first := bound_value(b, row)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	testing.expect(t, numbers_have(bound_grant(b, c).held, bound_number(b, first)))
	sim_cut(&s, bound_link(&s, 1, 3))
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	bound_tick(&s, 1000)
	again := []Cell{{row, DATA, .Value, node_stamp_row(&c.node, row), clone_bytes(transmute([]byte)string("second"))}}
	testing.expect(t, node_write(&c.node, again))
	sim_settle(&s)
	testing.expect(t, !bound_holds(a, first))
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Read}), Sign_Fault.None)
	sim_settle(&s)
	testing.expect(t, bound_holds(b, first) && node_adopt(&b.node, a.node.roster.bytes))
	testing.expect(t, !bound_holds(b, first))
	sim_link(&s, 1, 3)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		testing.expect(t, !bound_holds(x, first))
	}
	sim_bound_check(&s)
	sim_check(&s)
}

@(test)
a_cell_an_ended_grant_holds_comes_back_once_what_killed_it_is_void :: proc(t: ^testing.T) {
	state := seeded(9753)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	testing.expect_value(t, sim_govern(&s, a, {b}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	row := bound_put(&s, c, "first")
	sim_settle(&s)
	first := bound_value(a, row)
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Read}), Sign_Fault.None)
	sim_settle(&s)
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	bound_tick(&s, 1000)
	over := []Cell{{row, DATA, .Value, node_stamp_row(&b.node, row), clone_bytes(transmute([]byte)string("over"))}}
	testing.expect(t, node_write(&b.node, over))
	sim_settle(&s)
	killer := bound_value(a, row)
	testing.expect(t, killer.stamp == over[0].stamp && !bound_holds(a, first))
	testing.expect_value(t, sim_govern(&s, a, {b}, {.Read}), Sign_Fault.None)
	sim_settle(&s)
	twin, made := bound_forge(b, killer.row, killer.slot, killer.kind, killer.stamp, transmute([]byte)string("twin"), bound_number(a, killer))
	testing.expect(t, made)
	_ = node_commit(&relay.node, {twin}, nil)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect(t, !bound_holds(x, killer) && !bound_holds(x, twin))
		testing.expectf(t, bound_holds(x, first), "node %v did not take back the cell the void one killed", x.keys.device[0])
	}
	sim_bound_check(&s)
	sim_check(&s)
}

@(test)
a_writer_whose_cell_forgeries_crowded_out_may_be_ended_again :: proc(t: ^testing.T) {
	state := seeded(9754)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	lent := [2]Id{bound_put(&s, c, "two"), bound_put(&s, c, "six")}
	row := bound_put(&s, c, "one")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	x := bound_value(a, row)
	forged := make([dynamic]Cell, context.temp_allocator)
	for i := 0; len(forged) < VOIDS_MOST && i < 1000; i += 1 {
		f, made := bound_forge(c, x.row, x.slot, x.kind, x.stamp, transmute([]byte)fmt.tprintf("%3d", i), bound_number(a, bound_value(a, lent[len(forged)])))
		if made && string(f.body) < string(x.body) {
			append(&forged, f)
		}
	}
	testing.expect_value(t, len(forged), VOIDS_MOST)
	_ = node_commit(&a.node, forged[:], nil)
	sim_settle(&s)
	for y in s.nodes {
		testing.expect(t, !bound_holds(y, x))
		for v in store_void_cells(&y.node.store, x.row, x.slot, x.kind, x.stamp) {
			testing.expect(t, string(v.body) != string(x.body))
		}
	}
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Read}), Sign_Fault.None)
	sim_settle(&s)
	for y in s.nodes {
		testing.expect_value(t, y.node.roster.serial, a.node.roster.serial)
		testing.expect(t, !bound_holds(y, x))
	}
	sim_bound_check(&s)
	sim_check(&s)
}

@(test)
a_cell_lost_before_its_bound_was_heard_of_stays_spent :: proc(t: ^testing.T) {
	state := seeded(9755)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	testing.expect_value(t, sim_govern(&s, a, {b}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	row := bound_put(&s, c, "first")
	sim_settle(&s)
	first := bound_value(a, row)
	sim_cut(&s, bound_link(&s, 0, 3))
	bound_tick(&s, 1000)
	over := []Cell{{row, DATA, .Value, node_stamp_row(&b.node, row), clone_bytes(transmute([]byte)string("over"))}}
	testing.expect(t, node_write(&b.node, over))
	sim_settle(&s)
	testing.expect(t, !bound_holds(b, first) && bound_holds(a, first))
	testing.expect(t, bound_demote(&s, a, c))
	testing.expect(t, numbers_have(bound_grant(a, c).held, bound_number(a, first)))
	sim_link(&s, 0, 3)
	sim_settle(&s)
	testing.expect_value(t, b.node.roster.serial, a.node.roster.serial)
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	testing.expect(t, !bound_holds(b, first) && !store_voided(&b.node.store, cell_key(first.row, first.slot, first.kind, first.stamp), first.kind))
	testing.expect_value(t, sim_govern(&s, b, {c}, {.Read}), Sign_Fault.None)
	sim_settle(&s)
	for y in s.nodes {
		testing.expect_value(t, y.node.roster.serial, b.node.roster.serial)
		testing.expect(t, !bound_holds(y, first))
	}
	sim_bound_check(&s)
	sim_check(&s)
}

@(test)
a_cell_that_arrives_already_overwritten_stays_spent :: proc(t: ^testing.T) {
	state := seeded(9756)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	testing.expect_value(t, sim_govern(&s, a, {b}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	sim_cut(&s, bound_link(&s, 1, 3))
	row := bound_put(&s, c, "first")
	sim_settle(&s)
	first := bound_value(a, row)
	sim_cut(&s, bound_link(&s, 0, 3))
	bound_tick(&s, 1000)
	over := []Cell{{row, DATA, .Value, node_stamp_row(&b.node, row), clone_bytes(transmute([]byte)string("over"))}}
	testing.expect(t, node_write(&b.node, over))
	testing.expect(t, bound_demote(&s, a, c))
	testing.expect(t, numbers_have(bound_grant(a, c).held, bound_number(a, first)))
	sim_link(&s, 1, 3)
	sim_settle(&s)
	testing.expect(t, !bound_holds(b, first) && bound_value(b, row).stamp == over[0].stamp)
	sim_link(&s, 0, 3)
	sim_settle(&s)
	testing.expect_value(t, b.node.roster.serial, a.node.roster.serial)
	testing.expect_value(t, sim_govern(&s, a, {c}, {.Write}), Sign_Fault.None)
	sim_settle(&s)
	testing.expect(t, !bound_holds(b, first) && !store_voided(&b.node.store, cell_key(first.row, first.slot, first.kind, first.stamp), first.kind))
	testing.expect_value(t, sim_govern(&s, b, {c}, {.Read}), Sign_Fault.None)
	sim_settle(&s)
	for y in s.nodes {
		testing.expect_value(t, y.node.roster.serial, b.node.roster.serial)
		testing.expect(t, !bound_holds(y, first))
	}
	sim_bound_check(&s)
	sim_check(&s)
}

@(test)
spent_numbers_take_one_entry_for_each_gap_between_live_ones :: proc(t: ^testing.T) {
	state := seeded(9757)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	rows := make([dynamic]Id, context.temp_allocator)
	for i in 0 ..< 20 {
		append(&rows, bound_put(&s, c, fmt.tprintf("row %d", i)))
	}
	sim_settle(&s)
	for i in 0 ..< 100 {
		row := rand.choice(rows[:])
		bound_tick(&s, 10)
		testing.expect(t, node_write(&c.node, {{row, DATA, .Value, node_stamp_row(&c.node, row), clone_bytes(transmute([]byte)fmt.tprintf("again %d", i))}}))
		sim_settle(&s)
	}
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	author := u64(len(a.node.roster.members))
	for m, i in a.node.roster.members {
		if m.device == c.keys.device {
			author = u64(i)
		}
	}
	live := store_numbers(&a.node.store, 2, author, allocator = context.temp_allocator)
	spent := store_numbers(&a.node.store, 2, author, allocator = context.temp_allocator, spent = true)
	testing.expect(t, len(live) > 0 && len(spent) > 0)
	most := u32(0)
	for x in live {
		most = max(most, x.last)
	}
	for k in 1 ..= most {
		n := Number{live[0].run, k}
		testing.expectf(t, numbers_have(live, n) != numbers_have(spent, n), "number %v is live %v and spent %v", k, numbers_have(live, n), numbers_have(spent, n))
	}
	entries := 0
	scan := tree_scan(&a.node.store, a.node.numbers, {2 << 32 | author, 0, 0, 0, 0}, {2 << 32 | author, max(u64), max(u64), max(u64), max(u64)})
	for leaf in tree_next(&scan) {
		if leaf.key[2] & SPENT_RANGE != 0 {
			entries += 1
		}
	}
	testing.expectf(t, entries > 0 && entries <= len(live) + 1, "%v spent entries for %v live ranges", entries, len(live))
}

@(private)
bytes_serial :: proc(bytes: []byte) -> u64 {
	rd := Reader{buf = bytes}
	_ = read_take(&rd, 6 + 32)
	_ = read_bytes(&rd)
	return read_varint(&rd)
}

@(private = "file")
test_process: u64

@(test)
a_forked_writer_numbers_afresh :: proc(t: ^testing.T) {
	state := seeded(313)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	c := s.nodes[2]
	test_process = 41
	c.node.host.process = proc(_: rawptr) -> u64 {return test_process}
	first := bound_value(c, bound_put(&s, c, "parent"))
	again := bound_value(c, bound_put(&s, c, "parent"))
	test_process = 42
	forked := bound_value(c, bound_put(&s, c, "child"))
	one, two, three := bound_number(c, first), bound_number(c, again), bound_number(c, forked)
	testing.expect(t, one.run == two.run && two.k == one.k + 2)
	testing.expect(t, three.run != one.run && three.k == 2)
}

@(test)
a_forged_roster_unpacks_no_bound :: proc(t: ^testing.T) {
	state := seeded(314)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	held := make([]Numbers, 4096, context.temp_allocator)
	for &h, i in held {
		h = {7, u32(3 * i + 1), u32(3 * i + 1)}
	}
	d := node_draft(&a.node)
	test_holding(&d, &held)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read})
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok)
	r, sound := roster_parse(bytes, s.space)
	g := roster_member(&r, c.keys.device).grants[1] if sound else {}
	testing.expect(t, sound && len(g.held) > 100)
	roster_destroy(&r)
	bytes[len(bytes) - 1] ~= 1
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		_, taken := roster_parse(bytes, s.space)
		testing.expect(t, !taken)
	}
	testing.expectf(t, track.total_memory_allocated < 2 * i64(len(bytes)), "a forged roster of %d bytes had %d allocated", len(bytes), track.total_memory_allocated)
}

@(private)
bound_void_set :: proc(x: ^Sim_Node) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	st := &x.node.store
	scan := tree_scan(st, st.voids, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		append(&out, fmt.tprint(void_base(leaf.key), place_unpack(leaf.val).kind, string(body_at(st, leaf.val))))
	}
	slice.sort(out[:])
	return out
}

@(test)
a_twin_under_one_identity_shares_its_number_whatever_the_index_holds :: proc(t: ^testing.T) {
	state := seeded(9503)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	first := bound_put(&s, c, "first")
	second := bound_put(&s, c, "second")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	sim_cut(&s, bound_link(&s, 0, 3))
	sim_cut(&s, bound_link(&s, 1, 3))
	held := bound_value(a, first)
	other := bound_value(a, second)
	number := bound_number(a, held)
	borrowed, made_borrowed := bound_forge(c, other.row, other.slot, other.kind, other.stamp, transmute([]byte)string("borrowed"), number)
	twin, made_twin := bound_forge(c, held.row, held.slot, held.kind, held.stamp, transmute([]byte)string("twin"), number)
	testing.expect(t, made_borrowed && made_twin)
	g, bounded := store_signer(&a.node.store, &held)
	testing.expect(t, bounded)
	index := number_key(g, &held)
	_, indexed := tree_get(&a.node.store, a.node.store.numbers, index)
	testing.expect(t, indexed)
	tree_delete(&a.node.store, &a.node.store.numbers, index)
	for x in ([]^Sim_Node{a, b}) {
		_ = node_commit(&x.node, {borrowed}, nil)
		_ = node_commit(&x.node, {twin}, nil)
	}
	testing.expect_value(t, len(bound_void_set(a)), len(bound_void_set(b)))
	testing.expect(t, slice.equal(bound_void_set(a)[:], bound_void_set(b)[:]))
	for f in ([]Cell{held, other, borrowed, twin}) {
		testing.expect_value(t, bound_holds(a, f), bound_holds(b, f))
	}
}

@(test)
a_fork_that_never_ended_a_writer_lets_its_voids_go :: proc(t: ^testing.T) {
	state := seeded(9504)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	first := bound_put(&s, c, "first")
	second := bound_put(&s, c, "second")
	sim_settle(&s)
	bound_tick(&s, 1000)
	sim_cut(&s, bound_link(&s, 1, 3))
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read})
	ended, signed := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, signed && node_adopt(&b.node, ended))
	held := bound_value(b, first)
	other := bound_value(b, second)
	borrowed, made := bound_forge(c, other.row, other.slot, other.kind, other.stamp, transmute([]byte)string("borrowed"), bound_number(b, held))
	testing.expect(t, made)
	_ = node_commit(&b.node, {borrowed}, nil)
	testing.expect(t, !bound_holds(b, other) && bound_voids(b) > 0)
	for _ in 0 ..< 2 {
		testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
			for &z in d.scopes {
				z.rotate ||= z.id == 2
			}
		}))
	}
	testing.expect(t, a.node.roster.serial > b.node.roster.serial)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		testing.expect(t, bound_holds(x, held) && bound_holds(x, other) && !bound_holds(x, borrowed))
		testing.expect_value(t, bound_voids(x), 0)
	}
	sim_check(&s)
}

@(test)
a_cell_killed_once_unlawful_is_not_kept_aside :: proc(t: ^testing.T) {
	state := seeded(9505)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[1]
		draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write})
	}))
	sim_settle(&s)
	row := bound_put(&s, c, "row")
	sim_settle(&s)
	bound_tick(&s, 10)
	later := Cell{row, DATA, .Value, node_stamp_row(&b.node, row), clone_bytes(transmute([]byte)string("later"))}
	testing.expect(t, node_write(&b.node, {later}))
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, b))
	sim_settle(&s)
	later = bound_value(a, row)
	born := s.now - 5000
	moved, made := bound_forge(b, Id{2 << 32 | born / 1000, 99}, PLACE, .Place, {born << 16, 1}, bound_place(2, 77), bound_number(a, later))
	testing.expect(t, made)
	_ = node_commit(&a.node, {moved}, nil)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect(t, !bound_holds(x, later))
	}
	sim_cut(&s, bound_link(&s, 1, 3))
	earlier := Cell{row, DATA, .Value, {later.stamp.time - (1 << 16), 7}, nil}
	testing.expect(t, cell_seal(&c.keys, &c.node.roster, &earlier, 0, transmute([]byte)string("earlier"), {rand.uint64() | 1, 1}))
	_ = node_commit(&b.node, {earlier}, nil)
	testing.expect(t, bound_holds(b, earlier))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read})
	draft_grant(&d, b.keys.device, b.keys.signer, 2, {.Write})
	bytes, signed := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, signed && node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes))
	testing.expect(t, !bound_holds(b, earlier))
	sim_link(&s, 1, 3)
	sim_settle(&s)
	for x, i in s.nodes {
		st := &x.node.store
		scan := tree_scan(st, st.voids, scope_lo(2), scope_hi(2))
		for leaf in tree_next(&scan) {
			testing.expectf(t, leaf_lawful(st, leaf.key, leaf.val), "node %d keeps aside a cell it would refuse", i)
		}
	}
	sim_check(&s)
}

@(test)
clashes_leave_the_same_two_voids_in_any_order :: proc(t: ^testing.T) {
	state := seeded(323)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	row := bound_put(&s, c, "kept")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	held := bound_value(a, row)
	number := bound_number(a, held)
	testing.expect(t, number != {})
	forged: [3]Cell
	for &f, i in forged {
		made: bool
		f, made = bound_forge(c, row, DATA + 1 + Slot(i), .Value, {held.stamp.time + u64(i) + 1, u64(i)}, transmute([]byte)fmt.tprint("twin", i), number)
		testing.expect(t, made && cell_lawful(&a.node.roster, &f))
	}
	#reverse for _, i in s.links {
		sim_cut(&s, i)
	}
	for f in forged {
		_ = node_commit(&a.node, {f}, nil)
	}
	#reverse for f in forged {
		_ = node_commit(&b.node, {f}, nil)
	}
	_ = node_commit(&b.node, {forged[1]}, nil)
	va, vb := bound_void_set(a), bound_void_set(b)
	testing.expect_value(t, len(va), VOIDS_MOST)
	testing.expect(t, slice.equal(va[:], vb[:]))
	for x in ([]^Sim_Node{a, b}) {
		testing.expect(t, !bound_holds(x, held))
		for f in forged {
			testing.expect(t, !bound_holds(x, f))
		}
	}
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	for x in s.nodes {
		if x != c {
			testing.expect(t, slice.equal(bound_void_set(x)[:], va[:]))
		}
	}
	sim_bound_check(&s)
}

@(test)
a_partial_replica_ends_no_writer :: proc(t: ^testing.T) {
	state := seeded(325)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 2, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, admin, c := s.nodes[0], s.nodes[1], s.nodes[2]
	testing.expect(t, store_whole(&a.node.store) && !store_whole(&admin.node.store) && !store_whole(&c.node.store))
	testing.expect(t, keyring_rules(admin.node.keys, &admin.node.roster))
	row := bound_put(&s, c, "kept")
	sim_settle(&s)
	testing.expect_value(t, len(bound_held(a, row)), 2)
	bound_tick(&s, 1000)
	before := admin.node.roster.serial
	ui := session_open(&admin.node, .Open, false)
	defer session_close(ui)
	d := draft_from(&admin.node.roster, admin.node.now << 16)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read})
	testing.expect(t, draft_ends_writer(&d))
	plain, signed := roster_sign(&admin.keys, nil, &d, context.temp_allocator)
	testing.expect(t, signed)
	rd := Reader{buf = plain}
	testing.expect_value(t, on_roster(ui, &rd), Fault.None)
	testing.expect_value(t, admin.node.roster.serial, before)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, before)
	}
	testing.expect_value(t, len(bound_held(a, row)), 2)
	at := node_draft(&admin.node)
	draft_grant(&at, c.keys.device, c.keys.signer, 2, {.Read})
	testing.expect(t, draft_ends_writer(&at) && !store_whole(&admin.node.store))
	full := node_draft(&a.node)
	draft_grant(&full, c.keys.device, c.keys.signer, 2, {.Read})
	bytes, ok := roster_sign(&a.keys, s.root, &full, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&a.node, bytes))
	sim_settle(&s)
	g := bound_grant(admin, c)
	testing.expect(t, g.until != 0 && len(g.held) == 1)
	testing.expect_value(t, len(bound_held(a, row)), 2)
	sim_check(&s)
}

@(private)
bound_sent :: proc(s: ^Session) -> [dynamic]Cell {
	out := session_output(s)
	cells := make([dynamic]Cell, context.temp_allocator)
	r := Reader{buf = out}
	for r.pos < len(out) && !r.bad {
		frame := read_bytes(&r)
		if len(frame) == 0 || Message(frame[0]) != .Cells {
			continue
		}
		f := Reader{buf = frame[1:]}
		_ = read_varint(&f)
		row: Id
		for f.pos < len(f.buf) {
			c, ok := read_cell(&f, row)
			if !ok {
				break
			}
			row = c.row
			c.body = clone_bytes(c.body)
			append(&cells, c)
		}
	}
	session_sent(s, len(out))
	return cells
}

@(test)
a_row_sent_carries_its_voids :: proc(t: ^testing.T) {
	state := seeded(327)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	row := bound_put(&s, c, "kept")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	held := bound_value(a, row)
	twin, made := bound_forge(c, row, held.slot, held.kind, held.stamp, transmute([]byte)string("twin"), bound_number(a, held))
	testing.expect(t, made)
	_ = node_commit(&a.node, {twin}, nil)
	sim_settle(&s)
	testing.expect(t, !bound_holds(a, held) && !bound_holds(a, twin) && bound_voids(a) == 2)
	link := s.links[bound_link(&s, 0, 3)]
	_ = bound_sent(link.a)
	emit_row(link.a, row)
	cells_close(link.a)
	sent := bound_sent(link.a)
	for want in ([]Cell{held, twin}) {
		found := false
		for got in sent {
			found ||= got.row == want.row && got.slot == want.slot && got.stamp == want.stamp && string(got.body) == string(want.body)
		}
		testing.expect(t, found)
	}
}

@(test)
twins_held_apart_meet_when_compared :: proc(t: ^testing.T) {
	state := seeded(329)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	#reverse for _, i in s.links {
		sim_cut(&s, i)
	}
	row := node_id(&c.node, 2)
	place := Cell{row, PLACE, .Place, node_stamp_row(&c.node, row), bound_place(2, 9)}
	value := Cell{row, DATA, .Value, node_stamp_row(&c.node, row), clone_bytes(transmute([]byte)string("one"))}
	testing.expect(t, node_write(&c.node, {place, value}))
	held := bound_held(c, row)
	testing.expect_value(t, len(held), 2)
	_ = node_commit(&a.node, held[:], nil)
	sealed := bound_value(c, row)
	twin, made := bound_forge(c, row, sealed.slot, sealed.kind, sealed.stamp, transmute([]byte)string("two"), bound_number(c, sealed))
	testing.expect(t, made)
	for h in held {
		if h.kind == .Place {
			_ = node_commit(&b.node, {h}, nil)
		}
	}
	_ = node_commit(&b.node, {twin}, nil)
	testing.expect(t, bound_holds(a, sealed) && bound_holds(b, twin))
	bound_tick(&s, 1000)
	d := node_draft(&a.node)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read})
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&a.node, bytes) && node_adopt(&b.node, bytes))
	g := bound_grant(b, c)
	testing.expect(t, numbers_have(g.held, bound_number(a, sealed)))
	testing.expect(t, bound_holds(a, sealed) && bound_holds(b, twin))
	other := Cell{row, DATA + 1, .Value, node_stamp_row(&a.node, row), clone_bytes(transmute([]byte)string("other"))}
	testing.expect(t, node_write(&a.node, {other}))
	sim_link(&s, 0, 1)
	sim_settle(&s)
	for x in ([]^Sim_Node{a, b}) {
		testing.expect(t, !bound_holds(x, sealed) && !bound_holds(x, twin))
		testing.expect_value(t, bound_voids(x), 2)
		testing.expect_value(t, len(bound_held(x, row)), 2)
	}
}

@(private)
bound_admin :: proc(d: ^Draft, who: ^Sim_Node, admin: bool) {
	for &m in d.members {
		if m.device == who.keys.device {
			m.admin = admin
		}
	}
}

@(test)
terms_order_rosters_before_formats :: proc(t: ^testing.T) {
	state := seeded(313)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64, first = true)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	testing.expect(t, a.node.roster.serial & SERIAL_R2 == 0 && b.node.roster.admins != nil)
	bound_tick(&s, 1000)
	rogue_draft := node_draft(&b.node)
	draft_grant(&rogue_draft, c.keys.device, c.keys.signer, 2, {.Write})
	rogue, signed := roster_sign(&b.keys, nil, &rogue_draft, context.temp_allocator)
	testing.expect(t, signed)
	rogue_serial, _ := roster_claims(rogue, s.space)
	testing.expect(t, rogue_serial & SERIAL_R2 != 0 && serial_term(rogue_serial) == a.node.roster.term)
	d := node_draft(&a.node)
	bound_admin(&d, b, false)
	demoted, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok)
	legacy := test_first(demoted, s.root)
	defer delete(legacy)
	for x in s.nodes {
		testing.expect(t, node_adopt(&x.node, legacy))
	}
	sim_settle(&s)
	newer := a.node.roster.serial
	testing.expect(t, newer & SERIAL_R2 == 0 && serial_term(newer) > serial_term(rogue_serial))
	for x in s.nodes {
		testing.expect(t, !node_adopt(&x.node, rogue))
		testing.expect_value(t, x.node.roster.serial, newer)
	}
	_ = node_commit(&b.node, nil, nil)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, newer)
		testing.expect(t, .Write not_in member_rights(roster_member(&x.node.roster, c.keys.device), 2))
	}
	bound_tick(&s, 1000)
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write})
	}))
	sim_settle(&s)
	held := a.node.roster.serial
	testing.expect(t, held & SERIAL_R2 != 0 && serial_term(held) == serial_term(newer))
	bound_tick(&s, 1000)
	up := node_draft(&a.node)
	bound_admin(&up, c, true)
	higher, raised := roster_sign(&a.keys, s.root, &up, context.temp_allocator)
	testing.expect(t, raised)
	down := test_first(higher, s.root)
	defer delete(down)
	down_serial, _ := roster_claims(down, s.space)
	testing.expect(t, serial_term(down_serial) > serial_term(held) && down_serial > held)
	for x in s.nodes {
		testing.expect(t, !node_adopt(&x.node, down))
		testing.expect_value(t, x.node.roster.serial, held)
	}
	testing.expect(t, node_adopt(&a.node, higher))
	sim_settle(&s)
	for x in s.nodes {
		testing.expect(t, x.node.roster.serial > held && x.node.roster.serial & SERIAL_R2 != 0)
	}
	sim_check(&s)
}

@(test)
numbers_of_a_bad_shape_are_refused :: proc(t: ^testing.T) {
	info := Scope_Info{flags = {.Signed}, numbered = 1}
	shape :: proc(info: ^Scope_Info, run: u64, k: u64) -> (Signing, bool) {
		w := make([dynamic]byte, context.temp_allocator)
		write_varint(&w, 3)
		write_u64(&w, run)
		write_varint(&w, k)
		append(&w, ..make([]byte, 80, context.temp_allocator))
		c := Cell{Id{2 << 32 | 9, 1}, DATA, .Value, {2 << 16, 1}, w[:]}
		return cell_signing(info, &c)
	}
	for bad in ([][2]u64{{0, 1}, {1, 0}, {1, u64(max(u32)) + 1}, {max(u64), 1 << 40}, {0, 0}}) {
		_, ok := shape(&info, bad[0], bad[1])
		testing.expectf(t, !ok, "run %x k %x", bad[0], bad[1])
	}
	for good in ([][2]u64{{1, 1}, {max(u64), u64(max(u32))}, {max(u64), 1}, {1, u64(max(u32))}}) {
		g, ok := shape(&info, good[0], good[1])
		testing.expect(t, ok && g.author == 3 && g.number == {good[0], u32(good[1])})
	}
}

@(test)
revocation_succeeds_whatever_the_numbers :: proc(t: ^testing.T) {
	state := seeded(317)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, c := s.nodes[0], s.nodes[2]
	edges := []Number{{max(u64), max(u32) - 1}, {max(u64), max(u32)}, {1, 1}, {1, 2}}
	edge_row := bound_put(&s, c, "edges")
	forged := make([dynamic]Cell, context.temp_allocator)
	for e, i in edges {
		f, ok := bound_forge(c, edge_row, DATA + 1 + Slot(i), .Value, node_stamp_row(&c.node, edge_row), transmute([]byte)fmt.tprint("edge", i), e)
		testing.expect(t, ok)
		append(&forged, f)
	}
	SPREAD :: 6600
	rows: [SPREAD / 200]Id
	for &r in rows {
		r = bound_put(&s, c, "spread")
	}
	runs := make(map[u64]bool, context.temp_allocator)
	for i in 0 ..< SPREAD {
		row := rows[i / 200]
		run := rand.uint64() | 2
		for (run in runs) {
			run = rand.uint64() | 2
		}
		runs[run] = true
		f, ok := bound_forge(c, row, DATA + 1 + Slot(i % 200), .Value, node_stamp_row(&c.node, row), transmute([]byte)fmt.tprint("spread", i), {run, 1})
		testing.expect(t, ok)
		append(&forged, f)
	}
	for i := 0; i < len(forged); i += 200 {
		part := forged[i:min(i + 200, len(forged))]
		testing.expect_value(t, node_commit(&c.node, part, nil), len(part))
	}
	sim_settle(&s)
	for f in forged[:len(edges)] {
		testing.expect(t, bound_holds(a, f))
	}
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	g := bound_grant(a, c)
	testing.expect(t, g.until != 0 && len(g.held) > 0 && len(g.held) < SPREAD)
	testing.expect(t, bound_size(g.held) <= MAX_BOUND)
	for e in edges {
		testing.expect(t, numbers_have(g.held, e))
	}
	kept := 0
	for f in forged {
		lawful := numbers_have(g.held, bound_number(a, f))
		for x in s.nodes {
			testing.expect_value(t, bound_holds(x, f), lawful)
		}
		kept += 1 if lawful else 0
	}
	testing.expect(t, kept >= len(edges) && kept < len(forged))
	held := 0
	for h in g.held {
		held += int(h.last - h.first) + 1
	}
	testing.expect(t, held >= kept)
	sim_check(&s)
}

@(test)
a_revocation_left_unbounded_is_not_taken :: proc(t: ^testing.T) {
	state := seeded(319)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	b, c := s.nodes[1], s.nodes[2]
	row := bound_put(&s, c, "kept")
	sim_settle(&s)
	bound_tick(&s, 1000)
	ui := session_open(&b.node, .Open, false)
	defer session_close(ui)
	before := b.node.roster.serial
	d := draft_from(&b.node.roster, b.node.now << 16)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read})
	d.last = serial_term(before) << TERM_SHIFT | SERIAL_R2 | (COUNT_MOST - 1) << COUNT_SHIFT
	stuck, ok := roster_sign(&b.keys, nil, &d, context.temp_allocator)
	testing.expect(t, ok)
	r, sound := roster_parse(stuck, s.space, &b.node.roster)
	testing.expect(t, sound)
	if sound {
		ended := false
		for g in roster_member(&r, c.keys.device).grants {
			ended ||= g.scope == 2 && .Write in g.rights && g.until != 0 && len(g.held) == 0
		}
		testing.expect(t, ended)
		roster_destroy(&r)
	}
	_, completes := node_complete(&b.node, stuck)
	testing.expect(t, !completes)
	rd := Reader{buf = stuck}
	testing.expect_value(t, on_roster(ui, &rd), Fault.None)
	testing.expect_value(t, b.node.roster.serial, before)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, before)
		testing.expect_value(t, len(bound_held(x, row)), 2)
	}
	plain := draft_from(&b.node.roster, b.node.now << 16)
	draft_grant(&plain, c.keys.device, c.keys.signer, 2, {.Read})
	unbounded, signed := roster_sign(&b.keys, nil, &plain, context.temp_allocator)
	testing.expect(t, signed)
	rd = Reader{buf = unbounded}
	testing.expect_value(t, on_roster(ui, &rd), Fault.None)
	testing.expect(t, b.node.roster.serial > before)
	g := bound_grant(b, c)
	testing.expect(t, g.until != 0 && len(g.held) > 0)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, b.node.roster.serial)
		testing.expect_value(t, len(bound_held(x, row)), 2)
	}
	sim_check(&s)
}

@(private)
sim_misnumber :: proc(s: ^Sim) {
	w := rand.choice(s.nodes[:])
	y := rand.choice(s.nodes[:])
	if !w.full || w.slow != nil || w.remote != nil || y.relay {
		return
	}
	r := &w.node.roster
	info := roster_scope(r, 2)
	me, member := author_index(&y.keys, r)
	if info == nil || !member || !author_allowed(r, me, 2, NEVER) {
		return
	}
	pick: Cell
	seen := 0
	scan := tree_scan(&y.node.store, y.node.store.cells, scope_lo(2), scope_hi(2))
	for leaf in tree_next(&scan) {
		c := leaf_head(&y.node.store, leaf.key, leaf.val) or_continue
		g := cell_signing(roster_scope(&y.node.roster, 2), &c) or_continue
		if g.author != me || c.kind == .Bundle || !cell_numbered(info, &c) {
			continue
		}
		seen += 1
		if rand.int_max(seen) == 0 {
			pick = c
			pick.body = clone_bytes(body_at(&y.node.store, leaf.val))
		}
	}
	if seen == 0 {
		return
	}
	plain, opened := forge_plain(y, r, &pick)
	if !opened {
		return
	}
	misnumbered := Cell{pick.row, pick.slot, pick.kind, {pick.stamp.time, rand.uint64()}, plain}
	epoch := 1
	for epoch < int(info.epoch) && (misnumbered.stamp.time > info.closed[epoch - 1] || epoch_void(info, epoch)) {
		epoch += 1
	}
	if !cell_seal(&y.keys, r, &misnumbered, epoch, nil, {0, 1 + u32(rand.int_max(1000))}) || !cell_authentic(r, &misnumbered) {
		return
	}
	_ = node_commit(&w.node, {misnumbered}, nil)
}

@(private)
sim_forge :: proc(s: ^Sim) {
	w := rand.choice(s.nodes[:])
	if !w.full || w.slow != nil || w.remote != nil {
		return
	}
	r := &w.node.roster
	info := roster_scope(r, 2)
	if info == nil || !info.bounded {
		return
	}
	authors := make([dynamic]^Sim_Node, context.temp_allocator)
	for y in s.nodes {
		if me, ok := author_index(&y.keys, r); ok && !y.relay && author_bounded(r, me, 2) {
			append(&authors, y)
		}
	}
	if len(authors) == 0 {
		return
	}
	y := rand.choice(authors[:])
	me, _ := author_index(&y.keys, r)
	held: []Numbers
	for g in r.members[me].grants {
		if g.scope == 2 && .Write in g.rights && g.until != 0 {
			held = g.held
		}
	}
	if len(held) == 0 {
		return
	}
	z := rand.choice(s.nodes[:])
	if z.slow != nil || z.remote != nil || roster_scope(&z.node.roster, 2) == nil {
		return
	}
	want := rand.choice([]Kind{.Value, .Place, .Grave, .Bundle})
	pick: Cell
	number, other: Number
	seen, others := 0, 0
	scan := tree_scan(&z.node.store, z.node.store.cells, scope_lo(2), scope_hi(2))
	for leaf in tree_next(&scan) {
		c := leaf_head(&z.node.store, leaf.key, leaf.val) or_continue
		g := cell_signing(roster_scope(&z.node.roster, 2), &c) or_continue
		if g.author != me || !numbers_have(held, g.number) {
			continue
		}
		others += 1
		if rand.int_max(others) == 0 {
			other = g.number
		}
		if c.kind != want {
			continue
		}
		seen += 1
		if rand.int_max(seen) == 0 {
			pick, number = c, g.number
			pick.body = clone_bytes(body_at(&z.node.store, leaf.val))
		}
	}
	if seen == 0 {
		return
	}
	plain, opened := forge_plain(y, r, &pick)
	if !opened {
		return
	}
	forged := Cell{pick.row, pick.slot, pick.kind, pick.stamp, plain}
	as: []byte
	cross := rand.int_max(3) == 0 && (pick.kind == .Value || pick.kind == .Bundle)
	if cross {
		if rand.int_max(2) == 0 && other != number {
			number = other
		}
		if pick.kind == .Bundle {
			forged.kind = .Value
			body := make([]byte, 8 + rand.int_max(32), context.temp_allocator)
			sim_random(body)
			forged.body = body
		} else {
			found := false
			bscan := tree_scan(&z.node.store, z.node.store.cells, scope_lo(2), scope_hi(2))
			for leaf in tree_next(&bscan) {
				c := leaf_head(&z.node.store, leaf.key, leaf.val) or_continue
				if c.kind != .Bundle || !stamp_less(c.stamp, pick.stamp) {
					continue
				}
				bg := cell_signing(roster_scope(&z.node.roster, 2), &c) or_continue
				if bg.author != me {
					continue
				}
				c.body = clone_bytes(body_at(&z.node.store, leaf.val))
				bp := forge_plain(y, r, &c) or_continue
				forged.kind, forged.body = .Bundle, bp
				found = true
				break
			}
			if !found {
				return
			}
		}
	}
	switch -1 if cross else rand.int_max(6) {
	case -1:
	case 3:
		last := held[rand.int_max(len(held))]
		number = {last.run, last.last + 1} if last.last < max(u32) else {held[len(held) - 1].run + 1, 1}
		if numbers_have(held, number) {
			return
		}
	case 4:
		number.run = 0
	case 5:
		if info.numbered == NEVER || info.numbered == 0 {
			return
		}
		rows := make([dynamic]Id, context.temp_allocator)
		for row in s.rows {
			if row_scope(row) == 2 && row_born(row) < info.numbered {
				append(&rows, row)
			}
		}
		if len(rows) == 0 {
			return
		}
		forged.row = rand.choice(rows[:])
		forged.slot, forged.kind, forged.body = GRAVE, .Grave, nil
		forged.stamp = {row_born(forged.row) + u64(rand.int63_max(i64(info.numbered - row_born(forged.row)))), rand.uint64()}
		number = {}
	case 0:
		as = transmute([]byte)string("forged")
	case 1:
		if other == number {
			return
		}
		number = other
		as = transmute([]byte)string("borrowed")
	case:
		forged.stamp.salt = rand.uint64()
		if pick.kind != .Bundle && pick.kind != .Grave {
			rows := make([dynamic]Id, context.temp_allocator)
			for row in s.rows {
				if row_scope(row) == 2 && row_born(row) <= pick.stamp.time {
					append(&rows, row)
				}
			}
			if len(rows) > 0 {
				forged.row = rand.choice(rows[:])
			}
		}
		if pick.kind == .Value {
			forged.slot = DATA + Slot(rand.int_max(3))
			body := make([]byte, 8 + rand.int_max(32), context.temp_allocator)
			sim_random(body)
			forged.body = body
		}
	}
	epoch := 1
	for epoch < int(info.epoch) && (forged.stamp.time > info.closed[epoch - 1] || epoch_void(info, epoch)) {
		epoch += 1
	}
	if !cell_valid(&forged) || (forged.kind == .Bundle && !bundle_body_valid(forged.body)) || !cell_seal(&y.keys, r, &forged, epoch, as, number) || !cell_authentic(r, &forged) {
		return
	}
	_ = node_commit(&w.node, {forged}, nil)
}

@(private)
sim_twins :: proc(s: ^Sim) {
	w := rand.choice(s.nodes[:])
	v := rand.choice(s.nodes[:])
	if w == v || !w.full || !v.full || w.relay || v.relay || w.slow != nil || w.remote != nil || v.slow != nil || v.remote != nil {
		return
	}
	r := &w.node.roster
	info := roster_scope(r, 2)
	if info == nil || info.numbered == NEVER {
		return
	}
	y := rand.choice(s.nodes[:])
	me, known := author_index(&y.keys, r)
	if y.relay || !known || author_bounded(r, me, 2) {
		return
	}
	g: Grant
	for h in r.members[me].grants {
		if h.scope == 2 && .Write in h.rights && h.until != 0 && len(h.held) > 0 {
			g = h
		}
	}
	if len(g.held) == 0 || g.until <= info.numbered {
		return
	}
	pick :: proc(held: []Numbers) -> Number {
		h := rand.choice(held)
		return {h.run, h.first + u32(rand.int63_max(i64(h.last - h.first) + 1))}
	}
	one, two := pick(g.held), pick(g.held)
	if one == two {
		return
	}
	rows := make([dynamic]Id, context.temp_allocator)
	for row in s.rows {
		if row_scope(row) == 2 && row_born(row) <= g.until {
			append(&rows, row)
		}
	}
	if len(rows) == 0 {
		return
	}
	row := rand.choice(rows[:])
	from := max(row_born(row), info.numbered)
	stamp := Stamp{from + u64(rand.int63_max(i64(g.until - from) + 1)), rand.uint64()}
	slot := DATA + Slot(rand.int_max(3))
	epoch := 1
	for epoch < int(info.epoch) && (stamp.time > info.closed[epoch - 1] || epoch_void(info, epoch)) {
		epoch += 1
	}
	twins: [2]Cell
	for &c, i in twins {
		body := make([]byte, 8 + rand.int_max(32), context.temp_allocator)
		sim_random(body)
		c = {row, slot, .Value, stamp, body}
		if !cell_seal(&y.keys, r, &c, epoch, nil, one if i == 0 else two) || !cell_authentic(r, &c) || !cell_lawful(r, &c) {
			return
		}
	}
	_ = node_commit(&w.node, twins[:1], nil)
	_ = node_commit(&v.node, twins[1:], nil)
}

@(private)
forge_plain :: proc(y: ^Sim_Node, r: ^Roster, c: ^Cell) -> (plain: []byte, ok: bool) {
	info := roster_scope(r, row_scope(c.row))
	keys := keyring_scope(&y.keys, row_scope(c.row))
	if info == nil || keys == nil {
		return
	}
	g := cell_signing(info, c) or_return
	if len(c.body) - g.sealed < SIGNATURE {
		return
	}
	n := clear_size(c.kind, c.body)
	iv := aead_nonce(c.stamp, c.slot, u8(c.kind))
	w := make([dynamic]byte, 0, len(c.body), context.temp_allocator)
	append(&w, ..c.body[:n])
	open_append(&w, keys, &iv, cell_bind(c), c.body[g.sealed:len(c.body) - SIGNATURE]) or_return
	rd := Reader{buf = w[n:]}
	_ = read_bytes(&rd)
	if rd.bad {
		return
	}
	copy(w[n:], w[n + rd.pos:])
	resize(&w, len(w) - rd.pos)
	return w[:], true
}
@(private)
Spent :: struct {
	scope:  Scope,
	author: u64,
	number: Number,
}

@(private)
sim_bound_check :: proc(s: ^Sim) {
	voided := make(map[Spent]bool, context.temp_allocator)
	for x in s.nodes {
		if !x.full || x.slow != nil || x.remote != nil {
			continue
		}
		st := &x.node.store
		scan := tree_scan(st, st.voids, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&scan) {
			c := leaf_head(st, void_base(leaf.key), leaf.val) or_continue
			if row_places(st, c.row).count == 0 {
				continue
			}
			g := store_signer(st, &c) or_continue
			voided[{row_scope(c.row), g.author, g.number}] = true
		}
	}
	for x, i in s.nodes {
		if !x.full || x.slow != nil || x.remote != nil {
			continue
		}
		st := &x.node.store
		live := make(map[Spent]Key, context.temp_allocator)
		scan := tree_scan(st, st.cells, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&scan) {
			c := leaf_head(st, leaf.key, leaf.val) or_continue
			if row_places(st, c.row).count == 0 {
				continue
			}
			g := store_signer(st, &c) or_continue
			k := Spent{row_scope(c.row), g.author, g.number}
			if other, had := live[k]; had {
				testing.expectf(s.t, other == leaf.key, "node %d holds two living cells of one number", i)
			}
			live[k] = leaf.key
			testing.expectf(s.t, !voided[k], "node %d holds living what another holds void", i)
		}
		r := &x.node.roster
		for info in r.scopes {
			if .Signed not_in info.flags {
				continue
			}
			rows := tree_scan(st, st.cells, scope_lo(info.id), scope_hi(info.id))
			for leaf in tree_next(&rows) {
				c := leaf_head(st, leaf.key, leaf.val) or_continue
				g, signed := cell_signing(roster_scope(r, info.id), &c)
				signed &&= g.author < u64(len(r.members))
				testing.expectf(s.t, signed, "node %d holds a cell it cannot say who signed", i)
				if !signed {
					continue
				}
				numbered := c.stamp.time >= info.numbered
				testing.expectf(s.t, !numbered || (g.number.run != 0 && g.number.k != 0), "node %d holds a cell numbered %v", i, g.number)
				current, ended, inside := false, false, false
				for grant in r.members[g.author].grants {
					if grant.scope != info.id || .Write not_in grant.rights {
						continue
					}
					if grant.until == 0 {
						current = true
						continue
					}
					ended = true
					if c.stamp.time > grant.until {
						continue
					}
					if !numbered {
						inside = true
					}
					for h in grant.held {
						inside ||= h.run == g.number.run && h.first <= g.number.k && g.number.k <= h.last
					}
				}
				if current {
					continue
				}
				testing.expectf(s.t, inside, "node %d holds a cell of an ended writer outside its bound: %v at %d", i, g.number, c.stamp.time)
				testing.expectf(s.t, !ended || numbered || c.kind != .Grave || info.numbered == NEVER, "node %d holds a Grave its ended writer did not number", i)
			}
		}
	}
}

@(private)
sim_bounds :: proc(t: ^testing.T, lazy: Sim_Storage, first := #config(ZSP_FIRST_SEED, 0), seeds := #config(ZSP_SEEDS, 6), loc := #caller_location) {
	defined := first == #config(ZSP_FIRST_SEED, 0) && seeds == #config(ZSP_SEEDS, 6)
	for seed in first ..< first + seeds {
		sweep_seed(t, "ZSP_FIRST_SEED" if defined else "", "ZSP_SEEDS", u64(seed), loc)
		state := seeded(u64(seed) + 7000 + 200 * u64(lazy))
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		s.lazy = lazy
		upgraded := seed % 3 == 1
		sim_init(t, &s, full = 3, partial = 1, relays = 1 + seed % 2, ring = 8 if seed % 3 == 0 else 256, first = upgraded)
		s.lanes = seed % 5 == 2
		defer sim_destroy(&s)
		{
			if upgraded {
				sim_chaos(&s, 200)
				sim_stale_first(&s, seed % 4 == 3)
			}
			x := s.nodes[0]
			d := node_draft(&x.node)
			d.random = sim_random
			for y in s.nodes {
				if !y.relay {
					draft_grant(&d, y.keys.device, y.keys.signer, 2, {.Write})
				}
			}
			bytes, ok := roster_sign(&x.keys, s.root, &d, context.temp_allocator)
			testing.expect(t, ok && node_adopt(&x.node, bytes))
		}
		s.forge = true
		sim_chaos(&s, 500)
		direct := seed % 4 == 3
		link :: proc(s: ^Sim, direct: bool) {
			for i in 0 ..< len(s.nodes) {
				for j in 0 ..< len(s.nodes) {
					if !s.nodes[i].relay && (s.nodes[j].relay || (direct && s.nodes[j].full && i != j)) {
						sim_link(s, i, j)
					}
				}
			}
		}
		link(&s, direct)
		sim_settle(&s)
		for _ in 0 ..< 5 {
			sim_misnumber(&s)
			free_all(context.temp_allocator)
		}
		sim_settle(&s)
		x := s.nodes[0]
		x.node.now = sim_now(&s, x)
		d := node_draft(&x.node)
		d.random = sim_random
		for y, i in s.nodes {
			if i > 0 && !y.relay && rand.int_max(3) > 0 {
				draft_grant(&d, y.keys.device, y.keys.signer, 2, {.Read})
			}
		}
		bytes, ok := roster_sign(&x.keys, s.root, &d)
		testing.expect(t, ok && node_adopt(&x.node, bytes))
		delete(bytes)
		sim_settle(&s)
		for _ in 0 ..< 20 {
			sim_forge(&s)
			free_all(context.temp_allocator)
		}
		sim_chaos(&s, 300)
		link(&s, direct)
		sim_settle(&s)
		x.node.now = sim_now(&s, x)
		d = node_draft(&x.node)
		d.random = sim_random
		for y in s.nodes {
			if !y.relay {
				for z in d.scopes {
					if z.id != 2 {
						draft_grant(&d, y.keys.device, y.keys.signer, z.id, {.Write, .Call} if z.id == 1 else {.Write})
					}
				}
			}
		}
		bytes, ok = roster_sign(&x.keys, s.root, &d)
		testing.expect(t, ok && node_adopt(&x.node, bytes))
		delete(bytes)
		sim_settle(&s)
		sim_look(&s)
		sim_bound_check(&s)
		sim_rotate(&s, restore = true)
		sim_settle(&s)
		for _ in 0 ..< 10 {
			sim_twins(&s)
			free_all(context.temp_allocator)
		}
		sim_settle(&s)
		sim_look(&s)
		sim_bound_check(&s)
		if seed % 2 == 0 {
			sim_lagging(&s, direct)
		}
		if testing.failed(t) {
			fmt.println("seed", seed)
			return
		}
	}
}

@(private)
sim_govern :: proc(s: ^Sim, by: ^Sim_Node, who: []^Sim_Node, rights: Rights) -> Sign_Fault {
	s.now += 1000
	by.node.now = sim_now(s, by)
	d := node_draft(&by.node)
	d.random = sim_random
	for y in who {
		draft_grant(&d, y.keys.device, y.keys.signer, 2, rights)
	}
	root: Maybe(Key32)
	if by == s.nodes[0] {
		root = s.root
	}
	bytes, fault := roster_sign_fault(&by.keys, root, &d, context.temp_allocator)
	if fault == .None {
		testing.expect(s.t, node_adopt(&by.node, bytes))
	}
	return fault
}

@(private)
sim_lagging :: proc(s: ^Sim, direct: bool) {
	owner, lag := s.nodes[0], s.nodes[1]
	if !slice.contains(owner.node.roster.admins, lag.keys.signer) {
		return
	}
	writers := make([dynamic]^Sim_Node, context.temp_allocator)
	for y, i in s.nodes {
		if i > 1 && !y.relay {
			append(&writers, y)
		}
	}
	testing.expect_value(s.t, sim_govern(s, owner, writers[:], {.Write}), Sign_Fault.None)
	sim_settle(s)
	#reverse for l, j in s.links {
		if l.an == 1 || l.bn == 1 {
			sim_cut(s, j)
		}
	}
	for _ in 0 ..< 60 {
		if x := rand.choice(s.nodes[:]); !x.relay && x != lag {
			sim_write(s, x)
		}
	}
	sim_settle(s)
	testing.expect_value(s.t, sim_govern(s, owner, writers[:], {.Read}), Sign_Fault.None)
	sim_settle(s)
	skip := len(s.nodes) - 1
	for skip > 1 && s.nodes[skip].relay {
		skip -= 1
	}
	#reverse for l, j in s.links {
		if l.an == skip || l.bn == skip {
			sim_cut(s, j)
		}
	}
	testing.expect_value(s.t, sim_govern(s, owner, writers[:], {.Write}), Sign_Fault.None)
	sim_settle(s)
	for _ in 0 ..< 40 {
		if x := rand.choice(s.nodes[:]); !x.relay && x != lag {
			sim_write(s, x)
		}
	}
	sim_settle(s)
	r := &owner.node.roster
	Lawful :: struct {
		at:   u64,
		cell: Cell,
		g:    Signer,
	}
	lawful := make(map[Key]Lawful, context.temp_allocator)
	info := roster_scope(r, 2)
	for x, i in s.nodes {
		st := &x.node.store
		scan := tree_scan(st, st.cells, scope_lo(2), scope_hi(2))
		for leaf in tree_next(&scan) {
			c := leaf_head(st, leaf.key, leaf.val) or_continue
			g := cell_signing(info, &c) or_continue
			if g.author < u64(len(r.members)) && ended_holds(r, g.author, 2, c.stamp.time, g.number) {
				c.body = clone_bytes(body_at(st, leaf.val))
				was := lawful[leaf.key]
				lawful[leaf.key] = {was.at | 1 << u64(i), c, {g.author, g.number}}
			}
		}
	}
	testing.expect(s.t, node_adopt(&lag.node, owner.node.roster.bytes))
	dead := make(map[Key]bool, context.temp_allocator)
	died :: proc(x: ^Sim_Node, dead: ^map[Key]bool) {
		st := &x.node.store
		scan := tree_scan(st, st.voids, scope_lo(2), scope_hi(2))
		for leaf in tree_next(&scan) {
			dead[void_base(leaf.key)] = true
		}
	}
	died(lag, &dead)
	missing := false
	for l, &w in lawful {
		ended := false
		for y in writers {
			ended ||= w.g.author < u64(len(r.members)) && r.members[w.g.author].device == y.keys.device
		}
		if w.at & 1 == 0 || !ended {
			continue
		}
		_, held := tree_get(&lag.node.store, lag.node.cells, l)
		missing ||= !held && !store_voided(&lag.node.store, l, w.cell.kind)
	}
	later := rand.int_max(2) == 0
	if later {
		s.now += 600_000
	}
	fault := sim_govern(s, lag, writers[:], {.Read})
	testing.expectf(s.t, fault == .None || fault == .Behind, "a lagging admin ending writers again failed %v", fault)
	testing.expectf(s.t, !later || !missing || fault == .Behind, "an admin lacking a cell an older bound held ended its writer again: %v", fault)
	sim_relink(s, direct, apart = skip)
	sim_settle(s)
	if fault != .None {
		clear(&dead)
		died(owner, &dead)
		testing.expect_value(s.t, sim_govern(s, owner, writers[:], {.Read}), Sign_Fault.None)
		sim_settle(s)
	}
	skipped := s.nodes[skip]
	testing.expect(s.t, node_adopt(&skipped.node, owner.node.roster.bytes))
	kept := tree_scan(&skipped.node.store, skipped.node.cells, scope_lo(2), scope_hi(2))
	for leaf in tree_next(&kept) {
		c, at := cell_unkey(leaf)
		c.body = log_bytes(&skipped.node.store, at.off, at.len)
		testing.expectf(s.t, cell_lawful(&skipped.node.roster, &c), "node %d kept a cell the roster it skipped to leaves out: %v", skip, leaf.key)
	}
	sim_relink(s, direct)
	sim_settle(s)
	for x, i in s.nodes {
		if !x.full || x.relay {
			continue
		}
		st := &x.node.store
		for l, &w in lawful {
			if w.at & (1 << u64(i)) == 0 {
				continue
			}
			if _, held := tree_get(st, st.cells, l); held || dead[l] || len(number_kin(st, &w.cell, w.g, l, prune = false)) >= VOIDS_MOST {
				continue
			}
			over := false
			aside := tree_scan(st, st.voids, {l[0], l[1], 0, 0, 0}, {l[0], l[1], max(u64), max(u64), max(u64)})
			for leaf in tree_next(&aside) {
				over ||= void_base(leaf.key) == l
			}
			scan := tree_scan(st, st.cells, {l[0], l[1], 0, 0, 0}, {l[0], l[1], max(u64), max(u64), max(u64)})
			for leaf in tree_next(&scan) {
				newer := !stamp_less(Stamp{leaf.key[3], leaf.key[4]}, Stamp{l[3], l[4]})
				over ||= newer && (Slot(leaf.key[2] >> 8) == GRAVE || leaf.key[2] >> 8 == l[2] >> 8)
			}
			testing.expectf(s.t, over, "node %d let go of a cell an older bound held, neither keeping it aside nor holding what outranks it: %v after %v", i, l, fault)
		}
	}
	sim_bound_check(s)
}

@(private)
sim_relink :: proc(s: ^Sim, direct: bool, apart := -1) {
	for i in 0 ..< len(s.nodes) {
		for j in 0 ..< len(s.nodes) {
			if i != apart && j != apart && !s.nodes[i].relay && (s.nodes[j].relay || (direct && s.nodes[j].full && i != j)) {
				sim_link(s, i, j)
			}
		}
	}
}

@(private, thread_local)
stale_watch: struct {
	t:               ^testing.T,
	stale:           ^Sim_Node,
	victim, phantom: Key32,
	serial:          u64,
}

@(private)
stale_watched :: proc(data: rawptr) {
	x, w := (^Sim_Node)(data), &stale_watch
	if w.t == nil || x == w.stale || (x.node.roster.serial == w.serial && x.node.lost.serial != 0) {
		return
	}
	m, p := roster_member(&x.node.roster, w.victim), roster_member(&x.node.roster, w.phantom)
	testing.expect(w.t, m == nil || member_rights(m, 2) & {.Write, .Call} == {})
	testing.expect(w.t, p == nil || !member_active(p))
}

@(private)
sim_stale_first :: proc(s: ^Sim, direct: bool) {
	t := s.t
	a, b, victim := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_relink(s, direct)
	sim_settle(s)
	if a.node.roster.serial & SERIAL_R2 != 0 {
		return
	}
	phantom: Keyring
	secret: Key32
	sim_random(secret[:])
	keyring_init(&phantom, secret)
	defer keyring_destroy(&phantom)
	a.node.now = sim_now(s, a)
	d := node_draft(&a.node)
	d.random = sim_random
	draft_grant(&d, victim.keys.device, victim.keys.signer, 2, {.Read, .Write, .Call})
	draft_grant(&d, phantom.device, phantom.signer, 2, {.Read, .Write})
	first_adopt(s, a, &d)
	sim_settle(s)
	#reverse for l, i in s.links {
		if l.an == 1 || l.bn == 1 {
			sim_cut(s, i)
		}
	}
	a.node.now = sim_now(s, a)
	d = node_draft(&a.node)
	d.random = sim_random
	draft_grant(&d, victim.keys.device, victim.keys.signer, 2, {.Read})
	draft_revoke(&d, phantom.device)
	first_adopt(s, a, &d)
	sim_relink(s, direct, apart = 1)
	sim_settle(s)
	revoked := a.node.roster.serial
	b.node.now = sim_now(s, b)
	e := node_draft(&b.node)
	e.random = sim_random
	had := member_rights(roster_member(&b.node.roster, victim.keys.device), 2)
	adds := rand.int_max(2) == 0
	draft_grant(&e, victim.keys.device, victim.keys.signer, 2, had + {.Vouch} if adds else had - {.Call})
	draft_grant(&e, victim.keys.device, victim.keys.signer, 1, {.Read, .Write, .Call})
	draft_grant(&e, phantom.device, phantom.signer, 1, {.Read, .Write})
	stale, made := roster_sign(&b.keys, nil, &e, context.temp_allocator)
	testing.expect(t, made && node_adopt(&b.node, stale))
	stale_watch = {t, b, victim.keys.device, phantom.device, b.node.roster.serial}
	defer stale_watch = {}
	for x in s.nodes {
		x.node.host.adopted = stale_watched
	}
	defer for x in s.nodes {
		x.node.host.adopted = nil
	}
	if rand.int_max(2) == 0 {
		#reverse for l, i in s.links {
			if l.an == 0 || l.bn == 0 {
				sim_cut(s, i)
			}
		}
		sim_relink(s, direct, apart = 0)
		sim_settle(s)
		a.node.now = sim_now(s, a)
		renewed: []byte
		for renewed == nil || bytes_serial(renewed) > b.node.roster.serial {
			d = node_draft(&a.node)
			d.random = sim_random
			signed: bool
			renewed, signed = roster_sign(&a.keys, s.root, &d, context.temp_allocator)
			testing.expect(t, signed)
		}
		testing.expect(t, node_adopt(&a.node, renewed))
		for x in s.nodes {
			if x.relay {
				_ = node_adopt(&x.node, renewed)
			}
		}
		sim_settle(s)
	}
	sim_relink(s, direct)
	sim_settle(s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		testing.expect(t, x.node.roster.serial & SERIAL_R2 != 0 && x.node.roster.base >= serial_count(revoked) && x.node.lost.serial == 0)
		m, p := roster_member(&x.node.roster, victim.keys.device), roster_member(&x.node.roster, phantom.device)
		testing.expect(t, m != nil && member_rights(m, 2) == (Rights{.Read, .Vouch} if adds else Rights{.Read}) && member_rights(m, 1) == {.Read, .Write, .Call})
		testing.expect(t, p == nil || !member_active(p))
	}
}

@(test)
revocation_converges :: proc(t: ^testing.T) {
	sim_bounds(t, .Quick)
}

@(test)
revocation_converges_through_slow_relays :: proc(t: ^testing.T) {
	sim_bounds(t, .Slow)
}

@(test)
revocation_converges_through_remote_relays :: proc(t: ^testing.T) {
	sim_bounds(t, .Remote)
}

@(test)
a_partial_writer_hears_its_cells_are_void :: proc(t: ^testing.T) {
	state := seeded(308)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 1, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, phone, relay := s.nodes[0], s.nodes[2], s.nodes[3]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		x := s.nodes[2]
		draft_grant(d, x.keys.device, x.keys.signer, 2, {.Write})
	}))
	sim_settle(&s)
	row := bound_put(&s, phone, "mine")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, phone))
	sim_settle(&s)
	v := bound_value(relay, row)
	twin, made := bound_forge(phone, v.row, v.slot, v.kind, v.stamp, transmute([]byte)string("twin"), bound_number(relay, v))
	testing.expect(t, made)
	_ = node_commit(&relay.node, {twin}, nil)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect(t, x == phone || (!bound_holds(x, v) && !bound_holds(x, twin)))
	}
	sim_check(&s)
	sim_look(&s)
	testing.expect(t, !bound_holds(phone, v) && !bound_holds(phone, twin))
}

@(test)
another_writers_cell_is_no_twin :: proc(t: ^testing.T) {
	state := seeded(309)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	mine := bound_put(&s, c, "mine")
	theirs := bound_put(&s, b, "theirs")
	sim_settle(&s)
	bound_tick(&s, 1000)
	testing.expect(t, bound_demote(&s, a, c))
	sim_settle(&s)
	v := bound_value(a, theirs)
	squat, made := bound_forge(c, v.row, v.slot, v.kind, v.stamp, transmute([]byte)string("squat"), bound_number(a, bound_value(a, mine)))
	testing.expect(t, made && cell_lawful(&a.node.roster, &squat))
	_ = node_commit(&a.node, {squat}, nil)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect(t, bound_holds(x, v) && !bound_holds(x, squat))
	}
	sim_check(&s)
}

@(test)
a_cell_voided_by_what_a_fork_makes_unlawful_comes_back :: proc(t: ^testing.T) {
	state := seeded(326)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	bound_world(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	row := bound_put(&s, c, "kept")
	elsewhere := bound_put(&s, c, "elsewhere")
	sim_settle(&s)
	held := bound_value(a, row)
	number := bound_number(a, held)
	testing.expect(t, number != {})
	bound_tick(&s, 1000)
	early := node_draft(&a.node)
	early.random = sim_random
	draft_grant(&early, c.keys.device, c.keys.signer, 2, {.Read})
	won, signed := roster_sign(&a.keys, s.root, &early, context.temp_allocator)
	testing.expect(t, signed)
	won_serial, _ := roster_claims(won, s.space)
	bound_tick(&s, 1000)
	lost: []byte
	for _ in 0 ..< 64 {
		late := node_draft(&a.node)
		late.random = sim_random
		draft_grant(&late, c.keys.device, c.keys.signer, 2, {.Read})
		bytes, ok := roster_sign(&a.keys, s.root, &late, context.temp_allocator)
		if serial, sound := roster_claims(bytes, s.space); ok && sound && serial < won_serial {
			lost = bytes
			break
		}
	}
	testing.expect(t, lost != nil)
	if lost == nil {
		return
	}
	#reverse for _, i in s.links {
		sim_cut(&s, i)
	}
	testing.expect(t, node_adopt(&b.node, lost))
	until := bound_grant(b, c).until
	testing.expect(t, until > held.stamp.time && numbers_have(bound_grant(b, c).held, number))
	forged, made := bound_forge(c, elsewhere, DATA + 1, .Value, {until - 1, 7}, transmute([]byte)string("borrowed"), number)
	testing.expect(t, made && cell_lawful(&b.node.roster, &forged))
	_ = node_commit(&b.node, {forged}, nil)
	testing.expect(t, !bound_holds(b, held) && !bound_holds(b, forged))
	testing.expect(t, node_adopt(&b.node, won))
	testing.expect(t, !cell_lawful(&b.node.roster, &forged) && cell_lawful(&b.node.roster, &held))
	testing.expect(t, bound_holds(b, held))
	testing.expect(t, node_adopt(&a.node, won))
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, won_serial)
		testing.expect(t, bound_holds(x, held))
		testing.expect(t, !bound_holds(x, forged))
	}
	sim_check(&s)
	sim_bound_check(&s)
}
