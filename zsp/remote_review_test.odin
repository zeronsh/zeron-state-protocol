#+build !js
package zsp

import "core:math/rand"
import "core:slice"
import "core:testing"

@(private)
review_cell :: proc(row_lo: u64, slot: Slot, t: u64, body: []byte) -> Cell {
	return Cell{row = {u64(1) << 48, row_lo}, slot = slot, kind = .Value, stamp = {t, row_lo + 1}, body = body}
}

@(private)
review_pack_cached :: proc(h: ^Model_Host, gen: u64) -> (n: int) {
	for kind in ([?]Cached{.Page, .Top}) {
		for k, b in h.cache[kind] {
			if k >> PACK_SHIFT == gen {
				n += len(b) / PAGE_SIZE
			}
		}
	}
	return
}

@(private)
review_answer_out :: proc(t: ^testing.T, h: ^Model_Host, r: ^Remote, loc := #caller_location) {
	for round := 0; len(h.ops) > 0; round += 1 {
		test_rounds(t, round, 100_000, "the remote never stops asking", loc)
		review_answer(h, r, 0, true)
	}
}

@(private)
review_answer :: proc(h: ^Model_Host, r: ^Remote, idx: int, ok: bool) {
	op := h.ops[idx]
	unordered_remove(&h.ops, idx)
	switch op.kind {
	case .Get_Pages, .Get_Log, .Get_Hints:
		o := Remote_Object{op.number, b64(op.kind != .Get_Log)}
		bytes, there := h.objects[o]
		if !ok || !there {
			remote_done(r, op.id, ok, absent = !there)
		} else {
			lo := min(int(op.off), len(bytes))
			hi := min(int(op.off + op.len), len(bytes))
			remote_done(r, op.id, true, bytes = bytes[lo:hi])
		}
	case .Put_Pack, .Put_Extent, .Delete:
		if ok {
			model_land(h, op)
		}
		remote_done(r, op.id, ok && (op.body != nil || op.kind == .Delete))
	}
	model_free(op)
}

@(private)
review_commit :: proc(s: ^Store, cells: []Cell) {
	t := store_begin(s)
	store_commit(s, cells)
	assert(!store_missed(s, &t))
	store_end(s, &t, true)
}

@(private)
review_answer_all :: proc(x: ^Remote_Store, kind: Remote_Op_Kind, ok: bool) {
	for i := len(x.host.ops) - 1; i >= 0; i -= 1 {
		if x.host.ops[i].kind == kind {
			review_answer(&x.host, &x.remote, i, ok)
		}
	}
}

@(test)
review_evacuation_waits_for_object_storage :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	body := make([]byte, 4096)
	defer delete(body)
	ROWS :: u64(SEGMENT / 4096) * 5 / 4
	for i in u64(0) ..< ROWS {
		body[0] = byte(i)
		review_commit(&x.store, {review_cell(i + 1, 1, 100 + i, body)})
	}
	for i in u64(0) ..< ROWS {
		review_commit(&x.store, {review_cell(i + 1, 1, 100 + ROWS + i, {1, 2, 3, 4})})
	}
	testing.expect(t, store_sync(&x.store))
	test_work(t, &x.store)
	testing.expect(t, !slice.contains(x.store.evacuated[:], u64(0)), "evacuated before object storage had it")
	x.host.fail = 4
	for _ in 0 ..< 20 {
		x.remote.want_checkpoint = true
		remote_store_settle(t, &x)
	}
	testing.expectf(t, x.remote.uploaded >= SEGMENT, "uploaded only to %d", x.remote.uploaded)
	testing.expectf(t, x.store.evac.seg != 0 || !x.store.evac.active, "still evacuating the first segment")
	testing.expect(t, !x.store.failed)
}

@(test)
review_redelete_kept_through_commit :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	review_commit(&x.store, {review_cell(1, 1, 10, {1})})
	x.remote.want_checkpoint = true
	test_turn(t, &x, 8)
	review_commit(&x.store, {review_cell(1, 1, 20, {2})})
	x.remote.want_checkpoint = true
	test_turn(t, &x, 8)
	testing.expect(t, len(x.remote.redelete) > 0)
	target := x.remote.redelete[0].object
	review_commit(&x.store, {review_cell(1, 1, 30, {3})})
	x.remote.want_checkpoint = true
	remote_work(&x.remote)
	remote_ops(&x.remote)
	x.host.clock += REDELETE_AFTER + 1
	remote_work(&x.remote)
	remote_ops(&x.remote)
	testing.expect(t, slice.contains(x.remote.deletes[:], target))
	review_answer_all(&x, .Put_Pack, true)
	in_redelete := false
	for d in x.remote.redelete {
		in_redelete ||= d.object == target
	}
	testing.expectf(t, slice.contains(x.remote.deletes[:], target) || in_redelete, "%v is named nowhere", target)
}

@(test)
review_crash_after_commit_deletes_again :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	test_work(t, &x.store)
	for i in u64(0) ..< 60 {
		review_commit(&x.store, {review_cell(i + 1, 1, 100 + i, {byte(i)})})
	}
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	for i in u64(0) ..< 60 {
		review_commit(&x.store, {review_cell(i + 1, 1, 900 + i, {byte(i + 1)})})
	}
	testing.expect(t, store_sync(&x.store))
	before := slice.clone(x.remote.deletes[:], context.temp_allocator)
	x.remote.want_checkpoint = true
	for _ in 0 ..< 10 {
		if x.remote.inflight != nil {
			break
		}
		remote_work(&x.remote)
		remote_ops(&x.remote)
		review_answer_all(&x, .Get_Pages, true)
	}
	review_answer_all(&x, .Put_Pack, true)
	victim: Remote_Object
	found := false
	for o in x.remote.deletes {
		if o.pack && !slice.contains(before, o) {
			victim, found = o, true
		}
	}
	testing.expect(t, found, "nothing was let go of")
	remote_store_close(&x)
	for op in x.host.ops {
		model_free(op)
	}
	clear(&x.host.ops)
	remote_store_open(t, &x)
	test_turn(t, &x, 8)
	x.host.objects[victim] = slice.clone([]byte{0xde, 0xad})
	x.host.clock += 2 * REDELETE_AFTER
	test_turn(t, &x, 8)
	testing.expectf(t, victim not_in x.host.objects, "%v never deleted again", victim)
	remote_store_close(&x)
}

@(test)
review_crash_after_commit_lets_log_go :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	test_work(t, &x.store)
	body := make([]byte, 4096)
	defer delete(body)
	for i in u64(0) ..< u64(LOCAL_KEEP + EXTENT) / 4096 + 8 {
		review_commit(&x.store, {review_cell(i + 1, 1, 100 + i, body)})
	}
	testing.expect(t, store_sync(&x.store))
	remote_work(&x.remote)
	remote_ops(&x.remote)
	review_answer_all(&x, .Put_Extent, true)
	saved := x.remote.host.log_cut
	x.remote.host.log_cut = proc(_: rawptr, _, _: u64) {}
	review_answer_all(&x, .Put_Pack, true)
	x.remote.host.log_cut = saved
	testing.expect(t, x.remote.local_from > 0)
	remote_store_close(&x)
	for op in x.host.ops {
		model_free(op)
	}
	clear(&x.host.ops)
	remote_store_open(t, &x)
	test_turn(t, &x, 8)
	probe: [16]byte
	leaked := memory_disk(&x.host.local).log_read(&x.host.local, 0, probe[:]) == .Read && probe[0] != 0xee
	testing.expect(t, !leaked, "the host still holds log before where it begins")
	remote_store_close(&x)
}

@(test)
review_evacuated_stays_gone_on_waking :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	test_work(t, &x.store)
	body := make([]byte, 4096)
	defer delete(body)
	FILL :: u64(SEGMENT / 4096)
	for i in u64(0) ..< FILL * 5 / 4 {
		review_commit(&x.store, {review_cell(i + 1, 1, 100 + i, body)})
	}
	for i in u64(0) ..< 200 {
		review_commit(&x.store, {review_cell(1_000_000 + i, 1, 1_000_000 + i, {2})})
	}
	for i in u64(0) ..< FILL {
		review_commit(&x.store, {review_cell(i + 1, 1, 2_000_000 + i, {1})})
	}
	testing.expect(t, store_sync(&x.store))
	for round := 0; !slice.contains(x.store.evacuated[:], u64(0)); round += 1 {
		test_rounds(t, round, 10_000, "segment 0 is never evacuated")
		remote_store_turn(&x, 1 << 20)
	}
	for round := 0; x.remote.inflight != nil; round += 1 {
		test_rounds(t, round, 10_000, "the evacuation never lands")
		remote_store_turn(&x, 1 << 20)
	}
	if slice.contains(x.store.evacuated[:], u64(0)) {
		x.remote.want_checkpoint = true
		for _ in 0 ..< 10 {
			if x.remote.inflight != nil {
				break
			}
			remote_work(&x.remote)
			remote_ops(&x.remote)
			review_answer_all(&x, .Get_Pages, true)
		}
		review_answer_all(&x, .Put_Pack, true)
	}
	testing.expect(t, !slice.contains(x.store.evacuated[:], u64(0)), "the segment was not let go of")
	remote_store_close(&x)
	for op in x.host.ops {
		model_free(op)
	}
	clear(&x.host.ops)
	for kind in Cached {
		for _, b in x.host.cache[kind] {
			delete(b)
		}
		clear(&x.host.cache[kind])
	}
	remote_store_open(t, &x)
	scanned, again := false, false
	for _ in 0 ..< 200 {
		store_work(&x.store)
		scanned ||= x.store.evac.active && x.store.evac.scanning
		again ||= slice.contains(x.store.evacuated[:], u64(0)) || (x.store.evac.active && x.store.evac.seg == 0)
		remote_work(&x.remote)
		remote_ops(&x.remote)
		if len(x.host.ops) == 0 && !x.store.evac.active {
			break
		}
		model_tick(&x.host, &x.remote, 8)
	}
	testing.expect(t, !scanned && !again, "evacuated again on waking, every cell sought")
	remote_store_close(&x)
}

