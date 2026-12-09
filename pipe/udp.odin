package pipe

import "core:crypto"
import "core:encoding/endian"
import "../zsp"

PACKET :: 1200
PACKET_MAX :: 1452
HEAD :: 13
MAX_EARLY :: 2048
STREAM_WINDOW :: 256 << 10
STREAM_WINDOW_MAX :: 16 << 20
LINK_WINDOW :: 1 << 20
LINK_WINDOW_MAX :: 32 << 20
SEND_BUFFER :: 16 << 20
STREAMS :: 256
URGENT :: 3
RESERVE :: 64 << 10
SHARE :: 8
OWED :: 420
QUANTUM :: PACKET
ACK_DELAY :: 5 * MS
MAX_ACK_DELAY :: 25 * MS
MAX_PROBES :: 6
PROBE_MOST :: 2_000 * MS
LINK_DEAD :: Time(#config(ZSP_LINK_DEAD, 10_000)) * MS
LINK_GIVE_UP :: max((MAX_PROBES + 1) * PROBE_MOST, LINK_DEAD + PROBE_MOST)
ANSWER_ROOM :: LINK_DEAD - PROBE_MOST
ANSWERS :: 16
PROBE_FAST :: PROBE_MOST / 8
MAX_PATH_PROBES :: 3
MAX_HEADER :: 11

Type :: enum u8 {
	Punch = 0x40,
	First = 0x41,
	Second = 0x42,
	Data  = 0x43,
}

FIRST_SIZE :: 1 + 4 + zsp.HANDSHAKE_1
SECOND_SIZE :: 1 + 4 + 4 + zsp.HANDSHAKE_2

@(private)
Frame :: enum u8 {
	Pad      = 0,
	Ping     = 1,
	Ack      = 2,
	Stream   = 3,
	Datagram = 4,
	Close    = 5,
	Fin      = 6,
	Reset    = 7,
	Stop     = 8,
	Window   = 9,
	Limit    = 10,
	Path_Check  = 13,
	Path_Answer = 14,
}

Time :: distinct i64

MS :: Time(1000)

Link_State :: enum {
	Dialling,
	Waiting,
	Open,
	Closed,
}

Stream_Event :: enum u8 {
	Data,
	Fin,
	Reset,
	Stopped,
}

Link :: struct {
	state:       Link_State,
	channel:     zsp.Channel,
	handshake:   zsp.Handshake,
	first:       [zsp.HANDSHAKE_1]byte,
	second:      [zsp.HANDSHAKE_2]byte,
	local:       u32,
	remote:      u32,
	dialler:     bool,
	mtu:         int,
	path_probes: int,
	now:         Time,

	streams:     [dynamic]^Stream,
	opened:      u64,
	may_open:    u64,
	peer_floor:  u64,
	peer_done:   [dynamic][2]u64,
	peer_opened: u64,
	peer_may:    u64,
	peer_retired: u64,
	limit_due:   bool,
	due:         [dynamic]^Stream,
	classes:     [8]Class,
	zero_owed:   int,
	burst:       bool,
	held:        int,

	out_total:   u64,
	out_max:     u64,
	in_total:    u64,
	in_given:    u64,
	in_max:      u64,
	in_window:   u64,
	in_moved:    Time,
	out_after:   u64,
	out_after_gone: u64,

	datagrams:   [dynamic][]byte,
	sent:        [dynamic]Sent,
	sent_head:   int,
	sent_base:   u64,
	chunks:      [dynamic]Chunk,
	chunk_head:  int,
	chunk_base:  u64,
	in_flight:   int,
	largest_acked: u64,
	check:       u64,
	check_nonce: [8]byte,
	check_answered: bool,
	answer_due:  Maybe([8]byte),
	acked_any:   bool,
	heard_from:  u64,
	waiting:     Time,
	probes:      int,
	gave_up:     int,
	quiet_since: Time,
	want_probe:  bool,
	resend:      Maybe(u64),
	closing:     bool,

	srtt, rttvar: f64,
	sampled:     bool,
	hellos:      int,
	hello_at:    Time,
	given_up:    [8]Given_Up,
	given_up_at: int,
	rtt_min:     f64,
	rtt_min_at:  Time,
	delivered:   u64,
	delivered_at: Time,
	rates:       [8]f64,
	round:       u64,
	round_ends:  u64,
	round_lost:  int,
	round_sent:  int,
	starting:    bool,
	plateau:     int,
	best:        f64,
	ceiling:     f64,
	window:      f64,
	sent_packets, lost_packets: u64,

	seen:        [dynamic]Range,
	seen_floor:  u64,
	largest_at:  Time,
	ack_due:     Time,
	ack_count:   int,
	early:       int,
	release:     bool,

	data:        rawptr,
	on_stream:   proc(l: ^Link, id: u64, bytes: []byte, event: Stream_Event),
	on_datagram: proc(l: ^Link, bytes: []byte),
}

Stream :: struct {
	id:          u64,
	urgency:     u8,

	out:         [dynamic]byte,
	out_head:    int,
	out_base:    u64,
	out_next:    u64,
	out_limit:   u64,
	lost:        [dynamic]Range,
	done:        [dynamic]Range,
	fin:         enum u8 {None, Wanted, Sent, Acked},
	fin_lost:    bool,
	reset:       enum u8 {None, Due, Sent, Acked},
	headed:      bool,
	head_after:  Maybe(u64),

	in_next:     u64,
	in_high:     u64,
	in_limit:    u64,
	in_window:   u64,
	in_moved:    Time,
	in_end:      u64,
	ended:       bool,
	told:        bool,
	stopped:     bool,
	stop_due:    bool,
	window_due:  bool,
	listed_due:  bool,
	pieces:      [dynamic]Early,
	head:        [MAX_HEADER]byte,
	head_size:   int,
	after:       u64,
	ready:       bool,

	list:        enum u8 {None, New, Old},
	deficit:     int,
}

Range :: struct {
	lo, hi: u64,
}

@(private)
Class :: struct {
	fresh, old: [dynamic]^Stream,
}

@(private)
Sent :: struct {
	time:   Time,
	size:   i32,
	probe:  bool,
	ping:   bool,
	idle:   bool,
	delivered: u64,
	delivered_at: Time,
	chunk:  u64,
	chunks: u16,
}

@(private)
Given_Up :: struct {
	number: u64,
	time:   Time,
}

@(private)
Chunk :: struct {
	id:     u64,
	lo, hi: u64,
	kind:   enum u8 {Data, Fin, Reset, Stop, Window, Limit},
}

@(private)
Early :: struct {
	offset: u64,
	bytes:  [dynamic]byte,
}

@(private)
link_init :: proc(l: ^Link) {
	b: [4]byte
	crypto.rand_bytes(b[:])
	l.local = endian.unchecked_get_u32le(b[:])
	l.mtu = PACKET
	l.window = 10 * PACKET
	l.starting = true
	l.ceiling = 1e12
	l.out_max = LINK_WINDOW
	l.in_max = LINK_WINDOW
	l.in_window = LINK_WINDOW
	l.may_open = STREAMS
	l.peer_may = STREAMS
	l.srtt = 200_000
	l.rttvar = 100_000
	l.rtt_min = 1e12
	stream_new(l, 0)
}

link_dial :: proc(l: ^Link, secret, peer, space: zsp.Key32, now: u64 = 1) -> bool {
	link_init(l)
	l.dialler = true
	l.first = zsp.handshake_start(&l.handshake, secret, peer, space, nil, now) or_return
	l.channel.peer = peer
	return true
}

link_answer :: proc(l: ^Link, secret, space: zsp.Key32, packet: []byte) -> bool {
	if len(packet) != FIRST_SIZE || Type(packet[0]) != .First {
		return false
	}
	second, channel, ok := zsp.handshake_answer(secret, space, packet[5:])
	if !ok {
		return false
	}
	link_init(l)
	l.state = .Waiting
	l.remote = endian.unchecked_get_u32le(packet[1:])
	copy(l.first[:], packet[5:])
	l.second, l.channel = second, channel
	return true
}

@(require_results)
link_answers :: proc(l: ^Link, packet: []byte) -> bool {
	return l.state == .Waiting && len(packet) == FIRST_SIZE && string(packet[5:]) == string(l.first[:])
}

link_destroy :: proc(l: ^Link) {
	for s in l.streams {
		stream_free(l, s)
	}
	delete(l.streams)
	delete(l.peer_done)
	delete(l.due)
	for &c in l.classes {
		delete(c.fresh)
		delete(c.old)
	}
	for d in l.datagrams {
		delete(d)
	}
	delete(l.datagrams)
	delete(l.sent)
	delete(l.chunks)
	delete(l.seen)
	crypto.zero_explicit(l, size_of(Link))
}

@(require_results)
link_hello :: proc(l: ^Link, into: []byte, now: Time = 0) -> []byte {
	if l.state == .Dialling || l.state == .Waiting {
		l.hellos += 1
		l.hello_at = now if l.hellos == 1 else 0
	}
	#partial switch l.state {
	case .Dialling:
		into[0] = byte(Type.First)
		endian.unchecked_put_u32le(into[1:], l.local)
		copy(into[5:], l.first[:])
		return into[:FIRST_SIZE]
	case .Waiting:
		into[0] = byte(Type.Second)
		endian.unchecked_put_u32le(into[1:], l.local)
		endian.unchecked_put_u32le(into[5:], l.remote)
		copy(into[9:], l.second[:])
		return into[:SECOND_SIZE]
	}
	return nil
}

