package zsp

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// Calls between devices.
//
// A call is two streams of messages, one each way, addressed to a device and made within a scope. Each
// node along the way is a router: it knows a call by its two ends and passes messages between them. A
// call takes a direct session with the device when there is one, and otherwise one the host makes for
// calls alone, over a link that a relay carries (Host.reach). It stays on the session it began on, and
// fails if that fails: at most once, never twice.

CALL_WINDOW :: 256 << 10 // bytes a side may send before the other grants more
MAX_CALLS :: 4096
// Calls begun by way of one session at once, so that no one peer or client takes all MAX_CALLS from the rest: as many as a
// device may have questions live at another (find's finder_run).
MAX_SESSION_CALLS :: 1024
// What may wait to be sent on a session, in all, before a call to be passed on by it is refused as Busy: so that calls
// begun and cancelled over and over, by one that need not wait for anything, add nothing without bound to what waits
// for a peer or client that is not taking it. As much as a call may be credited ahead.
CALL_BACKLOG :: 16 * CALL_WINDOW
MAX_METHOD :: 255
MAX_SERVED :: 256 // methods a local client serves at once
MAX_FLOW :: 1024 // of anything but data

Flow :: enum u8 {
	Data   = 0, // one message
	End    = 1, // no more messages from this side
	Fault  = 2, // code, text: the call is over
	Cancel = 3, // the caller no longer cares
	Credit = 4, // the other side may send this many more bytes
}

Call_Fault :: enum u8 {
	Cancelled   = 0, // the other side no longer cares: told to whoever is an end, never sent as a fault
	Denied      = 1, // not permitted, at either end
	Unreachable = 2, // no path to the device
	Unserved    = 3, // nobody there answers this method
	Lost        = 4, // the path failed: it may or may not have happened
	Overrun     = 5, // more was sent than was granted
	Busy        = 6, // too many calls
}

@(private)
CALLER :: 0
@(private)
CALLEE :: 1

@(private)
SELF :: max(u32) // the session of an end that is this node itself

@(private)
End :: struct {
	host:    bool, // an end that is this node's host, as a method's server or as a caller
	session: u32,
	lane:    u64, // within that session, if not zero
	id:      u64,
	ended:   bool, // has sent its last message
	granted: int, // how much more it may send
	held:    [dynamic]byte, // what was said to it while a roster taken, which would end the call, was yet to be kept
}

@(private)
Call :: struct {
	ends:    [2]End,
	scope:   Scope,
	own:     bool, // between the nodes themselves
	urgency: u8, // of the lanes it takes
	ending:  bool, // over, its last said kept with what it held: let go of once that is said (calls_unheld), or ended
}

@(private)
Serving :: struct {
	session: u32,
	scope:   Scope,
	method:  string, // owned
}

// What a Signal carries, by its first byte.
@(private)
Post :: enum u8 {
	Plain = 0, // sealed to the device, for its host
	Link  = 7, // a packet of a link the relay carries (§14), which it may drop
}

rpc_destroy :: proc(n: ^Node) {
	for s in n.serving {
		delete(s.method)
	}
	delete(n.serving)
	for &c in n.calls {
		call_free(&c)
	}
	delete(n.calls)
}

@(private)
call_free :: proc(c: ^Call) {
	for &e in c.ends {
		delete(e.held)
		e.held = {}
	}
}

// ---------------------------------------------------------------- from local clients

// scope, 1 to serve or 0 to cease, method
@(private)
on_serve :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	scope, scoped := read_scope(r)
	on := read_u8(r) == 1
	method := string(read_bytes(r))
	// Whether it may is asked when a call comes: rights come and go.
	if r.bad || !scoped || s.role != .Open || len(method) == 0 || len(method) > MAX_METHOD || !utf8.valid_string(method) {
		r.bad = true
		return
	}
	served := 0
	for x, i in n.serving {
		if x.session != s.id {
			continue
		}
		if x.scope == scope && x.method == method {
			delete(x.method)
			unordered_remove(&n.serving, i)
			break
		}
		served += 1
	}
	if !on {
		return // which may always be said
	}
	// So many each, and not so many in all, so that none can keep others from serving.
	if served >= MAX_SERVED {
		r.bad = true
		return
	}
	append(&n.serving, Serving{s.id, scope, strings.clone(method)})
}

