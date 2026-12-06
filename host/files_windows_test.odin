#+build windows
package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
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

// A file a save is putting in place, on NTFS, is not there by its name for a while: from when the rename takes the name
// from the file it replaces until it gives it to the one renamed (see not_found). Neither read_file_said nor file_there
// says that is no file, while the save holds its staging file, which keeps its name meanwhile: they wait for the save,
// and find what it put there. Here the name is left without a file for longer than a rename leaves it, as a save of a
// file there was none of does while it writes; and the file put in place by another thread, as a save would. They said
// .Absent: and with a single save at a time, the running node's roster or keys, read by a governance call, were none
// for a moment, as were what a store's roster had been (roster_taken).
@(test)
files_being_put_in_place_are_waited_for :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-saving-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "roster")
	s, made := staging_make(path)
	if !testing.expect(t, made, "no staging file was made") {
		return
	}
	saved := transmute([]byte)string("saved")
	n: win32.DWORD
	testing.expect(t, bool(win32.WriteFile(s.handle, raw_data(saved), win32.DWORD(len(saved)), &n, nil)))
	whole, ok := full_path(path)
	testing.expect(t, ok)
	Put :: struct {
		handle: win32.HANDLE,
		whole:  []u16,
		put:    bool,
	}
	put := Put{s.handle, whole, false}
	putter := thread.create_and_start_with_poly_data(&put, proc(p: ^Put) {
		time.sleep(100 * time.Millisecond)
		p.put = rename_file(p.handle, p.whole)
		win32.CloseHandle(p.handle)
	})
	file_busy_wait = 30 * time.Second // to wait on: never as long as that
	defer file_busy_wait = 0
	there := file_there(path)
	data, read := read_file_said(path, context.temp_allocator)
	thread.join(putter)
	thread.destroy(putter)
	testing.expect(t, put.put, "the staging file was not put in place")
	testing.expectf(t, there == .Read, "a file being put in place was said to be %v", there)
	testing.expectf(t, read == .Read && string(data) == "saved", "a file being put in place was read as %v: %q", read, string(data))
}

// Where the name has no file, nor a save of it under way, that is said at once: though a staging file be there, left
// behind by a process that ended mid-save, or one of another file whose name begins with this one's. Where a save of it
// has been under way for all of FILE_BUSY_WAIT, the read fails: it is neither there nor certainly not.
@(test)
files_none_of_are_absent_at_once :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-none-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "roster")
	testing.expect(t, os.write_entire_file(staging_name(path), transmute([]byte)string("left")) == nil)
	other, made_other := staging_make(file_in(dir, "roster.old"))
	if !testing.expect(t, made_other, "no staging file was made") {
		return
	}
	defer staging_drop(other)
	file_busy_wait = 30 * time.Second
	start := time.tick_now()
	there := file_there(path)
	_, read := read_file_said(path, context.temp_allocator)
	took := time.tick_since(start)
	file_busy_wait = 0
	testing.expectf(t, there == .Absent && read == .Absent && took < 10 * time.Second, "a file there is none of was said to be %v and read as %v, after %v", there, read, took)
	held, made := staging_make(path)
	if !testing.expect(t, made, "no staging file was made") {
		return
	}
	defer staging_drop(held)
	file_busy_wait = 1 // as if FILE_BUSY_WAIT had gone by
	defer file_busy_wait = 0
	there = file_there(path)
	_, read = read_file_said(path, context.temp_allocator)
	testing.expectf(t, there == .Failed && read == .Failed, "a file being put in place for too long was said to be %v and read as %v", there, read)
}

// How long files_saved_one_at_a_time_are_never_absent runs: longer to look for what it rules out, which on WING-PC under
// load showed about once a minute.
VANISH_SECONDS :: #config(ZSP_VANISH_SECONDS, 1)

// One file saved, again and again, by one thread, and read by another all the while, which never finds it absent.
// read_file_said did, for 10 to 500 ms at a time, where the disk was busy (see not_found; tests/vanish).
@(test)
files_saved_one_at_a_time_are_never_absent :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-saved-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	Saving :: struct {
		path:          string,
		done:          bool,
		saves, failed: int,
	}
	s := Saving {
		path = strings.clone(file_in(dir, "roster")), // as temporary memory is let go of below
	}
	defer delete(s.path)
	testing.expect(t, save(s.path, transmute([]byte)string("first")))
	saver := thread.create_and_start_with_poly_data(&s, proc(s: ^Saving) {
		for !sync.atomic_load(&s.done) {
			if save(s.path, transmute([]byte)string("saved again")) {
				s.saves += 1
			} else {
				s.failed += 1
			}
			free_all(context.temp_allocator)
		}
	})
	reads, absent, failed: int
	for start := time.tick_now(); time.tick_since(start) < VANISH_SECONDS * time.Second; reads += 1 {
		_, read := read_file_said(s.path, context.temp_allocator)
		absent += 1 if read == .Absent else 0
		failed += 1 if read == .Failed else 0
		free_all(context.temp_allocator)
	}
	sync.atomic_store(&s.done, true)
	thread.join(saver)
	thread.destroy(saver)
	testing.expectf(t, absent == 0 && failed == 0 && s.failed == 0, "of %d reads beside %d saves (%d failed), %d found no file and %d failed", reads, s.saves, s.failed, absent, failed)
}
