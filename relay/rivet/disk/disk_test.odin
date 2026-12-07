package sql_disk

import "core:log"
import "core:math/rand"
import "core:slice"
import "core:testing"
import "libs:zsp/zsp"

SEEDS :: #config(DISK_SEEDS, 40)

// The model a disk is held to: zsp's own disk in memory, as the system shows it (`seen`), and as it was at the last sync
// (`kept`), which is what a process killed finds again.
@(private = "file")
Model :: struct {
	seen, kept: zsp.Memory_Disk,
}

@(private = "file")
memory_clone :: proc(into, from: ^zsp.Memory_Disk) {
	zsp.memory_disk_destroy(into)
	into^ = {}
	for seg, b in from.log {
		into.log[seg] = slice.clone_to_dynamic(b[:])
	}
	for no, pg in from.pages {
		into.pages[no] = new_clone(pg^)
	}
}

// Where the model's log ends: Memory_Disk keeps a segment emptied by a cut, and says the log reaches its start; zsp's disk
// on files (host/disk.odin) counts no empty segment, and nor does this one, before a reopen or after.
@(private = "file")
model_end :: proc(m: ^zsp.Memory_Disk) -> (end: u64) {
	for seg, b in m.log {
		if len(b) > 0 {
			end = max(end, seg * zsp.SEGMENT + u64(len(b)))
		}
	}
	return
}

@(private = "file")
reopen :: proc(t: ^testing.T, d: ^Sql_Disk, f: ^Fake, options := Options{}) {
	close(d)
	testing.expect(t, open(d, fake_backend(f), options), "the disk opens again")
}

// Whatever is done, in whatever order, a disk reads as zsp's own in memory does; and killed, as that did at its last sync.
@(test)
reads_as_memory_does :: proc(t: ^testing.T) {
	for seed in 0 ..< SEEDS {
		state := rand.create(u64(seed) + 1)
		context.random_generator = rand.default_random_generator(&state)
		f: Fake
		defer fake_destroy(&f)
		d: Sql_Disk
		// Small budgets, so that blocks and pages are let go of and read again.
		pool := Pool{pages_most = 8, blocks_most = 4 * BLOCK}
		defer pool_destroy(&pool)
		options := Options{pool = &pool}
		testing.expect(t, open(&d, fake_backend(&f), options))
		m: Model
		defer {
			zsp.memory_disk_destroy(&m.seen)
			zsp.memory_disk_destroy(&m.kept)
		}
		disk, seen := as_disk(&d), zsp.memory_disk(&m.seen)
		for _ in 0 ..< 400 {
			end := model_end(&m.seen)
			switch r := rand.int_max(100); {
			case r < 40:
				// Appended, mostly; now and then from the next segment on, or over what is there, or past the end.
				off := end
				switch rand.int_max(10) {
				case 0:
					off = (end / zsp.SEGMENT + 1) * zsp.SEGMENT
				case 1:
					off = end - min(end % zsp.SEGMENT, u64(rand.int_max(3000)))
				case 2:
					off = end + u64(rand.int_max(100))
				}
				n := 1 + rand.int_max(5000 if rand.int_max(20) > 0 else 300_000)
				n = min(n, int(zsp.SEGMENT - off % zsp.SEGMENT))
				bytes := make([]byte, n, context.temp_allocator)
				for &b in bytes {
					b = byte(rand.uint32())
				}
				testing.expect(t, disk.log_write(&d, off, bytes))
				seen.log_write(&m.seen, off, bytes)
			case r < 45:
				off := u64(rand.int63_max(i64(end) + 1))
				if rand.int_max(3) == 0 {
					off = off / zsp.SEGMENT * zsp.SEGMENT // where a segment begins, which leaves it empty
				}
				disk.log_truncate(&d, off)
				seen.log_truncate(&m.seen, off)
			case r < 48:
				seg := u64(rand.int63_max(i64(end / zsp.SEGMENT) + 1))
				disk.log_drop(&d, seg)
				seen.log_drop(&m.seen, seg)
			case r < 60:
				no := zsp.Page_No(rand.int_max(40))
				pg: zsp.Page
				pg.level = u16(rand.int_max(3))
				pg.count = u16(rand.int_max(50))
				pg.number = rand.uint64()
				bytes := ([^]byte)(&pg)[:size_of(zsp.Page)]
				testing.expect(t, disk.page_write(&d, no, bytes))
				seen.page_write(&m.seen, no, bytes)
			case r < 70:
				if rand.int_max(2) == 0 {
					testing.expect(t, disk.log_sync(&d))
				} else {
					testing.expect(t, disk.page_sync(&d))
				}
				memory_clone(&m.kept, &m.seen)
			case r < 75:
				reopen(t, &d, &f, options)
				memory_clone(&m.seen, &m.kept)
			case:
				hi := end + 2000
				off := u64(rand.int63_max(i64(hi) + 1))
				n := 1 + rand.int_max(8000 if rand.int_max(10) > 0 else 600_000)
				want := make([]byte, n, context.temp_allocator)
				got := make([]byte, n, context.temp_allocator)
				w, g := seen.log_read(&m.seen, off, want), disk.log_read(&d, off, got)
				testing.expectf(t, w == g, "seed %d: a read of %d at %d is %v, not %v", seed, n, off, g, w)
				if w == .Read && g == .Read {
					testing.expectf(t, slice.equal(want, got), "seed %d: a read of %d at %d reads otherwise", seed, n, off)
				}
			}
			e1 := model_end(&m.seen)
			e2, k2 := disk.log_end(&d)
			testing.expectf(t, k2 && e1 == e2, "seed %d: the log ends at %d, not %d", seed, e2, e1)
			for no in zsp.Page_No(0) ..< 40 {
				a, b := seen.page(&m.seen, no), disk.page(&d, no)
				testing.expectf(t, (a == nil) == (b == nil), "seed %d: page %d there: %v, not %v", seed, no, b != nil, a != nil)
				if a != nil && b != nil {
					testing.expectf(t, slice.equal(([^]byte)(a)[:size_of(zsp.Page)], ([^]byte)(b)[:size_of(zsp.Page)]), "seed %d: page %d reads otherwise", seed, no)
				}
			}
			if testing.failed(t) {
				break
			}
			free_all(context.temp_allocator)
		}
		close(&d)
		if testing.failed(t) {
			return
		}
	}
}

