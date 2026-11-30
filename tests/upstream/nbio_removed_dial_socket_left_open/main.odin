// Reproduces core:nbio leaving open the socket of a dial removed while it waits for room to be given the system (no
// upstream issue).
// Platform: linux, darwin
// Ours: FIXED
//
// A dial's socket is made as it is asked for. One that waits for room (in io_uring's ring, or in kqueue's changes) and
// is removed there was put back in the pool as it was, its socket open for good: nobody is handed it, and nobody closes
// it. Ours ends it as cancelled, through the one path that lets go of what an operation holds.
//
// Here more timeouts than the queue holds are made, then a dial behind them, removed at once. Prints one line and exits
// 0: "BROKEN: ..." if the dial's socket is open still once the loop has gone round, "FIXED: ..." if it is closed (or its
// number another's). Anything else is the repro's own failure. Run by .github/workflows/upstream.yml, through
// tests/upstream/run.sh (with ODIN_NBIO_QUEUE_SIZE=256), against stock core:nbio and against ours.
package nbio_removed_dial_socket_left_open

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:sys/posix"
import "core:time"

QUEUE :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	came := 0
	for _ in 0 ..< QUEUE + 8 {
		nbio.timeout_poly(time.Millisecond, &came, proc(_: ^nbio.Operation, came: ^int) { came^ += 1 })
	}
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if lerr != nil {
		fmt.eprintln("listen failed:", lerr)
		os.exit(2)
	}
	at, _ := net.bound_endpoint(listener)
	called := false
	d := nbio.dial_poly(at, &called, proc(_: ^nbio.Operation, called: ^bool) { called^ = true })
	socket := d.dial.socket
	held: posix.stat_t
	if socket <= 0 || posix.fstat(posix.FD(socket), &held) != .OK {
		fmt.eprintln("no socket made for the dial")
		os.exit(2)
	}
	bound, _ := net.bound_endpoint(socket) // on macOS every socket is inode 0: told apart by its address
	nbio.remove(d)
	for start := time.tick_now(); time.tick_since(start) < 200 * time.Millisecond; {
		nbio.tick(5 * time.Millisecond)
	}
	if called {
		fmt.eprintln("a removed dial called back")
		os.exit(2)
	}
	now: posix.stat_t
	open := posix.fstat(posix.FD(socket), &now) == .OK && now.st_ino == held.st_ino && posix.S_ISSOCK(now.st_mode)
	if open && held.st_ino == 0 {
		still, err := net.bound_endpoint(socket)
		open = err == nil && still == bound && bound.port != 0
	}
	if open {
		fmt.println("BROKEN: the socket of a dial removed while it waited for room is open still")
	} else {
		fmt.println("FIXED: the socket of a dial removed while it waited for room was closed")
	}
}
