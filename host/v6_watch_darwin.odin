#+build darwin
package host

import "core:c"
import "core:net"
import "core:sys/posix"
import "pkg:github.com/zeronsh/odinlibs/nbio"

foreign import system "system:System"

@(default_calling_convention = "c", private = "file")
foreign system {
	ioctl :: proc(fd: posix.FD, request: c.ulong, #c_vararg args: ..rawptr) -> c.int ---
}

@(private)
V6_Watch :: struct {
	fd: posix.FD,
	op: ^nbio.Operation,
	on: bool,
}

@(private)
v6_watch_open :: proc(h: ^Host) {
	w := &h.udp.watch
	PF_SYSTEM :: 32
	SYSPROTO_EVENT :: 1
	SIOCSKEVFILT :: 0x800c6502
	fd := socket_cloexec(posix.AF(PF_SYSTEM), .RAW, posix.Protocol(SYSPROTO_EVENT))
	if fd < 0 {
		return
	}
	posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | posix.O_NONBLOCK)
	filter := [3]u32{1, 1, 6}
	if ioctl(fd, SIOCSKEVFILT, &filter) != 0 {
		posix.close(fd)
		return
	}
	w.fd, w.on = fd, true
	v6_watch_listen(h)
}

@(private = "file")
v6_watch_listen :: proc(h: ^Host) {
	h.udp.watch.op = nbio.poll_poly(net.UDP_Socket(h.udp.watch.fd), .Receive, h, proc(op: ^nbio.Operation, h: ^Host) {
		w := &h.udp.watch
		w.op = nil
		if op.poll.result != .Ready {
			return
		}
		buf: [4096]byte
		for posix.read(w.fd, raw_data(buf[:]), len(buf)) > 0 {
		}
		h.udp.v6_stale = true
		v6_watch_listen(h)
	})
}

@(private)
v6_watch_close :: proc(h: ^Host) {
	w := &h.udp.watch
	if !w.on {
		return
	}
	if w.op != nil {
		nbio.remove(w.op)
	}
	posix.close(w.fd)
	w^ = {}
}
