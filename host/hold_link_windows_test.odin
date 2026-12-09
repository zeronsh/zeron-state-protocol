#+build windows
package host

import win32 "core:sys/windows"
import "core:time"

@(private)
link_for_test :: proc(target, link: string) -> bool {
	SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE :: 0x2
	return bool(win32.CreateSymbolicLinkW(win32.utf8_to_wstring(link, context.temp_allocator), win32.utf8_to_wstring(target, context.temp_allocator), SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE))
}

@(private)
read_only_for_test :: proc(path: string) -> bool {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	return bool(win32.SetFileAttributesW(name, win32.GetFileAttributesW(name) | win32.FILE_ATTRIBUTE_READONLY))
}

@(private)
writable_for_test :: proc(path: string) -> bool {
	return win32.GetFileAttributesW(win32.utf8_to_wstring(path, context.temp_allocator)) & win32.FILE_ATTRIBUTE_READONLY == 0
}

@(private)
read_only_still_for_test :: proc(path: string) -> bool {
	return win32.GetFileAttributesW(win32.utf8_to_wstring(path, context.temp_allocator)) & win32.FILE_ATTRIBUTE_READONLY != 0
}

@(private)
not_read_only_for_test :: proc(path: string) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	win32.SetFileAttributesW(name, win32.GetFileAttributesW(name) & ~win32.FILE_ATTRIBUTE_READONLY)
}

@(private)
Opening :: win32.HANDLE

@(private)
opening_for_test :: proc {
	opening_of_dir_for_test,
	opening_of_start_for_test,
}

@(private)
opening_of_dir_for_test :: proc(lock: Dir_Lock) -> (again: Opening, ok: bool) {
	return opening_again(Opening(lock))
}

@(private)
opening_of_start_for_test :: proc(lock: File_Lock) -> (again: Opening, ok: bool) {
	return opening_again(Opening(lock))
}

@(private = "file")
opening_again :: proc(o: Opening) -> (again: Opening, ok: bool) {
	process := win32.GetCurrentProcess()
	ok = bool(win32.DuplicateHandle(process, o, process, &again, 0, false, win32.DUPLICATE_SAME_ACCESS))
	return
}

@(private)
opening_close_for_test :: proc(o: Opening) {
	win32.CloseHandle(o)
}

@(private)
held_for_test :: proc(path: string) -> (held: Opening, ok: bool) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	held = win32.CreateFileW(name, win32.GENERIC_READ, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE, nil, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL, nil)
	return held, held != win32.INVALID_HANDLE_VALUE
}

@(private)
held_a_moment_for_test :: proc(path: string) {
	me := win32.GetCurrentThread()
	was := win32.GetThreadPriority(me)
	win32.SetThreadPriority(me, win32.THREAD_PRIORITY_HIGHEST)
	if held, ok := held_for_test(path); ok {
		for start := time.tick_now(); time.tick_since(start) < time.Millisecond; {
		}
		opening_close_for_test(held)
	}
	win32.SetThreadPriority(me, was)
}

@(private)
start_free_for_test :: proc(dir: string) -> bool {
	name := win32.utf8_to_wstring(file_in(dir, START_FILE), context.temp_allocator)
	handle := win32.CreateFileW(name, win32.GENERIC_READ | win32.GENERIC_WRITE, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE, nil, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		return false
	}
	defer win32.CloseHandle(handle)
	over: win32.OVERLAPPED
	if !win32.LockFileEx(handle, win32.LOCKFILE_EXCLUSIVE_LOCK | win32.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &over) {
		return false
	}
	over = {}
	win32.UnlockFileEx(handle, 0, 1, 0, &over)
	return true
}
