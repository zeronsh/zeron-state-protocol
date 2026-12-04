#+build !js
package zsp

import "core:slice"
import "core:testing"

// A segment is evacuated once it is at least half dead, as the store counts what is dead in it: each dead cell's body
// and 36 bytes more. Not a byte before: a segment less than half dead is kept, however long, as it costs less than
// copying on what lives in it. Once it is, what lives in it is copied on and it is dropped at a checkpoint, whose trees
// say it is gone, and what was said of its waste is let go of; and so, should the store be killed before the next
// checkpoint, at that one, having dropped it again unread. The same whether storage always answers, and the checkpoint
// evacuates, or may answer "not yet", and evacuation is a job.
@(test)
evacuated_once_half_dead :: proc(t: ^testing.T) {
	for lazy in ([]bool{false, true}) {
		d: Slow_Disk
		defer slow_disk_destroy(&d)
		d.all = true // all at hand: what is held to here is the rule, not the fetching
		s: Store
		testing.expect(t, store_open(&s, slow_disk(&d) if lazy else memory_disk(&d.m)))
		if lazy {
			slow_settle(t, &d, &s) // replayed, a step at a time
		}
		d.store = &s
		testing.expect_value(t, store_lazy(&s), lazy)
		body := make([]byte, SEGMENT / 64)
		defer delete(body)
		cell :: proc(n, stamp: u64, body: []byte) -> Cell {
			return {row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = body}
		}
		// Segment 0 filled, and the log gone on from it.
		rows, first := u64(0), u64(0)
		for store_tail(&s) < SEGMENT + SEGMENT / 4 {
			rows += 1
			testing.expect(t, store_commit(&s, {cell(rows, rows, body)}) == 1)
			if store_tail(&s) <= SEGMENT {
				first = rows // these lie in segment 0
			}
		}
		dead_each := u64(len(body) + 36)
		under := (SEGMENT / 2 - 1) / dead_each // as many dead as leave it just short of half
		testing.expect(t, under + 1 < first)
		stamp := rows
		kill :: proc(s: ^Store, n: u64, stamp: ^u64, body: []byte) {
			stamp^ += 1
			store_commit(s, {cell(n, stamp^, body)})
		}
		settle :: proc(t: ^testing.T, d: ^Slow_Disk, s: ^Store) {
			if store_lazy(s) {
				slow_settle(t, d, s) // evacuates, as a job
			}
			store_flush(s)
			testing.expect(t, store_checkpoint(s)) // or evacuates itself; and drops what was
			if store_lazy(s) {
				slow_settle(t, d, s) // and forgets what was said of what it dropped
			}
		}
		waste_of :: proc(s: ^Store, seg: u64) -> (dead: u64, said: bool) {
			v: Print
			v, said = tree_get(s, s.waste, {0, 0, 0, 0, seg})
			return v[0], said
		}
		for n in 1 ..= under {
			kill(&s, n, &stamp, body)
		}
		settle(t, &d, &s)
		dead, _ := waste_of(&s, 0)
		testing.expect_value(t, dead, under * dead_each)
		testing.expectf(t, 0 in d.m.log, "lazy %v: a segment %d dead of %d was evacuated", lazy, dead, SEGMENT)
		kill(&s, under + 1, &stamp, body)
		settle(t, &d, &s)
		_, said := waste_of(&s, 0)
		testing.expectf(t, 0 not_in d.m.log && !said, "lazy %v: a segment half dead was not evacuated, or is still said to be", lazy)
		// Killed: what the trees say of it now is as the checkpoint that dropped it wrote them, that it is gone; so it is
		// dropped again, unread, rather than evacuated again and every cell sought out of it; and once another
		// checkpoint is made, nothing.
		store_flush(&s)
		store_close(&s)
		testing.expect(t, store_open(&s, slow_disk(&d) if lazy else memory_disk(&d.m)))
		if lazy {
			slow_settle(t, &d, &s) // replayed, a step at a time
		}
		gone, said_gone := tree_get(&s, s.waste, {0, 0, 0, 0, 0})
		testing.expectf(t, said_gone && gone[1] == WASTE_GONE, "lazy %v: a segment dropped is not said, in the trees of the checkpoint that dropped it, to be gone: %v", lazy, gone)
		if lazy {
			// Where evacuation is a job, it is dropped again and forgotten though nothing is written, no checkpoint is
			// due, and so none drops it: else it would stand in the way of every other, one at a time as they are.
			slow_settle(t, &d, &s)
			_, said = waste_of(&s, 0)
			testing.expectf(t, !said && len(s.evacuated) == 0, "lazy: a segment said to be gone is still said to be wasted, or waits to be dropped: %v", s.evacuated[:])
		}
		kill(&s, rows, &stamp, body)
		settle(t, &d, &s)
		settle(t, &d, &s)
		_, said = waste_of(&s, 0)
		testing.expectf(t, !said, "lazy %v: a segment dropped before the store was killed is still said to be wasted", lazy)
		// And nothing that lived in it was lost: each row holds its latest.
		for n in 1 ..= rows {
			want := n if n > under + 1 && n != rows else 0
			got := u64(0)
			scan := row_scan(&s, {1 << 32, n}, 16, 16)
			for c in row_next(&s, &scan) {
				got = c.stamp.time
			}
			if want != 0 {
				testing.expectf(t, got == want, "lazy %v: row %d holds %d, not %d", lazy, n, got, want)
			} else {
				testing.expectf(t, got > rows, "lazy %v: row %d holds %d, not what killed what it held", lazy, n, got)
			}
		}
		testing.expect(t, !s.failed)
		store_close(&s)
	}
}

