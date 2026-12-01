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
// answers then: or before the system's five seconds are up, by the clock, however long its tick makes a wait.
//
// The handler is called here as the system calls it, on a thread of its own, so how the system delivers the signal is
// not in it; what is, is how long the handler waits. That is bounded against a control, a thread beside it that sleeps
// 2 ms at a time by a high-resolution timer: on a runner busy with the rest of the suite the handler's waits were
// 0.42 s and some 1 s longer than they asked for, which is the machine's not running a thread that was woken, not the
// handler's waiting, and a thread sleeping meanwhile is kept from running as long.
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

	// The closing waits CLOSE_WAIT for a node that does not stop: no less, within the system's tick, which may end a
	// wait as much early; and no more than a thread sleeping meanwhile was kept from running, and a little.
	control := control_start()
	start := time.tick_now()
	console_signalled(win32.CTRL_CLOSE_EVENT, exit)
	took := time.tick_since(start)
	saw := control_stop(control)
	asked := CLOSE_WAIT * time.Millisecond
	testing.expectf(t, took >= asked - 50 * time.Millisecond && took < asked + saw.worst + 50 * time.Millisecond, "the console's closing waited %v for a node that did not stop, of %v, where a thread sleeping meanwhile woke %v late at worst", took, asked, saw.worst)
	testing.expect(t, sync.atomic_load(&exits) == 1, "the console's closing ends the process before the node has stopped")

	// The shutting down waits for a node that stops after 100 ms: until it has, and as long after as the system takes
	// to run the handler's thread again, as a sleeper's is.
	Later :: struct {
		over: time.Tick,
	}
	l: Later
	later := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(100 * time.Millisecond)
		l.over = time.tick_now()
		stop_over()
	})
	control = control_start()
	console_signalled(win32.CTRL_SHUTDOWN_EVENT, exit)
	answered := time.tick_now()
	saw = control_stop(control)
	thread.join(later)
	thread.destroy(later)
	after := time.tick_diff(l.over, answered)
	testing.expectf(t, after >= 0 && after < saw.worst + 50 * time.Millisecond, "the system's shutting down was answered %v after the node stopped, where a thread sleeping meanwhile woke %v late at worst", after, saw.worst)
}

// A thread that sleeps `step` at a time by a high-resolution waitable timer (Sleep wakes on the clock's tick) and keeps
// how late each wake was, the first from when it was started: what the machine costs a thread that waits, as a test
// waits.
@(private = "file")
Control :: struct {
	stop:  bool,
	late:  [dynamic]time.Duration,
	begun: time.Tick,
	th:    ^thread.Thread,
}

@(private = "file")
control_start :: proc() -> ^Control {
	c := new(Control)
	c.begun = time.tick_now()
	c.th = thread.create_and_start_with_poly_data(c, proc(c: ^Control) {
		STEP :: 2 * time.Millisecond
		timer := win32.CreateWaitableTimerExW(nil, nil, win32.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, win32.TIMER_ALL_ACCESS)
		defer if timer != nil {win32.CloseHandle(timer)}
		for start := c.begun; ; start = time.tick_now() {
			if timer != nil {
				at := win32.LARGE_INTEGER(-(i64(STEP) / 100))
				win32.SetWaitableTimerEx(timer, &at, 0, nil, nil, nil, 0)
				win32.WaitForSingleObject(timer, win32.INFINITE)
			} else {
				time.sleep(STEP)
			}
			append(&c.late, time.tick_since(start) - STEP)
			if sync.atomic_load(&c.stop) {
				break
			}
		}
	})
	return c
}

// Stops the control, and says how late it woke at the worst.
@(private = "file")
control_stop :: proc(c: ^Control) -> (saw: struct {
		worst: time.Duration,
	}) {
	sync.atomic_store(&c.stop, true)
	thread.join(c.th)
	thread.destroy(c.th)
	for l in c.late {
		saw.worst = max(saw.worst, l)
	}
	delete(c.late)
	free(c)
	return
}
