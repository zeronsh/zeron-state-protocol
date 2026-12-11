package host

import "core:crypto"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

OUT_HIGH :: 256 << 10
PING_IDLE :: 45 * time.Second
PONG_WAIT :: 15 * time.Second
HANDSHAKE_WAIT :: 15 * time.Second

WAITED_REDIAL :: time.Second
MAX_PLAIN :: 60 << 10

Stream :: struct {
	host:      ^Host,
	socket:    net.TCP_Socket,
	dialer:    ^Dialer,
	tls:       ^pipe.Tls,
	phase:     enum {
		Request,
		Noise,
		Hello,
		Open,
	},
	handshake: ^zsp.Handshake,
	channel:   zsp.Channel,
	id:        zsp.Key32,
	space:     ^Space,
	session:   ^zsp.Session,
	role:      zsp.Role,
	in_buf:    [dynamic]byte,
	pieces:    [dynamic]byte,
	fragmented: bool,
	dead:      bool,
	out:       [dynamic]byte,
	sent:      int,
	pong:      []byte,
	pong_owed: bool,
	text_owed: bool,
	recv_op:   ^nbio.Operation,
	send_op:   ^nbio.Operation,
	quiet_at:  time.Tick,
	due:       time.Tick,
	pinged:    bool,
	closing:   bool,
	shut:      bool,
	failing:   time.Tick,
	half_shut: bool,
	source:    net.Address,
	linger:    bool,
}

HANDSHAKING_MOST :: 256
HANDSHAKING_FROM_ONE :: 16
ACCEPT_PAUSE :: 100 * time.Millisecond

@(private)
handshaking_most := HANDSHAKING_MOST
@(private)
handshaking_from_one := HANDSHAKING_FROM_ONE

@(private)
stream_new :: proc(h: ^Host, socket: net.TCP_Socket) -> ^Stream {
	s := new(Stream)
	s.host = h
	s.socket = socket
	net.set_blocking(socket, false)
	nbio.set_socket_option(socket, .TCP_Nodelay, true)
	append(&h.streams, s)
	s.quiet_at = tick_now()
	s.due = time.tick_add(s.quiet_at, HANDSHAKE_WAIT)
	h.handshaking += 1
	stream_listen(s)
	return s
}

@(private)
stream_accepted :: proc(op: ^nbio.Operation, h: ^Host) {
	h.accepting = nil
	if op.accept.err == .Insufficient_Resources {
		if !h.accept_said {
			h.accept_said = true
			report(.Warning, "the system has no room for another connection: accepting none for now")
		}
		h.accept_paused = true
		h.accept_resume = time.tick_add(tick_now(), ACCEPT_PAUSE)
		return
	}
	h.accepting = nbio.accept_poly(op.accept.socket, h, stream_accepted)
	if op.accept.err != nil {
		report(.Warning, "could not accept a connection")
		return
	}
	h.accept_said = false
	stream_admit(h, op.accept.client, op.accept.client_endpoint.address)
}

@(private)
accept_resume :: proc(h: ^Host, now: time.Tick, closed := false) {
	if !h.accept_paused || h.listener == {} || (!closed && time.tick_diff(now, h.accept_resume) > 0) {
		return
	}
	h.accept_paused = false
	h.accepting = nbio.accept_poly(h.listener, h, stream_accepted)
}

@(private)
stream_admit :: proc(h: ^Host, socket: net.TCP_Socket, source: net.Address) {
	all := 0
	oldest: ^Stream
	for x in h.streams {
		if x.dialer != nil || x.due == {} {
			continue
		}
		all += 1
		if oldest == nil || time.tick_diff(x.due, oldest.due) > 0 {
			oldest = x
		}
	}
	if all >= handshaking_most || len(h.streams) >= h.streams_most {
		victim := oldest
		if most := stream_crowd(h, source); most != nil {
			victim = most
		}
		if victim == nil {
			net.close(socket)
			return
		}
		stream_close(victim)
	}
	s := stream_new(h, socket)
	s.source = source
}