// id, device, scope, method, for whom, first message
@(private)
on_call :: proc(s: ^Session, r: ^Reader, lane: ^Lane = nil) {
	n := s.node
	id := read_varint(r)
	device := read_key32(r)
	scope, scoped := read_scope(r)
	method := string(read_bytes(r))
	who := read_bytes(r)
	local := s.role == .Open
	// A local client says how urgent its call is; a peer's lane says so for it.
	urgency := read_u8(r) if local else (lane.urgency if lane != nil else URGENCY)
	body := read_take(r, len(r.buf) - r.pos)
	if r.bad || !scoped || n.keys == nil || len(who) > MAX_AS || urgency > URGENCY_LEAST || !utf8.valid_string(method) || !utf8.valid_string(string(who)) {
		r.bad = true
		return
	}
	from := End{session = s.id, lane = lane.id if lane != nil else 0, id = id, granted = CALL_WINDOW}
	if lane != nil {
		lane.calls += 1
	}
	refuse :: proc(n: ^Node, from: End, f: Call_Fault) {
		to := from
		code := f if f != .Cancelled && u8(f) <= u8(max(Call_Fault)) else .Denied
		call_flow(n, &to, CALLEE, .Fault, {u8(code)})
		end_release(n, from)
	}
	begun := 0 // by way of this session
	for c in n.calls {
		if c.ends[CALLER].session == from.session {
			if c.ends[CALLER].id == id {
				r.bad = true // an id may be used again only once its call is over
				return
			}
			begun += 1
		}
	}
	caller := s.peer
	own := method == ""
	need := Right.Read if own else Right.Call
	allowed := need in (session_rights(s, scope) if local else device_rights(n, caller, scope))
	if local {
		allowed &&= !own && .Call in device_rights(n, n.keys.device, scope) && .Call in device_rights(n, device, scope)
		// A client is for whom the host says it is, and not for whom it says.
		may: bool
		who, may = session_as(s, scope, call = true)
		allowed &&= may
	} else {
		allowed &&= need in device_rights(n, n.keys.device, scope)
	}
	switch {
	case !allowed:
		refuse(n, from, .Denied)
		return
	case len(n.calls) >= MAX_CALLS || begun >= MAX_SESSION_CALLS:
		refuse(n, from, .Busy)
		return
	case len(body) > CALL_WINDOW || len(method) > MAX_METHOD:
		refuse(n, from, .Overrun)
		return
	}
	from.granted -= len(body)
	n.next_call += 1
	c := Call{scope = scope, own = own, urgency = urgency}
	c.ends[CALLER] = from
	to := &c.ends[CALLEE]
	to.id = n.next_call
	to.granted = CALL_WINDOW

	if own {
		q := &n.host.questions
		if q.called == nil {
			refuse(n, from, .Unserved)
			return
		}
		to.session = SELF
		append(&n.calls, c)
		q.called(q.data, to.id, caller, scope, body)
		return
	}
	if !local || device == n.keys.device {
		// Answered here: by the host, if it serves the method, and otherwise by a local client that does.
		if caller = caller if !local else n.keys.device; len(who) == 0 || !device_vouches(n, caller, scope) {
			m := roster_member(&n.roster, caller)
			who = m.subject if m != nil else nil
		}
		if n.host.method != nil {
			to.session, to.host = SELF, true
			append(&n.calls, c)
			info := Caller_Info{device = caller, local = s if local else nil, who = who}
			f, refused := n.host.method(n.host.data, to.id, info, scope, method, body).?
			if !refused {
				return
			}
			// Taken back, unless what the host said in the meantime already ended it.
			found := false
			for x, i in n.calls {
				if x.ends[CALLEE].session == SELF && x.ends[CALLEE].id == to.id {
					call_free(&n.calls[i])
					unordered_remove(&n.calls, i)
					found = true
					break
				}
			}
			if !found {
				return
			}
			if f != .Unserved {
				refuse(n, from, f)
				return
			}
			to.session, to.host = 0, false
		}
		// One that may answer it: another that serves it too, and may not, does not stand in its way.
		server: ^Session
		for x in n.serving {
			if x.scope == scope && x.method == method {
				if y := node_session(n, x.session); y != nil && .Call in session_rights(y, scope) {
					server = y
				}
			}
		}
		if server == nil {
			refuse(n, from, .Unserved)
			return
		}
		if call_backlogged(server, len(body) + len(method) + len(who)) {
			refuse(n, from, .Busy)
			return
		}
		to.session = server.id
		append(&n.calls, c)
		at := &n.calls[len(n.calls) - 1]
		doomed := call_doomed(n, at) || server.narrowed
		n.holding ||= doomed
		call_put(&at.ends[CALLEE].held if doomed else &server.out, server, to.id, caller, scope, method, who, body)
		return
	}
	if f, ok := call_out(n, &c, device, method, who, body).?; ok {
		refuse(n, from, f)
	}
}

