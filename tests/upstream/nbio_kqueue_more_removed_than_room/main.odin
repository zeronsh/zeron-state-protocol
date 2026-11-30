// Reproduces core:nbio's kqueue loop stuck for good once more of one call's changes fail than it has room to be told of
// (no upstream issue).
// Platform: darwin
// Ours: FIXED
//
// kqueue tells of a change that failed by an event in what a call returns, where there is room, and otherwise fails the
// whole call, applying none of its changes. core:nbio's __tick had room for 128 events (results_buf,
// impl_posix.odin:177-189) for calls of up to QUEUE_SIZE changes: once more than 128 of a call's changes failed, as the
// deletions of many removed operations' timers do, every call failed again, with the same changes, for ever. Ours has
// room for an event for every change given, and for events besides.
//
// Here three queues' worth of timeouts of an hour are made, given kqueue, and all removed at once. Prints one line and
// exits 0: "BROKEN: ..." if they had not all ended within 5 s, or a tick failed, "FIXED: ..." if all ended. Anything else
// is the repro's own failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh (with
// ODIN_NBIO_QUEUE_SIZE=256), against stock core:nbio and against ours.
package nbio_kqueue_more_removed_than_room

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:time"

QUEUE :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	waiting := make([dynamic]^nbio.Operation)
	for _ in 0 ..< 3 * QUEUE + 7 {
		append(&waiting, nbio.timeout(time.Hour, proc(_: ^nbio.Operation) {}))
	}
	if err := nbio.tick(0); err != nil {
		fmt.eprintln("tick failed before the removals:", err)
		os.exit(2)
	}
	for op in waiting {
		nbio.remove(op)
	}
	for start := time.tick_now(); nbio.num_waiting() > 0 && time.tick_since(start) < 5 * time.Second; {
		if err := nbio.tick(10 * time.Millisecond); err != nil {
			fmt.printfln("BROKEN: with %d removed at once, a tick failed: %v", len(waiting), err)
			os.exit(0)
		}
	}
	if left := nbio.num_waiting(); left > 0 {
		fmt.printfln("BROKEN: %d of %d removed at once had not ended after 5 s", left, len(waiting))
	} else {
		fmt.printfln("FIXED: all %d removed at once ended", len(waiting))
	}
}
