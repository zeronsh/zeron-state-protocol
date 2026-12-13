package zsp

import "base:runtime"
import "core:crypto"
import "core:container/avl"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

VERSION :: 1
OUT_HIGH :: 64 << 10
OUT_LIVE :: 16 << 10
LIVE_OWED :: 32 << 10
CELLS_FRAME :: 16 << 10
RECON_FRAME :: 128 << 10
WANT_FRAME :: 64 << 10
CELL_LISTED :: 2 + size_of(Stamp)
TASKS_HELD :: 4096
TASKS_MAX :: 8 * MAX_INTERESTS
WANT_HELD :: 2048
MAX_LIVE :: 64 << 10
MAX_LIVE_OPEN :: MAX_LIVE - 128
TYPING_KEPT :: 64
TYPING_BYTES :: 16 << 10
TYPING_MS :: 10_000
LIVE_LATE :: 60 << 26
LIST_MAX :: 32
FANOUT :: 16
MAX_REFUSED :: 4096
MAX_STALLED :: 4 * MAX_FRAME
INPUT_SLACK :: 64 << 10
MAX_HELLO :: 8 << 10
MAX_UNREADY_HELD :: 12 << 20

Role :: enum u8 {
	Peer,
	Open,
	Calls,
}

Fault :: enum u8 {
	None      = 0,
	Malformed = 1,
	Denied    = 2,
	Version   = 3,
	Failed    = 4,
	Clock     = 5,
}

Session :: struct {
	node:      ^Node,
	id:        u32,
	from:      u32,
	role:      Role,
	initiator: bool,
	peer:      Key32,
	relay:     bool,
	standby:   bool,
	admitted:  bool,
	held:      bool,
	peer_full: bool,
	peer_relay: bool,
	void_told: map[Id][3]u64,
	void_asked: map[Id]u64,
	peer_serial: u64,
	peer_held:   u64,
	told_lost:   u64,
	told_first:  u64,
	promised:  u64,
	wait_serial: u64,
	narrowed:  bool,
	narrowed_at: u64,
	judged:    u64,
	credential: []byte,
	grants:    [dynamic]Grant,
	greeted:   bool,
	accepted:  bool,
	ready:     bool,
	fault:     Fault,
	closing:   bool,
	roots:     [dynamic]Scope,
	roots_gen: u64,
	roots_due: int,
	roots_level: [dynamic]Scope,
	settled:   bool,
	told:      bool,
	level_at:  u64,
	refused_out: bool,
	acked_out: u64,
	hushed:    u64,
	paused:    bool,

	input:     [dynamic]byte,
	busy:      bool,
	stalled:   bool,
	recompare: bool,
	typing_due: bool,
	live_owed:  [dynamic]byte,
	part:       [dynamic]byte,
	part_whole: bool,
	echoes:     [dynamic]u64,
	out_next:   u64,
	out_floor:  u64,
	bulk_more:  int,
	counts_due: bool,
	out:       [dynamic]byte,
	sent:      int,
	tasks:     [dynamic]Task,
	task_head: int,
	first:     [dynamic]Task,
	first_head: int,
	peer_tasks: int,
	in_first:  bool,
	hurried:   [dynamic]u64,
	compares:  u64,
	said_names, heard_names: [dynamic]u64,
	queued:    [2]map[Id]Queued,
	fills:     [2][dynamic]int,
	fills_head: [2]int,
	fill_index: [2]avl.Tree(Fill_Entry),
	fill_ready: bool,
	fill_stale: [2]bool,
	fill_gen:   u64,
	restart_at: int,
	hurrying:  bool,
	cells:     Cells_Frame,
	cursor:    u64,
	missed:    bool,
	atomic:    bool,
	lag:       Lag,
	watches:   [dynamic]Watch,
	seq_out:   u64,
	seq_in:    u64,
	ack_at:    u64,
	acked_in:  u64,
	ack_prior: struct {
		seq, at: u64,
		refused: int,
		cells:   int,
	},
	refused:   [dynamic]Id,
	refused_cells: [dynamic]u64,
	unacked:   [dynamic]Unacked,
	reoffer:   [dynamic]Id,
	owed:      [dynamic]u64,
	online:    [dynamic]Key32,
	as:        string,
	authors:   map[Author]u32,
	next_author: u32,
	wants_authors: bool,
	datagram_data: rawptr,
	datagram:  proc(data: rawptr, frame: []byte) -> bool,
	lanes:     [dynamic]^Lane,
	lane_data: rawptr,
	lane_open: proc(data: rawptr, urgency: u8, after: u64) -> (id: u64, ok: bool),
	taken:     u64,
	peer_took: bool,
	took:      u64,
	took_frames: u64,
	took_said: u64,
	took_held: u64,
	took_early: u64,
	early:     bool,
	early_at:  u64,
	early_held: [dynamic]Early_Cells,
	early_bytes: int,
	early_done: bool,
	unit:      Id,
	grouped:   bool,
	acked:     u64,
	took_out:  u64,
	window:    Window,
	lane_held: int,
	calls_held: [dynamic]byte,
	marks:     Marks,
	charged:   int,
	presence_due: bool,
}

Watch :: struct {
	id:     u64,
	lo, hi: Key,
	data:   bool,
	live:   bool,
	level:  bool,
	counts: bool,
	settled: bool,
	before, after: int,
	far:    bool,
	far_before, far_after: int,
	compare: u64,
}

Watch_Flags :: bit_field u8 {
	data:   bool | 1,
	live:   bool | 1,
	back:   bool | 1,
	adopt:  bool | 1,
	known:  bool | 1,
	counts: bool | 1,
	_:      u8   | 2,
}

Synced_Flags :: bit_field u8 {
	settled: bool | 1,
	restart: bool | 1,
	denied:  bool | 1,
	_:       u8   | 5,
}

Hello_Flags :: bit_field u8 {
	full:  bool | 1,
	relay: bool | 1,
	authors: bool | 1,
	calls: bool | 1,
	took:  bool | 1,
	local: bool | 1,
	marks: bool | 1,
	_:     u8   | 1,
}

Task :: struct {
	kind:   enum u8 {
		Row,
		Cell,
		Fill,
		Synced,
	},
	settled: bool,
	restart: bool,
	denied:  bool,
	owed:    bool,
	peer:    bool,
	at:      Key,
	row:     Id,
	watch:   u64,
	lo, hi:  Key,
	before, after: int,
}

Unacked :: struct {
	seq: u64,
	row: Id,
}

@(private)
Cells_Frame :: struct {
	start: int,
	row:   Id,
	held:  int,
	unit:  Id,
}

@(private)
Lag :: struct {
	rough: u64,
	room:  int,
	most:  int,
	wait:  bool,
	waits: bool,
	rows: Lag_Index(Id),
	keys: Lag_Index(Key),
}

@(private)
Lag_Index :: struct($K: typeid) {
	at:   map[K]u64,
	from: u64,
	to:   u64,
	on:   bool,
}

session_open :: proc(n: ^Node, role: Role, initiator: bool, peer: Key32 = {}, credential: []byte = nil, relay := false) -> ^Session {
	s := new(Session)
	s.node = n
	s.id = n.next_id
	n.next_id += 1
	s.role = role
	s.initiator = initiator
	s.peer = peer
	s.relay = relay
	s.credential = slice.clone(credential)
	s.cursor = n.events.next
	session_tag(s)
	append(&n.sessions, s)
	send_hello(s)
	return s
}

session_accept :: proc(s: ^Session, grants: []Grant = nil, as: string = "") {
	if s.accepted || s.closing {
		return
	}
	if len(as) > MAX_AS || !utf8.valid_string(as) {
		session_refuse(s)
		return
	}
	s.accepted = true
	if s.role == .Open {
		append(&s.grants, ..grants)
		s.as = strings.clone(as)
	}
	session_settle_membership(s)
	if !s.busy {
		session_input(s, nil)
	}
}

session_refuse :: proc(s: ^Session) {
	session_fail(s, .Denied)
}

@(require_results)
session_rights :: proc(s: ^Session, scope: Scope) -> Rights {
	return grants_rights(s.grants[:], scope)
}

@(private)
grants_rights :: proc(grants: []Grant, scope: Scope) -> Rights {
	for g in grants {
		if (g.scope == scope || g.scope == 0) && g.until == 0 {
			return g.rights
		}
	}
	return {}
}

@(require_results)
session_subject :: proc(s: ^Session) -> []byte {
	m := roster_member(&s.node.roster, s.peer)
	return m.subject if m != nil else nil
}

@(private)
session_forget :: proc(s: ^Session) {
	n := s.node
	for &it in n.interests {
		for r, i in it.reports {
			if r.session != s.id {
				continue
			}
			unordered_remove(&it.reports, i)
			if len(it.reports) == 0 {
				wanted_tell(n, &it)
			}
			if to := node_session(n, it.session); to != nil {
				for &w in to.watches {
					if w.id == it.watch.id && w.data && len(it.reports) > 0 {
						interest_beyond(n, &it, &w)
					} else if w.id == it.watch.id && w.data && !slice.contains(s.owed[:], it.id) {
						append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = interest_sure(n, &it)})
					}
				}
			}
			break
		}
	}
	owed := slice.clone(s.owed[:], context.temp_allocator)
	clear(&s.owed)
	for id in owed {
		interest_settled(n, id)
	}
}

session_close :: proc(s: ^Session) {
	n := s.node
	for x, i in n.sessions {
		if x == s {
			unordered_remove(&n.sessions, i)
			n.charged -= s.charged
			break
		}
	}
	session_untag(s)
	#reverse for it, i in n.interests {
		if it.session == s.id {
			interest_remove(n, i)
		}
	}
	#reverse for &x, i in n.typing {
		if x.mine && x.session == s.id {
			delete(x.ops)
			unordered_remove(&n.typing, i)
		}
	}
	rpc_session_closed(n, s)
	lanes_destroy(s)
	if q := &n.host.questions; s.role == .Open && q.ended != nil {
		q.ended(q.data, s)
	}
	delete(s.credential)
	delete(s.grants)
	delete(s.roots)
	delete(s.roots_level)
	delete(s.void_told)
	delete(s.void_asked)
	delete(s.input)
	delete(s.out)
	delete(s.calls_held)
	marks_closed(s)
	delete(s.live_owed)
	delete(s.tasks)
	delete(s.watches)
	delete(s.unacked)
	delete(s.lag.rows.at)
	delete(s.lag.keys.at)
	delete(s.reoffer)
	delete(s.first)
	delete(s.hurried)
	delete(s.said_names)
	delete(s.heard_names)
	delete(s.queued[0])
	delete(s.queued[1])
	delete(s.fills[0])
	delete(s.fills[1])
	if s.fill_ready {
		avl.destroy(&s.fill_index[0], false)
		avl.destroy(&s.fill_index[1], false)
	}
	delete(s.refused)
	delete(s.refused_cells)
	early_free(s, 0)
	delete(s.early_held)
	session_forget(s)
	delete(s.owed)
	delete(s.online)
	delete(s.as)
	authors_clear(s)
	delete(s.authors)
	ready := s.ready
	free(s)
	if ready && n.keys == nil {
		presence_send(n)
	}
	node_balance(n)
	reach_tell(n)
}

@(private)
session_fail :: proc(s: ^Session, f: Fault) {
	session_end(s, f, say = true)
}

@(private)
session_end :: proc(s: ^Session, f: Fault, say: bool) {
	if s.fault != .None {
		return
	}
	s.fault = f
	s.closing = true
	was := s.ready
	s.ready = false
	if say {
		cells_close(s)
		scan(s)
		if s.marks.on && s.marks.begun {
			s.marks.error_at, s.marks.error_due = session_made(s), true
		}
		at := out_begin(s, .Error)
		write_u8(&s.out, u8(f))
		frame_end(&s.out, at)
	}
	if was {
		if s.node.keys == nil {
			presence_send(s.node)
		}
		reach_tell(s.node)
	}
}

session_promote :: proc(s: ^Session) -> bool {
	s.standby = false
	if s.held && !s.closing && !s.narrowed {
		s.held = false
		session_authorize(s)
	}
	return session_input(s, nil)
}

PEER_TAG :: u32(1) << 31

@(private)
session_tag :: proc(s: ^Session) {
	n := s.node
	if !session_dialled_relay(s) {
		s.from = s.id
		return
	}
	if t, ok := &n.peers[s.peer]; ok {
		t.users += 1
		s.from = t.tag
		return
	}
	n.next_tag += 1
	s.from = PEER_TAG | n.next_tag
	n.peers[s.peer] = {s.from, 1}
}

@(private)
session_untag :: proc(s: ^Session) {
	n := s.node
	if !session_dialled_relay(s) {
		return
	}
	if t, ok := &n.peers[s.peer]; ok {
		t.users -= 1
		if t.users <= 0 {
			delete_key(&n.peers, s.peer)
		}
	}
}

@(private)
session_held_most :: proc(s: ^Session) -> int {
	n := s.node
	switch {
	case !s.greeted:
		return MAX_HELLO + 16
	case s.ready || s.role != .Peer || s.initiator || s.promised > n.roster.serial || n.roster.serial == 0:
		return MAX_FRAME + 16
	}
	return MAX_HELLO + 16
}

@(private)
session_dialled_relay :: proc(s: ^Session) -> bool {
	return s.role == .Peer && s.initiator && s.relay
}

session_input :: proc(s: ^Session, bytes: []byte) -> bool {
	if s.closing {
		return false
	}
	s.busy = true
	defer s.busy = false
	s.took += u64(len(bytes))
	bytes := bytes
	if len(s.input) > 0 {
		need := len(s.input) + len(bytes)
		if need > cap(s.input) {
			most := MAX_STALLED - s.early_bytes if s.stalled || session_held(s) else session_held_most(s)
			reserve(&s.input, need if need > most else min(max(cap(s.input) * 2, need), most))
		}
		append(&s.input, ..bytes)
		bytes = s.input[:]
	}
	used := 0
	stalled, held := false, false
	frames: for !s.closing && (s.accepted || !s.greeted) {
		r := Reader{buf = bytes[used:]}
		n := read_varint(&r)
		if r.bad {
			if len(bytes) - used >= 10 {
				session_fail(s, .Malformed)
			}
			break
		}
		if n == 0 || n > MAX_FRAME || (!s.greeted && n > MAX_HELLO) {
			session_fail(s, .Malformed)
			break
		}
		if int(n) > len(r.buf) - r.pos {
			break
		}
		frame := r.buf[r.pos:][:n]
		if s.greeted && !s.admitted {
			#partial switch Message(frame[0]) {
			case .Error:
			case .Hello:
				if s.standby {
					session_fail(s, .Malformed)
					break frames
				}
			case:
				s.admitted = true
			}
		}
		if s.standby && s.admitted {
			stalled = true
			break frames
		}
		if s.ready && s.judged != s.node.roster.serial {
			session_authorize(s)
			if s.closing {
				break frames
			}
		}
		kind := part_kind(s, frame)
		if session_held(s) && kind != .Error && kind != .Mark && kind != .Part && (s.role == .Open || kind != .Roster) {
			held = true
			break frames
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if !frame_step(s, frame) || s.early {
			stalled = true
			break
		}
		if s.peer_tasks > TASKS_MAX {
			session_fail(s, .Failed)
			break
		}
		if Message(frame[0]) == .Took {
			s.took_frames += u64(r.pos + int(n))
		}
		used += r.pos + int(n)
	}
	s.stalled = stalled
	held ||= session_held(s)
	rest := bytes[used:]
	if !s.closing {
		s.took_held = took_held(rest)
		s.took_early = u64(len(rest)) - min(s.took_held, u64(len(rest))) if s.early else 0
	}
	most := MAX_STALLED - s.early_bytes if stalled || held else session_held_most(s)
	if len(rest) > most {
		session_fail(s, .Failed if stalled || held else .Malformed)
	}
	if !s.closing && !s.ready && s.role == .Peer && !s.initiator && s.greeted && len(rest) > 0 && most > MAX_HELLO + 16 {
		r := Reader{buf = rest}
		_ = read_varint(&r)
		if !held && !r.bad && r.pos < len(rest) && Message(rest[r.pos]) != .Roster && Message(rest[r.pos]) != .Mark {
			session_fail(s, .Denied)
		}
		all := len(rest)
		for x in s.node.sessions {
			if x != s && !x.ready && x.role == .Peer && !x.initiator {
				all += cap(x.input)
			}
		}
		if all > MAX_UNREADY_HELD {
			session_fail(s, .Failed)
		}
	}
	if s.closing {
		clear(&s.input)
	} else if len(s.input) > 0 {
		copy(s.input[:], rest)
		resize(&s.input, len(rest))
	} else {
		append(&s.input, ..rest)
	}
	if len(s.input) == 0 && cap(s.input) > 4096 || cap(s.input) + s.early_bytes > MAX_STALLED {
		shrink(&s.input)
	} else if cap(s.input) > 4 * (len(s.input) + INPUT_SLACK) {
		shrink(&s.input, len(s.input) + INPUT_SLACK)
	}
	s.busy = false
	if s.ready && len(s.lanes) > 0 {
		lanes_take(s)
	}
	return !s.closing
}