@(private)
stream_crowd :: proc(h: ^Host, source: net.Address) -> ^Stream {
	Crowd :: struct {
		at:     net.Address,
		n:      int,
		oldest: ^Stream,
	}
	crowds := make([dynamic]Crowd, context.temp_allocator)
	for x in h.streams {
		if x.dialer != nil || x.due == {} {
			continue
		}
		found := false
		for &c in crowds {
			if c.at == x.source {
				c.n += 1
				if time.tick_diff(x.due, c.oldest.due) > 0 {
					c.oldest = x
				}
				found = true
				break
			}
		}
		if !found {
			append(&crowds, Crowd{x.source, 1, x})
		}
	}
	most: ^Crowd
	for &c in crowds {
		if c.at == source && c.n >= handshaking_from_one {
			return c.oldest
		}
		if c.n >= handshaking_from_one && (most == nil || c.n > most.n) {
			most = &c
		}
	}
	return most.oldest if most != nil else nil
}

@(private)
stream_due :: proc(s: ^Stream, now: time.Tick) -> bool {
	if s.session != nil && s.session.ready {
		s.due = {}
		s.host.handshaking -= 1
		return true
	}
	return time.tick_diff(now, s.due) > 0
}

FAIL_WAIT :: 2 * time.Second

FAILING_MOST :: 256
FAIL_QUEUED_MOST :: 64 << 10

@(private)
stream_fail :: proc(s: ^Stream, code: u16) {
	s.shut = true
	if !s.closing {
		s.pong_owed, s.text_owed = false, false
		why := [2]byte{byte(code >> 8), byte(code)}
		stream_put(s, .Close, why[:])
		s.closing = true
		s.linger = true
	}
	delete(s.pieces)
	s.pieces = nil
	s.fragmented = false
	delete(s.pong)
	s.pong = nil
	stream_forget_handshake(s)
	if s.tls != nil {
		pipe.tls_destroy(s.tls)
		free(s.tls)
		s.tls = nil
	}
	stream_detach(s)
	stream_bound(s)
}

@(private)
stream_tls_ended :: proc(s: ^Stream) {
	s.shut = true
	s.pong_owed, s.text_owed = false, false
	s.closing = true
	s.linger = false
	stream_detach(s)
	stream_bound(s)
}

@(private)
stream_bound :: proc(s: ^Stream) {
	if s.failing != {} || s.dead {
		return
	}
	if s.host.failing >= FAILING_MOST || len(s.out) - s.sent > FAIL_QUEUED_MOST {
		s.dead = true
		return
	}
	s.failing = time.tick_add(tick_now(), FAIL_WAIT)
	s.host.failing += 1
}

@(private)
stream_detach :: proc(s: ^Stream) {
	fault := s.session.fault if s.session != nil else .None
	waited := s.session != nil && zsp.session_waited(s.session)
	ready := s.session != nil && s.session.ready
	if s.session != nil {
		session_end(s.session)
		s.session = nil
	}
	s.space = nil
	if d := s.dialer; d != nil {
		s.dialer = nil
		dialer_lost(d, fault, waited, ready)
	}
}

POLLS_MEET :: ODIN_OS == .Windows

@(private)
stream_listen :: proc(s: ^Stream) {
	s.recv_op = nbio.poll_poly(s.socket, .Receive, s, proc(op: ^nbio.Operation, s: ^Stream) {
		s.recv_op = nil
		when POLLS_MEET {
			if s.send_op != nil {
				nbio.remove(s.send_op)
				s.send_op = nil
			}
		}
		stream_readable(s)
	})
}

stream_close :: proc(s: ^Stream) {
	h := s.host
	for x, i in h.streams {
		if x == s {
			unordered_remove(&h.streams, i)
			break
		}
	}
	if s.recv_op != nil {
		nbio.remove(s.recv_op)
	}
	if s.send_op != nil {
		nbio.remove(s.send_op)
	}
	stream_detach(s)
	if s.due != {} {
		h.handshaking -= 1
	}
	if s.failing != {} {
		h.failing -= 1
	}
	if s.tls != nil {
		pipe.tls_destroy(s.tls)
		free(s.tls)
	}
	stream_forget_handshake(s)
	crypto.zero_explicit(&s.channel, size_of(s.channel))
	net.close(s.socket)
	accept_resume(h, tick_now(), closed = true)
	delete(s.in_buf)
	delete(s.pieces)
	delete(s.out)
	delete(s.pong)
	free(s)
}