@(require_results)
packet_receiver :: proc(packet: []byte) -> (id: u32, ok: bool) {
	if len(packet) < HEAD {
		return
	}
	#partial switch Type(packet[0]) {
	case .Second:
		return endian.unchecked_get_u32le(packet[5:]), len(packet) == SECOND_SIZE
	case .Data:
		return endian.unchecked_get_u32le(packet[1:]), true
	}
	return
}

@(require_results)
link_open :: proc(l: ^Link, urgency: u8, after: Maybe(u64) = nil) -> (id: u64, ok: bool) {
	if l.state == .Closed || l.closing || l.opened >= l.may_open {
		return
	}
	l.opened += 1
	id = l.opened * 2 + (0 if l.dialler else 1) - (0 if l.dialler else 2)
	s := stream_new(l, id)
	s.urgency = min(urgency, 7)
	s.head_after = after
	return id, true
}

link_after :: proc(l: ^Link, id: u64, after: u64) {
	if s := stream_find(l, id); s != nil && !s.headed {
		s.head_after = after
	}
}

@(require_results)
link_urgency :: proc(l: ^Link, id: u64) -> u8 {
	s := stream_find(l, id)
	return s.urgency if s != nil else 3
}

@(require_results)
link_room :: proc(l: ^Link, id: u64 = 0) -> int {
	s := stream_find(l, id)
	if s == nil || l.state != .Open || l.closing || s.fin != .None || s.reset != .None {
		return 0
	}
	total := clamp(int(l.window) * 2, 16 << 10, SEND_BUFFER)
	permitted := int(min(s.out_limit - min(s.out_limit, stream_end(s)), 1 << 30))
	held := int(stream_end(s) - s.out_base)
	room := min(total - l.held, permitted)
	if s.id == 0 {
		room = max(room, min(max(16 << 10, total / SHARE) - held, permitted))
	} else if s.urgency <= URGENT {
		room = max(room, min(16 << 10 - held, permitted))
	}
	return max(room, 0)
}

link_write :: proc(l: ^Link, id: u64, bytes: []byte) -> bool {
	s := stream_find(l, id)
	if s == nil || s.fin != .None || s.reset != .None || l.state == .Closed {
		return false
	}
	if len(bytes) == 0 {
		return true
	}
	stream_head(l, s)
	end := stream_end(s)
	append(&s.out, ..bytes)
	l.held += len(bytes)
	stream_wake(l, s)
	if id == 0 {
		for x in l.streams[1:] {
			if after := x.head_after.? or_else 0; x.headed && x.out_next == 0 && end < after && after <= stream_end(s) {
				stream_wake(l, x)
			}
		}
	}
	return true
}

link_finish :: proc(l: ^Link, id: u64) {
	s := stream_find(l, id)
	if s == nil || id == 0 || s.fin != .None || s.reset != .None {
		return
	}
	stream_head(l, s)
	s.fin = .Wanted
	stream_wake(l, s)
}

link_reset :: proc(l: ^Link, id: u64) {
	s := stream_find(l, id)
	if s == nil || id == 0 || s.reset != .None || s.fin == .Acked {
		return
	}
	stream_give_up(l, s)
}

link_stop :: proc(l: ^Link, id: u64) {
	s := stream_find(l, id)
	if s == nil || id == 0 || s.stopped || s.told {
		return
	}
	s.stopped = true
	s.stop_due = true
	stream_drop_pieces(l, s)
	stream_due(l, s)
	stream_check_end(l, s)
}

@(require_results)
link_has :: proc(l: ^Link, id: u64) -> bool {
	return stream_find(l, id) != nil
}

link_datagram :: proc(l: ^Link, bytes: []byte) -> bool {
	if l.state != .Open || len(bytes) > l.mtu - HEAD - zsp.TAG - 4 || len(l.datagrams) > 16 {
		return false
	}
	b := make([]byte, len(bytes))
	copy(b, bytes)
	append(&l.datagrams, b)
	return true
}

@(require_results)
link_quiet :: proc(l: ^Link) -> bool {
	if l.held > 0 || len(l.due) > 0 {
		return false
	}
	for s in l.streams {
		if s.fin == .Wanted || s.fin == .Sent || s.reset == .Due || s.reset == .Sent {
			return false
		}
	}
	return true
}

@(require_results)
link_said :: proc(l: ^Link, id: u64 = 0) -> bool {
	s := stream_find(l, id)
	return s == nil || len(s.out) == s.out_head
}

link_poke :: proc(l: ^Link) {
	if l.in_flight == 0 {
		l.want_probe = true
	}
}

link_pokeable :: proc(l: ^Link) -> bool {
	return l.state == .Open && l.in_flight == 0
}

link_close :: proc(l: ^Link) {
	l.closing = true
}

@(private)
stream_new :: proc(l: ^Link, id: u64) -> ^Stream {
	s := new(Stream)
	s.id = id
	s.urgency = 3
	s.out_limit = STREAM_WINDOW
	s.in_limit = STREAM_WINDOW
	s.in_window = STREAM_WINDOW
	s.ready = id == 0
	s.headed = id == 0
	at := len(l.streams)
	for at > 0 && l.streams[at - 1].id > id {
		at -= 1
	}
	inject_at(&l.streams, at, s)
	return s
}

@(private)
stream_free :: proc(l: ^Link, s: ^Stream) {
	stream_drop_pieces(l, s)
	delete(s.out)
	delete(s.lost)
	delete(s.done)
	delete(s.pieces)
	free(s)
}