// A row of its own, each: a value, or placed in one of a few lists.
@(private = "file")
cell :: proc(time: u64, size: int) -> zsp.Cell {
	body := make([]byte, max(size, 24), context.temp_allocator)
	for &b in body {
		b = byte(rand.uint32())
	}
	c := zsp.Cell{row = {1 << 32, time}, slot = zsp.DATA, kind = .Value, stamp = {time, 0}, body = body}
	if rand.int_max(3) == 0 {
		c.kind, c.slot = .Place, zsp.PLACE
		zsp.put_u64(body, 1 << 32 | u64(rand.int_max(5)))
		zsp.put_u64(body[8:], 1)
		zsp.put_u64(body[16:], u64(rand.int_max(10)))
	}
	return c
}

// A store kept on it holds every commit that was synced, through checkpoints, rolls, and processes killed at any
// moment, and the same as a store in memory does.
@(test)
a_store_loses_nothing_synced :: proc(t: ^testing.T) {
	for seed in 0 ..< max(SEEDS / 4, 1) {
		state := rand.create(u64(seed) + 100)
		context.random_generator = rand.default_random_generator(&state)
		f: Fake
		defer fake_destroy(&f)
		d: Sql_Disk
		testing.expect(t, open(&d, fake_backend(&f)))
		s, ref: zsp.Store
		m: zsp.Memory_Disk
		defer zsp.memory_disk_destroy(&m)
		testing.expect(t, zsp.store_open(&s, as_disk(&d)))
		testing.expect(t, zsp.store_open(&ref, zsp.memory_disk(&m)))
		acked: [dynamic]zsp.Cell
		pending: [dynamic]zsp.Cell
		defer {
			for a in acked {
				delete(a.body)
			}
			for a in pending {
				delete(a.body)
			}
			delete(acked)
			delete(pending)
		}
		time := u64(1)
		for round in 0 ..< 300 {
			cells: [4]zsp.Cell
			for &c in cells {
				time += 1
				c = cell(time, 1 + rand.int_max(6000))
				kept := c
				kept.body = slice.clone(c.body)
				append(&pending, kept)
			}
			testing.expect_value(t, zsp.store_commit(&s, cells[:]), 4)
			testing.expect_value(t, zsp.store_commit(&ref, cells[:]), 4)
			switch r := rand.int_max(20); {
			case r < 8:
				testing.expect(t, zsp.store_sync(&s))
				testing.expect(t, zsp.store_sync(&ref))
				append(&acked, ..pending[:])
				clear(&pending)
			case r < 10:
				testing.expect(t, zsp.store_checkpoint(&s))
				testing.expect(t, zsp.store_checkpoint(&ref))
				append(&acked, ..pending[:])
				clear(&pending)
			case r < 12:
				// Killed: as the store was at its last sync, whatever it had flushed since.
				if rand.int_max(2) == 0 {
					testing.expect(t, zsp.store_flush(&s))
				}
				zsp.store_close(&s)
				reopen(t, &d, &f)
				testing.expect(t, zsp.store_open(&s, as_disk(&d)), "the store opens again")
				for a in pending {
					delete(a.body)
				}
				clear(&pending)
				// And the store in memory as it would have been, from what was synced alone.
				zsp.store_close(&ref)
				zsp.memory_disk_destroy(&m)
				m = {}
				testing.expect(t, zsp.store_open(&ref, zsp.memory_disk(&m)))
				for a in acked {
					_ = zsp.store_commit(&ref, {a})
				}
				testing.expect(t, zsp.store_sync(&ref))
			}
			if round % 10 == 0 || round == 299 {
				for a in acked {
					c, ok := zsp.store_cell(&s, a.row, a.slot, a.kind, a.stamp)
					testing.expectf(t, ok && slice.equal(c.body, a.body), "seed %d round %d: a synced cell of row %v is lost", seed, round, a.row)
					if !ok {
						break
					}
				}
				testing.expect_value(t, zsp.store_range(&s, zsp.KEY_MIN, zsp.KEY_MAX), zsp.store_range(&ref, zsp.KEY_MIN, zsp.KEY_MAX))
			}
			testing.expect(t, !s.failed, "the store has not failed")
			if testing.failed(t) {
				break
			}
			free_all(context.temp_allocator)
		}
		zsp.store_close(&s)
		zsp.store_close(&ref)
		close(&d)
		if testing.failed(t) {
			return
		}
	}
}

