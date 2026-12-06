package host

foreign import kernel32 "system:Kernel32.lib"

import win32 "core:sys/windows"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// On Windows a file another has open, without having let it be deleted, cannot be replaced; and one being replaced
// cannot be opened for a moment. So what is kept here is read letting it be replaced meanwhile, and a replacement
// waits a while for whoever else has it open (another process reading it, a scanner) rather than failing for them.
FILE_BUSY_WAIT :: 2 * time.Second // at most, as the clock says

// As FILE_BUSY_WAIT, but shorter, for a test, which holds a wait to the clock in less time than it takes: on its own
// thread, and only there; none set is FILE_BUSY_WAIT. Shared, the test's shorter wait was every thread's while it ran,
// and a test beside it, whose saves wait for others holding the file, gave one up after 200 ms of the 2 s it is owed
// (review_keeping_and_reading_at_once).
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

// The whole of a file, or false if there is none, or it could not be read.
read_file :: proc(path: string, allocator := context.allocator) -> (data: []byte, ok: bool) {
	read: Read
	data, read = read_file_said(path, allocator)
	return data, read == .Read
}

// Whether there is anything by a name (.Read), or certainly nothing (.Absent), or neither, as when the name could not be
// looked up, or a save has been putting a file in its place for FILE_BUSY_WAIT (see not_found): os.exists says false
// for all of those, which is no absence.
file_there :: proc(path: string) -> Read {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	start := time.tick_now()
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

// The whole of a file; or that there certainly is none (nothing by its name, nor a directory to hold it); or neither, a
// read that failed, as of a file another holds open past FILE_BUSY_WAIT, or that a save is putting in place that long
// (see not_found), one this process may not read, or a disk that fails, which is no file's absence.
read_file_said :: proc(path: string, allocator := context.allocator) -> (data: []byte, read: Read) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	handle := win32.INVALID_HANDLE_VALUE
	err: win32.DWORD
	start := time.tick_now()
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
		if !file_busy(err) || time.tick_since(start) >= busy_wait() {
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
	// Room for all of it and a byte more, made once: a read that fills the room finds out whether there is more, as
	// there is of a file that grew since, which is then given room too. One that shrank ends where it ends now.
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
		// Into what is reserved past the end, which slicing `out` would refuse: it holds only what is read so far.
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

// What to make of a file looked for by its name and not found. On NTFS a rename that replaces a file takes the name
// from that file first, and gives it to the one renamed only as it ends, which can be a hundred milliseconds later or
// more where the disk is busy: meanwhile the name finds nothing, though only one save of it is under way (tests/vanish).
// A save renames a staging file that it holds (see save), which keeps its own name until then. So there is certainly
// nothing by a name only where one look at its directory finds neither the file nor a save of it under way, as a staging
// file of it that is held says: one nobody holds was left behind (see staging.odin), and none will take the name.
// Otherwise it is looked for again (.Read), after a moment, until busy_wait from `start`, and no longer (.Failed, as of a
// file another holds that long): if it is there now, as by a rename that ended meanwhile, or by a link to nothing, which
// the name finds forever; or while a save is under way. So a file read while its first save is putting it in place is
// waited for too, as one replaced, and the read fails if that save takes longer: it is neither there nor certainly not.
@(private = "file")
not_found :: proc(path: string, start: time.Tick) -> Read {
	FIND_EX_INFO_BASIC :: 1
	FIND_EX_SEARCH_NAME_MATCH :: 0
	FIND_FIRST_EX_LARGE_FETCH :: 2
	if time.tick_since(start) >= busy_wait() {
		return .Failed
	}
	dir, base := filepath.split(path)
	// One look, at one moment: the names that begin with the file's, all in the one call that fetches the first, while
	// NTFS holds the directory, as a rename does to change it. A staging file keeps its name until the file renamed has
	// the name it replaces: seen at once as the one or the other, never as neither.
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
			return .Read // there now
		}
		// Of this file, not of another whose name begins with this one's, as roster.old's begins with roster's.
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

// Whether a staging file was left behind, as nobody holds it: a handle that lets nobody else write it is had, which it
// cannot be while a save's is open (STAGING_SHARE), which says so (ERROR_SHARING_VIOLATION). One gone since it was seen
// is not left: it may be in its place now. One that cannot be opened otherwise, as one being deleted, or one this
// process may not read, is no save's under way, as a save holds its staging file from its making to its renaming.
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

// Saves bytes as a new file, whole, only if there is none by its name: never in place of one, not even of one made
// meanwhile, of which `there` says. Written to a staging file of its own, flushed, and given the name by a rename that
// replaces nothing; and flushed again, as save does, for its new name.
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

// Saves bytes as a file, whole or not at all: written to a staging file of its own (see staging.odin), flushed, and put
// in its place. From its making to its renaming the staging file is held by one handle, which lets nobody else write it
// (see STAGING_SHARE): so that staging_clear removes none a save is writing, and what is renamed is what was written.
save :: proc(path: string, bytes: []byte) -> bool {
	whole := full_path(path) or_return // as a rename by handle takes it
	s := staging_make(path) or_return
	if write_file(s.handle, bytes) && handle_kept(s.handle) && rename_file(s.handle, whole) {
		// Its data written out before it takes the place, and its new name after, as MOVEFILE_WRITE_THROUGH does (see
		// dir_durable). Whatever the flush says, the file has its place now: it is not dropped.
		kept := handle_kept(s.handle)
		win32.CloseHandle(s.handle)
		return kept
	}
	staging_drop(s)
	return false
}

// What a save's handle lets others do with the file it holds, from its making as a staging file until it is closed,
// after it has its place and has been flushed there: read it, and replace it or delete it, but not write it. Once in
// place it is the file by that name, which a reader may read while it is flushed, and another save may replace, as a
// rename does elsewhere. It let nobody do anything: then a save that put a file in place kept every other save of that
// name out while it flushed, and a reader too, and two saves of one file in turn, each flushing, could keep a third
// out for all of FILE_BUSY_WAIT, as each looked only every so often (review_keeping_and_reading_at_once: on WING-PC
// with 160 threads spinning, a rename refused with ERROR_SHARING_VIOLATION for 2 s, 1 to 3 of 480 runs).
// So anyone may delete a staging file a save holds: a user deleting what looks left behind, or an older zspd's
// staging_clear, which deleted by name. That save then fails, at once (see rename_file), and nothing it was to replace
// is touched. This one's staging_clear deletes one only by a handle of its own that nobody else may share, which it
// cannot have while a save's handle is open.
@(private)
STAGING_SHARE :: win32.FILE_SHARE_READ | win32.FILE_SHARE_DELETE

// A staging file, made and held, until it is let go of: by its handle's being closed.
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
		// taken, though it was all but certain not to be
	}
	return
}

