#+build linux
package asleep

import "core:fmt"
import "core:sys/linux"

// Whether thread_asleep asks the system, here.
ASKS :: true

// A thread, as another thread asks the system of it (thread_asleep).
Thread_Of :: distinct linux.Pid

// This thread.
this_thread :: proc() -> Thread_Of {
	return Thread_Of(linux.gettid())
}

// Whether the thread is asleep, waiting for something (/proc's S or D), not running nor waiting for a core (R), as the
// system says at this moment; and whether the system said.
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	fd, err := linux.open(fmt.ctprintf("/proc/self/task/%d/stat", t), {.CLOEXEC})
	if err != nil {
		return
	}
	defer linux.close(fd)
	buf: [512]u8
	n, _ := linux.read(fd, buf[:])
	// "pid (comm) S ...": the state after the last ')', as comm may hold one.
	last := -1
	for i in 0 ..< n {
		if buf[i] == ')' {
			last = i
		}
	}
	if last < 0 || last + 2 >= n {
		return
	}
	state := buf[last + 2]
	return state == 'S' || state == 'D', true
}
