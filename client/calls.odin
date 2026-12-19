package client

import "core:slice"
import "core:strings"
import "core:time"
import "../zsp"

Call :: struct {
	device:   Device_Id,
	method:   string,
	subject:  string,
	on_data:  proc(data: rawptr, call: ^Call, message: []byte) -> (kept: bool),
	on_end:   proc(data: rawptr, call: ^Call),
	on_fault: proc(data: rawptr, call: ^Call, fault: Fault),
	on_room:  proc(data: rawptr, call: ^Call),
	data:     rawptr,
	client:   ^Client,
	id:       u64,
	side:     u8,
	over:     bool,
	finishing, mine_ended, theirs_ended: bool,
	faulting: bool,
	fault:    Fault,
	credit:   int,
	queue:    [dynamic][]byte,
	queued:   int,
	window:   int,
	used:     int,
	since:    time.Tick,
}

Serving :: struct {
	scope:   u32,
	method:  string,
	handler: proc(data: rawptr, call: ^Call, first: []byte),
	data:    rawptr,
	current: bool,
}

@(private)
FAULT_OF := [?]Fault{.Cancelled, .Denied, .Unreachable, .Unserved, .Lost, .Overrun, .Busy}

@(private)
flow :: proc(c: ^Client, id: u64, side: u8, kind: u8, payload: []byte = nil) {
	w := make([dynamic]byte, 0, 12 + len(payload), context.temp_allocator)
	zsp.write_varint(&w, id * 2 + u64(side))
	append(&w, kind)
	append(&w, ..payload)
	frame(c, FLOW, w[:])
}

@(private)
call_make :: proc(c: ^Client, id: u64, side: u8, device: Device_Id, method: string) -> ^Call {
	call := new(Call)
	call^ = {
		client = c,
		id     = id,
		side   = side,
		device = device,
		method = strings.clone(method),
		credit = CALL_WINDOW,
		window = CALL_WINDOW,
		since  = tick_now(c),
	}
	if side == 0 {
		c.calls[id] = call
	} else {
		c.answers[id] = call
	}
	return call
}

@(private)
call_set :: proc(c: ^Client, call: ^Call) -> ^map[u64]^Call {
	return &c.calls if call.side == 0 else &c.answers
}

@(private)
call_over :: proc(c: ^Client, call: ^Call) {
	if call.over {
		return
	}
	call.over = true
	set := call_set(c, call)
	if set[call.id] == call {
		delete_key(set, call.id)
	}
	append(&c.ended, call)
	later(c)
}

@(private)
call_lose :: proc(c: ^Client, call: ^Call) {
	if call.over {
		return
	}
	call.over = true
	call.faulting, call.fault = true, .Lost
	append(&c.faults, call)
	append(&c.ended, call)
	later(c)
}

@(private)
call_fault :: proc(c: ^Client, call: ^Call) {
	if !call.faulting {
		return
	}
	call.faulting = false
	if call.on_fault != nil {
		c.handing += 1
		call.on_fault(call.data, call, call.fault)
		c.handing -= 1
	}
}

@(private)
call_free :: proc(call: ^Call) {
	for m in call.queue {
		delete(m)
	}
	delete(call.queue)
	delete(call.method)
	delete(call.subject)
	free(call)
}

call :: proc(c: ^Client, device: Device_Id, scope: u32, method: string, first: []byte, urgency := 3) -> (call: ^Call, err: string) {
	if c.gone {
		return nil, c.abandoned
	}
	if c.closed {
		return nil, "this client is closed: it writes nothing more"
	}
	if urgency < 0 || urgency > 7 {
		return nil, "an urgency is a whole number from 0 to 7"
	}
	if len(method) == 0 || len(method) > 255 {
		return nil, "a method's name is 1 to 255 bytes"
	}
	c.next_call += 1
	id := c.next_call
	call = call_make(c, id, 0, device, method)
	if !c.ready || len(first) > CALL_WINDOW {
		call.faulting, call.fault = true, .Overrun if c.ready else .Unreachable
		call_over(c, call)
		append(&c.faults, call)
		return call, ""
	}
	call.credit -= len(first)
	w := make([dynamic]byte, 0, 48 + len(method) + len(first), context.temp_allocator)
	zsp.write_varint(&w, id)
	device := device
	append(&w, ..device[:])
	zsp.write_varint(&w, u64(scope))
	zsp.write_bytes(&w, transmute([]byte)method)
	zsp.write_varint(&w, 0)
	append(&w, u8(urgency))
	append(&w, ..first)
	frame(c, CALL, w[:])
	return call, ""
}

