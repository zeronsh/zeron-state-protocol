#+build !js
package pipe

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
