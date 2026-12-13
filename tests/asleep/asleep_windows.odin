#+build windows
package asleep

import "core:time"
import win "core:sys/windows"

@(default_calling_convention = "system", private = "file")
foreign ntdll {
	NtQuerySystemInformation :: proc(SystemInformationClass: u32, SystemInformation: rawptr, SystemInformationLength: u32, ReturnLength: ^u32) -> win.NTSTATUS ---
}

foreign import ntdll "system:ntdll.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	GetCurrentProcessId :: proc() -> win.DWORD ---
}

foreign import kernel32 "system:Kernel32.lib"

ASKS :: true

Thread_Of :: distinct u32

this_thread :: proc() -> Thread_Of {
	return Thread_Of(win.GetCurrentThreadId())
}

thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	SystemProcessInformation :: 5
	STATUS_INFO_LENGTH_MISMATCH :: win.NTSTATUS(-1073741820)
	PROCESS_THREADS :: 4
	PROCESS_ID :: 80
	PROCESS_SIZE :: 256
	THREAD_ID :: 48
	THREAD_STATE :: 68
	THREAD_SIZE :: 80
	WAITING :: 5
	#assert(size_of(rawptr) == 8)
	size := u32(1 << 20)
	words: []u64
	defer delete(words)
	buf: []u8
	for {
		delete(words)
		words = make([]u64, (size + 7) / 8)
		buf = ([^]u8)(raw_data(words))[:size]
		needed: u32
		status := NtQuerySystemInformation(SystemProcessInformation, raw_data(buf), size, &needed)
		if status == STATUS_INFO_LENGTH_MISMATCH {
			size = max(needed, size) * 2
			continue
		}
		if status < 0 {
			return
		}
		break
	}
	me := uintptr(GetCurrentProcessId())
	for at := 0; at + PROCESS_SIZE <= len(buf); {
		next := int((^u32)(&buf[at])^)
		if (^uintptr)(&buf[at + PROCESS_ID])^ == me {
			threads := int((^u32)(&buf[at + PROCESS_THREADS])^)
			for i in 0 ..< threads {
				th := at + PROCESS_SIZE + i * THREAD_SIZE
				if th + THREAD_SIZE > len(buf) {
					return
				}
				if (^uintptr)(&buf[th + THREAD_ID])^ == uintptr(t) {
					return (^u32)(&buf[th + THREAD_STATE])^ == WAITING, true
				}
			}
			return
		}
		if next == 0 {
			return
		}
		at += next
	}
	return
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
