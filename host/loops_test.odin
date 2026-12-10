package host

import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../tests/testlog"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(test)
loop_let_go_of_leaves_nothing_to_another :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	waiting := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {})
	defer nbio.remove(waiting)

	Other :: struct {
		began, heard: int,
		failed:       bool,
	}
	for _ in 0 ..< 20 {
		o: Other
		other := thread.create_and_start_with_poly_data(&o, proc(o: ^Other) {
			if nbio.acquire_thread_event_loop() != nil {
				o.failed = true
				return
			}
			received, rerr := nbio.create_udp_socket(.IP4)
			polled, perr := nbio.create_udp_socket(.IP4)
			if rerr != nil || perr != nil || net.bind(received, {net.IP4_Loopback, 0}) != nil || net.bind(polled, {net.IP4_Loopback, 0}) != nil {
				o.failed = true
				nbio.release_thread_event_loop()
				return
			}
			buf: [16]byte
			recv := nbio.recv_poly(received, {buf[:]}, o, proc(_: ^nbio.Operation, o: ^Other) {o.heard += 1})
			poll := nbio.poll_poly(polled, .Receive, o, proc(_: ^nbio.Operation, o: ^Other) {o.heard += 1})
			later := nbio.timeout_poly(time.Minute, o, proc(_: ^nbio.Operation, o: ^Other) {o.heard += 1})
			o.began = 3
			nbio.remove(recv)
			nbio.remove(poll)
			nbio.remove(later)
			net.close(received)
			net.close(polled)
			nbio.release_thread_event_loop()
		}, init_context = context)
		thread.join(other)
		thread.destroy(other)
		if !testing.expect(t, !o.failed && o.began == 3, "the other loop could not begin") {
			return
		}
		for _ in 0 ..< 3 {
			testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
		}
		testing.expectf(t, o.heard == 0, "%d removed operations of the other loop were heard of", o.heard)
	}
}

@(test)
loop_waits_for_nothing_of_another :: proc(t: ^testing.T) {
	Busy :: struct {
		stop, failed: bool,
		went:         int,
	}
	b: Busy
	other := thread.create_and_start_with_poly_data(&b, proc(b: ^Busy) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&b.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		socket, err := nbio.create_udp_socket(.IP4)
		sender, serr := net.make_unbound_udp_socket(.IP4)
		if err != nil || serr != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&b.failed, true)
			return
		}
		defer net.close(socket)
		defer net.close(sender)
		at, _ := net.bound_endpoint(socket)
		for !sync.atomic_load(&b.stop) {
			got := false
			buf: [16]byte
			nbio.recv_poly(socket, {buf[:]}, &got, proc(_: ^nbio.Operation, got: ^bool) {got^ = true})
			net.send_udp(sender, {1}, at)
			start := time.tick_now()
			for !got && time.tick_since(start) < 5 * time.Second {
				if nbio.tick(10 * time.Millisecond) != nil {
					break
				}
			}
			if !got {
				sync.atomic_store(&b.failed, true)
				return
			}
			sync.atomic_add(&b.went, 1)
		}
	}, init_context = context)
	defer {
		sync.atomic_store(&b.stop, true)
		thread.join(other)
		thread.destroy(other)
	}
	for begun := time.tick_now(); sync.atomic_load(&b.went) == 0 && !sync.atomic_load(&b.failed) && time.tick_since(begun) < 5 * time.Second; {
		time.sleep(time.Millisecond)
	}

	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	waiting := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {})
	ticks := 0
	start := time.tick_now()
	for time.tick_since(start) < 300 * time.Millisecond {
		testing.expect(t, nbio.tick(50 * time.Millisecond) == nil)
		ticks += 1
	}
	nbio.remove(waiting)
	went := sync.atomic_load(&b.went)
	failed := sync.atomic_load(&b.failed)
	testing.expectf(t, !failed && went > 10, "the other loop was not busy: %d reads, failed %v", went, failed)
	testing.expectf(t, ticks <= 12, "ticks of 50 ms went round %d times in 300 ms, while another loop read %d times", ticks, went)
}