@(test)
review_replay_waits_for_the_checkpoint :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	test_work(t, &x.store)
	for i in u64(0) ..< 10 {
		review_commit(&x.store, {review_cell(i + 1, 1, 10 + i, {1, 2, 3, 4})})
	}
	testing.expect(t, store_sync(&x.store))
	remote_store_close(&x)
	remote_store_open(t, &x)
	x.remote.inflight = Inflight {
		gen = 1,
		op  = 999,
	}
	for i in Page_No(1) ..= Page_No(CHECKPOINT_HARD + 1) {
		x.store.dirty[TEMP_PAGES + i] = new(Page)
	}
	x.store.more = false
	store_work(&x.store)
	remote_work(&x.remote)
	testing.expect(t, !x.store.more, "asked to be called again at once, with nothing to do but wait")
	x.remote.inflight = nil
	remote_store_close(&x)
}

@(test)
review_no_free_list_grows :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	for i in u64(0) ..< 200 {
		review_commit(&x.store, {review_cell(1, 1, 10 + i, {byte(i)})})
	}
	x.remote.want_checkpoint = true
	test_turn(t, &x, 8)
	testing.expectf(t, len(x.store.free) == 0, "%d free page numbers kept", len(x.store.free))
}

@(test)
review_fetched_run_kept_as_read :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	for i in u64(0) ..< 100 {
		review_commit(&x.store, {review_cell(i + 1, 1, 10 + i, {byte(i)})})
	}
	x.remote.want_checkpoint = true
	test_turn(t, &x, 8)
	last := Page_No(0)
	for no in x.remote.pages {
		if no >> PACK_SHIFT == 1 && no > last {
			last = no
		}
	}
	testing.expect(t, last > 1 << PACK_SHIFT)
	for kind in Cached {
		for _, b in x.host.cache[kind] {
			delete(b)
		}
		clear(&x.host.cache[kind])
	}
	x.remote.host.cache_put = proc(data: rawptr, kind: Cached, key: u64, bytes: []byte) {
		h := (^Model_Host)(data)
		if old, ok := h.cache[kind][key]; ok {
			delete(old)
		}
		h.cache[kind][key] = slice.clone(bytes)
	}
	free(x.remote.pages[last].pg)
	delete_key(&x.remote.pages, last)
	step := store_begin(&x.store)
	_ = page(&x.store, last)
	store_end(&x.store, &step, false)
	remote_ops(&x.remote)
	review_answer(&x.host, &x.remote, 0, true)
	probe: Page
	testing.expect(t, remote_cached(&x.remote, last, &probe), "the page fetched is not kept")
}

@(test)
review_datagram_is_a_step :: proc(t: ^testing.T) {
	d: Slow_Disk
	defer slow_disk_destroy(&d)
	n: Node
	defer node_destroy(&n)
	root, space := test_root()
	k: Keyring
	keyring_init(&k, Key32{0 = 7, 1 = 9})
	defer keyring_destroy(&k)
	none: Roster
	dr := draft_from(&none, 100)
	dr.random = sim_random
	sc := draft_scope(&dr)
	draft_grant(&dr, k.device, k.signer, sc, {.Read, .Write, .Call})
	rb, signed := roster_sign(&k, root, &dr)
	testing.expect(t, signed)
	defer delete(rb)
	testing.expect(t, node_init(&n, slow_disk(&d), space, nil, true))
	d.store = &n.store
	d.all = true
	test_work(t, &n.store)
	testing.expect(t, node_adopt(&n, rb))
	row := Id{u64(sc) << 32, 1}
	b := make([]byte, 24, context.temp_allocator)
	put_u64(b[0:], u64(sc) << 32 | 1)
	put_u64(b[8:], 1)
	review_commit(&n.store, {Cell{row = row, slot = PLACE, kind = .Place, stamp = {10, 1}, body = b}})
	testing.expect(t, store_checkpoint(&n.store))
	s := session_open(&n, .Peer, false, k.device)
	s.greeted, s.accepted, s.ready = true, true, true
	append(&s.grants, Grant{scope = sc, rights = {.Write}})
	n.now = 1000
	d.all = false
	clear(&d.pages)
	dg: [dynamic]byte
	defer delete(dg)
	at := frame_begin(&dg, .Live)
	write_pair(&dg, row)
	write_u8(&dg, 1)
	write_u64(&dg, 7)
	write_varint(&dg, 0)
	write_stamp(&dg, Stamp{1000 << 16, 42})
	append(&dg, 1, 2, 3, 4)
	frame_end(&dg, at)
	session_datagram(s, dg[:])
	testing.expectf(t, d.unguarded == 0, "%d reads outside any step", d.unguarded)
	testing.expect(t, !n.failed)
}

@(test)
review_lazy_storage_is_a_relays :: proc(t: ^testing.T) {
	k: Keyring
	keyring_init(&k, Key32{0 = 3})
	defer keyring_destroy(&k)
	for c in ([]struct {
			keys: ^Keyring,
			full: bool,
			ok:   bool,
		}{{&k, true, false}, {nil, false, false}, {&k, false, false}, {nil, true, true}}) {
		d: Slow_Disk
		n: Node
		got := node_init(&n, slow_disk(&d), Key32{0 = 1}, c.keys, c.full)
		testing.expectf(t, got == c.ok, "keys %v full %v: %v", c.keys != nil, c.full, got)
		if got {
			node_destroy(&n)
		}
		slow_disk_destroy(&d)
	}
}

@(test)
review_writing_waits_for_object_storage :: proc(t: ^testing.T) {
	if !test_sized(t, SEGMENT <= 262144 && LOCAL_KEEP == 0, "-define:ZSP_SEGMENT=262144 -define:ZSP_LOCAL_KEEP=0") {
		return
	}
	state := seeded(21)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Remote
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	relay := s.nodes[2]
	r := &relay.remote.remote
	relay.remote.host.fail = 0
	MOST :: 300 << 10
	r.local_most = MOST
	sim_link(&s, 0, 2)
	sim_settle(&s)
	a := s.nodes[0]
	big := make([]byte, 4 << 10)
	defer delete(big)
	held := 0
	for i in 0 ..< 200 {
		s.now += 3
		a.node.now = sim_now(&s, a)
		body: [24]byte
		put_u64(body[:], 1 << 32 | 5)
		put_u64(body[8:], 5)
		put_u64(body[16:], u64(i))
		row := node_id(&a.node, 1)
		_ = node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), body[:]}, {row, DATA, .Value, node_stamp(&a.node), big}})
		for _ in 0 ..< 4 {
			for l in s.links {
				sim_pass(&s, l.a, l.b)
				sim_pass(&s, l.b, l.a)
			}
			node_sync(&a.node)
			node_retry(&relay.node)
			remote_work(r)
			remote_ops(r)
			for j := len(relay.remote.host.ops) - 1; j >= 0; j -= 1 {
				if relay.remote.host.ops[j].kind != .Put_Extent {
					review_answer(&relay.remote.host, r, j, true)
				}
			}
			tail := store_tail(&relay.node.store)
			held = max(held, int(tail - min(tail, r.local_from)))
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, held <= MOST + MAX_RECORD, "the host held %d of the log, where it may hold %d", held, MOST)
	testing.expect(t, !relay.node.failed)
	sim_settle(&s)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	sim_check(&s)
}

@(test)
review_session_saved_only_whole :: proc(t: ^testing.T) {
	state := seeded(31)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Remote
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	at_relay := s.links[0].b
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(at_relay, &saved), "a session level and quiet is saved")
	n := &s.nodes[2].node
	cases := []string{"changes unsent", "a comparison owed", "an acknowledgement owed", "a verdict awaited"}
	for c, i in cases {
		cursor, recompare, seq_in, accepted := at_relay.cursor, at_relay.recompare, at_relay.seq_in, at_relay.accepted
		switch i {
		case 0:
			at_relay.cursor = n.events.next - 1 if n.events.next > 0 else n.events.next + 1
		case 1:
			at_relay.recompare = true
		case 2:
			at_relay.seq_in = at_relay.acked_in + 1
		case 3:
			at_relay.accepted = false
		}
		clear(&saved)
		testing.expectf(t, !session_save(at_relay, &saved), "saved with %s", c)
		at_relay.cursor, at_relay.recompare, at_relay.seq_in, at_relay.accepted = cursor, recompare, seq_in, accepted
	}
}