// Lets go of a staging file, and of what was written to it.
@(private)
staging_drop :: proc(s: Staging) {
	gone := File_Disposition_Info{delete = true}
	win32.SetFileInformationByHandle(s.handle, .FileDispositionInfo, &gone, size_of(gone))
	win32.CloseHandle(s.handle)
}

// Removes a staging file unless a save holds it: by a handle that shares nothing, which cannot be had while a save's
// handle is open, and keeps any from being opened until the file is gone. DeleteFileW would remove one a save holds,
// which lets it be deleted (STAGING_SHARE). The link itself, should it be one: never what it leads to.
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
	replace: win32.DWORD, // ReplaceIfExists, a BOOLEAN that shares its place with flags
	root:    win32.HANDLE,
	size:    win32.DWORD, // of the name, in bytes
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

// Puts the file a handle has open in another's place, whole: waiting a while, as long as the clock says, for whoever
// else has that open and does not let it be deleted. Whoever has it open letting it be deleted, as read_file does, keeps
// what they have open, where the system can (NTFS, since Windows 10 1709), as a rename does elsewhere; and is waited for
// where it cannot. Not for a file that is itself being deleted, by whoever: that is refused as if busy, and fails at once.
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
	start := time.tick_now()
	for {
		renamed: win32.BOOL
		if posix {
			info.replace = (REPLACE_IF_EXISTS if replace else 0) | POSIX_SEMANTICS
			renamed = win32.SetFileInformationByHandle(handle, FileRenameInfoEx, info, win32.DWORD(len(room) * 8))
		} else {
			info.replace = 1 if replace else 0 // ReplaceIfExists
			renamed = win32.SetFileInformationByHandle(handle, .FileRenameInfo, info, win32.DWORD(len(room) * 8))
		}
		if renamed {
			return true
		}
		err := win32.GetLastError()
		if posix && (err == win32.ERROR_INVALID_PARAMETER || err == win32.ERROR_NOT_SUPPORTED || err == win32.ERROR_INVALID_FUNCTION) {
			posix = false // not on this system or file system: as Windows always did, then
			continue
		}
		if !file_busy(err) || time.tick_since(start) >= busy_wait() || handle_deleted(handle) {
			return false
		}
		win32.Sleep(1) // which the system's tick may make longer: the time waited is what is counted
	}
}

// Whether the file a handle has open is being deleted: its name gone, or to go once the last handle on it is closed. A
// rename of one is refused with ERROR_ACCESS_DENIED, as one whose target another holds, and no wait ends that.
@(private = "file")
handle_deleted :: proc(handle: win32.HANDLE) -> bool {
	info: win32.FILE_STANDARD_INFO
	return bool(win32.GetFileInformationByHandleEx(handle, .FileStandardInfo, &info, size_of(info))) && bool(info.DeletePending)
}

