#+build darwin
package host

import "core:c"
import "core:net"
import "core:sys/posix"
import "../third_party/nbio"

foreign import system "system:System"

@(default_calling_convention = "c", private = "file")
foreign system {
	ioctl :: proc(fd: posix.FD, request: c.ulong, #c_vararg args: ..rawptr) -> c.int ---
}

// What tells the host that this machine's IPv6 addresses changed: the kernel's event socket (PF_SYSTEM,
// SYSPROTO_EVENT), filtered to IPv6's events alone (KEV_NETWORK_CLASS, KEV_INET6_SUBCLASS: an address made, by a person
// or by autoconfiguration, changed, or let go of), not the route socket's, which tells of every neighbour too. It wakes
// the loop only when they change. What it says is not read: only that something changed, and the host reads the system
// afresh (udp_v6). macOS says no event as an address is deprecated; one deprecated is still the machine's, and not made
// from hardware, and is let go of when next read.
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
	SIOCSKEVFILT :: 0x800c6502 // _IOW('e', 2, struct kev_request), as the SDK's headers make it
	fd := posix.socket(posix.AF(PF_SYSTEM), .RAW, posix.Protocol(SYSPROTO_EVENT))
	if fd < 0 {
		return
	}
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | posix.O_NONBLOCK)
	// struct kev_request: vendor KEV_VENDOR_APPLE, class KEV_NETWORK_CLASS, subclass KEV_INET6_SUBCLASS.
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
