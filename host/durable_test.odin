package host

import "base:runtime"
import "core:math/rand"
import "core:os"
import "core:testing"

@(test)
durable_file_and_directory :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-durable-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	f, ferr := os.open(file_in(dir, "file"), {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
	testing.expect(t, ferr == nil)
	defer os.close(f)
	_, werr := os.write(f, transmute([]byte)string("kept"))
	testing.expect(t, werr == nil)
	testing.expect(t, file_durable(f))
	testing.expect(t, dir_durable(dir))
	testing.expect(t, dir_durable(base))
	testing.expect(t, dir_removed_durable(dir))
}

@(test)
durable_syncs_take_nothing :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-nothing-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	f, ferr := os.open(file_in(dir, "file"), {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
	testing.expect(t, ferr == nil)
	defer os.close(f)
	{
		context.allocator = runtime.panic_allocator()
		context.temp_allocator = runtime.panic_allocator()
		testing.expect(t, file_durable(f))
		testing.expect(t, dir_durable(dir))
		testing.expect(t, dir_removed_durable(dir))
	}
}

@(test)
durable_a_file_is_no_directory :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-file-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	file := file_in(dir, "file")
	testing.expect(t, os.write_entire_file(file, transmute([]byte)string("not a directory")) == nil)
	testing.expect(t, !dir_make(file), "a file made a directory")
	testing.expect(t, !dir_make(file_in(file, "below")), "a directory made in a file")
	testing.expect(t, !dir_durable(file), "a file kept as a directory")
	testing.expect(t, !dir_removed_durable(file), "a file's names kept removed")
}

@(test)
durable_a_bare_name_saves :: proc(t: ^testing.T) {
	name: [24]byte
	copy(name[:], "zsp-bare-")
	for &b in name[9:] {
		b = 'a' + byte(rand.int_max(26))
	}
	path := string(name[:])
	defer os.remove(path)
	testing.expect(t, save(path, transmute([]byte)string("kept")), "a file saved by a bare name not kept")
	testing.expect(t, dir_durable(""), "the directory the process is in, named \"\", not kept")
}
