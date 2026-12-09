#+build linux
#+private
package host

import "core:sys/posix"
import "core:time"

MONOTONIC_RAW :: posix.Clock(4)

_tick_now :: proc "contextless" () -> time.Tick {
	ts: posix.timespec
	if posix.clock_gettime(MONOTONIC_RAW, &ts) == .OK {
		return {_nsec = i64(ts.tv_sec) * 1e9 + i64(ts.tv_nsec)}
	}
	return time.tick_now()
}
