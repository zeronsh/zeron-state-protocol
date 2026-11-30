#+build linux
package host

import "core:sys/linux"
import "core:time"

// The CPU this thread has had, and the times the system took it off the CPU for another though it had more to do:
// what of a tick was the loop's own work, and whether the rest of it was another's. The CPU by the thread's clock, as
// getrusage's is brought up to date only at the scheduler's ticks, some milliseconds apart.
@(private)
thread_usage :: proc() -> (cpu: time.Duration, preempted: i64) {
	if ts, err := linux.clock_gettime(.THREAD_CPUTIME_ID); err == .NONE {
		cpu = time.Duration(i64(ts.time_sec) * 1e9 + i64(ts.time_nsec))
	}
	u: linux.RUsage
	if linux.getrusage(.THREAD, &u) == .NONE {
		preempted = i64(u.nivcsw_word)
	}
	return
}
