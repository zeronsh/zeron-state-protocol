#+build !linux
#+private
package host

import "core:time"

_tick_now :: proc "contextless" () -> time.Tick {
	return time.tick_now()
}
