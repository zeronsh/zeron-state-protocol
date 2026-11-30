#+build !js
package pipe

import "core:container/priority_queue"
import "core:math/rand"
import "core:slice"
import "core:testing"

// The first link says something, the second answers at once, and the first, held up for `held` (a busy machine's
// process, stopped), hears the answer only then: to it a round trip of `held`, which is what it expects of the next.
@(private)
held_up :: proc(n: ^Net, held: Time) {
	a, b := &n.links[0], &n.links[1]
	link_write(a, 0, {4, 5, 6})
	for {
		buf: [PACKET_MAX]byte
		out := link_output(a, buf[:], n.now)
		if out == nil {
			break
		}
		link_input(b, out, n.now + n.delay)
	}
	n.now += n.delay + ACK_DELAY
	answers: [dynamic][]byte
	defer {
		for p in answers {
			delete(p)
		}
		delete(answers)
	}
	for {
		buf: [PACKET_MAX]byte
		out := link_output(b, buf[:], n.now)
		if out == nil {
			break
		}
		append(&answers, slice.clone(out))
	}
	n.now += held
	for p in answers {
		link_input(a, p, n.now)
	}
}

// As net_step, through a stall: what the first link sends is lost until `until`, and what the second sends waits until
// then, as when a path stops carrying anything for a while, or its peer stops, and then says all it held at once.
@(private)
held_step :: proc(n: ^Net, until: Time) -> bool {
	loss, fast := n.loss, n.delay
	n.loss = 1 if n.now < until else loss
	net_push(n, 0)
	n.loss, n.delay = loss, max(until - n.now, fast)
	net_push(n, 1)
	n.delay = fast
	return net_step(n)
}

// The peer dies just after a round trip made long by a stall (this machine held up for seconds, the answer waiting
// for it), on a link in use on a fast path or one just opened: the link gives up within LINK_GIVE_UP of what it sent
// going unanswered, whatever the stall made of its estimate of the round trip. It gave up after some 31, 63 and 168
// seconds when each probe waited out a whole timeout, however long that had come to be.
@(test)
link_gives_up_in_time_after_a_stall :: proc(t: ^testing.T) {
	Case :: struct {
		warm: bool, // the link had been in use on a fast path, rather than just opened
		held: Time,
	}
	for c in ([]Case{{true, 4000 * MS}, {true, 8000 * MS}, {false, 8000 * MS}}) {
		state := rand.create(u64(c.held) + u64(c.warm))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = 250 // a quarter of a millisecond: a local network
		if c.warm {
			for i in 0 ..< 50 {
				link_write(&n.links[i % 2], 0, {1, 2, 3})
				for net_step(&n) {
				}
			}
		}
		l := &n.links[0]
		held_up(&n, c.held)
		for net_step(&n) {
		}
		pto := Time(l.srtt + max(4 * l.rttvar, 1000)) + ACK_DELAY
		testing.expectf(t, l.state == .Open && pto > 4 * PROBE_MOST / 2, "%v: open %v, a timeout of %v ms", c, l.state == .Open, pto / MS)
		// And then it is gone.
		n.loss = 1
		link_write(l, 0, {7, 8, 9})
		start := n.now
		for l.state == .Open && net_step(&n) {
		}
		// (Each timeout falls a microsecond past its time.)
		testing.expectf(t, l.state == .Closed && n.now - start <= LINK_GIVE_UP + MS, "%v: closed %v after %v ms, at most %v; srtt %v ms, rttvar %v ms, a timeout of %v ms", c, l.state == .Closed, (n.now - start) / MS, LINK_GIVE_UP / MS, l.srtt / 1000, l.rttvar / 1000, pto / MS)
		testing.expectf(t, n.now - start >= LINK_DEAD, "%v: closed after %v ms, short of LINK_DEAD", c, (n.now - start) / MS)
	}
}

// A stall short of LINK_DEAD is outlasted, however often the link asked after the peer meanwhile: a path that carries
// nothing for seconds, or a peer stopped that long, and then all it held said at once.
@(test)
link_outlasts_a_stall :: proc(t: ^testing.T) {
	for stall, i in ([]Time{4000 * MS, 8000 * MS, 9500 * MS, 8000 * MS}) {
		state := rand.create(u64(stall) + u64(i))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = 250
		if i < 3 {
			for j in 0 ..< 50 {
				link_write(&n.links[j % 2], 0, {1, 2, 3})
				for net_step(&n) {
				}
			}
		}
		l := &n.links[0]
		link_write(l, 0, {4, 5, 6})
		net_push(&n, 0)
		until := n.now + stall
		for held_step(&n, until) {
		}
		testing.expectf(t, l.state == .Open && n.links[1].state == .Open, "given up on after a stall of %v ms", stall / MS)
		testing.expectf(t, string(n.got[1][len(n.got[1]) - 3:]) == "\x04\x05\x06", "after a stall of %v ms", stall / MS)
	}
}

