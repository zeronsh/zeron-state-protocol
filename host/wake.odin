package host

import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
Waker :: struct {}

@(private)
waker_init :: proc(_: ^Host) -> bool {
	return true
}

@(private)
waker_wake :: proc(h: ^Host) {
	nbio.wake_up(h.loop)
}

@(private)
waker_destroy :: proc(_: ^Host) {}
