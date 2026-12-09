package pipe

V6_Flag :: enum u8 {
	Told,
	Temporary,
	Deprecated,
	Tentative,
	Duplicate,
}
V6_Flags :: bit_set[V6_Flag; u8]

V6_Address :: struct {
	ip:    [16]byte,
	flags: V6_Flags,
}

Hardware :: struct {
	bytes: [8]byte,
	n:     int,
}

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

v6_choose :: proc(all: []V6_Address, hardware: []Hardware, into: ^[dynamic][16]byte) {
	for a in all {
		if !v6_counts(a.ip) || !usable(a, hardware) {
			continue
		}
		temporary_beside := false
		for b in all {
			temporary_beside ||= .Temporary in b.flags && usable(b, hardware) && same_64(a.ip, b.ip)
		}
		if (.Temporary in a.flags || !temporary_beside) && !contains(into[:], a.ip) {
			append(into, a.ip)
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

V6_Bound :: struct {
	ip:   [16]byte,
	told: bool,
}

V6_BOUND :: 16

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
