package host

foreign import kernel32 "system:Kernel32.lib"

import win32 "core:sys/windows"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

FILE_BUSY_WAIT :: 2 * time.Second

@(private, thread_local)
file_busy_wait: time.Duration

@(private = "file")
busy_wait :: proc() -> time.Duration {
	return file_busy_wait if file_busy_wait > 0 else FILE_BUSY_WAIT
}

@(private)
file_busy :: proc(err: win32.DWORD) -> bool {
	return err == win32.ERROR_ACCESS_DENIED || err == win32.ERROR_SHARING_VIOLATION
}

read_file :: proc(path: string, allocator := context.allocator) -> (data: []byte, ok: bool) {
	read: Read
	data, read = read_file_said(path, allocator)
	return data, read == .Read
}

file_there :: proc(path: string) -> Read {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	start := tick_now()
	for {
		if win32.GetFileAttributesW(name) != win32.INVALID_FILE_ATTRIBUTES {
			return .Read
		}
		switch win32.GetLastError() {
		case win32.ERROR_FILE_NOT_FOUND:
			if looked := not_found(path, start); looked != .Read {
				return looked
			}
		case win32.ERROR_PATH_NOT_FOUND:
			return .Absent
		case:
			return .Failed
		}
	}
}

read_file_said :: proc(path: string, allocator := context.allocator) -> (data: []byte, read: Read) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	handle := win32.INVALID_HANDLE_VALUE
	err: win32.DWORD
	start := tick_now()
	for {
		handle = win32.CreateFileW(name, win32.GENERIC_READ, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE, nil, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL, nil)
		if handle != win32.INVALID_HANDLE_VALUE {
			break
		}
		err = win32.GetLastError()
		if err == win32.ERROR_FILE_NOT_FOUND {
			if looked := not_found(path, start); looked != .Read {
				return nil, looked
			}
			continue
		}
		if !file_busy(err) || tick_since(start) >= busy_wait() {
			break
		}
		win32.Sleep(1)
	}
	if handle == win32.INVALID_HANDLE_VALUE {
		return nil, .Absent if err == win32.ERROR_PATH_NOT_FOUND else .Failed
	}
	defer win32.CloseHandle(handle)
	read = .Failed
	size: win32.LARGE_INTEGER
	if !win32.GetFileSizeEx(handle, &size) || size < 0 {
		return
	}
	out := make([dynamic]byte, allocator)
	if non_zero_reserve(&out, int(size) + 1) != nil {
		return
	}
	for {
		if len(out) == cap(out) && non_zero_reserve(&out, 2 * cap(out)) != nil {
			delete(out)
			return
		}
		n: win32.DWORD
		room := min(cap(out) - len(out), 1 << 30)
		if !win32.ReadFile(handle, &raw_data(out)[len(out)], win32.DWORD(room), &n, nil) {
			delete(out)
			return
		}
		if n == 0 {
			return out[:], .Read
		}
		non_zero_resize(&out, len(out) + int(n))
	}
}

@(private = "file")
not_found :: proc(path: string, start: time.Tick) -> Read {
	FIND_EX_INFO_BASIC :: 1
	FIND_EX_SEARCH_NAME_MATCH :: 0
	FIND_FIRST_EX_LARGE_FETCH :: 2
	if tick_since(start) >= busy_wait() {
		return .Failed
	}
	dir, base := filepath.split(path)
	pattern := win32.utf8_to_wstring(strings.concatenate({path, "*"}, context.temp_allocator), context.temp_allocator)
	found: win32.WIN32_FIND_DATAW
	find := FindFirstFileExW(pattern, FIND_EX_INFO_BASIC, &found, FIND_EX_SEARCH_NAME_MATCH, nil, FIND_FIRST_EX_LARGE_FETCH)
	if find == win32.INVALID_HANDLE_VALUE {
		err := win32.GetLastError()
		return .Absent if err == win32.ERROR_FILE_NOT_FOUND || err == win32.ERROR_PATH_NOT_FOUND else .Failed
	}
	defer win32.FindClose(find)
	staged := make([dynamic]string, context.temp_allocator)
	for {
		name, _ := win32.wstring_to_utf8(cstring16(&found.cFileName[0]), -1, context.temp_allocator)
		if strings.equal_fold(name, base) {
			win32.Sleep(1)
			return .Read
		}
		if len(name) == len(base) + len(".") + STAGING_DRAWN + len(STAGING_SUFFIX) && strings.equal_fold(name[:len(base)], base) && staging_named(name) {
			append(&staged, name)
		}
		if !win32.FindNextFileW(find, &found) {
			if win32.GetLastError() != win32.ERROR_NO_MORE_FILES {
				return .Failed
			}
			break
		}
	}
	for name in staged {
		if !staging_left(file_in(dir, name)) {
			win32.Sleep(1)
			return .Read
		}
	}
	return .Absent
}

