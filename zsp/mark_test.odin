#+build !js
package zsp

import "core:crypto"
import "core:math/rand"
import "core:slice"
import "core:testing"

@(private)
Marked_Sim :: struct {
	s:          Sim,
	to_a, to_b: ^Session,
	from_a:     ^Session,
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
		} else if l.b == m.to_a {
			m.from_a = l.a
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
		if x.remote != nil {
			answered := model_tick(&x.remote.host, &x.remote.remote, 1 << 20)
			waiting := node_retry(&x.node)
			waiting = remote_work(&x.remote.remote) || waiting
			remote_ops(&x.remote.remote)
			remote_rest(&x.remote.remote)
			busy |= waiting || answered > 0 || len(x.remote.host.ops) > 0
		}
		if x.slow != nil {
			fetched := slow_fetch(x.slow, all = true)
			busy |= node_retry(&x.node) || fetched > 0 || len(x.slow.want_pages) + len(x.slow.want_blocks) > 0
		}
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
	testing.expectf(t, allowed == HAND_LEAST && len(withheld) > MARK_EVERY && session_handed(m.to_b) <= allowed, "%d handed and not marked as come, of %d, %d allowed", session_handed(m.to_b), len(withheld), allowed)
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

@(private)
marked_pass :: proc(m: ^Marked_Sim, to, from: ^Session, most := max(int)) {
	w := make([dynamic]byte, context.temp_allocator)
	marked_hand(to, &w)
	_ = session_input(from, w[:])
	out := session_output(from)
	n := min(len(out), most)
	if n > 0 {
		_ = session_input(to, out[:n])
		session_sent(from, n)
	}
}

@(private)
marked_big_roster :: proc(m: ^Marked_Sim, size: int) {
	a := m.s.nodes[0]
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
	draft_grant(&d, other.device, other.signer, draft_scope(&d), {.Read, .Write}).subject = make([]byte, size, context.temp_allocator)
	roster, signed := roster_sign(&a.keys, m.s.root, &d, context.temp_allocator)
	testing.expect(m.s.t, signed && node_adopt(&a.node, roster))
	relay := &m.s.nodes[2].node
	for i := 0; relay.roster.serial != a.node.roster.serial; i += 1 {
		if i > 10_000 {
			testing.fail_now(m.s.t, "the relay never had the roster")
		}
		marked_pass(m, m.to_a, m.from_a)
	}
}

@(test)
a_long_cell_passes_a_relay_held_to_its_least :: proc(t: ^testing.T) {
	for lazy in Sim_Storage {
		state := seeded(121)
		context.random_generator = rand.default_random_generator(&state)
		m: Marked_Sim
		marked_sim(t, &m, lazy)
		a, relay := m.s.nodes[0], m.s.nodes[2]
		relay.node.hand_most = HAND_LEAST
		sim_put_big(&m.s, a, 7, 1, MAX_OPEN)
		check :: proc(m: ^Marked_Sim) {
			for x in m.s.nodes[2].node.sessions {
				testing.expectf(m.s.t, session_allowance(x) == HAND_LEAST && session_handed(x) <= HAND_LEAST, "%d handed, %d allowed", session_handed(x), session_allowance(x))
			}
		}
		for round := 0; marked_round(&m, check); round += 1 {
			if round > 100_000 {
				testing.fail_now(t, "never settles")
			}
		}
		sim_check(&m.s)
		testing.expectf(t, !m.to_b.closing && !m.from_b.closing && len(m.from_b.part) == 0, "%v: a session ended, %v, or a frame was left half joined", lazy, m.from_b.fault)
		sim_destroy(&m.s)
	}
}

@(private = "file", thread_local)
whole_commits: [3][6]Stamp

@(private = "file", thread_local)
whole_row: Id

@(private = "file", thread_local)
whole_torn: int

@(test)
commits_pass_a_marking_relay_in_parts_and_are_held_whole :: proc(t: ^testing.T) {
	for lazy in Sim_Storage {
		state := seeded(127)
		context.random_generator = rand.default_random_generator(&state)
		m: Marked_Sim
		marked_sim(t, &m, lazy)
		a, b, relay := m.s.nodes[0], m.s.nodes[1], m.s.nodes[2]
		relay.node.hand_most = HAND_LEAST
		whole_row = node_id(&a.node, 1)
		whole_torn = 0
		place: [24]byte
		put_u64(place[:], 1 << 32 | 9)
		put_u64(place[8:], 9)
		put_u64(place[16:], 1)
		body := make([]byte, 16 << 10, context.temp_allocator)
		for &commit, k in whole_commits {
			m.s.now += 3
			a.node.now = sim_now(&m.s, a)
			cells := make([dynamic]Cell, context.temp_allocator)
			if k == 0 {
				append(&cells, Cell{whole_row, PLACE, .Place, node_stamp(&a.node), place[:]})
			}
			for i in 0 ..< len(commit) {
				body[0], body[1] = byte(k), byte(i)
				commit[i] = node_stamp(&a.node)
				append(&cells, Cell{whole_row, DATA + Slot(i), .Value, commit[i], slice.clone(body, context.temp_allocator)})
			}
			testing.expect(t, node_write(&a.node, cells[:]))
		}
		check :: proc(m: ^Marked_Sim) {
			for commit in whole_commits {
				held := 0
				for stamp, i in commit {
					if _, ok := store_cell(&m.s.nodes[1].node.store, whole_row, DATA + Slot(i), .Value, stamp); ok {
						held += 1
					}
				}
				if held > 0 && held < len(commit) {
					whole_torn += 1
				}
			}
			for x in m.s.nodes[2].node.sessions {
				testing.expectf(m.s.t, session_handed(x) <= HAND_LEAST, "%d handed, %d allowed", session_handed(x), session_allowance(x))
			}
		}
		for round := 0; marked_round(&m, check); round += 1 {
			if round > 100_000 {
				testing.fail_now(t, "never settles")
			}
		}
		sim_check(&m.s)
		last := 0
		for stamp, i in whole_commits[2] {
			if _, ok := store_cell(&b.node.store, whole_row, DATA + Slot(i), .Value, stamp); ok {
				last += 1
			}
		}
		testing.expectf(t, whole_torn == 0 && last == len(whole_commits[2]), "%v: b held part of a commit %d times, and %d of the last", lazy, whole_torn, last)
		testing.expectf(t, !m.to_b.closing && len(m.from_b.part) == 0, "%v: a session ended, or a frame was left half joined", lazy)
		sim_destroy(&m.s)
	}
}

@(test)
a_relay_sheds_who_reads_least_not_who_waits_most :: proc(t: ^testing.T) {
	state := seeded(122)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	relay.waiting_most = 64 << 20
	marked_big_roster(&m, 2 << 20)
	sent := 0
	for i := 0; sent < 2 * MARK_EVERY && i < 64; i += 1 {
		w := make([dynamic]byte, context.temp_allocator)
		marked_hand(m.to_b, &w)
		sent += len(w)
		_ = session_input(m.from_b, w[:])
		echo := session_output(m.from_b)
		_ = session_input(m.to_b, echo)
		session_sent(m.from_b, len(echo))
	}
	held := make([dynamic]byte, context.temp_allocator)
	marked_hand(m.to_b, &held)
	testing.expectf(t, session_pinned(m.to_b) >= 2 << 20 && session_charge(m.to_b) >= session_pinned(m.to_b) - hand_least(relay) - WAITING_LEAST, "a session that pins a roster of %d bytes is charged %d", session_pinned(m.to_b), session_charge(m.to_b))
	relay.hand_budget = 1 << 20
	stopped_at := relay.now
	shed: ^Session
	for round in 0 ..< 200 {
		relay.now += 1
		for _ in 0 ..< 16 {
			w := make([dynamic]byte, context.temp_allocator)
			at := frame_begin(&w, .Signal)
			append(&w, ..m.s.nodes[0].keys.device[:])
			write_u8(&w, u8(Post.Plain))
			append(&w, ..make([]byte, 8 << 10, context.temp_allocator))
			frame_end(&w, at)
			_ = session_input(m.to_b, w[:])
		}
		if worst := node_overdrawn(relay); worst != nil {
			shed = worst
			break
		}
		marked_pass(&m, m.to_a, m.from_a, 4 << 10)
		testing.expectf(t, round < 199, "nobody was shed, %d charged against %d", node_charged(relay), hand_budget(relay))
	}
	late, rtt := session_late(m.to_b)
	testing.expectf(t, shed == m.to_b, "an honest device waiting for %d was shed before a stopped one pinning %d", session_backlog(m.to_a), session_pinned(m.to_b))
	testing.expectf(t, relay.now - stopped_at <= 2 * rtt + 4, "the stopped device was shed %d ms after it stopped, %d late, its round trip %d", relay.now - stopped_at, late, rtt)
	testing.expectf(t, session_backlog(m.to_a) > session_cost(m.to_b) - session_pinned(m.to_b), "the honest device had less waiting, %d, than the stopped one held", session_backlog(m.to_a))
}

@(test)
a_device_that_uploads_echoes_ahead_of_its_upload :: proc(t: ^testing.T) {
	state := seeded(123)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	b := m.s.nodes[1]
	for _ in 0 ..< 8 {
		relay.now += 1
		marked_signal(&m, 8 << 10)
		marked_pass(&m, m.to_b, m.from_b)
	}
	testing.expectf(t, m.to_b.marks.rtt > 0 && m.to_b.marks.rtt <= 2, "a round trip of %d before the device uploads", m.to_b.marks.rtt)
	for i in 0 ..< 512 {
		sim_put_big(&m.s, b, 9, u64(i), 8 << 10)
	}
	for i in 0 ..< 64 {
		sim_put_big(&m.s, m.s.nodes[0], 10, u64(i), 120 << 10)
	}
	UP :: 4 << 10
	most, queued, ahead := 0, 0, max(int)
	for _ in 0 ..< 200 {
		relay.now += 1
		marked_pass(&m, m.to_a, m.from_a)
		w := make([dynamic]byte, context.temp_allocator)
		marked_hand(m.to_b, &w)
		_ = session_input(m.from_b, w[:])
		out := session_output(m.from_b)
		queued = max(queued, len(out))
		r := Reader{buf = out}
		for r.pos < len(out) {
			frame := read_bytes(&r)
			if r.bad || len(frame) == 0 {
				break
			}
			if Message(frame[0]) == .Mark {
				ahead = min(ahead, r.pos - len(frame))
				break
			}
		}
		n := min(len(out), UP)
		_ = session_input(m.to_b, out[:n])
		session_sent(m.from_b, n)
		most = max(most, session_allowance(m.to_b))
	}
	testing.expectf(t, queued > 32 << 10, "the device had no more than %d of upload waiting", queued)
	testing.expectf(t, ahead <= CELLS_FRAME + 64, "an echo came %d bytes into what the device had waiting", ahead)
	testing.expectf(t, most >= 8 * HAND_LEAST, "the download allowance of a device that uploads grew only to %d", most)
}

@(test)
a_device_hears_why_a_relay_ended_it_midway_through_a_roster :: proc(t: ^testing.T) {
	state := seeded(124)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	marked_big_roster(&m, 2 << 20)
	for _ in 0 ..< 3 {
		marked_pass(&m, m.to_b, m.from_b)
	}
	marked_pass(&m, m.to_b, m.from_b)
	testing.expectf(t, len(m.from_b.part) > 0, "the device was not midway through the roster, %d joined", len(m.from_b.part))
	session_fail(m.to_b, .Denied)
	w := make([dynamic]byte, context.temp_allocator)
	marked_hand(m.to_b, &w)
	_ = session_input(m.from_b, w[:])
	testing.expectf(t, m.from_b.fault == .Denied, "a device ended midway through a roster heard %v, after %d bytes", m.from_b.fault, len(w))
}

@(test)
a_device_hears_why_a_relay_ended_it_with_a_long_frame_unscanned :: proc(t: ^testing.T) {
	state := seeded(128)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	marked_pass(&m, m.to_b, m.from_b)
	cells_open(m.to_b)
	append(&m.to_b.out, ..make([]byte, 64 << 10, context.temp_allocator))
	session_fail(m.to_b, .Denied)
	w := make([dynamic]byte, context.temp_allocator)
	marked_hand(m.to_b, &w)
	_ = session_input(m.from_b, w[:])
	testing.expectf(t, m.from_b.fault == .Denied, "a device ended with a long frame not yet scanned heard %v, after %d bytes", m.from_b.fault, len(w))
}

@(test)
a_relay_counts_frames_begun_against_its_budget :: proc(t: ^testing.T) {
	state := seeded(129)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	relay.hand_budget = 1 << 20
	begin :: proc(t: ^testing.T, s: ^Session, size: int) {
		w := make([dynamic]byte, context.temp_allocator)
		write_varint(&w, 3 << 20)
		append(&w, u8(Message.Signal))
		append(&w, ..make([]byte, size, context.temp_allocator))
		testing.expect(t, session_input(s, w[:]))
	}
	m.to_a.marks.allow = 900 << 10
	begin(t, m.to_a, 3 << 19)
	begin(t, m.to_b, 400 << 10)
	shed: [dynamic]^Session
	shed.allocator = context.temp_allocator
	for _ in m.s.nodes[2].node.sessions {
		if x := node_overdrawn(relay); x != nil {
			session_shed(x)
			append(&shed, x)
		}
	}
	held := 0
	for x in relay.sessions {
		if !x.closing {
			held += cap(x.input)
		}
	}
	testing.expectf(t, len(shed) == 1 && shed[0] == m.to_a, "%d sessions shed for frames begun, the first the larger: %v", len(shed), len(shed) > 0 && shed[0] == m.to_a)
	testing.expectf(t, held <= hand_budget(relay) + 2 * (hand_least(relay) + WAITING_LEAST) && cap(m.to_a.input) == 0, "%d held of frames begun once shed, against a budget of %d; %d kept of the one shed", held, hand_budget(relay), cap(m.to_a.input))
}

@(private = "file")
Echoing :: struct {
	to, from: ^Session,
	delay:    u64,
	due:      [dynamic]u64,
	said:     [dynamic][]byte,
}

@(private = "file")
echoing_round :: proc(e: ^Echoing, now: u64) {
	w := make([dynamic]byte, context.temp_allocator)
	marked_hand(e.to, &w)
	_ = session_input(e.from, w[:])
	if out := session_output(e.from); len(out) > 0 {
		append(&e.due, now + e.delay)
		append(&e.said, slice.clone(out))
		session_sent(e.from, len(out))
	}
	for len(e.due) > 0 && e.due[0] <= now {
		_ = session_input(e.to, e.said[0])
		delete(e.said[0])
		ordered_remove(&e.due, 0)
		ordered_remove(&e.said, 0)
	}
}

@(private = "file")
echoing_destroy :: proc(e: ^Echoing) {
	for x in e.said {
		delete(x)
	}
	delete(e.said)
	delete(e.due)
}

@(private = "file")
echoing_feed :: proc(m: ^Marked_Sim, to: ^Session, via: ^Session, other: Key32) {
	other := other
	for session_backlog(to) < 240 << 10 {
		before := session_backlog(to)
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Signal)
		append(&w, ..other[:])
		write_u8(&w, u8(Post.Plain))
		append(&w, ..make([]byte, 8 << 10, context.temp_allocator))
		frame_end(&w, at)
		_ = session_input(via, w[:])
		if out := session_output(via); len(out) > 0 {
			_ = out
		}
		if session_backlog(to) <= before {
			return
		}
	}
}

