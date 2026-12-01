#+build !js
package zsp

import "core:math/rand"
import "core:slice"
import "core:crypto"
import "core:testing"

// Each a reproduction from adversarial review, kept so that what it found stays found.

// What comes on lanes before the session is ready is bounded, as what comes on its own stream is.
@(test)
review_lane_input_before_ready_is_bounded :: proc(t: ^testing.T) {
	state := seeded(101)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	sess := session_open(&b.node, .Calls, false, a.keys.device)
	defer session_close(sess)
	testing.expect(t, !sess.ready)
	chunk := make([]byte, 1 << 20, context.temp_allocator)
	ok := true
	for _ in 0 ..< 16 {
		if !session_lane_input(sess, 2, 3, chunk) {
			ok = false
			break
		}
	}
	held := 0
	for l in sess.lanes {
		held += len(l.input)
	}
	testing.expectf(t, !ok && held <= MAX_FRAME + 16, "%d bytes held before the session was ready (ok %v)", held, ok)
}

// A lane whose other end has finished it, and on which no call goes on, is over here too.
@(test)
review_lane_with_no_call_is_let_go :: proc(t: ^testing.T) {
	state := seeded(102)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	s.lanes = true
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b_sess := s.links[0].b
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Flow)
	write_varint(&w, u64(9999) << 1)
	write_u8(&w, u8(Flow.End))
	frame_end(&w, at)
	testing.expect(t, session_lane_input(b_sess, 2, 3, w[:]))
	session_lane_heard(b_sess, 2, given_up = false)
	l := lane_find(b_sess, 2)
	testing.expectf(t, l == nil || l.over, "the lane stays: %v", l^ if l != nil else Lane{})
}

@(private, thread_local)
lane_called: int

// Calls that came whole on a lane the other end finished before the session was ready are answered once it is.
@(test)
review_lane_finished_before_ready_is_taken :: proc(t: ^testing.T) {
	state := seeded(104)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	sim_level(&s)
	a, b := s.nodes[0], s.nodes[1]
	testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {_ = draft_scope(d)})) // so that b waits for it
	lane_called = 0
	b.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
		lane_called += 1
		return nil
	}
	sa := session_open(&a.node, .Calls, true, b.keys.device)
	sb := session_open(&b.node, .Calls, false, a.keys.device)
	defer session_close(sa)
	defer session_close(sb)
	pass :: proc(from, to: ^Session) {
		out := session_output(from)
		copied := make([]byte, len(out), context.temp_allocator)
		copy(copied, out)
		session_sent(from, len(out))
		session_input(to, copied)
	}
	pass(sa, sb)
	testing.expect(t, !sb.ready)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Call)
	write_varint(&w, 1)
	append(&w, ..b.keys.device[:])
	write_varint(&w, 1)
	write_bytes(&w, transmute([]byte)string("ping"))
	write_bytes(&w, nil)
	append(&w, "hello")
	frame_end(&w, at)
	at = frame_begin(&w, .Flow)
	write_varint(&w, 1 << 1 | CALLER)
	write_u8(&w, u8(Flow.End))
	frame_end(&w, at)
	testing.expect(t, session_lane_input(sb, 2, URGENCY, w[:]))
	session_lane_heard(sb, 2, given_up = false)
	// And on another, a whole call and then a frame cut short: the call is taken, and what was cut short ends the lane.
	clear(&w)
	at = frame_begin(&w, .Call)
	write_varint(&w, 2)
	append(&w, ..b.keys.device[:])
	write_varint(&w, 1)
	write_bytes(&w, transmute([]byte)string("ping"))
	write_bytes(&w, nil)
	append(&w, "again")
	frame_end(&w, at)
	append(&w, 9, u8(Message.Flow), 2 << 1 | CALLER) // of nine bytes, three
	testing.expect(t, session_lane_input(sb, 6, URGENCY, w[:]))
	session_lane_heard(sb, 6, given_up = false)
	testing.expect(t, !sb.ready && lane_called == 0)
	for _ in 0 ..< 4 {
		pass(sb, sa)
		pass(sa, sb)
	}
	testing.expect(t, sb.ready)
	testing.expect_value(t, lane_called, 2)
	l := lane_find(sb, 6)
	testing.expect(t, l == nil || (l.over && len(l.input) == 0))
	testing.expect_value(t, sb.lane_held, 0)
}

// A relay holds no more than LINK_QUEUE for a device, whatever kind of signal, however large.
@(test)
review_relay_signals_are_bounded :: proc(t: ^testing.T) {
	for kind in ([]Post{.Link, .Plain}) {
		state := seeded(103)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
		defer sim_destroy(&s)
		a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
		sim_link(&s, 0, 2)
		sim_link(&s, 1, 2)
		sim_settle(&s)
		to_a, to_b: ^Session
		for sess in relay.node.sessions {
			if sess.peer == a.keys.device {
				to_a = sess
			} else if sess.peer == b.keys.device {
				to_b = sess
			}
		}
		big := make([]byte, 1 << 20, context.temp_allocator)
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Signal)
		append(&w, ..b.keys.device[:])
		write_u8(&w, u8(kind))
		append(&w, ..big)
		frame_end(&w, at)
		for _ in 0 ..< 10 {
			testing.expect(t, session_input(to_a, w[:]))
		}
		testing.expectf(t, session_backlog(to_b) <= LINK_QUEUE, "kind %v: the relay holds %d for b", kind, session_backlog(to_b))
	}
}

// A burst of a link's packets that comes all in one read is forwarded whole when the pipe onward takes it at once: a
// relay drops only what would wait, not what came together.
@(test)
review_relay_burst_is_forwarded :: proc(t: ^testing.T) {
	state := seeded(104)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	to_a, to_b: ^Session
	for sess in relay.node.sessions {
		if sess.peer == a.keys.device {
			to_a = sess
		} else if sess.peer == b.keys.device {
			to_b = sess
		}
	}
	@(static) forwarded: int
	forwarded = 0
	relay.node.host.flush = proc(data: rawptr, s: ^Session) {
		// A pipe that takes everything at once, as loopback does.
		out := session_queued(s)
		forwarded += len(out)
		session_sent(s, len(out))
	}
	defer relay.node.host.flush = nil
	packet := make([]byte, 8000, context.temp_allocator)
	w := make([dynamic]byte, context.temp_allocator)
	COUNT :: 64 // half a MiB, twice what a relay holds for anyone
	for _ in 0 ..< COUNT {
		at := frame_begin(&w, .Signal)
		append(&w, ..b.keys.device[:])
		write_u8(&w, u8(Post.Link))
		append(&w, ..packet)
		frame_end(&w, at)
	}
	testing.expect(t, session_input(to_a, w[:]))
	forwarded += len(session_queued(to_b))
	testing.expectf(t, forwarded >= COUNT * len(packet), "forwarded %d of %d", forwarded, COUNT * len(packet))
}