@(private)
stream_readable :: proc(s: ^Stream) {
	for _ in 0 ..< 16 {
		n, err := net.recv_tcp(s.socket, s.host.shared)
		if err == .Would_Block {
			break
		}
		if err != nil || n == 0 {
			stream_close(s)
			return
		}
		s.quiet_at = tick_now()
		s.pinged = false
		if s.shut {
			continue
		}
		if !stream_input(s, s.host.shared[:n]) {
			s.shut = true
			if s.closing || (s.session != nil && s.session.closing) {
				stream_flush(s)
			} else {
				stream_close(s)
			}
			return
		}
		if n < len(s.host.shared) {
			break
		}
	}
	stream_listen(s)
}

@(private)
stream_input :: proc(s: ^Stream, bytes: []byte) -> bool {
	ended := false
	defer if ended {
		stream_tls_ended(s)
	}
	if s.tls != nil {
		was := s.tls.state
		ended = !pipe.tls_input(s.tls, bytes, &s.in_buf, &s.out) || s.tls.state == .Closed
		if was != .Open && s.tls.state == .Open {
			stream_request(s)
		}
	} else {
		append(&s.in_buf, ..bytes)
	}
	used := 0
	defer {
		copy(s.in_buf[:], s.in_buf[used:])
		resize(&s.in_buf, len(s.in_buf) - used)
		if len(s.in_buf) == 0 {
			shrink(&s.in_buf)
		}
	}
	if s.phase == .Request {
		head, ok := pipe.http_head(s.in_buf[:])
		if !ok {
			return len(s.in_buf) < 16 << 10
		}
		stream_greeted(s, &head) or_return
		used += head.size
	}
	for {
		if s.shut {
			used = len(s.in_buf)
			return true
		}
		most := pipe.MAX_MESSAGE if s.phase == .Open || s.phase == .Hello else pipe.CONTROL_MAX
		op, payload, n, fin, result := pipe.ws_take(s.in_buf[used:], masked = s.dialer == nil, most = most)
		switch result {
		case .More:
			return true
		case .Broken:
			stream_fail(s, pipe.ws_fault(s.in_buf[used:], masked = s.dialer == nil, most = most))
			continue
		case .Message:
		}
		used += n
		#partial switch op {
		case .Binary, .Continue:
			if (op == .Continue) != s.fragmented {
				stream_fail(s, pipe.WS_PROTOCOL_ERROR)
				continue
			}
			if len(s.pieces) + len(payload) > most {
				stream_fail(s, pipe.WS_TOO_BIG)
				continue
			}
			if fin && op == .Binary {
				stream_message(s, payload) or_return
				continue
			}
			append(&s.pieces, ..payload)
			s.fragmented = !fin
			if fin {
				stream_message(s, s.pieces[:]) or_return
				clear(&s.pieces)
				shrink(&s.pieces)
			}
		case .Text:
			switch {
			case !fin || s.fragmented:
				stream_fail(s, pipe.WS_PROTOCOL_ERROR)
				continue
			case !utf8.valid_string(string(payload)):
				stream_fail(s, pipe.WS_NOT_UTF8)
				continue
			case string(payload) != "ping":
				stream_fail(s, pipe.WS_UNSUPPORTED)
				continue
			}
			if len(s.out) == s.sent {
				stream_put(s, .Text, transmute([]byte)string("pong"))
			} else {
				s.text_owed = true
			}
		case .Ping:
			if len(s.out) == s.sent {
				stream_put(s, .Pong, payload)
			} else {
				delete(s.pong)
				s.pong = nil
				if len(payload) > 0 {
					s.pong = make([]byte, len(payload))
					copy(s.pong, payload)
				}
				s.pong_owed = true
			}
		case .Close:
			if len(payload) > 2 && !utf8.valid_string(string(payload[2:])) {
				stream_fail(s, pipe.WS_NOT_UTF8)
				continue
			}
			if !s.closing {
				s.pong_owed, s.text_owed = false, false
				stream_put(s, .Close, pipe.ws_close_code(payload))
				s.closing = true
			}
			s.shut = true
			used = len(s.in_buf)
			stream_detach(s)
			stream_bound(s)
			return true
		}
	}
}

