#+build !js
package pipe

import "core:math/rand"
import "core:testing"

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
