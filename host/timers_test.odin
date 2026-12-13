package host

import "core:log"
import "core:math/rand"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../tests/asleep"
import "../tests/testlog"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private = "file")
LATE_BY_MEDIAN :: 4 * time.Millisecond

@(private = "file")
median :: proc(late: []time.Duration) -> time.Duration {
	sorted := slice.clone(late, context.temp_allocator)
	slice.sort(sorted)
	return sorted[len(sorted) / 2]
}

@(test)
loop_fires_thousands_of_timeouts_on_time :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	N :: 2000
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	Timer :: struct {
		due:   time.Time,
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
	Tick :: struct {
		began, ended:          time.Time,
		waited_by, waited_end: time.Duration,
		ran_by, ran_end:       time.Duration,
	}
	watch: asleep.Watch
	when ODIN_OS != .Linux {
		asleep.watch_begin(&watch)
	}
	defer asleep.watch_destroy(&watch)
	raised := raise_for_timing()
	defer raised_restore(raised)
	loop := asleep.this_thread()
	ticks := make([dynamic]Tick, 0, 8192, context.temp_allocator)
	counted := true
	control := control_start(raised = true)
	start := time.tick_now()
	making := time.now()
	for i in 0 ..< N {
		d := time.Duration(rand.int_max(40_000, gen)) * time.Microsecond
		s.timers[i].due = time.time_add(time.now(), d)
		nbio.timeout_poly2(d, s, i, proc(_: ^nbio.Operation, s: ^State, i: int) {
			s.timers[i].fired = time.now()
			s.timers[i].times += 1
			append(&s.order, i)
		})
	}
	for len(s.order) < N && time.tick_since(start) < 5 * time.Second {
		before, said := asleep.waited_for_a_core(loop)
		ran_by := thread_cpu()
		began := time.now()
		testing.expect(t, nbio.tick() == nil)
		ended := time.now()
		ran_end := thread_cpu()
		after, said_after := asleep.waited_for_a_core(loop)
		counted &&= said && said_after
		append(&ticks, Tick{began, ended, before if counted else 0, after if counted else 0, ran_by, ran_end})
	}
	own, longest := time.Duration(0), time.Duration(0)
	if len(ticks) > 0 {
		own = time.diff(making, ticks[0].began)
		longest = own
	}
	for i in 1 ..< len(ticks) {
		between := time.diff(ticks[i - 1].ended, ticks[i].began)
		own += between
		longest = max(longest, between)
	}
	asleep.watch_end(&watch)
	late := make([]time.Duration, N, context.temp_allocator)
	unexplained := make([]time.Duration, N, context.temp_allocator)
	found_asleep, found_awake, found_running, unlooked := 0, 0, 0, 0
	early := 0
	for &timer, i in s.timers {
		testing.expectf(t, timer.times == 1, "timeout %d fired %d times", i, timer.times)
		late[i] = time.diff(timer.due, timer.fired)
		if late[i] < 0 {
			early += 1
			continue
		}
		next := 0
		for next < len(ticks) - 1 && time.diff(timer.due, ticks[next].ended) <= 0 {
			next += 1
		}
		fired_in := next
		for fired_in < len(ticks) - 1 && time.diff(timer.fired, ticks[fired_in].ended) < 0 {
			fired_in += 1
		}
		chance := time.Time{max(timer.due._nsec, ticks[next].began._nsec)}
		from_chance := max(time.diff(chance, timer.fired), 0)
		if counted {
			waited := ticks[fired_in].waited_end - ticks[next].waited_by
			unexplained[i] = max(from_chance - waited, 0)
			continue
		}
		seen := asleep.seen_within(&watch, chance, timer.fired)
		counts := from_chance >= LATE_BY_MEDIAN
		switch {
		case seen.asleep > 0:
			unexplained[i] = from_chance
			found_asleep += int(counts)
		case !asleep.ASKS:
			unexplained[i] = from_chance
		case asleep.RUNNING_SAYS && seen.looks == 0:
			unexplained[i] = max(from_chance - asleep.held_within(&watch, chance, timer.fired), 0)
			unlooked += int(counts)
		case asleep.RUNNING_SAYS:
			unexplained[i] = from_chance * time.Duration(seen.running) / time.Duration(seen.looks)
			found_awake += int(counts)
			found_running += int(counts && seen.running > 0)
		case:
			unexplained[i] = min(from_chance, ticks[fired_in].ran_end - ticks[next].ran_by)
			found_awake += int(counts && seen.looks > 0)
			unlooked += int(counts && seen.looks == 0)
		}
	}
	testing.expectf(t, early == 0, "%d of %d timeouts fired before their time", early, N)
	saw := control_stop(control)
	testing.expectf(t, median(unexplained) < saw.median + LATE_BY_MEDIAN, "timeouts fired %v late, at the median, %v of it from the loop's next tick on and not waiting for a core, where a thread sleeping meanwhile woke %v late (%v at worst); the loop was put off for others %v in all, and out of its ticks, in the test's own work, %v in all, %v at most; of those %v or more late from the loop's next tick on, %d with its thread found asleep in it, %d found only awake (%d of them on a core), %d not looked at (%d looks, %d unsaid, the slowest %v)", median(late), median(unexplained), saw.median, saw.worst, saw.queued, own, longest, LATE_BY_MEDIAN, found_asleep, found_awake, found_running, unlooked, len(watch.looks), watch.unsaid, watch.slowest)
	said := testlog.kept(&heard)
	testing.expectf(t, strings.count(said, "the ring is full") <= 1, "the loop said the ring was full %d times", strings.count(said, "the ring is full"))
}

