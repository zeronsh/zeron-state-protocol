#+build !js
package pipe

import "core:math/rand"
import "core:testing"

// Two links, the first's packets going where its Path says, the second's coming from where it is (or where someone on
// the path rewrites them to come from). What goes elsewhere than the second's address is counted and lost.
@(private = "file")
Moving :: struct {
	using n:   Net,
	path:      Path,
	at:        Address, // where the second link is
	seen_as:   Address, // where its packets seem to come from; `at` unless rewritten
	elsewhere: int, // bytes the first sent anywhere but `at`
	from_there: int, // bytes that seemed to come from somewhere it was not, to the first
	mute:      bool, // what the second sends goes nowhere
	queue:     [dynamic]Moved,
}

@(private = "file")
Moved :: struct {
	at:    Time,
	to:    int,
	from:  Address, // to the first: where it seems to come from; to the second: where it was sent
	bytes: [dynamic]byte,
}

@(private = "file")
moving_send :: proc(m: ^Moving, to: int, from: Address, packet: []byte) {
	x := Moved{at = m.now + m.delay, to = to, from = from}
	append(&x.bytes, ..packet)
	i := len(m.queue)
	for i > 0 && m.queue[i - 1].at > x.at {
		i -= 1
	}
	inject_at(&m.queue, i, x)
}

@(private = "file")
moving_step :: proc(m: ^Moving) -> bool {
	a, b := &m.links[0], &m.links[1]
	buf: [PACKET_MAX]byte
	if check := path_check(&m.path, a, buf[:], m.now); check != nil {
		moving_send(m, 1, m.path.address, check)
	}
	for {
		out := link_output(a, buf[:], m.now)
		if out == nil {
			break
		}
		if path_send(&m.path, len(out)) {
			moving_send(m, 1, m.path.address, out)
		}
	}
	for {
		out := link_output(b, buf[:], m.now)
		if out == nil {
			break
		}
		if !m.mute {
			moving_send(m, 0, m.seen_as, out)
		}
	}
	next: Time
	if len(m.queue) > 0 {
		next = m.queue[0].at
	}
	for d in ([]Time{link_deadline(a), link_deadline(b), path_deadline(&m.path, a)}) {
		if d != 0 && (next == 0 || d < next) {
			next = d
		}
	}
	if next == 0 {
		return false
	}
	m.now = max(m.now, next)
	for len(m.queue) > 0 && m.queue[0].at <= m.now {
		x := pop_front(&m.queue)
		defer delete(x.bytes)
		if x.to == 1 {
			if x.from != m.at {
				m.elsewhere += len(x.bytes)
				continue
			}
			link_input(b, x.bytes[:], m.now)
			continue
		}
		if x.from != m.at {
			m.from_there += len(x.bytes)
		}
		if link_input(a, x.bytes[:], m.now) {
			path_heard(&m.path, a, x.from, {}, len(x.bytes))
		}
		path_answered(&m.path, a, x.from)
	}
	return true
}

@(private = "file")
moving_init :: proc(t: ^testing.T, m: ^Moving, seed: u64) {
	state := rand.create(seed)
	context.random_generator = rand.default_random_generator(&state)
	net_init(t, &m.n)
	m.delay = 20 * MS
	m.at = address_v4(192, 0, 2, 1, 4000)
	m.seen_as = m.at
	path_open(&m.path, &m.links[0], m.at, {}, true, 100)
	for i in 0 ..< 20 {
		link_write(&m.links[i % 2], 0, {1, 2, 3})
		for moving_step(m) {
		}
	}
}

@(private = "file")
moving_destroy :: proc(m: ^Moving) {
	for x in m.queue {
		delete(x.bytes)
	}
	delete(m.queue)
	net_destroy(&m.n)
}

