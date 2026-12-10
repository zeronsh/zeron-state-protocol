#+build darwin
package zsp_rivet

import "core:c"
import "core:net"
import "core:sys/posix"

foreign import libc "system:System"

@(default_calling_convention = "c")
foreign libc {
	ioctl :: proc(fd: c.int, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

queued_between :: proc(sending, taking: net.TCP_Socket) -> int {
	unsent, unread: i32
	size := posix.socklen_t(size_of(unsent))
	posix.getsockopt(posix.FD(sending), posix.SOL_SOCKET, posix.Sock_Option(0x1024), &unsent, &size)
	ioctl(c.int(taking), 0x4004667F, &unread)
	return int(unsent) + int(unread)
}
