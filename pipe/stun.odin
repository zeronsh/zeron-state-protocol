package pipe

import "core:crypto"
import "core:crypto/siphash"
import "core:encoding/endian"

// The sliver of RFC 8489 that answers "what address do I have out there?", as asked and as answered.
//
// Anyone may ask, from any address they care to write as theirs: so that nobody can have answers sent where they would,
// in more bytes than they spent asking, a request is answered only if it is at least as large as the answer, and each
// sender only so often (stun_allowed). A request of ours is made as large as the largest answer, by a SOFTWARE attribute
// (0x8022), which every server must let pass, understood or not: RFC 5780's PADDING (0x0026), which must be understood,
// was refused by one public server (stun.sipgate.net) and made another (coturn, at stun.nextcloud.com) answer in 1572
// bytes; zero bytes beyond the message, which are not STUN, were answered by none of seven. Its text is spaces, which
// says nothing of what asks.

STUN_MAGIC :: u32(0x2112A442)
STUN_REPLY :: 44 // the largest answer: 20 bytes of header, and an IPv6 XOR-MAPPED-ADDRESS of 24
STUN_REQUEST :: STUN_REPLY
STUN_SOFTWARE :: 0x8022

Address :: struct {
	ip:   [16]byte, // IPv4 is mapped
	port: u16,
}

@(require_results)
address_v4 :: proc(a, b, c, d: byte, port: u16) -> Address {
	return {{10 = 0xff, 11 = 0xff, 12 = a, 13 = b, 14 = c, 15 = d}, port}
}

// Whether packets can be sent to an address as to one peer: a port, and one host, not none, nor every one, nor a group;
// and one these 18 bytes say all of. Not then an IPv6 address of a link's (fe80::/10) or a site's (fec0::/10, long
// deprecated), which is that only with the link or site named, which they cannot be, and which no device offers.
// IPv4's link-local addresses (169.254/16) are a link's too, but need none named: they are all two machines on one cable
// without DHCP have, and are offered. A network's own broadcast address (as 192.168.1.255), which only its network
// knows, is refused by the socket links send by, which may not broadcast: see udp_open.
@(require_results)
address_usable :: proc(a: Address) -> bool {
	if a.port == 0 {
		return false
	}
	// As two words, big-endian: asked of every packet that comes.
	a := a
	hi := endian.unchecked_get_u64be(a.ip[:8])
	lo := endian.unchecked_get_u64be(a.ip[8:])
	switch {
	case hi == 0 && lo >> 32 == 0xffff:
		// IPv4. 0/8 is this network, 224/4 groups, 240/4 reserved and its last address everyone.
		first := byte(lo >> 24)
		return first != 0 && first < 224
	case hi >> 56 == 0xff:
		return false // ff00::/8, groups
	case hi >> 55 == 0xfe << 1 | 1:
		return false // fe80::/10 and fec0::/10
	case hi == 0 && lo >> 32 == 0:
		return lo == 1 // of ::/96, only this machine: not nobody, nor IPv4 in the form deprecated long ago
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

// Answers a request with the address it came from; or nothing, to one smaller than the answer, which would make whoever
// asked in another's name an amplifier. That it is answered at all is stun_allowed's to say.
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

// The address in a reply to our request.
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

// How often a sender is answered: STUN_BURST at once, and then one every STUN_EVERY (32 a second). Ours asks at most
// once per STUN_WAIT, and only as it offers a peer its addresses; so this is far beyond what devices behind one NAT ask,
// and holds what one address can have sent it in another's name, at no more bytes than were sent to have it.
STUN_BURST :: 32
STUN_EVERY :: Time(31_250)

// Who has been answered lately, in a table of fixed size, 8 KiB, made when the first request is answered: STUN_SETS
// sets of STUN_WAYS entries, each a sender's own, found by a tag. A sender's set and tag are a hash keyed with a secret
// of this process's, so that nobody can choose senders that share a set, nor grow anything by asking from more
// addresses. A sender new to its set takes the entry that is idle (its sender due again already), and so shares fate
// with nobody; only where all are busy does it share the least busy one's. Simulated, with 1000 senders asking once a
// second among a flood of 40 000 requests a second from spoofed addresses, it refused of theirs 0% beside 100 of those,
// 0.5% beside 600, 9% beside 10 000, where one slot a sender (1024 of them) refused 7.9%, 24% and 16.5%.
// Each entry holds when its sender is next due, as the generic cell rate algorithm keeps it (a token bucket in one
// number), in STUN_TICK, wrapping every 6.2 days: an entry is busy while that is at most STUN_BURST answers ahead, so
// one idle for a multiple of 6.2 days to within a second is taken as busy, for that second; one never used is idle.
STUN_SETS :: 128
STUN_WAYS :: 8
STUN_TICK :: Time(125) // µs: STUN_EVERY is 250 of them

@(private = "file")
Stun_Entry :: struct {
	tag: u32, // never 0, which no entry used has
	due: u32, // in STUN_TICK
}

Stun_Limit :: struct {
	key:  [16]byte,
	sets: ^[STUN_SETS][STUN_WAYS]Stun_Entry,
}

#assert(size_of([STUN_SETS][STUN_WAYS]Stun_Entry) == 8192)

// Whether a sender may be answered now; if so, it counts. An IPv6 sender is taken as its /64, all of which a machine
// may have, and so ask from.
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
	// How far ahead of now an entry's sender is due: 0 for one idle, or never used (whose due of 0 is just ahead of now
	// for the second before each wrap).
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
			e^ = {tag = tag, due = at} // its own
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
