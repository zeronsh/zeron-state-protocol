#+build linux
package calls

import "core:sys/linux"
import "core:sys/posix"

// The floor's sockets, close-on-exec as every descriptor of ours is (see host/inherit), made so as they are made.
floor_fd :: proc(domain: posix.AF) -> posix.FD {
	fd, err := linux.socket(domain == .UNIX ? .UNIX : .INET, .STREAM, {.CLOEXEC}, .HOPOPT)
	return err == nil ? posix.FD(fd) : -1
}

floor_accept :: proc(fd: posix.FD) -> posix.FD {
	addr: linux.Sock_Addr_Any
	conn, err := linux.accept(linux.Fd(fd), &addr, {.CLOEXEC})
	return err == nil ? posix.FD(conn) : -1
}