@(private)
stream_request :: proc(s: ^Stream) {
	request := pipe.ws_request(s.dialer.url.host, s.dialer.url.path)
	stream_raw(s, transmute([]byte)request)
}

@(private)
stream_greeted :: proc(s: ^Stream, head: ^pipe.Http) -> bool {
	h := s.host
	if d := s.dialer; d != nil {
		if !strings.contains(head.first, " 101 ") {
			report(.Warning, d.url.host, ": ", printable(head.first))
			return false
		}
		s.handshake = new(zsp.Handshake)
		first := zsp.handshake_start(s.handshake, h.secret, d.key, d.space.node.space) or_return
		s.space = d.space
		s.phase = .Noise
		stream_put(s, .Binary, first[:])
		return true
	}
	path := pipe.http_path(head) or_return
	if query := strings.index_byte(path, '?'); query >= 0 {
		path = path[:query]
	}
	if head.key == "" {
		return false
	}
	if len(path) == 65 {
		bytes := zsp.hex_decode(transmute([]byte)path[1:], context.temp_allocator) or_return
		copy(s.id[:], bytes)
		for x in h.spaces {
			if x.node.space == s.id {
				s.space = x
			}
		}
		if s.space == nil && (!h.relay || (h.serves != nil && !h.serves(h.data, s.id))) {
			return false
		}
		s.phase = .Noise
	} else {
		if head.origin != "" || len(h.spaces) == 0 || h.relay {
			return false
		}
		s.space = h.spaces[0]
		s.role = .Open
		s.phase = .Hello
	}
	stream_raw(s, transmute([]byte)pipe.ws_response(head.key))
	return true
}

@(private)
stream_session :: proc(s: ^Stream, initiator: bool) {
	credential := transmute([]byte)s.host.credential if initiator else nil
	s.session = zsp.session_open(&s.space.node, s.role, initiator, s.channel.peer, credential, relay = initiator)
	s.phase = .Open
}

@(private)
stream_forget_handshake :: proc(s: ^Stream) {
	if s.handshake != nil {
		crypto.zero_explicit(s.handshake, size_of(zsp.Handshake))
		free(s.handshake)
		s.handshake = nil
	}
}

@(private)
stream_message :: proc(s: ^Stream, payload: []byte) -> bool {
	switch s.phase {
	case .Request:
		return false
	case .Noise:
		if s.handshake != nil {
			s.channel = zsp.handshake_finish(s.handshake, payload, s.dialer.key) or_return
			stream_forget_handshake(s)
			stream_session(s, true)
			return true
		}
		second: [zsp.HANDSHAKE_2]byte
		second, s.channel = zsp.handshake_answer(s.host.secret, s.id, payload) or_return
		if s.space == nil {
			s.space = space_open(s.host, s.id)
			if s.space == nil {
				return false
			}
		}
		stream_put(s, .Binary, second[:])
		stream_session(s, false)
		return true
	case .Hello:
		flags := zsp.hello_flags(payload) or_return
		if flags.local {
			s.space = s.host.local
			if s.space == nil {
				return false
			}
		}
		stream_session(s, false)
		s.space.node.now = now_ms()
		return zsp.session_input(s.session, payload)
	case .Open:
		s.space.node.now = now_ms()
		if s.role == .Open {
			return zsp.session_input(s.session, payload)
		}
		plain := zsp.channel_open(&s.channel, payload) or_return
		return zsp.session_input(s.session, plain)
	}
	return false
}

