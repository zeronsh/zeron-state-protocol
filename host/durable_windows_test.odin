#+build windows
package host

import "core:os"
import "core:sync"
import "core:testing"
import "../zsp"

// The directories flushed once a test below first looks, by any test, the last of them, round and round.
@(private = "file")
Flushed :: struct {
	name: [512]byte,
	len:  int,
}

@(private = "file")
flushed: [1 << 12]Flushed
@(private = "file")
flushed_n: int // atomic

// Looks from now on, and never stops (see durable_look).
@(private = "file")
look :: proc() {
	durable_look()
}

@(private)
durable_ring_see :: proc(s: Durable_Sync) {
	if s.dir == "" {
		return
	}
	i := sync.atomic_add(&flushed_n, 1) % len(flushed)
	flushed[i].len = copy(flushed[i].name[:], s.dir)
}

@(private = "file")
flushed_since :: proc(mark: int, dir: string) -> bool {
	for i in max(mark, sync.atomic_load(&flushed_n) - len(flushed)) ..< sync.atomic_load(&flushed_n) {
		if f := &flushed[i % len(flushed)]; string(f.name[:f.len]) == dir {
			return true
		}
	}
	return false
}

// Segments removed, by a cut or as dropped, are kept removed at the next sync of the log, by a flush of the directory:
// no flush of a file is sure to keep them, the cut not changing the segment it was in, or that segment not being there.
// And nothing else flushes it: a log written and synced, with nothing removed since it was opened, costs no flush of the
// directory but the one at its first sync, for what was removed before.
@(test)
durable_removed_stay_removed_windows :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-removed-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	look()

	write :: proc(t: ^testing.T, dir: string, offs: []u64) {
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		// Once as it is opened, for what a disk before it may have removed and not kept removed.
		mark := sync.atomic_load(&flushed_n)
		testing.expect(t, disk.log_sync(disk.data))
		testing.expect(t, flushed_since(mark, dir))
		mark = sync.atomic_load(&flushed_n)
		for off in offs {
			testing.expect(t, disk.log_write(disk.data, off, transmute([]byte)string("abc")))
			testing.expect(t, disk.log_sync(disk.data))
		}
		testing.expect(t, !flushed_since(mark, dir)) // nothing removed since
		disk.close(disk.data)
	}
	// Cut where the segment ended already, so that it is not changed.
	write(t, dir, {0, zsp.SEGMENT})
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		mark := sync.atomic_load(&flushed_n)
		disk.log_truncate(disk.data, 3)
		testing.expect(t, !os.exists(segment_path(&d, 1)))
		testing.expect(t, disk.log_sync(disk.data))
		testing.expect(t, flushed_since(mark, dir))
		disk.log_drop(disk.data, 0)
		mark = sync.atomic_load(&flushed_n)
		testing.expect(t, disk.log_sync(disk.data))
		testing.expect(t, flushed_since(mark, dir)) // and one dropped
		disk.close(disk.data)
	}
	// Cut at the start of a segment that is not there.
	write(t, dir, {2 * zsp.SEGMENT})
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		defer disk.close(disk.data)
		mark := sync.atomic_load(&flushed_n)
		disk.log_truncate(disk.data, zsp.SEGMENT)
		testing.expect(t, !os.exists(segment_path(&d, 2)))
		testing.expect(t, disk.log_sync(disk.data))
		testing.expect(t, flushed_since(mark, dir))
	}
}
