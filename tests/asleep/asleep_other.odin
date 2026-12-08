#+build !linux
#+build !darwin
#+build !windows
package asleep

import "core:time"

// Whether thread_asleep asks the system, here: not.
ASKS :: false

// A thread, as another thread asks the system of it (thread_asleep).
Thread_Of :: distinct int

// This thread.
this_thread :: proc() -> Thread_Of {
	return {}
}

// Nothing here: the system is not asked, and says nothing (see the Linux, macOS and Windows ones).
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	return
}

// How long this thread has waited for a core, in all, as the system counts it; and whether it said: not here.
waited_for_a_core :: proc() -> (waited: time.Duration, said: bool) {
	return
}

// Has this thread run before others as soon as it may: not here.
look_first :: proc() {}