@(private)
live_owed_clear :: proc(s: ^Session) {
	clear(&s.live_owed)
	if cap(s.live_owed) > 4096 {
		shrink(&s.live_owed)
	}
}

@(private)
live_give :: proc(s: ^Session) {
	if len(s.out) - s.sent > OUT_LIVE {
		return
	}
	if len(s.live_owed) > 0 {
		cells_close(s)
		append(&s.out, ..s.live_owed[:])
		live_owed_clear(s)
	}
	if s.typing_due {
		s.typing_due = false
		typing_give(s)
	}
}

@(private)
replies_owed :: proc(s: ^Session, between_steps := false) -> int {
	owed := len(s.said_names) - len(s.heard_names)
	if between_steps && len(s.heard_names) > 0 {
		had := make(map[u64]int, len(s.heard_names), context.temp_allocator)
		for name in s.heard_names {
			had[name] += 1
		}
		kept := 0
		for name in s.said_names {
			if had[name] > 0 {
				had[name] -= 1
			} else {
				s.said_names[kept] = name
				kept += 1
			}
		}
		resize(&s.said_names, kept)
		clear(&s.heard_names)
	}
	return owed
}

@(require_results)
session_output :: proc(s: ^Session) -> []byte {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if s.node.failed {
		return nil
	}
	_ = replies_owed(s, between_steps = true)
	if len(s.early_held) > 0 && !s.busy && !s.closing && s.node.now >= s.early_held[0].at {
		early_take(s)
	}
	if s.early && !s.busy && !s.closing && s.node.now >= s.early_at {
		session_input(s, nil)
	}
	if s.ready && !s.closing && !s.narrowed && s.judged == s.node.roster.serial {
		pump(s)
	}
	presence_give(s)
	error_first(s)
	scan(s, expand = true)
	echoes_put(s)
	return session_sayable(s)
}

@(private)
session_sayable :: proc(s: ^Session) -> []byte {
	out := s.out[s.sent:]
	switch {
	case s.role == .Open && s.wait_serial > s.node.roster.serial:
		return nil
	case s.narrowed:
		return out[:min(u64(len(out)), s.narrowed_at - min(s.narrowed_at, s.taken))]
	}
	return out
}

session_held :: proc(s: ^Session) -> bool {
	n := s.node
	if n.staged == nil || !s.greeted || !s.accepted {
		return false
	}
	if s.narrowed {
		return true
	}
	if s.role == .Open {
		return s.wait_serial > n.roster.serial
	}
	return max(s.peer_serial, s.promised) > n.roster.serial
}

session_queued :: proc(s: ^Session) -> []byte {
	if s.node.failed {
		return nil
	}
	cells_close(s)
	return session_sayable(s)
}

session_sent :: proc(s: ^Session, n: int) {
	out_boundary(s)
	for s.out_next < s.taken + u64(n) {
		r := Reader{buf = s.out[s.sent + int(s.out_next - s.taken):]}
		size := read_varint(&r)
		if r.bad || size == 0 {
			s.out_next = s.taken + u64(n)
			break
		}
		s.out_next += u64(r.pos) + size
	}
	s.sent += n
	s.taken += u64(n)
	window_sent(s)
	marks_sent(s)
	if s.sent == len(s.out) {
		s.sent = 0
		clear(&s.out)
		if cap(s.out) > 4096 {
			shrink(&s.out)
		}
	} else if s.sent > OUT_HIGH && s.sent >= len(s.out) - s.sent {
		resize(&s.out, copy(s.out[:], s.out[s.sent:]))
		s.sent = 0
	}
}

@(private)
session_frame :: proc(s: ^Session, frame: []byte) -> Fault {
	n := s.node
	r := Reader{buf = frame[1:]}
	type := Message(frame[0])
	if !s.greeted && type != .Hello {
		return .Malformed
	}
	if len(s.part) > 0 && !s.part_whole && type != .Part && type != .Mark && type != .Error {
		return .Malformed
	}
	early := type == .Mark && (s.marks.on || s.peer_relay) || type == .Part
	if !s.ready && type != .Hello && type != .Roster && type != .Error && !early {
		return .Denied
	}
	if s.role == .Calls && type != .Hello && type != .Roster && type != .Call && type != .Flow && type != .Error {
		return .Malformed
	}
	#partial switch type {
	case .Hello:
		return on_hello(s, &r)
	case .Roster:
		return on_roster(s, &r)
	case .Watch:
		on_watch(s, &r)
	case .Unwatch:
		id := read_varint(&r)
		if r.bad {
			break
		}
		watched := false
		for w in s.watches {
			if w.id == id {
				watched = true
				break
			}
		}
		if watched {
			if !flush_changes(s) {
				return .None
			}
			on_unwatch(s, id)
		}
	case .Recon:
		on_recon(s, &r)
	case .Want:
		on_want(s, &r)
	case .Cells:
		on_cells(s, &r)
	case .Ack:
		on_ack(s, &r)
	case .Live:
		on_live(s, &r)
	case .Synced:
		on_synced(s, &r)
	case .Signal:
		on_signal(s, &r)
	case .Presence:
		if fault := on_presence(s, &r); fault != .None {
			return fault
		}
	case .Error:
		code := read_u8(&r)
		session_end(s, Fault(code) if code <= u8(max(Fault)) else .None, say = false)
	case .Serve:
		on_serve(s, &r)
	case .Call:
		on_call(s, &r)
	case .Flow:
		on_flow(s, &r)
	case .Took:
		on_took(s, &r)
	case .Mark:
		on_mark(s, &r)
	case .Part:
		return on_part(s, frame[1:])
	case:
		if q := &n.host.questions; frame[0] >= QUESTION && s.role == .Open && q.asked != nil {
			return .None if q.asked(q.data, s, frame[0], frame[1:]) else .Malformed
		}
		return .None
	}
	return .Malformed if r.bad else .None
}

@(private)
send_hello :: proc(s: ^Session) {
	n := s.node
	at := frame_begin(&s.out, .Hello)
	write_u8(&s.out, VERSION)
	write_u8(&s.out, u8(Hello_Flags{full = n.full && !n.becoming && s.role != .Calls, relay = n.keys == nil, calls = s.role == .Calls, took = s.role == .Peer, local = n.local, marks = s.role == .Peer && n.keys != nil}))
	append(&s.out, ..n.space[:])
	write_varint(&s.out, n.roster.serial)
	write_bytes(&s.out, s.credential)
	frame_end(&s.out, at)
	s.out_next = max(s.out_next, session_made(s))
}

@(require_results)
hello_flags :: proc(message: []byte) -> (flags: Hello_Flags, ok: bool) {
	r := Reader{buf = message}
	frame := read_bytes(&r)
	if r.bad || len(frame) < 3 || Message(frame[0]) != .Hello {
		return
	}
	return Hello_Flags(frame[2]), true
}

@(private)
on_hello :: proc(s: ^Session, r: ^Reader) -> Fault {
	n := s.node
	if s.greeted {
		return .Malformed
	}
	if read_u8(r) != VERSION {
		return .Version
	}
	flags := Hello_Flags(read_u8(r))
	s.wants_authors = flags.authors && s.role == .Open
	space := read_key32(r)
	s.promised = read_varint(r)
	s.peer_serial = min(s.promised, n.roster.serial)
	credential := read_bytes(r)
	if r.bad {
		return .Malformed
	}
	s.greeted = true
	if s.role != .Open && (space != n.space || n.local) {
		return .Denied
	}
	if s.role == .Open && flags.local != n.local {
		return .Denied
	}
	if flags.calls != (s.role == .Calls) {
		return .Denied
	}
	s.peer_full = flags.full && s.role == .Peer
	s.peer_took = flags.took && s.role == .Peer
	if n.marks_needed && s.role == .Peer {
		if !flags.marks {
			return .Version
		}
		s.marks.on = true
		marks_begin(s)
		peer_sessions_bound(s)
	}
	s.peer_relay = s.relay && flags.relay
	if s.relay != s.peer_relay {
		return .Denied
	}
	switch {
	case s.initiator && s.role != .Open:
		session_accept(s)
	case n.host.authenticate != nil:
		n.host.authenticate(n.host.data, s, credential)
	case s.role != .Open:
		session_accept(s)
	case:
		return .Denied
	}
	return .None
}

@(private)
session_settle_membership :: proc(s: ^Session) {
	n := s.node
	if n.staged != nil && staged_narrows(n, s) {
		session_narrow(s)
		if s.role != .Open {
			send_roster(s)
		}
		return
	}
	if s.role == .Open {
		if n.keys == nil {
			session_fail(s, .Denied)
			return
		}
		session_authorize(s)
		return
	}
	send_roster(s)
	if s.promised <= n.roster.serial && n.roster.serial != 0 {
		session_authorize(s)
	}
}

session_waited :: proc(s: ^Session) -> bool {
	return s.greeted && s.accepted && !s.ready && s.node.roster.serial == 0 && s.promised == 0
}

@(private)
send_roster :: proc(s: ^Session) {
	send_roster_of(s, &s.node.roster)
}

@(private)
send_roster_of :: proc(s: ^Session, r: ^Roster) {
	if s.role == .Open {
		return
	}
	if s.peer_serial >= r.serial {
		send_lineage(s)
		return
	}
	s.peer_serial = r.serial
	send_roster_of_bytes(s, r)
	send_lineage(s)
}

@(private)
send_lineage :: proc(s: ^Session) {
	n := s.node
	held := max(s.peer_held, s.promised)
	if s.role != .Peer || !s.ready || s.closing || held == 0 {
		return
	}
	if r := &n.roster; r.serial != 0 && r.serial & SERIAL_R2 == 0 && held & SERIAL_R2 != 0 && serial_term(r.serial) >= serial_term(held) {
		send_told(s, r, &s.told_first)
	}
	lost := &n.lost
	switch {
	case lost.serial == 0:
	case lost.serial & SERIAL_R2 == 0:
		if held & SERIAL_R2 != 0 && serial_term(lost.serial) >= serial_term(held) {
			send_told(s, lost, &s.told_lost)
		}
	case held & SERIAL_R2 != 0:
		if held > lost.serial {
			send_told(s, lost, &s.told_lost)
		}
	case serial_term(held) == serial_term(lost.serial) && serial_count(held) > lost.base:
		send_told(s, lost, &s.told_lost)
	}
}

@(private)
send_told :: proc(s: ^Session, r: ^Roster, told: ^u64) {
	if told^ != r.serial {
		told^ = r.serial
		send_roster_of_bytes(s, r)
	}
}

@(private)
send_roster_of_bytes :: proc(s: ^Session, r: ^Roster) {
	cells_close(s)
	if roster_later(s, r) {
		return
	}
	if !s.narrowed {
		at := out_begin(s, .Roster)
		append(&s.out, ..r.bytes)
		frame_end(&s.out, at)
		s.out_floor = session_made(s)
		return
	}
	frame: [dynamic]byte
	defer delete(frame)
	at := frame_begin(&frame, .Roster)
	append(&frame, ..r.bytes)
	frame_end(&frame, at)
	out_insert(s, s.narrowed_at, frame[:])
}

@(private)
session_narrow :: proc(s: ^Session) {
	if s.narrowed {
		return
	}
	scan(s)
	cells_close(s)
	s.narrowed = true
	s.narrowed_at = session_produced(s)
}

@(private)
narrowed_release :: proc(s: ^Session) {
	cells_close(s)
	mark := s.sent + int(s.narrowed_at - s.taken)
	r := Reader{buf = s.out[mark:]}
	for r.pos < len(r.buf) {
		frame := read_bytes(&r)
		if r.bad || len(frame) == 0 {
			resize(&s.out, mark)
			s.narrowed = false
			session_fail(s, .Failed)
			return
		}
		#partial switch Message(frame[0]) {
		case .Roster:
			if s.role != .Open {
				continue
			}
		case .Presence, .Ack, .Took, .Error, .Mark, .Part:
			continue
		case .Watch, .Unwatch, .Want:
			continue
		}
		resize(&s.out, mark)
		s.narrowed = false
		session_fail(s, .Failed)
		return
	}
	s.narrowed = false
}

SAYS_WHOSE :: 0x80
FLOORED :: 0x40

@(private)
send_scopes :: proc(s: ^Session) {
	n := s.node
	cells_close(s)
	at := out_begin(s, .Roster)
	write_u64(&s.out, node_floor(n))
	for &k in n.keys.scopes {
		rights := session_rights(s, k.scope) & device_rights(n, n.keys.device, k.scope)
		if _, may := session_as(s, k.scope); !may {
			rights -= {.Write}
		}
		if _, may := session_as(s, k.scope, call = true); !may {
			rights -= {.Call}
		}
		if rights == {} {
			continue
		}
		write_varint(&s.out, u64(k.scope))
		signed := .Signed in roster_scope(&n.roster, k.scope).flags
		floor := scope_floor(&n.roster, k.scope)
		write_u8(&s.out, transmute(u8)rights | (SAYS_WHOSE if signed else 0) | (FLOORED if floor != 0 else 0))
		append(&s.out, ..k.list_key[:])
		if floor != 0 {
			write_u64(&s.out, floor)
		}
	}
	frame_end(&s.out, at)
}

@(private)
on_roster :: proc(s: ^Session, r: ^Reader) -> Fault {
	n := s.node
	bytes := r.buf[r.pos:]
	if s.role == .Open {
		if adopt, ok := node_complete(n, bytes); ok {
			node_adopt(n, adopt)
			if node_staged_is(n, adopt) {
				s.wait_serial = n.staged.roster.serial
			}
		}
		return .None
	}
	l, ok := roster_lineage(bytes, n.space)
	if !ok {
		return .Malformed
	}
	if !s.ready && l.serial < s.promised {
		return .Malformed
	}
	if lineage_kept(node_lineage(n), l) && !node_lose(n, bytes, l) {
		return .Malformed
	}
	serial := l.serial
	took := false
	if node_staged_is(n, bytes) {
		s.peer_serial = serial
	} else if lineage_follows(node_lineage(n), l) {
		roster, sound := roster_parse(bytes, n.space, node_newest(n))
		if !sound {
			return .Malformed
		}
		s.peer_serial = serial
		node_take(n, roster, passed = true)
		took = true
	} else if serial > s.peer_held {
		if string(bytes) != string(n.roster.bytes) && string(bytes) != string(n.lost.bytes) {
			roster, sound := roster_parse(bytes, n.space, nil)
			roster_destroy(&roster)
			if !sound {
				return .Malformed
			}
		}
		s.peer_serial = min(s.peer_serial, serial)
	}
	s.peer_held = max(s.peer_held, serial)
	if n.staged != nil || took {
		return .None
	}
	if n.keys != nil && !node_member(n) {
		return .Denied
	}
	send_roster(s)
	if !s.ready {
		session_authorize(s)
	}
	return .None
}

@(private)
session_authorize :: proc(s: ^Session) {
	if s.standby {
		s.held = true
		return
	}
	n := s.node
	s.judged = n.roster.serial
	live_owed_clear(s)
	before := slice.clone(s.grants[:], context.temp_allocator)
	if s.role != .Open {
		if n.keys != nil && n.roster.serial != 0 && !node_member(n) {
			session_fail(s, .Denied)
			return
		}
		clear(&s.grants)
		m := roster_member(&n.roster, s.peer)
		switch {
		case m != nil && member_active(m):
			append(&s.grants, ..m.grants)
		case m == nil && s.peer_relay:
			append(&s.grants, Grant{0, {.Read, .Write}, 0, nil})
		case:
			session_fail(s, .Denied)
			return
		}
	}
	#reverse for w in s.watches {
		if .Read not_in session_rights(s, key_scope(w.lo)) || (s.role == .Open && keyring_scope(n.keys, key_scope(w.lo)) == nil) {
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, denied = true})
			on_unwatch(s, w.id)
		}
	}
	if s.role == .Calls {
		s.ready = true
		calls_release(s)
		return
	}
	if s.role == .Open {
		s.ready = true
		send_scopes(s)
		authors_tell(s)
		reach_tell(n, s)
		if n.host.questions.again != nil {
			n.host.questions.again(n.host.questions.data, s)
		}
		return
	}
	if s.ready {
		if !s.paused {
			roots_send(s, afresh = true)
		}
		if n.keys == nil {
			for &it in n.interests {
				scope := key_scope(it.watch.lo)
				if interest_concerns(n, it.session, s) && .Read in session_rights(s, scope) && .Read not_in grants_rights(before, scope) {
					interest_send(s, &it)
				}
			}
		}
		if node_tracks(n) && s.peer_full {
			outbox_send(s)
		}
		send_lineage(s)
		return
	}
	s.ready = true
	send_lineage(s)
	calls_release(s)
	s.cursor, s.missed = n.events.next, false
	roots_send(s)
	if node_tracks(n) && s.peer_full {
		outbox_send(s)
		node_rewant(s)
	}
	for &it in n.interests {
		if interest_concerns(n, it.session, s) {
			interest_send(s, &it)
		}
	}
	if n.keys == nil {
		presence_send(n)
	}
	node_balance(n)
	reach_tell(n)
}

@(private)
ROOT :: u64(1) << 32

