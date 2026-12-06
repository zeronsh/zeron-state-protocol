#+build !windows
package host

import "core:fmt"
import "core:net"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../tests/testlog"
import "pkg:github.com/zeronsh/odinlibs/nbio"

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

// A file's sending removed, its socket closed, and another connection at its number: none of the file is sent on that
// one. The file is more than its socket takes at once, and its peer reads nothing until the sending is removed: so that
// the loop, when the socket takes no more, waits until it can take more, and then goes on, on Linux by the socket's
// number, by then another's.
@(test)
loop_sends_no_removed_file_on_a_connection_in_its_place :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sent", dir)
	SIZE :: 32 << 20
	content := make([]byte, SIZE)
	defer delete(content)
	for &b in content {
		b = 'x'
	}
	testing.expect(t, os.write_entire_file(path, content) == nil)
	file, oerr := nbio.open_sync(path)
	if !testing.expectf(t, oerr == nil, "could not open: %v", oerr) {
		return
	}
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	first, first_peer := connection_for_test(t, listener)
	defer net.close(first_peer)
	called := false
	s := nbio.sendfile_poly(first, file, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	}, nbytes = SIZE)
	for _ in 0 ..< 20 {
		testing.expect(t, nbio.tick(0) == nil) // until the socket takes no more
	}
	// Not if it ended already, the socket having taken all of it, or failed: one called back cannot be removed, and the
	// test says it was called.
	if !called {
		nbio.remove(s)
	}
	second, second_peer := connection_for_test(t, listener)
	defer net.close(second_peer)
	in_place := socket_in_place_for_test(t, second, posix.FD(first))
	defer posix.close(in_place)
	// The first's peer reads all it can, so that its socket, which the sending had, could take more.
	net.set_blocking(first_peer, false)
	net.set_blocking(second_peer, false)
	buf: [64 << 10]byte
	stray := 0
	start := time.tick_now()
	for time.tick_since(start) < 500 * time.Millisecond {
		for {
			n, _ := net.recv_tcp(first_peer, buf[:])
			if n <= 0 {
				break
			}
		}
		testing.expect(t, nbio.tick(time.Millisecond) == nil)
		n, _ := net.recv_tcp(second_peer, buf[:])
		stray += max(n, 0)
	}
	testing.expect(t, !called, "a removed sending of a file called back")
	testing.expectf(t, stray == 0, "a removed sending of a file sent %d bytes of it on the connection in its place", stray)
}

// A file sent whole, as asked, of a size the loop asks for itself, through a socket that takes it a while at a time: all of
// it arrives, as it is, and the sending ends saying so, leaving nothing of its own open.
@(test)
loop_sends_a_file_whole :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sent", dir)
	SIZE :: 8 << 20
	content := make([]byte, SIZE)
	defer delete(content)
	for &b, i in content {
		b = byte(i * 7)
	}
	testing.expect(t, os.write_entire_file(path, content) == nil)
	file, oerr := nbio.open_sync(path)
	if !testing.expectf(t, oerr == nil, "could not open: %v", oerr) {
		return
	}
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(peer)
	Sent :: struct {
		done: bool,
		sent: int,
		err:  bool,
	}
	sent: Sent
	pipes := pipes_for_test()
	nbio.sendfile_poly(socket, file, &sent, proc(op: ^nbio.Operation, sent: ^Sent) {
		sent^ = {true, op.sendfile.sent, op.sendfile.err != nil}
	}, nbytes = SIZE)
	made := pipes_made_for_test(pipes) // its pipe, made as it begins, its size being given
	net.set_blocking(peer, false)
	got := make([dynamic]byte)
	defer delete(got)
	buf: [64 << 10]byte
	start := time.tick_now()
	for (!sent.done || len(got) < SIZE) && time.tick_since(start) < 10 * time.Second {
		testing.expect(t, nbio.tick(time.Millisecond) == nil)
		for {
			n, _ := net.recv_tcp(peer, buf[:])
			if n <= 0 {
				break
			}
			append(&got, ..buf[:n])
		}
	}
	settle(t) // what it closes as it ends, closed
	testing.expectf(t, sent.done && !sent.err && sent.sent == SIZE, "the sending ended %v, with an error %v, having sent %d of %d", sent.done, sent.err, sent.sent, SIZE)
	testing.expectf(t, len(got) == SIZE && string(got[:]) == string(content), "%d of %d bytes arrived, as sent: %v", len(got), SIZE, string(got[:]) == string(content))
	net.close(socket)
	testing.expect(t, ended_for_test(peer), "the connection a sending ended on is held open still, as by a copy of its socket the sending kept")
	testing.expectf(t, still_open_for_test(made) == 0, "%d ends of the pipe a sending made are open still once it ended", still_open_for_test(made))
}