@(test)
loop_with_nothing_due_is_woken_by_nothing :: proc(t: ^testing.T) {
	Waiter :: struct {
		at:                     net.Endpoint,
		ready, failed, removed: bool,
		heard, fired, woke:     int,
		outlived:               bool,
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
		later := nbio.timeout_poly(100 * time.Millisecond, w, proc(_: ^nbio.Operation, w: ^Waiter) {sync.atomic_add(&w.fired, 1)})
		sync.atomic_store(&w.ready, true)
		for sync.atomic_load(&w.heard) == 0 {
			if nbio.tick() != nil {
				sync.atomic_store(&w.failed, true)
				return
			}
		}
		if sync.atomic_load(&w.fired) == 0 {
			nbio.remove(later)
		} else {
			w.outlived = true
		}
		nbio.recv_poly(socket, {buf[:]}, w, heard)
		for start := time.tick_now(); nbio.num_waiting() > 1 && time.tick_since(start) < time.Second; {
			_ = nbio.tick()
		}
		sync.atomic_store(&w.removed, true)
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
	if w.outlived {
		log.info("the timeout of 100 ms fired before it could be removed, its thread put off that long: what a removal lets go of is not tested this run")
	} else {
		testing.expectf(t, w.fired == 0, "the removed timeout fired")
	}
	testing.expectf(t, w.woke == 1, "a loop with nothing due woke %d times in 300 ms for one datagram", w.woke)
}

@(test)
loop_keeps_a_deadline_made_sooner :: proc(t: ^testing.T) {
	Owner :: struct {
		at:            net.Endpoint,
		ready, failed: bool,
		heard:         int,
		due:           time.Time,
		fired:         bool,
		far:           ^nbio.Operation,
		late:          [20]time.Duration,
		unexplained:   [20]time.Duration,
		lk:            asleep.Looks,
	}
	o: Owner
	defer asleep.looks_end(&o.lk)
	owner := thread.create_and_start_with_poly_data(&o, proc(o: ^Owner) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		asleep.looks_begin(&o.lk)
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
		for &late, i in o.late {
			if o.far == nil {
				o.far = nbio.timeout_poly(time.Second, o, proc(_: ^nbio.Operation, o: ^Owner) {o.far = nil})
			}
			o.fired = false
			nbio.recv_poly2(socket, {buf[:]}, o, &buf, proc(_: ^nbio.Operation, o: ^Owner, _: ^[16]byte) {
				asleep.awaiting(&o.lk, after = 5 * time.Millisecond)
				o.due = time.time_add(time.now(), 5 * time.Millisecond)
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
			o.unexplained[i] = asleep.unexplained(asleep.awaited(&o.lk), 5 * time.Millisecond)
		}
	}, init_context = context)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	testing.expect(t, serr == nil)
	defer net.close(sender)
	for !sync.atomic_load(&o.ready) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	control := control_start()
	for i in 0 ..< len(o.late) {
		time.sleep(20 * time.Millisecond)
		net.send_udp(sender, {byte(i)}, o.at)
		for sync.atomic_load(&o.heard) == i && !sync.atomic_load(&o.failed) {
			time.sleep(time.Millisecond)
		}
	}
	thread.join(owner)
	thread.destroy(owner)
	testing.expect(t, !o.failed)
	saw := control_stop(control)
	testing.expectf(t, median(o.unexplained[:]) < saw.median + LATE_BY_MEDIAN + time.Millisecond, "a timeout of 5 ms, made sooner than the loop's second, was fired by a tick that returned %v late at the median (%v), %v of it at the median not spent waiting for a core (%v), where a thread sleeping meanwhile woke %v late (%v at worst)", median(o.late[:]), o.late, median(o.unexplained[:]), o.unexplained, saw.median, saw.worst)
}

@(test)
loop_timeouts_removed_and_made_as_others_fire :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	N :: 400
	Slot :: struct {
		op:      ^nbio.Operation,
		due:     time.Time,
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
		s.slots[i].due = time.time_add(time.now(), d)
		s.slots[i].op = nbio.timeout_poly2(d, s, i, proc(_: ^nbio.Operation, s: ^State, i: int) {
			slot := &s.slots[i]
			slot.times += 1
			slot.early = time.diff(slot.due, time.now()) < 0
			s.pending -= 1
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

@(test)
loop_fires_a_timeout_in_the_tick_that_waits_for_it :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	buf: [16]byte
	read: ^nbio.Operation
	read = nbio.recv_poly(socket, {buf[:]}, &read, forget)
	defer nbio.remove(read)
	limit := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {})
	defer nbio.remove(limit)
	for _ in 0 ..< 5 {
		fired := false
		nbio.timeout_poly(5 * time.Millisecond, &fired, proc(_: ^nbio.Operation, fired: ^bool) {fired^ = true})
		ticks := 0
		control := control_start()
		start := time.tick_now()
		for !fired && ticks < 3 {
			testing.expect(t, nbio.tick() == nil)
			ticks += 1
		}
		took := time.tick_since(start)
		saw := control_stop(control)
		if !testing.expectf(t, fired && ticks == 1 && took < saw.worst + saw.queued + 500 * time.Millisecond, "a timeout of 5 ms fired %v after %d ticks, in %v, where a thread sleeping meanwhile woke %v late at worst", fired, ticks, took, saw.worst) {
			return
		}
	}
}

@(test)
loop_waits_not_once_it_has_called_back :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	buf: [16]byte
	read: ^nbio.Operation
	read = nbio.recv_poly(socket, {buf[:]}, &read, forget)
	defer nbio.remove(read)
	count :: proc(_: ^nbio.Operation, called: ^int) {called^ += 1}
	LET :: 10 * time.Second
	called := 0
	nbio.timeout_poly(0, &called, count)
	start := time.tick_now()
	testing.expect(t, nbio.tick(LET) == nil)
	took := time.tick_since(start)
	testing.expectf(t, called == 1 && took < LET / 2, "a timeout of nothing called back %d times, by a tick that took %v", called, took)
	nbio.timeout_poly(time.Millisecond, &called, count)
	time.sleep(20 * time.Millisecond)
	start = time.tick_now()
	testing.expect(t, nbio.tick(LET) == nil)
	took = time.tick_since(start)
	testing.expectf(t, called == 2 && took < LET / 2, "a timeout due as the tick began called back %d times, by a tick that took %v", called - 1, took)
}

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
	fired := false
	later := nbio.timeout_poly(50 * time.Millisecond, &fired, proc(_: ^nbio.Operation, fired: ^bool) {fired^ = true})
	read := nbio.recv_poly(socket, {buf[:]}, &heard, count)
	net.send_udp(sender, {1}, at)
	for heard == 0 {
		testing.expect(t, nbio.tick() == nil)
	}
	if !fired {
		nbio.remove(later)
	} else {
		log.info("the timeout of 50 ms fired before it could be removed, its thread put off that long: what a removal lets go of is not tested this run")
	}
	_ = read
	for start := time.tick_now(); nbio.num_waiting() > 0 && time.tick_since(start) < time.Second; {
		_ = nbio.tick()
	}
	testing.expect(t, nbio.tick(0) == nil)
	testing.expect(t, nbio.num_waiting() == 0)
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

@(test)
loop_times_a_timeout_asked_for_from_another_thread_from_then :: proc(t: ^testing.T) {
	Owner :: struct {
		loop:                   ^nbio.Event_Loop,
		ready, between, failed: bool,
		fired:                  i64,
		lk:                     asleep.Looks,
		late:                   asleep.Had,
	}
	DUE :: 200 * time.Millisecond
	o := new(Owner)
	defer free(o)
	owner := thread.create_and_start_with_poly_data(o, proc(o: ^Owner) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		o.loop = nbio.current_thread_event_loop()
		asleep.looks_begin(&o.lk)
		defer asleep.looks_end(&o.lk)
		far := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {})
		defer nbio.remove(far)
		sync.atomic_store(&o.ready, true)
		if nbio.tick() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		sync.atomic_store(&o.between, true)
		time.sleep(100 * time.Millisecond)
		for start := time.tick_now(); sync.atomic_load(&o.fired) == 0 && time.tick_since(start) < 5 * time.Second; {
			if nbio.tick() != nil {
				sync.atomic_store(&o.failed, true)
				return
			}
		}
		_ = nbio.tick(0)
	}, init_context = context)
	for !sync.atomic_load(&o.ready) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(5 * time.Millisecond)
	nbio.wake_up(o.loop)
	for !sync.atomic_load(&o.between) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(30 * time.Millisecond)
	asleep.awaiting(&o.lk, after = DUE + LATE_BY_MEDIAN)
	asked := time.now()
	nbio.timeout_poly(DUE, o, proc(_: ^nbio.Operation, o: ^Owner) {
		o.late = asleep.awaited(&o.lk)
		sync.atomic_store(&o.fired, time.now()._nsec)
	}, l = o.loop)
	thread.join(owner)
	thread.destroy(owner)
	testing.expect(t, !o.failed)
	took := time.diff(asked, time.Time{sync.atomic_load(&o.fired)})
	testing.expectf(t, o.fired != 0 && took >= DUE, "a timeout of %v asked for from another thread fired %v after it was asked for", DUE, took)
	if in_time, late := asleep.within(o.late, DUE + 50 * time.Millisecond, "a timeout of 200 ms asked for from another thread fired"); o.fired != 0 && !in_time {
		testing.expect(t, in_time, late)
	}
}

