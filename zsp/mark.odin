package zsp

import "base:runtime"
import "core:crypto"
import "core:slice"

MARK_EVERY :: 32 << 10
PART_MOST :: 32 << 10
HAND_LEAST :: 64 << 10
HAND_MOST :: 8 << 20
WAITING_LEAST :: 32 << 10
WAITING_MOST :: 2 << 20
HAND_BUDGET :: 16 << 20
MARK_STALL :: 20_000
MARK_SLOW :: 1000
MARK_IDLE :: 2000
MARK_RTT_UNKNOWN :: 100
MARK_RATE_SPAN :: 1000
DEVICE_SHARE :: 4
PEER_SESSIONS_MOST :: 4
LATER :: 0xff

@(private)
Mark_At :: struct {
	at:    u64,
	token: u64,
	time:  u64,
}

@(private)
Marks :: struct {
	on:         bool,
	begun:      bool,
	confirmed:  u64,
	last:       u64,
	scanned:    u64,
	held:       [dynamic]Mark_At,
	head:       int,
	stamped:    int,
	took:       [dynamic][2]u64,
	took_given: u64,
	rosters:    [dynamic]u64,
	allow:      int,
	round_at:   u64,
	round_time: u64,
	rtt:        u64,
	heard:      u64,
	slowed:     u64,
	rate:       [2][2]u64,
	error_at:   u64,
	error_due:  bool,
}

@(private)
Roster_Out :: struct {
	serial: u64,
	bytes:  []byte,
	users:  int,
}

hand_least :: proc(n: ^Node) -> int {
	return n.hand_least if n.hand_least > 0 else HAND_LEAST
}

hand_most :: proc(n: ^Node) -> int {
	return max(n.hand_most if n.hand_most > 0 else HAND_MOST, hand_least(n))
}

hand_budget :: proc(n: ^Node) -> int {
	return n.hand_budget if n.hand_budget > 0 else HAND_BUDGET
}

@(private)
waiting_most :: proc(n: ^Node) -> int {
	return n.waiting_most if n.waiting_most > 0 else WAITING_MOST
}

@(private)
took_handed :: proc(s: ^Session) -> u64 {
	m := &s.marks
	for len(m.took) > 0 && m.took[0][1] <= s.taken {
		m.took_given += m.took[0][1] - m.took[0][0]
		ordered_remove(&m.took, 0)
	}
	partly := s.taken - min(m.took[0][0], s.taken) if len(m.took) > 0 else 0
	return s.taken - min(m.took_given + partly, s.taken)
}

@(private)
session_made :: proc(s: ^Session) -> u64 {
	return s.taken + u64(len(s.out) - s.sent)
}

@(private)
marks_begin :: proc(s: ^Session) {
	m := &s.marks
	if m.begun {
		return
	}
	m.begun = true
	at := session_made(s)
	m.confirmed, m.last, m.scanned = s.taken, at, at
	m.allow = hand_least(s.node)
	m.round_at, m.round_time, m.heard = s.taken, s.node.now, s.node.now
	m.rate = {{s.taken, s.node.now}, {s.taken, s.node.now}}
}

@(private)
mark_put :: proc(s: ^Session, w: ^[dynamic]byte, pos: ^u64) {
	token: u64
	crypto.rand_bytes(([^]byte)(&token)[:8])
	before := len(w)
	at := frame_begin(w, .Mark)
	write_u64(w, token)
	frame_end(w, at)
	pos^ += u64(len(w) - before)
	s.marks.last = pos^
	append(&s.marks.held, Mark_At{at = pos^, token = token})
}

@(private)
part_put :: proc(s: ^Session, w: ^[dynamic]byte, pos: ^u64, chunk: []byte) {
	before := len(w)
	at := frame_begin(w, .Part)
	append(w, ..chunk)
	frame_end(w, at)
	pos^ += u64(len(w) - before)
	mark_put(s, w, pos)
}

