package zsp_rivet

import "core:sys/posix"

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
			OPEN_MAX :: 10240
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
	return int(min(n, 1 << 30))
}
