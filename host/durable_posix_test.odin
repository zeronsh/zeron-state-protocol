#+build !windows
package host

import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "../zsp"

@(private = "file")
Seen :: struct {
	dev, ino: u64,
	how:      Synced,
	thread:   int, // which made it
}

// Every sync made for durability once a test below first looks, by any test: each its file's, as fstat says, the last
// of them, round and round.
@(private = "file")
seen: [1 << 16]Seen
@(private = "file")
seen_n: int // atomic

// Looks from now on, and never stops (see durable_look).
@(private = "file")
look :: proc() {
	durable_look()
}

@(private)
durable_ring_see :: proc(s: Durable_Sync) {
	st: posix.stat_t
	if posix.fstat(posix.FD(s.fd), &st) != .OK {
		return
	}
	i := sync.atomic_add(&seen_n, 1)
	seen[i % len(seen)] = {u64(st.st_dev), u64(st.st_ino), s.how, sync.current_thread_id()}
}

// How the file at a path was last synced since the mark, if it was.
@(private = "file")
synced_since :: proc(mark: int, path: string) -> Synced {
	st: posix.stat_t
	if posix.stat(cstring_of(path), &st) != .OK {
		return .Failed
	}
	how := Synced.Failed
	for i in max(mark, sync.atomic_load(&seen_n) - len(seen)) ..< sync.atomic_load(&seen_n) {
		if s := seen[i % len(seen)]; s.dev == u64(st.st_dev) && s.ino == u64(st.st_ino) {
			how = s.how
		}
	}
	return how
}

// Which thread last synced the file at a path since the mark, if any did: else -1.
@(private = "file")
synced_by :: proc(mark: int, path: string) -> int {
	st: posix.stat_t
	if posix.stat(cstring_of(path), &st) != .OK {
		return -1
	}
	by := -1
	for i in max(mark, sync.atomic_load(&seen_n) - len(seen)) ..< sync.atomic_load(&seen_n) {
		if s := seen[i % len(seen)]; s.dev == u64(st.st_dev) && s.ino == u64(st.st_ino) {
			by = s.thread
		}
	}
	return by
}

@(private = "file")
synced_elsewhere :: proc(mark: int, path: string) -> bool {
	by := synced_by(mark, path)
	return by != -1 && by != sync.current_thread_id()
}

@(private = "file")
cstring_of :: proc(s: string) -> cstring {
	b := make([]byte, len(s) + 1, context.temp_allocator)
	copy(b, s)
	return cstring(raw_data(b))
}

// A store's syncs keep what it says is kept through a loss of power: on macOS F_FULLFSYNC's, which an fsync there is
// not; and the names of the files it makes, and its directory's, in the directory each is in, before anything written to
// them is said to be kept, which a sync of the file alone does not keep; and a save, its directory too.
@(test)
durable_syncs_keep_files_and_names :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-durable-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	// A store where there was none: made by what it first writes.
	dir := file_in(top, "store")
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir, false))
	disk := file_disk(&d)
	defer disk.close(disk.data)
	mark := sync.atomic_load(&seen_n)
	testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("kept")))
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), SYNCED) // the segment's name, and the tree's
	testing.expect_value(t, synced_since(mark, top), SYNCED) // the store's own

	page: [zsp.PAGE_SIZE]byte
	mark = sync.atomic_load(&seen_n)
	testing.expect(t, disk.page_write(disk.data, 0, page[:]))
	testing.expect(t, disk.page_sync(disk.data))
	testing.expect_value(t, synced_since(mark, file_in(dir, "tree")), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), Synced.Failed) // kept already, with the segment's

	// A segment made later, its name too.
	mark = sync.atomic_load(&seen_n)
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, transmute([]byte)string("more")))
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), Synced.Failed) // nothing written there since
	testing.expect_value(t, synced_since(mark, segment_path(&d, 1)), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), SYNCED)

	// And one removed, which is not to come back; and the cut, with nothing written after it.
	mark = sync.atomic_load(&seen_n)
	disk.log_truncate(disk.data, 4)
	testing.expect(t, !os.exists(segment_path(&d, 1)))
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, dir), SYNCED)
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)

	mark = sync.atomic_load(&seen_n)
	path := file_in(top, "saved")
	testing.expect(t, save(path, transmute([]byte)string("whole")))
	testing.expect_value(t, synced_since(mark, path), SYNCED)
	testing.expect_value(t, synced_since(mark, top), SYNCED)
}

