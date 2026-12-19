#+build wasi, js, freestanding
package client

import "core:time"

@(private)
Link :: struct {}

local_space :: proc {
	local_space_beside,
}

@(private)
link_local_space :: proc(c: ^Client) -> ^Client {
	l := new(Client)
	l.gone = true
	l.on_device = true
	abandon(l, "in wasm, a client is a pipe's: open the local space with open_pipe, local = true", false)
	close(l)
	return l
}

@(private)
link_hold_loop :: proc(c: ^Client) -> string {
	return "in wasm, nothing but the embedder keeps time: its transport sets and cancels the pipe's timers"
}

@(private)
link_release_loop :: proc() {}

@(private)
link_turning :: proc() -> bool {
	return false
}

@(private)
link_busy_turning :: proc(c: ^Client) -> bool {
	return false
}

@(private)
link_turn :: proc(c: ^Client, most: time.Duration) -> bool {
	return false
}

@(private)
link_after :: proc(wait: time.Duration, fire: proc(x: rawptr), x: rawptr) -> rawptr {
	return nil
}

@(private)
link_cancel :: proc(handle: rawptr) {}

@(private)
link_tick :: proc() -> time.Tick {
	return time.tick_now()
}

@(private)
link_wall :: proc() -> time.Time {
	return time.now()
}

@(private)
link_dialed :: proc(c: ^Client) -> bool {
	return false
}

@(private)
link_redials :: proc(c: ^Client) -> bool {
	return false
}

@(private)
link_connected :: proc(c: ^Client) -> bool {
	return false
}

@(private)
link_dial :: proc(c: ^Client, hello: []byte) {}

@(private)
link_send :: proc(c: ^Client, bytes: []byte) {}

@(private)
link_hang_up :: proc(c: ^Client) -> bool {
	return false
}

@(private)
link_let_go :: proc(c: ^Client) {}