@(test)
loop_holds_no_timeout_for_want_of_room_in_the_ring :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	filling, ferr := nbio.create_udp_socket(.IP4)
	socket, err := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, ferr == nil && err == nil && net.bind(filling, {net.IP4_Loopback, 0}) == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(filling)
	defer net.close(socket)
	FAR :: 10 * time.Second
	Fired :: struct {
		far, near, timed_out, far_before_near: int,
	}
	f: Fired
	far: ^nbio.Operation
	far = nbio.timeout_poly2(FAR, &f, &far, proc(_: ^nbio.Operation, f: ^Fired, far: ^^nbio.Operation) {
		f.far += 1
		far^ = nil
	})
	room := make([]^nbio.Operation, 1 << 16, context.temp_allocator)
	made := 0
	fbuf: [1]byte
	for ; LOOP_HOLDS_BACK && !loop_held_back() && made < len(room); made += 1 {
		room[made] = nbio.recv_poly(filling, {fbuf[:]}, &room[made], forget, timeout = FILLING_TIMEOUT)
	}
	full := room[:made]
	testing.expectf(t, !LOOP_HOLDS_BACK || loop_held_back(), "%d reads made, and none held back", made)
	NEAR :: 100
	near: [NEAR]^nbio.Operation
	buf: [1]byte
	for &n in near {
		n = nbio.recv_poly2(socket, {buf[:]}, &f, &n, proc(op: ^nbio.Operation, f: ^Fired, n: ^^nbio.Operation) {
			n^ = nil
			f.near += 1
			f.timed_out += int(op.recv.err == nbio.UDP_Recv_Error.Timeout)
			f.far_before_near = max(f.far_before_near, f.far)
		}, timeout = 10 * time.Millisecond)
	}
	for start := time.tick_now(); f.near < NEAR && time.tick_since(start) < 3 * FAR; {
		testing.expect(t, nbio.tick(3 * FAR) == nil)
	}
	said := testlog.kept(&heard)
	for op in near {
		if op != nil {
			nbio.remove(op)
		}
	}
	for op in full {
		if op != nil {
			nbio.remove(op)
		}
	}
	if far != nil {
		nbio.remove(far)
	}
	testing.expectf(t, f.near == NEAR && f.timed_out == NEAR, "of %d reads of 10 ms, made with the loop's room full (%d reads), %d ended, %d timed out", NEAR, len(full), f.near, f.timed_out)
	testing.expectf(t, f.far_before_near == 0, "%d reads of 10 ms, made with the loop's room full, timed out only after a timeout of %v: held for want of room until something else came", NEAR, FAR)
	testing.expectf(t, strings.count(said, "the ring is full") <= 1, "the loop said the ring was full %d times", strings.count(said, "the ring is full"))
}

