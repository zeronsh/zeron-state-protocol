#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
link_for_test :: proc(target, link: string) -> bool {
	return os.symlink(target, link) == nil
}

@(private)
read_only_for_test :: proc(path: string) -> bool {
	return posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IRGRP, .IROTH}) == .OK
}

@(private)
writable_for_test :: proc(path: string) -> bool {
	st: posix.stat_t
	ALL :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && st.st_mode & ALL == {.IRUSR, .IWUSR}
}

@(private)
read_only_still_for_test :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && .IWUSR not_in st.st_mode
}

@(private)
not_read_only_for_test :: proc(path: string) {
	posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
}

@(private)
Opening :: posix.FD

@(private)
opening_for_test :: proc {
	opening_of_dir_for_test,
	opening_of_start_for_test,
}

@(private)
opening_of_dir_for_test :: proc(lock: Dir_Lock) -> (again: Opening, ok: bool) {
	again = posix.dup(lock.fd)
	return again, again >= 0
}

@(private)
opening_of_start_for_test :: proc(lock: File_Lock) -> (again: Opening, ok: bool) {
	again = posix.dup(lock.fd)
	return again, again >= 0
}

@(private)
opening_close_for_test :: proc(o: Opening) {
	posix.close(o)
}

@(private)
held_for_test :: proc(path: string) -> (held: Opening, ok: bool) {
	held = posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC})
	return held, held >= 0
}

@(private)
held_a_moment_for_test :: proc(path: string) {
	if held, ok := held_for_test(path); ok {
		for start := time.tick_now(); time.tick_since(start) < time.Millisecond; {
		}
		opening_close_for_test(held)
	}
}

@(private)
start_free_for_test :: proc(dir: string) -> bool {
	fd := posix.open(strings.clone_to_cstring(file_in(dir, START_FILE), context.temp_allocator), {.RDWR, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	return flock(fd, LOCK_EX | LOCK_NB) == 0
}