@(private)
stream_find :: proc(l: ^Link, id: u64) -> ^Stream {
	lo, hi := 0, len(l.streams)
	for lo < hi {
		mid := (lo + hi) / 2
		if l.streams[mid].id < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return l.streams[lo] if lo < len(l.streams) && l.streams[lo].id == id else nil
}

@(private)
stream_mine :: proc(l: ^Link, id: u64) -> bool {
	return id != 0 && (id % 2 == 0) == l.dialler
}

@(private)
stream_number :: proc(id: u64) -> u64 {
	return id / 2 + id % 2
}

@(private)
stream_end :: proc(s: ^Stream) -> u64 {
	return s.out_base + u64(len(s.out) - s.out_head)
}

@(private)
stream_head :: proc(l: ^Link, s: ^Stream) {
	if s.headed {
		return
	}
	s.headed = true
	zero := l.streams[0]
	head: [MAX_HEADER]byte
	head[0] = s.urgency
	n := 1
	v := s.head_after.? or_else stream_end(zero)
	s.head_after = v
	for v >= 0x80 {
		head[n] = byte(v) | 0x80
		v >>= 7
		n += 1
	}
	head[n] = byte(v)
	n += 1
	append(&s.out, ..head[:n])
	l.held += n
}

@(private)
stream_give_up :: proc(l: ^Link, s: ^Stream) {
	l.held -= int(stream_end(s) - s.out_base)
	clear(&s.out)
	shrink(&s.out)
	clear(&s.lost)
	clear(&s.done)
	s.out_head = 0
	s.out_base = s.out_next
	s.fin = .None
	s.fin_lost = false
	s.reset = .Due
	stream_due(l, s)
}

@(private)
stream_drop_pieces :: proc(l: ^Link, s: ^Stream) {
	for e in s.pieces {
		delete(e.bytes)
	}
	l.early -= len(s.pieces)
	clear(&s.pieces)
	shrink(&s.pieces)
}

@(private)
stream_due :: proc(l: ^Link, s: ^Stream) {
	if !s.listed_due {
		s.listed_due = true
		append(&l.due, s)
	}
}

@(private)
stream_wake :: proc(l: ^Link, s: ^Stream) {
	if s.list != .None || s.reset != .None {
		return
	}
	s.list = .New
	s.deficit = QUANTUM
	append(&l.classes[s.urgency].fresh, s)
}

@(private)
stream_unlist :: proc(l: ^Link, s: ^Stream) {
	c := &l.classes[s.urgency]
	list := &c.fresh if s.list == .New else &c.old
	for x, i in list {
		if x == s {
			ordered_remove(list, i)
			break
		}
	}
	s.list = .None
}

@(private)
stream_allowed :: proc(l: ^Link, s: ^Stream) -> u64 {
	link := l.out_max
	if s.id != 0 {
		zero := l.streams[0]
		after := s.head_after.? or_else 0
		if after > stream_end(zero) {
			return s.out_next
		}
		most := max(l.out_after, after)
		owed := most - min(most, zero.out_next)
		link = link - owed if link > owed else 0
		if s.urgency > URGENT {
			link = link - RESERVE if link > RESERVE else 0
		}
	}
	credit := link - l.out_total if link > l.out_total else 0
	return min(stream_end(s), s.out_limit, s.out_next + credit)
}

@(private)
stream_sendable :: proc(l: ^Link, s: ^Stream) -> bool {
	if s.reset != .None {
		return false
	}
	stream_prune_lost(s)
	if len(s.lost) > 0 || s.out_next < stream_allowed(l, s) {
		return true
	}
	return (s.fin == .Wanted && s.out_next == stream_end(s)) || s.fin_lost
}

@(private)
stream_prune_lost :: proc(s: ^Stream) {
	for len(s.lost) > 0 {
		r := &s.lost[0]
		r.lo = max(r.lo, s.out_base)
		for d in s.done {
			if d.lo <= r.lo && r.lo < d.hi {
				r.lo = d.hi
			}
		}
		if r.lo < r.hi {
			return
		}
		ordered_remove(&s.lost, 0)
	}
}

@(private)
stream_take :: proc(l: ^Link, s: ^Stream, n: int) -> (r: Range, fin: bool) {
	stream_prune_lost(s)
	if len(s.lost) > 0 {
		r = s.lost[0]
		if r.hi - r.lo > u64(n) {
			r.hi = r.lo + u64(n)
			s.lost[0].lo = r.hi
		} else {
			ordered_remove(&s.lost, 0)
		}
	} else if allowed := stream_allowed(l, s); s.out_next < allowed {
		r = {s.out_next, min(allowed, s.out_next + u64(n))}
		if s.out_next == 0 && s.id != 0 {
			l.out_after = max(l.out_after, s.head_after.? or_else 0)
		}
		l.out_total += r.hi - r.lo
		s.out_next = r.hi
	} else {
		r = {s.out_next, s.out_next}
	}
	if s.fin != .None && r.hi == stream_end(s) && s.out_next == stream_end(s) && (s.fin == .Wanted || s.fin_lost) {
		fin = true
		s.fin = .Sent
		s.fin_lost = false
	}
	return
}

@(private)
stream_finished :: proc(s: ^Stream) -> bool {
	if s.id == 0 {
		return false
	}
	sent := s.reset == .Acked || (s.fin == .Acked && s.out_base == s.out_next && len(s.out) == s.out_head)
	return sent && s.told
}

@(private)
peer_done_add :: proc(l: ^Link, n: u64) {
	i := 0
	for i < len(l.peer_done) && l.peer_done[i][1] < n {
		i += 1
	}
	after := i > 0 && l.peer_done[i - 1][1] + 1 == n
	before := i < len(l.peer_done) && l.peer_done[i][0] == n + 1
	switch {
	case after && before:
		l.peer_done[i - 1][1] = l.peer_done[i][1]
		ordered_remove(&l.peer_done, i)
	case after:
		l.peer_done[i - 1][1] = n
	case before:
		l.peer_done[i][0] = n
	case:
		inject_at(&l.peer_done, i, [2]u64{n, n})
	}
	if len(l.peer_done) > 0 && l.peer_done[0][0] == l.peer_floor + 1 {
		l.peer_floor = l.peer_done[0][1]
		ordered_remove(&l.peer_done, 0)
	}
}

@(private)
stream_holds :: proc(s: ^Stream) -> bool {
	return s.id != 0 && s.out_next > 0 && s.reset != .Acked
}

@(private)
link_recount_after :: proc(l: ^Link) {
	most := l.out_after_gone
	for s in l.streams[1:] {
		if stream_holds(s) {
			most = max(most, s.head_after.? or_else 0)
		}
	}
	if most < l.out_after {
		l.out_after = most
		for s in l.streams {
			stream_wake(l, s)
		}
	}
}

@(private)
link_sweep :: proc(l: ^Link) {
	#reverse for s, i in l.streams {
		if !stream_finished(s) || s.listed_due {
			continue
		}
		if stream_holds(s) {
			l.out_after_gone = max(l.out_after_gone, s.head_after.? or_else 0)
		}
		if s.list != .None {
			stream_unlist(l, s)
		}
		if !stream_mine(l, s.id) {
			peer_done_add(l, stream_number(s.id))
			l.peer_retired += 1
			if l.peer_retired + STREAMS >= l.peer_may + STREAMS / 4 {
				l.limit_due = true
			}
		}
		ordered_remove(&l.streams, i)
		stream_free(l, s)
	}
}

