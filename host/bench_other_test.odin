#+build !linux
#+build !darwin
#+build !windows
package host

import "core:time"

// Not measured here.
@(private)
usage :: proc() -> (u: Usage) {
	return
}

@(private)
thread_cpu :: proc() -> time.Duration {
	return 0
}
