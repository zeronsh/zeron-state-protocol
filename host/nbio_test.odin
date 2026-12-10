package host

import "core:fmt"
import "core:log"
import "core:math/rand"
import "core:net"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"
import "../tests/testlog"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(test)
loop_churn_loses_no_operation :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	SOCKETS :: 32
	Churn :: struct {
		sockets: [SOCKETS]net.UDP_Socket,
		at:      [SOCKETS]net.Endpoint,
		polls:   [SOCKETS]^nbio.Operation,
		heard:   int,
	}
	c: Churn
	for i in 0 ..< SOCKETS {
		err: net.Network_Error
		c.sockets[i], err = nbio.create_udp_socket(.IP4)
		testing.expect(t, err == nil)
		testing.expect(t, net.bind(c.sockets[i], {net.IP4_Loopback, 0}) == nil)
		c.at[i], _ = net.bound_endpoint(c.sockets[i])
	}
	sender, err := net.make_unbound_udp_socket(.IP4)
	testing.expect(t, err == nil)
	defer net.close(sender)
	defer {
		for &p in c.polls {
			if p != nil {
				nbio.remove(p)
				p = nil
			}
		}
		for _ in 0 ..< 3 {
			nbio.tick(0)
		}
		for s in c.sockets {
			net.close(s)
		}
	}
	Poll :: struct {
		c: ^Churn,
		i: int,
	}
	polls: [SOCKETS]Poll
	state := rand.create(1)
	context.random_generator = rand.default_random_generator(&state)
	for most in 4 ..= 6 {
		live := 0
		for round in 0 ..< 20_000 {
			for live < most {
				i := rand.int_max(SOCKETS)
				if c.polls[i] != nil {
					continue
				}
				polls[i] = {&c, i}
				c.polls[i] = nbio.poll_poly(c.sockets[i], .Receive, &polls[i], proc(op: ^nbio.Operation, p: ^Poll) {
					buf: [8]byte
					net.recv_udp(p.c.sockets[p.i], buf[:])
					p.c.polls[p.i] = nil
					p.c.heard += 1
				})
				live += 1
			}
			i := rand.int_max(SOCKETS)
			for c.polls[i] == nil {
				i = rand.int_max(SOCKETS)
			}
			was := c.heard
			net.send_udp(sender, {1}, c.at[i])
			start := time.tick_now()
			for c.heard == was && time.tick_since(start) < 5 * time.Second {
				testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
			}
			if !testing.expectf(t, c.heard == was + 1 && c.polls[i] == nil, "with %d waited on, round %d: %d heard, not the one told", most, round, c.heard - was) {
				return
			}
			live -= 1
		}
	}
}

@(test)
loop_gives_every_change_it_held_back :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)
	N :: 3 * #config(ODIN_NBIO_QUEUE_SIZE, 2048) + 7
	came := 0
	for _ in 0 ..< N {
		nbio.timeout_poly(time.Millisecond, &came, proc(_: ^nbio.Operation, came: ^int) {
			came^ += 1
		})
	}
	start := time.tick_now()
	for came < N && time.tick_since(start) < 5 * time.Second {
		wait := 10 * time.Millisecond
		if loop_held_back() {
			wait = 0
		}
		testing.expect(t, nbio.tick(wait) == nil)
	}
	testing.expectf(t, came == N, "%d of %d timeouts came", came, N)
}