@(private)
roots_send :: proc(s: ^Session, afresh := false) {
	n := s.node
	if n.keys == nil || !n.full || !s.peer_full || !(s.initiator || n.becoming) {
		return
	}
	if s.paused && !afresh {
		return
	}
	if afresh {
		roots_drop(s)
	}
	for &k in n.keys.scopes {
		if slice.contains(s.roots[:], k.scope) || .Read not_in session_rights(s, k.scope) {
			continue
		}
		append(&s.roots, k.scope)
		s.roots_due += 1
		s.told = false
		send_watch(s, s.roots_gen * ROOT + u64(k.scope), scope_lo(k.scope), scope_hi(k.scope), {data = true})
	}
	s.settled = s.roots_due == 0
}

@(private)
roots_drop :: proc(s: ^Session) {
	for scope in s.roots {
		send_unwatch(s, s.roots_gen * ROOT + u64(scope))
	}
	clear(&s.roots)
	clear(&s.roots_level)
	s.roots_gen += 1
	s.roots_due = 0
	s.settled = false
	s.told = false
	s.level_at = 0
	s.refused_out = false
}

@(private)
send_watch :: proc(s: ^Session, id: u64, lo, hi: Key, flags: Watch_Flags, limit: u64 = 0) {
	n := s.node
	flags := flags
	sum: Sum
	if flags.data && !flags.adopt && limit == 0 {
		sum = store_range(&n.store, lo, hi)
		flags.known = true
	}
	cells_close(s)
	at := out_begin(s, .Watch)
	write_varint(&s.out, id)
	write_u8(&s.out, u8(flags))
	write_key(&s.out, lo)
	write_key(&s.out, hi)
	write_varint(&s.out, limit)
	if flags.known {
		write_varint(&s.out, u64(sum.count))
		write_pair(&s.out, sum.print)
	}
	frame_end(&s.out, at)
}

@(private)
send_unwatch :: proc(s: ^Session, id: u64) {
	cells_close(s)
	at := out_begin(s, .Unwatch)
	write_varint(&s.out, id)
	frame_end(&s.out, at)
}

@(private)
on_watch :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	id := read_varint(r)
	flags := Watch_Flags(read_u8(r))
	lo, hi := read_key(r), read_key(r)
	limit := read_varint(r)
	theirs: Sum
	if flags.known {
		theirs.count = read_count31(r)
		theirs.print = read_pair(r, Print)
	}
	scope := key_scope(lo)
	standing := len(s.watches)
	for w in s.watches {
		standing -= int(w.id == id)
	}
	if r.bad || !key_less(lo, hi) || key_less(scope_hi(scope), hi) || standing >= (MAX_WATCHES if s.role == .Open else MAX_INTERESTS) {
		r.bad = true
		return
	}
	if .Read not_in session_rights(s, scope) || (s.role == .Open && keyring_scope(n.keys, scope) == nil) {
		queue(s, false, {kind = .Synced, watch = id, lo = lo, hi = hi, denied = true, peer = true})
		return
	}
	asked := [2]Key{lo, hi}
	missed := store_misses(&n.store)
	if limit > 0 && flags.data {
		from, to := tree_prefix(n, n.shelf, lo).count, tree_prefix(n, n.shelf, hi).count
		if u64(to - from) > limit {
			if flags.back {
				lo, _ = tree_select(n, n.shelf, to - int(limit))
			} else {
				hi, _ = tree_select(n, n.shelf, from + int(limit))
			}
		}
	}
	mine: Sum
	recon: Recon_Writer
	same := false
	known := flags.known && restart_pending(s) < 0
	if flags.data && !flags.adopt {
		mine = store_range(&n.store, lo, hi)
		same = known && asked == {lo, hi} && mine == theirs
		if !same && known && !(theirs.count == 0 && s.role == .Open) {
			recon = recon_prepare(s, id, lo, hi, theirs, mine)
		}
	}
	if store_misses(&n.store) != missed {
		return
	}
	first := limit > 0 && limit <= HURRY_LIMIT && flags.data && len(s.hurried) < 64
	for w in s.watches {
		first &&= w.id != id
	}
	for t in s.tasks[s.task_head:] {
		first &&= t.kind != .Synced || t.watch != id
	}
	for t in s.first[s.first_head:] {
		first &&= t.kind != .Synced || t.watch != id
	}
	interested := s.role == .Open || n.keys == nil
	up := Watch{id = id, lo = asked[0], hi = asked[1], data = flags.data, live = flags.live, counts = flags.counts}
	up.data &&= n.keys != nil && !(n.full && limit == 0)
	kept: ^Interest
	if interested {
		for &it in n.interests {
			if it.session == s.id && it.watch.id == id {
				alike := it.watch.lo == up.lo && it.watch.hi == up.hi && it.watch.data == up.data && it.watch.live == up.live
				if alike && it.watch.counts == up.counts && it.limit == limit && it.back == flags.back {
					kept = &it
				}
				break
			}
		}
	}
	on_unwatch(s, id, kept)
	if first {
		append(&s.hurried, id)
	}
	if !s.initiator && id < INTEREST {
		s.settled = false
	}
	w := Watch{id = id, lo = lo, hi = hi, data = flags.data, live = flags.live, counts = flags.counts, compare = recon.id}
	append(&s.watches, w)
	s.typing_due ||= w.live && len(n.typing) > 0

	settled := true
	if kept != nil {
		settled = interest_sure(n, kept)
	} else if interested {
		if it := interest_add(s, up, limit, flags.back); it != nil {
			it.base_lo, it.base_hi = lo, hi
			settled = interest_sure(n, it)
		}
	}
	if !flags.data {
		return
	}
	if flags.adopt {
		queue(s, false, {kind = .Synced, watch = id, lo = lo, hi = hi, settled = settled, peer = true})
		return
	}
	switch {
	case same:
		queue(s, first, {kind = .Synced, watch = id, lo = lo, hi = hi, settled = settled, peer = true})
	case !known || (theirs.count == 0 && s.role == .Open):
		queue(s, first, {kind = .Fill, watch = id, owed = true, lo = lo, hi = hi, peer = true}, {kind = .Synced, watch = id, lo = lo, hi = hi, settled = settled, peer = true})
	case:
		recon_finish(&recon, lo, hi, theirs)
	}
}

HURRY_LIMIT :: 1024

@(private)
queue :: proc(s: ^Session, first: bool, tasks: ..Task) {
	list := &s.first if first else &s.tasks
	for t in tasks {
		if t.kind == .Fill && fill_covers(s, t.lo, t.hi, first) {
			continue
		}
		at := len(list)
		append(list, t)
		if t.peer {
			s.peer_tasks += 1
		}
		#partial switch t.kind {
		case .Row:
			s.queued[int(first)][t.row] = {first, at}
		case .Fill:
			fill_listed(s, first, at)
		}
	}
}

@(private)
fill_listed :: proc(s: ^Session, first: bool, at: int) {
	t := (s.first if first else s.tasks)[at]
	append(&s.fills[int(first)], at)
	fill_index_put(s, first, at, t.lo, t.hi)
}

@(private)
Queued :: struct {
	first: bool,
	at:    int,
}

@(private)
queued_task :: proc(s: ^Session, q: Queued) -> ^Task {
	list, head := s.tasks[:], s.task_head
	if q.first {
		list, head = s.first[:], s.first_head
	}
	return &list[q.at] if q.at >= head && q.at < len(list) else nil
}

@(private)
recon_unfilled :: proc(s: ^Session, w: ^Watch) {
	n := s.node
	hi := w.hi
	for which in 0 ..< 2 {
		for at in fills_pending(s, which == 1) {
			t := queued_task(s, {which == 1, at})
			if t != nil && t.kind == .Fill && t.owed && t.watch == w.id && key_less(t.lo, hi) && !key_less(t.hi, w.hi) {
				hi = t.lo if key_less(w.lo, t.lo) else w.lo
			}
		}
	}
	if key_less(w.lo, hi) {
		w.compare = recon_start(s, w.id, w.lo, hi, {count = 1}, store_range(&n.store, w.lo, hi))
	}
}

@(private)
row_queued :: proc(s: ^Session, row: Id, first: bool) -> bool {
	barrier := restart_pending(s)
	for which in ([]bool{true, false} if !first else []bool{true}) {
		if q, ok := s.queued[int(which)][row]; ok && (barrier < 0 || (!q.first && q.at > barrier)) {
			if t := queued_task(s, q); t != nil && t.kind == .Row && t.row == row && t.lo == {} {
				return true
			}
		}
	}
	return false
}

@(private)
push_row :: proc(s: ^Session, row: Id, first: bool, peer := false) {
	if !row_queued(s, row, first) {
		queue(s, first, {kind = .Row, row = row, peer = peer})
	}
}

@(private)
restart_pending :: proc(s: ^Session) -> int {
	r := s.restart_at
	return r if r >= s.task_head && r < len(s.tasks) && s.tasks[r].kind == .Synced && s.tasks[r].restart else -1
}

@(private)
restart_begun :: proc(s: ^Session, at: int) {
	s.restart_at = at
	if s.fill_ready {
		for &t in s.fill_index {
			if avl.len(&t) > 0 {
				avl.destroy(&t, false)
				s.fill_gen += 1
			}
		}
	}
}

@(private)
queue_begun_again :: proc(s: ^Session, watch: u64, lo, hi: Key) {
	append(&s.tasks, Task{kind = .Synced, watch = watch, lo = lo, hi = hi, restart = true})
	restart_begun(s, len(s.tasks) - 1)
	append(&s.tasks, Task{kind = .Fill, watch = watch, owed = true, lo = lo, hi = hi})
	fill_listed(s, false, len(s.tasks) - 1)
}

@(private)
fills_pending :: proc(s: ^Session, first: bool) -> []int {
	fills, head := &s.fills[int(first)], &s.fills_head[int(first)]
	for head^ < len(fills) {
		if t := queued_task(s, {first, fills[head^]}); t != nil && t.kind == .Fill {
			break
		}
		head^ += 1
	}
	return fills[head^:]
}

@(private)
Fill_Entry :: struct {
	lo, hi: Key,
	at:     int,
}

@(private)
fill_index :: proc(s: ^Session, first: bool) -> ^avl.Tree(Fill_Entry) {
	if !s.fill_ready {
		for &t in s.fill_index {
			avl.init_cmp(&t, proc(a, b: Fill_Entry) -> slice.Ordering {
				a, b := a, b
				if c := key_cmp(&a.lo, &b.lo); c != 0 {
					return .Less if c < 0 else .Greater
				}
				return slice.cmp(a.at, b.at)
			})
		}
		s.fill_ready = true
	}
	which := int(first)
	if s.fill_stale[which] {
		barrier := restart_pending(s)
		s.fill_stale[which] = false
		avl.destroy(&s.fill_index[which], false)
		for at in fills_pending(s, first) {
			if barrier >= 0 && (first || at <= barrier) {
				continue
			}
			if t := queued_task(s, {first, at}); t != nil && t.kind == .Fill {
				fill_index_put(s, first, at, t.lo, t.hi)
			}
		}
	}
	return &s.fill_index[which]
}

@(private)
fill_entry_task :: proc(s: ^Session, first: bool, e: Fill_Entry, head: int) -> ^Task {
	t := queued_task(s, {first, e.at})
	if t == nil || t.kind != .Fill || t.hi != e.hi || (t.lo != e.lo && (e.at != head || key_less(t.lo, e.lo))) {
		return nil
	}
	return t
}

@(private)
fill_walk :: proc(tree: ^avl.Tree(Fill_Entry), lo: Key, after: bool) -> (it: avl.Iterator(Fill_Entry)) {
	at, _, err := avl.find_or_insert(tree, Fill_Entry{lo = lo, at = -1 if after else max(int)})
	if err != nil || at == nil {
		return
	}
	it = avl.iterator_from_pos(tree, at, .Forward if after else .Backward)
	_, _ = avl.iterator_next(&it)
	avl.iterator_remove(&it)
	return
}

@(private)
fill_covers :: proc(s: ^Session, lo, hi: Key, first: bool) -> bool {
	barrier := restart_pending(s)
	for which in ([]bool{true, false} if !first else []bool{true}) {
		if which && barrier >= 0 {
			continue
		}
		tree := fill_index(s, which)
		head := s.first_head if which else s.task_head
		list := s.first[:] if which else s.tasks[:]
		if head > barrier && head < len(list) && list[head].kind == .Fill && !key_less(lo, list[head].lo) && !key_less(list[head].hi, hi) {
			return true
		}
		it := fill_walk(tree, lo, after = false)
		for node in avl.iterator_next(&it) {
			e := node.value
			if fill_entry_task(s, which, e, head) == nil {
				avl.iterator_remove(&it)
			} else if e.at != head {
				if !key_less(e.hi, hi) {
					return true
				}
				break
			}
		}
	}
	return false
}

@(private)
fill_index_put :: proc(s: ^Session, first: bool, at: int, lo, hi: Key) {
	tree := fill_index(s, first)
	head := s.first_head if first else s.task_head
	it := fill_walk(tree, lo, after = true)
	for node in avl.iterator_next(&it) {
		e := node.value
		if fill_entry_task(s, first, e, head) == nil {
			avl.iterator_remove(&it)
		} else if e.at != head && e.at != at {
			if key_less(hi, e.hi) {
				break
			}
			avl.iterator_remove(&it)
			s.fill_gen += 1
		}
	}
	if node, inserted, _ := avl.find_or_insert(tree, Fill_Entry{lo, hi, at}); node != nil && !inserted {
		node.value.hi = hi
	}
}

@(private)
tasks_compact :: proc(s: ^Session, first: bool) {
	list := &s.first if first else &s.tasks
	head := &s.first_head if first else &s.task_head
	if head^ < 64 || 2 * head^ < len(list) {
		return
	}
	n := head^
	copy(list[:], list[n:])
	resize(list, len(list) - n)
	head^ = 0
	fills, fills_head := &s.fills[int(first)], &s.fills_head[int(first)]
	kept := 0
	for at in fills[fills_head^:] {
		if at >= n {
			fills[kept] = at - n
			kept += 1
		}
	}
	resize(fills, kept)
	fills_head^ = 0
	s.fill_stale[int(first)] ||= s.fill_ready
	if !first {
		s.restart_at = s.restart_at - n if s.restart_at >= n else -1
	}
	gone := make([dynamic]Id, context.temp_allocator)
	queued := &s.queued[int(first)]
	for row, &q in queued {
		tasks_compact_work += 1
		if q.at < n {
			append(&gone, row)
		} else {
			q.at -= n
		}
	}
	for row in gone {
		delete_key(queued, row)
	}
}

@(private, thread_local)
tasks_compact_work: int

@(private)
task_done :: proc(s: ^Session) {
	if s.in_first {
		if s.first[s.first_head].peer {
			s.peer_tasks -= 1
		}
		s.first_head += 1
	} else {
		if s.tasks[s.task_head].peer {
			s.peer_tasks -= 1
		}
		s.task_head += 1
	}
}

@(private)
tasks_pending :: proc(s: ^Session) -> int {
	return len(s.tasks) - s.task_head + len(s.first) - s.first_head
}

@(private)
tasks_idle :: proc(s: ^Session) -> bool {
	return s.task_head == len(s.tasks) && s.first_head == len(s.first)
}

@(private)
hurried :: proc(s: ^Session, id: u64) -> bool {
	return slice.contains(s.hurried[:], id)
}

@(private)
on_unwatch :: proc(s: ^Session, id: u64, kept: ^Interest = nil) {
	for w, i in s.watches {
		if w.id == id {
			unordered_remove(&s.watches, i)
			live_owed_clear(s)
			break
		}
	}
	for which in 0 ..< 2 {
		for at in fills_pending(s, which == 1) {
			if t := queued_task(s, {which == 1, at}); t != nil && t.kind == .Fill && t.watch == id {
				t.owed = false
			}
		}
	}
	if i, found := slice.linear_search(s.hurried[:], id); found {
		ordered_remove(&s.hurried, i)
	}
	if (s.role == .Open && id != SHOWN) || s.node.keys == nil {
		for &it, i in s.node.interests {
			if it.session == s.id && it.watch.id == id {
				if &it != kept {
					interest_remove(s.node, i)
				}
				break
			}
		}
	}
}

@(private)
on_synced :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	id := read_varint(r)
	if id < INTEREST {
		if !s.initiator && !n.becoming {
			flags := Synced_Flags(read_u8(r))
			_, _ = read_key(r), read_key(r)
			_, _ = read_varint(r), read_varint(r)
			compared := false
			for &w in s.watches {
				compared ||= w.data && w.id < INTEREST
			}
			if !r.bad && s.peer_full && flags.settled && compared {
				s.settled = true
				node_balance(n)
			}
			return
		}
		if id / ROOT == s.roots_gen && s.roots_due > 0 && slice.contains(s.roots[:], Scope(id % ROOT)) {
			flags := Synced_Flags(read_u8(r))
			if r.bad || flags.restart || !(flags.settled || flags.denied) {
				return
			}
			scope := Scope(id % ROOT)
			if flags.denied {
				for x, i in s.roots {
					if x == scope {
						ordered_remove(&s.roots, i)
						break
					}
				}
			}
			if slice.contains(s.roots_level[:], scope) {
				return
			}
			append(&s.roots_level, scope)
			s.roots_due -= 1
			s.settled = s.roots_due == 0
			node_balance(n)
		}
		return
	}
	flags := Synced_Flags(read_u8(r))
	lo, hi := read_key(r), read_key(r)
	before, after := read_count31(r), read_count31(r)
	if r.bad || !interest_asked(s, id, lo, hi, flags) {
		return
	}
	if !flags.denied {
		interest_bound(s, id, lo, hi, before, after)
	}
	for x, i in s.owed {
		if x == id {
			unordered_remove(&s.owed, i)
			interest_settled(n, id)
			break
		}
	}
}

