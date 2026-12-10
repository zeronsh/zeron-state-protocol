#+build !linux
#+build !darwin
#+build !freebsd
#+build !openbsd
#+build !netbsd
package host

import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
loop_held_back :: proc() -> bool {
	return false
}

@(private)
LOOP_HOLDS_BACK :: false

@(private)
FILLING_TIMEOUT :: nbio.NO_TIMEOUT
