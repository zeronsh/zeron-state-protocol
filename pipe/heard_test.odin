#+build !js
package pipe

import "core:container/priority_queue"
import "core:math/rand"
import "core:testing"

@(private = "file")
Gone :: struct {
	at:    Time, // when the peer is gone: it gets nothing that would come after, and says nothing more
	delay: Time,
}

@(private = "file")
gone_drop :: proc(n: ^Net, from: int) -> bool {
	g := (^Gone)(n.drop_data)
	return n.now + (g.delay if from == 0 else 0) > g.at
}

// The peer is gone, without a word, while it is spoken to: the link gives up within LINK_GIVE_UP of the last packet the
// peer could have had, however slow the path. Of a path of 9 s, the last word from it comes 4.5 s after that, and a
// link that gave up 14 s after hearing it gave up 18.5 s after the peer was gone.
@(test)
link_gives_up_in_time_after_the_peer_last_heard_anything :: proc(t: ^testing.T) {
	for rtt in ([]Time{50 * MS, 3000 * MS, 9000 * MS}) {
	for offset in 0 ..< 10 {
		state := rand.create(u64(rtt) + 5)
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = rtt / 2
		a := &n.links[0]
		start := n.now
		for n.now - start < 4 * rtt + 2000 * MS {
			link_write(a, 0, {1, 2, 3})
			until := n.now + 100 * MS
			for n.now < until && net_step(&n) {
			}
		}
		g := Gone{at = n.now + Time(offset) * rtt / 10, delay = n.delay} // wherever in a round trip
		n.drop, n.drop_data = gone_drop, &g
		for a.state == .Open && n.now - g.at < 60_000 * MS {
			link_write(a, 0, {4, 5, 6})
			until := n.now + 100 * MS
			for n.now < until && a.state == .Open && net_step(&n) {
			}
		}
		testing.expectf(t, a.state == .Closed && n.now - g.at <= LINK_GIVE_UP + 100 * MS, "rtt %v ms, gone %v of a round trip in: closed %v %v ms after the peer could last have had anything", rtt / MS, offset, a.state == .Closed, (n.now - g.at) / MS)
	}
	}
}

// As net_step, until `until` and no further: what is due then happens, and time goes on to it though nothing is.
@(private = "file")
step_until :: proc(n: ^Net, until: Time) {
	for n.now < until {
		net_push(n, 0)
		net_push(n, 1)
		next: Time
		if priority_queue.len(n.flights) > 0 {
			next = priority_queue.peek(n.flights).at
		}
		for &l in n.links {
			if d := link_deadline(&l); d != 0 && (next == 0 || d < next) {
				next = d
			}
		}
		if next == 0 || next > until {
			n.now = until
			return
		}
		net_step(n)
	}
}

// The peer is gone while it is trickled to (a little every 100 ms, on a fast path): the link gives up within the bound,
// each packet sent no reason to put the next probe off. It waited for its window to fill first, some 100 s.
@(test)
link_gives_up_in_time_though_it_trickles :: proc(t: ^testing.T) {
	state := rand.create(21)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 25 * MS
	n.jitter = int(40 * MS) // so that the path's timeout is longer than between what is trickled
	a := &n.links[0]
	big: [64 << 10]byte // a window grown first, as a link in use has, so that a trickle fills it only slowly
	for _ in 0 ..< 4 {
		link_write(a, 0, big[:])
		for net_step(&n) {
		}
	}
	start := n.now
	chunk: [1]byte
	for n.now - start < 2000 * MS {
		link_write(a, 0, chunk[:])
		until := n.now + 100 * MS
		for n.now < until && net_step(&n) {
		}
	}
	g := Gone{at = n.now, delay = n.delay}
	n.drop, n.drop_data = gone_drop, &g
	for a.state == .Open && n.now - g.at < 200_000 * MS {
		link_write(a, 0, chunk[:])
		step_until(&n, n.now + 100 * MS) // every 100 ms, whatever else happens
	}
	testing.expectf(t, a.state == .Closed && n.now - g.at <= LINK_GIVE_UP + 100 * MS, "closed %v %v ms after the peer was gone", a.state == .Closed, (n.now - g.at) / MS)
}

// A path that loses nothing, spoken to without a pause: nothing is asked after, as each answer comes in time; at 50 ms and
// at 3 s. A probe went each round trip, an answer to one packet coming while the next was in flight.
@(test)
link_asks_nothing_of_a_steady_stream :: proc(t: ^testing.T) {
	for rtt in ([]Time{50 * MS, 3000 * MS}) {
		state := rand.create(u64(rtt) + 3)
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = rtt / 2
		a := &n.links[0]
		chunk: [100]byte // within what the window takes at once, at either: steady, not held up
		link_write(a, 0, chunk[:]) // measured first, as a handshake would have measured it
		for net_step(&n) {
		}
		before := a.probed
		start := n.now
		for n.now - start < 20 * rtt + 5000 * MS {
			link_write(a, 0, chunk[:])
			until := n.now + rtt / 10
			step_until(&n, until) // steady: every tenth of a round trip, whatever else happens
		}
		// (Once it stops, the last answers come to what was sent before the peer was last heard, which do not hear it: one
		// probe then may ask after what was sent last, as RFC 9002's would.)
		testing.expectf(t, a.probed == before && a.state == .Open, "rtt %v ms: %v timeouts asked after the peer", rtt / MS, a.probed - before)
		for net_step(&n) {
		}
	}
}

// A datagram lost, which is never sent again, then ten minutes idle, then a write: the link goes on. The datagram kept it
// owed an answer through the idle, and the write then found it unheard for ten minutes, and gave it up.
@(test)
link_lives_after_an_idle_with_a_datagram_lost :: proc(t: ^testing.T) {
	state := rand.create(22)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 25 * MS
	a := &n.links[0]
	for i in 0 ..< 10 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	n.loss = 1
	testing.expect(t, link_datagram(a, {9, 9, 9}))
	net_push(&n, 0)
	n.loss = 0
	// What comes after it is answered, and so it is taken for lost (three after it acknowledged), not sent again.
	for i in 0 ..< 3 {
		link_write(a, 0, {byte(i)})
		net_push(&n, 0)
	}
	for net_step(&n) {
	}
	n.now += 600_000 * MS
	n.delay = 3000 * MS // and the path slower now, so that probes come thick before an answer can
	link_write(a, 0, {4, 5, 6})
	for net_step(&n) {
	}
	testing.expect(t, a.state == .Open && n.links[1].state == .Open)
	testing.expect(t, string(n.got[1][len(n.got[1]) - 3:]) == "\x04\x05\x06")
}
