package zsp_rivet

import "core:sys/posix"

// The two ends that tell the front to stop (stop_signals). macOS has no SOCK_CLOEXEC: each is made close-on-exec at
// once after, before any other thread is started, so that no process started meanwhile is handed them.
stop_pair :: proc() -> (pair: [2]posix.FD, ok: bool) {
	made := posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &pair)
	posix.fcntl(pair[0], .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(pair[1], .SETFD, posix.FD_CLOEXEC)
	return pair, made == .OK
}