// Round 2. What a relay sends onward in the midst of a session's work is whole frames: the changes of a watch let go
// of, still being gathered, are closed first, and nothing is left pointing past what was sent.
@(test)
review_relay_flush_takes_whole_frames :: proc(t: ^testing.T) {
	state := seeded(201)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	to_a, to_b: ^Session
	for sess in relay.node.sessions {
		if sess.peer == a.keys.device {
			to_a = sess
		} else if sess.peer == b.keys.device {
			to_b = sess
		}
	}
	watch_id := to_b.watches[0].id
	filler := make([]byte, 8000, context.temp_allocator)
	for len(to_b.out) - to_b.sent < LINK_QUEUE - 9000 {
		sig := make([dynamic]byte, context.temp_allocator)
		sat := frame_begin(&sig, .Signal)
		append(&sig, ..b.keys.device[:])
		write_u8(&sig, u8(Post.Link))
		append(&sig, ..filler)
		frame_end(&sig, sat)
		testing.expect(t, session_input(to_a, sig[:]))
	}
	@(static) taken: [dynamic]byte
	clear(&taken)
	defer delete(taken)
	relay.node.host.flush = proc(data: rawptr, sess: ^Session) {
		out := session_queued(sess)
		append(&taken, ..out)
		session_sent(sess, len(out))
	}
	defer relay.node.host.flush = nil
	sim_write(&s, a)
	a_out := session_output(s.links[0].a)
	testing.expect(t, session_input(to_a, a_out))
	session_sent(s.links[0].a, len(a_out))
	w_unwatch := make([dynamic]byte, context.temp_allocator)
	uat := frame_begin(&w_unwatch, .Unwatch)
	write_varint(&w_unwatch, watch_id)
	frame_end(&w_unwatch, uat)
	testing.expect(t, session_input(to_b, w_unwatch[:]))
	sig := make([dynamic]byte, context.temp_allocator)
	sat := frame_begin(&sig, .Signal)
	append(&sig, ..b.keys.device[:])
	write_u8(&sig, u8(Post.Link))
	append(&sig, ..filler)
	frame_end(&sig, sat)
	_ = session_input(to_a, sig[:])
	// All that went, and all that is left, parses as whole frames.
	append(&taken, ..session_output(to_b))
	r := Reader{buf = taken[:]}
	for r.pos < len(r.buf) && !r.bad {
		size := read_varint(&r)
		frame := read_take(&r, int(size))
		testing.expectf(t, r.bad || len(frame) > 0, "an empty frame at %d", r.pos)
	}
	testing.expect(t, !r.bad, "what went onward is not whole frames")
}

// Round 2. What lanes given up held is no longer counted against what lanes may hold: calls cut short, however many,
// do not use up what a healthy one needs.
@(test)
review_lanes_given_up_hold_nothing :: proc(t: ^testing.T) {
	state := seeded(202)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	s.lanes = true
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	b_sess := s.links[0].b
	partial := make([dynamic]byte, 0, (64 << 10) + 4, context.temp_allocator)
	write_varint(&partial, 128 << 10)
	resize(&partial, (64 << 10) + len(partial))
	for i in 0 ..< 127 {
		lane_id := u64(2 + i * 2)
		testing.expect(t, session_lane_input(b_sess, lane_id, 3, partial[:]))
		session_lane_heard(b_sess, lane_id, given_up = true)
		if l := lane_find(b_sess, lane_id); l != nil {
			session_lane_closed(b_sess, l)
		}
	}
	testing.expectf(t, len(b_sess.lanes) == 0, "%d lanes left", len(b_sess.lanes))
	ok := session_lane_input(b_sess, 10000, 3, partial[:])
	testing.expectf(t, ok && !b_sess.closing && b_sess.lane_held == len(partial), "held %d, ok %v, closing %v", b_sess.lane_held, ok, b_sess.closing)
}

// Round 8. A signal a relay drops for a session with too much waiting leaves no frame of that session's open, to be
// cut short in place and then rolled back over by a step that missed in a lazy store: what the peer is sent stays
// whole frames, and the change it was owed comes.
@(test)
review_dropped_signal_leaves_frames_whole :: proc(t: ^testing.T) {
	state := seeded(801)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Remote
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	r := &relay.remote.remote
	relay.remote.host.fail = 0
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	rows := make([dynamic]Id, context.temp_allocator)
	for i in u64(0) ..< 120 {
		s.now += 3
		a.node.now = sim_now(&s, a)
		row := node_id(&a.node, 1)
		append(&rows, row)
		body: [24]byte
		put_u64(body[:], 1 << 32 | 5)
		put_u64(body[8:], 5)
		put_u64(body[16:], i + 1)
		_ = node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), body[:]}})
		if i % 40 == 39 {
			sim_settle(&s)
		}
	}
	sim_settle(&s)
	r.want_checkpoint = true
	sim_settle(&s)
	remote_rest(r)
	forget :: proc(relay: ^Sim_Node, r: ^Remote) {
		for no, entry in r.pages {
			if no != 0 {
				free(entry.pg)
				delete_key(&r.pages, no)
			}
		}
		for kind in Cached {
			for _, bytes in relay.remote.host.cache[kind] {
				delete(bytes)
			}
			clear(&relay.remote.host.cache[kind])
		}
	}
	forget(relay, r)
	to_a, to_b := s.links[0].b, s.links[1].b
	filler := make([]byte, 8000, context.temp_allocator)
	for len(to_b.out) - to_b.sent < LINK_QUEUE - 9000 {
		sig := make([dynamic]byte, context.temp_allocator)
		sat := frame_begin(&sig, .Signal)
		append(&sig, ..b.keys.device[:])
		write_u8(&sig, u8(Post.Link))
		append(&sig, ..filler)
		frame_end(&sig, sat)
		testing.expect(t, session_input(to_a, sig[:]))
	}
	// One small change, owed to b.
	s.now += 3
	a.node.now = sim_now(&s, a)
	small_row := node_id(&a.node, 1)
	pbody: [24]byte
	put_u64(pbody[:], 1 << 32 | 5)
	put_u64(pbody[8:], 5)
	put_u64(pbody[16:], 99999)
	_ = node_write(&a.node, {{small_row, PLACE, .Place, node_stamp(&a.node), pbody[:]}})
	a_out := session_output(s.links[0].a)
	testing.expect(t, session_input(to_a, a_out))
	session_sent(s.links[0].a, len(a_out))
	for to_a.stalled {
		remote_work(r)
		remote_ops(r)
		for len(relay.remote.host.ops) > 0 {
			review_answer(&relay.remote.host, r, 0, true)
		}
		node_retry(&relay.node)
	}
	// A signal that takes b's session past what a relay holds for it: dropped.
	sig := make([dynamic]byte, context.temp_allocator)
	sat := frame_begin(&sig, .Signal)
	append(&sig, ..b.keys.device[:])
	write_u8(&sig, u8(Post.Link))
	append(&sig, ..make([]byte, 9000, context.temp_allocator))
	frame_end(&sig, sat)
	testing.expect(t, session_input(to_a, sig[:]))
	// Then a frame on b's session that answers in part and misses in part, so is rolled back.
	forget(relay, r)
	want := make([dynamic]byte, context.temp_allocator)
	wat := frame_begin(&want, .Want)
	write_u8(&want, 0)
	write_varint(&want, 2)
	write_pair(&want, rows[len(rows) - 1])
	write_varint(&want, 1)
	write_u8(&want, u8(Kind.Value))
	write_u8(&want, 0)
	write_stamp(&want, Stamp{s.now + 100, 2})
	write_pair(&want, rows[0])
	write_varint(&want, 1)
	write_u8(&want, u8(Kind.Value))
	write_u8(&want, 0)
	write_stamp(&want, Stamp{1, 1})
	frame_end(&want, wat)
	_ = session_input(to_b, want[:])
	out := session_queued(to_b)
	rd := Reader{buf = out}
	whole := true
	for rd.pos < len(rd.buf) && !rd.bad {
		size := read_varint(&rd)
		frame := read_take(&rd, int(size))
		whole &&= len(frame) > 0 && frame[0] != 0
	}
	ok := session_input(s.links[1].a, out)
	session_sent(to_b, len(out))
	sim_settle(&s)
	scan := row_scan(&b.node.store, small_row)
	_, has := row_next(&b.node.store, &scan)
	testing.expectf(t, ok && whole && !rd.bad && has, "frames whole %v, b has the change %v", whole && !rd.bad, has)
}

