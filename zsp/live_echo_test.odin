#+build !js
package zsp

import "core:testing"

@(private = "file")
LIST :: List{1 << 32 | 5, 5}

// A live frame from a client, of piece 7 in the row's first data slot.
@(private = "file")
type :: proc(ui: ^Session, row: Id, offset: u64, body: string, piece: u64 = 7) {
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Live)
	write_pair(&f, row)
	write_u8(&f, u8(DATA))
	write_u64(&f, piece)
	write_varint(&f, offset)
	write_stamp(&f, {})
	append(&f, ..transmute([]byte)body)
	frame_end(&f, at)
	session_input(ui, f[:])
}

// Live text a device is sent by a relay it reaches two ways at once goes back up neither: a device passes on to peers
// only what its own clients type. (A relay may send a device's own live text back to its other session, as one twin of
// a key may be another: SPEC §13.)
@(test)
review_live_text_goes_not_back_up :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, b, c, relay := s.nodes[0], s.nodes[1], s.nodes[2], s.nodes[3]
	sim_link(&s, 0, 3)
	sim_link(&s, 1, 3)
	sim_link(&s, 2, 3)
	sim_settle(&s)
	again := Sim_Link {
		session_open(&b.node, .Peer, true, x25519_public(relay.secret), relay = relay.relay),
		session_open(&relay.node, .Peer, false, x25519_public(b.secret)),
		1,
		3,
		nil,
	}
	append(&s.links, again)
	sim_settle(&s)
	// A row, and readers of what is typed in it at b and at c, so that the relay asks for it of everyone.
	place: [24]byte
	put_u64(place[:], LIST[0])
	put_u64(place[8:], LIST[1])
	put_u64(place[16:], 1)
	row := node_id(&a.node, 1)
	node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), place[:]}})
	sim_settle(&s)
	wa, rb, rc := sim_client(&s, a), sim_client(&s, b), sim_client(&s, c)
	defer session_close(wa)
	defer session_close(rb)
	defer session_close(rc)
	sim_watch(rb, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
	sim_watch(rc, 1, list_lo(LIST), list_hi(LIST), 50, {data = true, live = true, known = true})
	sim_settle(&s)
	// Moves what each says to the other, counting the live frames b says to the relay, until nothing more is said.
	pump :: proc(s: ^Sim, b: ^Sim_Node, ups: ^int) {
		for moved := true; moved; {
			moved = false
			for l in s.links {
				for way in 0 ..< 2 {
					from, to := l.a, l.b
					if way == 1 {
						from, to = l.b, l.a
					}
					out := session_output(from)
					if len(out) == 0 {
						continue
					}
					if from.node == &b.node {
						r := Reader{buf = out}
						for r.pos < len(out) {
							frame := read_bytes(&r)
							if len(frame) > 0 && Message(frame[0]) == .Live {
								ups^ += 1
							}
						}
					}
					copied := make([]byte, len(out))
					copy(copied, out)
					session_sent(from, len(out))
					session_input(to, copied)
					delete(copied)
					moved = true
				}
			}
		}
	}
	ups := 0
	type(wa, row, 0, "typed at a")
	pump(&s, b, &ups)
	type(wa, row, 10, ", and more")
	pump(&s, b, &ups)
	testing.expectf(t, ups == 0, "b sent the relay back %d live frames of what it was sent", ups)
	got := 0
	for x in c.node.typing {
		got = max(got, len(x.ops))
	}
	testing.expect(t, got > 0, "c was sent nothing of what was typed")
}
