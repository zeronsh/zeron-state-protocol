package said

import "base:runtime"
import "core:log"

error :: proc(text: string) {
	log.error(text)
}

to :: proc(l: runtime.Logger, level: runtime.Logger_Level, text: string) -> (file: string, line: i32) {
	at := #location()
	if l.procedure != nil && l.procedure != log.nil_logger_proc && level >= l.lowest_level {
		l.procedure(l.data, level, text, l.options, at)
	}
	return at.file_path, at.line
}
