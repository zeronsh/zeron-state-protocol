#+build !windows
#+build !freebsd
package host

import "core:net"
import "core:testing"

@(private)
held_to_the_system :: proc(t: ^testing.T, mine: []Interface) {
	for i in mine {
		if _, v4 := i.address.(net.IP4_Address); !v4 {
			continue
		}
		s, err := net.make_bound_udp_socket(i.address, 0)
		if testing.expectf(t, err == nil, "%v is no address of this machine's: %v", i.address, err) {
			net.close(s)
		}
	}
}