link_input :: proc(l: ^Link, packet: []byte, now: Time) -> bool {
	l.check_answered = false
	if l.state == .Closed || len(packet) < 1 {
		return false
	}
	l.now = now
	#partial switch Type(packet[0]) {
	case .Second:
		if l.state != .Dialling || len(packet) != SECOND_SIZE {
			return false
		}
		l.channel = zsp.handshake_finish(&l.handshake, packet[9:], l.channel.peer) or_return
		crypto.zero_explicit(&l.handshake, size_of(l.handshake))
		l.remote = endian.unchecked_get_u32le(packet[1:])
		l.state = .Open
		l.want_probe = true
		link_hello_answered(l, now)
		return true
	case .Data:
		if len(packet) < HEAD + zsp.TAG || l.state == .Dialling {
			return false
		}
		number := endian.unchecked_get_u64le(packet[5:])
		plain := zsp.channel_open_at(&l.channel, number, packet[HEAD:], packet[:HEAD]) or_return
		if l.state == .Waiting {
			l.state = .Open
			link_hello_answered(l, now)
		}
		if number < l.seen_floor || number == max(u64) || range_contains(l.seen[:], number) {
			return false
		}
		newest := len(l.seen) == 0 || number >= l.seen[len(l.seen) - 1].hi
		gap := len(l.seen) > 0 && number != l.seen[len(l.seen) - 1].hi
		eliciting, kept := link_frames(l, plain, now)
		link_release(l)
		defer link_sweep(l)
		if !kept {
			return false
		}
		range_add(&l.seen, number)
		l.burst = true
		if newest {
			l.largest_at = now
		}
		if len(l.seen) > 32 {
			ordered_remove(&l.seen, 0)
			l.seen_floor = l.seen[0].lo
		}
		if eliciting {
			l.ack_count += 1
			if l.ack_count >= 2 || gap {
				l.ack_due = now
			} else if l.ack_due == 0 {
				l.ack_due = now + ACK_DELAY
			}
		}
		return newest
	}
	return false
}

@(private)
link_frames :: proc(l: ^Link, plain: []byte, now: Time) -> (eliciting: bool, kept := true) {
	r := zsp.Reader{buf = plain}
	said: [8][]byte
	datagrams := 0
	for r.pos < len(r.buf) && !r.bad && l.state != .Closed {
		frame := Frame(zsp.read_u8(&r))
		eliciting ||= frame != .Ack && frame != .Pad && frame != .Path_Answer
		switch frame {
		case .Pad:
			r.pos = len(r.buf)
		case .Ping:
		case .Path_Check:
			if nonce := zsp.read_take(&r, 8); nonce != nil {
				l.answer_due = (^[8]byte)(raw_data(nonce))^
			}
		case .Path_Answer:
			if nonce := zsp.read_take(&r, 8); nonce != nil && l.check != 0 && string(nonce) == string(l.check_nonce[:]) {
				l.check_answered = true
			}
		case .Ack:
			link_acked(l, &r, now)
		case .Stream, .Fin:
			id := zsp.read_varint(&r)
			offset := zsp.read_varint(&r)
			bytes := zsp.read_bytes(&r)
			if !r.bad {
				kept &&= link_stream(l, id, offset, bytes, frame == .Fin)
			}
		case .Datagram:
			bytes := zsp.read_bytes(&r)
			if !r.bad && datagrams < len(said) {
				said[datagrams] = bytes
				datagrams += 1
			}
		case .Close:
			l.state = .Closed
			return
		case .Reset:
			id := zsp.read_varint(&r)
			size := zsp.read_varint(&r)
			if !r.bad {
				kept &&= link_reset_heard(l, id, size)
			}
		case .Stop:
			id := zsp.read_varint(&r)
			if s := stream_find(l, id); !r.bad && s != nil && s.reset == .None && s.fin != .Acked && id != 0 {
				stream_give_up(l, s)
				if l.on_stream != nil {
					l.on_stream(l, id, nil, .Stopped)
				}
			}
		case .Window:
			id := zsp.read_varint(&r)
			limit := zsp.read_varint(&r)
			if s := stream_find(l, id); !r.bad && s != nil && limit > s.out_limit {
				s.out_limit = limit
				stream_wake(l, s)
			}
		case .Limit:
			most := zsp.read_varint(&r)
			streams := zsp.read_varint(&r)
			if !r.bad {
				l.may_open = max(l.may_open, streams)
				if most > l.out_max {
					l.out_max = most
					for s in l.streams {
						stream_wake(l, s)
					}
				}
			}
		case:
			return false, false
		}
	}
	kept &&= !r.bad
	if kept && l.on_datagram != nil {
		for d in said[:datagrams] {
			l.on_datagram(l, d)
		}
	}
	return
}

@(private)
stream_heard :: proc(l: ^Link, id: u64) -> (s: ^Stream, ok: bool) {
	if s = stream_find(l, id); s != nil {
		return s, true
	}
	if stream_mine(l, id) {
		return nil, stream_number(id) <= l.opened
	}
	n := stream_number(id)
	if n <= l.peer_floor {
		return nil, true
	}
	for run in l.peer_done {
		if n < run[0] {
			break
		}
		if n <= run[1] {
			return nil, true
		}
	}
	if n > l.peer_may {
		return nil, false
	}
	l.peer_opened = max(l.peer_opened, n)
	return stream_new(l, id), true
}

@(private)
link_stream :: proc(l: ^Link, id: u64, offset: u64, bytes: []byte, fin: bool) -> bool {
	s, ok := stream_heard(l, id)
	if s == nil {
		return ok
	}
	end := offset + u64(len(bytes))
	if end < offset || end > s.in_limit || (s.ended && (end > s.in_end || (fin && end != s.in_end))) || (fin && end < s.in_high) {
		return false
	}
	if end > s.in_high && l.in_total + (end - s.in_high) > l.in_max {
		return false
	}
	commit :: proc(l: ^Link, s: ^Stream, end: u64, fin: bool) {
		if end > s.in_high {
			l.in_total += end - s.in_high
			s.in_high = end
		}
		if fin {
			s.ended, s.in_end = true, end
		}
	}
	if s.told {
		commit(l, s, end, fin)
		return true
	}
	if s.stopped {
		commit(l, s, end, fin)
		stream_consumed(l, s, max(s.in_next, end) - s.in_next)
		stream_check_end(l, s)
		return true
	}
	if offset <= s.in_next && (len(s.pieces) == 0 || s.pieces[0].offset > s.in_next) {
		now := bytes[min(s.in_next - offset, u64(len(bytes))):]
		rest: []byte
		rest_at := s.in_next
		if len(s.pieces) > 0 && u64(len(now)) > s.pieces[0].offset - s.in_next {
			upto := s.pieces[0].offset - s.in_next
			now, rest, rest_at = now[:upto], now[upto:], s.pieces[0].offset
		}
		if !stream_deliver(l, s, now) || (!s.stopped && len(rest) > 0 && !stream_hold(l, s, rest_at, rest)) {
			if s.in_next > s.in_high {
				l.in_total += s.in_next - s.in_high
				s.in_high = s.in_next
			}
			return false
		}
	} else if !stream_hold(l, s, offset, bytes) {
		return false
	}
	commit(l, s, end, fin)
	stream_drain(l, s)
	return true
}

@(private)
stream_hold :: proc(l: ^Link, s: ^Stream, offset: u64, bytes: []byte, again := false) -> bool {
	offset, bytes := offset, bytes
	if offset < s.in_next {
		skip := min(s.in_next - offset, u64(len(bytes)))
		offset += skip
		bytes = bytes[skip:]
	}
	for len(bytes) > 0 {
		at := len(s.pieces)
		for at > 0 && s.pieces[at - 1].offset > offset {
			at -= 1
		}
		before := &s.pieces[at - 1] if at > 0 else nil
		if before != nil {
			if end := before.offset + u64(len(before.bytes)); end > offset {
				skip := min(end - offset, u64(len(bytes)))
				offset += skip
				bytes = bytes[skip:]
				continue
			}
		}
		n := u64(len(bytes))
		if at < len(s.pieces) {
			n = min(n, s.pieces[at].offset - offset)
		}
		after := &s.pieces[at] if at < len(s.pieces) && s.pieces[at].offset == offset + n else nil
		switch {
		case before != nil && before.offset + u64(len(before.bytes)) == offset:
			append(&before.bytes, ..bytes[:n])
			if after != nil {
				append(&before.bytes, ..after.bytes[:])
				delete(after.bytes)
				ordered_remove(&s.pieces, at)
				l.early -= 1
			}
		case after != nil:
			joined := make([dynamic]byte, 0, int(n) + len(after.bytes))
			append(&joined, ..bytes[:n])
			append(&joined, ..after.bytes[:])
			delete(after.bytes)
			after^ = {offset, joined}
		case:
			if !again && l.early >= (MAX_EARLY if s.urgency <= URGENT || s.id == 0 else MAX_EARLY * 3 / 4) {
				return false
			}
			copied := make([dynamic]byte, 0, n)
			append(&copied, ..bytes[:n])
			inject_at(&s.pieces, at, Early{offset, copied})
			l.early += 1
		}
		offset += n
		bytes = bytes[n:]
	}
	return true
}

