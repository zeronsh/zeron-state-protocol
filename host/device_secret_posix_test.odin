#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../tests/testlog"

// On a file system with no links (FAT, exFAT), a new file is still made, once, and never in place of one.
@(test)
save_new_without_links :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-secret-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	save_new_unlinked = true
	defer save_new_unlinked = false
	first, made := device_secret(dir)
	testing.expect(t, made, "no secret made where links are not had")
	again, read := device_secret(dir)
	testing.expect(t, read && again == first, "the secret made without links was not the device's at the next start")
	other := file_in(dir, "other") // beside what a start leaves (its lock files)
	testing.expect(t, os.make_directory(other) == nil)
	path := file_in(other, "file")
	ok, there := save_new(path, transmute([]byte)string("first"))
	testing.expect(t, ok && !there)
	ok, there = save_new(path, transmute([]byte)string("second"))
	testing.expect(t, !ok && there, "a new file was made in place of one, without links")
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, rerr == nil && string(data) == "first", "the file was replaced")
	names, _ := os.read_all_directory_by_path(other, context.temp_allocator)
	testing.expectf(t, len(names) == 1, "%d names left in the directory, not the file alone", len(names))
}

// A secret this process may not read, as one made unreadable, is not taken for none: the start fails, and the file is
// left as it was, the device's still. (Not so for root, which reads it anyway: then the start finds it as it was.)
@(test)
device_secret_unreadable_is_kept :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test) // what the start says of the file it leaves, as it is meant to
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-secret-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "device.key")
	first, made := device_secret(dir)
	testing.expect(t, made)
	name := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {}) == .OK)
	for held in ([]bool{false, true}) {
		secret, ok := device_secret(dir, held)
		if posix.geteuid() == 0 {
			testing.expect(t, ok && secret == first) // root reads what nobody else may
			continue
		}
		testing.expect(t, !ok, "a secret not read was taken for none, and another made")
	}
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR}) == .OK)
	again, ok := device_secret(dir)
	testing.expect(t, ok && again == first, "the device's secret was replaced while it could not be read")
}
