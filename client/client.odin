package client

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:time"
import "../zsp"

@(private)
Held :: struct {
	kind:   u8,
	stamp:  [16]byte,
	author: ^Device,
	len:    int,
}

@(private)
Slot_Held :: struct {
	slot: u8,
	one:  ^Held,
	more: [dynamic]^Held,
}

@(private)
Text_Slot :: struct {
	slot:    u8,
	text:    ^zsp.Text,
	held:    int,
	live_at: time.Tick,
	dirty:   bool,
	expiring: bool,
}

@(private)
View_Of :: struct {
	table: rawptr,
	order: u64,
	row:   ^Row,
}

@(private)
Stored :: struct {
	id:      Id,
	pages:   int,
	version: u64,
	dead:    bool,
	slots:   [dynamic]Slot_Held,
	texts:   [dynamic]Text_Slot,
	views:   [dynamic]View_Of,
	editors: int,
	asking:  ^Asked,
	awaited: [dynamic]^Editor,
}

@(private)
Said :: map[Id][dynamic][16]byte

@(private)
Pending :: struct {
	seq:   u64,
	scope: u32,
	body:  []byte,
	rows:  [dynamic]Id,
	cells: int,
	texts: [dynamic][17]byte,
	done:  proc(data: rawptr, outcome: Outcome),
	data:  rawptr,
}

@(private)
Barrier :: struct {
	seq:    u64,
	failed: string,
	notify: proc(data: rawptr, outcome: Outcome),
	data:   rawptr,
}

@(private)
Timer :: struct {
	c:     ^Client,
	op:    rawptr,
	fire:  proc(c: ^Client, data: rawptr),
	data:  rawptr,
	owner: ^^Timer,
	owned: bool,
}

@(private)
Listener :: struct {
	event: Event,
	f:     proc(data: rawptr, c: ^Client),
	data:  rawptr,
	on:    bool,
}

@(private)
Deferred :: struct {
	f:    proc(data: rawptr, outcome: Outcome),
	data: rawptr,
	out:  Outcome,
}

Client :: struct {
	using link:    Link,
	address:       string,
	credential:    []byte,
	on_device:     bool,
	transport:     Transport,
	piped:         bool,
	pipe:          Pipe_State,
	pipe_hello:    []byte,
	loop_held:     bool,
	epoch:         u64,
	ready:         bool,
	closed:        bool,
	done:          bool,
	failures:      int,
	faulted:       bool,
	error:         u8,
	input:         [dynamic]byte,
	clock_ms:      u64,
	clock_n:       u64,
	heard:         [16]byte,
	scopes:        map[u32]Scope_Rights,
	authors:       map[u64]^Device,
	known:         [dynamic]^Device,
	devices:       [dynamic]^Device,
	rows:          map[Id]^Stored,
	taken_back:    map[Id]bool,
	windows:       [dynamic]^Window,
	pages:         map[u64]^Page,
	next_page:     u64,
	asked:         map[u64]^Asked,
	next_ask:      u64,
	loose:         [dynamic]Id,
	seq:           u64,
	resync:        map[u32]bool,
	framed:        u64,
	handed:        u64,
	pending:       [dynamic]^Pending,
	unacked:       map[Id]int,
	barriers:      [dynamic]Barrier,
	owed:          string,
	never:         string,
	abandoned:     string,
	abandon_counted: bool,
	given_up:      [dynamic]^Pending,
	refused_texts: map[[17]byte]string,
	closing_waiters: [dynamic]Barrier,
	close_result:  Maybe(Outcome),
	out:           [dynamic]byte,
	flushing:      bool,
	flush_op:      rawptr,
	deferred:      [dynamic]Deferred,
	listeners:     [dynamic]^Listener,
	tells:         [Event]u64,
	calls:         map[u64]^Call,
	answers:       map[u64]^Call,
	faults:        [dynamic]^Call,
	ended:         [dynamic]^Call,
	next_call:     u64,
	handlers:      [dynamic]^Serving,
	typing:        [dynamic]^Stored,
	tags:          map[u32]Tags,
	timers:        [dynamic]^Timer,
	dial_timer:    ^Timer,
	editors_early: int,
	early_done:    bool,
	why:           [dynamic]string,
	retired:       [dynamic]^Row,
	retired_states: [dynamic]rawptr,
	handing:       int,
	turner:        proc(data: rawptr, most: time.Duration) -> bool,
	turner_data:   rawptr,
	gone:          bool,
	destroy_asked: bool,
	destroyed:     bool,
}

