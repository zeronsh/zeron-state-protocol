#+build !windows
package host

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

when ODIN_OS == .Darwin {
	foreign import libc "system:System"
} else {
	foreign import libc "system:c"
}

@(default_calling_convention = "c", private)
foreign libc {
	flock :: proc(fd: posix.FD, operation: i32) -> i32 ---
}

@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
LOCK_UN :: 8

read_file :: proc(path: string, allocator := context.allocator) -> (data: []byte, ok: bool) {
	err: os.Error
	data, err = os.read_entire_file(path, allocator)
	return data, err == nil
}

file_there :: proc(path: string) -> Read {
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK {
		return .Read
	}
	return .Absent if posix.errno() == .ENOENT else .Failed
}

read_file_said :: proc(path: string, allocator := context.allocator) -> (data: []byte, read: Read) {
	err: os.Error
	if data, err = os.read_entire_file(path, allocator); err == nil {
		return data, .Read
	}
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK && posix.errno() == .ENOENT {
		return nil, .Absent
	}
	return nil, .Failed
}

save_new :: proc(path: string, bytes: []byte) -> (made: bool, there: bool) {
	s := staging_make(path) or_return
	defer staging_drop(s)
	if !write_file(s.fd, bytes) || !fd_kept(s.fd) {
		return
	}
	name := strings.clone_to_cstring(path, context.temp_allocator)
	if !save_new_unlinked && posix.link(s.name, name) == .OK {
		return dir_durable(filepath.dir(path)), false
	}
	if !save_new_unlinked && posix.errno() == .EEXIST {
		return false, true
	}
	fd := open_file(name, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW})
	if fd < 0 {
		return false, posix.errno() == .EEXIST
	}
	ok := write_file(fd, bytes) && fd_kept(fd)
	posix.close(fd)
	if !ok {
		posix.unlink(name)
		return
	}
	return dir_durable(filepath.dir(path)), false
}

@(private, thread_local)
save_new_unlinked: bool

save :: proc(path: string, bytes: []byte) -> bool {
	s := staging_make(path) or_return
	ok := write_file(s.fd, bytes) && fd_kept(s.fd) && posix.rename(s.name, strings.clone_to_cstring(path, context.temp_allocator)) == 0
	if !ok {
		posix.unlink(s.name)
	}
	posix.close(s.fd)
	return ok && dir_durable(filepath.dir(path))
}

@(private)
Staging :: struct {
	fd:   posix.FD,
	name: cstring,
}

@(private)
staging_make :: proc(path: string) -> (s: Staging, ok: bool) {
	for _ in 0 ..< STAGING_TRIES {
		s.name = strings.clone_to_cstring(staging_name(path), context.temp_allocator)
		s.fd = open_file(s.name, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW})
		if s.fd < 0 {
			if posix.errno() == .EEXIST {
				continue
			}
			return
		}
		st: posix.stat_t
		if !lock_file(s.fd, LOCK_EX) || posix.fstat(s.fd, &st) != .OK {
			staging_drop(s)
			return
		}
		if st.st_nlink > 0 {
			return s, true
		}
		posix.close(s.fd)
	}
	return
}

@(private)
staging_drop :: proc(s: Staging) {
	posix.unlink(s.name)
	posix.close(s.fd)
}

@(private)
staging_remove_unheld :: proc(path: string) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := open_file(name, {.RDWR, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return
	}
	if flock(fd, LOCK_EX | LOCK_NB) == 0 {
		posix.unlink(name)
	}
	posix.close(fd)
}

