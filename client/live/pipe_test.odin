package live

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import zc "../"
import "../../host"
import "../../tests/testlog"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private = "file")
Wire :: struct {
	h:         ^host.Host,
	c:         ^zc.Client,
	inproc:    ^host.Inproc,
	opening:   ^nbio.Operation,
	opens:     int,
	closes:    int,
	sends:     int,
	timers:    int,
	pending:   int,
	cancelled: int,
	clock:     int,
	heard:     int,
}

@(private = "file")
wire_open :: proc(data: rawptr, c: ^zc.Client) {
	w := (^Wire)(data)
	w.c = c
	w.opens += 1
	w.opening = nbio.timeout_poly(0, w, proc(_: ^nbio.Operation, w: ^Wire) {
		w.opening = nil
		zc.pipe_opened(w.c)
	})
}

@(private = "file")
wire_send :: proc(data: rawptr, bytes: []byte) {
	w := (^Wire)(data)
	w.sends += 1
	if w.inproc != nil {
		host.inproc_input(w.inproc, bytes)
		return
	}
	w.inproc = host.inproc_open(w.h, bytes, w, proc(data: rawptr, bytes: []byte) {
		w := (^Wire)(data)
		w.heard += len(bytes)
		zc.pipe_received(w.c, bytes)
	}, proc(data: rawptr, _: bool) {
		w := (^Wire)(data)
		w.inproc = nil
		zc.pipe_lost(w.c)
	})
}

@(private = "file")
wire_close :: proc(data: rawptr) {
	w := (^Wire)(data)
	w.closes += 1
	if w.opening != nil {
		nbio.remove(w.opening)
		w.opening = nil
	}
	if w.inproc != nil {
		host.inproc_close(w.inproc)
		w.inproc = nil
	}
}

@(private = "file")
wire_cut :: proc(w: ^Wire) {
	if w.inproc != nil {
		host.inproc_close(w.inproc)
		w.inproc = nil
	}
	zc.pipe_lost(w.c)
}

@(private = "file")
wire_after :: proc(data: rawptr, wait: time.Duration, fire: proc(timer: rawptr), timer: rawptr) -> rawptr {
	w := (^Wire)(data)
	w.timers += 1
	w.pending += 1
	return nbio.timeout_poly3(wait, w, fire, timer, proc(_: ^nbio.Operation, w: ^Wire, fire: proc(timer: rawptr), timer: rawptr) {
		w.pending -= 1
		fire(timer)
	})
}

@(private = "file")
wire_cancel :: proc(data: rawptr, handle: rawptr) {
	w := (^Wire)(data)
	w.cancelled += 1
	w.pending -= 1
	nbio.remove((^nbio.Operation)(handle))
}

@(private = "file")
wire_now :: proc(data: rawptr) -> time.Time {
	(^Wire)(data).clock += 1
	return time.now()
}

@(private = "file")
transport :: proc(w: ^Wire, timers: bool) -> zc.Transport {
	t := zc.Transport {
		data  = w,
		open  = wire_open,
		send  = wire_send,
		close = wire_close,
	}
	if timers {
		t.after, t.cancel, t.now = wire_after, wire_cancel, wire_now
	}
	return t
}

@(private = "file")
shut_flushed :: proc(x: ^Live, c: ^zc.Client) {
	zc.close(c)
	done: Flag
	zc.on_flushed(c, flag, rawptr(&done))
	for !done.told {
		if !waiting(x, "all it wrote is durable, and it is closed") {
			break
		}
	}
	check(x, done.out.ok, done.out.why)
	zc.destroy(c)
}

@(test)
pipe_live :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	wa := new(Wire)
	defer free(wa)
	wb := new(Wire)
	defer free(wb)
	wa.h, wb.h = &w.hosts[1], &w.hosts[2]
	x := Live{turn = world_turn, turn_data = w}
	x.a = zc.open_pipe(transport(wa, false), ALL)
	x.b = zc.open_pipe(transport(wb, false), ALL)
	zc.turn_with(x.a, world_turn, w)
	zc.turn_with(x.b, world_turn, w)
	testing.expect(t, zc.can_wait(x.a))
	ok := run(&x)
	shut(&x, x.a)
	shut(&x, x.b)
	testing.expect(t, ok && !x.failed)
	testing.expectf(t, wa.opens >= 2 && wb.opens >= 2 && wa.closes >= 2, "each dropped pipe is opened again by its embedder: %d, %d opens, %d closes", wa.opens, wb.opens, wa.closes)
	testing.expect(t, wa.inproc == nil && wb.inproc == nil && wa.opening == nil, "a client let go of closes its pipe")
	fmt.printfln("     over an embedder's pipe, a streamed token shows on the other device in %.1f ms", f64(x.took) / f64(time.Millisecond))
}

@(private = "file")
Heard :: struct {
	got:   [dynamic]byte,
	ended: bool,
	fault: Maybe(zc.Fault),
}

