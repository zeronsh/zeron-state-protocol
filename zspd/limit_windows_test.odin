#+build windows
package main

import "core:sync"
import win32 "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
exits: int // atomic

// A console's first Ctrl+C or Ctrl+Break stops the node politely, and a second ends it at once, as SIGINT and SIGTERM do
// elsewhere. The console's closing, which ends the process once it is answered, waits until the node has stopped, and
// answers then: or once CLOSE_WAIT is up, by the clock, within the system's five seconds.
//
// The handler is called here as the system calls it, on a thread of its own, so how the system delivers the signal is
// not in it; what is, is how long the handler waits. How soon it answers bounds that from below, as no machine runs a
// thread early. From above, how soon it answers says nothing: a busy machine keeps a thread it has woken from running,
// for seconds on a runner busy with the rest of the suite, and no other thread's waking says how long it kept this one.
// Two threads whose waits the system ended on the same tick were run 29 ms and 368 ms after it, and a thread that
// slept 2 ms at a time meanwhile, woken at times at a priority raised as a timed-out wait's was not, was never kept
// 130 ms. So what is bounded is the handler's waiting itself, as the system counts it: a thread beside it asks the
// system, again and again, whether the handler's thread is in a wait and how long it has been in it. A thread the
// system has woken and not run yet is in no wait, however long it is kept, while a handler that waits too long is
// seen in its wait longer.
@(test)
console_signals_stop_then_end :: proc(t: ^testing.T) {
	#assert(CLOSE_WAIT + 400 < 5000, "the console's closing is answered within the system's five seconds")
	stopped = win32.CreateEventW(nil, true, false, nil)
	defer {
		win32.CloseHandle(stopped)
		stopped = nil
	}
	sync.atomic_store(&stops, 0)
	exit :: proc() {sync.atomic_add(&exits, 1)}
	console_signalled(win32.CTRL_C_EVENT, exit)
	testing.expect(t, sync.atomic_load(&exits) == 0, "the first Ctrl+C ends the process")
	console_signalled(win32.CTRL_BREAK_EVENT, exit)
	testing.expect(t, sync.atomic_load(&exits) == 1, "a second does not")

	// The system's clock: a timed wait ends at its first tick from when it is due, which by a clock read at the last
	// tick may be as much early; and the system counts how long a thread has waited in its ticks.
	coarsest, finest, now: u32
	testing.expect(t, NtQueryTimerResolution(&coarsest, &finest, &now) >= 0, "the system says how long its clock's tick is")
	tick := time.Duration(coarsest) * 100
	asked := CLOSE_WAIT * time.Millisecond
	// The longest a wait of `asked` is counted, from the tick it began in to the first from when it was due.
	counted := ((asked + tick - 1) / tick + 1) * tick

	// The closing waits CLOSE_WAIT for a node that does not stop: no less, and no more.
	w := watch_start(t)
	start := time.tick_now()
	console_signalled(win32.CTRL_CLOSE_EVENT, exit)
	answered := time.tick_now()
	seen := watch_stop(w, start, answered, tick)
	took := time.tick_diff(start, answered)
	testing.expectf(t, took >= asked - tick, "the console's closing was answered %v after it began, for a node that did not stop, which waits %v", took, asked)
	testing.expectf(t, seen.longest <= counted, "the console's closing was seen waiting for %v, by the system's count, for a node that did not stop, where its wait of %v is counted %v at most", seen.longest, asked, counted)
	testing.expect(t, sync.atomic_load(&exits) == 1, "the console's closing ends the process before the node has stopped")

	// The shutting down waits for a node that stops after 100 ms: until it has, or until CLOSE_WAIT is up, should the
	// node's stopping be kept from running longer; and no longer than whichever comes first.
	Later :: struct {
		setting, set: time.Tick, // just before the node's having stopped is said, and just after
	}
	l: Later
	w = watch_start(t)
	start = time.tick_now()
	later := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(100 * time.Millisecond)
		l.setting = time.tick_now()
		stop_over()
		l.set = time.tick_now()
	})
	console_signalled(win32.CTRL_SHUTDOWN_EVENT, exit)
	answered = time.tick_now()
	thread.join(later)
	thread.destroy(later)
	seen = watch_stop(w, start, answered, tick, l.setting, l.set)
	first := time.tick_add(start, asked - tick)
	if time.tick_diff(l.setting, first) > 0 {
		first = l.setting
	}
	testing.expectf(t, time.tick_diff(first, answered) >= 0, "the system's shutting down was answered %v after it began, where the node stopped %v after it began, and its wait is %v", time.tick_diff(start, answered), time.tick_diff(start, l.setting), asked)
	testing.expectf(t, seen.longest <= counted, "the system's shutting down was seen waiting for %v, by the system's count, where its wait of %v is counted %v at most", seen.longest, asked, counted)
	testing.expectf(t, !seen.after_set, "the system's shutting down was seen %v after the node had stopped in a wait it began before, by the system's count %v long", seen.after, seen.after_waited)
}

