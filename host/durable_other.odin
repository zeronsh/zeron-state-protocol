#+build !darwin
#+build !windows
package host

import "core:sys/posix"

@(private)
fd_durable :: proc(fd: posix.FD) -> (how: Synced) {
	for {
		if posix.fsync(fd) == .OK {
			return .Fsync
		}
		if posix.errno() != .EINTR {
			return .Failed
		}
	}
}
