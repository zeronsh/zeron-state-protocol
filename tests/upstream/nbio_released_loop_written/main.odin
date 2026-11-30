// Reproduces core:nbio on Windows letting go of an event loop with a read still under way, which the system goes on
// to complete into its buffer (no upstream issue).
// Platform: windows
// Ours: FIXED
//
// core:nbio's _release_thread_event_loop frees the loop's operations, and _destroy closes its handles, with whatever the
// system has under way of them left so (impl.odin:62-78): the system later writes into the OVERLAPPED and the buffers
// of what was let go of. Ours removes all of a loop's operations as it is let go of, and waits out each completion
// before freeing anything.
//
// Here a read of a connection is under way as its loop is let go of; the buffer, its owner's again, is filled with a
// pattern, and the peer then sends. Prints one line and exits 0: "BROKEN: ..." if the system wrote what was sent into
// the buffer after the loop was let go of, or "FIXED: ..." if it did not. Anything else is the repro's own failure.
// Run by .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and against ours.
package nbio_released_loop_written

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
	buf: [64]byte
	nbio.recv_poly(socket, {buf[:]}, &buf, proc(_: ^nbio.Operation, _: ^[64]byte) {})
	nbio.tick(0) // under way
	nbio.release_thread_event_loop()
	for &b in buf {
		b = 0xAA
	}
	if _, serr := net.send_tcp(peer, transmute([]byte)string("written after the loop was let go of")); serr != nil {
		fmt.eprintln("send failed:", serr)
		os.exit(2)
	}
	time.sleep(500 * time.Millisecond)
	changed := 0
	for b in buf {
		if b != 0xAA {
			changed += 1
		}
	}
	if changed > 0 {
		fmt.printfln("BROKEN: the system wrote %d bytes into a read's buffer after its loop was let go of: %q", changed, string(buf[:changed]))
	} else {
		fmt.println("FIXED: nothing was written into a read's buffer after its loop was let go of")
	}
	net.close(socket)
	net.close(peer)
	net.close(listener)
}