@(private)
stream_drain :: proc(l: ^Link, s: ^Stream) {
	for len(s.pieces) > 0 && s.pieces[0].offset <= s.in_next && (s.ready || !stream_headed(s)) && !s.told {
		e := s.pieces[0]
		ordered_remove(&s.pieces, 0)
		l.early -= 1
		skip := min(s.in_next - e.offset, u64(len(e.bytes)))
		stream_deliver(l, s, e.bytes[skip:], again = true)
		delete(e.bytes)
	}
	stream_check_end(l, s)
}

@(private)
stream_headed :: proc(s: ^Stream) -> bool {
	return s.id == 0 || (s.head_size > 1 && (s.head[s.head_size - 1] < 0x80 || s.head_size == MAX_HEADER))
}

@(private)
stream_deliver :: proc(l: ^Link, s: ^Stream, bytes: []byte, again := false) -> bool {
	bytes := bytes
	for len(bytes) > 0 && !stream_headed(s) {
		s.head[s.head_size] = bytes[0]
		s.head_size += 1
		stream_consumed(l, s, 1)
		bytes = bytes[1:]
		if stream_headed(s) {
			if urgency := min(s.head[0], 7); !stream_mine(l, s.id) && urgency != s.urgency {
				listed := s.list != .None
				if listed {
					stream_unlist(l, s)
				}
				s.urgency = urgency
				if listed {
					stream_wake(l, s)
				}
			}
			r := zsp.Reader{buf = s.head[1:s.head_size]}
			s.after = zsp.read_varint(&r)
		}
	}
	if len(bytes) == 0 {
		return true
	}
	if !stream_check_ready(l, s) {
		return stream_hold(l, s, s.in_next, bytes, again)
	}
	stream_consumed(l, s, u64(len(bytes)))
	if l.on_stream != nil {
		l.on_stream(l, s.id, bytes, .Data)
	}
	if s.id == 0 {
		l.release = true
	}
	return true
}

@(private)
link_release :: proc(l: ^Link) {
	for l.release {
		l.release = false
		for i := 0; i < len(l.streams); i += 1 {
			x := l.streams[i]
			if x.id != 0 && !x.ready && stream_headed(x) && stream_check_ready(l, x) {
				stream_drain(l, x)
			}
		}
	}
}

@(private)
stream_check_ready :: proc(l: ^Link, s: ^Stream) -> bool {
	if !s.ready && stream_headed(s) && l.streams[0].in_next >= s.after {
		s.ready = true
	}
	return s.ready
}

@(private)
stream_consumed :: proc(l: ^Link, s: ^Stream, n: u64) {
	if n == 0 {
		return
	}
	s.in_next += n
	l.in_given += n
	if s.in_limit - s.in_next < s.in_window / 2 && !s.ended {
		if s.in_moved != 0 && l.now - s.in_moved < Time(2 * l.srtt) && s.in_window < STREAM_WINDOW_MAX {
			s.in_window *= 2
		}
		s.in_moved = l.now
		s.in_limit = s.in_next + s.in_window
		s.window_due = true
		stream_due(l, s)
	}
	if l.in_max - l.in_given < l.in_window / 2 {
		if l.in_moved != 0 && l.now - l.in_moved < Time(2 * l.srtt) && l.in_window < LINK_WINDOW_MAX {
			l.in_window *= 2
		}
		l.in_moved = l.now
		l.in_max = l.in_given + l.in_window
		l.limit_due = true
	}
}

@(private)
stream_check_end :: proc(l: ^Link, s: ^Stream) {
	if !s.ended || s.told {
		return
	}
	if s.stopped {
		s.told = true
		stream_consumed(l, s, s.in_end - min(s.in_next, s.in_end))
		return
	}
	if s.in_next == s.in_end && (s.id == 0 || stream_check_ready(l, s)) {
		s.told = true
		if l.on_stream != nil {
			l.on_stream(l, s.id, nil, .Fin)
		}
	}
}

@(private)
link_reset_heard :: proc(l: ^Link, id: u64, size: u64) -> bool {
	s, ok := stream_heard(l, id)
	if s == nil || id == 0 {
		return ok && id != 0
	}
	if size < s.in_high || size > s.in_limit || (s.ended && size != s.in_end) {
		return false
	}
	if l.in_total + (size - s.in_high) > l.in_max {
		return false
	}
	l.in_total += size - s.in_high
	s.in_high = size
	s.ended, s.in_end = true, size
	if s.told {
		return true
	}
	s.told = true
	stream_drop_pieces(l, s)
	stream_consumed(l, s, size - s.in_next)
	if !s.stopped && l.on_stream != nil {
		l.on_stream(l, id, nil, .Reset)
	}
	return true
}

@(private)
link_acked :: proc(l: ^Link, r: ^zsp.Reader, now: Time) {
	largest := zsp.read_varint(r)
	delay := Time(min(zsp.read_varint(r), u64(MAX_ACK_DELAY)))
	if r.bad || largest >= link_next(l) {
		r.bad = true
		return
	}
	check := r^
	check_hi := largest + 1
	for {
		run := zsp.read_varint(&check)
		if check.bad || run == 0 || run > check_hi {
			r.bad = true
			return
		}
		gap := zsp.read_varint(&check)
		if check.bad {
			r.bad = true
			return
		}
		if gap == 0 {
			break
		}
		if gap >= check_hi - run {
			r.bad = true
			return
		}
		check_hi -= run + gap
	}
	hi := largest + 1
	newest: Time
	any := false
	for {
		run := zsp.read_varint(r)
		for number in max(hi - run, l.sent_base) ..< min(hi, link_next(l)) {
			p := &link_sent(l)[number - l.sent_base]
			if p.time == 0 {
				continue
			}
			any = true
			if number == largest {
				newest = p.time
			}
			l.in_flight -= int(p.size)
			if p.probe {
				l.mtu = max(l.mtu, PACKET_MAX)
			} else {
				link_measure(l, p, now)
			}
			for c in link_chunks(l, p) {
				chunk_acked(l, c)
			}
			p^ = {}
		}
		gap := zsp.read_varint(r)
		if gap == 0 {
			break
		}
		hi -= run + gap
	}
	if newest == 0 {
		for &g in l.given_up {
			if g.number == largest && g.time != 0 {
				newest, g.time = g.time, 0
				break
			}
		}
	}
	if newest != 0 {
		link_rtt(l, now - newest, delay, now)
	}
	if largest >= l.heard_from {
		l.heard_from = link_next(l)
		l.probes, l.gave_up, l.waiting = 0, 0, now
		link_heard(l)
	}
	l.largest_acked = max(l.largest_acked, largest)
	if !any {
		link_settle(l)
		return
	}
	l.acked_any = true
	link_detect_loss(l, now)
	link_model(l, now)
	link_settle(l)
}

