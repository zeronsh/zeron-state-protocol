#+build !js
package zsp

import "core:crypto/ed25519"
import "core:math/rand"
import "core:slice"
import "core:testing"

// Each of these was once an attack, or a failure, that worked. Most were found by an independent review.

@(private)
pass_all :: proc(s: ^Sim, rounds := 12) {
	for _ in 0 ..< rounds {
		for l in s.links {
			for pair in ([][2]^Session{{l.a, l.b}, {l.b, l.a}}) {
				out := session_output(pair[0])
				copied := make([]byte, len(out), context.temp_allocator)
				copy(copied, out)
				session_sent(pair[0], len(out))
				session_input(pair[1], copied)
			}
		}
		for x in s.nodes {
			node_sync(&x.node)
		}
	}
}

@(private)
raw_cells :: proc(cells: []Cell) -> []byte {
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Cells)
	write_varint(&w, 1)
	for &c, i in cells {
		write_cell(&w, &c, i > 0 && cells[i - 1].row == c.row)
	}
	frame_end(&w, at)
	return w[:]
}

// A device that is no longer a member cannot call itself a relay.
@(test)
a_relay_is_whom_you_dialled :: proc(t: ^testing.T) {
	state := seeded(31)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	a := s.nodes[0]
	stranger := test_keyring()
	defer keyring_destroy(&stranger)
	sim_put(&s, a, 1)
	p := session_open(&a.node, .Peer, true, stranger.device)
	hello := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&hello, .Hello)
	append(&hello, VERSION, 3)
	append(&hello, ..a.node.space[:])
	write_varint(&hello, a.node.roster.serial)
	write_varint(&hello, 0)
	frame_end(&hello, at)
	session_input(p, hello[:])
	testing.expect(t, !p.ready && len(p.grants) == 0)
	session_close(p)
}

// No stamp a writer may send can leave others unable to write.
@(test)
a_stamp_cannot_brick_a_space :: proc(t: ^testing.T) {
	state := seeded(32)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	pass_all(&s)
	b.node.clock = 1 << 63 - 2
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	row := node_id(&b.node, 1)
	c := Cell{row, PLACE, .Place, {1 << 63 - 1, 1}, body[:]}
	_ = cell_seal(&b.keys, &b.node.roster, &c)
	store_commit(&b.node.store, {c})
	pass_all(&s)
	testing.expect(t, a.node.clock < 1 << 62)
	sim_put(&s, a, 3)
	pass_all(&s)
	found := false
	for l in s.links {
		testing.expect(t, l.an != 0 || (l.a.fault == .None && l.b.fault == .None))
	}
	found = store_range(&s.nodes[2].node.store, KEY_MIN, KEY_MAX).count >= 1
	testing.expect(t, found)
}

// A window may only be compared within itself.
@(test)
a_list_stays_in_its_window :: proc(t: ^testing.T) {
	state := seeded(33)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	a := s.nodes[0]
	sim_link(&s, 1, 0)
	pass_all(&s)
	body: [24]byte
	put_u64(body[:], 2 << 32 | 5)
	put_u64(body[8:], 5)
	secret := node_id(&a.node, 2)
	testing.expect(t, node_write(&a.node, {{secret, PLACE, .Place, node_stamp(&a.node), body[:]}}))
	at_a := s.links[0].b
	clear(&at_a.grants)
	append(&at_a.grants, Grant{1, {.Read, .Write}, 0})
	pass_all(&s)
	// The peer asks for scope 1 again, holding something of it: it is compared, and the peer replies.
	watch := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&watch, .Watch)
	write_varint(&watch, 1)
	flags := Watch_Flags{data = true, known = true}
	append(&watch, u8(flags))
	write_key(&watch, scope_lo(1))
	write_key(&watch, scope_hi(1))
	write_varint(&watch, 0)
	write_varint(&watch, 1)
	write_pair(&watch, Print{})
	frame_end(&watch, at)
	testing.expect(t, session_input(at_a, watch[:]))
	session_sent(at_a, len(session_output(at_a)))
	w := make([dynamic]byte, context.temp_allocator)
	at = frame_begin(&w, .Recon)
	write_varint(&w, sim_compared(t, at_a, 1) << 1) // a reply to its comparison of scope 1
	write_key(&w, scope_lo(1))
	write_key(&w, scope_hi(1))
	write_u8(&w, u8(Part.List))
	write_varint(&w, 1)
	write_key_delta(&w, KEY_MIN, place_key({2 << 32 | 5, 5}, 0, secret))
	write_u64(&w, 99)
	frame_end(&w, at)
	session_input(at_a, w[:])
	out := session_output(at_a)
	r := Reader{buf = out}
	for r.pos < len(out) {
		frame := read_bytes(&r)
		testing.expect(t, Message(frame[0]) != .Want)
	}
}

// Nothing a peer or client may send, and nothing that follows from it, outgrows a frame or a record.
@(test)
big_frames_are_survived :: proc(t: ^testing.T) {
	state := seeded(34)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 0, 0, 64)
	defer sim_destroy(&s)
	a := s.nodes[0]
	ui := sim_client(&s, a)
	cells := make([]Cell, 4000)
	defer delete(cells)
	for &c, i in cells {
		c = {{1 << 32, u64(i) + 1}, GRAVE, .Grave, {u64(i) + 1, 1}, nil}
	}
	session_input(ui, raw_cells(cells))
	session_close(ui)
	ui = sim_client(&s, a)
	big := make([]byte, MAX_CELL, context.temp_allocator)
	session_input(ui, raw_cells({{{1 << 32, 7}, DATA, .Value, {node_stamp(&a.node).time, 1}, big}}))
	scan := tree_scan(&a.node, a.node.cells, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		c, at := cell_unkey(leaf)
		c.body = log_bytes(&a.node.store, at.off, at.len)
		testing.expect(t, cell_valid(&c))
	}
	session_close(ui)
}

// Two honest replicas with everything to tell each other do so within bounded frames.
@(test)
utter_disagreement_is_bounded :: proc(t: ^testing.T) {
	state := seeded(35)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	for x in s.nodes {
		for _ in 0 ..< 12_000 {
			sim_put(&s, x, u64(rand.uint32()))
		}
	}
	sim_link(&s, 0, 1)
	largest := 0
	for _ in 0 ..< 20_000 {
		busy := false
		for l in s.links {
			for pair in ([][2]^Session{{l.a, l.b}, {l.b, l.a}}) {
				out := session_output(pair[0])
				r := Reader{buf = out}
				for r.pos < len(out) {
					frame := read_bytes(&r)
					if Message(frame[0]) == .Recon || Message(frame[0]) == .Want {
						largest = max(largest, len(frame))
					}
				}
				busy |= len(out) > 0
				copied := make([]byte, len(out))
				copy(copied, out)
				session_sent(pair[0], len(out))
				session_input(pair[1], copied)
				delete(copied)
			}
		}
		for x in s.nodes {
			busy |= store_unsynced(&x.node.store)
			node_sync(&x.node)
		}
		if !busy {
			break
		}
		free_all(context.temp_allocator)
	}
	sim_check(&s)
	testing.expectf(t, largest < 512 << 10, "a frame of %d bytes", largest)
}

// Bundles absorb what came before them, pieces and bundles only, in whatever order all arrive.
@(test)
bundles_commute :: proc(t: ^testing.T) {
	named :: proc(stamps: ..Stamp) -> []byte {
		b := make([]byte, 4 + 16 * len(stamps), context.temp_allocator)
		put_u32(b, u32(len(stamps)))
		for s, i in stamps {
			put_u64(b[4 + i * 16:], s.time)
			put_u64(b[12 + i * 16:], s.salt)
		}
		return b
	}
	row := Id{1 << 32, 1}
	value := Cell{row, DATA, .Value, {10, 1}, nil}
	over := Cell{row, DATA, .Bundle, {20, 1}, named({10, 1})}
	x := Cell{row, DATA, .Bundle, {30, 1}, named({40, 2})}
	y := Cell{row, DATA, .Bundle, {40, 2}, named({30, 1})}
	testing.expect(t, !cell_valid(&x) || !cell_valid(&y))
	want: Census
	for order, i in ([][2]Cell{{value, over}, {over, value}}) {
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		s: Store
		testing.expect(t, store_open(&s, memory_disk(&m)))
		defer store_close(&s)
		for c in order {
			store_commit(&s, {c})
		}
		if i == 0 {
			want = census(&s)
		}
		testing.expect_value(t, census(&s), want)
	}
}

// Evacuating a damaged segment loses what was damaged and nothing else.
@(test)
evacuation_keeps_the_living :: proc(t: ^testing.T) {
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	body: [SEGMENT / 128]byte
	for i in 0 ..< 60 {
		body[0] = byte(i)
		store_commit(&s, {{{1 << 32, u64(i) + 1}, DATA, .Value, {u64(i) + 1, 1}, body[:]}})
	}
	store_flush(&s)
	// Now most of the segment dies, and the rest must move; but a byte of it has rotted.
	for i in 0 ..< 90 {
		store_commit(&s, {{{1 << 32, 9999}, DATA, .Value, {u64(i) + 1000, 1}, body[:]}})
		store_flush(&s)
	}
	for i in 100 ..< 400 {
		store_commit(&s, {{{1 << 32, 9999}, DATA, .Value, {u64(i) + 2000, 1}, body[:]}})
		store_flush(&s)
	}
	m.log[0][RECORD_HEAD + 200] ~= 1
	for _ in 0 ..< 4 {
		testing.expect(t, store_checkpoint(&s))
	}
	readable := 0
	scan := tree_scan(&s, s.cells, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		_, at := cell_unkey(leaf)
		if len(log_bytes(&s, at.off, at.len)) == at.len {
			readable += 1
		}
	}
	testing.expectf(t, readable >= 60 && !s.failed, "%d readable, failed %v", readable, s.failed)
	store_close(&s)
}

// Taking a right away does not unwrite what was written by right.
@(test)
downgrades_keep_history :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b := test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	none: Roster
	d := draft_from(&none, 100)
	shown := draft_scope(&d, {.Signed})
	draft_grant(&d, a.device, a.signer, shown, {.Write}).owner = true
	draft_grant(&d, b.device, b.signer, shown, {.Write})
	r1 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r1)
	testing.expect(t, roster_unwrap(&a, &r1) && roster_unwrap(&b, &r1))
	post := test_cell(shown)
	testing.expect(t, cell_seal(&b, &r1, &post))
	d = draft_from(&r1, 100)
	draft_grant(&d, b.device, b.signer, shown, {.Read})
	r2 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r2)
	testing.expect(t, cell_authentic(&r2, &post))
	testing.expect(t, .Write not_in member_rights(roster_member(&r2, b.device), shown))
}

// A hibernating relay does not wake a device that was revoked.
@(test)
revoked_devices_stay_asleep :: proc(t: ^testing.T) {
	state := seeded(38)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 2)
	pass_all(&s)
	relay := s.nodes[2]
	at_relay := s.links[0].b
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(at_relay, &saved))
	for &m in relay.node.roster.members {
		m.admin = false
		for &g in m.grants {
			g.until = 1
		}
	}
	revived, ok := session_load(&relay.node, saved[:])
	testing.expect(t, !ok)
	if ok {
		session_close(revived)
	}
}

// Review of the strip, round 1. What a hibernating relay kept is resumed only if it is what this node saved: not with
// the id of none, nor another session's, nor flags it does not know.
@(test)
only_what_was_saved_is_resumed :: proc(t: ^testing.T) {
	state := seeded(40)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 2)
	pass_all(&s)
	relay := s.nodes[2]
	at_relay := s.links[0].b
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(at_relay, &saved))
	sessions := len(relay.node.sessions)
	odd :: proc(saved: []byte, id: u64, flags: u8) -> []byte {
		r := Reader{buf = saved}
		_ = read_varint(&r)
		_ = read_u8(&r)
		w := make([dynamic]byte, context.temp_allocator)
		write_varint(&w, id)
		append(&w, flags)
		append(&w, ..saved[r.pos:])
		return w[:]
	}
	flags := saved[1] if at_relay.id < 128 else saved[2]
	for bad in ([][]byte{odd(saved[:], 0, flags), odd(saved[:], u64(at_relay.id), flags), odd(saved[:], 999, flags & ~u8(4)), odd(saved[:], 999, flags | 128)}) {
		revived, ok := session_load(&relay.node, bad)
		testing.expect(t, !ok)
		if ok {
			session_close(revived)
		}
	}
	testing.expect_value(t, len(relay.node.sessions), sessions)
	revived, ok := session_load(&relay.node, odd(saved[:], 999, flags))
	testing.expect(t, ok) // and so it was the id and the flags alone that were refused
	if ok {
		session_close(revived)
	}
}

// Review of the strip, round 2. What a partial replica kept is not resumed at another session's cost: one saved with a
// live session's id, or that turns out not to be sound, takes away none of what the live one asked upstream for, and
// leaves the count of watches as it was.
@(test)
a_load_refused_takes_nothing_away :: proc(t: ^testing.T) {
	state := seeded(41)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 1, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 2)
	pass_all(&s)
	partial := s.nodes[1]
	live := s.links[0].a
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(live, &saved))
	append(&partial.node.interests, Interest{id = INTEREST | 42, session = live.id})
	interests, next_watch := len(partial.node.interests), partial.node.next_watch
	with :: proc(saved: []byte, id: u64, watch_then_garbage: bool) -> []byte {
		r := Reader{buf = saved}
		_ = read_varint(&r)
		w := make([dynamic]byte, context.temp_allocator)
		write_varint(&w, id)
		append(&w, ..saved[r.pos:])
		if watch_then_garbage {
			write_varint(&w, 9)
			write_u8(&w, 1 | 8)
			write_key(&w, KEY_MIN)
			write_key(&w, KEY_MAX)
			write_varint(&w, INTEREST | 999_999)
			append(&w, 1) // a watch cut short
		}
		return w[:]
	}
	for bad in ([][]byte{with(saved[:], u64(live.id), false), with(saved[:], u64(live.id), true), with(saved[:], 999, true)}) {
		revived, ok := session_load(&partial.node, bad)
		testing.expect(t, !ok)
		if ok {
			session_close(revived)
		}
		testing.expect_value(t, len(partial.node.interests), interests)
		testing.expect_value(t, partial.node.next_watch, next_watch)
	}
	testing.expect(t, partial.node.interests[interests - 1].id == INTEREST | 42)
	pop(&partial.node.interests)
}

// Either end of a direct link may hush a relay, and both listen again when it goes.
@(test)
hushing_is_mutual :: proc(t: ^testing.T) {
	state := seeded(39)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	for l in s.links {
		testing.expectf(t, l.bn != 2 || l.a.paused, "node %d still listens twice", l.an)
	}
	// What each writes still reaches the other, and the relay.
	sim_put(&s, s.nodes[0], 1)
	sim_put(&s, s.nodes[1], 2)
	sim_settle(&s)
	sim_check(&s)
	// The direct link goes, and both listen again.
	#reverse for l, i in s.links {
		if l.bn == 1 {
			sim_cut(&s, i)
		}
	}
	sim_settle(&s)
	for l in s.links {
		testing.expect(t, !l.a.paused)
	}
	sim_put(&s, s.nodes[0], 3)
	sim_settle(&s)
	sim_check(&s)
}

// Live text in a signed scope is as hard to forge as anything else in it, and cannot be said again later.
@(test)
live_text_is_signed :: proc(t: ^testing.T) {
	state := seeded(40)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64) // the third device only reads scope 2
	defer sim_destroy(&s)
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	body: [24]byte
	put_u64(body[:], 2 << 32 | 5)
	put_u64(body[8:], 5)
	row := node_id(&s.nodes[0].node, 2)
	testing.expect(t, node_write(&s.nodes[0].node, {{row, PLACE, .Place, node_stamp(&s.nodes[0].node), body[:]}}))
	sim_settle(&s)
	reader, writer := &s.nodes[2].node, &s.nodes[0].node
	keys := keyring_scope(reader.keys, 2)
	forged := Live{row = row, slot = DATA, piece = 7, body = {2, 1, 'x'}, stamp = node_stamp(reader)}
	testing.expect(t, live_seal(reader, keys, true, &forged))
	testing.expect(t, !live_open(writer, keyring_scope(writer.keys, 2), true, &forged))
	honest := Live{row = row, slot = DATA, piece = 7, body = {2, 1, 'x'}, stamp = node_stamp(writer)}
	testing.expect(t, live_seal(writer, keyring_scope(writer.keys, 2), true, &honest))
	sealed := honest
	testing.expect(t, live_open(reader, keys, true, &honest) && len(honest.body) == 3 && honest.body[2] == 'x')
	// And a relay checks it without reading it.
	testing.expect(t, live_open(&s.nodes[3].node, nil, true, &sealed))
	testing.expect(t, !live_open(&s.nodes[3].node, nil, true, &forged))
}

// A key that was given up seals nothing later; what was rightly sealed by those who had not heard survives.
@(test)
rotation_is_not_retroactive :: proc(t: ^testing.T) {
	state := seeded(41)
	context.random_generator = rand.default_random_generator(&state)
	root, space := test_root()
	a, b, c: Sim_Node
	for x in ([]^Sim_Node{&a, &b, &c}) {
		x.keys = test_keyring()
		x.full = true
	}
	defer for x in ([]^Sim_Node{&a, &b, &c}) {
		node_destroy(&x.node)
		keyring_destroy(&x.keys)
		memory_disk_destroy(&x.disk)
	}
	none: Roster
	d := draft_from(&none, 1)
	home := draft_scope(&d)
	for x, i in ([]^Sim_Node{&a, &b, &c}) {
		draft_grant(&d, x.keys.device, x.keys.signer, home, {.Write}).owner = i == 0
	}
	first, _ := roster_sign(&a.keys, root, &d, context.temp_allocator)
	for x in ([]^Sim_Node{&a, &b, &c}) {
		testing.expect(t, node_init(&x.node, memory_disk(&x.disk), space, &x.keys, true, 64))
		x.node.now = 1_800_000_000_000
		testing.expect(t, node_adopt(&x.node, first))
	}
	put :: proc(n: ^Node, home: Scope) -> Id {
		body := make([]byte, 24, context.temp_allocator)
		put_u64(body, u64(home) << 32 | 5)
		put_u64(body[8:], 5)
		row := node_id(n, home)
		node_write(n, {{row, PLACE, .Place, node_stamp(n), body}})
		return row
	}
	put(&a.node, home)
	// c is revoked; b, offline, has not heard, and goes on writing under the old key.
	dn := draft_from(&a.node.roster, a.node.clock)
	draft_revoke(&dn, c.keys.device)
	second, ok := roster_sign(&a.keys, root, &dn, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&a.node, second))
	for x in ([]^Sim_Node{&b, &c}) {
		x.node.now += 5000
	}
	put(&b.node, home)
	// What c seals from now on, nobody takes.
	body: [24]byte
	put_u64(body[:], u64(home) << 32 | 5)
	put_u64(body[8:], 6)
	late := Cell{node_id(&c.node, home), PLACE, .Place, node_stamp(&c.node), body[:]}
	testing.expect(t, cell_seal(&c.keys, &c.node.roster, &late))
	testing.expect(t, !cell_authentic(&a.node.roster, &late))
	// When b hears, its own late writing is sealed anew, under the same identity, and is welcome.
	before := census(&b.node.store)
	testing.expect(t, node_adopt(&b.node, second))
	after := census(&b.node.store)
	testing.expect(t, after.shelf == before.shelf && after.cells == before.cells && after.bodies != before.bodies)
	scan := tree_scan(&b.node, b.node.cells, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		cell, at := cell_unkey(leaf)
		cell.body = log_bytes(&b.node.store, at.off, at.len)
		testing.expect(t, cell_authentic(&a.node.roster, &cell) && cell_open(&a.keys, &a.node.roster, &cell))
	}
	testing.expect(t, !cell_authentic(&b.node.roster, &late))
}

// Text compares what it was shown with what was sealed, byte for byte; and no piece is nobody.
@(test)
text_trusts_bytes :: proc(t: ^testing.T) {
	x, y: Text
	defer text_destroy(&x)
	defer text_destroy(&y)
	ops :: proc(s: string) -> []byte {
		w := make([dynamic]byte, context.temp_allocator)
		append(&w, 1, 0, 0)
		write_bytes(&w, transmute([]byte)s)
		return w[:]
	}
	sealed := Cell{{1 << 32, 1}, DATA, .Piece, {1, 1}, nil}
	body := make([dynamic]byte, context.temp_allocator)
	write_u64(&body, 5)
	append(&body, ..ops("cacc"))
	sealed.body = body[:]
	text_live(&x, 5, 0, ops("bcbc"))
	if text_apply(&x, &sealed) == .Rebuild {
		text_destroy(&x)
		text_apply(&x, &sealed)
	}
	text_apply(&y, &sealed)
	testing.expect_value(t, text_string(&x), text_string(&y))
	nobody := sealed
	zero := make([dynamic]byte, context.temp_allocator)
	write_u64(&zero, 0)
	append(&zero, ..ops("hello"))
	nobody.body, nobody.stamp = zero[:], {2, 2}
	z: Text
	defer text_destroy(&z)
	testing.expect_value(t, text_apply(&z, &nobody), Text_Result.Same)
}

// ---------------------------------------------------------------- the second review

@(private)
test_amend :: proc(s: ^Sim, x: ^Sim_Node, change: proc(s: ^Sim, d: ^Draft)) -> bool {
	d := draft_from(&x.node.roster, max(x.node.clock, x.node.now << 16))
	change(s, &d)
	bytes, ok := roster_sign(&x.keys, s.root, &d, context.temp_allocator)
	return ok && node_adopt(&x.node, bytes)
}

// Sets every clock right.
@(private)
sim_level :: proc(s: ^Sim) {
	for x in s.nodes {
		x.skew = 0
		x.node.now = s.now
	}
}

// A hushed relay is asked about a scope that came to be while it was hushed.
@(test)
hushed_relays_hear_of_new_scopes :: proc(t: ^testing.T) {
	state := seeded(50)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 0, 3)
	sim_link(&s, 1, 3)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	testing.expect(t, s.links[0].a.paused)
	// The relay has a scope, and a row in it, that the first has yet to hear of; which it does, from elsewhere.
	third, relay, first := s.nodes[2], s.nodes[3], s.nodes[0]
	testing.expect(t, test_amend(&s, third, proc(s: ^Sim, d: ^Draft) {
		id := draft_scope(d)
		for x in s.nodes {
			if !x.relay {
				draft_grant(d, x.keys.device, x.keys.signer, id, {.Write})
			}
		}
	}))
	body: [24]byte
	put_u64(body[:], 3 << 32 | 5)
	put_u64(body[8:], 5)
	c := Cell{node_id(&third.node, 3), PLACE, .Place, node_stamp(&third.node), body[:]}
	testing.expect(t, node_write(&third.node, {c}))
	testing.expect(t, cell_seal(&third.keys, &third.node.roster, &c))
	testing.expect(t, node_adopt(&relay.node, third.node.roster.bytes))
	store_commit(&relay.node.store, {c})
	for x in relay.node.sessions {
		x.cursor = relay.node.events.next // sent, while it was asked to hush
	}
	testing.expect(t, node_adopt(&first.node, third.node.roster.bytes))
	testing.expect(t, !s.links[0].a.paused)
	sim_settle(&s)
	testing.expect_value(t, store_range(&first.node.store, scope_lo(3), scope_hi(3)).count, 1)
}

// Nobody may be made to send what others will not take; and while clocks disagree, dialling again is enough.
@(test)
a_writer_cannot_outrun_the_clock :: proc(t: ^testing.T) {
	state := seeded(51)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	s.now += 1000
	for x in s.nodes {
		x.node.now = s.now
	}
	relay.node.now -= 50 // a little behind
	put :: proc(n: ^Node) -> bool {
		body := make([]byte, 24, context.temp_allocator)
		put_u64(body, 1 << 32 | 5)
		put_u64(body[8:], 5)
		return node_write(n, {{node_id(n, 1), PLACE, .Place, node_stamp(n), body}})
	}
	// As late a stamp as a will take.
	b.node.clock = (s.now + LEAP_MS) << 16 | 0xfffe
	testing.expect(t, put(&b.node))
	sim_link(&s, 0, 1)
	sim_settle(&s)
	testing.expect(t, put(&a.node))
	sim_cut(&s, 0)
	sim_link(&s, 0, 2)
	pass_all(&s)
	testing.expect(t, s.links[0].b.fault == .Clock || s.links[0].b.fault == .None)
	sim_cut(&s, 0)
	for x in s.nodes {
		x.node.now += 60
	}
	sim_link(&s, 0, 2)
	sim_settle(&s)
	testing.expect_value(t, census(&relay.node.store), census(&a.node.store))
	// And what is further ahead than that, nobody takes.
	far := Cell{node_id(&b.node, 1), DATA, .Value, {(s.now + 60 * 60 * 1000) << 16, 1}, nil}
	testing.expect(t, !stamp_timely(far.stamp, s.now))
}

// Whoever has lost the right to write cannot touch what was made since, whatever time they pretend it is.
@(test)
the_past_cannot_kill_the_future :: proc(t: ^testing.T) {
	row := Id{1 << 32 | 1_700_000_100, 5}
	old := Cell{row, GRAVE, .Grave, {1_700_000_099_999 << 16, 1}, nil}
	testing.expect(t, !cell_valid(&old))
	old.stamp.time = 1_700_000_100_000 << 16
	testing.expect(t, cell_valid(&old))
	piece := Cell{row, DATA, .Piece, {1, 1}, nil}
	testing.expect(t, !cell_valid(&piece))
}

// A device that first meets a newer roster as it starts holds what it has against it all the same; and what
// was written since the last checkpoint counts towards what time it is.
@(test)
starting_is_hearing :: proc(t: ^testing.T) {
	state := seeded(53)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_level(&s)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	sim_cut(&s, 1)
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		d.scopes[0].rotate = true
	}))
	s.now += 10_000
	sim_put(&s, b, 1) // has not heard
	store_sync(&b.node.store)
	clock, told := store_clock(memory_disk(&b.disk))
	testing.expect(t, told)
	testing.expect_value(t, clock, b.node.clock)
	node_destroy(&b.node)
	delete(b.roster)
	b.roster = make([]byte, len(a.node.roster.bytes))
	copy(b.roster, a.node.roster.bytes)
	sim_boot(&s, b)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	sim_check(&s)
	testing.expect_value(t, store_range(&a.node.store, KEY_MIN, KEY_MAX).count, 1)
	// Having done so once, it does not again.
	testing.expect_value(t, b.node.serial, b.node.roster.serial)
	testing.expect_value(t, b.node.serial_kept, b.node.roster.serial)
}

// Whether or not its disk can keep up, a device that hears of a revocation acts on it.
@(test)
a_failing_disk_does_not_admit_the_revoked :: proc(t: ^testing.T) {
	state := seeded(54)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	a := s.nodes[0]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	sim_put(&s, a, 1)
	a.disk.fail = true
	testing.expect(t, !test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device)
	}))
	testing.expect(t, !s.links[0].b.ready && a.node.failed)
	testing.expect_value(t, string(a.roster), string(a.node.roster.bytes)) // and will have heard when it starts again
	a.disk.fail = false
}

