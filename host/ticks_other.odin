#+build !linux
package host

import "core:time"

// Not said here: see ticks_linux.odin.
@(private)
thread_usage :: proc() -> (cpu: time.Duration, preempted: i64) {
	return
}