@(private)
link_heard :: proc(l: ^Link) {
	for p in link_sent(l) {
		if p.time != 0 && !p.ping {
			return
		}
	}
	for &p in link_sent(l) {
		if p.time != 0 {
			l.in_flight -= int(p.size)
			p = {}
		}
	}
}

@(private)
link_hello_answered :: proc(l: ^Link, now: Time) {
	if l.hellos == 1 && l.hello_at != 0 && now > l.hello_at && now - l.hello_at < LINK_GIVE_UP && !l.sampled {
		link_rtt(l, now - l.hello_at, 0, now)
	}
}

@(private)
link_rtt :: proc(l: ^Link, took: Time, delay: Time, now: Time) {
	rtt := max(f64(took), 1)
	if rtt <= l.rtt_min || now - l.rtt_min_at > 10_000 * MS {
		l.rtt_min, l.rtt_min_at = rtt, now
	}
	if held := f64(delay); rtt - held >= l.rtt_min {
		rtt -= held
	}
	if !l.sampled {
		l.srtt, l.rttvar = rtt, rtt / 2
	} else {
		l.rttvar = 0.75 * l.rttvar + 0.25 * abs(l.srtt - rtt)
		l.srtt = 0.875 * l.srtt + 0.125 * rtt
	}
	l.sampled = true
}

@(private)
link_settle :: proc(l: ^Link) {
	for l.sent_head < len(l.sent) && l.sent[l.sent_head].time == 0 {
		l.sent_head += 1
		l.sent_base += 1
	}
	if l.sent_head * 2 > len(l.sent) {
		remove_range(&l.sent, 0, l.sent_head)
		l.sent_head = 0
	}
	keep := l.chunk_base + u64(len(l.chunks) - l.chunk_head)
	for p in link_sent(l) {
		if p.time != 0 && p.chunks > 0 {
			keep = p.chunk
			break
		}
	}
	l.chunk_head += int(keep - l.chunk_base)
	l.chunk_base = keep
	if l.chunk_head * 2 > len(l.chunks) {
		remove_range(&l.chunks, 0, l.chunk_head)
		l.chunk_head = 0
	}
}

@(private)
link_chunks :: proc(l: ^Link, p: ^Sent) -> []Chunk {
	if p.chunks == 0 || p.chunk < l.chunk_base {
		return nil
	}
	at := l.chunk_head + int(p.chunk - l.chunk_base)
	return l.chunks[at:][:p.chunks]
}

@(private)
chunk_acked :: proc(l: ^Link, c: Chunk) {
	if c.kind == .Limit {
		return
	}
	s := stream_find(l, c.id)
	if s == nil {
		return
	}
	switch c.kind {
	case .Data, .Fin:
		if s.reset != .None {
			return
		}
		if c.lo < c.hi {
			range_insert(&s.done, {c.lo, c.hi})
		}
		if c.kind == .Fin {
			s.fin = .Acked
			s.fin_lost = false
		}
		if len(s.done) > 0 && s.done[0].lo <= s.out_base {
			n := int(s.done[0].hi - s.out_base)
			s.out_head += n
			l.held -= n
			s.out_base = s.done[0].hi
			ordered_remove(&s.done, 0)
			if s.out_head == len(s.out) {
				clear(&s.out)
				s.out_head = 0
				if cap(s.out) > 64 << 10 {
					shrink(&s.out)
				}
			} else if s.out_head > 4096 && s.out_head * 2 > len(s.out) {
				remove_range(&s.out, 0, s.out_head)
				s.out_head = 0
			}
		}
	case .Reset:
		if s.reset == .Sent {
			s.reset = .Acked
			if s.out_next > 0 && (s.head_after.? or_else 0) >= l.out_after {
				link_recount_after(l)
			}
		}
	case .Stop, .Window, .Limit:
	}
}

@(private)
chunk_lost :: proc(l: ^Link, c: Chunk) {
	if c.kind == .Limit {
		l.limit_due = true
		return
	}
	s := stream_find(l, c.id)
	if s == nil {
		return
	}
	switch c.kind {
	case .Data, .Fin:
		if s.reset != .None {
			return
		}
		if c.lo < c.hi {
			append(&s.lost, Range{c.lo, c.hi})
		}
		if c.kind == .Fin && s.fin == .Sent {
			s.fin_lost = true
		}
		stream_wake(l, s)
		if s.id == 0 {
			l.zero_owed = l.mtu * OWED
		}
	case .Reset:
		if s.reset == .Sent {
			s.reset = .Due
			stream_due(l, s)
		}
	case .Stop:
		if !s.told {
			s.stop_due = true
			stream_due(l, s)
		}
	case .Window:
		if !s.ended {
			s.window_due = true
			stream_due(l, s)
		}
	case .Limit:
	}
}

@(private)
link_sent :: proc(l: ^Link) -> []Sent {
	return l.sent[l.sent_head:]
}

@(private)
link_next :: proc(l: ^Link) -> u64 {
	return l.sent_base + u64(len(l.sent) - l.sent_head)
}

@(private)
link_detect_loss :: proc(l: ^Link, now: Time) {
	patience := link_patience(l)
	for &p, i in link_sent(l) {
		number := l.sent_base + u64(i)
		if number >= l.largest_acked {
			break
		}
		if p.time != 0 && (l.largest_acked - number >= 3 || now - p.time > patience) {
			link_lose(l, &p)
		}
	}
}

@(private)
link_patience :: proc(l: ^Link) -> Time {
	return Time(1.125 * l.srtt) + MS
}

@(private)
link_lose :: proc(l: ^Link, p: ^Sent) {
	l.given_up[l.given_up_at] = {l.sent_base + u64((uintptr(p) - uintptr(raw_data(link_sent(l)))) / size_of(Sent)), p.time}
	l.given_up_at = (l.given_up_at + 1) % len(l.given_up)
	l.in_flight -= int(p.size)
	for c in link_chunks(l, p) {
		chunk_lost(l, c)
	}
	if !p.probe {
		l.round_lost += int(p.size)
		l.lost_packets += 1
	}
	p^ = {}
}

@(private)
link_measure :: proc(l: ^Link, p: ^Sent, now: Time) {
	l.delivered += u64(p.size)
	l.delivered_at = now
	span := f64(max(now - p.delivered_at, now - p.time, 1))
	rate := f64(l.delivered - p.delivered) / span
	best := &l.rates[l.round % len(l.rates)]
	if !p.idle || rate > best^ {
		best^ = max(best^, rate)
	}
}

@(private)
link_model :: proc(l: ^Link, now: Time) {
	rate: f64
	for r in l.rates {
		rate = max(rate, r)
	}
	if l.delivered >= l.round_ends {
		heavy := l.round_lost * 8 > l.round_sent
		if heavy {
			l.ceiling = max(min(l.window, l.ceiling) * 0.7, 4 * link_floor(l))
		} else if l.ceiling < 1e12 {
			l.ceiling *= 1.25
		}
		if rate > l.best * 1.25 {
			l.best, l.plateau = rate, 0
		} else {
			l.plateau += 1
		}
		if l.starting && (l.plateau >= 3 || heavy) {
			l.starting = false
		}
		l.round += 1
		l.round_ends = l.delivered + u64(l.in_flight)
		l.round_lost, l.round_sent = 0, 0
		l.rates[l.round % len(l.rates)] = 0
	}
	product := rate * l.rtt_min
	gain := 1.25
	switch {
	case l.starting:
		gain = 2.9
	case l.round % 8 == 0:
		gain = 1.75
	case now - l.rtt_min_at > 9_000 * MS:
		gain = 0.75
	}
	target := product * gain + 6 * f64(l.mtu)
	if l.starting {
		target = max(target, l.window)
	}
	l.window = max(min(target, l.ceiling), 4 * link_floor(l))
}