// A client on this machine sees what a roster makes unlawful go.
@(test)
clients_see_what_is_forgotten :: proc(t: ^testing.T) {
	state := seeded(55)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_level(&s)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	body: [24]byte
	put_u64(body[:], 2 << 32 | 5)
	put_u64(body[8:], 5)
	s.now += 1000
	b.node.now = s.now
	testing.expect(t, node_write(&b.node, {{node_id(&b.node, 2), PLACE, .Place, node_stamp(&b.node), body[:]}}))
	sim_settle(&s)
	ui := session_open(&a.node, .Open, false)
	defer session_close(ui)
	a.node.host.authenticate = proc(_: rawptr, s: ^Session, _: []byte) {
		session_accept(s, {{2, {.Read, .Write}, 0}})
	}
	hello := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&hello, .Hello)
	append(&hello, VERSION, 0)
	resize(&hello, len(hello) + 32)
	append(&hello, 0, 0)
	frame_end(&hello, at)
	testing.expect(t, session_input(ui, hello[:]))
	sim_watch(ui, 1, list_lo({2 << 32 | 5, 5}), list_hi({2 << 32 | 5, 5}), 0, {data = true})
	session_sent(ui, len(session_output(ui)))
	// b's right turns out to have ended before that.
	d := draft_from(&a.node.roster, (s.now - 500) << 16)
	draft_grant(&d, b.keys.device, b.keys.signer, 2, {.Read})
	bytes, ok := roster_sign(&a.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&a.node, bytes))
	testing.expect_value(t, store_range(&a.node.store, KEY_MIN, KEY_MAX).count, 0)
	restarted := false
	out := session_output(ui)
	r := Reader{buf = out}
	for r.pos < len(out) {
		frame := read_bytes(&r)
		f := Reader{buf = frame[1:]}
		restarted ||= Message(frame[0]) == .Synced && read_varint(&f) == 1 && Synced_Flags(read_u8(&f)).restart
	}
	testing.expect(t, restarted)
}

// Live text needs a right that stands, not one that stood; and as much may be said as may be sealed.
@(test)
live_text_needs_a_standing_right :: proc(t: ^testing.T) {
	state := seeded(56)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	row := node_id(&a.node, 2)
	l := Live{row = row, slot = DATA, piece = 7, body = {2, 1, 'x'}, stamp = node_stamp(&b.node)}
	testing.expect(t, live_seal(&b.node, keyring_scope(b.node.keys, 2), true, &l))
	again := l
	testing.expect(t, live_open(&a.node, keyring_scope(a.node.keys, 2), true, &again))
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		d.now = max(u64) >> 2 // however late it is said to have ended
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 2, {.Read})
	}))
	again = l
	testing.expect(t, !live_open(&a.node, keyring_scope(a.node.keys, 2), true, &again))

	big := Live{row = row, slot = DATA, piece = 8, body = make([]byte, MAX_LIVE_OPEN, context.temp_allocator), stamp = node_stamp(&a.node)}
	testing.expect(t, live_seal(&a.node, keyring_scope(a.node.keys, 2), true, &big) && len(big.body) <= MAX_LIVE)
}

// Damage is found in every form: rotted, zeroed, or cut short; and whatever was in it is forgotten unread.
@(test)
evacuation_finds_all_damage :: proc(t: ^testing.T) {
	for damage in 0 ..< 5 {
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		s: Store
		testing.expect(t, store_open(&s, memory_disk(&m)))
		defer store_close(&s)
		body: [SEGMENT / 128]byte
		first: int
		for i in 0 ..< 40 {
			place: [24]byte
			put_u64(place[:], 1 << 32 | 5)
			put_u64(place[8:], 5)
			put_u64(place[16:], u64(i))
			store_commit(&s, {{{1 << 32, u64(i) + 1}, PLACE, .Place, {u64(i) + 1, 1}, place[:]}, {{1 << 32, u64(i) + 1}, DATA, .Value, {u64(i) + 1, 2}, body[:]}})
			if i == 0 {
				first = len(s.buf)
			}
		}
		store_flush(&s)
		for i in 0 ..< 400 {
			store_commit(&s, {{{1 << 32, 9999}, DATA, .Value, {u64(i) + 1000, 1}, body[:]}})
			store_flush(&s)
		}
		testing.expect(t, store_tail(&s) / SEGMENT > 1)
		log := &m.log[0]
		switch damage {
		case 0:
			log[200] ~= 1
		case 1:
			for &x in log[:first] {
				x = 0
			}
		case 2:
			resize(log, first) // at the end of a record
		case 3:
			resize(log, first + 20) // in the middle of a placement
		case 4:
			for &x in log[:8] {
				x = 0xff
			}
		}
		for _ in 0 ..< 4 {
			testing.expectf(t, store_checkpoint(&s), "damage %d", damage)
		}
		held := 0
		scan := tree_scan(&s, s.cells, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&scan) {
			_, at := cell_unkey(leaf)
			testing.expectf(t, len(log_bytes(&s, at.off, at.len)) == at.len, "damage %d", damage)
			held += 1
		}
		testing.expectf(t, !s.failed && held >= (3 if damage > 1 else 79), "damage %d: %d held, failed %v", damage, held, s.failed)
		check_shelf(t, &s)
	}
}

// What a dead process wrote is there to read, and not yet there to stay.
@(test)
what_is_found_is_not_yet_kept :: proc(t: ^testing.T) {
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	one := random_cell(4, 10)
	store_commit(&s, {one})
	testing.expect(t, store_flush(&s))
	store_close(&s) // the process dies; the system still has it
	testing.expect(t, store_open(&s, memory_disk(&m)))
	testing.expect(t, store_unsynced(&s))
	testing.expect(t, store_checkpoint(&s))
	testing.expect_value(t, m.kept, memory_disk_end(&m)) // before any page said it was there
	store_close(&s)
}

// The dialler's word that all was compared counts when something was, and it said so.
@(test)
level_is_not_for_the_asking :: proc(t: ^testing.T) {
	state := seeded(57)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at_a := s.links[0].b
	testing.expect(t, at_a.settled)
	for short in ([]bool{true, false}) {
		at_a.settled = false
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Synced)
		append(&w, 0, 1)
		if !short {
			append(&w, 0, 0, 0, 0)
			for &x in at_a.watches {
				x.data = false
			}
		}
		frame_end(&w, at)
		session_input(at_a, w[:])
		testing.expect(t, !at_a.settled)
	}
}

// An acknowledgement says what it does not cover, so that a right regained finds what it was owed.
@(test)
refusals_are_not_acknowledged :: proc(t: ^testing.T) {
	state := seeded(58)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 1, 1, 64)
	defer sim_destroy(&s)
	a, phone, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_level(&s)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	// The relay hears that the phone may not write; the phone has not yet, and writes.
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		d.now = 1 << 62
		draft_revoke(d, s.nodes[1].keys.device, 1)
	}))
	out := session_output(s.links[0].a)
	copied := make([]byte, len(out), context.temp_allocator)
	copy(copied, out)
	session_sent(s.links[0].a, len(out))
	session_input(s.links[0].b, copied)
	testing.expect_value(t, relay.node.roster.serial, a.node.roster.serial)
	sim_put(&s, phone, 1)
	sim_settle(&s)
	testing.expect_value(t, store_range(&a.node.store, KEY_MIN, KEY_MAX).count, 0)
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 1, {.Write})
	}))
	sim_settle(&s)
	testing.expect_value(t, store_range(&a.node.store, KEY_MIN, KEY_MAX).count, 1)
}

// A right lost and regained, by one who was there all along, brings what was missed between.
@(test)
rights_regained_bring_what_was_missed :: proc(t: ^testing.T) {
	state := seeded(59)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	sim_link(&s, 0, 3)
	sim_link(&s, 2, 3)
	sim_link(&s, 1, 2) // and one that is dialled by the one who loses it
	sim_settle(&s)
	testing.expect(t, test_amend(&s, s.nodes[0], proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[2].keys.device, 1)
	}))
	sim_settle(&s)
	sim_put(&s, s.nodes[0], 1)
	sim_settle(&s)
	testing.expect_value(t, store_range(&s.nodes[2].node.store, KEY_MIN, KEY_MAX).count, 0)
	testing.expect(t, test_amend(&s, s.nodes[0], proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[2].keys.device, s.nodes[2].keys.signer, 1, {.Write})
	}))
	sim_settle(&s)
	sim_check(&s)
}

// Which key a late cell is sealed under again does not depend on which rosters a device happened to hear.
@(test)
resealing_is_canonical :: proc(t: ^testing.T) {
	state := seeded(60)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	rotate :: proc(s: ^Sim, d: ^Draft) {
		d.scopes[0].rotate = true
	}
	testing.expect(t, test_amend(&s, a, rotate))
	s.now += 1000
	sim_put(&s, b, 1)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	sim_cut(&s, 0)
	testing.expect(t, node_adopt(&b.node, a.node.roster.bytes))
	s.now += 1000
	a.node.now = s.now
	testing.expect(t, test_amend(&s, a, rotate))
	testing.expect(t, node_adopt(&b.node, a.node.roster.bytes)) // has heard both
	testing.expect(t, node_adopt(&c.node, a.node.roster.bytes)) // only the second
	testing.expect_value(t, census(&b.node.store), census(&c.node.store))
}

// An admin governs, and can be unmade; an owner cannot, least of all by an admin.
@(test)
admins_come_and_go :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b, c := test_keyring(), test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	defer keyring_destroy(&c)
	none: Roster
	d := draft_from(&none, 100)
	home := draft_scope(&d)
	draft_grant(&d, a.device, a.signer, home, {.Write}).owner = true
	draft_grant(&d, b.device, b.signer, home, {.Write}).admin = true
	r1 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r1)
	testing.expect(t, roster_unwrap(&a, &r1) && roster_unwrap(&b, &r1))
	testing.expect(t, a.root == root && b.root == nil)
	testing.expect(t, keyring_rules(&a, &r1) && keyring_rules(&b, &r1) && !keyring_rules(&c, &r1))

	// An admin may admit, and may rotate.
	d = draft_from(&r1, 200)
	draft_grant(&d, c.device, c.signer, home, {.Write})
	d.scopes[0].rotate = true
	bytes, ok := roster_sign(&b, nil, &d, context.temp_allocator)
	testing.expect(t, ok)
	r2, sound := roster_parse(bytes, space)
	defer roster_destroy(&r2)
	testing.expect(t, sound && r2.serial > r1.serial && roster_unwrap(&c, &r2) && roster_unwrap(&a, &r2) && roster_unwrap(&b, &r2))

	// But may make no admin, and nobody else may sign at all.
	d = draft_from(&r2, 300)
	d.members[2].admin = true
	_, ok = roster_sign(&b, nil, &d, context.temp_allocator)
	testing.expect(t, !ok)
	d = draft_from(&r2, 300)
	_, ok = roster_sign(&c, nil, &d, context.temp_allocator)
	testing.expect(t, !ok)

	// Nor leave the owner out: the charter goes with every roster, and the owner's key is in it.
	d = draft_from(&r2, 300)
	ordered_remove(&d.members, 0)
	_, ok = roster_sign(&b, nil, &d, context.temp_allocator)
	testing.expect(t, !ok) // and one who signed it regardless
	d.owners = nil
	bytes, ok = roster_sign(&b, nil, &d, context.temp_allocator)
	testing.expect(t, ok)
	_, parsed := roster_parse(bytes, space)
	testing.expect(t, !parsed)

	// The owner unmakes the admin, and no serial the admin can reach outranks that.
	testing.expect(t, roster_unwrap(&a, &r2))
	d = draft_from(&r2, 400)
	draft_revoke(&d, b.device)
	r3 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r3)
	testing.expect(t, roster_unwrap(&a, &r3) && !keyring_rules(&b, &r3))
	d = draft_from(&r2, 500)
	d.last |= 1 << TERM_SHIFT - 1
	d.last &~= 1 << COUNT_SHIFT
	bytes, ok = roster_sign(&b, nil, &d, context.temp_allocator)
	if ok {
		late, _ := roster_parse(bytes, space)
		testing.expect(t, late.serial < r3.serial)
		roster_destroy(&late)
	}

	// An admin who lacks a scope's keys cannot sign for it, rather than losing them for everyone.
	keyring_clear(&b)
	d = draft_from(&r2, 600)
	_, ok = roster_sign(&b, nil, &d, context.temp_allocator)
	testing.expect(t, !ok)
}

// Whoever offers what has been superseded is sent what superseded it, all of it.
@(test)
the_stale_are_told :: proc(t: ^testing.T) {
	state := seeded(61)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	rows: [200]Id
	old := make([]Cell, len(rows), context.temp_allocator)
	for &row, i in rows {
		row = node_id(&b.node, 1)
		old[i] = {row, DATA, .Value, node_stamp(&b.node), nil}
		testing.expect(t, cell_seal(&b.keys, &b.node.roster, &old[i]))
	}
	for row in rows {
		c := Cell{row, DATA, .Value, node_stamp(&a.node), nil}
		c.stamp.time += 1 << 20
		testing.expect(t, cell_seal(&a.keys, &a.node.roster, &c))
		store_commit(&a.node.store, {c})
	}
	at_a := s.links[0].b
	testing.expect(t, session_input(at_a, raw_cells(old)))
	testing.expect_value(t, len(at_a.tasks) - at_a.task_head, len(rows))
	for task in at_a.tasks[at_a.task_head:] {
		testing.expect(t, slice.contains(rows[:], task.row))
	}
}

// Cells that came before their row's first place go with it to everyone, whoever brought the place.
@(test)
rows_come_into_view_whole :: proc(t: ^testing.T) {
	state := seeded(62)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	row := node_id(&b.node, 1)
	place := Cell{row, PLACE, .Place, node_stamp(&b.node), body[:]}
	piece := Cell{row, DATA, .Piece, node_stamp(&b.node), nil}
	testing.expect(t, node_write(&b.node, {place}))
	testing.expect(t, cell_seal(&b.keys, &b.node.roster, &piece))
	store_commit(&a.node.store, {piece})
	sim_link(&s, 0, 2)
	sim_settle(&s)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	sim_check(&s)
	testing.expect_value(t, census(&relay.node.store).cells.count, 2)
}

// What was withheld from a peer is not acknowledged by it, along with what was not.
@(test)
what_is_withheld_is_still_owed :: proc(t: ^testing.T) {
	state := seeded(63)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 1, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	phone := s.nodes[1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at_phone := s.links[0].a
	sim_put(&s, phone, 1)
	out := session_output(at_phone)
	copied := make([]byte, len(out), context.temp_allocator)
	copy(copied, out)
	session_sent(at_phone, len(out))
	// On its way; and now the row changes, while the peer may not read it.
	kept := at_phone.grants[0]
	at_phone.grants[0].rights = {}
	scan := tree_scan(&phone.node, phone.node.cells, KEY_MIN, KEY_MAX)
	leaf, _ := tree_next(&scan)
	row := Id{leaf.key[0], leaf.key[1]}
	testing.expect(t, node_write(&phone.node, {{row, DATA, .Value, node_stamp(&phone.node), nil}}))
	_ = session_output(at_phone)
	testing.expect(t, session_input(s.links[0].b, copied))
	sim_settle(&s)
	testing.expect(t, phone.node.outbox.root != 0)
	at_phone.grants[0] = kept
	outbox_send(at_phone)
	sim_settle(&s)
	testing.expect_value(t, census(&s.nodes[0].node.store), census(&phone.node.store))
	testing.expect_value(t, phone.node.outbox.root, 0)
}

// What a device that has gone had taken charge of, and told nobody, is offered again by whoever gave it.
@(test)
the_revoked_take_nothing_with_them :: proc(t: ^testing.T) {
	state := seeded(64)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 1, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, phone := s.nodes[0], s.nodes[2]
	sim_link(&s, 2, 1)
	sim_settle(&s)
	sim_put(&s, phone, 1)
	sim_settle(&s)
	testing.expect_value(t, phone.node.outbox.root, 0)
	sim_cut(&s, 0)
	s.now += 1000
	a.node.now = s.now
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device)
	}))
	sim_link(&s, 0, 3)
	sim_link(&s, 2, 3)
	sim_settle(&s)
	testing.expect_value(t, store_range(&a.node.store, KEY_MIN, KEY_MAX).count, 1)
	testing.expect_value(t, phone.node.outbox.root, 0)
}

// ---------------------------------------------------------------- the third review

// An admin gone bad garbles the keys it wraps for the owner, and the history, under a key of its own choosing.
// The owner still holds what it had, still owns the space, and takes it back with everyone's writing.
@(test)
an_owner_outlasts_a_rogue_admin :: proc(t: ^testing.T) {
	state := seeded(70)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64) // the first owns, the second is an admin
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c := s.nodes[0], s.nodes[1], s.nodes[2]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_put(&s, a, 1)
	sim_settle(&s)

	// Nobody can be rid of an owner the plain way.
	d := draft_from(&b.node.roster, max(b.node.clock, b.node.now << 16))
	draft_revoke(&d, a.keys.device)
	d.scopes[0].rotate = true
	bytes, ok := roster_sign(&b.keys, nil, &d, context.temp_allocator)
	testing.expect(t, ok)
	fair, sound := roster_parse(bytes, s.space)
	testing.expect(t, sound)
	for g in roster_member(&fair, a.keys.device).grants {
		testing.expect(t, g.until == 0)
	}
	// Nor by hand: the first of the owner's grants is made to have ended, and its key is not wrapped.
	shorn := make([dynamic]byte, context.temp_allocator)
	append(&shorn, ..fair.bytes)
	entry := 0
	for i in 0 ..< len(shorn) - 64 {
		if string(shorn[i:][:32]) == string(a.keys.device[:]) && string(shorn[i + 32:][:32]) == string(a.keys.signer[:]) {
			entry = i // the last: the charter's comes before
		}
	}
	testing.expect(t, shorn[entry + 64] == 0 && shorn[entry + 66] == 1 && shorn[entry + 68] == 0) // no subject; scope 1; in force
	shorn[entry + 68] = 1
	lost := int(uintptr(raw_data(fair.wraps)) - uintptr(raw_data(fair.bytes)))
	remove_range(&shorn, lost, lost + 48)
	resign: ed25519.Private_Key
	testing.expect(t, ed25519.private_key_set_bytes(&resign, b.keys.seed[:]))
	ed25519.sign(&resign, shorn[:len(shorn) - 64], shorn[len(shorn) - 64:])
	_, usurped := roster_parse(shorn[:], s.space)
	testing.expect(t, !usurped)

	// So it is left its rights, and lied to about the keys.
	at := int(uintptr(raw_data(fair.wraps)) - uintptr(raw_data(fair.bytes)))
	bad := slice.clone(fair.bytes, context.temp_allocator)
	for &x in bad[at:][:48] {
		x ~= 0x55 // the owner's, for the first scope
	}
	history := int(uintptr(raw_data(fair.history)) - uintptr(raw_data(fair.bytes)))
	for &x in bad[history:][:len(fair.history)] {
		x ~= 0x55 // everyone's, of what came before
	}
	roster_destroy(&fair)
	sk: ed25519.Private_Key
	testing.expect(t, ed25519.private_key_set_bytes(&sk, b.keys.seed[:]))
	ed25519.sign(&sk, bad[:len(bad) - 64], bad[len(bad) - 64:])
	testing.expect(t, node_adopt(&b.node, bad))
	sim_settle(&s)
	testing.expect_value(t, a.node.roster.serial, b.node.roster.serial)
	testing.expect(t, a.keys.root != nil && keyring_scope(&a.keys, 1).epochs[1] == {} && keyring_scope(&a.keys, 1).epochs[0] != {})
	// Others write on, under a key the owner was never given.
	sim_put(&s, c, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&a.node.store, scope_lo(1), scope_hi(1)).count, 1)

	// What was sealed under the key it was denied is named by that key, whatever time it claims.
	denied := Cell{row = {1 << 32, 1}, slot = DATA, kind = .Value, stamp = {1, 1}}
	denied.body = make([]byte, 24, context.temp_allocator)
	put_u32(denied.body, key_id(roster_scope(&c.node.roster, 1).commits[1]))
	testing.expect(t, cell_lawful(&c.node.roster, &denied))
	denied_id := get_u32(denied.body)

	// The owner's device dies, and comes back with what it had kept.
	#reverse for l, i in s.links {
		if l.an == 0 {
			sim_cut(&s, i)
		}
	}
	store_sync(&a.node.store)
	node_destroy(&a.node)
	keyring_destroy(&a.keys)
	keyring_init(&a.keys, a.secret)
	testing.expect(t, keyring_load(&a.keys, a.kept))
	sim_boot(&s, a)
	testing.expect(t, keyring_scope(&a.keys, 1).epochs[0] != {})

	// And takes it back.
	s.now += 1000
	a.node.now = s.now
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device)
	}))
	testing.expect(t, epoch_void(roster_scope(&a.node.roster, 1), 2))
	denied.body = make([]byte, 24, context.temp_allocator)
	put_u32(denied.body, denied_id)
	testing.expect(t, !cell_lawful(&a.node.roster, &denied))
	sim_link(&s, 0, 3)
	for _ in 0 ..< 40 {
		pass_all(&s, 1)
	}
	testing.expect(t, !node_member(&b.node))
	testing.expect_value(t, store_range(&a.node.store, scope_lo(1), scope_hi(1)).count, 2)
	for x in ([]^Sim_Node{a, c, s.nodes[3]}) {
		testing.expect_value(t, census(&x.node.store), census(&a.node.store))
		scan := tree_scan(&x.node, x.node.cells, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&scan) {
			cell, where_ := cell_unkey(leaf)
			cell.body = log_bytes(&x.node.store, where_.off, where_.len)
			testing.expect(t, cell_authentic(&a.node.roster, &cell) && cell_open(&a.keys, &a.node.roster, &cell))
		}
	}
	// No serial the admin can reach outranks that, and nobody may share a signer, or an owner's.
	testing.expect(t, a.node.roster.term > 1)
}

// Nobody in a roster is two, and no owner is another.
@(test)
members_are_who_they_are :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b, c := test_keyring(), test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	defer keyring_destroy(&c)
	for way in 0 ..< 4 {
		none: Roster
		d := draft_from(&none, 100)
		home := draft_scope(&d)
		draft_grant(&d, a.device, a.signer, home, {.Write}).owner = true
		draft_grant(&d, b.device, b.signer, home, {.Write}).admin = true
		r1 := test_publish(t, &a, root, space, &d)
		defer roster_destroy(&r1)
		testing.expect(t, roster_unwrap(&b, &r1))
		d = draft_from(&r1, 200)
		switch way {
		case 1:
			draft_grant(&d, c.device, b.signer, home, {.Write}) // a stranger who signs as an admin
		case 2:
			d.members[0].signer = c.signer // an owner who signs as a stranger
		case 3:
			d.members[0].device = c.device // a stranger who signs as an owner
		}
		bytes, ok := roster_sign(&b, nil, &d, context.temp_allocator)
		r2, sound := roster_parse(bytes, space)
		testing.expectf(t, (ok && sound) == (way == 0), "way %d", way)
		if sound {
			roster_destroy(&r2)
		}
	}
}

// A store that was held against a later roster than the one found at the start loses nothing by it.
@(test)
an_older_roster_undoes_nothing :: proc(t: ^testing.T) {
	state := seeded(72)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a := s.nodes[0]
	sim_put(&s, a, 1)
	older: []byte
	defer delete(older)
	for i in 0 ..< 2 {
		s.now += 1000
		a.node.now = s.now
		testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
			d.scopes[0].rotate = true
		}))
		if i == 0 {
			older = slice.clone(a.node.roster.bytes)
		}
	}
	newer := slice.clone(a.node.roster.bytes)
	defer delete(newer)
	s.now += 1000
	sim_put(&s, a, 2)
	testing.expect(t, store_checkpoint(&a.node.store))
	want := census(&a.node.store)
	node_destroy(&a.node)
	delete(a.roster)
	delete(a.roster_old)
	a.roster_old = nil
	a.roster = slice.clone(older)
	sim_boot(&s, a)
	testing.expect_value(t, census(&a.node.store), want)
	testing.expect(t, node_adopt(&a.node, newer))
	testing.expect_value(t, census(&a.node.store), want)
}

// A forgery costs whoever sends it an answer to nothing.
@(test)
forgeries_are_not_answered :: proc(t: ^testing.T) {
	state := seeded(73)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 0, 64) // the third only reads scope 2
	defer sim_destroy(&s)
	sim_level(&s)
	a := s.nodes[0]
	sim_link(&s, 2, 0)
	sim_settle(&s)
	rows: [2]Id
	body: [24]byte
	put_u64(body[:], 2 << 32 | 5)
	put_u64(body[8:], 5)
	for &row in rows {
		row = node_id(&a.node, 2)
		testing.expect(t, node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), body[:]}, {row, DATA, .Value, node_stamp(&a.node), nil}}))
	}
	sim_settle(&s)
	at_a := s.links[0].b
	forged := make([]Cell, 200, context.temp_allocator)
	zeroes := make([]byte, 80, context.temp_allocator) // the first member's, under the right key, so far
	put_u32(zeroes[1:], key_id(roster_scope(&a.node.roster, 2).commits[0]))
	for &c, i in forged {
		c = {rows[i % 2], DATA, .Value, {row_born(rows[i % 2]) + u64(i), 1}, zeroes}
	}
	testing.expect(t, session_input(at_a, raw_cells(forged)))
	testing.expect_value(t, len(at_a.tasks) - at_a.task_head, 0)
	testing.expect(t, len(at_a.refused) > 0)
}

// A row is as young as all its maker has heard, so that no right the maker knows to have ended can reach it.
@(test)
rows_are_younger_than_what_ended :: proc(t: ^testing.T) {
	state := seeded(74)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	b.node.now -= 5 * 60 * 1000
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 2, {.Read})
	}))
	ended: u64
	for g in roster_member(&a.node.roster, b.keys.device).grants {
		ended = max(ended, g.until)
	}
	testing.expect(t, node_adopt(&b.node, a.node.roster.bytes))
	row := node_id(&b.node, 1)
	testing.expect(t, row_born(row) > ended && stamp_timely(node_stamp(&b.node), s.now))
}

// Who says they hold a later roster must show it.
@(test)
promised_rosters_are_shown :: proc(t: ^testing.T) {
	state := seeded(75)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	a := s.nodes[0]
	p := session_open(&a.node, .Peer, false, s.nodes[1].keys.device)
	defer session_close(p)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Hello)
	append(&w, VERSION, 1)
	append(&w, ..a.node.space[:])
	write_varint(&w, max(u64))
	write_varint(&w, 0)
	frame_end(&w, at)
	at = frame_begin(&w, .Roster)
	append(&w, "zsp-r1")
	append(&w, ..a.node.space[:])
	append(&w, 0, 0)
	frame_end(&w, at)
	session_input(p, w[:])
	testing.expect(t, !p.ready && p.fault == .Malformed)
}

