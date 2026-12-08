package host

import "core:crypto"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import "../zsp"

// The loop never waits for the disk to write the log: on Windows an append to a file waits for a flush of it under way,
// which took up to 78 ms on an idle machine, and the whole loop with it, peers, clients and all. Here a flush is held,
// as a slow flush would be, by the hook every sync made for durability tells (durable_hook), which holds the host's
// thread in it; and a write of the file waits for it, as on Windows, by the hook told of each write as it is made
// (Disk_Queue.noted), on whichever thread makes it. The loop goes on turning, a commit and a read of the log each turn,
// while the flush is held: held until the loop has turned TURNS times, however long they take. Whatever of the loop's
// would wait for the flush is seen as it begins to, and fails the test: the loop itself writing or reading through the
// handle being flushed, flushing it, or waiting for the host's threads, which are held behind the flush.
//
// Not how long a turn took, which said as much of the machine as of the loop: among the rest of the suite, GitHub's
// Windows runner keeps a thread from its core for 100 ms and more, however little it does (find's budget test, which
// neither waits nor reads, had a slowest turn of 66 to 339 ms in each of 27 Windows runs of December 2026), and there a
// turn this test held to under 100 ms took 116 ms (run 47940116519). Starved so on Linux, such a turn's 100 to 230 ms
// were all in its 1 ms wait for the network, woken late: its settle, commit and read took some 10 to 50 µs each, and it
// waited for no thread of the disk's.

@(private = "file")
TURNS :: 20

// How long a flush is held at most, should the loop be held by something none of the hooks sees: so that the test fails
// then, rather than hanging. Never reached otherwise: the flush is let go of once the loop has turned TURNS times, or
// at once, as anything begins to wait for it.
@(private = "file")
HELD_MOST :: 10 * time.Second

@(private = "file")
stall_file: ^os.File // atomic: the file whose fsync is held, and whose writes wait for it

@(private = "file")
stall_flushing: bool // atomic: an fsync of it is under way, and held

@(private = "file")
stall_let_go: bool // atomic: the test is done with the flush, or the loop began to wait for it

@(private = "file")
stall_loop: int // atomic: the loop's thread (the test's)

@(private = "file")
Stall_Waited :: enum {
	None,
	Wrote, // the loop wrote the file itself
	Read, // through the handle written with
	Flushed, // the file, itself
	Threads, // for what the host's threads do, held behind the flush
	Overheld, // by something no hook saw, for HELD_MOST
}

@(private = "file")
stall_waited: Stall_Waited // atomic: the first way the loop began to wait for the flush, which let it go

// The loop, beginning to wait for the flush in some way: said, and the flush let go of, so that the loop goes on.
@(private = "file")
stall_waits :: proc(how: Stall_Waited) {
	sync.atomic_compare_exchange_strong(&stall_waited, .None, how)
	sync.atomic_store(&stall_let_go, true)
}

@(private = "file")
stall_on_loop :: proc() -> bool {
	return sync.current_thread_id() == sync.atomic_load(&stall_loop)
}

// Of every sync made for durability (durable_seen): one of the file stalled is held until it is let go of; one of it
// made by the loop while that is held is the loop waiting for it.
@(private)
stall_seen :: proc(s: Durable_Sync) {
	if f := sync.atomic_load(&stall_file); f == nil || s.file != f {
		return
	}
	if sync.atomic_load(&stall_flushing) {
		if stall_on_loop() {
			stall_waits(.Flushed)
		}
		return
	}
	sync.atomic_store(&stall_flushing, true)
	for began := time.tick_now(); !sync.atomic_load(&stall_let_go); {
		if time.tick_since(began) >= HELD_MOST {
			stall_waits(.Overheld)
			break
		}
		time.sleep(time.Millisecond)
	}
	sync.atomic_store(&stall_flushing, false)
}

// A write of the file stalled, made while its flush is under way, waits for it: as an append does on Windows. Made by
// the loop, it is the loop waiting for it.
@(private = "file")
stall_noted :: proc(_: ^Host, f: ^os.File, _: i64, _: []byte, truncated: bool) {
	if truncated || f != sync.atomic_load(&stall_file) {
		return
	}
	if stall_on_loop() && sync.atomic_load(&stall_flushing) {
		stall_waits(.Wrote)
	}
	for sync.atomic_load(&stall_flushing) {
		time.sleep(time.Millisecond)
	}
}

// And a read through the handle written with, made while such a write waits, would wait for it: as Windows holds a read
// through a handle a write through it is under way of (os.read_at and os.write_at take the same lock of it). The loop
// reads, and so it is the loop waiting for it.
@(private = "file")
stall_reads :: proc(_: ^Host, f: ^os.File) {
	if f == sync.atomic_load(&stall_file) && sync.atomic_load(&stall_flushing) {
		stall_waits(.Read)
	}
}

// And the loop waiting for the host's threads, while the flush is held: for what they do, held behind it, the fsyncs
// after it and the writes of the file. Then waited for as ever (disk_wait).
@(private = "file")
stall_threads :: proc(h: ^Host, x: ^Disk_File) {
	if sync.atomic_load(&stall_flushing) {
		stall_waits(.Threads)
	}
	h.disk.waiting = nil
	defer h.disk.waiting = stall_threads
	disk_wait(h, x)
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
	sync.atomic_store(&stall_loop, sync.current_thread_id())
	sync.atomic_store(&stall_waited, Stall_Waited.None)
	sync.atomic_store(&stall_let_go, false)
	h.disk.noted = stall_noted
	h.disk.reads = stall_reads
	h.disk.waiting = stall_threads
	sync.atomic_store(&stall_file, sp.disk.active)
	defer sync.atomic_store(&stall_file, nil)
	write(st, &stamp)
	testing.expect(t, zsp.store_sync_start(st))
	for began := time.tick_now(); !sync.atomic_load(&stall_flushing) && time.tick_since(began) < 5 * time.Second; {
		testing.expect(t, host_turn(&h, time.Millisecond))
	}
	testing.expect(t, sync.atomic_load(&stall_flushing), "the log's flush began")

	// While it is held, a commit each turn, and so a write of the log each turn: within the segment the flush is of, for
	// the log going on to the next would make segment 0 durable at once, as it must (see log_write), and so wait for the
	// flush, which is not what is looked at here. And a read of the log each turn, of the segment being written, from its
	// start: as of a cell no longer held in memory.
	turns := 0
	segment := zsp.store_tail(st) / zsp.SEGMENT
	for turns < TURNS {
		if (zsp.store_tail(st) + 1024) / zsp.SEGMENT == segment {
			write(st, &stamp)
		}
		testing.expect(t, host_turn(&h, time.Millisecond))
		head: [64]byte
		testing.expect_value(t, st.disk.log_read(st.disk.data, segment * zsp.SEGMENT, head[:]), zsp.Log_Read.Read)
		if sync.atomic_load(&stall_waited) != .None {
			break
		}
		turns += 1
	}
	waited := sync.atomic_load(&stall_waited)
	sync.atomic_store(&stall_let_go, true)
	testing.expectf(t, waited == .None, "the loop turned %d times of %d while the log was flushed, and then waited for the flush: %v", turns, TURNS, waited)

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