@(private)
stream_raw :: proc(s: ^Stream, bytes: []byte) {
	if s.tls != nil {
		pipe.tls_write(s.tls, bytes, &s.out)
	} else {
		append(&s.out, ..bytes)
	}
}

@(private)
stream_put :: proc(s: ^Stream, op: pipe.Opcode, payload: []byte) {
	if s.tls == nil {
		pipe.ws_put(&s.out, op, payload, s.dialer != nil)
		return
	}
	w := make([dynamic]byte, 0, len(payload) + 14, context.temp_allocator)
	pipe.ws_put(&w, op, payload, s.dialer != nil)
	pipe.tls_write(s.tls, w[:], &s.out)
}

FLUSH_TURN :: OUT_HIGH / 2

@(private)
stream_flush :: proc(s: ^Stream) {
	if s.dead {
		stream_close(s)
		return
	}
	given := 0
	for s.send_op == nil {
		stream_answer(s)
		if given >= FLUSH_TURN {
			s.host.more = true
			return
		}
		stream_fill(s, true, FLUSH_TURN - given)
		if len(s.out) == s.sent {
			break
		}
		given += len(s.out) - s.sent
		if !stream_flush_bytes(s) {
			stream_close(s)
			return
		}
	}
	if s.closing && s.send_op == nil && len(s.out) == s.sent {
		if !s.linger {
			stream_close(s)
		} else if !s.half_shut {
			s.half_shut = true
			if net.shutdown(s.socket, .Send) != nil {
				stream_close(s)
			}
		}
	}
}

@(private)
stream_answer :: proc(s: ^Stream) {
	if len(s.out) != s.sent {
		return
	}
	if s.pong_owed {
		s.pong_owed = false
		stream_put(s, .Pong, s.pong)
		delete(s.pong)
		s.pong = nil
	}
	if s.text_owed {
		s.text_owed = false
		stream_put(s, .Text, transmute([]byte)string("pong"))
	}
}

@(private)
stream_push :: proc(s: ^Stream) {
	for !s.dead && s.send_op == nil {
		stream_fill(s, false)
		if len(s.out) == s.sent {
			return
		}
		if !stream_flush_bytes(s) {
			s.dead = true
		}
	}
}

@(private)
stream_fill :: proc(s: ^Stream, more: bool, upto := OUT_HIGH) {
	if s.session == nil || s.closing {
		return
	}
	for len(s.out) - s.sent < upto {
		out := zsp.session_output(s.session) if more else zsp.session_queued(s.session)
		if len(out) == 0 {
			break
		}
		n := min(len(out), MAX_PLAIN)
		if s.role == .Open {
			stream_put(s, .Binary, out[:n])
		} else if s.tls == nil {
			client := s.dialer != nil
			at := pipe.ws_begin(&s.out, .Binary, n + zsp.TAG, client)
			zsp.channel_seal(&s.channel, &s.out, out[:n])
			pipe.ws_end(&s.out, at, client)
		} else {
			sealed := make([dynamic]byte, 0, n + zsp.TAG, context.temp_allocator)
			zsp.channel_seal(&s.channel, &sealed, out[:n])
			stream_put(s, .Binary, sealed[:])
		}
		zsp.session_sent(s.session, n)
	}
	if more && s.session.closing && len(zsp.session_output(s.session)) == 0 {
		s.closing = true
		stream_detach(s)
		stream_bound(s)
	}
}

@(private)
stream_flush_bytes :: proc(s: ^Stream) -> bool {
	for s.sent < len(s.out) {
		n, err := net.send_tcp(s.socket, s.out[s.sent:])
		s.sent += n
		if err == .Would_Block {
			if s.send_op == nil {
				s.send_op = nbio.poll_poly(s.socket, .Send, s, proc(op: ^nbio.Operation, s: ^Stream) {
					s.send_op = nil
					when POLLS_MEET {
						if s.recv_op != nil {
							nbio.remove(s.recv_op)
							s.recv_op = nil
							stream_readable(s)
						}
					}
				})
			}
			return true
		}
		if err != nil {
			return false
		}
	}
	s.sent = 0
	clear(&s.out)
	if cap(s.out) > 4096 {
		shrink(&s.out)
	}
	return true
}

