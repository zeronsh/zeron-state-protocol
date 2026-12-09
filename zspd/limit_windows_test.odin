#+build windows
package main

import "core:sync"
import win32 "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
exits: int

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

	coarsest, finest, now: u32
	testing.expect(t, NtQueryTimerResolution(&coarsest, &finest, &now) >= 0, "the system says how long its clock's tick is")
	tick := time.Duration(coarsest) * 100
	asked := CLOSE_WAIT * time.Millisecond
	counted := ((asked + tick - 1) / tick + 1) * tick

	w := watch_start(t)
	start := time.tick_now()
	console_signalled(win32.CTRL_CLOSE_EVENT, exit)
	answered := time.tick_now()
	seen := watch_stop(w, start, answered, tick)
	took := time.tick_diff(start, answered)
	testing.expectf(t, took >= asked - tick, "the console's closing was answered %v after it began, for a node that did not stop, which waits %v", took, asked)
	testing.expectf(t, seen.longest <= counted, "the console's closing was seen waiting for %v, by the system's count, for a node that did not stop, where its wait of %v is counted %v at most", seen.longest, asked, counted)
	testing.expect(t, sync.atomic_load(&exits) == 1, "the console's closing ends the process before the node has stopped")

	Later :: struct {
		setting, set: time.Tick,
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

@(private = "file")
Watch :: struct {
	of:      win32.HANDLE,
	waiting: win32.HANDLE,
	stop:    bool,
	failed:  win32.NTSTATUS,
	seen:    [dynamic]Seen,
	th:      ^thread.Thread,
}

@(private = "file")
Seen :: struct {
	from, to: time.Tick,
	waited:   time.Duration,
}

@(private = "file")
watch_start :: proc(t: ^testing.T) -> ^Watch {
	w := new(Watch)
	w.of = win32.OpenThread(win32.THREAD_GET_CONTEXT | win32.THREAD_QUERY_INFORMATION, false, win32.GetCurrentThreadId())
	w.waiting = win32.CreateEventW(nil, true, false, nil)
	w.th = thread.create_and_start_with_poly_data(w, proc(w: ^Watch) {
		win32.SetThreadPriority(win32.GetCurrentThread(), win32.THREAD_PRIORITY_TIME_CRITICAL)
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
			continue
		}
		seen.longest = max(seen.longest, s.waited)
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
STATUS_UNSUCCESSFUL :: win32.NTSTATUS(-1073741823)

@(private = "file")
Last_Call :: struct {
	first_argument: rawptr,
	number:         u16,
	_:              [3]u16,
	waited:         u64,
}

foreign import ntdll "system:ntdll.lib"

@(private = "file", default_calling_convention = "system")
foreign ntdll {
	NtQueryInformationThread :: proc(thread: win32.HANDLE, class: u32, info: rawptr, length: u32, returned: ^u32) -> win32.NTSTATUS ---
	NtQueryTimerResolution :: proc(coarsest, finest, now: ^u32) -> win32.NTSTATUS ---
}
