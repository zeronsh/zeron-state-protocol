#+build linux
package zsp_rivet

import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

queued_between :: proc(sending, taking: net.TCP_Socket) -> int {
	unsent, unread: i32
	linux.ioctl(linux.Fd(sending), 0x5411, uintptr(&unsent))
	linux.ioctl(linux.Fd(taking), 0x541B, uintptr(&unread))
	return int(unsent) + int(unread)
}

resident :: proc() -> int {
	data, err := os.read_entire_file("/proc/self/statm", context.temp_allocator)
	if err != nil {
		return 0
	}
	fields := strings.fields(string(data), context.temp_allocator)
	if len(fields) < 2 {
		return 0
	}
	pages, _ := strconv.parse_int(fields[1], 10)
	return pages * int(posix.sysconf(._PAGESIZE))
}