// Every directory made is kept as it is made, with each above it that was made with it and the one they were made in,
// by whatever makes it: before anything is saved or written in it, which would else be kept in a directory that a loss
// of power could take away, with all in it. A directory there already costs nothing.
@(test)
durable_dirs_made_are_kept :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-made-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	// A store's directory held, as zspd and a relay hold theirs.
	held := file_in(file_in(top, "a"), "b")
	mark := sync.atomic_load(&seen_n)
	lock, ok := dir_hold(held)
	testing.expect(t, ok)
	testing.expect_value(t, synced_since(mark, held), SYNCED)
	testing.expect_value(t, synced_since(mark, file_in(top, "a")), SYNCED)
	testing.expect_value(t, synced_since(mark, top), SYNCED)
	dir_unlock(lock)
	mark = sync.atomic_load(&seen_n)
	lock, ok = dir_hold(held)
	testing.expect(t, ok)
	for there in ([]string{held, file_in(top, "a"), top}) {
		testing.expect_value(t, synced_since(mark, there), Synced.Failed) // there already
	}
	dir_unlock(lock)

	// A device's directory, as a node starting or a command makes it.
	starting := file_in(file_in(top, "c"), "d")
	mark = sync.atomic_load(&seen_n)
	start, started := dir_starting(starting)
	testing.expect(t, started)
	testing.expect_value(t, synced_since(mark, starting), SYNCED)
	testing.expect_value(t, synced_since(mark, file_in(top, "c")), SYNCED)
	testing.expect_value(t, synced_since(mark, top), SYNCED)
	dir_started(start)

	// A store's, as it first keeps something, held or not.
	for hold in ([]bool{false, true}) {
		dir := file_in(file_in(top, "e" if hold else "f"), "store")
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir, hold))
		mark = sync.atomic_load(&seen_n)
		testing.expect(t, file_disk_make(&d))
		testing.expect_value(t, synced_since(mark, dir), SYNCED)
		testing.expect_value(t, synced_since(mark, os.dir(dir)), SYNCED)
		testing.expect_value(t, synced_since(mark, top), SYNCED)
		file_disk_close(&d)
	}
}

// A space's keys, kept in a store that was not there before, as a node keeps them, and its roster, on learning them (see
// space_open's keep and roster, which make the store alike): kept with the store's own name, before any sync of its log
// or pages, which may be long after or never.
@(test)
durable_keys_in_a_new_store :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-keys-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	dir := file_in(top, "space")
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir, true))
	defer file_disk_close(&d)
	testing.expect(t, !os.exists(dir))
	mark := sync.atomic_load(&seen_n)
	testing.expect(t, file_disk_make(&d) && save(file_in(dir, "keys"), transmute([]byte)string("keys")))
	testing.expect_value(t, synced_since(mark, file_in(dir, "keys")), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), SYNCED)
	testing.expect_value(t, synced_since(mark, top), SYNCED) // the store's name, which the keys are found by
}

// A log whose tail was cut, as replay cuts a torn one, keeps the cut at its next sync, with nothing written after it:
// else a sync would keep the log as it was, the torn tail and all.
@(test)
durable_cut_with_nothing_after :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-cut-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	look()

	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("kept torn")))
		testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, transmute([]byte)string("torn")))
		testing.expect(t, disk.log_sync(disk.data))
		disk.close(disk.data)
	}

	// Opened again, as at a start, and cut in a segment not open: the one the log goes on in from there.
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir))
	disk := file_disk(&d)
	defer disk.close(disk.data)
	mark := sync.atomic_load(&seen_n)
	disk.log_truncate(disk.data, 4)
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)
	end, _ := disk.log_end(disk.data)
	testing.expect_value(t, end, 4)

	// Cut again in the segment being written, with nothing written since its last sync.
	testing.expect(t, disk.log_write(disk.data, 4, transmute([]byte)string(" more")))
	testing.expect(t, disk.log_sync(disk.data))
	mark = sync.atomic_load(&seen_n)
	disk.log_truncate(disk.data, 6)
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)

	// And written on from the cut, in the same file.
	testing.expect(t, disk.log_write(disk.data, 6, transmute([]byte)string("on")))
	testing.expect(t, disk.log_sync(disk.data))
	got: [8]byte
	testing.expect(t, disk.log_read(disk.data, 0, got[:]) == .Read)
	testing.expect_value(t, string(got[:]), "kept mon")
}