// However fast rosters come, a window is settled by answers to the last asking; and what changed nothing for a
// peer asks nothing of it.
@(test)
asking_afresh_is_counted :: proc(t: ^testing.T) {
	state := seeded(76)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 2, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, phone, relay := s.nodes[0], s.nodes[1], s.nodes[3]
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo({1 << 32 | 5, 5}), list_hi({1 << 32 | 5, 5}), 50, {data = true, live = true})
	empty :: proc(s: ^Sim, d: ^Draft) {
		draft_scope(d)
	}
	for _ in 0 ..< 2 {
		testing.expect(t, test_amend(&s, a, empty))
		testing.expect(t, node_adopt(&phone.node, a.node.roster.bytes))
	}
	waiting := 0
	for it in phone.node.interests {
		waiting += it.waiting
	}
	owed := 0
	for x in phone.node.sessions {
		owed += len(x.owed)
	}
	testing.expect(t, waiting == 1 && owed == 1)
	sim_settle(&s)
	for it in phone.node.interests {
		testing.expect_value(t, it.waiting, 0)
	}
	// Nothing of the relay's interests is said again for a scope that has nothing to do with them.
	for x in relay.node.sessions {
		session_sent(x, len(session_output(x)))
	}
	before := relay.node.next_watch
	testing.expect(t, test_amend(&s, a, empty))
	testing.expect(t, node_adopt(&relay.node, a.node.roster.bytes))
	for x in relay.node.sessions {
		out := session_output(x)
		r := Reader{buf = out}
		for r.pos < len(out) {
			testing.expect(t, Message(read_bytes(&r)[0]) != .Watch)
		}
	}
	testing.expect_value(t, relay.node.next_watch, before)
}

// Who never could write somewhere offers nothing of it again.
@(test)
readers_offer_nothing :: proc(t: ^testing.T) {
	state := seeded(77)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 1, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, phone := s.nodes[0], s.nodes[2]
	body: [24]byte
	put_u64(body[:], 2 << 32 | 5)
	put_u64(body[8:], 5)
	testing.expect(t, node_write(&a.node, {{node_id(&a.node, 2), PLACE, .Place, node_stamp(&a.node), body[:]}}))
	sim_link(&s, 2, 0)
	sim_settle(&s)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, scope_lo(2), scope_hi(2), 0, {data = true})
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 1)
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 2, {.Read})
	}))
	testing.expect(t, node_adopt(&phone.node, a.node.roster.bytes))
	testing.expect_value(t, phone.node.outbox.root, 0)
}

// Two admins draw up rosters at once, each with a key for the same epoch and a scope of the same number. All
// agree which it is, whatever was in flight, and nothing is left that cannot be read.
@(test)
forks_heal :: proc(t: ^testing.T) {
	state := seeded(78)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	both :: proc(s: ^Sim, d: ^Draft) {
		d.scopes[0].rotate = true
		id, shown := draft_scope(d), draft_scope(d, {.Signed})
		for x in s.nodes {
			if !x.relay {
				draft_grant(d, x.keys.device, x.keys.signer, id, {.Write})
				draft_grant(d, x.keys.device, x.keys.signer, shown, {.Write, .Vouch})
			}
		}
	}
	s.now += 1000
	a.node.now, b.node.now = s.now, s.now
	testing.expect(t, test_amend(&s, a, both))
	d := draft_from(&b.node.roster, max(b.node.clock, b.node.now << 16))
	both(&s, &d)
	bytes, ok := roster_sign(&b.keys, nil, &d, context.temp_allocator)
	testing.expect(t, ok && node_adopt(&b.node, bytes))
	testing.expect(t, node_adopt(&c.node, bytes) && a.node.roster.serial != b.node.roster.serial)
	s.now += 1000
	for x in ([]^Sim_Node{a, b, c}) {
		sim_put(&s, x, 1)
		body: [24]byte
		put_u64(body[:], 3 << 32 | 5)
		put_u64(body[8:], 5)
		testing.expect(t, node_write(&x.node, {{node_id(&x.node, 3), PLACE, .Place, node_stamp(&x.node), body[:]}}))
		put_u64(body[:], 4 << 32 | 5)
		testing.expect(t, node_write(&x.node, {{node_id(&x.node, 4), PLACE, .Place, node_stamp(&x.node), body[:]}}, transmute([]byte)string("zoe")))
	}
	// The relay has the one, and the other's writing is on its way to it already.
	winner := a if a.node.roster.serial > b.node.roster.serial else b
	testing.expect(t, node_adopt(&relay.node, winner.node.roster.bytes))
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)
	sim_check(&s)
	testing.expect_value(t, store_range(&a.node.store, scope_lo(1), scope_hi(1)).count, 3)
	testing.expect_value(t, store_range(&a.node.store, scope_lo(3), scope_hi(3)).count, 3)
	// Whose name it was written in, it is in still.
	for x in ([]^Sim_Node{a, b, c}) {
		said: [3]bool
		scan := tree_scan(&x.node, x.node.cells, scope_lo(4), scope_hi(4))
		for leaf in tree_next(&scan) {
			cell, at := cell_unkey(leaf)
			cell.body = log_bytes(&x.node.store, at.off, at.len)
			by: By
			testing.expect(t, cell_open(&x.keys, &x.node.roster, &cell, &by))
			device, subject, vouched, known := cell_author(&x.node.roster, &cell, by)
			testing.expect(t, known && vouched && string(subject) == "zoe")
			for y, i in ([]^Sim_Node{a, b, c}) {
				said[i] ||= y.keys.device == device
			}
		}
		testing.expect(t, said[0] && said[1] && said[2])
	}
}

// What came from a peer does not keep the phone in debt to it.
@(test)
echoes_are_not_owed :: proc(t: ^testing.T) {
	state := seeded(79)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 1, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, phone := s.nodes[0], s.nodes[1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	sim_put(&s, phone, 1)
	at_phone, at_a := s.links[0].a, s.links[0].b
	carry :: proc(from, to: ^Session) {
		out := session_output(from)
		copied := make([]byte, len(out), context.temp_allocator)
		copy(copied, out)
		session_sent(from, len(out))
		session_input(to, copied)
	}
	carry(at_phone, at_a)
	node_sync(&a.node)
	out := session_output(at_a) // the acknowledgement
	ack := make([]byte, len(out), context.temp_allocator)
	copy(ack, out)
	session_sent(at_a, len(out))
	// Something of that very row comes from there first.
	scan := tree_scan(&phone.node, phone.node.cells, KEY_MIN, KEY_MAX)
	leaf, _ := tree_next(&scan)
	c := Cell{{leaf.key[0], leaf.key[1]}, DATA, .Value, node_stamp(&a.node), nil}
	testing.expect(t, cell_seal(&a.keys, &a.node.roster, &c))
	testing.expect(t, session_input(at_phone, raw_cells({c})))
	at_a.seq_out = max(at_a.seq_out, 1) // as it would be, had it sent that itself, for the phone acknowledges it
	testing.expect(t, session_input(at_phone, ack))
	sim_settle(&s)
	testing.expect_value(t, phone.node.outbox.root, 0)
}

// ---------------------------------------------------------------- the bug hunt

// An admin gone bad cannot take the keys others have learnt with an ephemeral key no wrap can be made under: such a
// roster is none, and a wrap that cannot be made, like one that does not open, takes nothing away.
@(test)
a_garbled_ephemeral_takes_no_keys :: proc(t: ^testing.T) {
	state := seeded(83)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	owner, admin := s.nodes[0], s.nodes[1]
	held := keyring_scope(&owner.keys, 1).epochs[0]
	d := draft_from(&admin.node.roster, max(admin.node.clock, admin.node.now << 16))
	bytes, ok := roster_sign(&admin.keys, nil, &d, context.temp_allocator)
	r, sound := roster_parse(bytes, s.space)
	testing.expect(t, ok && sound)
	defer roster_destroy(&r)
	at := int(uintptr(raw_data(r.wraps)) - uintptr(raw_data(r.bytes))) - 32
	testing.expect(t, r.eph == (^Key32)(&bytes[at])^)
	p_plus_1: Key32 // which is 1, and the top bit is no part of it either
	p_plus_1[0] = 0xee
	slice.fill(p_plus_1[1:], 0xff)
	for low in ([]Key32{{}, {0 = 1}, p_plus_1}) {
		evil := slice.clone(bytes, context.temp_allocator)
		(^Key32)(&evil[at])^ = low
		testing.expect(t, !node_adopt(&owner.node, resign(evil, admin.keys.seed)))
		testing.expect(t, !node_adopt(&s.nodes[1].node, evil))
		mine := keyring_scope(&owner.keys, 1)
		testing.expect(t, mine != nil && mine.epochs[0] == held)
	}
	// However it comes to be unwrapped, what was learnt stays.
	k: Keyring
	keyring_init(&k, owner.secret)
	defer keyring_destroy(&k)
	testing.expect(t, roster_unwrap(&k, &r) && keyring_scope(&k, 1).epochs[0] == held)
	r.eph = {}
	testing.expect(t, roster_unwrap(&k, &r))
	mine := keyring_scope(&k, 1)
	testing.expect(t, mine != nil && mine.epochs[0] == held)
}

// A bundle is written when the last of what it names was, for what it names it kills: whoever may no longer write
// cannot, by naming first something from before, kill what others wrote since. Nor is a bundle whose it says if
// what it holds was written after its author could vouch for that.
@(test)
a_bundle_names_nothing_later_than_its_right :: proc(t: ^testing.T) {
	state := seeded(84)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, c := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_settle(&s)
	at_a := s.links[0].a // what c sends, a hears here
	regrant :: proc(s: ^Sim, rights: Rights) -> bool {
		d := draft_from(&s.nodes[0].node.roster, max(s.nodes[0].node.clock, s.now << 16))
		draft_grant(&d, s.nodes[2].keys.device, s.nodes[2].keys.signer, 2, rights)
		bytes, ok := roster_sign(&s.nodes[0].keys, s.root, &d, context.temp_allocator)
		return ok && node_adopt(&s.nodes[0].node, bytes) && node_adopt(&s.nodes[2].node, bytes)
	}
	later :: proc(s: ^Sim) {
		s.now += 1000
		sim_level(s)
	}
	piece :: proc(n: ^Node, text: ^Text, at: int, s: string, fresh: u64) -> Cell {
		text_insert(text, at, transmute([]byte)s, fresh)
		stamp := node_stamp(n)
		body, _ := text_close(text, stamp)
		return {slot = DATA, kind = .Piece, stamp = stamp, body = body}
	}
	testing.expect(t, regrant(&s, {.Write, .Vouch}))
	could, _ := roster_parse(c.node.roster.bytes, s.space) // as c may say it still can: its node would not
	defer roster_destroy(&could)
	later(&s)
	text: Text
	defer text_destroy(&text)
	row := node_id(&a.node, 2)
	place: [24]byte
	tag := list_tag(keyring_scope(&a.keys, 2), "docs")
	put_u64(place[:], tag[0])
	put_u64(place[8:], tag[1])
	first := piece(&a.node, &text, 0, "Hello", 1)
	first.row = row
	testing.expect(t, node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), place[:]}, first}))
	later(&s)
	testing.expect(t, regrant(&s, {.Read}))
	later(&s)
	since := piece(&a.node, &text, 5, " world", 2)
	since.row = row
	testing.expect(t, node_write(&a.node, {since}))
	sim_settle(&s)

	// c may only read, and kills what a wrote since with a bundle that first names something from before.
	names := make([dynamic]byte, context.temp_allocator)
	write_u32(&names, 2)
	write_stamp(&names, {row_born(row), 1})
	write_stamp(&names, since.stamp)
	evil := Cell{row, DATA, .Bundle, node_stamp(&c.node), names[:]}
	testing.expect(t, cell_valid(&evil) && cell_seal(&c.keys, &could, &evil, 0, transmute([]byte)string("ceo")))
	testing.expect(t, !cell_lawful(&a.node.roster, &evil))
	testing.expect(t, session_input(at_a, raw_cells({evil})))
	_, kept := store_cell(&a.node.store, row, DATA, .Piece, since.stamp)
	_, taken := store_cell(&a.node.store, row, DATA, .Bundle, evil.stamp)
	testing.expect(t, kept && !taken)
	// A bundle stamped after c's Write right ended is rejected by both cell_seal and cell_lawful.
	trimmed := Cell{row, DATA, .Bundle, evil.stamp, names[:]}
	testing.expect(t, !cell_seal(&c.keys, &c.node.roster, &trimmed))
	testing.expect(t, !cell_lawful(&a.node.roster, &evil))

	// c may write and vouch again, then only write; and holds in a bundle, under an early name, what it wrote since.
	later(&s)
	testing.expect(t, regrant(&s, {.Write, .Vouch}))
	later(&s)
	testing.expect(t, regrant(&s, {.Write}))
	later(&s)
	vouched_until: u64
	for g in roster_member(&a.node.roster, c.keys.device).grants {
		if .Vouch in g.rights {
			vouched_until = max(vouched_until, g.until)
		}
	}
	held := make([dynamic]byte, context.temp_allocator)
	write_u32(&held, 1)
	write_stamp(&held, {row_born(row), 2})
	write_stamp(&held, node_stamp(&c.node))
	write_u64(&held, 77)
	ops := make([dynamic]byte, context.temp_allocator)
	append(&ops, 1, 0, 0)
	write_bytes(&ops, transmute([]byte)string("forged"))
	write_bytes(&held, ops[:])
	forged := Cell{row, DATA, .Bundle, node_stamp(&c.node), held[:]}
	testing.expect(t, !bundle_body_valid(forged.body))
	testing.expect(t, cell_valid(&forged) && cell_seal(&c.keys, &c.node.roster, &forged, 0, transmute([]byte)string("ceo")))
	testing.expect(t, cell_authentic(&a.node.roster, &forged))
	by: By
	// It may write, but what it holds does not match its clear prefix (and is later than all it names):
	// bundle_body_valid rejects it on open, and text_apply / text_bundle ignore it.
	testing.expect(t, cell_open(&a.keys, &a.node.roster, &forged, &by))
	testing.expect(t, !bundle_body_valid(forged.body))
	nothing: Text
	defer text_destroy(&nothing)
	testing.expect_value(t, text_apply(&nothing, &forged), Text_Result.Same)
	again := text_bundle({forged})
	defer delete(again.body)
	testing.expect_value(t, len(again.body), clear_size(.Bundle, again.body))
	// With .Vouch revoked, even an early-stamped bundle is NOT attributed to "ceo" (falls back to c's own subject).
	honest := make([dynamic]byte, context.temp_allocator)
	write_u32(&honest, 1)
	early := Stamp{vouched_until, 3}
	write_stamp(&honest, early)
	write_stamp(&honest, early)
	write_u64(&honest, 78)
	write_bytes(&honest, ops[:])
	early_one := Cell{row, DATA, .Bundle, node_stamp(&c.node), honest[:]}
	testing.expect(t, bundle_body_valid(early_one.body))
	testing.expect(t, cell_valid(&early_one) && cell_seal(&c.keys, &c.node.roster, &early_one, 0, transmute([]byte)string("ceo")))
	testing.expect(t, cell_open(&a.keys, &a.node.roster, &early_one, &by))
	_, subject, vouched, known := cell_author(&a.node.roster, &early_one, by)
	testing.expect(t, known && !vouched && string(subject) == string(roster_member(&a.node.roster, c.keys.device).subject))
	// Re-granting .Vouch restores attribution to "ceo".
	later(&s)
	testing.expect(t, regrant(&s, {.Write, .Vouch}))
	_, subject, vouched, known = cell_author(&a.node.roster, &early_one, by)
	testing.expect(t, known && vouched && string(subject) == "ceo")
}

// What a peer says it holds of a row is made no larger than a little more than what it says.
@(test)
wants_cost_little :: proc(t: ^testing.T) {
	state := seeded(86)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Want)
	write_u8(&w, 0)
	write_varint(&w, 1)
	write_u64(&w, 1 << 32)
	write_u64(&w, 1)
	write_varint(&w, 200_000) // as many as there are bytes, not as many as there is room for
	resize(&w, len(w) + 200_000)
	frame_end(&w, at)
	l := Largest{backing = context.temp_allocator}
	{
		context.temp_allocator = largest_allocator(&l)
		_ = session_input(s.links[0].a, w[:])
	}
	testing.expectf(t, l.most <= 2 * len(w), "made %d bytes at once of a frame of %d", l.most, len(w))
}

// A relay that starts again with its cells held against a roster it no longer has drops what is in no scope there is:
// and keeps what is in one, however soon the rosters after it say so, for a scope that is there is never gone.
@(test)
a_scope_that_is_there_is_never_gone :: proc(t: ^testing.T) {
	root, space := test_root()
	admin, bob := test_keyring(), test_keyring()
	defer keyring_destroy(&admin)
	defer keyring_destroy(&bob)
	now := u64(1_700_000_000_000)
	none: Roster
	d := draft_from(&none, now << 16)
	one := draft_scope(&d)
	m := draft_grant(&d, admin.device, admin.signer, one, {.Write})
	m.owner = true
	draft_grant(&d, bob.device, bob.signer, one, {.Write})
	r1, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	w_disk: Memory_Disk
	defer memory_disk_destroy(&w_disk)
	writer: Node
	testing.expect(t, node_init(&writer, memory_disk(&w_disk), space, &admin, true))
	defer node_destroy(&writer)
	writer.now = now
	testing.expect(t, node_adopt(&writer, r1))
	d = draft_from(&writer.roster, (now + 1000) << 16)
	draft_revoke(&d, bob.device, one) // a sweep, a job where storage may answer "not yet"
	r2, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	testing.expect(t, node_adopt(&writer, r2))
	d = draft_from(&writer.roster, (now + 2000) << 16)
	two := draft_scope(&d)
	r3, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	testing.expect(t, node_adopt(&writer, r3))
	writer.now = now + 3000
	for scope in ([]Scope{one, two}) {
		row := node_id(&writer, scope)
		place: [24]byte
		put_u64(place[:], u64(scope) << 32 | 1)
		put_u64(place[8:], 1)
		testing.expect(t, node_write(&writer, {{row, PLACE, .Place, node_stamp(&writer), place[:]}}))
	}
	relay_disk: Memory_Disk
	defer memory_disk_destroy(&relay_disk)
	lazy :: proc(m: ^Memory_Disk) -> Disk {
		d := memory_disk(m)
		d.missed = proc(_: rawptr) -> int {return 0}
		return d
	}
	in_two :: proc(n: ^Node, scope: Scope) -> int {
		return store_range(&n.store, scope_lo(scope), scope_hi(scope)).count
	}
	{
		relay: Node
		testing.expect(t, node_init(&relay, lazy(&relay_disk), space, nil, true))
		defer node_destroy(&relay)
		relay.now = writer.now
		testing.expect(t, node_adopt(&relay, r1))
		for node_retry(&relay) {}
		testing.expect(t, store_checkpoint(&relay.store))
		held, _ := roster_claims(r1, space)
		testing.expect(t, node_adopt(&relay, r2) && node_adopt(&relay, r3) && relay.serial == held) // its sweep is yet to be done
		accept :: proc(_: rawptr, s: ^Session, _: []byte) {session_accept(s)}
		writer.host.authenticate, relay.host.authenticate = accept, accept
		sw := session_open(&writer, .Peer, true, {0 = 9}, nil, true) // a relay, as dialled
		sr := session_open(&relay, .Peer, false, admin.device)
		for _ in 0 ..< 50 {
			out := session_output(sw)
			testing.expect(t, session_input(sr, out))
			session_sent(sw, len(out))
			back := session_output(sr)
			testing.expect(t, session_input(sw, back))
			session_sent(sr, len(back))
			if len(out) == 0 && len(back) == 0 {
				break
			}
		}
		testing.expect(t, store_checkpoint(&relay.store))
		testing.expect_value(t, in_two(&relay, two), 1)
		session_close(sw)
	}
	relay: Node
	testing.expect(t, node_init(&relay, lazy(&relay_disk), space, nil, true))
	defer node_destroy(&relay)
	relay.now = writer.now
	testing.expect(t, node_resume(&relay, r2, r3))
	for node_retry(&relay) {}
	testing.expect_value(t, in_two(&relay, two), 1)
}

// A scope of a roster that lost to another drawn up at once is gone, and what was held in it: but a scope of that number
// the roster after it makes is a scope as any other, though the sweep of the one that went was not done when it came.
// What was written in it is kept, and what was written in the one that went is not.
@(test)
a_scope_made_again_is_not_the_one_that_went :: proc(t: ^testing.T) {
	root, space := test_root()
	admin := test_keyring()
	defer keyring_destroy(&admin)
	now := u64(1_700_000_000_000)
	none: Roster
	d := draft_from(&none, now << 16)
	one := draft_scope(&d)
	m := draft_grant(&d, admin.device, admin.signer, one, {.Write})
	m.owner = true
	r1, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	w_disk: Memory_Disk
	defer memory_disk_destroy(&w_disk)
	writer: Node
	testing.expect(t, node_init(&writer, memory_disk(&w_disk), space, &admin, true))
	defer node_destroy(&writer)
	writer.now = now
	testing.expect(t, node_adopt(&writer, r1))
	// Two drawn up at once from the first: one with a second scope, and the other, which wins, without.
	d = draft_from(&writer.roster, (now + 1000) << 16)
	testing.expect_value(t, draft_scope(&d), 2)
	lost, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	won: []byte
	for {
		d = draft_from(&writer.roster, (now + 1000) << 16)
		d.scopes[0].rotate = true
		won, _ = roster_sign(&admin, root, &d, context.temp_allocator)
		a, _ := roster_claims(lost, space)
		b, _ := roster_claims(won, space)
		if b > a {
			break
		}
	}
	place :: proc(n: ^Node, scope: Scope) -> Id {
		row := node_id(n, scope)
		body: [24]byte
		put_u64(body[:], u64(scope) << 32 | 1)
		put_u64(body[8:], 1)
		assert(node_write(n, {{row, PLACE, .Place, node_stamp(n), body[:]}}))
		return row
	}
	testing.expect(t, node_adopt(&writer, lost))
	writer.now = now + 2000
	gone := place(&writer, 2)
	// And one made at the first moment there is, as a row born then may be.
	first := Id{2 << 32, 0x12345}
	{
		body: [24]byte
		put_u64(body[:], 2 << 32 | 1)
		put_u64(body[8:], 1)
		testing.expect(t, node_write(&writer, {{first, PLACE, .Place, {time = 0, salt = 42}, body[:]}}))
	}
	relay_disk: Memory_Disk
	defer memory_disk_destroy(&relay_disk)
	lazy := memory_disk(&relay_disk)
	lazy.missed = proc(_: rawptr) -> int {return 0}
	relay: Node
	testing.expect(t, node_init(&relay, lazy, space, nil, true))
	defer node_destroy(&relay)
	relay.now = writer.now
	testing.expect(t, node_adopt(&relay, r1))
	for node_retry(&relay) {}
	testing.expect(t, node_adopt(&relay, lost))
	for node_retry(&relay) {}
	accept :: proc(_: rawptr, s: ^Session, _: []byte) {session_accept(s)}
	writer.host.authenticate, relay.host.authenticate = accept, accept
	sync :: proc(t: ^testing.T, writer, relay: ^Node, admin: Key32) {
		sw := session_open(writer, .Peer, true, {0 = 9}, nil, true) // a relay, as dialled
		sr := session_open(relay, .Peer, false, admin)
		for _ in 0 ..< 50 {
			out := session_output(sw)
			testing.expect(t, session_input(sr, out))
			session_sent(sw, len(out))
			back := session_output(sr)
			testing.expect(t, session_input(sw, back))
			session_sent(sr, len(back))
			if len(out) == 0 && len(back) == 0 {
				break
			}
		}
		session_close(sw)
		session_close(sr)
	}
	sync(t, &writer, &relay, admin.device)
	testing.expect(t, row_places(&relay.store, gone).count > 0 && row_places(&relay.store, first).count > 0)
	// The one that won comes, and with it the sweep of the scope that went, a job; and before it is done, the roster
	// after it, which makes a second scope again.
	testing.expect(t, node_adopt(&writer, won))
	d = draft_from(&writer.roster, (now + 3000) << 16)
	testing.expect_value(t, draft_scope(&d), 2)
	r3, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	testing.expect(t, node_adopt(&writer, r3))
	writer.now = now + 4000
	kept := place(&writer, 2)
	testing.expect(t, node_adopt(&relay, won) && len(relay.sweep.plans) > 0)
	testing.expect(t, node_adopt(&relay, r3) && len(relay.sweep.plans) > 0)
	sync(t, &writer, &relay, admin.device)
	testing.expect(t, row_places(&relay.store, kept).count > 0)
	for node_retry(&relay) {}
	testing.expect(t, len(relay.sweep.plans) == 0)
	testing.expect(t, row_places(&relay.store, kept).count > 0)
	testing.expect_value(t, row_places(&relay.store, gone).count, 0)
	testing.expect_value(t, row_places(&relay.store, first).count, 0)
	testing.expect_value(t, store_range(&relay.store, scope_lo(2), scope_hi(2)).count, 1)
}

// What a relay holds that it had not yet said it held against any roster, as while its first sweep was a job, or
// before its log was first written down, is looked at as what was held against a roster not there to compare with:
// so what is in a scope the roster it starts again with has not is dropped, though nothing it compares with says so.
@(test)
what_was_held_against_no_roster_is_looked_at :: proc(t: ^testing.T) {
	root, space := test_root()
	admin := test_keyring()
	defer keyring_destroy(&admin)
	now := u64(1_700_000_000_000)
	none: Roster
	d := draft_from(&none, now << 16)
	one := draft_scope(&d)
	m := draft_grant(&d, admin.device, admin.signer, one, {.Write})
	m.owner = true
	r0, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	w_disk: Memory_Disk
	defer memory_disk_destroy(&w_disk)
	writer: Node
	testing.expect(t, node_init(&writer, memory_disk(&w_disk), space, &admin, true))
	defer node_destroy(&writer)
	writer.now = now
	testing.expect(t, node_adopt(&writer, r0))
	accept :: proc(_: rawptr, s: ^Session, _: []byte) {session_accept(s)}
	writer.host.authenticate = accept
	for trigger in 0 ..< 2 {
		// Two drawn up at once: one with a second scope, with the first's key renewed in the first round, so that the
		// relay's first sweep is a job; and one that wins, without it. Then one after that.
		d = draft_from(&writer.roster, (now + 1000 + 10_000 * u64(trigger)) << 16)
		d.scopes[0].rotate = trigger == 0
		testing.expect_value(t, draft_scope(&d), Scope(2))
		lost, _ := roster_sign(&admin, root, &d, context.temp_allocator)
		won: []byte
		for {
			d = draft_from(&writer.roster, (now + 1000 + 10_000 * u64(trigger)) << 16)
			d.scopes[0].rotate = true
			won, _ = roster_sign(&admin, root, &d, context.temp_allocator)
			a, _ := roster_claims(lost, space)
			b, _ := roster_claims(won, space)
			if b > a {
				break
			}
		}
		parsed, _ := roster_parse(won, space)
		d = draft_from(&parsed, (now + 2000 + 10_000 * u64(trigger)) << 16)
		after, _ := roster_sign(&admin, root, &d, context.temp_allocator)
		roster_destroy(&parsed)
		// What the writer writes in the second scope, as the one that lost has it.
		w2_disk: Memory_Disk
		defer memory_disk_destroy(&w2_disk)
		w2: Node
		testing.expect(t, node_init(&w2, memory_disk(&w2_disk), space, &admin, true))
		defer node_destroy(&w2)
		w2.host.authenticate = accept
		w2.now = writer.now
		testing.expect(t, node_adopt(&w2, writer.roster.bytes) && node_adopt(&w2, lost))
		w2.now += 3000
		row := node_id(&w2, 2)
		body: [24]byte
		put_u64(body[:], 2 << 32 | 1)
		put_u64(body[8:], 1)
		testing.expect(t, node_write(&w2, {{row, PLACE, .Place, node_stamp(&w2), body[:]}}))
		relay_disk: Memory_Disk
		defer memory_disk_destroy(&relay_disk)
		lazy := memory_disk(&relay_disk)
		lazy.missed = proc(_: rawptr) -> int {return 0}
		{
			relay: Node
			testing.expect(t, node_init(&relay, lazy, space, nil, true))
			defer node_destroy(&relay)
			relay.host.authenticate = accept
			relay.now = w2.now
			for node_retry(&relay) {}
			testing.expect(t, node_adopt(&relay, lost))
			testing.expect(t, trigger == 1 || relay.serial == 0) // its first sweep is yet to be done
			sw := session_open(&w2, .Peer, true, {0 = 9}, nil, true)
			sr := session_open(&relay, .Peer, false, admin.device)
			for _ in 0 ..< 50 {
				out := session_output(sw)
				testing.expect(t, session_input(sr, out))
				session_sent(sw, len(out))
				back := session_output(sr)
				testing.expect(t, session_input(sw, back))
				session_sent(sr, len(back))
				if len(out) == 0 && len(back) == 0 {
					break
				}
			}
			session_close(sw)
			session_close(sr)
			testing.expect(t, row_places(&relay.store, row).count > 0)
			if trigger == 0 {
				testing.expect(t, store_checkpoint(&relay.store)) // held against no roster, it says
				testing.expect(t, node_adopt(&relay, won) && node_adopt(&relay, after))
			} else {
				testing.expect(t, store_sync(&relay.store)) // in its log alone
			}
		}
		relay: Node
		testing.expect(t, node_init(&relay, lazy, space, nil, true))
		defer node_destroy(&relay)
		relay.now = w2.now
		if trigger == 0 {
			for node_retry(&relay) {}
		}
		testing.expect_value(t, relay.serial, 0)
		testing.expect(t, node_resume(&relay, won, after)) // in the second round, as its log is still to be read again
		for node_retry(&relay) {}
		serial, _ := roster_claims(after, space)
		testing.expect_value(t, relay.serial, serial)
		testing.expectf(t, row_places(&relay.store, row).count == 0, "round %d: what is in a scope there is not was kept", trigger)
		testing.expect_value(t, store_range(&relay.store, scope_lo(2), scope_hi(2)).count, 0)
	}
}

