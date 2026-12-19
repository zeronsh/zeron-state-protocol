#+build !wasi
#+build !js
#+build !freestanding
package client

import "core:strings"
import "core:time"
import hp "../host"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
Link :: struct {
	host:   ^hp.Host,
	inproc: ^hp.Inproc,
	ws:     ^Ws,
}

open_in_process :: proc(h: ^hp.Host, credential: string, local := false) -> ^Client {
	c := new(Client)
	c.host = h
	c.credential = transmute([]byte)strings.clone(credential)
	c.on_device = local
	dial(c)
	return c
}

open_websocket :: proc(address: string, token: string, local := false) -> ^Client {
	c := new(Client)
	c.address = strings.clone(address)
	c.credential = transmute([]byte)strings.clone(token)
	c.on_device = local
	if why := link_hold_loop(c); why != "" {
		c.gone = true
		abandon(c, why, false)
		close(c)
		return c
	}
	dial(c)
	return c
}

local_space :: proc {
	local_space_beside,
	local_space_of,
}

local_space_of :: proc(h: ^hp.Host, credential: string) -> ^Client {
	return open_in_process(h, credential, local = true)
}

@(private)
link_local_space :: proc(c: ^Client) -> ^Client {
	if c.host != nil {
		return open_in_process(c.host, string(c.credential), local = true)
	}
	return open_websocket(c.address, string(c.credential), local = true)
}

@(private)
link_hold_loop :: proc(c: ^Client) -> string {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		return "the event loop could not be made"
	}
	c.loop_held = true
	return ""
}

@(private)
link_release_loop :: proc() {
	nbio.release_thread_event_loop()
}

@(private)
link_turning :: proc() -> bool {
	return hp.host_turning()
}

@(private)
link_busy_turning :: proc(c: ^Client) -> bool {
	return c.host != nil && c.host.turning
}

@(private)
link_turn :: proc(c: ^Client, most: time.Duration) -> bool {
	if c.host != nil {
		return hp.host_turn(c.host, most)
	}
	if !c.loop_held || nbio.tick(most) != nil {
		return false
	}
	free_all(context.temp_allocator)
	return true
}

@(private)
link_after :: proc(wait: time.Duration, fire: proc(x: rawptr), x: rawptr) -> rawptr {
	return nbio.timeout_poly2(wait, fire, x, proc(_: ^nbio.Operation, fire: proc(x: rawptr), x: rawptr) {
		fire(x)
	})
}

@(private)
link_cancel :: proc(handle: rawptr) {
	nbio.remove((^nbio.Operation)(handle))
}

@(private)
link_tick :: proc() -> time.Tick {
	return hp.tick_now()
}

@(private)
link_wall :: proc() -> time.Time {
	return hp.wall_now()
}

@(private)
link_dialed :: proc(c: ^Client) -> bool {
	return c.inproc != nil || c.ws != nil
}

@(private)
link_redials :: proc(c: ^Client) -> bool {
	return c.host != nil || c.address != ""
}

@(private)
link_connected :: proc(c: ^Client) -> bool {
	return c.inproc != nil || (c.ws != nil && c.ws.open)
}

@(private)
link_dial :: proc(c: ^Client, hello: []byte) {
	if c.host == nil {
		ws_dial(c, hello)
		return
	}
	c.inproc = hp.inproc_open(c.host, hello, c, proc(data: rawptr, bytes: []byte) {
		c := (^Client)(data)
		receive(c, bytes)
	}, proc(data: rawptr, gone: bool) {
		c := (^Client)(data)
		c.inproc = nil
		if gone {
			c.host, c.gone = nil, true
			for len(c.timers) > 0 {
				cancel(c, c.timers[0])
			}
			c.dial_timer = nil
			after_cancel(c, c.flush_op)
			c.flush_op = nil
			abandon(c, "the host went", false)
			if c.closed {
				settle_close(c, false, c.never if c.never != "" else "the host went")
			} else {
				close(c)
			}
		}
		lost(c)
	})
	if c.inproc == nil {
		c.faulted = true
		abandon(c, "the node has no local space" if c.on_device else "the host has no space for a local client", false)
		close(c)
	}
}

@(private)
link_send :: proc(c: ^Client, bytes: []byte) {
	if c.inproc != nil {
		hp.inproc_input(c.inproc, bytes)
	} else {
		ws_send(c, bytes)
	}
}

@(private)
link_hang_up :: proc(c: ^Client) -> bool {
	if c.inproc != nil {
		hp.inproc_close(c.inproc)
		c.inproc = nil
		return true
	}
	if c.ws != nil {
		ws_close(c)
		return true
	}
	return false
}

@(private)
link_let_go :: proc(c: ^Client) {
	if c.inproc != nil {
		hp.inproc_close(c.inproc)
		c.inproc = nil
	}
	if c.ws != nil {
		ws_close(c)
	}
}
