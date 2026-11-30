#+build darwin
package host

import "core:sys/posix"

// A socket of the system's own, close-on-exec as every descriptor of the host's is, so that no process this one starts
// is handed it (see host_hands_a_child_nothing). macOS has no SOCK_CLOEXEC: it is set at once after, the one way there.
@(private)
socket_cloexec :: proc(domain: posix.AF, type: posix.Sock, protocol: posix.Protocol = .IP) -> posix.FD {
	fd := posix.socket(domain, type, protocol)
	if fd >= 0 {
		posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	}
	return fd
}
