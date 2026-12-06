#+build linux
package host

import "core:net"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// On a network made with each kind of IPv6 address there is (tests/v6_privacy.sh, which sets ZSP_V6_MADE; elsewhere this
// does nothing): what Linux says of each is read as it is, what pipe.v6_choose makes of them is what its rule says, a
// host binds a socket to each of those and to no other, and sends by IPv6 only from them. What it sends goes to
// ZSP_V6_SINK, port 9999, in the other namespace, where tests/v6_privacy.sh notes the source each came from: from the
// temporary address alone, though a second interface has an EUI-64 address in the same /64, which the system would send
// from by its own choice (RFC 6724's rule 5); and nothing at all where there is only that.
//   1: on a0, an EUI-64 address and the temporary one beside it (ZSP_V6_TEMP), a stable one, a deprecated one, a
//      tentative one, a duplicate one, and a point-to-point link's own; on a1, an EUI-64 one in the temporary one's /64. An address made meanwhile is
//      bound as Linux says so, and let go of as it says that.
//   2: an EUI-64 address on each, alone: nothing bound but ::1, nothing sent but to ::1.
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
	eui1 := ip6("2001:db8:1::21b:21ff:fe3a:4b5d")
	stable := ip6("2001:db8:2::8d3c:12a7:44e0:9b1f")
	sink := pipe.Address{ip6(os.get_env("ZSP_V6_SINK", context.temp_allocator)), 9999}
	all, cards, ok := v6_addresses()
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
	expect_flags(t, all, eui1, {.Told})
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
	testing.expect(t, h.udp.have_local6, "no socket bound to ::1")
	bound := bound_of(&h)
	ask := pipe.stun_request()
	switch made {
	case "1":
		temp := ip6(os.get_env("ZSP_V6_TEMP", context.temp_allocator))
		expect_flags(t, all, temp, {.Told, .Temporary})
		expect_flags(t, all, stable, {.Told})
		expect_flags(t, all, ip6("2001:db8:3::1111:2222:3333:4444"), {.Told, .Deprecated})
		expect_flags(t, all, ip6("2001:db8:4::4"), {.Told, .Tentative})
		expect_flags(t, all, ip6("2001:db8:5::5"), {.Told, .Tentative, .Duplicate}) // Linux keeps it tentative, having failed
		ptp := ip6("2001:db8:7::7")
		expect_flags(t, all, ptp, {.Told})
		slice.sort_by(bound, proc(a, b: [16]byte) -> bool {
			a, b := a, b
			return string(a[:]) < string(b[:])
		})
		testing.expectf(t, slice.equal(bound, [][16]byte{temp, stable, ptp}), "bound %v", bound)
		// To the sink: a knock, and an answer to a STUN request that came from it, which nobody asked for.
		udp_send(&h, []byte{byte(pipe.Type.Punch)}, sink)
		udp_input(&h, ask[:], sink)
		// And a link's packets, to a peer heard at the stable address: from there, though the temporary one is nearer
		// the sink.
		b: Batch
		b.packets[0][0], b.sizes[0], b.n = 7, 1, 1
		udp_send_batch(&h, &b, sink, stable)
		// A STUN request to the stable address, from an address in the temporary one's /64, is answered from where it
		// was asked: by the socket that heard it, as the loop has it.
		asker, aerr := net.make_bound_udp_socket(address_to({eui, 0}).address, 0)
		if testing.expect(t, aerr == nil, "no socket at the EUI-64 address to ask from") {
			defer net.close(asker)
			net.set_blocking(asker, false)
			net.send_udp(asker, ask[:], address_to({stable, u16(h.udp.port)}))
			answered: pipe.Address
			for began := time.tick_now(); answered.port == 0 && time.tick_since(began) < 5 * time.Second; {
				nbio.tick(50 * time.Millisecond)
				buf: [128]byte
				if n, from, rerr := net.recv_udp(asker, buf[:]); rerr == nil && n > 0 && buf[0] == 1 {
					answered = address_from(from)
				}
			}
			testing.expectf(t, answered.ip == stable, "asked at the stable address, answered from %v", answered.ip)
		}
		// An address made meanwhile is bound as netlink says so; one let go of, let go of.
		added := ip6("2001:db8:6::6")
		testing.expect(t, ip_run(t, {"ip", "-6", "addr", "add", "2001:db8:6::6/64", "dev", "a0", "nodad"}))
		testing.expect(t, until_bound(&h, added, true), "an address made was never bound")
		testing.expect(t, ip_run(t, {"ip", "-6", "addr", "del", "2001:db8:6::6/64", "dev", "a0"}))
		testing.expect(t, until_bound(&h, added, false), "an address let go of was never let go of")
	case "2":
		testing.expectf(t, len(bound) == 0, "bound %v", bound)
		udp_send(&h, []byte{byte(pipe.Type.Punch)}, sink)
		udp_input(&h, ask[:], sink)
		// To ::1 it still sends.
		listener, err := net.make_bound_udp_socket(net.IP6_Loopback, 0)
		if testing.expect(t, err == nil) {
			defer net.close(listener)
			at, _ := net.bound_endpoint(listener)
			nbio.set_socket_option(listener, .Receive_Timeout, time.Duration(300 * time.Millisecond))
			udp_send(&h, []byte{byte(pipe.Type.Punch)}, address_from(at))
			buf: [16]byte
			n, _, rerr := net.recv_udp(listener, buf[:])
			testing.expectf(t, rerr == nil && n == 1, "nothing came to ::1: %v", rerr)
		}
	case:
		testing.expectf(t, false, "ZSP_V6_MADE=%s", made)
	}
}

// The addresses a host has sockets bound to, in order.
@(private = "file")
bound_of :: proc(h: ^Host) -> [][16]byte {
	out := make([dynamic][16]byte, context.temp_allocator)
	for b in h.udp.v6_at {
		append(&out, b.ip)
	}
	return out[:]
}

// Runs the host's loop as host_run does, a turn at a time, until an address is bound, or is not: at most 5 seconds.
@(private = "file")
until_bound :: proc(h: ^Host, ip: [16]byte, want: bool) -> bool {
	for began := time.tick_now(); time.tick_since(began) < 5 * time.Second; {
		nbio.tick(100 * time.Millisecond)
		links_run(h)
		if slice.contains(bound_of(h), ip) == want {
			return true
		}
	}
	return false
}

@(private = "file")
ip_run :: proc(t: ^testing.T, command: []string) -> bool {
	state, _, stderr, err := os.process_exec({command = command}, context.temp_allocator)
	return testing.expectf(t, err == nil && state.exited && state.exit_code == 0, "%v: %v %v %s", command, err, state, stderr)
}
