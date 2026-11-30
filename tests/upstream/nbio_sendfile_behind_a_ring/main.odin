// Reproduces core:nbio's io_uring loop giving the kernel a file's sending's splice alone, after the sending waited for
// room behind a ring of others (no upstream issue).
// Platform: linux
// Ours: FIXED
// Crash: BROKEN
//
// A sending of a file is two linked io_uring entries. One that waited for room behind more than the ring holds, given
// room (as ours gives what waited before the loop waits), may come to where there is room for one entry and no more.
// core:nbio (sendfile_exec, impl_linux.odin) took its splice from the file into that room alone, and the kernel was
// given it alone at the next submission, the sending waiting; whose next try took the splice again, the first under way
// still. Ours waits again, for room for both.
//
// Here the ring is filled but for the entry kept for a link timeout, then all but two of another ring's worth wait, and
// a file of 4 KiB is sent behind them. Prints one line and exits 0: "BROKEN: ..." if it was not sent whole within 5 s,
// "FIXED: ..." if it was; crashing is BROKEN too. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh (with ODIN_NBIO_QUEUE_SIZE=256), against stock core:nbio
// and against ours.
package nbio_sendfile_behind_a_ring

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:time"

QUEUE :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
SIZE :: 4096

Sent :: struct {
	done: bool,
	sent: int,
	err:  bool,
}

came := 0

timeout :: proc() {
	nbio.timeout_poly(time.Millisecond, &came, proc(_: ^nbio.Operation, came: ^int) { came^ += 1 })
}

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	dir, derr := os.make_directory_temp("", "zsp-repro-*", context.temp_allocator)
	if derr != nil {
		fmt.eprintln("temp directory:", derr)
		os.exit(2)
	}
	defer os.remove_all(dir)
	content := make([]byte, SIZE)
	for &b, i in content {
		b = byte(i)
	}
	path := fmt.tprintf("%s/sent", dir)
	if os.write_entire_file(path, content) != nil {
		fmt.eprintln("could not write the file")
		os.exit(2)
	}
	file, oerr := nbio.open_sync(path)
	if oerr != nil {
		fmt.eprintln("could not open the file:", oerr)
		os.exit(2)
	}
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if lerr != nil {
		fmt.eprintln("listen failed:", lerr)
		os.exit(2)
	}
	at, _ := net.bound_endpoint(listener)
	peer, perr := net.dial_tcp(at)
	socket, _, aerr := net.accept_tcp(listener)
	if perr != nil || aerr != nil || nbio.associate_socket(socket) != nil {
		fmt.eprintln("no connection:", perr, aerr)
		os.exit(2)
	}
	nbio.tick(0) // the ring empty
	for _ in 0 ..< QUEUE - 1 {
		timeout()
	}
	for _ in 0 ..< QUEUE - 2 {
		timeout()
	}
	sent: Sent
	nbio.sendfile_poly(socket, file, &sent, proc(op: ^nbio.Operation, sent: ^Sent) {
		sent^ = {true, op.sendfile.sent, op.sendfile.err != nil}
	}, nbytes = SIZE)
	net.set_blocking(peer, false)
	got := 0
	buf: [SIZE]byte
	for start := time.tick_now(); (!sent.done || got < SIZE) && time.tick_since(start) < 5 * time.Second; {
		nbio.tick(5 * time.Millisecond)
		if n, _ := net.recv_tcp(peer, buf[got:]); n > 0 {
			got += n
		}
	}
	whole := got == SIZE
	for i in 0 ..< got {
		whole &&= buf[i] == byte(i)
	}
	if sent.done && !sent.err && sent.sent == SIZE && whole {
		fmt.printfln("FIXED: a file of %d bytes, %s, was sent whole", SIZE, WHAT)
	} else {
		fmt.printfln("BROKEN: a file of %d bytes, %s: the sending ended %v, with an error %v, having sent %d, of which %d arrived, whole %v", SIZE, WHAT, sent.done, sent.err, sent.sent, got, whole)
	}
}

WHAT :: "sent behind a ring of others waiting for room"
