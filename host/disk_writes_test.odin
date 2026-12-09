package host

import "core:crypto"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import "../zsp"

@(private = "file")
TURNS :: 20

@(private = "file")
HELD_MOST :: 10 * time.Second

@(private = "file")
stall_file: ^os.File

@(private = "file")
stall_flushing: bool

@(private = "file")
stall_let_go: bool

@(private = "file")
stall_loop: int

@(private = "file")
Stall_Waited :: enum {
	None,
	Wrote,
	Read,
	Flushed,
	Threads,
	Overheld,
}

@(private = "file")
stall_waited: Stall_Waited

@(private = "file")
stall_waits :: proc(how: Stall_Waited) {
	sync.atomic_compare_exchange_strong(&stall_waited, .None, how)
	sync.atomic_store(&stall_let_go, true)
}

@(private = "file")
stall_on_loop :: proc() -> bool {
	return sync.current_thread_id() == sync.atomic_load(&stall_loop)
}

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

@(private = "file")
stall_reads :: proc(_: ^Host, f: ^os.File) {
	if f == sync.atomic_load(&stall_file) && sync.atomic_load(&stall_flushing) {
		stall_waits(.Read)
	}
}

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
		body: [130]byte
		zsp.store_commit(st, {{row = {1, stamp^}, slot = 16, kind = .Value, stamp = {stamp^, 1}, body = body[:]}})
		stamp^ += 1
	}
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

	for began := time.tick_now(); zsp.store_unsynced(st) && time.tick_since(began) < 10 * time.Second; {
		testing.expect(t, host_turn(&h, 10 * time.Millisecond))
	}
	testing.expect(t, !zsp.store_unsynced(st) && !st.failed, "what was written while the log was flushed is made durable")
	for s in u64(1000) ..< stamp {
		_, found := zsp.store_cell(st, {1, s}, 16, .Value, {s, 1})
		testing.expectf(t, found, "the commit of %d reads back", s)
	}
}
