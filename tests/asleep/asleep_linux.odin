#+build linux
package asleep

import "core:fmt"
import "core:sys/linux"
import "core:time"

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

// How long this thread has waited for a core, in all, as the system counts it (the second of /proc's schedstat: the
// time it was runnable and not running, woken and not yet given a core or kept from one); and whether it said.
waited_for_a_core :: proc() -> (waited: time.Duration, said: bool) {
	fd, err := linux.open("/proc/thread-self/schedstat", {.CLOEXEC})
	if err != nil {
		return
	}
	defer linux.close(fd)
	buf: [128]u8
	n, _ := linux.read(fd, buf[:])
	// "on a core, waiting for one, slices", in nanoseconds.
	field := 0
	ns: i64
	for i in 0 ..< n {
		switch c := buf[i]; {
		case c >= '0' && c <= '9':
			if field == 1 {
				ns = ns * 10 + i64(c - '0')
			}
		case c == ' ':
			field += 1
			if field == 2 {
				return time.Duration(ns), true
			}
		case:
			return
		}
	}
	return
}

// Has this thread run before others as soon as it may, so that what it looks at is looked at while they wait for a
// core: not here, where only a privileged thread is let.
look_first :: proc() {}
