package host

import "pkg:github.com/zeronsh/odinlibs/nbio"

// What wakes the host's loop, from any thread: core:nbio's own, an eventfd's count, a kqueue event or, on Windows, an
// event and the loop's flag (nbio/PATCHES.md, *A wake sent before the loop sleeps, lost*), which is kept until the loop
// next waits, and ends that wait. From the loop's own thread it does nothing, and need not: the loop looks at whether
// it is stopping before it waits. Windows' was an APC queued to the loop's thread, which, as nbio's own was, is
// delivered late where every core is busy (nbio/PATCHES.md, *A wake from another thread, late where every core is
// busy*).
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