// A direct session to a device, and of those one that replicates rather than one only for calls; and of those the
// newest, by id (ids only grow, and are kept through sleep), not by place in the list, which closing reorders: a
// device that has come back on another is reached there, not on one that may be gone and not yet known to be.
@(private)
call_session :: proc(n: ^Node, device: Key32) -> (direct: ^Session) {
	for p in n.sessions {
		if !p.ready || p.closing || p.role == .Open || p.peer != device || p.peer_relay {
			continue
		}
		calls, was := p.role == .Calls, direct != nil && direct.role == .Calls
		if direct == nil || was && !calls || was == calls && p.id > direct.id {
			direct = p
		}
	}
	return
}

// Sends a call on its way to another device.
@(private)
call_out :: proc(n: ^Node, c: ^Call, device: Key32, method: string, who, body: []byte) -> Maybe(Call_Fault) {
	to := &c.ends[CALLEE]
	direct := call_session(n, device)
	if direct == nil && n.host.reach != nil {
		// None yet: the host begins one for calls, through a relay; what is said waits until it is open.
		direct = n.host.reach(n.host.data, device)
	}
	p := direct
	if p == nil || p.closing {
		return .Unreachable
	}
	if call_backlogged(p, len(body) + len(method) + len(who)) {
		return .Busy
	}
	to.session = p.id
	flush_changes(p) // it may be about them
	cells_close(p)
	w := calls_out(p)
	if l := lane_open(p, c.urgency); l != nil {
		to.lane = l.id
		l.calls += 1
		w = lane_out(p, l)
	}
	append(&n.calls, c^)
	if at := &n.calls[len(n.calls) - 1]; call_doomed(n, at) || p.narrowed {
		w = &at.ends[CALLEE].held
		n.holding = true
	}
	call_put(w, nil, to.id, device, c.scope, method, who, body)
	return nil
}

// ---------------------------------------------------------------- between nodes themselves

// Calls the node at another device, by the method with no name. 0 if it cannot be.
node_call :: proc(n: ^Node, device: Key32, scope: Scope, body: []byte) -> u64 {
	if n.keys == nil || len(n.calls) >= MAX_CALLS || len(body) > CALL_WINDOW || device == n.keys.device {
		return 0
	}
	if .Read not_in device_rights(n, n.keys.device, scope) || .Read not_in device_rights(n, device, scope) {
		return 0
	}
	n.next_call += 2
	c := Call{scope = scope, own = true, urgency = URGENCY_NODES}
	c.ends[CALLER] = {session = SELF, id = n.next_call - 1, granted = CALL_WINDOW - len(body)}
	c.ends[CALLEE] = {id = n.next_call, granted = CALL_WINDOW}
	if _, failed := call_out(n, &c, device, "", nil, body).?; failed {
		return 0
	}
	return n.next_call - 1
}

// Calls another device by a method, as this node's host, on a lane of the urgency given (0 most urgent, 7 least). 0 if
// it cannot be. What is said back goes to Host.flow.
node_call_method :: proc(n: ^Node, device: Key32, scope: Scope, method: string, body: []byte, urgency: u8 = URGENCY) -> u64 {
	if n.keys == nil || len(method) == 0 || len(method) > MAX_METHOD || !utf8.valid_string(method) || len(n.calls) >= MAX_CALLS || len(body) > CALL_WINDOW || urgency > URGENCY_LEAST {
		return 0
	}
	if device == n.keys.device || .Call not_in device_rights(n, n.keys.device, scope) || .Call not_in device_rights(n, device, scope) {
		return 0
	}
	n.next_call += 2
	c := Call{scope = scope, urgency = urgency}
	c.ends[CALLER] = {host = true, session = SELF, id = n.next_call - 1, granted = CALL_WINDOW - len(body)}
	c.ends[CALLEE] = {id = n.next_call, granted = CALL_WINDOW}
	if _, failed := call_out(n, &c, device, method, nil, body).?; failed {
		return 0
	}
	return n.next_call - 1
}

// Who called a method the host serves.
Caller_Info :: struct {
	device: Key32, // the calling device; this one's own for a local client
	local:  ^Session, // when a local client of this node called its own device
	who:    []byte, // for whom, as §12 settles it
}

