package main

import "base:runtime"
import "core:sync"
import win32 "core:sys/windows"
import "../host"

raise_file_limit :: proc() {}

stop_signals_held :: proc() {}

@(private)
stopping: ^host.Host
@(private)
stopping_lock: sync.Mutex
@(private)
stops: int
@(private)
stopped: win32.HANDLE

CLOSE_WAIT :: 4500

stop_on_signal :: proc(h: rawptr) {
	sync.guard(&stopping_lock)
	stopping = (^host.Host)(h)
	if stopped == nil {
		stopped = win32.CreateEventW(nil, true, false, nil)
	}
	win32.SetConsoleCtrlHandler(proc "system" (kind: win32.DWORD) -> win32.BOOL {
		context = runtime.default_context()
		return console_signalled(kind, proc() {
			win32.TerminateProcess(win32.GetCurrentProcess(), 1)
		})
	}, true)
}

@(private)
console_signalled :: proc(kind: win32.DWORD, exit: proc()) -> win32.BOOL {
	closing := kind == win32.CTRL_CLOSE_EVENT || kind == win32.CTRL_SHUTDOWN_EVENT || kind == win32.CTRL_LOGOFF_EVENT
	if sync.atomic_add(&stops, 1) > 0 && !closing {
		exit()
		return true
	}
	stop_host()
	if closing && stopped != nil {
		win32.WaitForSingleObject(stopped, CLOSE_WAIT)
	}
	return true
}

@(private)
stop_host :: proc() {
	sync.guard(&stopping_lock)
	if stopping != nil {
		host.host_stop(stopping)
	}
}

stop_done :: proc() {
	sync.guard(&stopping_lock)
	stopping = nil
}

stop_over :: proc() {
	if stopped != nil {
		win32.SetEvent(stopped)
	}
}
