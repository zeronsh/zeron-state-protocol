#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sys/posix"

file_durable :: proc(f: ^os.File) -> bool {
	fd := posix.FD(os.fd(f))
	return durable_told({file = f, fd = uintptr(fd), how = fd_durable(fd)}) != .Failed
}

@(private)
fd_kept :: proc(fd: posix.FD) -> bool {
	return durable_told({fd = uintptr(fd), how = fd_durable(fd)}) != .Failed
}

dir_durable :: proc(dir: string) -> bool {
	return dir_synced(dir) != .Failed
}

dir_removed_durable :: proc(dir: string) -> bool {
	return dir_durable(dir)
}

@(private)
dir_disk :: proc(dir: string) -> (disk: u64, ok: bool) {
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(dir, context.temp_allocator), &st) != .OK {
		return
	}
	return u64(st.st_dev), true
}

@(private)
dir_synced :: proc(dir: string) -> Synced {
	path: [4097]byte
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
