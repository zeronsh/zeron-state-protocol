package host

import "core:strings"
import "core:time"
import "../zsp"

WINDOW_MOST :: 16 * zsp.CALL_WINDOW
WINDOW_QUICK :: 250 * time.Millisecond

Caller :: struct {
	device: zsp.Key32,
	local:  ^zsp.Session,
	who:    []byte,
}

Host_Method :: proc(sp: ^Space, call: u64, from: Caller, scope: zsp.Scope, first: []byte) -> (h: ^Call_Handler, fault: zsp.Call_Fault)

Call_Handler :: struct {
	data:     rawptr,
	on_data:  proc(h: ^Call_Handler, call: u64, bytes: []byte) -> (consumed: bool),
	on_end:   proc(h: ^Call_Handler, call: u64),
	on_fault: proc(h: ^Call_Handler, call: u64, fault: zsp.Call_Fault),
	on_room:  proc(h: ^Call_Handler, call: u64),
}

@(private)
Host_Call :: struct {
	call:      u64,
	handler:   ^Call_Handler,
	ended:     bool,
	heard_end: bool,
	window:    int,
	used:      int,
	since:     time.Tick,
}

host_serve :: proc(h: ^Host, method: string, answer: Host_Method) {
	assert(len(method) > 0 && len(method) <= zsp.MAX_METHOD, "a method's name is 1 to 255 bytes")
	if answer == nil {
		if method in h.methods {
			key, _ := delete_key(&h.methods, method)
			delete(key)
		}
		return
	}
	if method in h.methods {
		h.methods[method] = answer
	} else {
		h.methods[strings.clone(method)] = answer
	}
}

host_call :: proc(sp: ^Space, device: zsp.Key32, scope: zsp.Scope, method: string, first: []byte, handler: ^Call_Handler, urgency: u8 = zsp.URGENCY) -> u64 {
	if sp.node.local {
		return 0
	}
	call := zsp.node_call_method(&sp.node, device, scope, method, first, urgency)
	if call != 0 {
		append(&sp.calls, Host_Call{call = call, handler = handler, window = zsp.CALL_WINDOW, since = tick_now()})
	}
	return call
}

call_send :: proc(sp: ^Space, call: u64, bytes: []byte) -> bool {
	c := host_call_find(sp, call)
	if c == nil || c.ended || len(bytes) > call_room(sp, call) || len(bytes) > zsp.CALL_WINDOW {
		return false
	}
	zsp.node_flow(&sp.node, call, .Data, bytes)
	return true
}

call_end :: proc(sp: ^Space, call: u64) {
	c := host_call_find(sp, call)
	if c == nil || c.ended {
		return
	}
	c.ended = true
	zsp.node_flow(&sp.node, call, .End)
	if c.heard_end {
		host_call_forget(sp, call)
	}
}

call_fault :: proc(sp: ^Space, call: u64, fault: zsp.Call_Fault) {
	if host_call_find(sp, call) == nil {
		return
	}
	code := fault if fault != .Cancelled else .Denied
	zsp.node_flow(&sp.node, call, .Fault, {u8(code)})
	host_call_forget(sp, call)
}

call_cancel :: proc(sp: ^Space, call: u64) {
	if host_call_find(sp, call) == nil {
		return
	}
	zsp.node_flow(&sp.node, call, .Cancel)
	host_call_forget(sp, call)
}

call_room :: proc(sp: ^Space, call: u64) -> int {
	return zsp.node_granted(&sp.node, call)
}

call_consumed :: proc(sp: ^Space, call: u64, n: int) {
	c := host_call_find(sp, call)
	if c == nil || n <= 0 {
		return
	}
	credit := n
	c.used += n
	if c.used >= c.window {
		if tick_since(c.since) < WINDOW_QUICK && c.window < WINDOW_MOST {
			credit += c.window
			c.window *= 2
		}
		c.used = 0
		c.since = tick_now()
	}
	w: [10]byte
	zsp.node_flow(&sp.node, call, .Credit, w[:varint_put(w[:], u64(credit))])
}

@(private)
varint_put :: proc(into: []byte, v: u64) -> int {
	v := v
	n := 0
	for v >= 0x80 {
		into[n] = byte(v) | 0x80
		v >>= 7
		n += 1
	}
	into[n] = byte(v)
	return n + 1
}

@(private)
host_call_find :: proc(sp: ^Space, call: u64) -> ^Host_Call {
	for &c in sp.calls {
		if c.call == call {
			return &c
		}
	}
	return nil
}

@(private)
host_call_forget :: proc(sp: ^Space, call: u64) {
	for c, i in sp.calls {
		if c.call == call {
			unordered_remove(&sp.calls, i)
			return
		}
	}
}

@(private)
host_method :: proc(data: rawptr, call: u64, from: zsp.Caller_Info, scope: zsp.Scope, method: string, first: []byte) -> Maybe(zsp.Call_Fault) {
	sp := (^Space)(data)
	answer, served := sp.host.methods[method]
	if !served {
		return .Unserved
	}
	append(&sp.calls, Host_Call{call = call, window = zsp.CALL_WINDOW, since = tick_now()})
	handler, fault := answer(sp, call, {from.device, from.local, from.who}, scope, first)
	c := host_call_find(sp, call)
	if handler == nil {
		if c != nil {
			host_call_forget(sp, call)
			return fault if fault != .Cancelled else .Denied
		}
		return nil
	}
	if c != nil {
		c.handler = handler
		call_consumed(sp, call, len(first))
	}
	return nil
}

@(private)
host_flow :: proc(data: rawptr, call: u64, kind: zsp.Flow, payload: []byte) {
	sp := (^Space)(data)
	c := host_call_find(sp, call)
	if c == nil {
		return
	}
	h := c.handler
	switch kind {
	case .Data:
		if h == nil || h.on_data == nil || h.on_data(h, call, payload) {
			call_consumed(sp, call, len(payload))
		}
	case .End:
		c.heard_end = true
		if c.ended {
			host_call_forget(sp, call)
		}
		if h != nil && h.on_end != nil {
			h.on_end(h, call)
		}
	case .Fault, .Cancel:
		host_call_forget(sp, call)
		fault := zsp.Call_Fault.Cancelled
		if kind == .Fault && len(payload) > 0 {
			fault = zsp.Call_Fault(payload[0])
		}
		if h != nil && h.on_fault != nil {
			h.on_fault(h, call, fault)
		}
	case .Credit:
		if h != nil && h.on_room != nil {
			h.on_room(h, call)
		}
	}
}

@(private)
calls_close :: proc(sp: ^Space) {
	for len(sp.calls) > 0 {
		c := pop(&sp.calls)
		if h := c.handler; h != nil && h.on_fault != nil {
			h.on_fault(h, c.call, .Lost)
		}
	}
	delete(sp.calls)
}
