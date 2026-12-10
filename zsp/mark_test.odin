#+build !js
package zsp

import "core:crypto"
import "core:math/rand"
import "core:testing"

@(private)
Marked_Sim :: struct {
	s:          Sim,
	to_a, to_b: ^Session,
	from_b:     ^Session,
}

@(private)
marked_sim :: proc(t: ^testing.T, m: ^Marked_Sim, lazy := Sim_Storage{}) {
	m.s.lazy = lazy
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

@(private)
marked_echo :: proc(s: ^Session, token: u64) -> bool {
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Mark)
	write_u64(&w, token)
	frame_end(&w, at)
	return session_input(s, w[:])
}

@(private)
marked_round :: proc(m: ^Marked_Sim, check: proc(m: ^Marked_Sim)) -> (busy: bool) {
	for l in m.s.links {
		busy |= sim_pass(&m.s, l.a, l.b)
		check(m)
		busy |= sim_pass(&m.s, l.b, l.a)
		check(m)
	}
	for x in m.s.nodes {
		if store_unsynced(&x.node.store) {
			node_sync(&x.node)
			busy = true
		}
	}
	return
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
	allowed := session_allowance(m.to_b)
	testing.expectf(t, allowed == HAND_LEAST && len(withheld) > 2 * MARK_EVERY && session_handed(m.to_b) <= allowed, "%d handed and not marked as come, of %d, %d allowed", session_handed(m.to_b), len(withheld), allowed)
	testing.expectf(t, len(withheld) <= allowed + MARK_EVERY, "%d handed in all to a device that read nothing", len(withheld))
	testing.expectf(t, session_backlog(m.to_b) <= LINK_QUEUE + 2 * MARK_EVERY, "%d waits for it", session_backlog(m.to_b))
	testing.expectf(t, window_in_flight(m.to_b) >= u64(len(m.to_b.out) - m.to_b.sent), "a Took of more than came said %d came that was never handed on", window_made(m.to_b) - window_in_flight(m.to_b))
	testing.expect(t, session_input(m.from_b, withheld[:]))
	echo := session_output(m.from_b)
	testing.expect(t, session_input(m.to_b, echo))
	session_sent(m.from_b, len(echo))
	testing.expectf(t, session_handed(m.to_b) < MARK_EVERY + PART_MOST && session_handable(m.to_b) > 0, "%d still handed once what came was said", session_handed(m.to_b))
}

@(test)
a_relay_believes_only_the_marks_it_made :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	withheld := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 64 {
		marked_signal(&m, 8 << 10)
		marked_hand(m.to_b, &withheld)
	}
	k := &m.to_b.marks
	testing.expectf(t, len(k.held) - k.head >= 3, "%d Marks handed", len(k.held) - k.head)
	before := k.confirmed
	forged: u64
	crypto.rand_bytes(([^]byte)(&forged)[:8])
	testing.expect(t, marked_echo(m.to_b, forged))
	testing.expectf(t, k.confirmed == before && session_handed(m.to_b) > 0, "a token the relay never made said %d came", k.confirmed - before)
	first, third := k.held[k.head], k.held[k.head + 2]
	testing.expect(t, marked_echo(m.to_b, third.token))
	testing.expectf(t, k.confirmed == third.at && (k.head == len(k.held) || k.held[k.head].at > third.at), "a later Mark echoed first: %d confirmed, %d meant", k.confirmed, third.at)
	testing.expect(t, marked_echo(m.to_b, first.token))
	testing.expect(t, marked_echo(m.to_b, third.token))
	testing.expectf(t, k.confirmed == third.at, "an older Mark, or one echoed again, moved what came to %d from %d", k.confirmed, third.at)
}

