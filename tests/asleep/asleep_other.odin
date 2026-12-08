#+build !linux
#+build !darwin
#+build !windows
package asleep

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
