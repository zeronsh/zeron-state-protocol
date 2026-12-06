#+build windows
package host

import "core:os"
import "core:testing"
import "core:time"
import win32 "core:sys/windows"

// A file a save has just put in place, and holds while it flushes it there, is read, and replaced by another save, at
// once: as a rename does elsewhere, and as two saves of one file in turn, each flushing, must let a third (see
// STAGING_SHARE). Its handle let nobody do anything: then the reader and the other save waited for it, and gave up
// after FILE_BUSY_WAIT, 2 s.
@(test)
files_held_by_a_save_are_replaced :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-held-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "roster")
	testing.expect(t, save(path, transmute([]byte)string("first")))
	// Held as save holds the file it has put in place: the handle it made the staging file by.
	held := win32.CreateFileW(win32.utf8_to_wstring(path, context.temp_allocator), win32.GENERIC_WRITE | win32.DELETE, STAGING_SHARE, nil, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL, nil)
	if !testing.expect(t, held != win32.INVALID_HANDLE_VALUE, "the file saved could not be held") {
		return
	}
	defer win32.CloseHandle(held)
	// Each looked at once only, as this thread's waits for a file another holds are none: whatever keeps them out fails
	// them, however busy the machine is.
	file_busy_wait = 1
	defer file_busy_wait = 0
	data, read := read_file(path, context.temp_allocator)
	testing.expectf(t, read && string(data) == "first", "a file a save held was not read: %v", read)
	testing.expect(t, save(path, transmute([]byte)string("second")), "a file a save held was not replaced")
	data, read = read_file(path, context.temp_allocator)
	testing.expect(t, read && string(data) == "second")
}

@(private = "file")
drawn_staging: byte

// A save whose staging file someone else deletes as it writes, which they may (STAGING_SHARE): a user deleting what
// looks left behind, or an older zspd clearing what it took for that, by name. It fails at once, and what it was to
// replace stays as it was. Its rename was refused as if the file it replaces were busy, and waited all of
// FILE_BUSY_WAIT for nothing; here as long as 30 s, which this would have waited.
@(test)
files_save_of_a_deleted_staging_file_fails_at_once :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-gone-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "roster")
	testing.expect(t, save(path, transmute([]byte)string("first")))
	drawn_staging = 7
	staging_random = proc(into: []byte) {
		for &b in into {
			b = drawn_staging
		}
	}
	defer staging_random = nil
	name := staging_name(path)
	s, made := staging_make(path)
	if !testing.expect(t, made, "no staging file was made") {
		return
	}
	defer win32.CloseHandle(s.handle)
	testing.expect(t, bool(win32.DeleteFileW(win32.utf8_to_wstring(name, context.temp_allocator))), "the staging file a save held could not be deleted")
	whole, ok := full_path(path)
	testing.expect(t, ok)
	file_busy_wait = 30 * time.Second
	defer file_busy_wait = 0
	start := time.tick_now()
	renamed := rename_file(s.handle, whole)
	took := time.tick_since(start)
	testing.expectf(t, !renamed && took < 10 * time.Second, "a staging file deleted as it was renamed: renamed %v, after %v", renamed, took)
	kept, read := read_file(path, context.temp_allocator)
	testing.expect(t, read && string(kept) == "first", "what the save was to replace was not left as it was")
}