// The peer moves, as when a NAT on the way maps it anew: the link checks where it is heard from now, sends there only what
// that earned until the check is answered, and then goes on there, losing nothing it was given.
@(test)
link_follows_a_peer_that_moves :: proc(t: ^testing.T) {
	m: Moving
	moving_init(t, &m, 1)
	defer moving_destroy(&m)
	a := &m.links[0]
	sent: [dynamic]byte
	defer delete(sent)
	moved := address_v4(198, 51, 100, 7, 51000)
	m.at, m.seen_as = moved, moved // and what is on its way to where it was is lost
	start := m.now
	proven := Time(0)
	for i := 0; m.now - start < 5000 * MS; i += 1 {
		chunk: [1000]byte
		chunk[0] = byte(i)
		link_write(a, 0, chunk[:])
		link_write(&m.links[1], 0, {byte(i)}) // the peer says something too, as from where it is now
		append(&sent, ..chunk[:])
		until := m.now + 50 * MS
		for m.now < until && moving_step(&m) {
		}
		if proven == 0 && m.path.trusted && m.path.address == moved {
			proven = m.now - start
		}
	}
	for moving_step(&m) {
	}
	testing.expectf(t, proven != 0 && proven <= 200 * MS, "proven after %v ms", proven / MS)
	testing.expect(t, a.state == .Open && m.path.address == moved && m.path.proven == moved)
	testing.expect(t, string(m.n.got[1][len(m.n.got[1]) - len(sent):]) == string(sent[:]))
}

// Someone on the path rewrites where the peer's packets come from, to a third party's address, all of them for a while:
// the link sends there no more than three times what seemed to come from there, a check among it, and gives up nothing:
// what it would have sent there it sends again once the peer is heard from where it is. Then the third party's address
// is let go of at once, the peer's having been proven.
@(test)
link_sends_an_unproven_address_little :: proc(t: ^testing.T) {
	m: Moving
	moving_init(t, &m, 2)
	defer moving_destroy(&m)
	a := &m.links[0]
	sent: [dynamic]byte
	defer delete(sent)
	real := m.at
	victim := address_v4(203, 0, 113, 9, 80)
	start := m.now
	for i := 0; m.now - start < 3000 * MS; i += 1 {
		m.seen_as = victim if m.now - start < 1000 * MS else real
		chunk: [1000]byte
		chunk[0] = byte(i)
		link_write(a, 0, chunk[:])
		append(&sent, ..chunk[:])
		until := m.now + 20 * MS
		for m.now < until && moving_step(&m) {
		}
	}
	for moving_step(&m) {
	}
	testing.expectf(t, m.from_there > 0 && m.elsewhere <= 3 * m.from_there, "%v bytes sent where %v seemed to come from", m.elsewhere, m.from_there)
	testing.expect(t, a.state == .Open && m.path.address == real && m.path.trusted)
	testing.expect(t, string(m.n.got[1][len(m.n.got[1]) - len(sent):]) == string(sent[:]))
}

// The peer moves onto a far slower path, as from a network nearby to one through a satellite: the check takes longer to
// be answered than the path's timeout, of the path before, and the link goes back meanwhile; but the answer, when it
// comes, proves where the check went, and the link goes there, losing nothing it was given.
@(test)
link_follows_a_peer_onto_a_slower_path :: proc(t: ^testing.T) {
	m: Moving
	moving_init(t, &m, 3)
	defer moving_destroy(&m)
	a := &m.links[0]
	sent: [dynamic]byte
	defer delete(sent)
	moved := address_v4(198, 51, 100, 8, 52000)
	m.at, m.seen_as = moved, moved
	m.delay = 750 * MS // a round trip of 1.5 s, where it was 40 ms
	start := m.now
	proven := Time(0)
	for i := 0; m.now - start < 30_000 * MS; i += 1 {
		chunk: [1000]byte
		chunk[0] = byte(i)
		link_write(a, 0, chunk[:])
		link_write(&m.links[1], 0, {byte(i)})
		append(&sent, ..chunk[:])
		until := m.now + 100 * MS
		for m.now < until && moving_step(&m) {
		}
		if proven == 0 && m.path.trusted && m.path.address == moved {
			proven = m.now - start
		}
	}
	for moving_step(&m) {
	}
	testing.expectf(t, proven != 0 && proven <= 3 * 1500 * MS, "proven after %v ms", proven / MS)
	testing.expect(t, a.state == .Open && m.path.address == moved && m.path.proven == moved)
	testing.expectf(t, string(m.n.got[1][len(m.n.got[1]) - len(sent):]) == string(sent[:]), "%v of %v", len(m.n.got[1]), len(sent))
}