// Asked of the database: a sync, one transaction, or several of at most BATCH_MOST; opening, a request for where the log
// ends, one for the format, and one for every BRANCHES_AT_ONCE branches; and a log read, READ_MOST at most a request.
@(test)
few_round_trips :: proc(t: ^testing.T) {
	when zsp.SEGMENT < 16 << 20 {
		return // it writes 10 MiB to one segment
	}
	f: Fake
	defer fake_destroy(&f)
	// A pool of its own, whatever other tests have open meanwhile: what it reads again from memory is its whole budget's.
	pool: Pool
	defer pool_destroy(&pool)
	options := Options{pool = &pool}
	d: Sql_Disk
	testing.expect(t, open(&d, fake_backend(&f), options))
	testing.expect_value(t, f.requests, 3)
	disk := as_disk(&d)
	big := make([]byte, 10 << 20)
	defer delete(big)
	for &b, i in big {
		b = byte(i * 7)
	}
	testing.expect(t, disk.log_write(&d, 0, big))
	for no in zsp.Page_No(0) ..< 1500 {
		pg: zsp.Page
		pg.level = 1 if no % 3 == 0 else 0
		testing.expect(t, disk.page_write(&d, no, ([^]byte)(&pg)[:size_of(zsp.Page)]))
	}
	f.requests = 0
	testing.expect(t, disk.page_sync(&d))
	testing.expectf(t, f.requests >= 3 && f.requests <= 4, "a sync of 10 MiB and 1500 pages took %d requests", f.requests)
	for off, row in f.rows {
		testing.expect(t, len(row) <= ROW_MOST && off % ROW_MOST == 0)
	}
	f.requests = 0
	reopen(t, &d, &f, options)
	// The format, the log's end, and 501 pages: 500 branches, the first of them a header, and the other header.
	testing.expect_value(t, f.requests, 3)
	testing.expect_value(t, d.stats.branches, 501)
	f.requests = 0
	got := make([]byte, len(big))
	defer delete(got)
	testing.expect_value(t, disk.log_read(&d, 0, got), zsp.Log_Read.Read)
	testing.expect(t, slice.equal(got, big))
	testing.expect_value(t, f.requests, 3)
	// Read again, from memory, as far as the budget holds it.
	f.requests = 0
	testing.expect_value(t, disk.log_read(&d, 10 << 20 - 1000, got[:1000]), zsp.Log_Read.Read)
	testing.expect_value(t, f.requests, 0)
	// What a sync made durable is read from memory too.
	testing.expect(t, disk.log_write(&d, 10 << 20, big[:100]))
	testing.expect(t, disk.log_sync(&d))
	f.requests = 0
	testing.expect_value(t, disk.log_read(&d, 10 << 20 - 50, got[:150]), zsp.Log_Read.Read)
	testing.expect_value(t, f.requests, 0)
	close(&d)
}

