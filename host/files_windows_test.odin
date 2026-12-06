#+build windows
package host

import "core:os"
import "core:testing"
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
