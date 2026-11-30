package host

import "core:os"
import "core:path/filepath"
import "core:sync"

// How a sync went: F_FULLFSYNC's, which has the drive write out its cache, or an fsync's (on Windows, FlushFileBuffers').
Synced :: enum u8 {
	Failed,
	Fsync,
	Full,
}

// What a sync made for durability is here when it is all it should be: on macOS F_FULLFSYNC's, an fsync there keeping
// nothing through a loss of power; elsewhere the one sync there is, which has the drive write out its cache too.
SYNCED :: Synced.Full when ODIN_OS == .Darwin else Synced.Fsync

// A sync made for durability, as it is told the hook: of a file of core:os's, or of a directory, or of a file by its
// descriptor or handle alone, as save syncs what it saves.
Durable_Sync :: struct {
	file: ^os.File,
	dir:  string,
	fd:   uintptr, // the descriptor or handle synced
	how:  Synced,
}

// Told of every sync made for durability, as it is made, on whatever thread makes it: so that a test sees which were
// made, and how, here or in zspd. Nil but in tests.
durable_hook: proc(s: Durable_Sync) // atomic

@(private)
durable_told :: #force_inline proc(s: Durable_Sync) -> Synced {
	if hook := sync.atomic_load(&durable_hook); hook != nil {
		hook(s)
	}
	return s.how
}

// Makes a directory that the caller found not there, and every one above it that is not there either, and keeps their
// names, as SPEC says: each new one, synced so that the name of the next is kept in it, and the deepest that was there
// already, which the first new one's name is kept in. Nothing in a new directory is kept while the directory itself may
// not be: a sync of a file, or of the directory it is in, keeps neither that directory's name nor any above it. So
// whatever makes a directory makes it here, before anything is saved or written in it; once in the directory's life.
//
// Another process may be making it meanwhile, as two commands starting at once in a directory that is not there yet do,
// and may not have kept what it made when it is found: being there is not being kept. So should any of it be found
// made, by another, every directory above it is synced too, whoever made it, up to where its file system is mounted,
// which nobody made meanwhile: what another made, it could read, so one that cannot be read was not, and is passed over.
@(require_results)
dir_make :: proc(dir: string) -> bool {
	path, aerr := filepath.abs(dir, context.temp_allocator)
	if aerr != nil {
		path = dir
	}
	path, _ = filepath.clean(path, context.temp_allocator)
	// What is to be made, deepest first, up to the deepest there is.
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
	// A file where a directory is to be, or one is to be made in. Defence in depth, which no test pins: dir_durable
	// refuses a file in its place on every system, and make_directory one below a file (ENOTDIR), before this would.
	if !os.is_dir(was) {
		return false
	}
	raced := len(made) == 0 // made since the caller looked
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

// The directory a path is in: "." for a name alone, and itself for a root.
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
