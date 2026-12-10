#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private)
Marked_Sim :: struct {
	s:          Sim,
	to_a, to_b: ^Session,
	from_b:     ^Session,
}

@(private)
marked_sim :: proc(t: ^testing.T, m: ^Marked_Sim) {
	sim_init(t, &m.s, full = 2, partial = 0, relays = 1, ring = 64)
	m.s.nodes[2].node.marks_needed = true
	sim_link(&m.s, 0, 2)
	sim_link(&m.s, 1, 2)
	sim_settle(&m.s)
	a, b, relay := m.s.nodes[0], m.s.nodes[1], m.s.nodes[2]
	for x in relay.node.sessions {
		if x.peer == a.keys.device {
			m.to_a = x
		} else if x.peer == b.keys.device {
			m.to_b = x
		}
	}
	for l in m.s.links {
		if l.b == m.to_b {
			m.from_b = l.a
		}
	}
}

@(private)
marked_signal :: proc(m: ^Marked_Sim, size: int) {
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Signal)
	append(&w, ..m.s.nodes[1].keys.device[:])
	write_u8(&w, u8(Post.Plain))
	append(&w, ..make([]byte, size, context.temp_allocator))
	frame_end(&w, at)
	_ = session_input(m.to_a, w[:])
	if out := session_output(m.to_a); len(out) > 0 {
		session_sent(m.to_a, len(out))
	}
}

@(private)
marked_hand :: proc(s: ^Session, into: ^[dynamic]byte) {
	for {
		out := session_output(s)
		n := min(len(out), session_handable(s), 60 << 10)
		if n <= 0 {
			return
		}
		append(into, ..out[:n])
		session_sent(s, n)
	}
}

@(test)
a_relay_hands_no_more_than_marks_allow :: proc(t: ^testing.T) {
	state := seeded(118)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	testing.expect(t, m.to_a != nil && m.to_b != nil && m.from_b != nil && m.to_b.ready && m.to_b.marks.on)
	withheld := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 400 {
		marked_signal(&m, 8 << 10)
		marked_hand(m.to_b, &withheld)
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Took)
		write_varint(&w, 1 << 40)
		frame_end(&w, at)
		testing.expect(t, session_input(m.to_b, w[:]))
	}
	testing.expectf(t, len(withheld) > 2 * MARK_EVERY && session_handed(m.to_b) <= HAND_MOST, "%d handed and not marked as come, of %d", session_handed(m.to_b), len(withheld))
	testing.expectf(t, len(withheld) <= HAND_MOST + 64 << 10, "%d handed in all to a device that read nothing", len(withheld))
	testing.expectf(t, session_backlog(m.to_b) <= LINK_QUEUE + MARK_EVERY, "%d waits for it", session_backlog(m.to_b))
	testing.expectf(t, window_in_flight(m.to_b) >= u64(len(m.to_b.out) - m.to_b.sent), "a Took of more than came said %d came that was never handed on", window_made(m.to_b) - window_in_flight(m.to_b))
	testing.expect(t, session_input(m.from_b, withheld[:]))
	echo := session_output(m.from_b)
	testing.expect(t, session_input(m.to_b, echo))
	session_sent(m.from_b, len(echo))
	testing.expectf(t, session_handed(m.to_b) < MARK_EVERY + 32 << 10 && session_handable(m.to_b) > 0, "%d still handed once what came was said", session_handed(m.to_b))
}

@(test)
a_relay_denies_who_does_not_echo_marks :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay, a := m.s.nodes[2], m.s.nodes[0]
	for flags in ([?]u8{16, 16 | 64}) {
		x := session_open(&relay.node, .Peer, false, a.keys.device)
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Hello)
		write_u8(&w, VERSION)
		write_u8(&w, flags)
		append(&w, ..relay.node.space[:])
		write_varint(&w, a.node.roster.serial)
		write_bytes(&w, nil)
		frame_end(&w, at)
		_ = session_input(x, w[:])
		testing.expectf(t, (x.fault == .Denied) == (flags & 64 == 0), "a Hello with flags %d: fault %v", flags, x.fault)
		session_close(x)
	}
}

@(test)
a_relay_keeps_a_few_sessions_of_a_device :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay, a := m.s.nodes[2], m.s.nodes[0]
	opened: [dynamic]^Session
	defer delete(opened)
	for _ in 0 ..< 2 * PEER_SESSIONS_MOST {
		x := session_open(&relay.node, .Peer, false, a.keys.device)
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Hello)
		write_u8(&w, VERSION)
		write_u8(&w, 16 | 64)
		append(&w, ..relay.node.space[:])
		write_varint(&w, a.node.roster.serial)
		write_bytes(&w, nil)
		frame_end(&w, at)
		_ = session_input(x, w[:])
		append(&opened, x)
	}
	open := 0
	for x in relay.node.sessions {
		if x.peer == a.keys.device && !x.closing {
			open += 1
		}
	}
	testing.expectf(t, open == PEER_SESSIONS_MOST, "%d sessions of one device open at once", open)
	testing.expect(t, !opened[len(opened) - 1].closing && m.to_a.closing, "the newest stays, the oldest goes")
	for x in opened {
		session_close(x)
	}
}

@(test)
presence_waits_as_one_for_a_device_held :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	withheld := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 200 {
		marked_signal(&m, 8 << 10)
	}
	marked_hand(m.to_b, &withheld)
	before := session_backlog(m.to_b)
	for _ in 0 ..< 10_000 {
		presence_send(relay)
	}
	testing.expectf(t, session_backlog(m.to_b) <= before + OUT_LIVE + 64 && m.to_b.presence_due, "presence grew what waits from %d to %d", before, session_backlog(m.to_b))
	testing.expect(t, session_input(m.from_b, withheld[:]))
	for _ in 0 ..< 64 {
		echo := session_output(m.from_b)
		_ = session_input(m.to_b, echo)
		session_sent(m.from_b, len(echo))
		clear(&withheld)
		marked_hand(m.to_b, &withheld)
		_ = session_input(m.from_b, withheld[:])
	}
	testing.expect(t, !m.to_b.presence_due, "presence was told once the device read")
}