// Says something in a call this node is an end of.
// A Fault of Cancelled is sent as Cancel; any other Fault payload that is not one valid code is clamped to Lost.
node_flow :: proc(n: ^Node, call: u64, kind: Flow, payload: []byte = nil) {
	kind, payload := kind, payload
	fault_byte: [1]byte
	if kind == .Fault {
		if len(payload) == 1 && payload[0] == u8(Call_Fault.Cancelled) {
			kind, payload = .Cancel, nil
		} else if len(payload) != 1 || payload[0] > u8(max(Call_Fault)) {
			fault_byte[0] = u8(Call_Fault.Lost)
			payload = fault_byte[:]
		}
	}
	for &c, i in n.calls {
		for e, side in c.ends {
			if e.session == SELF && e.id == call {
				flow_pass(n, i, side, kind, payload)
				return
			}
		}
	}
}

// Whether any call is under way on a session.
node_calling :: proc(n: ^Node, s: ^Session) -> bool {
	for &c in n.calls {
		for e in c.ends {
			if e.session == s.id {
				return true
			}
		}
	}
	return false
}

// How much this node may say in a call yet. 0 when there is no such call.
node_granted :: proc(n: ^Node, call: u64) -> int {
	for &c in n.calls {
		for e in c.ends {
			if e.session == SELF && e.id == call {
				return min(e.granted, CALL_WINDOW)
			}
		}
	}
	return 0
}

// Devices within reach, those linked directly first. Not those linked to and known not to be full replicas.
node_reach :: proc(n: ^Node) -> []Key32 {
	out := make([dynamic]Key32, context.temp_allocator)
	less := make([dynamic]Key32, context.temp_allocator)
	for s in n.sessions {
		if s.ready && s.role == .Peer && !s.peer_relay {
			append(&out if s.peer_full else &less, s.peer)
		}
	}
	for s in n.sessions {
		if !s.ready || s.role != .Peer || !s.peer_relay {
			continue
		}
		for device in s.online {
			if device != n.keys.device && !slice.contains(out[:], device) && !slice.contains(less[:], device) {
				append(&out, device)
			}
		}
	}
	return out[:]
}

@(private)
call_put :: proc(w: ^[dynamic]byte, s: ^Session, id: u64, device: Key32, scope: Scope, method: string, who, body: []byte) {
	device := device
	if s != nil {
		flush_changes(s) // it may be about them
		cells_close(s)
	}
	at := frame_begin(w, .Call)
	write_varint(w, id)
	append(w, ..device[:])
	write_varint(w, u64(scope))
	write_bytes(w, transmute([]byte)method)
	write_bytes(w, who)
	append(w, ..body)
	frame_end(w, at)
}

// A scope, which is a u32: one beyond it is no scope, rather than one it comes to when cut short.
@(private, require_results)
read_scope :: proc(r: ^Reader) -> (Scope, bool) {
	v := read_varint(r)
	return Scope(v), v <= u64(max(Scope))
}

// Whether a session has so much waiting to be sent already that a Call to be passed on by it, of so much more, would
// have more than CALL_BACKLOG wait, once what its host's pipe takes at once has gone: calls held until it is ready count.
@(private)
call_backlogged :: proc(s: ^Session, more: int) -> bool {
	return session_backlog_beyond(s, len(s.calls_held) + more + 64, CALL_BACKLOG)
}

// Whether a device is believed about whom it calls for.
@(private)
device_vouches :: proc(n: ^Node, device: Key32, scope: Scope) -> bool {
	return .Vouch in device_rights(n, device, scope)
}

// What a device may do in a scope.
device_rights :: proc(n: ^Node, device: Key32, scope: Scope) -> Rights {
	m := roster_member(&n.roster, device)
	return member_rights(m, scope) if m != nil else {}
}

// ---------------------------------------------------------------- between the ends