@(test)
review_evacuated_late_still_forgotten :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	st := store_begin(&x.store)
	tree_put(&x.store, &x.store.waste, {0, 0, 0, 0, 7}, {SEGMENT, 0})
	store_end(&x.store, &st, true)
	review_commit(&x.store, {review_cell(1, 1, 10, {1})})
	testing.expect(t, store_sync(&x.store))
	testing.expect(t, !remote_account_steps(&x.remote))
	testing.expect(t, x.remote.entry)
	append(&x.store.evacuated, 7)
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	testing.expect(t, !slice.contains(x.store.evacuated[:], u64(7)), "not let go of")
	gone := false
	remote_store_step(t, &x, &gone, proc(s: ^Store, data: rawptr) {
		_, there := tree_get(s, s.waste, {0, 0, 0, 0, 7})
		(^bool)(data)^ = !there
	})
	testing.expect(t, gone, "let go of, and still said to be waste")
}

@(test)
review_waiting_is_never_for_ever :: proc(t: ^testing.T) {
	for c in ([][2]u64{{EXTENT / 3, EXTENT * 3 / 4}, {2 * EXTENT, EXTENT + EXTENT / 2}}) {
		state := seeded(201)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		s.lazy = .Remote
		sim_init(t, &s, 2, 0, 1, 64)
		defer sim_destroy(&s)
		relay := s.nodes[2]
		r := &relay.remote.remote
		relay.remote.host.fail = 0
		remote_limits(r, c[0], c[1])
		testing.expect(t, r.local_most >= r.local_keep + 2 * EXTENT)
		sim_link(&s, 0, 2)
		sim_settle(&s)
		a := s.nodes[0]
		big := make([]byte, 4 << 10)
		defer delete(big)
		for i in 0 ..< 120 {
			s.now += 3
			a.node.now = sim_now(&s, a)
			body: [24]byte
			put_u64(body[:], 1 << 32 | 5)
			put_u64(body[8:], 5)
			put_u64(body[16:], u64(i))
			row := node_id(&a.node, 1)
			_ = node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), body[:]}, {row, DATA, .Value, node_stamp(&a.node), big}})
			if i % 10 == 0 {
				sim_settle(&s)
			}
			free_all(context.temp_allocator)
		}
		sim_settle(&s)
		testing.expectf(t, !remote_full(r), "waiting for ever: tail %d, uploaded %d, from %d, most %d", store_tail(&relay.node.store), r.uploaded, r.local_from, r.local_most)
		sim_link(&s, 1, 2)
		sim_settle(&s)
		sim_check(&s)
	}
}

@(test)
remote_opening_asks_for_the_tops :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	test_work(t, &x.store)
	for i in u64(0) ..< 200 {
		review_commit(&x.store, {review_cell(i + 1, 1, 10 + i, {byte(i)})})
	}
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	latest := x.remote.kept_gen
	testing.expect(t, latest > 0)
	remote_store_close(&x)
	for kind in Cached {
		for _, b in x.host.cache[kind] {
			delete(b)
		}
		clear(&x.host.cache[kind])
	}
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	remote_ops(&x.remote)
	asked := false
	for op in x.host.ops {
		asked ||= op.kind == .Get_Pages && op.number == latest && op.off == 0
	}
	testing.expect(t, asked, "the tops were not asked for")
}

@(test)
review_counts_owed_stay_owed :: proc(t: ^testing.T) {
	state := seeded(77)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Remote
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	relay := s.nodes[2]
	r := &relay.remote.remote
	relay.remote.host.fail = 0
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	a := s.nodes[0]
	place :: proc(s: ^Sim, a: ^Sim_Node, v: u64) {
		s.now += 3
		a.node.now = sim_now(s, a)
		body: [24]byte
		put_u64(body[:], 1 << 32 | 5)
		put_u64(body[8:], 5)
		put_u64(body[16:], v)
		row := node_id(&a.node, 1)
		_ = node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), body[:]}})
	}
	for i in u64(0) ..< 600 {
		place(&s, a, (i + 1) * 10)
		if i % 100 == 99 {
			sim_settle(&s)
		}
		free_all(context.temp_allocator)
	}
	sim_settle(&s)
	r.want_checkpoint = true
	sim_settle(&s)
	place(&s, a, 2)
	sim_settle(&s)
	r.want_checkpoint = true
	sim_settle(&s)

	at_relay := s.links[1].b
	out := &s.links[1].a.out
	at := frame_begin(out, .Watch)
	write_varint(out, 999)
	write_u8(out, transmute(u8)Watch_Flags{data = true, counts = true})
	write_key(out, Key{1 << 32 | 5, 5, 5500, 0, 0})
	write_key(out, Key{1 << 32 | 5, 5, 5600, 0, 0})
	write_varint(out, 0)
	frame_end(out, at)
	sim_settle(&s)
	watch := -1
	for w, i in at_relay.watches {
		if w.id == 999 {
			watch = i
		}
	}
	testing.expect(t, watch >= 0)
	if watch < 0 {
		return
	}
	before := at_relay.watches[watch].before

	for _, c in r.pages {
		free(c.pg)
	}
	clear(&r.pages)
	for kind in Cached {
		for _, b in relay.remote.host.cache[kind] {
			delete(b)
		}
		clear(&relay.remote.host.cache[kind])
	}
	place(&s, a, 1)
	sim_settle(&s)
	testing.expectf(t, at_relay.watches[watch].before == before + 1, "counted %d before the window, not %d", at_relay.watches[watch].before, before + 1)
}

@(test)
review_warm_wake_asks_nothing :: proc(t: ^testing.T) {
	keeps :: proc(data: rawptr, kind: Cached, key: u64, bytes: []byte) {
		h := (^Model_Host)(data)
		if old, ok := h.cache[kind][key]; ok {
			delete(old)
		}
		h.cache[kind][key] = slice.clone(bytes)
	}
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	x.remote.host.cache_put = keeps
	test_work(t, &x.store)
	for i in u64(0) ..< 3000 {
		review_commit(&x.store, {review_cell(i + 1, 1, 10 + i, {byte(i), byte(i >> 8), 1, 2})})
	}
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	first := x.remote.kept_gen << PACK_SHIFT
	cached := review_pack_cached(&x.host, x.remote.kept_gen)
	testing.expectf(t, cached > 2 * PAGE_RUN, "only %d pages cached", cached)
	probe_page: Page
	target := first + 2 * PAGE_RUN
	testing.expect(t, remote_cached(&x.remote, target, &probe_page))

	remote_store_close(&x)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	x.remote.host.cache_put = keeps
	remote_ops(&x.remote)
	gets := x.remote.stats.gets
	review_answer_out(t, &x.host, &x.remote)
	testing.expectf(t, gets == 0, "%d gets on a warm wake", gets)
	testing.expect(t, remote_cached(&x.remote, target, &probe_page), "the latest pack is no longer cached whole")
}

