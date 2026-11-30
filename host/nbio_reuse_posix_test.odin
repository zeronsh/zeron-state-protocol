#+build !windows
package host

import "core:fmt"
import "core:net"
import "core:os"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../third_party/nbio"

// What an operation removed is never done of whatever has its handle's number once its handle is closed: as a file the
// process opens then, in another thread, gets the number of what was closed a moment before. A removed operation the
// loop had not yet given the system (on Linux, an io_uring entry not yet submitted) was given it at the next tick all the
// same, by the number alone, and was done of what had the number by then: a write landed in another file, a send went to
// another connection, a read took what another connection was sent. Here the handle is closed and its number had by
// another file at once, by dup2, which does both at one go: so that no other thread's file, opened between, is closed.

// A write removed, its file closed, and another file at its number: nothing is written to that one. The other is a
// pipe's, which the system writes as it is asked: a store's file on a disk may be written by a worker of the kernel's,
// later, which the removal given it at the same time mostly stops first, but not always.
@(test)
loop_writes_nothing_removed_into_a_file_in_its_place :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	first, oerr := nbio.open_sync(fmt.tprintf("%s/first", dir), mode = {.Write, .Create})
	if !testing.expectf(t, oerr == nil, "could not open: %v", oerr) {
		return
	}
	called := false
	w := nbio.write_poly(first, 0, transmute([]byte)string("not yours"), &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	})
	nbio.remove(w)
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {
		return
	}
	defer posix.close(ends[0])
	in_place := in_place_for_test(t, ends[1], posix.FD(first))
	for _ in 0 ..< 3 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	posix.close(in_place)
	testing.expect(t, !called, "a removed write called back")
	buf: [64]byte
	n := posix.read(ends[0], raw_data(buf[:]), len(buf)) // its write end closed: what was written, or nothing
	testing.expectf(t, n <= 0, "a removed write was written into the file opened in its place: %q", string(buf[:max(n, 0)]))
}

// A send removed, its socket closed, and another connection at its number: nothing is sent on that one.
@(test)
loop_sends_nothing_removed_on_a_connection_in_its_place :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	first, first_peer := connection_for_test(t, listener)
	defer net.close(first_peer)
	called := false
	s := nbio.send_poly(first, {transmute([]byte)string("not yours")}, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	})
	nbio.remove(s)
	second, second_peer := connection_for_test(t, listener)
	defer net.close(second_peer)
	in_place := socket_in_place_for_test(t, second, posix.FD(first))
	defer posix.close(in_place)
	for _ in 0 ..< 3 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expect(t, !called, "a removed send called back")
	time.sleep(20 * time.Millisecond) // what was sent, if anything, there to be read
	net.set_blocking(second_peer, false)
	buf: [64]byte
	n, _ := net.recv_tcp(second_peer, buf[:])
	testing.expectf(t, n <= 0, "a removed send was sent on the connection in its place: %q", string(buf[:max(n, 0)]))
}

// A receive removed, its socket closed, and another connection at its number: what that one is sent is its own, read by
// the next receive of it; and a receive of it that waits is woken by what comes.
@(test)
loop_takes_nothing_removed_from_a_connection_in_its_place :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	first, first_peer := connection_for_test(t, listener)
	defer net.close(first_peer)
	called := false
	gone: [64]byte
	r := nbio.recv_poly(first, {gone[:]}, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	})
	nbio.remove(r)
	second, second_peer := connection_for_test(t, listener)
	defer net.close(second_peer)
	in_place := socket_in_place_for_test(t, second, posix.FD(first))
	defer posix.close(in_place)
	net.send_tcp(second_peer, transmute([]byte)string("yours"))
	time.sleep(20 * time.Millisecond)
	for _ in 0 ..< 3 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expect(t, !called, "a removed receive called back")
	Got :: struct {
		done: bool,
		n:    int,
		buf:  [64]byte,
	}
	receive :: proc(t: ^testing.T, socket: posix.FD, said: string) {
		got: Got
		op := nbio.recv_poly(net.TCP_Socket(socket), {got.buf[:]}, &got, proc(op: ^nbio.Operation, got: ^Got) {
			got.done, got.n = true, op.recv.received
		})
		start := time.tick_now()
		for !got.done && time.tick_since(start) < 2 * time.Second {
			testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
		}
		if !got.done {
			nbio.remove(op) // never to write into what is let go of
			settle(t)
		}
		testing.expectf(t, got.done && string(got.buf[:got.n]) == said, "the connection in a removed receive's place: %q, not %q (received: %v)", string(got.buf[:got.n]), said, got.done)
	}
	receive(t, in_place, "yours")
	// Waited for, and woken.
	got: Got
	waiting := nbio.recv_poly(net.TCP_Socket(in_place), {got.buf[:]}, &got, proc(op: ^nbio.Operation, got: ^Got) {
		got.done, got.n = true, op.recv.received
	})
	for _ in 0 ..< 3 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	net.send_tcp(second_peer, transmute([]byte)string("and this"))
	start := time.tick_now()
	for !got.done && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	if !got.done {
		nbio.remove(waiting)
		settle(t)
	}
	testing.expectf(t, got.done && string(got.buf[:got.n]) == "and this", "a receive waiting at a removed one's number: %q (received: %v)", string(got.buf[:got.n]), got.done)
}

// A connection, accepted and made the loop's, and its peer.
@(private = "file")
connection_for_test :: proc(t: ^testing.T, listener: net.TCP_Socket) -> (accepted, peer: net.TCP_Socket) {
	at, _ := net.bound_endpoint(listener)
	derr: net.Network_Error
	peer, derr = net.dial_tcp(at)
	testing.expect(t, derr == nil)
	aerr: net.Network_Error
	accepted, _, aerr = net.accept_tcp(listener)
	testing.expect(t, aerr == nil)
	testing.expect(t, nbio.associate_socket(accepted) == nil)
	return
}

// A socket put in the place of another, which is closed; the socket's own number let go of.
@(private = "file")
socket_in_place_for_test :: proc(t: ^testing.T, socket: net.TCP_Socket, number: posix.FD) -> posix.FD {
	return in_place_for_test(t, posix.FD(socket), number)
}

@(private = "file")
in_place_for_test :: proc(t: ^testing.T, fd, number: posix.FD) -> posix.FD {
	if fd == number {
		return fd
	}
	placed := posix.dup2(fd, number)
	testing.expectf(t, placed == number, "could not put it at %d", number)
	posix.close(fd)
	posix.fcntl(number, .SETFD, i32(posix.FD_CLOEXEC))
	return number
}