Dialer :: struct {
	host:     ^Host,
	space:    ^Space,
	key:      zsp.Key32,
	source:   string,
	url:      pipe.Url,
	stream:   ^Stream,
	failures: int,
	admitted: bool,
	due:      time.Tick,
	state:    enum {
		Waiting,
		Resolving,
		Dialling,
		Up,
	},
	pinned:   bool,
	dropped:  bool,

	thread:   ^thread.Thread,
	endpoint: net.Endpoint,
	found:    bool,
	answered: bool,
	loop:     ^nbio.Event_Loop,
	dialling: ^nbio.Operation,
}

@(private)
dialers_refresh :: proc(h: ^Host) {
	if h.relay {
		return
	}
	for s in h.spaces {
		for r in s.node.roster.relays {
			dial(h, s, r.key, r.url, false)
		}
	}
	for d in h.dialers {
		d.dropped = !d.pinned
		for r in d.space.node.roster.relays {
			if d.key == r.key && d.source == r.url {
				d.dropped = false
			}
		}
	}
}

dial :: proc(h: ^Host, s: ^Space, key: zsp.Key32, url: string, pinned := true) -> bool {
	if s.node.local {
		report(.Error, "the device's local space is never dialled: it never leaves the device")
		return false
	}
	for d in h.dialers {
		if d.space == s && d.key == key && d.source == url {
			d.pinned ||= pinned
			return true
		}
	}
	source := strings.clone(url)
	parsed, ok := pipe.url_parse(source)
	if !ok {
		report(.Warning, "a relay's address makes no sense")
		delete(source)
		return false
	}
	d := new(Dialer)
	d.host, d.space, d.key, d.source, d.url, d.pinned = h, s, key, source, parsed, pinned
	d.due = tick_now()
	append(&h.dialers, d)
	return true
}

@(private)
dialer_free :: proc(d: ^Dialer) {
	if d.dialling != nil {
		nbio.remove(d.dialling)
	}
	if d.thread != nil {
		thread.join(d.thread)
		thread.destroy(d.thread)
	}
	delete(d.source)
	free(d)
}

@(private)
dialer_deadline :: proc(d: ^Dialer) -> (t: time.Tick, ok: bool) {
	switch d.state {
	case .Waiting:
		return d.due, !d.dropped && !dialer_twin(d)
	case .Up:
		wait := PONG_WAIT if d.stream.pinged else PING_IDLE
		return time.tick_add(d.stream.quiet_at, wait), true
	case .Resolving:
		return time.tick_add(tick_now(), RESOLVE_LOOK), true
	case .Dialling:
	}
	return
}

RESOLVE_LOOK :: 25 * time.Millisecond

@(private)
dialers_run :: proc(h: ^Host, now: time.Tick) {
	for d in h.dialers {
		switch d.state {
		case .Waiting:
			if !d.dropped && time.tick_diff(d.due, now) >= 0 && !dialer_twin(d) {
				dialer_resolve(d)
			}
		case .Resolving:
			if sync.atomic_load(&d.answered) {
				thread.join(d.thread)
				thread.destroy(d.thread)
				d.thread = nil
				dialer_resolved(d)
			}
		case .Up:
			if d.stream.session != nil && d.stream.session.ready && !d.admitted {
				d.admitted = true
				report(.Debug, "admitted by the relay at ", d.source)
			}
			if d.dropped {
				d.stream.dead = true
				continue
			}
			quiet := time.tick_diff(d.stream.quiet_at, now)
			if d.stream.pinged && quiet >= PONG_WAIT {
				d.stream.dead = true
				continue
			}
			if d.admitted {
				for x in h.dialers {
					if x != d && x.space == d.space && x.key == d.key && dialer_alive(x, now) && dialer_preferred(x, d) {
						d.stream.dead = true
						break
					}
				}
				if d.stream.dead {
					continue
				}
			}
			if !d.stream.pinged && quiet >= PING_IDLE && d.admitted && !d.stream.closing {
				d.stream.pinged = true
				d.stream.quiet_at = now
				stream_put(d.stream, .Ping, nil)
			}
		case .Dialling:
		}
	}
}

