package host

import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"
import "../tests/asleep"

@(private)
Control :: struct {
	step:   time.Duration,
	stop:   bool,
	late:   [dynamic]time.Duration,
	sleep:  Control_Sleep,
	th:     ^thread.Thread,
	queued: time.Duration,
	begun:  sync.Sema,
	raised: bool,
}

@(private)
Control_Saw :: struct {
	median, worst, queued: time.Duration,
}

@(private)
control_start :: proc(step := 2 * time.Millisecond, like_loop := false, raised := false) -> ^Control {
	c := new(Control)
	c.step = step
	c.sleep.like_loop = like_loop
	c.raised = raised
	c.queued = queued_for_cores()
	c.th = thread.create_and_start_with_poly_data(c, proc(c: ^Control) {
		control_sleep_init(&c.sleep)
		defer control_sleep_destroy(&c.sleep)
		if c.raised {
			raise_for_timing()
		}
		sync.sema_post(&c.begun)
		for start := time.tick_now(); ; start = time.tick_now() {
			control_sleep(&c.sleep, c.step)
			append(&c.late, time.tick_since(start) - c.step)
			if sync.atomic_load(&c.stop) {
				break
			}
		}
	}, priority = asleep.BEGUN_RAISED if raised else .Normal)
	sync.sema_wait_with_timeout(&c.begun, 5 * time.Second)
	return c
}

@(private)
control_stop :: proc(c: ^Control) -> (saw: Control_Saw) {
	saw.queued = queued_for_cores() - c.queued
	sync.atomic_store(&c.stop, true)
	thread.join(c.th)
	thread.destroy(c.th)
	if len(c.late) > 0 {
		slice.sort(c.late[:])
		saw.median, saw.worst = c.late[len(c.late) / 2], c.late[len(c.late) - 1]
	}
	delete(c.late)
	free(c)
	return
}

when ODIN_OS != .Linux {
	@(private)
	queued_for_cores :: proc() -> time.Duration {
		return 0
	}
}

