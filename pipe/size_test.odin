#+build !js
package pipe

import "core:math/rand"
import "core:testing"
import "../zsp"

// A link's packets are no larger than a probe proved its path carries; and when the path comes to carry less, as when
// a route comes to go by a VPN, they are soon as small as every path carries again, rather than lost for good.

// Until a probe of PACKET_MAX has been answered, as it is once a link has said something.
@(private)
net_proven :: proc(t: ^testing.T, n: ^Net, loc := #caller_location) {
	link_write(&n.links[0], 0, {1, 2, 3})
	for net_step(n) {}
	testing.expect_value(t, n.links[0].mtu, PACKET_MAX, loc = loc)
	testing.expect(t, n.links[0].proven, loc = loc)
}

// So much of stream 0, written as the link takes it, until all has arrived, or nothing more will happen: in how long,
// of the network's time, and whether all of it arrived as written.
@(private)
net_bulk :: proc(n: ^Net, total: int) -> (took: Time, whole: bool) {
	start := n.now
	before := len(n.got[1])
	chunk: [16 << 10]byte
	written := 0
	for {
		for written < total && link_room(&n.links[0]) >= len(chunk) {
			for &b, i in chunk {
				b = byte((written + i) * 7)
			}
			link_write(&n.links[0], 0, chunk[:])
			written += len(chunk)
		}
		if !net_step(n) || n.now - start > 60_000 * MS {
			break
		}
	}
	got := n.got[1][before:]
	whole = written == total && len(got) == total
	for i in 0 ..< min(len(got), total) {
		if got[i] != byte(i * 7) {
			whole = false
			break
		}
	}
	return n.now - start, whole
}

// The host says a packet was refused as too large, as Linux does of a GSO batch, or any packet of a socket that
// fragments nothing, once the route goes by a narrower interface: the link falls back to PACKET at once, gives again
// what the refused packet carried, without taking it for loss or congestion, and probes again later, once in use.
@(test)
link_too_big_falls_back_and_probes_again :: proc(t: ^testing.T) {
	state := rand.create(21)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	n.rate = 12.5 // 100 Mbit/s
	net_proven(t, &n)
	wide, wide_whole := net_bulk(&n, 1 << 20)
	testing.expect(t, wide_whole)

	// The route now goes by an interface of 1420, as WireGuard's: 1452 and an IPv4 header are refused.
	n.mtu, n.refuse = 1420, true
	l := &n.links[0]
	lost := l.lost_packets
	narrow, narrow_whole := net_bulk(&n, 1 << 20)
	testing.expect(t, narrow_whole, "a megabyte arrives whole by the narrower path")
	testing.expect_value(t, l.mtu, PACKET)
	testing.expect(t, !l.proven)
	testing.expectf(t, n.refused == 1, "%d packets refused: only the first after the path narrowed should be", n.refused)
	testing.expectf(t, l.lost_packets == lost, "%d packets taken for lost, where none was", l.lost_packets - lost)
	// The same megabyte, in packets a sixth smaller, with no loss: about as long as by the wider path, not the many
	// timeouts that losing every packet larger than the path would cost.
	testing.expectf(t, narrow * 4 <= wide * 5, "%v ms by the narrower path, %v ms by the wider", narrow / MS, wide / MS)

	// Idle, it sends nothing, however long: not even a probe.
	packets := n.packets
	n.now += 2 * PROBE_AGAIN
	testing.expect(t, !net_step(&n) && n.packets == packets)
	// In use again after PROBE_AGAIN, it probes again: still refused, so still PACKET, and later probed again.
	net_bulk(&n, 64 << 10)
	testing.expectf(t, n.refused == 2, "%d refused: the probe again should be, alone", n.refused)
	testing.expect_value(t, l.mtu, PACKET)
	testing.expect(t, l.probe_again > n.now)
	// And once the route goes back, the next probe proves the wider path again.
	n.mtu = 1500
	n.now = l.probe_again
	again, again_whole := net_bulk(&n, 64 << 10)
	testing.expect(t, again_whole)
	for net_step(&n) {}
	testing.expect_value(t, l.mtu, PACKET_MAX)
	testing.expect(t, again < 1000 * MS)
}

