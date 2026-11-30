package host

import "core:log"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "../pipe"

_ :: strconv // Linux's own way is read with it

// What the system says of each of this machine's IPv6 addresses, as v6_addresses reads it (netlink on Linux,
// SIOCGIFAFLAG_IN6 on macOS, GetAdaptersAddresses on Windows), held to what another of the system's ways says of it:
// /proc/net/if_inet6 on Linux, ifconfig on macOS, netsh on Windows. Every address read is told of, temporary,
// deprecated, tentative and duplicate as the other says. Where the machine has temporary addresses (as home-laptop and
// WING-PC do), this is where it shows that they are read as such. An address whose flags changed between two reads (a
// temporary one aged meanwhile) is passed over. Run on each machine at hand, it says what pipe.v6_choose makes of them.
@(test)
v6_addresses_are_the_systems :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin && ODIN_OS != .Windows {
		return
	}
	before, cards, ok := v6_addresses(true)
	if !testing.expect(t, ok, "v6_addresses read nothing") {
		return
	}
	theirs, tool_ok := system_v6(t)
	if !testing.expect(t, tool_ok, "the system's own way said nothing") {
		return
	}
	after, _, _ := v6_addresses(true)
	listed := 0
	for a in before {
		same := false
		for b in after {
			same ||= a == b
		}
		if !same {
			continue
		}
		testing.expectf(t, .Told in a.flags, "%s: nothing read", show(a.ip))
		found := false
		for s in theirs {
			if s.ip != a.ip {
				continue
			}
			found = true
			want := s.flags + {.Told}
			if .Temporary in want {
				want += {.Preferred}
			}
			testing.expectf(t, a.flags == want, "%s: read %v, where the system says %v", show(a.ip), a.flags, want)
		}
		testing.expectf(t, found, "%s: read, and not among what the system says: %v", show(a.ip), theirs)
		listed += 1
	}
	// Loopback's is up wherever the machine has IPv6.
	if s, err := net.make_unbound_udp_socket(.IP6); err == nil {
		net.close(s)
		has_loopback := false
		for a in before {
			has_loopback ||= a.ip == {15 = 1}
		}
		testing.expectf(t, has_loopback, "no ::1 among %v", before)
	}
	chosen := make([dynamic][16]byte, context.temp_allocator)
	may := pipe.v6_choose(before, cards, &chosen)
	names := make([dynamic]string, context.temp_allocator)
	for ip in chosen {
		append(&names, show(ip))
	}
	log.infof("%d addresses, as the system says; told of: %v; sends by IPv6: %v", listed, names[:], may)
}

@(private = "file")
show :: proc(ip: [16]byte) -> string {
	a: net.IP6_Address
	for &part, i in a {
		part = u16be(u16(ip[i * 2]) << 8 | u16(ip[i * 2 + 1]))
	}
	return net.address_to_string(a, context.temp_allocator)
}

@(private = "file")
parse6 :: proc(s: string) -> (ip: [16]byte, ok: bool) {
	s := s
	if i := strings.index_byte(s, '%'); i >= 0 {
		s = s[:i]
	}
	a := net.parse_ip6_address(s) or_return
	for part, i in a {
		ip[i * 2], ip[i * 2 + 1] = byte(u16(part) >> 8), byte(u16(part))
	}
	return ip, true
}

// What the system's other way says of each address: temporary, deprecated, tentative, duplicate.
@(private = "file")
system_v6 :: proc(t: ^testing.T) -> (out: [dynamic]pipe.V6_Address, ok: bool) {
	out = make([dynamic]pipe.V6_Address, context.temp_allocator)
	when ODIN_OS == .Linux {
		// address (32 hex digits), index, prefix length, scope, IFA_F_* flags, name
		table, err := os.read_entire_file("/proc/net/if_inet6", context.temp_allocator)
		if err != nil {
			return
		}
		text := string(table)
		for line in strings.split_lines_iterator(&text) {
			f := strings.fields(line, context.temp_allocator)
			if len(f) < 6 || len(f[0]) != 32 {
				continue
			}
			a: pipe.V6_Address
			for i in 0 ..< 16 {
				b, _ := strconv.parse_uint(f[0][i * 2:i * 2 + 2], 16)
				a.ip[i] = byte(b)
			}
			flags, _ := strconv.parse_uint(f[4], 16)
			if flags & 0x01 != 0 {
				a.flags += {.Temporary}
			}
			if flags & 0x08 != 0 {
				a.flags += {.Duplicate}
			}
			if flags & 0x20 != 0 {
				a.flags += {.Deprecated}
			}
			if flags & 0x40 != 0 {
				a.flags += {.Tentative}
			}
			append(&out, a)
		}
		return out, len(out) > 0
	} else when ODIN_OS == .Darwin {
		// "inet6 2001:db8::1 prefixlen 64 deprecated autoconf temporary", of every interface's.
		said := run(t, {"/sbin/ifconfig", "-a"}) or_return
		for line in strings.split_lines_iterator(&said) {
			f := strings.fields(line, context.temp_allocator)
			if len(f) < 2 || f[0] != "inet6" {
				continue
			}
			a: pipe.V6_Address
			a.ip = parse6(f[1]) or_continue
			for w in f[2:] {
				switch w {
				case "temporary": a.flags += {.Temporary}
				case "deprecated", "detached": a.flags += {.Deprecated}
				case "tentative": a.flags += {.Tentative}
				case "duplicated": a.flags += {.Duplicate}
				}
			}
			append(&out, a)
		}
		return out, len(out) > 0
	} else when ODIN_OS == .Windows {
		// Per interface: "Addr Type  DAD State  Valid Life  Pref. Life  Address", as "Temporary  Deprecated  4h4m4s
		// 0s  2001:db8::1"; the address types are Public, Temporary, Other, Manual, Dhcp.
		said := run(t, {"netsh", "interface", "ipv6", "show", "addresses"}) or_return
		for line in strings.split_lines_iterator(&said) {
			f := strings.fields(line, context.temp_allocator)
			if len(f) < 5 {
				continue
			}
			a: pipe.V6_Address
			a.ip = parse6(f[len(f) - 1]) or_continue
			if f[0] == "Temporary" {
				a.flags += {.Temporary}
			}
			switch f[1] {
			case "Deprecated": a.flags += {.Deprecated}
			case "Tentative": a.flags += {.Tentative}
			case "Duplicate", "Invalid": a.flags += {.Duplicate}
			}
			append(&out, a)
		}
		return out, len(out) > 0
	}
	return
}

@(private = "file")
run :: proc(t: ^testing.T, command: []string) -> (out: string, ok: bool) {
	state, stdout, stderr, err := os.process_exec({command = command}, context.temp_allocator)
	if !testing.expectf(t, err == nil && state.exited && state.exit_code == 0, "%v: %v %v %s", command, err, state, stderr) {
		return
	}
	return string(stdout), true
}