// A transaction that fails says the sync failed, and every call after it fails; nothing it held is there after, nor
// anything after it, and all before it is.
@(test)
a_failed_commit_is_said :: proc(t: ^testing.T) {
	f: Fake
	defer fake_destroy(&f)
	d: Sql_Disk
	testing.expect(t, open(&d, fake_backend(&f)))
	disk := as_disk(&d)
	testing.expect(t, disk.log_write(&d, 0, {1, 2, 3}))
	testing.expect(t, disk.log_sync(&d))
	f.failing = 1 // the next
	testing.expect(t, disk.log_write(&d, 3, {4, 5}))
	testing.expect(t, !disk.log_sync(&d))
	testing.expect(t, !disk.log_write(&d, 5, {6}))
	b: [3]byte
	testing.expect_value(t, disk.log_read(&d, 0, b[:]), zsp.Log_Read.Failed)
	_, known := disk.log_end(&d)
	testing.expect(t, !known)
	testing.expect(t, !disk.page_sync(&d))
	f.fail = false
	reopen(t, &d, &f)
	end, _ := disk.log_end(&d)
	testing.expect_value(t, end, 3)
	testing.expect_value(t, disk.log_read(&d, 0, b[:]), zsp.Log_Read.Read)
	testing.expect_value(t, b, [3]byte{1, 2, 3})
	// A read that fails is not taken for nothing there.
	f.fail = true
	pg := disk.page(&d, 7)
	testing.expect(t, pg == nil && d.failed)
	close(&d)
	// Nor does a disk open on what it cannot read, nor on what another format kept.
	testing.expect(t, !open(&d, fake_backend(&f)))
	close(&d)
	f.fail = false
	delete(f.kept[FORMAT])
	f.kept[FORMAT] = slice.clone([]byte{'x'})
	testing.expect(t, !open(&d, fake_backend(&f)))
	close(&d)
}

