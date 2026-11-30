#+build !js
package pipe

import "core:fmt"
import "core:math/rand"
import "core:testing"
import "../zsp"

// As net_init, with the handshake taking the path's round trip as the rest will: each side says when it sent its message.
@(private)
net_init_slow :: proc(t: ^testing.T, n: ^Net, rtt: Time) {
	net_init(t, n)
	for &l in n.links {
		link_destroy(&l)
	}
	secrets: [2]zsp.Key32
	for &s in secrets {
		for &b in s {
			b = byte(rand.uint32())
		}
	}
	space: zsp.Key32
	a, b := &n.links[0], &n.links[1]
	testing.expect(t, link_dial(a, secrets[0], zsp.x25519_public(secrets[1]), space))
	buf: [PACKET_MAX]byte
	testing.expect(t, link_answer(b, secrets[1], space, link_hello(a, buf[:], n.now)))
	n.now += rtt / 2
	second := link_hello(b, buf[:], n.now)
	n.now += rtt / 2
	testing.expect(t, link_input(a, second, n.now))
	for &l, i in n.links {
		l.data = &n.got[i]
		l.on_stream = proc(l: ^Link, id: u64, bytes: []byte, event: Stream_Event) {
			if id == 0 {
				append((^[dynamic]byte)(l.data), ..bytes)
			}
		}
	}
}

// What a lossless slow path costs an exchange: a write and its acknowledgement, and nothing else while the answer may yet
// come, where the round trip leaves room for the probes a lossy one needs after it. Before the path is measured too,
// when the handshake measured it. Probes before an answer is due were 2 to 6 times what a write took at #98.
@(test)
review98_cost_lossless_slow :: proc(t: ^testing.T) {
	Most :: struct {
		rtt:          Time,
		first, write: f64, // packets until the path is measured, and a write's, at the most
	}
	for c in ([]Most{{50, 3, 2.05}, {600, 3, 2.05}, {3000, 3, 2.2}, {6000, 3, 25}, {9000, 3, 40}}) {
		for slow in ([]bool{false, true}) {
			rtt := c.rtt * MS
			state := rand.create(u64(rtt))
			context.random_generator = rand.default_random_generator(&state)
			n: Net
			if slow {
				net_init_slow(t, &n, rtt)
			} else {
				net_init(t, &n)
			}
			defer net_destroy(&n)
			n.delay = rtt / 2
			n.jitter = int(rtt / 20)
			link_write(&n.links[0], 0, {1, 2, 3})
			for !n.links[0].sampled && net_step(&n) {
			}
			first := n.packets
			start, writes := n.now, 0
			for i := 0; n.now - start < 300_000 * MS && n.links[0].state != .Closed; i += 1 {
				chunk := [3]byte{byte(i), byte(i >> 8), 7}
				link_write(&n.links[0], 0, chunk[:])
				writes += 1
				until := n.now + rtt
				for n.now < until && net_step(&n) {
				}
			}
			during := n.packets - first
			each := f64(during) / f64(writes)
			fmt.printfln("rtt %d ms, handshake measured %v: %d packets until first measured; %.1f a write", c.rtt, slow, first, each)
			testing.expectf(t, each <= c.write, "rtt %d ms: %.1f packets a write, at most %.1f", c.rtt, each, c.write)
			if slow {
				testing.expectf(t, f64(first) <= c.first, "rtt %d ms: %d packets until measured, at most %.0f", c.rtt, first, c.first)
			}
		}
	}
}

// The handshake measures the path, on each side, when only one message of it was sent; and not when more were, as when
// knocking at a NAT's door, for the answer may then be to any.
@(test)
link_handshake_measures_the_path :: proc(t: ^testing.T) {
	for knocks in 1 ..= 2 {
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		for &l in n.links {
			link_destroy(&l)
		}
		secrets: [2]zsp.Key32
		for &s in secrets {
			for &b in s {
				b = byte(rand.uint32())
			}
		}
		space: zsp.Key32
		a, b := &n.links[0], &n.links[1]
		testing.expect(t, link_dial(a, secrets[0], zsp.x25519_public(secrets[1]), space))
		buf: [PACKET_MAX]byte
		first: []byte
		for _ in 0 ..< knocks {
			first = link_hello(a, buf[:], n.now)
			n.now += 200 * MS
		}
		testing.expect(t, link_answer(b, secrets[1], space, first))
		n.now += 1500 * MS
		second := link_hello(b, buf[:], n.now)
		n.now += 1500 * MS
		testing.expect(t, link_input(a, second, n.now))
		out: [PACKET_MAX]byte
		confirm := link_output(a, out[:], n.now)
		n.now += 1500 * MS
		link_input(b, confirm, n.now)
		if knocks == 1 {
			testing.expectf(t, a.sampled && abs(a.srtt - f64(3200 * MS)) < 1 && b.sampled && abs(b.srtt - f64(3000 * MS)) < 1, "srtt %v and %v", a.srtt, b.srtt)
		} else {
			testing.expectf(t, !a.sampled && b.sampled, "dialler measured %v, answerer %v", a.sampled, b.sampled)
		}
	}
}

// A handshake answered only after LINK_GIVE_UP or more, on either side (held up on the way, or by a stall), measures
// nothing: a path so slow is never kept, and taken for its round trip that wait would leave the link no room to probe in.
@(test)
link_handshake_held_measures_nothing :: proc(t: ^testing.T) {
	for held_side in 0 ..< 2 {
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		for &l in n.links {
			link_destroy(&l)
		}
		secrets: [2]zsp.Key32
		for &s in secrets {
			for &b in s {
				b = byte(rand.uint32())
			}
		}
		space: zsp.Key32
		a, b := &n.links[0], &n.links[1]
		testing.expect(t, link_dial(a, secrets[0], zsp.x25519_public(secrets[1]), space))
		buf: [PACKET_MAX]byte
		testing.expect(t, link_answer(b, secrets[1], space, link_hello(a, buf[:], n.now)))
		n.now += 10 * MS
		second := link_hello(b, buf[:], n.now)
		n.now += 10 * MS if held_side == 1 else 60_000 * MS // the second message held up, or the first data after it
		testing.expect(t, link_input(a, second, n.now))
		out: [PACKET_MAX]byte
		confirm := link_output(a, out[:], n.now)
		n.now += 60_000 * MS if held_side == 1 else 10 * MS
		link_input(b, confirm, n.now)
		held := a if held_side == 0 else b
		testing.expectf(t, !held.sampled && held.srtt < f64(LINK_GIVE_UP), "%s: measured %v, srtt %v ms", "dialler" if held_side == 0 else "answerer", held.sampled, held.srtt / 1000)
	}
}
