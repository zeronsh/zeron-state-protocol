package client

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:time"
import hp "../host"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

// A cell as it is held: its kind, stamp, whose it is where that is known, and its body, in one allocation.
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
	one:  ^Held, // what almost every slot holds,
	more: [dynamic]^Held, // or, of a text's pieces, several
}

@(private)
Text_Slot :: struct {
	slot:    u8,
	text:    ^zsp.Text, // made from the slot's cells when first wanted
	held:    int, // editors open
	live_at: time.Tick, // live text last heard: zero if none is unconfirmed
	dirty:   bool, // live text to send
	expiring: bool,
}

@(private)
View_Of :: struct {
	table: rawptr,
	order: u64,
	row:   ^Row,
}

// A row as it is held.
@(private)
Stored :: struct {
	id:      Id,
	pages:   int, // windows and answers that hold it
	version: u64,
	dead:    bool,
	slots:   [dynamic]Slot_Held,
	texts:   [dynamic]Text_Slot,
	views:   [dynamic]View_Of,
	editors: int, // open on it, in all
	asking:  ^Asked, // kept for its editors while nothing else shows it
	awaited: [dynamic]^Editor, // editors waiting for it to be here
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
	texts: [dynamic][17]byte, // editors' texts sealed in it, by row and slot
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
	op:    ^nbio.Operation,
	fire:  proc(c: ^Client, data: rawptr),
	data:  rawptr,
	owner: ^^Timer, // what holds it: told it is gone, fired or cancelled
	owned: bool, // data is the timer's, let go of should it be cancelled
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
	// What it speaks to: a host in this process, or a node over a WebSocket.
	host:          ^hp.Host,
	address:       string, // host:port, of a WebSocket's node
	credential:    []byte,
	on_device:     bool, // of the device's local space
	ws:            ^Ws,
	pipe:          ^hp.Inproc,
	epoch:         u64, // of the latest pipe
	// What it knows.
	ready:         bool, // the node has said what it may do
	closed:        bool, // close() was called: it delivers what it wrote, and writes nothing more
	done:          bool, // and that is over
	failures:      int, // pipes in a row that never came up
	faulted:       bool, // this pipe has
	error:         u8, // the last the node said
	input:         [dynamic]byte, // of a frame not yet whole
	clock_ms:      u64,
	clock_n:       u64,
	heard:         [16]byte,
	scopes:        map[u32]Scope_Rights,
	authors:       map[u64]^Device, // by what this pipe calls them: 0 is this client
	known:         [dynamic]^Device, // every device and name it has heard, as rows hold them
	devices:       [dynamic]^Device, // reachable, this one first
	rows:          map[Id]^Stored,
	taken_back:    map[Id]bool,
	windows:       [dynamic]^Window,
	pages:         map[u64]^Page,
	next_page:     u64,
	asked:         map[u64]^Asked,
	next_ask:      u64,
	loose:         [dynamic]Id, // rows sent for an answer still to come
	seq:           u64,
	resync:        map[u32]bool,
	framed:        u64,
	handed:        u64,
	pending:       [dynamic]^Pending,
	unacked:       map[Id]int,
	barriers:      [dynamic]Barrier,
	owed:          string, // something written never will be, with nobody waiting to be told: the next to wait is
	never:         string, // anything it wrote that never will be delivered
	abandoned:     string, // given up on, or refused for good: nothing more is delivered nor dialled for
	abandon_counted: bool,
	given_up:      [dynamic]^Pending,
	refused_texts: map[[17]byte]string,
	closing_waiters: [dynamic]Barrier, // waiting for close to be over
	close_result:  Maybe(Outcome),
	out:           [dynamic]byte, // frames yet to go
	flushing:      bool,
	flush_op:      ^nbio.Operation,
	deferred:      [dynamic]Deferred,
	listeners:     [dynamic]^Listener,
	tells:         [Event]u64,
	calls:         map[u64]^Call, // ours
	answers:       map[u64]^Call, // of others
	faults:        [dynamic]^Call, // to be told of their end
	ended:         [dynamic]^Call, // over: let go of at the end of the turn
	next_call:     u64,
	handlers:      [dynamic]^Serving,
	typing:        [dynamic]^Stored, // rows with live text to send
	tags:          map[u32]Tags,
	timers:        [dynamic]^Timer,
	dial_timer:    ^Timer,
	editors_early: int, // editors whose rows were not here, with what they typed waiting for them
	early_done:    bool, // and close waits for them
	why:           [dynamic]string, // what was said of writes, kept until the client is let go of
	retired:       [dynamic]^Row, // views of rows that changed, let go of once nobody is told them any more
	retired_states: [dynamic]rawptr,
	handing:       int, // within what the client tells: nothing may wait
	turner:        proc(data: rawptr, most: time.Duration) -> bool,
	turner_data:   rawptr,
	gone:          bool, // its host was let go of, and its loop with it: what is still to be told is told as it is next turned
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

// ---------------------------------------------------------------- opening

// A client of a host in this process, speaking to it as any local client of its does, through its in-memory pipe: what
// it may do is what the host's authenticator says `credential` may. With `local`, of the device's local space (see
// `local_space`). Call on the host's thread, once host_init has made its loop: the client is turned by the host's loop.
open_in_process :: proc(h: ^hp.Host, credential: string, local := false) -> ^Client {
	c := new(Client)
	c.host = h
	c.credential = transmute([]byte)strings.clone(credential)
	c.on_device = local
	dial(c)
	return c
}

// A client of a node over a WebSocket, as the other clients are: `address` is host:port, as zspd's address file says,
// and `token` its token file's. It turns this thread's event loop, made if there is none (see `turn`). With `local`, of
// the device's local space.
open_websocket :: proc(address: string, token: string, local := false) -> ^Client {
	c := new(Client)
	c.address = strings.clone(address)
	c.credential = transmute([]byte)strings.clone(token)
	c.on_device = local
	if err := nbio.acquire_thread_event_loop(); err != nil {
		// No loop, as a client whose host was let go of has none: closed, and what is asked of it refused.
		c.gone = true
		abandon(c, "the event loop could not be made", false)
		close(c)
		return c
	}
	dial(c)
	return c
}

// Another client, beside this one, for the device's local space: scope 1, kept on this device alone, never replicated,
// and as durable as any. One whose node has none writes nothing there, and is closed.
local_space :: proc {
	local_space_beside,
	local_space_of,
}

local_space_beside :: proc(c: ^Client) -> ^Client {
	if c.host != nil {
		return open_in_process(c.host, string(c.credential), local = true)
	}
	return open_websocket(c.address, string(c.credential), local = true)
}

// A client of the device's local space of a host in this process, as open_in_process's with `local`.
local_space_of :: proc(h: ^hp.Host, credential: string) -> ^Client {
	return open_in_process(h, credential, local = true)
}

// Whether what is written in a scope may be read here, or written, or its methods called.
may :: proc(c: ^Client, scope: u32, what: enum {
		Read,
		Write,
		Call,
	}) -> bool {
	s, ok := c.scopes[scope]
	bit: u8 = 1 if what == .Read else 2 if what == .Write else 4
	return ok && s.rights & bit != 0
}

// This device, and whom this client goes by, once that is known.
me :: proc(c: ^Client) -> ^Device {
	return c.authors[0] if 0 in c.authors else nil
}

// Listens for an event: `f` is told of it, after what is known now is told at once. Returns what stops it.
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

// ---------------------------------------------------------------- the loop

// Within a turn of the loop, on this thread: whatever it tells may not turn it again.
@(private, thread_local)
turning: bool

// One turn of this thread's event loop, waiting `most` at most for what comes: for an application that turns it itself.
// In process, a turn of the host's loop (hp.host_turn). False if there is no loop to turn: it failed, or its host has
// stopped or was let go of; or if called within a turn, from what this client or another on the thread is told.
turn :: proc(c: ^Client, most: time.Duration = 0) -> bool {
	if c.gone {
		// No loop: what is still to be told is told now, and nothing more will be.
		if c.flushing && !turning && !hp.host_turning() {
			turning = true
			defer turning = false
			flush(c)
			if c.destroy_asked {
				destroy(c)
			}
		}
		return false
	}
	if turning || hp.host_turning() {
		return false
	}
	turning = true
	defer turning = false
	if c.turner != nil {
		return c.turner(c.turner_data, most)
	}
	if c.host != nil {
		return hp.host_turn(c.host, most)
	}
	if nbio.tick(most) != nil {
		return false
	}
	free_all(context.temp_allocator)
	return true
}

// Whether the loop may be turned to wait for this client: not from within what it, or any other client or host turned
// on this thread, is telling. Blocking on a client from a callback, as fetching from another client of the same host,
// is not done: the wait gives up at once.
@(private)
may_wait :: proc(c: ^Client) -> bool {
	return c.handing == 0 && !turning && !hp.host_turning() && (c.host == nil || !c.host.turning)
}

// What turns the loop for this client, for an application that turns it itself and has more than this client's host on
// the thread, all of which each turn must settle: `f` takes one turn, waiting `most` at most.
turn_with :: proc(c: ^Client, f: proc(data: rawptr, most: time.Duration) -> bool, data: rawptr) {
	c.turner, c.turner_data = f, data
}

// For tests: the pipe breaks, as a socket that broke does, and is dialled again.
drop_pipe :: proc(c: ^Client) {
	hang_up(c)
}

// Turns the loop until `done` says so, or `timeout` is up. Never from within what this client or another turned on this
// thread tells, which the loop is in the midst of: whether `done` says so then, at once (see `may_wait`). And no longer
// than there is a loop: once its host has stopped, or was let go of, at once.
wait_until :: proc(c: ^Client, done: proc(data: rawptr) -> bool, data: rawptr, timeout: time.Duration) -> bool {
	if !may_wait(c) {
		return done(data)
	}
	start := time.tick_now()
	for !done(data) {
		left := timeout - time.tick_since(start)
		if left <= 0 {
			return false
		}
		if !turn(c, min(left, 50 * time.Millisecond)) {
			return done(data)
		}
	}
	return true
}

// Turns the loop until the node has said what this client may do, and so where rows may be put (a list's tag is made from
// the scope's key it says), or `timeout` passes: whether it has.
wait_ready :: proc(c: ^Client, timeout: time.Duration) -> bool {
	return wait_until(c, proc(data: rawptr) -> bool {
		c := (^Client)(data)
		return c.ready || c.done
	}, c, timeout) && c.ready
}

// ---------------------------------------------------------------- strings it keeps

// A string kept for as long as the client is: what it says of writes, which whoever is told may keep.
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

// Of two things to say of what was written, the first, unless only the second says it may have been done.
@(private)
worse :: proc(was, why: string) -> string {
	return why if was == "" || (uncertain(why) && !uncertain(was)) else was
}

// ---------------------------------------------------------------- timers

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
	t.op = nbio.timeout_poly(d, t, proc(op: ^nbio.Operation, t: ^Timer) {
		c := t.c
		timer_forget(c, t)
		if t.owner != nil && t.owner^ == t {
			t.owner^ = nil
		}
		fire, data := t.fire, t.data
		free(t)
		fire(c, data)
	})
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
	nbio.remove(t.op)
	if t.owner != nil && t.owner^ == t {
		t.owner^ = nil
	}
	if t.owned {
		free(t.data)
	}
	free(t)
}