// A store not yet held to its roster resumes with it, whatever roster.old says: the one before it, which says what
// it changed; or the same one, which says nothing, as hosts once kept it at every start.
@(test)
review_resume_with_the_same_roster_before :: proc(t: ^testing.T) {
	mine, root: Key32
	for i in 0 ..< 32 {
		mine[i], root[i] = byte(i + 1), byte(i * 5 + 2)
	}
	for same in ([]bool{false, true}) {
		keys: Keyring
		keyring_init(&keys, mine)
		defer keyring_destroy(&keys)
		none: Roster
		d := draft_from(&none, 1 << 16)
		home := draft_scope(&d)
		draft_grant(&d, keys.device, keys.signer, home, {.Write}).owner = true
		first, ok := roster_sign(&keys, root, &d, context.temp_allocator)
		testing.expect(t, ok)
		was, parsed := roster_parse(first, ed25519_public(root))
		testing.expect(t, parsed)
		defer roster_destroy(&was)
		next := draft_from(&was, 2 << 16)
		draft_scope(&next)
		second, ok2 := roster_sign(&keys, root, &next, context.temp_allocator)
		testing.expect(t, ok2)
		m: Memory_Disk
		defer memory_disk_destroy(&m)
		n: Node
		testing.expect(t, node_init(&n, memory_disk(&m), ed25519_public(root), &keys, true))
		defer node_destroy(&n)
		before := second if same else first
		testing.expectf(t, node_resume(&n, before, second), "same %v: not resumed", same)
		serial, _ := roster_claims(second, n.space)
		testing.expectf(t, n.roster.serial == serial, "same %v: resumed with %x, not %x", same, n.roster.serial, serial)
	}
}

@(private, thread_local)
reached: ^Session

// Calls a host makes on a session it has begun for them, before it is ready, as through a relay before the link is
// open, wait there until it is: what they say is then had after the roster that makes the other end ready, however
// much they say and in whatever order the pipe allows. None is lost, nor the session failed, for an honest caller.
@(test)
review_calls_said_before_ready_wait_for_it :: proc(t: ^testing.T) {
	for lanes in ([]bool{true, false}) {
		state := seeded(106)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
		defer sim_destroy(&s)
		sim_level(&s)
		a, b := s.nodes[0], s.nodes[1]
		testing.expect(t, test_amend(&s, a, proc(s: ^Sim, d: ^Draft) {_ = draft_scope(d)})) // so that b waits for it
		lane_called = 0
		b.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
			lane_called += 1
			return nil
		}
		sa := session_open(&a.node, .Calls, true, b.keys.device)
		sb := session_open(&b.node, .Calls, false, a.keys.device)
		defer session_close(sa)
		defer session_close(sb)
		next := [2]u64{2, 1}
		if lanes {
			sa.lane_data, sb.lane_data = &next[0], &next[1]
			for x in ([]^Session{sa, sb}) {
				x.lane_open = proc(data: rawptr, urgency: u8, after: u64) -> (id: u64, ok: bool) {
					next := (^u64)(data)
					id = next^
					next^ += 2
					return id, true
				}
			}
		}
		reached = sa
		a.node.host.reach = proc(_: rawptr, _: Key32) -> ^Session {return reached}
		body := make([]byte, CALL_WINDOW, context.temp_allocator)
		calls :: 17 // more than MAX_FRAME, all told
		for _ in 0 ..< calls {
			testing.expect(t, node_call_method(&a.node, b.keys.device, 1, "ping", body, urgency = 1) != 0)
		}
		testing.expect(t, !sa.ready)
		// Each way, all of the session's own stream that is ready, then of each lane all that the pipe may deliver: once
		// what it comes after has been, and ahead of what the session says after that, as an urgent lane goes.
		said: [2]u64
		pass :: proc(from, to: ^Session, said: ^u64) {
			for l in session_lanes(from) {
				out := session_lane_output(from, l)
				if len(out) == 0 || l.after > said^ {
					continue
				}
				copied := make([]byte, len(out), context.temp_allocator)
				copy(copied, out)
				session_lane_sent(from, l, len(out))
				session_lane_input(to, l.id, l.urgency, copied)
			}
			out := session_output(from)
			copied := make([]byte, len(out), context.temp_allocator)
			copy(copied, out)
			session_sent(from, len(out))
			said^ += u64(len(out))
			session_input(to, copied)
		}
		for _ in 0 ..< 6 {
			pass(sa, sb, &said[0])
			pass(sb, sa, &said[1])
			pass(sa, sb, &said[0]) // what a's own stream said lets its lanes go
			// Nothing of an honest caller's ever waits on a lane for the session to be ready: what makes it so is had first.
			testing.expectf(t, sb.lane_held == 0, "lanes %v: %d bytes waiting on lanes", lanes, sb.lane_held)
		}
		testing.expectf(t, sb.fault == .None && sa.fault == .None, "lanes %v: b's end %v, a's %v", lanes, sb.fault, sa.fault)
		testing.expectf(t, sb.ready && sa.ready, "lanes %v: ready: a's end %v, b's %v", lanes, sa.ready, sb.ready)
		testing.expectf(t, lane_called == calls, "lanes %v: %d of %d calls taken", lanes, lane_called, calls)
	}
}

// A watch asked for again while its comparison is on its way begins another, under another name: the watcher's reply to
// the one before, still to come, says nothing of the one now. Taken for it, it would have the window, as asked for
// now, said to be level with none of what it now covers sent. (Neon 2's review, on main since #19.)
@(test)
review_a_reply_to_a_comparison_begun_again_goes_for_nothing :: proc(t: ^testing.T) {
	state := seeded(140)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 20 {
		sim_put(&s, x, u64(i))
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_drain(ui)
	// The client says it holds something of the window, not what this end holds: they compare.
	watch :: proc(t: ^testing.T, ui: ^Session, lo, hi: Key) -> (name: u64) {
		f: [dynamic]byte
		defer delete(f)
		at := frame_begin(&f, .Watch)
		write_varint(&f, 7)
		flags := Watch_Flags{data = true, known = true}
		write_u8(&f, u8(flags))
		write_key(&f, lo)
		write_key(&f, hi)
		write_varint(&f, 0)
		write_varint(&f, 1)
		write_pair(&f, Print{1, 2})
		frame_end(&f, at)
		testing.expect(t, session_input(ui, f[:]))
		r := Reader{buf = sim_said(ui)}
		for r.pos < len(r.buf) && !r.bad {
			frame := read_bytes(&r)
			if Message(frame[0]) == .Recon {
				g := Reader{buf = frame[1:]}
				name = read_varint(&g) >> 1
			}
		}
		testing.expect(t, name != 0, "nothing was compared: the test does not test")
		return
	}
	// A reply that agrees with everything; and whether the window was then said to be level.
	agree :: proc(t: ^testing.T, ui: ^Session, name: u64, lo: Key) -> (level: bool) {
		f: [dynamic]byte
		defer delete(f)
		at := frame_begin(&f, .Recon)
		write_varint(&f, name << 1)
		write_key(&f, lo)
		frame_end(&f, at)
		testing.expect(t, session_input(ui, f[:]))
		r := Reader{buf = sim_said(ui)}
		for r.pos < len(r.buf) && !r.bad {
			frame := read_bytes(&r)
			if Message(frame[0]) == .Synced {
				g := Reader{buf = frame[1:]}
				level ||= read_varint(&g) == 7 && !Synced_Flags(read_u8(&g)).restart
			}
		}
		return
	}
	one := watch(t, ui, list_lo(list), {list[0], list[1], 10, 0, 0})
	two := watch(t, ui, list_lo(list), list_hi(list)) // before the client has replied to the first
	testing.expect(t, one != two, "the comparison begun again is called as the one before")
	testing.expect(t, !agree(t, ui, one, list_lo(list)), "the window was said to be level by a reply to what it was before")
	testing.expect(t, agree(t, ui, two, list_lo(list)), "the window was not said to be level by a reply to what it is")
}

// Cells a partial replica holds of a row it has no placement of are seen by nobody, and compared by nobody; once the
// placement comes, and they are seen, they may be what no full replica holds (who gave them lost them since). Told to
// its full peers only as a change, they are lost should that change be missed, as by a session that fell off a ring of
// changes it took more of at once than it holds: the outbox names the row, and offers it until it is acknowledged.
// (The crash sweep's network_converges seed 2800023 and network_converges_through_slow_relays seed 70200093.)
@(test)
review_cells_seen_once_placed_reach_a_full_replica :: proc(t: ^testing.T) {
	state := seeded(138)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 8)
	defer sim_destroy(&s)
	f, gone, p := s.nodes[0], s.nodes[1], s.nodes[2]
	// A row on the full replica, among more than the partial one's ring holds changes of.
	row := node_id(&f.node, 1)
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	testing.expect(t, node_write(&f.node, {{row, PLACE, .Place, node_stamp(&f.node), body[:]}, {row, DATA, .Value, node_stamp(&f.node), transmute([]byte)string("v")}}))
	for i in 1 ..< 40 {
		sim_put(&s, f, u64(i))
	}
	// A piece of it, written elsewhere, that the partial one was given alone, and that whoever wrote it no longer holds.
	stamp := node_stamp(&gone.node)
	testing.expect(t, node_write(&gone.node, {{row, DATA + 9, .Piece, stamp, transmute([]byte)string("p")}}))
	piece, ok := store_cell(&gone.node.store, row, DATA + 9, .Piece, stamp)
	testing.expect(t, ok)
	testing.expect_value(t, store_commit(&p.node.store, {piece}, origin = 99), 1)
	testing.expect_value(t, row_places(&p.node.store, row).count, 0)
	// The partial one looks at the list: the row comes to it, and with it, what it held of it is seen.
	sim_link(&s, 2, 0)
	sim_settle(&s)
	ui := sim_client(&s, p)
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	sim_drain(ui)
	sim_settle(&s)
	testing.expect(t, row_places(&p.node.store, row).count > 0, "the row never came to the partial replica: the test does not test")
	_, held := tree_get(&f.node, f.node.cells, cell_key(row, DATA + 9, .Piece, stamp))
	testing.expect(t, held, "the full replica never had what the partial one came to see")
	testing.expect(t, p.node.outbox.root == 0, "what the full replica took is still offered")
}