@(test)
pipe_with_the_embedders_timers_and_no_loop_of_its_own :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	w := new(World)
	defer free(w)
	testing.expect(t, world_init(w))
	defer world_destroy(w)
	wire := new(Wire)
	defer free(wire)
	wire.h = &w.hosts[1]
	x := Live{turn = world_turn, turn_data = w}
	a := zc.open_pipe(transport(wire, true), ALL)
	b := open(w, 2, ALL)
	x.a, x.b = a, b
	for !(a.ready && b.ready && zc.me(a) != nil && zc.me(b) != nil) {
		if !waiting(&x, "both connect, the pipe on the embedder's timers") {
			break
		}
	}
	testing.expect(t, !zc.can_wait(a), "nothing turns a pipe without turn_with but its embedder")
	testing.expect(t, wire.timers > 0, "the pipe keeps time by its embedder's timers")

	start := time.tick_now()
	asked, why := zc.fetch(a, {scope = 1, table = Message}, WAIT_MOST)
	testing.expect(t, asked == nil && why == zc.CANNOT_WAIT, why)
	_, fault, called := zc.request(a, zc.me(b).id, 1, "shout", nil, WAIT_MOST)
	testing.expect(t, !called && fault == .Cancelled)
	flushed, never := zc.flushed(a, WAIT_MOST)
	testing.expect(t, !flushed && never == zc.CANNOT_WAIT, never)
	testing.expect(t, zc.wait_ready(a, WAIT_MOST) == a.ready)
	testing.expect(t, time.tick_since(start) < time.Second, "what would wait gives up at once")

	_, e := zc.serve(a, 1, "shout", shout)
	testing.expect(t, e == "", e)
	durable: Flag
	id, wrote := insert(&x, a, 1, Message, "chat", 1, {{"author", "piped"}, {"stars", f64(3)}})
	testing.expect(t, wrote)
	zc.on_flushed(a, flag, &durable)
	for !durable.told {
		if !waiting(&x, "what the pipe wrote is durable") {
			break
		}
	}
	testing.expect(t, durable.out.ok, durable.out.why)
	testing.expect(t, wire.clock > 0, "and stamps what it writes by its embedder's clock")

	there: Seen
	win := zc.window(b, {scope = 1, list = "chat", table = Message}, seen, &there)
	for !(there.state != nil && len(there.state.rows) == 1 && str(there.state.rows[0], Message, "author") == "piped") {
		if !waiting(&x, "the other device sees what the pipe wrote") {
			break
		}
	}
	answered: Got
	asking, err := zc.ask(a, {scope = 1, table = Message, filter = zc.is("author", "piped")}, got, &answered)
	testing.expect(t, asking != nil, err)
	for !(answered.answer != nil && answered.answer.status == .Ready && len(answered.answer.rows) == 1) {
		if !waiting(&x, "the pipe's question is answered") {
			break
		}
	}
	answer, f, ok := zc.request(b, zc.me(a).id, 1, "shout", transmute([]byte)string("served"), WAIT_MOST)
	testing.expect(t, ok && string(answer) == "SERVED", fmt.tprintf("%s %v", answer, f))
	delete(answer)

	_, e = zc.serve(b, 1, "shout", shout)
	testing.expect(t, e == "", e)
	h := new(Heard)
	defer {
		delete(h.got)
		free(h)
	}
	call, ce := zc.call(a, zc.me(b).id, 1, "shout", transmute([]byte)string("called"))
	testing.expect(t, call != nil, ce)
	if call != nil {
		call.data = h
		call.on_data = proc(data: rawptr, _: ^zc.Call, message: []byte) -> bool {
			append(&(^Heard)(data).got, ..message)
			return false
		}
		call.on_end = proc(data: rawptr, _: ^zc.Call) {(^Heard)(data).ended = true}
		call.on_fault = proc(data: rawptr, _: ^zc.Call, f: zc.Fault) {(^Heard)(data).fault = f}
		zc.call_finish(call)
	}
	for !h.ended && h.fault == nil {
		if !waiting(&x, "the pipe's call is answered") {
			break
		}
	}
	testing.expect(t, h.ended && string(h.got[:]) == "CALLED", string(h.got[:]))

	opens := wire.opens
	wire_cut(wire)
	testing.expect(t, !a.ready, "a pipe its embedder lost is not ready")
	offline: Flag
	insert(&x, a, 1, Message, "chat", 2, {{"author", "while lost"}})
	zc.on_flushed(a, flag, &offline)
	for !(offline.told && a.ready) {
		if !waiting(&x, "the pipe is opened again, and what was written while lost arrives") {
			break
		}
	}
	testing.expect(t, offline.out.ok, offline.out.why)
	testing.expect(t, wire.opens > opens, "the client asks its embedder to open the pipe again")
	for !(len(there.state.rows) == 2) {
		if !waiting(&x, "and is seen there") {
			break
		}
	}
	answer, f, ok = zc.request(b, zc.me(a).id, 1, "shout", transmute([]byte)string("again"), WAIT_MOST)
	testing.expect(t, ok && string(answer) == "AGAIN", fmt.tprintf("served again after the pipe was lost: %s %v", answer, f))
	delete(answer)
	_ = id

	zc.ask_stop(asking)
	zc.window_stop(win)
	shut_flushed(&x, a)
	testing.expectf(t, wire.pending == 0, "a client let go of leaves none of its timers set: %d are", wire.pending)
	testing.expect(t, wire.inproc == nil && wire.opening == nil, "and closes its pipe")
	shut(&x, b)
	testing.expect(t, !x.failed)
}

@(test)
a_pipe_is_refused_what_it_cannot_do :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	none := zc.open_pipe({}, ALL)
	testing.expect(t, none.done && strings.contains(none.abandoned, "transport"), none.abandoned)
	zc.destroy(none)
	wire := new(Wire)
	defer free(wire)
	half := transport(wire, true)
	half.cancel = nil
	odd := zc.open_pipe(half, ALL)
	testing.expect(t, odd.done && wire.opens == 0, odd.abandoned)
	zc.destroy(odd)
}