call_send :: proc(call: ^Call, message: []byte) -> bool {
	if call.over || call.finishing || len(message) > CALL_WINDOW {
		return false
	}
	c := call.client
	if len(call.queue) == 0 && call.credit >= len(message) {
		call.credit -= len(message)
		flow(c, call.id, call.side, F_DATA, message)
		return true
	}
	append(&call.queue, slice.clone(message))
	call.queued += len(message)
	drain(c, call)
	return true
}

call_finish :: proc(call: ^Call) {
	if !call.over && !call.finishing {
		call.finishing = true
		drain(call.client, call)
	}
}

call_cancel :: proc(call: ^Call) {
	if call.faulting {
		call.faulting = false
		return
	}
	if !call.over {
		c := call.client
		flow(c, call.id, call.side, F_CANCEL)
		call_over(c, call)
	}
}

call_consumed :: proc(call: ^Call, n: int) {
	if !call.over && n > 0 {
		consume(call.client, call, n)
	}
}

call_room :: proc(call: ^Call) -> int {
	if call.over || call.finishing {
		return 0
	}
	return max(call.credit - call.queued, 0)
}

@(private)
drain :: proc(c: ^Client, call: ^Call) {
	n := 0
	for n < len(call.queue) && call.credit >= len(call.queue[n]) {
		m := call.queue[n]
		call.credit -= len(m)
		call.queued -= len(m)
		flow(c, call.id, call.side, F_DATA, m)
		delete(m)
		n += 1
	}
	if n > 0 {
		remove_range(&call.queue, 0, n)
	}
	if call.finishing && len(call.queue) == 0 && !call.mine_ended {
		call.mine_ended = true
		flow(c, call.id, call.side, F_END)
		if call.theirs_ended {
			call_over(c, call)
		}
	}
}

@(private)
consume :: proc(c: ^Client, call: ^Call, n: int) {
	if n <= 0 || call.theirs_ended {
		return
	}
	credit := n
	call.used += n
	if call.used >= call.window {
		if tick_since(c, call.since) < WINDOW_QUICK && call.window < WINDOW_MOST {
			credit += call.window
			call.window *= 2
		}
		call.used = 0
		call.since = tick_now(c)
	}
	w: [dynamic]byte
	w.allocator = context.temp_allocator
	zsp.write_varint(&w, u64(credit))
	flow(c, call.id, call.side, F_CREDIT, w[:])
}

request :: proc(
	c: ^Client,
	device: Device_Id,
	scope: u32,
	method: string,
	first: []byte,
	timeout: time.Duration,
	urgency := 3,
	allocator := context.allocator,
) -> (
	answer: []byte,
	fault: Fault,
	ok: bool,
) {
	W :: struct {
		got:     [dynamic]byte,
		settled: bool,
		fault:   Maybe(Fault),
	}
	if !can_wait(c) {
		return nil, .Cannot_Wait, false
	}
	w := new(W)
	defer free(w)
	w.got.allocator = allocator
	call, err := call(c, device, scope, method, first, urgency)
	if err != "" {
		return nil, .Unreachable, false
	}
	call.data = w
	call.on_data = proc(data: rawptr, _: ^Call, message: []byte) -> bool {
		append(&(^W)(data).got, ..message)
		return false
	}
	call.on_end = proc(data: rawptr, _: ^Call) {(^W)(data).settled = true}
	call.on_fault = proc(data: rawptr, _: ^Call, f: Fault) {
		w := (^W)(data)
		w.settled, w.fault = true, f
	}
	call_finish(call)
	if !wait_until(c, proc(data: rawptr) -> bool {return (^W)(data).settled}, w, timeout) {
		call_cancel(call)
		delete(w.got)
		return nil, .Cancelled, false
	}
	if f, faulted := w.fault.?; faulted {
		delete(w.got)
		return nil, f, false
	}
	return w.got[:], .Cancelled, true
}

