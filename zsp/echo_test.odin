#+build !js
package zsp

import "core:testing"

// A device reaching one relay two ways at once, for a moment, as one whose relay is dialled again beside the session it
// has, or by two addresses: what comes to it by one goes back by neither, for the relay has it. (What it is sent goes
// back by nothing that is the same peer's: the echo is held to the peer, not to the session.)
@(test)
review_two_ways_to_one_relay_echo_nothing :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	sim_link(&s, 0, 2) // a to the relay
	sim_link(&s, 1, 2) // b to the relay
	sim_settle(&s)
	// And b to the relay again, beside the first.
	b, relay := s.nodes[1], s.nodes[2]
	again := Sim_Link {
		session_open(&b.node, .Peer, true, x25519_public(relay.secret), relay = relay.relay),
		session_open(&relay.node, .Peer, false, x25519_public(b.secret)),
		1,
		2,
		nil,
	}
	append(&s.links, again)
	sim_settle(&s)
	first, second := s.links[1].a, s.links[2].a
	testing.expect(t, first.ready && second.ready, "b's two sessions with the relay are not both ready")
	testing.expect(t, first.from == second.from && first.from != 0, "b's two sessions with one relay are tagged apart")
	before := [2]u64{first.seq_out, second.seq_out}
	for _ in 0 ..< 5 {
		sim_write(&s, s.nodes[0]) // a writes, and the relay hands it to b, by one way or both
	}
	sim_settle(&s)
	testing.expectf(t, first.seq_out == before[0] && second.seq_out == before[1], "b sent what came from the relay back up to it: %d and %d frames of cells", first.seq_out - before[0], second.seq_out - before[1])
	sim_check(&s)
}

// Two stores under one device key, as a directory copied, or a backup restored, run beside the one it was copied from,
// each reaching the relay: what one writes reaches the other through the relay at once, as anyone's would, rather than
// only at some later comparison. (SPEC §Stamps has twins write apart: they are two replicas, which nothing may withhold
// from each other for sharing a key.)
@(test)
review_twins_hear_each_other :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	b := s.nodes[1]
	twin := new(Sim_Node)
	twin.secret = b.secret
	keyring_init(&twin.keys, twin.secret)
	twin.full = true
	append(&s.nodes, twin)
	sim_boot(&s, twin)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_link(&s, 3, 2)
	sim_settle(&s)
	rows := len(s.rows)
	sim_write(&s, b)
	testing.expect(t, len(s.rows) > rows || len(s.rows) > 0, "b wrote nothing")
	sim_settle(&s)
	Look :: struct {
		row:   Id,
		there: bool,
	}
	look := Look{row = s.rows[len(s.rows) - 1]}
	store_since(&twin.node.store, 0, 1 << 30, &look, proc(data: rawptr, c: ^Cell) {
		l := (^Look)(data)
		l.there ||= c.row == l.row
	})
	testing.expect(t, look.there, "the twin never got what its twin wrote")
}
