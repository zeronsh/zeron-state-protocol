package zsp

@(require_results)
session_save :: proc(s: ^Session, w: ^[dynamic]byte) -> bool {
	n := s.node
	if s.role != .Peer || n.staged != nil || len(s.input) > 0 || len(s.out) > 0 || len(s.live_owed) > 0 || !tasks_idle(s) || len(s.refused) > 0 || len(s.early_held) > 0 || s.closing || took_owed(s) || s.marks.head < len(s.marks.held) || len(s.marks.rosters) > 0 || len(s.part) > 0 || s.presence_due {
		return false
	}
	if s.cursor != n.events.next || s.counts_due || s.recompare || s.seq_in > s.acked_in || (s.greeted && !s.accepted) || !s.ready {
		return false
	}
	if replies_owed(s, between_steps = true) > 0 {
		return false
	}
	if node_calling(n, s) {
		return false
	}
	in_flight := window_in_flight(s) if window_held(s) else 0
	if in_flight > 2 * WINDOW_MAX {
		return false
	}
	write_varint(w, u64(s.id))
	write_u8(
		w,
		(1 if s.greeted else 0) | (2 if s.accepted else 0) | (4 if s.ready else 0) | (8 if s.peer_full else 0) | (16 if s.peer_relay else 0) | (32 if s.peer_took else 0) | (64 if in_flight > 0 else 0) | (128 if s.marks.on else 0),
	)
	append(w, ..s.peer[:])
	write_varint(w, s.peer_serial)
	write_varint(w, s.seq_out)
	write_varint(w, s.seq_in)
	write_varint(w, s.acked_in)
	if in_flight > 0 {
		write_varint(w, in_flight)
	}
	for &x in s.watches {
		write_varint(w, x.id)
		interest: u64
		for &it in n.interests {
			if it.session == s.id && it.watch.id == x.id {
				interest = it.id
			}
		}
		write_u8(
			w,
			(1 if x.data else 0) | (2 if x.live else 0) | (4 if x.level else 0) | (8 if interest != 0 else 0) | (16 if x.counts else 0) | (32 if x.settled else 0) | (64 if x.counts else 0),
		)
		write_key(w, x.lo)
		write_key(w, x.hi)
		if interest != 0 {
			write_varint(w, interest)
		}
		if x.counts {
			write_varint(w, u64(x.before))
			write_varint(w, u64(x.after))
		}
	}
	return true
}

@(require_results)
session_load :: proc(n: ^Node, bytes: []byte) -> (s: ^Session, ok: bool) {
	r := Reader{buf = bytes}
	s = new(Session)
	s.node = n
	s.id = u32(read_varint(&r))
	flags := read_u8(&r)
	s.greeted = flags & 1 != 0
	s.accepted = flags & 2 != 0
	s.ready = flags & 4 != 0
	s.peer_full = flags & 8 != 0
	s.peer_relay = flags & 16 != 0
	s.peer_took = flags & 32 != 0
	s.marks.on = flags & 128 != 0
	s.peer = read_key32(&r)
	s.peer_serial = read_varint(&r)
	s.seq_out = read_varint(&r)
	s.seq_in = read_varint(&r)
	s.acked_in = read_varint(&r)
	in_flight: u64
	if flags & 64 != 0 {
		in_flight = read_varint(&r)
	}
	s.taken, s.window.counted, s.window.next, s.window.slept, s.out_next = in_flight, in_flight, in_flight, in_flight, in_flight
	s.cursor = n.events.next
	m := roster_member(&n.roster, s.peer)
	taken := false
	for x in n.sessions {
		taken ||= x.id == s.id
	}
	in_flight_bad := flags & 64 != 0 && (flags & 32 == 0 || in_flight == 0 || in_flight > 2 * WINDOW_MAX) || (flags & 128 != 0) != n.marks_needed
	if r.bad || s.id == 0 || taken || flags & 7 != 7 || in_flight_bad || m == nil || !member_active(m) {
		free(s)
		return nil, false
	}
	interests, next_watch := len(n.interests), n.next_watch
	for r.pos < len(r.buf) && !r.bad {
		x: Watch
		x.id = read_varint(&r)
		f := read_u8(&r)
		r.bad ||= f & 128 != 0
		x.data, x.live, x.level = f & 1 != 0, f & 2 != 0, f & 4 != 0
		x.lo, x.hi = read_key(&r), read_key(&r)
		x.counts, x.settled = f & 16 != 0, f & 32 != 0
		interest_id: u64
		if f & 8 != 0 {
			interest_id = read_varint(&r)
		}
		if f & 64 != 0 {
			x.before, x.after = int(read_varint(&r)), int(read_varint(&r))
		}
		if r.bad {
			break
		}
		if .Read not_in grants_rights(m.grants, key_scope(x.lo)) {
			append(&s.tasks, Task{kind = .Synced, watch = x.id, lo = x.lo, hi = x.hi, denied = true})
			continue
		}
		if f & 8 != 0 {
			w := x
			w.data = false
			append(&n.interests, Interest{id = interest_id, session = s.id, watch = w})
			n.next_watch = max(n.next_watch, interest_id & ~INTEREST)
		}
		if f & 64 == 0 && x.counts {
			if store_lazy(&n.store) {
				r.bad = true
				break
			}
			x.before, x.after = watch_beyond(n, &x)
		}
		append(&s.watches, x)
	}
	if r.bad {
		for i in interests ..< len(n.interests) {
			delete(n.interests[i].reports)
		}
		resize(&n.interests, interests)
		n.next_watch = next_watch
		delete(s.tasks)
		delete(s.watches)
		free(s)
		return nil, false
	}
	if m != nil {
		append(&s.grants, ..m.grants)
	}
	s.judged = n.roster.serial
	n.next_id = max(n.next_id, s.id + 1)
	if s.marks.on {
		marks_begin(s)
	}
	session_tag(s)
	append(&n.sessions, s)
	send_roster(s)
	return s, true
}
