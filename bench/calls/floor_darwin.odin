#+build darwin
package calls

import "core:sys/posix"

floor_fd :: proc(domain: posix.AF) -> posix.FD {
	fd := posix.socket(domain, .STREAM)
	if fd >= 0 {
		posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	}
	return fd
}

floor_accept :: proc(fd: posix.FD) -> posix.FD {
	conn := posix.accept(fd, nil, nil)
	if conn >= 0 {
		posix.fcntl(conn, .SETFD, posix.FD_CLOEXEC)
	}
	return conn
}
