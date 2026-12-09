package odin_comments

import "core:fmt"
import "core:odin/tokenizer"
import "core:os"
import "core:strconv"
import "core:strings"

main :: proc() {
	input, read := os.read_entire_file(os.stdin, context.allocator)
	if read != nil {
		os.exit(2)
	}
	rest := string(input)
	for len(rest) > 0 {
		newline := strings.index_byte(rest, '\n')
		if newline < 0 {
			os.exit(2)
		}
		size, parsed := strconv.parse_int(rest[:newline])
		if !parsed || size < 0 || size > len(rest) - newline - 1 {
			os.exit(2)
		}
		source := rest[newline + 1:][:size]
		rest = rest[newline + 1 + size:]
		t: tokenizer.Tokenizer
		tokenizer.init(&t, source, "stdin", quiet)
		for token := tokenizer.scan(&t); token.kind != .EOF; token = tokenizer.scan(&t) {
			if token.kind == .Comment {
				fmt.printfln("%d %d", token.pos.offset, token.pos.offset + len(token.text))
			}
		}
		fmt.println("!" if t.error_count > 0 else ".")
	}
}

quiet :: proc(pos: tokenizer.Pos, format: string, args: ..any) {
	fmt.eprintf("%d:%d: ", pos.line, pos.column)
	fmt.eprintfln(format, ..args)
}