@(require_results)
link_output :: proc(l: ^Link, into: []byte, now: Time) -> []byte {
	if l.state != .Open {
		return nil
	}
	l.now = now
	if l.closing {
		l.state = .Closed
		into[HEAD] = byte(Frame.Close)
		return link_seal(l, into, HEAD + 1)
	}
	link_expire(l, now)
	if l.state != .Open {
		return nil
	}

	limit := min(l.mtu, len(into)) - zsp.TAG
	w := zsp_writer(into[:limit])
	w.pos = HEAD
	p: Sent
	p.chunk = l.chunk_base + u64(len(l.chunks) - l.chunk_head)
	room := l.in_flight == 0 || l.in_flight + limit < int(l.window) || l.want_probe
	acking := l.ack_due != 0 && (now >= l.ack_due || link_sendable(l))
	if acking {
		link_put_ack(l, &w, now)
	}
	if nonce, ok := l.answer_due.?; ok && w.pos + 9 <= len(w.buf) {
		l.answer_due = nil
		put(&w, byte(Frame.Path_Answer))
		put_bytes(&w, nonce[:])
	}
	resent := false
	if id, resend := l.resend.?; resend && room {
		l.resend = nil
		if s := stream_find(l, id); s != nil {
			resent = link_put_lost(l, &w, &p, s)
		}
	}
	eliciting := resent
	if !resent && (room || acking) {
		eliciting = link_put_control(l, &w, &p)
	}
	if !resent && room && len(l.datagrams) > 0 {
		d := l.datagrams[0]
		if w.pos + 4 + len(d) <= limit {
			put(&w, byte(Frame.Datagram))
			put_varint(&w, u64(len(d)))
			put_bytes(&w, d)
			delete(d)
			ordered_remove(&l.datagrams, 0)
			eliciting = true
		}
	}
	if !resent && room {
		eliciting = link_put_streams(l, &w, &p) || eliciting
	}
	if !eliciting && l.want_probe {
		put(&w, byte(Frame.Ping))
		eliciting = true
		p.ping = true
	}
	if l.want_probe && eliciting {
		l.want_probe = false
	}
	if !eliciting && l.path_probes < MAX_PATH_PROBES && l.mtu < PACKET_MAX && l.acked_any && l.in_flight == 0 && len(into) >= PACKET_MAX && w.pos == HEAD {
		l.path_probes += 1
		p.probe = true
		eliciting = true
		put(&w, byte(Frame.Ping))
		w.buf = into[:PACKET_MAX - zsp.TAG]
		for w.pos < len(w.buf) {
			put(&w, byte(Frame.Pad))
		}
	}
	if w.pos == HEAD {
		return nil
	}
	out := link_seal(l, into, w.pos)
	l.burst = false
	p.time = now if eliciting else 0
	p.size = i32(len(out)) if eliciting else 0
	if l.in_flight == 0 {
		l.delivered_at = now
	}
	p.delivered, p.delivered_at = l.delivered, l.delivered_at
	p.idle = !link_sendable(l)
	append(&l.sent, p)
	if !eliciting {
		link_settle(l)
	}
	if eliciting {
		if l.in_flight == 0 {
			l.waiting = now
		}
		l.in_flight += len(out)
		l.round_sent += len(out)
		if !p.probe {
			l.sent_packets += 1
		}
	}
	return out
}

@(private)
link_chunk :: proc(l: ^Link, p: ^Sent, c: Chunk) {
	append(&l.chunks, c)
	p.chunks += 1
}

@(private)
link_put_control :: proc(l: ^Link, w: ^Writer, p: ^Sent) -> (said: bool) {
	if l.limit_due && len(w.buf) - w.pos >= 21 && p.chunks < max(u16) {
		l.limit_due = false
		l.peer_may = l.peer_retired + STREAMS
		put(w, byte(Frame.Limit))
		put_varint(w, l.in_max)
		put_varint(w, l.peer_may)
		link_chunk(l, p, {kind = .Limit})
		said = true
	}
	for len(l.due) > 0 && len(w.buf) - w.pos >= 64 && p.chunks < max(u16) - 3 {
		s := l.due[0]
		ordered_remove(&l.due, 0)
		s.listed_due = false
		if s.reset == .Due {
			s.reset = .Sent
			put(w, byte(Frame.Reset))
			put_varint(w, s.id)
			put_varint(w, s.out_next)
			link_chunk(l, p, {id = s.id, kind = .Reset})
			said = true
		}
		if s.stop_due {
			s.stop_due = false
			put(w, byte(Frame.Stop))
			put_varint(w, s.id)
			link_chunk(l, p, {id = s.id, kind = .Stop})
			said = true
		}
		if s.window_due {
			s.window_due = false
			put(w, byte(Frame.Window))
			put_varint(w, s.id)
			put_varint(w, s.in_limit)
			link_chunk(l, p, {id = s.id, kind = .Window})
			said = true
		}
	}
	return
}

@(private)
link_put_streams :: proc(l: ^Link, w: ^Writer, p: ^Sent) -> (said: bool) {
	zero := l.streams[0]
	busy := len(zero.out) > zero.out_head
	own, others: int
	if !busy {
		l.zero_owed = 0
	} else if space := len(w.buf) - w.pos - 32; space > 0 && l.zero_owed >= (0 if l.burst else space * OWED) {
		leave := zero_leaves(l, space)
		for p.chunks < max(u16) && len(w.buf) - w.pos - 32 - leave > 0 {
			r, fin := stream_take(l, zero, len(w.buf) - w.pos - 32 - leave)
			if r.lo == r.hi && !fin {
				break
			}
			stream_put(l, w, p, zero, r, fin)
			own += int(r.hi - r.lo)
			said = true
		}
		if zero.list != .None && !stream_sendable(l, zero) {
			stream_unlist(l, zero)
		}
	}
	defer if busy {
		rest := clamp(int(l.window) / l.mtu - 1, 1, SHARE - 1)
		l.zero_owed = clamp(l.zero_owed + others * (OWED / rest) - own * OWED, -l.mtu * OWED, l.mtu * OWED)
	}
	for &c in l.classes {
		for len(c.fresh) + len(c.old) > 0 {
			space := len(w.buf) - w.pos - 32
			if space <= 0 || p.chunks >= max(u16) {
				return
			}
			fresh := len(c.fresh) > 0
			s := c.fresh[0] if fresh else c.old[0]
			if !stream_sendable(l, s) {
				ordered_remove(&c.fresh if fresh else &c.old, 0)
				s.list = .None
				continue
			}
			if s.deficit <= 0 {
				ordered_remove(&c.fresh if fresh else &c.old, 0)
				s.deficit += QUANTUM
				s.list = .Old
				append(&c.old, s)
				continue
			}
			r, fin := stream_take(l, s, min(space, max(s.deficit, 64)))
			if r.lo == r.hi && !fin {
				ordered_remove(&c.fresh if fresh else &c.old, 0)
				s.list = .None
				continue
			}
			stream_put(l, w, p, s, r, fin)
			s.deficit -= int(r.hi - r.lo) + 8
			if s == zero {
				own += int(r.hi - r.lo)
			} else {
				others += int(r.hi - r.lo)
			}
			said = true
		}
	}
	return
}

@(private)
zero_leaves :: proc(l: ^Link, space: int) -> (leave: int) {
	zero := l.streams[0]
	for &c in l.classes[:URGENT + 1] {
		for s in c.fresh {
			if s != zero {
				leave += int(stream_end(s) - s.out_next) + 16
			}
		}
	}
	return min(leave, space / 4)
}