// Of two rosters drawn up at once, what was sealed under a key only the one that lost had is dropped wherever it was
// held, by a node that sweeps as it takes a roster as by one whose sweep is a job: that made at the first moment there
// is too.
@(test)
the_first_moment_is_swept_too :: proc(t: ^testing.T) {
	root, space := test_root()
	admin := test_keyring()
	defer keyring_destroy(&admin)
	now := u64(1_700_000_000_000)
	none: Roster
	d := draft_from(&none, now << 16)
	one := draft_scope(&d)
	m := draft_grant(&d, admin.device, admin.signer, one, {.Write})
	m.owner = true
	r1, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	w_disk: Memory_Disk
	defer memory_disk_destroy(&w_disk)
	writer: Node
	testing.expect(t, node_init(&writer, memory_disk(&w_disk), space, &admin, true))
	defer node_destroy(&writer)
	writer.now = now
	testing.expect(t, node_adopt(&writer, r1))
	// Two drawn up at once, each with a new key for the scope.
	d = draft_from(&writer.roster, (now + 1000) << 16)
	d.scopes[0].rotate = true
	lost, _ := roster_sign(&admin, root, &d, context.temp_allocator)
	won: []byte
	for {
		d = draft_from(&writer.roster, (now + 1000) << 16)
		d.scopes[0].rotate = true
		won, _ = roster_sign(&admin, root, &d, context.temp_allocator)
		a, _ := roster_claims(lost, space)
		b, _ := roster_claims(won, space)
		if b > a {
			break
		}
	}
	testing.expect(t, node_adopt(&writer, lost))
	writer.now = now + 2000
	body: [24]byte
	put_u64(body[:], 1 << 32 | 1)
	put_u64(body[8:], 1)
	first, later := Id{1 << 32, 0xaaaa}, node_id(&writer, one)
	testing.expect(t, node_write(&writer, {{first, PLACE, .Place, {time = 0, salt = 88}, body[:]}}))
	testing.expect(t, node_write(&writer, {{later, PLACE, .Place, node_stamp(&writer), body[:]}}))
	accept :: proc(_: rawptr, s: ^Session, _: []byte) {session_accept(s)}
	writer.host.authenticate = accept
	for lazy in ([]bool{false, true}) {
		relay_disk: Memory_Disk
		defer memory_disk_destroy(&relay_disk)
		disk := memory_disk(&relay_disk)
		if lazy {
			disk.missed = proc(_: rawptr) -> int {return 0}
		}
		relay: Node
		testing.expect(t, node_init(&relay, disk, space, nil, true))
		defer node_destroy(&relay)
		relay.host.authenticate = accept
		relay.now = writer.now
		testing.expect(t, node_adopt(&relay, lost))
		for node_retry(&relay) {}
		sw := session_open(&writer, .Peer, true, {0 = 9}, nil, true)
		sr := session_open(&relay, .Peer, false, admin.device)
		for _ in 0 ..< 50 {
			out := session_output(sw)
			testing.expect(t, session_input(sr, out))
			session_sent(sw, len(out))
			back := session_output(sr)
			testing.expect(t, session_input(sw, back))
			session_sent(sr, len(back))
			if len(out) == 0 && len(back) == 0 {
				break
			}
		}
		session_close(sw)
		session_close(sr)
		testing.expect(t, row_places(&relay.store, first).count > 0 && row_places(&relay.store, later).count > 0)
		testing.expect(t, node_adopt(&relay, won))
		for node_retry(&relay) {}
		testing.expectf(t, row_places(&relay.store, first).count == 0, "lazy %v: made at the first moment, and kept", lazy)
		testing.expectf(t, row_places(&relay.store, later).count == 0, "lazy %v: made later, and kept", lazy)
	}
}

// What a peer asks to be sent is queued as so many tasks as it said, however much the rows hold and however often it
// asks: a run of cells a row lacks is one, and so is a range it holds nothing of.
@(test)
asking_queues_no_more_than_was_said :: proc(t: ^testing.T) {
	state := seeded(87)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 1, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a := s.nodes[0]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at_a := s.links[0].b
	testing.expect(t, !at_a.peer_full)
	row := node_id(&a.node, 1)
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	cells := make([dynamic]Cell, context.temp_allocator)
	append(&cells, Cell{row, PLACE, .Place, node_stamp(&a.node), body[:]})
	for i in 0 ..< 49 {
		append(&cells, Cell{row, DATA + Slot(i), .Value, node_stamp(&a.node), transmute([]byte)string("x")})
	}
	for _ in 0 ..< 100 {
		append(&cells, Cell{node_id(&a.node, 1), PLACE, .Place, node_stamp(&a.node), body[:]})
	}
	testing.expect(t, node_write(&a.node, cells[:]))
	tasks :: proc(s: ^Session) -> int {
		return len(s.tasks) - s.task_head + len(s.first) - s.first_head
	}
	REPEATS :: 2000
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Want)
	write_u8(&w, 1)
	write_varint(&w, REPEATS)
	for _ in 0 ..< REPEATS {
		write_u64(&w, row[0])
		write_u64(&w, row[1])
		write_varint(&w, 1)
		append(&w, 0, 0)
		write_stamp(&w, {999, 999}) // that it holds what is not there
	}
	frame_end(&w, at)
	before := tasks(at_a)
	testing.expect(t, session_input(at_a, w[:]))
	testing.expectf(t, tasks(at_a) - before <= REPEATS, "%d tasks of %d asked", tasks(at_a) - before, REPEATS)

	watch := make([dynamic]byte, context.temp_allocator)
	at = frame_begin(&watch, .Watch)
	write_varint(&watch, 1)
	flags := Watch_Flags{data = true, known = true} // holding something: compared
	append(&watch, u8(flags))
	write_key(&watch, scope_lo(1))
	write_key(&watch, scope_hi(1))
	write_varint(&watch, 0)
	write_varint(&watch, 1)
	write_pair(&watch, Print{})
	frame_end(&watch, at)
	testing.expect(t, session_input(at_a, watch[:]))
	name := sim_compared(t, at_a, 1)
	recon := make([dynamic]byte, context.temp_allocator)
	at = frame_begin(&recon, .Recon)
	write_varint(&recon, name << 1)
	write_key(&recon, scope_lo(1))
	write_key(&recon, scope_hi(1))
	append(&recon, u8(Part.Print))
	write_varint(&recon, 0)
	write_u64(&recon, 0)
	write_u64(&recon, 0)
	frame_end(&recon, at)
	before = tasks(at_a)
	for _ in 0 ..< 50 {
		testing.expect(t, session_input(at_a, recon[:]))
	}
	testing.expectf(t, tasks(at_a) - before <= 50, "%d tasks of 50 asked", tasks(at_a) - before)
	// Nor when it lists what it holds, listing nothing: what it lacks between what it named is one range.
	list := make([dynamic]byte, context.temp_allocator)
	at = frame_begin(&list, .Recon)
	write_varint(&list, name << 1)
	write_key(&list, scope_lo(1))
	write_key(&list, scope_hi(1))
	append(&list, u8(Part.List))
	write_varint(&list, 0)
	frame_end(&list, at)
	before = tasks(at_a)
	testing.expect(t, session_input(at_a, list[:]))
	testing.expectf(t, tasks(at_a) - before <= 1, "%d tasks of a list of nothing", tasks(at_a) - before)
	sim_settle(&s)

	// And what is queued is sent as there is room for it, however much a row holds.
	big := node_id(&a.node, 1)
	testing.expect(t, node_write(&a.node, {{big, PLACE, .Place, node_stamp(&a.node), body[:]}}))
	value := make([]byte, 4096, context.temp_allocator)
	for i in 0 ..< 120 {
		testing.expect(t, node_write(&a.node, {{big, DATA + Slot(i), .Value, node_stamp(&a.node), value}}))
	}
	sim_settle(&s)
	for held in 0 ..< 2 {
		clear(&w)
		at = frame_begin(&w, .Want)
		write_u8(&w, 1)
		write_varint(&w, 1)
		write_u64(&w, big[0])
		write_u64(&w, big[1])
		write_varint(&w, u64(held))
		if held > 0 {
			append(&w, 0, 0)
			write_stamp(&w, {999, 999})
		}
		frame_end(&w, at)
		testing.expect(t, session_input(at_a, w[:]))
		out := session_output(at_a)
		testing.expectf(t, len(out) <= OUT_HIGH + 3 * len(value), "%d bytes waiting at once, of a row of %d", len(out), 120 * len(value))
		session_sent(at_a, len(out))
		sim_settle(&s)
	}
	// And so is a range it lacks, a row of it at a time and within a row as there is room.
	testing.expect(t, session_input(at_a, list[:]))
	out := session_output(at_a)
	testing.expectf(t, len(out) <= OUT_HIGH + 3 * len(value), "%d bytes waiting at once, of a range with a row of %d", len(out), 120 * len(value))
	session_sent(at_a, len(out))
	sim_settle(&s)
}

@(private, thread_local)
signalled: [dynamic]Key32

// A signal, of whatever kind, is taken only from a member, and only through a relay this device dialled: not from one
// who is no member, though it seals it soundly, nor from one who brings it as if it were a relay.
@(test)
signals_are_from_members_through_relays :: proc(t: ^testing.T) {
	state := seeded(85)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 2)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	via_relay, direct := s.links[0].a, s.links[1].a
	testing.expect(t, via_relay.peer_relay && !direct.peer_relay)
	defer delete(signalled)
	a.node.host.signal = proc(_: rawptr, from: Key32, _: []byte) {
		append(&signalled, from)
	}
	stranger := test_keyring()
	defer keyring_destroy(&stranger)
	signal :: proc(from: ^Keyring, to: Key32, stamp: Stamp) -> []byte {
		to := to
		key, _ := signal_key(from, to)
		bind: [64]byte
		copy(bind[:], from.device[:])
		copy(bind[32:], to[:])
		iv := aead_nonce(stamp, 0, LIVE_KIND + 1)
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Signal)
		append(&w, ..from.device[:])
		write_u8(&w, u8(Post.Plain))
		write_stamp(&w, stamp)
		aead_append(&w, key, &iv, bind[:], transmute([]byte)string("here"))
		frame_end(&w, at)
		return w[:]
	}
	stamp := node_stamp(&a.node)
	for x in ([]struct {
			from:    ^Keyring,
			session: ^Session,
		}{{&stranger, via_relay}, {&stranger, direct}, {&b.keys, direct}, {&b.keys, via_relay}}) {
		testing.expect(t, session_input(x.session, signal(x.from, a.keys.device, stamp)))
	}
	testing.expect_value(t, len(signalled), 1)
	testing.expect(t, len(signalled) == 1 && signalled[0] == b.keys.device)
}

// Each acknowledgement says every row it refused, though an acknowledgement owed for earlier frames, by a sync under
// way, said the same row: a row refused in two frames, one each side of what that sync reaches, is said in both.
@(test)
a_row_refused_twice_is_said_twice :: proc(t: ^testing.T) {
	state := seeded(75)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 3, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a := s.nodes[0]
	sim_link(&s, 2, 0)
	sim_settle(&s)
	@(static) tokens: [dynamic]u64
	defer delete(tokens)
	a.node.store.disk.log_sync_start = proc(_: rawptr, token: u64) -> bool {
		append(&tokens, token)
		return true
	}
	body: [24]byte
	put_u64(body[:], 2 << 32 | 5)
	put_u64(body[8:], 5)
	row := node_id(&a.node, 2)
	testing.expect(t, node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), body[:]}, {row, DATA, .Value, node_stamp(&a.node), nil}}))
	sim_settle(&s)
	at_a := s.links[0].b
	zeroes := make([]byte, 80, context.temp_allocator)
	put_u32(zeroes[1:], key_id(roster_scope(&a.node.roster, 2).commits[0]))
	frame :: proc(seq: u64, c: Cell) -> []byte {
		c := c
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Cells)
		write_varint(&w, seq)
		write_cell(&w, &c, false)
		frame_end(&w, at)
		return w[:]
	}
	acks :: proc(s: ^Session) -> (got: [dynamic]Id, seq: u64) {
		got = make([dynamic]Id, context.temp_allocator)
		out := session_output(s)
		r := Reader{buf = out}
		for r.pos < len(out) {
			f := read_bytes(&r)
			if Message(f[0]) == .Ack {
				b := Reader{buf = f[1:]}
				seq = read_varint(&b)
				for b.pos < len(b.buf) {
					append(&got, read_pair(&b, Id))
				}
			}
		}
		session_sent(s, len(out))
		return
	}
	_, _ = acks(at_a)
	clear(&tokens)
	testing.expect(t, session_input(at_a, frame(1, {row, DATA, .Value, {row_born(row) + 10, 1}, zeroes})))
	testing.expect(t, node_write(&a.node, {{row, DATA, .Value, node_stamp(&a.node), nil}})) // so that there is a sync to make
	testing.expect(t, store_sync_start(&a.node.store) && len(tokens) == 1)
	// And more, past what it reaches, before the second frame: whose acknowledgement waits for the next sync.
	testing.expect(t, node_write(&a.node, {{row, DATA, .Value, node_stamp(&a.node), nil}}))
	testing.expect(t, session_input(at_a, frame(2, {row, DATA, .Value, {row_born(row) + 11, 1}, zeroes})))
	testing.expect(t, store_disk_synced(&a.node.store, pop(&tokens), true))
	first, seq1 := acks(at_a)
	testing.expect(t, seq1 == 1 && len(first) == 1 && first[0] == row)
	if len(tokens) == 0 {
		testing.expect(t, store_sync_start(&a.node.store))
	}
	for len(tokens) > 0 {
		testing.expect(t, store_disk_synced(&a.node.store, pop(&tokens), true))
	}
	second, seq2 := acks(at_a)
	testing.expectf(t, seq2 == 2 && len(second) == 1 && second[0] == row, "the second says the row too: %v %v", seq2, second)
}

// Has the peer ask again for the watch on a scope this end answers, holding what this end does not: a comparison of it
// begins, which a reply crafted by the test may then answer.
@(private)
sim_compare_again :: proc(t: ^testing.T, s: ^Session, scope: Scope) {
	for w in s.watches {
		if w.data && !key_less(scope_lo(scope), w.lo) && key_less(scope_lo(scope), w.hi) {
			f: [dynamic]byte
			defer delete(f)
			at := frame_begin(&f, .Watch)
			write_varint(&f, w.id)
			flags := Watch_Flags{data = true, known = true}
			write_u8(&f, u8(flags))
			write_key(&f, w.lo)
			write_key(&f, w.hi)
			write_varint(&f, 0)
			write_varint(&f, 1)
			write_pair(&f, Print{1, 2})
			frame_end(&f, at)
			testing.expect(t, session_input(s, f[:]))
			return
		}
	}
	testing.expect(t, false, "nothing of the scope is watched: the test does not test")
}

// What this end calls its comparison of a watch on a scope that it answers, as a watcher's reply says it again; the test
// fails if there is none.
@(private)
sim_compared :: proc(t: ^testing.T, s: ^Session, scope: Scope) -> u64 {
	for w in s.watches {
		if w.data && w.compare != 0 && !key_less(scope_lo(scope), w.lo) && key_less(scope_lo(scope), w.hi) {
			return w.compare
		}
	}
	testing.expect(t, false, "nothing of the scope is compared: the test does not test")
	return 0
}

// A relay and three full peers, the third of which may read scope 2 alone: and what each is said, by kind of frame.
@(private)
Watch_Flood :: struct {
	s:          Sim,
	attacker:   ^Session, // the relay's end of the first peer's session, fed what that peer says
	same, other: ^Session, // of the second, which reads scope 1 as the first does, and of the third, which does not
}

@(private)
watch_flood_init :: proc(t: ^testing.T, f: ^Watch_Flood, seed: u64) {
	state := seeded(seed)
	context.random_generator = rand.default_random_generator(&state)
	sim_init(t, &f.s, 3, 0, 1, 64)
	x := f.s.nodes[0]
	x.node.now = sim_now(&f.s, x)
	d := draft_from(&x.node.roster, max(x.node.clock, x.node.now << 16))
	d.random = sim_random
	draft_revoke(&d, f.s.nodes[2].keys.device, 1)
	bytes, ok := roster_sign(&x.keys, f.s.root, &d)
	defer delete(bytes)
	testing.expect(t, ok)
	for y in f.s.nodes {
		testing.expect(t, node_adopt(&y.node, bytes))
	}
	for i in 0 ..< 3 {
		sim_link(&f.s, i, 3)
	}
	pass_all(&f.s)
	f.attacker, f.same, f.other = f.s.links[0].b, f.s.links[1].b, f.s.links[2].b
	testing.expect(t, .Read not_in session_rights(f.other, 1) && .Read in session_rights(f.same, 1), "the roster is not as it was to be: the test does not test")
	for x in ([]^Session{f.attacker, f.same, f.other}) {
		session_sent(x, len(session_output(x)))
	}
}

// Frames of each kind said since last asked.
@(private)
watch_flood_said :: proc(at: ^Session) -> (watches, unwatches, bytes: int) {
	out := session_output(at)
	bytes = len(out)
	r := Reader{buf = out}
	for r.pos < len(r.buf) && !r.bad {
		frame := read_bytes(&r)
		watches += int(Message(frame[0]) == .Watch)
		unwatches += int(Message(frame[0]) == .Unwatch)
	}
	session_sent(at, len(out))
	return
}

@(private)
watch_flood_frame :: proc(f: ^[dynamic]byte, id: u64, unwatch := false) {
	clear(f)
	at := frame_begin(f, .Unwatch if unwatch else .Watch)
	write_varint(f, id)
	if !unwatch {
		flags := Watch_Flags{live = true}
		write_u8(f, u8(flags))
		write_key(f, scope_lo(1))
		write_key(f, scope_hi(1))
		write_varint(f, 0)
	}
	frame_end(f, at)
}

// A peer's watch, let go of, is let go of at only those it was said to: not at one that may not read its scope, which is
// told nothing of it, nor anything of a scope it may not read. (Neon 2's zsp core hunt, 5.)
@(test)
watches_let_go_of_are_said_only_where_they_were :: proc(t: ^testing.T) {
	f: Watch_Flood
	watch_flood_init(t, &f, 147)
	defer sim_destroy(&f.s)
	frame: [dynamic]byte
	defer delete(frame)
	for _ in 0 ..< 100 {
		watch_flood_frame(&frame, 1)
		testing.expect(t, session_input(f.attacker, frame[:]))
		watch_flood_frame(&frame, 1, unwatch = true)
		testing.expect(t, session_input(f.attacker, frame[:]))
	}
	watches, unwatches, _ := watch_flood_said(f.same)
	testing.expect(t, watches == 100 && unwatches == 100, "the peer that reads the scope was not told: the test does not test")
	watches, unwatches, _ = watch_flood_said(f.other)
	testing.expectf(t, watches == 0 && unwatches == 0, "a peer that may not read the scope was said %d Watch and %d Unwatch", watches, unwatches)
}

// A peer's watch asked for again just as it stands is said again to nobody: else, asked for over and over, it would fill
// every peer's pipe with Unwatch and Watch. (Neon 2's zsp core hunt, 5.)
@(test)
a_watch_asked_for_again_as_it_stands_is_said_once :: proc(t: ^testing.T) {
	f: Watch_Flood
	watch_flood_init(t, &f, 148)
	defer sim_destroy(&f.s)
	frame: [dynamic]byte
	defer delete(frame)
	for _ in 0 ..< 1000 {
		watch_flood_frame(&frame, 1)
		testing.expect(t, session_input(f.attacker, frame[:]))
	}
	watches, unwatches, bytes := watch_flood_said(f.same)
	testing.expectf(t, watches == 1 && unwatches == 0, "a peer was said %d Watch and %d Unwatch, %d bytes, of one watch asked for 1000 times", watches, unwatches, bytes)
}

// No peer has a relay ask for more than its share of what the relay may ask for all at once, so that what another asks
// for is never dropped for want of room. (Neon 2's zsp core hunt, 5.)
@(test)
no_peer_asks_for_all_a_relay_may_ask :: proc(t: ^testing.T) {
	f: Watch_Flood
	watch_flood_init(t, &f, 149)
	defer sim_destroy(&f.s)
	frame: [dynamic]byte
	defer delete(frame)
	relay := &f.s.nodes[3].node
	for id in 1 ..= u64(MAX_SESSION_INTERESTS + 100) {
		watch_flood_frame(&frame, id)
		testing.expect(t, session_input(f.attacker, frame[:]))
	}
	theirs := 0
	for it in relay.interests {
		theirs += int(it.session == f.attacker.id)
	}
	testing.expectf(t, theirs == MAX_SESSION_INTERESTS, "one peer has the relay ask for %d", theirs)
	// And another peer's watch is still asked for.
	before := len(relay.interests)
	watch_flood_frame(&frame, 1)
	testing.expect(t, session_input(f.same, frame[:]))
	testing.expect_value(t, len(relay.interests), before + 1)
}

// What a full replica says of a client's window again just as it said it changes nothing, and the client is told nothing
// again: said over and over, it would have the client sent as many. (Neon 2's zsp core hunt, 5.)
@(test)
a_window_said_again_as_it_was_is_told_once :: proc(t: ^testing.T) {
	state := seeded(150)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 1, 0, 64)
	defer sim_destroy(&s)
	for i in 0 ..< 20 {
		sim_put(&s, s.nodes[0], u64(i))
	}
	sim_link(&s, 1, 0)
	sim_settle(&s)
	p := &s.nodes[1].node
	ui := sim_client(&s, s.nodes[1])
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 5, {data = true})
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, len(p.interests) == 1 && len(p.interests[0].reports) == 1, "the window was never answered: the test does not test")
	if len(p.interests) != 1 || len(p.interests[0].reports) != 1 {
		return
	}
	it := p.interests[0]
	r := it.reports[0]
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Synced)
	write_varint(&f, it.id)
	settled := Synced_Flags{settled = true}
	write_u8(&f, u8(settled))
	write_key(&f, r.lo)
	write_key(&f, r.hi)
	write_varint(&f, u64(r.before))
	write_varint(&f, u64(r.after))
	frame_end(&f, at)
	from := s.links[0].a // the partial replica's end of its session with the full one
	queued := len(ui.tasks) - ui.task_head
	for _ in 0 ..< 1000 {
		testing.expect(t, session_input(from, f[:]))
	}
	testing.expectf(t, len(ui.tasks) - ui.task_head == queued, "the client is to be told %d times what it was told already", len(ui.tasks) - ui.task_head - queued)
}

// A watch asked for again, with as many standing as may, replaces the one it was: it is not one more, and is taken.
// (Neon 2's zsp core hunt, 8.)
@(test)
a_watch_asked_for_again_at_the_most_is_taken :: proc(t: ^testing.T) {
	state := seeded(151)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 1, 0, 0, 64)
	defer sim_destroy(&s)
	ui := sim_client(&s, s.nodes[0])
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	for id in 1 ..= u64(MAX_WATCHES) {
		sim_watch(ui, id, list_lo(list), list_hi(list), 0, {data = true})
	}
	testing.expect(t, !ui.closing && len(ui.watches) == MAX_WATCHES, "fewer watches stand than may: the test does not test")
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true, live = true})
	testing.expect(t, !ui.closing, "a watch asked for again, with as many standing as may, was refused")
	sim_watch(ui, MAX_WATCHES + 1, list_lo(list), list_hi(list), 0, {data = true})
	testing.expect(t, ui.closing, "one more than may stand was taken")
}

// A peer is let go no more than was sent it, however much it says it took, and says nothing taken, or more after the
// count, only as one not to be believed: else, as Neon 2 found, Took(1 << 60) left the window wide open and its rate
// reckoned past what a u64 holds, and a second Took wrapped what was taken back to nought. (Of Neon 2's review.)
@(test)
took_is_held_to_what_was_sent :: proc(t: ^testing.T) {
	Case :: struct {
		n:     u64, // what the peer says it took, beyond what is in flight
		zero:  bool, // or nothing
		extra: bool, // and a byte after
		bad:   bool,
	}
	cases := []Case{{n = 0}, {n = 1}, {n = 1 << 60}, {n = max(u64) / 2}, {zero = true, bad = true}, {extra = true, bad = true}}
	for c in cases {
		state := seeded(117)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
		defer sim_destroy(&s)
		for i in 0 ..< 200 {
			sim_put_big(&s, s.nodes[0], 5, u64(i), 2000)
		}
		sim_link(&s, 1, 0)
		l := s.links[0] // l.b, the one with all of it, sends; l.a takes in nothing, and says so
		for _ in 0 ..< 20 {
			if out := session_output(l.a); len(out) > 0 {
				testing.expect(t, session_input(l.b, out))
				session_sent(l.a, len(out))
			}
			if out := session_output(l.b); len(out) > 0 {
				session_sent(l.b, len(out))
			}
		}
		flight := window_in_flight(l.b)
		testing.expectf(t, window_held(l.b) && flight > 0, "nothing in flight to say was taken: %d", flight)
		for _ in 0 ..< 2 { // and again: what was taken wraps not
			w := make([dynamic]byte, context.temp_allocator)
			at := frame_begin(&w, .Took)
			write_varint(&w, 0 if c.zero else flight + c.n)
			if c.extra {
				append(&w, 0)
			}
			frame_end(&w, at)
			_ = session_input(l.b, w[:])
		}
		testing.expectf(t, (l.b.fault == .Malformed) == c.bad, "Took of %v (nothing %v, a byte after %v): fault %v", c.n, c.zero, c.extra, l.b.fault)
		if !c.bad {
			testing.expectf(t, l.b.acked == window_made(l.b) && window_in_flight(l.b) == 0, "Took of %v: %d taken of %d sent", c.n, l.b.acked, window_made(l.b))
			testing.expectf(t, l.b.window.rate < 1 << 40, "Took of %v: a rate of %d", c.n, l.b.window.rate)
		}
	}
}

