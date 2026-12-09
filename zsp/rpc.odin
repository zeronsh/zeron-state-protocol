package zsp

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

CALL_WINDOW :: 256 << 10
MAX_CALLS :: 4096
MAX_SESSION_CALLS :: 1024
CALL_BACKLOG :: 16 * CALL_WINDOW
MAX_METHOD :: 255
MAX_SERVED :: 256
MAX_FLOW :: 1024

Flow :: enum u8 {
	Data   = 0,
	End    = 1,
	Fault  = 2,
	Cancel = 3,
	Credit = 4,
}

Call_Fault :: enum u8 {
	Cancelled   = 0,
	Denied      = 1,
	Unreachable = 2,
	Unserved    = 3,
	Lost        = 4,
	Overrun     = 5,
	Busy        = 6,
}

@(private)
CALLER :: 0
@(private)
CALLEE :: 1

@(private)
SELF :: max(u32)

@(private)
End :: struct {
	host:    bool,
	session: u32,
	lane:    u64,
	id:      u64,
	ended:   bool,
	granted: int,
	held:    [dynamic]byte,
}

@(private)
Call :: struct {
	ends:    [2]End,
	scope:   Scope,
	own:     bool,
	urgency: u8,
	ending:  bool,
}

@(private)
Serving :: struct {
	session: u32,
	scope:   Scope,
	method:  string,
}

@(private)
Post :: enum u8 {
	Plain = 0,
	Link  = 7,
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

@(private)
on_serve :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	scope, scoped := read_scope(r)
	on := read_u8(r) == 1
	method := string(read_bytes(r))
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
		return
	}
	if served >= MAX_SERVED {
		r.bad = true
		return
	}
	append(&n.serving, Serving{s.id, scope, strings.clone(method)})
}