@(test)
loop_let_go_of_leaves_nothing_under_way :: proc(t: ^testing.T) {
	for removed in ([]bool{false, true}) {
		testing.expect(t, nbio.acquire_thread_event_loop() == nil)
		socket, err := nbio.create_udp_socket(.IP4)
		if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
			nbio.release_thread_event_loop()
			return
		}
		defer net.close(socket)
		at, _ := net.bound_endpoint(socket)
		buf := new([16]byte)
		defer free(buf)
		heard := false
		recv := nbio.recv_poly(socket, {buf[:]}, &heard, proc(_: ^nbio.Operation, heard: ^bool) {heard^ = true})
		testing.expect(t, nbio.tick(0) == nil)
		if removed && !heard {
			nbio.remove(recv)
		}
		nbio.release_thread_event_loop()
		testing.expect(t, !heard)

		expect_left_alone(t, socket, at, buf, removed)
	}
}

@(test)
loop_let_go_of_waits_for_what_another_hands_it :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	waiting := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {})
	defer nbio.remove(waiting)

	socket, err := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	at, _ := net.bound_endpoint(socket)
	Other :: struct {
		socket:       net.UDP_Socket,
		buf:          ^[16]byte,
		failed, done: bool,
		heard:        bool,
	}
	o := Other{socket = socket, buf = new([16]byte)}
	defer free(o.buf)
	other := thread.create_and_start_with_poly_data(&o, proc(o: ^Other) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		nbio.recv_poly(o.socket, {o.buf[:]}, o, proc(_: ^nbio.Operation, o: ^Other) {o.heard = true})
		_ = nbio.tick(0)
		nbio.release_thread_event_loop()
		sync.atomic_store(&o.done, true)
	}, init_context = context)
	for start := time.tick_now(); !sync.atomic_load(&o.done) && !sync.atomic_load(&o.failed) && time.tick_since(start) < 5 * time.Second; {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	thread.join(other)
	thread.destroy(other)
	testing.expect(t, !o.failed && o.done && !o.heard)
	expect_left_alone(t, socket, at, o.buf, false)
}

@(private = "file")
expect_left_alone :: proc(t: ^testing.T, socket: net.UDP_Socket, at: net.Endpoint, buf: ^[16]byte, removed: bool, loc := #caller_location) {
	sender, serr := net.make_unbound_udp_socket(.IP4)
	if !testing.expect(t, serr == nil, loc = loc) {
		return
	}
	defer net.close(sender)
	net.send_udp(sender, {1, 1, 1}, at)
	net.send_udp(sender, {2, 2, 2}, at)
	testing.expect(t, net.set_blocking(socket, true) == nil, loc = loc)
	serr2, _ := nbio.set_socket_option(socket, .Receive_Timeout, time.Duration(5 * time.Second))
	testing.expect(t, serr2 == nil, loc = loc)
	got: [16]byte
	n, _, rerr := net.recv_udp(socket, got[:])
	testing.expectf(t, rerr == nil && n == 3 && got[0] == 1, "removed %v: the socket's own read found %v (%d bytes, %v), as what was under way had the first", removed, got[:3], n, rerr, loc = loc)
	testing.expectf(t, buf^ == {}, "removed %v: written into after its loop was let go of: %v", removed, buf[:4], loc = loc)
}

