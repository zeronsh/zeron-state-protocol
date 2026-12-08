package zsp_rivet

import "core:sys/posix"

// Linux's socketpair(2) takes it in the type: what it makes is handed to no process started.
@(private = "file")
SOCK_CLOEXEC :: 0o2000000

// The two ends that tell the front to stop (stop_signals).
stop_pair :: proc() -> (pair: [2]posix.FD, ok: bool) {
	ok = posix.socketpair(.UNIX, posix.Sock(i32(posix.Sock.STREAM) | SOCK_CLOEXEC), posix.Protocol(0), &pair) == .OK
	return
}
