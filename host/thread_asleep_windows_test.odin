#+build windows
package host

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

// Whether thread_asleep asks the system, here.
@(private)
THREAD_ASLEEP_ASKS :: true

// A thread, as another thread asks the system of it (thread_asleep).
@(private)
Thread_Of :: distinct u32

// This thread.
@(private)
this_thread :: proc() -> Thread_Of {
	return Thread_Of(win.GetCurrentThreadId())
}

// Whether the thread is asleep, waiting for something (KTHREAD_STATE Waiting), not running nor waiting for a core
// (Ready, Running, Standby, DeferredReady), as the system says at this moment; and whether the system said. From the
// system's list of processes and their threads (SystemProcessInformation), as Task Manager has it.
@(private)
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	SystemProcessInformation :: 5
	STATUS_INFO_LENGTH_MISMATCH :: win.NTSTATUS(-1073741820) // 0xC0000004
	// SYSTEM_PROCESS_INFORMATION's fields as the system lays them out on 64-bit Windows, and its threads after it, each
	// a SYSTEM_THREAD_INFORMATION.
	PROCESS_THREADS :: 4 // NumberOfThreads, a ULONG
	PROCESS_ID :: 80 // UniqueProcessId, a HANDLE
	PROCESS_SIZE :: 256
	THREAD_ID :: 48 // ClientId.UniqueThread, a HANDLE
	THREAD_STATE :: 68 // ThreadState, a ULONG
	THREAD_SIZE :: 80
	WAITING :: 5
	#assert(size_of(rawptr) == 8)
	size := u32(1 << 20)
	buf: []u8
	defer delete(buf)
	for {
		delete(buf)
		buf = make([]u8, size)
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
