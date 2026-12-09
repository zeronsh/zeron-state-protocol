#+build linux
package host

import "core:net"
import "core:sys/linux"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
V6_Watch :: struct {
	fd: linux.Fd,
	op: ^nbio.Operation,
	on: bool,
}

@(private)
v6_watch_open :: proc(h: ^Host) {
	w := &h.udp.watch
	fd, err := linux.socket(.NETLINK, .RAW, {.CLOEXEC, .NONBLOCK}, .UNSPECIFIED)
	if err != .NONE {
		return
	}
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