// Named values are kept after everything written before, in a transaction of their own: all of them or none, however
// much was written before them; KEEP_MOST of them too, two rosters at their largest.
@(test)
kept_all_or_none :: proc(t: ^testing.T) {
	f: Fake
	defer fake_destroy(&f)
	d: Sql_Disk
	testing.expect(t, open(&d, fake_backend(&f)))
	disk := as_disk(&d)
	testing.expect(t, disk.log_write(&d, 0, {9, 9}))
	f.requests = 0
	testing.expect(t, keep(&d, {"roster.old", "roster"}, {{1}, {2, 2}}))
	testing.expect_value(t, f.requests, 2) // the log, then the values
	reopen(t, &d, &f)
	old, found, got := kept(&d, "roster.old")
	testing.expect(t, found && got && slice.equal(old, []byte{1}))
	roster, _, _ := kept(&d, "roster")
	testing.expect(t, slice.equal(roster, []byte{2, 2}))
	end, _ := disk.log_end(&d)
	testing.expect_value(t, end, 2)
	testing.expect(t, keep(&d, {"roster.old"}, {nil}))
	_, found, got = kept(&d, "roster.old")
	testing.expect(t, got && !found)
	big := make([]byte, KEEP_MOST / 2)
	defer delete(big)
	big[len(big) - 1] = 7
	testing.expect(t, keep(&d, {"roster.old", "roster"}, {big, big}))
	roster, _, _ = kept(&d, "roster")
	testing.expect(t, slice.equal(roster, big))
	testing.expect(t, disk.log_sync(&d))
	close(&d)
	// With more written before them than one transaction holds, a failure at any commit leaves both values as they
	// were, or both as they were to be.
	when zsp.SEGMENT >= 16 << 20 {
		log := make([]byte, 3 * BATCH_MOST + 100)
		defer delete(log)
		for failing in 1 ..= 6 {
			g: Fake
			defer fake_destroy(&g)
			testing.expect(t, open(&d, fake_backend(&g)))
			ok := keep(&d, {"roster.old", "roster"}, {{1}, {2}})
			testing.expect(t, ok)
			testing.expect(t, disk.log_write(&d, 0, log))
			g.failing = failing
			ok = keep(&d, {"roster.old", "roster"}, {{2}, {3}})
			testing.expect_value(t, ok, failing > 5) // four for the log and one for the values
			g.fail = false
			reopen(t, &d, &g)
			a, _, _ := kept(&d, "roster.old")
			b, _, _ := kept(&d, "roster")
			pair := [2]byte{a[0], b[0]}
			testing.expectf(t, pair == {1, 2} && !ok || pair == {2, 3} && ok, "failing at commit %d: kept %v", failing, pair)
			close(&d)
		}
	}
}

