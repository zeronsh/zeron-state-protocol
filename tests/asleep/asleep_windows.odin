#+build windows
package asleep

import "core:time"
import win "core:sys/windows"

@(default_calling_convention = "system", private = "file")
foreign ntdll {
	NtQueryInformationThread :: proc(ThreadHandle: win.HANDLE, ThreadInformationClass: u32, ThreadInformation: rawptr, ThreadInformationLength: u32, ReturnLength: ^u32) -> win.NTSTATUS ---
}

foreign import ntdll "system:ntdll.lib"

ASKS :: true

Thread_Of :: distinct u32

this_thread :: proc() -> Thread_Of {
	return Thread_Of(win.GetCurrentThreadId())
}

thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	asleep, _, said = thread_state(t)
	return
}

RUNNING_SAYS :: true

thread_state :: proc(t: Thread_Of) -> (asleep, running, said: bool) {
	ThreadSystemThreadInformation :: 40
	THREAD_STATE :: 68
	RUNNING :: 2
	WAITING :: 5
	#assert(size_of(rawptr) == 8)
	h := win.OpenThread(win.THREAD_QUERY_LIMITED_INFORMATION, false, win.DWORD(t))
	if h == nil {
		return
	}
	defer win.CloseHandle(h)
	info: [10]u64
	got: u32
	if NtQueryInformationThread(h, ThreadSystemThreadInformation, &info, size_of(info), &got) < 0 || got < THREAD_STATE + 4 {
		return
	}
	state := (^u32)(&([^]u8)(&info)[THREAD_STATE])^
	return state == WAITING, state == RUNNING, true
}

waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
	return
}

look_first :: proc() {
	win.SetThreadPriority(win.GetCurrentThread(), win.THREAD_PRIORITY_HIGHEST)
}

Nap :: struct {
	timer: win.HANDLE,
}

nap_begin :: proc() -> (n: Nap) {
	n.timer = win.CreateWaitableTimerExW(nil, nil, win.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, win.TIMER_ALL_ACCESS)
	return
}

nap :: proc(n: ^Nap, d: time.Duration) {
	if n.timer == nil {
		time.sleep(d)
		return
	}
	at := win.LARGE_INTEGER(-(i64(d) / 100))
	win.SetWaitableTimerEx(n.timer, &at, 0, nil, nil, nil, 0)
	win.WaitForSingleObject(n.timer, win.INFINITE)
}

nap_end :: proc(n: ^Nap) {
	if n.timer != nil {
		win.CloseHandle(n.timer)
		n.timer = nil
	}
}
