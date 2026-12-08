#+build darwin
package asleep

import "core:time"

foreign import system "system:System"

@(private = "file", default_calling_convention = "c")
foreign system {
	mach_thread_self :: proc() -> u32 ---
	thread_info :: proc(thread: u32, flavor: u32, info: [^]i32, count: ^u32) -> i32 ---
	pthread_set_qos_class_self_np :: proc(qos: u32, relative_priority: i32) -> i32 ---
}

// Whether thread_asleep asks the system, here.
ASKS :: true

// A thread, as another thread asks the system of it (thread_asleep): its port, which this holds a reference to for as
// long as the process runs.
Thread_Of :: distinct u32

// This thread.
this_thread :: proc() -> Thread_Of {
	return Thread_Of(mach_thread_self())
}

// Whether the thread is asleep, waiting for something (THREAD_BASIC_INFO's run_state TH_STATE_WAITING, or
// TH_STATE_UNINTERRUPTIBLE), not running nor waiting for a core (TH_STATE_RUNNING), as the system says at this moment;
// and whether the system said.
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

// How long this thread has waited for a core, in all, as the system counts it; and whether it said: not here.
waited_for_a_core :: proc() -> (waited: time.Duration, said: bool) {
	return
}

// Has this thread run before others as soon as it may (QOS_CLASS_USER_INTERACTIVE, above the machine's other work),
// so that what it looks at is looked at while they wait for a core.
look_first :: proc() {
	QOS_CLASS_USER_INTERACTIVE :: 0x21
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
}
