package host

import "core:math/rand"
import "core:net"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../third_party/nbio"

// What an event loop's waits for a time give: each ends when its time is up, not some milliseconds after, and a loop
// with nothing due is woken by nothing. On Windows a wait was the completion port's, in whole milliseconds, which ends
// on the system's clock interrupt, every 15.6 ms: a timeout of 5 ms fired some 15 ms after it was made, and so did each
// of ZSP's own timers (an acknowledgement's delay, a probe). Each loop there now has a high-resolution timer for it
// (third_party/nbio/README.md).

// How late at the median timeouts may fire here. On Windows a loop now has a timer of its own, which fires on the half
// millisecond, and the bound is to hold on a busy machine too; it was some 8 ms, half the clock's tick. macOS coalesces
// the timers of a loop's kqueue with others' as it likes (measured on CI's runners: 8 to 15 ms late): elsewhere than
// Windows the bound is only that a tick that waited for a timeout returned with it, rather than waiting on for more.
@(private = "file")
LATE_BY_MEDIAN :: 4 * time.Millisecond when ODIN_OS == .Windows else 50 * time.Millisecond

// The median of how late each fired, in a test's own terms.
@(private = "file")
median :: proc(late: []time.Duration) -> time.Duration {
	sorted := slice.clone(late, context.temp_allocator)
	slice.sort(sorted)
	return sorted[len(sorted) / 2]
}

// Thousands of timeouts at once (hundreds on Linux, see N), of times from none to 40 ms: each fires once, none before
// its time, and the median of how late they fire is within LATE_BY_MEDIAN.
@(test)
loop_fires_thousands_of_timeouts_on_time :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	// As many as fit at once in io_uring's ring on Linux, which this suite makes small (ODIN_NBIO_QUEUE_SIZE): what
	// does not fit waits for the next tick, warned of, one by one, which is what that would measure.
	N :: 2000 when ODIN_OS != .Linux else min(2000, RING * 3 / 4)
	RING :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
	Timer :: struct {
		due:   time.Time, // as the loop has it: from its now
		fired: time.Time,
		times: int,
	}
	State :: struct {
		timers: [N]Timer,
		order:  [dynamic]int,
	}
	s := new(State)
	defer free(s)
	defer delete(s.order)
	r := rand.create(t.seed)
	gen := rand.default_random_generator(&r)
	start := time.tick_now()
	for i in 0 ..< N {
		d := time.Duration(rand.int_max(40_000, gen)) * time.Microsecond
		s.timers[i].due = time.time_add(nbio.now(), d)
		nbio.timeout_poly2(d, s, i, proc(_: ^nbio.Operation, s: ^State, i: int) {
			s.timers[i].fired = time.now()
			s.timers[i].times += 1
			append(&s.order, i)
		})
	}
	for len(s.order) < N && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick() == nil)
	}
	late := make([]time.Duration, N, context.temp_allocator)
	early := 0
	for &timer, i in s.timers {
		testing.expectf(t, timer.times == 1, "timeout %d fired %d times", i, timer.times)
		late[i] = time.diff(timer.due, timer.fired)
		if late[i] < 0 {
			early += 1
		}
	}
	testing.expectf(t, early == 0, "%d of %d timeouts fired before their time", early, N)
	testing.expectf(t, median(late) < LATE_BY_MEDIAN, "timeouts fired %v late, at the median", median(late))
}

// A loop whose timeout was removed, with nothing else due, waits for what it waits for and for nothing else: what timed
// the removed timeout is let go of with it, and does not wake the loop at the time the timeout was to fire.
@(test)
loop_with_nothing_due_is_woken_by_nothing :: proc(t: ^testing.T) {
	Waiter :: struct {
		at:                     net.Endpoint,
		ready, failed, removed: bool,
		heard, fired, woke:     int,
	}
	w: Waiter
	waiter := thread.create_and_start_with_poly_data(&w, proc(w: ^Waiter) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&w.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		socket, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&w.failed, true)
			return
		}
		defer net.close(socket)
		w.at, _ = net.bound_endpoint(socket)
		buf: [16]byte
		heard :: proc(_: ^nbio.Operation, w: ^Waiter) {sync.atomic_add(&w.heard, 1)}
		nbio.recv_poly(socket, {buf[:]}, w, heard)
		// A timeout of 100 ms, waited for, as the first datagram ends the wait.
		later := nbio.timeout_poly(100 * time.Millisecond, w, proc(_: ^nbio.Operation, w: ^Waiter) {sync.atomic_add(&w.fired, 1)})
		sync.atomic_store(&w.ready, true)
		for sync.atomic_load(&w.heard) == 0 {
			if nbio.tick() != nil {
				sync.atomic_store(&w.failed, true)
				return
			}
		}
		nbio.remove(later)
		nbio.recv_poly(socket, {buf[:]}, w, heard)
		// The removal done with, where it takes the system's word that it is (on macOS, a wakeup of its own, at once).
		for start := time.tick_now(); nbio.num_waiting() > 1 && time.tick_since(start) < time.Second; {
			_ = nbio.tick()
		}
		sync.atomic_store(&w.removed, true)
		// Nothing due: each tick waits until the second datagram, 300 ms on.
		for sync.atomic_load(&w.heard) == 1 {
			if nbio.tick() != nil {
				sync.atomic_store(&w.failed, true)
				return
			}
			sync.atomic_add(&w.woke, 1)
		}
	}, init_context = context)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	testing.expect(t, serr == nil)
	defer net.close(sender)
	for !sync.atomic_load(&w.ready) && !sync.atomic_load(&w.failed) {
		time.sleep(time.Millisecond)
	}
	net.send_udp(sender, {1}, w.at)
	for !sync.atomic_load(&w.removed) && !sync.atomic_load(&w.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(300 * time.Millisecond)
	net.send_udp(sender, {2}, w.at)
	thread.join(waiter)
	thread.destroy(waiter)
	testing.expect(t, !w.failed)
	testing.expectf(t, w.fired == 0, "the removed timeout fired")
	testing.expectf(t, w.woke == 1, "a loop with nothing due woke %d times in 300 ms for one datagram", w.woke)
}