// A file's sending removed as soon as it is asked for: ended, never called back, and with nothing of its own left open. On
// Linux, where it begins by asking the file's size, it sends nothing; where it begins as it is asked, it may have sent
// some of it already.
@(test)
loop_ends_a_sending_removed_as_it_begins :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sent", dir)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("not sent")) == nil)
	file, oerr := nbio.open_sync(path)
	if !testing.expectf(t, oerr == nil, "could not open: %v", oerr) {
		return
	}
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(peer)
	called := false
	s := nbio.sendfile_poly(socket, file, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	})
	nbio.remove(s)
	for _ in 0 ..< 5 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	settle(t)
	testing.expect(t, !called, "a removed sending of a file called back")
	time.sleep(20 * time.Millisecond)
	net.set_blocking(peer, false)
	buf: [64]byte
	n, _ := net.recv_tcp(peer, buf[:])
	testing.expectf(t, ODIN_OS != .Linux || n <= 0, "a sending removed before it began sent %q", string(buf[:max(n, 0)]))
	net.close(socket)
	testing.expect(t, ended_for_test(peer), "the connection a removed sending was of is held open still, as by a copy of its socket the sending kept")
}

// A file's sending of more than its pipe holds at once, removed as it is asked for: ended, never called back, and with
// nothing of its own left, nothing waiting: its pipe closed, and its splice from the file, done with a first part of it,
// not asked to cancel what the kernel has nothing of (which it was asked again for ever).
@(test)
loop_ends_a_long_sending_removed_as_it_is_asked_for :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	file, path := file_for_test(t, 256 << 10)
	defer os.remove_all(path)
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)
	pipes := pipes_for_test()
	called := false
	s := nbio.sendfile_poly(socket, file, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	}, nbytes = 256 << 10)
	made := pipes_made_for_test(pipes)
	nbio.remove(s)
	settle(t)
	testing.expect(t, !called, "a removed sending of a file called back")
	testing.expectf(t, still_open_for_test(made) == 0, "%d ends of the pipe a removed sending made are open still", still_open_for_test(made))
}

// A file's sending, telling of its progress, removed after its first turn: it tells nothing more, and sends nothing more.
// Upstream went on to the end of the file, and called back after each part, to an owner who had let go of what it gave.
// The file is more than its socket takes at once, its peer reading nothing: so that the sending is under way still.
@(test)
loop_tells_nothing_of_a_sending_removed :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	SIZE :: 8 << 20
	file, path := file_for_test(t, SIZE)
	defer os.remove_all(path)
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)
	Told :: struct {
		removed: bool,
		after:   int, // calls once removed
		done:    bool,
	}
	told: Told
	s := nbio.sendfile_poly(socket, file, &told, proc(op: ^nbio.Operation, told: ^Told) {
		if told.removed {
			told.after += 1
		}
		told.done ||= op.sendfile.sent >= SIZE || op.sendfile.err != nil
	}, nbytes = SIZE, progress_updates = true)
	testing.expect(t, nbio.tick(0) == nil)
	if !testing.expect(t, !told.done, "the sending was done before it could be removed") {
		return
	}
	nbio.remove(s)
	told.removed = true
	settle(t)
	testing.expectf(t, told.after == 0, "a sending removed told of its progress %d times after", told.after)
}

