#+build linux
package nbio

import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import "core:time"
import "../tests/testlog"

// On Linux, an open queued when the io_uring submission ring is full is retried in _flush_unqueued:
// open_exec must reuse the cstring it already cloned rather than leaking the first allocation.
@(test)
open_retried_behind_full_ring_leaks_no_path :: proc(t: ^testing.T) {
	testing.expect(t, acquire_thread_event_loop() == nil)
	defer release_thread_event_loop()

	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)

	dir, derr := os.make_directory_temp("", "zsp-nbio-open-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/target", dir)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("ok")) == nil)

	l := current_thread_event_loop()
	RING :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
	far := make([]^Operation, RING, context.temp_allocator)
	for &op in far {
		op = timeout(10 * time.Second, proc(_: ^Operation) {})
	}

	// Track allocations made by open_exec / open_callback.
	saved := l.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, saved)
	defer {
		l.allocator = saved
		mem.tracking_allocator_destroy(&track)
	}
	l.allocator = mem.tracking_allocator(&track)

	Opened :: struct {
		done:   bool,
		handle: Handle,
		err:    FS_Error,
	}
	opened: Opened
	open_poly(path, &opened, proc(op: ^Operation, o: ^Opened) {
		o^ = {true, op.open.handle, op.open.err}
	})

	start := time.tick_now()
	for !opened.done && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, tick(10 * time.Millisecond) == nil)
	}
	l.allocator = saved

	if opened.done && opened.err == nil {
		close(opened.handle)
	}
	for op in far {
		remove(op)
	}
	for num_waiting() > 0 && time.tick_since(start) < 5 * time.Second {
		_ = tick(10 * time.Millisecond)
	}

	testing.expectf(t, opened.done && opened.err == nil, "open ended %v, err %v", opened.done, opened.err)
	testing.expectf(t, len(track.allocation_map) == 0, "open behind full ring leaked %d allocation(s)", len(track.allocation_map))
}
