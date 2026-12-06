#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// A link at `link` to `target`, for a test: whether it could be made.
@(private)
link_for_test :: proc(target, link: string) -> bool {
	return os.symlink(target, link) == nil
}

// A file made read-only, for a test, as Unix does: readable by everyone, and writable by nobody.
@(private)
read_only_for_test :: proc(path: string) -> bool {
	return posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IRGRP, .IROTH}) == .OK
}

// Whether a file is readable and writable by its owner alone.
@(private)
writable_for_test :: proc(path: string) -> bool {
	st: posix.stat_t
	ALL :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && st.st_mode & ALL == {.IRUSR, .IWUSR}
}

// Whether a file or directory is writable by nobody still; and makes it its owner's to write again.
@(private)
read_only_still_for_test :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && .IWUSR not_in st.st_mode
}

@(private)
not_read_only_for_test :: proc(path: string) {
	posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
}

// What a lock is held by, for a test: its file's opening.
@(private)
Opening :: posix.FD

// The opening a lock is held by, had again, for a test: as a process forked has it until it execs, and anything that
// looks at what this process has open has it a moment.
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

// A file opened to be read, for a test, as another process opens one: which keeps nothing from replacing it here.
@(private)
held_for_test :: proc(path: string) -> (held: Opening, ok: bool) {
	held = posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC})
	return held, held >= 0
}

// A file held as a reader holds one while it reads it (held_for_test): for a moment by the clock.
@(private)
held_a_moment_for_test :: proc(path: string) {
	if held, ok := held_for_test(path); ok {
		for start := time.tick_now(); time.tick_since(start) < time.Millisecond; {
		}
		opening_close_for_test(held)
	}
}

// Whether no node is starting in a directory, nor any command holding it a while: without waiting for one that is.
@(private)
start_free_for_test :: proc(dir: string) -> bool {
	fd := posix.open(strings.clone_to_cstring(file_in(dir, START_FILE), context.temp_allocator), {.RDWR, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	return flock(fd, LOCK_EX | LOCK_NB) == 0
}