// However many rows are seen at once so, each is named in the outbox once, and let go of as soon as a full replica
// acknowledges it: the outbox holds no more than the rows seen, and nothing once they are taken.
@(test)
review_rows_seen_at_once_are_let_go_of_once_taken :: proc(t: ^testing.T) {
	state := seeded(139)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 8)
	defer sim_destroy(&s)
	f, gone, p := s.nodes[0], s.nodes[1], s.nodes[2]
	ROWS :: 500
	rows := make([]Id, ROWS, context.temp_allocator)
	stamps := make([]Stamp, ROWS, context.temp_allocator)
	for i in 0 ..< ROWS {
		rows[i] = node_id(&f.node, 1)
		body: [24]byte
		put_u64(body[:], 1 << 32 | 5)
		put_u64(body[8:], 5)
		put_u64(body[16:], u64(i))
		testing.expect(t, node_write(&f.node, {{rows[i], PLACE, .Place, node_stamp(&f.node), body[:]}}))
		stamps[i] = node_stamp(&gone.node)
		testing.expect(t, node_write(&gone.node, {{rows[i], DATA + 9, .Piece, stamps[i], transmute([]byte)string("p")}}))
		piece, _ := store_cell(&gone.node.store, rows[i], DATA + 9, .Piece, stamps[i])
		testing.expect_value(t, store_commit(&p.node.store, {piece}, origin = 99), 1)
	}
	held :: proc(x: ^Sim_Node) -> int {
		return tree_prefix(&x.node, x.node.outbox, KEY_MAX).count
	}
	testing.expect_value(t, held(p), 0)
	sim_link(&s, 2, 0)
	sim_settle(&s)
	ui := sim_client(&s, p)
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	most := 0
	for round in 0 ..< 10_000 {
		busy := false
		for l in s.links {
			busy |= sim_pass(&s, l.a, l.b, l.lanes, 0)
			most = max(most, held(p))
			busy |= sim_pass(&s, l.b, l.a, l.lanes, 1)
			most = max(most, held(p))
		}
		sim_drain(ui)
		if store_unsynced(&p.node.store) || store_unsynced(&f.node.store) {
			node_sync(&p.node)
			node_sync(&f.node)
			busy = true
		}
		if !busy {
			break
		}
		testing.expect(t, round < 9_999, "it never settles")
	}
	testing.expectf(t, most > 0 && most <= ROWS, "the outbox came to name %d rows, of %d seen", most, ROWS)
	testing.expect_value(t, held(p), 0)
	for i in 0 ..< ROWS {
		_, ok := tree_get(&f.node, f.node.cells, cell_key(rows[i], DATA + 9, .Piece, stamps[i]))
		testing.expectf(t, ok, "row %d's piece never reached the full replica", i)
		if !ok {
			break
		}
	}
}

// Cells a partial replica held of a row before it was placed, and then lost power before a full replica took them: the
// outbox it named the row in is as it was last written down, before, and replay names the row again, as the store
// opens, once there is a roster to judge it by. Without that, only a client asking for the window again would have it
// compared, and found. (Claude reviewer's review of #88 at 5433fd0.)
@(test)
cells_seen_then_lost_to_a_crash_are_offered_again :: proc(t: ^testing.T) {
	for rewatch in ([]bool{true, false}) {
		state := seeded(138)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 8)
		defer sim_destroy(&s)
		f, gone, p := s.nodes[0], s.nodes[1], s.nodes[2]
		row := node_id(&f.node, 1)
		body: [24]byte
		put_u64(body[:], 1 << 32 | 5)
		put_u64(body[8:], 5)
		testing.expect(t, node_write(&f.node, {{row, PLACE, .Place, node_stamp(&f.node), body[:]}, {row, DATA, .Value, node_stamp(&f.node), transmute([]byte)string("v")}}))
		for i in 1 ..< 40 {
			sim_put(&s, f, u64(i))
		}
		stamp := node_stamp(&gone.node)
		testing.expect(t, node_write(&gone.node, {{row, DATA + 9, .Piece, stamp, transmute([]byte)string("p")}}))
		piece, ok := store_cell(&gone.node.store, row, DATA + 9, .Piece, stamp)
		testing.expect(t, ok)
		testing.expect_value(t, store_commit(&p.node.store, {piece}, origin = 99), 1)
		testing.expect(t, store_sync(&p.node.store) && store_checkpoint(&p.node.store)) // the orphan, checkpointed
		sim_link(&s, 2, 0)
		sim_settle(&s)
		ui := sim_client(&s, p)
		list := List{1 << 32 | 5, 5}
		sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
		// Until the row is placed at the partial replica, and no further.
		placed := false
		for round := 0; round < 1000 && !placed; round += 1 {
			for l in s.links {
				sim_pass(&s, l.a, l.b, l.lanes, 0)
				if placed = row_places(&p.node.store, row).count > 0; placed {
					break
				}
				sim_pass(&s, l.b, l.a, l.lanes, 1)
				if placed = row_places(&p.node.store, row).count > 0; placed {
					break
				}
			}
			sim_drain(ui)
		}
		testing.expect(t, placed, "the row never came to the partial replica: the test does not test")
		// Power lost: the log as synced, and nothing checkpointed since the orphan.
		testing.expect(t, store_sync(&p.node.store))
		session_close(ui)
		for len(s.links) > 0 {
			sim_cut(&s, 0)
		}
		node_destroy(&p.node)
		p.ui = nil
		keyring_destroy(&p.keys)
		keyring_init(&p.keys, p.secret)
		if p.kept != nil {
			testing.expect(t, keyring_load(&p.keys, p.kept))
		}
		sim_boot(&s, p)
		_, kept := tree_get(&p.node, p.node.outbox, {row[0], row[1], 0, 0, 0})
		testing.expect(t, kept, "replay did not name the row again")
		sim_link(&s, 2, 0)
		sim_settle(&s)
		if rewatch {
			again := sim_client(&s, p)
			sim_watch(again, 1, list_lo(list), list_hi(list), 0, {data = true})
			sim_settle(&s)
			sim_drain(again)
			sim_settle(&s)
			session_close(again)
		}
		sim_settle(&s)
		_, held := tree_get(&f.node, f.node.cells, cell_key(row, DATA + 9, .Piece, stamp))
		testing.expectf(t, held, "rewatch %v: the full replica never came to hold what the partial one did", rewatch)
		testing.expectf(t, p.node.outbox.root == 0, "rewatch %v: what the full replica took is still offered", rewatch)
	}
}

