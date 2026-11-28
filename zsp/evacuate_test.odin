#+build !js
package zsp

import "core:testing"

// A segment is evacuated once it is at least half dead, as the store counts what is dead in it: each dead cell's body
// and 36 bytes more. Not a byte before: a segment less than half dead is kept, however long, as it costs less than
// copying on what lives in it. Once it is, what lives in it is copied on and it is dropped at a checkpoint, and what
// was said of its waste is let go of; and so, should the store be killed before the next checkpoint, at that one. The
// same whether storage always answers, and the checkpoint evacuates, or may answer "not yet", and evacuation is a job.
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
		// Killed: whatever the trees say of it now is as the last checkpoint wrote them; and once another is made, nothing.
		store_flush(&s)
		store_close(&s)
		testing.expect(t, store_open(&s, slow_disk(&d) if lazy else memory_disk(&d.m)))
		if lazy {
			slow_settle(t, &d, &s) // replayed, a step at a time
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
