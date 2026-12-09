package zsp

import "base:runtime"

MAX_LANES :: 1024
MAX_LANE_FRAME :: CALL_WINDOW + 4096
MAX_LANE_HELD :: 8 << 20

Lane :: struct {
	id:      u64,
	urgency: u8,
	after:   u64,
	begun:   bool,
	out:     [dynamic]byte,
	sent:    int,
	input:   [dynamic]byte,
	calls:   int,
	over:    bool,
	ended:   bool,
	heard:   bool,
}

URGENCY :: 3
URGENCY_NODES :: 4
URGENCY_LEAST :: 7

@(private)
session_produced :: proc(s: ^Session) -> u64 {
	return s.taken + u64(len(s.out) - s.sent)
}

@(private)
lane_find :: proc(s: ^Session, id: u64) -> ^Lane {
	for l in s.lanes {
		if l.id == id {
			return l
		}
	}
	return nil
}

@(private)
lane_open :: proc(s: ^Session, urgency: u8) -> ^Lane {
	if s.lane_open == nil || len(s.lanes) >= MAX_LANES {
		return nil
	}
	cells_close(s)
	after := session_produced(s)
	id, ok := s.lane_open(s.lane_data, urgency, after)
	if !ok {
		return nil
	}
	l := new(Lane)
	l.id, l.urgency = id, urgency
	if s.ready {
		l.after, l.begun = after, true
	}
	append(&s.lanes, l)
	return l
}

@(private)
lane_out :: proc(s: ^Session, l: ^Lane) -> ^[dynamic]byte {
	lane_begin(s, l)
	return &l.out
}

@(private)
lane_begin :: proc(s: ^Session, l: ^Lane) {
	if !l.begun && s.ready {
		cells_close(s)
		l.after = session_produced(s)
		l.begun = true
	}
}

session_lanes :: proc(s: ^Session) -> []^Lane {
	return s.lanes[:]
}

session_lane_output :: proc(s: ^Session, l: ^Lane) -> []byte {
	if s.node.failed {
		return nil
	}
	if s.narrowed || (s.role == .Open && s.wait_serial > s.node.roster.serial) {
		return nil
	}
	if len(l.out) > l.sent {
		lane_begin(s, l)
	}
	return l.out[l.sent:] if l.begun else nil
}

session_lane_sent :: proc(s: ^Session, l: ^Lane, n: int) {
	l.sent += n
	if l.sent == len(l.out) {
		l.sent = 0
		clear(&l.out)
		if cap(l.out) > 4096 {
			shrink(&l.out)
		}
	} else if l.sent > OUT_HIGH && l.sent >= len(l.out) - l.sent {
		resize(&l.out, copy(l.out[:], l.out[l.sent:]))
		l.sent = 0
	}
}

session_lane_done :: proc(s: ^Session, l: ^Lane) -> bool {
	return l.over && !l.ended && l.sent == len(l.out)
}

session_lane_closed :: proc(s: ^Session, l: ^Lane) {
	l.ended = true
	lane_prune(s, l)
}

@(private)
lane_prune :: proc(s: ^Session, l: ^Lane) {
	if !l.ended || !l.heard {
		return
	}
	for x, i in s.lanes {
		if x == l {
			ordered_remove(&s.lanes, i)
			break
		}
	}
	lane_drop_input(s, l)
	lane_free(l)
}

@(private)
lane_drop_input :: proc(s: ^Session, l: ^Lane) {
	s.lane_held -= len(l.input)
	clear(&l.input)
	shrink(&l.input)
}

@(private)
lane_free :: proc(l: ^Lane) {
	delete(l.out)
	delete(l.input)
	free(l)
}