// A close removed before the loop has given it the system, and another file at its number: that one is not closed.
@(test)
loop_closes_nothing_removed_in_place_of_what_it_was_to :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	first, second: [2]posix.FD
	if !testing.expect(t, posix.pipe(&first) == .OK && posix.pipe(&second) == .OK) {
		return
	}
	defer posix.close(first[0])
	defer posix.close(second[0])
	c := nbio.close(nbio.Handle(first[1]))
	nbio.remove(c)
	in_place := in_place_for_test(t, second[1], first[1])
	defer posix.close(in_place)
	for _ in 0 ..< 3 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	said := "still open"
	n := posix.write(in_place, raw_data(said), len(said))
	testing.expectf(t, n == len(said), "the file at a removed close's number was closed: %v", posix.errno())
}

// A dial removed while it waits for room in the loop's queue, behind more than the queue holds: the socket made for it
// is closed, as nobody is handed it. Upstream put the operation back in the pool, its socket open for good.
@(test)
loop_closes_the_socket_of_a_dial_removed_while_it_waits :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors) // the loop warns of each it holds back
	came := 0
	for _ in 0 ..< #config(ODIN_NBIO_QUEUE_SIZE, 2048) + 8 {
		nbio.timeout_poly(time.Millisecond, &came, proc(_: ^nbio.Operation, came: ^int) {
			came^ += 1
		})
	}
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	called := false
	d := nbio.dial_poly(at, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	})
	socket := d.dial.socket
	held: posix.stat_t
	made := socket > 0 && posix.fstat(posix.FD(socket), &held) == .OK
	bound, _ := net.bound_endpoint(socket) // which, on macOS, where every socket is inode 0, tells it from another
	nbio.remove(d)
	settle(t)
	testing.expect(t, !called, "a removed dial called back")
	// Closed, or the number another's by now.
	now: posix.stat_t
	open := made && posix.fstat(posix.FD(socket), &now) == .OK && now.st_ino == held.st_ino && posix.S_ISSOCK(now.st_mode)
	if open && held.st_ino == 0 {
		still, err := net.bound_endpoint(socket)
		open = err == nil && still == bound && bound.port != 0
	}
	testing.expect(t, !open, "the socket of a dial removed while it waited is open still")
}

// A receive removed while more changes wait for the system than it is given in one call: kqueue is told to stop watching
// its socket only ticks later, and until then may say the socket can be read, naming the receive, done with by then.
// Upstream put it back in the pool at once, and kqueue handed the loop an operation freed or reused. Meaningful where
// the loop is kqueue's; elsewhere it is only many timeouts, removed.
@(test)
loop_hears_nothing_of_an_operation_done_with_while_its_deletion_waits :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors) // the loop warns of each change it holds back
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)
	buf: [64]byte
	called := false
	r := nbio.recv_poly(socket, {buf[:]}, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	})
	testing.expect(t, nbio.tick(0) == nil) // kqueue watches the socket
	QUEUE :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
	waiting := make([dynamic]^nbio.Operation, context.temp_allocator)
	wait :: proc(waiting: ^[dynamic]^nbio.Operation, n: int) {
		for _ in 0 ..< n {
			append(waiting, nbio.timeout(time.Hour, proc(_: ^nbio.Operation) {}))
		}
	}
	// More changes than a call gives, then the removal's, then more than a call again: so that when the removal is given,
	// and done with, the changes are as many again, and the deletion of the receive's watch waits behind them.
	wait(&waiting, QUEUE + 5)
	nbio.remove(r)
	wait(&waiting, 2 * QUEUE + 5)
	for _ in 0 ..< 2 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	net.send_tcp(peer, transmute([]byte)string("readable"))
	time.sleep(20 * time.Millisecond)
	for _ in 0 ..< 4 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expect(t, !called, "a removed receive called back")
	for op in waiting {
		nbio.remove(op)
	}
}

