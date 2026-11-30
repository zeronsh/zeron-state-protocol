// Reproduces core:nbio on Windows having every event loop of a process share one completion port, so that what one
// loop has under way completing wakes another (no upstream issue).
// Platform: windows
// Ours: FIXED
//
// core:nbio has one completion port for the process (g.iocp, impl_windows.odin:856-915), and whichever loop waits on
// it takes what comes, handing another's on (__tick, :254-263). So a loop waiting for its own timeout is woken by a
// read of another loop's completing, as many times as others' operations complete: and one let go of with an operation
// under way had that completion handed to it after its memory was freed. Ours gives each loop a port of its own.
//
// Here loop B, on a thread of its own, waits up to 2 s for a timeout of its own due in 1.5 s, while loop A, on the main
// thread, has a read under way that completes 0.2 s in. Prints one line and exits 0: "BROKEN: ..." if B's wait ended
// before 1 s, woken by A's read, or "FIXED: ..." if it waited for its own timeout. Anything else is the repro's own
// failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and ours.
package nbio_loops_share_a_port

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

B :: struct {
	ready:  sync.Sema,
	waited: time.Duration,
	fired:  bool,
}

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if lerr != nil {
		fmt.eprintln("listen failed:", lerr)
		os.exit(2)
	}
	at, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(at)
	if derr != nil {
		fmt.eprintln("dial failed:", derr)
		os.exit(2)
	}
	socket, _, aerr := net.accept_tcp(listener)
	if aerr != nil {
		fmt.eprintln("accept failed:", aerr)
		os.exit(2)
	}
	if err := nbio.associate_socket(socket); err != nil {
		fmt.eprintln("associate_socket failed:", err)
		os.exit(2)
	}
	read := false
	buf: [16]byte
	nbio.recv_poly(socket, {buf[:]}, &read, proc(_: ^nbio.Operation, read: ^bool) { read^ = true })
	nbio.tick(0) // under way

	b: B
	t := thread.create_and_start_with_poly_data(&b, proc(b: ^B) {
		if err := nbio.acquire_thread_event_loop(); err != nil {
			fmt.eprintln("B: acquire_thread_event_loop failed:", err)
			os.exit(2)
		}
		nbio.timeout_poly(1500 * time.Millisecond, b, proc(_: ^nbio.Operation, b: ^B) { b.fired = true })
		sync.sema_post(&b.ready)
		start := time.tick_now()
		nbio.tick(2 * time.Second)
		b.waited = time.tick_since(start)
		for !b.fired {
			nbio.tick(100 * time.Millisecond)
		}
		nbio.release_thread_event_loop()
	})
	sync.sema_wait(&b.ready)
	time.sleep(200 * time.Millisecond)
	if _, serr := net.send_tcp(peer, {'x'}); serr != nil {
		fmt.eprintln("send failed:", serr)
		os.exit(2)
	}
	for start := time.tick_now(); !read && time.tick_since(start) < 5 * time.Second; {
		nbio.tick(10 * time.Millisecond)
	}
	thread.join(t)
	thread.destroy(t)
	if !read {
		fmt.eprintln("A's read never completed")
		os.exit(2)
	}
	if b.waited < time.Second {
		fmt.printfln("BROKEN: loop B, waiting for its own timeout due in 1.5 s, was woken after %v by loop A's read", b.waited)
	} else {
		fmt.printfln("FIXED: loop B waited %v for its own timeout, not woken by loop A's read", b.waited)
	}
}