@(private)
later_head :: proc(size: int) -> (head: [5]byte, n: int) {
	total := size + 1
	if total < 0x80 {
		head[0] = byte(total)
		head[1] = byte(Message.Roster)
		return head, 2
	}
	head = {byte(total) | 0x80, byte(total >> 7) | 0x80, byte(total >> 14) | 0x80, byte(total >> 21), byte(Message.Roster)}
	return head, 5
}

@(private)
scan :: proc(s: ^Session, expand := false) {
	m := &s.marks
	if !m.on || !s.greeted {
		return
	}
	marks_begin(s)
	cells_close(s)
	m.scanned = max(m.scanned, s.taken)
	end := session_made(s)
	if s.narrowed {
		end = min(end, max(s.narrowed_at, m.scanned))
	}
	if m.scanned >= end {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	n := s.node
	from := s.sent + int(m.scanned - s.taken)
	to := s.sent + int(end - s.taken)
	w := make([dynamic]byte, 0, to - from + 64, context.temp_allocator)
	pos := m.scanned
	i := from
	changed := false
	frames: for i < to {
		r := Reader{buf = s.out[i:to]}
		size := read_varint(&r)
		if r.bad || size == 0 || size > u64(len(r.buf) - r.pos) {
			break
		}
		whole := r.pos + int(size)
		frame := s.out[i:][:whole]
		kind := frame[r.pos]
		switch {
		case kind == LATER:
			body := Reader{buf = frame[r.pos + 1:]}
			serial, offset := read_u64(&body), read_u64(&body)
			if !expand || pos - s.taken >= 2 * PART_MOST {
				break frames
			}
			changed = true
			src := roster_out_find(n, serial)
			head, hn := later_head(len(src))
			total := u64(hn + len(src))
			chunk := make([dynamic]byte, 0, PART_MOST, context.temp_allocator)
			for offset < total && pos - s.taken < 2 * PART_MOST {
				step := min(total - offset, PART_MOST)
				clear(&chunk)
				for at := offset; at < offset + step; {
					if at < u64(hn) {
						append(&chunk, head[at])
						at += 1
						continue
					}
					more := min(offset + step - at, u64(len(src)) - (at - u64(hn)))
					append(&chunk, ..src[at - u64(hn):][:more])
					at += more
				}
				part_put(s, &w, &pos, chunk[:])
				offset += step
			}
			i += whole
			if offset < total {
				at := frame_begin(&w, Message(LATER))
				write_u64(&w, serial)
				write_u64(&w, offset)
				frame_end(&w, at)
				break frames
			}
			roster_out_drop(s, serial)
			continue frames
		case Message(kind) == .Took:
			append(&m.took, [2]u64{pos, pos + u64(whole)})
			append(&w, ..frame)
			pos += u64(whole)
		case whole > PART_MOST:
			changed = true
			for off := 0; off < whole; off += PART_MOST {
				part_put(s, &w, &pos, frame[off:min(off + PART_MOST, whole)])
			}
			i += whole
			continue frames
		case:
			append(&w, ..frame)
			pos += u64(whole)
		}
		i += whole
		if pos - m.last >= MARK_EVERY {
			changed = true
			mark_put(s, &w, &pos)
		}
	}
	if changed {
		grew := len(w) - (i - from)
		remove_range(&s.out, from, i)
		inject_at_elems(&s.out, from, ..w[:])
		if s.narrowed {
			s.narrowed_at = u64(i64(s.narrowed_at) + i64(grew))
		}
	}
	m.scanned = pos
}

@(private)
out_begin :: proc(s: ^Session, kind: Message) -> int {
	scan(s)
	return frame_begin(&s.out, kind)
}

@(private)
roster_out_find :: proc(n: ^Node, serial: u64) -> []byte {
	for x in n.rosters_out {
		if x.serial == serial {
			return x.bytes
		}
	}
	return nil
}

@(private)
roster_out_take :: proc(s: ^Session, serial: u64, bytes: []byte) {
	n := s.node
	append(&s.marks.rosters, serial)
	for &x in n.rosters_out {
		if x.serial == serial {
			x.users += 1
			return
		}
	}
	append(&n.rosters_out, Roster_Out{serial, slice.clone(bytes), 1})
}

@(private)
roster_out_drop :: proc(s: ^Session, serial: u64) {
	m := &s.marks
	for x, i in m.rosters {
		if x == serial {
			ordered_remove(&m.rosters, i)
			roster_out_free(s.node, serial)
			return
		}
	}
}

@(private)
roster_out_free :: proc(n: ^Node, serial: u64) {
	for &x, i in n.rosters_out {
		if x.serial == serial {
			x.users -= 1
			if x.users <= 0 {
				delete(x.bytes)
				unordered_remove(&n.rosters_out, i)
			}
			return
		}
	}
}

@(private)
roster_later :: proc(s: ^Session, r: ^Roster) -> bool {
	if !s.marks.on || !s.marks.begun || s.narrowed || len(r.bytes) + 6 <= PART_MOST {
		return false
	}
	m := &s.marks
	scan(s)
	rd := Reader{buf = s.out[s.sent + int(min(m.scanned, session_made(s)) - s.taken):]}
	for rd.pos < len(rd.buf) {
		size := read_varint(&rd)
		if rd.bad || size == 0 || size > u64(len(rd.buf) - rd.pos) {
			break
		}
		at := rd.pos
		rd.pos += int(size)
		if rd.buf[at] != LATER {
			continue
		}
		body := Reader{buf = rd.buf[at + 1:rd.pos]}
		old, offset := read_u64(&body), read_u64(&body)
		if offset != 0 {
			continue
		}
		roster_out_take(s, r.serial, r.bytes)
		roster_out_drop(s, old)
		put_u64(rd.buf[at + 1:], r.serial)
		return true
	}
	roster_out_take(s, r.serial, r.bytes)
	at := out_begin(s, Message(LATER))
	write_u64(&s.out, r.serial)
	write_u64(&s.out, 0)
	frame_end(&s.out, at)
	return true
}

@(private)
marks_closed :: proc(s: ^Session) {
	m := &s.marks
	for serial in m.rosters {
		roster_out_free(s.node, serial)
	}
	delete(m.rosters)
	delete(m.held)
	delete(m.took)
	delete(s.part)
	delete(s.echoes)
}

@(private)
marks_sent :: proc(s: ^Session) {
	m := &s.marks
	if !m.on {
		return
	}
	now := max(s.node.now, 1)
	idle := m.head >= m.stamped
	for m.stamped < len(m.held) && m.held[m.stamped].at <= s.taken {
		m.held[m.stamped].time = now
		m.stamped += 1
	}
	if idle && m.head < m.stamped {
		m.rate = {{m.confirmed, now}, {m.confirmed, now}}
	}
	if m.head > 256 && 2 * m.head > len(m.held) {
		remove_range(&m.held, 0, m.head)
		m.stamped -= m.head
		m.head = 0
	}
}

@(private)
on_mark :: proc(s: ^Session, r: ^Reader) {
	token := read_u64(r)
	if r.bad || r.pos != len(r.buf) {
		r.bad = true
		return
	}
	if s.peer_relay {
		append(&s.echoes, token)
		return
	}
	m := &s.marks
	if !m.on {
		r.bad = true
		return
	}
	for i in m.head ..< len(m.held) {
		x := m.held[i]
		if x.token != token {
			continue
		}
		now := s.node.now
		if x.time != 0 {
			rtt := max(now - min(x.time, now), 1)
			if m.rtt == 0 || rtt < m.rtt {
				m.rtt = rtt
			}
		}
		m.confirmed = max(m.confirmed, x.at)
		m.head = i + 1
		m.stamped = max(m.stamped, m.head)
		m.heard = now
		if now - min(m.rate[1][1], now) >= MARK_RATE_SPAN {
			m.rate[0], m.rate[1] = m.rate[1], {m.confirmed, now}
		}
		if m.confirmed - min(m.round_at, m.confirmed) >= u64(m.allow) {
			if now - min(m.round_time, now) <= 2 * max(m.rtt, 1) + 2 {
				marks_grow(s)
			}
			m.round_at, m.round_time = m.confirmed, now
		}
		return
	}
}

@(private)
marks_grow :: proc(s: ^Session) {
	m := &s.marks
	n := s.node
	want := min(2 * m.allow, hand_most(n)) - m.allow
	if want <= 0 {
		return
	}
	room := min(hand_budget(n) - node_charged(n), hand_budget(n) / DEVICE_SHARE - device_charged(n, s.peer))
	m.allow += clamp(room, 0, want)
}

@(private)
part_of :: proc(s: ^Session, chunk: []byte) -> (kind: Message, whole: bool, bad: bool) {
	head: [11]byte
	k := 0
	for b in s.part {
		if k == len(head) {
			break
		}
		head[k] = b
		k += 1
	}
	for b in chunk {
		if k == len(head) {
			break
		}
		head[k] = b
		k += 1
	}
	r := Reader{buf = head[:k]}
	size := read_varint(&r)
	if r.bad {
		return .Part, false, k >= 10
	}
	if size == 0 || size > MAX_FRAME {
		return .Part, false, true
	}
	need := r.pos + int(size)
	have := len(s.part) + len(chunk)
	if have > need {
		return .Part, false, true
	}
	if have < need {
		return .Part, false, false
	}
	return Message(head[r.pos]) if r.pos < k else .Part, true, false
}

@(private)
part_kind :: proc(s: ^Session, frame: []byte) -> Message {
	if Message(frame[0]) != .Part {
		return Message(frame[0])
	}
	kind, whole, _ := part_of(s, frame[1:])
	return kind if whole else .Part
}

@(private)
on_part :: proc(s: ^Session, chunk: []byte) -> Fault {
	if !s.peer_relay || s.role != .Peer || len(chunk) == 0 {
		return .Malformed
	}
	kind, whole, bad := part_of(s, chunk)
	if bad || (whole && (kind == .Part || kind == .Mark || kind == .Hello)) {
		return .Malformed
	}
	append(&s.part, ..chunk)
	if !whole {
		return .None
	}
	s.part_whole = true
	r := Reader{buf = s.part[:]}
	_ = read_varint(&r)
	return session_frame(s, s.part[r.pos:])
}

@(private)
part_done :: proc(s: ^Session) {
	if s.part_whole {
		delete(s.part)
		s.part = {}
		s.part_whole = false
	}
}

@(private)
out_boundary :: proc(s: ^Session) -> u64 {
	s.out_next = max(s.out_next, s.taken)
	return s.out_next
}

@(private)
out_insert :: proc(s: ^Session, pos: u64, bytes: []byte) {
	cells_close(s)
	inject_at_elems(&s.out, s.sent + int(pos - s.taken), ..bytes)
	grew := u64(len(bytes))
	for &x in s.marks.took {
		if x[0] >= pos {
			x[0] += grew
			x[1] += grew
		}
	}
	if s.narrowed && s.narrowed_at >= pos {
		s.narrowed_at += grew
	}
	if s.out_floor > pos {
		s.out_floor += grew
	}
}

@(private)
echoes_put :: proc(s: ^Session) {
	if len(s.echoes) == 0 {
		return
	}
	w := make([dynamic]byte, 0, 13 * len(s.echoes), context.temp_allocator)
	for token in s.echoes {
		at := frame_begin(&w, .Mark)
		write_u64(&w, token)
		frame_end(&w, at)
	}
	clear(&s.echoes)
	out_insert(s, out_boundary(s), w[:])
}

@(private)
error_first :: proc(s: ^Session) {
	m := &s.marks
	if !m.error_due || !s.closing || s.narrowed {
		return
	}
	m.error_due = false
	p, e := out_boundary(s), m.error_at
	if e <= p {
		return
	}
	cells_close(s)
	remove_range(&s.out, s.sent + int(p - s.taken), s.sent + int(e - s.taken))
	for len(m.held) > m.head && m.held[len(m.held) - 1].at > p {
		pop(&m.held)
	}
	m.stamped = min(m.stamped, len(m.held))
	for len(m.took) > 0 && m.took[len(m.took) - 1][0] >= p {
		pop(&m.took)
	}
	m.scanned = min(m.scanned, p)
	m.last = min(m.last, p)
	s.out_floor = min(s.out_floor, p)
}

session_handed :: proc(s: ^Session) -> int {
	m := &s.marks
	if !m.on || !m.begun {
		return 0
	}
	return int(s.taken - min(m.confirmed, s.taken))
}

session_allowed :: proc(s: ^Session) -> bool {
	m := &s.marks
	return !m.on || !m.begun || m.confirmed + u64(m.allow) > s.taken
}

session_handable :: proc(s: ^Session) -> int {
	m := &s.marks
	if !m.on || !m.begun {
		return max(int)
	}
	limit := min(m.confirmed + u64(m.allow), m.scanned)
	return int(limit - min(limit, s.taken))
}

session_allowance :: proc(s: ^Session) -> int {
	return s.marks.allow if s.marks.on && s.marks.begun else 0
}

@(private)
waiting_frame_most :: proc(s: ^Session) -> int {
	m := &s.marks
	at := m.scanned
	for i in m.head ..< len(m.held) {
		if m.held[i].at >= s.taken {
			at = min(at, m.held[i].at)
			break
		}
	}
	if at < s.taken {
		return 0
	}
	r := Reader{buf = s.out[s.sent + int(at - s.taken):]}
	most, run := 0, 0
	for r.pos < len(r.buf) {
		start := r.pos
		size := read_varint(&r)
		if r.bad || size == 0 || size > u64(len(r.buf) - r.pos) {
			break
		}
		kind := Message(r.buf[r.pos])
		r.pos += int(size)
		whole := r.pos - start
		#partial switch kind {
		case .Part, .Mark:
			run += whole
		case:
			run = whole
		}
		most = max(most, run)
		if kind != .Part && kind != .Mark {
			run = 0
		}
	}
	return min(most, MAX_FRAME + MAX_FRAME / 64)
}