@(test)
loop_ends_reads_and_writes_of_a_reset_connection :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(at)
	testing.expect(t, derr == nil)
	socket, _, aerr := net.accept_tcp(listener)
	testing.expect(t, aerr == nil)
	defer net.close(socket)
	testing.expect(t, nbio.associate_socket(socket) == nil)

	Result :: struct {
		done:  bool,
		n:     int,
		error: bool,
		code:  u16,
	}
	wait :: proc(t: ^testing.T, r: ^Result, what: string) {
		start := time.tick_now()
		for !r.done && time.tick_since(start) < 5 * time.Second {
			testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
		}
		testing.expectf(t, r.done, "%s never ended", what)
	}

	said := "what the peer said first"
	sent, _ := net.send_tcp(peer, transmute([]byte)said)
	testing.expect(t, sent == len(said))
	time.sleep(50 * time.Millisecond)
	buf: [4096]byte
	r: Result
	nbio.recv_poly(socket, {buf[:]}, &r, proc(op: ^nbio.Operation, r: ^Result) {
		r.done, r.n, r.error = true, op.recv.received, op.recv.err != nil
	})
	wait(t, &r, "a read of what was there")
	testing.expectf(t, !r.error && r.n == len(said) && string(buf[:r.n]) == said, "read %d bytes, %q", r.n, string(buf[:r.n]))

	net.send_tcp(socket, transmute([]byte)said)
	time.sleep(50 * time.Millisecond)
	net.close(peer)
	time.sleep(50 * time.Millisecond)
	r = {}
	nbio.recv_poly(socket, {buf[:]}, &r, proc(op: ^nbio.Operation, r: ^Result) {
		r.done, r.n, r.error, r.code = true, op.recv.received, op.recv.err != nil, op.system_error
	})
	wait(t, &r, "a read of a reset connection")
	testing.expectf(t, r.error || r.n == 0, "a read of a reset connection read %d bytes", r.n)
	reset_codes := RESET_CODES
	testing.expectf(t, !r.error || slice.contains(reset_codes[:], r.code), "a read of a reset connection says the system said %d", r.code)
	w: Result
	nbio.send_poly(socket, {buf[:]}, &w, proc(op: ^nbio.Operation, r: ^Result) {
		r.done, r.n, r.error, r.code = true, op.send.sent, op.send.err != nil, op.system_error
	})
	wait(t, &w, "a write to a reset connection")
	testing.expectf(t, w.error, "a write to a reset connection wrote %d bytes and said nothing wrong", w.n)
	testing.expectf(t, slice.contains(reset_codes[:], w.code), "a write to a reset connection says the system said %d", w.code)
}

@(test)
loop_keeps_what_the_system_said_of_a_refusal :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	at, _ := net.bound_endpoint(listener)
	net.close(listener)
	Dial :: struct {
		done:  bool,
		error: bool,
		code:  u16,
	}
	d: Dial
	nbio.dial_poly(at, &d, proc(op: ^nbio.Operation, d: ^Dial) {
		d^ = {true, op.dial.err != nil, op.system_error}
		if op.dial.err == nil {
			net.close(op.dial.socket)
		}
	})
	start := time.tick_now()
	for !d.done && time.tick_since(start) < 10 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expectf(t, d.done && d.error, "the dial ended %v, with an error %v", d.done, d.error)
	testing.expectf(t, d.code == REFUSED_CODE, "the dial says the system said %d, not %d", d.code, REFUSED_CODE)
}

@(test)
loop_lets_a_timeout_remove_the_one_after_it :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	Timeouts :: struct {
		later:             ^nbio.Operation,
		first, last, gone: bool,
	}
	o: Timeouts
	o.later = nbio.timeout_poly(30 * time.Millisecond, &o, proc(_: ^nbio.Operation, o: ^Timeouts) {
		o.gone = true
		o.later = nil
	})
	nbio.timeout_poly(60 * time.Millisecond, &o, proc(_: ^nbio.Operation, o: ^Timeouts) {
		o.last = true
	})
	nbio.timeout_poly(time.Millisecond, &o, proc(_: ^nbio.Operation, o: ^Timeouts) {
		o.first = true
		if o.later != nil {
			nbio.remove(o.later)
		}
	})
	time.sleep(100 * time.Millisecond)
	start := time.tick_now()
	for !o.last && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	in_order := ODIN_OS == .Windows
	testing.expectf(t, o.first && o.last && !(in_order && o.gone), "the first came %v, the last %v, the one removed %v", o.first, o.last, o.gone)
}

@(test)
loop_keeps_an_operation_kqueue_may_still_name :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(at)
	testing.expect(t, derr == nil)
	defer net.close(peer)
	socket, _, aerr := net.accept_tcp(listener)
	testing.expect(t, aerr == nil)
	defer net.close(socket)
	testing.expect(t, nbio.associate_socket(socket) == nil)
	N :: 3 * #config(ODIN_NBIO_QUEUE_SIZE, 2048) + 7
	r: Read_Before_Its_Timer
	read_before_its_timer(t, &r, socket)
	net.send_tcp(peer, {1, 2, 3})
	later: Timing_Out
	defer end_reads(t, &later)
	time_out_reads(t, &later, N, 50 * time.Millisecond)
	when LOOP_HOLDS_BACK {
		testing.expect(t, loop_held_back(), "nothing was held back")
	}
	r.ticked = time.tick_since(r.given)
	for start := time.tick_now(); (later.ended < N || !r.ended) && time.tick_since(start) < 60 * time.Second; {
		testing.expect(t, nbio.tick(0 if loop_held_back() else 10 * time.Millisecond) == nil)
	}
	read_came_before_its_timer(t, &r)
	testing.expectf(t, later.timed_out == N, "%d of %d other reads timed out", later.timed_out, N)
}

