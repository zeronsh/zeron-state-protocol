#+build linux
package host

import "core:net"
import "core:os"
import "core:slice"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "../pipe"
import "../third_party/nbio"

// On a network made with each kind of IPv6 address there is (tests/v6_privacy.sh, which sets ZSP_V6_MADE; elsewhere this
// does nothing): what Linux says of each is read as it is, what pipe.v6_choose makes of them is what its rule says, a
// socket that asks to send from a temporary address does, and a host sends by IPv6 only where it may.
//   1: an EUI-64 address and the temporary one beside it (ZSP_V6_TEMP), a stable one, a deprecated one, a tentative
//      one and a duplicate one: told of, the temporary and the stable one; IPv6 is sent by.
//   2: the EUI-64 one alone: none is told of, and nothing is sent by IPv6 but to ::1.
@(test)
v6_on_a_made_network :: proc(t: ^testing.T) {
	made := os.get_env("ZSP_V6_MADE", context.temp_allocator)
	if made == "" {
		return
	}
	ip6 :: proc(s: string) -> (ip: [16]byte) {
		a, ok := net.parse_ip6_address(s)
		assert(ok, s)
		for part, i in a {
			ip[i * 2], ip[i * 2 + 1] = byte(u16(part) >> 8), byte(u16(part))
		}
		return
	}
	eui := ip6("2001:db8:1::21b:21ff:fe3a:4b5c")
	stable := ip6("2001:db8:2::8d3c:12a7:44e0:9b1f")
	all, cards, ok := v6_addresses(true)
	if !testing.expect(t, ok) {
		return
	}
	flags_of :: proc(all: []pipe.V6_Address, ip: [16]byte) -> (pipe.V6_Flags, bool) {
		for a in all {
			if a.ip == ip {
				return a.flags, true
			}
		}
		return {}, false
	}
	expect_flags :: proc(t: ^testing.T, all: []pipe.V6_Address, ip: [16]byte, want: pipe.V6_Flags, loc := #caller_location) {
		got, found := flags_of(all, ip)
		testing.expectf(t, found && got == want, "%v: read %v (found %v), not %v", ip, got, found, want, loc = loc)
	}
	testing.expectf(t, slice.contains(cards, pipe.Hardware{{0x00, 0x1b, 0x21, 0x3a, 0x4b, 0x5c, 0, 0}, 6}), "the card's address is not among %v", cards)
	expect_flags(t, all, eui, {.Told})
	chosen := make([dynamic][16]byte, context.temp_allocator)
	may := pipe.v6_choose(all, cards, &chosen)
	h: Host
	base, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(base, "zsp-v6-made-*", context.allocator)
	testing.expect(t, derr == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	if !testing.expect(t, host_init(&h, {dir = dir, full = true, udp_port = 0})) {
		return
	}
	defer host_destroy(&h)
	switch made {
	case "1":
		temp := ip6(os.get_env("ZSP_V6_TEMP", context.temp_allocator))
		expect_flags(t, all, temp, {.Told, .Temporary, .Preferred})
		expect_flags(t, all, stable, {.Told})
		expect_flags(t, all, ip6("2001:db8:3::1111:2222:3333:4444"), {.Told, .Deprecated})
		expect_flags(t, all, ip6("2001:db8:4::4"), {.Told, .Tentative})
		expect_flags(t, all, ip6("2001:db8:5::5"), {.Told, .Tentative, .Duplicate}) // Linux keeps it tentative, having failed
		slice.sort_by(chosen[:], proc(a, b: [16]byte) -> bool {
			a, b := a, b
			return string(a[:]) < string(b[:])
		})
		testing.expectf(t, may && slice.equal(chosen[:], [][16]byte{temp, stable}), "chose %v (may send %v)", chosen, may)
		// Sent from the temporary address where asked, from the EUI-64 one, which the system is set to prefer, where not.
		testing.expect_value(t, source_to(ip6("2001:db8:1::99"), true), temp)
		testing.expect_value(t, source_to(ip6("2001:db8:1::99"), false), eui)
		sends_v6(t, &h, temp, true)
	case "2":
		testing.expectf(t, !may && len(chosen) == 0, "chose %v (may send %v)", chosen, may)
		sends_v6(t, &h, eui, false)
		sends_v6(t, &h, {15 = 1}, true)
	case:
		testing.expectf(t, false, "ZSP_V6_MADE=%s", made)
	}
}

// The address the system sends from to another, by an IPv6 socket that asks for temporary ones or for public ones.
@(private = "file")
source_to :: proc(to: [16]byte, temporary: bool) -> (from: [16]byte) {
	s, err := nbio.create_udp_socket(.IP6)
	if err != nil {
		return
	}
	defer net.close(s)
	nbio.set_socket_option(s, .IPv6_Prefer_Temporary, temporary)
	addr := linux.Sock_Addr_In6{sin6_family = .INET6, sin6_port = 9, sin6_addr = to}
	if linux.connect(linux.Fd(s), &addr) != .NONE {
		return
	}
	got: linux.Sock_Addr_Any
	if linux.getsockname(linux.Fd(s), &got) != .NONE {
		return
	}
	return got.ipv6.sin6_addr
}

// Whether what a host sends to an address of this machine's by IPv6 comes; where Linux hosts have no IPv6 socket of
// their own yet (before #47), nothing is asked.
@(private = "file")
sends_v6 :: proc(t: ^testing.T, h: ^Host, to: [16]byte, want: bool, loc := #caller_location) {
	if !h.udp.have6 {
		return
	}
	_ = udp_v6(h) // as when it tells a peer of its addresses
	listener, err := net.make_bound_udp_socket(net.IP6_Any, 0)
	if !testing.expect(t, err == nil, loc = loc) {
		return
	}
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	nbio.set_socket_option(listener, .Receive_Timeout, time.Duration(300 * time.Millisecond))
	udp_send(h, []byte{byte(pipe.Type.Punch)}, {to, u16(at.port)})
	buf: [16]byte
	n, _, rerr := net.recv_udp(listener, buf[:])
	testing.expectf(t, (rerr == nil && n == 1) == want, "sent to %v: came %v (%v), not %v", to, n, rerr, want, loc = loc)
}