File_Lock :: distinct win32.HANDLE

// Holds a file's lock against every other process that takes it, until let go of: blocking until it is free.
@(private)
file_lock :: proc(path: string, waiting: proc(path: string) = nil) -> (lock: File_Lock, ok: bool) {
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	// The link itself, should it be one, which is then refused: never followed to wherever it leads.
	handle := win32.CreateFileW(name, win32.GENERIC_READ | win32.GENERIC_WRITE, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE, nil, win32.OPEN_ALWAYS, win32.FILE_ATTRIBUTE_NORMAL | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		return
	}
	if !plain_file(handle) {
		win32.CloseHandle(handle)
		return
	}
	over: win32.OVERLAPPED
	// Had at once if it is free; else, said to be waited for, as it is.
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

// Whether what a handle has open is a file, and neither a link nor a directory.
@(private)
plain_file :: proc(handle: win32.HANDLE) -> bool {
	info: win32.BY_HANDLE_FILE_INFORMATION
	return bool(win32.GetFileInformationByHandle(handle, &info)) && info.dwFileAttributes & (win32.FILE_ATTRIBUTE_REPARSE_POINT | win32.FILE_ATTRIBUTE_DIRECTORY) == 0
}

// A store's directory held: see hold.odin.
Dir_Lock :: distinct win32.HANDLE

// Holds the lock file of a store's directory, made if there is none, without waiting; or says why not.
@(private)
dir_lock :: proc(path: string) -> (lock: Dir_Lock, held: Hold) {
	lock = Dir_Lock(win32.INVALID_HANDLE_VALUE)
	name := win32.utf8_to_wstring(path, context.temp_allocator)
	// Shared for reading and writing, as SQLite opens it, but never for deleting: a lock file removed while held, and made
	// again, would be held again by another. One someone else has open otherwise, as a scanner may, is waited for a while.
	// Writable, as a lock is held only of a file open to be written: one marked read-only is no longer.
	// Nothing is changed of what is no file, a directory or a link, which is refused as it is.
	if attributes := win32.GetFileAttributesW(name); attributes != win32.INVALID_FILE_ATTRIBUTES {
		if attributes & (win32.FILE_ATTRIBUTE_DIRECTORY | win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
			return lock, .Failed
		}
		if attributes & win32.FILE_ATTRIBUTE_READONLY != 0 && !win32.SetFileAttributesW(name, attributes & ~win32.FILE_ATTRIBUTE_READONLY) {
			return lock, .Unwritable
		}
	}
	handle := win32.INVALID_HANDLE_VALUE
	start := time.tick_now()
	for {
		// The link itself, should it be one, which is then refused: never followed to wherever it leads.
		handle = win32.CreateFileW(name, win32.GENERIC_READ | win32.GENERIC_WRITE, win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE, nil, win32.OPEN_ALWAYS, win32.FILE_ATTRIBUTE_NORMAL | win32.FILE_FLAG_OPEN_REPARSE_POINT, nil)
		if handle != win32.INVALID_HANDLE_VALUE || !file_busy(win32.GetLastError()) || time.tick_since(start) >= FILE_BUSY_WAIT {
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

// Whether what is at a path is on a file system shared with other machines, and what kind; and whether there is
// anything there to ask of.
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

// Where a directory is, as the system takes its path: where `..` is only ever taken as written, as it is by the system
// (GetFullPathNameW). For this turn.
dir_real :: proc(dir: string) -> (real: string, ok: bool) {
	if dir == "" {
		return // no path, which would be wherever the process happens to be, is no directory
	}
	whole, err := filepath.abs(dir, context.temp_allocator)
	return whole, err == nil
}

// The names in a directory, for this turn: as the system lists them, with nothing more asked of each.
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

// Lets go of a store's directory, its files being closed already.
dir_unlock :: proc(lock: Dir_Lock) {
	over := win32.OVERLAPPED {
		Offset = LOCK_AT,
	}
	win32.UnlockFileEx(win32.HANDLE(lock), 0, LOCK_SIZE, 0, &over)
	win32.CloseHandle(win32.HANDLE(lock))
}

// Whether a file is of another machine's: as the system says of the drive its path is on, a mapped one or a share; or as
// Node's fs.realpathSync.native finds it, by the path the system has for what was opened, through every link, which is a
// share's (\\?\UNC\server\share\...) for a file of another machine's.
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

// Streams at once, at most. Windows gives a process sockets until memory runs out, not by a count of descriptors.
@(private)
streams_most :: proc() -> int {
	return 1 << 20
}
