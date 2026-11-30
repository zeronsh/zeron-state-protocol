#+build !js
package pipe

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:os"
import "core:strconv"
import "core:testing"

EXP_SEEDS :: #config(EXP_SEEDS, 300)
EXP_MODEL :: #config(EXP_MODEL, 0) // 0 independent, 1 bursts of packets, 2 outages in time
EXP_SECS :: 600

// A spell of one direction's path: from start until the next, all is lost if bad.
@(private = "file")
Spell :: struct {
	start: Time,
	bad:   bool,
}

// A packet sent: when, which way, and whether it came.
@(private = "file")
Sent_Event :: struct {
	at:   Time,
	from: int,
	lost: bool,
}

@(private = "file")
Burst :: struct {
	bad:    [2]bool, // model 1
	spells: [2][dynamic]Spell, // model 2: each way's, from the start, drawn as far as asked
	gen:    [2]rand.Default_Random_State, // model 2's own, each way's: the timeline is the same however it is asked
	loss:   f64,
	events: [dynamic]Sent_Event,
}

@(private = "file")
BAD_MEAN :: 1_000_000.0 // model 2: a mean outage of 1 s, good spells as long as gives the mean loss

// Model 2: whether the path from `from` drops all at `t`.
@(private = "file")
spell_bad :: proc(b: ^Burst, from: int, t: Time) -> bool {
	spells := &b.spells[from]
	if len(spells) == 0 {
		append(spells, Spell{0, false})
	}
	gen := rand.default_random_generator(&b.gen[from])
	for spells[len(spells) - 1].start <= t {
		last := spells[len(spells) - 1]
		mean := BAD_MEAN if last.bad else BAD_MEAN * (1 - b.loss) / b.loss
		append(spells, Spell{last.start + Time(-mean * math.ln(max(rand.float64(gen), 1e-12))) + 1, !last.bad})
	}
	for i := len(spells) - 1; i >= 0; i -= 1 {
		if spells[i].start <= t {
			return spells[i].bad
		}
	}
	return false
}

@(private = "file")
burst_drop :: proc(n: ^Net, from: int) -> bool {
	b := (^Burst)(n.drop_data)
	lost: bool
	if EXP_MODEL == 1 {
		p_bg := 0.25
		p_gb := b.loss * p_bg / (1 - b.loss)
		if b.bad[from] {
			b.bad[from] = rand.float64() >= p_bg
		} else {
			b.bad[from] = rand.float64() < p_gb
		}
		lost = b.bad[from]
	} else {
		lost = spell_bad(b, from, n.now)
	}
	append(&b.events, Sent_Event{n.now, from, lost})
	return lost
}

// Whether a give-up by link `who` missed an exchange that could have kept the link, judged the same for every rule: in
// the widest window SPEC allows, from when the peer was last heard (`heard`, the last packet that came from it) until
// LINK_GIVE_UP after that. Model 2: some stretch of MISS_SPAN (two probes at the closest) when anything sent would surely
// have come, and its answer surely come back, by the end of that window, whatever the rule itself was waiting for, and
// whenever it gave up. Model 1, which says what became of a packet only as it is sent, of what was sent.
@(private = "file")
MISS_SPAN :: 500 * MS

@(private = "file")
missed :: proc(b: ^Burst, who: int, heard, delay, jitter: Time) -> bool {
	other := 1 - who
	end := heard + LINK_GIVE_UP
	if EXP_MODEL == 2 {
		sure :: proc(b: ^Burst, from: int, lo, hi: Time) -> bool {
			for t := lo; t <= hi; t += 10 * MS {
				if spell_bad(b, from, t) {
					return false
				}
			}
			return !spell_bad(b, from, hi)
		}
		run: Time = -1 // since when every moment would have done
		for t := heard; t + 2 * (delay + jitter) + ACK_DELAY <= end; t += 10 * MS {
			if !spell_bad(b, who, t) && sure(b, other, t + delay, t + delay + jitter + ACK_DELAY) {
				if run < 0 {
					run = t
				}
				if t - run >= MISS_SPAN {
					return true
				}
			} else {
				run = -1
			}
		}
		return false
	}
	first: Time = -1 // the first sent from then that came: what it allows, any later one allows too
	for e in b.events {
		if e.from == who && !e.lost && e.at >= heard {
			first = e.at
			break
		}
	}
	if first < 0 {
		return false
	}
	for f in b.events {
		if f.from == other && !f.lost && f.at >= first + delay && f.at + delay + jitter <= end {
			return true
		}
	}
	return false
}

// When the peer of link `who` was last heard there: the last packet from it that came, as soon as it could have.
@(private = "file")
last_heard :: proc(b: ^Burst, who: int, delay: Time) -> Time {
	#reverse for e in b.events {
		if e.from == 1 - who && !e.lost {
			return e.at + delay
		}
	}
	return 0
}

@(test)
burst_experiment :: proc(t: ^testing.T) {
	// One cell, if EXP_RTT (ms) and EXP_LOSS (%) say so, so that a long grid runs a cell at a time.
	only_rtt, _ := strconv.parse_int(os.get_env("EXP_RTT", context.temp_allocator))
	only_loss, _ := strconv.parse_int(os.get_env("EXP_LOSS", context.temp_allocator))
	for rtt_ms in ([]Time{600, 3000, 6000, 9000}) {
		for loss in ([]f64{0.05, 0.1, 0.2}) {
			if (only_rtt != 0 && Time(only_rtt) != rtt_ms) || (only_loss != 0 && only_loss != int(loss * 100 + 0.5)) {
				continue
			}
			deaths, unjustified := 0, 0
			for seed in 0 ..< EXP_SEEDS {
				rtt := rtt_ms * MS
				state := rand.create(u64(rtt) + u64(loss * 1000) + u64(seed) * 104729)
				context.random_generator = rand.default_random_generator(&state)
				n: Net
				net_init(t, &n)
				defer net_destroy(&n)
				n.delay = rtt / 2
				n.jitter = int(rtt / 20)
				b := Burst{loss = loss, gen = {rand.create(u64(seed) * 7919 + u64(rtt)), rand.create(u64(seed) * 7907 + u64(rtt) + 1)}}
				defer {
					delete(b.spells[0])
					delete(b.spells[1])
					delete(b.events)
				}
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
					for n.now < until && n.links[0].state != .Closed && n.links[1].state != .Closed && net_step(&n) {
					}
				}
				for who in 0 ..< 2 {
					l := &n.links[who]
					if l.state != .Closed {
						continue
					}
					deaths += 1
					if EXP_MODEL != 0 && missed(&b, who, last_heard(&b, who, n.delay), n.delay, Time(n.jitter)) {
						unjustified += 1
					}
					break
				}
			}
			fmt.printfln("RESULT model %d rtt %d loss %.0f%%: %d of %d given up on, %d of them unjustified", EXP_MODEL, rtt_ms, loss * 100, deaths, EXP_SEEDS, unjustified)
		}
	}
}
