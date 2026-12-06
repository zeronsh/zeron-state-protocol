package host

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

// A session over a WebSocket over TCP, with TLS beneath when dialled so and a Noise channel within
// when the session is a peer's. An idle stream owns no buffers.

OUT_HIGH :: 256 << 10
PING_IDLE :: 45 * time.Second // keeps middleboxes and edges from forgetting a quiet connection
PONG_WAIT :: 15 * time.Second
// From a connection's first byte to a session ready on it, at most: one that is not by then, its handshakes stalled or
// never begun, as anyone may leave one, is let go of, and with it whatever it held.
HANDSHAKE_WAIT :: 15 * time.Second

// How soon a relay is dialled again after a session that only waited there for a roster neither end had: see dialer_lost.
WAITED_REDIAL :: time.Second
MAX_PLAIN :: 60 << 10 // per Noise message

Stream :: struct {
	host:      ^Host,
	socket:    net.TCP_Socket,
	dialer:    ^Dialer, // if this end dialled
	tls:       ^pipe.Tls,
	phase:     enum {
		Request, // awaiting the peer's HTTP head
		Noise, // awaiting its handshake message
		Hello, // a local client's: awaiting its Hello, which says which space it is for
		Open,
	},
	handshake: ^zsp.Handshake,
	channel:   zsp.Channel,
	id:        zsp.Key32, // of the space asked for, which on a relay is opened only once the peer has proved a key
	space:     ^Space,
	session:   ^zsp.Session,
	role:      zsp.Role,
	in_buf:    [dynamic]byte,
	pieces:    [dynamic]byte, // of a message that comes in several frames
	fragmented: bool, // more of pieces is to come
	dead:      bool, // and is not waited for
	out:       [dynamic]byte,
	sent:      int,
	// Answers to the peer's pings, owed while what went before them waits for the socket: only the latest of each kind,
	// so that one that pings and does not read is owed one answer, not one for every ping.
	pong:      []byte, // owned
	pong_owed: bool,
	text_owed: bool,
	recv_op:   ^nbio.Operation,
	send_op:   ^nbio.Operation,
	quiet_at:  time.Tick, // last heard from
	due:       time.Tick, // to have a session ready by, until it has: see HANDSHAKE_WAIT
	pinged:    bool,
	closing:   bool,
	shut:      bool, // the other end said it closes, and was answered, or this end failed it: nothing more is heard
	failing:   time.Tick, // this end failed the WebSocket connection, and lets go of it by then at the latest: see stream_fail
	half_shut: bool, // and has said all it will, its Close last, and shut its half of the socket
	source:    net.Address, // whom it was accepted from, if it was: see stream_admit
	linger:    bool, // its Close is its own, failing the connection: once it has gone, the peer is waited for to hang up
}

// Of the streams accepted and not yet in a session (handshaking, as HANDSHAKE_WAIT times them), so many at most in all:
// beyond, one is let go of for the newest, first of an address that holds HANDSHAKING_FROM_ONE or more (see
// stream_admit), so that nobody keeps others out by opening connections and saying nothing on them, from one address
// or from many, and one that says what it should within moments is let in however many do not.
HANDSHAKING_MOST :: 256
HANDSHAKING_FROM_ONE :: 16
// How long accepting waits, when the system has no descriptor to give a connection, before it is tried again, unless a
// stream closes first: tried again at once, it would fail again at once, for ever, at full CPU.
ACCEPT_PAUSE :: 100 * time.Millisecond

// As those, but for a test.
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
	s.quiet_at = time.tick_now()
	s.due = time.tick_add(s.quiet_at, HANDSHAKE_WAIT)
	h.handshaking += 1
	stream_listen(s)
	return s
}