@(test)
loop_counts_every_change_it_gives_kqueue :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin && ODIN_OS != .FreeBSD && ODIN_OS != .OpenBSD && ODIN_OS != .NetBSD {
		return
	}
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	Pair :: struct {
		peer, socket: net.TCP_Socket,
	}
	pairs: [2]Pair
	for &p in pairs {
		derr, aerr: net.Network_Error
		p.peer, derr = net.dial_tcp(at)
		testing.expect(t, derr == nil)
		p.socket, _, aerr = net.accept_tcp(listener)
		testing.expect(t, aerr == nil)
		testing.expect(t, nbio.associate_socket(p.socket) == nil)
	}
	defer for p in pairs {
		net.close(p.peer)
		net.close(p.socket)
	}
	QUEUE :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)

	called := 0
	buf: [8]byte
	for _ in 0 ..< QUEUE + 50 {
		first := nbio.recv_poly(pairs[0].socket, {buf[:]}, &called, proc(_: ^nbio.Operation, called: ^int) { called^ += 1 })
		second := nbio.recv_poly(pairs[0].socket, {buf[:]}, &called, proc(_: ^nbio.Operation, called: ^int) { called^ += 1 })
		testing.expect(t, nbio.tick(0) == nil)
		nbio.remove(first)
		testing.expect(t, nbio.tick(0) == nil)
		nbio.remove(second)
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expectf(t, called == 0, "%d removed reads called back", called)

	N :: QUEUE + 7
	r: Read_Before_Its_Timer
	read_before_its_timer(t, &r, pairs[1].socket)
	net.send_tcp(pairs[1].peer, {1, 2, 3})
	later: Timing_Out
	defer end_reads(t, &later)
	time_out_reads(t, &later, N, 50 * time.Millisecond)
	r.ticked = time.tick_since(r.given)
	for start := time.tick_now(); (later.ended < N || !r.ended) && time.tick_since(start) < 60 * time.Second; {
		testing.expect(t, nbio.tick(0 if loop_held_back() else 10 * time.Millisecond) == nil)
	}
	read_came_before_its_timer(t, &r)
	testing.expectf(t, later.timed_out == N, "%d of %d other reads timed out", later.timed_out, N)
}

@(private = "file")
READ_TIMEOUT :: 300 * time.Millisecond

@(private = "file")
Read_Before_Its_Timer :: struct {
	buf:       [64]byte,
	read:      int,
	timed_out: bool,
	ended:     bool,
	given:     time.Tick,
	ticked:    time.Duration,
}

@(private = "file")
read_before_its_timer :: proc(t: ^testing.T, r: ^Read_Before_Its_Timer, socket: net.TCP_Socket) {
	nbio.recv_poly(socket, {r.buf[:]}, r, proc(op: ^nbio.Operation, r: ^Read_Before_Its_Timer) {
		r.read = op.recv.received
		r.timed_out = op.recv.err == net.TCP_Recv_Error.Timeout
		r.ended = true
		time.sleep(READ_TIMEOUT + 50 * time.Millisecond)
	}, timeout = READ_TIMEOUT)
	r.given = time.tick_now()
	testing.expect(t, nbio.tick(0) == nil)
}

@(private = "file")
read_came_before_its_timer :: proc(t: ^testing.T, r: ^Read_Before_Its_Timer) {
	if r.timed_out && r.ticked >= READ_TIMEOUT {
		log.infof("the read's timer of %v was due before the loop next ticked, %v on, its thread put off that long: an operation kqueue may still name is not tested this run", READ_TIMEOUT, r.ticked)
		return
	}
	testing.expectf(t, r.read == 3, "read %d bytes (timed out %v), what was sent coming %v after the read was given, before its timer of %v", r.read, r.timed_out, r.ticked, READ_TIMEOUT)
}

@(private = "file")
Timing_Out :: struct {
	socket:           net.UDP_Socket,
	reads:            [dynamic]^nbio.Operation,
	timed_out, ended: int,
	buf:              [1]byte,
}

