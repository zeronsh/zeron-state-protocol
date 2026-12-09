#+build darwin, freebsd, openbsd, netbsd
package host

import "core:container/queue"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
loop_held_back :: proc() -> bool {
	return queue.len(nbio.current_thread_event_loop().overflow) > 0
}
