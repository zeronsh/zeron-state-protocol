#+build !windows
package host

import "core:time"

@(private)
Control_Sleep :: struct {
	like_loop: bool, // nothing here: the system's own waits are a loop's (see control_sleep)
}

@(private)
control_sleep_init :: proc(s: ^Control_Sleep) {}

@(private)
control_sleep_destroy :: proc(s: ^Control_Sleep) {}

// Nothing here: a thread woken by a timer is run as promptly as one woken by another thread (see
// timer_control_windows_test.odin).
@(private)
Raised :: struct {}

@(private)
raise_for_timing :: proc() -> Raised {
	return {}
}

@(private)
raised_restore :: proc(_: Raised) {}

// nanosleep, to the timer slack (50 µs on Linux).
@(private)
control_sleep :: proc(s: ^Control_Sleep, d: time.Duration) {
	time.sleep(d)
}