@(private = "file")
staging_left :: proc(path: string) -> bool {
	handle := win32.CreateFileW(win32.utf8_to_wstring(path, context.temp_allocator), win32.GENERIC_READ, win32.FILE_SHARE_READ | win32.FILE_SHARE_DELETE, nil, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		switch win32.GetLastError() {
		case win32.ERROR_SHARING_VIOLATION, win32.ERROR_FILE_NOT_FOUND:
			return false
		}
		return true
	}
	win32.CloseHandle(handle)
	return true
}

save_new :: proc(path: string, bytes: []byte) -> (made: bool, there: bool) {
	whole := full_path(path) or_return
	s := staging_make(path) or_return
	if write_file(s.handle, bytes) && handle_kept(s.handle) {
		if rename_file(s.handle, whole, replace = false) {
			kept := handle_kept(s.handle)
			win32.CloseHandle(s.handle)
			return kept, false
		}
		err := win32.GetLastError()
		there = err == win32.ERROR_ALREADY_EXISTS || err == win32.ERROR_FILE_EXISTS
	}
	staging_drop(s)
	return false, there
}

save :: proc(path: string, bytes: []byte) -> bool {
	whole := full_path(path) or_return
	s := staging_make(path) or_return
	if write_file(s.handle, bytes) && handle_kept(s.handle) && rename_file(s.handle, whole) {
		kept := handle_kept(s.handle)
		win32.CloseHandle(s.handle)
		return kept
	}
	staging_drop(s)
	return false
}

@(private)
STAGING_SHARE :: win32.FILE_SHARE_READ | win32.FILE_SHARE_DELETE

@(private)
Staging :: struct {
	handle: win32.HANDLE,
}

@(private)
staging_make :: proc(path: string) -> (s: Staging, ok: bool) {
	for _ in 0 ..< STAGING_TRIES {
		name := win32.utf8_to_wstring(staging_name(path), context.temp_allocator)
		s.handle = win32.CreateFileW(name, win32.GENERIC_WRITE | win32.DELETE, STAGING_SHARE, nil, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, nil)
		if s.handle != win32.INVALID_HANDLE_VALUE {
			return s, true
		}
		if err := win32.GetLastError(); err != win32.ERROR_FILE_EXISTS && err != win32.ERROR_ALREADY_EXISTS {
			return
		}
	}
	return
}

@(private)
staging_drop :: proc(s: Staging) {
	gone := File_Disposition_Info{delete = true}
	win32.SetFileInformationByHandle(s.handle, .FileDispositionInfo, &gone, size_of(gone))
	win32.CloseHandle(s.handle)
}

@(private)
staging_remove_unheld :: proc(path: string) {
	handle := win32.CreateFileW(win32.utf8_to_wstring(path, context.temp_allocator), win32.DELETE, 0, nil, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		return
	}
	gone := File_Disposition_Info{delete = true}
	win32.SetFileInformationByHandle(handle, .FileDispositionInfo, &gone, size_of(gone))
	win32.CloseHandle(handle)
}

@(private = "file")
File_Disposition_Info :: struct {
	delete: win32.BOOLEAN,
}

@(private = "file")
File_Rename_Info :: struct {
	replace: win32.DWORD,
	root:    win32.HANDLE,
	size:    win32.DWORD,
	name:    [1]u16,
}

@(private)
full_path :: proc(path: string) -> (whole: []u16, ok: bool) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	n := win32.GetFullPathNameW(name, 0, nil, nil)
	if n == 0 {
		return
	}
	whole = make([]u16, n, context.temp_allocator)
	got := win32.GetFullPathNameW(name, n, cstring16(raw_data(whole)), nil)
	if got == 0 || got >= n {
		return
	}
	return whole[:got], true
}

@(private = "file")
write_file :: proc(handle: win32.HANDLE, bytes: []byte) -> bool {
	for at := 0; at < len(bytes); {
		n: win32.DWORD
		if !win32.WriteFile(handle, raw_data(bytes[at:]), win32.DWORD(min(len(bytes) - at, 1 << 30)), &n, nil) {
			return false
		}
		at += int(n)
	}
	return true
}