// A peer that would have the link turn on someone else: it has one packet of its own seem to come from a third party's
// address, and then says, from its own, that it had all the link ever sent, the check that went to the third party among
// it, whose number it can tell in advance. That proves nothing: only the check's nonce, said back from where it went,
// proves where. The third party is sent no more than the packet earned, and the link stays where the peer is.
@(test)
link_is_not_turned_by_acknowledging_a_check_it_never_had :: proc(t: ^testing.T) {
	m: Moving
	moving_init(t, &m, 4)
	defer moving_destroy(&m)
	a, b := &m.links[0], &m.links[1]
	real := m.at
	victim := address_v4(203, 0, 113, 66, 80)
	m.seen_as = victim // one packet of the peer's, from the victim
	b.want_probe = true
	for moving_step(&m) && m.path.address != victim {
	}
	m.seen_as = real
	from_victim := m.from_there
	for m.path.checked == 0 && moving_step(&m) {
	}
	// The peer says, from its own address, that it had every packet the link ever sent, the check among them.
	for n in a.sent_base ..< link_next(a) {
		range_add(&b.seen, n)
	}
	b.ack_due = m.now
	buf: [PACKET_MAX]byte
	if forged := link_output(b, buf[:], m.now); testing.expect(t, forged != nil) {
		moving_send(&m, 0, real, forged)
	}
	// And then says nothing more, while the link has much to send: to wherever it takes the peer to be.
	m.mute = true
	for _ in 0 ..< 20 {
		link_write(a, 0, make([]byte, 4000, context.temp_allocator))
		until := m.now + 50 * MS
		for m.now < until && moving_step(&m) {
		}
	}
	testing.expectf(t, !(m.path.address == victim && m.path.trusted), "the link turned on the victim, trusted")
	testing.expectf(t, m.elsewhere <= 3 * from_victim, "%v bytes sent to the victim, where %v seemed to come from", m.elsewhere, from_victim)
}

// A peer that would have the link turn on someone else guesses the check's answer: it says back a nonce it never had, as
// though from the victim. A guess proves nothing: only the nonce drawn for the check, which went to the victim alone.
@(test)
link_is_not_turned_by_a_guessed_answer :: proc(t: ^testing.T) {
	m: Moving
	moving_init(t, &m, 4)
	defer moving_destroy(&m)
	a, b := &m.links[0], &m.links[1]
	real := m.at
	victim := address_v4(203, 0, 113, 66, 80)
	m.seen_as = victim
	b.want_probe = true
	for moving_step(&m) && m.path.address != victim {
	}
	m.seen_as = real
	from_victim := m.from_there
	for m.path.checked == 0 && moving_step(&m) {
	}
	b.answer_due = [8]byte{}
	b.want_probe = true
	buf: [PACKET_MAX]byte
	if forged := link_output(b, buf[:], m.now); testing.expect(t, forged != nil) {
		moving_send(&m, 0, victim, forged)
	}
	m.mute = true
	for _ in 0 ..< 20 {
		link_write(a, 0, make([]byte, 4000, context.temp_allocator))
		until := m.now + 50 * MS
		for m.now < until && moving_step(&m) {
		}
	}
	testing.expectf(t, !(m.path.address == victim && m.path.trusted), "the link turned on the victim, trusted, by a guessed answer")
	testing.expectf(t, m.elsewhere <= 3 * from_victim, "%v bytes sent to the victim, where %v seemed to come from", m.elsewhere, from_victim)
}

// The right nonce, said back from somewhere the check did not go, as by a peer that had it from the victim, or from
// someone on the victim's path: it proves nothing of the victim. Only an answer from where the check went proves that.
@(test)
link_is_not_turned_by_an_answer_from_elsewhere :: proc(t: ^testing.T) {
	m: Moving
	moving_init(t, &m, 5)
	defer moving_destroy(&m)
	a, b := &m.links[0], &m.links[1]
	real := m.at
	victim := address_v4(203, 0, 113, 66, 80)
	m.seen_as = victim
	b.want_probe = true
	for moving_step(&m) && m.path.address != victim {
	}
	m.seen_as = real
	from_victim := m.from_there
	for m.path.checked == 0 && moving_step(&m) {
	}
	b.answer_due = a.check_nonce // the very nonce, though it never came here
	b.want_probe = true
	buf: [PACKET_MAX]byte
	if answer := link_output(b, buf[:], m.now); testing.expect(t, answer != nil) {
		moving_send(&m, 0, real, answer) // from the peer's own address, not the victim's
	}
	m.mute = true
	for _ in 0 ..< 20 {
		link_write(a, 0, make([]byte, 4000, context.temp_allocator))
		until := m.now + 50 * MS
		for m.now < until && moving_step(&m) {
		}
	}
	testing.expectf(t, !(m.path.proven == victim), "the victim was proven by an answer from elsewhere")
	testing.expectf(t, m.elsewhere <= 3 * from_victim, "%v bytes sent to the victim, where %v seemed to come from", m.elsewhere, from_victim)
}