@(test)
loop_is_woken_by_no_timer_of_a_wait_it_woke_from_sooner :: proc(t: ^testing.T) {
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

	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	net.send_udp(sender, {1}, at)
	for heard < 1 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	time.sleep(10 * time.Millisecond)

	read := nbio.recv_poly(socket, {buf[:]}, &heard, count)
	start := time.tick_now()
	testing.expect(t, nbio.tick(100 * time.Millisecond) == nil)
	took := time.tick_since(start)
	testing.expectf(t, took >= 95 * time.Millisecond, "a wait of 100 ms, after one of 5 ms woken from sooner, ended after %v", took)

	net.send_udp(sender, {2}, at)
	for heard < 2 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	_ = read
	testing.expect(t, nbio.num_waiting() == 0)
	testing.expect(t, nbio.tick(0) == nil)
	time.sleep(10 * time.Millisecond)
	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	Later :: struct {
		sender: net.UDP_Socket,
		at:     net.Endpoint,
	}
	l := Later{sender, at}
	poke := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(100 * time.Millisecond)
		net.send_udp(l.sender, {3}, l.at)
	})
	woke := 0
	for heard < 3 {
		testing.expect(t, nbio.tick() == nil)
		woke += 1
	}
	thread.join(poke)
	thread.destroy(poke)
	testing.expectf(t, woke == 1, "a wait for as long as it takes woke %d times for one datagram", woke)
}