@(test)
a_device_that_echoes_late_neither_crowds_out_nor_outlasts_one_that_does_not :: proc(t: ^testing.T) {
	state := seeded(130)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	a, b := m.s.nodes[0], m.s.nodes[1]
	relay := &m.s.nodes[2].node
	relay.hand_least, relay.hand_budget, relay.hand_most = 256 << 10, 4 << 20, 4 << 20
	m.to_a.marks.allow, m.to_b.marks.allow = hand_least(relay), hand_least(relay)
	honest := Echoing{to = m.to_a, from = m.from_a, delay = 20}
	liar := Echoing{to = m.to_b, from = m.from_b, delay = 5000}
	defer echoing_destroy(&honest)
	defer echoing_destroy(&liar)
	start := relay.now
	liar_most, honest_most := 0, 0
	for relay.now - start < 45_000 {
		relay.now += 10
		a.node.now, b.node.now = relay.now, relay.now
		both := relay.now - start >= 35_000
		echoing_feed(&m, m.to_b, m.to_a, b.keys.device)
		if both {
			echoing_feed(&m, m.to_a, m.to_b, a.keys.device)
		}
		echoing_round(&liar, relay.now)
		echoing_round(&honest, relay.now)
		for x in relay.sessions {
			testing.expect(t, session_tend(x), "a session went silent")
		}
		if both {
			liar_most = max(liar_most, m.to_b.marks.allow)
			honest_most = max(honest_most, m.to_a.marks.allow)
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, liar_most <= hand_budget(relay) / DEVICE_SHARE + hand_least(relay) + WAITING_LEAST, "a device echoing 5 s late was allowed %d of a budget of %d", liar_most, hand_budget(relay))
	testing.expectf(t, honest_most >= 4 * hand_least(relay), "beside a device echoing 5 s late, an honest one grew only to %d", honest_most)
	honest.delay = 150
	for _ in 0 ..< 15 {
		relay.now += 10
		a.node.now, b.node.now = relay.now, relay.now
		echoing_feed(&m, m.to_b, m.to_a, b.keys.device)
		echoing_feed(&m, m.to_a, m.to_b, a.keys.device)
		echoing_round(&liar, relay.now)
		echoing_round(&honest, relay.now)
		free_all(context.temp_allocator)
	}
	relay.hand_budget = node_charged(relay) / 2
	shed := node_overdrawn(relay)
	testing.expectf(t, shed == m.to_b, "the device echoing late was not the one shed: drains %d honest, %d late; costs %d and %d", session_drain(m.to_a), session_drain(m.to_b), session_cost(m.to_a), session_cost(m.to_b))
}

@(private = "file")
echoing_both :: proc(m: ^Marked_Sim, ms: u64, feed_a, feed_b: bool, honest, other: ^Echoing) {
	a, b := m.s.nodes[0], m.s.nodes[1]
	relay := &m.s.nodes[2].node
	start := relay.now
	for relay.now - start < ms {
		relay.now += 10
		a.node.now, b.node.now = relay.now, relay.now
		if feed_b {
			echoing_feed(m, m.to_b, m.to_a, b.keys.device)
		}
		if feed_a {
			echoing_feed(m, m.to_a, m.to_b, a.keys.device)
		}
		echoing_round(other, relay.now)
		echoing_round(honest, relay.now)
		free_all(context.temp_allocator)
	}
}

@(test)
a_relay_sheds_a_session_idle_but_holding_much_before_one_that_syncs :: proc(t: ^testing.T) {
	state := seeded(132)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	honest := Echoing{to = m.to_a, from = m.from_a, delay = 20}
	idle := Echoing{to = m.to_b, from = m.from_b, delay = 20}
	defer echoing_destroy(&honest)
	defer echoing_destroy(&idle)
	echoing_both(&m, 3000, true, false, &honest, &idle)
	w := make([dynamic]byte, context.temp_allocator)
	write_varint(&w, 3 << 20)
	append(&w, u8(Message.Signal))
	append(&w, ..make([]byte, 3 << 19, context.temp_allocator))
	testing.expect(t, session_input(m.to_b, w[:]))
	for i := 0; m.to_a.marks.head >= m.to_a.marks.stamped; i += 1 {
		testing.expect(t, i < 100, "the syncing device never had a Mark out")
		echoing_both(&m, 10, true, false, &honest, &idle)
	}
	testing.expectf(t, m.to_b.marks.head >= m.to_b.marks.stamped && session_cost(m.to_b) >= 3 << 19, "the idle session had %d Marks out, cost %d", m.to_b.marks.stamped - m.to_b.marks.head, session_cost(m.to_b))
	relay.hand_budget = node_charged(relay) / 2
	shed := node_overdrawn(relay)
	testing.expectf(t, shed == m.to_b, "the session idle but holding much was not the one shed: drains %d syncing, %d idle; costs %d and %d", session_drain(m.to_a), session_drain(m.to_b), session_cost(m.to_a), session_cost(m.to_b))
}

@(test)
a_relay_sheds_a_device_that_stopped_reading_however_fast_it_read_before :: proc(t: ^testing.T) {
	state := seeded(133)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	honest := Echoing{to = m.to_a, from = m.from_a, delay = 20}
	stopped := Echoing{to = m.to_b, from = m.from_b, delay = 20}
	defer echoing_destroy(&honest)
	defer echoing_destroy(&stopped)
	light :: proc(m: ^Marked_Sim, rounds: int, honest, stopped: ^Echoing) {
		b := m.s.nodes[1]
		for _ in 0 ..< rounds {
			for _ in 0 ..< 3 {
				w := make([dynamic]byte, context.temp_allocator)
				at := frame_begin(&w, .Signal)
				append(&w, ..b.keys.device[:])
				write_u8(&w, u8(Post.Plain))
				append(&w, ..make([]byte, 12 << 10, context.temp_allocator))
				frame_end(&w, at)
				_ = session_input(m.to_a, w[:])
			}
			echoing_both(m, 10, false, false, honest, stopped)
		}
	}
	m.to_b.marks.allow = 1 << 20
	light(&m, 300, &honest, &stopped)
	stopped.delay = 1 << 40
	for x in stopped.said {
		delete(x)
	}
	clear(&stopped.said)
	clear(&stopped.due)
	light(&m, 1, &honest, &stopped)
	echoing_both(&m, 3000, true, false, &honest, &stopped)
	for i := 0; m.to_a.marks.head >= m.to_a.marks.stamped; i += 1 {
		testing.expect(t, i < 100, "the reading device never had a Mark out")
		echoing_both(&m, 10, true, false, &honest, &stopped)
	}
	late, _ := session_late(m.to_b)
	echoed := m.to_b.marks.confirmed - m.to_b.marks.rate[0][0]
	testing.expectf(t, late >= 2900 && echoed >= 1 << 20 && u64(session_cost(m.to_b)) * 8 < echoed, "the stopped device's oldest Mark was %d ms late, %d echoed in its window, its cost %d", late, echoed, session_cost(m.to_b))
	relay.hand_budget = node_charged(relay) / 2
	shed := node_overdrawn(relay)
	testing.expectf(t, shed == m.to_b, "the device that stopped reading was not the one shed: drains %d reading, %d stopped; costs %d and %d", session_drain(m.to_a), session_drain(m.to_b), session_cost(m.to_a), session_cost(m.to_b))
}

@(test)
a_last_part_taken_again_joins_onto_what_came :: proc(t: ^testing.T) {
	state := seeded(125)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	a, b := m.s.nodes[0], m.s.nodes[1]
	marked_big_roster(&m, 256 << 10)
	frame: [dynamic]byte
	defer delete(frame)
	at := frame_begin(&frame, .Roster)
	append(&frame, ..a.node.roster.bytes)
	frame_end(&frame, at)
	parts: [dynamic][dynamic]byte
	defer {
		for &x in parts {
			delete(x)
		}
		delete(parts)
	}
	for off := 0; off < len(frame); off += PART_MOST {
		p: [dynamic]byte
		pat := frame_begin(&p, .Part)
		append(&p, ..frame[off:min(off + PART_MOST, len(frame))])
		frame_end(&p, pat)
		append(&parts, p)
	}
	for p in parts[:len(parts) - 1] {
		testing.expect(t, session_input(m.from_b, p[:]))
	}
	last := parts[len(parts) - 1]
	r := Reader{buf = last[:]}
	_ = read_varint(&r)
	mark := session_mark(m.from_b)
	testing.expect_value(t, session_frame(m.from_b, last[r.pos:]), Fault.None)
	session_restore(m.from_b, &mark)
	testing.expect(t, session_input(m.from_b, last[:]))
	testing.expectf(t, !m.from_b.closing && b.node.roster.serial == a.node.roster.serial && len(m.from_b.part) == 0, "a last Part taken in again after a step was undone left %v, roster %d of %d", m.from_b.fault, b.node.roster.serial, a.node.roster.serial)
}

@(test)
what_a_relay_holds_of_an_uploader_falls_back_after_a_long_frame :: proc(t: ^testing.T) {
	when MAX_COMMIT < 16 * (60 << 10) + (64 << 10) {
		return
	}
	state := seeded(131)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	a := m.s.nodes[0]
	{
		m.s.now += 3
		a.node.now = sim_now(&m.s, a)
		cells := make([dynamic]Cell, context.temp_allocator)
		for k in 0 ..< 16 {
			place := make([]byte, 24, context.temp_allocator)
			put_u64(place[:], 1 << 32 | 7)
			put_u64(place[8:], 7)
			put_u64(place[16:], u64(k))
			id := node_id(&a.node, 1)
			append(&cells, Cell{id, PLACE, .Place, node_stamp(&a.node), place}, Cell{id, DATA, .Value, node_stamp(&a.node), make([]byte, 60 << 10, context.temp_allocator)})
		}
		testing.expect(t, node_write(&a.node, cells[:]))
		free_all(context.temp_allocator)
	}
	step :: proc(t: ^testing.T, m: ^Marked_Sim) {
		w := make([dynamic]byte, context.temp_allocator)
		marked_hand(m.to_a, &w)
		_ = session_input(m.from_a, w[:])
		out := session_output(m.from_a)
		if n := min(len(out), 17_777, session_handable(m.from_a)); n > 0 {
			testing.expect(t, session_input(m.to_a, out[:n]))
			session_sent(m.from_a, n)
		}
		for l in m.s.links {
			if l.b == m.to_b {
				sim_pass(&m.s, l.a, l.b)
				sim_pass(&m.s, l.b, l.a)
			}
		}
		free_all(context.temp_allocator)
	}
	most_during, most_after, busy := 0, 0, 0
	from := m.to_a.took
	for round in 0 ..< 400 {
		if round < 300 {
			for i in 0 ..< 8 {
				sim_put_big(&m.s, a, 8 + u64(8 * round + i), 1, 3000)
			}
		}
		step(t, &m)
		sent := int(m.to_a.took - from)
		if sent < 16 * (60 << 10) {
			most_during = max(most_during, cap(m.to_a.input))
		} else if sent > 16 * (60 << 10) + (64 << 10) && round < 300 {
			most_after = max(most_after, session_cost(m.to_a))
			busy += 1 if len(m.to_a.input) > 0 else 0
		}
	}
	testing.expectf(t, most_during >= 16 * (60 << 10) && busy > 200 && !m.to_a.closing, "the long frame was held in %d at most; the uploader had a frame begun in %d rounds after it; it closed: %v", most_during, busy, m.to_a.closing)
	testing.expectf(t, most_after <= 2 * (64 << 10) + 2 * INPUT_SLACK, "a relay charged an uploader %d while it went on uploading after its long frame", most_after)
}

@(test)
a_session_shed_leaves_its_device_its_share :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay, a := m.s.nodes[2], m.s.nodes[0]
	m.to_a.marks.allow = hand_budget(&relay.node) / DEVICE_SHARE + hand_least(&relay.node) + WAITING_LEAST
	session_shed(m.to_a)
	x := session_open(&relay.node, .Peer, false, a.keys.device)
	defer session_close(x)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Hello)
	write_u8(&w, VERSION)
	write_u8(&w, 16 | 64)
	append(&w, ..relay.node.space[:])
	write_varint(&w, a.node.roster.serial)
	write_bytes(&w, nil)
	frame_end(&w, at)
	_ = session_input(x, w[:])
	testing.expectf(t, m.to_a.closing && x.marks.on && x.marks.begun && x.marks.allow == hand_least(&relay.node), "the shed session closing %v; the new one marked %v, begun %v, allowed %d", m.to_a.closing, x.marks.on, x.marks.begun, x.marks.allow)
	marks_grow(x)
	testing.expectf(t, x.marks.allow > hand_least(&relay.node), "a device whose other session was shed could not grow past %d", x.marks.allow)
}

