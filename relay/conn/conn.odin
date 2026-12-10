package relay_conn

import "core:crypto"
import "../../zsp"

MAX_PLAIN :: 60 << 10
NOISE_MOST :: 65535

SAVED :: 0xf1

Conn :: struct {
	open:     bool,
	channel:  zsp.Channel,
	session:  ^zsp.Session,
	greeting: [zsp.HANDSHAKE_2]byte,
	greet:    bool,
	most_handed:  int,
	most_waiting: int,
	most_allowed: int,
}

most :: proc "contextless" (c: ^Conn) -> int {
	return NOISE_MOST if c.open else zsp.HANDSHAKE_1
}

ready :: proc "contextless" (c: ^Conn) -> bool {
	return c.session != nil && c.session.ready
}

received :: proc(c: ^Conn, node: ^zsp.Node, secret: zsp.Key32, bytes: []byte) -> bool {
	if len(bytes) > most(c) {
		return false
	}
	if !c.open {
		ok: bool
		c.greeting, c.channel, ok = zsp.handshake_answer(secret, node.space, bytes)
		if !ok {
			return false
		}
		c.open, c.greet = true, true
		c.session = zsp.session_open(node, .Peer, false, c.channel.peer)
		return true
	}
	plain := zsp.channel_open(&c.channel, bytes) or_return
	if !zsp.session_input(c.session, plain) {
		return false
	}
	if zsp.session_marks(c.session) {
		if worst := zsp.node_overdrawn(node, c.session); worst != nil {
			if worst == c.session {
				return false
			}
			zsp.session_shed(worst)
		}
	}
	return true
}

take :: proc(c: ^Conn, out: ^[dynamic]byte) -> int {
	clear(out)
	if c.greet {
		c.greet = false
		append(out, ..c.greeting[:])
		return len(out)
	}
	if c.session == nil {
		return 0
	}
	defer counted(c)
	counted(c)
	s := c.session
	if zsp.session_marks(s) {
		if zsp.session_waiting_beyond(s) || !zsp.session_tend(s) {
			return -1
		}
		if worst := zsp.node_overdrawn(s.node, s); worst != nil {
			if worst == s {
				return -1
			}
			zsp.session_shed(worst)
		}
	}
	if !zsp.session_allowed(s) {
		return -1 if s.closing else 0
	}
	plain := zsp.session_output(s)
	n := min(len(plain), MAX_PLAIN, zsp.session_handable(s))
	if n <= 0 {
		return -1 if s.closing else 0
	}
	zsp.channel_seal(&c.channel, out, plain[:n])
	zsp.session_sent(c.session, n)
	return len(out)
}

counted :: proc(c: ^Conn) {
	if c.session != nil {
		c.most_handed = max(c.most_handed, handed(c))
		c.most_waiting = max(c.most_waiting, waiting(c))
		c.most_allowed = max(c.most_allowed, allowance(c))
	}
}

due :: proc(c: ^Conn) -> u64 {
	return 0 if c.session == nil else zsp.session_due(c.session)
}

allowance :: proc(c: ^Conn) -> int {
	return 0 if c.session == nil else zsp.session_allowance(c.session)
}

handed :: proc(c: ^Conn) -> int {
	return 0 if c.session == nil else zsp.session_handed(c.session)
}

waiting :: proc(c: ^Conn) -> int {
	return 0 if c.session == nil else zsp.session_backlog(c.session)
}

closed :: proc(c: ^Conn) {
	if c.session != nil {
		zsp.session_close(c.session)
		c.session = nil
	}
}

save :: proc(c: ^Conn, out: ^[dynamic]byte) -> bool {
	clear(out)
	if !c.open || c.greet {
		return false
	}
	append(out, SAVED)
	append(out, ..c.channel.send[:])
	append(out, ..c.channel.recv[:])
	zsp.write_u64(out, c.channel.send_n)
	zsp.write_u64(out, c.channel.recv_n)
	return zsp.session_save(c.session, out)
}

load :: proc(c: ^Conn, node: ^zsp.Node, bytes: []byte) -> bool {
	r := zsp.Reader{buf = bytes}
	if zsp.read_u8(&r) != SAVED || r.bad {
		return false
	}
	c.open = true
	copy(c.channel.send[:], zsp.read_take(&r, 32))
	copy(c.channel.recv[:], zsp.read_take(&r, 32))
	c.channel.send_n = zsp.read_u64(&r)
	c.channel.recv_n = zsp.read_u64(&r)
	ok: bool
	c.session, ok = zsp.session_load(node, r.buf[r.pos:])
	if r.bad || !ok {
		crypto.zero_explicit(c, size_of(Conn))
		return false
	}
	c.channel.peer = c.session.peer
	return true
}