session_waiting_beyond :: proc(s: ^Session) -> bool {
	most := waiting_most(s.node) + session_allowance(s)
	waiting := session_backlog(s)
	if waiting <= most {
		return false
	}
	return !s.marks.on || waiting - waiting_frame_most(s) > most
}

session_marks :: proc(s: ^Session) -> bool {
	return s.marks.on
}

session_due :: proc(s: ^Session) -> u64 {
	m := &s.marks
	if !m.on || m.head >= len(m.held) || m.held[m.head].time == 0 {
		return 0
	}
	return m.held[m.head].time + MARK_STALL
}

session_tend :: proc(s: ^Session) -> bool {
	m := &s.marks
	if !m.on || !m.begun {
		return true
	}
	now := s.node.now
	least := hand_least(s.node)
	if m.head < len(m.held) && m.held[m.head].time != 0 {
		late := now - min(m.held[m.head].time, now)
		if late > MARK_STALL {
			return false
		}
		slow := max(4 * m.rtt, MARK_SLOW)
		if late > slow && now - min(m.slowed, now) > slow && m.allow > least {
			m.allow = max(m.allow / 2, least)
			m.slowed = now
		}
	} else if m.allow > least && now - min(m.heard, now) > MARK_IDLE {
		m.allow = least
	}
	return true
}

