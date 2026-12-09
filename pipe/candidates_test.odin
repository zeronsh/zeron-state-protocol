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

@(test)
v6_chosen_as_the_rule_says :: proc(t: ^testing.T) {
	TEMP :: V6_Flags{.Told, .Temporary}
	eui := v6("2001:db8:1:2:21b:21ff:fe3a:4b5c")
	eui_local := v6("2001:db8:1:2:1b:21ff:fe3a:4b5c")
	stable := v6("2001:db8:1:2:8d3c:12a7:44e0:9b1f")
	temp := v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", TEMP)
	temp2 := v6("2001:db8:1:2:9e04:b3a1:6c2d:7f10", TEMP)
	old_temp := v6("2001:db8:1:2:1111:2222:3333:4444", TEMP + {.Deprecated})
	link := v6("fe80::21b:21ff:fe3a:4b5c")
	ula_stable := v6("fd12:3456:789a:1:a1b2:c3d4:e5f6:789")
	ula_eui := v6("fd12:3456:789a:1:21b:21ff:fe3a:4b5c")
	other_temp := v6("2001:db8:9:9:aaaa:bbbb:cccc:dddd", TEMP)
	loop := v6("::1")

	Case :: struct {
		name: string,
		all:  []V6_Address,
		want: []V6_Address,
	}
	cases := []Case {
		{"temporary beside EUI-64", {eui, temp, link, loop}, {temp}},
		{"temporaries beside a stable one", {stable, temp, temp2}, {temp, temp2}},
		{"stable-privacy only", {stable, link}, {stable}},
		{"EUI-64 only", {eui, link, loop}, {}},
		{"EUI-64 with the universal/local bit clear", {eui_local}, {}},
		{"EUI-64 beside only a deprecated temporary", {eui, old_temp}, {}},
		{"a deprecated temporary beside a stable one", {stable, old_temp}, {stable}},
		{"a deprecated temporary beside a fresh one", {old_temp, temp, eui}, {temp}},
		{"a deprecated stable one, alone", {v6("2001:db8:1:2:8d3c:12a7:44e0:9b1f", {.Told, .Deprecated})}, {}},
		{"tentative (or optimistic)", {v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", TEMP + {.Tentative}), stable}, {stable}},
		{"duplicate", {v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", TEMP + {.Duplicate}), stable}, {stable}},
		{"link-local only", {link, loop}, {}},
		{"ULA stable-privacy beside a global temporary and EUI-64", {ula_stable, eui, temp}, {ula_stable, temp}},
		{"ULA EUI-64 beside a global temporary", {ula_eui, temp}, {temp}},
		{"a temporary in another /64, beside EUI-64", {eui, other_temp}, {other_temp}},
		{"one the system says nothing of", {v6("2001:db8:1:2:8d3c:12a7:44e0:9b1f", {})}, {}},
		{"one address on two interfaces", {temp, temp}, {temp}},
		{"nothing", {}, {}},
	}
	for c in cases {
		into := make([dynamic][16]byte, context.temp_allocator)
		append(&into, [16]byte{0 = 1})
		v6_choose(c.all, nil, &into)
		want := make([dynamic][16]byte, context.temp_allocator)
		append(&want, [16]byte{0 = 1})
		for w in c.want {
			append(&want, w.ip)
		}
		testing.expectf(t, slice.equal(into[:], want[:]), "%s: chose %v, not %v", c.name, into[1:], want[1:])
	}
}

@(test)
v6_bound_as_addresses_change :: proc(t: ^testing.T) {
	temp := v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", {.Told, .Temporary})
	aged := v6("2001:db8:1:2:5a1e:77c2:d00b:3e41", {.Told, .Temporary, .Deprecated})
	next := v6("2001:db8:1:2:9e04:b3a1:6c2d:7f10", {.Told, .Temporary})
	ula := v6("fd12:3456:789a:1:a1b2:c3d4:e5f6:789")
	eui := v6("2001:db8:1:2:21b:21ff:fe3a:4b5c")
	rebind :: proc(before: []V6_Bound, all: []V6_Address) -> []V6_Bound {
		chosen := make([dynamic][16]byte, context.temp_allocator)
		v6_choose(all, nil, &chosen)
		into := make([dynamic]V6_Bound, context.temp_allocator)
		v6_rebind(before, all, nil, chosen[:], &into)
		return into[:]
	}
	first := rebind(nil, {temp, ula, eui})
	testing.expectf(t, slice.equal(first, []V6_Bound{{temp.ip, true}, {ula.ip, true}}), "%v", first)
	second := rebind(first, {aged, next, ula, eui})
	testing.expectf(t, slice.equal(second, []V6_Bound{{next.ip, true}, {ula.ip, true}, {temp.ip, false}}), "%v", second)
	third := rebind(second, {next, v6("fd12:3456:789a:1:a1b2:c3d4:e5f6:789", {.Told, .Duplicate})})
	testing.expectf(t, slice.equal(third, []V6_Bound{{next.ip, true}}), "%v", third)
	testing.expect_value(t, len(rebind(third, {eui})), 0)
	many := make([dynamic]V6_Address, context.temp_allocator)
	for i in 0 ..< 40 {
		a := v6("fd00:0:0:1::1")
		a.ip[3], a.ip[15] = byte(i), byte(i + 2)
		append(&many, a)
	}
	testing.expect_value(t, len(rebind(nil, many[:])), V6_BOUND)

	bound := []V6_Bound{{temp.ip, false}, {next.ip, true}, {ula.ip, true}}
	i, ok := v6_source(bound, v6("fd12:3456:789a:9::1").ip)
	testing.expect(t, ok && i == 2)
	i, ok = v6_source(bound, v6("2001:db8:7::1").ip)
	testing.expect(t, ok && i == 1)
	i, ok = v6_source(bound[:1], v6("2001:db8:7::1").ip)
	testing.expect(t, ok && i == 0)
	_, ok = v6_source(nil, v6("2001:db8:7::1").ip)
	testing.expect(t, !ok)
}

@(test)
v6_from_a_cards_eight_bytes :: proc(t: ^testing.T) {
	card := Hardware{{0x00, 0x11, 0x75, 0x00, 0x00, 0x6d, 0x42, 0x07}, 8}
	turned := v6("2001:db8:1:2:211:7500:6d:4207")
	as_is := v6("2001:db8:1:2:11:7500:6d:4207")
	other := v6("2001:db8:1:2:311:7500:6d:4207")
	testing.expect(t, v6_from_hardware(turned.ip, {card}))
	testing.expect(t, v6_from_hardware(as_is.ip, {card}))
	testing.expect(t, !v6_from_hardware(other.ip, {card}))
	testing.expect(t, !v6_from_hardware(turned.ip, {Hardware{{0, 0x11, 0x75, 0x6d, 0x42, 0x07, 0, 0}, 6}}))
	into := make([dynamic][16]byte, context.temp_allocator)
	v6_choose({turned}, {card}, &into)
	testing.expect_value(t, len(into), 0)
	v6_choose({other}, {card}, &into)
	testing.expect_value(t, len(into), 1)
}
