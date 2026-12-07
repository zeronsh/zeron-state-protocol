/*
A device's connection to a relay, as every relay of this repository holds one: its handshake, then its channel and the
session on it, and what is sent on it, sealed a piece at a time. What carries the bytes is the relay's own: a Durable
Object's WebSocket (../wasm) or a Rivet actor's (../rivet). Every message on the connection is one Noise message (SPEC §7).
*/
package relay_conn

import "core:crypto"
import "../../zsp"

// What is sealed into one message at most: a session's output goes in pieces of this.
MAX_PLAIN :: 60 << 10
NOISE_MOST :: 65535 // the longest a Noise message may be: over WebSocket, a message is one (SPEC §7)

// What `save` gives begins with this. Anything else was kept by another relay than this one, and is not resumed: one that
// carried exposures began with how many, at most 16.
SAVED :: 0xf1

Conn :: struct {
	open:     bool, // the handshake is done
	channel:  zsp.Channel,
	session:  ^zsp.Session,
	greeting: [zsp.HANDSHAKE_2]byte,
	greet:    bool, // `greeting` is owed
}

// The longest the next message may be: the handshake's, until it is done, then a Noise message. A relay takes in nothing
// longer.
most :: proc "contextless" (c: ^Conn) -> int {
	return NOISE_MOST if c.open else zsp.HANDSHAKE_1
}

// Whether its session is ready: until it is, a relay lets go of it after a while.
ready :: proc "contextless" (c: ^Conn) -> bool {
	return c.session != nil && c.session.ready
}

// A message from the device. False means close it. Set the node's `now` first.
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
	return zsp.session_input(c.session, plain)
}

// The next message for the device, into `out`, cleared first: its size, zero for none, -1 to close.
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
	plain := zsp.session_output(c.session)
	if len(plain) == 0 {
		return -1 if c.session.closing else 0
	}
	n := min(len(plain), MAX_PLAIN)
	zsp.channel_seal(&c.channel, out, plain[:n])
	zsp.session_sent(c.session, n)
	return len(out)
}

// The connection is gone: its session ends.
closed :: proc(c: ^Conn) {
	if c.session != nil {
		zsp.session_close(c.session)
		c.session = nil
	}
}

// Everything needed to carry on with the connection elsewhere, as after sleep, into `out`, cleared first; false if
// nothing is.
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

// Revives a connection from what `save` gave, into `c`, which is wiped should it fail.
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