// id and which side speaks, kind, payload
@(private)
on_flow :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	tag := read_varint(r)
	kind := Flow(read_u8(r))
	payload := read_take(r, len(r.buf) - r.pos)
	if r.bad || (kind != .Data && len(payload) > MAX_FLOW) {
		r.bad = true
		return
	}
	// What is passed on is taken as said by whoever it is told to: what cannot be is the fault of who said it.
	fault_byte: [1]byte
	#partial switch kind {
	case .Credit:
		credit := Reader{buf = payload}
		_ = read_varint(&credit)
		r.bad = credit.bad || credit.pos != len(payload)
	case .Fault:
		// One byte: empty or more than one is Malformed; an unknown one-byte code is normalised to Lost.
		if len(payload) != 1 {
			r.bad = true
		} else if payload[0] == u8(Call_Fault.Cancelled) || payload[0] > u8(max(Call_Fault)) {
			fault_byte[0] = u8(Call_Fault.Lost)
			payload = fault_byte[:]
		}
	}
	if r.bad {
		return
	}
	side := int(tag & 1)
	for &c, i in n.calls {
		from := &c.ends[side]
		if from.session == s.id && from.id == tag >> 1 {
			flow_pass(n, i, side, kind, payload)
			return
		}
	}
	// Not a call of ours, or no longer: both sides speak until they hear it is over.
}

@(private)
flow_pass :: proc(n: ^Node, i: int, side: int, kind: Flow, payload: []byte) {
	payload := payload
	c := &n.calls[i]
	if c.ending {
		return // over: what it said last waits to be said, with what it held
	}
	from, to := &c.ends[side], &c.ends[1 - side]
	over := false
	switch kind {
	case .Data:
		// A message of nothing says nothing, and is not passed on, as it would take room at whoever is told for free.
		if from.ended || len(payload) == 0 {
			return
		}
		from.granted -= len(payload)
		if from.granted < 0 || len(payload) > CALL_WINDOW {
			call_finish(n, i, {true, true}, .Fault, {u8(Call_Fault.Overrun)})
			return
		}
	case .End:
		// Said once, and of nothing: an End again, or one with something more, is not passed on.
		if from.ended || len(payload) != 0 {
			return
		}
		from.ended = true
		over = to.ended
	case .Fault, .Cancel:
		over = true
	case .Credit:
		// As much as it may be credited ahead, and no more, so that both ends count alike.
		credit := Reader{buf = payload}
		was := to.granted
		to.granted = min(to.granted + int(min(read_varint(&credit), 16 * CALL_WINDOW)), 16 * CALL_WINDOW)
		if to.granted <= was {
			return // what comes to nothing is not passed on
		}
		w := make([dynamic]byte, 0, 10, context.temp_allocator)
		write_varint(&w, u64(to.granted - was))
		payload = w[:]
	case:
		return
	}
	// What ends a call whose end is kept what it is said, until a roster taken is kept, is kept with the rest: said after
	// it, once that is kept, and the call let go of then; or never, should the roster end the call (calls_unheld).
	if over && call_held(n, to) != nil {
		c.ending = true
		call_flow(n, to, side, kind, payload)
		return
	}
	// Whoever is told may at once say more, in this call or another, and end calls: so the call is done with first.
	told := to^
	if over {
		call_end_now(n, i)
	}
	call_flow(n, &told, side, kind, payload)
}

// Ends a call, and tells the ends in `tell` so, each as the other side would: at once; or, where what is said to an end
// is kept while a roster taken is (call_held), kept as it is, with what it was told before, until that is kept. The call
// is then kept too, as ending, and let go of once that is said (calls_unheld), or the roster ends it: its other ends are
// let go of now, told at once or not at all, so that nothing more is said to them of it. Its last said to a kept end, if
// it was ending already, stands, and nothing more is.
@(private)
call_finish :: proc(n: ^Node, i: int, tell: [2]bool, kind: Flow, payload: []byte) {
	c := &n.calls[i]
	was_ending := c.ending // its last said already, to whoever is kept what is said: nobody is told twice
	kept := false
	for side in 0 ..< 2 {
		kept ||= tell[side] && call_held(n, &c.ends[side]) != nil
	}
	if !kept {
		ends := c.ends
		call_end_now(n, i)
		if !was_ending {
			for side in 0 ..< 2 {
				if tell[side] {
					call_flow(n, &ends[side], 1 - side, kind, payload)
				}
			}
		}
		return
	}
	// The call is settled first, whole: whoever is told may at once say more, in this call or another, and begin or end
	// calls, as a host does from within being told, which moves what n.calls holds.
	told: [2]End
	telling: [2]bool
	for side in 0 ..< 2 {
		e := &c.ends[side]
		if tell[side] && call_held(n, e) != nil {
			if !was_ending {
				call_flow(n, e, 1 - side, kind, payload) // kept with the rest: nobody is told now
			}
			continue
		}
		if tell[side] && !was_ending {
			told[side], telling[side] = e^, true
			told[side].held = {}
		}
		// Let go of: its lane, whose it was, and what it was kept, but not its number, which names the call still.
		end_release(n, e^)
		delete(e.held)
		e.held = {}
		e.session, e.lane, e.host = GONE, 0, false
	}
	c.ending = true
	for side in 0 ..< 2 {
		if telling[side] {
			call_flow(n, &told[side], 1 - side, kind, payload)
		}
	}
}