@(test)
review_counts_kept_through_sleep :: proc(t: ^testing.T) {
	state := seeded(77)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Remote
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	relay := s.nodes[2]
	r := &relay.remote.remote
	relay.remote.host.fail = 0
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)

	a := s.nodes[0]
	place :: proc(s: ^Sim, a: ^Sim_Node, row: Id, v: u64) {
		s.now += 3
		a.node.now = sim_now(s, a)
		body: [24]byte
		put_u64(body[:], 1 << 32 | 5)
		put_u64(body[8:], 5)
		put_u64(body[16:], v)
		_ = node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), body[:]}})
	}
	for i in u64(0) ..< 600 {
		place(&s, a, node_id(&a.node, 1), (i + 1) * 10)
		if i % 100 == 99 {
			sim_settle(&s)
		}
		free_all(context.temp_allocator)
	}
	sim_settle(&s)
	r.want_checkpoint = true
	sim_settle(&s)
	place(&s, a, node_id(&a.node, 1), 2)
	row_b := node_id(&a.node, 1)
	place(&s, a, row_b, 9999)
	sim_settle(&s)
	r.want_checkpoint = true
	sim_settle(&s)

	at_relay := s.links[1].b
	out := &s.links[1].a.out
	at := frame_begin(out, .Watch)
	write_varint(out, 999)
	write_u8(out, transmute(u8)Watch_Flags{data = true, counts = true})
	write_key(out, Key{1 << 32 | 5, 5, 5500, 0, 0})
	write_key(out, Key{1 << 32 | 5, 5, 5600, 0, 0})
	write_varint(out, 0)
	frame_end(out, at)
	sim_settle(&s)

	saved_b := make([dynamic]byte)
	defer delete(saved_b)
	testing.expect(t, session_save(at_relay, &saved_b))
	saved_a := make([dynamic]byte)
	defer delete(saved_a)
	testing.expect(t, session_save(s.links[0].b, &saved_a))
	before_sleep := 0
	for w in at_relay.watches {
		if w.id == 999 {
			before_sleep = w.before
		}
	}
	testing.expect(t, before_sleep > 0)
	{
		rd := Reader{buf = saved_b[:]}
		_, _, _ = read_varint(&rd), read_u8(&rd), read_key32(&rd)
		for _ in 0 ..< 4 {
			_ = read_varint(&rd)
		}
		old := make([dynamic]byte, context.temp_allocator)
		append(&old, ..saved_b[:rd.pos])
		write_varint(&old, 5)
		write_u8(&old, 8)
		write_key(&old, KEY_MIN)
		write_key(&old, KEY_MAX)
		write_varint(&old, 77)
		for rd.pos < len(rd.buf) {
			id, f := read_varint(&rd), read_u8(&rd)
			lo, hi := read_key(&rd), read_key(&rd)
			write_varint(&old, id)
			write_u8(&old, f & ~u8(64))
			write_key(&old, lo)
			write_key(&old, hi)
			if f & 8 != 0 {
				write_varint(&old, read_varint(&rd))
			}
			if f & 64 != 0 {
				_, _ = read_varint(&rd), read_varint(&rd)
			}
		}
		interests := len(relay.node.interests)
		_, ok := session_load(&relay.node, old[:])
		testing.expect(t, !ok, "revived without counts it may not read")
		testing.expect_value(t, len(relay.node.interests), interests)
	}

	session_close(s.links[0].b)
	session_close(s.links[1].b)
	latest := r.kept_gen
	for no, c in r.pages {
		if no >> PACK_SHIFT != latest {
			free(c.pg)
			delete_key(&r.pages, no)
		}
	}
	for kind in Cached {
		for k, b in relay.remote.host.cache[kind] {
			if kind == .Log || k >> PACK_SHIFT != latest {
				delete(b)
				delete_key(&relay.remote.host.cache[kind], k)
			}
		}
	}
	reloaded_a, ok_a := session_load(&relay.node, saved_a[:])
	reloaded_b, ok_b := session_load(&relay.node, saved_b[:])
	testing.expect(t, ok_a && ok_b)
	if !ok_a || !ok_b {
		return
	}
	s.links[0].b, s.links[1].b = reloaded_a, reloaded_b
	_ = session_output(reloaded_b)
	remote_ops(r)

	place(&s, a, row_b, 1)
	pass :: proc(from, to: ^Session) {
		if b := session_output(from); len(b) > 0 {
			chunk := slice.clone(b, context.temp_allocator)
			session_sent(from, len(chunk))
			_ = session_input(to, chunk)
		}
	}
	pass(s.links[0].a, s.links[0].b)
	told := before_sleep
	heard := false
	for _ in 0 ..< 100 {
		if !relay.node.store.replaying {
			_ = store_sync(&relay.node.store)
		}
		_ = node_retry(&relay.node)
		remote_work(r)
		remote_ops(r)
		pass(s.links[0].b, s.links[0].a)
		if b := session_output(s.links[1].b); len(b) > 0 {
			chunk := slice.clone(b, context.temp_allocator)
			session_sent(s.links[1].b, len(chunk))
			rd := Reader{buf = chunk}
			for rd.pos < len(rd.buf) {
				frame := read_take(&rd, int(read_varint(&rd)))
				if len(frame) > 0 && Message(frame[0]) == .Synced {
					fr := Reader{buf = frame[1:]}
					wid := read_varint(&fr)
					_ = read_u8(&fr)
					_, _ = read_key(&fr), read_key(&fr)
					bef := int(read_varint(&fr))
					_ = read_varint(&fr)
					if wid == 999 {
						heard = true
						told = bef
					}
				}
			}
			_ = session_input(s.links[1].a, chunk)
		}
		remote_ops(r)
		model_tick(&relay.remote.host, r, 1)
		pass(s.links[0].a, s.links[0].b)
		free_all(context.temp_allocator)
	}
	testing.expectf(t, heard && told == before_sleep + 1, "the watcher was told %d before the window (heard %v), not %d", told, heard, before_sleep + 1)
}

@(test)
review_warm_wake_of_a_small_pack_asks_nothing :: proc(t: ^testing.T) {
	keeps :: proc(data: rawptr, kind: Cached, key: u64, bytes: []byte) {
		h := (^Model_Host)(data)
		if old, ok := h.cache[kind][key]; ok {
			delete(old)
		}
		h.cache[kind][key] = slice.clone(bytes)
	}
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	x.remote.host.cache_put = keeps
	test_work(t, &x.store)
	for i in u64(0) ..< 10 {
		review_commit(&x.store, {review_cell(i + 1, 1, 10 + i, {byte(i), 1, 2, 3})})
	}
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	cached := review_pack_cached(&x.host, x.remote.kept_gen)
	testing.expectf(t, cached > 0 && cached <= PAGE_RUN, "a pack of %d pages", cached)
	testing.expect_value(t, x.remote.kept_pages, u64(cached))

	remote_store_close(&x)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	x.remote.host.cache_put = keeps
	remote_ops(&x.remote)
	gets := x.remote.stats.gets
	review_answer_out(t, &x.host, &x.remote)
	testing.expectf(t, gets == 0, "%d gets on a warm wake of a pack of %d pages", gets, cached)
}

@(private)
review_log_store :: proc(t: ^testing.T, x: ^Remote_Store, blocks: int) -> (bytes: int) {
	remote_store_open(t, x, 2048, blocks)
	ROWS :: 300
	big := make([]byte, 6 << 10)
	defer delete(big)
	for i in 0 ..< ROWS {
		body: [24]byte
		put_u64(body[:], 1 << 32 | 1)
		put_u64(body[16:], u64(i))
		row := Id{1 << 32 | u64(i), 7}
		cells := [2]Cell{{row, PLACE, .Place, {u64(i) * 2 + 1, 1}, body[:]}, {row, DATA, .Value, {u64(i) * 2 + 2, 1}, big}}
		remote_store_step(t, x, &cells, proc(s: ^Store, data: rawptr) {store_commit(s, (^[2]Cell)(data)[:])})
		testing.expect(t, store_sync(&x.store))
		remote_store_turn(x, 1 << 20)
		free_all(context.temp_allocator)
	}
	for _ in 0 ..< 5 {
		x.remote.want_checkpoint = true
		remote_store_settle(t, x)
	}
	for _, c in x.remote.blocks {
		delete(c.bytes)
	}
	clear(&x.remote.blocks)
	return ROWS * (len(big) + 100)
}

@(private)
Review_Reader :: struct {
	from: Key,
	to:   Key,
	done: bool,
}

@(private)
review_read_on :: proc(t: ^testing.T, x: ^Remote_Store, f: ^Review_Reader) {
	remote_store_step(t, x, f, proc(s: ^Store, data: rawptr) {
		f := (^Review_Reader)(data)
		scan := tree_scan(s, s.shelf, f.from, f.to)
		rows := 0
		for leaf in tree_next(&scan) {
			cs := row_scan(s, key_row(leaf.key))
			for _ in row_next(s, &cs) {}
			if rows += 1; rows == 4 {
				f.from = key_next(leaf.key)
				return
			}
		}
		f.done = true
	})
}

@(test)
review_slow_reader_keeps_what_it_has_not_read :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	x: Remote_Store
	defer model_host_destroy(&x.host)
	bytes := review_log_store(t, &x, 1)
	defer remote_store_close(&x)
	before := x.remote.stats.log_gets
	f := Review_Reader{KEY_MIN, KEY_MAX, false}
	for turn := 0; !f.done; turn += 1 {
		test_rounds(t, turn, 100_000, "the read never ends")
		review_read_on(t, &x, &f)
		remote_ops(&x.remote)
		model_tick(&x.host, &x.remote, 1 << 20)
		remote_rest(&x.remote)
	}
	gets := x.remote.stats.log_gets - before
	testing.expectf(t, gets <= bytes / EXTENT + 6, "%d reads of the log for %d extents of it", gets, bytes / EXTENT + 1)
}

@(test)
review_a_step_that_misses_keeps_the_blocks_it_read :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x, 64, 1)
	defer remote_store_close(&x)
	r := &x.remote
	r.local_from = 8 * LOG_BLOCK
	for b in ([]u64{0, 3 * LOG_BLOCK}) {
		r.tick += 1
		r.blocks[b] = {make([]byte, LOG_BLOCK), r.tick, false, 0}
	}
	into := make([]byte, 2 * LOG_BLOCK)
	defer delete(into)
	store := r.store
	r.store = nil
	read := remote_log_read(r, 0, into)
	r.store = store
	testing.expect(t, read == .Absent, "a read of a block not there yet was not put off")
	remote_rest(r)
	remote_rest(r)
	_, kept := r.blocks[0]
	testing.expect(t, kept, "a block read by a step that must wait for the next was let go of before the step could be tried again")
	r.store = nil
	read_again := remote_log_read(r, 0, into[:LOG_BLOCK])
	r.store = store
	testing.expect(t, read_again == .Read, "the block kept could not be read")
	remote_rest(r)
	testing.expect(t, len(r.touched) == 0, "a rest kept the list of blocks a step read")
}