// ---------------------------------------------------------------- the pipe

// Opens a pipe, unless one is open or none is wanted.
@(private)
dial :: proc(c: ^Client) {
	if c.done || c.gone || c.pipe != nil || c.ws != nil || c.abandoned != "" || (c.closed && len(c.pending) == 0) {
		return
	}
	c.epoch += 1
	clear(&c.input)
	clear(&c.out)
	c.framed = 0
	c.faulted = false
	hello := make([dynamic]byte, context.temp_allocator)
	append(&hello, HELLO)
	append(&hello, 1, 36 if c.on_device else 4) // telling who wrote what; and, 32, for the local space
	append(&hello, ..make([]byte, 32, context.temp_allocator))
	zsp.write_varint(&hello, 0)
	zsp.write_bytes(&hello, c.credential)
	framed := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&framed, u64(len(hello)))
	append(&framed, ..hello[:])
	if c.host != nil {
		c.pipe = hp.inproc_open(c.host, framed[:], c, proc(data: rawptr, bytes: []byte) {
			c := (^Client)(data)
			receive(c, bytes)
		}, proc(data: rawptr, gone: bool) {
			c := (^Client)(data)
			c.pipe = nil
			if gone {
				// And its loop with it, which host_destroy is about to let go of: nothing is left on it, and what is to be told
				// is told as the client is next turned, or waited for (see `turn`). What is pending never will be durable.
				c.host, c.gone = nil, true
				for len(c.timers) > 0 {
					cancel(c, c.timers[0])
				}
				c.dial_timer = nil
				if c.flush_op != nil {
					nbio.remove(c.flush_op)
					c.flush_op = nil // still flushing: as it is next turned
				}
				abandon(c, "the host went", false)
				if c.closed {
					settle_close(c, false, c.never if c.never != "" else "the host went")
				} else {
					close(c) // as one refused is: nothing more is taken, to be delivered never
				}
			}
			lost(c)
		})
		if c.pipe == nil {
			// No pipe can be had: no node to hand what this client writes to, of its local space where there is none.
			c.faulted = true
			abandon(c, "the node has no local space" if c.on_device else "the host has no space for a local client", false)
			close(c)
		}
		return
	}
	ws_dial(c, framed[:])
}

