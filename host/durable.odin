package host

import "core:os"
import "core:path/filepath"
import "core:sync"

Synced :: enum u8 {
	Failed,
	Fsync,
	Full,
}

SYNCED :: Synced.Full when ODIN_OS == .Darwin else Synced.Fsync

Durable_Sync :: struct {
	file: ^os.File,
	dir:  string,
	fd:   uintptr,
	how:  Synced,
}

durable_hook: proc(s: Durable_Sync)

@(private)
durable_told :: #force_inline proc(s: Durable_Sync) -> Synced {
	if hook := sync.atomic_load(&durable_hook); hook != nil {
		hook(s)
	}
	return s.how
}

@(require_results)
dir_make :: proc(dir: string) -> bool {
	path, aerr := filepath.abs(dir, context.temp_allocator)
	if aerr != nil {
		path = dir
	}
	path, _ = filepath.clean(path, context.temp_allocator)
	made := make([dynamic]string, context.temp_allocator)
	was := path
	for !os.exists(was) {
		append(&made, was)
		up := dir_above(was)
		if up == was {
			break
		}
		was = up
	}
	if !os.is_dir(was) {
		return false
	}
	raced := len(made) == 0
	#reverse for at in made {
		if os.make_directory(at) != nil {
			if !os.is_dir(at) {
				return false
			}
			raced = true
		}
	}
	for at in made {
		dir_durable(at) or_return
	}
	dir_durable(was) or_return
	disk, _ := dir_disk(was)
	for at := was; raced; {
		up := dir_above(at)
		if on, known := dir_disk(up); up == at || !known || on != disk {
			break
		}
		at = up
		if !dir_durable(at) && dir_readable(at) {
			return false
		}
	}
	return true
}

@(private)
dir_above :: proc(path: string) -> string {
	up := os.dir(path)
	return up if up != "" else "."
}

@(private)
dir_readable :: proc(dir: string) -> bool {
	f, err := os.open(dir)
	if err != nil {
		return false
	}
	os.close(f)
	return true
}
