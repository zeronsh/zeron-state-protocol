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
	// Not POSIX, but in every system's C library here: a lock held by an open file, not by a process, so that two in one
	// process exclude each other, and let go of when that is closed, and not when another file of the process on it is.
	flock :: proc(fd: posix.FD, operation: i32) -> i32 ---
}

@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
LOCK_UN :: 8

// The whole of a file, or false if there is none.
read_file :: proc(path: string, allocator := context.allocator) -> (data: []byte, ok: bool) {
	err: os.Error
	data, err = os.read_entire_file(path, allocator)
	return data, err == nil
}

// Whether there is anything by a name (.Read), or certainly nothing (.Absent), or neither, as when the name could not be
// looked up (EACCES on the way to it, EIO, ENOTDIR, ELOOP): os.exists says false for all of those, which is no
// absence. Asked of the name alone, which takes no descriptor.
file_there :: proc(path: string) -> Read {
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK {
		return .Read
	}
	return .Absent if posix.errno() == .ENOENT else .Failed
}

// The whole of a file; or that there certainly is none (nothing by its name, nor a link that leads nowhere); or neither,
// a read that failed, as of a file this process may not read or a disk that fails, which is no file's absence.
read_file_said :: proc(path: string, allocator := context.allocator) -> (data: []byte, read: Read) {
	err: os.Error
	if data, err = os.read_entire_file(path, allocator); err == nil {
		return data, .Read
	}
	// Asked of the name alone, which takes no descriptor: so a process out of them is not told there is none.
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK && posix.errno() == .ENOENT {
		return nil, .Absent
	}
	return nil, .Failed
}

// Saves bytes as a new file, whole, only if there is none by its name: never in place of one, not even of one made
// meanwhile, of which `there` says. Written to a staging file of its own, synced, and given the name too (a link), which
// fails if the name is taken; the staging name is then let go of, and the file's new name kept. On a file system with no
// links (FAT, exFAT, SMB without Unix extensions), made by its name at once instead (O_EXCL), which fails as surely if
// the name is taken: a save cut short there by a crash leaves the file short, which its reader refuses, never replaces.
save_new :: proc(path: string, bytes: []byte) -> (made: bool, there: bool) {
	s := staging_make(path) or_return
	defer staging_drop(s) // the staging name alone: once linked, the file is the new name's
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
		posix.unlink(name) // made by this save alone, as O_EXCL says: nobody else's to lose
		return
	}
	return dir_durable(filepath.dir(path)), false
}

// Whether save_new is to do without links, as on a file system that has none: for a test, and the test's thread's alone,
// so no other test running beside it is changed.
@(private, thread_local)
save_new_unlinked: bool

// Saves bytes as a file, whole or not at all: written to a staging file of its own (see staging.odin), synced, and put
// in its place, which a rename does here whoever has either open; so that a save beside it, by another process or this
// one, is neither written into nor taken for it, and a reader finds one whole version or another.
save :: proc(path: string, bytes: []byte) -> bool {
	s := staging_make(path) or_return
	ok := write_file(s.fd, bytes) && fd_kept(s.fd) && posix.rename(s.name, strings.clone_to_cstring(path, context.temp_allocator)) == 0
	if !ok {
		posix.unlink(s.name)
	}
	posix.close(s.fd)
	// The name is the directory's to remember: what was saved is not kept until it is.
	return ok && dir_durable(filepath.dir(path))
}

// A staging file, made and held, until it is let go of: by its file's being closed.
@(private)
Staging :: struct {
	fd:   posix.FD,
	name: cstring, // temporary
}