@(private)
Scope_Rights :: struct {
	rights: u8,
	key:    [32]byte,
}

@(private)
Tags :: struct {
	key:   [32]byte,
	lists: map[string][16]byte,
}

Transport :: struct {
	data:     rawptr,
	open:     proc(data: rawptr, c: ^Client),
	send:     proc(data: rawptr, bytes: []byte),
	close:    proc(data: rawptr),
	after:    proc(data: rawptr, wait: time.Duration, fire: proc(timer: rawptr), timer: rawptr) -> rawptr,
	cancel:   proc(data: rawptr, handle: rawptr),
	now:      proc(data: rawptr) -> time.Time,
	released: proc(data: rawptr),
}

@(private)
Pipe_State :: enum u8 {
	Idle,
	Opening,
	Open,
}

CANNOT_WAIT :: "not waited for: nothing turns this client's loop but its embedder, so it waits for nothing; ask with an observer, or give it turn_with"

open_pipe :: proc(transport: Transport, credential: string, local := false) -> ^Client {
	c := new(Client)
	c.transport = transport
	c.piped = true
	c.credential = transmute([]byte)strings.clone(credential)
	c.on_device = local
	why: string
	if transport.open == nil || transport.send == nil || transport.close == nil {
		why = "a pipe is opened, sent to and closed by its embedder: its transport says not how"
	} else if (transport.after == nil) != (transport.cancel == nil) {
		why = "a transport's timers are set and cancelled both, or neither"
	} else if transport.after == nil {
		why = link_hold_loop(c)
	}
	if why != "" {
		c.transport = {data = transport.data, released = transport.released}
		c.gone = true
		abandon(c, why, false)
		close(c)
		return c
	}
	dial(c)
	return c
}

pipe_opened :: proc(c: ^Client) {
	if c.pipe != .Opening {
		return
	}
	c.pipe = .Open
	hello := c.pipe_hello
	c.pipe_hello = nil
	c.transport.send(c.transport.data, hello)
	delete(hello)
	later(c)
}

pipe_received :: proc(c: ^Client, bytes: []byte) {
	if c.pipe != .Open {
		return
	}
	receive(c, bytes)
}

pipe_lost :: proc(c: ^Client) {
	if c.pipe == .Idle {
		return
	}
	pipe_idle(c)
	lost(c)
}

@(private)
pipe_idle :: proc(c: ^Client) {
	c.pipe = .Idle
	delete(c.pipe_hello)
	c.pipe_hello = nil
}

@(private)
pipe_hang_up :: proc(c: ^Client) -> bool {
	if c.pipe == .Idle {
		return false
	}
	pipe_idle(c)
	c.transport.close(c.transport.data)
	return true
}

@(private)
pipe_dial :: proc(c: ^Client, hello: []byte) {
	c.pipe = .Opening
	c.pipe_hello = make([]byte, len(hello))
	copy(c.pipe_hello, hello)
	c.transport.open(c.transport.data, c)
}

can_wait :: proc(c: ^Client) -> bool {
	return c.turner != nil || !c.piped || c.loop_held
}

local_space_beside :: proc(c: ^Client) -> ^Client {
	if c.piped {
		l := new(Client)
		l.gone = true
		l.on_device = true
		abandon(l, "a pipe carries one session: open the local space beside it with open_pipe, local = true", false)
		close(l)
		return l
	}
	return link_local_space(c)
}

@(private)
after_fire :: proc(c: ^Client, wait: time.Duration, fire: proc(x: rawptr), x: rawptr) -> rawptr {
	if c.transport.after != nil {
		return c.transport.after(c.transport.data, wait, fire, x)
	}
	return link_after(wait, fire, x)
}