@(test)
review_a_step_lists_each_block_it_reads_once_and_leaves_the_steps_before_read :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x, 64, 1)
	defer remote_store_close(&x)
	r := &x.remote
	r.local_from = 8 * LOG_BLOCK
	for b in ([]u64{0, 2 * LOG_BLOCK, 5 * LOG_BLOCK}) {
		r.tick += 1
		r.blocks[b] = {make([]byte, LOG_BLOCK), r.tick, false, 0}
	}
	into := make([]byte, 2 * LOG_BLOCK)
	defer delete(into)
	first := store_begin(&x.store)
	for _ in 0 ..< 1000 {
		read := remote_log_read(r, 0, into[:LOG_BLOCK])
		testing.expect(t, read == .Read, "a block there could not be read")
	}
	testing.expectf(t, len(r.touched) == 1, "a step that read one block 1000 times listed %d", len(r.touched))
	store_end(&x.store, &first, true)
	second := store_begin(&x.store)
	read := remote_log_read(r, 2 * LOG_BLOCK, into)
	testing.expect(t, read == .Absent, "a read of a block not there yet was not put off")
	store_end(&x.store, &second, false)
	testing.expectf(t, len(r.touched) <= len(r.blocks), "%d blocks listed of %d", len(r.touched), len(r.blocks))
	testing.expect(t, r.blocks[0].read, "a block read by a step that was kept was counted unread when a later step missed")
	testing.expect(t, !r.blocks[2 * LOG_BLOCK].read, "a block read by a step that missed was counted read")
}

@(test)
review_a_step_that_misses_keeps_a_block_it_took_from_the_local_cache :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x, 64, 1)
	defer remote_store_close(&x)
	r := &x.remote
	r.local_from = 8 * LOG_BLOCK
	x.host.cache[.Log][0] = make([]byte, LOG_BLOCK)
	into := make([]byte, 2 * LOG_BLOCK)
	defer delete(into)
	step := store_begin(&x.store)
	read := remote_log_read(r, 0, into)
	testing.expect(t, read == .Absent, "a read of a block not there yet was not put off")
	store_end(&x.store, &step, false)
	c, have := r.blocks[0]
	testing.expect(t, have, "a block taken from the local cache was not kept")
	testing.expect(t, !c.read, "a block a step took from the local cache before it missed was counted read, to be let go of before the step is tried again")
}

@(test)
review_readers_read_ahead_each :: proc(t: ^testing.T) {
	state := seeded(5)
	context.random_generator = rand.default_random_generator(&state)
	x: Remote_Store
	defer model_host_destroy(&x.host)
	bytes := review_log_store(t, &x, 256)
	defer remote_store_close(&x)
	before := x.remote.stats.log_gets
	middle: Key
	{
		i := 0
		scan := tree_scan(&x.store, x.store.shelf, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&scan) {
			if i += 1; i == 150 {
				middle = leaf.key
				break
			}
		}
	}
	readers := [2]Review_Reader{{KEY_MIN, middle, false}, {middle, KEY_MAX, false}}
	for turn := 0; !readers[0].done || !readers[1].done; turn += 1 {
		test_rounds(t, turn, 100_000, "the reads never end")
		for &f in readers {
			if !f.done {
				review_read_on(t, &x, &f)
			}
		}
		remote_ops(&x.remote)
		model_tick(&x.host, &x.remote, 1 << 20)
		remote_rest(&x.remote)
	}
	gets := x.remote.stats.log_gets - before
	testing.expectf(t, gets <= bytes / EXTENT + 8, "%d reads of the log for %d extents of it", gets, bytes / EXTENT + 1)
}

@(test)
review_cold_lookup_is_one_round :: proc(t: ^testing.T) {
	state := seeded(COLD_SEED)
	context.random_generator = rand.default_random_generator(&state)
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	keeps :: proc(data: rawptr, kind: Cached, key: u64, bytes: []byte) {
		h := (^Model_Host)(data)
		if old, ok := h.cache[kind][key]; ok {
			delete(old)
		}
		h.cache[kind][key] = slice.clone(bytes)
	}
	x.remote.host.cache_put = keeps
	test_work(t, &x.store)
	ROWS :: 30000
	for i := u64(0); i < ROWS; i += 100 {
		cells: [100]Cell
		for j in u64(0) ..< 100 {
			cells[j] = review_cell(i + j + 1, DATA, 10 + i + j, {byte(j)})
		}
		review_commit(&x.store, cells[:])
		free_all(context.temp_allocator)
	}
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	testing.expectf(t, page(&x.store, x.store.cells.root).level >= 2, "a tree of %d levels", page(&x.store, x.store.cells.root).level + 1)

	remote_store_close(&x)
	for kind in ([?]Cached{.Page, .Log}) {
		for _, b in x.host.cache[kind] {
			delete(b)
		}
		clear(&x.host.cache[kind])
	}
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	x.remote.host.cache_put = keeps
	for turn := 0; x.store.replaying; turn += 1 {
		test_rounds(t, turn, 100_000, "never done replaying")
		store_work(&x.store)
		remote_ops(&x.remote)
		review_answer_out(t, &x.host, &x.remote)
	}
	remote_rest(&x.remote)
	rounds, wanted := 0, 0
	for tries := 0; tries < 10; tries += 1 {
		step := store_begin(&x.store)
		cs := row_scan(&x.store, review_cell(12345, DATA, 0, nil).row)
		for _ in row_next(&x.store, &cs) {}
		missed := store_missed(&x.store, &step)
		store_end(&x.store, &step, false)
		if !missed {
			break
		}
		if len(x.remote.want_pages) > 0 {
			rounds += 1
			wanted += len(x.remote.want_pages)
		}
		remote_ops(&x.remote)
		review_answer_out(t, &x.host, &x.remote)
		remote_rest(&x.remote)
	}
	testing.expectf(t, rounds <= 1, "%d rounds of fetching pages for one row", rounds)
	testing.expectf(t, wanted <= 1, "%d pages wanted for one row", wanted)
}

@(test)
review_checkpoints_wait_for_quiet :: proc(t: ^testing.T) {
	state := seeded(3)
	context.random_generator = rand.default_random_generator(&state)
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	body := make([]byte, 1000)
	defer delete(body)
	write :: proc(t: ^testing.T, x: ^Remote_Store, from, n: u64, body: []byte) {
		for i in from ..< from + n {
			review_commit(&x.store, {review_cell(i + 1, DATA, 10 + i, body)})
			testing.expect(t, store_sync(&x.store))
			remote_store_turn(x, 1 << 20)
			free_all(context.temp_allocator)
		}
	}
	before := x.remote.stats.checkpoints
	n := u64(CHECKPOINT_TAIL / 2 / 1000)
	write(t, &x, 0, n, body)
	testing.expectf(t, x.remote.stats.checkpoints == before, "%d checkpoints while writing went on", x.remote.stats.checkpoints - before)
	testing.expect(t, remote_quiet_due(&x.remote))
	remote_quiet(&x.remote)
	remote_store_settle(t, &x)
	testing.expect_value(t, x.remote.stats.checkpoints, before + 1)
	testing.expect(t, store_tail(&x.store) - x.store.checkpoint <= QUIET_TAIL)
	testing.expect(t, !remote_quiet_due(&x.remote))
	write(t, &x, n, 2, body)
	testing.expect(t, !remote_quiet_due(&x.remote))
	write(t, &x, n + 2, u64(CHECKPOINT_TAIL / 1000) + 2, body)
	testing.expect(t, x.remote.stats.checkpoints >= before + 2)
}

@(test)
review_roster_checkpointed_once_quiet :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	remote_store_settle(t, &x)
	before := x.remote.stats.checkpoints
	x.store.serial = x.store.serial_kept + 1
	remote_store_settle(t, &x)
	testing.expectf(t, x.remote.stats.checkpoints == before, "%d checkpoints for a roster, with nothing yet quiet", x.remote.stats.checkpoints - before)
	testing.expect(t, store_tail(&x.store) - x.store.checkpoint <= x.remote.quiet_tail, "more to replay than a roster alone")
	testing.expect(t, remote_quiet_due(&x.remote), "once quiet, no checkpoint is due for the roster")
	remote_quiet(&x.remote)
	remote_store_settle(t, &x)
	testing.expect_value(t, x.remote.stats.checkpoints, before + 1)
	testing.expect_value(t, x.store.serial_kept, x.store.serial)
	testing.expect(t, !remote_quiet_due(&x.remote))
}

COLD_SEED :: #config(COLD_SEED, 11)

@(test)
review_little_room_whatever_quiet :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	remote_limits(&x.remote, 750_000, 1_500_000)
	x.remote.quiet_tail = 64 << 20
	body := make([]byte, 8192)
	defer delete(body)
	stalled := false
	for i in u64(0) ..< 500 {
		test_halt(t)
		body[0] = byte(i)
		review_commit(&x.store, {review_cell(i + 1, DATA, 10 + i, body)})
		testing.expect(t, store_sync(&x.store))
		if remote_full(&x.remote) {
			stalled = true
			break
		}
		remote_work(&x.remote)
		remote_ops(&x.remote)
		review_answer_out(t, &x.host, &x.remote)
		free_all(context.temp_allocator)
	}
	testing.expectf(t, !stalled, "writing waited, with R2 answering at once: tail %d, local_from %d, checkpoint %d, most %d", store_tail(&x.store), x.remote.local_from, x.store.checkpoint, x.remote.local_most)
}