@(private)
rename_file :: proc(handle: win32.HANDLE, to: []u16, replace := true) -> bool {
	FileRenameInfoEx :: win32.FILE_INFO_BY_HANDLE_CLASS(22)
	REPLACE_IF_EXISTS :: 0x1
	POSIX_SEMANTICS :: 0x2
	room := make([]u64, (size_of(File_Rename_Info) + len(to) * 2 + 7) / 8, context.temp_allocator)
	info := (^File_Rename_Info)(raw_data(room))
	info.size = win32.DWORD(len(to) * 2)
	copy(([^]u16)(&info.name)[:len(to)], to)
	posix := true
	start := tick_now()
	for {
		renamed: win32.BOOL
		if posix {
			info.replace = (REPLACE_IF_EXISTS if replace else 0) | POSIX_SEMANTICS
			renamed = win32.SetFileInformationByHandle(handle, FileRenameInfoEx, info, win32.DWORD(len(room) * 8))
		} else {
			info.replace = 1 if replace else 0
			renamed = win32.SetFileInformationByHandle(handle, .FileRenameInfo, info, win32.DWORD(len(room) * 8))
		}
		if renamed {
			return true
		}
		err := win32.GetLastError()
		if posix && (err == win32.ERROR_INVALID_PARAMETER || err == win32.ERROR_NOT_SUPPORTED || err == win32.ERROR_INVALID_FUNCTION) {
			posix = false
			continue
		}
		if !file_busy(err) || tick_since(start) >= busy_wait() || handle_deleted(handle) {
			return false
		}
		win32.Sleep(1)
	}
}

@(private = "file")
handle_deleted :: proc(handle: win32.HANDLE) -> bool {
	info: win32.FILE_STANDARD_INFO
	return bool(win32.GetFileInformationByHandleEx(handle, .FileStandardInfo, &info, size_of(info))) && bool(info.DeletePending)
}

File_Lock :: distinct win32.HANDLE

@(private)
file_lock :: proc(path: string, waiting: proc(path: string) = nil) -> (lock: File_Lock, ok: bool) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	handle := win32.CreateFileW(name, win32.GENERIC_READ | win32.GENERIC_WRITE, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE, nil, win32.OPEN_ALWAYS, win32.FILE_ATTRIBUTE_NORMAL | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		return
	}
	if !plain_file(handle) {
		win32.CloseHandle(handle)
		return
	}
	over: win32.OVERLAPPED
	if waiting != nil {
		if win32.LockFileEx(handle, win32.LOCKFILE_EXCLUSIVE_LOCK | win32.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &over) {
			return File_Lock(handle), true
		}
		if win32.GetLastError() != win32.ERROR_LOCK_VIOLATION {
			win32.CloseHandle(handle)
			return
		}
		waiting(path)
		over = {}
	}
	if !win32.LockFileEx(handle, win32.LOCKFILE_EXCLUSIVE_LOCK, 0, 1, 0, &over) {
		win32.CloseHandle(handle)
		return
	}
	return File_Lock(handle), true
}

@(private)
plain_file :: proc(handle: win32.HANDLE) -> bool {
	info: win32.BY_HANDLE_FILE_INFORMATION
	return bool(win32.GetFileInformationByHandle(handle, &info)) && info.dwFileAttributes & (win32.FILE_ATTRIBUTE_REPARSE_POINT | win32.FILE_ATTRIBUTE_DIRECTORY) == 0
}

Dir_Lock :: distinct win32.HANDLE

