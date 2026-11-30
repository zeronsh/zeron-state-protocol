#+build !js
package pipe

import "core:encoding/endian"
import "core:testing"
import "core:time"

// Ours is valid STUN that every server answers (pipe/stun.odin says which were asked): a Binding request whose length
// is that of its one attribute, SOFTWARE, of spaces; and no smaller than the largest answer.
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
	testing.expect(t, string(again[8:20]) != string(ask[8:20])) // drawn afresh
}

// A request smaller than its answer is not answered: an IPv4 sender's answer is 32 bytes, an IPv6 one's 44.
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
	// The bare 20-byte request of before, and of most clients, is not answered at all.
	bare := ask
	bare[2], bare[3] = 0, 0
	testing.expect(t, stun_answer(bare[:20], v4, buf[:]) == nil)
}

// A flood from one sender is answered STUN_BURST times at once and then once per STUN_EVERY, whether it comes from
// one port or many, or (IPv6) from all over its /64; and others are answered meanwhile.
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
	// A second on: as many more as a second holds, and no more.
	now += Time(time.Second / time.Microsecond)
	answered = 0
	for _ in 0 ..< 10_000 {
		answered += int(stun_allowed(&l, from, now))
	}
	testing.expect_value(t, answered, int(Time(time.Second / time.Microsecond) / STUN_EVERY))
	// A minute quiet, and it has its burst again, no more.
	now += Time(time.Minute / time.Microsecond)
	answered = 0
	for _ in 0 ..< 1000 {
		answered += int(stun_allowed(&l, from, now))
	}
	testing.expect_value(t, answered, STUN_BURST)

	v6 := Address{{0 = 0x20, 1 = 0x01, 2 = 0x0d, 3 = 0xb8, 7 = 1}, 5}
	answered = 0
	for i in 0 ..< 10_000 {
		v6.ip[15], v6.ip[9] = byte(i), byte(i >> 8) // anywhere in one /64
		answered += int(stun_allowed(&l, v6, now))
	}
	testing.expect_value(t, answered, STUN_BURST)
}

// Many senders are each answered, and what is kept of them does not grow: one table, of STUN_SLOTS, made once.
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
	// 100 000 senders asking once each within 0.1 s into 1024 entries: about 98 an entry, so each answers its burst
	// and a few more; the rest, sharing an entry with that many, wait their turn.
	testing.expectf(t, refused <= 100_000 - STUN_SETS * STUN_WAYS * STUN_BURST, "only %d of 100000 refused", refused)
	// Senders as many as there are entries, each once: shared ones hold up to STUN_BURST between them, so all are answered.
	l2: Stun_Limit
	defer stun_limit_destroy(&l2)
	for i in 0 ..< STUN_SETS * STUN_WAYS {
		testing.expectf(t, stun_allowed(&l2, address_v4(100, 64, byte(i >> 8), byte(i), 4000), now), "sender %d refused", i)
	}
	// And the keys of two tables differ, so no list of senders made against one shares slots in another.
	testing.expect(t, l.key != l2.key)
}

// A flood from many spoofed senders costs those who ask as they should nothing: 100 of them, each far beyond its rate,
// among 1000 that ask once a second, for 3 seconds. Each of the 1000 finds an entry of its own, idle, in its set.
@(test)
stun_flood_spares_others :: proc(t: ^testing.T) {
	l: Stun_Limit
	defer stun_limit_destroy(&l)
	refused := 0
	for ms in 0 ..< 3000 {
		now := Time(1_000_000 + ms * 1000)
		for k in 0 ..< 40 { // 40 000 a second
			_ = stun_allowed(&l, address_v4(198, 51, 100, byte((ms * 40 + k) % 100), 7), now)
		}
		// Each of the 1000 asks once a second, one each millisecond.
		s := ms % 1000
		refused += int(!stun_allowed(&l, address_v4(203, 0, byte(s >> 8), byte(s), 4000), now))
	}
	testing.expectf(t, refused == 0, "%d of 3000 requests of those who ask as they should refused", refused)
}

// In the second before the clock the table keeps wraps (every 6.2 days), an entry never used is idle as at any other
// time: a sender new to an empty table has all its burst, not what is left of a share of an entry of nobody's.
@(test)
stun_new_table_at_the_wrap :: proc(t: ^testing.T) {
	wrap := Time(1 << 32) * STUN_TICK
	for before in ([]Time{100, 500_000, 999_000}) { // µs before it
		l: Stun_Limit
		defer stun_limit_destroy(&l)
		from := address_v4(198, 51, 100, 7, 1000)
		answered := 0
		for _ in 0 ..< 100 {
			answered += int(stun_allowed(&l, from, wrap - before))
		}
		testing.expectf(t, answered == STUN_BURST, "%d µs before the wrap: %d answered", before, answered)
	}
	// A flood across the wrap is held as anywhere else: a second's worth, one a millisecond, from half a second before.
	l: Stun_Limit
	defer stun_limit_destroy(&l)
	answered := 0
	for ms in 0 ..< 1000 {
		answered += int(stun_allowed(&l, address_v4(198, 51, 100, 8, 1000), wrap - 500_000 + Time(ms) * 1000))
	}
	testing.expectf(t, answered >= STUN_BURST && answered <= STUN_BURST + 33, "across the wrap: %d answered in a second", answered)
}