// Cells held so of a scope that is not signed, which the partial replica may not write: no peer would take them from
// it, and no full replica may ever hold them by it. They are let go of as the row is placed, rather than kept as what
// the partial replica alone holds; what of them a full replica holds comes again, as the rest of the row does. (A state
// no real roster makes, live: Write is taken away here in memory, on both sides. A roster that takes the grant away
// rotates the scope's key, and then nothing of the scope is taken at all. So this holds the rule as defence in depth;
// cells_seen_then_revoked_and_lost_to_a_crash_are_let_go_of is the way real rosters reach it.)
@(test)
cells_seen_that_none_would_take_are_let_go_of :: proc(t: ^testing.T) {
	state := seeded(142)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 8)
	defer sim_destroy(&s)
	f, gone, p := s.nodes[0], s.nodes[1], s.nodes[2]
	row := node_id(&f.node, 1)
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	testing.expect(t, node_write(&f.node, {{row, PLACE, .Place, node_stamp(&f.node), body[:]}, {row, DATA, .Value, node_stamp(&f.node), transmute([]byte)string("v")}}))
	// Two pieces it was given alone: one the full replica holds, and one nobody else does.
	held_stamp := node_stamp(&f.node)
	testing.expect(t, node_write(&f.node, {{row, DATA + 9, .Piece, held_stamp, transmute([]byte)string("h")}}))
	gone.node.now, gone.node.clock = f.node.now, max(gone.node.clock, f.node.clock) // nothing is older than its row
	lone_stamp := node_stamp(&gone.node)
	testing.expect(t, node_write(&gone.node, {{row, DATA + 9, .Piece, lone_stamp, transmute([]byte)string("p")}}))
	for x in ([]struct {
			from:  ^Sim_Node,
			stamp: Stamp,
		}{{f, held_stamp}, {gone, lone_stamp}}) {
		c, ok := store_cell(&x.from.node.store, row, DATA + 9, .Piece, x.stamp)
		testing.expect(t, ok)
		testing.expect_value(t, store_commit(&p.node.store, {c}, origin = 99), 1)
	}
	// Scope 1 is not signed; and the partial replica may read it, not write it.
	info := roster_scope(&p.node.roster, 1)
	testing.expect(t, info != nil && .Signed not_in info.flags)
	for x in ([]^Sim_Node{p, f}) { // as it says, and as the full replica takes it
		m := roster_member(&x.node.roster, p.keys.device)
		for &g in m.grants {
			if g.scope == 1 {
				g.rights -= {.Write}
			}
		}
	}
	testing.expect(t, !node_may_write(&p.node, 1))
	sim_link(&s, 2, 0)
	sim_settle(&s)
	ui := sim_client(&s, p)
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	sim_drain(ui)
	sim_settle(&s)
	testing.expect(t, row_places(&p.node.store, row).count > 0, "the row never came to the partial replica: the test does not test")
	_, lone := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, lone_stamp))
	_, held := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, held_stamp))
	testing.expect(t, !lone, "the partial replica holds what no full replica ever may")
	testing.expect(t, held, "what the full replica holds of it did not come again")
	testing.expect(t, p.node.outbox.root == 0, "what nobody would take is offered")
	_, f_lone := tree_get(&f.node, f.node.cells, cell_key(row, DATA + 9, .Piece, lone_stamp))
	testing.expect(t, !f_lone, "the full replica took what the partial one may not give")
}

// And where the placement came alone, as a change that takes the row to be held already: what of the cells let go of its
// sender holds, it is asked for, and sends again; what it does not hold is not had again. (As above, a state only
// memory makes.)
@(test)
cells_seen_that_none_would_take_by_a_change_are_asked_for :: proc(t: ^testing.T) {
	state := seeded(143)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	f, gone, p := s.nodes[0], s.nodes[1], s.nodes[2]
	row := node_id(&f.node, 1)
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	place_stamp := node_stamp(&f.node)
	testing.expect(t, node_write(&f.node, {{row, PLACE, .Place, place_stamp, body[:]}}))
	held_stamp := node_stamp(&f.node)
	testing.expect(t, node_write(&f.node, {{row, DATA + 9, .Piece, held_stamp, transmute([]byte)string("h")}}))
	gone.node.now, gone.node.clock = f.node.now, max(gone.node.clock, f.node.clock) // nothing is older than its row
	lone_stamp := node_stamp(&gone.node)
	testing.expect(t, node_write(&gone.node, {{row, DATA + 9, .Piece, lone_stamp, transmute([]byte)string("p")}}))
	for x in ([]struct {
			from:  ^Sim_Node,
			stamp: Stamp,
		}{{f, held_stamp}, {gone, lone_stamp}}) {
		c, ok := store_cell(&x.from.node.store, row, DATA + 9, .Piece, x.stamp)
		testing.expect(t, ok)
		testing.expect_value(t, store_commit(&p.node.store, {c}, origin = 99), 1)
	}
	for x in ([]^Sim_Node{p, f}) {
		m := roster_member(&x.node.roster, p.keys.device)
		for &g in m.grants {
			if g.scope == 1 {
				g.rights -= {.Write}
			}
		}
	}
	sim_link(&s, 2, 0)
	sim_settle(&s)
	// The placement alone, from the full replica, as a change would bring it.
	place, ok := store_cell(&f.node.store, row, PLACE, .Place, place_stamp)
	testing.expect(t, ok)
	testing.expect_value(t, node_commit(&p.node, {place}, s.links[0].a), 1)
	sim_settle(&s)
	_, lone := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, lone_stamp))
	_, held := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, held_stamp))
	testing.expect(t, !lone, "the partial replica holds what no full replica ever may")
	testing.expect(t, held, "what the full replica holds of it was not asked for again")
}

