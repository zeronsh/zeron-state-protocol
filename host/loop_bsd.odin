#+build darwin, freebsd, openbsd, netbsd
package host

import "core:container/queue"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
loop_held_back :: proc() -> bool {
	return queue.len(nbio.current_thread_event_loop().overflow) > 0
}

@(private)
LOOP_HOLDS_BACK :: true

@(private)
FILLING_TIMEOUT :: time.Hour