@(test)
review_little_room_pack_before_extent :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	remote_limits(&x.remote, 0, 2 * EXTENT)
	body := make([]byte, 8192)
	defer delete(body)
	n := u64(0)
	for store_tail(&x.store) <= EXTENT {
		n += 1
		body[0] = byte(n)
		review_commit(&x.store, {review_cell(n, DATA, 10 + n, body)})
		testing.expect(t, store_sync(&x.store))
		remote_work(&x.remote)
		remote_ops(&x.remote)
		free_all(context.temp_allocator)
	}
	review_answer_all(&x, .Put_Pack, true)
	review_answer_all(&x, .Put_Extent, true)
	stalled := false
	for store_tail(&x.store) <= 2 * EXTENT + 16384 {
		test_halt(t)
		n += 1
		body[0] = byte(n)
		review_commit(&x.store, {review_cell(n, DATA, 10 + n, body)})
		testing.expect(t, store_sync(&x.store))
		if remote_full(&x.remote) {
			stalled = true
			break
		}
		remote_work(&x.remote)
		remote_ops(&x.remote)
		review_answer_out(t, &x.host, &x.remote)
		free_all(context.temp_allocator)
	}
	testing.expectf(t, !stalled, "writing waited: tail %d, local_from %d, uploaded %d, checkpoint %d, most %d", store_tail(&x.store), x.remote.local_from, x.remote.uploaded, x.store.checkpoint, x.remote.local_most)
}

@(test)
review_cold_wake_asks_nothing :: proc(t: ^testing.T) {
	keeps :: proc(data: rawptr, kind: Cached, key: u64, bytes: []byte) {
		h := (^Model_Host)(data)
		if old, ok := h.cache[kind][key]; ok {
			delete(old)
		}
		h.cache[kind][key] = slice.clone(bytes)
	}
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	x.remote.host.cache_put = keeps
	test_work(t, &x.store)
	for i in u64(0) ..< 1500 {
		review_commit(&x.store, {review_cell(i + 1, DATA, 100 + i, {byte(i)})})
	}
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	testing.expectf(t, x.remote.kept_pages > PAGE_RUN, "a pack of %d pages", x.remote.kept_pages)
	remote_store_close(&x)
	for kind in ([?]Cached{.Page, .Log}) {
		for _, b in x.host.cache[kind] {
			delete(b)
		}
		clear(&x.host.cache[kind])
	}
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	remote_ops(&x.remote)
	testing.expectf(t, x.remote.stats.gets == 0, "%d gets as it woke, its tops at hand", x.remote.stats.gets)
}

@(test)
review_dead_tops_go_on_waking :: proc(t: ^testing.T) {
	keeps :: proc(data: rawptr, kind: Cached, key: u64, bytes: []byte) {
		h := (^Model_Host)(data)
		if old, ok := h.cache[kind][key]; ok {
			delete(old)
		}
		h.cache[kind][key] = slice.clone(bytes)
	}
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	x.remote.host.cache_put = keeps
	test_work(t, &x.store)
	for i in u64(0) ..< 200 {
		review_commit(&x.store, {review_cell(i + 1, DATA, 100 + i, {byte(i)})})
	}
	x.remote.want_checkpoint = true
	remote_store_settle(t, &x)
	pack1 := x.remote.kept_gen
	for i in u64(0) ..< 200 {
		review_commit(&x.store, {review_cell(i + 1, DATA, 900 + i, {byte(i + 1)})})
	}
	x.remote.want_checkpoint = true
	for _ in 0 ..< 10 {
		if x.remote.inflight != nil {
			break
		}
		remote_work(&x.remote)
		remote_ops(&x.remote)
		review_answer_all(&x, .Get_Pages, true)
	}
	drop := x.remote.host.cache_drop
	x.remote.host.cache_drop = proc(_: rawptr, _: Cached, _, _: u64) {}
	review_answer_all(&x, .Put_Pack, true)
	x.remote.host.cache_drop = drop
	remote_store_close(&x)
	for op in x.host.ops {
		model_free(op)
	}
	clear(&x.host.ops)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	remote_store_settle(t, &x)
	left := 0
	for kind in ([?]Cached{.Page, .Top}) {
		for k, b in x.host.cache[kind] {
			if k >> PACK_SHIFT == pack1 {
				left += len(b) / PAGE_SIZE
			}
		}
	}
	testing.expectf(t, left == 0, "%d pages of dead pack %d still kept", left, pack1)
}

@(test)
review_little_room_small_writes_no_checkpoint :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	remote_limits(&x.remote, 2 << 20, 4 << 20)
	big := make([]byte, 8192)
	defer delete(big)
	turn :: proc(t: ^testing.T, x: ^Remote_Store) {
		testing.expect(t, store_sync(&x.store))
		remote_work(&x.remote)
		remote_ops(&x.remote)
		review_answer_out(t, &x.host, &x.remote)
		free_all(context.temp_allocator)
	}
	n := u64(0)
	for store_tail(&x.store) <= (3 << 20) + 65536 {
		n += 1
		big[0] = byte(n)
		review_commit(&x.store, {review_cell(n, DATA, 10 + n, big)})
		turn(t, &x)
	}
	before := x.remote.stats.checkpoints
	small: [100]byte
	for i in u64(0) ..< 20 {
		n += 1
		small[0] = byte(i)
		review_commit(&x.store, {review_cell(n, DATA, 10 + n, small[:])})
		turn(t, &x)
	}
	testing.expectf(t, x.remote.stats.checkpoints == before, "%d checkpoints for 20 small writes: tail %d, local_from %d, uploaded %d", x.remote.stats.checkpoints - before, store_tail(&x.store), x.remote.local_from, x.remote.uploaded)
}

@(test)
review_broken_pack_fails :: proc(t: ^testing.T) {
	for cut in ([?]bool{true, false}) {
		x: Remote_Store
		defer model_host_destroy(&x.host)
		remote_store_open(t, &x)
		test_work(t, &x.store)
		for i in u64(0) ..< 200 {
			review_commit(&x.store, {review_cell(i + 1, 1, 10 + i, {byte(i)})})
		}
		x.remote.want_checkpoint = true
		remote_store_settle(t, &x)
		latest := Remote_Object{x.remote.kept_gen, true}
		remote_store_close(&x)
		for kind in Cached {
			for _, b in x.host.cache[kind] {
				delete(b)
			}
			clear(&x.host.cache[kind])
		}
		pack := x.host.objects[latest]
		testing.expect(t, len(pack) > 2 * PAGE_SIZE)
		if cut {
			x.host.objects[latest] = pack[:PAGE_SIZE]
		} else {
			slice.fill(pack[PAGE_SIZE:], 0xff)
		}
		remote_store_open(t, &x)
		defer remote_store_close(&x)
		gets := x.host.class_b
		for tries := 0; tries < 100 && !x.store.failed; tries += 1 {
			st := store_begin(&x.store)
			_ = census(&x.store)
			missed := store_missed(&x.store, &st)
			store_end(&x.store, &st, !missed)
			testing.expect(t, missed, "read what is not there")
			remote_ops(&x.remote)
			model_tick(&x.host, &x.remote, 1 << 20)
			free_all(context.temp_allocator)
		}
		gets = x.host.class_b - gets
		testing.expectf(t, x.store.failed, "a pack %s: not failed, after %d gets", "cut short" if cut else "damaged", gets)
		testing.expectf(t, gets <= 4, "a pack %s: %d gets", "cut short" if cut else "damaged", gets)
	}
}

@(test)
review_no_session_sleeps_owing_a_reply_to_a_comparison :: proc(t: ^testing.T) {
	state := seeded(141)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 2)
	for i in 0 ..< 20 {
		sim_put(&s, s.nodes[1], u64(i))
	}
	pass_all(&s)
	at := s.links[0].b
	drain :: proc(at: ^Session) -> []byte {
		said := make([dynamic]byte, context.temp_allocator)
		for out := session_output(at); len(out) > 0; out = session_output(at) {
			append(&said, ..out)
			session_sent(at, len(out))
		}
		return said[:]
	}
	_ = drain(at)
	watch :: proc(t: ^testing.T, at: ^Session, id: u64, known: bool, drain: proc(at: ^Session) -> []byte) -> (name: u64) {
		f: [dynamic]byte
		defer delete(f)
		h := frame_begin(&f, .Watch)
		write_varint(&f, id)
		flags := Watch_Flags{data = true, known = known}
		write_u8(&f, u8(flags))
		write_key(&f, scope_lo(1))
		write_key(&f, scope_hi(1))
		write_varint(&f, 0)
		if known {
			write_varint(&f, 1)
			write_pair(&f, Print{1, 2})
		}
		frame_end(&f, h)
		testing.expect(t, session_input(at, f[:]))
		r := Reader{buf = drain(at)}
		for r.pos < len(r.buf) && !r.bad {
			frame := read_bytes(&r)
			if Message(frame[0]) == .Recon {
				g := Reader{buf = frame[1:]}
				name = read_varint(&g) >> 1
			}
		}
		return
	}
	agree :: proc(t: ^testing.T, at: ^Session, name, id: u64, drain: proc(at: ^Session) -> []byte) -> (level: bool) {
		f: [dynamic]byte
		defer delete(f)
		h := frame_begin(&f, .Recon)
		write_varint(&f, name << 1)
		write_key(&f, scope_lo(1))
		frame_end(&f, h)
		testing.expect(t, session_input(at, f[:]))
		r := Reader{buf = drain(at)}
		for r.pos < len(r.buf) && !r.bad {
			frame := read_bytes(&r)
			if Message(frame[0]) == .Synced {
				g := Reader{buf = frame[1:]}
				level ||= read_varint(&g) == id
			}
		}
		return
	}
	saved := make([dynamic]byte, context.temp_allocator)
	one := watch(t, at, 1, true, drain)
	testing.expect(t, one != 0, "nothing was compared: the test does not test")
	testing.expect(t, !session_save(at, &saved), "saved owing a reply to a comparison")
	testing.expect(t, agree(t, at, one, 1, drain), "the reply was not taken")
	clear(&saved)
	testing.expect(t, session_save(at, &saved), "not saved, though it owed nothing")
	two := watch(t, at, 2, true, drain)
	testing.expect(t, watch(t, at, 2, false, drain) == 0)
	clear(&saved)
	testing.expect(t, !session_save(at, &saved), "saved owing a reply to a comparison asked for again since")
	_ = agree(t, at, two, 2, drain)
	clear(&saved)
	testing.expect(t, session_save(at, &saved), "not saved, though it owed nothing")
	relay := &s.nodes[2].node
	session_close(s.links[0].b)
	woken, ok := session_load(relay, saved[:])
	testing.expect(t, ok)
	if !ok {
		return
	}
	s.links[0].b = woken
	three := watch(t, woken, 3, true, drain)
	testing.expect(t, three != 0, "nothing was compared once woken: the test does not test")
	testing.expect(t, agree(t, woken, three, 3, drain), "the reply to a comparison begun once woken was not taken")
}