// A loop waiting for a timeout a second away is given one of 5 ms, by what it was waiting for: it fires on time, not
// with the first, nor on the next tick of the system's clock (on Windows some 8 to 10 ms late), and the tick it fires
// in returns.
@(test)
loop_keeps_a_deadline_made_sooner :: proc(t: ^testing.T) {
	Owner :: struct {
		at:            net.Endpoint,
		ready, failed: bool,
		heard:         int,
		due:           time.Time,
		fired:         bool,
		far:           ^nbio.Operation, // nil once it fires
		late:          [20]time.Duration, // of the tick that fired it returning
	}
	o: Owner
	owner := thread.create_and_start_with_poly_data(&o, proc(o: ^Owner) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		socket, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		defer net.close(socket)
		o.at, _ = net.bound_endpoint(socket)
		defer if o.far != nil {
			nbio.remove(o.far)
			_ = nbio.tick(0)
		}
		sync.atomic_store(&o.ready, true)
		buf: [16]byte
		for &late in o.late {
			if o.far == nil {
				o.far = nbio.timeout_poly(time.Second, o, proc(_: ^nbio.Operation, o: ^Owner) {o.far = nil})
			}
			// Each datagram, once the loop waits for its far timeout again, makes one of 5 ms.
			o.fired = false
			nbio.recv_poly2(socket, {buf[:]}, o, &buf, proc(_: ^nbio.Operation, o: ^Owner, _: ^[16]byte) {
				o.due = time.time_add(nbio.now(), 5 * time.Millisecond)
				nbio.timeout_poly(5 * time.Millisecond, o, proc(_: ^nbio.Operation, o: ^Owner) {o.fired = true})
				sync.atomic_add(&o.heard, 1)
			})
			for !o.fired {
				if nbio.tick() != nil {
					sync.atomic_store(&o.failed, true)
					return
				}
			}
			late = time.diff(o.due, time.now())
		}
	}, init_context = context)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	testing.expect(t, serr == nil)
	defer net.close(sender)
	for !sync.atomic_load(&o.ready) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	for i in 0 ..< len(o.late) {
		time.sleep(20 * time.Millisecond) // the owner waiting again for its far timeout
		net.send_udp(sender, {byte(i)}, o.at)
		for sync.atomic_load(&o.heard) == i && !sync.atomic_load(&o.failed) {
			time.sleep(time.Millisecond)
		}
	}
	thread.join(owner)
	thread.destroy(owner)
	testing.expect(t, !o.failed)
	testing.expectf(t, median(o.late[:]) < LATE_BY_MEDIAN + time.Millisecond, "a timeout of 5 ms, made sooner than the loop's second, was fired by a tick that returned %v late at the median (%v)", median(o.late[:]), o.late)
}