// The session of an end let go of while its call is kept: nobody's, and not this node's either.
@(private)
GONE :: SELF - 1

// Lets a call go, its lanes with it, before anyone is told.
@(private)
call_end_now :: proc(n: ^Node, i: int) {
	c := n.calls[i]
	unordered_remove(&n.calls, i)
	call_over(n, &c)
	call_free(&c) // what it held is not to be said: the call is over
}

// Sends to an end what the other side said.
@(private)
call_flow :: proc(n: ^Node, to: ^End, speaker: int, kind: Flow, payload: []byte) {
	if to.session == SELF {
		if to.host {
			if n.host.flow != nil {
				n.host.flow(n.host.data, to.id, kind, payload)
			}
			return
		}
		q := &n.host.questions
		if q.flow != nil {
			q.flow(q.data, to.id, kind, payload)
		}
		return
	}
	s := node_session(n, to.session)
	if s == nil {
		return
	}
	put :: proc(w: ^[dynamic]byte, id: u64, speaker: int, kind: Flow, payload: []byte) {
		at := frame_begin(w, .Flow)
		write_varint(w, id << 1 | u64(speaker))
		write_u8(w, u8(kind))
		append(w, ..payload)
		frame_end(w, at)
	}
	if held := call_held(n, to); held != nil {
		put(held, to.id, speaker, kind, payload)
		return
	}
	if to.lane != 0 {
		if l := lane_find(s, to.lane); l != nil && !l.ended {
			put(lane_out(s, l), to.id, speaker, kind, payload)
		}
		return
	}
	put(calls_out(s), to.id, speaker, kind, payload)
}

// Whether a roster taken and yet to be kept would end a call, as rpc_roster_changed ends one once it is kept: until then,
// what is said in it is kept with it, and said once it is kept if the call goes on, and never if it is ended.
@(private)
call_doomed :: proc(n: ^Node, c: ^Call) -> bool {
	st := n.staged
	if st == nil || n.keys == nil {
		return false
	}
	need := Right.Read if c.own else Right.Call
	if need not_in roster_rights(&st.roster, n.keys.device, c.scope) {
		return true
	}
	for e in c.ends {
		if s := node_session(n, e.session); s != nil && s.role != .Open && need not_in roster_rights(&st.roster, s.peer, c.scope) {
			return true
		}
	}
	return false
}

// Where what is said to an end of a call is kept while a roster that would end it is yet to be kept, or nil where it
// may be said now: once anything is kept so, all after it is, in order.
@(private)
call_held :: proc(n: ^Node, to: ^End) -> ^[dynamic]byte {
	// Nothing is kept for this node's own end, which is told at once (call_flow), nor for one let go of; nor anything not
	// before a roster is taken, nor once what was is said (calls_unheld).
	if to.session == SELF || to.session == GONE || (n.staged == nil && !n.holding) {
		return nil
	}
	for &c in n.calls {
		for &e in c.ends {
			if e.session == to.session && e.id == to.id && e.lane == to.lane {
				if len(e.held) == 0 && !call_doomed(n, &c) && !session_narrowed(n, e.session) {
					return nil
				}
				n.holding = true
				return &e.held
			}
		}
	}
	return nil
}

// The roster is kept, and the calls it ended are over: what was kept for those that go on is said now, as it would
// have been.
@(private)
calls_unheld :: proc(n: ^Node) {
	defer n.holding = false
	for &c in n.calls {
		for &e in c.ends {
			if len(e.held) == 0 {
				continue
			}
			if s := node_session(n, e.session); s != nil && !s.closing {
				flush_changes(s) // what was committed before the call said it goes before, as call_out has it
				cells_close(s)
				w := calls_out(s) if e.lane == 0 || s.role == .Open else nil
				if e.lane != 0 && s.role != .Open {
					if l := lane_find(s, e.lane); l != nil && !l.ended {
						w = lane_out(s, l)
					}
				}
				if w != nil {
					append(w, ..e.held[:])
				}
			}
			delete(e.held)
			e.held = {}
		}
	}
	// Those whose last was said with it are over now.
	#reverse for c, i in n.calls {
		if c.ending {
			call_end_now(n, i)
		}
	}
}

