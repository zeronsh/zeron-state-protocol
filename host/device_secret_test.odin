package host

import "core:os"
import "core:testing"
import "../tests/testlog"

// A device's secret is made once, where there is none, and is the same at every start after.
@(test)
device_secret_made_once :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-secret-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	first, made := device_secret(dir)
	testing.expect(t, made, "no secret made where there was none")
	again, read := device_secret(dir)
	testing.expect(t, read)
	testing.expect(t, first == again, "the device's secret was not the same at the next start")
	both, held := device_secret(dir, true)
	testing.expect(t, held && both == first)
}

// What stands where the secret is kept, and cannot be read as one, is never replaced: the start fails, and leaves it.
@(test)
device_secret_never_made_in_place_of_what_is_there :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test) // what the start says of the file it leaves, as it is meant to
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-secret-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "device.key")

	// A directory in its place: no file to read, though something is there.
	testing.expect(t, os.make_directory(path) == nil)
	_, ok := device_secret(dir)
	testing.expect(t, !ok, "a secret was made where a directory stands")
	testing.expect(t, os.is_dir(path), "what stood where the secret is kept was replaced")
	testing.expect(t, os.remove(path) == nil)

	// One of the wrong size, as a file cut short or another's.
	short := []byte{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31}
	testing.expect(t, os.write_entire_file(path, short) == nil)
	for held in ([]bool{false, true}) {
		_, ok = device_secret(dir, held)
		testing.expect(t, !ok, "a secret of the wrong size was taken, or another made in its place")
		data, rerr := os.read_entire_file(path, context.temp_allocator)
		testing.expect(t, rerr == nil && string(data) == string(short), "a secret of the wrong size was replaced")
	}
}

// A new file is made only where there is none, and never in place of one.
@(test)
save_new_replaces_nothing :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-secret-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "file")
	made, there := save_new(path, transmute([]byte)string("first"))
	testing.expect(t, made && !there)
	made, there = save_new(path, transmute([]byte)string("second"))
	testing.expect(t, !made && there, "a new file was made in place of one")
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, rerr == nil && string(data) == "first", "the file was replaced")
	names, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	testing.expectf(t, len(names) == 1, "%d names left in the directory, not the file alone", len(names))
}