// A slow path is not given up on, even one slower than PROBE_MOST: probes go more often than it answers, and its
// answers, though to probes given up for lost, say it is there. A satellite's, a path through a queue seconds long, and
// one nearly as slow as LINK_DEAD.
@(test)
link_keeps_a_slow_path :: proc(t: ^testing.T) {
	for rtt in ([]Time{600 * MS, 3000 * MS, 9000 * MS}) {
		state := rand.create(u64(rtt))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = rtt / 2
		n.jitter = int(rtt / 20)
		sent: [dynamic]byte
		defer delete(sent)
		// Spoken to now and then, and left idle between, for a minute.
		start := n.now
		for i := 0; n.now - start < 60_000 * MS && n.links[0].state == .Open; i += 1 {
			chunk := [3]byte{byte(i), byte(i >> 8), 7}
			link_write(&n.links[0], 0, chunk[:])
			append(&sent, ..chunk[:])
			until := n.now + Time(1 + i % 5) * rtt / 2
			for n.now < until && net_step(&n) {
			}
		}
		// And then, all said, it falls quiet, soon and for good: an idle link sends nothing, however slow its path.
		said, packets := n.now, n.packets
		for net_step(&n) && n.now - said < 600_000 * MS {
		}
		testing.expectf(t, !net_step(&n) && n.now - said <= 4 * rtt + LINK_GIVE_UP && n.packets - packets <= 100, "a path of %v ms: quiet %v after %v ms, %v packets after all was said", rtt / MS, !net_step(&n), (n.now - said) / MS, n.packets - packets)
		testing.expectf(t, n.links[0].state == .Open && n.links[1].state == .Open, "a path of %v ms given up on", rtt / MS)
		testing.expectf(t, string(n.got[1][:]) == string(sent[:]), "a path of %v ms: %v of %v bytes", rtt / MS, len(n.got[1]), len(sent))
	}
}

// Someone on the path holds back all the peer says, while it is there and after it is gone, and lets it go one packet
// every 8 seconds: each is a peer's word, sealed, that no one else could have said. The link hears the peer by the first,
// which acknowledges what was sent since it last heard it, but by none after: each acknowledges only what was sent before
// the link heard the first. So the link is given up within LINK_GIVE_UP of the first, not 14 seconds more for each.
@(test)
link_gives_up_though_acknowledgements_are_held_back :: proc(t: ^testing.T) {
	state := rand.create(13)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 250
	for i in 0 ..< 50 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	a, b := &n.links[0], &n.links[1]
	held: [dynamic][]byte
	defer {
		for p in held {
			delete(p)
		}
		delete(held)
	}
	start := n.now
	gone := start + 1000 * MS // the peer, there for a second more, says what it would; then it is gone
	released, next_write, first := 0, start, start + 8000 * MS
	for a.state == .Open && n.now - start < 600_000 * MS {
		if n.now >= next_write && n.now < gone {
			link_write(a, 0, {4, 5, 6})
			next_write = n.now + 100 * MS
		}
		n.loss = 0 if n.now < gone else 1
		net_push(&n, 0)
		if a.state != .Open {
			break // given up as it sent, and now
		}
		for n.now < gone {
			buf: [PACKET_MAX]byte
			out := link_output(b, buf[:], n.now)
			if out == nil {
				break
			}
			append(&held, slice.clone(out))
		}
		release := first + Time(released) * 8000 * MS
		if n.now >= release && released < len(held) {
			link_input(a, held[released], n.now)
			released += 1
			continue
		}
		next := release if released < len(held) else 0
		if n.now < gone {
			next = min(next, next_write) if next != 0 else next_write
			if d := link_deadline(b); d != 0 {
				next = min(next, d) if next != 0 else d
			}
		}
		if priority_queue.len(n.flights) > 0 {
			at := priority_queue.peek(n.flights).at
			next = min(next, at) if next != 0 else at
		}
		if d := link_deadline(a); d != 0 {
			next = min(next, d) if next != 0 else d
		}
		if next == 0 {
			break
		}
		n.now = max(n.now, next)
		for priority_queue.len(n.flights) > 0 && priority_queue.peek(n.flights).at <= n.now {
			f := priority_queue.pop(&n.flights)
			if f.to == 1 && n.now < gone {
				link_input(b, f.bytes[:f.size], n.now)
			}
			free(f)
		}
	}
	testing.expectf(t, len(held) >= 5, "%v held back", len(held))
	testing.expectf(t, a.state == .Closed && n.now - first <= LINK_GIVE_UP + MS, "closed %v %v ms after the first held back was let go (%v ms after it began), %v of %v let go", a.state == .Closed, (n.now - first) / MS, (n.now - start) / MS, released, len(held))
}