// A file's sending begun with room in the loop's ring for one entry and no more: it waits for room for both of its
// entries, its splice from the file and its splice to the socket, and then sends it all. Upstream took the first's entry
// alone, and on its next try took it again, the first under way still: whose end freed the splice, and closed its end of
// the pipe, under the second.
@(test)
loop_sends_a_file_begun_with_room_for_half_of_it :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors) // the loop warns of what waits for room
	SIZE :: 4096
	file, path := file_for_test(t, SIZE)
	defer os.remove_all(path)
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)
	testing.expect(t, nbio.tick(0) == nil) // the ring empty
	// All but two of its entries taken: one left, and the one kept for a link timeout.
	came := 0
	for _ in 0 ..< #config(ODIN_NBIO_QUEUE_SIZE, 2048) - 2 {
		nbio.timeout_poly(time.Millisecond, &came, proc(_: ^nbio.Operation, came: ^int) {
			came^ += 1
		})
	}
	Sent :: struct {
		done: bool,
		sent: int,
		err:  bool,
	}
	sent: Sent
	nbio.sendfile_poly(socket, file, &sent, proc(op: ^nbio.Operation, sent: ^Sent) {
		sent^ = {true, op.sendfile.sent, op.sendfile.err != nil}
	}, nbytes = SIZE)
	net.set_blocking(peer, false)
	got := 0
	buf: [SIZE]byte
	start := time.tick_now()
	for (!sent.done || got < SIZE) && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
		if n, _ := net.recv_tcp(peer, buf[:]); n > 0 {
			got += n
		}
	}
	testing.expectf(t, sent.done && !sent.err && sent.sent == SIZE && got == SIZE, "the sending ended %v, with an error %v, having sent %d, of which %d arrived", sent.done, sent.err, sent.sent, got)
}

// A file's sending that waits for room behind more than its ring holds, and comes, as what waited is given room before
// the wait (drain_unqueued), to where the ring has room for one entry more and no more: it waits again, for room for
// both of its entries, and then sends it all. Upstream took its splice from the file into that room alone, and the
// kernel was given it alone at the next submission, the sending waiting; whose next try took the splice again, the first
// under way still.
@(test)
loop_sends_a_file_that_waited_for_room_behind_a_ring_of_others :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors) // the loop warns of what waits for room
	SIZE :: 4096
	file, path := file_for_test(t, SIZE)
	defer os.remove_all(path)
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)
	testing.expect(t, nbio.tick(0) == nil) // the ring empty
	QUEUE :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
	came := 0
	timeout :: proc(came: ^int) {
		nbio.timeout_poly(time.Millisecond, came, proc(_: ^nbio.Operation, came: ^int) {
			came^ += 1
		})
	}
	// The ring full, but for the entry kept for a link timeout; then, waiting, all but two of another ring's worth: so
	// that once those waiting are given room, the sending, behind them, finds one entry more and the one kept.
	for _ in 0 ..< QUEUE - 1 {
		timeout(&came)
	}
	for _ in 0 ..< QUEUE - 2 {
		timeout(&came)
	}
	Sent :: struct {
		done: bool,
		sent: int,
		err:  bool,
	}
	sent: Sent
	nbio.sendfile_poly(socket, file, &sent, proc(op: ^nbio.Operation, sent: ^Sent) {
		sent^ = {true, op.sendfile.sent, op.sendfile.err != nil}
	}, nbytes = SIZE)
	net.set_blocking(peer, false)
	got := 0
	buf: [SIZE]byte
	start := time.tick_now()
	for (!sent.done || got < SIZE || came < 2 * QUEUE - 3) && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
		if n, _ := net.recv_tcp(peer, buf[:]); n > 0 {
			got += n
		}
	}
	testing.expectf(t, sent.done && !sent.err && sent.sent == SIZE && got == SIZE, "the sending ended %v, with an error %v, having sent %d, of which %d arrived", sent.done, sent.err, sent.sent, got)
	testing.expectf(t, came == 2 * QUEUE - 3, "%d of %d timeouts came", came, 2 * QUEUE - 3)
}