session_pinned :: proc(s: ^Session) -> (all: int) {
	for serial in s.marks.rosters {
		for x in s.node.rosters_out {
			if x.serial == serial {
				all += (len(x.bytes) + x.users - 1) / max(x.users, 1)
				break
			}
		}
	}
	return
}

session_cost :: proc(s: ^Session) -> int {
	return session_handed(s) + session_backlog(s) + session_pinned(s) + cap(s.input) + s.early_bytes
}

session_charge :: proc(s: ^Session) -> int {
	m := &s.marks
	if !m.on || !m.begun {
		return 0
	}
	return max(max(m.allow, session_cost(s)) - hand_least(s.node) - WAITING_LEAST, 0)
}

device_charged :: proc(n: ^Node, device: Key32) -> (all: int) {
	for x in n.sessions {
		if x.peer == device && !x.closing {
			all += session_charge(x)
		}
	}
	return
}

session_recharge :: proc(s: ^Session) {
	charge := 0 if s.closing else session_charge(s)
	s.node.charged += charge - s.charged
	s.charged = charge
}

node_charged :: proc(n: ^Node) -> int {
	n.charged = 0
	for x in n.sessions {
		x.charged = 0 if x.closing else session_charge(x)
		n.charged += x.charged
	}
	return n.charged
}