// The path narrows with no word of it, as when ICMP is lost or filtered, or ignored, as the host's sockets ignore what it
// says of the path's size: every packet larger than the path is lost on the way. Two timeouts running, the link falls
// back to PACKET, and goes on; not, as it was, losing every full packet, and every one that carried it again, until it
// was given up for dead.
@(test)
link_narrows_when_large_packets_vanish :: proc(t: ^testing.T) {
	state := rand.create(22)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	n.rate = 12.5
	net_proven(t, &n)
	wide, _ := net_bulk(&n, 1 << 20)

	n.mtu = 1420
	l := &n.links[0]
	narrow, whole := net_bulk(&n, 1 << 20)
	testing.expect(t, whole, "a megabyte arrives whole by the narrower path")
	testing.expect_value(t, l.state, Link_State.Open)
	testing.expect_value(t, l.mtu, PACKET)
	testing.expectf(t, narrow < wide + 1000 * MS, "%v ms by the narrower path, %v ms by the wider", narrow / MS, wide / MS)
	// Its probes, once idle, were lost too: it stays at PACKET, and probes again once in use after PROBE_AGAIN.
	testing.expect_value(t, l.path_probes, MAX_PATH_PROBES)
	n.mtu = 1500
	n.now += PROBE_AGAIN
	net_bulk(&n, 64 << 10)
	for net_step(&n) {}
	testing.expect_value(t, l.mtu, PACKET_MAX)
}

// A datagram queued when the path narrowed that is too large to go now is dropped, as any datagram may be, rather than
// left first in line for ever, with every datagram after it.
@(test)
link_too_big_drops_datagrams_that_no_longer_fit :: proc(t: ^testing.T) {
	state := rand.create(23)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	net_proven(t, &n)
	got: [dynamic]int
	defer delete(got)
	n.links[1].data = &got
	n.links[1].on_datagram = proc(l: ^Link, bytes: []byte) {
		append((^[dynamic]int)(l.data), len(bytes))
	}
	big: [1400]byte
	n.mtu, n.refuse = 1420, true
	testing.expect(t, link_datagram(&n.links[0], big[:]))
	testing.expect(t, link_datagram(&n.links[0], big[:]))
	testing.expect(t, link_datagram(&n.links[0], big[:100]))
	for net_step(&n) {}
	testing.expect_value(t, n.refused, 1)
	testing.expect_value(t, len(n.links[0].datagrams), 0)
	testing.expectf(t, len(got) == 1 && got[0] == 100, "datagrams arrived of %v bytes", got[:])
	// And none larger than now fits is taken.
	testing.expect(t, !link_datagram(&n.links[0], big[:]))
}

// A probe answered later than its timeout, as by a peer whose loop was busy just then, proves the path all the same: it
// was given up for lost, and its answer, coming after, was once ignored. Three of them so, and the link kept to PACKET
// for good.
@(test)
link_probe_answered_late_proves_the_path :: proc(t: ^testing.T) {
	state := rand.create(24)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	n.late = 300 * MS
	net_proven(t, &n)
	testing.expectf(t, n.probed[0] >= 1 && n.probed[0] <= MAX_PATH_PROBES, "%d probes sent", n.probed[0])
}