// Timeouts that remove others, and make others, as they fire, and are made again at once: each removed fires never,
// each other once and not before its time, and the loop goes on to the end, losing no wakeup.
@(test)
loop_timeouts_removed_and_made_as_others_fire :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	N :: 400
	Slot :: struct {
		op:      ^nbio.Operation,
		due:     time.Time, // as the loop has it: from its now
		removed: bool,
		times:   int,
		early:   bool,
	}
	State :: struct {
		slots:   [N]Slot,
		gen:     rand.Generator,
		made:    int,
		pending: int,
	}
	s := new(State)
	defer free(s)
	r := rand.create(t.seed)
	s.gen = rand.default_random_generator(&r)
	make_one :: proc(s: ^State) {
		if s.made == N {
			return
		}
		i := s.made
		s.made += 1
		s.pending += 1
		d := time.Duration(rand.int_max(3000, s.gen)) * time.Microsecond
		s.slots[i].due = time.time_add(nbio.now(), d)
		s.slots[i].op = nbio.timeout_poly2(d, s, i, proc(_: ^nbio.Operation, s: ^State, i: int) {
			slot := &s.slots[i]
			slot.times += 1
			slot.early = time.diff(slot.due, time.now()) < 0
			s.pending -= 1
			// Remove another still pending, at random, and make two more.
			j := rand.int_max(s.made, s.gen)
			if other := &s.slots[j]; j != i && !other.removed && other.times == 0 {
				nbio.remove(other.op)
				other.removed = true
				s.pending -= 1
			}
			make_one(s)
			make_one(s)
		})
	}
	for _ in 0 ..< 8 {
		make_one(s)
	}
	start := time.tick_now()
	for s.pending > 0 && time.tick_since(start) < 10 * time.Second {
		testing.expect(t, nbio.tick() == nil)
	}
	testing.expectf(t, s.pending == 0, "%d timeouts never fired", s.pending)
	for slot, i in s.slots[:s.made] {
		if slot.removed {
			testing.expectf(t, slot.times == 0, "removed timeout %d fired", i)
		} else {
			testing.expectf(t, slot.times == 1 && !slot.early, "timeout %d fired %d times, early %v", i, slot.times, slot.early)
		}
	}
}

// A tick that waits for a timeout fires it, and returns: a caller ticking until it has fired ticks once. On Windows the
// tick the wait ended returned without it, and the next fired it and then waited again, for whatever came next.
@(test)
loop_fires_a_timeout_in_the_tick_that_waits_for_it :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4) // a read that never ends, so that each tick has something to wait for
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	buf: [16]byte
	read := nbio.recv_poly(socket, {buf[:]}, &buf, proc(_: ^nbio.Operation, _: ^[16]byte) {})
	defer nbio.remove(read)
	limit := nbio.timeout(time.Second, proc(_: ^nbio.Operation) {}) // what ends the wait that went on without it
	defer nbio.remove(limit)
	for _ in 0 ..< 5 {
		fired := false
		nbio.timeout_poly(5 * time.Millisecond, &fired, proc(_: ^nbio.Operation, fired: ^bool) {fired^ = true})
		ticks := 0
		start := time.tick_now()
		for !fired && ticks < 3 {
			testing.expect(t, nbio.tick() == nil)
			ticks += 1
		}
		took := time.tick_since(start)
		if !testing.expectf(t, fired && ticks == 1 && took < 500 * time.Millisecond, "a timeout of 5 ms fired %v after %d ticks, in %v", fired, ticks, took) {
			return
		}
	}
}

// A loop that has had a timeout waited for, and then nothing at all under way, is woken by nothing of it later: what
// timed the timeout is let go of once nothing is under way, not left to fire into the loop's next wait.
@(test)
loop_left_with_nothing_is_woken_by_nothing_later :: proc(t: ^testing.T) {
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
	buf: [16]byte
	heard := 0
	count :: proc(_: ^nbio.Operation, heard: ^int) {heard^ += 1}
	// A timeout of 50 ms, waited for until a datagram ends the wait; then both removed: nothing under way.
	later := nbio.timeout(50 * time.Millisecond, proc(_: ^nbio.Operation) {})
	read := nbio.recv_poly(socket, {buf[:]}, &heard, count)
	net.send_udp(sender, {1}, at)
	for heard == 0 {
		testing.expect(t, nbio.tick() == nil)
	}
	nbio.remove(later)
	_ = read
	// The removal done with, where it takes the system's word that it is (on macOS, a wakeup of its own, at once).
	for start := time.tick_now(); nbio.num_waiting() > 0 && time.tick_since(start) < time.Second; {
		_ = nbio.tick()
	}
	testing.expect(t, nbio.tick(0) == nil)
	testing.expect(t, nbio.num_waiting() == 0)
	// Past when the timeout was to fire, a read, waited for: the datagram 100 ms on ends the one wait.
	time.sleep(60 * time.Millisecond)
	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	Later :: struct {
		sender: net.UDP_Socket,
		at:     net.Endpoint,
	}
	l := Later{sender, at}
	poke := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(100 * time.Millisecond)
		net.send_udp(l.sender, {2}, l.at)
	})
	woke := 0
	for heard == 1 {
		testing.expect(t, nbio.tick() == nil)
		woke += 1
	}
	thread.join(poke)
	thread.destroy(poke)
	testing.expectf(t, woke == 1, "a loop woke %d times for one datagram, after a timeout it no longer had", woke)
}
