package host

import "core:log"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "../pipe"

_ :: strconv

@(test)
v6_addresses_are_the_systems :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin && ODIN_OS != .Windows {
		return
	}
	before, cards, ok := v6_addresses()
	if !testing.expect(t, ok, "v6_addresses read nothing") {
		return
	}
	theirs, tool_ok := system_v6(t)
	if !testing.expect(t, tool_ok, "the system's own way said nothing") {
		return
	}
	after, _, _ := v6_addresses()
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
			testing.expectf(t, a.flags == want, "%s: read %v, where the system says %v", show(a.ip), a.flags, want)
		}
		testing.expectf(t, found, "%s: read, and not among what the system says: %v", show(a.ip), theirs)
		listed += 1
	}
	if s, err := net.make_unbound_udp_socket(.IP6); err == nil {
		net.close(s)
		has_loopback := false
		for a in before {
			has_loopback ||= a.ip == {15 = 1}
		}
		testing.expectf(t, has_loopback, "no ::1 among %v", before)
	}
	chosen := make([dynamic][16]byte, context.temp_allocator)
	pipe.v6_choose(before, cards, &chosen)
	names := make([dynamic]string, context.temp_allocator)
	for ip in chosen {
		append(&names, show(ip))
	}
	log.infof("%d addresses, as the system says; told of, and sent from: %v", listed, names[:])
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

@(private = "file")
system_v6 :: proc(t: ^testing.T) -> (out: [dynamic]pipe.V6_Address, ok: bool) {
	out = make([dynamic]pipe.V6_Address, context.temp_allocator)
	when ODIN_OS == .Linux {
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
				case "tentative", "optimistic": a.flags += {.Tentative}
				case "duplicated": a.flags += {.Duplicate}
				}
			}
			append(&out, a)
		}
		return out, len(out) > 0
	} else when ODIN_OS == .Windows {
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
