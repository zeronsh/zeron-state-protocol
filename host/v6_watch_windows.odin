#+build windows
package host

import "base:runtime"
import "core:sync"
import win32 "core:sys/windows"

foreign import iphlpapi "system:iphlpapi.lib"

@(default_calling_convention = "system", private = "file")
foreign iphlpapi {
	NotifyUnicastIpAddressChange :: proc(family: u16, callback: proc "system" (ctx: rawptr, row: rawptr, kind: i32), ctx: rawptr, initial: win32.BOOLEAN, handle: ^win32.HANDLE) -> u32 ---
	CancelMibChangeNotify2 :: proc(handle: win32.HANDLE) -> u32 ---
}

// What tells the host that this machine's IPv6 addresses changed: NotifyUnicastIpAddressChange, which Windows calls on
// a thread of its own for each one made, let go of, or changed (its DadState among it: deprecated, tentative, settled).
// That thread only says so, and wakes the loop, which reads the system afresh (udp_v6) as links next run. Nothing runs
// while nothing changes. CancelMibChangeNotify2 returns once no call of it is under way, nor will be.
@(private)
V6_Watch :: struct {
	handle: win32.HANDLE,
	on:     bool,
}

@(private)
v6_watch_open :: proc(h: ^Host) {
	v6_watch_open_as(h, false)
}

// With initial, Windows calls once at once, as though they changed: for tests, which can change none.
@(private)
v6_watch_open_as :: proc(h: ^Host, initial: bool) {
	w := &h.udp.watch
	AF_INET6 :: 23
	changed :: proc "system" (ctx: rawptr, _: rawptr, _: i32) {
		context = runtime.default_context()
		h := (^Host)(ctx)
		sync.atomic_store(&h.udp.v6_changed, true)
		waker_wake(h)
	}
	if NotifyUnicastIpAddressChange(AF_INET6, changed, h, win32.BOOLEAN(initial), &w.handle) == 0 {
		w.on = true
	}
}

@(private)
v6_watch_close :: proc(h: ^Host) {
	w := &h.udp.watch
	if w.on {
		CancelMibChangeNotify2(w.handle)
	}
	w^ = {}
}