@(private)
after_cancel :: proc(c: ^Client, handle: rawptr) {
	if handle == nil {
		return
	}
	if c.transport.cancel != nil {
		c.transport.cancel(c.transport.data, handle)
		return
	}
	link_cancel(handle)
}

@(private)
tick_now :: proc(c: ^Client) -> time.Tick {
	if c.transport.now != nil {
		return {_nsec = time.to_unix_nanoseconds(c.transport.now(c.transport.data))}
	}
	return link_tick()
}

@(private)
tick_since :: proc(c: ^Client, start: time.Tick) -> time.Duration {
	return time.tick_diff(start, tick_now(c))
}

@(private)
now_ms :: proc(c: ^Client) -> u64 {
	wall := c.transport.now(c.transport.data) if c.transport.now != nil else link_wall()
	return u64(time.time_to_unix_nano(wall) / 1_000_000)
}

may :: proc(c: ^Client, scope: u32, what: enum {
		Read,
		Write,
		Call,
	}) -> bool {
	s, ok := c.scopes[scope]
	bit: u8 = 1 if what == .Read else 2 if what == .Write else 4
	return ok && s.rights & bit != 0
}

me :: proc(c: ^Client) -> ^Device {
	return c.authors[0] if 0 in c.authors else nil
}

on :: proc(c: ^Client, event: Event, f: proc(data: rawptr, c: ^Client), data: rawptr = nil) -> ^Listener {
	l := new(Listener)
	l^ = {event, f, data, true}
	append(&c.listeners, l)
	if event == .Status || event == .Devices || (event == .Self && me(c) != nil) {
		hand_listener(c, l)
	}
	return l
}

stop_listening :: proc(c: ^Client, l: ^Listener) {
	l.on = false
	for x, i in c.listeners {
		if x == l {
			ordered_remove(&c.listeners, i)
			free(l)
			return
		}
	}
}

@(private, thread_local)
turning: bool

turn :: proc(c: ^Client, most: time.Duration = 0) -> bool {
	if c.gone {
		if c.flushing && !turning && !link_turning() {
			turning = true
			defer turning = false
			flush(c)
			if c.destroy_asked {
				destroy(c)
			}
		}
		return false
	}
	if turning || link_turning() {
		return false
	}
	turning = true
	defer turning = false
	if c.turner != nil {
		return c.turner(c.turner_data, most)
	}
	return link_turn(c, most)
}

@(private)
may_wait :: proc(c: ^Client) -> bool {
	return c.handing == 0 && !turning && !link_turning() && !link_busy_turning(c) && can_wait(c)
}

turn_with :: proc(c: ^Client, f: proc(data: rawptr, most: time.Duration) -> bool, data: rawptr) {
	c.turner, c.turner_data = f, data
}

drop_pipe :: proc(c: ^Client) {
	hang_up(c)
}

wait_until :: proc(c: ^Client, done: proc(data: rawptr) -> bool, data: rawptr, timeout: time.Duration) -> bool {
	if !may_wait(c) {
		return done(data)
	}
	start := tick_now(c)
	for !done(data) {
		left := timeout - tick_since(c, start)
		if left <= 0 {
			return false
		}
		if !turn(c, min(left, 50 * time.Millisecond)) {
			return done(data)
		}
	}
	return true
}

wait_ready :: proc(c: ^Client, timeout: time.Duration) -> bool {
	return wait_until(c, proc(data: rawptr) -> bool {
		c := (^Client)(data)
		return c.ready || c.done
	}, c, timeout) && c.ready
}

@(private)
keep :: proc(c: ^Client, s: string) -> string {
	for x in c.why {
		if x == s {
			return x
		}
	}
	k := strings.clone(s)
	append(&c.why, k)
	return k
}

@(private)
uncertain_of :: proc(c: ^Client, why: string) -> string {
	return keep(c, fmt.tprintf("%s%s, after this was said and before the node acknowledged it: it may or may not be durable", UNCERTAIN, why))
}

@(private)
worse :: proc(was, why: string) -> string {
	return why if was == "" || (uncertain(why) && !uncertain(was)) else was
}

