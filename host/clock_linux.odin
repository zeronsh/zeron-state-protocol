#+build linux
#+private
package host

import "core:sys/posix"
import "core:time"

// CLOCK_MONOTONIC_RAW, core:time's, which the vDSO reads as well (Linux 5.3 and later): posix.Clock names only what
// POSIX does.
MONOTONIC_RAW :: posix.Clock(4)

_tick_now :: proc "contextless" () -> time.Tick {
	ts: posix.timespec
	if posix.clock_gettime(MONOTONIC_RAW, &ts) == .OK {
		return {_nsec = i64(ts.tv_sec) * 1e9 + i64(ts.tv_nsec)}
	}
	return time.tick_now()
}