@(private)
link_put_lost :: proc(l: ^Link, w: ^Writer, p: ^Sent, s: ^Stream) -> (said: bool) {
	for s.reset == .None {
		stream_prune_lost(s)
		space := len(w.buf) - w.pos - 32
		if (len(s.lost) == 0 && !s.fin_lost) || space <= 0 || p.chunks >= max(u16) {
			return
		}
		r, fin := stream_take(l, s, space)
		if r.lo == r.hi && !fin {
			return
		}
		stream_put(l, w, p, s, r, fin)
		said = true
	}
	return
}

@(private)
stream_put :: proc(l: ^Link, w: ^Writer, p: ^Sent, s: ^Stream, r: Range, fin: bool) {
	put(w, byte(Frame.Fin if fin else Frame.Stream))
	put_varint(w, s.id)
	put_varint(w, r.lo)
	put_varint(w, r.hi - r.lo)
	put_bytes(w, s.out[s.out_head:][r.lo - s.out_base:r.hi - s.out_base])
	link_chunk(l, p, {id = s.id, lo = r.lo, hi = r.hi, kind = .Fin if fin else .Data})
}

@(private)
link_sendable :: proc(l: ^Link) -> bool {
	if len(l.datagrams) > 0 || len(l.due) > 0 || l.limit_due {
		return true
	}
	for &c in l.classes {
		for s in c.fresh {
			if stream_sendable(l, s) {
				return true
			}
		}
		for s in c.old {
			if stream_sendable(l, s) {
				return true
			}
		}
	}
	return false
}

@(private)
link_expire :: proc(l: ^Link, now: Time) {
	if l.in_flight == 0 {
		return
	}
	if l.acked_any {
		link_detect_loss(l, now)
	}
	if l.in_flight == 0 {
		return
	}
	if l.probes > MAX_PROBES && now - l.quiet_since >= link_give_up(l) {
		l.state = .Closed
		return
	}
	if now < link_timeout(l) {
		return
	}
	if l.probes == 0 {
		l.quiet_since = l.waiting
	}
	l.probes += 1
	if l.probes > MAX_PROBES && now - l.quiet_since >= link_give_up(l) {
		l.state = .Closed
		return
	}
	l.waiting = now
	l.want_probe = true
	late := false
	for p in link_sent(l) {
		if p.time != 0 {
			late = now - p.time >= link_pto(l) << uint(min(l.gave_up, 20))
			break
		}
	}
	if late && l.gave_up >= 2 {
		l.window = 2 * link_floor(l)
	}
	if l.probes == 1 && link_sendable(l) {
		return
	}
	for &p in link_sent(l) {
		if p.time != 0 && late {
			l.gave_up += 1
			chunks := link_chunks(l, &p)
			size, probe := p.size, p.probe
			link_lose(l, &p)
			for c in chunks {
				if c.kind == .Data || c.kind == .Fin {
					if s := stream_find(l, c.id); s != nil && s.reset == .None {
						stream_prune_lost(s)
						if len(s.lost) > 0 || s.fin_lost {
							l.resend = c.id
							break
						}
					}
				}
			}
			if !probe {
				l.round_lost -= int(size)
			}
			break
		}
	}
	link_settle(l)
}

@(private)
link_floor :: proc(l: ^Link) -> f64 {
	return f64(max(l.mtu, PACKET))
}

@(private)
link_timeout :: proc(l: ^Link) -> Time {
	pto := link_pto(l)
	room := link_give_up(l) - Time(l.srtt) if l.sampled else LINK_GIVE_UP - LINK_DEAD
	first := min(pto, max(room - (ANSWERS - 1) * PROBE_FAST, PROBE_FAST))
	if l.probes == 0 {
		return l.waiting + first + 1
	}
	if l.waiting - l.quiet_since >= room {
		return l.waiting + min(pto << uint(min(l.probes, 20)), PROBE_MOST) + 1
	}
	spacing := clamp((room - first) / (ANSWERS - 1), PROBE_FAST, PROBE_MOST)
	return l.waiting + min(pto << uint(min(l.probes, 20)), spacing) + 1
}

@(private)
link_give_up :: proc(l: ^Link) -> Time {
	if !l.sampled {
		return LINK_GIVE_UP
	}
	return min(max(LINK_DEAD, Time(l.srtt) + ANSWER_ROOM), LINK_GIVE_UP)
}

@(private)
link_pto :: proc(l: ^Link) -> Time {
	return Time(l.srtt + max(4 * l.rttvar, 1000)) + ACK_DELAY
}

@(require_results)
link_deadline :: proc(l: ^Link) -> (t: Time) {
	if l.state != .Open {
		return 0
	}
	t = l.ack_due
	if l.in_flight > 0 {
		out := link_timeout(l)
		if l.probes > MAX_PROBES {
			out = min(out, l.quiet_since + link_give_up(l))
		}
		if l.acked_any && l.largest_acked > l.sent_base {
			for &p, i in link_sent(l) {
				if l.sent_base + u64(i) >= l.largest_acked {
					break
				}
				if p.time != 0 {
					out = min(out, p.time + link_patience(l) + 1)
					break
				}
			}
		}
		t = out if t == 0 else min(t, out)
	}
	return
}

@(private)
link_put_ack :: proc(l: ^Link, w: ^Writer, now: Time) {
	l.ack_due = 0
	l.ack_count = 0
	put(w, byte(Frame.Ack))
	n := len(l.seen)
	put_varint(w, l.seen[n - 1].hi - 1)
	put_varint(w, u64(max(now - l.largest_at, 0)))
	for i := n - 1;; i -= 1 {
		put_varint(w, l.seen[i].hi - l.seen[i].lo)
		if i == 0 || w.pos > 400 {
			put_varint(w, 0)
			break
		}
		put_varint(w, l.seen[i].lo - l.seen[i - 1].hi)
	}
}

@(private)
link_seal :: proc(l: ^Link, into: []byte, size: int) -> []byte {
	number := link_next(l)
	into[0] = byte(Type.Data)
	endian.unchecked_put_u32le(into[1:], l.remote)
	endian.unchecked_put_u64le(into[5:], number)
	zsp.channel_seal_in_place(&l.channel, number, into[HEAD:size + zsp.TAG], into[:HEAD])
	return into[:size + zsp.TAG]
}

@(private)
Writer :: struct {
	buf: []byte,
	pos: int,
}

@(private)
zsp_writer :: proc(buf: []byte) -> Writer {
	return {buf, 0}
}

@(private)
put :: proc(w: ^Writer, b: byte) {
	w.buf[w.pos] = b
	w.pos += 1
}

@(private)
put_varint :: proc(w: ^Writer, v: u64) {
	v := v
	for v >= 0x80 {
		put(w, byte(v) | 0x80)
		v >>= 7
	}
	put(w, byte(v))
}

@(private)
put_bytes :: proc(w: ^Writer, b: []byte) {
	w.pos += copy(w.buf[w.pos:], b)
}

@(private)
range_contains :: proc(rs: []Range, v: u64) -> bool {
	#reverse for r in rs {
		if v >= r.lo {
			return v < r.hi
		}
	}
	return false
}

@(private)
range_add :: proc(rs: ^[dynamic]Range, v: u64) {
	range_insert(rs, {v, v + 1})
}

@(private)
range_insert :: proc(rs: ^[dynamic]Range, r: Range) {
	r := r
	i := len(rs)
	for i > 0 && rs[i - 1].hi >= r.lo {
		i -= 1
	}
	j := i
	for j < len(rs) && rs[j].lo <= r.hi {
		r.lo = min(r.lo, rs[j].lo)
		r.hi = max(r.hi, rs[j].hi)
		j += 1
	}
	if j == i {
		inject_at(rs, i, r)
	} else {
		rs[i] = r
		remove_range(rs, i + 1, j)
	}
}