// The handler's thread, watched from another: whether it is in a wait, and how long the system counts it has been.
// The system says so only of a thread in a wait (ThreadLastSystemCall, with how long since Windows 8); of one that
// runs, or is woken and waits to run, it says it is in none.
@(private = "file")
Watch :: struct {
	of:      win32.HANDLE, // the handler's thread
	waiting: win32.HANDLE, // an event, set once the watch has seen it in a wait
	stop:    bool, // atomic
	failed:  win32.NTSTATUS, // what the system said, when it said neither
	seen:    [dynamic]Seen,
	th:      ^thread.Thread,
}

// The handler's thread was in a wait at some time from `from` to `to`, and had been for `waited` by the system's count.
@(private = "file")
Seen :: struct {
	from, to: time.Tick,
	waited:   time.Duration,
}

// Watches the calling thread, from once it has been seen in a wait: in one until then, so that it is seen.
@(private = "file")
watch_start :: proc(t: ^testing.T) -> ^Watch {
	w := new(Watch)
	w.of = win32.OpenThread(win32.THREAD_GET_CONTEXT | win32.THREAD_QUERY_INFORMATION, false, win32.GetCurrentThreadId())
	w.waiting = win32.CreateEventW(nil, true, false, nil)
	w.th = thread.create_and_start_with_poly_data(w, proc(w: ^Watch) {
		win32.SetThreadPriority(win32.GetCurrentThread(), win32.THREAD_PRIORITY_TIME_CRITICAL) // as seldom kept from it
		for !sync.atomic_load(&w.stop) {
			s: Seen
			call: Last_Call
			got: u32
			s.from = time.tick_now()
			status := NtQueryInformationThread(w.of, THREAD_LAST_SYSTEM_CALL, &call, size_of(call), &got)
			s.to = time.tick_now()
			if status >= 0 && got == size_of(call) {
				s.waited = time.Duration(call.waited) * 100
				append(&w.seen, s)
				win32.SetEvent(w.waiting)
			} else if status != STATUS_UNSUCCESSFUL {
				w.failed = status != 0 ? status : -1
				win32.SetEvent(w.waiting)
				break
			}
			time.sleep(time.Millisecond)
		}
	})
	testing.expect(t, win32.WaitForSingleObject(w.waiting, 30_000) == win32.WAIT_OBJECT_0, "a thread in a wait is seen in it")
	testing.expectf(t, w.failed == 0, "the system says whether a thread is in a wait, and how long it has been: it said %x", u32(w.failed))
	return w
}

// Stops watching the handler, and says how long it was seen in a wait at the most, from when `begun` until it
// `answered`. Given when the node's having stopped was said, `setting` to `set`, also whether it was seen after that in
// a wait it began before: an event's being set ends each wait on it before it is said to be. The system counts a wait
// from the `tick` it began in, so less than a tick longer than it has been.
@(private = "file")
watch_stop :: proc(w: ^Watch, begun, answered: time.Tick, tick: time.Duration, setting: time.Tick = {}, set: time.Tick = {}) -> (seen: struct {
		longest:      time.Duration,
		after_set:    bool,
		after:        time.Duration,
		after_waited: time.Duration,
	}) {
	sync.atomic_store(&w.stop, true)
	thread.join(w.th)
	thread.destroy(w.th)
	for s in w.seen {
		if time.tick_diff(begun, s.from) <= 0 || time.tick_diff(s.to, answered) <= 0 {
			continue // when the thread may have been waiting for other than the handler
		}
		seen.longest = max(seen.longest, s.waited)
		// A wait begun once the node's having stopped was being said is counted less than a tick longer than the time since.
		if set != {} && time.tick_diff(set, s.from) > 0 && s.waited >= time.tick_diff(setting, s.to) + tick {
			seen.after_set = true
			seen.after = time.tick_diff(set, s.from)
			seen.after_waited = s.waited
		}
	}
	delete(w.seen)
	win32.CloseHandle(w.waiting)
	win32.CloseHandle(w.of)
	free(w)
	return
}

@(private = "file")
THREAD_LAST_SYSTEM_CALL :: 21
@(private = "file")
STATUS_UNSUCCESSFUL :: win32.NTSTATUS(-1073741823) // 0xC0000001: the thread is in no wait

@(private = "file")
Last_Call :: struct {
	first_argument: rawptr,
	number:         u16,
	_:              [3]u16,
	waited:         u64, // 100 ns, as the system counts: in its clock's ticks
}

foreign import ntdll "system:ntdll.lib"

@(private = "file", default_calling_convention = "system")
foreign ntdll {
	NtQueryInformationThread :: proc(thread: win32.HANDLE, class: u32, info: rawptr, length: u32, returned: ^u32) -> win32.NTSTATUS ---
	NtQueryTimerResolution :: proc(coarsest, finest, now: ^u32) -> win32.NTSTATUS ---
}