@(test)
loop_waits_for_the_longest_wait_there_is :: proc(t: ^testing.T) {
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
	heard := false
	nbio.recv_poly(socket, {buf[:]}, &heard, proc(_: ^nbio.Operation, heard: ^bool) {heard^ = true})
	Later :: struct {
		sender: net.UDP_Socket,
		at:     net.Endpoint,
	}
	l := Later{sender, at}
	poke := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(50 * time.Millisecond)
		net.send_udp(l.sender, {1}, l.at)
	})
	start := time.tick_now()
	testing.expect(t, nbio.tick(time.Duration(max(i64))) == nil)
	took := time.tick_since(start)
	thread.join(poke)
	thread.destroy(poke)
	for !heard {
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expectf(t, took >= 40 * time.Millisecond, "a wait of the longest there is ended after %v, before the datagram 50 ms on", took)
}

@(test)
loop_times_a_detached_timeout_again_from_when_it_is_asked_for :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	fired := 0
	op := nbio.prep_timeout(100 * time.Millisecond, proc(op: ^nbio.Operation) {(^int)(op.user_data[0])^ += 1})
	op.user_data[0] = &fired
	nbio.detach(op)
	defer nbio.reattach(op)
	nbio.exec(op)
	for fired < 1 {
		testing.expect(t, nbio.tick() == nil)
	}
	time.sleep(150 * time.Millisecond)
	start := time.tick_now()
	nbio.exec(op)
	for fired < 2 {
		testing.expect(t, nbio.tick() == nil)
	}
	took := time.tick_since(start)
	testing.expectf(t, took >= 100 * time.Millisecond, "a detached timeout of 100 ms, executed again, fired after %v", took)
}

