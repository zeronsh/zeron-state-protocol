// Reproduces core:nbio's timeouts firing late by the system's own timer coalescing: on Windows by a whole clock
// interrupt (15.6 ms by default), on macOS by about a tenth of their time (no upstream issue).
// Platform: windows, darwin
// Ours: FIXED
//
// On Windows core:nbio waits for a time by its completion port's own timeout, in whole milliseconds (__tick and
// compute_timeout, impl_windows.odin:200-228, :292), which ends on the system's clock interrupt: a timeout of 5 ms fires
// some 11 ms late. On macOS it sets its timers (timeout_exec, impl_posix.odin:1101; link_timeout, :1203) and a tick's
// wait (kevent's timeout, __tick, :161-178) without NOTE_CRITICAL, which macOS coalesces: a 20 ms one fired 2 ms late
// on an idle M5, and 8 to 15 ms late on CI's runners. Ours times a Windows loop's waits by a high-resolution waitable
// timer told to its port, and makes macOS's timers, and a tick's wait, critical ones.
//
// Here 10 timeouts are made one after another, each of 20 ms, each waited for with ticks, and the median of how late
// each fired is taken. Prints one line and exits 0: "BROKEN: ..." if it was 4 ms or more, "FIXED: ..." if less.
// Anything else is the repro's own failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh,
// against stock core:nbio and against ours.
package nbio_timer_late

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:slice"
import "core:time"

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	N :: 10
	WAIT :: 20 * time.Millisecond
	late: [N]time.Duration
	for i in 0 ..< N {
		fired := false
		start := time.tick_now()
		nbio.timeout_poly(WAIT, &fired, proc(_: ^nbio.Operation, fired: ^bool) { fired^ = true })
		for !fired {
			if err := nbio.tick(); err != nil {
				fmt.eprintln("tick failed:", err)
				os.exit(2)
			}
		}
		late[i] = time.tick_since(start) - WAIT
	}
	slice.sort(late[:])
	median := late[N / 2]
	if median >= 4 * time.Millisecond {
		fmt.printfln("BROKEN: timeouts of %v fired a median %v late (least %v, most %v)", WAIT, median, late[0], late[N - 1])
	} else {
		fmt.printfln("FIXED: timeouts of %v fired a median %v late (least %v, most %v)", WAIT, median, late[0], late[N - 1])
	}
}
