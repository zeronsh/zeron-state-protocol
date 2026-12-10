package zsp

import "core:crypto"

MARK_EVERY :: 64 << 10
MARKS_MOST :: 16
HAND_MOST :: 512 << 10
WAITING_MOST :: 2 << 20
PEER_SESSIONS_MOST :: 4

@(private)
Mark_At :: struct {
	at:    u64,
	token: u64,
}

@(private)
Marks :: struct {
	on:         bool,
	begun:      bool,
	confirmed:  u64,
	last:       u64,
	held:       [MARKS_MOST]Mark_At,
	head, many: int,
	took:       [dynamic][2]u64,
	took_given: u64,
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
mark_due :: proc(s: ^Session) {
	m := &s.marks
	if !m.on || !s.ready || s.closing || s.cells.start != 0 {
		return
	}
	if !m.begun {
		m.begun = true
		m.confirmed, m.last = s.taken, session_made(s)
	}
	if session_made(s) - m.last < MARK_EVERY || m.many == MARKS_MOST {
		return
	}
	token: u64
	crypto.rand_bytes(([^]byte)(&token)[:8])
	at := frame_begin(&s.out, .Mark)
	write_u64(&s.out, token)
	frame_end(&s.out, at)
	m.last = session_made(s)
	m.held[(m.head + m.many) % MARKS_MOST] = {m.last, token}
	m.many += 1
}

@(private)
out_begin :: proc(s: ^Session, kind: Message) -> int {
	mark_due(s)
	return frame_begin(&s.out, kind)
}

@(private)
on_mark :: proc(s: ^Session, r: ^Reader) {
	token := read_u64(r)
	if r.bad || r.pos != len(r.buf) {
		r.bad = true
		return
	}
	if s.peer_relay {
		cells_close(s)
		at := frame_begin(&s.out, .Mark)
		write_u64(&s.out, token)
		frame_end(&s.out, at)
		return
	}
	m := &s.marks
	for i in 0 ..< m.many {
		x := m.held[(m.head + i) % MARKS_MOST]
		if x.token == token {
			m.confirmed = max(m.confirmed, x.at)
			m.head = (m.head + i + 1) % MARKS_MOST
			m.many -= i + 1
			return
		}
	}
}

session_handed :: proc(s: ^Session) -> int {
	m := &s.marks
	if !m.on || !m.begun {
		return 0
	}
	return int(s.taken - min(m.confirmed, s.taken))
}

session_handable :: proc(s: ^Session) -> int {
	m := &s.marks
	if !m.on || !m.begun {
		return max(int)
	}
	most := s.node.hand_most if s.node.hand_most > 0 else HAND_MOST
	limit := m.confirmed + u64(most)
	if m.many > 0 && m.held[m.head].at > s.taken {
		limit = max(limit, m.held[m.head].at)
	}
	return int(limit - min(limit, s.taken))
}

session_waiting_beyond :: proc(s: ^Session) -> bool {
	most := s.node.waiting_most if s.node.waiting_most > 0 else WAITING_MOST
	return session_backlog(s) > most
}

session_marks :: proc(s: ^Session) -> bool {
	return s.marks.on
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
