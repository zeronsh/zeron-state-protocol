#+build !js
package zsp

import "core:testing"

@(test)
review_two_ways_to_one_relay_echo_nothing :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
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
		sim_write(&s, s.nodes[0])
	}
	sim_settle(&s)
	testing.expectf(t, first.seq_out == before[0] && second.seq_out == before[1], "b sent what came from the relay back up to it: %d and %d frames of cells", first.seq_out - before[0], second.seq_out - before[1])
	sim_check(&s)
}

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

@(test)
review_two_relays_under_one_key_compare :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	other := new(Sim_Node)
	other.secret = s.nodes[3].secret
	keyring_init(&other.keys, other.secret)
	other.relay, other.full = true, true
	append(&s.nodes, other)
	sim_boot(&s, other)
	sim_link(&s, 0, 3)
	sim_link(&s, 0, 4)
	sim_link(&s, 1, 3)
	sim_link(&s, 2, 4)
	sim_settle(&s)
	sim_write(&s, s.nodes[1])
	sim_settle(&s)
	Look :: struct {
		row:   Id,
		there: bool,
	}
	had :: proc(x: ^Sim_Node, row: Id) -> bool {
		look := Look{row = row}
		store_since(&x.node.store, 0, 1 << 30, &look, proc(data: rawptr, c: ^Cell) {
			l := (^Look)(data)
			l.there ||= c.row == l.row
		})
		return look.there
	}
	row := s.rows[len(s.rows) - 1]
	testing.expect(t, had(s.nodes[0], row), "the device reaching both relays was not sent what was written")
	for l, i in s.links {
		if l.an == 0 && l.bn == 4 {
			sim_cut(&s, i)
			break
		}
	}
	sim_link(&s, 0, 4)
	sim_settle(&s)
	testing.expect(t, had(s.nodes[4], row), "the second relay never had what the first was written, though the device compared with it")
	testing.expect(t, had(s.nodes[2], row), "the reader at the second relay never had what was written at the first")
}
