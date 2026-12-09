package testlog

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

What :: enum {
	Below_Errors,
	Code_Under_Test,
}

Quiet :: struct {
	runner:    runtime.Logger,
	what:      What,
	keep:      bool,
	said:      [dynamic]string,
	allocator: runtime.Allocator,
	lock:      sync.Mutex,
}

quiet :: proc(t: ^testing.T, q: ^Quiet, what: What, keep := false, loc := #caller_location) -> runtime.Logger {
	runner := context.logger
	if runner.procedure == quiet_proc {
		runner = (^Quiet)(runner.data).runner
	}
	assert(runner.procedure != nil && runner.data == rawptr(t), "a logger that is not the test runner's for this test, as a thread's of its own: nothing said would fail the test", loc)
	return around(q, runner, what, keep)
}

destroy :: proc(q: ^Quiet) {
	for s in q.said {
		delete(s, q.allocator)
	}
	delete(q.said)
	q.said = nil
}

forget :: proc(q: ^Quiet) {
	sync.guard(&q.lock)
	for s in q.said {
		delete(s, q.allocator)
	}
	clear(&q.said)
}

kept :: proc(q: ^Quiet, allocator := context.temp_allocator) -> string {
	sync.guard(&q.lock)
	return strings.join(q.said[:], "\n", allocator)
}

heard :: proc(q: ^Quiet, what: string) -> bool {
	sync.guard(&q.lock)
	for s in q.said {
		if strings.contains(s, what) {
			return true
		}
	}
	return false
}

@(private)
passed_on :: proc(what: What, level: runtime.Logger_Level, file_path: string) -> bool {
	if level >= .Fatal {
		return true
	}
	switch what {
	case .Below_Errors:
		return level >= .Error
	case .Code_Under_Test:
		return strings.has_suffix(file_path, "_test.odin")
	}
	return true
}

@(private)
around :: proc(q: ^Quiet, runner: runtime.Logger, what: What, keep: bool) -> runtime.Logger {
	q.runner = runner
	q.what = what
	q.keep = keep
	q.allocator = context.allocator
	if q.said == nil {
		q.said.allocator = q.allocator
	}
	lowest := runner.lowest_level
	if keep {
		lowest = .Debug
	} else if what == .Below_Errors {
		lowest = max(lowest, .Error)
	}
	return {procedure = quiet_proc, data = q, lowest_level = lowest, options = runner.options}
}

@(private)
quiet_proc :: proc(data: rawptr, level: runtime.Logger_Level, text: string, options: runtime.Logger_Options, location := #caller_location) {
	q := (^Quiet)(data)
	if passed_on(q.what, level, location.file_path) {
		if level >= q.runner.lowest_level {
			q.runner.procedure(q.runner.data, level, text, q.runner.options, location)
		}
	} else if q.keep {
		sync.guard(&q.lock)
		append(&q.said, strings.clone(text, q.allocator))
	}
}