// A log cut where it does not write, as a Disk's caller may cut it: what it wrote is kept as on going on from it to
// another segment, not let go of unsynced; and no handle read from is left on the segment cut, beside the one written to.
@(test)
durable_cut_past_where_it_writes :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-past-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	look()

	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("first")))
		testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, transmute([]byte)string("second")))
		testing.expect(t, disk.log_sync(disk.data))
		disk.close(disk.data)
	}
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir))
	disk := file_disk(&d)
	defer disk.close(disk.data)

	// Read from the first segment, then written to there: and cut in the second.
	got: [5]byte
	testing.expect(t, disk.log_read(disk.data, 0, got[:]) == .Read)
	testing.expect_value(t, d.read_no, 0)
	testing.expect(t, disk.log_write(disk.data, 5, transmute([]byte)string("!")))
	testing.expect_value(t, d.number, 0)
	mark := sync.atomic_load(&seen_n)
	disk.log_truncate(disk.data, zsp.SEGMENT + 3)
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)
	testing.expect_value(t, d.number, 1)
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 1)), SYNCED)
	end, _ := disk.log_end(disk.data)
	testing.expect_value(t, end, zsp.SEGMENT + 3)

	// Read from the second, and cut in it, nothing written there since.
	testing.expect(t, disk.log_sync(disk.data))
	d.dirty = false
	os.close(d.active)
	d.active, d.number = nil, max(u64)
	testing.expect(t, disk.log_read(disk.data, zsp.SEGMENT, got[:3]) == .Read)
	testing.expect_value(t, d.read_no, 1)
	disk.log_truncate(disk.data, zsp.SEGMENT + 2)
	testing.expect(t, d.reading == nil)
	testing.expect_value(t, d.number, 1)
}

// Segments removed, by a cut or as dropped, are kept removed at the next sync of the log, whether or not the cut changed
// the segment it was in, and whether or not that segment is there: else one removed could come back, past the log's end.
@(test)
durable_removed_stay_removed :: proc(t: ^testing.T) {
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
		for off in offs {
			testing.expect(t, disk.log_write(disk.data, off, transmute([]byte)string("abc")))
		}
		testing.expect(t, disk.log_sync(disk.data))
		disk.close(disk.data)
	}
	// Cut where the segment ended already, so that it is not changed.
	write(t, dir, {0, zsp.SEGMENT})
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		mark := sync.atomic_load(&seen_n)
		disk.log_truncate(disk.data, 3)
		testing.expect(t, !os.exists(segment_path(&d, 1)))
		testing.expect(t, disk.log_sync(disk.data))
		testing.expect_value(t, synced_since(mark, dir), SYNCED)
		disk.log_drop(disk.data, 0)
		mark = sync.atomic_load(&seen_n)
		testing.expect(t, disk.log_sync(disk.data))
		testing.expect_value(t, synced_since(mark, dir), SYNCED) // and one dropped
		disk.close(disk.data)
	}
	// Cut at the start of a segment that is not there.
	write(t, dir, {2 * zsp.SEGMENT})
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		defer disk.close(disk.data)
		mark := sync.atomic_load(&seen_n)
		disk.log_truncate(disk.data, zsp.SEGMENT)
		testing.expect(t, !os.exists(segment_path(&d, 2)))
		testing.expect(t, disk.log_sync(disk.data))
		testing.expect_value(t, synced_since(mark, dir), SYNCED)
	}
}

// A directory found made by another, after the caller found it not there, as by two commands starting at once where
// there was none: kept by this one too before it goes on, with every one above it, being there not being being kept.
@(test)
durable_dir_made_meanwhile :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-raced-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	dir := file_in(file_in(top, "a"), "b")
	testing.expect(t, os.make_directory_all(dir) == nil) // by the other, which has synced nothing yet
	mark := sync.atomic_load(&seen_n)
	testing.expect(t, dir_make(dir))
	for at in ([]string{dir, file_in(top, "a"), top, os.dir(top)}) {
		testing.expectf(t, synced_since(mark, at) == SYNCED, "%s was not synced", at)
	}
}

