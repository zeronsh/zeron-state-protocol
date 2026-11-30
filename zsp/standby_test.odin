#+build !js
package zsp

import "core:testing"

// A device's session with a relay, standing by, that has heard the relay's hello and nothing else: and the relay's
// session, which has heard nothing of it.
@(private = "file")
standing :: proc(t: ^testing.T, s: ^Sim) -> (b_to_relay, relay_to_b: ^Session) {
	sim_init(t, s, full = 1, partial = 1, relays = 1, ring = 64)
	b, relay := s.nodes[1], s.nodes[2]
	b_to_relay = session_open(&b.node, .Peer, true, x25519_public(relay.secret), relay = relay.relay)
	b_to_relay.standby = true
	relay_to_b = session_open(&relay.node, .Peer, false, x25519_public(b.secret))
	hello := session_output(relay_to_b)
	copied := make([]byte, len(hello))
	defer delete(copied)
	copy(copied, hello)
	session_sent(relay_to_b, len(hello))
	testing.expect(t, session_input(b_to_relay, copied), "the relay's hello was not taken")
	testing.expect(t, b_to_relay.greeted && !b_to_relay.ready && !b_to_relay.admitted, "standing by, not as it should be after the relay's hello")
	return
}

@(private = "file")
standby_close :: proc(s: ^Sim, sessions: ..^Session) {
	for x in sessions {
		session_close(x)
	}
	sim_destroy(s)
}

// What a session standing by is sent after the hello, before it is let in, is held to what any frame is held to, before
// anything is made of it: a length past any frame's, or one that is no varint, or none, or one that wraps an int round
// to less than none, on a 64-bit target or a 32-bit one, fails it as malformed, rather than reading past its input, or
// waiting for ever, or taking it for being let in. So does a hello again, which nothing says twice.
@(test)
review_standby_holds_what_it_hears_to_frames :: proc(t: ^testing.T) {
	cases := [][]byte {
		{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01}, // 2^63: less than none, as an int of 64 bits
		{0x80, 0x80, 0x80, 0x80, 0x08}, // 2^31: less than none, as an int of 32 bits
		{0x80, 0x80, 0x80, 0x80, 0x10}, // 2^32: none, as one of 32 bits
		{0x81, 0x80, 0x80, 0x02}, // MAX_FRAME + 1
		{0x00}, // a frame of nothing
		{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80}, // no varint
		{0x01, u8(Message.Hello)}, // a hello again
	}
	for bytes, i in cases {
		s: Sim
		b_to_relay, relay_to_b := standing(t, &s)
		session_input(b_to_relay, bytes)
		testing.expectf(t, b_to_relay.fault == .Malformed, "case %d: standing by, %v was taken with %v", i, bytes, b_to_relay.fault)
		testing.expectf(t, !b_to_relay.admitted, "case %d: standing by, %v was taken for being let in", i, bytes)
		standby_close(&s, b_to_relay, relay_to_b)
	}
}

// A frame that has yet to come whole, to a session standing by, is waited for as any is: it is not taken for being let in,
// nor held as what a stalled read holds, of which a session may hold more.
@(test)
review_standby_waits_for_whole_frames :: proc(t: ^testing.T) {
	s: Sim
	b_to_relay, relay_to_b := standing(t, &s)
	defer standby_close(&s, b_to_relay, relay_to_b)
	testing.expect(t, session_input(b_to_relay, {0x05, u8(Message.Presence), 1}), "a frame cut short failed it")
	testing.expect(t, !b_to_relay.admitted && !b_to_relay.stalled, "a frame cut short taken for being let in, or held as stalled")
	testing.expect(t, session_input(b_to_relay, {2, 3, 4}), "the rest of the frame failed it")
	testing.expect(t, b_to_relay.admitted && !b_to_relay.ready, "a whole frame after the hello was not taken for being let in, or it was read")
}

// A roster as big as any is said whole, and whatever comes after it, to a session standing by, in pieces as a WebSocket's
// messages are: it is let in, and holds all of it to be read once promoted, as a stalled read holds what waits.
@(test)
review_standby_holds_a_whole_roster_and_more :: proc(t: ^testing.T) {
	s: Sim
	b_to_relay, relay_to_b := standing(t, &s)
	defer standby_close(&s, b_to_relay, relay_to_b)
	said := make([dynamic]byte)
	defer delete(said)
	frame :: proc(out: ^[dynamic]byte, kind: Message, size: int) {
		n := u64(1 + size)
		for n >= 0x80 {
			append(out, byte(n) | 0x80)
			n >>= 7
		}
		append(out, byte(n), u8(kind))
		for _ in 0 ..< size {
			append(out, 0)
		}
	}
	frame(&said, .Roster, MAX_ROSTER)
	frame(&said, .Presence, 100)
	for at := 0; at < len(said); at += 60 << 10 {
		testing.expectf(t, session_input(b_to_relay, said[at:min(at + 60 << 10, len(said))]), "standing by, a piece at %d failed it: %v", at, b_to_relay.fault)
	}
	testing.expectf(t, b_to_relay.admitted && b_to_relay.fault == .None && !b_to_relay.ready, "standing by, a whole roster and more: admitted %v, fault %v", b_to_relay.admitted, b_to_relay.fault)
}

// Any session is said to be let in by the first whole frame after the other end's hello that is neither a hello nor an
// error, not by being ready: a dialler that holds the roster is ready once the relay's hello comes, before it is judged.
@(test)
review_admitted_only_once_more_than_a_hello_comes :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 64)
	defer sim_destroy(&s)
	b, relay := s.nodes[1], s.nodes[2]
	b_to_relay := session_open(&b.node, .Peer, true, x25519_public(relay.secret), relay = relay.relay)
	relay_to_b := session_open(&relay.node, .Peer, false, x25519_public(b.secret))
	defer session_close(b_to_relay)
	defer session_close(relay_to_b)
	hello := session_output(relay_to_b)
	copied := make([]byte, len(hello))
	defer delete(copied)
	copy(copied, hello)
	session_sent(relay_to_b, len(hello))
	testing.expect(t, session_input(b_to_relay, copied))
	testing.expect(t, b_to_relay.ready, "b, which holds the roster, is not ready on the relay's hello")
	testing.expect(t, !b_to_relay.admitted, "b taken for let in by the relay's hello alone")
	testing.expect(t, session_input(b_to_relay, {0x01, u8(Message.Presence)}))
	testing.expect(t, b_to_relay.admitted, "b not taken for let in by what came after the relay's hello")
}
