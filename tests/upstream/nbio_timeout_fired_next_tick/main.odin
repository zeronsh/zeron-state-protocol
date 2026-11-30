// Reproduces core:nbio on Windows firing a timeout that comes due while a tick waits not in that tick, but in the next
// (no upstream issue).
// Platform: windows
// Ours: FIXED
//
// core:nbio's Windows __tick fires the timeouts due as it begins (check_timeouts, impl_windows.odin:181), then waits on
// its port for as long as the next one is away (:200-228), and returns: what came due while it waited is fired at the
// start of the next tick, which then waits again for whatever comes next. Linux and macOS fire it in the tick that
// waited for it, as ours does on Windows too.
//
// Here a timeout of 50 ms is made and one tick asked to wait up to 1 s. Prints one line and exits 0: "BROKEN: ..." if
// the tick returned without firing it, or "FIXED: ..." if it fired. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and against ours.
package nbio_timeout_fired_next_tick

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:time"

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	fired := false
	nbio.timeout_poly(50 * time.Millisecond, &fired, proc(_: ^nbio.Operation, fired: ^bool) { fired^ = true })
	start := time.tick_now()
	if err := nbio.tick(time.Second); err != nil {
		fmt.eprintln("tick failed:", err)
		os.exit(2)
	}
	took := time.tick_since(start)
	if took < 40 * time.Millisecond {
		fmt.eprintln("the tick returned before the timeout was due:", took)
		os.exit(2)
	}
	if fired {
		fmt.printfln("FIXED: a timeout of 50 ms fired in the tick that waited for it (%v)", took)
	} else {
		fmt.printfln("BROKEN: the tick that waited %v for a timeout of 50 ms returned without firing it", took)
	}
}