@(private = "file")
time_out_reads :: proc(t: ^testing.T, r: ^Timing_Out, n: int, timeout: time.Duration) -> bool {
	if r.reads == nil {
		socket, err := nbio.create_udp_socket(.IP4)
		if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
			return false
		}
		r.socket = socket
		r.reads = make([dynamic]^nbio.Operation, context.temp_allocator)
	}
	for _ in 0 ..< n {
		append(&r.reads, nbio.recv_poly2(r.socket, {r.buf[:]}, r, len(r.reads), proc(op: ^nbio.Operation, r: ^Timing_Out, i: int) {
			r.reads[i] = nil
			r.ended += 1
			if op.recv.err == nbio.UDP_Recv_Error.Timeout {
				r.timed_out += 1
			}
		}, timeout = timeout))
	}
	return true
}

@(private = "file")
end_reads :: proc(t: ^testing.T, r: ^Timing_Out) {
	if r.reads == nil {
		return
	}
	for &op in r.reads {
		if op != nil {
			nbio.remove(op)
			op = nil
		}
	}
	settle(t)
	net.close(r.socket)
}

@(test)
loop_lets_go_of_what_a_removed_accept_took :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, err := nbio.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	at, _ := net.bound_endpoint(listener)
	called := false
	accepting := nbio.accept_poly(listener, &called, proc(op: ^nbio.Operation, called: ^bool) {
		called^ = true
		if op.accept.err == nil {
			net.close(op.accept.client)
		}
	})
	testing.expect(t, nbio.tick(0) == nil)
	peer, derr := net.dial_tcp(at)
	testing.expect(t, derr == nil)
	defer net.close(peer)
	time.sleep(20 * time.Millisecond)
	if !called {
		nbio.remove(accepting)
	}
	for _ in 0 ..< 10 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	net.close(listener)
	for _ in 0 ..< 3 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expect(t, !called, "a removed accept called back")
	nbio.set_socket_option(peer, .Receive_Timeout, time.Duration(2 * time.Second))
	b: [8]byte
	n, rerr := net.recv_tcp(peer, b[:])
	testing.expectf(t, (rerr == nil && n == 0) || (rerr != nil && rerr != .Timeout && rerr != .Would_Block), "the peer's connection was left open: read %d bytes, %v", n, rerr)
}

@(test)
loop_keeps_a_write_when_a_read_of_its_socket_is_removed :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(at)
	testing.expect(t, derr == nil)
	defer net.close(peer)
	socket, _, aerr := net.accept_tcp(listener)
	testing.expect(t, aerr == nil)
	defer net.close(socket)
	LEAST_SEND_BUFFER :: 0 when ODIN_OS == .Windows else 4096
	serr, scode := nbio.set_socket_option(socket, .Send_Buffer_Size, LEAST_SEND_BUFFER)
	testing.expectf(t, serr == .None, "the system refused a send buffer of %d: %v (%d)", LEAST_SEND_BUFFER, serr, scode)
	testing.expect(t, nbio.associate_socket(socket) == nil)

	read_called := false
	rbuf: [16]byte
	reading := nbio.recv_poly(socket, {rbuf[:]}, &read_called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	})
	Write :: struct {
		done:  bool,
		err:   bool,
		sent:  int,
	}
	w: Write
	SIZE :: 2 << 20
	data := make([]byte, SIZE)
	defer delete(data)
	for &b, i in data {
		b = byte(i * 7)
	}
	nbio.send_poly(socket, {data}, &w, proc(op: ^nbio.Operation, w: ^Write) {
		w^ = {true, op.send.err != nil, op.send.sent}
	}, all = true)
	for _ in 0 ..< 5 {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expectf(t, !w.done, "the write ended before the peer read anything: error %v, %d bytes", w.err, w.sent)
	nbio.remove(reading)
	testing.expect(t, nbio.tick(0) == nil)

	testing.expect(t, net.set_blocking(peer, false) == nil)
	got := make([]byte, SIZE)
	defer delete(got)
	n := 0
	start := time.tick_now()
	for (n < SIZE || !w.done) && time.tick_since(start) < 20 * time.Second {
		if n < SIZE {
			k, rerr := net.recv_tcp(peer, got[n:])
			if rerr == nil {
				n += k
			}
		}
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expect(t, !read_called, "a removed read called back")
	testing.expectf(t, w.done && !w.err && w.sent == SIZE, "the write ended %v, with an error %v, %d of %d bytes", w.done, w.err, w.sent, SIZE)
	testing.expectf(t, n == SIZE && slice.equal(got[:n], data), "the peer read %d of %d bytes, as they were: %v", n, SIZE, slice.equal(got[:n], data[:n]))
}

@(test)
loop_reads_no_more_for_a_removed_read_of_all :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(at)
	testing.expect(t, derr == nil)
	defer net.close(peer)
	socket, _, aerr := net.accept_tcp(listener)
	testing.expect(t, aerr == nil)
	defer net.close(socket)
	testing.expect(t, nbio.associate_socket(socket) == nil)
	called := false
	buf: [10]byte
	reading := nbio.recv_poly(socket, {buf[:]}, &called, proc(_: ^nbio.Operation, called: ^bool) {
		called^ = true
	}, all = true)
	testing.expect(t, nbio.tick(0) == nil)
	net.send_tcp(peer, {1, 2, 3, 4, 5})
	time.sleep(20 * time.Millisecond)
	nbio.remove(reading)
	later := "later"
	net.send_tcp(peer, transmute([]byte)later)
	time.sleep(20 * time.Millisecond)
	for _ in 0 ..< 5 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	testing.expect(t, !called, "a removed read called back")
	testing.expect(t, net.set_blocking(socket, false) == nil)
	b: [16]byte
	got := 0
	for got < len(b) {
		n, rerr := net.recv_tcp(socket, b[got:])
		if rerr != nil || n == 0 {
			break
		}
		got += n
	}
	testing.expectf(t, got >= len(later) && string(b[got - len(later):got]) == later, "what came after a removed read is gone: %q", string(b[:got]))
}

