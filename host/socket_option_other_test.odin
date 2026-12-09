#+build !linux
package host

import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
granted :: proc(option: nbio.Socket_Option, asked: int) -> int {
	return asked
}
