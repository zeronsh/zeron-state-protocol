#+build windows
package host

import "core:net"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// On Windows a wait for a time is a high-resolution timer's, where the system has one (Windows 10 1803 and later), and
// otherwise the completion port's, in whole milliseconds (odinlibs' nbio/PATCHES.md). A loop on a thread that sets
// nbio.timer_fallback before it is made has none, as on a system that has none.

// How late timeouts of `d` fire on this thread's loop, made one at a time, at the median.
@(private = "file")
late_by :: proc(t: ^testing.T, d: time.Duration, n := 40) -> time.Duration {
	late := make([]time.Duration, n, context.temp_allocator)
	for &l in late {
		fired: time.Time
		due := time.time_add(time.now(), d)
		nbio.timeout_poly(d, &fired, proc(_: ^nbio.Operation, fired: ^time.Time) {fired^ = time.now()})
		for fired == {} {
			testing.expect(t, nbio.tick() == nil)
		}
		l = time.diff(due, fired)
		testing.expectf(t, l >= 0, "a timeout of %v fired %v early", d, -l)
	}
	slice.sort(late)
	return late[n / 2]
}

// A loop has a high-resolution timer, and timeouts of 2 ms fire within 8 ms of their time at the median, while another
// loop is busy; by the port's wait (on a loop without a timer) they fire some 14 ms late, on a system's clock left as
// it is. Measured on Windows 11, the timer fires on the half millisecond, 0.5 ms late, and some 4 ms late on a machine
// whose every CPU is busy; one for less than a millisecond may fire some milliseconds late.
//
// Each of its threads runs above the machine's other work (raise_for_timing), the control's too. Where every core is
// busy with threads of their priority, none of them runs once woken until a quantum ends: neither a loop's, for its
// timer's packet or its datagram's completion on its port, nor, on Windows Server, the control's. On GitHub's runners
// (4 cores), with 8 threads spinning, unraised, the loop's 2 ms timeouts were 52 to 55 ms late at the median, the
// control's waits as late, and the busy loop's turns up to 65 ms apart (124 ms with 16 spinning); raised, each 0.53 ms
// late, and the turns under 0.1 ms apart. Unraised, what was timed was the machine's load, and how it fell: under the
// suite there the timeouts were once 68 ms late where the control was 0.56 ms; and under a loaded suite on WING-PC the
// busy loop did not go at all while they were timed, in 7 runs of 12 ("not busy meanwhile: 0 reads").
@(test)
loop_times_waits_finer_than_its_port :: proc(t: ^testing.T) {
	Busy :: struct {
		stop, failed: bool,
		went:         int,
	}
	b: Busy
	// Begun raised, as raise_for_timing raises a thread (THREAD_PRIORITY_HIGHEST): raised only once it runs, it was
	// first run 1.3 s after it was started, with 16 threads spinning on GitHub's runners, and 4 s with 40 on WING-PC.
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
			for !got {
				if nbio.tick() != nil {
					sync.atomic_store(&b.failed, true)
					return
				}
			}
			sync.atomic_add(&b.went, 1)
		}
	}, init_context = context, priority = .High)

	for begun := time.tick_now(); sync.atomic_load(&b.went) == 0 && !sync.atomic_load(&b.failed) && time.tick_since(begun) < 5 * time.Second; {
		time.sleep(time.Millisecond)
	}
	raised := raise_for_timing()
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	went := sync.atomic_load(&b.went)
	had_timer := nbio.waits_timed_finely()
	control := control_start(raised = true)
	fine := late_by(t, 2 * time.Millisecond)
	went = sync.atomic_load(&b.went) - went
	saw := control_stop(control)
	nbio.release_thread_event_loop()
	raised_restore(raised)
	sync.atomic_store(&b.stop, true)
	thread.join(other)
	thread.destroy(other)
	testing.expectf(t, !b.failed && went > 0, "the other loop was not busy meanwhile: %d reads", went)

	Coarse :: struct {
		t:      ^testing.T,
		late:   time.Duration,
		failed: bool,
		timer:  bool,
	}
	c := Coarse{t = t}
	coarse := thread.create_and_start_with_poly_data(&c, proc(c: ^Coarse) {
		nbio.timer_fallback = true
		if nbio.acquire_thread_event_loop() != nil {
			c.failed = true
			return
		}
		defer nbio.release_thread_event_loop()
		c.timer = nbio.waits_timed_finely()
		c.late = late_by(c.t, 2 * time.Millisecond)
	}, init_context = context, priority = .High)
	thread.join(coarse)
	thread.destroy(coarse)
	testing.expect(t, !c.failed)
	testing.expectf(t, had_timer && !c.timer, "a loop had a timer %v, and one without %v", had_timer, c.timer)
	testing.expectf(t, fine < saw.median + 8 * time.Millisecond, "timeouts of 2 ms fired %v late at the median by the timer, beside a busy loop, where a thread sleeping meanwhile woke %v late (%v at worst; and %v by the port alone)", fine, saw.median, saw.worst, c.late)
}

