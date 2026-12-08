package client

import "core:slice"
import "core:strings"
import "core:time"
import hp "../host"
import "../zsp"

// A call: a stream of messages each way. What comes is credited back, so that more may, once `on_data` is done with it;
// `on_data` returning true keeps it, until `call_consumed` says how much of it is done with. So a slow reader holds up
// whoever writes to it, and nothing piles up between them.
//
// Set what hears it before the turn is over: at once after `call`, and within a handler before it returns. A call is
// let go of at the end of the turn it ends in: both sides having ended, or it faulted, or was cancelled. It is not to be
// used after that, nor is anything it was told used after the callback it was told in.
Call :: struct {
	device:   Device_Id,
	method:   string,
	subject:  string, // of one that is answered: whom whoever calls goes by
	on_data:  proc(data: rawptr, call: ^Call, message: []byte) -> (kept: bool),
	on_end:   proc(data: rawptr, call: ^Call),
	on_fault: proc(data: rawptr, call: ^Call, fault: Fault),
	on_room:  proc(data: rawptr, call: ^Call), // credit came: room grew
	data:     rawptr,
	// The client's own.
	client:   ^Client,
	id:       u64,
	side:     u8,
	over:     bool, // no longer in its set
	finishing, mine_ended, theirs_ended: bool,
	faulting: bool, // to be told of its end, unless cancelled first
	fault:    Fault,
	credit:   int,
	queue:    [dynamic][]byte, // awaiting credit: owned
	queued:   int, // bytes of it
	window:   int, // what the other side may have outstanding
	used:     int, // of it, consumed since the window last grew
	since:    time.Tick,
}

// A method served: what `serve` returns, and `serve_stop` takes.
Serving :: struct {
	scope:   u32,
	method:  string,
	handler: proc(data: rawptr, call: ^Call, first: []byte),
	data:    rawptr,
	current: bool, // not since replaced by another serving the same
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
		since  = hp.tick_now(),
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

// Over: out of its set, and let go of at the end of the turn.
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

// Ended by losing the pipe it went by, as the next pipe is asked for: told once this turn is done. Its set is cleared by
// whoever lost it.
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

// Tells a call of its end, if it is to be told still.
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

// Calls a method on a device, within a scope, with a first message: urgency is of the link stream the call takes, 0 most
// urgent to 7 least; something typed at as it is answered might say 1, a bulk copy 6. A call that cannot be made is told
// so, Unreachable or Overrun, once this turn is done, unless cancelled first.
call :: proc(c: ^Client, device: Device_Id, scope: u32, method: string, first: []byte, urgency := 3) -> (call: ^Call, err: string) {
	if c.gone {
		return nil, c.abandoned // as "the host went"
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
		// Told on a turn of its own, once it can have been given its callbacks: as things are now, not when it is told.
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
	zsp.write_varint(&w, 0) // for whom is for the node to say
	append(&w, u8(urgency))
	append(&w, ..first)
	frame(c, CALL, w[:])
	return call, ""
}

// Sends a message, of 256 KiB at most: what there is no credit for yet waits for it, here. False if the call has ended,
// or is finishing, or the message is too big.
call_send :: proc(call: ^Call, message: []byte) -> bool {
	if call.over || call.finishing || len(message) > CALL_WINDOW {
		return false
	}
	c := call.client
	if len(call.queue) == 0 && call.credit >= len(message) {
		call.credit -= len(message)
		flow(c, call.id, call.side, F_DATA, message) // at once: nothing is held for it
		return true
	}
	append(&call.queue, slice.clone(message))
	call.queued += len(message)
	drain(c, call)
	return true
}

// Says no more will be sent, once what waits for credit has gone.
call_finish :: proc(call: ^Call) {
	if !call.over && !call.finishing {
		call.finishing = true
		drain(call.client, call)
	}
}

// Ends the call, telling the other side, and telling this one nothing more.
call_cancel :: proc(call: ^Call) {
	if call.faulting {
		call.faulting = false // ended already, and not yet told: it is not told now
		return
	}
	if !call.over {
		c := call.client
		flow(c, call.id, call.side, F_CANCEL)
		call_over(c, call)
	}
}

// Bytes kept from `on_data` are done with.
call_consumed :: proc(call: ^Call, n: int) {
	if !call.over && n > 0 {
		consume(call.client, call, n)
	}
}

// What may be sent now without waiting.
call_room :: proc(call: ^Call) -> int {
	if call.over || call.finishing {
		return 0
	}
	return max(call.credit - call.queued, 0)
}

// Sends what the other side has room for, and then, if there is no more, says so.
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

// Credits what is done with. A window used up quickly grows, to 4 MiB, so that a long path is kept full by a reader that
// keeps up; one that does not never gets more than it has room for.
@(private)
consume :: proc(c: ^Client, call: ^Call, n: int) {
	if n <= 0 || call.theirs_ended {
		return // nothing more will come: no credit is wanted
	}
	credit := n
	call.used += n
	if call.used >= call.window {
		if hp.tick_since(call.since) < WINDOW_QUICK && call.window < WINDOW_MOST {
			credit += call.window
			call.window *= 2
		}
		call.used = 0
		call.since = hp.tick_now()
	}
	w: [dynamic]byte
	w.allocator = context.temp_allocator
	zsp.write_varint(&w, u64(credit))
	flow(c, call.id, call.side, F_CREDIT, w[:])
}

// One question, one answer: the call's messages, put together, in `allocator`; or why not. Turns the loop until it
// comes, or `timeout` passes, when the call is cancelled (see `wait_until`).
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

// Answers a method within a scope: `handler` gets the call, and its first message, and sets what hears the rest before
// it returns. A client serves MAX_SERVED methods at most. Serving a method served already replaces its handler.
//
// The node takes the offer in order with what this client says after it: what this client writes or asks after serve()
// is had there after the offer, so a device that calls once it has seen that finds the method served. A call from
// another device that nothing orders so may come first, and fault Unserved.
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
	// A node refuses a method of no name, or of a longer one, for good: so here, at once.
	if len(method) == 0 || len(method) > 255 {
		return nil, "a method's name is 1 to 255 bytes"
	}
	if c.gone {
		return nil, c.abandoned // as "the host went"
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

// Stops serving: of one replaced since, nothing but letting go of it.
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
		flow(c, id, 1, F_FAULT, {3}) // unserved: and by a client closing, which answers nothing more
		return
	}
	first := r.buf[r.pos:]
	call := call_make(c, id, 1, device, method)
	call.subject = strings.clone(subject)
	consume(c, call, len(first)) // the first message is always taken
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
		// Kept only if the reader says so: else what it was sent would never be credited back, and the call would wait for
		// good.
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
			return // told once: an End said again is nothing more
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
		// Room for more: only once nothing waits for credit, as what waits goes first.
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