@(test)
a_relay_counts_the_session_it_acts_on_afresh :: proc(t: ^testing.T) {
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	relay.hand_budget = 1 << 20
	testing.expect(t, node_overdrawn(relay) == nil && relay.charged == 0, "a relay at rest is overdrawn")
	m.to_a.marks.allow = 2 << 20
	testing.expect(t, node_overdrawn(relay, m.to_b) == nil, "a relay counted a session it did not act on afresh")
	testing.expectf(t, node_overdrawn(relay, m.to_a) != nil, "a session drawing %d against a budget of %d was not counted when acted on, the total %d", session_charge(m.to_a), relay.hand_budget, relay.charged)
	testing.expectf(t, relay.charged == node_charged(relay), "the running total %d is not the sum, %d", relay.charged, node_charged(relay))
}

@(test)
a_relay_keeps_its_input_buffer_while_a_device_streams :: proc(t: ^testing.T) {
	state := seeded(134)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	b := m.s.nodes[1]
	stream := make([dynamic]byte)
	defer delete(stream)
	for len(stream) < 8 << 20 {
		at := frame_begin(&stream, .Signal)
		append(&stream, ..b.keys.device[:])
		write_u8(&stream, u8(Post.Plain))
		append(&stream, ..make([]byte, 1 + rand.int_max(MAX_SIGNAL - 1), context.temp_allocator))
		frame_end(&stream, at)
		free_all(context.temp_allocator)
	}
	shrank, from := 0, 0
	was := cap(m.to_a.input)
	for from + (64 << 10) <= len(stream) {
		testing.expect(t, session_input(m.to_a, stream[from:][:64 << 10]))
		from += 64 << 10
		if cap(m.to_a.input) < was {
			shrank += 1
		}
		was = cap(m.to_a.input)
		resize(&m.to_b.out, m.to_b.sent)
	}
	testing.expectf(t, shrank == 0, "a relay shrank its input buffer %d times over %d messages of a device streaming", shrank, from / (64 << 10))
}