// A roster fork may shift a member's index: cell_reopen must open this device's own cells against the old roster,
// not the new one, else cells whose old index is out of range are deleted, and bundles whose old index now belongs
// to a read-only member are stripped by bundle_cut.
@(test)
roster_fork_reopens_own_cells_against_old_roster :: proc(t: ^testing.T) {
	state := seeded(501)
	context.random_generator = rand.default_random_generator(&state)
	root_seed, space := test_root()
	owner, admin, bob, alice, charlie := test_keyring(), test_keyring(), test_keyring(), test_keyring(), test_keyring()
	defer keyring_destroy(&owner)
	defer keyring_destroy(&admin)
	defer keyring_destroy(&bob)
	defer keyring_destroy(&alice)
	defer keyring_destroy(&charlie)

	none: Roster
	d1 := draft_from(&none, 100 << 16)
	d1.random = sim_random
	_ = draft_scope(&d1)
	_ = draft_scope(&d1, {.Signed})
	m0 := draft_grant(&d1, owner.device, owner.signer, 1, {.Read, .Write})
	m0.owner, m0.admin = true, true
	draft_grant(&d1, owner.device, owner.signer, 2, {.Read, .Write})
	m1 := draft_grant(&d1, admin.device, admin.signer, 1, {.Read, .Write})
	m1.admin = true
	draft_grant(&d1, admin.device, admin.signer, 2, {.Read, .Write})
	signer_init: Keyring
	defer keyring_destroy(&signer_init)
	r1_bytes, ok1 := roster_sign(&signer_init, root_seed, &d1)
	defer delete(r1_bytes)
	testing.expect(t, ok1)
	r1, ok_p1 := roster_parse(r1_bytes, space)
	defer roster_destroy(&r1)
	testing.expect(t, ok_p1 && roster_unwrap(&owner, &r1) && roster_unwrap(&admin, &r1))

	// Fork A (Admin): Owner(0), Admin(1), Bob(2), Alice(3).
	dA := draft_from(&r1, 200 << 16)
	dA.random = sim_random
	draft_grant(&dA, bob.device, bob.signer, 2, {.Read, .Write})
	draft_grant(&dA, alice.device, alice.signer, 2, {.Read, .Write})
	rA_bytes, okA := roster_sign(&admin, nil, &dA)
	defer delete(rA_bytes)
	testing.expect(t, okA)

	// Fork B1 (Owner, higher serial): Owner(0), Admin(1), Alice(2) — len(members) == 3, old index 3 out of range.
	dB1 := draft_from(&r1, 300 << 16)
	dB1.last += 1 << COUNT_SHIFT
	dB1.random = sim_random
	draft_grant(&dB1, alice.device, alice.signer, 2, {.Read, .Write})
	rB1_bytes, okB1 := roster_sign(&owner, nil, &dB1)
	defer delete(rB1_bytes)
	testing.expect(t, okB1)

	// Fork B2 (Owner, higher serial): Owner(0), Admin(1), Alice(2), Charlie(3, read-only) — old index 3 is read-only.
	dB2 := draft_from(&r1, 300 << 16)
	dB2.last += 1 << COUNT_SHIFT
	dB2.random = sim_random
	draft_grant(&dB2, alice.device, alice.signer, 2, {.Read, .Write})
	draft_grant(&dB2, charlie.device, charlie.signer, 2, {.Read})
	rB2_bytes, okB2 := roster_sign(&owner, nil, &dB2)
	defer delete(rB2_bytes)
	testing.expect(t, okB2)

	// Case A: old index 3 is out of range in Fork B1.
	{
		disk: Memory_Disk
		defer memory_disk_destroy(&disk)
		node: Node
		testing.expect(t, node_init(&node, memory_disk(&disk), space, &alice, true, 64))
		defer node_destroy(&node)
		node.now = 250
		testing.expect(t, node_adopt(&node, rA_bytes))
		row := node_id(&node, 2)
		place: [24]byte
		put_u64(place[:], u64(2) << 32 | 5)
		put_u64(place[8:], 5)
		testing.expect(t, node_write(&node, {
			{row, PLACE, .Place, node_stamp(&node), place[:]},
			{row, DATA, .Value, node_stamp(&node), transmute([]byte)string("alice-own-work")},
		}))
		node.now = 350
		testing.expect(t, node_adopt(&node, rB1_bytes))
		scan := row_scan(&node.store, row)
		kept := 0
		got_val := ""
		for {
			c, ok := row_next(&node.store, &scan)
			if !ok {
				break
			}
			testing.expect(t, cell_authentic(&node.roster, &c))
			testing.expect(t, cell_open(&alice, &node.roster, &c))
			if c.slot == DATA {
				got_val = string(c.body)
			}
			kept += 1
		}
		testing.expectf(t, kept == 2 && got_val == "alice-own-work", "case A: kept=%d val=%q, want 2 and \"alice-own-work\"", kept, got_val)
	}

	// Case B: old index 3 belongs to read-only Charlie in Fork B2; Alice's own bundle must not be stripped.
	{
		disk: Memory_Disk
		defer memory_disk_destroy(&disk)
		node: Node
		testing.expect(t, node_init(&node, memory_disk(&disk), space, &alice, true, 64))
		defer node_destroy(&node)
		node.now = 250
		testing.expect(t, node_adopt(&node, rA_bytes))
		row := node_id(&node, 2)
		place: [24]byte
		put_u64(place[:], u64(2) << 32 | 5)
		put_u64(place[8:], 5)
		txt: Text
		defer text_destroy(&txt)
		text_insert(&txt, 0, transmute([]byte)string("bundle-text"), 77)
		p_stamp := node_stamp(&node)
		p_body, ok_p := text_close(&txt, p_stamp)
		testing.expect(t, ok_p)
		bundle := text_bundle({{row, DATA, .Piece, p_stamp, p_body}}, context.temp_allocator)
		bundle.stamp = node_stamp(&node)
		testing.expect(t, node_write(&node, {
			{row, PLACE, .Place, node_stamp(&node), place[:]},
			bundle,
		}))
		node.now = 350
		testing.expect(t, node_adopt(&node, rB2_bytes))
		c, ok_c := store_cell(&node.store, row, DATA, .Bundle, bundle.stamp)
		testing.expect(t, ok_c)
		if ok_c {
			testing.expect(t, cell_authentic(&node.roster, &c))
			testing.expect(t, cell_open(&alice, &node.roster, &c))
			rebuilt: Text
			defer text_destroy(&rebuilt)
			text_apply(&rebuilt, &c)
			buf := make([dynamic]byte, context.temp_allocator)
			text_read(&rebuilt, &buf)
			testing.expectf(t, string(buf[:]) == "bundle-text", "case B: bundle text=%q, want \"bundle-text\"", string(buf[:]))
		}
	}
}

// cell_lawful must require the full minimum sealed length (4-byte key id + AEAD tag, plus signature in signed scopes),
// so a keyless relay rejects truncated unopenable cells.
@(test)
cell_lawful_rejects_short_bodies :: proc(t: ^testing.T) {
	state := seeded(901)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	mal, relay := s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	// Signed scope (Scope 2): varint(author) + 4-byte key_id + 64-byte signature, missing 16-byte AEAD tag.
	info2 := roster_scope(&relay.node.roster, 2)
	author, ok_a := author_index(&mal.keys, &relay.node.roster)
	testing.expect(t, ok_a)
	mal.node.now += 1_000
	row2 := node_id(&mal.node, 2)
	place2: [24]byte
	put_u64(place2[:], u64(2) << 32 | 5)
	put_u64(place2[8:], 5)
	place_cell := Cell{row2, PLACE, .Place, node_stamp(&mal.node), place2[:]}
	testing.expect(t, cell_seal(&mal.keys, &mal.node.roster, &place_cell))

	short_signed := make([dynamic]byte, context.temp_allocator)
	write_varint(&short_signed, author)
	write_u32(&short_signed, key_id(info2.commits[0]))
	val2 := Cell{row2, DATA, .Value, node_stamp(&mal.node), nil}
	testing.expect(t, sign_append(&short_signed, &mal.keys, cell_signed(&val2, short_signed[:])))
	val2.body = short_signed[:]
	testing.expect(t, !cell_lawful(&relay.node.roster, &val2), "signed cell missing AEAD tag must be unlawful")
	session_input(s.links[1].b, raw_cells({place_cell, val2}))
	_, stored2 := store_cell(&relay.node.store, row2, DATA, .Value, val2.stamp)
	testing.expect(t, !stored2, "keyless relay stored unopenable 69-byte signed cell")

	// Unsigned scope (Scope 1): 4-byte key_id only, missing 16-byte AEAD tag.
	info1 := roster_scope(&relay.node.roster, 1)
	short_unsigned := make([dynamic]byte, context.temp_allocator)
	write_u32(&short_unsigned, key_id(info1.commits[0]))
	row1 := node_id(&mal.node, 1)
	val1 := Cell{row1, DATA, .Value, node_stamp(&mal.node), short_unsigned[:]}
	testing.expect(t, !cell_lawful(&relay.node.roster, &val1), "unsigned cell missing AEAD tag must be unlawful")
}


@(private)
raw_synced :: proc(id: u64, flags: Synced_Flags, lo, hi: Key, before, after: u64) -> []byte {
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Synced)
	write_varint(&w, id)
	write_u8(&w, u8(flags))
	write_key(&w, lo)
	write_key(&w, hi)
	write_varint(&w, before)
	write_varint(&w, after)
	frame_end(&w, at)
	return w[:]
}

// A peer_full Synced for a limit == 0 watch must never narrow the client's range below what was asked.
@(test)
peer_full_synced_cannot_narrow_unbounded_watch :: proc(t: ^testing.T) {
	state := seeded(910)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 64)
	defer sim_destroy(&s)
	honest, mal, victim, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 40 {
		sim_put(&s, honest, u64(i))
	}
	sim_link(&s, 0, 3) // honest <-> relay
	sim_settle(&s)
	sim_link(&s, 2, 1) // victim <-> mal
	sim_link(&s, 2, 3) // victim <-> relay
	sim_settle(&s)

	keys := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(&relay.node, relay.node.shelf, list_lo(list), list_hi(list))
	for leaf in tree_next(&scan) {
		append(&keys, leaf.key)
	}
	testing.expect_value(t, len(keys), 40)

	ui := sim_client(&s, victim)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true, counts = true})

	// Find victim's session to mal and to relay.
	to_mal, to_relay: ^Session
	for l in s.links {
		if l.an == 2 && l.bn == 1 {
			to_mal = l.a
		} else if l.an == 2 && l.bn == 3 {
			to_relay = l.a
		}
	}
	testing.expect(t, to_mal != nil && to_relay != nil)
	it := &victim.node.interests[0]
	// Malicious peer answers first with a 1-key sliver and huge forged counts.
	testing.expect(t, session_input(to_mal, raw_synced(it.id, {settled = true}, keys[39], list_hi(list), 999_999, 888_888)))
	testing.expect(t, ui.watches[0].lo == list_lo(list) && ui.watches[0].hi == list_hi(list), "limit == 0 watch was narrowed by peer_full Synced")
	testing.expect_value(t, len(it.reports), 0)

	// Honest relay settles the full range; client receives all 40 rows and zero beyond counts.
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].lo == list_lo(list) && ui.watches[0].hi == list_hi(list))
	testing.expect(t, ui.watches[0].settled)
	before, after := watch_beyond(&victim.node, &ui.watches[0])
	testing.expect_value(t, before, 0)
	testing.expect_value(t, after, 0)
	testing.expect_value(t, store_range(&victim.node.store, list_lo(list), list_hi(list)).count, 40)
	_ = mal
}

// For a limited watch (limit > 0), an unconfirmed sliver from a non-relay peer_full neither narrows the watch nor
// settles it, and cannot override the honest relay's bound or before/after counts.
@(test)
peer_full_synced_unconfirmed_sliver_ignored_on_limited_watch :: proc(t: ^testing.T) {
	state := seeded(911)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 64)
	defer sim_destroy(&s)
	honest, victim, relay := s.nodes[0], s.nodes[2], s.nodes[3]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 100 {
		sim_put(&s, honest, u64(i))
	}
	sim_link(&s, 0, 3) // honest <-> relay
	sim_settle(&s)

	keys := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(&relay.node, relay.node.shelf, list_lo(list), list_hi(list))
	for leaf in tree_next(&scan) {
		append(&keys, leaf.key)
	}
	testing.expect_value(t, len(keys), 100)

	// Part A: malicious peer alone sends a 1-key sliver (0 local rows in [keys[99], hi) < limit 20).
	sim_link(&s, 2, 1) // victim <-> mal
	sim_settle(&s)
	ui := sim_client(&s, victim)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 20, {data = true, back = true, counts = true})
	to_mal := s.links[len(s.links) - 1].a
	it := &victim.node.interests[0]
	testing.expect(t, session_input(to_mal, raw_synced(it.id, {settled = true}, keys[99], list_hi(list), 999_999, 888_888)))
	sim_drain(ui)
	testing.expect(t, ui.watches[0].lo == list_lo(list) && ui.watches[0].hi == list_hi(list), "unconfirmed sliver narrowed watch")
	testing.expect(t, !ui.watches[0].settled, "unconfirmed sliver settled watch")
	testing.expect_value(t, len(it.reports), 0)

	// Part B: honest relay connects and settles the real 20-row window with accurate counts.
	sim_link(&s, 2, 3) // victim <-> relay
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
	testing.expect(t, ui.watches[0].lo == keys[80] && ui.watches[0].hi == list_hi(list), "relay bound was not applied")
	before, after := watch_beyond(&victim.node, &ui.watches[0])
	testing.expect_value(t, before, 80)
	testing.expect_value(t, after, 0)
	testing.expect_value(t, store_range(&victim.node.store, ui.watches[0].lo, ui.watches[0].hi).count, 20)
}

// When multiple confirmed reports arrive for a limited watch, relay reports take precedence over non-relay peers,
// and among non-relay peers the widest confirmed bound and minimum before/after counts win (regardless of order).
@(test)
peer_full_synced_prefers_relay_and_widest_over_narrow_peer :: proc(t: ^testing.T) {
	// Part A: Malicious peer (confirmed with 20 rows in [keys[80], hi)) answers BEFORE relay ([keys[70], hi)).
	// Wait: here mal has 30 rows [70..99] and claims [keys[80], hi) (20 rows -> locally confirmed), while relay
	// lags to [0..89] and answers [keys[70], hi) (20 rows, relay). Relay's bound and counts must win.
	{
		state := seeded(912)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 64)
		defer sim_destroy(&s)
		honest, mal, victim := s.nodes[0], s.nodes[1], s.nodes[2]
		list := List{1 << 32 | 5, 5}
		for i in 0 ..< 90 {
			sim_put(&s, honest, u64(i))
		}
		sim_link(&s, 0, 3) // honest <-> relay (90 rows: 0..89)
		sim_link(&s, 1, 3) // mal <-> relay (gets 0..89)
		sim_settle(&s)
		sim_cut(&s, 1) // disconnect mal from relay
		for i in 90 ..< 100 {
			sim_put(&s, mal, u64(i)) // mal now has 100 rows (0..99); relay has 90 (0..89)
		}
		keys := make([dynamic]Key, context.temp_allocator)
		scan := tree_scan(&mal.node, mal.node.shelf, list_lo(list), list_hi(list))
		for leaf in tree_next(&scan) {
			append(&keys, leaf.key)
		}
		testing.expect_value(t, len(keys), 100)

		sim_link(&s, 2, 1) // victim <-> mal
		sim_link(&s, 2, 3) // victim <-> relay
		sim_settle(&s)
		ui := sim_client(&s, victim)
		defer session_close(ui)
		sim_watch(ui, 1, list_lo(list), list_hi(list), 20, {data = true, back = true, counts = true})

		// Let mal deliver its 20 rows (80..99) and Synced FIRST, while holding back relay's response.
		link_mal, link_relay: Sim_Link
		for l in s.links {
			if l.an == 2 && l.bn == 1 {
				link_mal = l
			} else if l.an == 2 && l.bn == 3 {
				link_relay = l
			}
		}
		for _ in 0 ..< 40 {
			sim_pass(&s, link_mal.a, link_mal.b)
			sim_pass(&s, link_mal.b, link_mal.a)
		}
		// Even after mal answered with 20 confirmed rows, victim waits for relay before locking the bound.
		it := &victim.node.interests[0]
		testing.expect_value(t, len(it.reports), 1)
		// Forge huge counts from mal on top of its confirmed bound.
		testing.expect(t, session_input(link_mal.a, raw_synced(it.id, {settled = true}, keys[80], list_hi(list), 777_777, 666_666)))
		// Now let relay answer ([keys[70], list_hi), before = 70, after = 0).
		for _ in 0 ..< 40 {
			sim_pass(&s, link_relay.a, link_relay.b)
			sim_pass(&s, link_relay.b, link_relay.a)
		}
		sim_drain(ui)
		testing.expect(t, ui.watches[0].settled)
		testing.expect(t, ui.watches[0].lo == keys[70], "narrower peer overrode relay bound")
		before, after := watch_beyond(&victim.node, &ui.watches[0])
		testing.expect_value(t, before, 70)
		testing.expect_value(t, after, 0)
	}

	// Part B: LAN-only (no relay), scope 2 (.Signed): mal (read-only) holds 100 rows ([keys[80], hi)) and answers
	// first with forged counts; honest (writer) holds 90 rows ([keys[70], hi), before = 70) and answers second.
	// mal's confirmed bound applies immediately (unsettled, read-only counts ignored), and honest's wider bound wins
	// on arrival, widening the watch and filling rows 70..79 to the client.
	{
		state := seeded(913)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 3, partial = 1, relays = 0, ring = 64)
		defer sim_destroy(&s)
		honest, writer2, mal, victim := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
		list := List{2 << 32 | 5, 5}
		put2 :: proc(s: ^Sim, x: ^Sim_Node, list: List, order: u64) {
			s.now += 3
			x.node.now = sim_now(s, x)
			body: [24]byte
			put_u64(body[:], list[0])
			put_u64(body[8:], list[1])
			put_u64(body[16:], order)
			_ = node_write(&x.node, {{node_id(&x.node, 2), PLACE, .Place, node_stamp(&x.node), body[:]}})
			free_all(context.temp_allocator)
		}
		for i in 0 ..< 90 {
			put2(&s, honest, list, u64(i))
		}
		sim_link(&s, 0, 1) // honest <-> writer2
		sim_link(&s, 0, 2) // honest <-> mal (all three have 0..89)
		sim_settle(&s)
		sim_cut(&s, 0) // disconnect honest <-> writer2
		sim_cut(&s, 0) // disconnect honest <-> mal
		for i in 90 ..< 100 {
			put2(&s, writer2, list, u64(i))
		}
		sim_link(&s, 1, 2) // writer2 <-> mal (mal now has 0..99, honest still has 0..89)
		sim_settle(&s)
		sim_cut(&s, 0)

		keys := make([dynamic]Key, context.temp_allocator)
		scan := tree_scan(&mal.node, mal.node.shelf, list_lo(list), list_hi(list))
		for leaf in tree_next(&scan) {
			append(&keys, leaf.key)
		}
		testing.expect_value(t, len(keys), 100)

		sim_link(&s, 3, 2) // victim <-> mal (read-only)
		sim_link(&s, 3, 0) // victim <-> honest (writer)
		sim_settle(&s)
		ui := sim_client(&s, victim)
		defer session_close(ui)
		sim_watch(ui, 1, list_lo(list), list_hi(list), 20, {data = true, back = true, counts = true})

		link_mal, link_honest: Sim_Link
		for l in s.links {
			if l.an == 3 && l.bn == 2 {
				link_mal = l
			} else if l.an == 3 && l.bn == 0 {
				link_honest = l
			}
		}
		for _ in 0 ..< 40 {
			sim_pass(&s, link_mal.a, link_mal.b)
			sim_pass(&s, link_mal.b, link_mal.a)
		}
		it := &victim.node.interests[0]
		testing.expect(t, session_input(link_mal.a, raw_synced(it.id, {settled = true}, keys[80], list_hi(list), 777_777, 666_666)))
		// Drain client output now to collect rows delivered under mal's narrower bound and verify read-only counts were ignored.
		rows := make(map[Id]bool, 32, context.temp_allocator)
		collect :: proc(ui: ^Session, rows: ^map[Id]bool) {
			buf := make([dynamic]byte, context.temp_allocator)
			for _ in 0 ..< 10 {
				chunk := session_output(ui)
				if len(chunk) == 0 {
					break
				}
				append(&buf, ..chunk)
				session_sent(ui, len(chunk))
			}
			rd := Reader{buf = buf[:]}
			for rd.pos < len(rd.buf) && !rd.bad {
				frame := read_bytes(&rd)
				if len(frame) == 0 || Message(frame[0]) != .Cells {
					continue
				}
				f := Reader{buf = frame[1:]}
				_ = read_varint(&f)
				prev: Id
				for f.pos < len(f.buf) && !f.bad {
					c, ok := read_cell(&f, prev)
					if !ok {
						break
					}
					prev = c.row
					rows[c.row] = true
				}
			}
		}
		collect(ui, &rows)
		testing.expect(t, !ui.watches[0].settled)
		testing.expect(t, ui.watches[0].lo == keys[80])
		testing.expect_value(t, len(rows), 20)
		b_mid, a_mid := watch_beyond(&victim.node, &ui.watches[0])
		testing.expect_value(t, b_mid, 0)
		testing.expect_value(t, a_mid, 0)

		// Now let honest answer ([keys[70], hi), before = 70); watch must widen and deliver rows 70..79.
		for _ in 0 ..< 40 {
			sim_pass(&s, link_honest.a, link_honest.b)
			sim_pass(&s, link_honest.b, link_honest.a)
		}
		collect(ui, &rows)
		testing.expect(t, ui.watches[0].settled)
		testing.expect(t, ui.watches[0].lo == keys[70], "narrower peer overrode widest confirmed bound")
		testing.expect_value(t, len(rows), 30)
		before, after := watch_beyond(&victim.node, &ui.watches[0])
		testing.expect_value(t, before, 70)
		testing.expect_value(t, after, 0)
	}
}

// A non-relay peer_full cannot inflate before/after counts by max over the relay or another peer,
// nor report non-zero beyond counts at the start/end of a list.
@(test)
peer_full_synced_cannot_forge_before_after_counts :: proc(t: ^testing.T) {
	state := seeded(914)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 64)
	defer sim_destroy(&s)
	honest, victim, relay := s.nodes[0], s.nodes[2], s.nodes[3]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 50 {
		sim_put(&s, honest, u64(i))
	}
	sim_link(&s, 0, 3)
	sim_link(&s, 1, 3)
	sim_settle(&s)
	sim_link(&s, 2, 1) // victim <-> mal
	sim_link(&s, 2, 3) // victim <-> relay
	sim_settle(&s)

	ui := sim_client(&s, victim)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 20, {data = true, back = true, counts = true})
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
	before, after := watch_beyond(&victim.node, &ui.watches[0])
	testing.expect_value(t, before, 30)
	testing.expect_value(t, after, 0)

	// Malicious peer sends an updated Synced on the settled watch with huge forged before/after counts.
	to_mal: ^Session
	for l in s.links {
		if l.an == 2 && l.bn == 1 {
			to_mal = l.a
		}
	}
	it := &victim.node.interests[0]
	testing.expect(t, session_input(to_mal, raw_synced(it.id, {settled = true}, ui.watches[0].lo, ui.watches[0].hi, 1_000_000, 2_000_000)))
	sim_drain(ui)
	before, after = watch_beyond(&victim.node, &ui.watches[0])
	testing.expect_value(t, before, 30)
	testing.expect_value(t, after, 0)

	// On a full-list watch with only a malicious peer, before/after are clamped to 0 at list edges.
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_link(&s, 2, 1) // victim <-> mal only
	sim_settle(&s)
	sim_watch(ui, 2, list_lo(list), list_hi(list), 0, {data = true, counts = true})
	to_mal = s.links[0].a
	it2: ^Interest
	for &x in victim.node.interests {
		if x.watch.id == 2 {
			it2 = &x
		}
	}
	testing.expect(t, it2 != nil)
	testing.expect(t, session_input(to_mal, raw_synced(it2.id, {settled = true}, list_lo(list), list_hi(list), 500_000, 600_000)))
	sim_drain(ui)
	b2, a2 := watch_beyond(&victim.node, &ui.watches[1])
	testing.expect_value(t, b2, 0)
	testing.expect_value(t, a2, 0)
	_ = relay
}

// One silent/stalled full peer must not keep a limited window open over the whole list while another confirmed full
// peer has already answered; the confirmed bound applies immediately, keeping settled=false until all upstreams answer.
@(test)
peer_full_synced_one_upstream_silent_still_bounds :: proc(t: ^testing.T) {
	state := seeded(915)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 64)
	defer sim_destroy(&s)
	f0, partial := s.nodes[0], s.nodes[2]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 100 {
		sim_put(&s, f0, u64(i))
	}
	sim_link(&s, 0, 1) // f0 <-> f1
	sim_settle(&s)
	sim_cut(&s, 0)

	keys := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(&f0.node, f0.node.shelf, list_lo(list), list_hi(list))
	for leaf in tree_next(&scan) {
		append(&keys, leaf.key)
	}
	testing.expect_value(t, len(keys), 100)

	// Partial already holds rows 0..4 locally before opening the limited back-watch.
	sim_link(&s, 2, 0)
	sim_settle(&s)
	seed_ui := sim_client(&s, partial)
	sim_watch(seed_ui, 1, list_lo(list), keys[5], 0, {data = true})
	sim_settle(&s)
	sim_drain(seed_ui)
	session_close(seed_ui)
	testing.expect_value(t, store_range(&partial.node.store, list_lo(list), list_hi(list)).count, 5)

	// Connect partial to f1 too; both f0 and f1 are full peers.
	sim_link(&s, 2, 1)
	sim_settle(&s)

	link_f0, link_f1: Sim_Link
	for l in s.links {
		if l.an == 2 && l.bn == 0 {
			link_f0 = l
		} else if l.an == 2 && l.bn == 1 {
			link_f1 = l
		}
	}

	ui := sim_client(&s, partial)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 20, {data = true, back = true, counts = true})

	// f1 hears the ask, and its output is dropped; f0 answers normally.
	_ = sim_pass(&s, link_f1.a, link_f1.b)
	_ = session_output(link_f1.b)
	for _ in 0 ..< 40 {
		sim_pass(&s, link_f0.a, link_f0.b)
		sim_pass(&s, link_f0.b, link_f0.a)
	}

	// Count distinct rows delivered to the local client.
	client_out := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 10 {
		chunk := session_output(ui)
		if len(chunk) == 0 {
			break
		}
		append(&client_out, ..chunk)
		session_sent(ui, len(chunk))
	}
	rows := make(map[Id]bool, 32, context.temp_allocator)
	rd := Reader{buf = client_out[:]}
	for rd.pos < len(rd.buf) && !rd.bad {
		frame := read_bytes(&rd)
		if len(frame) == 0 || Message(frame[0]) != .Cells {
			continue
		}
		f := Reader{buf = frame[1:]}
		_ = read_varint(&f)
		prev: Id
		for f.pos < len(f.buf) && !f.bad {
			c, ok := read_cell(&f, prev)
			if !ok {
				break
			}
			prev = c.row
			rows[c.row] = true
		}
	}

	testing.expect(t, ui.watches[0].lo == keys[80], "confirmed bound must apply immediately even while f1 is silent")
	testing.expect_value(t, len(rows), 20)
	testing.expect_value(t, partial.node.interests[0].waiting, 1)
	testing.expect(t, !ui.watches[0].settled, "watch must stay unsettled until f1 answers or disconnects")
}