// The peer acknowledges the probe's number, which it never got, as anyone may who sees the numbers either side of it
// come and not it: that proves nothing, as only the probe's Probed does, which only who got it can say.
@(test)
link_probe_acknowledged_unseen_proves_nothing :: proc(t: ^testing.T) {
	state := rand.create(25)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	n.mtu = 1420 // what goes by it larger is lost on the way
	l := &n.links[0]
	link_write(l, 0, {1, 2, 3})
	for !(l.acked_any && l.in_flight == 0) && net_step(&n) {}
	// What it sends next, idle, is a probe, which is lost on the way; and the peer says it came, as it goes.
	testing.expect_value(t, l.path_probes, 0)
	probe := link_next(l)
	range_add(&n.links[1].seen, probe)
	n.links[1].ack_due = n.now
	net_step(&n)
	testing.expect_value(t, l.path_probes, 1)
	testing.expect_value(t, link_next(l), probe + 1)
	for net_step(&n) {}
	testing.expect_value(t, l.mtu, PACKET)
	testing.expect(t, !l.proven)
	// Nor does a Probed of a nonce the link never sent.
	nonce: Nonce = {1, 2, 3, 4, 5, 6, 7, 8}
	link_probed(l, nonce, n.now)
	testing.expect_value(t, l.mtu, PACKET)
}

// A probe that went before the link found its path narrower proves nothing, whenever its Probed comes: it went by the
// path as it was. Here its answer is late, and meanwhile the route goes by an interface of 1420, which refuses the next.
@(test)
link_probe_from_before_the_path_narrowed_proves_nothing :: proc(t: ^testing.T) {
	state := rand.create(26)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	n.late = 300 * MS
	l := &n.links[0]
	link_write(l, 0, {1, 2, 3})
	for l.path_probes == 0 && net_step(&n) {}
	start := n.now
	n.mtu, n.refuse = 1420, true
	for net_step(&n) {}
	testing.expectf(t, n.refused >= 1, "no probe was refused")
	testing.expectf(t, n.now - start > n.late, "the first probe's answer did not come late")
	testing.expect_value(t, l.mtu, PACKET)
	testing.expect(t, !l.proven)
}

// A path that never carries PACKET_MAX is probed again every PROBE_AGAIN while in use, MAX_PATH_PROBES times at most,
// however its link came to be at PACKET: as it always was, or by falling back from a size proved (link_expire), as once
// it was probed no more after a minute.
@(test)
link_probes_again_every_while_in_use :: proc(t: ^testing.T) {
	for proven_first in ([]bool{false, true}) {
		state := rand.create(27)
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = 5 * MS
		n.rate = 12.5
		l := &n.links[0]
		if proven_first {
			net_proven(t, &n)
		}
		n.mtu = 1420 // what is larger is lost on the way, with no word of it
		for round in 0 ..< 5 {
			before := n.probed[0]
			_, whole := net_bulk(&n, 256 << 10)
			testing.expect(t, whole)
			for net_step(&n) {}
			// In use again within PROBE_AGAIN: no probe more.
			net_bulk(&n, 64 << 10)
			for net_step(&n) {}
			sent := n.probed[0] - before
			testing.expectf(t, sent >= 1 && sent <= MAX_PATH_PROBES, "proven first %v, round %d: %d probes", proven_first, round, sent)
			testing.expect_value(t, l.mtu, PACKET)
			testing.expect_value(t, l.state, Link_State.Open)
			n.now += PROBE_AGAIN
		}
	}
}

