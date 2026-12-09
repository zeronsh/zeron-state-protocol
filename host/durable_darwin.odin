#+build darwin
package host

import "core:sys/posix"

@(private)
F_FULLFSYNC :: 51

@(private)
fd_durable :: proc(fd: posix.FD) -> (how: Synced) {
	for {
		if posix.fcntl(fd, posix.FCNTL_Cmd(F_FULLFSYNC)) != -1 {
			return .Full
		}
		#partial switch posix.errno() {
		case .EINTR:
			continue
		case .ENOTSUP, .EINVAL, .ENOTTY:
		case:
			return .Failed
		}
		break
	}
	for {
		if posix.fsync(fd) == .OK {
			return .Fsync
		}
		if posix.errno() != .EINTR {
			return .Failed
		}
	}
}
