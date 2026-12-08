#+build darwin
package host

foreign import system "system:System"

@(private = "file", default_calling_convention = "c")
foreign system {
	mach_thread_self :: proc() -> u32 ---
	thread_info :: proc(thread: u32, flavor: u32, info: [^]i32, count: ^u32) -> i32 ---
}

// Whether thread_asleep asks the system, here.
@(private)
THREAD_ASLEEP_ASKS :: true

// A thread, as another thread asks the system of it (thread_asleep): its port, which this holds a reference to for as
// long as the process runs.
@(private)
Thread_Of :: distinct u32

// This thread.
@(private)
this_thread :: proc() -> Thread_Of {
	return Thread_Of(mach_thread_self())
}

// Whether the thread is asleep, waiting for something (THREAD_BASIC_INFO's run_state TH_STATE_WAITING, or
// TH_STATE_UNINTERRUPTIBLE), not running nor waiting for a core (TH_STATE_RUNNING), as the system says at this moment;
// and whether the system said.
@(private)
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	THREAD_BASIC_INFO :: 3
	// struct thread_basic_info: user_time and system_time (two words each), cpu_usage, policy, run_state, flags,
	// suspend_count, sleep_time.
	info: [10]i32
	count := u32(len(info))
	if thread_info(u32(t), THREAD_BASIC_INFO, &info[0], &count) != 0 || count < 7 {
		return
	}
	return info[6] == 3 || info[6] == 4, true
}