@(private)
after :: proc(c: ^Client, d: time.Duration, fire: proc(c: ^Client, data: rawptr), data: rawptr = nil, owner: ^^Timer = nil, owned := false) -> ^Timer {
	if c.done || c.gone || (c.closed && len(c.pending) == 0) {
		if owned {
			free(data)
		}
		return nil
	}
	t := new(Timer)
	t^ = {c = c, fire = fire, data = data, owner = owner, owned = owned}
	append(&c.timers, t)
	if owner != nil {
		owner^ = t
	}
	t.op = after_fire(c, d, proc(x: rawptr) {
		t := (^Timer)(x)
		c := t.c
		timer_forget(c, t)
		if t.owner != nil && t.owner^ == t {
			t.owner^ = nil
		}
		fire, data := t.fire, t.data
		free(t)
		fire(c, data)
	}, t)
	return t
}

@(private)
timer_forget :: proc(c: ^Client, t: ^Timer) {
	for x, i in c.timers {
		if x == t {
			unordered_remove(&c.timers, i)
			return
		}
	}
}

@(private)
cancel :: proc(c: ^Client, t: ^Timer) {
	if t == nil {
		return
	}
	timer_forget(c, t)
	after_cancel(c, t.op)
	if t.owner != nil && t.owner^ == t {
		t.owner^ = nil
	}
	if t.owned {
		free(t.data)
	}
	free(t)
}

@(private)
dial :: proc(c: ^Client) {
	if c.done || c.gone || c.pipe != .Idle || link_dialed(c) || c.abandoned != "" || (c.closed && len(c.pending) == 0) {
		return
	}
	c.epoch += 1
	clear(&c.input)
	clear(&c.out)
	c.framed = 0
	c.faulted = false
	hello := make([dynamic]byte, context.temp_allocator)
	append(&hello, HELLO)
	append(&hello, 1, 36 if c.on_device else 4)
	append(&hello, ..make([]byte, 32, context.temp_allocator))
	zsp.write_varint(&hello, 0)
	zsp.write_bytes(&hello, c.credential)
	framed := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&framed, u64(len(hello)))
	append(&framed, ..hello[:])
	if c.piped {
		pipe_dial(c, framed[:])
		return
	}
	link_dial(c, framed[:])
}

@(private)
lost :: proc(c: ^Client) {
	well := c.ready && !c.faulted
	c.ready = false
	clear(&c.authors)
	for _, call in c.calls {
		call_lose(c, call)
	}
	clear(&c.calls)
	for _, call in c.answers {
		call_lose(c, call)
	}
	clear(&c.answers)
	for w in c.windows {
		for p in w.pages {
			p.settled = false
		}
		touch(c, w)
	}
	for _, a in c.asked {
		if a.stopped {
			unasked(c, a)
		} else if a.status == .Ready {
			a.status = .Stale
			touch_answer(c, a)
		}
	}
	sweep(c)
	if (!c.closed || len(c.pending) > 0) && (c.piped || link_redials(c)) {
		if well {
			c.failures = 0
		}
		wait := min(100 * time.Millisecond * time.Duration(1 << uint(min(c.failures, 7))), 10 * time.Second)
		c.failures += 1
		cancel(c, c.dial_timer)
		after(c, wait, proc(c: ^Client, _: rawptr) {
			dial(c)
		}, owner = &c.dial_timer)
	}
	tell(c, .Status)
}

@(private)
hang_up :: proc(c: ^Client) {
	if pipe_hang_up(c) || link_hang_up(c) {
		lost(c)
	}
}

@(private)
connected :: proc(c: ^Client) -> bool {
	return c.pipe == .Open || link_connected(c)
}

@(private)
frame :: proc(c: ^Client, kind: u8, body: []byte) {
	zsp.write_varint(&c.out, u64(len(body) + 1))
	append(&c.out, kind)
	append(&c.out, ..body)
	later(c)
}

@(private)
later :: proc(c: ^Client) {
	if c.flushing || c.destroyed {
		return
	}
	c.flushing = true
	if c.gone && c.transport.after == nil {
		return
	}
	c.flush_op = after_fire(c, 0, proc(x: rawptr) {
		c := (^Client)(x)
		c.flush_op = nil
		flush(c)
		if c.destroy_asked {
			destroy(c)
		}
	}, c)
}