@(private)
extended :: proc(s: ^Session, w: Watch) -> (below, above: bool) {
	for x in s.watches {
		if x.id != w.id && x.data && key_scope(x.lo) == key_scope(w.lo) {
			below ||= x.hi == w.lo
			above ||= x.lo == w.hi
		}
	}
	return
}

@(private)
report_confirmed :: proc(n: ^Node, it: ^Interest, r: Report, repeated: bool) -> bool {
	if r.relay || repeated || it.asked_limit == 0 || (r.lo == it.asked_lo && r.hi == it.asked_hi) || (it.limit == 0 && r.lo == it.watch.lo && r.hi == it.watch.hi) {
		return true
	}
	return store_range(&n.store, r.lo, r.hi).count >= int(it.asked_limit)
}

@(private)
interest_span :: proc(it: ^Interest) -> (lo, hi: Key, ok: bool) {
	if len(it.reports) == 0 {
		return
	}
	has_relay, has_narrow := false, false
	for r in it.reports {
		has_relay ||= r.relay
		has_narrow ||= r.lo != it.asked_lo || r.hi != it.asked_hi
	}
	for r in it.reports {
		if has_relay {
			if !r.relay {
				continue
			}
		} else if has_narrow && r.lo == it.asked_lo && r.hi == it.asked_hi {
			continue
		}
		if !ok {
			lo, hi, ok = r.lo, r.hi, true
		} else {
			if key_less(r.lo, lo) {
				lo = r.lo
			}
			if key_less(hi, r.hi) {
				hi = r.hi
			}
		}
	}
	return
}

@(private)
interest_apply :: proc(n: ^Node, it: ^Interest, to: ^Session, w: ^Watch, final: bool) {
	if it.limit > 0 {
		if lo, hi, ok := interest_span(it); ok {
			if key_less(lo, it.base_lo) {
				lo = it.base_lo
			}
			if key_less(it.base_hi, hi) {
				hi = it.base_hi
			}
			below, above := extended(to, w^)
			new_lo := lo if !below else w.lo
			new_hi := hi if !above else w.hi
			if key_less(new_lo, new_hi) {
				old_lo, old_hi := w.lo, w.hi
				w.lo, w.hi = new_lo, new_hi
				if key_less(w.lo, old_lo) {
					queue(to, false, {kind = .Fill, watch = w.id, owed = true, lo = w.lo, hi = old_lo})
				}
				if key_less(old_hi, w.hi) {
					queue(to, false, {kind = .Fill, watch = w.id, owed = true, lo = old_hi, hi = w.hi})
				}
				if final {
					it.watch.lo, it.watch.hi, it.limit = w.lo, w.hi, 0
				}
			}
		}
	}
	interest_beyond(n, it, w)
}

@(private)
interest_bound :: proc(s: ^Session, id: u64, lo, hi: Key, before, after: int) {
	n := s.node
	for &it in n.interests {
		if it.id != id || !it.watch.data {
			continue
		}
		to := node_session(n, it.session)
		if to == nil {
			return
		}
		if it.asked_limit == 0 {
			if lo != it.asked_lo || hi != it.asked_hi {
				return
			}
		} else if it.back {
			if hi != it.asked_hi || key_less(lo, it.asked_lo) {
				return
			}
		} else {
			if lo != it.asked_lo || key_less(it.asked_hi, hi) {
				return
			}
		}
		for w in to.watches {
			if w.id == it.watch.id && w.data {
				meet_lo := lo if key_less(w.lo, lo) else w.lo
				meet_hi := hi if key_less(hi, w.hi) else w.hi
				if !key_less(meet_lo, meet_hi) {
					return
				}
			}
		}
		mine: ^Report
		for &r in it.reports {
			if r.session == s.id {
				mine = &r
			}
		}
		if mine != nil && (lo != mine.lo || hi != mine.hi) {
			return
		}
		if mine == nil && it.limit == 0 && (lo != it.watch.lo || hi != it.watch.hi) {
			return
		}
		said := Report{s.id, s.peer_relay, lo, hi, before, after}
		if !report_confirmed(n, &it, said, mine != nil) {
			return
		}
		for w in to.watches {
			if w.id != it.watch.id || !w.data {
				continue
			}
			below, above := extended(to, w)
			if (below && key_less(w.lo, lo)) || (above && key_less(hi, w.hi)) {
				if it.asked_limit > 0 && slice.contains(s.owed[:], id) {
					it.watch.lo, it.watch.hi, it.limit = w.lo, w.hi, 0
					interest_renew(n, &it)
					append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi})
				}
				return
			}
		}
		if mine == nil {
			append(&it.reports, Report{session = s.id})
			mine = &it.reports[len(it.reports) - 1]
		}
		mine^ = said
		owed_here := slice.contains(s.owed[:], id)
		still_waiting := it.waiting - (1 if owed_here else 0)
		if owed_here && still_waiting == 0 {
			return
		}
		for &w in to.watches {
			if w.id != it.watch.id || !w.data {
				continue
			}
			was := w
			interest_apply(n, &it, to, &w, final = still_waiting == 0)
			unchanged := w.lo == was.lo && w.hi == was.hi && w.far == was.far && w.far_before == was.far_before && w.far_after == was.far_after
			ready := w.settled if still_waiting == 0 else w.level
			if ready && !unchanged {
				append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = w.settled && still_waiting == 0})
			}
		}
	}
}

@(private)
interest_beyond :: proc(n: ^Node, it: ^Interest, w: ^Watch) {
	w.far, w.far_before, w.far_after = false, 0, 0
	if len(it.reports) == 0 {
		return
	}
	scope := key_scope(w.lo)
	list := key_list(w.lo)
	local_before := store_range(&n.store, list_lo(list), w.lo).count
	local_after := store_range(&n.store, w.hi, list_hi(list)).count
	has_relay := false
	for r in it.reports {
		has_relay ||= r.relay
	}
	for r in it.reports {
		if has_relay {
			if !r.relay {
				continue
			}
		} else {
			peer := node_session(n, r.session)
			if peer == nil || .Write not_in session_rights(peer, scope) {
				continue
			}
		}
		before := r.before - store_range(&n.store, w.lo, r.lo).count if key_less(w.lo, r.lo) else r.before + store_range(&n.store, r.lo, w.lo).count
		after := r.after - store_range(&n.store, r.hi, w.hi).count if key_less(r.hi, w.hi) else r.after + store_range(&n.store, w.hi, r.hi).count
		w.far = true
		w.far_before = max(w.far_before, before)
		w.far_after = max(w.far_after, after)
	}
	if !w.far {
		return
	}
	w.far_before = 0 if !key_less(list_lo(list), w.lo) else max(w.far_before, local_before)
	w.far_after = 0 if !key_less(w.hi, list_hi(list)) else max(w.far_after, local_after)
}

@(private)
watch_beyond :: proc(n: ^Node, w: ^Watch) -> (before, after: int) {
	if w.far {
		return w.far_before, w.far_after
	}
	list := key_list(w.lo)
	return store_range(&n.store, list_lo(list), w.lo).count, store_range(&n.store, w.hi, list_hi(list)).count
}

@(private)
bound_windows :: proc(s: ^Session) {
	n := s.node
	if s.role != .Open {
		return
	}
	missed := store_misses(&n.store)
	bounds, moved := windows_bounded(s, level = true)
	if store_misses(&n.store) != missed {
		return
	}
	for &w, i in s.watches {
		if moved[i] {
			w.lo, w.hi = bounds[i][0], bounds[i][1]
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi})
		}
	}
}

@(private)
windows_bounded :: proc(s: ^Session, level: bool) -> (bounds: [][2]Key, moved: []bool) {
	n := s.node
	bounds = make([][2]Key, len(s.watches), context.temp_allocator)
	moved = make([]bool, len(s.watches), context.temp_allocator)
	if s.role != .Open {
		return
	}
	for &it in n.interests {
		if it.session != s.id || !it.watch.data || it.limit == 0 || it.waiting == 0 || len(it.reports) > 0 {
			continue
		}
		for &w, i in s.watches {
			if w.id != it.watch.id || !w.data || (level && !w.level) {
				continue
			}
			below, above := extended(s, w)
			if below if it.back else above {
				break
			}
			from, to := tree_prefix(n, n.shelf, w.lo).count, tree_prefix(n, n.shelf, w.hi).count
			if u64(to - from) / 2 > it.limit {
				bounds[i] = {w.lo, w.hi}
				if it.back {
					bounds[i][0], moved[i] = tree_select(n, n.shelf, to - int(it.limit))
				} else {
					bounds[i][1], moved[i] = tree_select(n, n.shelf, from + int(it.limit))
				}
				moved[i] &&= key_less(bounds[i][0], bounds[i][1])
			}
			break
		}
	}
	return
}

@(private)
tell_counts :: proc(s: ^Session) {
	missed := store_misses(&s.node.store)
	beyond := make([][2]int, len(s.watches), context.temp_allocator)
	for &w, i in s.watches {
		if w.counts && w.level && !w.far && .Read in session_rights(s, key_scope(w.lo)) {
			beyond[i][0], beyond[i][1] = watch_beyond(s.node, &w)
		}
	}
	if store_misses(&s.node.store) != missed {
		return
	}
	for &w, i in s.watches {
		if !w.counts || !w.level || w.far || .Read not_in session_rights(s, key_scope(w.lo)) {
			continue
		}
		before, after := beyond[i][0], beyond[i][1]
		if before != w.before || after != w.after {
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = w.settled})
			w.before, w.after = before, after
		}
	}
}

@(private)
interest_settled :: proc(n: ^Node, id: u64) {
	for &it in n.interests {
		if it.id != id {
			continue
		}
		it.waiting -= 1
		to := node_session(n, it.session)
		if it.waiting > 0 || to == nil {
			return
		}
		for &w in to.watches {
			if w.id == it.watch.id && w.data {
				interest_apply(n, &it, to, &w, final = true)
			}
		}
		wanted_tell(n, &it)
		for w in to.watches {
			if w.id == it.watch.id {
				append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = interest_sure(n, &it)})
			}
		}
	}
}

@(private)
interest_asked :: proc(s: ^Session, id: u64, lo, hi: Key, flags: Synced_Flags) -> bool {
	if !s.peer_full || flags.restart || !(flags.settled || flags.denied) {
		return false
	}
	for &it in s.node.interests {
		if it.id != id {
			continue
		}
		if flags.denied {
			return slice.contains(s.owed[:], id)
		}
		scope := key_scope(it.watch.lo)
		if !it.watch.data || !key_less(lo, hi) || key_scope(lo) != scope || key_less(scope_hi(scope), hi) {
			return false
		}
		meet_lo := lo if key_less(it.watch.lo, lo) else it.watch.lo
		meet_hi := hi if key_less(hi, it.watch.hi) else it.watch.hi
		if !key_less(meet_lo, meet_hi) {
			return false
		}
		if slice.contains(s.owed[:], id) {
			return true
		}
		for r in it.reports {
			if r.session == s.id {
				return true
			}
		}
		return false
	}
	return slice.contains(s.owed[:], id)
}

@(private)
interest_sure :: proc(n: ^Node, it: ^Interest) -> bool {
	if it.waiting > 0 {
		return false
	}
	return !it.watch.data || len(it.reports) > 0 || (n.full && !node_fetches(n, key_scope(it.watch.lo)))
}

@(private)
range_has :: proc(w: ^Watch, key: Key) -> bool {
	key := key
	return key_cmp(&w.lo, &key) <= 0 && key_cmp(&key, &w.hi) < 0
}

@(private)
Part :: enum u8 {
	Skip  = 0,
	Print = 1,
	List  = 2,
}

@(private)
Recon_Writer :: struct {
	s:     ^Session,
	id:    u64,
	watch: u64,
	owner: bool,
	buf:   [dynamic]byte,
	skip:  Key,
	skips: bool,
}

@(private)
recon_begin :: proc(s: ^Session, id: u64, owner: bool, lo: Key) -> (w: Recon_Writer) {
	w.s, w.id, w.owner = s, id, owner
	w.buf = make([dynamic]byte, context.temp_allocator)
	write_varint(&w.buf, id << 1 | (1 if owner else 0))
	write_key(&w.buf, lo)
	return
}

@(private)
recon_part :: proc(w: ^Recon_Writer, hi: Key, part: Part) {
	if part == .Skip {
		w.skip, w.skips = hi, true
		return
	}
	if w.skips {
		write_key(&w.buf, w.skip)
		write_u8(&w.buf, u8(Part.Skip))
		w.skips = false
	}
	write_key(&w.buf, hi)
	write_u8(&w.buf, u8(part))
}

@(private)
recon_print :: proc(w: ^Recon_Writer, hi: Key, sum: Sum) {
	recon_part(w, hi, .Print)
	write_varint(&w.buf, u64(sum.count))
	write_pair(&w.buf, sum.print)
}

@(private)
recon_end :: proc(w: ^Recon_Writer) {
	if w.owner && len(w.s.said_names) - len(w.s.heard_names) >= MAX_INTERESTS {
		session_fail(w.s, .Malformed)
		return
	}
	cells_close(w.s)
	at := out_begin(w.s, .Recon)
	append(&w.s.out, ..w.buf[:])
	frame_end(&w.s.out, at)
	if w.owner {
		append(&w.s.said_names, w.id)
	}
}

@(private)
recon_describe :: proc(w: ^Recon_Writer, lo, hi: Key, mine: Sum) {
	n := w.s.node
	if mine.count <= LIST_MAX {
		recon_part(w, hi, .List)
		write_varint(&w.buf, u64(mine.count))
		scan := tree_scan(n, n.shelf, lo, hi)
		prev: Key
		for leaf in tree_next(&scan) {
			write_key_delta(&w.buf, prev, leaf.key)
			write_u64(&w.buf, leaf.val[0])
			prev = leaf.key
		}
		return
	}
	first := tree_prefix(n, n.shelf, lo).count
	from := lo
	for i in 1 ..= FANOUT {
		to := hi
		if i < FANOUT {
			to, _ = tree_select(n, n.shelf, first + mine.count * i / FANOUT)
		}
		recon_print(w, to, store_range(&n.store, from, to))
		from = to
	}
}

@(private)
recon_start :: proc(s: ^Session, watch: u64, lo, hi: Key, theirs: Sum, mine: Sum) -> (name: u64) {
	w := recon_prepare(s, watch, lo, hi, theirs, mine)
	recon_finish(&w, lo, hi, theirs)
	return w.id
}

@(private)
recon_prepare :: proc(s: ^Session, watch: u64, lo, hi: Key, theirs: Sum, mine: Sum) -> (w: Recon_Writer) {
	s.compares += 1
	w = recon_begin(s, s.compares, true, lo)
	w.watch = watch
	if theirs.count != 0 {
		recon_describe(&w, lo, hi, mine)
	}
	return
}

@(private)
recon_finish :: proc(w: ^Recon_Writer, lo, hi: Key, theirs: Sum) {
	if theirs.count == 0 {
		queue(w.s, w.owner && hurried(w.s, w.watch), {kind = .Fill, watch = w.watch, owed = w.owner, lo = lo, hi = hi, peer = true})
	}
	recon_end(w)
}

