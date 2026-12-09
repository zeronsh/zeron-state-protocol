#+build linux
package host

import "core:container/queue"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
loop_held_back :: proc() -> bool {
	l := nbio.current_thread_event_loop()
	return queue.len(l.unqueued) > 0 || queue.len(l.completed) > 0
}
