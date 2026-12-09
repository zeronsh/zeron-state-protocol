package zsp_rivet

import "core:sys/posix"

@(private = "file")
SOCK_CLOEXEC :: 0o2000000

stop_pair :: proc() -> (pair: [2]posix.FD, ok: bool) {
	ok = posix.socketpair(.UNIX, posix.Sock(i32(posix.Sock.STREAM) | SOCK_CLOEXEC), posix.Protocol(0), &pair) == .OK
	return
}