// A store's syncs and checkpoints of more than one transaction, its process killed between any two of them: between
// those of a sync, between a checkpoint's pages and its header, before any. Nothing acknowledged is lost, and the store
// always opens again.
@(test)
split_syncs_lose_nothing_acknowledged :: proc(t: ^testing.T) {
	when zsp.SEGMENT < 16 << 20 {
		return // its records, up to 200 KB, are more than a small segment takes
	}
	ROWS :: 48
	Version :: struct {
		stamp: zsp.Stamp,
		body:  []byte,
	}
	split, cut_between, header_cut := 0, 0, 0
	for seed in 0 ..< max(SEEDS / 10, 1) {
		state := rand.create(u64(seed) + 500)
		context.random_generator = rand.default_random_generator(&state)
		f: Fake
		defer fake_destroy(&f)
		d: Sql_Disk
		testing.expect(t, open(&d, fake_backend(&f)))
		s: zsp.Store
		testing.expect(t, zsp.store_open(&s, as_disk(&d)))
		// Of each row: its version last acknowledged, or found after a kill, first, and every one written since; none
		// before one has been.
		versions: [ROWS][dynamic]Version
		defer for &vs in versions {
			for v in vs {
				delete(v.body)
			}
			delete(vs)
		}
		acked: [ROWS]bool // whether the first of its versions is one acknowledged or found
		time := u64(1)
		for round in 0 ..< 160 {
			free_all(context.temp_allocator)
			n := 10 + rand.int_max(31)
			cells := make([]zsp.Cell, n, context.temp_allocator)
			for &c in cells {
				time += 1
				r := rand.int_max(ROWS)
				body := make([]byte, 24 + rand.int_max(200_000), context.temp_allocator)
				for &b in body[:min(64, len(body))] {
					b = byte(rand.uint32())
				}
				c = zsp.Cell{row = {1 << 32, u64(r) + 1}, slot = zsp.DATA, kind = .Value, stamp = {time, 0}, body = body}
				append(&versions[r], Version{c.stamp, slice.clone(body)})
			}
			testing.expect_value(t, zsp.store_commit(&s, cells), n)
			before := f.commits
			if rand.int_max(3) == 0 {
				f.failing = 1 + rand.int_max(3) // the first, second or third commit of what comes
			}
			done := true
			switch rand.int_max(4) {
			case 0:
				done = zsp.store_checkpoint(&s)
			case 1:
				done = zsp.store_sync(&s)
			case:
				f.failing = 0
				continue // more to come before it is synced: a sync of more than one transaction, often
			}
			if f.commits - before > 1 {
				split += 1
			}
			if done {
				f.failing = 0
				for &vs, r in versions {
					acked[r] = acked[r] || len(vs) > 0
					if len(vs) > 1 {
						for v in vs[:len(vs) - 1] {
							delete(v.body)
						}
						remove_range(&vs, 0, len(vs) - 1)
					}
				}
				continue
			}
			if f.commits > before {
				cut_between += 1
			}
			// Killed, as the disk failed: opened again on what was committed.
			f.failing, f.fail = 0, false
			zsp.store_close(&s)
			reopen(t, &d, &f)
			testing.expect(t, zsp.store_open(&s, as_disk(&d)), "the store opens again")
			for &vs, r in versions {
				// The version acknowledged, first, or one written after it that the database came to hold: what is
				// found is the row's from now on, and what came after it is lost, as it was never acknowledged.
				found := -1
				#reverse for v, i in vs {
					c, ok := zsp.store_cell(&s, {1 << 32, u64(r) + 1}, zsp.DATA, .Value, v.stamp)
					if ok {
						testing.expectf(t, slice.equal(c.body, v.body), "seed %d round %d: row %d reads otherwise", seed, round, r)
						found = i
						break
					}
				}
				testing.expectf(t, found >= 0 || len(vs) == 0 || !acked[r], "seed %d round %d: row %d lost what was acknowledged of it", seed, round, r)
				for v in vs[found + 1:] {
					delete(v.body)
				}
				resize(&vs, found + 1)
				acked[r] = found >= 0
			}
			if testing.failed(t) {
				break
			}
		}
		header_cut += f.header_lost
		zsp.store_close(&s)
		close(&d)
		if testing.failed(t) {
			return
		}
	}
	log.infof("%d syncs split, %d killed between commits of one, %d of them as a header was put", split, cut_between, header_cut)
	testing.expectf(t, split >= 100 && cut_between >= 20 && header_cut >= 3, "%d syncs split, %d killed between commits of one, %d of them as a header was put", split, cut_between, header_cut)
}

// What disks keep in memory is their pool's budget, shared among those open: each keeps its share, letting go of the
// pages least lately used, branches among them, as one the disk opening read and nothing used since.
@(test)
memory_is_shared :: proc(t: ^testing.T) {
	PAGE :: size_of(zsp.Page)
	SHARE :: 256
	f: Fake
	defer fake_destroy(&f)
	pool := Pool{pages_most = 4 * SHARE}
	defer pool_destroy(&pool)
	options := Options{pool = &pool}
	d: Sql_Disk
	testing.expect(t, open(&d, fake_backend(&f), options))
	disk := as_disk(&d)
	// Branches the store let go of long ago, which only opening reads.
	for no in zsp.Page_No(100) ..< 100 + 3 * SHARE {
		pg: zsp.Page
		pg.level = 1
		testing.expect(t, disk.page_write(&d, no, ([^]byte)(&pg)[:PAGE]))
	}
	testing.expect(t, disk.page_sync(&d))
	reopen(t, &d, &f, options)
	testing.expect_value(t, d.stats.branches, 3 * SHARE)
	// Other disks open beside it: its share is a quarter.
	others: [3]Sql_Disk
	stores: [3]Fake
	for &o, i in others {
		testing.expect(t, open(&o, fake_backend(&stores[i]), options))
	}
	defer for &o, i in others {
		close(&o)
		fake_destroy(&stores[i])
	}
	// Pages used now, the stale branches not.
	for no in zsp.Page_No(10_000) ..< 10_000 + SHARE / 2 {
		pg: zsp.Page
		testing.expect(t, disk.page_write(&d, no, ([^]byte)(&pg)[:PAGE]))
	}
	testing.expect(t, disk.page_sync(&d))
	testing.expectf(t, len(d.pages) <= SHARE, "%d pages kept, of a share of %d", len(d.pages), SHARE)
	for no in zsp.Page_No(10_000) ..< 10_000 + SHARE / 2 {
		testing.expectf(t, no in d.pages, "page %d, used last, is kept", no)
	}
	// What was let go of is read again when wanted.
	f.requests = 0
	testing.expect(t, disk.page(&d, 100) != nil)
	testing.expect_value(t, f.requests, 1)
	close(&d)
}