@(test)
long_frames_pass_a_relay_in_parts_within_its_allowance :: proc(t: ^testing.T) {
	state := seeded(119)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	a, b, relay := m.s.nodes[0], m.s.nodes[1], m.s.nodes[2]
	m.s.now += 1000
	for x in m.s.nodes {
		x.node.now = sim_now(&m.s, x)
	}
	d := draft_from(node_newest(&a.node), max(a.node.clock, a.node.now << 16) + 1 << 16)
	d.random = sim_random
	other: Keyring
	seed: Key32
	crypto.rand_bytes(seed[:])
	keyring_init(&other, seed)
	defer keyring_destroy(&other)
	draft_grant(&d, other.device, other.signer, draft_scope(&d), {.Read, .Write}).subject = make([]byte, MAX_ROSTER - 8192, context.temp_allocator)
	roster, signed := roster_sign(&a.keys, m.s.root, &d, context.temp_allocator)
	testing.expect(t, signed && len(roster) > MAX_ROSTER - 16384)
	testing.expect(t, node_adopt(&a.node, roster))
	sim_put_big(&m.s, a, 7, 1, MAX_OPEN)
	@(static) most_held, most_waiting: int
	most_held, most_waiting = 0, 0
	check :: proc(m: ^Marked_Sim) {
		for x in m.s.nodes[2].node.sessions {
			testing.expectf(m.s.t, session_handed(x) <= session_allowance(x), "%d handed beyond its allowance of %d", session_handed(x), session_allowance(x))
			most_waiting = max(most_waiting, session_backlog(x))
		}
		most_held = max(most_held, node_held(&m.s.nodes[2].node))
	}
	for round := 0; marked_round(&m, check); round += 1 {
		if round > 100_000 {
			testing.fail_now(t, "never settles")
		}
	}
	sim_check(&m.s)
	testing.expectf(t, b.node.roster.serial == a.node.roster.serial && len(b.node.roster.bytes) == len(roster), "the device has roster %d of %d bytes", b.node.roster.serial, len(b.node.roster.bytes))
	testing.expectf(t, len(relay.node.rosters_out) == 0 && len(m.to_b.part) == 0 && len(m.from_b.part) == 0, "a roster kept for handing on, or a frame half joined")
	testing.expectf(t, most_waiting <= MAX_CELL + 4 * PART_MOST, "%d waited at once for a device while a roster of %d bytes passed", most_waiting, len(roster))
	testing.expectf(t, most_held <= len(roster) + 2 * (MAX_CELL + 4 * PART_MOST), "the relay held %d bytes at once", most_held)
}

@(test)
an_allowance_grows_with_echoes_and_falls_without :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	withheld := make([dynamic]byte, context.temp_allocator)
	most := 0
	for _ in 0 ..< 200 {
		relay.now += 1
		for _ in 0 ..< 32 {
			marked_signal(&m, 8 << 10)
			marked_hand(m.to_b, &withheld)
		}
		testing.expect(t, session_input(m.from_b, withheld[:]))
		clear(&withheld)
		echo := session_output(m.from_b)
		session_sent(m.from_b, len(echo))
		relay.now += 1
		testing.expect(t, session_input(m.to_b, echo))
		most = max(most, session_allowance(m.to_b))
		testing.expect(t, session_handed(m.to_b) <= session_allowance(m.to_b))
	}
	testing.expectf(t, most >= 4 * HAND_LEAST && most <= HAND_MOST, "the allowance of a device that echoes at once grew to %d", most)
	for _ in 0 ..< 64 {
		marked_signal(&m, 8 << 10)
		marked_hand(m.to_b, &withheld)
	}
	was := session_allowance(m.to_b)
	relay.now += MARK_SLOW + 1
	testing.expect(t, session_tend(m.to_b))
	testing.expectf(t, session_allowance(m.to_b) == max(was / 2, HAND_LEAST), "an allowance of %d became %d once echoes stalled", was, session_allowance(m.to_b))
	testing.expect(t, session_due(m.to_b) != 0 && session_due(m.to_b) <= relay.now + MARK_STALL)
	relay.now += MARK_STALL
	testing.expect(t, !session_tend(m.to_b), "a device that echoed nothing for so long is kept")
}

@(test)
a_relays_window_times_a_round_trip_by_what_it_handed :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	TRIP :: 50
	relay.hand_most = 4 * HAND_LEAST
	relay.waiting_most = 64 << 20
	m.to_b.window.rtt = 0
	withheld := make([dynamic]byte, context.temp_allocator)
	late := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 40 {
		for _ in 0 ..< 64 {
			marked_signal(&m, 8 << 10)
		}
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Signal)
		append(&w, ..m.s.nodes[0].keys.device[:])
		write_u8(&w, u8(Post.Plain))
		append(&w, ..make([]byte, 4 << 10, context.temp_allocator))
		frame_end(&w, at)
		testing.expect(t, session_input(m.to_b, w[:]))
		if out := session_output(m.to_a); len(out) > 0 {
			session_sent(m.to_a, len(out))
		}
		marked_hand(m.to_b, &withheld)
		relay.now += 1
		testing.expect(t, session_input(m.to_b, late[:]))
		clear(&late)
		relay.now += TRIP
		testing.expect(t, session_input(m.from_b, withheld[:]))
		clear(&withheld)
		echo := session_output(m.from_b)
		append(&late, ..echo)
		session_sent(m.from_b, len(echo))
	}
	testing.expectf(t, m.to_b.window.rtt >= TRIP, "a window timed a round trip of %d ms as %d", TRIP, m.to_b.window.rtt)
}

