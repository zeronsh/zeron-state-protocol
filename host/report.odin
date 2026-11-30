package host

import "base:runtime"
import "core:strings"

// Speaks to the embedder's logger. core:log would do, but with core:fmt behind it is a fifth of the
// optimised build.
@(private)
report :: proc(level: runtime.Logger_Level, parts: ..string, loc := #caller_location) {
	l := context.logger
	if l.procedure != nil && level >= l.lowest_level {
		l.procedure(l.data, level, strings.concatenate(parts, context.temp_allocator), l.options, loc)
	}
}

// Whether what is said at debug level is heard: so that nothing is put into words for nobody.
@(private)
debugging :: proc() -> bool {
	l := context.logger
	return l.procedure != nil && l.lowest_level <= .Debug
}

// What another said, fit to be said in the log: each byte that is not printable ASCII, a line's end or an escape
// sequence among them, said as \xNN, and no more than `most` bytes of it, "..." after, so that nobody writes lines of
// their own into the log, nor colours or moves its terminal, nor fills it.
@(private)
printable :: proc(said: string, most := 200) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< min(len(said), most) {
		c := said[i]
		if c >= 0x20 && c < 0x7f && c != '\\' {
			strings.write_byte(&b, c)
		} else {
			HEX := "0123456789abcdef"
			strings.write_string(&b, "\\x")
			strings.write_byte(&b, HEX[c >> 4])
			strings.write_byte(&b, HEX[c & 15])
		}
	}
	if len(said) > most {
		strings.write_string(&b, "...")
	}
	return strings.to_string(b)
}
