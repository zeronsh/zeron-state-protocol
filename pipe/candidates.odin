package pipe

// Which of a machine's IPv6 addresses it tells its peers of, and which it sends from.
//
// An IPv6 address whose interface identifier (its last 8 bytes) is made from the network card's hardware address, as
// modified EUI-64 makes it (RFC 4291: the card's 6 bytes with ff:fe in their middle, so bytes 11 and 12 of the address,
// and the universal/local bit turned), is the same on every network the machine joins: whoever learns it can follow the
// machine, and knows its card. So none is ever told of. Nor is any address the system no longer uses (deprecated), has
// not yet found to be its alone (tentative, or optimistic), or found not to be (duplicate). Of each /64 that has
// temporary addresses (RFC 4941), made afresh every so often to be told of instead, only those are told of; of one that
// has none, its stable-privacy ones (RFC 7217), which differ on every network, are. So a machine that has only hardware
// addresses tells of no IPv6 address at all, and is reached by IPv4 or through a relay.
//
// What a machine sends by IPv6 carries an address of its own as its source. Left to the system to pick, as for a socket
// bound to ::, that may be any of them, a hardware one among them (RFC 6724 picks by interface before it prefers a
// temporary address, and by what the system was set to), whatever was told: and what is known of them is only as fresh
// as when it was last read. So nothing is sent by IPv6 but by a socket bound to one address told of (v6_rebind keeps
// these), or to ::1, to itself: the system sends from no other, however its interfaces, routes and addresses stand or
// change. One told of before and since deprecated keeps its socket while the system has it, to hear what is still sent
// it, but is sent from only where none told of now will do. A machine with nothing to tell of sends nothing by IPv6 but
// to itself.
//
// What the system says of an address is read where it says it: Linux by netlink (IFA_F_*), macOS by SIOCGIFAFLAG_IN6
// (IN6_IFF_*), Windows by GetAdaptersAddresses (SuffixOrigin, PrefixOrigin, DadState), and Node on Linux from
// /proc/net/if_inet6. Of an address the system says nothing of (.Told not set), whether it is temporary is not known,
// nor so whether some other is to be told of instead: it is told of to nobody, nor sent from.

V6_Flag :: enum u8 {
	Told,       // the system said what follows of it; without this nothing is known of it
	Temporary,  // RFC 4941's
	Deprecated, // to be used no longer, or (macOS) on a link it may have left
	Tentative,  // not yet known to be this machine's alone: or optimistic, which some systems send from meanwhile
	Duplicate,  // found not to be
}
V6_Flags :: bit_set[V6_Flag; u8]

V6_Address :: struct {
	ip:    [16]byte,
	flags: V6_Flags,
}

// A network card's hardware address: 6 bytes (EUI-48), or 8 (EUI-64, as of InfiniBand or FireWire).
Hardware :: struct {
	bytes: [8]byte,
	n:     int,
}

// Whether an address's interface identifier is made from a hardware address: by modified EUI-64 from any card's
// 6 bytes, which puts ff:fe in its middle (taken so whatever the universal/local bit says, for a card's address the
// system or a person chose, as a VM's, is the machine's as long as it is kept); or from one of the cards' 8 bytes,
// with that bit turned or not.
@(require_results)
v6_from_hardware :: proc(ip: [16]byte, hardware: []Hardware) -> bool {
	if ip[11] == 0xff && ip[12] == 0xfe {
		return true
	}
	for h in hardware {
		if h.n != 8 {
			continue
		}
		same := true
		for i in 1 ..< 8 {
			same &&= ip[8 + i] == h.bytes[i]
		}
		if same && (ip[8] == h.bytes[0] || ip[8] == h.bytes[0] ~ 0x02) {
			return true
		}
	}
	return false
}

// Whether an address is one a peer could be sent to by IPv6 and that says where this machine is: not loopback's, a
// link's (fe80::/10), IPv4's, or any other address_usable refuses.
@(require_results)
v6_counts :: proc(ip: [16]byte) -> bool {
	a := Address{ip, 1}
	return !address_is_v4(a) && ip != {15 = 1} && address_usable(a)
}

@(private = "file")
same_64 :: proc(a, b: [16]byte) -> bool {
	a, b := a, b
	return string(a[:8]) == string(b[:8])
}

@(private = "file")
usable :: proc(a: V6_Address, hardware: []Hardware) -> bool {
	return .Told in a.flags && a.flags & {.Deprecated, .Tentative, .Duplicate} == {} && !v6_from_hardware(a.ip, hardware)
}

// Of a machine's IPv6 addresses, as its system says of them, those to tell peers of, appended to into. Allocates
// nothing but what into grows by.
v6_choose :: proc(all: []V6_Address, hardware: []Hardware, into: ^[dynamic][16]byte) {
	for a in all {
		if !v6_counts(a.ip) || !usable(a, hardware) {
			continue
		}
		temporary_beside := false // a usable temporary address in its /64
		for b in all {
			temporary_beside ||= .Temporary in b.flags && usable(b, hardware) && same_64(a.ip, b.ip)
		}
		if (.Temporary in a.flags || !temporary_beside) && !contains(into[:], a.ip) {
			append(into, a.ip) // once, though the system lists it on two interfaces
		}
	}
}

@(private = "file")
contains :: proc(list: [][16]byte, ip: [16]byte) -> bool {
	for x in list {
		if x == ip {
			return true
		}
	}
	return false
}

// An address an IPv6 socket of this machine's is bound to, and so the only one it sends from; and whether it is told
// of now, else kept only to hear what is still sent it.
V6_Bound :: struct {
	ip:   [16]byte,
	told: bool,
}

// At most, a machine's sockets bound for IPv6 (but ::1's): those told of first, and then those kept.
V6_BOUND :: 16

// The addresses to have sockets bound to, into: every one told of now (chosen, of v6_choose), and those bound before
// (before) that the system still has, not duplicate, nor made from hardware, which go on hearing what was sent them.
v6_rebind :: proc(before: []V6_Bound, all: []V6_Address, hardware: []Hardware, chosen: [][16]byte, into: ^[dynamic]V6_Bound) {
	for ip in chosen {
		if len(into) < V6_BOUND {
			append(into, V6_Bound{ip, true})
		}
	}
	for b in before {
		if contains(chosen, b.ip) || len(into) >= V6_BOUND || v6_from_hardware(b.ip, hardware) {
			continue
		}
		for a in all {
			if a.ip == b.ip && .Told in a.flags && .Duplicate not_in a.flags {
				append(into, V6_Bound{b.ip, false})
				break
			}
		}
	}
}

// Which bound socket to send to an address from: of those told of, and else those kept, the one whose address shares
// the most leading bits with it (as RFC 6724's last rule has it), the first of equals. Never one for ::1, which is sent
// to by a socket bound to ::1. Not ok where none is bound.
@(require_results)
v6_source :: proc(bound: []V6_Bound, to: [16]byte) -> (index: int, ok: bool) {
	best := -1
	for told in ([]bool{true, false}) {
		for b, i in bound {
			if b.told != told {
				continue
			}
			if best < 0 || shared_bits(b.ip, to) > shared_bits(bound[best].ip, to) {
				best = i
			}
		}
		if best >= 0 {
			return best, true
		}
	}
	return -1, false
}

@(private = "file")
shared_bits :: proc(a, b: [16]byte) -> int {
	for i in 0 ..< 16 {
		if x := a[i] ~ b[i]; x != 0 {
			n := i * 8
			for bit := byte(0x80); bit & x == 0; bit >>= 1 {
				n += 1
			}
			return n
		}
	}
	return 128
}