@(private)
session_late :: proc(s: ^Session) -> (late, rtt: u64) {
	m := &s.marks
	rtt = m.rtt if m.rtt > 0 else MARK_RTT_UNKNOWN
	if m.head < len(m.held) && m.held[m.head].time != 0 {
		now := s.node.now
		late = now - min(m.held[m.head].time, now)
	}
	return
}

session_drain :: proc(s: ^Session) -> u64 {
	m := &s.marks
	late, _ := session_late(s)
	cost := u64(session_cost(s))
	least := cost * MARK_RTT_UNKNOWN / u64(hand_least(s.node))
	if m.head >= m.stamped {
		return least
	}
	echoed := m.confirmed - min(m.rate[0][0], m.confirmed)
	span := max(s.node.now - min(m.rate[0][1], s.node.now), MARK_RTT_UNKNOWN)
	if echoed == 0 {
		return least + late
	}
	return max(cost * span / echoed, late)
}

node_overdrawn :: proc(n: ^Node, s: ^Session = nil) -> ^Session {
	if !n.marks_needed {
		return nil
	}
	if s != nil {
		session_recharge(s)
		if n.charged <= hand_budget(n) {
			return nil
		}
	}
	if node_charged(n) <= hand_budget(n) {
		return nil
	}
	worst: ^Session
	most, most_cost: u64
	for x in n.sessions {
		if !x.marks.on || !x.marks.begun || x.closing {
			continue
		}
		drain, cost := session_drain(x), u64(session_cost(x))
		if worst == nil || drain > most || drain == most && cost > most_cost {
			worst, most, most_cost = x, drain, cost
		}
	}
	return worst
}

session_shed :: proc(s: ^Session) {
	clear(&s.input)
	shrink(&s.input)
	resize(&s.out, s.sent)
	for l in s.lanes {
		resize(&l.out, l.sent)
	}
	clear(&s.live_owed)
	s.presence_due = false
	session_end(s, .Failed, say = false)
}

@(private)
peer_sessions_bound :: proc(s: ^Session) {
	n := s.node
	most := n.peer_sessions_most if n.peer_sessions_most > 0 else PEER_SESSIONS_MOST
	for {
		count := 0
		oldest: ^Session
		for x in n.sessions {
			if x != s && x.role == .Peer && x.peer == s.peer && x.greeted && !x.closing {
				count += 1
				if oldest == nil || x.id < oldest.id {
					oldest = x
				}
			}
		}
		if count < most {
			return
		}
		session_fail(oldest, .Denied)
	}
}

node_held :: proc(n: ^Node) -> (all: int) {
	for x in n.sessions {
		if x.marks.on {
			all += session_handed(x) + session_backlog(x) + cap(x.input)
		}
	}
	for x in n.rosters_out {
		all += len(x.bytes)
	}
	return
}