@(test)
review_op_on_released_loops_handle :: proc(t: ^testing.T) {
	Shared :: struct {
		socket:                          net.UDP_Socket,
		made, reading, a_gone, b_done:   bool,
		failed:                          bool,
		took, queued:                    time.Duration,
	}
	s := new(Shared)
	defer free(s)
	a := thread.create_and_start_with_poly_data(s, proc(s: ^Shared) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		socket, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&s.failed, true)
			nbio.release_thread_event_loop()
			return
		}
		s.socket = socket
		sync.atomic_store(&s.made, true)
		for !sync.atomic_load(&s.reading) && !sync.atomic_load(&s.failed) {
			time.sleep(time.Millisecond)
		}
		nbio.release_thread_event_loop()
		sync.atomic_store(&s.a_gone, true)
	}, init_context = context)
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	control := control_start()
	b := thread.create_and_start_with_poly_data(s, proc(s: ^Shared) {
		for !sync.atomic_load(&s.made) && !sync.atomic_load(&s.failed) {
			time.sleep(time.Millisecond)
		}
		if sync.atomic_load(&s.failed) || nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		buf: [16]byte
		read: ^nbio.Operation
		read = nbio.recv_poly(s.socket, {buf[:]}, &read, forget)
		_ = nbio.tick(0)
		sync.atomic_store(&s.reading, true)
		for !sync.atomic_load(&s.a_gone) {
			time.sleep(time.Millisecond)
		}
		nbio.remove(read)
		queued := queued_for_cores()
		start := time.tick_now()
		nbio.release_thread_event_loop()
		s.took = time.tick_since(start)
		s.queued = queued_for_cores() - queued
		sync.atomic_store(&s.b_done, true)
	}, init_context = context)
	thread.join(a)
	thread.destroy(a)
	for start := time.tick_now(); !sync.atomic_load(&s.b_done) && time.tick_since(start) < 30 * time.Second; {
		time.sleep(10 * time.Millisecond)
	}
	done := sync.atomic_load(&s.b_done)
	saw := control_stop(control)
	if !testing.expectf(t, done, "a loop let go of, with a read removed on a socket of a loop let go of first, was still being let go of after 30 s") {
		return
	}
	thread.join(b)
	thread.destroy(b)
	net.close(s.socket)
	testing.expect(t, !s.failed)
	said := testlog.kept(&heard)
	when ODIN_OS == .Windows {
		testing.expectf(t, testlog.heard(&heard, "still has under way, nothing of it taken for 10 s: 1 recv."), "the release said: %s", said)
		testing.expectf(t, s.took >= 9 * time.Second, "the release took %v (a thread sleeping meanwhile woke %v late at worst)", s.took, saw.worst)
	} else {
		testing.expectf(t, said == "" && s.took < saw.worst + s.queued + time.Second, "the release took %v, of which its thread waited %v for a core, where a thread sleeping meanwhile woke %v late at worst, and said: %s", s.took, s.queued, saw.worst, said)
	}
}

@(test)
review_completion_for_a_loop_kept_is_dropped :: proc(t: ^testing.T) {
	Shared :: struct {
		socket:                        net.UDP_Socket,
		made, reading, b_done, failed: bool,
	}
	s := new(Shared)
	defer free(s)
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	b := thread.create_and_start_with_poly_data(s, proc(s: ^Shared) {
		for !sync.atomic_load(&s.made) && !sync.atomic_load(&s.failed) {
			time.sleep(time.Millisecond)
		}
		if sync.atomic_load(&s.failed) || nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		buf: [16]byte
		read: ^nbio.Operation
		read = nbio.recv_poly(s.socket, {buf[:]}, &read, forget)
		_ = nbio.tick(0)
		nbio.remove(read)
		nbio.release_thread_event_loop()
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		nbio.timeout(time.Millisecond, proc(_: ^nbio.Operation) {})
		for nbio.num_waiting() > 0 {
			_ = nbio.tick()
		}
		nbio.release_thread_event_loop()
		sync.atomic_store(&s.b_done, true)
	}, init_context = context)
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	socket, err := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		sync.atomic_store(&s.failed, true)
		nbio.release_thread_event_loop()
		thread.join(b)
		thread.destroy(b)
		return
	}
	s.socket = socket
	sync.atomic_store(&s.made, true)
	thread.join(b)
	thread.destroy(b)
	testing.expect(t, sync.atomic_load(&s.b_done) && !sync.atomic_load(&s.failed))
	control := control_start()
	start := time.tick_now()
	nbio.release_thread_event_loop()
	took := time.tick_since(start)
	saw := control_stop(control)
	net.close(socket)
	testing.expectf(t, took < saw.worst + saw.queued + 2 * time.Second, "A's release took %v, where a thread sleeping meanwhile woke %v late at worst", took, saw.worst)
	testing.expectf(t, !testlog.heard(&heard, "oob queue filled up"), "A spun on the kept loop's queue: %s", testlog.kept(&heard))
}

