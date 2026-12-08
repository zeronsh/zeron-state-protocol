package host

import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// Reading the clock, as time.tick_now, time.tick_since and time.now do, but without a call into the kernel where one
// can be avoided: on Linux, core:time makes clock_gettime a system call each time, some 380 ns on a Ryzen 9 5900X
// (400 and more in a virtual machine), where the C library's, which Odin links already, reads the vDSO's clock in some
// 20 ns (`./x bench calls`, whose bench-calls clock says both). The loop reads it many times a turn, and a call's
// round trip between two local clients in process took three turns and read it some twenty times: most of what the
// call cost. nbio reads its own so (nbio.time_now), for the same reason. The Ticks are core:time's, of the same clock
// (CLOCK_MONOTONIC_RAW), so that either may be compared with the other.

tick_now :: proc "contextless" () -> time.Tick {
	return _tick_now()
}

tick_since :: proc "contextless" (start: time.Tick) -> time.Duration {
	return time.tick_diff(start, _tick_now())
}

wall_now :: proc "contextless" () -> time.Time {
	return nbio.time_now()
}