// A file's sending removed at once, begun with no room in the loop's ring: ended, with nothing of its own left, its pipe
// closed. Upstream put its splice from the file to wait for room as well, and let it go of there as nothing; then asked
// the kernel to cancel it, which had nothing of it, and never ended it.
@(test)
loop_ends_a_sending_removed_while_it_waits_for_room :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test) // the only pipes the loop makes are a sending's: see pipes_for_test
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors) // the loop warns of what waits for room
	file, path := file_for_test(t, 4096)
	defer os.remove_all(path)
	defer posix.close(posix.FD(file))
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)
	came := 0
	for _ in 0 ..< #config(ODIN_NBIO_QUEUE_SIZE, 2048) + 4 {
		nbio.timeout_poly(time.Millisecond, &came, proc(_: ^nbio.Operation, came: ^int) {
			came^ += 1
		})
	}
	pipes := pipes_for_test()
	called := false
	s := nbio.sendfile_poly(socket, file, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	}, nbytes = 4096)
	made := pipes_made_for_test(pipes)
	nbio.remove(s)
	start := time.tick_now()
	for time.tick_since(start) < 200 * time.Millisecond {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	testing.expect(t, !called, "a removed sending of a file called back")
	testing.expectf(t, still_open_for_test(made) == 0, "%d ends of the pipe a removed sending made are open still", still_open_for_test(made))
}

// A file of so many bytes, opened to be read, and its directory.
@(private = "file")
file_for_test :: proc(t: ^testing.T, size: int) -> (file: nbio.Handle, dir: string) {
	err: os.Error
	dir, err = os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, err == nil)
	content := make([]byte, size)
	defer delete(content)
	for &b, i in content {
		b = byte(i)
	}
	path := fmt.tprintf("%s/sent", dir)
	testing.expect(t, os.write_entire_file(path, content) == nil)
	oerr: nbio.FS_Error
	file, oerr = nbio.open_sync(path)
	testing.expectf(t, oerr == nil, "could not open: %v", oerr)
	return
}

// Held by each test here that sends a file, one at a time: so that the pipes a test finds made, as it sends one, are the
// loop's for its own sending, not another's beside it.
@(private = "file")
sending_for_test: sync.Mutex

// The pipes this process has open, by number and what each is: a number may be another file's later.
@(private = "file")
Pipe_End :: struct {
	fd:  posix.FD,
	ino: posix.ino_t,
}

@(private = "file")
pipes_for_test :: proc() -> [dynamic]Pipe_End {
	ends := make([dynamic]Pipe_End, context.temp_allocator)
	for name in dir_names("/dev/fd") {
		fd := posix.FD(0)
		for c in name {
			if c < '0' || c > '9' {
				fd = -1
				break
			}
			fd = fd * 10 + posix.FD(c - '0')
		}
		// Only one the loop could have made, which makes its own not blocking: a test's beside it may be made meanwhile.
		st: posix.stat_t
		if fd >= 0 && name != "" && posix.fstat(fd, &st) == .OK && posix.S_ISFIFO(st.st_mode) && .NONBLOCK in transmute(posix.O_Flags)posix.fcntl(fd, .GETFL) {
			append(&ends, Pipe_End{fd, st.st_ino})
		}
	}
	return ends
}

// Those open now that were not before.
@(private = "file")
pipes_made_for_test :: proc(before: [dynamic]Pipe_End) -> [dynamic]Pipe_End {
	made := make([dynamic]Pipe_End, context.temp_allocator)
	outer: for end in pipes_for_test() {
		for b in before {
			if b == end {
				continue outer
			}
		}
		append(&made, end)
	}
	return made
}

// How many of these are open still, as they were.
@(private = "file")
still_open_for_test :: proc(ends: [dynamic]Pipe_End) -> (open: int) {
	for end in ends {
		st: posix.stat_t
		if posix.fstat(end.fd, &st) == .OK && posix.S_ISFIFO(st.st_mode) && st.st_ino == end.ino {
			open += 1
		}
	}
	return
}

