#+build !linux
#+build !darwin
#+build !windows
package asleep

import "core:time"

ASKS :: false

Thread_Of :: distinct int

this_thread :: proc() -> Thread_Of {
	return {}
}

thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	return
}

waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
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
