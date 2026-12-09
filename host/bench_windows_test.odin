#+build windows
package host

import "core:time"
import win "core:sys/windows"

@(private)
usage :: proc() -> (u: Usage) {
	created, exited, kernel, user: win.FILETIME
	if win.GetProcessTimes(win.GetCurrentProcess(), &created, &exited, &kernel, &user) {
		ft :: proc(t: win.FILETIME) -> time.Duration {
			return time.Duration(u64(t.dwHighDateTime) << 32 | u64(t.dwLowDateTime)) * 100
		}
		u.cpu = ft(kernel) + ft(user)
	}
	mem := win.PROCESS_MEMORY_COUNTERS{cb = size_of(win.PROCESS_MEMORY_COUNTERS)}
	if win.GetProcessMemoryInfo(win.GetCurrentProcess(), &mem, mem.cb) {
		u.rss = int(mem.PeakWorkingSetSize)
	}
	return
}

@(private)
thread_cpu :: proc() -> time.Duration {
	created, exited, kernel, user: win.FILETIME
	if !GetThreadTimes(win.GetCurrentThread(), &created, &exited, &kernel, &user) {
		return 0
	}
	ft :: proc(t: win.FILETIME) -> time.Duration {
		return time.Duration(u64(t.dwHighDateTime) << 32 | u64(t.dwLowDateTime)) * 100
	}
	return ft(kernel) + ft(user)
}

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	GetThreadTimes :: proc(hThread: win.HANDLE, lpCreationTime, lpExitTime, lpKernelTime, lpUserTime: win.LPFILETIME) -> win.BOOL ---
}
