package nbio

import "core:testing"

// constraint_bufs_to_max_rw trims the excess bytes off the tail of the slice list so that the
// remaining slices sum to MAX_RW and returns that trimmed total.
@(test)
constraint_bufs_trims_tail_to_max_rw :: proc(t: ^testing.T) {
	dummy: byte

	// Single slice exceeding MAX_RW by 100 bytes.
	s1 := ([^]byte)(&dummy)[:MAX_RW + 100]
	b1 := [1][]byte{s1}
	c1, n1 := constraint_bufs_to_max_rw(b1[:])
	testing.expectf(t, len(c1) == 1 && len(c1[0]) == MAX_RW && n1 == MAX_RW,
		"single slice: len=%d slice0=%d total=%d (want 1, %d, %d)",
		len(c1), len(c1[0]) if len(c1) > 0 else -1, n1, MAX_RW, MAX_RW)

	// Two slices summing to MAX_RW + 100: second slice (1000 bytes) must be trimmed to 900, not 100.
	a2 := ([^]byte)(&dummy)[:MAX_RW - 900]
	b2_tail := ([^]byte)(&dummy)[:1000]
	b2 := [2][]byte{a2, b2_tail}
	c2, n2 := constraint_bufs_to_max_rw(b2[:])
	testing.expectf(t, len(c2) == 2 && len(c2[0]) == MAX_RW - 900 && len(c2[1]) == 900 && n2 == MAX_RW,
		"two slices: len=%d slice1=%d total=%d (want 2, 900, %d)",
		len(c2), len(c2[1]) if len(c2) > 1 else -1, n2, MAX_RW)

	// Three slices summing to MAX_RW + 100 where the third is 60 bytes: third dropped, second trimmed by 40.
	a3 := ([^]byte)(&dummy)[:MAX_RW - 460]
	b3_mid := ([^]byte)(&dummy)[:500]
	b3_end := ([^]byte)(&dummy)[:60]
	b3 := [3][]byte{a3, b3_mid, b3_end}
	c3, n3 := constraint_bufs_to_max_rw(b3[:])
	testing.expectf(t, len(c3) == 2 && len(c3[0]) == MAX_RW - 460 && len(c3[1]) == 460 && n3 == MAX_RW,
		"three slices: len=%d slice1=%d total=%d (want 2, 460, %d)",
		len(c3), len(c3[1]) if len(c3) > 1 else -1, n3, MAX_RW)

	// Already at or under MAX_RW: unchanged.
	a4 := ([^]byte)(&dummy)[:128]
	b4 := [1][]byte{a4}
	c4, n4 := constraint_bufs_to_max_rw(b4[:])
	testing.expectf(t, len(c4) == 1 && len(c4[0]) == 128 && n4 == 128,
		"under cap: len=%d slice0=%d total=%d", len(c4), len(c4[0]), n4)
}