@(private)
flush :: proc(c: ^Client) {
	c.flushing = false
	if c.destroyed || c.destroy_asked {
		return
	}
	typing := c.typing
	c.typing = {}
	for row in typing {
		send_live(c, row)
	}
	delete(typing)
	if len(c.resync) > 0 {
		resynced(c)
	}
	if c.abandoned != "" {
		clear(&c.out)
	}
	if len(c.out) > 0 && connected(c) {
		c.handed = max(c.handed, c.framed)
		out := c.out
		c.out = {}
		for at := 0; at < len(out); at += MESSAGE_MOST {
			if !connected(c) {
				break
			}
			piece := out[at:][:min(MESSAGE_MOST, len(out) - at)]
			if c.pipe == .Open {
				c.transport.send(c.transport.data, piece)
			} else {
				link_send(c, piece)
			}
		}
		delete(out)
	}
	c.handing += 1
	defer c.handing -= 1
	for i := 0; i < len(c.windows); i += 1 {
		w := c.windows[i]
		if w.changed {
			publish(c, w)
		}
	}
	for _, a in c.asked {
		if a.changed && !a.stopped && a.observer != nil {
			a.changed = false
			a.observer(a.data, answer_of(c, a))
		}
	}
	for len(c.deferred) > 0 {
		d := c.deferred[0]
		ordered_remove(&c.deferred, 0)
		d.f(d.data, d.out)
	}
	for len(c.faults) > 0 {
		call := pop(&c.faults)
		call_fault(c, call)
	}
	quiet := true
	for w in c.windows {
		quiet &&= !w.changed
	}
	for _, a in c.asked {
		quiet &&= !a.changed || a.stopped
	}
	if quiet {
		for row in c.retired {
			free(row)
		}
		clear(&c.retired)
		for s in c.retired_states {
			free(s)
		}
		clear(&c.retired_states)
	}
	for call in c.ended {
		call_free(call)
	}
	clear(&c.ended)
}

@(private)
defer_outcome :: proc(c: ^Client, f: proc(data: rawptr, outcome: Outcome), data: rawptr, out: Outcome) {
	if f == nil {
		return
	}
	append(&c.deferred, Deferred{f, data, out})
	later(c)
}

@(private)
receive :: proc(c: ^Client, bytes: []byte) {
	s := bytes
	held := len(c.input) > 0
	if held {
		append(&c.input, ..bytes)
		s = c.input[:]
	}
	epoch := c.epoch
	at := 0
	for at < len(s) {
		r := zsp.Reader{buf = s[at:]}
		n := zsp.read_varint(&r)
		if r.bad {
			if len(s) - at >= 10 {
				fault(c)
				return
			}
			break
		}
		if n == 0 || n > MAX_FRAME {
			fault(c)
			return
		}
		if int(n) > len(r.buf) - r.pos {
			break
		}
		body := r.buf[r.pos:][:n]
		at += r.pos + int(n)
		if !handle(c, body[0], body[1:]) {
			fault(c)
			return
		}
		if c.epoch != epoch || !connected(c) {
			return
		}
	}
	rest := s[at:]
	if held {
		copy(c.input[:], rest)
		resize(&c.input, len(rest))
	} else {
		append(&c.input, ..rest)
	}
	if len(c.input) == 0 && cap(c.input) > 64 << 10 {
		shrink(&c.input)
	}
	later(c)
}

@(private)
fault :: proc(c: ^Client) {
	clear(&c.input)
	c.faulted = true
	hang_up(c)
}

