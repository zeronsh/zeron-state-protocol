#+build linux
package host

import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// How long the calling thread has been ready to run and not run, in all (see Control): the second of
// /proc/thread-self/schedstat, in nanoseconds; none if it cannot be read.
@(private)
queued_for_cores :: proc() -> time.Duration {
	said, err := os.read_entire_file("/proc/thread-self/schedstat", context.temp_allocator)
	if err != nil {
		return 0
	}
	fields := strings.fields(string(said), context.temp_allocator)
	if len(fields) < 2 {
		return 0
	}
	ns, parsed := strconv.parse_i64(fields[1])
	return time.Duration(ns) if parsed else 0
}
