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
	thread:   int,
}

@(private = "file")
seen: [1 << 16]Seen
@(private = "file")
seen_n: int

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

@(test)
durable_syncs_keep_files_and_names :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-durable-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	dir := file_in(top, "store")
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir, false))
	disk := file_disk(&d)
	defer disk.close(disk.data)
	mark := sync.atomic_load(&seen_n)
	testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("kept")))
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), SYNCED)
	testing.expect_value(t, synced_since(mark, top), SYNCED)

	page: [zsp.PAGE_SIZE]byte
	mark = sync.atomic_load(&seen_n)
	testing.expect(t, disk.page_write(disk.data, 0, page[:]))
	testing.expect(t, disk.page_sync(disk.data))
	testing.expect_value(t, synced_since(mark, file_in(dir, "tree")), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), Synced.Failed)

	mark = sync.atomic_load(&seen_n)
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, transmute([]byte)string("more")))
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), Synced.Failed)
	testing.expect_value(t, synced_since(mark, segment_path(&d, 1)), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), SYNCED)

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

@(test)
durable_dirs_made_are_kept :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-made-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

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
		testing.expect_value(t, synced_since(mark, there), Synced.Failed)
	}
	dir_unlock(lock)

	starting := file_in(file_in(top, "c"), "d")
	mark = sync.atomic_load(&seen_n)
	start, started := dir_starting(starting)
	testing.expect(t, started)
	testing.expect_value(t, synced_since(mark, starting), SYNCED)
	testing.expect_value(t, synced_since(mark, file_in(top, "c")), SYNCED)
	testing.expect_value(t, synced_since(mark, top), SYNCED)
	dir_started(start)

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
	testing.expect_value(t, synced_since(mark, top), SYNCED)
}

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

	testing.expect(t, disk.log_write(disk.data, 4, transmute([]byte)string(" more")))
	testing.expect(t, disk.log_sync(disk.data))
	mark = sync.atomic_load(&seen_n)
	disk.log_truncate(disk.data, 6)
	testing.expect(t, disk.log_sync(disk.data))
	testing.expect_value(t, synced_since(mark, segment_path(&d, 0)), SYNCED)

	testing.expect(t, disk.log_write(disk.data, 6, transmute([]byte)string("on")))
	testing.expect(t, disk.log_sync(disk.data))
	got: [8]byte
	testing.expect(t, disk.log_read(disk.data, 0, got[:]) == .Read)
	testing.expect_value(t, string(got[:]), "kept mon")
}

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
		testing.expect_value(t, synced_since(mark, dir), SYNCED)
		disk.close(disk.data)
	}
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

@(test)
durable_dir_made_meanwhile :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-raced-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	dir := file_in(file_in(top, "a"), "b")
	testing.expect(t, os.make_directory_all(dir) == nil)
	mark := sync.atomic_load(&seen_n)
	testing.expect(t, dir_make(dir))
	for at in ([]string{dir, file_in(top, "a"), top, os.dir(top)}) {
		testing.expectf(t, synced_since(mark, at) == SYNCED, "%s was not synced", at)
	}
}

@(test)
durable_thread_syncs_as_the_loop_does :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-thread-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	look()

	h: Host
	testing.expect(t, host_init(&h, {dir = file_in(top, "host"), full = true}))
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
	testing.expect_value(t, synced_since(mark, dir), SYNCED)
	testing.expectf(t, synced_elsewhere(mark, segment_path(&d, 0)), "the segment synced by the loop's thread")
	testing.expectf(t, synced_elsewhere(mark, dir), "the directory synced by the loop's thread")

	page: [zsp.PAGE_SIZE]byte
	mark = sync.atomic_load(&seen_n)
	testing.expect(t, disk.page_write(disk.data, 0, page[:]))
	testing.expect(t, disk.page_sync_start(disk.data, 2))
	testing.expect(t, disk_drain(&h, d.tree))
	testing.expect_value(t, synced_since(mark, file_in(dir, "tree")), SYNCED)
	testing.expect_value(t, synced_since(mark, dir), Synced.Failed)
	testing.expectf(t, synced_elsewhere(mark, file_in(dir, "tree")), "the tree synced by the loop's thread")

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

	{
		d, disk := store(t, file_in(top, "unread"))
		os.chmod(d.dir, {.Write_User, .Execute_User})
		disk.log_truncate(disk.data, 4)
		os.chmod(d.dir, {.Read_User, .Write_User, .Execute_User})
		testing.expect(t, d.failed && !disk.log_sync(disk.data), "a cut kept whose directory was not read")
		disk.close(disk.data)
		free(d)
	}
	{
		d, disk := store(t, file_in(top, "unopened"))
		os.chmod(segment_path(d, 0), {.Read_User})
		disk.log_truncate(disk.data, 4)
		os.chmod(segment_path(d, 0), {.Read_User, .Write_User})
		testing.expect(t, d.failed && !disk.log_sync(disk.data), "a cut kept of a segment not opened")
		disk.close(disk.data)
		free(d)
	}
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