@(private)
on_recon :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	tag := read_varint(r)
	name, owner_sent := tag >> 1, tag & 1 == 1
	lo := read_key(r)
	scope := key_scope(lo)
	if !r.bad && !owner_sent {
		said, heard := 0, 0
		for x in s.said_names {
			said += int(x == name)
		}
		for x in s.heard_names {
			heard += int(x == name)
		}
		if heard >= said {
			return
		}
		append(&s.heard_names, name)
	}
	if r.bad || .Read not_in session_rights(s, scope) {
		return
	}
	id := name
	asked := lo
	if !owner_sent {
		found := false
		for w in s.watches {
			if w.compare == name && name != 0 {
				id, found, asked = w.id, true, w.hi
			}
		}
		if !found {
			return
		}
	} else {
		asked = asked_of(s, lo)
		if !key_less(lo, asked) {
			out := recon_begin(s, name, false, lo)
			recon_end(&out)
			return
		}
	}
	s.hurrying = !owner_sent && hurried(s, id)
	defer s.hurrying = false
	if r.pos == len(r.buf) && !owner_sent {
		for &w in s.watches {
			if w.id == id {
				queue(s, s.hurrying, {kind = .Synced, watch = id, lo = w.lo, hi = w.hi, settled = true, peer = true})
				w.compare = 0
			}
		}
		return
	}
	out := recon_begin(s, name, !owner_sent, lo)
	out.watch = id
	wants := want_begin(s)
	rest, rests: Key
	put_off := false
	for r.pos < len(r.buf) && !r.bad {
		hi := read_key(r)
		if !key_less(lo, hi) || key_less(scope_hi(scope), hi) {
			r.bad = true
			break
		}
		if key_less(asked, hi) {
			recon_pass(r)
			recon_part(&out, hi, .Skip)
			lo = hi
			continue
		}
		if len(out.buf) > RECON_FRAME || s.peer_tasks > TASKS_HELD {
			if !put_off {
				put_off = true
				rest = lo
			}
			if recon_pass(r) {
				rests = hi
			}
			lo = hi
			continue
		}
		switch Part(read_u8(r)) {
		case .Skip:
			recon_part(&out, hi, .Skip)
		case .Print:
			theirs: Sum
			theirs.count = read_count31(r)
			theirs.print = read_pair(r, Print)
			mine := store_range(&n.store, lo, hi)
			switch {
			case mine == theirs:
				recon_part(&out, hi, .Skip)
			case theirs.count == 0:
				push_range(s, lo, hi, id, !owner_sent)
				recon_part(&out, hi, .Skip)
			case theirs.count <= LIST_MAX && mine.count > LIST_MAX:
				recon_print(&out, hi, mine)
			case:
				recon_describe(&out, lo, hi, mine)
			}
		case .List:
			recon_compare(s, r, &wants, scope, lo, hi, id, !owner_sent)
			recon_part(&out, hi, .Skip)
		case:
			r.bad = true
		}
		lo = hi
	}
	if r.bad {
		return
	}
	if put_off && key_less(rest, rests) {
		recon_print(&out, rests, store_range(&n.store, rest, rests))
	}
	want_send(&wants)
	recon_end(&out)
}

@(private)
asked_of :: proc(s: ^Session, lo: Key) -> Key {
	n := s.node
	hi := lo
	if slice.contains(s.roots[:], key_scope(lo)) {
		hi = scope_hi(key_scope(lo))
	}
	if !s.peer_full {
		return hi
	}
	for &it in n.interests {
		if it.watch.data && range_has(&it.watch, lo) && key_less(hi, it.watch.hi) && interest_concerns(n, it.session, s) {
			hi = it.watch.hi
		}
	}
	return hi
}

@(private)
recon_compare :: proc(s: ^Session, r: ^Reader, wants: ^Wants, scope: Scope, lo, hi: Key, id: u64, owed: bool) {
	n := s.node
	count := read_count(r)
	scan := tree_scan(n, n.shelf, lo, hi)
	mine, have := tree_next(&scan)
	prev: Key
	gap := lo
	for _ in 0 ..< count {
		key := read_key_delta(r, prev)
		print := read_u64(r)
		if r.bad || key_less(key, lo) || !key_less(key, hi) || !key_less(prev, key) || row_scope(key_row(key)) != scope {
			r.bad = true
			return
		}
		prev = key
		lacks := false
		for have && key_cmp(&mine.key, &key) < 0 {
			lacks = true
			mine, have = tree_next(&scan)
		}
		if lacks {
			push_range(s, gap, key, id, owed)
		}
		gap = key_next(key)
		if have && mine.key == key {
			if mine.val[0] != print {
				want_row(wants, key_row(key))
			}
			mine, have = tree_next(&scan)
		} else if node_wants(n, key) {
			want_row(wants, key_row(key))
		}
	}
	if have {
		push_range(s, gap, hi, id, owed)
	}
}

@(private)
push_range :: proc(s: ^Session, lo, hi: Key, watch: u64, owed: bool) {
	queue(s, s.hurrying, {kind = .Fill, watch = watch, owed = owed, lo = lo, hi = hi, peer = true})
}

@(private)
fill_keeps :: proc(s: ^Session, key: Key) -> bool {
	return s.peer_full || watched(s, key)
}

@(private)
watched :: proc(s: ^Session, key: Key) -> bool {
	for &w in s.watches {
		if w.data && range_has(&w, key) {
			return true
		}
	}
	return false
}

@(private)
recon_pass :: proc(r: ^Reader) -> bool {
	switch Part(read_u8(r)) {
	case .Skip:
		return false
	case .Print:
		_ = read_varint(r)
		_ = read_pair(r, Print)
	case .List:
		count := read_count(r)
		for _ in 0 ..< count {
			_ = read_key_delta(r, KEY_MIN)
			_ = read_u64(r)
			if r.bad {
				break
			}
		}
	case:
		r.bad = true
	}
	return true
}

@(private)
Wants :: struct {
	s:     ^Session,
	buf:   [dynamic]byte,
	count: int,
	final: bool,
}

@(private)
want_begin :: proc(s: ^Session, final := false) -> Wants {
	return {s = s, buf = make([dynamic]byte, context.temp_allocator), final = final}
}

@(private)
want_row :: proc(w: ^Wants, row: Id) {
	n := w.s.node
	if len(w.buf) > WANT_FRAME {
		want_send(w)
	}
	write_pair(&w.buf, row)
	scan := row_scan(&n.store, row)
	count := 0
	for _ in tree_next(&scan) {
		count += 1
		if count > WANT_HELD {
			break
		}
	}
	if count > WANT_HELD || len(w.s.out) - w.s.sent + len(w.buf) + count * CELL_LISTED > OUT_HIGH {
		count = 0
	}
	write_varint(&w.buf, u64(count))
	w.count += 1
	if count == 0 {
		return
	}
	scan = row_scan(&n.store, row)
	for leaf in tree_next(&scan) {
		c, _ := cell_unkey(leaf)
		write_u8(&w.buf, u8(c.kind))
		write_u8(&w.buf, u8(c.slot))
		write_stamp(&w.buf, c.stamp)
	}
}

@(private)
want_send :: proc(w: ^Wants) {
	if w.count == 0 {
		return
	}
	s := w.s
	cells_close(s)
	at := out_begin(s, .Want)
	write_u8(&s.out, 1 if w.final else 0)
	write_varint(&s.out, u64(w.count))
	append(&s.out, ..w.buf[:])
	frame_end(&s.out, at)
	clear(&w.buf)
	w.count = 0
}

@(private)
Held :: struct {
	kind:  Kind,
	slot:  Slot,
	stamp: Stamp,
}

@(private)
on_want :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	final := read_u8(r) == 1
	counter := want_begin(s, true)
	first := len(s.hurried) > 0
	rows := read_count(r, 17)
	named := make(map[Id]struct{}, context.temp_allocator)
	for _ in 0 ..< rows {
		row := read_pair(r, Id)
		held := make([]Held, read_count(r, 18), context.temp_allocator)
		for &h in held {
			h.kind = Kind(read_u8(r))
			h.slot = Slot(read_u8(r))
			h.stamp = read_stamp(r)
		}
		if r.bad {
			return
		}
		if .Read not_in session_rights(s, row_scope(row)) || row in named {
			continue
		}
		named[row] = {}
		if len(held) == 0 || s.peer_tasks >= TASKS_HELD {
			push_row(s, row, first, peer = true)
		} else if !row_queued(s, row, first) {
			keys := make([]Key, len(held), context.temp_allocator)
			kinds := make(map[Key]Kind, len(held), context.temp_allocator)
			for h, i in held {
				keys[i] = cell_key(row, h.slot, h.kind, h.stamp)
				kinds[keys[i]] = h.kind
			}
			slice.sort_by(keys, proc(a, b: Key) -> bool {return key_less(a, b)})
			bounds := scope_bounds(&n.store, row_scope(row))
			scan := row_scan(&n.store, row)
			i, alike, leaves := 0, 0, 0
			run: Task
			for leaf in tree_next(&scan) {
				leaves += 1
				for i < len(keys) && key_less(keys[i], leaf.key) {
					i += 1
				}
				common := i < len(keys) && keys[i] == leaf.key && !kind_outranks(place_unpack(leaf.val).kind, kinds[keys[i]])
				if common && bounds {
					if _, bounded := leaf_signer(&n.store, leaf.key, leaf.val); bounded {
						common = false
					}
				}
				if common {
					alike += 1
					if run.kind == .Cell {
						queue(s, first, run)
						run = {}
					}
				} else if run.kind == .Cell {
					run.hi = leaf.key
				} else {
					run = {kind = .Cell, peer = true, row = row, lo = leaf.key, hi = leaf.key}
				}
			}
			if run.kind == .Cell {
				queue(s, first, run)
			}
			if alike == leaves && alike == len(slice.unique(keys)) && scope_signed(&n.store, row_scope(row)) && void_owed(s, row, held_seen(row, held)) {
				push_row(s, row, first, peer = true)
			}
		}
		for h in held {
			if store_voided(&n.store, cell_key(row, h.slot, h.kind, h.stamp), h.kind) {
				if void_owed(s, row, held_seen(row, held)) {
					push_row(s, row, first, peer = true)
				}
				break
			}
		}
		if final {
			continue
		}
		for h in held {
			if store_news(&n.store, row, h.slot, h.kind, h.stamp) {
				want_row(&counter, row)
				break
			}
		}
	}
	want_send(&counter)
}

@(private)
cells_open :: proc(s: ^Session) {
	if s.cells.start == 0 {
		s.seq_out += 1
		s.cells = {start = out_begin(s, .Cells), held = RECORD_EMPTY}
		write_varint(&s.out, s.seq_out)
	}
}

@(private)
cells_close :: proc(s: ^Session) {
	if s.cells.start != 0 {
		frame_end(&s.out, s.cells.start)
		s.cells = {}
	}
}

@(private)
Author :: struct {
	device: Key32,
	as:     string,
}

@(private)
author_tell :: proc(s: ^Session, number: u32, device: Key32, subject: []byte) {
	device := device
	if s.atomic && s.cells.start != 0 {
		told := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&told, .Author)
		write_varint(&told, u64(number))
		append(&told, ..device[:])
		write_bytes(&told, subject)
		frame_end(&told, at)
		inject_at(&s.out, s.cells.start - 4, ..told[:])
		s.cells.start += len(told)
		return
	}
	cells_close(s)
	at := out_begin(s, .Author)
	write_varint(&s.out, u64(number))
	append(&s.out, ..device[:])
	write_bytes(&s.out, subject)
	frame_end(&s.out, at)
}

@(private)
session_author :: proc(s: ^Session, c: ^Cell, by: By) -> (number: u32, ok: bool) {
	device, subject, vouched := cell_author(&s.node.roster, c, by) or_return
	a := Author{device, string(subject) if vouched else ""}
	known: bool
	if number, known = s.authors[a]; known {
		return number, true
	}
	a.as = strings.clone(a.as)
	s.next_author += 1
	number = s.next_author
	s.authors[a] = number
	author_tell(s, number, device, subject)
	return number, true
}

@(private)
authors_tell :: proc(s: ^Session) {
	n := s.node
	if !s.wants_authors {
		return
	}
	mine := transmute([]byte)s.as
	if m := roster_member(&n.roster, n.keys.device); m != nil && len(mine) == 0 {
		mine = m.subject
	}
	author_tell(s, 0, n.keys.device, mine)
}

@(private)
authors_renew :: proc(s: ^Session) {
	if s.wants_authors && s.ready {
		authors_clear(s)
		resync(s)
	}
}

@(private)
authors_clear :: proc(s: ^Session) {
	for a in s.authors {
		delete(a.as)
	}
	clear(&s.authors)
}

@(private)
session_as :: proc(s: ^Session, scope: Scope, call := false) -> (as: []byte, ok: bool) {
	n := s.node
	info := roster_scope(&n.roster, scope)
	m := roster_member(&n.roster, n.keys.device) if n.keys != nil else nil
	if s.as == "" || info == nil || m == nil || s.as == string(m.subject) {
		return nil, true
	}
	if !call && .Signed not_in info.flags {
		return nil, true
	}
	return transmute([]byte)s.as, .Vouch in member_rights(m, scope)
}

@(private)
emit_cell :: proc(s: ^Session, c: ^Cell) {
	n := s.node
	if .Read not_in session_rights(s, row_scope(c.row)) {
		#reverse for u, i in s.unacked {
			if u.row == c.row {
				ordered_remove(&s.unacked, i)
			}
		}
		return
	}
	cost := record_cost(len(c.body))
	by: By
	if s.role == .Open && !cell_open(n.keys, &n.roster, c, &by if s.wants_authors else nil) {
		return
	}
	if s.cells.start != 0 && !record_fits(s.cells.held + cost) {
		cells_close(s)
	}
	unit := s.unit
	if !s.grouped && s.role != .Open && cell_authored(n, c) {
		unit = c.row
	}
	if s.cells.start != 0 && s.cells.unit != unit {
		cells_close(s)
	}
	author, known := session_author(s, c, by)
	cells_open(s)
	s.cells.unit = unit
	s.cells.held += cost
	at := len(s.out)
	write_cell(&s.out, c, c.row == s.cells.row)
	if known {
		s.out[at] |= 0x40
		write_varint(&s.out, u64(author))
	}
	s.cells.row = c.row
	if c.kind == .Place && len(n.typing) > 0 {
		for x in n.typing {
			if x.row == c.row {
				s.typing_due = true
				break
			}
		}
	}
	if node_tracks(n) && s.peer_full {
		if _, ok := tree_get(n, n.outbox, {c.row[0], c.row[1], 0, 0, 0}); ok {
			append(&s.unacked, Unacked{s.seq_out, c.row})
		}
	}
	if !s.atomic && len(s.out) - s.cells.start > CELLS_FRAME {
		cells_close(s)
	}
}

@(private)
emit_row :: proc(s: ^Session, row: Id) {
	scan := row_scan(&s.node.store, row)
	for {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := row_next(&s.node.store, &scan) or_break
		emit_cell(s, &c)
	}
	if s.role != .Open && s.node.voids.root != 0 {
		emit_voids(s, row)
	}
	typing_owed(s, row)
}

@(private)
emit_run :: proc(s: ^Session, row: Id, from, last: Key) -> (next: Key, more: bool) {
	first := Key{row[0], row[1], 0, 0, 0}
	scan := tree_scan(s.node, s.node.cells, from if key_less(first, from) else first, last)
	sent := false
	for leaf in tree_next(&scan) {
		if sent && len(s.out) - s.sent >= OUT_HIGH + s.bulk_more {
			return leaf.key, true
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c, at := cell_unkey(leaf)
		c.body = log_bytes(&s.node.store, at.off, at.len)
		emit_cell(s, &c)
		sent = true
	}
	if s.role != .Open && s.node.voids.root != 0 && (Id{last[0], last[1]}) == row && last[2] >= 256 << 8 {
		emit_voids(s, row)
	}
	return
}

@(private)
emit_voids :: proc(s: ^Session, row: Id) {
	n := s.node
	scan := store_voids(&n.store, row)
	for {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := void_next(&n.store, &scan) or_break
		if c.body == nil || void_moot(&n.store, &c) {
			continue
		}
		emit_cell(s, &c)
		for &x in void_kin(&n.store, &c) {
			emit_cell(s, &x)
		}
	}
}

@(private)
typing_owed :: proc(s: ^Session, row: Id) {
	for x in s.node.typing {
		if x.row == row {
			s.typing_due = true
			break
		}
	}
}

@(private)
Early_Cells :: struct {
	seq:   u64,
	at:    u64,
	cells: []byte,
}

@(private)
MAX_EARLY :: MAX_STALLED - MAX_FRAME - 16

@(private)
early_cost :: proc(cells: []byte) -> int {
	return len(cells) + size_of(Early_Cells)
}

@(private)
on_cells :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	seq := read_varint(r)
	if r.bad || seq <= s.seq_in {
		r.bad = true
		return
	}
	if s.seq_in > s.acked_in && s.seq_in < ack_limit(s) {
		f := &n.flight
		durable := n.synced >= s.ack_at
		pending := f.log != 0 && s.ack_at <= f.log_upto
		held := s.ack_prior.seq > s.acked_in && n.synced >= s.ack_prior.at
		if durable || (pending && !held) {
			s.ack_prior = {s.seq_in, s.ack_at, len(s.refused), len(s.refused_cells)}
		}
	}
	s.early = false
	timely, at := cells_timely(s, r^)
	switch timely {
	case .Timely:
	case .Early:
		size := early_cost(r.buf[r.pos:])
		if s.early_bytes + size > MAX_EARLY {
			s.early = true
			s.early_at = at
			return
		}
		append(&s.early_held, Early_Cells{seq, at, slice.clone(r.buf[r.pos:])})
		s.early_bytes += size
		s.seq_in = seq
		r.pos = len(r.buf)
		return
	case .Ahead:
		session_fail(s, .Clock)
		return
	}
	cells_take(s, seq, r)
}

@(private)
ack_limit :: proc(s: ^Session) -> u64 {
	return s.early_held[0].seq if len(s.early_held) > 0 else max(u64)
}

@(private)
early_free :: proc(s: ^Session, keep: int) {
	for e in s.early_held[keep:] {
		s.early_bytes -= early_cost(e.cells)
		delete(e.cells)
	}
	resize(&s.early_held, keep)
}

