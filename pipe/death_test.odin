#+build !js
package pipe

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
		// And then it falls quiet, all it was told acknowledged: once a link on such a path, its every packet given up
		// before it was answered and its every Ping outliving the probe after it, sent again and pinged for ever, or
		// for a million seconds and as many packets, until a chance of jitter let one answer come in time.
		spoken := n.packets
		for n.now - start < 600_000 * MS && net_step(&n) {
		}
		testing.expectf(t, !net_step(&n), "a path of %v ms: never quiet, %d packets in %v s after all was said", rtt / MS, n.packets - spoken, (n.now - start) / 1000 / MS - 60)
		testing.expectf(t, n.packets - spoken <= 100, "a path of %v ms: %d packets after all was said", rtt / MS, n.packets - spoken)
		testing.expectf(t, n.links[0].state == .Open && n.links[1].state == .Open, "a path of %v ms given up on", rtt / MS)
		testing.expectf(t, string(n.got[1][:]) == string(sent[:]), "a path of %v ms: %v of %v bytes", rtt / MS, len(n.got[1]), len(sent))
	}
}
