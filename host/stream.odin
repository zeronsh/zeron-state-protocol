package host

import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../pipe"
import "../third_party/nbio"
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
	held:      bool, // not listened to, for what the session has to say: see stream_behind
	turn:      Turn, // at sending: see streams_flush
}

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
	h.accepting = nbio.accept_poly(op.accept.socket, h, stream_accepted)
	if op.accept.err != nil {
		report(.Warning, "could not accept a connection")
		return
	}
	stream_new(h, op.accept.client)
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
		since := ticks_now()
		stream_readable(s)
		ticks_in(.Stream_In, since)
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
	fault := s.session.fault if s.session != nil else .None
	waited := s.session != nil && zsp.session_waited(s.session)
	ready := s.session != nil && s.session.ready // though the dialers have not run since
	if s.session != nil {
		session_end(s.session)
	}
	if s.due != {} {
		h.handshaking -= 1
	}
	if s.dialer != nil {
		dialer_lost(s.dialer, fault, waited, ready)
	}
	if s.tls != nil {
		pipe.tls_destroy(s.tls)
		free(s.tls)
	}
	free(s.handshake)
	net.close(s.socket)
	delete(s.in_buf)
	delete(s.pieces)
	delete(s.out)
	delete(s.pong)
	free(s)
}

@(private)
stream_readable :: proc(s: ^Stream) {
	for _ in 0 ..< 16 { // then let others have a turn
		if stream_behind(s) {
			s.held = true // and read again once it has caught up: see stream_flush
			return
		}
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
		// Before a session, nothing larger than a handshake's message is said; nor held, however long a frame says it
		// is. Asked of each frame, for the one that ends the handshake may come with the first of the session.
		most := pipe.MAX_MESSAGE if s.phase == .Open else pipe.CONTROL_MAX
		op, payload, n, fin, result := pipe.ws_take(s.in_buf[used:], most)
		switch result {
		case .More:
			return true
		case .Broken:
			return false
		case .Message:
		}
		used += n
		#partial switch op {
		case .Binary, .Continue:
			if (op == .Continue) != s.fragmented || len(s.pieces) + len(payload) > most {
				return false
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
			if !fin || s.fragmented || string(payload) != "ping" {
				return false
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
			return false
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
			report(.Warning, d.url.host, ": ", head.first)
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
		bytes := hex.decode(transmute([]byte)path[1:], context.temp_allocator) or_return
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
		s.space = h.spaces[0]
		s.role = .Open
		s.phase = .Open
	}
	stream_raw(s, transmute([]byte)pipe.ws_response(head.key))
	if s.role == .Open {
		stream_session(s, false)
	}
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
// And the most all streams together are given in one tick, whatever their number: a relay bringing many level at once
// gave each its turn in the same tick, seven of them 3.8 ms (each 0.5 ms, sealing and sending), and so many more
// longer still, with what came in meanwhile waiting in the kernel for all of it. Of those it leaves out, each has its
// turn before any other in the next, which comes at once: so none waits more ticks than there are others with as much to say.
FLUSH_TICK :: FLUSH_TURN

// Gives every stream a turn, as far as what one tick may send allows: see FLUSH_TICK.
@(private)
streams_flush :: proc(h: ^Host) {
	h.flushes += 1
	take_turns(&h.streams, h.flushes, FLUSH_TICK, FLUSH_TURN, proc(s: ^Stream, upto: int) -> (given: int, cut: bool) {
		if s.due != {} && !stream_due(s, time.tick_now()) {
			stream_close(s)
			return
		}
		return stream_flush(s, upto)
	})
}

// What each of those that take turns at sending, streams or links, keeps of them.
@(private)
Turn :: struct {
	tick:   u64, // the last it had one in
	waited: bool, // for one, as the tick before had nothing left to give it: it goes first in the next
}

// Gives each of `all` a turn at sending, of `turn` at most, while what one tick may send, `left`, lasts: those that waited
// for one in the tick before first, and then the rest. `give` gives one its turn, of `upto` at most, says how much it
// gave and whether it stopped there with more to say; and may let it go, saying it stopped only of one it kept. So one
// cut short by the tick, rather than by its own turn, goes first in the next: none waits more ticks for its turn than
// there are others with as much to say.
@(private)
take_turns :: proc(all: ^[dynamic]^$T, tick: u64, left: int, turn: int, give: proc(x: ^T, upto: int) -> (given: int, cut: bool)) {
	left := left
	for first in ([]bool{true, false}) {
		// From the last, as a turn may let its own go, and the last take its place.
		for i := len(all) - 1; i >= 0; i -= 1 {
			if i >= len(all) {
				continue // others were let go of with it
			}
			x := all[i]
			if x.turn.tick == tick || (first && !x.turn.waited) {
				continue // had its turn in this tick, or has it after those that waited for one
			}
			x.turn = {tick = tick}
			upto := min(turn, left)
			given, cut := give(x, upto)
			left -= min(given, left)
			if cut {
				x.turn.waited = upto < turn
			}
		}
	}
}

// Whether what the session has made for the peer, not yet sent, is more than a turn: then nothing more is read of what the
// peer says, which is what it makes more of, until the turns that come at once have taken it. Its answers to a peer
// that asks of it faster than the stream is given turns would otherwise only pile up, all held, ahead of what it may
// send: a relay bringing six level at once, each a turn in a tick, held 8 to 23 MiB of them, not 3 to 5. Not while the
// socket is full, the peer not taking what is sent: it may be waiting, as this end would be, for what it says to be
// read, and neither would ever go on.
@(private)
stream_behind :: proc(s: ^Stream) -> bool {
	return s.session != nil && s.send_op == nil && len(s.session.out) - s.session.sent > FLUSH_TURN
}

// What was not read for stream_behind, read again once it is not: listened for, as any stream is.
@(private)
stream_catch_up :: proc(s: ^Stream) {
	if s.held && !s.dead && !stream_behind(s) {
		s.held = false
		stream_listen(s)
	}
}

// Draws what the session has to say into the socket, for as long as the socket takes it, a turn's worth at most: as
// much as `upto`, and a frame over. Says how much it gave, and whether it stopped there with more to say (or more it
// may have), which has the loop give it another turn at once.
@(private)
stream_flush :: proc(s: ^Stream, upto := FLUSH_TURN) -> (given: int, cut: bool) {
	if s.dead {
		stream_close(s)
		return
	}
	for s.send_op == nil {
		stream_answer(s)
		if given >= upto {
			s.host.more = true // another turn, at once
			stream_catch_up(s)
			return given, true
		}
		stream_fill(s, true, upto - given)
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
		stream_close(s)
		return
	}
	stream_catch_up(s)
	return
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
// first one it was told of.
dial :: proc(h: ^Host, s: ^Space, key: zsp.Key32, url: string, pinned := true) {
	for d in h.dialers {
		if d.space == s && d.key == key && d.source == url {
			d.pinned ||= pinned
			return
		}
	}
	source := strings.clone(url)
	parsed, ok := pipe.url_parse(source)
	if !ok {
		report(.Warning, "a relay's address makes no sense")
		delete(source)
		return
	}
	d := new(Dialer)
	d.host, d.space, d.key, d.source, d.url, d.pinned = h, s, key, source, parsed, pinned
	d.due = time.tick_now()
	append(&h.dialers, d)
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
			if !d.stream.pinged && quiet >= PING_IDLE && d.admitted {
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