@(private)
staging_make :: proc(path: string) -> (s: Staging, ok: bool) {
	for _ in 0 ..< STAGING_TRIES {
		s.name = strings.clone_to_cstring(staging_name(path), context.temp_allocator)
		s.fd = open_file(s.name, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW})
		if s.fd < 0 {
			if posix.errno() == .EEXIST {
				continue // taken, though it was all but certain not to be
			}
			return
		}
		// Held until it has its place. Should staging_clear have taken it for one left behind in the moment before it was
		// held, it is nobody's now, and another is made.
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

// Lets go of a staging file, and of what was written to it.
@(private)
staging_drop :: proc(s: Staging) {
	posix.unlink(s.name)
	posix.close(s.fd)
}

// Removes a staging file unless a save holds it.
@(private)
staging_remove_unheld :: proc(path: string) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := open_file(name, {.RDWR, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return
	}
	// Held by nobody, it is left behind; or it was made a moment ago, not held yet, and its save will find it gone.
	// And if it has its place already, by the time this holds it, its name is gone, and nothing is removed.
	if flock(fd, LOCK_EX | LOCK_NB) == 0 {
		posix.unlink(name)
	}
	posix.close(fd)
}

// What may wait for as long as anything else takes, as a lock, may be interrupted by a signal, which a handler without
// SA_RESTART lets end the wait: it is begun again. And so is whatever else might be, on whatever file system.

// Every file here close-on-exec, as it is opened: no process this one starts is handed it (see host_hands_a_child_nothing).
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

// Holds a file's lock against every other that takes it, in another process or in another thread of this one, until let
// go of: blocking until it is free. flock's, an open file's, which neither lets another thread of the process through,
// as a process's own lock (lockf) would, nor is let go of when another file of the process on it is closed.
File_Lock :: struct {
	fd:  posix.FD,
	pid: posix.pid_t, // the process that took it: see file_unlock
}

@(private)
file_lock :: proc(path: string, waiting: proc(path: string) = nil) -> (lock: File_Lock, ok: bool) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := open_file(name, {.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW}) // never a link, followed to wherever it leads
	if fd < 0 {
		return
	}
	// Had at once if it is free; else, said to be waited for, as it is.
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

// Lets go of a file's lock: of the lock itself, by whoever took it, and then of the file. A process forked from the one
// that took it shares the lock's opening, and only closes its copy, which leaves the lock to whoever took it: letting go
// of the lock itself, as the child would by letting go of all as its parent does, would let it go for the parent too.
@(private)
file_unlock :: proc(lock: File_Lock) {
	if lock.pid == posix.getpid() {
		flock_let_go(lock.fd)
	}
	posix.close(lock.fd)
}

// Lets go of flock's lock of an open file at once: closing the file lets go of it only once nobody else has the opening
// either, which anything that looks at what this process has open has a moment (on Linux, by /proc/<pid>/fd, as fuser
// and lsof do), and a process forked has until it execs.
@(private)
flock_let_go :: proc(fd: posix.FD) {
	for flock(fd, LOCK_UN) != 0 && posix.errno() == .EINTR {
	}
}

// A store's directory held: see hold.odin.
Dir_Lock :: struct {
	fd:  posix.FD,
	pid: posix.pid_t, // the process that took it: see dir_unlock
}

// Holds the lock file of a store's directory, made if there is none, without waiting; or says why not.
@(private)
dir_lock :: proc(path: string) -> (lock: Dir_Lock, held: Hold) {
	// Readable and writable by its owner alone: by nobody else, who could otherwise hold it too and so keep every node
	// from the store; and by its owner, as a lock is held only of a file open to be written. Never a link, followed to
	// wherever it leads.
	name := strings.clone_to_cstring(path, context.temp_allocator)
	fd := open_file(name, {.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		#partial switch posix.errno() {
		case .EACCES, .EPERM:
			// One this process may not write: made its owner's to, if this process is its owner, and opened again.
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
		posix.close(fd) // nor anything but a file
		return {fd = -1}, .Failed
	}
	if st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} != {} {
		posix.fchmod(fd, {.IRUSR, .IWUSR}) // as made by another, readable by others, as it is kept from now on
	}
	if held = lock_held(fd); held != .Held {
		posix.close(fd)
		return {fd = -1}, held
	}
	return {fd, posix.getpid()}, .Held
}

// Where a directory is, as the system takes its path, for this turn: one there is, resolved as the system resolves it,
// links and `..` and all (realpath); one that is not, a part at a time, each that is there resolved so from where the
// last led, and each that is not, which is to be made and so is no link, as written, a `..` after it taking it away. No
// path, not even an empty one, which would be wherever the process happens to be, is no directory.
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
	made := make([dynamic]string, context.temp_allocator) // to be made, after real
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

// The names in a directory, for this turn, as cheaply as they can be had: without asking anything of what each is.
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

// Lets go of a store's directory, its files being closed already: at once, whoever else has its lock file's opening. By a
// process forked from the one that held it, only its copy of the file is closed, as file_unlock does, and the directory
// stays held by whoever held it.
dir_unlock :: proc(lock: Dir_Lock) {
	if lock.pid == posix.getpid() {
		lock_let_go(lock.fd)
	}
	posix.close(lock.fd)
}

// Descriptors kept for what is not a stream: each space's segments, its tree, its locks, and the host's own sockets.
DESCRIPTORS_KEPT :: 128

// Streams at once, at most: as many as the process may have descriptors open (RLIMIT_NOFILE), less DESCRIPTORS_KEPT, so
// that a flood of connections never leaves a space unable to open its files.
@(private)
streams_most :: proc() -> int {
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) != .OK || limit.rlim_cur == posix.RLIM_INFINITY || limit.rlim_cur > 1 << 20 {
		return 1 << 20
	}
	n := int(limit.rlim_cur)
	return max(n - DESCRIPTORS_KEPT, n / 2)
}