@(private = "file")
open_file :: proc(name: cstring, flags: posix.O_Flags) -> (fd: posix.FD) {
	for {
		fd = posix.open(name, flags + {.CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
		if fd >= 0 || posix.errno() != .EINTR {
			return
		}
	}
}

@(private)
lock_file :: proc(fd: posix.FD, operation: i32) -> bool {
	for {
		if flock(fd, operation) == 0 {
			return true
		}
		if posix.errno() != .EINTR {
			return false
		}
	}
}

@(private = "file")
write_file :: proc(fd: posix.FD, bytes: []byte) -> bool {
	for rest := bytes; len(rest) > 0; {
		n := posix.write(fd, raw_data(rest), uint(len(rest)))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false
		}
		rest = rest[n:]
	}
	return true
}

File_Lock :: struct {
	fd:  posix.FD,
	pid: posix.pid_t,
}

@(private)
file_lock :: proc(path: string, waiting: proc(path: string) = nil) -> (lock: File_Lock, ok: bool) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := open_file(name, {.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return
	}
	if waiting != nil && !lock_file(fd, LOCK_EX | LOCK_NB) {
		if posix.errno() != .EWOULDBLOCK {
			posix.close(fd)
			return
		}
		waiting(path)
	} else if waiting != nil {
		return {fd, posix.getpid()}, true
	}
	if !lock_file(fd, LOCK_EX) {
		posix.close(fd)
		return
	}
	return {fd, posix.getpid()}, true
}

@(private)
file_unlock :: proc(lock: File_Lock) {
	if lock.pid == posix.getpid() {
		flock_let_go(lock.fd)
	}
	posix.close(lock.fd)
}

@(private)
flock_let_go :: proc(fd: posix.FD) {
	for flock(fd, LOCK_UN) != 0 && posix.errno() == .EINTR {
	}
}

Dir_Lock :: struct {
	fd:  posix.FD,
	pid: posix.pid_t,
}

@(private)
dir_lock :: proc(path: string) -> (lock: Dir_Lock, held: Hold) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := open_file(name, {.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		#partial switch posix.errno() {
		case .EACCES, .EPERM:
			st: posix.stat_t
			if posix.lstat(name, &st) == .OK && posix.S_ISREG(st.st_mode) && posix.chmod(name, {.IRUSR, .IWUSR}) == .OK {
				fd = open_file(name, {.RDWR, .CLOEXEC, .NOFOLLOW})
			}
			if fd < 0 {
				return {fd = -1}, .Unwritable
			}
		case .EROFS:
			return {fd = -1}, .Unwritable
		case:
			return {fd = -1}, .Failed
		}
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
		posix.close(fd)
		return {fd = -1}, .Failed
	}
	if st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} != {} {
		posix.fchmod(fd, {.IRUSR, .IWUSR})
	}
	if held = lock_held(fd); held != .Held {
		posix.close(fd)
		return {fd = -1}, held
	}
	return {fd, posix.getpid()}, .Held
}

dir_real :: proc(dir: string) -> (real: string, ok: bool) {
	if dir == "" {
		return
	}
	resolve :: proc(path: string) -> (real: string, there: bool, ok: bool) {
		resolved := posix.realpath(strings.clone_to_cstring(path, context.temp_allocator))
		if resolved == nil {
			return "", false, posix.errno() == .ENOENT
		}
		defer posix.free(rawptr(resolved))
		return strings.clone(string(resolved), context.temp_allocator), true, true
	}
	there: bool
	if real, there = resolve(dir) or_return; there {
		return real, true
	}
	if real, there = resolve("/" if strings.has_prefix(dir, "/") else ".") or_return; !there {
		return
	}
	made := make([dynamic]string, context.temp_allocator)
	for part in strings.split(dir, "/", context.temp_allocator) {
		switch part {
		case "", ".":
		case "..":
			if len(made) > 0 {
				pop(&made)
			} else {
				real = filepath.dir(real)
			}
		case:
			if len(made) > 0 {
				append(&made, part)
				continue
			}
			next, found := resolve(file_in(real, part)) or_return
			if found {
				real = next
			} else {
				append(&made, part)
			}
		}
	}
	for part in made {
		real = file_in(real, part)
	}
	return real, true
}

@(private)
dir_names :: proc(dir: string) -> []string {
	d := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if d == nil {
		return nil
	}
	defer posix.closedir(d)
	names := make([dynamic]string, context.temp_allocator)
	for {
		e := posix.readdir(d)
		if e == nil {
			return names[:]
		}
		append(&names, strings.clone(string(cstring(raw_data(e.d_name[:]))), context.temp_allocator))
	}
}

dir_unlock :: proc(lock: Dir_Lock) {
	if lock.pid == posix.getpid() {
		lock_let_go(lock.fd)
	}
	posix.close(lock.fd)
}

DESCRIPTORS_KEPT :: 128

@(private)
streams_most :: proc() -> int {
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) != .OK || limit.rlim_cur == posix.RLIM_INFINITY || limit.rlim_cur > 1 << 20 {
		return 1 << 20
	}
	n := int(limit.rlim_cur)
	return max(n - DESCRIPTORS_KEPT, n / 2)
}
