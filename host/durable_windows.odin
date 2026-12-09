#+build windows
package host

import "core:os"
import win32 "core:sys/windows"

file_durable :: proc(f: ^os.File) -> bool {
	handle := win32.HANDLE(os.fd(f))
	return durable_told({file = f, fd = uintptr(handle), how = handle_durable(handle)}) != .Failed
}

@(private)
handle_kept :: proc(handle: win32.HANDLE) -> bool {
	return durable_told({fd = uintptr(handle), how = handle_durable(handle)}) != .Failed
}

@(private)
handle_durable :: proc(handle: win32.HANDLE) -> Synced {
	return .Fsync if win32.FlushFileBuffers(handle) else .Failed
}

dir_durable :: proc(dir: string) -> bool {
	return os.is_dir(dir if dir != "" else ".")
}

dir_removed_durable :: proc(dir: string) -> bool {
	path: [32768]u16
	name := win32.utf8_to_wstring(path[:], dir if dir != "" else ".")
	share := u32(win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE)
	handle := win32.CreateFileW(name, win32.GENERIC_WRITE, share, nil, win32.OPEN_EXISTING, win32.FILE_FLAG_BACKUP_SEMANTICS, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		return durable_told({dir = dir, fd = uintptr(handle), how = .Failed}) != .Failed
	}
	defer win32.CloseHandle(handle)
	info: win32.BY_HANDLE_FILE_INFORMATION
	if !win32.GetFileInformationByHandle(handle, &info) || info.dwFileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY == 0 {
		return durable_told({dir = dir, fd = uintptr(handle), how = .Failed}) != .Failed
	}
	return durable_told({dir = dir, fd = uintptr(handle), how = handle_durable(handle)}) != .Failed
}

@(private)
dir_disk :: proc(dir: string) -> (disk: u64, ok: bool) {
	return
}
