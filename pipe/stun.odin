package pipe

import "core:crypto"
import "core:crypto/siphash"
import "core:encoding/endian"

STUN_MAGIC :: u32(0x2112A442)
STUN_REPLY :: 44
STUN_REQUEST :: STUN_REPLY
STUN_SOFTWARE :: 0x8022

Address :: struct {
	ip:   [16]byte,
	port: u16,
}

@(require_results)
address_v4 :: proc(a, b, c, d: byte, port: u16) -> Address {
	return {{10 = 0xff, 11 = 0xff, 12 = a, 13 = b, 14 = c, 15 = d}, port}
}

@(require_results)
address_usable :: proc(a: Address) -> bool {
	if a.port == 0 {
		return false
	}
	a := a
	hi := endian.unchecked_get_u64be(a.ip[:8])
	lo := endian.unchecked_get_u64be(a.ip[8:])
	switch {
	case hi == 0 && lo >> 32 == 0xffff:
		first := byte(lo >> 24)
		return first != 0 && first < 224
	case hi >> 56 == 0xff:
		return false
	case hi >> 55 == 0xfe << 1 | 1:
		return false
	case hi == 0 && lo >> 32 == 0:
		return lo == 1
	}
	return true
}

@(require_results)
address_is_v4 :: proc(a: Address) -> bool {
	a := a
	return endian.unchecked_get_u64be(a.ip[:8]) == 0 && endian.unchecked_get_u32be(a.ip[8:]) == 0xffff
}

stun_request :: proc() -> (packet: [STUN_REQUEST]byte) {
	packet[1] = 1
	endian.unchecked_put_u16be(packet[2:], STUN_REQUEST - 20)
	endian.unchecked_put_u32be(packet[4:], STUN_MAGIC)
	crypto.rand_bytes(packet[8:20])
	endian.unchecked_put_u16be(packet[20:], STUN_SOFTWARE)
	endian.unchecked_put_u16be(packet[22:], STUN_REQUEST - 24)
	for &b in packet[24:] {
		b = ' '
	}
	return
}

@(require_results)
is_stun :: proc(packet: []byte) -> bool {
	return len(packet) >= 20 && packet[0] < 0x40 && endian.unchecked_get_u32be(packet[4:]) == STUN_MAGIC
}

@(require_results)
stun_answer :: proc(request: []byte, from: Address, into: []byte) -> []byte {
	if !is_stun(request) || request[0] != 0 || request[1] != 1 {
		return nil
	}
	from := from
	v4 := address_is_v4(from)
	n := 12 if v4 else 24
	if len(request) < 20 + n {
		return nil
	}
	into[0], into[1], into[2], into[3] = 1, 1, 0, byte(n)
	copy(into[4:20], request[4:20])
	into[20], into[21], into[22], into[23] = 0, 0x20, 0, byte(n - 4)
	into[24], into[25] = 0, 1 if v4 else 2
	endian.unchecked_put_u16be(into[26:], from.port ~ u16(STUN_MAGIC >> 16))
	ip := from.ip
	bytes := ip[12:] if v4 else ip[:]
	for b, i in bytes {
		into[28 + i] = b ~ request[4 + i]
	}
	return into[:20 + n]
}

@(require_results)
stun_address :: proc(request, reply: []byte) -> (a: Address, ok: bool) {
	if !is_stun(reply) || reply[0] != 1 || reply[1] != 1 || string(reply[4:20]) != string(request[4:20]) {
		return
	}
	at := 20
	for at + 4 <= len(reply) {
		type := endian.unchecked_get_u16be(reply[at:])
		n := int(endian.unchecked_get_u16be(reply[at + 2:]))
		at += 4
		if at + n > len(reply) {
			return
		}
		v4 := n == 8
		if type == 0x20 && (v4 || n == 20) {
			a.port = endian.unchecked_get_u16be(reply[at + 2:]) ~ u16(STUN_MAGIC >> 16)
			if v4 {
				a.ip[10], a.ip[11] = 0xff, 0xff
			}
			into := a.ip[12:] if v4 else a.ip[:]
			for &b, i in into {
				b = reply[at + 4 + i] ~ reply[4 + i]
			}
			return a, true
		}
		at += (n + 3) / 4 * 4
	}
	return
}

STUN_BURST :: 32
STUN_EVERY :: Time(31_250)

STUN_SETS :: 128
STUN_WAYS :: 8
STUN_TICK :: Time(125)

@(private = "file")
Stun_Entry :: struct {
	tag: u32,
	due: u32,
}

Stun_Limit :: struct {
	key:  [16]byte,
	sets: ^[STUN_SETS][STUN_WAYS]Stun_Entry,
}

#assert(size_of([STUN_SETS][STUN_WAYS]Stun_Entry) == 8192)

@(require_results)
stun_allowed :: proc(l: ^Stun_Limit, from: Address, now: Time) -> bool {
	EVERY :: u32(STUN_EVERY / STUN_TICK)
	if l.sets == nil {
		l.sets = new([STUN_SETS][STUN_WAYS]Stun_Entry)
		crypto.rand_bytes(l.key[:])
	}
	ip := from.ip
	if !address_is_v4(from) {
		for &b in ip[8:] {
			b = 0
		}
	}
	h := siphash.sum_1_3(ip[:], l.key[:])
	set := &l.sets[h % STUN_SETS]
	tag := u32(h >> 32) | 1
	at := u32(now / STUN_TICK)
	ahead :: proc(e: Stun_Entry, at: u32) -> u32 {
		if e.tag == 0 {
			return 0
		}
		d := e.due - at
		return d if d <= STUN_BURST * EVERY else 0
	}
	e: ^Stun_Entry
	for &x in set {
		if x.tag == tag {
			e = &x
			break
		}
	}
	if e == nil {
		e = &set[0]
		for &x in set[1:] {
			if ahead(x, at) < ahead(e^, at) {
				e = &x
			}
		}
		if ahead(e^, at) == 0 {
			e^ = {tag = tag, due = at}
		}
	}
	d := ahead(e^, at)
	if d > (STUN_BURST - 1) * EVERY {
		return false
	}
	e.due = at + d + EVERY
	return true
}

stun_limit_destroy :: proc(l: ^Stun_Limit) {
	free(l.sets)
	l^ = {}
}
