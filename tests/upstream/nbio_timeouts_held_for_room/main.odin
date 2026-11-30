// Reproduces core:nbio holding timeouts made once its queue to the kernel is full until something completes (no
// upstream issue).
// Platform: linux, darwin
// Ours: FIXED
//
// What does not fit in one call to the kernel is held. On Linux, io_uring's ring takes QUEUE_SIZE at a time, and
// core:nbio gives the kernel what it held only once something completed (__tick, impl_linux.odin). On macOS, kqueue's
// changes beyond QUEUE_SIZE wait for the next kevent call, after this one's wait (__tick, impl_posix.odin:137-178). So
// timeouts made beside a queue's worth of others far off fire when those do, or a wait late. Ours gives the kernel all
// it held before the loop waits, as many calls as that takes.
//
// Here QUEUE_SIZE timeouts of 10 s are made, then 100 of 10 ms, and the loop ticks by waits of up to 100 ms for 2 s.
// Prints one line and exits 0: "BROKEN: ..." if some of the 100 never fired, or they fired 50 ms late or more at the
// median, or "FIXED: ..." if they fired on time. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh (with ODIN_NBIO_QUEUE_SIZE=256), against stock
// core:nbio and against ours.
package nbio_timeouts_held_for_room

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:slice"
import "core:time"

QUEUE :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)

Near :: struct {
	due, fired: time.Time,
}

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	for _ in 0 ..< QUEUE {
		nbio.timeout(10 * time.Second, proc(_: ^nbio.Operation) {})
	}
	near: [100]Near
	left := len(near)
	for &n in near {
		n.due = time.time_add(time.now(), 10 * time.Millisecond)
		nbio.timeout_poly2(10 * time.Millisecond, &n, &left, proc(_: ^nbio.Operation, n: ^Near, left: ^int) {
			n.fired = time.now()
			left^ -= 1
		})
	}
	for start := time.tick_now(); left > 0 && time.tick_since(start) < 2 * time.Second; {
		if err := nbio.tick(100 * time.Millisecond); err != nil {
			fmt.eprintln("tick failed:", err)
			os.exit(2)
		}
	}
	if left > 0 {
		fmt.printfln("BROKEN: of 100 timeouts of 10 ms made beside %d of 10 s, %d had not fired after 2 s", QUEUE, left)
		os.exit(0)
	}
	late: [100]time.Duration
	for n, i in near {
		late[i] = time.diff(n.due, n.fired)
	}
	slice.sort(late[:])
	median := late[50]
	if median >= 50 * time.Millisecond {
		fmt.printfln("BROKEN: 100 timeouts of 10 ms made beside %d of 10 s fired %v late at the median", QUEUE, median)
	} else {
		fmt.printfln("FIXED: 100 timeouts of 10 ms made beside %d of 10 s fired %v late at the median", QUEUE, median)
	}
}
