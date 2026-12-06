package host

import "../zsp"

// A local client in this process: the frames of a local client's session, as a WebSocket carries them to a local client
// (stream.odin), handed over by calls on the loop's thread instead of a socket. It is held to the same rules as a WebSocket's:
// its first message is its whole Hello, which binds it, for good, to the device's local space or to its space, and which
// is refused if it is not a Hello, or asks for a local space there is none of; and its session is any local client's,
// opened, authenticated, granted and held to its grants by the same code, through the host's authenticator. Nothing it
// says is taken but as frames of that session, and nothing it is told but what that session says.
//
// What it says is taken on the loop's next turn, and what the session says is handed over once a turn, in order, all of
// it that turn has: one copy, from the session's output into the pipe's own buffer, which is kept from turn to turn.
// Everything is on the loop's thread: inproc_input and inproc_close are called there, as the callbacks are.

Inproc :: struct {
	host:    ^Host,
	space:   ^Space,
	session: ^zsp.Session,
	hello:   bool, // the first message, the Hello, is still in inbox, and no session is opened yet
	inbox:   [dynamic]byte, // what the client said, not yet taken
	taken:   [dynamic]byte, // what the session said this turn, as it is handed over
	data:    rawptr,
	// What the session says, in order: once a turn at most. Valid only within the call.
	said:    proc(data: rawptr, bytes: []byte),
	// Once, as the session ends, however it does: refused, failed, or ended by the host; `gone` if by the host's going,
	// in host_destroy, when there is no host to open another with. Nothing is said to it or heard from it after; the pipe
	// is let go of once this returns.
	ended:   proc(data: rawptr, gone: bool),
	closed:  bool, // by the client: told nothing more, and let go of next turn
	over:    bool, // ended: let go of next turn
}

// Opens a local client's pipe to the host, its first message being `hello`, which must begin with its whole Hello. Nil,
// with nothing opened, if it does not; if the Hello asks for the local space and there is none, or for the space and the
// host has none; or on a relay, which has no local clients. Otherwise its session is opened on the loop's next turn, and
// judged then, by its credential, as any local client's is: `ended` says if it is refused.
inproc_open :: proc(h: ^Host, hello: []byte, data: rawptr, said: proc(data: rawptr, bytes: []byte), ended: proc(data: rawptr, gone: bool)) -> ^Inproc {
	flags, whole := zsp.hello_flags(hello)
	if !whole || h.relay {
		return nil
	}
	space: ^Space
	if flags.local {
		// Opened, as a WebSocket's local client has it opened by space_open, should the host have opened no space yet: an
		// embedder that keeps only what is its own opens none.
		space = h.local if h.no_local else local_open(h)
	} else if len(h.spaces) > 0 {
		space = h.spaces[0]
	}
	if space == nil {
		return nil
	}
	p := new(Inproc)
	p.host, p.space, p.data, p.said, p.ended = h, space, data, said, ended
	p.hello = true
	append(&p.inbox, ..hello)
	append(&h.inprocs, p)
	return p
}

// What the client says: frames, in any fragmentation after the Hello. Taken on the loop's next turn, in order.
inproc_input :: proc(p: ^Inproc, bytes: []byte) {
	if !p.closed && !p.over {
		append(&p.inbox, ..bytes)
	}
}

// The client goes: its session ends, as a WebSocket's does when it is closed, and nothing more is said to it. `ended` is
// not called: whoever closes it knows.
inproc_close :: proc(p: ^Inproc) {
	p.closed = true
}

// What came to a pipe is taken. False once it is to be let go of.
@(private)
inproc_take :: proc(p: ^Inproc) -> bool {
	if p.closed || p.over {
		return false
	}
	if p.hello {
		// As stream_message's Hello: the session is the space's that the Hello was bound to as it was opened.
		p.hello = false
		p.session = zsp.session_open(&p.space.node, .Open, false)
	}
	if len(p.inbox) > 0 {
		p.space.node.now = now_ms()
		_ = zsp.session_input(p.session, p.inbox[:]) // false if it ends the session, which inproc_give says
		clear(&p.inbox)
		if cap(p.inbox) > 64 << 10 {
			shrink(&p.inbox)
		}
	}
	return true
}

// What a pipe's session says is handed over: a turn's worth, as a stream is given, and another turn at once if there is
// more.
@(private)
inproc_give :: proc(p: ^Inproc) {
	if p.closed || p.over || p.session == nil {
		return
	}
	s := p.session
	clear(&p.taken)
	for len(p.taken) < FLUSH_TURN {
		out := zsp.session_output(s)
		if len(out) == 0 {
			break
		}
		append(&p.taken, ..out)
		zsp.session_sent(s, len(out))
	}
	if len(p.taken) >= FLUSH_TURN {
		p.host.more = true
	}
	if len(p.taken) > 0 {
		p.said(p.data, p.taken[:])
	}
	if cap(p.taken) > 64 << 10 {
		shrink(&p.taken)
	}
	if s.closing && len(zsp.session_output(s)) == 0 {
		p.over = true // all said, the reason last: let go of at once, next turn
	}
}

// Lets go of a pipe, its session ended: `ended` is told, unless the client closed it.
@(private)
inproc_free :: proc(p: ^Inproc, gone := false) {
	h := p.host
	for x, i in h.inprocs {
		if x == p {
			ordered_remove(&h.inprocs, i)
			break
		}
	}
	if p.session != nil {
		session_end(p.session)
		p.session = nil
	}
	if !p.closed && p.ended != nil {
		p.ended(p.data, gone)
	}
	delete(p.inbox)
	delete(p.taken)
	free(p)
}

// What every pipe's client said is taken, in the order they were opened, before anything this turn goes out; each is let
// go of once it is over.
@(private)
inprocs_take :: proc(h: ^Host) {
	for i := 0; i < len(h.inprocs); {
		p := h.inprocs[i]
		if inproc_take(p) {
			i += 1
		} else {
			inproc_free(p) // takes it out of the list: the next is at i
		}
	}
}

// What every pipe's session has to say is handed over, once all of this turn is done that may give it any: so that what
// one client said that another is to be told, it is told this turn, whichever pipe was opened first. What each client
// says as it is told is taken next turn, at once (inprocs_due).
@(private)
inprocs_give :: proc(h: ^Host) {
	for i := 0; i < len(h.inprocs); i += 1 {
		inproc_give(h.inprocs[i]) // which lets go of none: a pipe closed as its client is told is let go of next turn
	}
}

// Whether a pipe has something to be done at once: what the client said since the loop last looked, a pipe to let go
// of, or what its session has to say.
@(private)
inprocs_due :: proc(h: ^Host) -> bool {
	for p in h.inprocs {
		if len(p.inbox) > 0 || p.closed || p.over || p.hello || (p.session != nil && len(zsp.session_output(p.session)) > 0) {
			return true
		}
	}
	return false
}