@(private)
early_take :: proc(s: ^Session) {
	for len(s.early_held) > 0 && !s.closing && s.node.now >= s.early_held[0].at {
		s.early_done = false
		unit := proc(s: ^Session, _: ^Task) {
			e := &s.early_held[0]
			r := Reader{buf = e.cells}
			timely, at := cells_timely(s, r)
			switch timely {
			case .Early:
				e.at = at
				return
			case .Ahead:
				session_fail(s, .Clock)
				return
			case .Timely:
			}
			cells_take(s, e.seq, &r)
			if r.bad {
				session_fail(s, .Malformed)
			}
			s.early_done = true
		}
		if !unit_step(s, unit) || !s.early_done {
			return
		}
		e := s.early_held[0]
		s.early_bytes -= early_cost(e.cells)
		delete(e.cells)
		ordered_remove(&s.early_held, 0)
		s.early_at = 0
	}
}

@(private)
cells_take :: proc(s: ^Session, seq: u64, r: ^Reader) {
	n := s.node
	cells := make([dynamic]Cell, context.temp_allocator)
	again: [dynamic]Key
	defer delete(again)
	row: Id
	refused := false
	for r.pos < len(r.buf) {
		c, ok := read_cell(r, row)
		if !ok {
			return
		}
		if s.role == .Open && len(c.body) > MAX_OPEN {
			r.bad = true
			return
		}
		row = c.row
		if s.role == .Open {
			scope := row_scope(c.row)
			as, may := session_as(s, scope)
			if !refused && (!may || .Write not_in session_rights(s, scope) || !node_may_write(n, scope) || (c.kind == .Bundle && !bundle_body_valid(c.body)) || !node_seal(n, &c, 0, as)) {
				refused = true
			}
		} else if v, held := tree_get(&n.store, n.cells, cell_key(c.row, c.slot, c.kind, c.stamp)); held && !kind_outranks(c.kind, place_unpack(v).kind) && !cell_twin(&n.store, v, &c) {
			append(&again, cell_key(c.row, c.slot, c.kind, c.stamp))
			continue
		} else if !cell_welcome(s, c) {
			if len(s.refused) == s.ack_prior.refused || s.refused[len(s.refused) - 1] != c.row {
				append(&s.refused, c.row)
			}
			if len(s.refused) > MAX_REFUSED {
				session_fail(s, .Denied)
				return
			}
			continue
		}
		append(&cells, c)
	}
	if s.role == .Open && !record_fits(record_size(cells[:])) {
		refused = true
	}
	if refused {
		append(&s.refused_cells, seq)
		if len(s.refused_cells) > MAX_REFUSED {
			session_fail(s, .Failed)
			return
		}
		s.seq_in = max(s.seq_in, seq)
		s.ack_at = store_tail(&n.store)
		return
	}
	if !record_fits(record_size(cells[:])) {
		r.bad = true
		return
	}
	stale, voided: [dynamic]Id
	defer delete(stale)
	defer delete(voided)
	n.stale, n.void_stale = &stale, &voided
	node_commit(n, cells[:], s, again[:])
	n.stale, n.void_stale = nil, nil
	if s.role == .Open {
		for c in cells {
			as, _ := session_as(s, row_scope(c.row))
			text_tidy(n, c, as)
		}
	}
	s.seq_in = max(s.seq_in, seq)
	s.ack_at = store_tail(&n.store)
	slice.sort_by(stale[:], proc(a, b: Id) -> bool {return a[0] < b[0] || (a[0] == b[0] && a[1] < b[1])})
	for id in slice.unique(stale[:]) {
		push_row(s, id, false, peer = true)
	}
	for id in voided {
		if void_owed(s, id) {
			push_row(s, id, false, peer = true)
		}
	}
}

@(private, require_results)
void_owed :: proc(s: ^Session, row: Id, held: Maybe(u64) = nil) -> bool {
	n := s.node
	if seen, ok := held.?; ok {
		s.void_asked[row] = seen
	}
	return s.void_told[row] != {n.void_gen + 1, n.roster.serial, s.void_asked[row]}
}

@(private)
Timeliness :: enum u8 {
	Timely,
	Early,
	Ahead,
}

@(private)
cells_timely :: proc(s: ^Session, r: Reader) -> (t: Timeliness, at: u64) {
	r := r
	n := s.node
	when ODIN_TEST {
		timely_work.judged += 1
	}
	tops := make(map[Id]Row_Top, context.temp_allocator)
	row: Id
	for r.pos < len(r.buf) {
		c := read_cell(&r, row) or_break
		row = c.row
		when ODIN_TEST {
			timely_work.cells += 1
		}
		ms := c.stamp.time >> 16
		if ms > n.now + LEAP_MS {
			return .Ahead, 0
		}
		top := tops[c.row]
		if ms > n.now + SKEW_MS && cell_own(s, &c) {
			if !top.stored {
				when ODIN_TEST {
					timely_work.tops += 1
				}
				top.top = max(top.top, row_top(&n.store, c.row).time)
				top.stored = true
			}
			if ms > (top.top >> 16) + 1 {
				t = .Early
				at = max(at, ms - SKEW_MS)
			}
		}
		top.top = max(top.top, c.stamp.time)
		tops[c.row] = top
	}
	if t != .Early {
		at = 0
	}
	return
}

@(private)
Row_Top :: struct {
	top:    u64,
	stored: bool,
}

@(private)
stamp_fits :: proc(n: ^Node, c: ^Cell, earlier: []Cell) -> bool {
	ms := c.stamp.time >> 16
	if ms <= n.now + SKEW_MS {
		return true
	}
	if ms > n.now + LEAP_MS {
		return false
	}
	top := row_top(&n.store, c.row).time
	for &e in earlier {
		if e.row == c.row {
			top = max(top, e.stamp.time)
		}
	}
	return ms <= (top >> 16) + 1
}

@(private, thread_local)
timely_work: struct {
	judged, cells, tops: int,
}

@(private)
cell_own :: proc(s: ^Session, c: ^Cell) -> bool {
	if s.role == .Open {
		return true
	}
	n := s.node
	info := roster_scope(&n.roster, row_scope(c.row))
	if info == nil || .Signed not_in info.flags {
		return false
	}
	g, ok := cell_signing(info, c)
	if !ok || g.author >= u64(len(n.roster.members)) {
		return false
	}
	return n.roster.members[g.author].device == s.peer
}

@(private)
cell_welcome :: proc(s: ^Session, c: Cell) -> bool {
	n := s.node
	scope := row_scope(c.row)
	info := roster_scope(&n.roster, scope)
	if info == nil {
		return false
	}
	if .Signed not_in info.flags && .Write not_in session_rights(s, scope) {
		return false
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := c
	cell_lawful(&n.roster, &c) or_return
	cell_authentic(&n.roster, &c) or_return
	if n.keys == nil {
		return true
	}
	cell_open(n.keys, &n.roster, &c) or_return
	return c.kind != .Bundle || bundle_body_valid(c.body)
}

@(private)
on_ack :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	seq := read_varint(r)
	refused := make([dynamic]Id, context.temp_allocator)
	for r.pos < len(r.buf) && !r.bad {
		append(&refused, read_pair(r, Id))
	}
	if r.bad {
		return
	}
	if seq > s.seq_out {
		r.bad = true
		return
	}
	if len(refused) == 0 {
		s.acked_out = max(s.acked_out, seq)
		node_level(s)
	} else {
		s.refused_out = true
		s.level_at = 0
	}
	done := 0
	for done < len(s.unacked) && s.unacked[done].seq <= seq {
		done += 1
	}
	if done == 0 || ring_lost(&n.events, s.cursor, s.from) {
		remove_range(&s.unacked, 0, done)
		return
	}
	owed := make(map[Id]bool, context.temp_allocator)
	for row in refused {
		owed[row] = true
	}
	for v in s.unacked[done:] {
		owed[v.row] = true
	}
	for i := max(s.cursor, n.events.first); i < n.events.next; i += 1 {
		if c := ring_at(&n.events, i); c.origin != s.from {
			owed[c.row] = true
		}
	}
	tasked := make(map[Id]bool, context.temp_allocator)
	for list in ([][]Task{s.tasks[s.task_head:], s.first[s.first_head:]}) {
		for t in list {
			if t.kind == .Row || t.kind == .Cell || (t.kind == .Fill && t.at != {}) {
				tasked[t.row] = true
			}
		}
	}
	for u in s.unacked[:done] {
		switch {
		case u.row in owed:
		case u.row in tasked:
			if !slice.contains(s.reoffer[:], u.row) {
				append(&s.reoffer, u.row)
			}
		case:
			tree_delete(n, &n.outbox, {u.row[0], u.row[1], 0, 0, 0})
		}
	}
	remove_range(&s.unacked, 0, done)
}

LIVE_KIND :: 0x40

@(private)
Live :: struct {
	row:    Id,
	slot:   Slot,
	piece:  u64,
	offset: u64,
	stamp:  Stamp,
	body:   []byte,
}

@(private)
live_bind :: proc(l: ^Live) -> (b: [33]byte) {
	put_u64(b[0:], l.row[0])
	put_u64(b[8:], l.row[1])
	b[16] = byte(l.slot)
	put_u64(b[17:], l.piece)
	put_u64(b[25:], l.offset)
	return
}

@(private)
send_live :: proc(s: ^Session, l: ^Live, whole := false) -> bool {
	if s.narrowed {
		return true
	}
	if !whole && (len(s.out) - s.sent > OUT_LIVE || len(s.live_owed) > 0) {
		if s.node.keys != nil {
			return false
		}
		if len(s.live_owed) + len(l.body) + 64 > LIVE_OWED {
			live_owed_clear(s)
			return true
		}
		at := frame_begin(&s.live_owed, .Live)
		write_pair(&s.live_owed, l.row)
		write_u8(&s.live_owed, u8(l.slot))
		write_u64(&s.live_owed, l.piece)
		write_varint(&s.live_owed, l.offset)
		write_stamp(&s.live_owed, l.stamp)
		append(&s.live_owed, ..l.body)
		frame_end(&s.live_owed, at)
		return true
	}
	cells_close(s)
	start := len(s.out)
	at := out_begin(s, .Live)
	write_pair(&s.out, l.row)
	write_u8(&s.out, u8(l.slot))
	write_u64(&s.out, l.piece)
	write_varint(&s.out, l.offset)
	write_stamp(&s.out, l.stamp)
	append(&s.out, ..l.body)
	frame_end(&s.out, at)
	if s.datagram != nil && !s.node.failed && s.datagram(s.datagram_data, s.out[start:]) {
		resize(&s.out, start)
	}
	return true
}

session_datagram :: proc(s: ^Session, bytes: []byte) {
	r := Reader{buf = bytes}
	frame := read_bytes(&r)
	if s.ready && !session_held(s) && len(frame) > 0 && Message(frame[0]) == .Live && read_done(&r) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		live := Reader{buf = frame[1:]}
		t := store_begin(&s.node.store)
		on_live(s, &live)
		store_end(&s.node.store, &t, !store_missed(&s.node.store, &t))
	}
}

@(private)
on_live :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	l: Live
	l.row = read_pair(r, Id)
	l.slot = Slot(read_u8(r))
	l.piece = read_u64(r)
	l.offset = read_varint(r)
	l.stamp = read_stamp(r)
	l.body = read_take(r, len(r.buf) - r.pos)
	if r.bad {
		return
	}
	scope := row_scope(l.row)
	info := roster_scope(&n.roster, scope)
	if info == nil || l.offset > MAX_OPEN || len(l.body) > (MAX_LIVE_OPEN if s.role == .Open else MAX_LIVE) {
		return
	}
	signed := .Signed in info.flags
	missed := store_misses(&n.store)
	keys := keyring_scope(n.keys, scope) if n.keys != nil else nil
	sealed, open := l, l
	if s.role == .Open {
		if .Write not_in session_rights(s, scope) || !node_may_write(n, scope) {
			return
		}
		sealed.stamp = node_live_stamp(n)
		if !live_seal(n, keys, signed, &sealed) {
			return
		}
	} else {
		if !stamp_timely(l.stamp, n.now) || l.stamp.time + LIVE_LATE < (max(n.now, LEAP_MS) - LEAP_MS) << 16 {
			return
		}
		if !signed && .Write not_in session_rights(s, scope) {
			return
		}
		for salt in n.recent {
			if salt == l.stamp.salt {
				return
			}
		}
		if !live_open(n, keys, signed, &open) {
			return
		}
	}
	places := row_places(&n.store, l.row)
	if store_misses(&n.store) != missed {
		return
	}
	if s.role != .Open {
		n.recent[n.recent_at] = l.stamp.salt
		n.recent_at = (n.recent_at + 1) % len(n.recent)
		if n.keys != nil {
			typing_keep(n, s, &open, false)
		}
	} else {
		typing_keep(n, s, &l, true)
	}
	for to in n.sessions {
		if to == s || !to.ready || .Read not_in session_rights(to, scope) || !(live_watched(to, &places) || session_shows(to, l.row)) {
			continue
		}
		if to.role == .Open {
			to.typing_due ||= !send_live(to, &open)
		} else if s.role == .Open || n.keys == nil {
			to.typing_due ||= !send_live(to, &sealed)
		}
	}
}

@(private)
live_seal :: proc(n: ^Node, keys: ^Scope_Keys, signed: bool, l: ^Live) -> bool {
	if keys == nil || keys.epochs[len(keys.epochs) - 1] == {} {
		return false
	}
	bind := live_bind(l)
	iv := aead_nonce(l.stamp, l.slot, LIVE_KIND)
	w := make([dynamic]byte, context.temp_allocator)
	if signed {
		write_varint(&w, author_index(n.keys, &n.roster) or_return)
	}
	seal_append(&w, keys, &iv, bind[:], l.body)
	if signed {
		sign_append(&w, n.keys, live_signed(l, bind[:], w[:])) or_return
	}
	l.body = w[:]
	return true
}

@(private)
live_open :: proc(n: ^Node, keys: ^Scope_Keys, signed: bool, l: ^Live) -> bool {
	bind := live_bind(l)
	body := l.body
	if signed {
		r := Reader{buf = body}
		author := read_varint(&r)
		if r.bad || len(body) - r.pos < SIGNATURE || author >= u64(len(n.roster.members)) {
			return false
		}
		if .Write not_in member_rights(&n.roster.members[author], row_scope(l.row)) {
			return false
		}
		rest := body[:len(body) - SIGNATURE]
		ed25519_verify(n.roster.members[author].signer, live_signed(l, bind[:], rest), body[len(rest):]) or_return
		body = rest[r.pos:]
	}
	if keys == nil {
		return n.keys == nil
	}
	r := Reader{buf = body}
	if last := len(keys.epochs) - 1; keys.epochs[last] == {} || read_u32(&r) != keys.ids[last] {
		return false
	}
	iv := aead_nonce(l.stamp, l.slot, LIVE_KIND)
	w := make([dynamic]byte, context.temp_allocator)
	open_append(&w, keys, &iv, bind[:], body) or_return
	l.body = w[:]
	return true
}

@(private)
live_signed :: proc(l: ^Live, bind, body: []byte) -> []byte {
	m := make([dynamic]byte, context.temp_allocator)
	append(&m, ..bind)
	write_u8(&m, LIVE_KIND)
	write_stamp(&m, l.stamp)
	append(&m, ..body)
	return m[:]
}

@(private)
session_shows :: proc(s: ^Session, row: Id) -> bool {
	q := &s.node.host.questions
	return s.role == .Open && q.shows != nil && q.shows(q.data, s, row)
}

session_post :: proc(s: ^Session, type: u8, payload: []byte) {
	cells_close(s)
	at := out_begin(s, Message(type))
	append(&s.out, ..payload)
	frame_end(&s.out, at)
}

session_show :: proc(s: ^Session, row: Id) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	emit_row(s, row)
	cells_close(s)
	s.typing_due ||= len(s.node.typing) > 0
}

@(private)
SHOWN :: max(u64)

session_wants :: proc(s: ^Session, lo, hi: Key, data := false) -> bool {
	return interest_add(s, {id = SHOWN, lo = lo, hi = hi, live = true, data = data}, 0, false) != nil
}

session_unwants :: proc(s: ^Session, lo, hi: Key, data := false) {
	for it, i in s.node.interests {
		w := it.watch
		if it.session == s.id && w.id == SHOWN && w.lo == lo && w.hi == hi && w.data == (data && s.node.keys != nil) {
			interest_remove(s.node, i)
			return
		}
	}
}

session_wanted :: proc(s: ^Session, lo, hi: Key) -> (wanted, sure, pending: bool) {
	for &it in s.node.interests {
		if it.session == s.id && it.watch.id == SHOWN && it.watch.data && it.watch.lo == lo && it.watch.hi == hi {
			return true, interest_sure(s.node, &it), it.waiting > 0 || len(it.reports) > 0
		}
	}
	return false, false, false
}

node_fetches :: proc(n: ^Node, scope: Scope) -> bool {
	for s in n.sessions {
		if s.ready && s.role == .Peer && s.peer_full && !s.paused && .Read in session_rights(s, scope) {
			return true
		}
	}
	return false
}

