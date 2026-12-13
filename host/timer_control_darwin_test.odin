#+build darwin
package host

import "core:c"
import kq "core:sys/kqueue"
import "core:sys/posix"
import "core:time"

@(private)
Control_Sleep :: struct {
	like_loop: bool,
	kq:        kq.KQ,
	has:       bool,
}

@(private)
control_sleep_init :: proc(s: ^Control_Sleep) {
	q, err := kq.kqueue()
	s.kq, s.has = q, err == nil
}

@(private)
control_sleep_destroy :: proc(s: ^Control_Sleep) {
	if s.has {
		posix.close(s.kq)
		s.has = false
	}
}

@(private)
Raised :: struct {}

@(private)
raise_for_timing :: proc() -> Raised {
	return {}
}

@(private)
raised_restore :: proc(_: Raised) {}

@(private)
CONTROL_PRECISE :: transmute(kq.Timer_Flags)u32(0x20)

@(private)
control_sleep :: proc(s: ^Control_Sleep, d: time.Duration) {
	if !s.has {
		time.sleep(d)
		return
	}
	set := [1]kq.KEvent{{ident = 1, filter = .Timer, flags = {.Add, .Enable, .One_Shot}, fflags = {timer = kq.TIMER_FLAGS_NSECONDS + CONTROL_PRECISE}, data = c.long(d)}}
	got: [1]kq.KEvent
	n, err := kq.kevent(s.kq, set[:], got[:], nil)
	for n == 0 || err == .EINTR {
		n, err = kq.kevent(s.kq, nil, got[:], nil)
	}
	if err != nil {
		time.sleep(d)
	}
}
