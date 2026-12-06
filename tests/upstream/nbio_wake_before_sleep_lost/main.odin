// Reproduces core:nbio dropping, on Windows, a wake sent from another thread while the loop is not asleep (no upstream
// issue).
// Platform: windows
// Ours: FIXED
//
// At 709b1cf, `_wake_up` (impl_windows.odin:824) queues its APC only if the loop's state is .Sleeping, and keeps nothing
// otherwise; __tick stores .Sleeping only as it goes to wait (:203). A wake sent before then, as another thread says
// something and wakes the loop just after the loop's thread looked for it, is lost, and the tick waits for whatever
// else comes, or for ever. Linux's eventfd and kqueue's EVFILT_USER keep a wake until the loop has it.
//
// Here a read that never ends is under way, so that the loop has something to wait for; another thread wakes the loop,
// and ends, before the loop ticks; then one tick is let wait up to 2 s. Prints one line and exits 0: "BROKEN: ..." if
// the tick waited 1 s or more, or "FIXED: ..." if it returned at once. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and ours.
package nbio_wake_before_sleep_lost

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:thread"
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
	waker := thread.create_and_start_with_poly_data(nbio.current_thread_event_loop(), proc(l: ^nbio.Event_Loop) {nbio.wake_up(l)})
	thread.join(waker)
	thread.destroy(waker)
	start := time.tick_now()
	if err := nbio.tick(2 * time.Second); err != nil {
		fmt.eprintln("tick failed:", err)
		os.exit(2)
	}
	took := time.tick_since(start)
	if took >= time.Second {
		fmt.printfln("BROKEN: a tick woken before it began waited %v", took)
	} else {
		fmt.printfln("FIXED: a tick woken before it began returned in %v", took)
	}
}
