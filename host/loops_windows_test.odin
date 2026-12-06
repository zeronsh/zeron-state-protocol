#+build windows
package host

import "core:net"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import win "core:sys/windows"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../tests/testlog"

// Without an event loop on the thread, a socket or a file made for one, or one tied to one, is refused, as it is said
// to be: on Windows each is tied to its loop's port, and there is none to tie it to. (Elsewhere none is a loop's until
// an operation is made on it, and each is made all the same.) core:nbio (dev-2026-11) asserted that it could be tied:
// with no loop anywhere in the process the assertion failed, and the program died; with a loop on another thread, it
// was tied to the port they all shared, and its completions went to whichever loop waited.
@(test)
loopless_thread_is_refused_not_failed :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "file"}, context.temp_allocator)
	Loopless :: struct {
		path:       string,
		had_loop:   bool,
		udp, tcp:   nbio.Create_Socket_Error,
		associated: nbio.Association_Error,
		opened:     nbio.FS_Error,
	}
	l := Loopless{path = path}
	// A thread of its own, which has never had a loop.
	other := thread.create_and_start_with_poly_data(&l, proc(l: ^Loopless) {
		l.had_loop = nbio.current_thread_event_loop() != nil
		udp, uerr := nbio.create_udp_socket(.IP4)
		l.udp = uerr
		if uerr == nil {
			net.close(udp)
		}
		tcp, terr := nbio.create_tcp_socket(.IP4)
		l.tcp = terr
		if terr == nil {
			net.close(tcp)
		}
		if s, err := net.make_unbound_udp_socket(.IP4); err == nil {
			l.associated = nbio.associate_socket(s)
			net.close(s)
		}
		h, oerr := nbio.open_sync(l.path, mode = {.Write, .Create})
		l.opened = oerr
		if oerr == nil {
			win.CloseHandle(win.HANDLE(uintptr(h))) // not nbio's close, an operation of a loop
		}
	})
	thread.join(other)
	thread.destroy(other)
	testing.expect(t, !l.had_loop)
	testing.expectf(t, l.udp != nil && l.tcp != nil, "sockets made with no loop to tie them to: %v, %v", l.udp, l.tcp)
	testing.expectf(t, l.associated == .No_Event_Loop, "a socket tied to no loop: %v", l.associated)
	testing.expectf(t, l.opened != nil, "a file opened with no loop to tie it to: %v", l.opened)
}

// Neon 2's audit of #82 (LOW): a loop let go of that looks at its port once RELEASE_WAIT is over gives up on what it
// has under way only once the port has nothing more for it. Loop B's read, removed, completes on B's port behind 65
// completions of loop C's reads, on sockets tied to B's port. B's release (with no wait at all, release_wait = 0, so
// that it is the look that decides) took the first 64, all C's, found none of its own among them, and kept itself for
// good, its read's completion still on the port behind them.
@(test)
review_release_looks_past_a_full_batch_of_others :: proc(t: ^testing.T) {
	N :: 65
	Shared :: struct {
		sockets:                        [N]net.UDP_Socket,
		at:                             [N]net.Endpoint,
		made, posted, sent, b_done:     bool,
		c_done, failed:                 bool,
		c_heard:                        int,
	}
	s := new(Shared)
	defer free(s)
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	b := thread.create_and_start_with_poly_data(s, proc(s: ^Shared) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		own, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(own, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&s.failed, true)
			nbio.release_thread_event_loop()
			return
		}
		for i in 0 ..< N {
			socket, serr := nbio.create_udp_socket(.IP4) // tied to B's port
			if serr != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
				sync.atomic_store(&s.failed, true)
				nbio.release_thread_event_loop()
				return
			}
			s.sockets[i] = socket
			s.at[i], _ = net.bound_endpoint(socket)
		}
		buf: [16]byte
		read := nbio.recv_poly(own, {buf[:]}, s, proc(_: ^nbio.Operation, s: ^Shared) {})
		sync.atomic_store(&s.made, true)
		for !sync.atomic_load(&s.sent) && !sync.atomic_load(&s.failed) {
			time.sleep(time.Millisecond)
		}
		time.sleep(50 * time.Millisecond) // C's reads complete, on B's port, which B does not look at
		nbio.remove(read)
		nbio.release_wait = 0
		nbio.release_thread_event_loop()
		nbio.release_wait = nil
		net.close(own)
		sync.atomic_store(&s.b_done, true)
	}, init_context = context)
	c := thread.create_and_start_with_poly_data(s, proc(s: ^Shared) {
		for !sync.atomic_load(&s.made) && !sync.atomic_load(&s.failed) {
			time.sleep(time.Millisecond)
		}
		if sync.atomic_load(&s.failed) || nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		bufs: [N][16]byte
		for i in 0 ..< N {
			nbio.recv_poly(s.sockets[i], {bufs[i][:]}, s, proc(_: ^nbio.Operation, s: ^Shared) {s.c_heard += 1})
		}
		sync.atomic_store(&s.posted, true)
		// What B hands on of C's, as it is let go of; and then the rest.
		for start := time.tick_now(); s.c_heard < N && time.tick_since(start) < 10 * time.Second; {
			_ = nbio.tick(10 * time.Millisecond)
		}
		for !sync.atomic_load(&s.b_done) {
			time.sleep(time.Millisecond)
		}
		sync.atomic_store(&s.c_done, true)
	}, init_context = context)
	for !sync.atomic_load(&s.posted) && !sync.atomic_load(&s.failed) {
		time.sleep(time.Millisecond)
	}
	if sender, err := net.make_unbound_udp_socket(.IP4); err == nil {
		for i in 0 ..< N {
			net.send_udp(sender, {byte(i)}, s.at[i])
		}
		net.close(sender)
	}
	sync.atomic_store(&s.sent, true)
	thread.join(b)
	thread.destroy(b)
	thread.join(c)
	thread.destroy(c)
	for socket in s.sockets {
		net.close(socket)
	}
	testing.expect(t, !s.failed)
	testing.expectf(t, s.c_heard == N, "C heard %d of its %d reads", s.c_heard, N)
	testing.expectf(t, !testlog.heard(&heard, "still has under way"), "B's release, its read's completion behind 65 of C's, was given up on: %s", testlog.kept(&heard))
}

// The same of a wake as the look is made (Neon 2): a wake queued for the thread (an APC, as another loop handing this
// one something, or a stale wake_up, queues) ended the look before the port was looked at, and the loop was kept for
// good, its read's cancellation on the port.
@(test)
review_release_looks_past_a_wake :: proc(t: ^testing.T) {
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	own, err := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, err == nil && net.bind(own, {net.IP4_Loopback, 0}) == nil) {
		nbio.release_thread_event_loop()
		return
	}
	defer net.close(own)
	buf: [16]byte
	read := nbio.recv_poly(own, {buf[:]}, &buf, proc(_: ^nbio.Operation, _: ^[16]byte) {})
	nbio.remove(read)
	win.QueueUserAPC(proc "system" (_: win.ULONG_PTR) {}, win.GetCurrentThread(), 0)
	nbio.release_wait = 0
	nbio.release_thread_event_loop()
	nbio.release_wait = nil
	testing.expectf(t, !testlog.heard(&heard, "still has under way"), "a release woken as it looked was given up on: %s", testlog.kept(&heard))
}
