#+build !js
package zsp

import "core:crypto/ed25519"
import "core:fmt"
import "core:math/rand"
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
	write_varint(&w, read_varint(&rd) & ~SERIAL_R2)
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
	kicked := s.links[bound_link(&s, 1, 3)]
	testing.expect_value(t, kicked.b.fault, Fault.Clock)
	for x in ([]^Sim_Node{a, c, relay}) {
		testing.expect_value(t, len(bound_held(x, fresh)), 0)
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

@(private)
bound_void_set :: proc(x: ^Sim_Node) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	st := &x.node.store
	scan := tree_scan(st, st.voids, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		base := leaf.key
		base[2] &~= VARIANT
		append(&out, fmt.tprint(base, string(body_at(st, leaf.val))))
	}
	slice.sort(out[:])
	return out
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
	a, c := s.nodes[0], s.nodes[2]
	row := bound_put(&s, c, "kept")
	sim_settle(&s)
	bound_tick(&s, 1000)
	ui := session_open(&a.node, .Open, false)
	defer session_close(ui)
	before := a.node.roster.serial
	d := draft_from(&a.node.roster, a.node.now << 16)
	draft_grant(&d, c.keys.device, c.keys.signer, 2, {.Read})
	d.last = serial_term(before) << TERM_SHIFT | SERIAL_R2 | (1 << (TERM_SHIFT - COUNT_SHIFT - 1) - 2) << COUNT_SHIFT
	stuck, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok)
	r, sound := roster_parse(stuck, s.space, &a.node.roster)
	testing.expect(t, sound)
	if sound {
		ended := false
		for g in roster_member(&r, c.keys.device).grants {
			ended ||= g.scope == 2 && .Write in g.rights && g.until != 0 && len(g.held) == 0
		}
		testing.expect(t, ended)
		roster_destroy(&r)
	}
	_, completes := node_complete(&a.node, stuck)
	testing.expect(t, !completes)
	rd := Reader{buf = stuck}
	testing.expect_value(t, on_roster(ui, &rd), Fault.None)
	testing.expect_value(t, a.node.roster.serial, before)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, before)
		testing.expect_value(t, len(bound_held(x, row)), 2)
	}
	plain := draft_from(&a.node.roster, a.node.now << 16)
	draft_grant(&plain, c.keys.device, c.keys.signer, 2, {.Read})
	unbounded, signed := roster_sign(&a.keys, s.root, &plain, context.temp_allocator)
	testing.expect(t, signed)
	rd = Reader{buf = unbounded}
	testing.expect_value(t, on_roster(ui, &rd), Fault.None)
	testing.expect(t, a.node.roster.serial > before)
	g := bound_grant(a, c)
	testing.expect(t, g.until != 0 && len(g.held) > 0)
	sim_settle(&s)
	for x in s.nodes {
		testing.expect_value(t, x.node.roster.serial, a.node.roster.serial)
		testing.expect_value(t, len(bound_held(x, row)), 2)
	}
	sim_check(&s)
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
	number: Number
	seen := 0
	scan := tree_scan(&z.node.store, z.node.store.cells, scope_lo(2), scope_hi(2))
	for leaf in tree_next(&scan) {
		c := leaf_head(&z.node.store, leaf.key, leaf.val) or_continue
		g := cell_signing(roster_scope(&z.node.roster, 2), &c) or_continue
		if c.kind != want || g.author != me || !numbers_have(held, g.number) {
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
	if rand.int_max(2) == 0 {
		as = transmute([]byte)string("forged")
	} else {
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
	if !cell_valid(&forged) || (forged.kind == .Bundle && !bundle_body_valid(forged.body)) || !cell_seal(&y.keys, r, &forged, epoch, as, number) || !cell_lawful(r, &forged) || !cell_authentic(r, &forged) {
		return
	}
	_ = node_commit(&w.node, {forged}, nil)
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
			base := leaf.key
			base[2] &~= VARIANT
			c := leaf_head(st, base, leaf.val) or_continue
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
		sim_init(t, &s, full = 3, partial = 1, relays = 1 + seed % 2, ring = 8 if seed % 3 == 0 else 256)
		s.lanes = seed % 5 == 2
		defer sim_destroy(&s)
		{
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
		sim_look(&s)
		sim_bound_check(&s)
		if testing.failed(t) {
			fmt.println("seed", seed)
			return
		}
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
