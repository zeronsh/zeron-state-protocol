#+build !js
package zsp

import "core:testing"

@(private = "file")
error_frame :: proc(f: Fault) -> []byte {
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Error)
	write_u8(&w, u8(f))
	frame_end(&w, at)
	return w[:]
}

@(private = "file")
says_error :: proc(out: []byte) -> bool {
	r := Reader{buf = out}
	for r.pos < len(r.buf) && !r.bad {
		frame := read_bytes(&r)
		if !r.bad && len(frame) > 0 && Message(frame[0]) == .Error {
			return true
		}
	}
	return false
}

// The other end may end a session at any stage after its hello, saying why: one standing by, not yet ready, takes its
// reason as given, and says nothing back, rather than refusing it as said too early.
@(test)
error_heard_before_ready :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 64)
	defer sim_destroy(&s)
	b, relay := s.nodes[1], s.nodes[2]
	b_to_relay := session_open(&b.node, .Peer, true, x25519_public(relay.secret), relay = relay.relay)
	b_to_relay.standby = true
	relay_to_b := session_open(&relay.node, .Peer, false, x25519_public(b.secret))
	hello := session_output(relay_to_b)
	copied := make([]byte, len(hello), context.temp_allocator)
	copy(copied, hello)
	session_sent(relay_to_b, len(hello))
	testing.expect(t, session_input(b_to_relay, copied))
	testing.expect(t, b_to_relay.greeted && !b_to_relay.ready)
	sent := len(b_to_relay.out)
	_ = session_input(b_to_relay, error_frame(.Clock))
	testing.expectf(t, b_to_relay.fault == .Clock && b_to_relay.closing, "an error heard before ready was taken as %v", b_to_relay.fault)
	testing.expect(t, !says_error(b_to_relay.out[sent:]), "an error heard was answered with one")
}

// A ready session the other end ends is ready no more, at once: not taken for one that is by anything asked meanwhile.
@(test)
error_heard_when_ready_ends_ready :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b_from_a := s.links[0].b
	testing.expect(t, b_from_a.ready)
	sent := len(b_from_a.out)
	_ = session_input(b_from_a, error_frame(.Failed))
	testing.expectf(t, b_from_a.closing && !b_from_a.ready && b_from_a.fault == .Failed, "an error heard when ready left it closing %v, ready %v, %v", b_from_a.closing, b_from_a.ready, b_from_a.fault)
	testing.expect(t, !says_error(b_from_a.out[sent:]), "an error heard was answered with one")
}
