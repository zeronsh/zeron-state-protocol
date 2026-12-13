#+build !windows
#+build !darwin
package host

import "core:time"

@(private)
Control_Sleep :: struct {
	like_loop: bool,
}

@(private)
control_sleep_init :: proc(s: ^Control_Sleep) {}

@(private)
control_sleep_destroy :: proc(s: ^Control_Sleep) {}

@(private)
Raised :: struct {}

@(private)
raise_for_timing :: proc() -> Raised {
	return {}
}

@(private)
raised_restore :: proc(_: Raised) {}

@(private)
control_sleep :: proc(s: ^Control_Sleep, d: time.Duration) {
	time.sleep(d)
}