// What the host's disk thread syncs, of a store's log, its pages and its directory, it syncs as the loop does a sync it
// must have at once: on macOS by F_FULLFSYNC, and the directory's after the names it keeps were made. Made on the thread,
// not the test's.
@(test)
durable_thread_syncs_as_the_loop_does :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-thread-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	h: Host
	testing.expect(t, host_init(&h, {dir = file_in(top, "host"), full = true})) // whose loop the thread wakes
	dir := file_in(top, "store")
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir))
	d.host = &h
	disk := file_disk(&d)
	mark := sync.atomic_load(&seen_n)
	testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("kept")))
	testing.expect(t, disk.log_sync_start(disk.data, 1))
	testing.expect(t, disk_drain(&h, d.active))
	disk_drain_dir(&h, dir)
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), SYNCED) // the segment's name, and the tree's
	testing.expectf(t, synced_elsewhere(mark, segment_path(&d, 0)), "the segment synced by the loop's thread")
	testing.expectf(t, synced_elsewhere(mark, dir), "the directory synced by the loop's thread")

	page: [zsp.PAGE_SIZE]byte
	mark = sync.atomic_load(&seen_n)
	testing.expect(t, disk.page_write(disk.data, 0, page[:]))
	testing.expect(t, disk.page_sync_start(disk.data, 2))
	testing.expect(t, disk_drain(&h, d.tree))
	testing.expect_value(t, synced_since(mark, file_in(dir, "tree")), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), Synced.Failed) // kept already, with the segment's
	testing.expectf(t, synced_elsewhere(mark, file_in(dir, "tree")), "the tree synced by the loop's thread")

	// A segment removed, and its name kept removed by the thread's next sync of the directory.
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, transmute([]byte)string("more")))
	disk.log_drop(disk.data, 0)
	mark = sync.atomic_load(&seen_n)
	testing.expect(t, disk.log_sync_start(disk.data, 3))
	disk_drain_dir(&h, dir)
	testing.expect_value(t, synced_since(mark, dir), SYNCED)
	testing.expectf(t, synced_elsewhere(mark, dir), "the directory synced by the loop's thread")
	disk_collect(&h)
	disk.close(disk.data)
	host_destroy(&h)
}

// A cut the log cannot make, or finish, is not kept, and every sync after it fails: as when the directory cannot be
// read for the segments past it, the segment cut cannot be opened though it is there, or cannot be cut, here a FIFO in
// its place, which has no length to cut to, open or not.
@(test)
durable_a_cut_not_made_fails :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-uncut-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	store :: proc(t: ^testing.T, dir: string) -> (d: ^File_Disk, disk: zsp.Disk) {
		d = new(File_Disk)
		testing.expect(t, file_disk_open(d, dir))
		disk = file_disk(d)
		testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("kept torn")))
		testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, transmute([]byte)string("torn")))
		testing.expect(t, disk.log_sync(disk.data))
		disk.close(disk.data)
		testing.expect(t, file_disk_open(d, dir))
		return d, file_disk(d)
	}

	// The directory not to be read, for what is past the cut.
	{
		d, disk := store(t, file_in(top, "unread"))
		os.chmod(d.dir, {.Write_User, .Execute_User})
		disk.log_truncate(disk.data, 4)
		os.chmod(d.dir, {.Read_User, .Write_User, .Execute_User})
		testing.expect(t, d.failed && !disk.log_sync(disk.data), "a cut kept whose directory was not read")
		disk.close(disk.data)
		free(d)
	}
	// The segment cut there, and not to be opened.
	{
		d, disk := store(t, file_in(top, "unopened"))
		os.chmod(segment_path(d, 0), {.Read_User})
		disk.log_truncate(disk.data, 4)
		os.chmod(segment_path(d, 0), {.Read_User, .Write_User})
		testing.expect(t, d.failed && !disk.log_sync(disk.data), "a cut kept of a segment not opened")
		disk.close(disk.data)
		free(d)
	}
	// A FIFO in the segment's place, which has no length to cut to: on Linux, whose ftruncate says so. (macOS's says it
	// has cut it.)
	when ODIN_OS == .Linux {
		{
			dir := file_in(top, "fifo")
			testing.expect(t, os.make_directory(dir) == nil)
			d := new(File_Disk)
			defer free(d)
			testing.expect(t, file_disk_open(d, dir))
			disk := file_disk(d)
			testing.expect(t, posix.mkfifo(cstring_of(segment_path(d, 0)), {.IRUSR, .IWUSR}) == .OK)
			disk.log_truncate(disk.data, 0)
			testing.expect(t, d.failed && !disk.log_sync(disk.data), "a cut kept of a FIFO")
			disk.close(disk.data)
		}
	}
	// The segment written to, open only to be read, as it cannot be cut by then.
	{
		d, disk := store(t, file_in(top, "unwritable"))
		testing.expect(t, disk.log_write(disk.data, 4, transmute([]byte)string("more")))
		testing.expect_value(t, d.number, 0)
		os.close(d.active)
		ro, oerr := os.open(segment_path(d, 0), {.Read})
		testing.expect(t, oerr == nil)
		d.active, d.dirty = ro, false
		disk.log_truncate(disk.data, 4)
		testing.expect(t, d.failed, "a cut kept of the segment written to, not made")
		disk.close(disk.data)
		free(d)
	}
}