// The pipe is gone: it is dialled again, soon after one that was well, later and later after each that never came up.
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
	if (!c.closed || len(c.pending) > 0) && (c.host != nil || c.address != "") {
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

// Lets go of the pipe from this end: as lost as one that broke.
@(private)
hang_up :: proc(c: ^Client) {
	if c.pipe != nil {
		hp.inproc_close(c.pipe)
		c.pipe = nil
		lost(c)
	} else if c.ws != nil {
		ws_close(c)
		lost(c)
	}
}

@(private)
connected :: proc(c: ^Client) -> bool {
	return c.pipe != nil || (c.ws != nil && c.ws.open)
}

// Queues a frame, to go once the turn is done.
@(private)
frame :: proc(c: ^Client, kind: u8, body: []byte) {
	zsp.write_varint(&c.out, u64(len(body) + 1))
	append(&c.out, kind)
	append(&c.out, ..body)
	later(c)
}

// Everything said and shown in one turn goes out, and is told to observers, together: once this turn is done.
@(private)
later :: proc(c: ^Client) {
	if c.flushing || c.destroyed {
		return
	}
	c.flushing = true
	if c.gone {
		return // no loop: as it is next turned
	}
	c.flush_op = nbio.timeout_poly(0, c, proc(op: ^nbio.Operation, c: ^Client) {
		c.flush_op = nil
		flush(c)
		if c.destroy_asked {
			destroy(c)
		}
	})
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
			if c.pipe != nil {
				hp.inproc_input(c.pipe, piece)
			} else {
				ws_send(c, piece)
			}
		}
		delete(out)
	}
	// Told: windows, answers, then what waited for writes, calls ended, each alone.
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
	// What was told stands until whoever was told it is told anew: so views and states are let go of once all that
	// changed is told.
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