@(private)
dialer_twin :: proc(d: ^Dialer) -> bool {
	now := tick_now()
	for x in d.host.dialers {
		if x != d && x.space == d.space && x.key == d.key && dialer_alive(x, now) {
			return true
		}
	}
	return false
}

@(private)
dialer_alive :: proc(x: ^Dialer, now: time.Tick) -> bool {
	if x.dropped || x.state != .Up || !x.admitted || x.stream.dead || x.stream.closing {
		return false
	}
	if x.stream.session == nil || !x.stream.session.ready || x.stream.session.closing {
		return false
	}
	return !x.stream.pinged || time.tick_diff(x.stream.quiet_at, now) < PONG_WAIT
}

@(private)
dialer_preferred :: proc(a, b: ^Dialer) -> bool {
	if a.pinned != b.pinned {
		return a.pinned
	}
	for x in a.host.dialers {
		if x == a || x == b {
			return x == a
		}
	}
	return false
}

@(private)
dialer_resolve :: proc(d: ^Dialer) {
	if a := net.parse_address(d.url.name); a != nil {
		d.endpoint, d.found = {a, d.url.port}, true
		dialer_resolved(d)
		return
	}
	d.state = .Resolving
	d.answered = false
	d.loop = nbio.current_thread_event_loop()
	d.thread = thread.create_and_start_with_poly_data(d, proc(d: ^Dialer) {
		ep, err := net.resolve_ip4(d.url.name)
		if err != nil {
			ep, err = net.resolve_ip6(d.url.name)
		}
		d.endpoint = {ep.address, d.url.port}
		d.found = err == nil
		sync.atomic_store(&d.answered, true)
		nbio.wake_up(d.loop)
	})
}

@(private)
dialer_resolved :: proc(d: ^Dialer) {
	if !d.found {
		report(.Debug, "cannot find the relay at ", d.source)
		dialer_failed(d)
		return
	}
	d.state = .Dialling
	d.dialling = nbio.dial_poly(d.endpoint, d, proc(op: ^nbio.Operation, d: ^Dialer) {
		d.dialling = nil
		if op.dial.err != nil {
			if debugging() {
				report(.Debug, "cannot reach the relay at ", d.source, ": ", fmt.tprint(op.dial.err))
			}
			dialer_failed(d)
			return
		}
		report(.Debug, "connected to the relay at ", d.source)
		d.admitted = false
		s := stream_new(d.host, op.dial.socket)
		s.dialer = d
		d.stream = s
		d.state = .Up
		if d.url.secure {
			s.tls = new(pipe.Tls)
			pipe.tls_start(s.tls, d.url.name if net.parse_address(d.url.name) == nil else "", &s.out)
		} else {
			stream_request(s)
		}
	}, timeout = 15 * time.Second)
}

@(private)
dialer_failed :: proc(d: ^Dialer, waited := false) {
	wait := 200 * time.Millisecond << uint(min(d.failures, 8))
	if waited {
		wait = WAITED_REDIAL
	} else {
		d.failures += 1
	}
	wait += wait * time.Duration(tick_now()._nsec % 64) / 128
	d.state = .Waiting
	d.due = time.tick_add(tick_now(), wait)
	if debugging() {
		report(.Debug, "the relay at ", d.source, " again in ", fmt.tprint(wait))
	}
}

@(private)
dialer_lost :: proc(d: ^Dialer, fault: zsp.Fault, waited := false, ready := false) {
	report(.Debug, "no longer connected to the relay at ", d.source)
	d.stream = nil
	admitted := d.admitted || ready
	if admitted && fault == .None {
		d.failures = 0
	}
	dialer_failed(d, waited && !admitted && fault == .None)
}
