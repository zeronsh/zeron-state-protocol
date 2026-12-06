// Reproduces core:nbio not waiting at all, in a tick with nothing under way, whatever timeout it is given, on macOS
// and Windows (no upstream issue).
// Platform: darwin, windows
// Ours: FIXED
//
// At 709b1cf, kqueue's __tick waits only while something is submitted to kqueue (impl_posix.odin:163); with nothing,
// it polls, whatever its timeout. Windows' returns at once when nothing is outstanding (impl_windows.odin:198). Linux's
// waits its timeout, or for a wake from another thread. So a loop with nothing under way, as an application's that
// embeds a server with only in-process clients and ticks it with a timeout, never sleeps there: it goes round as fast as
// it can, tens of thousands of times a second.
//
// Here a loop with nothing under way is ticked ten times, each let wait 50 ms. Prints one line and exits 0: "BROKEN:
// ..." if the ten took under 250 ms in all, or "FIXED: ..." if they took 450 ms or more. Anything else is the repro's own
// failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and ours.
package nbio_idle_tick_spins

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:time"

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	if nbio.num_waiting() != 0 {
		fmt.eprintln("a new loop has", nbio.num_waiting(), "operations under way")
		os.exit(2)
	}
	WAIT :: 50 * time.Millisecond
	start := time.tick_now()
	for _ in 0 ..< 10 {
		if err := nbio.tick(WAIT); err != nil {
			fmt.eprintln("tick failed:", err)
			os.exit(2)
		}
	}
	took := time.tick_since(start)
	switch {
	case took < 250 * time.Millisecond:
		fmt.printfln("BROKEN: ten ticks of %v with nothing under way took %v in all", WAIT, took)
	case took >= 450 * time.Millisecond:
		fmt.printfln("FIXED: ten ticks of %v with nothing under way took %v in all", WAIT, took)
	case:
		fmt.eprintfln("ten ticks of %v with nothing under way took %v in all: neither", WAIT, took)
		os.exit(2)
	}
}