// A disk past its share as another opens beside it is asked to trim, once until it has; trimmed, it holds its share,
// but for what was written since its last sync, which the database does not have yet. However small its share, there
// is no least it keeps: a pool's budget holds for every disk in it together.
@(test)
a_disk_past_its_share_is_asked_to_trim :: proc(t: ^testing.T) {
	PAGE :: size_of(zsp.Page)
	f, g, h: Fake
	defer {
		fake_destroy(&f)
		fake_destroy(&g)
		fake_destroy(&h)
	}
	pool := Pool{pages_most = 100, blocks_most = 8 * BLOCK}
	defer pool_destroy(&pool)
	asked := 0
	d: Sql_Disk
	testing.expect(t, open(&d, fake_backend(&f), {pool = &pool, trim_wanted = proc(data: rawptr) {(^int)(data)^ += 1}, trim_data = &asked}))
	disk := as_disk(&d)
	for no in zsp.Page_No(10) ..< 90 {
		pg: zsp.Page
		testing.expect(t, disk.page_write(&d, no, ([^]byte)(&pg)[:PAGE]))
	}
	log := make([]byte, 6 * BLOCK)
	defer delete(log)
	for at := 0; at < len(log); at += BLOCK {
		testing.expect(t, disk.log_write(&d, u64(at), log[at:at + BLOCK])) // a segment may be a block
	}
	testing.expect(t, disk.page_sync(&d))
	testing.expectf(t, len(d.pages) == 80 && d.block_bytes == 6 * BLOCK, "%d pages, %d bytes of the log, within the whole budget", len(d.pages), d.block_bytes)

	other: Sql_Disk
	testing.expect(t, open(&other, fake_backend(&g), {pool = &pool}))
	testing.expect_value(t, asked, 1)
	// Written since the last sync: kept through a trim.
	pg: zsp.Page
	pg.level = 1
	testing.expect(t, disk.page_write(&d, 10, ([^]byte)(&pg)[:PAGE]))
	trim(&d)
	testing.expectf(t, len(d.pages) <= 50 && 10 in d.pages, "%d pages kept, of a share of 50, the one written since among them", len(d.pages))
	testing.expectf(t, d.block_bytes <= 4 * BLOCK, "%d bytes of the log kept, of a share of %d", d.block_bytes, 4 * BLOCK)
	got := disk.page(&d, 10)
	testing.expect(t, got != nil && got.level == 1, "what was written since is what is read")
	testing.expect(t, disk.page_sync(&d))

	// A third: its share is a third, and it is asked again, having trimmed. With no least: a share of 33 pages is that.
	third: Sql_Disk
	testing.expect(t, open(&third, fake_backend(&h), {pool = &pool}))
	testing.expect_value(t, asked, 2)
	trim(&d)
	testing.expectf(t, len(d.pages) <= 33, "%d pages kept, of a share of 33", len(d.pages))
	// Below its share, it is not asked.
	close(&third)
	testing.expect(t, open(&third, fake_backend(&h), {pool = &pool}))
	testing.expect_value(t, asked, 2)
	close(&third)
	close(&other)
	close(&d)
}