@(test)
a_relay_charges_a_session_for_the_early_frames_it_sets_aside :: proc(t: ^testing.T) {
	state := seeded(131)
	context.random_generator = rand.default_random_generator(&state)
	m: Marked_Sim
	marked_sim(t, &m)
	defer sim_destroy(&m.s)
	relay := &m.s.nodes[2].node
	b := m.s.nodes[1]
	was := b.node.now
	b.node.now = relay.now + SKEW_MS + 60 * 1000
	row := node_id(&b.node, 2)
	value := make([]byte, 32 << 10, context.temp_allocator)
	testing.expect(t, node_write(&b.node, {{row, PLACE, .Place, node_stamp_row(&b.node, row), bound_place(2, 1)}, {row, DATA, .Value, node_stamp_row(&b.node, row), value}}))
	b.node.now = was
	out := session_output(m.from_b)
	cells: []byte
	seq: u64
	r := Reader{buf = out}
	for r.pos < len(r.buf) {
		n := int(read_varint(&r))
		frame := r.buf[r.pos:][:n]
		r.pos += n
		if Message(frame[0]) == .Cells {
			f := Reader{buf = frame[1:]}
			seq = read_varint(&f)
			cells = f.buf[f.pos:]
		}
	}
	testing.expect(t, len(cells) > len(value))
	stream := make([dynamic]byte, context.temp_allocator)
	for len(stream) < 4 << 20 {
		seq += 1
		head := make([dynamic]byte, context.temp_allocator)
		write_varint(&head, seq)
		write_varint(&stream, u64(1 + len(head) + len(cells)))
		append(&stream, byte(Message.Cells))
		append(&stream, ..head[:])
		append(&stream, ..cells)
	}
	for sent := 0; sent < len(stream); {
		piece := min(64 << 10, len(stream) - sent)
		_ = session_input(m.to_b, stream[sent:][:piece])
		sent += piece
	}
	aside := m.to_b.early_bytes
	testing.expectf(t, aside >= 3 << 20 && !m.to_b.closing && !m.to_b.early, "the relay set aside %d", aside)
	testing.expectf(t, session_cost(m.to_b) >= aside && session_charge(m.to_b) >= aside - hand_least(relay) - WAITING_LEAST, "a session holding %d set aside costs %d, is charged %d", aside, session_cost(m.to_b), session_charge(m.to_b))
	relay.hand_budget = 1 << 20
	testing.expect(t, node_overdrawn(relay) == m.to_b)
}
