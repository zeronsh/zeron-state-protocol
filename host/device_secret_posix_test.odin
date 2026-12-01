#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../tests/testlog"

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