@(test)
loop_deletes_tick_timer_when_pending_is_full :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)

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

	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	net.send_udp(sender, {1}, at)
	for heard < 1 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}

	RING :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
	far := make([]^nbio.Operation, RING, context.temp_allocator)
	for &op in far {
		op = nbio.timeout_poly(10 * time.Second, &op, forget)
	}
	testing.expect(t, nbio.tick(0) == nil)
	time.sleep(10 * time.Millisecond)

	read := nbio.recv_poly(socket, {buf[:]}, &heard, count)
	start := time.tick_now()
	testing.expect(t, nbio.tick(100 * time.Millisecond) == nil)
	took := time.tick_since(start)
	if heard < 2 {
		nbio.remove(read)
	}
	for op in far {
		nbio.remove(op)
	}
	testing.expectf(t, took >= 95 * time.Millisecond, "100 ms wait after full-pending tick ended after %v", took)
}


@(test)
loop_with_nothing_under_way_waits :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	if !testing.expectf(t, nbio.num_waiting() == 0, "%d operations under way on a new loop", nbio.num_waiting()) {
		return
	}
	raised := raise_for_timing()
	defer raised_restore(raised)
	WAIT :: 50 * time.Millisecond
	late, unexplained: [10]time.Duration
	ticking: asleep.Looks
	asleep.looks_begin(&ticking)
	control := control_start(WAIT, like_loop = true, raised = true)
	cpu := thread_cpu()
	for &l, i in late {
		asleep.awaiting(&ticking, after = WAIT)
		start := time.tick_now()
		testing.expect(t, nbio.tick(WAIT) == nil)
		l = time.tick_since(start) - WAIT
		unexplained[i] = asleep.unexplained(asleep.awaited(&ticking), WAIT)
	}
	used := thread_cpu() - cpu
	saw := control_stop(control)
	asleep.looks_end(&ticking)
	testing.expectf(t, slice.min(late[:]) >= 0, "a tick of %v with nothing under way returned %v early", WAIT, -slice.min(late[:]))
	testing.expectf(t, median(unexplained[:]) < saw.median + LATE_BY_MEDIAN, "ticks of %v with nothing under way ended %v late at the median (%v), %v of it at the median not spent waiting for a core (%v), where a thread sleeping meanwhile woke %v late", WAIT, median(late[:]), late, median(unexplained[:]), unexplained, saw.median)
	testing.expectf(t, used < 20 * time.Millisecond, "ten ticks of %v with nothing under way took %v of CPU", WAIT, used)

	Other :: struct {
		loop:              ^nbio.Event_Loop,
		lk:                asleep.Looks,
		stage, done:       int,
		asked:             time.Tick,
		fired:             time.Tick,
		late:              asleep.Had,
		chained, followed: bool,
	}
	o := new(Other)
	defer free(o)
	o.loop = nbio.current_thread_event_loop()
	asleep.looks_begin(&o.lk)
	defer asleep.looks_end(&o.lk)
	ASKED :: 30 * time.Millisecond
	other := thread.create_and_start_with_poly_data(o, proc(o: ^Other) {
		raise_for_timing()
		until :: proc(o: ^Other, done: int) {
			for last := time.tick_now(); sync.atomic_load(&o.done) < done; {
				time.sleep(10 * time.Millisecond)
				if time.tick_since(last) >= 500 * time.Millisecond {
					nbio.wake_up(o.loop)
					last = time.tick_now()
				}
			}
		}
		time.sleep(100 * time.Millisecond)
		asleep.awaiting(&o.lk)
		sync.atomic_store(&o.stage, 1)
		nbio.wake_up(o.loop)
		until(o, 1)
		time.sleep(100 * time.Millisecond)
		asleep.awaiting(&o.lk, after = ASKED)
		o.asked = time.tick_now()
		nbio.timeout_poly(ASKED, o, proc(_: ^nbio.Operation, o: ^Other) {
			o.late = asleep.awaited(&o.lk)
			o.fired = time.tick_now()
			nbio.timeout_poly(0, o, proc(_: ^nbio.Operation, o: ^Other) {o.followed = true})
			o.chained = true
		}, l = o.loop)
		until(o, 2)
	}, init_context = context)
	start := time.tick_now()
	for sync.atomic_load(&o.stage) == 0 && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick() == nil)
	}
	woke := asleep.awaited(&o.lk)
	sync.atomic_store(&o.done, 1)
	for !o.chained && time.tick_since(start) < 10 * time.Second {
		testing.expect(t, nbio.tick() == nil)
	}
	asleep.awaiting(&o.lk)
	for start = time.tick_now(); !o.followed && time.tick_since(start) < 5 * time.Second; {
		testing.expect(t, nbio.tick() == nil)
	}
	followed := asleep.awaited(&o.lk)
	sync.atomic_store(&o.done, 2)
	thread.join(other)
	thread.destroy(other)
	testing.expect(t, sync.atomic_load(&o.stage) == 1, "a loop with nothing under way was never woken by another thread")
	if in_time, late := asleep.within(woke, 50 * time.Millisecond, "a loop with nothing under way woke, after another thread woke it,"); !in_time {
		testing.expect(t, in_time, late)
	}
	testing.expectf(t, o.chained && time.tick_diff(o.asked, o.fired) >= ASKED, "a timeout of %v asked for from another thread, with nothing under way, fired %v early", ASKED, ASKED - time.tick_diff(o.asked, o.fired))
	if in_time, late := asleep.within(o.late, ASKED + 50 * time.Millisecond, "a timeout of 30 ms asked for from another thread, with nothing under way, fired"); !in_time {
		testing.expect(t, in_time, late)
	}
	testing.expect(t, o.followed, "what a callback queued, with nothing else under way, was never called back")
	if in_time, late := asleep.within(followed, 50 * time.Millisecond, "what a callback queued, with nothing else under way, was called back"); !in_time {
		testing.expect(t, in_time, late)
	}
}

