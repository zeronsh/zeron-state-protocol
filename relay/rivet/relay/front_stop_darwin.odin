package zsp_rivet

import "core:sys/posix"

stop_pair :: proc() -> (pair: [2]posix.FD, ok: bool) {
	made := posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &pair)
	posix.fcntl(pair[0], .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(pair[1], .SETFD, posix.FD_CLOEXEC)
	return pair, made == .OK
}