@(private)
stream_accepted :: proc(op: ^nbio.Operation, h: ^Host) {
	h.accepting = nil
	if op.accept.err == .Insufficient_Resources {
		// No descriptor to give it (EMFILE, ENFILE), or no buffer: said once until a connection is accepted again.
		if !h.accept_said {
			h.accept_said = true
			report(.Warning, "the system has no room for another connection: accepting none for now")
		}
		h.accept_paused = true
		h.accept_resume = time.tick_add(time.tick_now(), ACCEPT_PAUSE)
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

// Accepts again, if it waited for room: once ACCEPT_PAUSE is up, or at once, should a stream have closed meanwhile.
@(private)
accept_resume :: proc(h: ^Host, now: time.Tick, closed := false) {
	if !h.accept_paused || h.listener == {} || (!closed && time.tick_diff(now, h.accept_resume) > 0) {
		return
	}
	h.accept_paused = false
	h.accepting = nbio.accept_poly(h.listener, h, stream_accepted)
}

// A connection accepted, given a stream if there is room for one (see HANDSHAKING_MOST): else a handshaking one is let go
// of for it, the oldest of its own address if that holds more than HANDSHAKING_FROM_ONE, else the oldest of the address
// that holds the most if that does, else the oldest of all. The cap on one address is held only under that pressure:
// behind a TLS terminator, or any proxy, every client has its address, and may all reconnect at once. And of all streams,
// so many at most as leave descriptors for the spaces' own files (Host.streams_most): beyond, if there is no handshaking
// one to let go of, it is refused.
@(private)
stream_admit :: proc(h: ^Host, socket: net.TCP_Socket, source: net.Address) {
	all := 0
	oldest: ^Stream
	for x in h.streams {
		if x.dialer != nil || x.due == {} {
			continue // dialled, or in a session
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
			net.close(socket) // no room, and none to make
			return
		}
		stream_close(victim)
	}
	s := stream_new(h, socket)
	s.source = source
}

// Under pressure, the handshaking stream to let go of first: the oldest of `source`'s if it holds HANDSHAKING_FROM_ONE or
// more, else the oldest of the address that holds the most, if that holds as many; else none.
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

// Whether a stream still handshaking may go on: it has a session ready by now, and is no longer timed, or it has time.
@(private)
stream_due :: proc(s: ^Stream, now: time.Tick) -> bool {
	if s.session != nil && s.session.ready {
		s.due = {}
		s.host.handshaking -= 1
		return true
	}
	return time.tick_diff(now, s.due) > 0
}

// How long a stream whose WebSocket connection this end failed is kept, at most, for its Close to go and the peer to
// hang up: so that the Close reaches it, not a reset for what came after, and nobody holds the socket by never doing so.
FAIL_WAIT :: 2 * time.Second

// Streams kept at once for their failure's Close to go, at most; and how much may be queued before a Close for it to be
// waited for. Beyond either, a stream that fails is let go of at once, as one whose peer reads nothing would never take
// the Close anyway: so what failing streams hold is bounded in all, whoever opens one after another.
FAILING_MOST :: 256
FAIL_QUEUED_MOST :: 64 << 10

// Fails the WebSocket connection, as RFC 6455 has it (7.1.7): a Close with why, and nothing more said or heard. Once the
// Close has gone the stream shuts its half of the socket, and is let go of when the peer hangs up, or FAIL_WAIT on.
// Everything else it held is let go of now, not then: what it was putting together, and its TLS, its session, whose peers
// are told it has gone, and its dialer, which dials again as for any connection lost.
@(private)
stream_fail :: proc(s: ^Stream, code: u16) {
	s.shut = true
	if !s.closing {
		s.pong_owed, s.text_owed = false, false
		why := [2]byte{byte(code >> 8), byte(code)}
		stream_put(s, .Close, why[:]) // sealed, by TLS too, and masked if this end dialled: before either is let go of
		s.closing = true
		s.linger = true
	}
	delete(s.pieces)
	s.pieces = nil
	s.fragmented = false
	delete(s.pong)
	s.pong = nil
	free(s.handshake)
	s.handshake = nil
	if s.tls != nil {
		pipe.tls_destroy(s.tls) // all it is to say is sealed, and what comes now is not read
		free(s.tls)
		s.tls = nil
	}
	stream_detach(s)
	stream_bound(s) // its own Close, or last words said already: either way, not waited for for ever
}

// A stream that is closing, all it will say queued, is let go of once that has gone (and, after a Close of its own, once
// the peer hangs up), or FAIL_WAIT on, whichever is first; or at once, as one whose peer reads nothing would never take
// it anyway, beyond FAILING_MOST such streams or with more than FAIL_QUEUED_MOST queued. So no peer that stops reading
// holds a closing stream, its descriptor, what is queued for it and its session, for ever.
@(private)
stream_bound :: proc(s: ^Stream) {
	if s.failing != {} || s.dead {
		return
	}
	if s.host.failing >= FAILING_MOST || len(s.out) - s.sent > FAIL_QUEUED_MOST {
		s.dead = true // let go of at once
		return
	}
	s.failing = time.tick_add(time.tick_now(), FAIL_WAIT)
	s.host.failing += 1
}

// Lets go of a stream's session and its dialer, as when it closes: what the dialer is told is how the session ended.
@(private)
stream_detach :: proc(s: ^Stream) {
	fault := s.session.fault if s.session != nil else .None
	waited := s.session != nil && zsp.session_waited(s.session)
	ready := s.session != nil && s.session.ready // though the dialers have not run since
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

// Where two polls wait on one socket, Windows completes whichever was made first, whichever of them it was
// that had something to wait for, and leaves the other waiting. So there either is taken to speak for both.
POLLS_MEET :: ODIN_OS == .Windows

@(private)
stream_listen :: proc(s: ^Stream) {
	s.recv_op = nbio.poll_poly(s.socket, .Receive, s, proc(op: ^nbio.Operation, s: ^Stream) {
		s.recv_op = nil
		when POLLS_MEET {
			if s.send_op != nil {
				nbio.remove(s.send_op)
				s.send_op = nil // what is yet to be sent is tried again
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
	free(s.handshake)
	net.close(s.socket)
	accept_resume(h, time.tick_now(), closed = true) // a descriptor is free now
	delete(s.in_buf)
	delete(s.pieces)
	delete(s.out)
	delete(s.pong)
	free(s)
}

@(private)
stream_readable :: proc(s: ^Stream) {
	for _ in 0 ..< 16 { // then let others have a turn
		n, err := net.recv_tcp(s.socket, s.host.shared)
		if err == .Would_Block {
			break
		}
		if err != nil || n == 0 {
			stream_close(s)
			return
		}
		s.quiet_at = time.tick_now()
		s.pinged = false
		if s.shut {
			continue // its Close said, or being said: what comes now is only taken off the socket, until the peer hangs up
		}
		if !stream_input(s, s.host.shared[:n]) {
			if s.session != nil && s.session.closing {
				stream_flush(s) // says why, and closes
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
	if s.tls != nil {
		was := s.tls.state
		pipe.tls_input(s.tls, bytes, &s.in_buf, &s.out) or_return
		if was != .Open && s.tls.state == .Open {
			stream_request(s)
		}
		if s.tls.state == .Closed {
			return false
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
		// Before a session, nothing larger than a handshake's message is said; nor held, however long a frame says it
		// is. Asked of each frame, for the one that ends the handshake may come with the first of the session.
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
			// Nothing is said in text but this, by whoever cannot send a WebSocket's own ping: a browser.
			// And not within a message in several frames, which nothing may come between (RFC 6455 5.4).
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
				// Of pings not yet answered, only the latest need be (RFC 6455 5.5.3).
				delete(s.pong)
				s.pong = nil
				if len(payload) > 0 {
					s.pong = make([]byte, len(payload))
					copy(s.pong, payload)
				}
				s.pong_owed = true
			}
		case .Close:
			// Its reason, if it gives one, is UTF-8, or the connection is failed for it (RFC 6455 5.5.1, 8.1).
			if len(payload) > 2 && !utf8.valid_string(string(payload[2:])) {
				stream_fail(s, pipe.WS_NOT_UTF8)
				continue
			}
			// Answered, as RFC 6455 has it (5.5.1), with the code it gave if that may be said (pipe.ws_close_code), and let
			// go of once that has gone: so the other end sees it closed cleanly, at once, rather than as broken. Nothing is
			// said after it, nor heard.
			if !s.closing {
				s.pong_owed, s.text_owed = false, false
				stream_put(s, .Close, pipe.ws_close_code(payload))
				s.closing = true
			}
			s.shut = true
			used = len(s.in_buf)
			// Its session ends now, its peers told, not once the answer has gone, which a peer that reads nothing never
			// lets it; and it is let go of then, or FAIL_WAIT on.
			stream_detach(s)
			stream_bound(s)
			return true
		}
	}
}

// Sends the WebSocket request of a stream this end dialled.
@(private)
stream_request :: proc(s: ^Stream) {
	request := pipe.ws_request(s.dialer.url.host, s.dialer.url.path)
	stream_raw(s, transmute([]byte)request)
}

// The HTTP head has come: a response to our request, or a request of us.
@(private)
stream_greeted :: proc(s: ^Stream, head: ^pipe.Http) -> bool {
	h := s.host
	if d := s.dialer; d != nil {
		if !strings.contains(head.first, " 101 ") {
			report(.Warning, d.url.host, ": ", printable(head.first)) // the relay's words, not the log's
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
		path = path[:query] // whatever a proxy on the way wanted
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
		// A relay opens a space nobody is in only for a peer that has proved a key (stream_message), and one it does not
		// serve for nobody.
		if s.space == nil && (!h.relay || (h.serves != nil && !h.serves(h.data, s.id))) {
			return false
		}
		s.phase = .Noise
	} else {
		// A local client. Browsers announce where a page came from; no page has business here unless
		// the authenticator says so, and it is told nothing it could be fooled by.
		if head.origin != "" || len(h.spaces) == 0 || h.relay {
			return false
		}
		// The device's space, until its Hello says it is for the local one (stream_message).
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
stream_message :: proc(s: ^Stream, payload: []byte) -> bool {
	switch s.phase {
	case .Request:
		return false
	case .Noise:
		if s.handshake != nil {
			s.channel = zsp.handshake_finish(s.handshake, payload, s.dialer.key) or_return
			free(s.handshake)
			s.handshake = nil
			stream_session(s, true)
			return true
		}
		second: [zsp.HANDSHAKE_2]byte
		second, s.channel = zsp.handshake_answer(s.host.secret, s.id, payload) or_return
		if s.space == nil {
			s.space = space_open(s.host, s.id) // or found open, by another meanwhile
			if s.space == nil {
				return false
			}
		}
		stream_put(s, .Binary, second[:])
		stream_session(s, false)
		return true
	case .Hello:
		// A local client's first message, which begins with its Hello: for the device's local space, or its space. One
		// asking for a local space where there is none is refused, rather than given the other.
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
		// Now, not when the loop last looked: what it says is timed by it (see zsp's window).
		s.space.node.now = now_ms()
		if s.role == .Open {
			return zsp.session_input(s.session, payload)
		}
		plain := zsp.channel_open(&s.channel, payload) or_return
		return zsp.session_input(s.session, plain)
	}
	return false
}

// Queues bytes for the wire, through TLS when there is TLS.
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

// The most a stream is given to send in one turn: the rest waits for the next, which comes at once, so that one
// with much to say, to one that takes it as fast as it is said, does not keep every other waiting, nor what comes in.
FLUSH_TURN :: OUT_HIGH / 2

// Draws what the session has to say into the socket, for as long as the socket takes it, a turn's worth at most.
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
			s.host.more = true // another turn, at once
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
			// All said, the Close last: what the peer says now is not read, and closing with it unread would reset the
			// connection, and with it perhaps the Close, before the peer had it. So the peer is told there is no more,
			// and hangs up in its turn (stream_readable), or is let go of FAIL_WAIT on (host_settle).
			s.half_shut = true
			if net.shutdown(s.socket, .Send) != nil {
				stream_close(s)
			}
		}
	}
}

// What is owed the peer's pings, once all before it has gone.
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

// The same, now, in the midst of the session's own work or another's: so only what is queued already goes, nothing is
// closed, and what fails is found by the next flush, which closes it.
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

// Seals what the session has to say into what goes to the socket, so much of it at most; with `more`, what it has
// yet to make too.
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
		s.closing = true // all has been said, the reason last
		stream_detach(s) // and the session is done with: let go of now, as its last words wait to go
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

// ---------------------------------------------------------------- dialling relays

Dialer :: struct {
	host:     ^Host,
	space:    ^Space,
	key:      zsp.Key32,
	source:   string, // owned
	url:      pipe.Url,
	stream:   ^Stream,
	failures: int,
	admitted: bool, // the session on this connection is ready
	due:      time.Tick, // when to try again
	state:    enum {
		Waiting,
		Resolving,
		Dialling,
		Up,
	},
	pinned:   bool, // named by the embedder rather than the roster
	dropped:  bool, // no longer in the roster

	// Names are resolved on a thread of their own, for no system resolves them without blocking.
	thread:   ^thread.Thread,
	endpoint: net.Endpoint,
	found:    bool,
	answered: bool, // atomic
	loop:     ^nbio.Event_Loop,
	dialling: ^nbio.Operation,
}

// Brings the dialers level with what the rosters name.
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

// Keeps a session with a relay, whether or not the roster names it: how a new device reaches the
// first one it was told of. False, and nothing dialled, for a relay's address that makes no sense, and for the
// device's local space, which no relay is to hear of: a dial would say its id in its Hello before being denied.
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
	d.due = time.tick_now()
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
		return d.due, !d.dropped && !dialer_twin(d) // one waiting on its twin is woken by that one's going
	case .Up:
		wait := PONG_WAIT if d.stream.pinged else PING_IDLE
		return time.tick_add(d.stream.quiet_at, wait), true
	case .Resolving:
		// Its thread wakes the loop when the name is known, by nbio.wake_up, which on Windows wakes a loop only if it is
		// asleep already: so the loop looks again within a while, whatever it is told.
		return time.tick_add(time.tick_now(), RESOLVE_LOOK), true
	case .Dialling:
	}
	return
}

// How long a loop waits, at most, while a relay's name is being resolved, without looking whether it is.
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
			// Until it is admitted, HANDSHAKE_WAIT is what stands for this: and nothing may be said on it then.
			quiet := time.tick_diff(d.stream.quiet_at, now)
			if d.stream.pinged && quiet >= PONG_WAIT {
				d.stream.dead = true
				continue
			}
			if d.admitted {
				for x in h.dialers {
					if x != d && x.space == d.space && x.key == d.key && dialer_alive(x, now) && dialer_preferred(x, d) {
						d.stream.dead = true // the other way to it is kept
						break
					}
				}
				if d.stream.dead {
					continue
				}
			}
			if !d.stream.pinged && quiet >= PING_IDLE && d.admitted && !d.stream.closing { // nothing after a Close (5.5.1)
				d.stream.pinged = true
				d.stream.quiet_at = now
				stream_put(d.stream, .Ping, nil)
			}
		case .Dialling:
		}
	}
}

// Whether another way to the same relay is admitted: then this one is not tried. One relay is reached one way at a
// time: through two, all that came in by one would go back by the other.
@(private)
dialer_twin :: proc(d: ^Dialer) -> bool {
	now := time.tick_now()
	for x in d.host.dialers {
		if x != d && x.space == d.space && x.key == d.key && dialer_alive(x, now) {
			return true
		}
	}
	return false
}

// Whether a way to a relay is admitted, and still to be had: not dropped, nor dead, nor closing, nor unanswered for too
// long, though that is yet to be seen to in its turn.
@(private)
dialer_alive :: proc(x: ^Dialer, now: time.Tick) -> bool {
	if x.dropped || x.state != .Up || !x.admitted || x.stream.dead || x.stream.closing {
		return false
	}
	if x.stream.session == nil || !x.stream.session.ready || x.stream.session.closing {
		return false // ending, though its stream has yet to see to it
	}
	return !x.stream.pinged || time.tick_diff(x.stream.quiet_at, now) < PONG_WAIT
}

// Of two ways to one relay, both admitted, the one kept: one named by the embedder before one the roster names; else
// the first.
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
		// Said before waking the loop: a thread is not done until after its last word, and a loop that
		// looked too soon would sleep on it for ever.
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

// Tries again, soon at first and then ever less often.
@(private)
dialer_failed :: proc(d: ^Dialer, waited := false) {
	wait := 200 * time.Millisecond << uint(min(d.failures, 8))
	if waited {
		wait = WAITED_REDIAL
	} else {
		d.failures += 1
	}
	wait += wait * time.Duration(time.tick_now()._nsec % 64) / 128
	d.state = .Waiting
	d.due = time.tick_add(time.tick_now(), wait)
	if debugging() {
		report(.Debug, "the relay at ", d.source, " again in ", fmt.tprint(wait))
	}
}

// A session the relay was ready for and that ended of nothing but the connection going is no failure: dialled again
// soon. One that ended for a reason, the relay's or this end's, as a device the relay turns away has, is: the relay is
// asked again ever less often, not every quarter of a second for as long as it says no. And one that only waited for a
// roster neither end had, as long as the relay let it, is neither: dialled again in WAITED_REDIAL, so that the roster
// is heard of soon after it comes, whatever went before, and never in a storm, however soon a relay lets it go.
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