@(test)
loop_reads_nothing_for_a_removed_read :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin && ODIN_OS != .FreeBSD && ODIN_OS != .OpenBSD && ODIN_OS != .NetBSD {
		return
	}
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	Pair :: struct {
		peer, socket: net.TCP_Socket,
		read:         ^nbio.Operation,
		buf:          [16]byte,
		other:        ^Pair,
		called:       bool,
	}
	pairs: [2]Pair
	for &p, i in pairs {
		derr: net.Network_Error
		p.peer, derr = net.dial_tcp(at)
		testing.expect(t, derr == nil)
		aerr: net.Network_Error
		p.socket, _, aerr = net.accept_tcp(listener)
		testing.expect(t, aerr == nil)
		testing.expect(t, nbio.associate_socket(p.socket) == nil)
		p.other = &pairs[1 - i]
	}
	defer for p in pairs {
		net.close(p.peer)
		net.close(p.socket)
	}
	for &p in pairs {
		p.read = nbio.recv_poly(p.socket, {p.buf[:]}, &p, proc(op: ^nbio.Operation, p: ^Pair) {
			p.called = true
			p.read = nil
			if p.other.read != nil {
				nbio.remove(p.other.read)
				p.other.read = nil
			}
		})
	}
	testing.expect(t, nbio.tick(0) == nil)
	for p in pairs {
		net.send_tcp(p.peer, transmute([]byte)string("there"))
	}
	time.sleep(20 * time.Millisecond)
	for _ in 0 ..< 5 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	testing.expect(t, pairs[0].called != pairs[1].called, "one read called back, and only one")
	for p in pairs {
		if p.called {
			continue
		}
		b: [16]byte
		n, rerr := net.recv_tcp(p.socket, b[:])
		testing.expectf(t, rerr == nil && string(b[:n]) == "there", "what was sent for a removed read is gone: read %d bytes, %v", n, rerr)
	}
}

@(test)
loop_ends_a_read_that_fails_as_it_is_made :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/written-only", dir)
	handle, oerr := nbio.open_sync(path, mode = {.Write, .Create})
	testing.expectf(t, oerr == nil, "could not open %s: %v", path, oerr)
	defer nbio.close(handle)
	Read :: struct {
		done, error: bool,
	}
	r: Read
	buf: [16]byte
	nbio.read_poly(handle, 0, buf[:], &r, proc(op: ^nbio.Operation, r: ^Read) {
		r.done, r.error = true, op.read.err != nil
	})
	start := time.tick_now()
	for !r.done && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expectf(t, r.done && r.error, "a read of a file opened only to write: ended %v, with an error %v", r.done, r.error)
}

