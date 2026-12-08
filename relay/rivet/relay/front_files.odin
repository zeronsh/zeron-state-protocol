package zsp_rivet

import "core:sys/posix"

// The descriptors the process may have open, its soft limit raised as far as its hard limit lets it (on macOS, to
// OPEN_MAX at most, however high the hard limit says): every connection the front passes on takes two, and the
// engine's connection, rivet's HTTP requests and everything else take theirs from the same. What it was, and what it
// is now; -1 for either the system will not say.
raise_file_limit :: proc() -> (before, now: int) {
	l: posix.rlimit
	if posix.getrlimit(.NOFILE, &l) != .OK {
		return -1, -1
	}
	before = file_count(l.rlim_cur)
	if l.rlim_cur < l.rlim_max {
		want := l
		want.rlim_cur = l.rlim_max
		if posix.setrlimit(.NOFILE, &want) != .OK {
			OPEN_MAX :: 10240 // macOS's limits.h: setrlimit refuses more than this, an unlimited hard limit or not
			want.rlim_cur = min(l.rlim_max, OPEN_MAX)
			_ = posix.setrlimit(.NOFILE, &want)
		}
		if posix.getrlimit(.NOFILE, &l) != .OK {
			return before, -1
		}
	}
	return before, file_count(l.rlim_cur)
}

@(private = "file")
file_count :: proc(n: posix.rlim_t) -> int {
	return int(min(n, 1 << 30)) // unlimited, as far as anything here goes
}
