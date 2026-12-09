#+build !windows
package forked

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../../host"

@(test)
forked_lets_go_of_nothing_its_parent_holds :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-forked-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	lock, held, _ := host.dir_try(dir)
	if !testing.expectf(t, held == .Held, "not held: %v", held) {
		return
	}
	defer host.dir_unlock(lock)
	start, starting := host.dir_starting(dir)
	if !testing.expect(t, starting) {
		return
	}
	defer host.dir_started(start)
	child := posix.fork()
	if child == 0 {
		host.dir_unlock(lock)
		host.dir_started(start)
		posix._exit(0)
	}
	if !testing.expect(t, child > 0, "could not fork") {
		return
	}
	status: i32
	for posix.waitpid(child, &status, {}) < 0 && posix.errno() == .EINTR {
	}
	_, again, _ := host.dir_try(dir)
	testing.expectf(t, again == .In_Use, "a directory its child let go of is not held by the process holding it: %v", again)
	testing.expect(t, !start_free(dir), "a node's start its child let go of is not held by the process holding it")
}

@(private = "file")
start_free :: proc(dir: string) -> bool {
	LOCK_EX :: 2
	LOCK_NB :: 4
	path := strings.concatenate({dir, "/", host.START_FILE}, context.temp_allocator)
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.RDWR, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	return flock(fd, LOCK_EX | LOCK_NB) == 0
}

when ODIN_OS == .Darwin {
	foreign import libc "system:System"
} else {
	foreign import libc "system:c"
}

@(default_calling_convention = "c", private = "file")
foreign libc {
	flock :: proc(fd: posix.FD, operation: i32) -> i32 ---
}
