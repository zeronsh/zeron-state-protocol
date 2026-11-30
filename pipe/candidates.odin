package pipe

// Which of a machine's IPv6 addresses it tells its peers of, and whether it sends by IPv6 at all.
//
// An IPv6 address whose interface identifier (its last 8 bytes) is made from the network card's hardware address, as
// modified EUI-64 makes it (RFC 4291: the card's 6 bytes with ff:fe in their middle, so bytes 11 and 12 of the address,
// and the universal/local bit turned), is the same on every network the machine joins: whoever learns it can follow the
// machine, and knows its card. So none is ever told of. Nor is any address the system no longer uses (deprecated), has
// not yet found to be its alone (tentative), or found not to be (duplicate). Of each /64 that has temporary addresses
// (RFC 4941), made afresh every so often to be told of instead, only those are told of; of one that has none, its
// stable-privacy ones (RFC 7217), which differ on every network, are. So a machine that has only hardware addresses
// tells of no IPv6 address at all, and is reached by IPv4 or through a relay.
//
// What a machine sends by IPv6 carries an address of its own as its source, which the system picks: one of a /64 that
// has no temporary address, but a hardware one, may be picked (by RFC 6724, as one on the interface the packet leaves
// by), and would say what no candidate does. So a machine with such an address sends nothing by IPv6 at all, but to
// itself (::1), unless the /64 has a temporary address the system picks first (.Preferred): it is asked to prefer them as
// sources (IPV6_ADDR_PREFERENCES on Linux, IPV6_PREFER_TEMPADDR on macOS; Windows does so unasked wherever it makes
// them), which within one /64 it then picks over any other, deprecated ones last. Node cannot ask, so there a temporary
// address is .Preferred only where the system is set to (use_tempaddr 2).
//
// What the system says of an address is read where it says it: Linux by netlink (IFA_F_*), macOS by SIOCGIFAFLAG_IN6
// (IN6_IFF_*), Windows by GetAdaptersAddresses (SuffixOrigin, PrefixOrigin, DadState), and Node on Linux from
// /proc/net/if_inet6. Of an address the system says nothing of (.Told not set), whether it is temporary is not known,
// nor so whether some other is to be told of instead: it is told of to nobody, and counts as one that could be a
// hardware one.

V6_Flag :: enum u8 {
	Told,       // the system said what follows of it; without this nothing is known of it
	Temporary,  // RFC 4941's
	Deprecated, // to be used no longer, or (macOS) on a link it may have left
	Tentative,  // not yet known to be this machine's alone
	Duplicate,  // found not to be
	Preferred,  // a temporary one the system picks as a source over any other of its /64: as it does where asked to (see above)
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

// Of a machine's IPv6 addresses, as its system says of them, those to tell peers of (appended to into); and whether it
// may send by IPv6 to others than itself at all (see above), where if not none is appended. Allocates nothing but what
// into grows by.
v6_choose :: proc(all: []V6_Address, hardware: []Hardware, into: ^[dynamic][16]byte) -> (may_send: bool) {
	had := len(into)
	may_send = true
	for a in all {
		if !v6_counts(a.ip) {
			continue
		}
		temporary_beside, preferred_beside := false, false // usable temporary addresses in its /64; one the system picks first
		for b in all {
			if .Temporary in b.flags && usable(b, hardware) && same_64(a.ip, b.ip) {
				temporary_beside = true
				preferred_beside ||= .Preferred in b.flags
			}
		}
		if usable(a, hardware) {
			if .Temporary in a.flags || !temporary_beside {
				append(into, a.ip)
			}
		} else if (.Told not_in a.flags || v6_from_hardware(a.ip, hardware)) && a.flags & {.Tentative, .Duplicate} == {} && !preferred_beside {
			// One the system may pick as a source, deprecated or not (where nothing else of its kind is to be had, a
			// deprecated address is still picked), which says what no candidate may: a hardware address, or one the
			// system says nothing of.
			may_send = false
		}
	}
	if !may_send {
		resize(into, had)
	}
	return
}