// What replay finds so, in a scope the partial replica may not write, is let go of whole: which of those cells came
// again with the placement it cannot tell. So the first full replica it reaches is asked for the row, as holding the rest,
// and what of them that one holds comes again. (Claude reviewer's re-check of #88 at 9242f67. A quick check of what
// node_take does, Write taken away in memory: see cells_seen_then_revoked_and_lost_to_a_crash_are_let_go_of for real.)
@(test)
cells_let_go_of_on_replay_are_asked_for :: proc(t: ^testing.T) {
	state := seeded(142)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 8)
	defer sim_destroy(&s)
	f, gone, p := s.nodes[0], s.nodes[1], s.nodes[2]
	row := node_id(&f.node, 1)
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	testing.expect(t, node_write(&f.node, {{row, PLACE, .Place, node_stamp(&f.node), body[:]}, {row, DATA, .Value, node_stamp(&f.node), transmute([]byte)string("v")}}))
	held_stamp := node_stamp(&f.node)
	testing.expect(t, node_write(&f.node, {{row, DATA + 9, .Piece, held_stamp, transmute([]byte)string("h")}}))
	gone.node.now, gone.node.clock = f.node.now, max(gone.node.clock, f.node.clock) // nothing is older than its row
	lone_stamp := node_stamp(&gone.node)
	testing.expect(t, node_write(&gone.node, {{row, DATA + 9, .Piece, lone_stamp, transmute([]byte)string("p")}}))
	for x in ([]struct {
			from:  ^Sim_Node,
			stamp: Stamp,
		}{{f, held_stamp}, {gone, lone_stamp}}) {
		c, ok := store_cell(&x.from.node.store, row, DATA + 9, .Piece, x.stamp)
		testing.expect(t, ok)
		testing.expect_value(t, store_commit(&p.node.store, {c}, origin = 99), 1)
	}
	for x in ([]^Sim_Node{p, f}) {
		m := roster_member(&x.node.roster, p.keys.device)
		for &g in m.grants {
			if g.scope == 1 {
				g.rights -= {.Write}
			}
		}
	}
	sim_link(&s, 2, 0)
	sim_settle(&s)
	ui := sim_client(&s, p)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	sim_drain(ui)
	sim_settle(&s)
	session_close(ui)
	sim_settle(&s)
	held := cell_key(row, DATA + 9, .Piece, held_stamp)
	// What replay finds as the placement is applied again, dealt with as node_take does once there is a roster.
	node_revealed(&p.node, {held, cell_key(row, DATA + 9, .Piece, lone_stamp)})
	_, kept := tree_get(&p.node, p.node.cells, held)
	testing.expect(t, !kept, "nothing was let go of: the test does not test")
	// And the full replica reached again.
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_link(&s, 2, 0)
	sim_settle(&s)
	_, again := tree_get(&p.node, p.node.cells, held)
	testing.expect(t, again, "the partial replica places the row but lacks a piece the full replica holds")
	testing.expect(t, len(p.node.rewant) == 0, "what was asked for is still to be asked")
}

// With real rosters, the one way a partial replica comes to hold cells it held before their row was placed in a scope
// that is not signed and that it may not write: its grant there revoked, the roster kept (as node_take keeps it first),
// and power lost before the checkpoint after it, the reveal not yet checkpointed. Replay then finds them under the
// revoking roster: they are let go of, the row is wanted of the first full replica reached, and nothing a full replica
// holds is lost. (Live, the revoking roster takes the scope's key with it, and cell_welcome refuses every cell of it.)
@(test)
cells_seen_then_revoked_and_lost_to_a_crash_are_let_go_of :: proc(t: ^testing.T) {
	state := seeded(142)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 8)
	defer sim_destroy(&s)
	f, gone, p := s.nodes[0], s.nodes[1], s.nodes[2]
	row := node_id(&f.node, 1)
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	testing.expect(t, node_write(&f.node, {{row, PLACE, .Place, node_stamp(&f.node), body[:]}, {row, DATA, .Value, node_stamp(&f.node), transmute([]byte)string("v")}}))
	held_stamp := node_stamp(&f.node)
	testing.expect(t, node_write(&f.node, {{row, DATA + 9, .Piece, held_stamp, transmute([]byte)string("h")}}))
	gone.node.now, gone.node.clock = f.node.now, max(gone.node.clock, f.node.clock)
	lone_stamp := node_stamp(&gone.node)
	testing.expect(t, node_write(&gone.node, {{row, DATA + 9, .Piece, lone_stamp, transmute([]byte)string("p")}}))
	for x in ([]struct {
			from:  ^Sim_Node,
			stamp: Stamp,
		}{{f, held_stamp}, {gone, lone_stamp}}) {
		c, ok := store_cell(&x.from.node.store, row, DATA + 9, .Piece, x.stamp)
		testing.expect(t, ok)
		testing.expect_value(t, store_commit(&p.node.store, {c}, origin = 99), 1)
	}
	testing.expect(t, store_sync(&p.node.store) && store_checkpoint(&p.node.store))
	// The roster that ends the partial replica's grant in scope 1, which it stays a member by scope 2.
	f.node.now = sim_now(&s, f)
	d := draft_from(&f.node.roster, max(f.node.clock, f.node.now << 16))
	d.random = sim_random
	draft_revoke(&d, p.keys.device, 1)
	bytes, signed := roster_sign(&f.keys, s.root, &d)
	defer delete(bytes)
	testing.expect(t, signed)
	sim_link(&s, 2, 0)
	sim_settle(&s)
	ui := sim_client(&s, p)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	// Placed, and its cells seen, while it may still write.
	sim_settle(&s)
	sim_drain(ui)
	sim_settle(&s)
	placed := row_places(&p.node.store, row).count > 0
	// The roster kept, as node_take keeps it first, and power lost before the checkpoint after it.
	delete(p.roster_old)
	p.roster_old = p.roster
	p.roster = slice.clone(bytes)
	_, live_lone := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, lone_stamp))
	_, live_held := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, held_stamp))
	// Power lost: the log synced, nothing checkpointed since the orphans; the revoking roster kept.
	testing.expect(t, store_sync(&p.node.store))
	session_close(ui)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	node_destroy(&p.node)
	p.ui = nil
	keyring_destroy(&p.keys)
	keyring_init(&p.keys, p.secret)
	if p.kept != nil {
		testing.expect(t, keyring_load(&p.keys, p.kept))
	}
	sim_boot(&s, p)
	_, boot_held := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, held_stamp))
	rewant := len(p.node.rewant)
	revoked := !node_may_write(&p.node, 1)
	sim_link(&s, 2, 0)
	sim_settle(&s)
	_, end_held := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, held_stamp))
	_, end_lone := tree_get(&p.node, p.node.cells, cell_key(row, DATA + 9, .Piece, lone_stamp))
	_, f_lone := tree_get(&f.node, f.node.cells, cell_key(row, DATA + 9, .Piece, lone_stamp))
	_, f_held := tree_get(&f.node, f.node.cells, cell_key(row, DATA + 9, .Piece, held_stamp))
	testing.expect(t, placed && live_lone && live_held, "the row never came, or was not whole: the test does not test")
	testing.expect(t, revoked && !boot_held && rewant == 1, "replay under the revoking roster did not let go of the row's cells, and want it")
	testing.expect(t, !end_held && !end_lone, "the partial replica holds cells of a scope it no longer has")
	testing.expect(t, f_held && f_lone, "a full replica lost what it held")
}

@(private = "file", thread_local)
signalled: struct {
	links, plain: int,
}

