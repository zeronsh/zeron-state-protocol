#+build darwin
package host

import "core:sys/posix"

@(private)
socket_cloexec :: proc(domain: posix.AF, type: posix.Sock, protocol: posix.Protocol = .IP) -> posix.FD {
	fd := posix.socket(domain, type, protocol)
	if fd >= 0 {
		posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	}
	return fd
}
