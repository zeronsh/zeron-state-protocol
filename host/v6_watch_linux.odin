#+build linux
package host

import "core:net"
import "core:sys/linux"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// What tells the host that this machine's addresses changed: a netlink socket that hears every change to an IPv6
// address (RTMGRP_IPV6_IFADDR: one made, let go of, deprecated, or settled by DAD) and to a link (RTMGRP_LINK: one up or
// down, which addresses on it come and go with). It wakes the loop only when the network changes: nothing while it is
// still. What it says is not read: only that something changed, and the host reads the system afresh (udp_v6).
@(private)
V6_Watch :: struct {
	fd: linux.Fd,
	op: ^nbio.Operation,
	on: bool,
}

@(private)
v6_watch_open :: proc(h: ^Host) {
	w := &h.udp.watch
	fd, err := linux.socket(.NETLINK, .RAW, {.CLOEXEC, .NONBLOCK}, .UNSPECIFIED) // NETLINK_ROUTE
	if err != .NONE {
		return
	}
	// sockaddr_nl: family, a pad, the port (0: the kernel's to give), the groups heard.
	Sockaddr_Nl :: struct {
		family: u16,
		pad:    u16,
		pid:    u32,
		groups: u32,
	}
	RTMGRP_LINK :: 0x1
	RTMGRP_IPV6_IFADDR :: 0x100
	addr := Sockaddr_Nl{family = 16, groups = RTMGRP_LINK | RTMGRP_IPV6_IFADDR}
	if linux.syscall(linux.SYS_bind, fd, &addr, size_of(addr)) != 0 {
		linux.close(fd)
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
		// All that came, let go of: one change or many, the system is read once, as links next run.
		buf: [8192]byte
		for {
			_, err := linux.recv(w.fd, buf[:], {.DONTWAIT})
			if err == .EAGAIN || (err != .NONE && err != .ENOBUFS && err != .EINTR) {
				break
			}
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
	linux.close(w.fd)
	w^ = {}
}