serve :: proc(
	c: ^Client,
	scope: u32,
	method: string,
	handler: proc(data: rawptr, call: ^Call, first: []byte),
	data: rawptr = nil,
) -> (
	s: ^Serving,
	err: string,
) {
	if len(method) == 0 || len(method) > 255 {
		return nil, "a method's name is 1 to 255 bytes"
	}
	if c.gone {
		return nil, c.abandoned
	}
	if c.closed {
		return nil, "this client is closed: it writes nothing more"
	}
	was := serving(c, scope, method)
	if was == nil && served(c) >= MAX_SERVED {
		return nil, "a client may serve 256 methods at most: stop one first"
	}
	if was != nil {
		was.current = false
	}
	s = new(Serving)
	s^ = {scope, strings.clone(method), handler, data, true}
	append(&c.handlers, s)
	if c.ready {
		serve_send(c, s, true)
	}
	return s, ""
}

serve_stop :: proc(c: ^Client, s: ^Serving) {
	for x, i in c.handlers {
		if x == s {
			ordered_remove(&c.handlers, i)
			break
		}
	}
	if s.current && c.ready {
		serve_send(c, s, false)
	}
	delete(s.method)
	free(s)
}

@(private)
serving :: proc(c: ^Client, scope: u32, method: string) -> ^Serving {
	for s in c.handlers {
		if s.current && s.scope == scope && s.method == method {
			return s
		}
	}
	return nil
}

@(private)
served :: proc(c: ^Client) -> (n: int) {
	for s in c.handlers {
		n += int(s.current)
	}
	return
}

@(private)
serve_send :: proc(c: ^Client, s: ^Serving, on: bool) {
	if !s.current {
		return
	}
	w := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&w, u64(s.scope))
	append(&w, 1 if on else 0)
	zsp.write_bytes(&w, transmute([]byte)s.method)
	frame(c, SERVE, w[:])
}

@(private)
on_call :: proc(c: ^Client, r: ^zsp.Reader) {
	id := zsp.read_varint(r)
	device: Device_Id
	copy(device[:], zsp.read_take(r, 32))
	scope := zsp.read_varint(r)
	method := string(zsp.read_bytes(r))
	subject := string(zsp.read_bytes(r))
	if r.bad {
		return
	}
	s := serving(c, u32(scope), method)
	if s == nil || c.closed {
		flow(c, id, 1, F_FAULT, {3})
		return
	}
	first := r.buf[r.pos:]
	call := call_make(c, id, 1, device, method)
	call.subject = strings.clone(subject)
	consume(c, call, len(first))
	c.handing += 1
	s.handler(s.data, call, first)
	c.handing -= 1
}

@(private)
on_flow :: proc(c: ^Client, r: ^zsp.Reader) {
	tag := zsp.read_varint(r)
	kind := zsp.read_u8(r)
	if r.bad {
		return
	}
	id := tag / 2
	set := &c.calls if tag % 2 == 1 else &c.answers
	call, live := set[id]
	if !live {
		return
	}
	switch kind {
	case F_DATA:
		message := r.buf[r.pos:]
		kept := false
		if call.on_data != nil {
			c.handing += 1
			kept = call.on_data(call.data, call, message)
			c.handing -= 1
		}
		if !kept && set[id] == call {
			consume(c, call, len(message))
		}
	case F_END:
		if call.theirs_ended {
			return
		}
		call.theirs_ended = true
		if call.mine_ended {
			call_over(c, call)
		}
		if call.on_end != nil {
			c.handing += 1
			call.on_end(call.data, call)
			c.handing -= 1
		}
	case F_CREDIT:
		call.credit += int(zsp.read_varint(r))
		drain(c, call)
		if len(call.queue) == 0 && call.on_room != nil && set[id] == call {
			c.handing += 1
			call.on_room(call.data, call)
			c.handing -= 1
		}
	case:
		code := zsp.read_u8(r) if kind == F_FAULT && r.pos < len(r.buf) else 0
		call_over(c, call)
		if call.on_fault != nil {
			c.handing += 1
			call.on_fault(call.data, call, FAULT_OF[code] if int(code) < len(FAULT_OF) else .Cancelled)
			c.handing -= 1
		}
	}
}
