package host

import "core:crypto"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import "../zsp"

// The loop never waits for the disk to write the log: on Windows an append to a file waits for a flush of it under way,
// which took up to 78 ms on an idle machine, and the whole loop with it, peers, clients and all. Here a flush is made
// slow, as such a flush is, by the hook every sync made for durability tells (durable_hook), which holds the host's
// thread in it while it sleeps; and a write of the file waits for it, as on Windows, by the hook told of each write as it
// is made (Disk_Queue.noted), on whichever thread makes it. The loop goes on writing, a commit each turn, while the flush
// is under way: no turn may take more than a fraction of the flush.

@(private = "file")
STALL :: 300 * time.Millisecond

@(private = "file")
stall_file: ^os.File // atomic: the file whose fsync is made slow, and whose writes wait for it

@(private = "file")
stall_flushing: bool // atomic: an fsync of it is under way

// Of every sync made for durability (durable_seen): one of the file stalled is held, as a slow flush would be.
@(private)
stall_seen :: proc(s: Durable_Sync) {
	if f := sync.atomic_load(&stall_file); f == nil || s.file != f || sync.atomic_load(&stall_flushing) {
		return
	}
	sync.atomic_store(&stall_flushing, true)
	time.sleep(STALL)
	sync.atomic_store(&stall_flushing, false)
}

@(private = "file")
stall_tree: ^os.File // atomic: the page file of the store whose log is stalled

@(private = "file")
stall_pages: int // atomic: pages written to it, by the loop, at a checkpoint

// A write of the file stalled, made while its flush is under way, waits for it: as an append does on Windows. And pages
// written are counted.
@(private = "file")
stall_noted :: proc(_: ^Host, f: ^os.File, _: i64, _: []byte, truncated: bool) {
	for !truncated && f == sync.atomic_load(&stall_file) && sync.atomic_load(&stall_flushing) {
		time.sleep(time.Millisecond)
	}
	if !truncated && f != nil && f == sync.atomic_load(&stall_tree) {
		sync.atomic_add(&stall_pages, 1)
	}
}

// And a read through the handle written with, made while such a write waits, waits for it: as Windows holds a read
// through a handle a write through it is under way of (os.read_at and os.write_at take the same lock of it).
@(private = "file")
stall_reads :: proc(_: ^Host, f: ^os.File) {
	for f == sync.atomic_load(&stall_file) && sync.atomic_load(&stall_flushing) {
		time.sleep(time.Millisecond)
	}
}

@(test)
the_loop_turns_while_the_log_is_flushed :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-stall-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, full = true, no_local = true}))
	defer host_destroy(&h)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := space_open(&h, space)
	st := &sp.node.store
	stamp := u64(1000)
	write :: proc(st: ^zsp.Store, stamp: ^u64) {
		body: [130]byte // what a small edit comes to
		zsp.store_commit(st, {{row = {1, stamp^}, slot = 16, kind = .Value, stamp = {stamp^, 1}, body = body[:]}})
		stamp^ += 1
	}
	// The log made, and made durable at once: from here on, only appends to its segment, and the thread's fsyncs of it.
	write(st, &stamp)
	testing.expect(t, zsp.store_sync(st) && sp.disk.active != nil)

	durable_look()
	h.disk.noted = stall_noted
	h.disk.reads = stall_reads
	sync.atomic_store(&stall_file, sp.disk.active)
	defer sync.atomic_store(&stall_file, nil)
	sync.atomic_store(&stall_tree, sp.disk.tree)
	defer sync.atomic_store(&stall_tree, nil)
	write(st, &stamp)
	testing.expect(t, zsp.store_sync_start(st))
	for began := time.tick_now(); !sync.atomic_load(&stall_flushing) && time.tick_since(began) < 5 * time.Second; {
		testing.expect(t, host_turn(&h, time.Millisecond))
	}
	testing.expect(t, sync.atomic_load(&stall_flushing), "the log's flush began")

	// While it is under way, a commit each turn, and so a write of the log each turn: within the segment the flush is of,
	// for the log going on to the next would make segment 0 durable at once, as it must (see log_write), and so wait for
	// the flush, which is not what is looked at here. And a read of the log each turn, of the segment being written, from
	// its start: as of a cell no longer held in memory. Not a turn in which a checkpoint wrote pages: those the loop writes
	// itself, as on main, and on macOS they wait for any F_FULLFSYNC under way, of whatever file, as of a test beside
	// this one (95 to 130 ms here, among the rest of the suite), which is not the log's flush.
	turns, checkpointed := 0, 0
	longest: time.Duration
	segment := zsp.store_tail(st) / zsp.SEGMENT
	for sync.atomic_load(&stall_flushing) && turns < 10_000 {
		if (zsp.store_tail(st) + 1024) / zsp.SEGMENT == segment {
			write(st, &stamp)
		}
		began, pages := time.tick_now(), sync.atomic_load(&stall_pages)
		testing.expect(t, host_turn(&h, time.Millisecond))
		head: [64]byte
		testing.expect_value(t, st.disk.log_read(st.disk.data, segment * zsp.SEGMENT, head[:]), zsp.Log_Read.Read)
		if sync.atomic_load(&stall_pages) == pages {
			longest = max(longest, time.tick_since(began))
		} else {
			checkpointed += 1
		}
		turns += 1
	}
	testing.expectf(t, turns - checkpointed >= 3 && longest < STALL / 3, "the loop turned %d times while the log was flushed for %v, %d of them writing pages, the longest of the others %v (and read)", turns, STALL, checkpointed, longest)

	// And all of it is made durable, once the flush is done: nothing written meanwhile was lost or put out of order.
	for began := time.tick_now(); zsp.store_unsynced(st) && time.tick_since(began) < 10 * time.Second; {
		testing.expect(t, host_turn(&h, 10 * time.Millisecond))
	}
	testing.expect(t, !zsp.store_unsynced(st) && !st.failed, "what was written while the log was flushed is made durable")
	for s in u64(1000) ..< stamp {
		_, found := zsp.store_cell(st, {1, s}, 16, .Value, {s, 1})
		testing.expectf(t, found, "the commit of %d reads back", s)
	}
}
