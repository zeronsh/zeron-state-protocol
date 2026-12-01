#+build !js
package zsp

import "core:math/rand"
import "core:testing"

// A read of the log that fails is not one of nothing there. A store that took it so opened short, as though the log ended
// where the failure began: replay cut the log there, for good, with every segment after it; and a segment it could not
// read in the middle, it went on without, its cells gone, until a checkpoint made that so for good. Whatever the disk
// says it could not read, the store does not open, and nothing of the log is cut: opened again on a disk that reads,
// it holds all it held.

@(private = "file")
Read_Fail :: struct {
	m:     Memory_Disk,
	cells: int, // as many as the store held, all of them durable
	segs:  u64, // segments the log is in
}

// A store of many segments, all of it written and synced, and let go of as a process killed lets go: no checkpoint
// since, so that the log past the last is replayed at the next open.
@(private = "file")
read_fail_store :: proc(t: ^testing.T, r: ^Read_Fail) {
	state := seeded(7)
	context.random_generator = rand.default_random_generator(&state)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&r.m)))
	for store_tail(&s) < 5 * SEGMENT + SEGMENT / 2 {
		cells := make([]Cell, 8, context.temp_allocator)
		for &c in cells {
			c = random_cell(1_000_000, 1_000_000)
		}
		store_commit(&s, cells)
	}
	testing.expect(t, store_sync(&s))
	r.cells = census(&s).cells.count
	r.segs = store_tail(&s) / SEGMENT + 1
	store_close(&s)
}

// Opens the store again on a disk that reads all of it: what it holds.
@(private = "file")
read_fail_held :: proc(t: ^testing.T, r: ^Read_Fail) -> int {
	clear(&r.m.unreadable)
	r.m.read_fails = 0
	s: Store
	defer store_close(&s)
	if !testing.expect(t, store_open(&s, memory_disk(&r.m)), "the store does not open on a disk that reads") {
		return -1
	}
	return census(&s).cells.count
}

@(test)
store_refuses_to_open_on_an_unreadable_last_segment :: proc(t: ^testing.T) {
	r: Read_Fail
	defer memory_disk_destroy(&r.m)
	read_fail_store(t, &r)
	append(&r.m.unreadable, r.segs - 1)
	s: Store
	opened := store_open(&s, memory_disk(&r.m))
	store_close(&s)
	testing.expect(t, !opened, "the store opened with its last segment unreadable")
	held := read_fail_held(t, &r)
	testing.expectf(t, held == r.cells, "%d of %d cells held after the last segment could not be read once", held, r.cells)
}

@(test)
store_refuses_to_open_on_an_unreadable_middle_segment :: proc(t: ^testing.T) {
	r: Read_Fail
	defer memory_disk_destroy(&r.m)
	read_fail_store(t, &r)
	append(&r.m.unreadable, 2)
	s: Store
	opened := store_open(&s, memory_disk(&r.m))
	if opened {
		// As a node would go on: a write, and a checkpoint, which keeps what the store holds for good.
		state := seeded(8)
		context.random_generator = rand.default_random_generator(&state)
		cells := make([]Cell, 1, context.temp_allocator)
		cells[0] = random_cell(1_000_000, 1_000_000)
		store_commit(&s, cells)
		store_checkpoint(&s)
		r.cells += 1
	}
	store_close(&s)
	testing.expect(t, !opened, "the store opened with a segment in the middle unreadable")
	held := read_fail_held(t, &r)
	testing.expectf(t, held == r.cells, "%d of %d cells held after a segment in the middle could not be read once", held, r.cells)
}
