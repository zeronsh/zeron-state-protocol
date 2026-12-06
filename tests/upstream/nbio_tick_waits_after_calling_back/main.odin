// Reproduces core:nbio waiting, in a tick that has already called something back, as long as it was let, as though
// nothing had happened (no upstream issue).
// Platform: linux, darwin, windows
// Ours: FIXED
//
// Each __tick calls back first what was done already: on every platform an operation done as it was made, as a timeout
// of nothing (at 709b1cf: impl_windows.odin:184, impl_linux.odin:219, impl_posix.odin:140), and on Windows the timeouts
// due as it begins (check_timeouts, impl_windows.odin:181). Then it waits for something else, for as long as its caller
// let it (impl_windows.odin:222, impl_linux.odin:237, impl_posix.odin:163). What the callback did, its caller learns of
// only once the tick returns: a caller that chose how long to wait before the tick, as an application's loop does from
// its own deadlines, sleeps on what it now has to do.
//
// Here a read that never ends is under way, so that the loop has something to wait for, a timeout of nothing is made,
// and one tick is let wait up to 2 s. Prints one line and exits 0: "BROKEN: ..." if the tick that called the timeout
// back then waited 1 s or more, or "FIXED: ..." if it returned at once. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and against ours.
package nbio_tick_waits_after_calling_back

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:time"

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	socket, err := nbio.create_udp_socket(.IP4)
	if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
		fmt.eprintln("no socket to read from:", err)
		os.exit(2)
	}
	buf: [16]byte
	nbio.recv_poly(socket, {buf[:]}, &buf, proc(_: ^nbio.Operation, _: ^[16]byte) {})
	called := false
	nbio.timeout_poly(0, &called, proc(_: ^nbio.Operation, called: ^bool) {called^ = true})
	start := time.tick_now()
	if err := nbio.tick(2 * time.Second); err != nil {
		fmt.eprintln("tick failed:", err)
		os.exit(2)
	}
	took := time.tick_since(start)
	if !called {
		fmt.eprintln("the tick did not call back the timeout of nothing")
		os.exit(2)
	}
	if took >= time.Second {
		fmt.printfln("BROKEN: the tick that called back a timeout of nothing then waited, %v in all", took)
	} else {
		fmt.printfln("FIXED: the tick that called back a timeout of nothing returned in %v", took)
	}
}