// A member passes another a signal only where both hold what its kind needs in a scope they share: .Call for a link's
// packet, which carries calls, and any right for a plain one, which asks for a direct link. A member only in a scope of
// its own reaches nobody else's host with either, the relay passing on neither, nor the other taking either
// from a relay that did; and those who share a scope go on as before (Neon 3, relay #5).
@(test)
review_signals_only_between_who_share :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 4, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	// b is the third: not the owner nor an admin, who hold every scope, so it shares nothing with c.
	a, b, c, relay := s.nodes[0], s.nodes[2], s.nodes[3], s.nodes[4]
	for i in 0 ..< 4 {
		sim_link(&s, i, 4)
	}
	sim_settle(&s)
	// c may now only read and write in a scope of its own, which b is not in.
	a.node.now = sim_now(&s, a)
	d := draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
	d.random = sim_random
	own := draft_scope(&d)
	draft_revoke(&d, c.keys.device, 0)
	draft_grant(&d, c.keys.device, c.keys.signer, own, {.Read, .Write}) // no .Call: and none shared with b
	roster, signed := roster_sign(&a.keys, s.root, &d)
	defer delete(roster)
	testing.expect(t, signed)
	testing.expect(t, node_adopt(&a.node, roster))
	for _ in 0 ..< 3 {
		sim_settle(&s) // and all hear of it
	}
	for x in s.nodes {
		testing.expectf(t, x.node.roster.serial == a.node.roster.serial, "a node has not heard of the roster")
	}
	testing.expect(t, signal_allowed(&relay.node, a.keys.device, b.keys.device, .Link), "a and b may not call")
	testing.expect(t, !signal_allowed(&relay.node, c.keys.device, b.keys.device, .Link))
	testing.expect(t, !signal_allowed(&relay.node, c.keys.device, b.keys.device, .Plain))
	b.node.host.link = proc(_: rawptr, _: u32, _: Key32, _: []byte) {signalled.links += 1}
	b.node.host.signal = proc(_: rawptr, _: Key32, _: []byte) {signalled.plain += 1}
	signalled = {}
	at_relay := proc(relay: ^Sim_Node, from: ^Sim_Node) -> ^Session {
		for x in relay.node.sessions {
			if x.peer == from.keys.device && x.ready {
				return x
			}
		}
		return nil
	}
	signal :: proc(to: Key32, kind: Post, blob: []byte) -> []byte {
		to := to
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Signal)
		append(&w, ..to[:])
		write_u8(&w, u8(kind))
		append(&w, ..blob)
		frame_end(&w, at)
		return w[:]
	}
	knock := []byte{0, 0x41, 1, 2, 3, 4}
	// c's, through the relay: passed on to nobody.
	from_c := at_relay(relay, c)
	testing.expect(t, from_c != nil)
	to_b := at_relay(relay, b)
	if from_c != nil && to_b != nil {
		testing.expect(t, session_input(from_c, signal(b.keys.device, .Link, knock)))
		queued := len(to_b.out)
		testing.expect(t, session_input(from_c, signal(b.keys.device, .Plain, make([]byte, 64, context.temp_allocator))))
		testing.expectf(t, len(to_b.out) == queued, "the relay passed c's plain signal on to b: %d bytes", len(to_b.out) - queued)
	}
	sim_settle(&s)
	testing.expectf(t, signalled.links == 0 && signalled.plain == 0, "c reached b: %d link packets, %d signals", signalled.links, signalled.plain)
	// And from a relay that passed them on regardless, b takes neither.
	for x in b.node.sessions {
		if x.peer_relay && x.ready {
			w := make([dynamic]byte, context.temp_allocator)
			at := frame_begin(&w, .Signal)
			append(&w, ..c.keys.device[:])
			write_u8(&w, u8(Post.Link))
			append(&w, ..knock)
			frame_end(&w, at)
			testing.expect(t, session_input(x, w[:]))
		}
	}
	testing.expectf(t, signalled.links == 0, "b took a link's packet from c, passed on by a relay: %d", signalled.links)
	// a's still reach b.
	from_a := at_relay(relay, a)
	testing.expect(t, from_a != nil)
	if from_a != nil {
		testing.expect(t, session_input(from_a, signal(b.keys.device, .Link, knock)))
	}
	sim_settle(&s)
	testing.expectf(t, signalled.links == 1, "a's link packet to b, which they may pass each other: %d", signalled.links)
}

// Before its Hello, a peer that has finished a handshake with a key of its own may say a frame no longer than MAX_HELLO,
// and no more is held of what it says: not a frame of MAX_FRAME, which a relay's Durable Object, whose memory never
// shrinks, held for good, 17 such sockets past its 128 MiB (Neon 3). A Hello with a credential of some kilobytes, as a
// signed token is, is taken.
@(test)
review_nothing_held_before_hello :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	relay := s.nodes[2]
	stranger: Key32
	crypto.rand_bytes(stranger[:])
	big := session_open(&relay.node, .Peer, false, stranger)
	head := make([dynamic]byte, context.temp_allocator)
	write_varint(&head, 1 << 20) // a frame of a mebibyte, its head alone
	append(&head, u8(Message.Hello))
	took := session_input(big, head[:])
	testing.expectf(t, !took && big.closing, "a frame of a mebibyte said before any Hello was waited for")
	testing.expectf(t, len(big.input) <= MAX_HELLO, "%d bytes held before any Hello", len(big.input))
	session_close(big)

	// And a Hello whose credential is 4 KiB is taken whole, though it comes a byte at a time.
	hello := session_open(&relay.node, .Peer, false, stranger)
	defer session_close(hello)
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Hello)
	write_u8(&w, VERSION)
	write_u8(&w, 0)
	append(&w, ..relay.node.space[:])
	write_varint(&w, 0)
	write_bytes(&w, make([]byte, 4 << 10, context.temp_allocator))
	frame_end(&w, at)
	for i in 0 ..< len(w) {
		testing.expect(t, session_input(hello, w[i:][:1]))
	}
	testing.expect(t, hello.greeted, "a Hello with a credential of 4 KiB was not taken")
}

// What sixteen strangers' sessions hold, between them, at a relay: each finishes a handshake with a key of its own, as
// anyone may, and says a Hello; then either a roster it says is newer than the relay's, 4 MiB less a byte of it, which
// never comes whole (A), or, its credential being judged meanwhile, 4 MiB of whatever (B). Held, each 8 MiB, they took a
// relay's Durable Object from 4.56 to 131.81 MiB of its 128 (Neon 3). And a Hello of exactly MAX_HELLO is taken.
@(test)
review_strangers_hold_little_in_all :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, relay := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	testing.expect(t, relay.node.roster.serial != 0, "the relay has no roster")
	hello :: proc(w: ^[dynamic]byte, space: Key32, promised: u64, credential: int) {
		space := space
		at := frame_begin(w, .Hello)
		write_u8(w, VERSION)
		write_u8(w, 0)
		append(w, ..space[:])
		write_varint(w, promised)
		write_bytes(w, make([]byte, credential, context.temp_allocator))
		frame_end(w, at)
	}
	held :: proc(n: ^Node) -> (all: int) {
		for x in n.sessions {
			all += cap(x.input)
		}
		return
	}
	for path in ([]string{"A", "B"}) {
		strangers := make([dynamic]^Session, context.temp_allocator)
		if path == "B" {
			relay.node.host.authenticate = proc(_: rawptr, _: ^Session, _: []byte) {} // judged, and no verdict yet
		}
		before := held(&relay.node)
		for _ in 0 ..< 16 {
			key: Key32
			crypto.rand_bytes(key[:])
			x := session_open(&relay.node, .Peer, false, key)
			append(&strangers, x)
			w := make([dynamic]byte, context.temp_allocator)
			hello(&w, relay.node.space, 1 << 60 if path == "A" else relay.node.roster.serial, 0)
			write_varint(&w, MAX_FRAME - 1)
			append(&w, u8(Message.Roster) if path == "A" else u8(Message.Watch))
			session_input(x, w[:])
			piece := make([]byte, 60 << 10, context.temp_allocator)
			for sent := 0; sent < MAX_FRAME - (60 << 10) && !x.closing; sent += len(piece) {
				session_input(x, piece)
			}
		}
		took := held(&relay.node) - before
		testing.expectf(t, took <= MAX_UNREADY_HELD + MAX_FRAME, "path %s: 16 strangers held %d MiB at the relay", path, took >> 20)
		for x in strangers {
			session_close(x)
		}
	}
	relay.node.host.authenticate = nil

	// A Hello of exactly MAX_HELLO, in pieces as a WebSocket's messages may be, is taken.
	key: Key32
	crypto.rand_bytes(key[:])
	x := session_open(&relay.node, .Peer, false, key)
	defer session_close(x)
	w := make([dynamic]byte, context.temp_allocator)
	hello(&w, relay.node.space, a.node.roster.serial, 0)
	extra := MAX_HELLO - (len(w) - 2) // to its length's two bytes, and its credential's own
	clear(&w)
	hello(&w, relay.node.space, a.node.roster.serial, extra - 2)
	r := Reader{buf = w[:]}
	n := read_varint(&r)
	testing.expectf(t, n == MAX_HELLO, "a Hello of %d, not MAX_HELLO", n)
	// All of it but its last byte, and then that: what is held meanwhile is longer than MAX_HELLO, by its head.
	session_input(x, w[:len(w) - 1])
	if !x.closing {
		session_input(x, w[len(w) - 1:])
	}
	// Taken, and the stranger then turned away as one the roster does not name: not refused as too long.
	testing.expectf(t, x.greeted && x.fault != .Malformed, "a Hello of exactly MAX_HELLO was not taken: %v", x.fault)
}

