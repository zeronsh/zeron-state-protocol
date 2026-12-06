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

// nanosleep, to the timer slack (50 µs on Linux).
@(private)
control_sleep :: proc(s: ^Control_Sleep, d: time.Duration) {
	time.sleep(d)
}
