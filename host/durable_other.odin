#+build !darwin
#+build !windows
package host

import "core:sys/posix"

// What every sync made for durability here comes to (file_durable, dir_durable, save): so that what is said to be kept
// is kept through a loss of power, as SPEC says. An fsync, which on Linux writes out the file's data and what the system
// knows of it (its size among it), and has the drive write out its cache, where the drive has one and the file system
// was not told not to (barrier=0, nobarrier). Not fdatasync, which may leave out what is needed to find the data again
// after a crash.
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