// A loop without a timer, as on a system that has none: its waits are the port's, rounded up to whole milliseconds,
// and so are what it is (a timeout of 250 µs fires a millisecond or more after it is made); thousands of timeouts each
// fire once and none early; and with nothing due it is woken by nothing.
@(test)
loop_without_a_timer_waits_by_its_port :: proc(t: ^testing.T) {
	Coarse :: struct {
		t:          ^testing.T,
		at:         net.Endpoint,
		late:       time.Duration,
		ready:      bool,
		failed:     bool,
		heard:      int,
		woke:       int,
		fired:      [500]int,
		early:      int,
		left:       int,
		timer:      bool,
	}
	c := new(Coarse)
	defer free(c)
	c.t = t
	coarse := thread.create_and_start_with_poly_data(c, proc(c: ^Coarse) {
		nbio.timer_fallback = true
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&c.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		c.timer = nbio.waits_timed_finely()
		c.late = late_by(c.t, 250 * time.Microsecond, 20)

		Due :: struct {
			c:   ^Coarse,
			i:   int,
			due: time.Time,
		}
		dues := make([]Due, len(c.fired))
		defer delete(dues)
		c.left = len(dues)
		for &d, i in dues {
			wait := time.Duration((i * 7919) % 20_000) * time.Microsecond
			d = {c, i, time.time_add(time.now(), wait)}
			nbio.timeout_poly(wait, &d, proc(_: ^nbio.Operation, d: ^Due) {
				d.c.fired[d.i] += 1
				if time.diff(d.due, time.now()) < 0 {
					d.c.early += 1
				}
				d.c.left -= 1
			})
		}
		for start := time.tick_now(); c.left > 0 && time.tick_since(start) < 5 * time.Second; {
			if nbio.tick() != nil {
				sync.atomic_store(&c.failed, true)
				return
			}
		}

		socket, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&c.failed, true)
			return
		}
		defer net.close(socket)
		c.at, _ = net.bound_endpoint(socket)
		buf: [16]byte
		nbio.recv_poly(socket, {buf[:]}, c, proc(_: ^nbio.Operation, c: ^Coarse) {sync.atomic_add(&c.heard, 1)})
		sync.atomic_store(&c.ready, true)
		for sync.atomic_load(&c.heard) == 0 {
			if nbio.tick() != nil {
				sync.atomic_store(&c.failed, true)
				return
			}
			sync.atomic_add(&c.woke, 1)
		}
	}, init_context = context)
	for !sync.atomic_load(&c.ready) && !sync.atomic_load(&c.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(200 * time.Millisecond)
	if sender, err := net.make_unbound_udp_socket(.IP4); err == nil {
		net.send_udp(sender, {1}, c.at)
		net.close(sender)
	}
	thread.join(coarse)
	thread.destroy(coarse)
	testing.expect(t, !c.failed)
	testing.expectf(t, !c.timer, "a loop made with timer_fallback has a timer")
	testing.expectf(t, c.late >= 500 * time.Microsecond, "timeouts of 250 µs fired %v late at the median, as no wait of the port's does", c.late)
	testing.expectf(t, c.left == 0 && c.early == 0, "of %d timeouts, %d never fired and %d fired early", len(c.fired), c.left, c.early)
	for n, i in c.fired {
		if !testing.expectf(t, n == 1, "timeout %d fired %d times", i, n) {
			break
		}
	}
	testing.expectf(t, c.woke == 1, "a loop with nothing due woke %d times in 200 ms for one datagram", c.woke)
}