// The path narrows with no word of it, as before, while small packets get through and are acknowledged: the short last
// packet of what stream 0 has written, and a datagram every tenth of a second, sent alone once all of that is in flight. Every packet of PACKET_MAX was
// lost, and every one that carried it again, and the link kept to its size for ever, for no timeout came twice running:
// 0 of 64 KiB arrived in 30 seconds. Packets larger than PACKET lost BIG_LOST in a row, none as large acknowledged since,
// narrow it, as soon as a small one's acknowledgement says they were lost: within a few round trips.
@(test)
link_narrows_when_only_small_packets_get_through :: proc(t: ^testing.T) {
	state := rand.create(28)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 50 * MS
	n.rate = 12.5
	net_proven(t, &n)
	l := &n.links[0]
	before := len(n.got[1])
	n.mtu = 1420
	data: [8 << 10]byte // all of it in flight at once, so that what follows it goes alone
	for &b, i in data {
		b = byte(i * 7)
	}
	link_write(l, 0, data[:])
	start := n.now
	small := [32]byte{}
	next := n.now
	for n.now - start < 30_000 * MS && len(n.got[1]) - before < len(data) {
		if n.now >= next {
			link_datagram(l, small[:])
			next += 100 * MS
		}
		if !net_step(&n) {
			break
		}
		n.now = min(n.now, next) // and at each tenth of a second, whatever else is due
	}
	testing.expectf(t, len(n.got[1]) - before == len(data), "%d of %d bytes in %v ms", len(n.got[1]) - before, len(data), (n.now - start) / MS)
	testing.expect_value(t, l.mtu, PACKET)
	testing.expect_value(t, l.state, Link_State.Open)
	// The short last packet's acknowledgement a round trip (100 ms) in, which says the larger before it were lost, and
	// what they carried sent again at PACKET and acknowledged a round trip after that.
	testing.expectf(t, n.now - start <= 300 * MS, "%v ms", (n.now - start) / MS)
}

// And so when the peer, to keep the link at a size the path does not carry, acknowledges packets the link gave up for
// lost, as anyone can name who sees the numbers either side of them come: each says the peer is there (#69), and no
// timeout came twice running. Only a packet larger than PACKET acknowledged in flight says the path still carries it.
@(test)
link_narrows_however_the_peer_acknowledges_what_was_lost :: proc(t: ^testing.T) {
	state := rand.create(29)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS // its word comes before the next timeout
	n.rate = 12.5
	net_proven(t, &n)
	l := &n.links[0]
	before := len(n.got[1])
	n.mtu = 1420
	data: [4 << 10]byte // all of it in flight at once: each timeout gives up the oldest
	link_write(l, 0, data[:])
	small := [32]byte{}
	link_datagram(l, small[:]) // which gets through, so that what is larger has waited longest when the timeout comes
	start := n.now
	forged := 0
	flying := make([dynamic]u64, context.temp_allocator)
	for n.now - start < 15_000 * MS && len(n.got[1]) - before < len(data) {
		clear(&flying)
		for p, i in link_sent(l) {
			if p.time != 0 {
				append(&flying, l.sent_base + u64(i))
			}
		}
		net_push(&n, 0)
		// The peer says at once it has what the link gave up on.
		for number in flying {
			if (number < l.sent_base || link_sent(l)[number - l.sent_base].time == 0) && !range_contains(n.links[1].seen[:], number) {
				range_add(&n.links[1].seen, number)
				n.links[1].ack_due = n.now
				forged += 1
			}
		}
		if !net_step(&n) {
			break
		}
	}
	testing.expectf(t, forged > 0, "the peer had nothing given up to acknowledge")
	testing.expectf(t, len(n.got[1]) - before == len(data), "%d of %d bytes in %v ms, %d acknowledgements forged", len(n.got[1]) - before, len(data), (n.now - start) / MS, forged)
	testing.expect_value(t, l.mtu, PACKET)
}

// A Probed withheld from one round of probes proves nothing in another: the path may have narrowed between, as here,
// ten minutes later, and once proved again PACKET_MAX of a path that drops it. Nor one too late, in its own round.
@(test)
link_probe_from_another_round_proves_nothing :: proc(t: ^testing.T) {
	state := rand.create(30)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	n.mtu = 1420 // the probes are lost, and the peer keeps the second's nonce, as though it came
	l := &n.links[0]
	link_write(l, 0, {1, 2, 3})
	for net_step(&n) {}
	testing.expect_value(t, l.path_probes, MAX_PATH_PROBES)
	kept := l.probing[1]
	// Ten minutes later, in use: a new round, its first probe sent; then the old nonce.
	n.now += 10 * 60_000 * MS
	link_write(l, 0, {4, 5, 6})
	for l.path_probes != 1 && net_step(&n) {}
	testing.expect_value(t, l.path_probes, 1)
	link_probed(l, kept, n.now)
	testing.expect_value(t, l.mtu, PACKET)
	// Its own round's, later than PROBED_WITHIN after it went.
	late := l.probing[0]
	link_probed(l, late, n.now + PROBED_WITHIN + 1)
	testing.expect_value(t, l.mtu, PACKET)
	// And in time, it proves.
	link_probed(l, late, n.now)
	testing.expect_value(t, l.mtu, PACKET_MAX)
}