@(test)
loop_keeps_a_wake_sent_before_it_sleeps :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	if !testing.expectf(t, nbio.num_waiting() == 0, "%d operations under way on a new loop", nbio.num_waiting()) {
		return
	}
	Guard :: struct {
		loop: ^nbio.Event_Loop,
		done: bool,
	}
	g := Guard{loop = nbio.current_thread_event_loop()}
	guard := thread.create_and_start_with_poly_data(&g, proc(g: ^Guard) {
		for !sync.atomic_load(&g.done) {
			for slept := 0; slept < 100 && !sync.atomic_load(&g.done); slept += 1 {
				time.sleep(10 * time.Millisecond)
			}
			nbio.wake_up(g.loop)
		}
	}, init_context = context)
	waker := thread.create_and_start_with_poly_data(g.loop, proc(loop: ^nbio.Event_Loop) {nbio.wake_up(loop)})
	thread.join(waker)
	thread.destroy(waker)
	lk := new(asleep.Looks)
	defer free(lk)
	asleep.looks_begin(lk)
	defer asleep.looks_end(lk)
	asleep.awaiting(lk)
	testing.expect(t, nbio.tick() == nil)
	took := asleep.awaited(lk)
	sync.atomic_store(&g.done, true)
	thread.join(guard)
	thread.destroy(guard)
	if in_time, late := asleep.within(took, 50 * time.Millisecond, "a tick with nothing under way, woken before it began, returned"); !in_time {
		testing.expect(t, in_time, late)
	}
}