// With no relay, a read-only full peer cannot deflate (0, 0) or inflate before/after counts against a writer peer,
// nor inflate counts when it is the only full peer.
@(test)
peer_full_synced_read_only_peer_cannot_deflate_or_inflate_counts :: proc(t: ^testing.T) {
	state := seeded(916)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 1, relays = 0, ring = 64)
	defer sim_destroy(&s)
	// In sim_init, scope 2 is .Signed: nodes[0] has {.Read, .Write}, while nodes[2] has {.Read} only.
	f0, partial := s.nodes[0], s.nodes[3]
	list := List{2 << 32 | 5, 5}
	for i in 0 ..< 100 {
		s.now += 3
		f0.node.now = sim_now(&s, f0)
		body: [24]byte
		put_u64(body[:], list[0])
		put_u64(body[8:], list[1])
		put_u64(body[16:], u64(i))
		_ = node_write(&f0.node, {{node_id(&f0.node, 2), PLACE, .Place, node_stamp(&f0.node), body[:]}})
		free_all(context.temp_allocator)
	}
	sim_link(&s, 0, 2) // f0 <-> ro (both hold 0..99)
	sim_settle(&s)
	sim_cut(&s, 0)

	keys := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(&f0.node, f0.node.shelf, list_lo(list), list_hi(list))
	for leaf in tree_next(&scan) {
		append(&keys, leaf.key)
	}
	testing.expect_value(t, len(keys), 100)

	sim_link(&s, 3, 0) // partial <-> f0 (writer)
	sim_link(&s, 3, 2) // partial <-> ro (read-only)
	sim_settle(&s)

	ui := sim_client(&s, partial)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 20, {data = true, back = true, counts = true})
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
	testing.expect(t, ui.watches[0].lo == keys[80])
	before, after := watch_beyond(&partial.node, &ui.watches[0])
	testing.expect_value(t, before, 80)
	testing.expect_value(t, after, 0)

	to_ro: ^Session
	for l in s.links {
		if l.an == 3 && l.bn == 2 {
			to_ro = l.a
		}
	}
	it := &partial.node.interests[0]

	// Deflation attack: read-only peer sends before=0, after=0 on the settled span.
	testing.expect(t, session_input(to_ro, raw_synced(it.id, {settled = true}, keys[80], list_hi(list), 0, 0)))
	sim_drain(ui)
	before, after = watch_beyond(&partial.node, &ui.watches[0])
	testing.expect_value(t, before, 80)
	testing.expect_value(t, after, 0)

	// Inflation attack: read-only peer sends huge counts.
	testing.expect(t, session_input(to_ro, raw_synced(it.id, {settled = true}, keys[80], list_hi(list), 999_999, 888_888)))
	sim_drain(ui)
	before, after = watch_beyond(&partial.node, &ui.watches[0])
	testing.expect_value(t, before, 80)
	testing.expect_value(t, after, 0)

	// Solo read-only peer: when no writer or relay is connected, read-only peer counts are ignored (local floor stands).
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_link(&s, 3, 2) // partial <-> ro only
	sim_settle(&s)
	sim_watch(ui, 2, list_lo(list), list_hi(list), 20, {data = true, back = true, counts = true})
	sim_settle(&s)
	sim_drain(ui)
	to_ro = s.links[0].a
	it2: ^Interest
	for &x in partial.node.interests {
		if x.watch.id == 2 {
			it2 = &x
		}
	}
	testing.expect(t, it2 != nil)
	testing.expect(t, session_input(to_ro, raw_synced(it2.id, {settled = true}, keys[80], list_hi(list), 555_555, 444_444)))
	sim_drain(ui)
	b2, a2 := watch_beyond(&partial.node, &ui.watches[1])
	testing.expect_value(t, b2, 0)
	testing.expect_value(t, a2, 0)
}

// Neon's core-sweep HIGH 1 (live text): a single member's future-stamped cell in scope 1 advancing
// the relay's and another member's clock must not drop scope 2 live text at +1 min or +13 min, in
// either direction, nor stamp outgoing live frames (or typing_give catch-up) from the poisoned clock.
@(test)
future_cell_does_not_silence_live_text :: proc(t: ^testing.T) {
	state := seeded(118)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	mal, dave, carol, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]

	// Scope 1 has Mal and Dave (plus relay); scope 2 has Dave and Carol, not Mal.
	testing.expect(t, test_amend(&s, dave, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[0].keys.device, s.nodes[0].keys.signer, 2, {})
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 2, {.Read, .Write})
		draft_grant(d, s.nodes[2].keys.device, s.nodes[2].keys.signer, 2, {.Read, .Write})
		draft_revoke(d, s.nodes[0].keys.device, 2)
		draft_revoke(d, s.nodes[2].keys.device, 1)
	}))
	sim_level(&s)
	carol.skew = -2000
	for x in s.nodes {
		x.node.now = sim_now(&s, x)
	}
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)

	// Place a scope 2 row and open live watches for Dave and Carol.
	list2 := List{2 << 32 | 5, 5}
	row2 := node_id(&dave.node, 2)
	place2: [24]byte
	put_u64(place2[:], list2[0])
	put_u64(place2[8:], list2[1])
	put_u64(place2[16:], 1)
	testing.expect(t, node_write(&dave.node, {{row2, PLACE, .Place, node_stamp(&dave.node), place2[:]}}))
	sim_settle(&s)

	dave_ui := sim_client(&s, dave)
	defer session_close(dave_ui)
	carol_ui := sim_client(&s, carol)
	defer session_close(carol_ui)
	sim_watch(dave_ui, 1, list_lo(list2), list_hi(list2), 0, {data = true, live = true})
	sim_watch(carol_ui, 1, list_lo(list2), list_hi(list2), 0, {data = true, live = true})
	sim_settle(&s)
	session_sent(dave_ui, len(session_output(dave_ui)))
	session_sent(carol_ui, len(session_output(carol_ui)))

	send_live_ui :: proc(ui: ^Session, row: Id, piece: u64, body: string) {
		f := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&f, .Live)
		write_pair(&f, row)
		write_u8(&f, u8(DATA))
		write_u64(&f, piece)
		write_varint(&f, 0)
		write_stamp(&f, {})
		append(&f, ..transmute([]byte)body)
		frame_end(&f, at)
		_ = session_input(ui, f[:])
	}
	unwatch_ui :: proc(ui: ^Session, id: u64) {
		f := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&f, .Unwatch)
		write_varint(&f, id)
		frame_end(&f, at)
		_ = session_input(ui, f[:])
	}
	count_live :: proc(ui: ^Session, row: Id, piece: u64) -> (got: int) {
		out := session_output(ui)
		defer session_sent(ui, len(out))
		rd := Reader{buf = out}
		for rd.pos < len(out) {
			frame := read_bytes(&rd)
			if len(frame) == 0 || Message(frame[0]) != .Live {
				continue
			}
			f := Reader{buf = frame[1:]}
			if read_pair(&f, Id) == row && Slot(read_u8(&f)) == DATA && read_u64(&f) == piece {
				got += 1
			}
		}
		return
	}
	advance :: proc(s: ^Sim, dt: u64) {
		s.now += dt
		for x in s.nodes {
			x.node.now = sim_now(s, x)
		}
	}

	// 1. Live typing in scope 2 works in both directions before Mal acts.
	send_live_ui(dave_ui, row2, 1, "before-d")
	send_live_ui(carol_ui, row2, 2, "before-c")
	sim_settle(&s)
	testing.expect_value(t, count_live(carol_ui, row2, 1), 1)
	testing.expect_value(t, count_live(dave_ui, row2, 2), 1)

	// 2. Mal sends one valid scope 1 cell stamped (relay.now + LEAP_MS - 1000) << 16.
	poison_ms := relay.node.now + LEAP_MS - 1000
	mal.node.now = poison_ms
	poison_row := Id{1 << 32 | u64(u32(poison_ms / 1000)), 0xbad1}
	place1: [24]byte
	put_u64(place1[:], 1 << 32 | 5)
	put_u64(place1[8:], 5)
	put_u64(place1[16:], 1)
	testing.expect(t, node_write(&mal.node, {{poison_row, PLACE, .Place, {poison_ms << 16, 0x1234}, place1[:]}}))
	sim_settle(&s)
	testing.expect(t, relay.node.clock >> 16 == poison_ms)
	testing.expect(t, dave.node.clock >> 16 == poison_ms)

	// 3. At +0s, Dave's clock is poison_ms = carol.now + LEAP_MS + 1000 (> LEAP_MS ahead of Carol).
	// Outgoing live frames and typing_give catch-up must stamp from Dave's wall clock, not dave.clock.
	send_live_ui(dave_ui, row2, 3, "at0s-d")
	sim_settle(&s)
	testing.expect_value(t, count_live(carol_ui, row2, 3), 1)

	unwatch_ui(carol_ui, 1)
	sim_settle(&s)
	send_live_ui(dave_ui, row2, 4, "late-d")
	sim_settle(&s)
	sim_watch(carol_ui, 1, list_lo(list2), list_hi(list2), 0, {data = true, live = true})
	sim_settle(&s)
	testing.expect(t, count_live(carol_ui, row2, 4) >= 1)

	// 4. At +1 min and +13 min, scope 2 live typing still reaches both sides through the poisoned relay.
	advance(&s, 60_000)
	send_live_ui(dave_ui, row2, 5, "at1m-d")
	send_live_ui(carol_ui, row2, 6, "at1m-c")
	sim_settle(&s)
	testing.expect_value(t, count_live(carol_ui, row2, 5), 1)
	testing.expect_value(t, count_live(dave_ui, row2, 6), 1)

	advance(&s, 12 * 60_000)
	send_live_ui(dave_ui, row2, 7, "at13m-d")
	send_live_ui(carol_ui, row2, 8, "at13m-c")
	sim_settle(&s)
	testing.expect_value(t, count_live(carol_ui, row2, 7), 1)
	testing.expect_value(t, count_live(dave_ui, row2, 8), 1)

	// 5. A genuinely stale live frame (> LEAP_MS + LIVE_LATE behind receiver wall clock) is still dropped,
	// while an identically sealed fresh live frame on the same signed scope is accepted.
	advance(&s, LEAP_MS + 120_000)
	testing.expect(t, .Signed in roster_scope(&dave.node.roster, 2).flags)
	fresh := Live{
		row   = row2,
		slot  = DATA,
		piece = 9,
		stamp = {dave.node.now << 16, 0xcafebabe},
		body  = transmute([]byte)string("fresh"),
	}
	testing.expect(t, live_seal(&dave.node, keyring_scope(dave.node.keys, 2), true, &fresh))
	_ = send_live(s.links[1].a, &fresh, true)
	sim_settle(&s)
	testing.expect_value(t, count_live(carol_ui, row2, 9), 1)

	stale := Live{
		row   = row2,
		slot  = DATA,
		piece = 10,
		stamp = {(carol.node.now - LEAP_MS - 120_000) << 16, 0xdeadbeef},
		body  = transmute([]byte)string("stale"),
	}
	testing.expect(t, live_seal(&dave.node, keyring_scope(dave.node.keys, 2), true, &stale))
	_ = send_live(s.links[1].a, &stale, true)
	sim_settle(&s)
	testing.expect_value(t, count_live(carol_ui, row2, 10), 0)
}
// MEDIUM 6: A hibernated session revived after its .Read right on a scope was revoked must drop watches and interests
// in that scope, deny the revoked watch, and send the newer roster so it cannot receive live frames or count updates
// for the revoked scope.
@(test)
hibernated_session_load_prunes_revoked_watches_and_sends_newer_roster :: proc(t: ^testing.T) {
	state := seeded(910)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	alice, bob, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	// Place a row in scope 1 and a row in scope 2 so live frames and list counts apply to both.
	list1 := List{1 << 32 | 5, 5}
	list2 := List{2 << 32 | 5, 5}
	row1 := node_id(&alice.node, 1)
	row2 := node_id(&alice.node, 2)
	p1, p2: [24]byte
	put_u64(p1[:], list1[0]); put_u64(p1[8:], list1[1]); put_u64(p1[16:], 10)
	put_u64(p2[:], list2[0]); put_u64(p2[8:], list2[1]); put_u64(p2[16:], 10)
	testing.expect(t, node_write(&alice.node, {{row1, PLACE, .Place, node_stamp(&alice.node), p1[:]}}))
	testing.expect(t, node_write(&alice.node, {{row2, PLACE, .Place, node_stamp(&alice.node), p2[:]}}))
	sim_settle(&s)

	// Bob watches a narrow window inside list1 (scope 1, id=101) and list2 (scope 2, id=102) on the relay,
	// with data, live, and counts enabled so the relay records both s.watches and n.interests.
	lo1, hi1 := Key{list1[0], list1[1], 5, 0, 0}, Key{list1[0], list1[1], 20, 0, 0}
	lo2, hi2 := Key{list2[0], list2[1], 5, 0, 0}, Key{list2[0], list2[1], 20, 0, 0}
	bob_to_relay := s.links[1].a
	bob_at_relay := s.links[1].b
	send_watch(bob_to_relay, 101, lo1, hi1, {live = true, data = true, counts = true}, 0)
	send_watch(bob_to_relay, 102, lo2, hi2, {live = true, data = true, counts = true}, 0)
	sim_settle(&s)

	// Save Bob's relay session while Bob holds .Read in both scopes 1 and 2.
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(bob_at_relay, &saved), "bob's idle relay session should save")

	// Close Bob's relay session (simulating hibernation) and adopt a newer roster on the relay revoking Bob's scope 1.
	session_close(bob_at_relay)
	s.links[1].b = nil
	s.now += 1000
	sim_level(&s)
	d := draft_from(&alice.node.roster, max(alice.node.clock, s.now << 16))
	d.random = sim_random
	draft_revoke(&d, bob.keys.device, 1)
	r2_bytes, ok_r := roster_sign(&alice.keys, s.root, &d, context.temp_allocator)
	testing.expect(t, ok_r)
	testing.expect(t, node_adopt(&alice.node, r2_bytes))
	testing.expect(t, node_adopt(&relay.node, r2_bytes))
	testing.expect(t, relay.node.roster.serial > 1)

	// Revive Bob on the relay under the newer roster.
	revived, ok_load := session_load(&relay.node, saved[:])
	testing.expect(t, ok_load, "bob is still active in scope 2, so session_load must succeed")
	if !ok_load {
		return
	}
	s.links[1].b = revived

	// 1. Revoked scope-1 watch and interest must be filtered out; scope-2 watch and interest must remain.
	has_w1, has_w2 := false, false
	for w in revived.watches {
		if key_scope(w.lo) == 1 {
			has_w1 = true
		}
		if key_scope(w.lo) == 2 {
			has_w2 = true
		}
	}
	testing.expect(t, !has_w1, "revoked scope-1 watch must be pruned by session_load")
	testing.expect(t, has_w2, "allowed scope-2 watch must be preserved by session_load")

	has_it1, has_it2 := false, false
	for &it in relay.node.interests {
		if it.session != revived.id {
			continue
		}
		if key_scope(it.watch.lo) == 1 {
			has_it1 = true
		}
		if key_scope(it.watch.lo) == 2 {
			has_it2 = true
		}
	}
	testing.expect(t, !has_it1, "revoked scope-1 interest must be pruned by session_load")
	testing.expect(t, has_it2, "allowed scope-2 interest must be preserved by session_load")

	// 2. session_load must queue the newer roster and a denied Synced frame for the revoked watch.
	testing.expect_value(t, revived.peer_serial, relay.node.roster.serial)
	out := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 10 {
		chunk := session_output(revived)
		if len(chunk) == 0 {
			break
		}
		append(&out, ..chunk)
		session_sent(revived, len(chunk))
	}
	saw_roster, saw_denied_101 := false, false
	rd := Reader{buf = out[:]}
	for rd.pos < len(rd.buf) && !rd.bad {
		frame := read_bytes(&rd)
		if len(frame) == 0 {
			break
		}
		f := Reader{buf = frame[1:]}
		#partial switch Message(frame[0]) {
		case .Roster:
			serial, ok_s := roster_claims(f.buf, s.space)
			if ok_s && serial == relay.node.roster.serial {
				saw_roster = true
			}
		case .Synced:
			wid := read_varint(&f)
			fl := Synced_Flags(read_u8(&f))
			if wid == 101 && fl.denied {
				saw_denied_101 = true
			}
		}
	}
	testing.expect(t, saw_roster, "session_load must send the newer roster")
	testing.expect(t, saw_denied_101, "session_load must send Synced(denied) for revoked scope-1 watch")

	// 3. Subsequent live frames and list count updates in revoked scope 1 must NOT reach Bob, while scope 2 live does.
	// Send sealed live frames from Alice to the relay for both row1 (scope 1) and row2 (scope 2).
	make_sealed_live :: proc(n: ^Node, row: Id, body: string) -> []byte {
		l := Live{row = row, slot = DATA, piece = 7, offset = 0, stamp = node_stamp(n), body = transmute([]byte)body}
		scope := row_scope(row)
		info := roster_scope(&n.roster, scope)
		_ = live_seal(n, keyring_scope(n.keys, scope), .Signed in info.flags, &l)
		buf := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&buf, .Live)
		write_pair(&buf, l.row)
		write_u8(&buf, u8(l.slot))
		write_u64(&buf, l.piece)
		write_varint(&buf, l.offset)
		write_stamp(&buf, l.stamp)
		append(&buf, ..l.body)
		frame_end(&buf, at)
		return buf[:]
	}
	alice_at_relay := s.links[0].b
	session_input(alice_at_relay, make_sealed_live(&alice.node, row1, "secret-scope-1"))
	session_input(alice_at_relay, make_sealed_live(&alice.node, row2, "allowed-scope-2"))

	// Also add a new row in list1 outside [lo1, hi1) so scope-1 counts change on the relay.
	row1_extra := node_id(&alice.node, 1)
	p1_extra: [24]byte
	put_u64(p1_extra[:], list1[0]); put_u64(p1_extra[8:], list1[1]); put_u64(p1_extra[16:], 100)
	c_extra := Cell{row1_extra, PLACE, .Place, node_stamp(&alice.node), p1_extra[:]}
	testing.expect(t, cell_seal(&alice.keys, &alice.node.roster, &c_extra))
	session_input(alice_at_relay, raw_cells({c_extra}))

	after_out := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 10 {
		chunk := session_output(revived)
		if len(chunk) == 0 {
			break
		}
		append(&after_out, ..chunk)
		session_sent(revived, len(chunk))
	}
	got_live_1, got_live_2, got_synced_101 := false, false, false
	rd2 := Reader{buf = after_out[:]}
	for rd2.pos < len(rd2.buf) && !rd2.bad {
		frame := read_bytes(&rd2)
		if len(frame) == 0 {
			break
		}
		f := Reader{buf = frame[1:]}
		#partial switch Message(frame[0]) {
		case .Live:
			r_id := read_pair(&f, Id)
			if row_scope(r_id) == 1 {
				got_live_1 = true
			}
			if row_scope(r_id) == 2 {
				got_live_2 = true
			}
		case .Synced:
			if read_varint(&f) == 101 {
				got_synced_101 = true
			}
		}
	}
	testing.expect(t, !got_live_1, "revived session must not receive live frames for revoked scope 1")
	testing.expect(t, !got_synced_101, "revived session must not receive count updates for revoked scope 1")
	testing.expect(t, got_live_2, "revived session should still receive live frames for allowed scope 2")
}

// MEDIUM 6 (defense in depth): on_live and tell_counts must enforce .Read directly on the target session even if a
// watch for a revoked scope somehow remains present.
@(test)
on_live_and_tell_counts_enforce_read_right :: proc(t: ^testing.T) {
	state := seeded(911)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	alice := s.nodes[0]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	list1 := List{1 << 32 | 5, 5}
	row1 := node_id(&alice.node, 1)
	p1: [24]byte
	put_u64(p1[:], list1[0]); put_u64(p1[8:], list1[1]); put_u64(p1[16:], 10)
	testing.expect(t, node_write(&alice.node, {{row1, PLACE, .Place, node_stamp(&alice.node), p1[:]}}))
	sim_settle(&s)

	lo1, hi1 := Key{list1[0], list1[1], 5, 0, 0}, Key{list1[0], list1[1], 20, 0, 0}
	send_watch(s.links[1].a, 201, lo1, hi1, {live = true, data = true, counts = true}, 0)
	sim_settle(&s)

	// Strip scope-1 .Read directly from Bob's session grants on the relay while leaving the watch in place.
	bob_at_relay := s.links[1].b
	clear(&bob_at_relay.grants)
	append(&bob_at_relay.grants, Grant{scope = 2, rights = {.Read}, until = 0})

	// 1. Live frame in scope 1 must NOT be forwarded by on_live.
	l := Live{row = row1, slot = DATA, piece = 9, offset = 0, stamp = node_stamp(&alice.node), body = transmute([]byte)string("secret")}
	info1 := roster_scope(&alice.node.roster, 1)
	testing.expect(t, live_seal(&alice.node, keyring_scope(&alice.keys, 1), .Signed in info1.flags, &l))
	live_frame := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&live_frame, .Live)
	write_pair(&live_frame, l.row)
	write_u8(&live_frame, u8(l.slot))
	write_u64(&live_frame, l.piece)
	write_varint(&live_frame, l.offset)
	write_stamp(&live_frame, l.stamp)
	append(&live_frame, ..l.body)
	frame_end(&live_frame, at)
	session_input(s.links[0].b, live_frame[:])

	// 2. Adding a row outside [lo1, hi1) and running tell_counts must NOT queue a Synced count update.
	relay := s.nodes[2]
	row_extra := node_id(&alice.node, 1)
	p_extra: [24]byte
	put_u64(p_extra[:], list1[0]); put_u64(p_extra[8:], list1[1]); put_u64(p_extra[16:], 100)
	c_extra := Cell{row_extra, PLACE, .Place, node_stamp(&alice.node), p_extra[:]}
	testing.expect(t, cell_seal(&alice.keys, &alice.node.roster, &c_extra))
	node_commit(&relay.node, {c_extra}, s.links[0].b)
	tell_counts(bob_at_relay)

	out := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 10 {
		chunk := session_output(bob_at_relay)
		if len(chunk) == 0 {
			break
		}
		append(&out, ..chunk)
		session_sent(bob_at_relay, len(chunk))
	}
	testing.expectf(t, len(out) == 0, "expected no live or count frames for ungranted scope 1, got %d bytes: %x", len(out), out[:])

	// 3. typing_give on a key-holding node must also NOT leak a typed piece in scope 1 to a peer lacking .Read.
	sim_link(&s, 0, 1) // alice <-> bob directly
	sim_settle(&s)
	bob_at_alice := s.links[len(s.links) - 1].a
	send_watch(s.links[len(s.links) - 1].b, 202, lo1, hi1, {live = true, data = true}, 0)
	sim_settle(&s)
	clear(&bob_at_alice.grants)
	append(&bob_at_alice.grants, Grant{scope = 2, rights = {.Read}, until = 0})
	ops := make([dynamic]byte)
	append(&ops, ..transmute([]byte)string("secret-typing"))
	append(&alice.node.typing, Typing{session = 0, mine = true, row = row1, slot = DATA, piece = 11, ops = ops, last = alice.node.now})
	typing_give(bob_at_alice)
	clear(&out)
	for _ in 0 ..< 10 {
		chunk := session_output(bob_at_alice)
		if len(chunk) == 0 {
			break
		}
		append(&out, ..chunk)
		session_sent(bob_at_alice, len(chunk))
	}
	testing.expectf(t, len(out) == 0, "expected typing_give to emit nothing for ungranted scope 1, got %d bytes: %x", len(out), out[:])
}

// MEDIUM 7: an Unwatch for an unknown watch id must not trigger flush_changes, and flushing for a known
// Unwatch or a ring-overflow resync must respect OUT_HIGH and the session's send window.
@(test)
unwatch_unknown_id_does_not_flush_and_known_unwatch_respects_bounds :: proc(t: ^testing.T) {
	state := seeded(907)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	alice, relay := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	bob_at_relay := s.links[1].b
	testing.expect(t, window_held(bob_at_relay) && window_open(bob_at_relay))
	testing.expect(t, len(bob_at_relay.watches) > 0)
	session_sent(bob_at_relay, len(session_output(bob_at_relay)))

	// Stage 160 KiB of sealed Scope 1 cells directly into the relay (from Alice's session) without pumping Bob.
	list := List{1 << 32 | 9, 9}
	place: [24]byte
	put_u64(place[:], list[0])
	put_u64(place[8:], list[1])
	put_u64(place[16:], 1)
	big := make([]byte, 16 << 10, context.temp_allocator)
	for &b, i in big {
		b = byte(i)
	}
	stage_cells :: proc(t: ^testing.T, alice, relay: ^Sim_Node, from: ^Session, place, big: []byte, count: int) {
		for _ in 0 ..< count {
			alice.node.now += 10
			row := node_id(&alice.node, 1)
			c_place := Cell{row, PLACE, .Place, node_stamp(&alice.node), place}
			c_val := Cell{row, DATA, .Value, node_stamp(&alice.node), big}
			testing.expect(t, cell_seal(&alice.keys, &alice.node.roster, &c_place))
			testing.expect(t, cell_seal(&alice.keys, &alice.node.roster, &c_val))
			testing.expect_value(t, node_commit(&relay.node, {c_place, c_val}, from), 2)
		}
	}
	stage_cells(t, alice, relay, s.links[0].b, place[:], big, 10)
	cursor_before := bob_at_relay.cursor
	testing.expect(t, cursor_before < relay.node.events.next)

	send_unwatch :: proc(t: ^testing.T, sess: ^Session, id: u64) {
		f := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&f, .Unwatch)
		write_varint(&f, id)
		frame_end(&f, at)
		testing.expect(t, session_input(sess, f[:]))
	}

	// 1. Unknown-id Unwatch must not flush pending changes even when the window is open and out is empty.
	send_unwatch(t, bob_at_relay, 999_999)
	testing.expect_value(t, bob_at_relay.cursor, cursor_before)
	testing.expect_value(t, len(bob_at_relay.out), 0)

	// 2. Known-id Unwatch with a shut send window must not flush past the window, while still removing the watch.
	bob_at_relay.taken = bob_at_relay.acked + WINDOW_START
	testing.expect(t, !window_open(bob_at_relay))
	scope1_id, scope2_id: u64
	for w in bob_at_relay.watches {
		if key_scope(w.lo) == 1 {
			scope1_id = w.id
		} else if key_scope(w.lo) == 2 {
			scope2_id = w.id
		}
	}
	testing.expect(t, scope1_id != 0 && scope2_id != 0)
	watches_before := len(bob_at_relay.watches)
	send_unwatch(t, bob_at_relay, scope2_id)
	testing.expect_value(t, len(bob_at_relay.watches), watches_before - 1)
	testing.expect_value(t, bob_at_relay.cursor, cursor_before)
	testing.expect_value(t, len(bob_at_relay.out), 0)

	// 3. Even when the session fell off the event ring (missed watched Scope 1 events), flush_changes must not
	// emit resync Recon past a shut window.
	stage_cells(t, alice, relay, s.links[0].b, place[:], big[:64], 40)
	testing.expect(t, bob_at_relay.cursor < relay.node.events.first && bob_at_relay.missed)
	testing.expect(t, flush_changes(bob_at_relay))
	testing.expect_value(t, len(bob_at_relay.out), 0)
	testing.expect(t, bob_at_relay.cursor < relay.node.events.first)

	// 4. With the window open and 160 KiB pending, a known-id Unwatch still stops at OUT_HIGH rather than
	// flushing the entire ring into s.out at once.
	bob_at_relay.acked = bob_at_relay.taken
	bob_at_relay.cursor = relay.node.events.next
	bob_at_relay.missed = false
	stage_cells(t, alice, relay, s.links[0].b, place[:], big, 10)
	send_unwatch(t, bob_at_relay, scope1_id)
	testing.expect(t, len(bob_at_relay.out) >= OUT_HIGH)
	testing.expectf(t, len(bob_at_relay.out) < OUT_HIGH + 32 << 10, "known Unwatch flushed %d bytes beyond OUT_HIGH", len(bob_at_relay.out))
	testing.expect(t, bob_at_relay.cursor < relay.node.events.next)
}

