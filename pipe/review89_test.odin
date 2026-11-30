#+build !js
package pipe

import "core:fmt"
import "core:math/rand"
import "core:testing"

LOSSY_SECS :: #config(REVIEW89_LOSSY_SECS, 600)
LOSSY_SEEDS :: #config(REVIEW89_LOSSY_SEEDS, 10)

@(test)
review89_lossy_slow_alive :: proc(t: ^testing.T) {
	for rtt_ms in ([]Time{600, 3000, 6000, 9000}) {
		for loss in ([]f32{0.05, 0.1, 0.2}) {
			deaths, delivered, sent := 0, 0, 0
			for seed in 0 ..< LOSSY_SEEDS {
				rtt := rtt_ms * MS
				state := rand.create(u64(rtt) + u64(loss * 1000) + u64(seed) * 104729)
				context.random_generator = rand.default_random_generator(&state)
				n: Net
				net_init(t, &n)
				defer net_destroy(&n)
				n.delay = rtt / 2
				n.jitter = int(rtt / 20)
				n.loss = loss
				start := n.now
				writes := 0
				for i := 0; n.now - start < Time(LOSSY_SECS) * 1000 * MS && n.links[0].state != .Closed && n.links[1].state != .Closed; i += 1 {
					chunk := [3]byte{byte(i), byte(i >> 8), 7}
					link_write(&n.links[0], 0, chunk[:])
					writes += 1
					until := n.now + rtt / 2
					for n.now < until && net_step(&n) {
					}
				}
				if n.links[0].state == .Closed || n.links[1].state == .Closed {
					deaths += 1
				}
				delivered += len(n.got[1])
				sent += writes * 3
			}
			fmt.printfln("rtt %d ms, loss %.0f%% each way: given up on in %d of %d runs of %d s; %d of %d bytes delivered", rtt_ms, loss * 100, deaths, LOSSY_SEEDS, LOSSY_SECS, delivered, sent)
			// What SPEC §14 says a link outlasts: of a path of 9 s that loses a fifth each way, the some 16 probes sent in
			// what can answer in time all fail to make a round trip once in some 10^7 silences, and there are some 60
			// silences in a run.
			testing.expectf(t, deaths == 0, "rtt %d ms, loss %.0f%% each way: given up on in %d of %d runs", rtt_ms, loss * 100, deaths, LOSSY_SEEDS)
		}
	}
}
