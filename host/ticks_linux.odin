#+build linux
package host

import "core:sys/linux"
import "core:time"

// The CPU this thread has had, and the times the system took it off the CPU for another though it had more to do:
// what of a tick was the loop's own work, and whether the rest of it was another's.
@(private)
thread_usage :: proc() -> (cpu: time.Duration, preempted: i64) {
	u: linux.RUsage
	if linux.getrusage(.THREAD, &u) != .NONE {
		return
	}
	us := i64(u.utime.seconds + u.stime.seconds) * 1_000_000 + i64(u.utime.microseconds + u.stime.microseconds)
	return time.Duration(us) * time.Microsecond, i64(u.nivcsw_word)
}
