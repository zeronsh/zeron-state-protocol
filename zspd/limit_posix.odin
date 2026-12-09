#+build !windows
package main

import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "../host"

raise_file_limit :: proc() {
	r: posix.rlimit
	if posix.getrlimit(.NOFILE, &r) != .OK || r.rlim_cur >= r.rlim_max {
		return
	}
	had := r.rlim_cur
	r.rlim_cur = r.rlim_max
	if posix.setrlimit(.NOFILE, &r) != .OK && had < 10240 && r.rlim_max > 10240 {
		r.rlim_cur = 10240
		posix.setrlimit(.NOFILE, &r)
	}
}

@(private)
stopping: ^host.Host
@(private)
stopping_lock: sync.Mutex

@(private)
stop_set :: proc() -> (set: posix.sigset_t) {
	posix.sigemptyset(&set)
	posix.sigaddset(&set, .SIGINT)
	posix.sigaddset(&set, .SIGTERM)
	return
}

stop_signals_held :: proc() {
	set := stop_set()
	posix.pthread_sigmask(.BLOCK, &set, nil)
}

stop_on_signal :: proc(h: rawptr) {
	sync.guard(&stopping_lock)
	stopping = (^host.Host)(h)
	thread.create_and_start(proc() {
		set := stop_set()
		for stops := 0; ; stops += 1 {
			sig: posix.Signal
			if posix.sigwait(&set, &sig) != .NONE {
				continue
			}
			if stops > 0 {
				os.exit(1)
			}
			sync.guard(&stopping_lock)
			if stopping != nil {
				host.host_stop(stopping)
			}
		}
	})
}

stop_done :: proc() {
	sync.guard(&stopping_lock)
	stopping = nil
}

stop_over :: proc() {}
