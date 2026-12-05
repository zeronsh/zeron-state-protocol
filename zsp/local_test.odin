#+build !js
package zsp

import "core:slice"
import "core:testing"

// A node of a device's local space takes no session but a local client's: a peer of the space, whom its roster would
// otherwise let in, is denied, whichever end dialled; and so says the node's Hello, flag 32, to its clients.
@(test)
a_local_space_takes_no_peer :: proc(t: ^testing.T) {
	for dialler in 0 ..< 2 {
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
		defer sim_destroy(&s)
		s.nodes[1].node.local = true
		x, y := s.nodes[dialler], s.nodes[1 - dialler]
		a := session_open(&x.node, .Peer, true, x25519_public(y.secret))
		b := session_open(&y.node, .Peer, false, x25519_public(x.secret))
		for moved := true; moved; {
			moved = false
			for pair in ([2][2]^Session{{a, b}, {b, a}}) {
				if out := session_output(pair[0]); len(out) > 0 {
					bytes := slice.clone(out, context.temp_allocator)
					session_sent(pair[0], len(out))
					_ = session_input(pair[1], bytes)
					moved = true
				}
			}
		}
		local_end := b if dialler == 0 else a
		testing.expectf(t, !a.ready && !b.ready, "dialler %d: a peer's session with a local space was ready", dialler)
		testing.expectf(t, local_end.fault == .Denied, "dialler %d: the local end ended it %v", dialler, local_end.fault)
	}
}

// A local client is bound to the space it asks for in its Hello (flag 32) or to none: one asking for the local space of
// a node that is not one, and one not asking of a node that is, are denied; one asking of one that is, is told so.
@(test)
a_local_client_is_of_the_space_it_asked_for :: proc(t: ^testing.T) {
	hello :: proc(flags: Hello_Flags) -> []byte {
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Hello)
		append(&w, VERSION, u8(flags))
		zero: Key32
		append(&w, ..zero[:])
		write_varint(&w, 0)
		write_bytes(&w, transmute([]byte)string("let me in"))
		frame_end(&w, at)
		return w[:]
	}
	for local in ([]bool{false, true}) {
		for asks in ([]bool{false, true}) {
			s: Sim
			sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
			defer sim_destroy(&s)
			x := s.nodes[0]
			x.node.local = local
			ui := session_open(&x.node, .Open, false)
			said, read := hello_flags(session_output(ui))
			testing.expectf(t, read && said.local == local, "local %v: the node's Hello said local %v", local, said.local)
			message := hello({local = asks})
			flags, whole := hello_flags(message)
			testing.expect(t, whole && flags.local == asks)
			_ = session_input(ui, message)
			if asks == local {
				testing.expectf(t, ui.fault == .None && ui.greeted, "local %v, asked %v: %v", local, asks, ui.fault)
			} else {
				testing.expectf(t, ui.fault == .Denied, "local %v, asked %v: not denied but %v", local, asks, ui.fault)
			}
		}
	}
	// What does not begin with a whole Hello says nothing of which space.
	_, ok := hello_flags({3, byte(Message.Hello), VERSION})
	testing.expect(t, !ok)
	_, ok = hello_flags({2, byte(Message.Watch), 0})
	testing.expect(t, !ok)
}