@(test)
a_relay_holds_its_budget_and_a_floor_a_session :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	relay.hand_budget = 256 << 10
	relay.waiting_most = 8 << 20
	floor := hand_least(relay) + WAITING_LEAST
	most := 0
	shed: ^Session
	for _ in 0 ..< 400 {
		for side in 0 ..< 2 {
			w := make([dynamic]byte, context.temp_allocator)
			at := frame_begin(&w, .Signal)
			append(&w, ..m.s.nodes[side].keys.device[:])
			write_u8(&w, u8(Post.Plain))
			append(&w, ..make([]byte, 8 << 10, context.temp_allocator))
			frame_end(&w, at)
			from := m.to_b if side == 0 else m.to_a
			if !from.closing {
				_ = session_input(from, w[:])
			}
		}
		for x in relay.sessions {
			if x.closing {
				continue
			}
			if worst := node_overdrawn(relay); worst != nil {
				shed = worst
				session_shed(worst)
				continue
			}
			out := session_output(x)
			n := min(len(out), session_handable(x))
			if n > 0 {
				session_sent(x, n)
			}
		}
		most = max(most, node_held(relay))
	}
	testing.expectf(t, shed != nil && shed.closing && shed.fault == .Failed, "neither device that read nothing was let go of")
	testing.expectf(t, most <= hand_budget(relay) + 2 * floor + 2 * (8 << 10), "%d held at once against a budget of %d and %d a session", most, hand_budget(relay), floor)
}

@(test)
a_relay_refuses_a_session_kept_without_marks :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(m.to_b, &saved))
	r := Reader{buf = saved[:]}
	_ = read_varint(&r)
	for marked in ([]bool{true, false}) {
		bytes := make([dynamic]byte, context.temp_allocator)
		write_varint(&bytes, 1000 + u64(int(marked)))
		at := len(bytes)
		append(&bytes, ..saved[r.pos:])
		if !marked {
			bytes[at] &~= 128
		}
		s, ok := session_load(relay, bytes[:])
		testing.expectf(t, ok == marked, "a session kept %s Marks was taken back: %v", "with" if marked else "without", ok)
		if ok {
			testing.expect(t, s.marks.on && s.marks.begun && session_allowance(s) == HAND_LEAST)
			session_close(s)
		}
	}
}

@(test)
a_relay_ends_who_does_not_echo_marks :: proc(t: ^testing.T) {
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
		testing.expectf(t, (x.fault == .Version) == (flags & 64 == 0), "a Hello with flags %d: fault %v", flags, x.fault)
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

@(test)
rosters_one_after_another_pass_a_relay :: proc(t: ^testing.T) {
	for lazy in Sim_Storage {
		rosters_after_another(t, lazy)
	}
}

@(private)
rosters_after_another :: proc(t: ^testing.T, lazy: Sim_Storage) {
	state := seeded(120)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m, lazy)
	defer sim_destroy(&m.s)
	a, b, relay := m.s.nodes[0], m.s.nodes[1], m.s.nodes[2]
	other: Keyring
	seed: Key32
	crypto.rand_bytes(seed[:])
	keyring_init(&other, seed)
	defer keyring_destroy(&other)
	check :: proc(m: ^Marked_Sim) {
		for x in m.s.nodes[2].node.sessions {
			testing.expectf(m.s.t, session_handed(x) <= session_allowance(x), "%d handed beyond its allowance of %d", session_handed(x), session_allowance(x))
		}
	}
	for i in 1 ..= 20 {
		m.s.now += 1000
		for x in m.s.nodes {
			x.node.now = sim_now(&m.s, x)
		}
		d := draft_from(node_newest(&a.node), max(a.node.clock, a.node.now << 16) + 1 << 16)
		d.random = sim_random
		draft_grant(&d, other.device, other.signer, draft_scope(&d), {.Read, .Write}).subject = make([]byte, i * (200 << 10), context.temp_allocator)
		roster, signed := roster_sign(&a.keys, m.s.root, &d, context.temp_allocator)
		testing.expect(t, signed && node_adopt(&a.node, roster))
		for _ in 0 ..< 1 + rand.int_max(40) {
			marked_round(&m, check)
		}
	}
	for round := 0; marked_round(&m, check); round += 1 {
		if round > 100_000 {
			testing.fail_now(t, "never settles")
		}
	}
	sim_settle(&m.s)
	testing.expectf(t, b.node.roster.serial == a.node.roster.serial, "%v: the device has roster %d, not %d", lazy, b.node.roster.serial, a.node.roster.serial)
	testing.expectf(t, len(relay.node.rosters_out) == 0, "%d rosters kept for handing on", len(relay.node.rosters_out))
}