@(test)
review_slow_release_that_goes_on_is_not_stuck :: proc(t: ^testing.T) {
	Shared :: struct {
		sockets:         [2]net.UDP_Socket,
		made:            [2]bool,
		failed, b_done:  bool,
		releasing:       bool,
		took:            time.Duration,
	}
	s := new(Shared)
	defer free(s)
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	Holder :: struct {
		s:     ^Shared,
		i:     int,
		after: time.Duration,
	}
	holders := [2]Holder{{s, 0, 6 * time.Second}, {s, 1, 12 * time.Second}}
	as: [2]^thread.Thread
	for &h, i in holders {
		as[i] = thread.create_and_start_with_poly_data(&h, proc(h: ^Holder) {
			s := h.s
			if nbio.acquire_thread_event_loop() != nil {
				sync.atomic_store(&s.failed, true)
				return
			}
			defer nbio.release_thread_event_loop()
			socket, err := nbio.create_udp_socket(.IP4)
			if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
				sync.atomic_store(&s.failed, true)
				return
			}
			s.sockets[h.i] = socket
			sync.atomic_store(&s.made[h.i], true)
			for !sync.atomic_load(&s.releasing) && !sync.atomic_load(&s.failed) {
				time.sleep(time.Millisecond)
			}
			time.sleep(h.after)
			keep := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {})
			_ = nbio.tick(0)
			nbio.remove(keep)
			_ = nbio.tick(0)
			for !sync.atomic_load(&s.b_done) && !sync.atomic_load(&s.failed) {
				time.sleep(time.Millisecond)
			}
			net.close(socket)
		}, init_context = context)
	}
	when ODIN_OS == .Windows {
		control := control_start()
	}
	b := thread.create_and_start_with_poly_data(s, proc(s: ^Shared) {
		for !(sync.atomic_load(&s.made[0]) && sync.atomic_load(&s.made[1])) && !sync.atomic_load(&s.failed) {
			time.sleep(time.Millisecond)
		}
		if sync.atomic_load(&s.failed) || nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		bufs: [2][16]byte
		reads: [2]^nbio.Operation
		for i in 0 ..< 2 {
			reads[i] = nbio.recv_poly(s.sockets[i], {bufs[i][:]}, &reads[i], forget)
		}
		_ = nbio.tick(0)
		for r in reads {
			nbio.remove(r)
		}
		sync.atomic_store(&s.releasing, true)
		start := time.tick_now()
		nbio.release_thread_event_loop()
		s.took = time.tick_since(start)
		sync.atomic_store(&s.b_done, true)
	}, init_context = context)
	thread.join(b)
	thread.destroy(b)
	for a in as {
		thread.join(a)
		thread.destroy(a)
	}
	testing.expect(t, !s.failed)
	said := testlog.kept(&heard)
	testing.expectf(t, !strings.contains(said, "still has under way"), "B's release, taking a completion at 6 s and at 12 s, said: %s", said)
	when ODIN_OS == .Windows {
		saw := control_stop(control)
		testing.expectf(t, s.took >= 11 * time.Second && s.took < saw.worst + 15 * time.Second, "B's release took %v, where its last completion came at 12 s, and a thread sleeping meanwhile woke %v late at worst", s.took, saw.worst)
	}
}
