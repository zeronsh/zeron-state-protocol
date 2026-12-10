#+build windows
package host

import "core:log"
import "core:net"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../tests/asleep"
import "pkg:github.com/zeronsh/odinlibs/nbio"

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

@(test)
loop_times_waits_finer_than_its_port :: proc(t: ^testing.T) {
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

@(test)
loop_woken_by_apcs_loses_no_wake :: proc(t: ^testing.T) {
	N :: 2_000
	Said :: struct {
		loop:                ^nbio.Event_Loop,
		loop_thread:         asleep.Thread_Of,
		ready, by_apc:       bool,
		said:                bool,
		sent:                int,
		sent_at:             i64,
		ticking:             bool,
		seen, lost:          int,
		late, unsaid:        int,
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
		s.loop_thread = asleep.this_thread()
		sync.atomic_store(&s.ready, true)
		start := time.tick_now()
		for i in 0 ..< N {
			for !sync.atomic_exchange(&s.said, false) {
				sync.atomic_store(&s.ticking, true)
				err := nbio.tick()
				sync.atomic_store(&s.ticking, false)
				if err != nil || time.tick_since(start) > 60 * time.Second {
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
		asleep.look_first()
		last, since, late := sync.atomic_load(&s.seen), time.tick_now(), false
		for !sync.atomic_load(&s.done) {
			time.sleep(10 * time.Millisecond)
			seen := sync.atomic_load(&s.seen)
			if seen != last {
				last, since, late = seen, time.tick_now(), false
				continue
			}
			if !sync.atomic_load(&s.said) || time.tick_since(since) < 100 * time.Millisecond {
				continue
			}
			sent := sync.atomic_load(&s.sent) > seen
			sent_ago := time.tick_since(time.Tick{sync.atomic_load(&s.sent_at)})
			ticking := sync.atomic_load(&s.ticking)
			is_asleep, said := asleep.thread_asleep(s.loop_thread)
			if sync.atomic_load(&s.seen) != seen {
				continue
			}
			switch {
			case !said:
				sync.atomic_add(&s.unsaid, 1)
			case sent && sent_ago >= 100 * time.Millisecond && ticking && is_asleep:
				sync.atomic_add(&s.lost, 1)
			case:
				if !late {
					sync.atomic_add(&s.late, 1)
					late = true
				}
				continue
			}
			nbio.wake_up(s.loop)
			since = time.tick_now()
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
			sync.atomic_store(&s.sent_at, time.tick_now()._nsec)
			sync.atomic_store(&s.sent, i + 1)
		}
	}
	thread.join(looker)
	thread.destroy(looker)
	sync.atomic_store(&s.done, true)
	thread.join(guard)
	thread.destroy(guard)
	testing.expect(t, s.by_apc, "a loop made with wake_fallback is not woken by APCs")
	testing.expectf(t, !s.failed && s.seen == N, "the loop saw %d of %d said", s.seen, N)
	testing.expectf(t, s.lost == 0, "%d of %d wakes were lost: the loop's thread asleep in its tick 100 ms after the wake was sent, until another came", s.lost, N)
	testing.expectf(t, s.unsaid == 0, "%d times the system would not say whether the loop's thread was asleep", s.unsaid)
	if s.late > 0 {
		log.infof("%d of %d rounds were unseen for 100 ms, and not lost: the loop's thread woken, and waiting for a core, or the wake not yet sent", s.late, N)
	}
}
