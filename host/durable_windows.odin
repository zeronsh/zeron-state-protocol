#+build windows
package host

import "core:os"
import win32 "core:sys/windows"

// What every sync made for durability here calls: so that what is said to be kept is kept through a loss of power, as
// SPEC says. FlushFileBuffers, which core:os's sync is too, on the handle core:os opened, which asks for no write-through or
// unbuffered I/O (FILE_FLAG_WRITE_THROUGH, FILE_FLAG_NO_BUFFERING), so that nothing but the flush writes the file out:
// its data and what the system knows of it, metadata being cached until the file is flushed, and the drive's own cache
// after, which every drive made for Windows 8 and since writes out when told (FLUSH CACHE).
file_durable :: proc(f: ^os.File) -> bool {
	handle := win32.HANDLE(os.fd(f))
	return durable_told({file = f, fd = uintptr(handle), how = handle_durable(handle)}) != .Failed
}

// The same, of a file by its handle alone, as save has it.
@(private)
handle_kept :: proc(handle: win32.HANDLE) -> bool {
	return durable_told({fd = uintptr(handle), how = handle_durable(handle)}) != .Failed
}

@(private)
handle_durable :: proc(handle: win32.HANDLE) -> Synced {
	return .Fsync if win32.FlushFileBuffers(handle) else .Failed
}

// A directory's names, kept: here by the files' own flushes, not the directory's. A flush writes out a file's data and
// what the system holds of it, metadata being cached until the file is flushed or written through ("File Caching");
// a rename is made durable so by MoveFileEx's MOVEFILE_WRITE_THROUGH, which flushes the file moved once it has moved, as
// save does by hand of a file renamed by its handle. A directory made (dir_make) is a change NTFS writes to its journal
// of metadata before any made in it, and a flush of a file writes the journal out through that file's own changes, and
// so through every one before them: a directory is kept by the first flush of a file made in it since, which comes
// before anything there is said to be kept. A file system with no such journal, FAT or exFAT, keeps a name no surer than
// its cached directory is written out, whenever that is. A directory's own flush ([MS-FSA] 2.1.5.7) is a whole other
// write, and slow where the disk is (on CI's, after every save, it doubled what the end-to-end tests took): it is made
// only for what no file's flush is sure to keep, names removed (dir_removed_durable).
dir_durable :: proc(dir: string) -> bool {
	return os.is_dir(dir if dir != "" else ".") // nothing kept of a file in its place, which POSIX's O_DIRECTORY fails on as this does
}

// A directory's names removed, kept removed: by a flush of the directory itself, which on NTFS "ensures that the
// directory structure is persisted" ([MS-FSA] 2.1.5.7; other file systems take it as done), through a handle of its own
// open to be written, as a flush must be. No file's flush is sure to: one flushes the journal only through its own last
// change, which may come before the removal, as of a segment cut to the length it had, or there may be no file to flush,
// the segment cut to nothing not being there. Made only when a segment was removed, which is seldom (see disk_names).
dir_removed_durable :: proc(dir: string) -> bool {
	// Taking nothing of any allocator: the host's disk thread makes it too, whose temporary allocator nothing frees.
	path: [32768]u16 // as long as any path there, and its NUL
	name := win32.utf8_to_wstring(path[:], dir if dir != "" else ".")
	share := u32(win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE)
	handle := win32.CreateFileW(name, win32.GENERIC_WRITE, share, nil, win32.OPEN_EXISTING, win32.FILE_FLAG_BACKUP_SEMANTICS, nil)
	if handle == win32.INVALID_HANDLE_VALUE {
		return durable_told({dir = dir, fd = uintptr(handle), how = .Failed}) != .Failed
	}
	defer win32.CloseHandle(handle)
	// The handle opens a file as readily as a directory, and would flush it: what it opened is asked, as POSIX's
	// O_DIRECTORY asks as it opens, so that nothing in a directory's place is taken for it.
	info: win32.BY_HANDLE_FILE_INFORMATION
	if !win32.GetFileInformationByHandle(handle, &info) || info.dwFileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY == 0 {
		return durable_told({dir = dir, fd = uintptr(handle), how = .Failed}) != .Failed
	}
	return durable_told({dir = dir, fd = uintptr(handle), how = handle_durable(handle)}) != .Failed
}

// Which file system a directory is on: not asked here, where no directory is synced but for names removed.
@(private)
dir_disk :: proc(dir: string) -> (disk: u64, ok: bool) {
	return
}
