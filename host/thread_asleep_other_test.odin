#+build !linux
#+build !darwin
#+build !windows
package host

// Whether thread_asleep asks the system, here: not.
@(private)
THREAD_ASLEEP_ASKS :: false

// A thread, as another thread asks the system of it (thread_asleep).
@(private)
Thread_Of :: distinct int

// This thread.
@(private)
this_thread :: proc() -> Thread_Of {
	return {}
}

// Nothing here: the system is not asked, and says nothing (see the Linux, macOS and Windows ones).
@(private)
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	return
}
