#+build !js
package pipe

import "core:encoding/endian"
import "core:testing"
import "core:time"

@(test)
stun_request_is_padded_validly :: proc(t: ^testing.T) {
	ask := stun_request()
	testing.expect(t, len(ask) >= STUN_REPLY)
	testing.expect(t, is_stun(ask[:]) && ask[0] == 0 && ask[1] == 1)
	testing.expect_value(t, int(endian.unchecked_get_u16be(ask[2:])), len(ask) - 20)
	testing.expect_value(t, endian.unchecked_get_u16be(ask[20:]), u16(STUN_SOFTWARE))
	testing.expect_value(t, int(endian.unchecked_get_u16be(ask[22:])), len(ask) - 24)
	for b in ask[24:] {
		testing.expect_value(t, b, ' ')
	}
	again := stun_request()
	testing.expect(t, string(again[8:20]) != string(ask[8:20]))
}

@(test)
stun_undersized_unanswered :: proc(t: ^testing.T) {
	v4 := address_v4(203, 0, 113, 9, 4242)
	v6 := Address{{0 = 0x20, 1 = 0x01, 2 = 0x0d, 3 = 0xb8, 15 = 7}, 9999}
	ask := stun_request()
	buf: [STUN_REPLY]byte
	for n in 20 ..= len(ask) {
		got4 := stun_answer(ask[:n], v4, buf[:])
		testing.expectf(t, (got4 != nil) == (n >= 32) && len(got4) <= n, "%d bytes from IPv4: answered in %d", n, len(got4))
		got6 := stun_answer(ask[:n], v6, buf[:])
		testing.expectf(t, (got6 != nil) == (n >= 44) && len(got6) <= n, "%d bytes from IPv6: answered in %d", n, len(got6))
	}
	bare := ask
	bare[2], bare[3] = 0, 0
	testing.expect(t, stun_answer(bare[:20], v4, buf[:]) == nil)
}

@(test)
stun_flood_from_one_is_held :: proc(t: ^testing.T) {
	l: Stun_Limit
	defer stun_limit_destroy(&l)
	now := Time(1_000_000)
	from := address_v4(198, 51, 100, 7, 1000)
	answered := 0
	for i in 0 ..< 10_000 {
		from.port = u16(1000 + i % 5000)
		answered += int(stun_allowed(&l, from, now))
	}
	testing.expect_value(t, answered, STUN_BURST)
	testing.expect(t, stun_allowed(&l, address_v4(198, 51, 100, 8, 1000), now), "another sender, refused")
	now += Time(time.Second / time.Microsecond)
	answered = 0
	for _ in 0 ..< 10_000 {
		answered += int(stun_allowed(&l, from, now))
	}
	testing.expect_value(t, answered, int(Time(time.Second / time.Microsecond) / STUN_EVERY))
	now += Time(time.Minute / time.Microsecond)
	answered = 0
	for _ in 0 ..< 1000 {
		answered += int(stun_allowed(&l, from, now))
	}
	testing.expect_value(t, answered, STUN_BURST)

	v6 := Address{{0 = 0x20, 1 = 0x01, 2 = 0x0d, 3 = 0xb8, 7 = 1}, 5}
	answered = 0
	for i in 0 ..< 10_000 {
		v6.ip[15], v6.ip[9] = byte(i), byte(i >> 8)
		answered += int(stun_allowed(&l, v6, now))
	}
	testing.expect_value(t, answered, STUN_BURST)
}

@(test)
stun_many_senders_fixed_state :: proc(t: ^testing.T) {
	l: Stun_Limit
	defer stun_limit_destroy(&l)
	testing.expect(t, l.sets == nil, "kept before anything was asked")
	now := Time(1_000_000)
	_ = stun_allowed(&l, address_v4(10, 0, 0, 1, 1), now)
	table := l.sets
	testing.expect_value(t, size_of(l.sets^), 8192)
	refused := 0
	for i in 0 ..< 100_000 {
		from := address_v4(100, byte(i >> 16), byte(i >> 8), byte(i), 4000)
		refused += int(!stun_allowed(&l, from, now + Time(i)))
	}
	testing.expect(t, l.sets == table, "the table was made again")
	testing.expectf(t, refused <= 100_000 - STUN_SETS * STUN_WAYS * STUN_BURST, "only %d of 100000 refused", refused)
	l2: Stun_Limit
	defer stun_limit_destroy(&l2)
	for i in 0 ..< STUN_SETS * STUN_WAYS {
		testing.expectf(t, stun_allowed(&l2, address_v4(100, 64, byte(i >> 8), byte(i), 4000), now), "sender %d refused", i)
	}
	testing.expect(t, l.key != l2.key)
}

@(test)
stun_flood_spares_others :: proc(t: ^testing.T) {
	l: Stun_Limit
	defer stun_limit_destroy(&l)
	refused := 0
	for ms in 0 ..< 3000 {
		now := Time(1_000_000 + ms * 1000)
		for k in 0 ..< 40 {
			_ = stun_allowed(&l, address_v4(198, 51, 100, byte((ms * 40 + k) % 100), 7), now)
		}
		s := ms % 1000
		refused += int(!stun_allowed(&l, address_v4(203, 0, byte(s >> 8), byte(s), 4000), now))
	}
	testing.expectf(t, refused == 0, "%d of 3000 requests of those who ask as they should refused", refused)
}

@(test)
stun_new_table_at_the_wrap :: proc(t: ^testing.T) {
	wrap := Time(1 << 32) * STUN_TICK
	for before in ([]Time{100, 500_000, 999_000}) {
		l: Stun_Limit
		defer stun_limit_destroy(&l)
		from := address_v4(198, 51, 100, 7, 1000)
		answered := 0
		for _ in 0 ..< 100 {
			answered += int(stun_allowed(&l, from, wrap - before))
		}
		testing.expectf(t, answered == STUN_BURST, "%d µs before the wrap: %d answered", before, answered)
	}
	l: Stun_Limit
	defer stun_limit_destroy(&l)
	answered := 0
	for ms in 0 ..< 1000 {
		answered += int(stun_allowed(&l, address_v4(198, 51, 100, 8, 1000), wrap - 500_000 + Time(ms) * 1000))
	}
	testing.expectf(t, answered >= STUN_BURST && answered <= STUN_BURST + 33, "across the wrap: %d answered in a second", answered)
}
