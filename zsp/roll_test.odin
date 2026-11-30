#+build !js
package zsp

import "core:slice"
import "core:testing"

// A segment the log has gone on from is never written again: it ends with the mark that says so, and what it holds is
// what was synced, and so what object storage may already have been given of it as whole. So a store that went on into
// the next segment, and lost all it wrote there, as power lost before that was durable, goes on in the next segment
// again: not after the last record of the one before, over its mark, as though that one had been cut short. The same
// whether storage always answers or may answer "not yet".
@(test)
a_rolled_segment_is_never_written_again :: proc(t: ^testing.T) {
	for lazy in ([]bool{false, true}) {
		d: Slow_Disk
		defer slow_disk_destroy(&d)
		d.all = true
		s: Store
		open :: proc(t: ^testing.T, s: ^Store, d: ^Slow_Disk, lazy: bool) {
			testing.expect(t, store_open(s, slow_disk(d) if lazy else memory_disk(&d.m)))
			if lazy {
				d.store = s
				slow_settle(t, d, s) // replayed, a step at a time
			}
		}
		open(t, &s, &d, lazy)
		body := make([]byte, SEGMENT / 64)
		defer delete(body)
		rows := u64(0)
		for store_tail(&s) < SEGMENT {
			rows += 1
			testing.expect(t, store_commit(&s, {{row = {1 << 32, rows}, slot = 16, kind = .Value, stamp = {rows, 0}, body = body}}) == 1)
		}
		testing.expect(t, store_sync(&s))
		testing.expect(t, 1 in d.m.log)
		// What went to the next segment lost; the one before, whole, with its mark.
		first := slice.clone(d.m.log[0][:])
		defer delete(first)
		store_close(&s)
		delete(d.m.log[1])
		delete_key(&d.m.log, 1)
		open(t, &s, &d, lazy)
		testing.expectf(t, store_tail(&s) == SEGMENT, "lazy %v: the log goes on at %d, not where the next segment begins", lazy, store_tail(&s))
		rows += 1
		// Small enough to fit in what was left of the segment gone on from.
		testing.expect(t, store_commit(&s, {{row = {1 << 32, rows}, slot = 16, kind = .Value, stamp = {rows, 0}, body = body[:100]}}) == 1)
		testing.expect(t, store_sync(&s))
		testing.expectf(t, slice.equal(d.m.log[0][:], first), "lazy %v: the segment gone on from was written again: %d bytes, not %d", lazy, len(d.m.log[0]), len(first))
		testing.expect(t, !s.failed)
		store_close(&s)
	}
}

// And so though a record before its mark was damaged since, which replay steps over: the mark still ends a segment the
// log went on from, synced whole, and it is not written again.
@(test)
a_rolled_segment_damaged_before_its_mark_is_never_written_again :: proc(t: ^testing.T) {
	for lazy in ([]bool{false, true}) {
		d: Slow_Disk
		defer slow_disk_destroy(&d)
		d.all = true
		s: Store
		open :: proc(t: ^testing.T, s: ^Store, d: ^Slow_Disk, lazy: bool) {
			testing.expect(t, store_open(s, slow_disk(d) if lazy else memory_disk(&d.m)))
			if lazy {
				d.store = s
				slow_settle(t, d, s) // replayed, a step at a time
			}
		}
		open(t, &s, &d, lazy)
		body := make([]byte, 1000)
		defer delete(body)
		rows := u64(0)
		for store_tail(&s) < min(200_000, SEGMENT / 2) {
			rows += 1
			testing.expect(t, store_commit(&s, {{row = {1 << 32, rows}, slot = 16, kind = .Value, stamp = {rows, 0}, body = body}}) == 1)
		}
		testing.expect(t, log_roll(&s))
		testing.expect(t, store_sync(&s))
		store_close(&s)
		testing.expect(t, 1 not_in d.m.log)
		// A byte of the last record, before the mark, damaged.
		seg := &d.m.log[0]
		seg[len(seg) - RECORD_HEAD - 10] ~= 0xff
		first := slice.clone(seg[:])
		defer delete(first)
		open(t, &s, &d, lazy)
		testing.expectf(t, store_tail(&s) == SEGMENT, "lazy %v: the log goes on at %d, not where the next segment begins", lazy, store_tail(&s))
		rows += 1
		testing.expect(t, store_commit(&s, {{row = {1 << 32, rows}, slot = 16, kind = .Value, stamp = {rows, 0}, body = body[:100]}}) == 1)
		testing.expect(t, store_sync(&s))
		testing.expectf(t, slice.equal(d.m.log[0][:], first), "lazy %v: the segment gone on from was written again: %d bytes, not %d", lazy, len(d.m.log[0]), len(first))
		testing.expect(t, !s.failed)
		store_close(&s)
	}
}