// MEDIUM 7: on_signal, session_recompare, call_out, and post must respect OUT_HIGH and the send window
// when flushing pending changes, and a deferred recompare must complete once the window reopens.
@(test)
flush_changes_callers_respect_out_high_and_window :: proc(t: ^testing.T) {
	state := seeded(908)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 128)
	defer sim_destroy(&s)
	alice, bob, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	bob_at_relay := s.links[1].b
	alice_at_relay := s.links[0].b
	session_sent(bob_at_relay, len(session_output(bob_at_relay)))

	list := List{1 << 32 | 10, 10}
	place: [24]byte
	put_u64(place[:], list[0])
	put_u64(place[8:], list[1])
	put_u64(place[16:], 1)
	big := make([]byte, 16 << 10, context.temp_allocator)
	for _ in 0 ..< 10 {
		alice.node.now += 10
		row := node_id(&alice.node, 1)
		c_place := Cell{row, PLACE, .Place, node_stamp(&alice.node), place[:]}
		c_val := Cell{row, DATA, .Value, node_stamp(&alice.node), big}
		testing.expect(t, cell_seal(&alice.keys, &alice.node.roster, &c_place))
		testing.expect(t, cell_seal(&alice.keys, &alice.node.roster, &c_val))
		testing.expect_value(t, node_commit(&relay.node, {c_place, c_val}, alice_at_relay), 2)
	}

	// Shut Bob's send window at the relay.
	bob_at_relay.taken = bob_at_relay.acked + WINDOW_START
	testing.expect(t, !window_open(bob_at_relay))
	cursor_before := bob_at_relay.cursor
	testing.expect(t, cursor_before < relay.node.events.next)

	// 1. on_signal forwarding at the relay must not flush 160 KiB of pending changes past Bob's shut window.
	sig := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&sig, .Signal)
	append(&sig, ..bob.keys.device[:])
	write_u8(&sig, u8(Post.Plain))
	append(&sig, ..transmute([]byte)string("ping"))
	frame_end(&sig, at)
	testing.expect(t, session_input(alice_at_relay, sig[:]))
	testing.expect_value(t, bob_at_relay.cursor, cursor_before)
	testing.expectf(t, len(bob_at_relay.out) < 256, "on_signal flushed %d bytes past shut window", len(bob_at_relay.out))
	clear(&bob_at_relay.out)
	bob_at_relay.sent = 0

	// 2. session_recompare (both direct and via pump) must defer when the window is shut, then complete once open.
	bob_at_relay.recompare = true
	session_recompare(bob_at_relay)
	testing.expect_value(t, bob_at_relay.cursor, cursor_before)
	testing.expect_value(t, len(bob_at_relay.out), 0)
	testing.expect(t, bob_at_relay.recompare)

	out := session_output(bob_at_relay)
	testing.expect_value(t, len(out), 0)
	testing.expect_value(t, bob_at_relay.cursor, cursor_before)
	testing.expect(t, bob_at_relay.recompare)

	// Reopen the window: pumping must drain changes in OUT_HIGH chunks and complete recompare.
	bob_at_relay.acked = bob_at_relay.taken
	for _ in 0 ..< 16 {
		chunk := session_output(bob_at_relay)
		if len(chunk) == 0 && !bob_at_relay.recompare {
			break
		}
		session_sent(bob_at_relay, len(chunk))
		bob_at_relay.acked = bob_at_relay.taken
	}
	testing.expect(t, !bob_at_relay.recompare)
	testing.expect_value(t, bob_at_relay.cursor, relay.node.events.next)

	// 3. Direct peer session: call_out and post must also respect OUT_HIGH / shut window.
	sim_link(&s, 0, 1)
	sim_settle(&s)
	to_bob := s.links[2].a
	testing.expect(t, to_bob.peer == bob.keys.device && window_held(to_bob))
	session_sent(to_bob, len(session_output(to_bob)))

	for _ in 0 ..< 10 {
		alice.node.now += 10
		row := node_id(&alice.node, 1)
		testing.expect(t, node_write(&alice.node, {
			{row, PLACE, .Place, node_stamp(&alice.node), place[:]},
			{row, DATA, .Value, node_stamp(&alice.node), big},
		}))
	}
	to_bob.taken = to_bob.acked + WINDOW_START
	testing.expect(t, !window_open(to_bob))
	direct_cursor := to_bob.cursor
	testing.expect(t, direct_cursor < alice.node.events.next)

	call_id := node_call(&alice.node, bob.keys.device, 1, transmute([]byte)string("hello"))
	testing.expect(t, call_id != 0)
	testing.expect_value(t, to_bob.cursor, direct_cursor)
	testing.expectf(t, len(to_bob.out) < 512, "call_out flushed %d bytes past shut window", len(to_bob.out))

	post(to_bob, bob.keys.device, .Plain, transmute([]byte)string("hello"))
	testing.expect_value(t, to_bob.cursor, direct_cursor)
	testing.expectf(t, len(to_bob.out) < 1024, "post flushed %d bytes past shut window", len(to_bob.out))
}


// LOW 8: rolling back a lazy store step whose ring pushes overflowed past t.ring must trim r.gone entries
// at or past the restored r.first (and clamp r.known if r.gone wrapped during the rolled-back step).
@(test)
store_end_rollback_trims_ring_gone :: proc(t: ^testing.T) {
	d: Slow_Disk
	defer slow_disk_destroy(&d)
	s: Store
	testing.expect(t, store_open(&s, slow_disk(&d), ring = 4))
	defer store_close(&s)
	d.store = &s

	empty: Places
	// Fill the 4-slot ring with committed events from origin 1 (indices 0..3).
	for i in 0 ..< 4 {
		ring_push(&s.events, {row = {1, u64(i + 1)}, origin = 1}, &empty, &empty)
	}
	testing.expect_value(t, s.events.first, u64(0))
	testing.expect_value(t, s.events.next, u64(4))

	// A step pushes 6 events from origin 2 (indices 4..9), evicting 0..3 (origin 1) and 4..5 (origin 2), then rolls back.
	st := store_begin(&s)
	for i in 0 ..< 6 {
		ring_push(&s.events, {row = {1, u64(100 + i)}, origin = 2}, &empty, &empty)
	}
	testing.expect_value(t, s.events.first, u64(6))
	testing.expect_value(t, len(s.events.gone), 2)
	store_end(&s, &st, false)

	testing.expect_value(t, s.events.next, u64(4))
	testing.expect_value(t, s.events.first, u64(4))
	for g in s.events.gone {
		testing.expectf(t, g.from < s.events.first, "stale r.gone entry from=%d >= r.first=%d", g.from, s.events.first)
	}
	// Indices 0..3 were all from origin 1; origin 1 must not be told it missed an origin-2 event from the rolled-back step.
	testing.expect(t, !ring_lost(&s.events, 0, 1))

	// Also verify r.known stays <= r.first if a rolled-back step causes r.gone to truncate at 1024 entries.
	st2 := store_begin(&s)
	for i in 0 ..< 1100 {
		ring_push(&s.events, {row = {1, u64(1000 + i)}, origin = u32(2 + (i % 2))}, &empty, &empty)
	}
	testing.expect(t, s.events.known > 4)
	store_end(&s, &st2, false)
	testing.expect_value(t, s.events.next, u64(4))
	testing.expect_value(t, s.events.first, u64(4))
	testing.expect_value(t, len(s.events.gone), 0)
	testing.expect_value(t, s.events.known, s.events.first)
}


// What one frame from a peer has this end say, or queue, is bounded by the frame, however it is made: a row named over
// and over in a Want, rows of many cells, a comparison of what this end never asked for, and what is said over and
// over of a comparison. (Neon 2's hunt of 90f2546, HIGH 3.)
@(private)
Bounded :: struct {
	s:    Sim,
	a:    ^Sim_Node,
	at:   ^Session,
	list: List,
	body: [24]byte,
}

@(private)
bounded_init :: proc(t: ^testing.T, b: ^Bounded) {
	sim_init(t, &b.s, 1, 1, 0, 64)
	sim_level(&b.s)
	b.a = b.s.nodes[0]
	sim_link(&b.s, 1, 0)
	sim_settle(&b.s)
	b.at = b.s.links[0].b // the full replica's end; its peer, partial, is asked for nothing
	testing.expect(t, !b.at.peer_full)
	b.list = {1 << 32 | 5, 5}
	put_u64(b.body[:], b.list[0])
	put_u64(b.body[8:], b.list[1])
}

// A row of so many cells: listed, each is 18 bytes.
@(private)
bounded_row :: proc(t: ^testing.T, b: ^Bounded, cells: int) -> Id {
	a := b.a
	row := node_id(&a.node, 1)
	put := make([dynamic]Cell, context.temp_allocator)
	append(&put, Cell{row, PLACE, .Place, node_stamp(&a.node), b.body[:]})
	for i in 0 ..< cells {
		append(&put, Cell{row, DATA + Slot(i), .Value, node_stamp(&a.node), transmute([]byte)string("x")})
	}
	testing.expect(t, node_write(&a.node, put[:]))
	return row
}

// A Want of each row, `times` over, saying it holds one cell newer than any there: so that it is to be sent what it
// lacks, and the row wanted back, listed.
@(private)
bounded_want :: proc(rows: []Id, times: int) -> []byte {
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Want)
	write_u8(&w, 0)
	write_varint(&w, u64(len(rows) * times))
	for _ in 0 ..< times {
		for row in rows {
			write_pair(&w, row)
			write_varint(&w, 1)
			append(&w, u8(Kind.Value), u8(DATA))
			write_stamp(&w, {1 << 60, 999})
		}
	}
	frame_end(&w, at)
	return w[:]
}

@(private)
bounded_tasks :: proc(s: ^Session, kind: type_of(Task{}.kind)) -> (n: int) {
	for t in s.tasks[s.task_head:] {
		n += int(t.kind == kind)
	}
	for t in s.first[s.first_head:] {
		n += int(t.kind == kind)
	}
	return
}

@(test)
a_row_wanted_over_and_over_is_said_of_once :: proc(t: ^testing.T) {
	state := seeded(145)
	context.random_generator = rand.default_random_generator(&state)
	b: Bounded
	bounded_init(t, &b)
	defer sim_destroy(&b.s)
	row := bounded_row(t, &b, 200)
	want := bounded_want({row}, 1000)
	out, cells := len(b.at.out), bounded_tasks(b.at, .Cell)
	testing.expect(t, session_input(b.at, want))
	// Once: its cells but the one it says it holds, sent; and the row wanted back, listed, once.
	testing.expectf(t, bounded_tasks(b.at, .Cell) - cells <= 1, "%d runs of cells queued, of one row", bounded_tasks(b.at, .Cell) - cells)
	testing.expectf(t, len(b.at.out) - out <= 201 * CELL_LISTED + 64, "%d bytes said of a Want of %d, of one row", len(b.at.out) - out, len(want))
	sim_settle(&b.s)
}

@(test)
rows_of_many_cells_are_wanted_whole :: proc(t: ^testing.T) {
	state := seeded(146)
	context.random_generator = rand.default_random_generator(&state)
	b: Bounded
	bounded_init(t, &b)
	defer sim_destroy(&b.s)
	rows: [64]Id
	for &row in rows {
		row = bounded_row(t, &b, 200)
	}
	// Listed, they would be 64 times 200 cells; past OUT_HIGH waiting, each is wanted whole, at a few bytes.
	want := bounded_want(rows[:], 1)
	out := len(b.at.out)
	testing.expect(t, session_input(b.at, want))
	grown := len(b.at.out) - out
	testing.expectf(t, grown <= OUT_HIGH + len(want), "%d bytes said of a Want of %d", grown, len(want))
	// And once that much waits, what any more says is no more than it.
	out = len(b.at.out)
	testing.expect(t, session_input(b.at, want))
	testing.expectf(t, len(b.at.out) - out <= len(want), "%d bytes said of a Want of %d", len(b.at.out) - out, len(want))
	sim_settle(&b.s)
}

// A comparison said to be of data this end owns, of what it never asked for: answered as level, at once, and nothing
// wanted, nor sent.
@(test)
what_was_not_asked_for_is_not_compared :: proc(t: ^testing.T) {
	state := seeded(147)
	context.random_generator = rand.default_random_generator(&state)
	b: Bounded
	bounded_init(t, &b)
	defer sim_destroy(&b.s)
	row := bounded_row(t, &b, 200)
	recon := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&recon, .Recon)
	write_varint(&recon, 99999 << 1 | 1)
	write_key(&recon, scope_lo(1))
	write_key(&recon, scope_hi(1))
	append(&recon, u8(Part.List))
	write_varint(&recon, 1)
	write_key_delta(&recon, {}, place_key(b.list, 0, row))
	write_u64(&recon, 12345) // not as it is
	frame_end(&recon, at)
	out, tasks := len(b.at.out), tasks_pending(b.at)
	testing.expect(t, session_input(b.at, recon[:]))
	said := b.at.out[out:]
	testing.expectf(t, len(said) <= len(recon), "%d bytes said of a Recon of %d", len(said), len(recon))
	testing.expect_value(t, tasks_pending(b.at), tasks)
	for len(said) > 0 {
		r := Reader{buf = said}
		n := int(read_varint(&r))
		testing.expectf(t, Message(said[r.pos]) == .Recon, "%v said", Message(said[r.pos]))
		said = said[r.pos + n:]
	}
	sim_settle(&b.s)
}

// What says, over and over, that a comparison is over, or what this end has none of, has it queue no more than so much.
@(test)
a_comparison_said_over_and_over_queues_little :: proc(t: ^testing.T) {
	state := seeded(148)
	context.random_generator = rand.default_random_generator(&state)
	b: Bounded
	bounded_init(t, &b)
	defer sim_destroy(&b.s)
	row := bounded_row(t, &b, 1)
	watch := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&watch, .Watch)
	write_varint(&watch, 1)
	flags := Watch_Flags{data = true, known = true} // holding something: compared
	append(&watch, u8(flags))
	write_key(&watch, scope_lo(1))
	write_key(&watch, scope_hi(1))
	write_varint(&watch, 0)
	write_varint(&watch, 1)
	write_pair(&watch, Print{})
	frame_end(&watch, at)
	testing.expect(t, session_input(b.at, watch[:]))
	name := sim_compared(t, b.at, 1)

	// That it is level, 5000 times: said to be once.
	level := make([dynamic]byte, context.temp_allocator)
	at = frame_begin(&level, .Recon)
	write_varint(&level, name << 1)
	write_key(&level, scope_lo(1))
	frame_end(&level, at)
	synced := bounded_tasks(b.at, .Synced)
	for _ in 0 ..< 5000 {
		testing.expect(t, session_input(b.at, level[:]))
	}
	testing.expectf(t, bounded_tasks(b.at, .Synced) - synced <= 1, "%d said to be level, of one comparison", bounded_tasks(b.at, .Synced) - synced)
	testing.expect(t, session_input(b.at, watch[:])) // compared afresh, by another name
	name = sim_compared(t, b.at, 1)

	// That it holds nothing of ranges about the row, each shifted a little from the last, so that none sends all of the next.
	tasks := tasks_pending(b.at)
	lo, hi := scope_lo(1), key_next(place_key(b.list, 0, row))
	for _ in 0 ..< TASKS_HELD + 1000 {
		lo, hi = key_next(lo), key_next(hi)
		f := make([dynamic]byte, context.temp_allocator)
		at = frame_begin(&f, .Recon)
		write_varint(&f, name << 1)
		write_key(&f, lo)
		write_key(&f, hi)
		append(&f, u8(Part.Print))
		write_varint(&f, 0)
		write_pair(&f, Print{})
		frame_end(&f, at)
		testing.expect(t, session_input(b.at, f[:]))
		free_all(context.temp_allocator)
	}
	testing.expectf(t, tasks_pending(b.at) - tasks <= TASKS_HELD + 1, "%d queued of ranges it holds nothing of", tasks_pending(b.at) - tasks)
	testing.expectf(t, tasks_pending(b.at) - tasks >= TASKS_HELD, "%d queued of ranges it holds nothing of: the test does not test", tasks_pending(b.at) - tasks)
	clear(&b.at.tasks)
	clear(&b.at.first)
	clear(&b.at.fills[0])
	clear(&b.at.fills[1])
	clear(&b.at.queued[0])
	clear(&b.at.queued[1])
	b.at.task_head, b.at.first_head, b.at.fills_head, b.at.peer_tasks = 0, 0, {}, 0
	b.at.fill_stale = {b.at.fill_ready, b.at.fill_ready}
}

// A row offered as older than it is, over and over, is sent back once while it is still to be.
@(test)
the_stale_are_told_once :: proc(t: ^testing.T) {
	state := seeded(149)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	row := node_id(&b.node, 1)
	olds: [1000]Cell
	for &old in olds {
		old = {row, DATA, .Value, node_stamp(&b.node), nil}
		testing.expect(t, cell_seal(&b.keys, &b.node.roster, &old))
	}
	c := Cell{row, DATA, .Value, node_stamp(&a.node), nil}
	c.stamp.time += 1 << 20
	testing.expect(t, cell_seal(&a.keys, &a.node.roster, &c))
	store_commit(&a.node.store, {c})
	at_a := s.links[0].b
	before := tasks_pending(at_a)
	for &old, i in olds {
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Cells)
		write_varint(&w, at_a.seq_in + 1) // each frame its own
		write_cell(&w, &old, false)
		frame_end(&w, at)
		testing.expectf(t, session_input(at_a, w[:]), "frame %d refused", i)
	}
	testing.expect_value(t, tasks_pending(at_a) - before, 1)
}

// However it came to be owed so much by peer frames, a peer past TASKS_MAX is ended; own tasks do not count toward it.
@(test)
owed_too_much_ends :: proc(t: ^testing.T) {
	state := seeded(150)
	context.random_generator = rand.default_random_generator(&state)
	b: Bounded
	bounded_init(t, &b)
	defer sim_destroy(&b.s)
	row1 := bounded_row(t, &b, 1)
	row2 := bounded_row(t, &b, 1)
	// Own (non-peer) tasks above TASKS_MAX do not trip the backstop.
	base := len(b.at.tasks)
	resize(&b.at.tasks, base + TASKS_MAX)
	testing.expect(t, session_input(b.at, bounded_want({row1}, 1)))
	testing.expect_value(t, b.at.fault, Fault.None)
	// Peer-queued tasks past TASKS_MAX still end the session with Fault.Failed.
	b.at.peer_tasks = TASKS_MAX
	testing.expect(t, !session_input(b.at, bounded_want({row2}, 1)))
	testing.expect_value(t, b.at.fault, Fault.Failed)
	clear(&b.at.tasks)
	b.at.task_head, b.at.peer_tasks = 0, 0
}

// A device with more than TASKS_MAX of its own offline rows still syncs all of them when it reaches a full replica:
// TASKS_MAX counts only tasks queued by peer frames, never the node's own outbox or its pushes.
@(test)
big_outbox_syncs_past_tasks_max :: proc(t: ^testing.T) {
	state := seeded(154)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 64)
	defer sim_destroy(&s)
	server, phone := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	N :: 140_000
	#assert(N > TASKS_MAX)
	batch := make([dynamic]Cell, 0, 500)
	defer delete(batch)
	places := make([][24]byte, 500)
	defer delete(places)
	for base := 0; base < N; base += 500 {
		clear(&batch)
		count := min(500, N - base)
		for i in 0 ..< count {
			idx := u64(base + i + 1)
			row := Id{1 << 32 | 1, idx}
			put_u64(places[i][0:], list[0])
			put_u64(places[i][8:], list[1])
			put_u64(places[i][16:], idx)
			append(&batch, Cell{row, PLACE, .Place, node_stamp(&phone.node), places[i][:]})
		}
		testing.expect(t, node_write(&phone.node, batch[:]))
		free_all(context.temp_allocator)
	}
	sim_link(&s, 1, 0)
	ps, ss := s.links[0].a, s.links[0].b
	// Complete the Hello exchange: phone's on_hello calls outbox_send, queueing all N > TASKS_MAX rows at once.
	_ = sim_pass(&s, ps, ss)
	_ = sim_pass(&s, ss, ps)
	testing.expect_value(t, ps.fault, Fault.None)
	testing.expect(t, !ps.closing)
	testing.expectf(t, tasks_pending(ps) >= N, "expected outbox_send to queue at least %d tasks, got %d", N, tasks_pending(ps))
	testing.expect_value(t, ps.peer_tasks, 0)
	sim_settle(&s)
	testing.expect_value(t, ps.fault, Fault.None)
	testing.expect(t, !ps.closing)
	testing.expect_value(t, ps.peer_tasks, 0)
	testing.expect_value(t, ss.peer_tasks, 0)
	got := store_range(&server.node.store, list_lo(list), list_hi(list)).count
	testing.expect_value(t, got, N)
	scan := tree_scan(&phone.node, phone.node.outbox, KEY_MIN, KEY_MAX)
	_, remaining := tree_next(&scan)
	testing.expect(t, !remaining, "outbox should be empty once all rows are acknowledged")
}