@(private)
handle :: proc(c: ^Client, kind: u8, body: []byte) -> bool {
	r := zsp.Reader{buf = body}
	switch kind {
	case HELLO:
		_ = zsp.read_u8(&r)
		flags := zsp.read_u8(&r)
		if (flags & 32 != 0) != c.on_device {
			c.faulted = true
			abandon(c, "the node has no local space" if c.on_device else "the node bound this client to its local space", false)
			close(c)
			hang_up(c)
		}
		return !r.bad
	}
	if c.closed && kind != ACK && kind != ROSTER && kind != ERROR && kind != FLOW && kind != CALL {
		return true
	}
	switch kind {
	case CELLS:
		return on_cells(c, &r)
	case LIVE:
		on_live(c, &r)
	case SYNCED:
		on_synced(c, &r)
	case ANSWER:
		return on_answer(c, &r)
	case ACK:
		on_ack(c, &r)
	case FLOW:
		on_flow(c, &r)
	case CALL:
		on_call(c, &r)
	case AUTHOR:
		number := zsp.read_varint(&r)
		id: Device_Id
		copy(id[:], zsp.read_take(&r, 32))
		subject := zsp.read_bytes(&r)
		if r.bad {
			return false
		}
		who := device_of(c, id, string(subject))
		was := c.authors[number] if number in c.authors else nil
		c.authors[number] = who
		if number == 0 && was != who {
			tell(c, .Self)
		}
	case ROSTER:
		return on_scopes(c, &r)
	case PRESENCE:
		clear(&c.devices)
		for r.pos < len(r.buf) && !r.bad {
			id: Device_Id
			copy(id[:], zsp.read_take(&r, 32))
			subject := zsp.read_bytes(&r)
			if !r.bad {
				append(&c.devices, device_of(c, id, string(subject)))
			}
		}
		tell(c, .Devices)
	case ERROR:
		code := zsp.read_u8(&r)
		c.faulted = true
		c.error = code
		tell(c, .Error)
		if code == 2 || code == 3 {
			abandon(c, "the node refused this client" if code == 2 else "the node speaks another version", false)
			close(c)
		}
	}
	return !r.bad
}

@(private)
device_of :: proc(c: ^Client, id: Device_Id, subject: string) -> ^Device {
	for d in c.known {
		if d.id == id && d.subject == subject {
			return d
		}
	}
	d := new(Device)
	d.id, d.subject = id, strings.clone(subject)
	append(&c.known, d)
	return d
}

@(private)
on_scopes :: proc(c: ^Client, r: ^zsp.Reader) -> bool {
	stamp: [16]byte
	copy(stamp[:8], zsp.read_take(r, 8))
	heard(c, stamp)
	clear(&c.scopes)
	for _, a in c.asked {
		said_all(c, a)
	}
	for r.pos < len(r.buf) && !r.bad {
		scope := zsp.read_varint(r)
		rights := zsp.read_u8(r)
		s := Scope_Rights{rights = rights}
		copy(s.key[:], zsp.read_take(r, 32))
		if !r.bad {
			c.scopes[u32(scope)] = s
		}
	}
	if r.bad {
		return false
	}
	if c.ready {
		refuse_unwritable(c)
		if c.closed {
			return true
		}
		for w in c.windows {
			if w.denied && u32(w.scope) in c.scopes {
				for p in w.pages {
					watch(c, p)
				}
				if len(w.pages) == 0 {
					window_open(c, w)
				}
				w.denied = false
				touch(c, w)
			}
		}
		for _, a in c.asked {
			if a.status == .Denied && !a.stopped {
				ask_send(c, a, again = true)
			}
		}
		tell(c, .Status)
		return true
	}
	c.ready = true
	if !c.closed {
		for s in c.handlers {
			serve_send(c, s, true)
		}
	}
	for i := 0; i < len(c.pending); {
		p := c.pending[i]
		if !may(c, p.scope, .Write) {
			lose(c, p, NO_LONGER_WRITES)
			continue
		}
		w := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&w, p.seq)
		append(&w, ..p.body)
		frame(c, CELLS, w[:])
		c.framed = p.seq
		i += 1
	}
	if c.closed {
		return true
	}
	clear(&c.resync)
	for w in c.windows {
		if len(w.pages) == 0 {
			window_open(c, w)
		} else {
			for p in w.pages {
				watch(c, p)
			}
		}
	}
	for _, a in c.asked {
		ask_send(c, a, again = true)
	}
	tell(c, .Status)
	return true
}

