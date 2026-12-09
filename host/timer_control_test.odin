package host

import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

@(private)
Control :: struct {
	step:   time.Duration,
	stop:   bool,
	late:   [dynamic]time.Duration,
	sleep:  Control_Sleep,
	th:     ^thread.Thread,
	queued: time.Duration,
	begun:  time.Tick,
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
	c.begun = time.tick_now()
	c.th = thread.create_and_start_with_poly_data(c, proc(c: ^Control) {
		control_sleep_init(&c.sleep)
		defer control_sleep_destroy(&c.sleep)
		if c.raised {
			raise_for_timing()
		}
		for start := c.begun; ; start = time.tick_now() {
			control_sleep(&c.sleep, c.step)
			append(&c.late, time.tick_since(start) - c.step)
			if sync.atomic_load(&c.stop) {
				break
			}
		}
	})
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

@(private)
Busy :: struct {
	began: time.Tick,
	cpu:   time.Duration,
}

@(private)
busy_begin :: proc() -> Busy {
	return {cpu = thread_cpu(), began = time.tick_now()}
}

@(private)
busy_put_off :: proc(b: Busy) -> time.Duration {
	when ODIN_OS == .Darwin {
		return max(time.tick_since(b.began) - (thread_cpu() - b.cpu), 0)
	} else {
		return 0
	}
}