@(private)
dir_lock :: proc(path: string) -> (lock: Dir_Lock, held: Hold) {
	lock = Dir_Lock(win32.INVALID_HANDLE_VALUE)
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	if attributes := win32.GetFileAttributesW(name); attributes != win32.INVALID_FILE_ATTRIBUTES {
		if attributes & (win32.FILE_ATTRIBUTE_DIRECTORY | win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
			return lock, .Failed
		}
		if attributes & win32.FILE_ATTRIBUTE_READONLY != 0 && !win32.SetFileAttributesW(name, attributes & ~win32.FILE_ATTRIBUTE_READONLY) {
			return lock, .Unwritable
		}
	}
	handle := win32.INVALID_HANDLE_VALUE
	start := tick_now()
	for {
		handle = win32.CreateFileW(name, win32.GENERIC_READ | win32.GENERIC_WRITE, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE, nil, win32.OPEN_ALWAYS, win32.FILE_ATTRIBUTE_NORMAL | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
		if handle != win32.INVALID_HANDLE_VALUE || !file_busy(win32.GetLastError()) || tick_since(start) >= FILE_BUSY_WAIT {
			break
		}
		win32.Sleep(1)
	}
	if handle == win32.INVALID_HANDLE_VALUE {
		return lock, .Unwritable if win32.GetLastError() == win32.ERROR_ACCESS_DENIED else .Failed
	}
	if !plain_file(handle) {
		win32.CloseHandle(handle)
		return lock, .Failed
	}
	over := win32.OVERLAPPED {
		Offset = LOCK_AT,
	}
	if !win32.LockFileEx(handle, win32.LOCKFILE_EXCLUSIVE_LOCK | win32.LOCKFILE_FAIL_IMMEDIATELY, 0, LOCK_SIZE, 0, &over) {
		err := win32.GetLastError()
		win32.CloseHandle(handle)
		return lock, .In_Use if err == win32.ERROR_LOCK_VIOLATION else .Failed
	}
	return Dir_Lock(handle), .Held
}

@(private)
path_remote :: proc(path: string) -> (remote: bool, kind: string, found: bool) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	handle := win32.CreateFileW(name, win32.FILE_READ_ATTRIBUTES, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE, nil, win32.OPEN_EXISTING, win32.FILE_FLAG_BACKUP_SEMANTICS, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		return
	}
	defer win32.CloseHandle(handle)
	return file_remote(name, handle), "a network share", true
}

dir_real :: proc(dir: string) -> (real: string, ok: bool) {
	if dir == "" {
		return
	}
	whole, err := filepath.abs(dir, context.temp_allocator)
	return whole, err == nil
}

@(private)
dir_names :: proc(dir: string) -> []string {
	files, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return nil
	}
	names := make([]string, len(files), context.temp_allocator)
	for f, i in files {
		names[i] = f.name
	}
	return names
}

dir_unlock :: proc(lock: Dir_Lock) {
	over := win32.OVERLAPPED {
		Offset = LOCK_AT,
	}
	win32.UnlockFileEx(win32.HANDLE(lock), 0, LOCK_SIZE, 0, &over)
	win32.CloseHandle(win32.HANDLE(lock))
}

@(private)
file_remote :: proc(name: cstring16, handle: win32.HANDLE) -> bool {
	DRIVE_REMOTE :: 4
	VOLUME_NAME_DOS :: 0
	n := win32.GetFinalPathNameByHandleW(handle, nil, 0, VOLUME_NAME_DOS)
	if n > 0 {
		final := make([]u16, n, context.temp_allocator)
		got := win32.GetFinalPathNameByHandleW(handle, cstring16(raw_data(final)), n, VOLUME_NAME_DOS)
		if got > 0 && got < n && unc(final[:got]) {
			return true
		}
	}
	room: [win32.MAX_PATH + 1]u16
	return bool(GetVolumePathNameW(name, cstring16(raw_data(room[:])), len(room))) && GetDriveTypeW(cstring16(raw_data(room[:]))) == DRIVE_REMOTE
}

@(private = "file")
unc :: proc(path: []u16) -> bool {
	UNC :: `\\?\UNC\`
	if len(path) < len(UNC) {
		return false
	}
	for c, i in transmute([]u8)string(UNC) {
		upper := path[i] - 32 if path[i] >= 'a' && path[i] <= 'z' else path[i]
		if upper != u16(c) {
			return false
		}
	}
	return true
}

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	FindFirstFileExW :: proc(lpFileName: cstring16, fInfoLevelId: i32, lpFindFileData: rawptr, fSearchOp: i32, lpSearchFilter: rawptr, dwAdditionalFlags: win32.DWORD) -> win32.HANDLE ---
	GetVolumePathNameW :: proc(lpszFileName: cstring16, lpszVolumePathName: cstring16, cchBufferLength: win32.DWORD) -> win32.BOOL ---
	GetDriveTypeW :: proc(lpRootPathName: cstring16) -> win32.UINT ---
}

@(private)
file_unlock :: proc(lock: File_Lock) {
	over: win32.OVERLAPPED
	win32.UnlockFileEx(win32.HANDLE(lock), 0, 1, 0, &over)
	win32.CloseHandle(win32.HANDLE(lock))
}

@(private)
streams_most :: proc() -> int {
	return 1 << 20
}
