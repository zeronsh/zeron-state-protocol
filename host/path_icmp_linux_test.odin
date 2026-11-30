#+build linux
package host

import "core:sys/posix"
import "core:testing"

// A host's link sockets heed no ICMP of the path's size, which anyone may forge, refusing only what is larger than the
// interface (IP_PMTUDISC_PROBE): were they told a path of 552, as ICMP may, every packet of a link would be refused.
@(test)
link_sockets_heed_no_word_of_the_path :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w))
	defer world_destroy(&w)
	for i in 1 ..= 2 {
		u := &w.hosts[i].udp
		testing.expect_value(t, mtu_discover(u.socket, posix.IPPROTO_IP, 10), 3) // IP_MTU_DISCOVER
		if u.have_local6 {
			testing.expect_value(t, mtu_discover(u.local6.socket, posix.IPPROTO_IPV6, 23), 3) // IPV6_MTU_DISCOVER
		}
		for s in u.v6 {
			testing.expect_value(t, mtu_discover(s.socket, posix.IPPROTO_IPV6, 23), 3)
		}
	}
}

@(private = "file")
mtu_discover :: proc(socket: $S, level: i32, option: int) -> i32 {
	x: i32 = -1
	n := posix.socklen_t(size_of(x))
	posix.getsockopt(posix.FD(socket), level, posix.Sock_Option(option), &x, &n)
	return x
}