@(private)
tell :: proc(c: ^Client, event: Event) {
	c.tells[event] += 1
	told := c.tells[event]
	for i := 0; i < len(c.listeners); i += 1 {
		l := c.listeners[i]
		if c.tells[event] != told {
			return
		}
		if l.event == event && l.on {
			hand_listener(c, l)
		}
	}
}

@(private)
hand_listener :: proc(c: ^Client, l: ^Listener) {
	c.handing += 1
	l.f(l.data, c)
	c.handing -= 1
}

@(private)
heard :: proc(c: ^Client, stamp: [16]byte) {
	stamp := stamp
	if string(stamp[:]) <= string(c.heard[:]) {
		return
	}
	c.heard = stamp
	ms := zsp.get_u64(stamp[:]) >> 16
	n := zsp.get_u64(stamp[:]) & 0xffff
	if ms > c.clock_ms || (ms == c.clock_ms && n > c.clock_n) {
		c.clock_ms, c.clock_n = ms, n
	}
}

@(private)
stamp :: proc(c: ^Client, now: u64 = 0) -> (s: [16]byte) {
	ms := now if now != 0 else now_ms(c)
	if ms > c.clock_ms {
		c.clock_ms, c.clock_n = ms, 0
	} else if c.clock_n < 65535 {
		c.clock_n += 1
	} else {
		c.clock_ms += 1
		c.clock_n = 0
	}
	zsp.put_u64(s[:], c.clock_ms << 16 | c.clock_n)
	crypto.rand_bytes(s[8:])
	return
}

@(private)
random_u64 :: proc() -> u64 {
	b: [8]byte
	for {
		crypto.rand_bytes(b[:])
		if v := zsp.get_u64(b[:]); v != 0 {
			return v
		}
	}
}

close :: proc(c: ^Client) {
	if c.closed {
		return
	}
	c.closed = true
	close_after(c)
	if c.editors_early > 0 {
		c.early_done = true
		return
	}
	close_deliver(c)
}

@(private)
close_after :: proc(c: ^Client) {
	for len(c.timers) > 0 {
		cancel(c, c.timers[0])
	}
	c.dial_timer = nil
	asked := make([dynamic]u64, 0, len(c.asked), context.temp_allocator)
	for id in c.asked {
		append(&asked, id)
	}
	for id in asked {
		if a, still := c.asked[id]; still {
			fetched(c, a)
		}
	}
}

@(private)
close_deliver :: proc(c: ^Client) {
	seal_all(c)
	if c.abandoned != "" {
		clear(&c.out)
		why := abandon(c, c.abandoned, c.abandon_counted)
		hang_up(c)
		settle_close(c, false, c.never if !c.abandon_counted && uncertain(c.never) else why)
		return
	}
	flush(c)
	if len(c.pending) == 0 {
		hang_up(c)
		c.owed = ""
		settle_close(c, c.never == "", c.never)
		return
	}
	barrier(c, proc(data: rawptr, out: Outcome) {
		c := (^Client)(data)
		cancel(c, c.dial_timer)
		c.dial_timer = nil
		hang_up(c)
		if out.ok && c.never != "" {
			settle_close(c, false, c.never)
		} else {
			settle_close(c, out.ok, out.why)
		}
	}, c)
	if !connected(c) && c.dial_timer == nil {
		dial(c)
	}
}

@(private)
settle_close :: proc(c: ^Client, ok: bool, why: string) {
	if c.close_result != nil {
		return
	}
	c.done = true
	c.close_result = Outcome{ok, why}
	for len(c.timers) > 0 {
		cancel(c, c.timers[0])
	}
	c.dial_timer = nil
	for b in c.closing_waiters {
		defer_outcome(c, b.notify, b.data, {ok, why})
	}
	clear(&c.closing_waiters)
	tell(c, .Status)
}

