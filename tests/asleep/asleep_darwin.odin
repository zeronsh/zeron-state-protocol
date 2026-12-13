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

ASKS :: true

Thread_Of :: distinct u32

this_thread :: proc() -> Thread_Of {
	return Thread_Of(mach_thread_self())
}

thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	THREAD_BASIC_INFO :: 3
	info: [10]i32
	count := u32(len(info))
	if thread_info(u32(t), THREAD_BASIC_INFO, &info[0], &count) != 0 || count < 7 {
		return
	}
	return info[6] == 3 || info[6] == 4, true
}

waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
	return
}

look_first :: proc() {
	QOS_CLASS_USER_INTERACTIVE :: 0x21
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
}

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