// A frame come in many pieces is copied as its room doubles, O(log n) times, not once a piece: one stranger whose
// credential is being judged says a Hello, a roster of nothing, and then 4000 pieces of a KiB, and its room had been
// grown, and all it held copied, at each of them (Neon 3).
@(test)
review_held_grows_by_doubling :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	relay := s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	relay.node.host.authenticate = proc(_: rawptr, _: ^Session, _: []byte) {} // judged, and no verdict yet
	defer relay.node.host.authenticate = nil
	key: Key32
	crypto.rand_bytes(key[:])
	x := session_open(&relay.node, .Peer, false, key)
	defer session_close(x)
	w := make([dynamic]byte, context.temp_allocator)
	space := relay.node.space
	at := frame_begin(&w, .Hello)
	write_u8(&w, VERSION)
	write_u8(&w, 0)
	append(&w, ..space[:])
	write_varint(&w, 1 << 60)
	write_bytes(&w, nil)
	frame_end(&w, at)
	write_varint(&w, 1)
	append(&w, u8(Message.Roster))
	session_input(x, w[:])
	piece := make([]byte, 1 << 10, context.temp_allocator)
	grown := 0
	for _ in 0 ..< 4000 {
		was := cap(x.input)
		if !session_input(x, piece) {
			break
		}
		grown += int(cap(x.input) != was)
	}
	testing.expectf(t, !x.closing, "a stranger saying 4000 KiB while judged was closed: %v", x.fault)
	testing.expectf(t, len(x.input) >= 4000 << 10, "%d bytes held, not the 4000 KiB said", len(x.input))
	testing.expectf(t, grown <= 40, "room grown %d times for 4000 pieces", grown)
	testing.expectf(t, cap(x.input) <= MAX_STALLED, "room of %d held", cap(x.input))
}

// A frame's head is no claim on room for all of it: three strangers saying, after a Hello, the 5 bytes that begin a
// roster of 4 MiB were each given 4 MiB of room, which filled MAX_UNREADY_HELD, and every roster uploaded after them
// was refused (Neon 3).
@(test)
review_headers_hold_no_room :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	relay := s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	begin :: proc(n: ^Node, length: int) -> ^Session {
		key: Key32
		crypto.rand_bytes(key[:])
		x := session_open(n, .Peer, false, key)
		w := make([dynamic]byte, context.temp_allocator)
		space := n.space
		at := frame_begin(&w, .Hello)
		write_u8(&w, VERSION)
		write_u8(&w, 0)
		append(&w, ..space[:])
		write_varint(&w, 1 << 60)
		write_bytes(&w, nil)
		frame_end(&w, at)
		write_varint(&w, u64(length))
		append(&w, u8(Message.Roster))
		session_input(x, w[:])
		return x
	}
	strangers: [3]^Session
	for &x in strangers {
		x = begin(&relay.node, MAX_FRAME - 1)
		testing.expectf(t, !x.closing, "a stranger's 5 bytes refused: %v", x.fault)
	}
	defer for x in strangers {
		session_close(x)
	}
	// A roster of a MiB, half of it come, is still waited for.
	up := begin(&relay.node, 1 << 20)
	defer session_close(up)
	session_input(up, make([]byte, 512 << 10, context.temp_allocator))
	testing.expectf(t, !up.closing, "a roster upload after three strangers' 5 bytes refused: %v", up.fault)
	for x in strangers {
		testing.expectf(t, cap(x.input) < 64 << 10, "5 bytes given room of %d", cap(x.input))
	}
}

// Relay #7: a revoked device whose unready session promised a serial higher than the revoking roster ends at once
// with .Denied and is not sent the new roster; a newly admitted/unknown device with a higher promised serial still
// waits for the roster it is bringing.
@(test)
review_revoked_unready_high_promised_ends_at_once :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[2], s.nodes[3]
	sim_link(&s, 0, 3)
	sim_link(&s, 2, 3)
	sim_settle(&s)

	// Open two unready peer sessions at the relay, each promising a huge serial:
	// - rb: member b (soon to be revoked)
	// - rc: unknown device c (not in the roster, simulating a newly admitted peer bringing a newer roster)
	make_hello :: proc(space: Key32, promised: u64) -> []byte {
		space := space
		w := make([dynamic]byte, context.temp_allocator)
		at := frame_begin(&w, .Hello)
		write_u8(&w, VERSION)
		write_u8(&w, transmute(u8)Hello_Flags{full = true, took = true})
		append(&w, ..space[:])
		write_varint(&w, promised)
		write_bytes(&w, nil)
		frame_end(&w, at)
		return w[:]
	}
	rb := session_open(&relay.node, .Peer, false, b.keys.device)
	testing.expect(t, session_input(rb, make_hello(s.space, max(u64) - 1)))
	testing.expect(t, rb.greeted && rb.accepted && !rb.ready && !rb.closing)
	clear(&rb.out)

	unknown := Key32{0 = 0x42, 1 = 0x99}
	rc := session_open(&relay.node, .Peer, false, unknown)
	testing.expect(t, session_input(rc, make_hello(s.space, max(u64) - 1)))
	testing.expect(t, rc.greeted && rc.accepted && !rc.ready && !rc.closing)
	clear(&rc.out)

	// Revoke b in a new roster and adopt it at the relay.
	a.node.now = sim_now(&s, a)
	d := draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
	d.random = sim_random
	draft_revoke(&d, b.keys.device, 0)
	roster, signed := roster_sign(&a.keys, s.root, &d)
	defer delete(roster)
	testing.expect(t, signed)
	testing.expect(t, node_adopt(&relay.node, roster))

	testing.expectf(t, rb.closing && rb.fault == .Denied && !rb.ready, "revoked unready session lingered: closing=%v fault=%v ready=%v", rb.closing, rb.fault, rb.ready)
	// Check that rb.out did not get the new Roster frame (only Error(.Denied)).
	has_roster := false
	r := Reader{buf = rb.out[:]}
	for r.pos < len(r.buf) && !r.bad {
		n := read_varint(&r)
		if r.bad || n == 0 || r.pos + int(n) > len(r.buf) {
			break
		}
		if Message(r.buf[r.pos]) == .Roster {
			has_roster = true
		}
		r.pos += int(n)
	}
	testing.expectf(t, !has_roster, "revoked unready session was sent the new roster")

	// Unknown device c (not in roster at all) still waits for the newer roster it promised.
	testing.expectf(t, !rc.closing && rc.fault == .None && !rc.ready, "unknown peer bringing a newer roster was denied prematurely: closing=%v fault=%v", rc.closing, rc.fault)
}