@(private)
wanted_tell :: proc(n: ^Node, it: ^Interest) {
	if it.watch.id != SHOWN || !it.watch.data || n.host.questions.wanted == nil {
		return
	}
	if to := node_session(n, it.session); to != nil {
		n.host.questions.wanted(n.host.questions.data, to)
	}
}

session_awaits :: proc(s: ^Session, at: Key) -> bool {
	for it in s.node.interests {
		if it.session == s.id && it.watch.id == SHOWN && it.watch.data && it.waiting > 0 && it.watch.lo == at {
			return true
		}
	}
	return false
}

@(private)
live_watched :: proc(s: ^Session, places: ^Places) -> bool {
	for &w in s.watches {
		if !w.live {
			continue
		}
		for k in places.keys[:places.count] {
			if range_has(&w, k) {
				return true
			}
		}
	}
	return false
}

Typing :: struct {
	session: u32,
	mine:    bool,
	row:     Id,
	slot:    Slot,
	piece:   u64,
	ops:     [dynamic]byte,
	last:    u64,
}

@(private)
typing_keep :: proc(n: ^Node, s: ^Session, l: ^Live, mine: bool) {
	#reverse for &x, i in n.typing {
		if n.now >= x.last + TYPING_MS {
			delete(x.ops)
			unordered_remove(&n.typing, i)
		}
	}
	at := -1
	for x, i in n.typing {
		if x.mine == mine && x.row == l.row && x.slot == l.slot && (x.session == s.id if mine else x.piece == l.piece) {
			at = i
			break
		}
	}
	if at >= 0 && n.typing[at].piece != l.piece {
		clear(&n.typing[at].ops)
		n.typing[at].piece = l.piece
	}
	if at < 0 {
		if l.offset != 0 {
			return
		}
		if len(n.typing) >= TYPING_KEPT {
			oldest := 0
			for x, i in n.typing {
				if x.last < n.typing[oldest].last {
					oldest = i
				}
			}
			delete(n.typing[oldest].ops)
			unordered_remove(&n.typing, oldest)
		}
		append(&n.typing, Typing{session = s.id, mine = mine, row = l.row, slot = l.slot, piece = l.piece})
		at = len(n.typing) - 1
	}
	x := &n.typing[at]
	have := u64(len(x.ops))
	if l.offset > TYPING_BYTES || u64(len(l.body)) > TYPING_BYTES - l.offset || (mine && l.offset > have) {
		delete(x.ops)
		unordered_remove(&n.typing, at)
		return
	}
	if l.offset <= have && l.offset + u64(len(l.body)) > have {
		append(&x.ops, ..l.body[have - l.offset:])
	}
	x.last = n.now
}

typing_committed :: proc(n: ^Node, cells: []Cell) {
	for c in cells {
		#partial switch c.kind {
		case .Grave, .Value:
			#reverse for &x, i in n.typing {
				if x.row == c.row && (c.kind == .Grave || x.slot == c.slot) {
					delete(x.ops)
					unordered_remove(&n.typing, i)
				}
			}
		case .Piece, .Bundle:
			kept := false
			for x in n.typing {
				kept ||= x.row == c.row && x.slot == c.slot
			}
			if !kept || n.keys == nil {
				continue
			}
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			open := c
			if !cell_open(n.keys, &n.roster, &open) {
				continue
			}
			if c.kind == .Piece {
				if len(open.body) >= 8 {
					typing_forget(n, c.row, c.slot, get_u64(open.body))
				}
			} else {
				r := Reader{buf = open.body, pos = clear_size(.Bundle, open.body)}
				for r.pos < len(r.buf) {
					_ = read_stamp(&r)
					piece := read_u64(&r)
					_ = read_bytes(&r)
					if r.bad {
						break
					}
					typing_forget(n, c.row, c.slot, piece)
				}
			}
		}
	}
}

@(private)
typing_forget :: proc(n: ^Node, row: Id, slot: Slot, piece: u64) {
	#reverse for &x, i in n.typing {
		if x.row == row && x.slot == slot && x.piece == piece {
			delete(x.ops)
			unordered_remove(&n.typing, i)
		}
	}
}

@(private)
typing_give :: proc(to: ^Session) {
	n := to.node
	if len(n.typing) == 0 || !to.ready {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for &x in n.typing {
		if x.session == to.id || len(x.ops) == 0 || n.now >= x.last + TYPING_MS || (to.role != .Open && !x.mine) || .Read not_in session_rights(to, row_scope(x.row)) {
			continue
		}
		places := row_places(&n.store, x.row)
		if !(live_watched(to, &places) || session_shows(to, x.row)) {
			continue
		}
		l := Live{row = x.row, slot = x.slot, piece = x.piece, body = x.ops[:]}
		if to.role == .Open {
			send_live(to, &l, true)
			continue
		}
		scope := row_scope(x.row)
		info := roster_scope(&n.roster, scope)
		if info == nil || !node_may_write(n, scope) {
			continue
		}
		l.stamp = node_live_stamp(n)
		if live_seal(n, keyring_scope(n.keys, scope) if n.keys != nil else nil, .Signed in info.flags, &l) {
			send_live(to, &l, true)
		}
	}
}

node_signal :: proc(n: ^Node, to: Key32, plain: []byte) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !signal_allowed(n, n.keys.device, to, .Plain) {
		return
	}
	to := to
	for s in n.sessions {
		if !s.ready || !s.peer_relay || !slice.contains(s.online[:], to) {
			continue
		}
		stamp := node_stamp(n)
		bind: [64]byte
		copy(bind[:], n.keys.device[:])
		copy(bind[32:], to[:])
		iv := aead_nonce(stamp, 0, LIVE_KIND + 1)
		key, ok := signal_key(n.keys, to)
		defer crypto.zero_explicit(&key, size_of(key))
		if !ok {
			return
		}
		w := make([dynamic]byte, context.temp_allocator)
		write_stamp(&w, stamp)
		aead_append(&w, key, &iv, bind[:], plain)
		post(s, to, .Plain, w[:])
	}
}

@(require_results)
signal_allowed :: proc(n: ^Node, from, to: Key32, kind: Post) -> bool {
	for info in n.roster.scopes {
		a, b := device_rights(n, from, info.id), device_rights(n, to, info.id)
		switch kind {
		case .Link:
			if .Call in a && .Call in b {
				return true
			}
		case .Plain:
			if a != {} && b != {} {
				return true
			}
		}
	}
	return false
}

@(private)
signal_key :: proc(k: ^Keyring, other: Key32) -> (key: Key32, ok: bool) {
	shared, agreed := x25519_shared(k.secret, other)
	defer crypto.zero_explicit(&shared, size_of(shared))
	if !agreed {
		return
	}
	return derive(shared, "zsp-signal"), true
}

@(private)
on_signal :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	device := read_key32(r)
	rest := read_take(r, len(r.buf) - r.pos)
	if r.bad {
		return
	}
	if n.keys == nil {
		if len(rest) > MAX_SIGNAL || len(rest) == 0 || !signal_allowed(n, s.peer, device, Post(rest[0])) {
			return
		}
		for to in n.sessions {
			if to.ready && to.peer == device && !to.narrowed {
				flushed := flush_changes(to)
				cells_close(to)
				if !flushed {
					return
				}
			}
		}
		for to in n.sessions {
			if to.ready && to.peer == device {
				if to.narrowed || session_backlog_beyond(to, len(rest) + 64, LINK_QUEUE) {
					continue
				}
				cells_close(to)
				at := out_begin(to, .Signal)
				append(&to.out, ..s.peer[:])
				append(&to.out, ..rest)
				frame_end(&to.out, at)
			}
		}
		return
	}
	if m := roster_member(&n.roster, device); len(rest) == 0 || m == nil || !member_active(m) || !s.peer_relay {
		return
	}
	if !signal_allowed(n, device, n.keys.device, Post(rest[0])) {
		return
	}
	switch Post(rest[0]) {
	case .Plain:
	case .Link:
		if n.host.link != nil {
			n.host.link(n.host.data, s.id, device, rest[1:])
		}
		return
	case:
		return
	}
	rest = rest[1:]
	sealed := Reader{buf = rest}
	stamp := read_stamp(&sealed)
	bind: [64]byte
	copy(bind[:], device[:])
	copy(bind[32:], n.keys.device[:])
	iv := aead_nonce(stamp, 0, LIVE_KIND + 1)
	w := make([dynamic]byte, context.temp_allocator)
	key, ok := signal_key(n.keys, device)
	defer crypto.zero_explicit(&key, size_of(key))
	if ok && !sealed.bad && n.host.signal != nil && aead_open(&w, key, &iv, bind[:], rest[sealed.pos:]) {
		n.host.signal(n.host.data, device, w[:])
	}
}

presence_send :: proc(n: ^Node) {
	for to in n.sessions {
		if !to.ready || to.role != .Peer {
			continue
		}
		to.presence_due = true
		presence_give(to)
	}
}

@(private)
presence_give :: proc(to: ^Session) {
	if !to.presence_due || !to.ready || to.closing || len(to.out) - to.sent > OUT_LIVE {
		return
	}
	to.presence_due = false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	n := to.node
	members := members_active(n)
	told := make(map[Key32]struct{}, len(members), context.temp_allocator)
	cells_close(to)
	at := out_begin(to, .Presence)
	for s in n.sessions {
		if !s.ready || s.role != .Peer || s.peer not_in members || s.peer in told || s.peer == to.peer {
			continue
		}
		told[s.peer] = {}
		if len(to.out) - at + 32 > MAX_FRAME - 16 {
			break
		}
		append(&to.out, ..s.peer[:])
	}
	frame_end(&to.out, at)
}

@(private)
members_active :: proc(n: ^Node) -> map[Key32]struct{} {
	members := make(map[Key32]struct{}, len(n.roster.members), context.temp_allocator)
	for &m in n.roster.members {
		if member_active(&m) {
			members[m.device] = {}
		}
	}
	return members
}

@(private)
on_presence :: proc(s: ^Session, r: ^Reader) -> Fault {
	n := s.node
	if !s.peer_relay {
		return .Malformed
	}
	if (len(r.buf) - r.pos) % 32 != 0 {
		return .Malformed
	}
	members := members_active(n)
	seen := make(map[Key32]struct{}, context.temp_allocator)
	clear(&s.online)
	for r.pos < len(r.buf) {
		device := read_key32(r)
		if device in members && device not_in seen {
			seen[device] = {}
			append(&s.online, device)
		}
	}
	node_balance(n)
	reach_tell(n)
	if n.host.presence != nil {
		n.host.presence(n.host.data, s.online[:])
	}
	return .None
}

@(private)
node_balance :: proc(n: ^Node) {
	if !n.full {
		return
	}
	for s in n.sessions {
		if !s.ready || !s.peer_relay || !s.initiator {
			continue
		}
		hush := s.settled && len(s.online) > 0
		for device in s.online {
			direct := false
			for d in n.sessions {
				direct ||= d.ready && d.peer == device && d.settled && d.peer_full
			}
			hush &&= direct
		}
		if hush && s.paused && s.hushed != n.roster.serial {
			hush = false
		}
		if hush == s.paused {
			continue
		}
		s.paused = hush
		if hush {
			s.hushed = n.roster.serial
			roots_drop(s)
			s.settled = true
		} else {
			roots_send(s, afresh = true)
		}
		for &it in n.interests {
			if interest_concerns(n, it.session, s) {
				if hush {
					send_unwatch(s, it.id)
				} else {
					interest_send(s, &it)
				}
			}
		}
		if hush {
			session_forget(s)
		}
	}
}

@(private)
run_tasks :: proc(s: ^Session) -> bool {
	for len(s.out) - s.sent < OUT_HIGH + s.bulk_more && !s.lag.waits {
		go := true
		if s.first_head < len(s.first) {
			if !window_open(s, first = true) {
				break
			}
			if s.first[s.first_head].kind == .Synced && s.cursor != s.node.events.next {
				if !flush_changes(s, OUT_HIGH + s.bulk_more, windowed = true, first = true) {
					return false
				}
				if s.cursor != s.node.events.next {
					break
				}
			}
			s.in_first = true
			go = unit_step(s, run_task, &s.first[s.first_head])
			s.in_first = false
		} else if s.task_head < len(s.tasks) {
			if !window_open(s) {
				break
			}
			go = unit_step(s, run_task, &s.tasks[s.task_head])
		} else {
			break
		}
		if !go {
			return false
		}
	}
	return true
}

@(private)
pump :: proc(s: ^Session) {
	n := s.node
	go := true
	for i := len(s.hurried) - 1; i >= 0; i -= 1 {
		keep := false
		for w in s.watches {
			keep ||= w.id == s.hurried[i] && !w.level
		}
		if !keep {
			unordered_remove(&s.hurried, i)
		}
	}
	if s.recompare {
		go = flush_changes(s)
		if go && s.cursor == n.events.next && len(s.out) - s.sent < OUT_HIGH && window_open(s) {
			go = unit_step(s, proc(s: ^Session, _: ^Task) {session_recompare(s)})
			s.recompare &&= !go
		} else {
			go = false
		}
	}
	given := len(s.out)
	live_give(s)
	s.bulk_more = max(len(s.out) - given, 0)
	defer s.bulk_more = 0
	waits := s.typing_due || len(s.live_owed) > 0
	if go && !waits && (s.cursor != n.events.next || s.counts_due) {
		go = unit_step(s, proc(s: ^Session, _: ^Task) {bound_windows(s)})
		go = go && flush_changes(s, OUT_HIGH + s.bulk_more, windowed = true) && unit_step(s, proc(s: ^Session, _: ^Task) {tell_counts(s)})
		s.counts_due &&= !go
	}
	go = go && (waits || run_tasks(s))
	live_give(s)
	if go && !waits && tasks_idle(s) && len(s.reoffer) > 0 {
		for row in s.reoffer {
			pending := false
			for u in s.unacked {
				pending ||= u.row == row
			}
			if _, kept := tree_get(n, n.outbox, {row[0], row[1], 0, 0, 0}); kept && !pending && node_tracks(n) {
				push_row(s, row, false)
			}
		}
		clear(&s.reoffer)
		go = run_tasks(s)
	}
	if go && !waits && len(s.reoffer) == 0 && s.cursor == n.events.next && (s.initiator || n.becoming) && n.full && s.peer_full && s.settled && !s.told && len(s.roots) > 0 && tasks_idle(s) {
		s.told = true
		cells_close(s)
		at := out_begin(s, .Synced)
		append(&s.out, 0, 1, 0, 0, 0, 0)
		frame_end(&s.out, at)
		if roots_whole(s) && !s.refused_out {
			s.level_at = s.seq_out + 1
			node_level(s)
		}
	}
	tasks_compact(s, false)
	tasks_compact(s, true)
	if s.task_head == len(s.tasks) && len(s.tasks) > 0 {
		clear(&s.tasks)
		s.task_head = 0
		if cap(s.tasks) > 64 {
			shrink(&s.tasks)
		}
		clear(&s.fills[0])
		s.fills_head[0] = 0
		if s.fill_ready {
			avl.destroy(&s.fill_index[0], false)
		}
		clear(&s.queued[0])
		s.fill_stale[0] = false
		s.restart_at = -1
	}
	if s.first_head == len(s.first) && len(s.first) > 0 {
		clear(&s.first)
		s.first_head = 0
		if cap(s.first) > 64 {
			shrink(&s.first)
		}
		clear(&s.fills[1])
		s.fills_head[1] = 0
		if s.fill_ready {
			avl.destroy(&s.fill_index[1], false)
		}
		clear(&s.queued[1])
		s.fill_stale[1] = false
	}
	cells_close(s)
	if n.failed {
	} else if s.seq_in > s.acked_in && s.seq_in < ack_limit(s) && n.synced >= s.ack_at {
		at := out_begin(s, .Ack)
		write_varint(&s.out, s.seq_in)
		for row in s.refused {
			write_pair(&s.out, row)
		}
		for seq in s.refused_cells {
			write_varint(&s.out, seq)
		}
		frame_end(&s.out, at)
		s.acked_in = s.seq_in
		clear(&s.refused)
		clear(&s.refused_cells)
		s.ack_prior = {}
	} else if p := s.ack_prior; p.seq > s.acked_in && p.seq < ack_limit(s) && n.synced >= p.at {
		at := out_begin(s, .Ack)
		write_varint(&s.out, p.seq)
		for row in s.refused[:p.refused] {
			write_pair(&s.out, row)
		}
		for seq in s.refused_cells[:p.cells] {
			write_varint(&s.out, seq)
		}
		frame_end(&s.out, at)
		s.acked_in = p.seq
		remove_range(&s.refused, 0, p.refused)
		remove_range(&s.refused_cells, 0, p.cells)
		s.ack_prior = {}
	}
	took_send(s)
}

