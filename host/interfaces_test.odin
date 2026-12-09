package host

import "core:net"
import "core:slice"
import "core:testing"

@(test)
interfaces_are_those_the_system_has :: proc(t: ^testing.T) {
	mine := interfaces()
	testing.expectf(t, slice.any_of_proc(mine, proc(i: Interface) -> bool {
		return i.address == net.Address(net.IP4_Loopback)
	}), "no loopback among %v", mine)
	held_to_the_system(t, mine)
}
