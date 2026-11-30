#+build windows
package host

import "core:log"
import "core:net"
import "core:testing"
import win "core:sys/windows"

// A host's link sockets heed no ICMP of the path's size, which anyone may forge, refusing only what is larger than the
// interface (IP_PMTUDISC_PROBE, from Windows 10 1809): with IP_DONTFRAGMENT alone, Windows takes a forged Fragmentation
// Needed for a path as narrow as 576, and refused every packet of a link (WSAEMSGSIZE) until it was given up for dead.
@(test)
link_sockets_heed_no_word_of_the_path :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w))
	defer world_destroy(&w)
	for i in 1 ..= 2 {
		u := &w.hosts[i].udp
		mode, ok := mtu_discover(u.socket, win.IPPROTO_IP)
		if !ok {
			log.warnf("skipped: this Windows has no IP_MTU_DISCOVER (%d)", win.WSAGetLastError())
			return
		}
		testing.expectf(t, mode == 3, "host %d's IPv4 socket's IP_MTU_DISCOVER is %d, not IP_PMTUDISC_PROBE", i, mode)
		sockets6 := make([dynamic]net.UDP_Socket, context.temp_allocator)
		if u.have_local6 {
			append(&sockets6, u.local6.socket)
		}
		for s in u.v6 {
			append(&sockets6, s.socket)
		}
		for s in sockets6 {
			mode6, _ := mtu_discover(s, win.IPPROTO_IPV6)
			testing.expectf(t, mode6 == 3, "host %d's IPv6 socket's IPV6_MTU_DISCOVER is %d, not IP_PMTUDISC_PROBE", i, mode6)
		}
	}
}

@(private = "file")
mtu_discover :: proc(socket: $S, level: i32) -> (mode: i32, ok: bool) {
	n := i32(size_of(mode))
	mode = -1
	ok = win.getsockopt(win.SOCKET(socket), level, 71, ([^]u8)(&mode), &n) == 0
	return
}