// Neon core sweep HIGH 2b: a revoked writer (or any writer) with a closed epoch key cannot erase
// another author's .Piece by sending an empty .Bundle naming that piece's stamp, nor stamp a .Bundle
// past its grant end. Honest single-level and nested bundles still work and replicas converge
// identically regardless of arrival order.
@(test)
sweep_2b_cross_author_bundle_erases_others_pieces :: proc(t: ^testing.T) {
	state := seeded(202)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 4, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	alice, bob, carol, dave, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3], s.nodes[4]
	sim_level(&s)
	for i in 0 ..< 3 {
		sim_link(&s, i, 4)
	}
	sim_settle(&s)

	// 1. Alice writes "alice-precious-text" as a .Piece in Scope 2 (.Signed, epoch 1).
	row := node_id(&alice.node, 2)
	place: [24]byte
	tag := list_tag(keyring_scope(&alice.keys, 2), "docs")
	put_u64(place[:], tag[0])
	put_u64(place[8:], tag[1])
	text: Text
	defer text_destroy(&text)
	text_insert(&text, 0, transmute([]byte)string("alice-precious-text"), 101)
	piece_stamp := node_stamp(&alice.node)
	piece_body, _ := text_close(&text, piece_stamp)
	alice_piece := Cell{row, DATA, .Piece, piece_stamp, piece_body}
	testing.expect(t, node_write(&alice.node, {{row, PLACE, .Place, node_stamp(&alice.node), place[:]}, alice_piece}))
	sim_settle(&s)

	// Bob saves his closed epoch-1 keyring and pre-revocation roster.
	bob_old_keys_bytes := keyring_save(&bob.keys)
	bob_old_keys: Keyring
	keyring_init(&bob_old_keys, bob.secret)
	testing.expect(t, keyring_load(&bob_old_keys, bob_old_keys_bytes))
	defer keyring_destroy(&bob_old_keys)
	bob_old_roster, rok := roster_parse(bob.node.roster.bytes, s.space)
	testing.expect(t, rok)
	defer roster_destroy(&bob_old_roster)

	// 2. Owner revokes Bob from Scope 2 (keeping Scope 1) and rotates Scope 2 to epoch 2; advance +60 s.
	s.now += 1000
	sim_level(&s)
	testing.expect(t, test_amend(&s, alice, proc(s: ^Sim, d: ^Draft) {
		draft_revoke(d, s.nodes[1].keys.device, 2)
	}))
	sim_settle(&s)

	bob_until: u64
	for g in roster_member(&alice.node.roster, bob.keys.device).grants {
		if g.scope == 2 && .Write in g.rights {
			bob_until = max(bob_until, g.until)
		}
	}
	testing.expect(t, bob_until > 0)

	s.now += 60_000
	sim_level(&s)

	inject_cells :: proc(link: ^Sim_Link, from_a: bool, cells: []Cell) -> bool {
		sender := link.a if from_a else link.b
		receiver := link.b if from_a else link.a
		sender.seq_out += 1
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Cells)
		write_varint(&w, sender.seq_out)
		for &c, i in cells {
			write_cell(&w, &c, i > 0 && cells[i - 1].row == c.row)
		}
		frame_end(&w, at)
		return session_input(receiver, w[:])
	}

	// Find Relay's link from Bob (links[1] connects nodes[1]=bob to nodes[3]=relay; b is relay's end).
	bob_relay := &s.links[1]
	testing.expect(t, bob_relay.b.peer == bob.keys.device)

	// 3. Exact repro: Bob seals an empty .Bundle stamped at now (>> g.until) naming [alice_piece.stamp]
	// under his closed epoch-1 key, and sends it through the relay.
	empty_clear := make([dynamic]byte, context.temp_allocator)
	write_u32(&empty_clear, 1)
	write_stamp(&empty_clear, alice_piece.stamp)
	evil_now := Cell{row, DATA, .Bundle, node_stamp(&bob.node), empty_clear[:]}
	testing.expect(t, evil_now.stamp.time > bob_until)
	testing.expect(t, cell_valid(&evil_now) && cell_seal(&bob_old_keys, &bob_old_roster, &evil_now, 1))
	testing.expect(t, inject_cells(bob_relay, true, {evil_now}))
	sim_settle(&s)

	// Expected: Alice's piece survives on Alice, Carol, and Relay; rebuilt text is intact; not refused.
	for x in ([]^Sim_Node{alice, carol, relay}) {
		_, present := store_cell(&x.node.store, row, DATA, .Piece, alice_piece.stamp)
		testing.expectf(t, present, "alice_piece erased on node (relay=%v)", x.relay)
		_, evil_taken := store_cell(&x.node.store, row, DATA, .Bundle, evil_now.stamp)
		testing.expectf(t, !evil_taken, "empty post-revocation bundle stored (relay=%v)", x.relay)
		testing.expectf(t, !slot_refuses(&x.node.store, row, DATA, .Piece, alice_piece.stamp), "slot_refuses(alice_piece) on node (relay=%v)", x.relay)
	}
	for x in ([]^Sim_Node{alice, carol}) {
		rebuilt, _ := tidy_read(x, row)
		testing.expect_value(t, rebuilt, "alice-precious-text")
	}

	// 4. Backdated empty .Bundle (c.stamp == g.until, empty `as`): refused by Relay and key-holding replicas.
	evil_back := Cell{row, DATA, .Bundle, {bob_until, 0xbad1}, empty_clear[:]}
	testing.expect(t, cell_valid(&evil_back) && cell_seal(&bob_old_keys, &bob_old_roster, &evil_back, 1))
	testing.expect(t, inject_cells(bob_relay, true, {evil_back}))
	sim_settle(&s)
	for x in ([]^Sim_Node{alice, carol, relay}) {
		_, present := store_cell(&x.node.store, row, DATA, .Piece, alice_piece.stamp)
		testing.expect(t, present)
		_, taken := store_cell(&x.node.store, row, DATA, .Bundle, evil_back.stamp)
		testing.expect(t, !taken)
	}

	// 5. Backdated 2-name cover .Bundle naming [alice_piece.stamp, bob_piece.stamp] with ONLY bob_piece in payload:
	// rejected on open (and by length on relay) because alice_piece.stamp is missing from the opened body.
	cover_body := make([dynamic]byte, context.temp_allocator)
	write_u32(&cover_body, 2)
	bob_cover_stamp := Stamp{alice_piece.stamp.time + 1, 0xbad3}
	write_stamp(&cover_body, alice_piece.stamp)
	write_stamp(&cover_body, bob_cover_stamp)
	write_stamp(&cover_body, bob_cover_stamp)
	write_u64(&cover_body, 99)
	write_bytes(&cover_body, transmute([]byte)string(""))
	evil_cover := Cell{row, DATA, .Bundle, {bob_until, 0xbad4}, cover_body[:]}
	testing.expect(t, !bundle_body_valid(evil_cover.body))
	testing.expect(t, cell_valid(&evil_cover) && cell_seal(&bob_old_keys, &bob_old_roster, &evil_cover, 1))
	testing.expect(t, inject_cells(bob_relay, true, {evil_cover}))
	sim_settle(&s)
	for x in ([]^Sim_Node{alice, carol, relay}) {
		_, present := store_cell(&x.node.store, row, DATA, .Piece, alice_piece.stamp)
		testing.expect(t, present)
		_, taken := store_cell(&x.node.store, row, DATA, .Bundle, evil_cover.stamp)
		testing.expect(t, !taken)
	}

	// 6. Backdated empty .Bundle with 64-byte padded `as` (cannot be rejected by length alone on keyless relay):
	// key-holding replicas still refuse it on open, and converge identically in BOTH arrival orders.
	pad_as := make([]byte, MAX_AS, context.temp_allocator)
	for &b in pad_as {
		b = 'x'
	}
	evil_padded := Cell{row, DATA, .Bundle, {bob_until, 0xbad2}, empty_clear[:]}
	testing.expect(t, cell_valid(&evil_padded) && cell_seal(&bob_old_keys, &bob_old_roster, &evil_padded, 1, pad_as))
	// Send directly to Alice (who already holds alice_piece):
	sim_link(&s, 1, 0)
	bob_alice := &s.links[len(s.links) - 1]
	sim_settle(&s)
	testing.expect(t, inject_cells(bob_alice, true, {evil_padded}))
	sim_settle(&s)
	_, alice_present := store_cell(&alice.node.store, row, DATA, .Piece, alice_piece.stamp)
	_, alice_evil := store_cell(&alice.node.store, row, DATA, .Bundle, evil_padded.stamp)
	testing.expect(t, alice_present && !alice_evil)
	rebuilt_a, _ := tidy_read(alice, row)
	testing.expect_value(t, rebuilt_a, "alice-precious-text")

	// Send evil_padded to dave FIRST (before dave has ever seen alice_piece): dave adopts the revoking roster,
	// refuses evil_padded on open, and then receives alice_piece from alice and converges identically.
	testing.expect(t, node_adopt(&dave.node, alice.node.roster.bytes))
	sim_link(&s, 1, 3)
	bob_dave := &s.links[len(s.links) - 1]
	sim_settle(&s)
	testing.expect(t, inject_cells(bob_dave, true, {evil_padded}))
	sim_settle(&s)
	_, dave_evil := store_cell(&dave.node.store, row, DATA, .Bundle, evil_padded.stamp)
	testing.expect(t, !dave_evil)
	testing.expect(t, !slot_refuses(&dave.node.store, row, DATA, .Piece, alice_piece.stamp))
	sim_link(&s, 0, 3)
	sim_settle(&s)
	_, dave_present := store_cell(&dave.node.store, row, DATA, .Piece, alice_piece.stamp)
	testing.expect(t, dave_present)
	rebuilt_d, _ := tidy_read(dave, row)
	testing.expect_value(t, rebuilt_d, "alice-precious-text")

	// Send evil_padded to relay (keyless: cannot open padded ciphertext), then settle; Alice, Carol, and Dave
	// all refuse evil_padded and keep alice_piece, and new honest writes still replicate through Relay.
	testing.expect(t, inject_cells(&s.links[1], true, {evil_padded}))
	sim_settle(&s)
	for x in ([]^Sim_Node{alice, carol, dave}) {
		_, present := store_cell(&x.node.store, row, DATA, .Piece, alice_piece.stamp)
		_, taken := store_cell(&x.node.store, row, DATA, .Bundle, evil_padded.stamp)
		testing.expect(t, present && !taken)
		rebuilt, _ := tidy_read(x, row)
		testing.expect_value(t, rebuilt, "alice-precious-text")
	}

	// 7. Honest 1-level and nested 2-level bundles still work and compact cleanly across all replicas & Relay.
	row2 := node_id(&alice.node, 2)
	t2: Text
	defer text_destroy(&t2)
	text_insert(&t2, 0, transmute([]byte)string("hello"), 201)
	s1 := node_stamp(&alice.node)
	b1, _ := text_close(&t2, s1)
	p1 := Cell{row2, DATA, .Piece, s1, b1}
	text_insert(&t2, 5, transmute([]byte)string(" world"), 202)
	s2 := node_stamp(&alice.node)
	b2, _ := text_close(&t2, s2)
	p2 := Cell{row2, DATA, .Piece, s2, b2}
	text_insert(&t2, 11, transmute([]byte)string("!"), 203)
	s3 := node_stamp(&alice.node)
	b3, _ := text_close(&t2, s3)
	p3 := Cell{row2, DATA, .Piece, s3, b3}
	testing.expect(t, node_write(&alice.node, {{row2, PLACE, .Place, node_stamp(&alice.node), place[:]}, p1, p2, p3}))
	sim_settle(&s)

	bundle1 := text_bundle({p1, p2}, context.temp_allocator)
	bundle1.stamp = node_stamp(&alice.node)
	testing.expect(t, node_write(&alice.node, {bundle1}))
	sim_settle(&s)
	bundle2 := text_bundle({bundle1, p3}, context.temp_allocator)
	bundle2.stamp = node_stamp(&alice.node)
	testing.expect(t, node_write(&alice.node, {bundle2}))
	sim_settle(&s)
	for x in ([]^Sim_Node{alice, carol}) {
		rebuilt, cells := tidy_read(x, row2)
		testing.expect_value(t, rebuilt, "hello world!")
		testing.expect_value(t, cells, 1) // bundle2 absorbed bundle1 + p3
	}
	_, b1_on_relay := store_cell(&relay.node.store, row2, DATA, .Bundle, bundle1.stamp)
	_, b2_on_relay := store_cell(&relay.node.store, row2, DATA, .Bundle, bundle2.stamp)
	testing.expect(t, !b1_on_relay && b2_on_relay)
}

// Neon core sweep HIGH 2c: after .Vouch is revoked from a member (even while it retains .Write),
// it cannot impersonate arbitrary subjects (e.g. "ceo-ann") by backdating new rows to <= vouch_until.
// Every replica decides identically regardless of arrival order; honest vouched rows work while .Vouch is held.
@(test)
sweep_2c_revoked_vouch_impersonates_forever :: proc(t: ^testing.T) {
	state := seeded(203)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	owner, srv, reader_node := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_level(&s)
	for i in 0 ..< 3 {
		sim_link(&s, i, 3)
	}
	sim_settle(&s)

	hear :: proc(t: ^testing.T, s: ^Sim, all: ..^Reader_Client) {
		for _ in 0 ..< 3 {
			sim_settle(s)
			for c in all {
				reader_hear(t, c)
			}
		}
	}

	// 1. Grant Server {.Read, .Write, .Vouch} in Scope 2 (.Signed) and set subjects.
	testing.expect(t, test_amend(&s, owner, proc(s: ^Sim, d: ^Draft) {
		for &m in d.members {
			switch m.device {
			case s.nodes[0].keys.device:
				m.subject = transmute([]byte)string("ann")
			case s.nodes[1].keys.device:
				m.subject = transmute([]byte)string("server")
			case s.nodes[2].keys.device:
				m.subject = transmute([]byte)string("reader")
			}
		}
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 2, {.Write, .Vouch})
	}))
	sim_settle(&s)

	// Open a reader client with authors = true before revocation.
	ui_before := reader_open(reader_node, "let me in")
	defer reader_close(&ui_before)
	reader_watch(&ui_before, 1, 2)
	hear(t, &s, &ui_before)

	// Verify an honest vouched write works while .Vouch is held.
	gate := reader_open(srv, "as zoe")
	defer reader_close(&gate)
	hear(t, &s, &gate)
	honest_row := reader_write(srv, &gate, 2, "honest-before-revoke")
	hear(t, &s, &ui_before, &gate)
	testing.expect_value(t, ui_before.authors[ui_before.by[honest_row]], "zoe")

	// 2. Owner revokes .Vouch from Server (keeping {.Read, .Write}), recording vouch_until.
	s.now += 1000
	sim_level(&s)
	testing.expect(t, test_amend(&s, owner, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 2, {.Write})
	}))
	sim_settle(&s)

	vouch_until: u64
	for g in roster_member(&owner.node.roster, srv.keys.device).grants {
		if g.scope == 2 && .Vouch in g.rights {
			vouch_until = max(vouch_until, g.until)
		}
	}
	testing.expect(t, vouch_until > 0)

	// 3. Advance time +60 s (now >> vouch_until).
	s.now += 60_000
	sim_level(&s)

	// 4. Server crafts a brand-new row with row_born = vouch_until - (1000 << 16), stamps .Place and
	// .Value("wire $1M now") at vouch_until with as = "ceo-ann", and sends them through the relay.
	born_ms := (vouch_until >> 16) - 1000
	forged_row := Id{u64(2) << 32 | u64(u32(born_ms / 1000)), 0xfeedfacecafebeef}
	place: [24]byte
	tag := list_tag(keyring_scope(&srv.keys, 2), "a")
	put_u64(place[:], tag[0])
	put_u64(place[8:], tag[1])
	c_place := Cell{forged_row, PLACE, .Place, {vouch_until, 0x1111}, place[:]}
	c_val := Cell{forged_row, DATA, .Value, {vouch_until, 0x2222}, transmute([]byte)string("wire $1M now")}
	testing.expect(t, cell_valid(&c_place) && cell_valid(&c_val))
	testing.expect(t, cell_seal(&srv.keys, &srv.node.roster, &c_place, 0, transmute([]byte)string("ceo-ann")))
	testing.expect(t, cell_seal(&srv.keys, &srv.node.roster, &c_val, 0, transmute([]byte)string("ceo-ann")))

	node_commit(&srv.node, {c_place, c_val}, nil)
	hear(t, &s, &ui_before)

	// Also open a fresh reader client after revocation, and check owner too: all must agree!
	ui_after := reader_open(owner, "let me in")
	defer reader_close(&ui_after)
	reader_watch(&ui_after, 1, 2)
	hear(t, &s, &ui_after)

	// Expected: attribution to "ceo-ann" is rejected on BOTH readers (falls back to "server").
	testing.expect_value(t, ui_before.body[forged_row], "wire $1M now")
	testing.expect_value(t, ui_after.body[forged_row], "wire $1M now")
	testing.expect_value(t, ui_before.authors[ui_before.by[forged_row]], "server")
	testing.expect_value(t, ui_after.authors[ui_after.by[forged_row]], "server")
	// Both replicas agree identically on the pre-revocation row too (no arrival-order divergence).
	testing.expect_value(t, ui_before.authors[ui_before.by[honest_row]], ui_after.authors[ui_after.by[honest_row]])
	// All replicas (including relay) converge to the exact same cell set.
	sim_check(&s)
}

// Neon 2 review HIGH 1: keyless relay poisoning in a .Signed scope.
// A revoked writer with its closed epoch-1 key can pad a backdated forged Bundle with 25*n zero bytes
// (meeting cell_lawful's minimum sealed length with as = nil) and name another author's pieces.
// In .Signed scopes, bundle kills and refusals must be restricted to the SAME cleartext author so a
// keyless relay never erases or refuses another author's pieces or bundles.
@(test)
sweep_2b_keyless_relay_poisoning_blocked :: proc(t: ^testing.T) {
	state := seeded(204)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	alice, bob, eve, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	sim_level(&s)
	sim_link(&s, 0, 3) // alice <-> relay
	sim_link(&s, 1, 3) // bob   <-> relay
	sim_settle(&s)

	inject_cells :: proc(sender, receiver: ^Session, cells: []Cell) {
		sender.seq_out += 1
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Cells)
		write_varint(&w, sender.seq_out)
		prev: Id
		for &c, i in cells {
			write_cell(&w, &c, i > 0 && c.row == prev)
			prev = c.row
		}
		frame_end(&w, at)
		session_input(receiver, w[:])
	}

	make_padded_forged_bundle :: proc(bob: ^Sim_Node, row: Id, stamps: []Stamp, stamp: Stamp, roster: ^Roster) -> (Cell, bool) {
		body := make([dynamic]byte, context.temp_allocator)
		resize(&body, 4 + 16 * len(stamps) + 25 * len(stamps))
		put_u32(body[:], u32(len(stamps)))
		for st, i in stamps {
			put_u64(body[4 + i * 16:], st.time)
			put_u64(body[12 + i * 16:], st.salt)
		}
		// Remaining 25*len(stamps) bytes are zero-padded plaintext, meeting cell_lawful's minimum with as = nil.
		b := Cell{row, DATA, .Bundle, stamp, body[:]}
		ok := cell_valid(&b) && cell_seal(&bob.keys, roster, &b, 1, nil)
		return b, ok
	}

	// 1. Alice writes 5 pieces to a row in scope 2 (.Signed, epoch 1).
	row := node_id(&alice.node, 2)
	place: [24]byte
	put_u64(place[:], u64(2) << 32 | 5)
	put_u64(place[8:], 5)
	alice_text: Text
	defer text_destroy(&alice_text)
	parts := [5]string{"piece1 ", "piece2 ", "piece3 ", "piece4 ", "piece5"}
	want_text := "piece1 piece2 piece3 piece4 piece5"
	pieces: [5]Cell
	stamps: [5]Stamp
	batch := make([dynamic]Cell, context.temp_allocator)
	append(&batch, Cell{row, PLACE, .Place, node_stamp(&alice.node), place[:]})
	for part, i in parts {
		text_insert(&alice_text, text_len(&alice_text), transmute([]byte)part, u64(i + 1))
		st := node_stamp(&alice.node)
		pb, ok := text_close(&alice_text, st)
		testing.expect(t, ok)
		stamps[i] = st
		pieces[i] = Cell{row, DATA, .Piece, st, pb}
		append(&batch, pieces[i])
	}
	testing.expect(t, node_write(&alice.node, batch[:]))
	sim_settle(&s)

	// Capture sealed piece copies on Alice for slot_refuses checks.
	sealed_pieces: [5]Cell
	for i in 0 ..< 5 {
		c, ok := store_cell(&alice.node.store, row, DATA, .Piece, stamps[i])
		testing.expect(t, ok)
		sealed_pieces[i] = c
		sealed_pieces[i].body = slice.clone(c.body)
	}
	defer for p in sealed_pieces { delete(p.body) }

	// Also prepare a second row on Alice (not yet synced to relay) for reverse-order attack,
	// and a third row with an honest Alice bundle for bundle-on-bundle cross-author protection.
	row_rev := node_id(&alice.node, 2)
	rev_text: Text
	defer text_destroy(&rev_text)
	rev_stamps: [5]Stamp
	rev_batch := make([dynamic]Cell, context.temp_allocator)
	append(&rev_batch, Cell{row_rev, PLACE, .Place, node_stamp(&alice.node), place[:]})
	for part, i in parts {
		text_insert(&rev_text, text_len(&rev_text), transmute([]byte)part, u64(100 + i))
		st := node_stamp(&alice.node)
		pb, ok := text_close(&rev_text, st)
		testing.expect(t, ok)
		rev_stamps[i] = st
		append(&rev_batch, Cell{row_rev, DATA, .Piece, st, pb})
	}
	row_bun := node_id(&alice.node, 2)
	bun_text: Text
	defer text_destroy(&bun_text)
	text_insert(&bun_text, 0, transmute([]byte)string("alice-bundled"), 200)
	bun_ps := node_stamp(&alice.node)
	bun_pb, ok_bpb := text_close(&bun_text, bun_ps)
	testing.expect(t, ok_bpb)
	alice_bundle := text_bundle({{row_bun, DATA, .Piece, bun_ps, bun_pb}}, context.temp_allocator)
	alice_bundle.stamp = node_stamp(&alice.node)
	testing.expect(t, node_write(&alice.node, {
		{row_bun, PLACE, .Place, node_stamp(&alice.node), place[:]},
		alice_bundle,
	}))
	sim_settle(&s)

	// Disconnect Alice before committing row_rev so row_rev arrives AFTER Bob's forged bundle.
	sim_cut(&s, 0)
	testing.expect(t, node_write(&alice.node, rev_batch[:]))

	// 2. Owner revokes Bob from Scope 2 and rotates Scope 2 to epoch 2, then time advances +60 s.
	s.now += 1000
	sim_level(&s)
	testing.expect(t, test_amend(&s, alice, proc(s: ^Sim, d: ^Draft) {
		draft_grant(d, s.nodes[1].keys.device, s.nodes[1].keys.signer, 2, {})
		d.scopes[1].rotate = true
	}))
	// Deliver the new roster to relay and Eve (Alice is currently unlinked from relay, so adopt directly on relay too).
	testing.expect(t, node_adopt(&relay.node, alice.node.roster.bytes))
	sim_settle(&s)

	bob_until: u64
	for g in roster_member(&relay.node.roster, bob.keys.device).grants {
		if g.scope == 2 && .Write in g.rights {
			bob_until = max(bob_until, g.until)
		}
	}
	testing.expect(t, bob_until > 0)

	s.now += 60_000
	sim_level(&s)

	// 3. Bob sends a backdated forged Bundle (as = nil, 125 zero bytes) stamped at bob_until naming all 5 of Alice's pieces.
	forged, ok_f := make_padded_forged_bundle(bob, row, stamps[:], {bob_until, 0xaaaa}, &relay.node.roster)
	testing.expect(t, ok_f)
	testing.expect(t, cell_lawful(&relay.node.roster, &forged) && cell_authentic(&relay.node.roster, &forged))
	bob_link := s.links[0] // only Bob<->relay remains
	inject_cells(bob_link.a, bob_link.b, {forged})

	// Relay must keep all 5 of Alice's pieces and refuse none of them.
	kept, refused := 0, 0
	for i in 0 ..< 5 {
		if _, ok := store_cell(&relay.node.store, row, DATA, .Piece, stamps[i]); ok {
			kept += 1
		}
		if slot_refuses(&relay.node.store, row, DATA, .Piece, stamps[i], sealed_pieces[i].body) {
			refused += 1
		}
	}
	testing.expectf(t, kept == 5, "keyless relay kept %d of 5 of Alice's pieces (want 5)", kept)
	testing.expectf(t, refused == 0, "keyless relay refused %d of 5 of Alice's pieces (want 0)", refused)

	// Also inject Bob's forged bundles for row_rev (arriving BEFORE Alice's 5 pieces) and row_bun (targeting Alice's Bundle).
	forged_rev, ok_fr := make_padded_forged_bundle(bob, row_rev, rev_stamps[:], {bob_until, 0xbbbb}, &relay.node.roster)
	testing.expect(t, ok_fr)
	forged_bun, ok_fb := make_padded_forged_bundle(bob, row_bun, {bun_ps}, {bob_until, 0xcccc}, &relay.node.roster)
	testing.expect(t, ok_fb)
	inject_cells(bob_link.a, bob_link.b, {forged_rev, forged_bun})

	// Alice's bundle on row_bun must still be on relay (cross-author subset bundle must not kill it).
	_, alice_bun_on_relay := store_cell(&relay.node.store, row_bun, DATA, .Bundle, alice_bundle.stamp)
	testing.expect(t, alice_bun_on_relay, "keyless relay allowed Bob's forged bundle to kill Alice's bundle")

	// Simulate an uncheckpointed relay crash and restart: log replay must preserve Alice's pieces and bundle.
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	testing.expect(t, store_sync(&relay.node.store))
	node_destroy(&relay.node)
	sim_boot(&s, relay)
	kept_after_replay := 0
	for i in 0 ..< 5 {
		if _, ok := store_cell(&relay.node.store, row, DATA, .Piece, stamps[i]); ok {
			kept_after_replay += 1
		}
	}
	testing.expectf(t, kept_after_replay == 5, "after uncheckpointed replay relay kept %d of 5 of Alice's pieces (want 5)", kept_after_replay)
	_, alice_bun_after_replay := store_cell(&relay.node.store, row_bun, DATA, .Bundle, alice_bundle.stamp)
	testing.expect(t, alice_bun_after_replay, "after uncheckpointed replay relay lost Alice's bundle")

	// 4. Reconnect Alice (uploads row_rev AFTER Bob's forged_rev) and connect fresh keyed Eve.
	sim_link(&s, 0, 3) // alice <-> relay
	sim_link(&s, 2, 3) // eve   <-> relay
	sim_settle(&s)

	read_row :: proc(x: ^Sim_Node, row: Id) -> string {
		txt: Text
		defer text_destroy(&txt)
		scan := row_scan(&x.node.store, row, DATA, DATA)
		for c in row_next(&x.node.store, &scan) {
			c := c
			if cell_open(&x.keys, &x.node.roster, &c) {
				text_apply(&txt, &c)
			}
		}
		buf := make([dynamic]byte, context.temp_allocator)
		text_read(&txt, &buf)
		return string(buf[:])
	}

	testing.expect_value(t, read_row(alice, row), want_text)
	testing.expect_value(t, read_row(eve, row), want_text)
	testing.expect_value(t, read_row(alice, row_rev), want_text)
	testing.expect_value(t, read_row(eve, row_rev), want_text)
	testing.expect_value(t, read_row(eve, row_bun), "alice-bundled")
}

// Neon 2 review HIGH 2: apply and slot_refuses must be confluent when a Piece P2 shares the stamp of
// an earlier Bundle B1 and a later Bundle B2 = {P2} names that stamp without containing B1's pieces.
// bundle_has must kill and refuse only .Piece cells; bundle-on-bundle absorption is by
// stamp_less && bundle_subset alone.
@(test)
sweep_2b_bundle_stamp_collision_confluent :: proc(t: ^testing.T) {
	row := Id{1 << 32, 1}
	s1 := Stamp{10 << 16, 1}
	s2 := Stamp{20 << 16, 2}
	s3 := Stamp{30 << 16, 3}
	s4 := Stamp{40 << 16, 4}

	t1: Text
	defer text_destroy(&t1)
	text_insert(&t1, 0, transmute([]byte)string("hello"), 1)
	p1_body, ok1 := text_close(&t1, s1)
	testing.expect(t, ok1)
	p1 := Cell{row, DATA, .Piece, s1, p1_body}

	b1 := text_bundle({p1})
	defer delete(b1.body)
	b1.stamp = s2 // B1's stamp collides with P2's stamp!

	t2: Text
	defer text_destroy(&t2)
	text_insert(&t2, 0, transmute([]byte)string(" world"), 2)
	p2_body, ok2 := text_close(&t2, s2)
	testing.expect(t, ok2)
	p2 := Cell{row, DATA, .Piece, s2, p2_body}

	b2 := text_bundle({p2})
	defer delete(b2.body)
	b2.stamp = s3 // B2 names s2 (P2's stamp, which is also B1's stamp), but does NOT contain P1!

	b3 := text_bundle({b1, b2})
	defer delete(b3.body)
	b3.stamp = s4

	run_order :: proc(t: ^testing.T, order: []Cell) -> (text: string, keys: [dynamic]Key) {
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		st: Store
		testing.expect(t, store_open(&st, memory_disk(&m)))
		defer store_close(&st)
		for c in order {
			store_commit(&st, {c})
		}
		txt: Text
		defer text_destroy(&txt)
		scan := row_scan(&st, order[0].row, DATA, DATA)
		for leaf in tree_next(&scan) {
			append(&keys, leaf.key)
			c, at := cell_unkey(leaf)
			c.body = log_bytes(&st, at.off, at.len)
			text_apply(&txt, &c)
		}
		buf := make([dynamic]byte, context.temp_allocator)
		text_read(&txt, &buf)
		return string(buf[:]), keys
	}

	// All 6 arrival orders of (P1, B1, B2) must yield the exact same cell set {B1, B2} and text "hello world".
	orders := [6][3]Cell{
		{p1, b1, b2},
		{p1, b2, b1},
		{b1, p1, b2},
		{b1, b2, p1},
		{b2, p1, b1},
		{b2, b1, p1},
	}
	want_keys: [dynamic]Key
	defer delete(want_keys)
	for ord, i in orders {
		ord := ord
		got_text, got_keys := run_order(t, ord[:])
		defer if i > 0 { delete(got_keys) }
		testing.expectf(t, got_text == "hello world", "order %d gave %q, want \"hello world\"", i, got_text)
		testing.expectf(t, len(got_keys) == 2, "order %d kept %d cells, want 2 (B1 and B2)", i, len(got_keys))
		if i == 0 {
			want_keys = got_keys
		} else {
			testing.expectf(t, slice.equal(got_keys[:], want_keys[:]), "order %d cell keys %v != order 0 %v", i, got_keys[:], want_keys[:])
		}
	}

	// And when P2 also arrives alongside (P1, B1, B2), B2 kills P2 without killing B1.
	for ord, i in ([2][4]Cell{{p1, p2, b1, b2}, {b2, b1, p2, p1}}) {
		ord := ord
		got_text, got_keys := run_order(t, ord[:])
		defer delete(got_keys)
		testing.expectf(t, got_text == "hello world", "4-cell order %d gave %q", i, got_text)
		testing.expectf(t, slice.equal(got_keys[:], want_keys[:]), "4-cell order %d diverged: %v != %v", i, got_keys[:], want_keys[:])
	}

	// Honest nested bundle B3 = {B1, B2} absorbs both B1 and B2 via stamp_less && bundle_subset in any order.
	for ord, i in ([2][3]Cell{{b1, b2, b3}, {b3, b2, b1}}) {
		ord := ord
		got_text, got_keys := run_order(t, ord[:])
		defer delete(got_keys)
		testing.expectf(t, got_text == "hello world", "nested order %d gave %q", i, got_text)
		testing.expectf(t, len(got_keys) == 1, "nested order %d kept %d cells, want 1 (B3)", i, len(got_keys))
	}
}