// Whether a connection's other end has closed it: what it said read, and then its end, within a second.
@(private = "file")
ended_for_test :: proc(peer: net.TCP_Socket) -> bool {
	net.set_blocking(peer, false)
	buf: [64 << 10]byte
	start := time.tick_now()
	for time.tick_since(start) < time.Second {
		n, err := net.recv_tcp(peer, buf[:])
		if n == 0 && err == nil {
			return true
		}
		if n <= 0 {
			fds := [1]posix.pollfd{{fd = posix.FD(peer), events = {.IN}}}
			posix.poll(raw_data(fds[:]), 1, 100)
		}
	}
	return false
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

// A file's sending whose socket takes no more times out with TCP_Send_Error.Timeout. On kqueue
// (macOS, the BSDs), timeout_and_delete wrote target.send.err instead of target.sendfile.err,
// leaving op.sendfile.err nil when the sending timed out.
@(test)
loop_times_out_a_stalled_sending :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test)
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	dir, derr := os.make_directory_temp("", "zsp-nbio-sfto-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sent", dir)
	SIZE :: 4 << 20
	content := make([]byte, SIZE)
	defer delete(content)
	testing.expect(t, os.write_entire_file(path, content) == nil)
	file, oerr := nbio.open_sync(path)
	if !testing.expectf(t, oerr == nil, "could not open: %v", oerr) {
		return
	}
	defer posix.close(posix.FD(file))

	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)

	// Fill the socket's send buffer so sendfile blocks waiting for write readiness.
	net.set_blocking(socket, false)
	fill: [64 << 10]byte
	for {
		n, serr := net.send_tcp(socket, fill[:])
		if n <= 0 || serr != nil {
			break
		}
	}

	Result :: struct {
		done: bool,
		err:  nbio.Send_File_Error,
	}
	r: Result
	nbio.sendfile_poly(socket, file, &r, proc(op: ^nbio.Operation, r: ^Result) {
		r^ = {true, op.sendfile.err}
	}, nbytes = SIZE, timeout = 60 * time.Millisecond)

	start := time.tick_now()
	for !r.done && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expectf(t, r.done, "stalled sendfile never timed out")
	testing.expectf(t, r.err == nbio.TCP_Send_Error.Timeout, "stalled sendfile err = %v, want Timeout", r.err)
}

// On Linux, when sendfile hits -EAGAIN while the io_uring SQ ring is full, its internal poll_op
// waits in unqueued: its deadline must still be linked when poll_exec runs from _flush_unqueued.
@(test)
loop_times_out_a_sending_whose_poll_waited_for_room :: proc(t: ^testing.T) {
	sync.guard(&sending_for_test)
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)

	dir, derr := os.make_directory_temp("", "zsp-nbio-sfpoll-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sent", dir)
	SIZE :: 4 << 20
	content := make([]byte, SIZE)
	defer delete(content)
	testing.expect(t, os.write_entire_file(path, content) == nil)
	file, oerr := nbio.open_sync(path)
	if !testing.expectf(t, oerr == nil, "could not open: %v", oerr) {
		return
	}
	defer posix.close(posix.FD(file))

	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	socket, peer := connection_for_test(t, listener)
	defer net.close(socket)
	defer net.close(peer)

	net.set_blocking(socket, false)
	fill: [64 << 10]byte
	for {
		n, serr := net.send_tcp(socket, fill[:])
		if n <= 0 || serr != nil {
			break
		}
	}

	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {
		return
	}
	defer posix.close(ends[0])
	defer posix.close(ends[1])
	pipe_w, aerr := nbio.associate_handle(uintptr(ends[1]))
	if !testing.expect(t, aerr == nil) {
		return
	}

	RING :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
	BATCH :: 128 // matches _flush_completions's cqes buffer so the 128th write triggers a second copy_cqes pass
	State :: struct {
		far:    []^nbio.Operation,
		writes: int,
		done:   bool,
		err:    nbio.Send_File_Error,
	}
	st: State
	st.far = make([]^nbio.Operation, RING, context.temp_allocator)
	one := [1]byte{'x'}
	for _ in 0 ..< BATCH {
		nbio.write_poly(pipe_w, 0, one[:], &st, proc(_: ^nbio.Operation, st: ^State) {
			st.writes += 1
			if st.writes == BATCH {
				time.sleep(5 * time.Millisecond)
				for &op in st.far {
					op = nbio.timeout_poly(10 * time.Second, &op, forget) // a thread put off for 10 s outlives it
				}
			}
		})
	}
	sf := nbio.sendfile_poly(socket, file, &st, proc(op: ^nbio.Operation, st: ^State) {
		st.done = true
		st.err = op.sendfile.err
	}, nbytes = SIZE, timeout = 80 * time.Millisecond)

	start := time.tick_now()
	for !st.done && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	if !st.done {
		nbio.remove(sf)
	}
	for op in st.far {
		if op != nil {
			nbio.remove(op)
		}
	}
	testing.expectf(t, st.done, "sendfile whose poll waited for ring room never timed out")
	testing.expectf(t, st.err == nbio.TCP_Send_Error.Timeout, "sendfile err = %v, want Timeout", st.err)
}