session_lane_input :: proc(s: ^Session, id: u64, urgency: u8, bytes: []byte) -> bool {
	if s.closing || id == 0 {
		return !s.closing
	}
	l := lane_find(s, id)
	if l == nil {
		if len(s.lanes) >= 2 * MAX_LANES {
			session_fail(s, .Malformed)
			return false
		}
		l = new(Lane)
		l.id, l.urgency = id, urgency
		append(&s.lanes, l)
	}
	if l.heard {
		return true
	}
	if len(l.input) == 0 && s.ready && !s.busy && !session_held(s) {
		used := lane_frames(s, l, bytes)
		if !s.closing {
			lane_keep(s, l, bytes[used:])
		}
		return !s.closing
	}
	lane_keep(s, l, bytes)
	lane_take(s, l)
	return !s.closing
}

@(private)
lane_keep :: proc(s: ^Session, l: ^Lane, bytes: []byte) {
	if len(bytes) == 0 {
		return
	}
	held := session_held(s)
	most := MAX_LANE_HELD if s.ready || held else MAX_FRAME + 16
	if s.lane_held + len(bytes) > most {
		session_fail(s, .Failed if held else .Malformed)
		return
	}
	append(&l.input, ..bytes)
	s.lane_held += len(bytes)
}

@(private)
lane_take :: proc(s: ^Session, l: ^Lane) {
	if !s.ready || s.busy || session_held(s) || len(l.input) == 0 {
		return
	}
	used := lane_frames(s, l, l.input[:])
	if used > 0 {
		remove_range(&l.input, 0, used)
		s.lane_held -= used
	}
	if len(l.input) == 0 {
		shrink(&l.input)
	}
}

@(private)
lane_frames :: proc(s: ^Session, l: ^Lane, bytes: []byte) -> (used: int) {
	s.busy = true
	defer s.busy = false
	for !s.closing {
		r := Reader{buf = bytes[used:]}
		n := read_varint(&r)
		if r.bad {
			if len(bytes) - used >= 10 {
				session_fail(s, .Malformed)
			}
			break
		}
		if n == 0 || n > MAX_LANE_FRAME {
			session_fail(s, .Malformed)
			break
		}
		if int(n) > len(r.buf) - r.pos {
			break
		}
		if session_held(s) {
			break
		}
		frame := r.buf[r.pos:][:n]
		used += r.pos + int(n)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		inner := Reader{buf = frame[1:]}
		#partial switch Message(frame[0]) {
		case .Call:
			on_call(s, &inner, lane = l)
		case .Flow:
			on_flow(s, &inner)
		case:
			session_fail(s, .Malformed)
		}
		if inner.bad && !s.closing {
			session_fail(s, .Malformed)
		}
	}
	return
}

@(private)
lanes_take :: proc(s: ^Session) {
	for i := 0; i < len(s.lanes); {
		l := s.lanes[i]
		if len(l.input) > 0 {
			lane_take(s, l)
		}
		if l.heard && !lane_heard_done(s, l) {
			continue
		}
		i += 1
	}
}

session_lane_heard :: proc(s: ^Session, id: u64, given_up: bool) {
	l := lane_find(s, id)
	if l == nil {
		return
	}
	l.heard = true
	if given_up {
		lane_drop_input(s, l)
		calls_lost(s.node, s.id, lane = id)
		l.over = true
		lane_prune(s, l)
		return
	}
	lane_take(s, l)
	lane_heard_done(s, l)
}

@(private)
lane_heard_done :: proc(s: ^Session, l: ^Lane) -> bool {
	if len(l.input) > 0 && (!s.ready || s.busy || session_held(s)) && !s.closing {
		return true
	}
	if l.calls <= 0 {
		l.over = true
	}
	if len(l.input) > 0 {
		lane_drop_input(s, l)
		calls_lost(s.node, s.id, lane = l.id)
		l.over = true
	}
	was := len(s.lanes)
	lane_prune(s, l)
	return len(s.lanes) == was
}

session_lane_stopped :: proc(s: ^Session, id: u64) {
	l := lane_find(s, id)
	if l == nil {
		return
	}
	calls_lost(s.node, s.id, lane = id)
	l.over = true
	l.ended = true
	clear(&l.out)
	l.sent = 0
	lane_prune(s, l)
}

@(private)
lanes_destroy :: proc(s: ^Session) {
	for l in s.lanes {
		lane_free(l)
	}
	delete(s.lanes)
}