// A checkpoint that fails after it evacuated a segment leaves the trees in memory saying that segment is gone, which no
// durable checkpoint says: the last durable one still places cells there. A store failed so does nothing more, a
// checkpoint begun without waiting no more than one waited for: else it would drop that segment at once, as one a
// durable checkpoint said was gone (see WASTE_GONE), and what the store opens on next would place cells nowhere.
@(test)
a_failed_store_drops_no_segment :: proc(t: ^testing.T) {
	Failing :: struct {
		using m:   Memory_Disk,
		fail_sync: bool, // syncs fail, as a disk's fsync may; what is written is written
	}
	d: Failing
	defer memory_disk_destroy(&d.m)
	disk := memory_disk(&d.m)
	disk.data = &d
	disk.log_sync = proc(data: rawptr) -> bool {
		d := (^Failing)(data)
		return !d.fail_sync && memory_disk(&d.m).log_sync(&d.m)
	}
	disk.page_sync = proc(data: rawptr) -> bool {
		d := (^Failing)(data)
		return !d.fail_sync && memory_disk(&d.m).page_sync(&d.m)
	}
	// Syncs the store need not wait for, so that store_checkpoint_start is its own and not store_checkpoint: never
	// answered here, as none is reached.
	disk.log_sync_start = proc(_: rawptr, _: u64) -> bool {return true}
	disk.page_sync_start = proc(_: rawptr, _: u64) -> bool {return true}
	s: Store
	testing.expect(t, store_open(&s, disk))
	body := make([]byte, SEGMENT / 64)
	defer delete(body)
	cell :: proc(n, stamp: u64, body: []byte) -> Cell {
		return {row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = body}
	}
	// Segment 0 filled, the log gone on from it, and a durable checkpoint placing its cells there.
	rows := u64(0)
	for store_tail(&s) < SEGMENT + SEGMENT / 4 {
		rows += 1
		testing.expect(t, store_commit(&s, {cell(rows, rows, body)}) == 1)
	}
	testing.expect(t, store_checkpoint(&s))
	// Half of segment 0 dead, and a checkpoint that evacuates it, and fails as the disk does.
	stamp := rows
	held := make(map[u64]u64, context.temp_allocator) // row -> its latest
	for n in 1 ..= rows {
		held[n] = n
	}
	for n in 1 ..= rows / 2 + 1 {
		stamp += 1
		testing.expect(t, store_commit(&s, {cell(n, stamp, body)}) == 1)
		held[n] = stamp
	}
	testing.expect(t, store_sync(&s)) // what is counted on
	d.fail_sync = true
	testing.expect(t, !store_checkpoint(&s) && s.failed)
	said, _ := tree_get(&s, s.waste, {0, 0, 0, 0, 0})
	testing.expect(t, said[1] == WASTE_GONE, "segment 0 is said, in the trees in memory, to be gone") // what is held to here
	testing.expect(t, 0 in d.m.log)
	testing.expect(t, !store_checkpoint_start(&s))
	testing.expectf(t, 0 in d.m.log, "a failed store dropped a segment the last durable checkpoint places cells in")
	store_close(&s)
	// Power lost, and opened again on what is durable, without the log written since the last sync that was done (and
	// so without where the failed checkpoint moved cells to): every row holds its latest, read back as it was written.
	memory_disk(&d.m).log_truncate(&d.m, d.m.kept)
	d.fail_sync = false
	testing.expect(t, store_open(&s, disk))
	defer store_close(&s)
	for n in 1 ..= rows {
		got := u64(0)
		scan := row_scan(&s, {1 << 32, n}, 16, 16)
		for c in row_next(&s, &scan) {
			got = c.stamp.time
			testing.expectf(t, len(c.body) == len(body), "row %d's value of %d reads back otherwise", n, got)
		}
		testing.expectf(t, got == held[n], "row %d holds %d, not %d", n, got, held[n])
	}
	testing.expect(t, !s.failed)
}

// What the store says is dead in each segment is exactly what is: each cell of its records that the cells tree does not
// place there, counted as the store counts it, its body and 36 bytes more; but in a segment evacuated and not yet
// dropped, whose cells moved on are not counted again. Too little, and a segment past half dead would be kept for
// good; too much, and one copied on before it is. The log must be flushed, and all of it at hand.
check_waste :: proc(t: ^testing.T, s: ^Store, m: ^Memory_Disk, loc := #caller_location) {
	for seg, buf in m.log {
		if slice.contains(s.evacuated[:], seg) || (s.evac.active && s.evac.seg == seg) {
			continue
		}
		dead := u64(0)
		pos := 0
		for pos < len(buf) {
			n := record_at(buf[pos:])
			if n == 0 {
				break
			}
			r := Reader{buf = buf[pos + RECORD_HEAD:][:n]}
			row: Id
			for r.pos < len(r.buf) {
				if r.pos == len(r.buf) - 1 && r.buf[r.pos] == OWN_MARK {
					break
				}
				c := read_cell(&r, row) or_break
				row = c.row
				off := seg * SEGMENT + u64(pos + RECORD_HEAD + r.pos - len(c.body))
				if v, ok := tree_get(s, s.cells, cell_key(c.row, c.slot, c.kind, c.stamp)); !ok || place_unpack(v).off != off {
					dead += u64(len(c.body) + 36)
				}
			}
			pos += RECORD_HEAD + n
		}
		said, _ := tree_get(s, s.waste, {0, 0, 0, 0, seg})
		testing.expectf(t, said[0] == dead, "segment %d is said to be %d dead, and is %d", seg, said[0], dead, loc = loc)
	}
}