@(test)
review_a_reply_unheeded_is_owed_no_longer :: proc(t: ^testing.T) {
	state := seeded(144)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 2)
	for i in 0 ..< 20 {
		sim_put(&s, s.nodes[1], u64(i))
	}
	pass_all(&s)
	at := s.links[0].b
	drain :: proc(at: ^Session) -> []byte {
		said := make([dynamic]byte, context.temp_allocator)
		for out := session_output(at); len(out) > 0; out = session_output(at) {
			append(&said, ..out)
			session_sent(at, len(out))
		}
		return said[:]
	}
	_ = drain(at)
	f: [dynamic]byte
	defer delete(f)
	h := frame_begin(&f, .Watch)
	write_varint(&f, 1)
	flags := Watch_Flags{data = true, known = true}
	write_u8(&f, u8(flags))
	write_key(&f, scope_lo(1))
	write_key(&f, scope_hi(1))
	write_varint(&f, 0)
	write_varint(&f, 1)
	write_pair(&f, Print{1, 2})
	frame_end(&f, h)
	testing.expect(t, session_input(at, f[:]))
	name: u64
	r := Reader{buf = drain(at)}
	for r.pos < len(r.buf) && !r.bad {
		frame := read_bytes(&r)
		if Message(frame[0]) == .Recon {
			g := Reader{buf = frame[1:]}
			name = read_varint(&g) >> 1
		}
	}
	testing.expect(t, name != 0 && replies_owed(at) == 1, "nothing was compared: the test does not test")
	relay := &s.nodes[2].node
	rights :: proc(n: ^Node, device: Key32, read: bool) {
		m := roster_member(&n.roster, device)
		for &g in m.grants {
			if g.scope == 1 {
				if read {
					g.rights += {.Read}
				} else {
					g.rights -= {.Read}
				}
			}
		}
	}
	rights(relay, at.peer, false)
	session_authorize(at)
	testing.expect(t, .Read not_in session_rights(at, 1), "it may read still: the test does not test")
	clear(&f)
	h = frame_begin(&f, .Recon)
	write_varint(&f, name << 1)
	write_key(&f, scope_lo(1))
	frame_end(&f, h)
	testing.expect(t, session_input(at, f[:]))
	rights(relay, at.peer, true)
	session_authorize(at)
	_ = drain(at)
	testing.expect_value(t, replies_owed(at), 0)
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(at, &saved), "not saved, though it owed nothing")
}

@(test)
review_a_reply_to_nothing_said_is_owed_nothing :: proc(t: ^testing.T) {
	state := seeded(146)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 2)
	for i in 0 ..< 20 {
		sim_put(&s, s.nodes[1], u64(i))
	}
	pass_all(&s)
	at := s.links[0].b
	for out := session_output(at); len(out) > 0; out = session_output(at) {
		session_sent(at, len(out))
	}
	f: [dynamic]byte
	defer delete(f)
	h := frame_begin(&f, .Watch)
	write_varint(&f, 1)
	flags := Watch_Flags{data = true, known = true}
	write_u8(&f, u8(flags))
	write_key(&f, scope_lo(1))
	write_key(&f, scope_hi(1))
	write_varint(&f, 0)
	write_varint(&f, 1)
	write_pair(&f, Print{1, 2})
	frame_end(&f, h)
	testing.expect(t, session_input(at, f[:]))
	for out := session_output(at); len(out) > 0; out = session_output(at) {
		session_sent(at, len(out))
	}
	testing.expect_value(t, replies_owed(at), 1)
	for name in ([]u64{0, 7, 999, 1 << 40}) {
		clear(&f)
		h = frame_begin(&f, .Recon)
		write_varint(&f, name << 1)
		write_key(&f, scope_lo(1))
		frame_end(&f, h)
		testing.expect(t, session_input(at, f[:]))
	}
	testing.expect_value(t, replies_owed(at), 1)
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, !session_save(at, &saved), "saved while a comparison is owed a reply")
}

@(test)
review_replies_owed_are_bounded :: proc(t: ^testing.T) {
	state := seeded(152)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 1, 64)
	defer sim_destroy(&s)
	sim_link(&s, 1, 2)
	sim_put(&s, s.nodes[1], 1)
	pass_all(&s)
	at := s.links[0].b
	f: [dynamic]byte
	defer delete(f)
	h := frame_begin(&f, .Watch)
	write_varint(&f, 1)
	flags := Watch_Flags{data = true, known = true}
	write_u8(&f, u8(flags))
	write_key(&f, scope_lo(1))
	write_key(&f, scope_hi(1))
	write_varint(&f, 0)
	write_varint(&f, 0)
	write_pair(&f, Print{})
	frame_end(&f, h)
	for i in 0 ..< MAX_INTERESTS {
		_ = session_input(at, f[:])
		if at.closing {
			testing.expectf(t, false, "let go of after %d, owed less than a peer may have watches", i)
			return
		}
	}
	testing.expect_value(t, replies_owed(at), MAX_INTERESTS)
	_ = session_input(at, f[:])
	testing.expect(t, at.closing, "owed more replies than a peer may have watches")
}

