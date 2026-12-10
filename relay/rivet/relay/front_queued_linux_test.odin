#+build linux
package zsp_rivet

import "core:net"
import "core:sys/linux"

queued_between :: proc(sending, taking: net.TCP_Socket) -> int {
	unsent, unread: i32
	linux.ioctl(linux.Fd(sending), 0x5411, uintptr(&unsent))
	linux.ioctl(linux.Fd(taking), 0x541B, uintptr(&unread))
	return int(unsent) + int(unread)
}
