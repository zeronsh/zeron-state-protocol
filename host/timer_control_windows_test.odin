#+build windows
package host

import "core:time"
import win "core:sys/windows"

@(private)
Control_Sleep :: struct {
	like_loop:    bool, // waits as a loop does: see control_sleep
	timer:        win.HANDLE,
	port, packet: win.HANDLE,
}

@(private)
control_sleep_init :: proc(s: ^Control_Sleep) {
	s.timer = win.CreateWaitableTimerExW(nil, nil, win.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, win.TIMER_ALL_ACCESS)
	if s.timer != nil && s.like_loop {
		s.port = win.CreateIoCompletionPort(win.INVALID_HANDLE_VALUE, nil, 0, 1)
		if s.port == nil || NtCreateWaitCompletionPacket(&s.packet, win.GENERIC_ALL, nil) != 0 {
			s.like_loop = false
		}
	}
}

@(private)
control_sleep_destroy :: proc(s: ^Control_Sleep) {
	if s.packet != nil {
		win.CloseHandle(s.packet)
	}
	if s.port != nil {
		win.CloseHandle(s.port)
	}
	if s.timer != nil {
		win.CloseHandle(s.timer)
	}
}

@(default_calling_convention = "system", private = "file")
foreign ntdll {
	NtCreateWaitCompletionPacket :: proc(WaitCompletionPacketHandle: ^win.HANDLE, DesiredAccess: win.ACCESS_MASK, ObjectAttributes: win.POBJECT_ATTRIBUTES) -> win.NTSTATUS ---
}

foreign import ntdll "system:ntdll.lib"

// The calling thread run above the priority of everything else the machine runs, the suite's other tests and processes
// among them, until put back (raised_restore). A thread woken by a timer's firing is given no boost by Windows, unlike
// one woken by an event being set: where every core is busy with threads of its own priority, it waits to run until one
// of them is done with its quantum. On GitHub's windows-2025 runners, under the rest of the suite, a loop's 30 ms
// timeouts were 50 to 66 ms late at the median, and a control waiting as the loop does, beside it, 58 to 62 ms; the
// loop's traces showed its timer set at once, for what was left to wait, and its thread run only that late after the
// timer fired. Raised, a test times the loop, and not the machine's load.
@(private)
Raised :: struct {
	was: i32,
}

@(private)
raise_for_timing :: proc() -> Raised {
	was := win.GetThreadPriority(win.GetCurrentThread())
	win.SetThreadPriority(win.GetCurrentThread(), win.THREAD_PRIORITY_HIGHEST)
	return {i32(was)}
}

@(private)
raised_restore :: proc(r: Raised) {
	win.SetThreadPriority(win.GetCurrentThread(), r.was)
}

// A high-resolution waitable timer's wait: Sleep, and time.sleep, wake on the clock's tick, every 15.6 ms.
@(private)
control_sleep :: proc(s: ^Control_Sleep, d: time.Duration) {
	if s.timer == nil {
		time.sleep(d)
		return
	}
	at := win.LARGE_INTEGER(-(i64(d) / 100))
	win.SetWaitableTimerEx(s.timer, &at, 0, nil, nil, nil, 0)
	if !s.like_loop {
		win.WaitForSingleObject(s.timer, win.INFINITE)
		return
	}
	// As a loop waits for a time (nbio/impl_windows.odin, wait_for): the timer's firing put on a completion port of its
	// own by a wait completion packet, and the port waited on, alertably, for as long as it takes.
	signaled: win.BOOLEAN
	win.NtAssociateWaitCompletionPacket(s.packet, s.port, s.timer, nil, &s.timer, 0, 0, &signaled)
	for {
		entry: [1]win.OVERLAPPED_ENTRY
		got: win.ULONG
		if win.GetQueuedCompletionStatusEx(s.port, &entry[0], 1, &got, win.INFINITE, true) && got > 0 {
			return
		}
	}
}