flushed :: proc(c: ^Client, timeout: time.Duration) -> (ok: bool, why: string) {
	if !may_wait(c) {
		if out, over := c.close_result.?; over {
			return out.ok, out.why
		}
		if !can_wait(c) {
			return false, CANNOT_WAIT
		}
		return false, "not waited for, within what is told: nothing is given up"
	}
	W :: struct {
		told: bool,
		out:  Outcome,
	}
	w := new(W)
	defer free(w)
	up_to := c.seq
	on_flushed(c, proc(data: rawptr, out: Outcome) {
		w := (^W)(data)
		w.told, w.out = true, out
	}, w)
	if wait_until(c, proc(data: rawptr) -> bool {return (^W)(data).told}, w, timeout) {
		return w.out.ok, w.out.why
	}
	for &b in c.barriers {
		if b.data == w {
			b.notify = proc(_: rawptr, _: Outcome) {}
		}
	}
	for &b in c.closing_waiters {
		if b.data == w {
			b.notify = proc(_: rawptr, _: Outcome) {}
		}
	}
	for &d in c.deferred {
		if d.data == w {
			d.f = proc(_: rawptr, _: Outcome) {}
		}
	}
	if c.closed {
		why = abandon(c, "", true)
		if uncertain(c.never) {
			why = c.never
		}
		settle_close(c, false, why)
		return false, why
	}
	return false, undelivered_said(c, false, up_to)
}

on_flushed :: proc(c: ^Client, notify: proc(data: rawptr, out: Outcome), data: rawptr) {
	if c.closed {
		if out, over := c.close_result.?; over {
			defer_outcome(c, notify, data, out)
		} else {
			append(&c.closing_waiters, Barrier{notify = notify, data = data})
		}
		return
	}
	barrier(c, notify, data)
}

destroy :: proc(c: ^Client) {
	if c.destroyed {
		return
	}
	if c.handing > 0 {
		c.destroy_asked = true
		later(c)
		return
	}
	if !c.done {
		give_up(c, "the client was let go of")
		c.done = true
	}
	pipe_hang_up(c)
	link_let_go(c)
	for len(c.timers) > 0 {
		cancel(c, c.timers[0])
	}
	after_cancel(c, c.flush_op)
	c.flush_op = nil
	c.destroyed = true
	free_client(c)
}

@(private)
free_client :: proc(c: ^Client) {
	for _, row in c.rows {
		row_free(c, row)
	}
	delete(c.rows)
	for w in c.windows {
		window_free(c, w)
	}
	delete(c.windows)
	for _, p in c.pages {
		page_free(p)
	}
	delete(c.pages)
	for _, a in c.asked {
		asked_free(c, a)
	}
	delete(c.asked)
	for p in c.pending {
		pending_free(p)
	}
	delete(c.pending)
	for p in c.given_up {
		pending_free(p)
	}
	delete(c.given_up)
	for _, call in c.calls {
		call_free(call)
	}
	for _, call in c.answers {
		call_free(call)
	}
	for call in c.ended {
		call_free(call)
	}
	delete(c.calls)
	delete(c.answers)
	delete(c.ended)
	delete(c.faults)
	for s in c.handlers {
		delete(s.method)
		free(s)
	}
	delete(c.handlers)
	for l in c.listeners {
		free(l)
	}
	delete(c.listeners)
	for d in c.known {
		delete(d.subject)
		free(d)
	}
	delete(c.known)
	delete(c.devices)
	delete(c.authors)
	delete(c.scopes)
	for _, t in c.tags {
		for name in t.lists {
			delete(name)
		}
		delete(t.lists)
	}
	delete(c.tags)
	for s in c.why {
		delete(s)
	}
	delete(c.why)
	for row in c.retired {
		free(row)
	}
	delete(c.retired)
	for s in c.retired_states {
		free(s)
	}
	delete(c.retired_states)
	delete(c.input)
	delete(c.out)
	delete(c.deferred)
	delete(c.barriers)
	delete(c.closing_waiters)
	delete(c.unacked)
	delete(c.resync)
	delete(c.loose)
	delete(c.taken_back)
	delete(c.refused_texts)
	delete(c.typing)
	delete(c.timers)
	delete(c.pipe_hello)
	loop_held := c.loop_held
	released, data := c.transport.released, c.transport.data
	delete(c.credential)
	delete(c.address)
	free(c)
	if loop_held {
		link_release_loop()
	}
	if released != nil {
		released(data)
	}
}