@(private)
on_call :: proc(s: ^Session, r: ^Reader, lane: ^Lane = nil) {
	n := s.node
	id := read_varint(r)
	device := read_key32(r)
	scope, scoped := read_scope(r)
	method := string(read_bytes(r))
	who := read_bytes(r)
	local := s.role == .Open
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
	begun := 0
	for c in n.calls {
		if c.ends[CALLER].session == from.session {
			if c.ends[CALLER].id == id {
				r.bad = true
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

@(private)
call_out :: proc(n: ^Node, c: ^Call, device: Key32, method: string, who, body: []byte) -> Maybe(Call_Fault) {
	to := &c.ends[CALLEE]
	direct := call_session(n, device)
	if direct == nil && n.host.reach != nil {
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
	flush_changes(p)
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

Caller_Info :: struct {
	device: Key32,
	local:  ^Session,
	who:    []byte,
}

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
		flush_changes(s)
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

@(private, require_results)
read_scope :: proc(r: ^Reader) -> (Scope, bool) {
	v := read_varint(r)
	return Scope(v), v <= u64(max(Scope))
}

@(private)
call_backlogged :: proc(s: ^Session, more: int) -> bool {
	return session_backlog_beyond(s, len(s.calls_held) + more + 64, CALL_BACKLOG)
}

@(private)
device_vouches :: proc(n: ^Node, device: Key32, scope: Scope) -> bool {
	return .Vouch in device_rights(n, device, scope)
}

device_rights :: proc(n: ^Node, device: Key32, scope: Scope) -> Rights {
	m := roster_member(&n.roster, device)
	return member_rights(m, scope) if m != nil else {}
}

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
	fault_byte: [1]byte
	#partial switch kind {
	case .Credit:
		credit := Reader{buf = payload}
		_ = read_varint(&credit)
		r.bad = credit.bad || credit.pos != len(payload)
	case .Fault:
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
}

@(private)
flow_pass :: proc(n: ^Node, i: int, side: int, kind: Flow, payload: []byte) {
	payload := payload
	c := &n.calls[i]
	if c.ending {
		return
	}
	from, to := &c.ends[side], &c.ends[1 - side]
	over := false
	switch kind {
	case .Data:
		if from.ended || len(payload) == 0 {
			return
		}
		from.granted -= len(payload)
		if from.granted < 0 || len(payload) > CALL_WINDOW {
			call_finish(n, i, {true, true}, .Fault, {u8(Call_Fault.Overrun)})
			return
		}
	case .End:
		if from.ended || len(payload) != 0 {
			return
		}
		from.ended = true
		over = to.ended
	case .Fault, .Cancel:
		over = true
	case .Credit:
		credit := Reader{buf = payload}
		was := to.granted
		to.granted = min(to.granted + int(min(read_varint(&credit), 16 * CALL_WINDOW)), 16 * CALL_WINDOW)
		if to.granted <= was {
			return
		}
		w := make([dynamic]byte, 0, 10, context.temp_allocator)
		write_varint(&w, u64(to.granted - was))
		payload = w[:]
	case:
		return
	}
	if over && call_held(n, to) != nil {
		c.ending = true
		call_flow(n, to, side, kind, payload)
		return
	}
	told := to^
	if over {
		call_end_now(n, i)
	}
	call_flow(n, &told, side, kind, payload)
}

@(private)
call_finish :: proc(n: ^Node, i: int, tell: [2]bool, kind: Flow, payload: []byte) {
	c := &n.calls[i]
	was_ending := c.ending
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
	told: [2]End
	telling: [2]bool
	for side in 0 ..< 2 {
		e := &c.ends[side]
		if tell[side] && call_held(n, e) != nil {
			if !was_ending {
				call_flow(n, e, 1 - side, kind, payload)
			}
			continue
		}
		if tell[side] && !was_ending {
			told[side], telling[side] = e^, true
			told[side].held = {}
		}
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

@(private)
GONE :: SELF - 1

@(private)
call_end_now :: proc(n: ^Node, i: int) {
	c := n.calls[i]
	unordered_remove(&n.calls, i)
	call_over(n, &c)
	call_free(&c)
}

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

@(private)
call_held :: proc(n: ^Node, to: ^End) -> ^[dynamic]byte {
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

@(private)
calls_unheld :: proc(n: ^Node) {
	defer n.holding = false
	for &c in n.calls {
		for &e in c.ends {
			if len(e.held) == 0 {
				continue
			}
			if s := node_session(n, e.session); s != nil && !s.closing {
				flush_changes(s)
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
	#reverse for c, i in n.calls {
		if c.ending {
			call_end_now(n, i)
		}
	}
}

@(private)
session_narrowed :: proc(n: ^Node, id: u32) -> bool {
	s := node_session(n, id)
	return s != nil && s.narrowed
}

@(private)
roster_rights :: proc(r: ^Roster, device: Key32, scope: Scope) -> Rights {
	m := roster_member(r, device)
	return member_rights(m, scope) if m != nil else {}
}

@(private)
calls_out :: proc(s: ^Session) -> ^[dynamic]byte {
	if !s.ready {
		return &s.calls_held
	}
	cells_close(s)
	return &s.out
}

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

@(private)
calls_lost :: proc(n: ^Node, session: u32, lane: u64 = 0) {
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

@(private)
rpc_roster_changed :: proc(n: ^Node) {
	if n.keys == nil {
		return
	}
	still := make([dynamic]u64, context.temp_allocator)
	outer: for {
		for &c, i in n.calls {
			key := c.ends[CALLEE].id
			if slice.contains(still[:], key) {
				continue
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

node_post_link :: proc(n: ^Node, relay: u32, device: Key32, packet: []byte) -> bool {
	s := node_session(n, relay)
	if s == nil || !s.ready || !s.peer_relay || s.closing || session_backlog_beyond(s, len(packet), LINK_QUEUE) {
		return false
	}
	post(s, device, .Link, packet)
	return true
}

node_link_backlogged :: proc(n: ^Node, relay: u32, size: int, flush := true) -> bool {
	s := node_session(n, relay)
	if s == nil || !s.ready || !s.peer_relay || s.closing {
		return false
	}
	return session_backlog_beyond(s, size, LINK_QUEUE) if flush else session_backlog(s) + size > LINK_QUEUE
}

LINK_QUEUE :: 256 << 10

MAX_SIGNAL :: 16 << 10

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
		return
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

@(private)
reach_tell :: proc(n: ^Node, only: ^Session = nil) {
	if n.keys == nil {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	members := make(map[Key32][]byte, len(n.roster.members), context.temp_allocator)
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
			subject := members[device]
			if len(to.out) - at + 32 + 9 + len(subject) > MAX_FRAME - 16 {
				break
			}
			append(&to.out, ..device[:])
			write_bytes(&to.out, subject)
		}
		frame_end(&to.out, at)
	}
}