@(test)
review_broken_log_extent_fails :: proc(t: ^testing.T) {
	Mode :: enum {
		Absent_First,
		Empty_First,
		Short_First,
		Absent_Second,
	}
	for mode in Mode {
		x: Remote_Store
		defer model_host_destroy(&x.host)
		remote_store_open(t, &x)
		remote_limits(&x.remote, 0, LOCAL_MOST)
		test_work(t, &x.store)

		body := make([]byte, SEGMENT / 64)
		defer delete(body)
		rows := u64(0)
		canary_first, canary_second: u64
		for store_tail(&x.store) < SEGMENT {
			rows += 1
			before := store_tail(&x.store)
			body[0] = byte(rows)
			review_commit(&x.store, {review_cell(rows, DATA, 100 + rows, body)})
			if canary_first == 0 && before < EXTENT {
				canary_first = rows
			}
			if canary_second == 0 && before >= EXTENT && before < SEGMENT {
				canary_second = rows
			}
		}
		testing.expect(t, canary_first > 0 && canary_second > 0)
		testing.expect(t, store_sync(&x.store))
		for turn := 0; x.remote.uploaded < SEGMENT || x.remote.local_from < SEGMENT; turn += 1 {
			test_rounds(t, turn, 100_000, "the segment is never uploaded")
			x.remote.want_checkpoint = true
			remote_store_settle(t, &x)
		}
		testing.expectf(t, x.remote.uploaded >= SEGMENT && x.remote.local_from >= SEGMENT, "%v: uploaded %d local_from %d", mode, x.remote.uploaded, x.remote.local_from)
		testing.expect(t, Remote_Object{0, false} in x.host.objects)
		testing.expect(t, Remote_Object{1, false} in x.host.objects)

		for r in u64(1) ..= rows {
			if r == canary_first || r == canary_second {
				continue
			}
			for {
				st := store_begin(&x.store)
				store_commit(&x.store, {review_cell(r, DATA, 900 + r, {1})})
				if !store_missed(&x.store, &st) {
					store_end(&x.store, &st, true)
					break
				}
				store_end(&x.store, &st, false)
				remote_ops(&x.remote)
				model_tick(&x.host, &x.remote, 1 << 20)
			}
		}
		testing.expect(t, store_sync(&x.store))
		remote_store_close(&x)
		for op in x.host.ops {
			model_free(op)
		}
		clear(&x.host.ops)
		for kind in Cached {
			for _, b in x.host.cache[kind] {
				delete(b)
			}
			clear(&x.host.cache[kind])
		}

		switch mode {
		case .Absent_First:
			o := Remote_Object{0, false}
			delete(x.host.objects[o])
			delete_key(&x.host.objects, o)
		case .Empty_First:
			o := Remote_Object{0, false}
			delete(x.host.objects[o])
			x.host.objects[o] = make([]byte, 0)
		case .Short_First:
			o := Remote_Object{0, false}
			short := slice.clone(x.host.objects[o][:LOG_BLOCK / 2])
			delete(x.host.objects[o])
			x.host.objects[o] = short
		case .Absent_Second:
			o := Remote_Object{1, false}
			delete(x.host.objects[o])
			delete_key(&x.host.objects, o)
		}

		remote_store_open(t, &x)
		remote_limits(&x.remote, 0, LOCAL_MOST)
		defer remote_store_close(&x)
		for _ in 0 ..< 200 {
			store_work(&x.store)
			remote_work(&x.remote)
			remote_ops(&x.remote)
			if len(x.host.ops) > 0 {
				model_tick(&x.host, &x.remote, 1 << 20)
			}
			free_all(context.temp_allocator)
			if x.store.failed {
				break
			}
		}
		store_work(&x.store)

		testing.expectf(t, x.store.failed, "%v: store did not fail on broken uploaded extent", mode)
		for b, blk in x.remote.blocks {
			testing.expectf(t, len(blk.bytes) > 0, "%v: cached a 0-byte log block at %d", mode, b)
		}
		testing.expectf(t, !x.store.evac.scanning, "%v: evac entered scanning on broken uploaded extent", mode)
		testing.expectf(t, !slice.contains(x.store.evacuated[:], u64(0)), "%v: segment 0 was evacuated on broken extent", mode)

		st := store_begin(&x.store)
		_, ok1 := tree_get(&x.store, x.store.cells, cell_key({u64(1) << 48, canary_first}, DATA, .Value, {100 + canary_first, canary_first + 1}))
		_, ok2 := tree_get(&x.store, x.store.cells, cell_key({u64(1) << 48, canary_second}, DATA, .Value, {100 + canary_second, canary_second + 1}))
		missed := store_missed(&x.store, &st)
		store_end(&x.store, &st, !missed)
		for turn := 0; missed; turn += 1 {
			test_rounds(t, turn, 100_000, "the canaries are never read")
			remote_ops(&x.remote)
			model_tick(&x.host, &x.remote, 1 << 20)
			st = store_begin(&x.store)
			_, ok1 = tree_get(&x.store, x.store.cells, cell_key({u64(1) << 48, canary_first}, DATA, .Value, {100 + canary_first, canary_first + 1}))
			_, ok2 = tree_get(&x.store, x.store.cells, cell_key({u64(1) << 48, canary_second}, DATA, .Value, {100 + canary_second, canary_second + 1}))
			missed = store_missed(&x.store, &st)
			store_end(&x.store, &st, !missed)
		}
		testing.expectf(t, ok1 && ok2, "%v: live canary cell was lost (ok1=%v ok2=%v)", mode, ok1, ok2)
	}
}

@(test)
review_deleted_log_extent_does_not_fail :: proc(t: ^testing.T) {
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	defer remote_store_close(&x)
	test_work(t, &x.store)
	x.remote.uploaded = SEGMENT
	append(&x.remote.deletes, Remote_Object{number = 0, pack = false})
	op := remote_op(&x.remote, .Get_Log)
	op.number = 0
	op.off = 0
	op.len = LOG_BLOCK
	x.remote.getting_blocks[0] = op.id
	remote_done(&x.remote, op.id, true, absent = true)
	testing.expect(t, !x.store.failed, "deleted log extent failed the store")
	testing.expect(t, 0 not_in x.remote.blocks, "deleted log extent cached a 0-byte block")
}

@(test)
review_straddling_rolled_mark_evacuates :: proc(t: ^testing.T) {
	segment, extent := u64(SEGMENT), u64(EXTENT)
	if segment < 2 * extent {
		return
	}
	x: Remote_Store
	defer model_host_destroy(&x.host)
	remote_store_open(t, &x)
	remote_limits(&x.remote, 0, LOCAL_MOST)
	test_work(t, &x.store)

	big_row := u64(1)
	big_body := make([]byte, EXTENT / 2 + 1024)
	defer delete(big_body)
	big_body[0] = 0xAB
	review_commit(&x.store, {review_cell(big_row, DATA, 100, big_body)})

	fill_body := make([]byte, SEGMENT / 64)
	defer delete(fill_body)
	rows := big_row
	for store_tail(&x.store) < SEGMENT {
		rows += 1
		fill_body[0] = byte(rows)
		review_commit(&x.store, {review_cell(rows, DATA, 100 + rows, fill_body)})
	}
	seg0_last := rows

	for r in big_row + 1 ..= seg0_last {
		review_commit(&x.store, {review_cell(r, DATA, 900 + r, {1})})
	}

	target := segment - extent - 4
	seg1_first := rows + 1
	batch := make([dynamic]Cell)
	defer delete(batch)
	small := [1]byte{0x42}
	for store_tail(&x.store) < SEGMENT + target - 2000 {
		clear(&batch)
		for _ in 0 ..< 32 {
			rows += 1
			append(&batch, review_cell(rows, DATA, 100 + rows, small[:]))
		}
		review_commit(&x.store, batch[:])
	}

	rows += 1
	pad_row := rows
	probe_buf := make([dynamic]byte)
	defer delete(probe_buf)
	probe_body := make([]byte, 200)
	defer delete(probe_body)
	probe_cell := review_cell(pad_row, DATA, 100 + pad_row, probe_body)
	write_cell(&probe_buf, &probe_cell, false)
	overhead := RECORD_HEAD + len(probe_buf) - len(probe_body)

	rem := int(SEGMENT + target - store_tail(&x.store))
	pad_len := rem - overhead
	testing.expectf(t, pad_len >= 128 && pad_len < 16384, "unexpected pad_len %d (rem %d, overhead %d)", pad_len, rem, overhead)
	pad_body := make([]byte, pad_len)
	defer delete(pad_body)
	review_commit(&x.store, {review_cell(pad_row, DATA, 100 + pad_row, pad_body)})
	testing.expect_value(t, store_tail(&x.store), SEGMENT + target)
	seg1_last := rows

	testing.expect(t, store_sync(&x.store))
	for turn := 0; x.remote.uploaded < 2 * SEGMENT || x.remote.local_from < 2 * SEGMENT || store_tail(&x.store) < 2 * SEGMENT; turn += 1 {
		test_rounds(t, turn, 100_000, "the segments are never uploaded")
		x.remote.want_checkpoint = true
		remote_store_settle(t, &x)
	}
	tail_extent := Remote_Object{number = 2 * SEGMENT / EXTENT - 1, pack = false}
	tail_bytes, has_tail := x.host.objects[tail_extent]
	testing.expectf(t, has_tail && len(tail_bytes) == 4, "expected 4-byte straddling ROLLED tail extent, got has=%v len=%d", has_tail, len(tail_bytes))

	for r in seg1_first + 1 ..= seg1_last {
		for {
			st := store_begin(&x.store)
			store_commit(&x.store, {review_cell(r, DATA, 900 + r, {2})})
			if !store_missed(&x.store, &st) {
				store_end(&x.store, &st, true)
				break
			}
			store_end(&x.store, &st, false)
			remote_ops(&x.remote)
			model_tick(&x.host, &x.remote, 1 << 20)
		}
	}
	testing.expect(t, store_sync(&x.store))
	remote_store_close(&x)
	for op in x.host.ops {
		model_free(op)
	}
	clear(&x.host.ops)
	for kind in Cached {
		for _, b in x.host.cache[kind] {
			delete(b)
		}
		clear(&x.host.cache[kind])
	}

	remote_store_open(t, &x)
	remote_limits(&x.remote, 0, LOCAL_MOST)
	defer remote_store_close(&x)
	for _ in 0 ..< 500 {
		store_work(&x.store)
		remote_work(&x.remote)
		remote_ops(&x.remote)
		if len(x.host.ops) > 0 {
			model_tick(&x.host, &x.remote, 1 << 20)
		}
		free_all(context.temp_allocator)
		if x.store.failed || slice.contains(x.store.evacuated[:], u64(1)) || (tail_extent not_in x.host.objects) {
			break
		}
	}
	testing.expect(t, !x.store.failed, "store failed on legitimate straddling ROLLED tail extent")
	testing.expect(t, slice.contains(x.store.evacuated[:], u64(1)) || (tail_extent not_in x.host.objects), "segment 1 did not finish evacuating")

	st := store_begin(&x.store)
	_, ok := tree_get(&x.store, x.store.cells, cell_key({u64(1) << 48, seg1_first}, DATA, .Value, {100 + seg1_first, seg1_first + 1}))
	missed := store_missed(&x.store, &st)
	store_end(&x.store, &st, !missed)
	for turn := 0; missed; turn += 1 {
		test_rounds(t, turn, 100_000, "the canary is never read")
		remote_ops(&x.remote)
		model_tick(&x.host, &x.remote, 1 << 20)
		st = store_begin(&x.store)
		_, ok = tree_get(&x.store, x.store.cells, cell_key({u64(1) << 48, seg1_first}, DATA, .Value, {100 + seg1_first, seg1_first + 1}))
		missed = store_missed(&x.store, &st)
		store_end(&x.store, &st, !missed)
	}
	testing.expect(t, ok, "live canary cell from segment 1 was lost")
}