// Something to be told once this turn is done: what waited for a write, or a barrier.
@(private)
defer_outcome :: proc(c: ^Client, f: proc(data: rawptr, outcome: Outcome), data: rawptr, out: Outcome) {
	if f == nil {
		return
	}
	append(&c.deferred, Deferred{f, data, out})
	later(c)
}

// ---------------------------------------------------------------- what comes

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
			fault(c) // more than any node says in one frame, or nothing: nonsense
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
			return // let go of, by what it said: nothing more is read from it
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

// Nonsense from the pipe ends the pipe and nothing else.
@(private)
fault :: proc(c: ^Client) {
	clear(&c.input)
	c.faulted = true
	hang_up(c)
}

// A frame: false if it is nonsense.
@(private)
handle :: proc(c: ^Client, kind: u8, body: []byte) -> bool {
	r := zsp.Reader{buf = body}
	switch kind {
	case HELLO:
		_ = zsp.read_u8(&r)
		flags := zsp.read_u8(&r)
		// Before anything else, and before anything is written: an older node binds a client asking for the local space to
		// the device's space instead, and would not say so. Nothing is written there, and it dials no more.
		if (flags & 32 != 0) != c.on_device {
			c.faulted = true
			abandon(c, "the node has no local space" if c.on_device else "the node bound this client to its local space", false)
			close(c)
			hang_up(c)
		}
		return !r.bad
	}
	if c.closed && kind != ACK && kind != ROSTER && kind != ERROR && kind != FLOW && kind != CALL {
		return true // closed, it only delivers what it wrote, and ends the calls it has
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
			// Refused, or speaking another language: trying again is no use, and what is pending never will be durable.
			abandon(c, "the node refused this client" if code == 2 else "the node speaks another version", false)
			close(c)
		}
	}
	return !r.bad
}