@(private)
flush_changes :: proc(s: ^Session, high := OUT_HIGH, windowed := true, first := false) -> bool {
	n := s.node
	s.lag.waits = false
	if s.narrowed {
		return true
	}
	s.counts_due ||= s.cursor != n.events.next
	if s.cursor < n.events.first && !s.missed && s.cursor >= n.events.known {
		s.cursor = n.events.first
	}
	if len(s.out) - s.sent >= high || (windowed && !window_open(s, first)) {
		return true
	}
	if s.cursor < n.events.first && !unit_step(s, proc(s: ^Session, _: ^Task) {resync(s)}) {
		return false
	}
	for s.cursor < n.events.next && len(s.out) - s.sent < high && (!windowed || window_open(s, first)) {
		s.lag.room, s.lag.most = flush_room(s, high, windowed, first)
		if !unit_step(s, flush_one) {
			return false
		}
		if s.lag.wait {
			s.lag.wait, s.lag.waits = false, true
			break
		}
	}
	return true
}

@(private)
flush_room :: proc(s: ^Session, high: int, windowed, first: bool) -> (room, most: int) {
	room, most = high - (len(s.out) - s.sent), high
	if windowed && window_held(s) {
		size := s.window.size if s.window.size > 0 else WINDOW_START
		open := size + (WINDOW_HEADROOM if first else 0) + u64(s.bulk_more)
		room = min(room, int(open - min(open, window_in_flight(s))))
		most = min(most, int(open))
	}
	return clamp(room, 0, MAX_COMMIT - RECORD_EMPTY), clamp(most, 0, MAX_COMMIT - RECORD_EMPTY)
}

@(private)
overwritten_by :: proc(r: ^Ring, at, from, last: u64) -> u64 {
	ring := u64(len(r.items))
	it := &r.items[at % ring]
	for i in from ..= last {
		y := &r.items[i % ring]
		if y.row != it.row || y.again {
			continue
		}
		if y.kind == .Grave || (y.slot == it.slot && (y.kind == .Value || y.kind == .Place) && stamp_less(it.stamp, y.stamp)) {
			return i
		}
	}
	return last if it.kind == .Piece || it.kind == .Bundle else at
}

@(private)
sent_size :: proc(s: ^Session, it: ^Slotted, resealed: bool) -> int {
	if !resealed {
		return int(it.size)
	}
	v, held := tree_get(&s.node.store, s.node.cells, cell_key(it.row, it.slot, it.kind, it.stamp))
	return record_cost(place_unpack(v).len) if held else 0
}

@(private)
commit_end :: proc(r: ^Ring, at: u64) -> u64 {
	ring := u64(len(r.items))
	e := at
	for !r.items[e % ring].end && e + 1 < r.next {
		e += 1
	}
	return e
}

@(private)
flush_one :: proc(s: ^Session, _: ^Task) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	s.lag.wait = false
	n := s.node
	r := &n.events
	ring := u64(len(r.items))
	a := s.cursor
	e := commit_end(r, a)
	z := e
	alone := a < s.lag.rough
	later := e + 1 < r.next
	seen := make([dynamic]u8, context.temp_allocator)
	whole: map[Id]bool
	whole.allocator = context.temp_allocator
	guess := 0
	again := false
	for i := a; i <= z; i += 1 {
		it := &r.items[i % ring]
		if i > e && !alone && !record_fits(RECORD_EMPTY + guess) {
			alone = true
			s.lag.rough = commit_end(r, i) + 1
			z = e
			break
		}
		append(&seen, 0)
		if it.origin == s.from {
			continue
		}
		c := ring_at(r, i)
		was, now, level := change_seen(s, &c)
		if !was && !now {
			continue
		}
		seen[i - a] = 2 if !was || (!level && c.kind == .Place) else 1
		guess += int(it.size)
		again ||= it.again
		if seen[i - a] == 2 {
			whole[it.row] = true
		}
		if alone || !later {
			continue
		}
		last, ok := lag_rows(s, a)[it.row]
		if !ok || last <= i || last <= z {
			continue
		}
		if seen[i - a] == 2 {
			z = commit_end(r, last)
		} else if _, held := tree_get(&n.store, n.cells, cell_key(it.row, it.slot, it.kind, it.stamp)); !held {
			z = max(z, commit_end(r, overwritten_by(r, i, max(i, z) + 1, last)))
		}
	}
	twice: map[u64]bool
	twice.allocator = context.temp_allocator
	if again {
		will := make(map[Key]bool, context.temp_allocator)
		for i in a ..= z {
			it := &r.items[i % ring]
			if whole[it.row] || seen[i - a] == 0 || it.origin == s.from {
				continue
			}
			k := cell_key(it.row, it.slot, it.kind, it.stamp)
			if it.again && will[k] {
				twice[i] = true
			}
			will[k] = true
		}
	}
	size := 0
	if !alone && (z > e || s.cells.start != 0 || len(whole) > 0) {
		resealed := r.again > e + 1
		one, most := 0, 0
		for i in a ..= z {
			it := &r.items[i % ring]
			if !it.again if whole[it.row] else seen[i - a] != 0 && it.origin != s.from && (len(twice) == 0 || !twice[i]) {
				one += sent_size(s, it, resealed)
			}
			if it.end || i == z {
				size += one
				most = max(most, one)
				one = 0
			}
		}
		if z > e && (size - most > s.lag.most || !record_fits(RECORD_EMPTY + size)) {
			alone = true
			s.lag.rough = z + 1
		} else if z > e && size - most > s.lag.room {
			s.lag.wait = true
			return
		}
	}
	stands: map[Id]bool
	stands.allocator = context.temp_allocator
	ahead := false
	if alone {
		z = e
		size = 0
		clear(&whole)
		for i in a ..= e {
			if seen[i - a] == 2 {
				whole[r.items[i % ring].row] = true
			}
		}
		keys := lag_keys(s, a)
		for row in whole {
			scan := row_scan(&n.store, row, PLACE, PLACE_LAST)
			for leaf in tree_next(&scan) {
				if at, ok := keys[leaf.key]; ok && at > e {
					stands[row] = true
				}
			}
		}
		for i in a ..= e {
			it := &r.items[i % ring]
			if !whole[it.row] && seen[i - a] != 0 && it.origin != s.from && (len(twice) == 0 || !twice[i]) {
				if v, held := tree_get(&n.store, n.cells, cell_key(it.row, it.slot, it.kind, it.stamp)); held {
					size += record_cost(place_unpack(v).len)
				}
			}
		}
		places := 0
		for row in whole {
			scan := row_scan(&n.store, row)
			for leaf in tree_next(&scan) {
				at, ok := keys[leaf.key]
				if !ok || at < a {
					continue
				}
				_, place := cell_unkey(leaf)
				if at <= e {
					size += record_cost(place.len)
				} else if stands[row] && place.kind == .Place {
					places += record_cost(place.len)
				}
			}
		}
		if record_fits(RECORD_EMPTY + size + places) {
			size += places
		} else {
			ahead = true
		}
	}
	s.atomic = false
	s.grouped = true
	s.unit = {}
	for i in a ..= z {
		it := &r.items[i % ring]
		if it.local && it.origin != s.from && (whole[it.row] || seen[i - a] != 0) {
			s.unit = LOCAL_UNIT
			break
		}
	}
	defer {
		s.grouped = false
		s.unit = {}
	}
	if len(whole) > 0 {
		done := make(map[Id]bool, len(whole), context.temp_allocator)
		for i in a ..= z {
			row := r.items[i % ring].row
			if whole[row] && !done[row] {
				done[row] = true
				emit_older(s, row, a, e if stands[row] && ahead else max(u64))
			}
		}
	}
	if s.cells.start != 0 && (!record_fits(s.cells.held + size) || len(s.out) - s.cells.start > CELLS_FRAME) {
		cells_close(s)
	}
	s.atomic = true
	covered: map[Id]bool
	covered.allocator = context.temp_allocator
	for i in a ..= z {
		it := &r.items[i % ring]
		if whole[it.row] {
			if !covered[it.row] {
				covered[it.row] = true
				emit_newer(s, it.row, a, z, stands[it.row] && !ahead)
			}
		} else if it.origin != s.from && seen[i - a] != 0 && (len(twice) == 0 || !twice[i]) {
			if cell, ok := store_cell(&n.store, it.row, it.slot, it.kind, it.stamp); ok {
				emit_cell(s, &cell)
			} else if s.role != .Open {
				for &x in store_void_cells(&n.store, it.row, it.slot, it.kind, it.stamp) {
					emit_cell(s, &x)
					for &y in void_kin(&n.store, &x) {
						emit_cell(s, &y)
					}
				}
			}
		}
	}
	s.cursor = z + 1
	s.atomic = false
	if s.cells.start != 0 && (s.cells.unit == LOCAL_UNIT || len(s.out) - s.cells.start > CELLS_FRAME) {
		cells_close(s)
	}
}

@(private)
LOCAL_UNIT :: Id{max(u64), max(u64)}

@(private)
cell_authored :: proc(n: ^Node, c: ^Cell) -> bool {
	if n.keys == nil {
		return false
	}
	info := roster_scope(&n.roster, row_scope(c.row))
	if info == nil || .Signed not_in info.flags {
		return false
	}
	g, ok := cell_signing(info, c)
	return ok && g.author < u64(len(n.roster.members)) && n.roster.members[g.author].device == n.keys.device
}

@(private)
emit_older :: proc(s: ^Session, row: Id, from, places: u64) {
	n := s.node
	keys := lag_keys(s, from)
	scan := row_scan(&n.store, row)
	for leaf in tree_next(&scan) {
		c, place := cell_unkey(leaf)
		if at, ok := keys[leaf.key]; ok && at >= from && (at <= places || c.kind != .Place) {
			continue
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c.body = log_bytes(&n.store, place.off, place.len)
		emit_cell(s, &c)
	}
}

@(private)
emit_newer :: proc(s: ^Session, row: Id, from, to: u64, places: bool) {
	n := s.node
	keys := lag_keys(s, from)
	scan := row_scan(&n.store, row)
	for leaf in tree_next(&scan) {
		c, place := cell_unkey(leaf)
		if at, ok := keys[leaf.key]; !ok || at < from || (at > to && (!places || c.kind != .Place)) {
			continue
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c.body = log_bytes(&n.store, place.off, place.len)
		emit_cell(s, &c)
	}
	typing_owed(s, row)
}

@(private)
lag_rows :: proc(s: ^Session, from: u64) -> ^map[Id]u64 {
	return lag_index(&s.lag.rows, &s.node.events, from, proc(it: ^Slotted) -> Id {return it.row})
}

@(private)
lag_keys :: proc(s: ^Session, from: u64) -> ^map[Key]u64 {
	return lag_index(&s.lag.keys, &s.node.events, from, proc(it: ^Slotted) -> Key {return cell_key(it.row, it.slot, it.kind, it.stamp)})
}

@(private)
lag_index :: proc(l: ^Lag_Index($K), r: ^Ring, from: u64, key: proc(it: ^Slotted) -> K) -> ^map[K]u64 {
	if !l.on || from < l.from || from - l.from > l.to - from {
		clear(&l.at)
		l.from, l.to, l.on = from, from, true
	}
	for i in max(l.to, r.first) ..< r.next {
		if it := &r.items[i % u64(len(r.items))]; !it.again {
			l.at[key(it)] = i
		}
	}
	l.to = r.next
	return &l.at
}

@(private)
node_dropped :: proc(data: rawptr, c: ^Change, at: u64) {
	n := (^Node)(data)
	for s in n.sessions {
		if s.cursor <= at && !s.missed && c.origin != s.from {
			was, now, _ := change_seen(s, c)
			s.missed = !s.ready || was || now
		}
	}
}

@(private)
node_low :: proc(data: rawptr) -> u64 {
	n := (^Node)(data)
	low := n.events.next
	for s in n.sessions {
		if s.ready && !s.missed && !s.narrowed && !s.closing && s.cursor >= n.events.first {
			low = min(low, s.cursor)
		}
	}
	return low
}

@(private)
change_seen :: proc(s: ^Session, c: ^Change) -> (was, now, level: bool) {
	now = (s.initiator || node_tracks(s.node)) && s.peer_full
	was = now && (len(c.before) > 0 || len(c.after) == 0)
	level = was && s.settled
	for &w in s.watches {
		if !w.data {
			continue
		}
		for k in c.before {
			if range_has(&w, k) {
				was = true
				level ||= w.level
			}
		}
		for k in c.after {
			now ||= range_has(&w, k)
		}
	}
	if !now && s.role == .Open && session_shows(s, c.row) {
		was, now, level = true, true, true
	}
	return
}

@(private)
run_task :: proc(s: ^Session, t: ^Task) {
	n := s.node
	task := t^
	switch task.kind {
	case .Row, .Cell:
		last := Key{task.row[0], task.row[1], 256 << 8, 0, 0}
		if task.kind == .Cell {
			last = key_next(task.hi)
		}
		if next, more := emit_run(s, task.row, task.lo, last); more {
			t.lo = next
			return
		}
		task_done(s)
		if task.kind == .Row {
			typing_owed(s, task.row)
			if s.role != .Open && n.voids.root != 0 {
				s.void_told[task.row] = {n.void_gen + 1, n.roster.serial, s.void_asked[task.row]}
			}
		}
	case .Fill:
		if task.at != {} {
			if !fill_keeps(s, key_prev(task.lo)) {
				t.at = {}
			} else if next, more := emit_run(s, task.row, task.at, {task.row[0], task.row[1], 256 << 8, 0, 0}); more {
				t.at = next
				return
			} else {
				t.at = {}
				typing_owed(s, task.row)
				if len(s.out) - s.sent >= OUT_HIGH + s.bulk_more {
					return
				}
			}
		}
		scan := tree_scan(n, n.shelf, task.lo, task.hi)
		for {
			leaf, ok := tree_next(&scan)
			if !ok {
				task_done(s)
				return
			}
			t.lo = key_next(leaf.key)
			if fill_keeps(s, leaf.key) {
				row := key_row(leaf.key)
				if next, more := emit_run(s, row, {}, {row[0], row[1], 256 << 8, 0, 0}); more {
					t.row, t.at = row, next
					return
				}
				typing_owed(s, row)
			}
			if len(s.out) - s.sent >= OUT_HIGH + s.bulk_more {
				return
			}
		}
	case .Synced:
		if !task.restart && !task.denied {
			for w in s.watches {
				if w.id == task.watch && (key_less(w.lo, task.lo) || key_less(task.hi, w.hi)) {
					task_done(s)
					return
				}
			}
		}
		missed := store_misses(&n.store)
		beyond := make([][2]int, len(s.watches), context.temp_allocator)
		for &w, i in s.watches {
			if w.id == task.watch && !task.restart && w.data {
				beyond[i][0], beyond[i][1] = watch_beyond(n, &w)
			}
		}
		if store_misses(&n.store) != missed {
			return
		}
		task_done(s)
		for &w, i in s.watches {
			if w.id == task.watch {
				w.level = !task.restart
				w.settled = task.settled
				task.lo, task.hi = w.lo, w.hi
				if task.restart || !w.data {
					continue
				}
				w.before, w.after = beyond[i][0], beyond[i][1]
				task.before, task.after = w.before, w.after
			}
		}
		send_synced(s, &task)
	}
}

@(private)
send_synced :: proc(s: ^Session, t: ^Task) {
	cells_close(s)
	at := out_begin(s, .Synced)
	write_varint(&s.out, t.watch)
	write_u8(&s.out, u8(Synced_Flags{settled = t.settled, restart = t.restart, denied = t.denied}))
	write_key(&s.out, t.lo)
	write_key(&s.out, t.hi)
	write_varint(&s.out, u64(t.before))
	write_varint(&s.out, u64(t.after))
	frame_end(&s.out, at)
}

@(private)
session_recompare :: proc(s: ^Session) {
	if !s.ready {
		return
	}
	if !flush_changes(s) {
		s.recompare = true
		return
	}
	if s.cursor != s.node.events.next || len(s.out) - s.sent >= OUT_HIGH || !window_open(s) {
		s.recompare = true
		return
	}
	if s.role == .Open {
		resync(s)
		return
	}
	for &w in s.watches {
		if w.data && key_less(w.lo, w.hi) {
			w.level = false
			recon_unfilled(s, &w)
		}
	}
}

@(private)
resync :: proc(s: ^Session) {
	n := s.node
	missed := store_misses(&n.store)
	bounds, moved := windows_bounded(s, level = false)
	if store_misses(&n.store) != missed {
		return
	}
	s.cursor, s.missed = n.events.next, false
	if n.host.questions.again != nil && s.role == .Open {
		n.host.questions.again(n.host.questions.data, s)
	}
	for &w, i in s.watches {
		if !w.data {
			continue
		}
		w.level = false
		if s.role == .Open {
			if moved[i] {
				w.lo, w.hi = bounds[i][0], bounds[i][1]
			}
			queue_begun_again(s, w.id, w.lo, w.hi)
			settled := true
			for &it in n.interests {
				settled &&= it.session != s.id || it.watch.id != w.id || interest_sure(n, &it)
			}
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = settled})
		} else {
			recon_unfilled(s, &w)
		}
	}
	if s.peer_full {
		if (s.initiator || n.becoming) && n.full {
			s.paused = false
			roots_send(s, afresh = true)
		}
		if node_tracks(n) {
			outbox_send(s)
		}
	}
}
