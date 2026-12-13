package zsp

WINDOW_MIN :: 64 << 10
WINDOW_START :: 256 << 10
WINDOW_MAX :: 64 << 20
WINDOW_HEADROOM :: 64 << 10
WINDOW_SAMPLE :: 16 << 10
WINDOW_GAIN :: 5
WINDOW_RTT_LEAST :: 20
WINDOW_RATE_KEPT :: 2000

Window :: struct {
	size:       u64,
	samples:    [64]Window_Sample,
	head, held: int,
	next:       u64,
	counted:    u64,
	slept:      u64,
	rate:       u64,
	rate_at:    u64,
	rtt:        u64,
}

@(private)
Window_Sample :: struct {
	at:    u64,
	time:  u64,
	acked: u64,
}

@(private)
window_held :: proc(s: ^Session) -> bool {
	return s.peer_took && s.lane_open == nil
}

@(private)
window_made :: proc(s: ^Session) -> u64 {
	made := s.taken + u64(len(s.out) - s.sent)
	return made - min(s.took_out, made)
}

@(private)
window_in_flight :: proc(s: ^Session) -> u64 {
	made := window_made(s)
	return made - min(s.acked, made)
}

@(private)
window_open :: proc(s: ^Session, first := false) -> bool {
	if !window_held(s) {
		return true
	}
	size := s.window.size if s.window.size > 0 else WINDOW_START
	if s.marks.on {
		size = min(size, u64(max(session_allowance(s), WINDOW_MIN)) + WINDOW_HEADROOM)
	}
	return window_in_flight(s) < size + (WINDOW_HEADROOM if first else 0) + u64(s.bulk_more)
}

@(private)
window_sent :: proc(s: ^Session) {
	w := &s.window
	counted := took_handed(s)
	if counted <= w.counted {
		return
	}
	first := w.counted + 1
	w.counted = counted
	if !window_held(s) || counted < w.next || s.acked < w.slept {
		return
	}
	w.next = counted + WINDOW_SAMPLE
	if w.held == len(w.samples) {
		return
	}
	w.samples[(w.head + w.held) % len(w.samples)] = {first, s.node.now, s.acked}
	w.held += 1
}

@(private)
on_took :: proc(s: ^Session, r: ^Reader) {
	n := read_varint(r)
	if r.bad {
		return
	}
	if n == 0 || r.pos != len(r.buf) {
		r.bad = true
		return
	}
	if !window_held(s) {
		return
	}
	s.acked += min(n, window_in_flight(s) if !s.marks.on else took_handed(s) - min(s.acked, took_handed(s)))
	w := &s.window
	now := s.node.now
	for w.held > 0 && w.samples[w.head].at <= s.acked {
		x := w.samples[w.head]
		w.head = (w.head + 1) % len(w.samples)
		w.held -= 1
		rtt := max(now - min(x.time, now), 1)
		rate := (s.acked - x.acked) / rtt
		if rate >= w.rate || now - w.rate_at > WINDOW_RATE_KEPT {
			w.rate, w.rate_at = rate, now
		}
		if w.rtt == 0 || rtt < w.rtt {
			w.rtt = rtt
		}
		w.size = clamp(WINDOW_GAIN * w.rate * max(w.rtt, WINDOW_RTT_LEAST) / 2, WINDOW_MIN, WINDOW_MAX)
	}
}

@(private)
took_held :: proc(rest: []byte) -> (held: u64) {
	r := Reader{buf = rest}
	for r.pos < len(rest) {
		start := r.pos
		n := read_varint(&r)
		if r.bad || r.pos >= len(rest) {
			return held + u64(len(rest) - start)
		}
		if n == 0 || n > MAX_FRAME {
			return
		}
		end := r.pos + int(min(n, u64(len(rest) - r.pos)))
		if Message(rest[r.pos]) == .Took {
			held += u64(end - start)
		}
		r.pos = end
	}
	return
}

@(private)
took_owed :: proc(s: ^Session) -> bool {
	return window_held(s) && s.took - min(s.took_frames + s.took_held + s.took_early, s.took) > s.took_said
}

@(private)
took_send :: proc(s: ^Session) {
	if !took_owed(s) {
		return
	}
	counted := s.took - min(s.took_frames + s.took_held + s.took_early, s.took)
	cells_close(s)
	scan(s)
	if !s.peer_relay || !s.ready {
		before := len(s.out)
		at := frame_begin(&s.out, .Took)
		write_varint(&s.out, counted - s.took_said)
		frame_end(&s.out, at)
		s.took_said = counted
		s.took_out += u64(len(s.out) - before)
		if !s.marks.on || !s.marks.begun {
			start := s.taken + u64(before - s.sent)
			append(&s.marks.took, [2]u64{start, start + u64(len(s.out) - before)})
		}
		return
	}
	w := make([dynamic]byte, 0, 16, context.temp_allocator)
	at := frame_begin(&w, .Took)
	write_varint(&w, counted - s.took_said)
	frame_end(&w, at)
	s.took_said = counted
	s.took_out += u64(len(w))
	pos := max(out_boundary(s), s.out_floor)
	out_insert(s, pos, w[:])
	i := 0
	for i < len(s.marks.took) && s.marks.took[i][0] < pos {
		i += 1
	}
	inject_at(&s.marks.took, i, [2]u64{pos, pos + u64(len(w))})
}
