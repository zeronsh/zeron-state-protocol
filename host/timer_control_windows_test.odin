#+build windows
package host

import "core:time"
import win "core:sys/windows"

@(private)
Control_Sleep :: struct {
	timer: win.HANDLE,
}

@(private)
control_sleep_init :: proc(s: ^Control_Sleep) {
	s.timer = win.CreateWaitableTimerExW(nil, nil, win.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, win.TIMER_ALL_ACCESS)
}

@(private)
control_sleep_destroy :: proc(s: ^Control_Sleep) {
	if s.timer != nil {
		win.CloseHandle(s.timer)
	}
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
	win.WaitForSingleObject(s.timer, win.INFINITE)
}