// A link heard from another address is on another path: what was proven of the last says nothing of it.
@(test)
link_moved_probes_its_new_path :: proc(t: ^testing.T) {
	state := rand.create(31)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	net_proven(t, &n)
	l := &n.links[0]
	link_moved(l, n.now)
	testing.expect_value(t, l.mtu, PACKET)
	testing.expect(t, !l.proven)
	// Probed again at once, in use, and proven if it carries PACKET_MAX.
	probed := n.probed[0]
	link_write(l, 0, {1})
	for net_step(&n) {}
	testing.expect_value(t, n.probed[0], probed + 1)
	testing.expect_value(t, l.mtu, PACKET_MAX)
}

// A probe that comes whole, but in a packet not taken, as one with a frame the link does not know, is as one that
// never came: no Probed is said of it.
@(test)
link_probe_in_a_packet_not_taken_is_not_answered :: proc(t: ^testing.T) {
	state := rand.create(32)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 5 * MS
	link_write(&n.links[0], 0, {1})
	for net_step(&n) {}
	l := &n.links[0]
	buf: [PACKET_MAX]byte
	w := zsp_writer(buf[:PACKET_MAX - zsp.TAG])
	w.pos = HEAD
	put(&w, byte(Frame.Probe))
	put_bytes(&w, []byte{1, 2, 3, 4, 5, 6, 7, 8})
	put(&w, 99)
	out := link_seal(l, buf[:], w.pos)
	append(&l.sent, Sent{}) // its number, used
	link_input(&n.links[1], out, n.now)
	_, echoing := n.links[1].probed.?
	testing.expect(t, !echoing, "a Probe in a packet not taken is to be answered")
}

// A path of 1420, as WireGuard's, IPsec's, GRE's or IPv6 over PPPoE, carries packets up to some 1390 and drops those
// larger: packets of sizes between PACKET and PACKET_MAX that get through say nothing of the larger ones lost. They
// once answered for them, and the link never narrowed: stream 0's 4 KiB went in packets of some 1430, all lost, beside
// another stream's 1280 bytes, or a datagram of 1250, every 50 ms, which got through: 0 of 4096 in 30 s, or 138.
@(test)
link_narrows_though_smaller_large_packets_get_through :: proc(t: ^testing.T) {
	for datagrams in ([]bool{false, true}) {
		state := rand.create(33)
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = 20 * MS
		n.rate = 12.5
		net_proven(t, &n)
		l := &n.links[0]
		n.mtu = 1420
		before := len(n.got[1])
		data: [4096]byte
		for &b, i in data {
			b = byte(i * 3)
		}
		testing.expect(t, link_write(l, 0, data[:]))
		other, ok := link_open(l, 1, 0)
		testing.expect(t, ok)
		start := n.now
		next := start + 10 * MS
		middling: [1280]byte
		for n.now - start < 30_000 * MS && len(n.got[1]) - before < len(data) && l.state == .Open {
			if n.now >= next {
				if datagrams {
					link_datagram(l, middling[:1250])
				} else {
					link_write(l, other, middling[:])
				}
				next += 50 * MS
			}
			if !net_step(&n) {
				n.now = next
			}
			n.now = min(n.now, next)
		}
		testing.expectf(t, len(n.got[1]) - before == len(data), "datagrams %v: %d of %d in %v ms", datagrams, len(n.got[1]) - before, len(data), (n.now - start) / MS)
		testing.expectf(t, l.mtu == PACKET && l.state == .Open, "datagrams %v: %v at %d", datagrams, l.state, l.mtu)
	}
}