// A proven link on a path slower than two of PROBE_MOST, that carries PACKET_MAX: it is not narrowed for its slowness,
// as when two timeouts running narrowed a link, and on such a path every exchange came to two. Nor one proven on a fast
// path that comes to be that slow; or if it is narrowed, as for big packets given up before their answers came while it
// thought the path fast, it proves the size again, in time.
@(test)
link_keeps_its_size_on_a_slow_path :: proc(t: ^testing.T) {
	for slowed in ([]bool{false, true}) {
		state := rand.create(42)
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = 25 * MS if slowed else 3000 * MS
		l := &n.links[0]
		net_proven(t, &n)
		n.delay = 3000 * MS
		sent: [dynamic]byte
		defer delete(sent)
		before := len(n.got[1])
		start := n.now
		narrow := Time(0) // how long it was narrowed, in all
		for i := 0; n.now - start < 300_000 * MS; i += 1 {
			chunk: [2000]byte
			for &c, j in chunk {
				c = byte(i + j)
			}
			link_write(l, 0, chunk[:])
			append(&sent, ..chunk[:])
			until := n.now + 9000 * MS
			for n.now < until {
				was, at := l.mtu, n.now
				if !net_step(&n) {
					n.now = until
				}
				if was != PACKET_MAX {
					narrow += n.now - at
				}
			}
		}
		for n.now - start < 600_000 * MS && net_step(&n) {
		}
		testing.expect(t, string(n.got[1][before:]) == string(sent[:]))
		testing.expectf(t, l.mtu == PACKET_MAX, "slowed %v: at %d after %v s", slowed, l.mtu, (n.now - start) / 1000 / MS)
		if slowed {
			// Narrowed at most for a while, once, until it is next idle and probes: not for good.
			testing.expectf(t, narrow <= 90_000 * MS, "slowed: narrowed %v s of 300, for nothing but its slowness", narrow / 1000 / MS)
		} else {
			testing.expectf(t, narrow == 0, "narrowed %v s of 300, for nothing but its slowness", narrow / 1000 / MS)
		}
	}
}

// A proven link on a path that comes to drop PACKET_MAX with no word of it, in the midst of a bulk send of 64 KiB: it
// narrows, delivers it all, stays open, and falls quiet once all is said. Each probe, once one gave a packet up, filled
// another packet of PACKET_MAX, lost too: nothing was heard, nothing more was found lost, and the link was given up first
// wherever four timeouts and a round trip came to more than the give-up, as at round trips of 2 to 6 seconds, and on a
// fast path after a stall had made its timeout seconds long. The probes are now no larger than PACKET.
@(test)
link_narrows_on_a_slow_path_and_falls_quiet :: proc(t: ^testing.T) {
	Case :: struct {
		rtt:   Time,
		stall: Time, // the link held up for so long first, its timeout made long by it
	}
	for c in ([]Case{{1500 * MS, 0}, {2000 * MS, 0}, {2500 * MS, 0}, {3000 * MS, 0}, {6000 * MS, 0}, {50 * MS, 3000 * MS}}) {
		state := rand.create(43 + u64(c.rtt))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = c.rtt / 2
		l := &n.links[0]
		net_proven(t, &n)
		if c.stall > 0 {
			held_up(&n, c.stall)
			for net_step(&n) {
			}
		}
		n.mtu = 1420
		before := len(n.got[1])
		data := make([]byte, 64 << 10)
		defer delete(data)
		for &b, i in data {
			b = byte(i * 5)
		}
		testing.expect(t, link_write(l, 0, data), "64 KiB written at once")
		start := n.now
		for n.now - start < 300_000 * MS && l.state == .Open && len(n.got[1]) - before < len(data) {
			if !net_step(&n) {
				break
			}
		}
		spoken := n.packets
		for n.now - start < 900_000 * MS && net_step(&n) {
		}
		testing.expectf(t, !net_step(&n) && n.packets - spoken <= 200, "%v: never quiet, %d packets after all was said", c, n.packets - spoken)
		testing.expectf(t, l.state == .Open, "%v: given up on, %d of %d bytes", c, len(n.got[1]) - before, len(data))
		testing.expectf(t, l.mtu == PACKET, "%v: at %d", c, l.mtu)
		testing.expectf(t, string(n.got[1][before:]) == string(data), "%v: %d of %d bytes", c, len(n.got[1]) - before, len(data))
	}
}
