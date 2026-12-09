package host

import "core:path/filepath"

LOCK_FILE :: ".lock"
LOCK_AT :: 1 << 30
LOCK_SIZE :: 512
START_FILE :: "start.lock"

Hold :: enum {
	Held,
	In_Use,
	Remote,
	Unwritable,
	Failed,
}

@(require_results)
dir_hold :: proc(dir: string) -> (lock: Dir_Lock, ok: bool) {
	held: Hold
	kind: string
	lock, held, kind = dir_try(dir)
	hold_report(dir, held, kind)
	return lock, held == .Held
}

@(require_results)
dir_try :: proc(dir: string) -> (lock: Dir_Lock, held: Hold, kind: string) {
	at: string
	remote, there, real: bool
	if at, remote, kind, there, real = dir_judged(dir); !real {
		held = .Failed
		return
	}
	if remote {
		held = .Remote
		return
	}
	if !there && !dir_make(at) {
		held = .Failed
		return
	}
	lock, held = dir_lock(file_in(at, LOCK_FILE))
	return
}

@(private)
dir_judged :: proc(dir: string) -> (at: string, remote: bool, kind: string, there: bool, ok: bool) {
	found: bool
	if remote, kind, found = path_remote(dir); found {
		return dir, remote, kind, true, true
	}
	at = dir_real(dir) or_return
	up := at
	for {
		if remote, kind, found = path_remote(up); found {
			return at, remote, kind, up == at, true
		}
		next := filepath.dir(up)
		if next == up || next == "" {
			return at, false, "", false, true
		}
		up = next
	}
}

hold_report :: proc(dir: string, held: Hold, kind: string) {
	switch held {
	case .Held:
	case .In_Use:
		report(.Error, "this store is in use by another process: ", dir)
	case .Remote:
		report(.Error, dir, " is on a file system shared with other machines (", kind, "), where its lock may not hold: keep the store on a disk of this machine's own")
	case .Unwritable:
		report(.Error, "the lock file of ", dir, " cannot be written by this process, and so not held: it is to be its owner's to read and write, and nobody else's")
	case .Failed:
		report(.Error, "could not lock ", dir)
	}
}

@(require_results)
dir_starting :: proc(dir: string) -> (lock: File_Lock, ok: bool) {
	at, remote, kind, there, real := dir_judged(dir)
	if !real {
		report(.Error, "no directory is named" if dir == "" else "could not find ", dir)
		return
	}
	if remote {
		hold_report(dir, .Remote, kind)
		return
	}
	if !there && !dir_make(at) {
		report(.Error, "could not make ", dir)
		return
	}
	lock, ok = file_lock(file_in(at, START_FILE), proc(_: string) {
		report(.Info, "waiting while another node starts here, or a command keeps what is here")
	})
	if !ok {
		report(.Error, "could not lock ", dir)
	}
	return
}

dir_started :: proc(lock: File_Lock) {
	file_unlock(lock)
}