// A device, and the name it goes by, as rows hold it: one of each, kept as long as the client is.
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
		// Rights have changed. What is yet to be said where this client may no longer write is let go of at once.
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
	// Say again whatever the last pipe was told: what is served, unacknowledged and watched.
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

// Tells whoever listens for an event, each while it is listening still.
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

// ---------------------------------------------------------------- stamps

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
now_ms :: proc() -> u64 {
	return u64(time.time_to_unix_nano(time.now()) / 1_000_000)
}

// A stamp, as of now, or of a time read once for many, as a change's are.
@(private)
stamp :: proc(c: ^Client, now: u64 = 0) -> (s: [16]byte) {
	ms := now if now != 0 else now_ms()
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

// ---------------------------------------------------------------- closing

// Ends the client, saying first whatever is still to be said: what editors have typed is sealed, and nothing it wrote is
// dropped. The pipe is let go of once all of that is acknowledged, at once when nothing waits; until then the client
// dials again should the pipe be lost, and does nothing else. `flushed` waits for that, and says whether it never will
// be. Questions asked once are answered as far as they got. The client is let go of with `destroy`.
close :: proc(c: ^Client) {
	if c.closed {
		return
	}
	c.closed = true
	close_after(c)
	if c.editors_early > 0 {
		c.early_done = true // delivered once what editors typed before their rows were here is typed in them
		return
	}
	close_deliver(c)
}

@(private)
close_after :: proc(c: ^Client) {
	// Nothing is left to be done later: a closed client keeps nothing awake but the delivery of what it wrote.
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
			fetched(c, a) // as far as it got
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
		dial(c) // now, rather than as an open client would have later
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

// Waits until all this client has written is acknowledged, durable on the node it speaks to, and, once it is closed,
// until all close delivers is: true; or false and why, should any of it never be, or should `timeout` pass first, when
// it says how much is not yet delivered, and a client closed then gives up on it, dialling no more. Turns the loop as it
// waits (see `wait_until`). Where it may not wait, within what is told (see `may_wait`), it gives up on nothing: false,
// unless the client is closed and what close delivers is told already, and the client goes on as it was.
flushed :: proc(c: ^Client, timeout: time.Duration) -> (ok: bool, why: string) {
	if !may_wait(c) {
		if out, over := c.close_result.?; over {
			return out.ok, out.why
		}
		return false, "not waited for, within what is told: nothing is given up"
	}
	W :: struct {
		told: bool,
		out:  Outcome,
	}
	w := new(W) // not the temporary allocator's, which each turn lets go of
	defer free(w)
	up_to := c.seq
	on_flushed(c, proc(data: rawptr, out: Outcome) {
		w := (^W)(data)
		w.told, w.out = true, out
	}, w)
	if wait_until(c, proc(data: rawptr) -> bool {return (^W)(data).told}, w, timeout) {
		return w.out.ok, w.out.why
	}
	// Given up waiting: it is told nothing more.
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
		why = abandon(c, "", true) // given up on: it dials no more
		if uncertain(c.never) {
			why = c.never
		}
		settle_close(c, false, why)
		return false, why
	}
	return false, undelivered_said(c, false, up_to)
}

// Tells `notify`, once this turn is done, when all written so far is acknowledged, or that some of it never will be, once
// the rest is; and, of a client closed, when all close delivers is.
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

// Lets go of the client, and all it holds: once it is closed and `flushed` has said so, or at once, giving up on what it
// had yet to deliver. Nothing it told may be used after.
destroy :: proc(c: ^Client) {
	if c.destroyed {
		return
	}
	if c.handing > 0 {
		c.destroy_asked = true // once what it is telling is told
		later(c)
		return
	}
	if !c.done {
		give_up(c, "the client was let go of")
		c.done = true
	}
	if c.pipe != nil {
		hp.inproc_close(c.pipe)
		c.pipe = nil
	}
	if c.ws != nil {
		ws_close(c)
	}
	for len(c.timers) > 0 {
		cancel(c, c.timers[0])
	}
	if c.flush_op != nil {
		nbio.remove(c.flush_op)
		c.flush_op = nil
	}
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
	own_loop := c.host == nil && c.address != ""
	delete(c.credential)
	delete(c.address)
	free(c)
	if own_loop {
		nbio.release_thread_event_loop()
	}
}

