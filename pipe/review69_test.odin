#+build !js
package pipe

import "core:math/rand"
import "core:testing"

@(test)
review69_idle_slow_path_goes_quiet :: proc(t: ^testing.T) {
	for rtt_ms in ([]Time{4000, 6000, 9000}) {
		rtt := rtt_ms * MS
		state := rand.create(u64(rtt))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = rtt / 2
		n.jitter = int(rtt / 20)
		for _ in 0 ..< 20 {
			link_write(&n.links[0], 0, {1, 2, 3})
			until := n.now + 2 * rtt
			for n.now < until && net_step(&n) {
			}
		}
		start, packets := n.now, n.packets
		link_write(&n.links[0], 0, {4, 5, 6})
		for net_step(&n) && n.now - start < 3_600_000 * MS {
		}
		quiet := Time(0)
		if !net_step(&n) {
			quiet = n.now - start
		}
		testing.expectf(t, quiet != 0 && quiet <= 60_000 * MS && n.links[0].state == .Open, "rtt %d ms: quiet after %d s (0: not within an hour), %d packets, open %v", rtt_ms, quiet / (1000 * MS), n.packets - packets, n.links[0].state == .Open)
	}
}

@(test)
review69_slowed_path_relearns_rtt :: proc(t: ^testing.T) {
	for rtt_ms in ([]Time{1500, 3000}) {
		rtt := rtt_ms * MS
		state := rand.create(u64(rtt))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = 250
		for _ in 0 ..< 5 {
			big: [2000]byte
			link_write(&n.links[0], 0, big[:])
			for net_step(&n) {
			}
		}
		n.delay = rtt / 2
		n.jitter = int(rtt / 20)
		start, packets := n.now, n.packets
		learned := Time(0)
		for i := 0; n.now - start < 300_000 * MS && n.links[0].state == .Open; i += 1 {
			chunk := [3]byte{byte(i), byte(i >> 8), 7}
			link_write(&n.links[0], 0, chunk[:])
			until := n.now + 3 * rtt
			for n.now < until && net_step(&n) {
			}
			if learned == 0 && n.links[0].srtt > 0.5 * f64(rtt) {
				learned = n.now - start
			}
		}
		testing.expectf(t, n.links[0].state == .Open && learned != 0 && learned <= 60_000 * MS && n.packets - packets <= 2000, "rtt %d ms: open %v, srtt learned after %d s (0: never), %d packets in 300 s", rtt_ms, n.links[0].state == .Open, learned / (1000 * MS), n.packets - packets)
	}
}
