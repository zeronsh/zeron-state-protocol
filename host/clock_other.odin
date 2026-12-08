#+build !linux
#+private
package host

import "core:time"

// Read as cheaply as it can be already: through the C library, or QueryPerformanceCounter.
_tick_now :: proc "contextless" () -> time.Tick {
	return time.tick_now()
}
