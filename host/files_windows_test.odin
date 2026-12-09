#+build windows
package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import win32 "core:sys/windows"

@(test)
files_held_by_a_save_are_replaced :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-held-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "roster")
	testing.expect(t, save(path, transmute([]byte)string("first")))
	held := win32.CreateFileW(win32.utf8_to_wstring(path, context.temp_allocator), win32.GENERIC_WRITE | win32.DELETE, STAGING_SHARE, nil, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL, nil)
	if !testing.expect(t, held != win32.INVALID_HANDLE_VALUE, "the file saved could not be held") {
		return
	}
	defer win32.CloseHandle(held)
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
	file_busy_wait = 30 * time.Second
	defer file_busy_wait = 0
	there := file_there(path)
	data, read := read_file_said(path, context.temp_allocator)
	thread.join(putter)
	thread.destroy(putter)
	testing.expect(t, put.put, "the staging file was not put in place")
	testing.expectf(t, there == .Read, "a file being put in place was said to be %v", there)
	testing.expectf(t, read == .Read && string(data) == "saved", "a file being put in place was read as %v: %q", read, string(data))
}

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
	file_busy_wait = 1
	defer file_busy_wait = 0
	there = file_there(path)
	_, read = read_file_said(path, context.temp_allocator)
	testing.expectf(t, there == .Failed && read == .Failed, "a file being put in place for too long was said to be %v and read as %v", there, read)
}

VANISH_SECONDS :: #config(ZSP_VANISH_SECONDS, 1)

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
		path = strings.clone(file_in(dir, "roster")),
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
