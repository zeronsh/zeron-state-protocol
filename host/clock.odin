package host

import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

tick_now :: proc "contextless" () -> time.Tick {
	return _tick_now()
}

tick_since :: proc "contextless" (start: time.Tick) -> time.Duration {
	return time.tick_diff(start, _tick_now())
}

wall_now :: proc "contextless" () -> time.Time {
	return nbio.time_now()
}