// Whether a session is said nothing more until a roster taken is kept: see Session.narrowed.
@(private)
session_narrowed :: proc(n: ^Node, id: u32) -> bool {
	s := node_session(n, id)
	return s != nil && s.narrowed
}

// What a device may do in a scope, by a roster.
@(private)
roster_rights :: proc(r: ^Roster, device: Key32, scope: Scope) -> Rights {
	m := roster_member(r, device)
	return member_rights(m, scope) if m != nil else {}
}

// Where what is said of calls on a session's own stream goes: there, once it is ready, and until then kept back, as
// everything else is but its Hello and Roster. Sent before, it would come before the Roster that makes the other end
// ready, which refuses what comes first; as calls a host begins on a session it has only just opened do.
@(private)
calls_out :: proc(s: ^Session) -> ^[dynamic]byte {
	if !s.ready {
		return &s.calls_held
	}
	cells_close(s)
	return &s.out
}

// What was kept back goes, after what made the session ready.
@(private)
calls_release :: proc(s: ^Session) {
	if len(s.calls_held) == 0 {
		return
	}
	cells_close(s)
	append(&s.out, ..s.calls_held[:])
	delete(s.calls_held)
	s.calls_held = {}
}

// A path has failed: every call on it is lost.
@(private)
calls_lost :: proc(n: ^Node, session: u32, lane: u64 = 0) {
	// One at a time, looking afresh: whoever is told may end other calls, or begin them.
	outer: for {
		for c, i in n.calls {
			for e, side in c.ends {
				if e.session == session && (lane == 0 || e.lane == lane) {
					tell: [2]bool
					tell[1 - side] = true
					call_finish(n, i, tell, .Fault, {u8(Call_Fault.Lost)})
					continue outer
				}
			}
		}
		return
	}
}

// A call is over: the lanes its ends took are ended once what is on them has been sent.
@(private)
call_over :: proc(n: ^Node, c: ^Call) {
	for e in c.ends {
		end_release(n, e)
	}
}

@(private)
end_release :: proc(n: ^Node, e: End) {
	if e.lane == 0 {
		return
	}
	if s := node_session(n, e.session); s != nil {
		if l := lane_find(s, e.lane); l != nil {
			l.calls -= 1
			if l.calls <= 0 {
				l.over = true
			}
		}
	}
}

// A session has closed: what it served, carried and called goes with it.
@(private)
rpc_session_closed :: proc(n: ^Node, s: ^Session) {
	#reverse for x, i in n.serving {
		if x.session == s.id {
			delete(x.method)
			unordered_remove(&n.serving, i)
		}
	}
	calls_lost(n, s.id)
}

// Grants have changed: calls that could no longer be made are ended.
@(private)
rpc_roster_changed :: proc(n: ^Node) {
	if n.keys == nil {
		return
	}
	// One at a time, looking afresh: whoever is told may end other calls, or begin them.
	// By the callee's number, which is this node's own (n.next_call), and so one call's alone: a caller's is its session's
	// alone, and an end let go of while its call is kept has no session (call_finish).
	still := make([dynamic]u64, context.temp_allocator) // looked at, and still allowed
	outer: for {
		for &c, i in n.calls {
			key := c.ends[CALLEE].id
			if slice.contains(still[:], key) {
				continue // looked at already
			}
			need := Right.Read if c.own else Right.Call
			allowed := need in device_rights(n, n.keys.device, c.scope)
			for e in c.ends {
				s := node_session(n, e.session)
				if s == nil || s.role == .Open {
					continue
				}
				allowed &&= need in device_rights(n, s.peer, c.scope)
			}
			if !allowed {
				ends := c.ends
				call_end_now(n, i)
				for &e, side in ends {
					call_flow(n, &e, 1 - side, .Fault, {u8(Call_Fault.Denied)})
				}
				continue outer
			}
			append(&still, key)
		}
		return
	}
}

// ---------------------------------------------------------------- links through relays

// Hands a relay a packet of a link to another device present there, by the session with it. False if there
// is no such session, or it has so much to send already that the packet would only wait: as though lost.
node_post_link :: proc(n: ^Node, relay: u32, device: Key32, packet: []byte) -> bool {
	s := node_session(n, relay)
	if s == nil || !s.ready || !s.peer_relay || s.closing || session_backlog_beyond(s, len(packet), LINK_QUEUE) {
		return false
	}
	post(s, device, .Link, packet)
	return true
}

