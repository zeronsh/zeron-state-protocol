#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../tests/testlog"
import "../zsp"

// A segment of the log that cannot be read is not one that is not there: the disk says it failed (zsp.Log_Read.Failed),
// whether the file could not be opened, as one its process may not read, or reading it failed. Taken for nothing there,
// as it was, the store opened short, cut the log where the failure began, and lost what was there for good.

// A store's log over two segments, written and synced, its store let go of as a process killed lets go: replayed at the
// next open, the second segment last.
@(private = "file")
two_segments :: proc(t: ^testing.T, dir: string) -> (cells: int) {
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir))
	s: zsp.Store
	testing.expect(t, zsp.store_open(&s, file_disk(&d)))
	defer zsp.store_close(&s)
	body := make([]byte, zsp.SEGMENT / 64, context.temp_allocator)
	for n := u64(1); zsp.store_tail(&s) < zsp.SEGMENT + zsp.SEGMENT / 4; n += 1 {
		for &b, i in body {
			b = byte(n + u64(i))
		}
		place := make([]byte, 24, context.temp_allocator)
		zsp.put_u64(place, 1 << 32)
		zsp.put_u64(place[8:], 1)
		zsp.put_u64(place[16:], n)
		batch := []zsp.Cell {
			{row = {1 << 32, n}, slot = zsp.PLACE, kind = .Place, stamp = {2 * n, 0}, body = place},
			{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {2 * n + 1, 0}, body = body},
		}
		testing.expect(t, zsp.store_commit(&s, batch) == len(batch))
		cells += 1
	}
	testing.expect(t, zsp.store_sync(&s))
	return
}

// How many rows a store opened on the directory holds, or -1 if it does not open; and the log's size, as it then is.
@(private = "file")
rows_held :: proc(t: ^testing.T, dir: string) -> (rows: int, end: u64) {
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir))
	s: zsp.Store
	defer zsp.store_close(&s)
	opened := zsp.store_open(&s, file_disk(&d)) && !s.failed
	end, _ = s.disk.log_end(s.disk.data)
	if !opened {
		return -1, end
	}
	for n := u64(1); ; n += 1 {
		scan := zsp.row_scan(&s, {1 << 32, n}, 16, 16)
		found := false
		for _ in zsp.row_next(&s, &scan) {
			found = true
		}
		if !found {
			return
		}
		rows += 1
	}
}

@(test)
read_fail_segment_not_opened :: proc(t: ^testing.T) {
	if posix.getuid() == 0 {
		return // root may read what its mode says it may not
	}
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-unreadable-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	rows := two_segments(t, dir)
	full, end := rows_held(t, dir)
	testing.expectf(t, full == rows, "%d of %d rows held, on a disk that reads", full, rows)

	second := strings.clone_to_cstring(segment_path(&File_Disk{dir = dir}, 1), context.temp_allocator)
	testing.expect(t, posix.chmod(second, {}) == .OK)
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		b: [1]byte
		testing.expect_value(t, disk.log_read(disk.data, zsp.SEGMENT, b[:]), zsp.Log_Read.Failed)
		disk.close(disk.data)
	}
	got, cut := rows_held(t, dir)
	testing.expectf(t, got == -1, "the store opened, holding %d of %d rows, its last segment unreadable", got, rows)
	testing.expectf(t, cut == end, "the log was cut to %d of %d where it could not be read", cut, end)
	testing.expect(t, posix.chmod(second, {.IRUSR, .IWUSR}) == .OK)
	again, _ := rows_held(t, dir)
	testing.expectf(t, again == rows, "%d of %d rows held once it can be read again", again, rows)
}

@(test)
read_fail_segment_read_fails :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-unreadable-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	rows := two_segments(t, dir)
	_, end := rows_held(t, dir)

	// A segment whose reads fail, as a disk's may: here a directory where its file was, which opens, and reads EISDIR.
	second := segment_path(&File_Disk{dir = dir}, 1)
	aside := strings.concatenate({second, ".aside"}, context.temp_allocator)
	testing.expect(t, os.rename(second, aside) == nil)
	testing.expect(t, os.make_directory(second) == nil)
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		disk := file_disk(&d)
		b: [1]byte
		testing.expect_value(t, disk.log_read(disk.data, zsp.SEGMENT, b[:]), zsp.Log_Read.Failed)
		disk.close(disk.data)
	}
	got, _ := rows_held(t, dir)
	testing.expectf(t, got == -1, "the store opened, holding %d of %d rows, its last segment's reads failing", got, rows)
	testing.expect(t, os.remove(second) == nil)
	testing.expect(t, os.rename(aside, second) == nil)
	again, now := rows_held(t, dir)
	testing.expectf(t, again == rows && now == end, "%d of %d rows held once it can be read again, the log %d of %d", again, rows, now, end)
}

// Whether there is a store in a directory that could not be looked up, as one whose parent this process may not search,
// is not known: not taken for no store, as it was, to be opened as one, unheld, nor its time for 0, behind which
// whatever was signed by it would be. And a segment that could not be removed, nor be looked at after, is not taken
// for one removed.
@(test)
read_fail_store_not_looked_up :: proc(t: ^testing.T) {
	if posix.getuid() == 0 {
		return // root may look where its mode says it may not
	}
	base, _ := os.temp_directory(context.temp_allocator)
	top, err := os.make_directory_temp(base, "zsp-unlooked-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(top)
	defer os.remove_all(top)
	dir := strings.concatenate({top, "/store"}, context.temp_allocator)
	rows := two_segments(t, dir)
	testing.expect(t, rows > 0)
	shut := strings.clone_to_cstring(top, context.temp_allocator)
	testing.expect(t, posix.chmod(shut, {}) == .OK)
	{
		heard: testlog.Quiet
		defer testlog.destroy(&heard)
		context.logger = testlog.quiet(t, &heard, .Code_Under_Test)
		d: File_Disk
		opened := file_disk_open(&d, dir, true)
		if opened {
			file_disk_close(&d)
		}
		testing.expect(t, !opened, "a store that could not be looked up was opened as none")
		_, told := clock_of(dir)
		testing.expect(t, !told, "a store's time was told, though it could not be looked at")
	}
	testing.expect(t, posix.chmod(shut, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	clock, told := clock_of(dir)
	testing.expect(t, told && clock > 0, "a store's time, once it can be looked at")
}

@(test)
read_fail_segment_not_removed :: proc(t: ^testing.T) {
	if posix.getuid() == 0 {
		return
	}
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-unremoved-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	two_segments(t, dir)
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir, true))
	shut := strings.clone_to_cstring(dir, context.temp_allocator)
	testing.expect(t, posix.chmod(shut, {}) == .OK)
	removed := segment_remove(&d, 0)
	testing.expect(t, posix.chmod(shut, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect(t, !removed, "a segment that could not be removed was taken for removed")
	testing.expect(t, os.exists(segment_path(&d, 0)))
	file_disk_close(&d)
}
