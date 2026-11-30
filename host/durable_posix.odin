#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sys/posix"

// What every sync made for durability calls, of a file of core:os's, whichever thread makes it, the loop's or the
// host's disk thread's: so that what is said to be kept is kept through a loss of power, as SPEC says (see fd_durable).
file_durable :: proc(f: ^os.File) -> bool {
	fd := posix.FD(os.fd(f))
	return durable_told({file = f, fd = uintptr(fd), how = fd_durable(fd)}) != .Failed
}

// The same, of a file by its descriptor alone, as save has it.
@(private)
fd_kept :: proc(fd: posix.FD) -> bool {
	return durable_told({fd = uintptr(fd), how = fd_durable(fd)}) != .Failed
}

// A directory, kept as it is now: the names made or changed in it, which a sync of the file named does not keep.
dir_durable :: proc(dir: string) -> bool {
	return dir_synced(dir) != .Failed
}

// A directory's names removed, kept removed: by its sync, as any name of it is (see durable_windows.odin).
dir_removed_durable :: proc(dir: string) -> bool {
	return dir_durable(dir)
}

// Which file system a directory is on, as stat says.
@(private)
dir_disk :: proc(dir: string) -> (disk: u64, ok: bool) {
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(dir, context.temp_allocator), &st) != .OK {
		return
	}
	return u64(st.st_dev), true
}

// Takes nothing of any allocator: the host's disk thread makes it too, whose temporary allocator nothing frees.
@(private)
dir_synced :: proc(dir: string) -> Synced {
	path: [4097]byte // a path as long as any system here opens, and its NUL
	at := dir if dir != "" else "."
	if len(at) >= len(path) {
		return durable_told({dir = dir, fd = uintptr(max(uint)), how = .Failed})
	}
	copy(path[:], at)
	name := cstring(raw_data(path[:]))
	fd: posix.FD
	for {
		fd = posix.open(name, {.CLOEXEC, .DIRECTORY})
		if fd >= 0 || posix.errno() != .EINTR {
			break
		}
	}
	if fd < 0 {
		return durable_told({dir = dir, fd = uintptr(max(uint)), how = .Failed})
	}
	defer posix.close(fd)
	return durable_told({dir = dir, fd = uintptr(fd), how = fd_durable(fd)})
}