@(test)
loop_ends_a_read_of_all_at_the_end_of_the_file :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/short", dir)
	content := "short"
	testing.expect(t, os.write_entire_file(path, transmute([]byte)content) == nil)
	handle, oerr := nbio.open_sync(path)
	testing.expectf(t, oerr == nil, "could not open %s: %v", path, oerr)
	defer nbio.close(handle)
	Read :: struct {
		done: bool,
		err:  nbio.FS_Error,
		n:    int,
	}
	for offset in ([]int{0, 2, 5}) {
		r: Read
		buf: [16]byte
		nbio.read_poly(handle, offset, buf[:], &r, proc(op: ^nbio.Operation, r: ^Read) {
			r^ = {true, op.read.err, op.read.read}
		}, all = true)
		start := time.tick_now()
		for !r.done && time.tick_since(start) < 5 * time.Second {
			testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
		}
		if offset < len(content) {
			testing.expectf(t, r.done && r.err == nil && string(buf[:r.n]) == content[offset:],
				"a read of all from %d: ended %v, with %v, %q", offset, r.done, r.err, string(buf[:r.n]))
		} else {
			testing.expectf(t, r.done && r.err == .EOF && r.n == 0, "a read of all from the end: ended %v, with %v, %d bytes", r.done, r.err, r.n)
		}
	}
}

@(test)
loop_closes_what_a_removed_open_opened :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/opened", dir)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("opened")) == nil)
	called := false
	opening := nbio.open_poly(path, &called, proc(op: ^nbio.Operation, called: ^bool) {
		called^ = true
		if op.open.err == nil {
			nbio.close(op.open.handle)
		}
	})
	nbio.remove(opening)
	for _ in 0 ..< 3 {
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expect(t, !called, "a removed open called back")
	rerr := os.remove(path)
	testing.expectf(t, rerr == nil, "the file a removed open opened is held open still: %v", rerr)
}

@(test)
loop_keeps_one_timeout_for_a_read_of_all :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	listener, err := net.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	peer, derr := net.dial_tcp(at)
	testing.expect(t, derr == nil)
	defer net.close(peer)
	socket, _, aerr := net.accept_tcp(listener)
	testing.expect(t, aerr == nil)
	defer net.close(socket)
	testing.expect(t, nbio.associate_socket(socket) == nil)
	Read :: struct {
		done, error: bool,
		n:           int,
	}
	r: Read
	buf: [10]byte
	submitted := time.tick_now()
	nbio.recv_poly(socket, {buf[:]}, &r, proc(op: ^nbio.Operation, r: ^Read) {
		r^ = {true, op.recv.err != nil, op.recv.received}
	}, all = true, timeout = time.Second)
	testing.expect(t, nbio.tick(0) == nil)
	net.send_tcp(peer, {1, 2, 3, 4, 5})
	for _ in 0 ..< 5 {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	net.send_tcp(peer, {6, 7, 8, 9, 10})
	start := time.tick_now()
	for !r.done && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expectf(t, r.done && !r.error && r.n == 10, "the read ended %v, with an error %v, %d bytes", r.done, r.error, r.n)
	for time.tick_since(submitted) < 1300 * time.Millisecond {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
}

@(test)
loop_waits_out_a_wait_of_under_a_millisecond :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	waiting: ^nbio.Operation
	waiting = nbio.timeout_poly(time.Second, &waiting, forget)
	ticks := 0
	start := time.tick_now()
	for time.tick_since(start) < 30 * time.Millisecond {
		testing.expect(t, nbio.tick(500 * time.Microsecond) == nil)
		ticks += 1
	}
	nbio.remove(waiting)
	testing.expectf(t, ticks < 300, "ticks of half a millisecond went round %d times in 30 ms", ticks)

	Chain :: struct {
		left: int,
	}
	c := Chain{20}
	next :: proc(_: ^nbio.Operation, c: ^Chain) {
		c.left -= 1
		if c.left > 0 {
			nbio.timeout_poly(900 * time.Microsecond, c, next)
		}
	}
	nbio.timeout_poly(900 * time.Microsecond, &c, next)
	ticks = 0
	start = time.tick_now()
	for c.left > 0 && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick() == nil)
		ticks += 1
	}
	testing.expectf(t, c.left == 0 && ticks < 200, "%d timeouts left; the loop went round %d times for 20 of 0.9 ms", c.left, ticks)
}