// Whether this device's own way to a relay has so much to send already that a packet of `size` handed to it now
// would only be dropped: then better it waits, unsent. Not when there is no way there at all, as then nothing waits.
// With `flush`, what the session has is first put into the host's pipe, as far as it takes it; without, it is only
// asked, as when the host works out how long it may wait.
node_link_backlogged :: proc(n: ^Node, relay: u32, size: int, flush := true) -> bool {
	s := node_session(n, relay)
	if s == nil || !s.ready || !s.peer_relay || s.closing {
		return false
	}
	return session_backlog_beyond(s, size, LINK_QUEUE) if flush else session_backlog(s) + size > LINK_QUEUE
}

// What a relay holds of signals for a device, beyond which it drops them: enough to keep a fast path full, little
// enough that what is urgent does not wait long behind it. Loss recovery, end to end, makes up the rest.
LINK_QUEUE :: 256 << 10

// A signal's blob, at most: a link's packet through a relay (8192), and what goes with it.
MAX_SIGNAL :: 16 << 10

// Whether a session would have more than `most` queued for its peer, with `more` besides, once what its host's pipe
// takes at once has gone.
@(private)
session_backlog_beyond :: proc(s: ^Session, more, most: int) -> bool {
	if session_backlog(s) + more <= most {
		return false
	}
	if n := s.node; n.host.flush != nil {
		n.host.flush(n.host.data, s)
	}
	return session_backlog(s) + more > most
}

// What is queued for a session's peer and not yet on its way: here, on its lanes, and in its host's pipe.
@(private)
session_backlog :: proc(s: ^Session) -> int {
	queued := len(s.out) - s.sent
	for l in s.lanes {
		queued += len(l.out) - l.sent
	}
	if n := s.node; n.host.backlog != nil {
		queued += n.host.backlog(n.host.data, s)
	}
	return queued
}

@(private)
post :: proc(s: ^Session, to: Key32, kind: Post, blob: []byte) {
	if s.narrowed {
		return // dropped, as a router would: what matters is sent again, once the roster taken is kept
	}
	to := to
	flush_changes(s)
	cells_close(s)
	at := frame_begin(&s.out, .Signal)
	append(&s.out, ..to[:])
	write_u8(&s.out, u8(kind))
	append(&s.out, ..blob)
	frame_end(&s.out, at)
}

// Tells local clients which devices can be reached: this one first, then the rest, each with whom the roster says it
// belongs to. Each once, and only members not let go of: what a relay says is of members alone (on_presence), but the
// roster may have let one go since, and so is every other peer, so a frame never says more than the roster does, which is
// held short of MAX_FRAME; and it is not let past it, should that ever be otherwise. Who they are is made out once, whatever
// the number of clients, by a map of the roster's members rather than a pass over them for each device.
@(private)
reach_tell :: proc(n: ^Node, only: ^Session = nil) {
	if n.keys == nil {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	members := make(map[Key32][]byte, len(n.roster.members), context.temp_allocator) // to the subject of each
	for &m in n.roster.members {
		if member_active(&m) {
			members[m.device] = m.subject
		}
	}
	devices := make([dynamic]Key32, 0, len(members) + 1, context.temp_allocator)
	append(&devices, n.keys.device)
	seen := make(map[Key32]struct{}, len(members) + 1, context.temp_allocator)
	seen[n.keys.device] = {}
	reach := proc(devices: ^[dynamic]Key32, seen: ^map[Key32]struct{}, members: map[Key32][]byte, device: Key32) {
		if device not_in seen^ && device in members {
			seen[device] = {}
			append(devices, device)
		}
	}
	for s in n.sessions {
		if !s.ready || s.role != .Peer {
			continue
		}
		if !s.peer_relay {
			reach(&devices, &seen, members, s.peer)
		}
		for device in s.online {
			reach(&devices, &seen, members, device)
		}
	}
	for to in n.sessions {
		if to.role != .Open || !to.ready || (only != nil && to != only) {
			continue
		}
		cells_close(to)
		at := frame_begin(&to.out, .Presence)
		for device in devices {
			device := device
			subject := members[device] // nothing for this one, should the roster not have it
			if len(to.out) - at + 32 + 9 + len(subject) > MAX_FRAME - 16 {
				break
			}
			append(&to.out, ..device[:])
			write_bytes(&to.out, subject)
		}
		frame_end(&to.out, at)
	}
}