// Those least lately used go first, in the order they were used, ties none: blocks read at once among them.
@(test)
least_lately_used_go_first :: proc(t: ^testing.T) {
	f: Fake
	defer fake_destroy(&f)
	pool := Pool{blocks_most = 4 * BLOCK}
	defer pool_destroy(&pool)
	d: Sql_Disk
	testing.expect(t, open(&d, fake_backend(&f), {pool = &pool}))
	disk := as_disk(&d)
	log := make([]byte, 8 * BLOCK)
	defer delete(log)
	for at := 0; at < len(log); at += BLOCK {
		testing.expect(t, disk.log_write(&d, u64(at), log[at:at + BLOCK])) // a segment may be a block
	}
	testing.expect(t, disk.log_sync(&d))
	reopen(t, &d, &f, {pool = &pool})
	// Blocks 0 to 3, read in one (or a segment at a time, should a segment be smaller): and then 2, alone.
	got := make([]byte, 4 * BLOCK)
	defer delete(got)
	span := min(int(zsp.SEGMENT), 4 * BLOCK)
	for at := 0; at < len(got); at += span {
		testing.expect_value(t, disk.log_read(&d, u64(at), got[at:at + span]), zsp.Log_Read.Read)
	}
	testing.expect_value(t, disk.log_read(&d, 2 * BLOCK, got[:10]), zsp.Log_Read.Read)
	// Block 4 is one too many: down to three blocks, 0 and 1 going, as used first.
	testing.expect_value(t, disk.log_read(&d, 4 * BLOCK, got[:10]), zsp.Log_Read.Read)
	kept := slice.map_keys(d.blocks, context.temp_allocator) or_else nil
	slice.sort(kept)
	testing.expectf(t, slice.equal(kept, []u64{2, 3, 4}), "blocks %v kept", kept)
	close(&d)
}

// Disks opened to be counted later shrink no share and are asked nothing until they are counted; counted, they do.
@(test)
a_disk_counted_later_shrinks_no_share :: proc(t: ^testing.T) {
	PAGE :: size_of(zsp.Page)
	pool := Pool{pages_most = 100}
	defer pool_destroy(&pool)
	f: Fake
	defer fake_destroy(&f)
	asked := 0
	d: Sql_Disk
	testing.expect(t, open(&d, fake_backend(&f), {pool = &pool, trim_wanted = proc(data: rawptr) {(^int)(data)^ += 1}, trim_data = &asked}))
	disk := as_disk(&d)
	for no in zsp.Page_No(10) ..< 90 {
		pg: zsp.Page
		testing.expect(t, disk.page_write(&d, no, ([^]byte)(&pg)[:PAGE]))
	}
	testing.expect(t, disk.page_sync(&d))
	// Strangers' disks, by the dozen, holding nothing: the one that holds 80 pages keeps them all.
	strangers: [12]Sql_Disk
	stores: [12]Fake
	for &s, i in strangers {
		testing.expect(t, open(&s, fake_backend(&stores[i]), {pool = &pool, count_later = true}))
	}
	defer for &s, i in strangers {
		close(&s)
		fake_destroy(&stores[i])
	}
	testing.expect_value(t, asked, 0)
	testing.expect_value(t, pool.count, 1)
	testing.expect(t, disk.page_sync(&d))
	testing.expect_value(t, len(d.pages), 80)
	// One of them comes to hold something, and is counted: the share is halved, and the first asked to trim.
	count(&strangers[0])
	count(&strangers[0]) // once
	testing.expect_value(t, pool.count, 2)
	testing.expect_value(t, asked, 1)
	trim(&d)
	testing.expectf(t, len(d.pages) <= 50, "%d pages kept, of a share of 50", len(d.pages))
	close(&d)
	testing.expect_value(t, pool.count, 1)
}