// Associating a blocking descriptor on POSIX/kqueue sets O_NONBLOCK so operations do not block the loop.
@(test)
loop_sets_nonblocking_on_an_associated_handle :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	// 1. Blocking pipe: associate_handle sets O_NONBLOCK (nbio.read uses pread on POSIX/kqueue,
	// which returns ESPIPE on pipes, so check the flag and non-blocking posix.read directly).
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {
		return
	}
	defer posix.close(ends[0])
	defer posix.close(ends[1])

	_, paerr := nbio.associate_handle(uintptr(ends[0]))
	if !testing.expectf(t, paerr == nil, "associate_handle(pipe) failed: %v", paerr) {
		return
	}
	when ODIN_OS != .Linux {
		pflags := transmute(posix.O_Flags)(posix.fcntl(ends[0], .GETFL))
		testing.expect(t, .NONBLOCK in pflags, "associate_handle did not set O_NONBLOCK on pipe")
		probe: [1]byte
		r := posix.read(ends[0], raw_data(probe[:]), len(probe))
		err := posix.errno()
		testing.expectf(t, r == -1 && (err == .EAGAIN || err == .EWOULDBLOCK),
			"read on empty associated pipe returned %d errno=%v, want -1 EAGAIN/EWOULDBLOCK", r, err)
	}

	// 2. Blocking TCP socket associated via associate_handle: recv_poly must not block before data arrives.
	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(at)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer net.close(peer)
	socket, _, aerr := net.accept_tcp(listener)
	if !testing.expect(t, aerr == nil) {
		return
	}
	defer net.close(socket)
	testing.expect(t, net.set_blocking(socket, true) == nil)

	_, haerr := nbio.associate_handle(uintptr(socket))
	if !testing.expectf(t, haerr == nil, "associate_handle(socket) failed: %v", haerr) {
		return
	}
	when ODIN_OS != .Linux {
		sflags := transmute(posix.O_Flags)(posix.fcntl(posix.FD(socket), .GETFL))
		testing.expect(t, .NONBLOCK in sflags, "associate_handle did not set O_NONBLOCK on socket")
	}

	Got :: struct {
		done: bool,
		n:    int,
		err:  nbio.Recv_Error,
	}
	buf: [8]byte
	got: Got
	nbio.recv_poly(socket, {buf[:]}, &got, proc(op: ^nbio.Operation, g: ^Got) {
		g^ = {true, op.recv.received, op.recv.err}
	})
	msg := transmute([]byte)string("ok")
	sent, serr := net.send_tcp(peer, msg)
	testing.expect(t, serr == nil && sent == len(msg))

	start := time.tick_now()
	for !got.done && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expectf(t, got.done && got.err == nil && string(buf[:got.n]) == "ok",
		"recv ended %v err=%v got=%q", got.done, got.err, string(buf[:got.n]))
}

