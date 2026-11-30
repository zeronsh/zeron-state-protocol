#+build !js
package pipe

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:testing"

EXP_SEEDS :: #config(EXP_SEEDS, 300)
EXP_MODEL :: #config(EXP_MODEL, 0) // 0 independent, 1 bursts of packets, 2 bursts in time
EXP_SECS :: 600

@(private = "file")
Burst :: struct {
	bad:   [2]bool,
	until: [2]Time, // model 2: when the state ends
	loss:  f64,
	n:     ^Net,
}

// Gilbert-Elliott: in a bad state all is lost. Model 1 by packets, a mean burst of 4; model 2 in time, a mean outage of
// 1 s (4 probes at 250 ms), the good spells as long as gives the mean loss.
@(private = "file")
burst_drop :: proc(n: ^Net, from: int) -> bool {
	b := (^Burst)(n.drop_data)
	if EXP_MODEL == 1 {
		p_bg := 0.25
		p_gb := b.loss * p_bg / (1 - b.loss)
		if b.bad[from] {
			b.bad[from] = rand.float64() >= p_bg
		} else {
			b.bad[from] = rand.float64() < p_gb
		}
		return b.bad[from]
	}
	bad_mean := 1_000_000.0
	good_mean := bad_mean * (1 - b.loss) / b.loss
	for b.until[from] <= n.now {
		b.bad[from] = !b.bad[from]
		mean := bad_mean if b.bad[from] else good_mean
		b.until[from] = max(b.until[from], n.now - Time(mean)) + Time(-mean * math.ln(max(rand.float64(), 1e-12)))
	}
	return b.bad[from]
}

@(test)
burst_experiment :: proc(t: ^testing.T) {
	for rtt_ms in ([]Time{600, 3000, 6000, 9000}) {
		for loss in ([]f64{0.05, 0.1, 0.2}) {
			deaths := 0
			for seed in 0 ..< EXP_SEEDS {
				rtt := rtt_ms * MS
				state := rand.create(u64(rtt) + u64(loss * 1000) + u64(seed) * 104729)
				context.random_generator = rand.default_random_generator(&state)
				n: Net
				net_init(t, &n)
				defer net_destroy(&n)
				n.delay = rtt / 2
				n.jitter = int(rtt / 20)
				b := Burst{loss = loss, n = &n}
				if EXP_MODEL == 0 {
					n.loss = f32(loss)
				} else {
					n.drop, n.drop_data = burst_drop, &b
				}
				start := n.now
				for i := 0; n.now - start < EXP_SECS * 1000 * MS && n.links[0].state != .Closed && n.links[1].state != .Closed; i += 1 {
					chunk := [3]byte{byte(i), byte(i >> 8), 7}
					link_write(&n.links[0], 0, chunk[:])
					until := n.now + rtt / 2
					for n.now < until && net_step(&n) {
					}
				}
				if n.links[0].state == .Closed || n.links[1].state == .Closed {
					deaths += 1
				}
			}
			fmt.printfln("RESULT floor %d model %d rtt %d loss %.0f%%: %d of %d given up on", 0, EXP_MODEL, rtt_ms, loss * 100, deaths, EXP_SEEDS)
		}
	}
}