settle :: proc(t: ^testing.T) {
	start := time.tick_now()
	for nbio.num_waiting() > 0 && time.tick_since(start) < 5 * time.Second {
		_ = nbio.tick(10 * time.Millisecond)
	}
	testing.expectf(t, nbio.num_waiting() == 0, "%d operations still waiting as the test ends", nbio.num_waiting())
}

forget :: proc(_: ^nbio.Operation, op: ^^nbio.Operation) {op^ = nil}

@(test)
loop_ends_more_removed_at_once_than_one_call_takes :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)
	waiting := make([dynamic]^nbio.Operation, context.temp_allocator)
	for _ in 0 ..< 3 * #config(ODIN_NBIO_QUEUE_SIZE, 2048) + 7 {
		append(&waiting, nbio.timeout(time.Hour, proc(_: ^nbio.Operation) {}))
	}
	testing.expect(t, nbio.tick(0) == nil)
	for op in waiting {
		nbio.remove(op)
	}
	start := time.tick_now()
	for nbio.num_waiting() > 0 && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expectf(t, nbio.num_waiting() == 0, "%d of %d removed at once never ended", nbio.num_waiting(), len(waiting))
}

@(test)
loop_lets_a_sending_remove_itself_on_progress :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	dir, derr := os.make_directory_temp("", "zsp-nbio-sfprog-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sent", dir)
	SIZE :: 8 << 20
	content := make([]byte, SIZE)
	defer delete(content)
	testing.expect(t, os.write_entire_file(path, content) == nil)

	file, oerr := nbio.open_sync(path)
	if !testing.expectf(t, oerr == nil, "could not open: %v", oerr) {
		return
	}
	defer nbio.close(file)

	listener, lerr := net.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	peer, derr2 := net.dial_tcp(at)
	if !testing.expect(t, derr2 == nil) {
		return
	}
	defer net.close(peer)
	socket, _, aerr := net.accept_tcp(listener)
	if !testing.expect(t, aerr == nil) {
		return
	}
	defer net.close(socket)
	testing.expect(t, nbio.associate_socket(socket) == nil)

	State :: struct {
		calls:   int,
		removed: bool,
	}
	st: State
	nbio.sendfile_poly(socket, file, &st, proc(op: ^nbio.Operation, st: ^State) {
		st.calls += 1
		if !st.removed && op.sendfile.sent < SIZE {
			st.removed = true
			nbio.remove(op)
		}
	}, nbytes = SIZE, progress_updates = true)

	net.set_blocking(peer, false)
	buf: [64 << 10]byte
	start := time.tick_now()
	for nbio.num_waiting() > 0 && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick(time.Millisecond) == nil)
		for {
			n, _ := net.recv_tcp(peer, buf[:])
			if n <= 0 {
				break
			}
		}
	}
	testing.expectf(t, nbio.num_waiting() == 0, "%d ops still waiting after progress removal", nbio.num_waiting())
	testing.expectf(t, !st.removed || st.calls == 1, "sendfile called back %d times after removing itself on progress", st.calls)
}

@(test)
loop_keeps_the_timeout_of_a_detached_op_reexecuted_in_its_callback :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	socket, err := nbio.create_udp_socket(.IP4)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	if !testing.expect(t, err == nil && serr == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	defer net.close(sender)
	at, _ := net.bound_endpoint(socket)

	State :: struct {
		socket: net.UDP_Socket,
		calls:  int,
		second: nbio.Poll_Result,
	}
	st := State{socket = socket}
	op := nbio.prep_poll(socket, .Receive, proc(op: ^nbio.Operation) {
		st := (^State)(op.user_data[0])
		st.calls += 1
		if st.calls == 1 {
			buf: [16]byte
			_, _, _ = net.recv_udp(st.socket, buf[:])
			op.poll.result = {}
			op.poll.expires = time.time_add(time.now(), 60 * time.Millisecond)
			nbio.exec(op)
		} else {
			st.second = op.poll.result
		}
	}, timeout = 500 * time.Millisecond)
	op.user_data[0] = &st
	nbio.detach(op)
	defer nbio.reattach(op)

	nbio.exec(op)
	net.send_udp(sender, {1}, at)

	start := time.tick_now()
	for st.calls < 2 && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	if st.calls < 2 {
		nbio.remove(op)
	}
	testing.expectf(t, st.calls == 2 && st.second == .Timeout,
		"detached poll re-executed in callback: calls=%d second=%v (want 2, Timeout)", st.calls, st.second)
}
