#+build !linux
#+build !darwin
#+build !openbsd
#+build !netbsd
package host

import "core:net"
import "../pipe"

@(private)
Interface :: struct {
	address:   net.Address,
	broadcast: Maybe(net.IP4_Address),
}

// Temporary memory.
@(private, require_results)
interfaces :: proc() -> []Interface {
	out := make([dynamic]Interface, context.temp_allocator)
	list, err := net.enumerate_interfaces(context.temp_allocator)
	if err != nil {
		return nil
	}
	for i in list {
		for lease in i.unicast {
			all: Maybe(net.IP4_Address)
			ip, v4 := lease.address.(net.IP4_Address)
			if mask, has := lease.netmask.(net.IP4_Address); has && v4 {
				all = net.IP4_Address{ip[0] | ~mask[0], ip[1] | ~mask[1], ip[2] | ~mask[2], ip[3] | ~mask[3]}
			}
			if lease.address != nil {
				append(&out, Interface{lease.address, all})
			}
		}
	}
	return out[:]
}

// This machine's IPv6 addresses on adapters that are up, each with what the system says of it, and its cards' hardware
// addresses: for pipe.v6_choose; not ok if the system would not say. On Windows, GetAdaptersAddresses says it, as core:net hands it on: an address is
// temporary whose SuffixOrigin is IpSuffixOriginRandom and its PrefixOrigin IpPrefixOriginRouterAdvertisement (the
// public one, randomized or not, is IpSuffixOriginLinkLayerAddress; netsh calls these Temporary and Public), and its
// DadState says whether it is deprecated, tentative or duplicate (or invalid, taken as that). Windows prefers temporary
// addresses as sources wherever it makes them (UseTemporaryAddresses), so they are .Preferred. On FreeBSD core:net says
// none of this: no address there is .Told. Temporary memory.
@(private, require_results)
v6_addresses :: proc(preferred: bool) -> (all: []pipe.V6_Address, hardware: []pipe.Hardware, ok: bool) {
	out := make([dynamic]pipe.V6_Address, context.temp_allocator)
	cards := make([dynamic]pipe.Hardware, context.temp_allocator)
	list, err := net.enumerate_interfaces(context.temp_allocator)
	if err != nil {
		return
	}
	for i in list {
		if h, card := hardware_parse(i.physical_address); card {
			append(&cards, h)
		}
		if .Up not_in i.link.state && ODIN_OS == .Windows {
			continue
		}
		for lease in i.unicast {
			ip, v6 := lease.address.(net.IP6_Address)
			if !v6 {
				continue
			}
			v: pipe.V6_Address
			for part, k in ip {
				v.ip[k * 2], v.ip[k * 2 + 1] = byte(u16(part) >> 8), byte(u16(part))
			}
			when ODIN_OS == .Windows {
				v.flags += {.Told}
				if lease.origin.suffix == .Random && lease.origin.prefix == .Router_Advertisement {
					v.flags += {.Temporary, .Preferred}
				}
				#partial switch lease.address_duplication {
				case .Deprecated:
					v.flags += {.Deprecated}
				case .Tentative:
					v.flags += {.Tentative}
				case .Duplicate, .Invalid:
					v.flags += {.Duplicate}
				}
			}
			append(&out, v)
		}
	}
	return out[:], cards[:], true
}

// A card's address as core:net writes it, its bytes in hex with something between each.
@(private = "file", require_results)
hardware_parse :: proc(s: string) -> (h: pipe.Hardware, ok: bool) {
	digit :: proc(c: byte) -> (int, bool) {
		switch c {
		case '0' ..= '9': return int(c - '0'), true
		case 'a' ..= 'f': return int(c - 'a' + 10), true
		case 'A' ..= 'F': return int(c - 'A' + 10), true
		}
		return 0, false
	}
	for at := 0; at + 2 <= len(s); at += 3 {
		hi, ok1 := digit(s[at])
		lo, ok2 := digit(s[at + 1])
		if !ok1 || !ok2 || h.n == 8 {
			return {}, false
		}
		h.bytes[h.n] = byte(hi << 4 | lo)
		h.n += 1
	}
	return h, h.n == 6 || h.n == 8
}
