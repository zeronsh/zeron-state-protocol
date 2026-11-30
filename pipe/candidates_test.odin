#+build !js
package pipe

import "core:net"
import "core:slice"
import "core:testing"

@(private = "file")
v6 :: proc(s: string, flags: V6_Flags = {.Told}) -> V6_Address {
	ip, ok := net.parse_ip6_address(s)
	assert(ok, s)
	a := V6_Address{flags = flags}
	for part, i in ip {
		a.ip[i * 2], a.ip[i * 2 + 1] = byte(u16(part) >> 8), byte(u16(part))
	}
	return a
}

// Of a fake machine's IPv6 addresses, as its system says of them, those told of, and whether it sends by IPv6 at all:
// each case the rule has.
@(test)
v6_chosen_as_the_rule_says :: proc(t: ^testing.T) {
	TEMP :: V6_Flags{.Told, .Temporary, .Preferred}
	eui := v6("2001:db8:1:2:21b:21ff:fe3a:4b5c") // modified EUI-64 of 00:1b:21:3a:4b:5c
	eui_local := v6("2001:db8:1:2:1b:21ff:fe3a:4b5c") // of 02:1b:21:3a:4b:5c, a MAC someone chose: still the card's
	stable := v6("2001:db8:1:2:8d3c:12a7:44e0:9b1f") // RFC 7217's
	temp := v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", TEMP)
	temp2 := v6("2001:db8:1:2:9e04:b3a1:6c2d:7f10", TEMP)
	old_temp := v6("2001:db8:1:2:1111:2222:3333:4444", TEMP + {.Deprecated})
	link := v6("fe80::21b:21ff:fe3a:4b5c")
	ula_stable := v6("fd12:3456:789a:1:a1b2:c3d4:e5f6:789")
	ula_eui := v6("fd12:3456:789a:1:21b:21ff:fe3a:4b5c")
	other_temp := v6("2001:db8:9:9:aaaa:bbbb:cccc:dddd", TEMP)
	loop := v6("::1")
	unpreferred := v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", {.Told, .Temporary}) // Node, where use_tempaddr is 1

	Case :: struct {
		name:     string,
		all:      []V6_Address,
		want:     []V6_Address,
		may_send: bool,
	}
	cases := []Case {
		{"temporary beside EUI-64", {eui, temp, link, loop}, {temp}, true},
		{"temporaries beside a stable one", {stable, temp, temp2}, {temp, temp2}, true},
		{"stable-privacy only", {stable, link}, {stable}, true},
		{"EUI-64 only", {eui, link, loop}, {}, false},
		{"EUI-64 with the universal/local bit clear", {eui_local}, {}, false},
		{"EUI-64 beside only a deprecated temporary", {eui, old_temp}, {}, false},
		{"a deprecated temporary beside a stable one", {stable, old_temp}, {stable}, true},
		{"a deprecated temporary beside a fresh one", {old_temp, temp, eui}, {temp}, true},
		{"a deprecated stable one, alone", {v6("2001:db8:1:2:8d3c:12a7:44e0:9b1f", {.Told, .Deprecated})}, {}, true},
		{"a deprecated EUI-64 one, alone, which the system still sends from", {v6("2001:db8:1:2:21b:21ff:fe3a:4b5c", {.Told, .Deprecated})}, {}, false},
		{"tentative", {v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", TEMP + {.Tentative}), stable}, {stable}, true},
		{"duplicate", {v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", TEMP + {.Duplicate}), stable}, {stable}, true},
		{"a tentative EUI-64 one, never a source", {v6("2001:db8:1:2:21b:21ff:fe3a:4b5c", {.Told, .Tentative}), stable}, {stable}, true},
		{"link-local only", {link, loop}, {}, true},
		{"ULA stable-privacy beside a global temporary and EUI-64", {ula_stable, eui, temp}, {ula_stable, temp}, true},
		{"ULA EUI-64 beside a global temporary", {ula_eui, temp}, {}, false},
		{"a temporary in another /64 does not cover EUI-64", {eui, other_temp}, {}, false},
		{"one the system says nothing of", {v6("2001:db8:1:2:8d3c:12a7:44e0:9b1f", {})}, {}, false},
		{"a temporary the system does not pick first", {eui, unpreferred}, {}, false},
		{"a temporary the system does not pick first, beside a stable one", {stable, unpreferred}, {unpreferred}, true},
		{"nothing", {}, {}, true},
	}
	for c in cases {
		into := make([dynamic][16]byte, context.temp_allocator)
		append(&into, [16]byte{0 = 1}) // what was there before stays
		may := v6_choose(c.all, nil, &into)
		want := make([dynamic][16]byte, context.temp_allocator)
		append(&want, [16]byte{0 = 1})
		for w in c.want {
			append(&want, w.ip)
		}
		testing.expectf(t, slice.equal(into[:], want[:]) && may == c.may_send, "%s: chose %v (may send %v), not %v (%v)", c.name, into[1:], may, want[1:], c.may_send)
	}
}

// An identifier made of a card's 8 bytes, as InfiniBand's or FireWire's, has no ff:fe to find it by: the cards'
// addresses do.
@(test)
v6_from_a_cards_eight_bytes :: proc(t: ^testing.T) {
	card := Hardware{{0x00, 0x11, 0x75, 0x00, 0x00, 0x6d, 0x42, 0x07}, 8}
	turned := v6("2001:db8:1:2:211:7500:6d:4207") // the universal/local bit turned, as modified EUI-64 has it
	as_is := v6("2001:db8:1:2:11:7500:6d:4207")
	other := v6("2001:db8:1:2:311:7500:6d:4207")
	testing.expect(t, v6_from_hardware(turned.ip, {card}))
	testing.expect(t, v6_from_hardware(as_is.ip, {card}))
	testing.expect(t, !v6_from_hardware(other.ip, {card}))
	testing.expect(t, !v6_from_hardware(turned.ip, {Hardware{{0, 0x11, 0x75, 0x6d, 0x42, 0x07, 0, 0}, 6}}))
	into := make([dynamic][16]byte, context.temp_allocator)
	testing.expect(t, !v6_choose({turned}, {card}, &into) && len(into) == 0)
	testing.expect(t, v6_choose({other}, {card}, &into) && len(into) == 1)
}
