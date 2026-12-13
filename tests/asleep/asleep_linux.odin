#+build linux
package asleep

import "core:fmt"
import "core:sys/linux"
import "core:time"

ASKS :: true

Thread_Of :: distinct linux.Pid

this_thread :: proc() -> Thread_Of {
	return Thread_Of(linux.gettid())
}

thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	fd, err := linux.open(fmt.ctprintf("/proc/self/task/%d/stat", t), {.CLOEXEC})
	if err != nil {
		return
	}
	defer linux.close(fd)
	buf: [512]u8
	n, _ := linux.read(fd, buf[:])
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

waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
	fd, err := linux.open(fmt.ctprintf("/proc/self/task/%d/schedstat", t), {.CLOEXEC})
	if err != nil {
		return
	}
	defer linux.close(fd)
	buf: [128]u8
	n, _ := linux.read(fd, buf[:])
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

look_first :: proc() {}

Nap :: struct {}

nap_begin :: proc() -> Nap {
	return {}
}

nap :: proc(n: ^Nap, d: time.Duration) {
	time.sleep(d)
}

nap_end :: proc(n: ^Nap) {}

RUNNING_SAYS :: false

thread_state :: proc(t: Thread_Of) -> (asleep, running, said: bool) {
	asleep, said = thread_asleep(t)
	return
}