// A loop woken by APCs, as upstream's was, and as one is where the system cannot give it the event it is woken by
// (nbio.wake_fallback; nbio/PATCHES.md, "A wake from another thread, late where every core is busy"): another thread
// says something and wakes it, again and again, as the loop's thread looks for it and ticks until it is said, and no
// wake is lost, the one sent before the loop sleeps neither. A guard counts each time the loop sleeps on what was said
// for 100 ms as a lost wake, and wakes it.
//
// The loop's thread and the one that says and wakes run above the machine's other work, from their making (see
// raise_for_timing): a thread woken by an APC is given no boost, and on GitHub's runners, busy with the rest of the
// suite, the guard counted 6 of 2,000 such wakes, late, as lost, as it did upstream's (nbio/PATCHES.md). So too one that
// said something and was put off, a quantum on Windows Server, before it woke the loop.
@(test)
loop_woken_by_apcs_loses_no_wake :: proc(t: ^testing.T) {
	N :: 2_000
	Said :: struct {
		loop:                ^nbio.Event_Loop,
		ready, by_apc:       bool,
		said:                bool, // said, and not yet seen
		seen, lost:          int,
		done, failed, ended: bool,
	}
	s: Said
	looker := thread.create_and_start_with_poly_data(&s, proc(s: ^Said) {
		defer sync.atomic_store(&s.ended, true)
		nbio.wake_fallback = true
		defer nbio.wake_fallback = false
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&s.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		s.by_apc = nbio.wakes_by_apc()
		s.loop = nbio.current_thread_event_loop()
		sync.atomic_store(&s.ready, true)
		start := time.tick_now()
		for i in 0 ..< N {
			for !sync.atomic_exchange(&s.said, false) {
				if nbio.tick() != nil || time.tick_since(start) > 60 * time.Second {
					sync.atomic_store(&s.failed, true)
					return
				}
			}
			sync.atomic_store(&s.seen, i + 1)
		}
	}, init_context = context, priority = .High)
	raised := raise_for_timing()
	defer raised_restore(raised)
	for !sync.atomic_load(&s.ready) && !sync.atomic_load(&s.ended) {
		time.sleep(time.Millisecond)
	}
	guard := thread.create_and_start_with_poly_data(&s, proc(s: ^Said) {
		last, since := sync.atomic_load(&s.seen), time.tick_now()
		for !sync.atomic_load(&s.done) {
			time.sleep(10 * time.Millisecond)
			if seen := sync.atomic_load(&s.seen); seen != last {
				last, since = seen, time.tick_now()
			} else if sync.atomic_load(&s.said) && time.tick_since(since) >= 100 * time.Millisecond {
				sync.atomic_add(&s.lost, 1)
				nbio.wake_up(s.loop)
				since = time.tick_now()
			}
		}
	}, init_context = context)
	if sync.atomic_load(&s.ready) {
		for i in 0 ..< N {
			for sync.atomic_load(&s.seen) < i && !sync.atomic_load(&s.ended) {}
			if sync.atomic_load(&s.ended) {
				break
			}
			sync.atomic_store(&s.said, true)
			nbio.wake_up(s.loop)
		}
	}
	thread.join(looker)
	thread.destroy(looker)
	sync.atomic_store(&s.done, true)
	thread.join(guard)
	thread.destroy(guard)
	testing.expect(t, s.by_apc, "a loop made with wake_fallback is not woken by APCs")
	testing.expectf(t, !s.failed && s.seen == N, "the loop saw %d of %d said", s.seen, N)
	testing.expectf(t, s.lost == 0, "%d of %d wakes were lost, each until another came 100 ms on", s.lost, N)
}