@(test)
loop_loses_no_wake_said_as_it_goes_to_sleep :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	N :: 20_000
	Said :: struct {
		loop:         ^nbio.Event_Loop,
		loop_thread:  asleep.Thread_Of,
		said:         bool,
		sent:         int,
		sent_at:      i64,
		ticking:      bool,
		seen, lost:   int,
		late:         int,
		unsaid:       int,
		done, failed: bool,
	}
	s := Said{loop = nbio.current_thread_event_loop(), loop_thread = asleep.this_thread()}
	sayer := thread.create_and_start_with_poly_data(&s, proc(s: ^Said) {
		for i in 0 ..< N {
			for sync.atomic_load(&s.seen) < i {
				if sync.atomic_load(&s.failed) {
					return
				}
			}
			sync.atomic_store(&s.said, true)
			nbio.wake_up(s.loop)
			sync.atomic_store(&s.sent_at, time.tick_now()._nsec)
			sync.atomic_store(&s.sent, i + 1)
		}
	}, init_context = context)
	guard := thread.create_and_start_with_poly_data(&s, proc(s: ^Said) {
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
	for i in 0 ..< N {
		for since := time.tick_now(); !sync.atomic_exchange(&s.said, false); {
			sync.atomic_store(&s.ticking, true)
			err := nbio.tick()
			sync.atomic_store(&s.ticking, false)
			if err != nil || time.tick_since(since) > 60 * time.Second {
				sync.atomic_store(&s.failed, true)
				break
			}
		}
		if sync.atomic_load(&s.failed) {
			break
		}
		sync.atomic_store(&s.seen, i + 1)
	}
	sync.atomic_store(&s.done, true)
	thread.join(sayer)
	thread.destroy(sayer)
	thread.join(guard)
	thread.destroy(guard)
	testing.expectf(t, !s.failed && s.seen == N, "the loop saw %d of %d said, a round unseen for a minute", s.seen, N)
	testing.expectf(t, s.lost == 0, "%d of %d wakes were lost: the loop's thread asleep in its tick 100 ms after the wake was sent, until another came", s.lost, N)
	testing.expectf(t, s.unsaid == 0, "%d times the system would not say whether the loop's thread was asleep", s.unsaid)
	if s.late > 0 {
		log.infof("%d of %d rounds were unseen for 100 ms, and not lost: the loop's thread woken, and waiting for a core, or the wake not yet sent", s.late, N)
	}
}

@(test)
host_with_nothing_under_way_sleeps :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-idle-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	h := new(Host)
	defer free(h)
	if !testing.expect(t, host_init(h, {dir = dir})) {
		return
	}
	defer host_destroy(h)
	for start := time.tick_now(); time.tick_since(start) < 300 * time.Millisecond; {
		host_turn(h, 100 * time.Millisecond)
	}
	testing.expectf(t, nbio.num_waiting() == 0, "%d operations under way on an idle host's loop", nbio.num_waiting())
	turns := 0
	cpu := thread_cpu()
	for start := time.tick_now(); time.tick_since(start) < time.Second; turns += 1 {
		if !testing.expect(t, host_turn(h, 100 * time.Millisecond)) {
			return
		}
	}
	used := thread_cpu() - cpu
	testing.expectf(t, turns <= 20 && used < 20 * time.Millisecond, "an idle host turned %d times in a second of turns of 100 ms, in %v of CPU", turns, used)
	Stop :: struct {
		h:       ^Host,
		lk:      asleep.Looks,
		stopped: bool,
	}
	s := new(Stop)
	defer free(s)
	s.h = h
	asleep.looks_begin(&s.lk)
	defer asleep.looks_end(&s.lk)
	stopper := thread.create_and_start_with_poly_data(s, proc(s: ^Stop) {
		time.sleep(100 * time.Millisecond)
		asleep.awaiting(&s.lk)
		sync.atomic_store(&s.stopped, true)
		host_stop(s.h)
	}, init_context = context)
	for start := time.tick_now(); time.tick_since(start) < 5 * time.Second && host_turn(h, 2 * time.Second); {
	}
	ended := asleep.awaited(&s.lk)
	thread.join(stopper)
	thread.destroy(stopper)
	if testing.expect(t, s.stopped, "an idle host's turns ended before it was stopped") {
		if in_time, late := asleep.within(ended, 50 * time.Millisecond, "an idle host's turn ended, after it was stopped from another thread,"); !in_time {
			testing.expect(t, in_time, late)
		}
	}
}
