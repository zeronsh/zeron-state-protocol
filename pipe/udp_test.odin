#+build !js
package pipe

import "core:container/priority_queue"
import "core:math/rand"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:os"
import "core:strings"
import "core:slice"
import "core:testing"
import "../zsp"

@(private)
Flight :: struct {
	at:    Time,
	order: int,
	to:    int,
	size:  int,
	bytes: [PACKET_MAX]byte,
}

@(private)
Net :: struct {
	links:    [2]Link,
	flights:  priority_queue.Priority_Queue(^Flight),
	now:      Time,
	order:    int,
	loss:     f32,
	delay:    Time,
	jitter:   int,
	rate:     f64,
	free_at:  [2]f64,
	mtu:      int,
	packets:  int,
	got:      [2][dynamic]byte,
	gotten:   [2]int,
}

@(private)
net_init :: proc(t: ^testing.T, n: ^Net) {
	n.now = 1000
	n.mtu = 1500
	priority_queue.init(&n.flights, proc(a, b: ^Flight) -> bool {return a.at < b.at || (a.at == b.at && a.order < b.order)}, priority_queue.default_swap_proc(^Flight))
	secrets: [2]zsp.Key32
	for &s in secrets {
		for &b in s {
			b = byte(rand.uint32())
		}
	}
	space: zsp.Key32
	testing.expect(t, link_dial(&n.links[0], secrets[0], zsp.x25519_public(secrets[1]), space))
	buf: [PACKET_MAX]byte
	testing.expect(t, link_answer(&n.links[1], secrets[1], space, link_hello(&n.links[0], buf[:])))
	testing.expect(t, n.links[1].channel.peer == zsp.x25519_public(secrets[0]))
	testing.expect(t, link_input(&n.links[0], link_hello(&n.links[1], buf[:]), n.now))
	for &l, i in n.links {
		l.data = &n.got[i]
		l.on_stream = proc(l: ^Link, id: u64, bytes: []byte, event: Stream_Event) {
			if id == 0 {
				append((^[dynamic]byte)(l.data), ..bytes)
			}
		}
	}
}

@(private)
net_destroy :: proc(n: ^Net) {
	for &l in n.links {
		link_destroy(&l)
	}
	for &g in n.got {
		delete(g)
	}
	for priority_queue.len(n.flights) > 0 {
		free(priority_queue.pop(&n.flights))
	}
	priority_queue.destroy(&n.flights)
}

@(private)
net_push :: proc(n: ^Net, from: int) {
	for net_push_one(n, from) {}
}

@(private)
net_push_one :: proc(n: ^Net, from: int) -> bool {
	buf: [PACKET_MAX]byte
	out := link_output(&n.links[from], buf[:], n.now)
	if out == nil {
		return false
	}
	n.packets += 1
	if rand.float32() < n.loss || len(out) + 28 > n.mtu {
		return true
	}
	at := f64(n.now)
	if n.rate > 0 {
		n.free_at[from] = max(n.free_at[from], at) + f64(len(out)) / n.rate
		if n.free_at[from] - at > 100_000 {
			n.free_at[from] -= f64(len(out)) / n.rate
			return true
		}
		at = n.free_at[from]
	}
	many := (2 if rand.float32() < n.loss else 1)
	for _ in 0 ..< many {
		f := new(Flight)
		n.order += 1
		f.at, f.order, f.to, f.size = Time(at) + n.delay + Time(rand.int_max(n.jitter + 1)), n.order, 1 - from, len(out)
		copy(f.bytes[:], out)
		priority_queue.push(&n.flights, f)
	}
	return true
}

@(private)
net_step :: proc(n: ^Net) -> bool {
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
	if next == 0 {
		return false
	}
	n.now = max(n.now, next)
	for priority_queue.len(n.flights) > 0 && priority_queue.peek(n.flights).at <= n.now {
		f := priority_queue.pop(&n.flights)
		link_input(&n.links[f.to], f.bytes[:f.size], n.now)
		free(f)
	}
	return true
}

@(test)
link_delivers :: proc(t: ^testing.T) {
	for seed in 0 ..< 12 {
		state := rand.create(u64(seed))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.loss = f32(seed % 4) * 0.07
		n.delay = Time(1 + seed * 7) * MS
		n.jitter = seed % 3 * 10_000
		n.mtu = 1500 if seed % 2 == 0 else 1280
		sent: [2][dynamic]byte
		defer delete(sent[0])
		defer delete(sent[1])
		for i in 0 ..< 200 {
			from := rand.int_max(2)
			chunk: [3000]byte
			for &b in chunk {
				b = byte(rand.uint32())
			}
			size := min(rand.int_max(len(chunk)), max(link_room(&n.links[from]), 0))
			link_write(&n.links[from], 0, chunk[:size])
			append(&sent[from], ..chunk[:size])
			many_2 := rand.int_max(6)
			for _ in 0 ..< many_2 {
				net_step(&n)
			}
			if i % 50 == 0 {
				_ = link_datagram(&n.links[from], chunk[:100])
			}
		}
		steps := 0
		for net_step(&n) && steps < 200_000 {
			steps += 1
		}
		testing.expect(t, steps < 200_000)
		testing.expect(t, string(n.got[1][:]) == string(sent[0][:]))
		testing.expect(t, string(n.got[0][:]) == string(sent[1][:]))
		testing.expect_value(t, n.links[0].state, Link_State.Open)
		testing.expect_value(t, n.links[0].mtu, PACKET_MAX if n.mtu == 1500 else PACKET)
		packets := n.packets
		n.now += 10_000_000 * MS
		testing.expect_value(t, link_deadline(&n.links[0]), 0)
		testing.expect(t, !net_step(&n) && n.packets == packets)
	}
}

@(test)
link_fills_the_pipe :: proc(t: ^testing.T) {
	state := rand.create(7)
	context.random_generator = rand.default_random_generator(&state)
	for loss in ([]f32{0, 0.005, 0.03}) {
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.rate = 2.5
		n.delay = 20 * MS
		n.loss = loss
		chunk: [16 << 10]byte
		total := 0
		start := n.now
		for n.now - start < 4000 * MS {
			for link_room(&n.links[0]) > len(chunk) {
				link_write(&n.links[0], 0, chunk[:])
				total += len(chunk)
			}
			net_step(&n)
		}
		share := f64(len(n.got[1])) / (2.5 * 4_000_000)
		testing.expectf(t, share > 0.7, "loss %v used %.2f of the bottleneck", loss, share)
	}
}

@(test)
link_notices_death :: proc(t: ^testing.T) {
	state := rand.create(8)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 10 * MS
	for net_step(&n) {}
	n.loss = 1
	link_write(&n.links[0], 0, {1, 2, 3})
	start := n.now
	for net_step(&n) {}
	testing.expect_value(t, n.links[0].state, Link_State.Closed)
	testing.expectf(t, n.now - start < 20_000 * MS, "took %v ms", (n.now - start) / MS)
}

@(test)
link_ignores_replays :: proc(t: ^testing.T) {
	state := rand.create(9)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	for net_step(&n) {}
	got := 0
	n.links[1].data = &got
	n.links[1].on_datagram = proc(l: ^Link, bytes: []byte) {(^int)(l.data)^ += 1}
	kept: [dynamic][]byte
	defer delete(kept)
	for _ in 0 ..< 200 {
		testing.expect(t, link_datagram(&n.links[0], {1, 2, 3}))
		buf: [PACKET_MAX]byte
		out := link_output(&n.links[0], buf[:], n.now)
		copied := make([]byte, len(out), context.temp_allocator)
		copy(copied, out)
		append(&kept, copied)
		n.links[0].in_flight = 0
	}
	feed :: proc(n: ^Net, p: []byte) -> bool {
		b := make([]byte, len(p), context.temp_allocator)
		copy(b, p)
		return link_input(&n.links[1], b, n.now)
	}
	for i := 0; i < 200; i += 2 {
		feed(&n, kept[i])
	}
	for i := 151; i < 200; i += 2 {
		feed(&n, kept[i])
	}
	before := got
	for p in kept[:150] {
		testing.expect(t, !feed(&n, p))
	}
	for i := 0; i < 150; i += 2 {
		testing.expect(t, !feed(&n, kept[i]))
	}
	testing.expectf(t, got - before <= 64, "%d", got - before)
	again := got
	for p in kept {
		testing.expect(t, !feed(&n, p))
	}
	testing.expect_value(t, got, again)
}

@(test)
link_packs_to_the_brim :: proc(t: ^testing.T) {
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	for net_step(&n) {}
	for size in n.links[0].mtu - HEAD - zsp.TAG - 24 ..= n.links[0].mtu - HEAD - zsp.TAG - 4 {
		d := make([]byte, size, context.temp_allocator)
		link_datagram(&n.links[0], d)
		link_write(&n.links[0], 0, d)
		for net_step(&n) {}
	}
}

@(test)
link_holds_what_it_accepts :: proc(t: ^testing.T) {
	state := rand.create(11)
	context.random_generator = rand.default_random_generator(&state)
	for _ in 0 ..< 12 {
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		l := &n.links[1]
		want: [400]byte
		for &b in want {
			b = byte(rand.uint32())
		}
		have: [400]bool
		for _ in 0 ..< 30 {
			lo := 1 + rand.int_max(398)
			hi := lo + 1 + rand.int_max(min(80, 400 - lo))
			if link_stream(l, 0, u64(lo), want[lo:hi], false) {
				for &h in have[lo:hi] {
					h = true
				}
			}
		}
		testing.expect_value(t, len(n.got[1]), 0)
		link_stream(l, 0, 0, want[:1], false)
		for h, i in have {
			if i > 0 && !h {
				link_stream(l, 0, u64(i), want[i:][:1], false)
			}
		}
		testing.expect(t, string(n.got[1][:]) == string(want[:]))
	}
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	refused := 0
	crumb := [1]byte{7}
	for i := u64(STREAM_WINDOW) - 1; i > 1; i -= 2 {
		refused += 0 if link_stream(&n.links[1], 0, i, crumb[:], false) else 1
	}
	testing.expect(t, n.links[1].early <= MAX_EARLY && refused > 0)
}

@(test)
link_outlasts_a_pause :: proc(t: ^testing.T) {
	state := rand.create(9)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 500
	for i in 0 ..< 50 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	n.loss = 1
	link_write(&n.links[0], 0, {4, 5, 6})
	start := n.now
	for n.now - start < 3000 * MS && net_step(&n) {
	}
	testing.expectf(t, n.links[0].state == .Open, "closed after %v ms of silence", (n.now - start) / MS)
	n.loss = 0
	for net_step(&n) {
	}
	testing.expect(t, n.links[0].state == .Open && n.links[1].state == .Open)
	testing.expect(t, strings.has_suffix(string(n.got[1][:]), "\x04\x05\x06"))
}

@(test)
link_probes_with_what_is_new :: proc(t: ^testing.T) {
	state := rand.create(10)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 500
	for i in 0 ..< 50 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	a := &n.links[0]
	s := a.streams[0]
	sent := make([dynamic]byte, context.temp_allocator)
	append(&sent, ..n.got[1][:])
	chunk: [8 << 10]byte
	for &b in chunk {
		b = byte(rand.uint32())
	}
	for link_room(a) > len(chunk) && f64(len(sent)) < 4 * a.window {
		testing.expect(t, link_write(a, 0, chunk[:]))
		append(&sent, ..chunk[:])
	}
	net_push(&n, 0)
	testing.expect(t, a.in_flight > 0 && link_sendable(a), "nothing in flight, or nothing more to send")
	n.now = link_timeout(a)
	next, first := s.out_next, link_next(a)
	net_push(&n, 0)
	testing.expect(t, link_next(a) > first, "no probe")
	for &p, i in link_sent(a) {
		if a.sent_base + u64(i) >= first {
			for c in link_chunks(a, &p) {
				testing.expectf(t, c.lo >= next, "the probe sent %v..%v again, which was only late", c.lo, c.hi)
			}
		}
	}
	testing.expect(t, s.out_next > next, "the probe carried nothing new")
	steps := 0
	for net_step(&n) && steps < 100_000 {
		steps += 1
	}
	testing.expect(t, steps < 100_000)
	testing.expect(t, string(n.got[1][:]) == string(sent[:]))
}

@(test)
link_probe_finds_a_lost_tail :: proc(t: ^testing.T) {
	state := rand.create(11)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 500
	for i in 0 ..< 50 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	a := &n.links[0]
	sent := make([dynamic]byte, context.temp_allocator)
	append(&sent, ..n.got[1][:])
	chunk: [8 << 10]byte
	for &b in chunk {
		b = byte(rand.uint32())
	}
	for link_room(a) > len(chunk) && f64(len(sent)) < 4 * a.window {
		testing.expect(t, link_write(a, 0, chunk[:]))
		append(&sent, ..chunk[:])
	}
	n.loss = 1
	net_push(&n, 0)
	n.loss = 0
	testing.expect(t, a.in_flight > 0 && link_sendable(a))
	steps := 0
	for net_step(&n) && steps < 100_000 {
		steps += 1
	}
	testing.expect(t, steps < 100_000)
	testing.expect(t, string(n.got[1][:]) == string(sent[:]))
	testing.expect_value(t, a.state, Link_State.Open)
}

@(test)
link_probe_unanswered_sends_the_oldest :: proc(t: ^testing.T) {
	secrets: [2]zsp.Key32
	secrets[0][0], secrets[1][0] = 1, 2
	space: zsp.Key32
	a, b: Link
	defer link_destroy(&a)
	defer link_destroy(&b)
	got := 0
	b.data = &got
	b.on_stream = proc(l: ^Link, id: u64, bytes: []byte, event: Stream_Event) {
		if event == .Data {
			(^int)(l.data)^ += len(bytes)
		}
	}
	now: Time = 1000
	buf: [PACKET_MAX]byte
	testing.expect(t, link_dial(&a, secrets[0], zsp.x25519_public(secrets[1]), space))
	testing.expect(t, link_answer(&b, secrets[1], space, link_hello(&a, buf[:])))
	testing.expect(t, link_input(&a, link_hello(&b, buf[:]), now))
	exchange :: proc(a, b: ^Link, now: ^Time, buf: []byte) -> (moved: bool) {
		for p := link_output(a, buf, now^); p != nil; p = link_output(a, buf, now^) {
			link_input(b, p, now^ + 5 * MS)
			moved = true
		}
		now^ += 5 * MS
		for p := link_output(b, buf, now^); p != nil; p = link_output(b, buf, now^) {
			link_input(a, p, now^ + 5 * MS)
			moved = true
		}
		now^ += 5 * MS
		return
	}
	s, opened := link_open(&a, 5)
	testing.expect(t, opened)
	chunk: [4096]byte
	written := 0
	for _ in 0 ..< 25 {
		for link_room(&a, s) >= len(chunk) && a.held <= 6 << 20 {
			testing.expect(t, link_write(&a, s, chunk[:]))
			written += len(chunk)
		}
		exchange(&a, &b, &now, buf[:])
	}
	for i := 0; i < 5000 && (exchange(&a, &b, &now, buf[:]) || a.in_flight > 0); i += 1 {
	}
	testing.expect_value(t, got, written)
	for _ in 0 ..< 2500 {
		testing.expect(t, link_write(&a, s, chunk[:]))
		written += len(chunk)
	}
	for i := 0; ; i += 1 {
		p := link_output(&a, buf[:], now)
		if p == nil {
			break
		}
		if i % 2 == 1 && b.early < MAX_EARLY * 3 / 4 {
			link_input(&b, p, now + 5 * MS)
		}
	}
	for link_output(&b, buf[:], now + 10 * MS) != nil {
	}
	now += 10 * MS
	testing.expectf(t, b.early == MAX_EARLY * 3 / 4, "%d pieces held early, not as many as are taken", b.early)
	testing.expect(t, link_sendable(&a), "nothing more to send")
	for i := 0; i < 50_000 && a.state == .Open && got < written; i += 1 {
		next := now + 10 * MS
		for d in ([2]Time{link_deadline(&a), link_deadline(&b)}) {
			if d > now && d < next {
				next = d
			}
		}
		now = next
		exchange(&a, &b, &now, buf[:])
	}
	testing.expectf(t, a.state == .Open && got == written, "%v, %d of %d delivered, %d held early", a.state, got, written, b.early)
}

@(test)
link_probe_carries_the_oldest :: proc(t: ^testing.T) {
	state := rand.create(12)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 500
	for i in 0 ..< 50 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	a := &n.links[0]
	less, opened := link_open(a, 5)
	testing.expect(t, opened)
	more, opened_too := link_open(a, 4)
	testing.expect(t, opened_too)
	chunk: [8 << 10]byte
	testing.expect(t, link_write(a, less, chunk[:]))
	n.loss = 1
	net_push(&n, 0)
	n.loss = 0
	testing.expect(t, stream_find(a, less).out_next > 0 && a.in_flight > 0)
	for link_room(a, more) >= len(chunk) && f64(a.held) < 4 * a.window {
		testing.expect(t, link_write(a, more, chunk[:]))
	}
	a.window = f64(a.in_flight)
	buf: [PACKET_MAX]byte
	for probe in 1 ..= 2 {
		if probe == 2 {
			a.limit_due = true
		}
		n.now = link_timeout(a)
		first := link_next(a)
		for link_output(a, buf[:], n.now) != nil {
		}
		testing.expectf(t, a.probes == probe && link_next(a) > first, "probe %d not sent", probe)
		carried := false
		for &p, k in link_sent(a) {
			if a.sent_base + u64(k) >= first {
				for c in link_chunks(a, &p) {
					carried ||= c.id == less && c.lo == 0
				}
			}
		}
		testing.expectf(t, carried == (probe == 2), "probe %d carried the oldest: %v", probe, carried)
	}
}

@(test)
link_probe_carries_what_is_still_lost :: proc(t: ^testing.T) {
	state := rand.create(13)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 500
	for i in 0 ..< 50 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	a := &n.links[0]
	gone, opened := link_open(a, 4)
	testing.expect(t, opened)
	less, opened_too := link_open(a, 5)
	testing.expect(t, opened_too)
	more, opened_three := link_open(a, 4)
	testing.expect(t, opened_three)
	testing.expect(t, link_write(a, gone, []byte{1, 2, 3}))
	some: [500]byte
	testing.expect(t, link_write(a, less, some[:]))
	n.loss = 1
	first := link_next(a)
	net_push(&n, 0)
	n.loss = 0
	testing.expect_value(t, link_next(a) - first, 1)
	streams: [dynamic]u64
	defer delete(streams)
	for c in link_chunks(a, &link_sent(a)[first - a.sent_base]) {
		append(&streams, c.id)
	}
	testing.expectf(t, len(streams) >= 2 && streams[0] == gone && streams[len(streams) - 1] == less, "the packet carried %v", streams[:])
	link_reset(a, gone)
	chunk: [8 << 10]byte
	for link_room(a, more) >= len(chunk) && f64(a.held) < 4 * a.window {
		testing.expect(t, link_write(a, more, chunk[:]))
	}
	a.window = f64(a.in_flight)
	buf: [PACKET_MAX]byte
	for probe in 1 ..= 2 {
		n.now = link_timeout(a)
		sent := link_next(a)
		for link_output(a, buf[:], n.now) != nil {
		}
		testing.expectf(t, a.probes == probe && link_next(a) > sent, "probe %d not sent", probe)
		carried := false
		for &p, k in link_sent(a) {
			if a.sent_base + u64(k) >= sent {
				for c in link_chunks(a, &p) {
					carried ||= c.id == less && c.kind == .Data
				}
			}
		}
		testing.expectf(t, carried == (probe == 2), "probe %d carried what the other stream lost: %v", probe, carried)
	}
}

@(test)
link_takes_what_comes_in_order :: proc(t: ^testing.T) {
	state := rand.create(14)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 500
	for i in 0 ..< 50 {
		link_write(&n.links[i % 2], 0, {1, 2, 3})
		for net_step(&n) {
		}
	}
	a, b := &n.links[0], &n.links[1]
	s, opened := link_open(a, 5)
	testing.expect(t, opened)
	chunk: [8 << 10]byte
	for &x, i in chunk {
		x = byte(i)
	}
	for sent := 0; sent < 64 << 20; {
		for link_room(a, s) >= len(chunk) && a.held < 8 << 20 {
			testing.expect(t, link_write(a, s, chunk[:]))
			sent += len(chunk)
		}
		net_step(&n)
	}
	for net_step(&n) {
	}
	for link_room(a, s) >= len(chunk) && a.held < 6 << 20 {
		testing.expect(t, link_write(a, s, chunk[:]))
	}
	packets: [dynamic][]byte
	defer {
		for p in packets {
			delete(p)
		}
		delete(packets)
	}
	buf: [PACKET_MAX]byte
	a.window = 1e12
	for p := link_output(a, buf[:], n.now); p != nil && len(packets) < 4 * MAX_EARLY; p = link_output(a, buf[:], n.now) {
		append(&packets, slice.clone(p))
	}
	cap := MAX_EARLY * 3 / 4
	for i := 3; i < len(packets) && b.early < cap; i += 2 {
		link_input(b, packets[i], n.now)
	}
	testing.expectf(t, b.early == cap, "%d held early of %d packets, not as many as are taken", b.early, len(packets))
	testing.expect(t, !link_sendable(a), "more to send")
	a.window = f64(a.in_flight)
	before := stream_find(b, s).in_next
	n.now = link_timeout(a)
	for p := link_output(a, buf[:], n.now); p != nil; p = link_output(a, buf[:], n.now) {
		testing.expect(t, link_input(b, p, n.now), "what came in order was refused")
	}
	testing.expectf(t, stream_find(b, s).in_next > before, "nothing more delivered: still at %v", before)
}

@(test)
link_relayed_recovers_from_a_pause :: proc(t: ^testing.T) {
	space, sa, sb: zsp.Key32
	sa[0], sb[0] = 1, 2
	a, b: Link
	defer link_destroy(&a)
	defer link_destroy(&b)
	testing.expect(t, link_dial(&a, sa, zsp.x25519_public(sb), space, 1))
	first: [FIRST_SIZE]byte
	testing.expect(t, link_answer(&b, sb, space, link_hello(&a, first[:])))
	second: [SECOND_SIZE]byte
	testing.expect(t, link_input(&a, link_hello(&b, second[:]), 1000))
	RELAY :: 8192
	a.mtu, b.mtu = RELAY, RELAY
	a.path_probes, b.path_probes = MAX_PATH_PROBES, MAX_PATH_PROBES
	got := 0
	b.data = &got
	b.on_stream = proc(l: ^Link, id: u64, bytes: []byte, event: Stream_Event) {
		if event == .Data {
			(^int)(l.data)^ += len(bytes)
		}
	}
	now: Time = 2000
	buf: [RELAY]byte
	both :: proc(a, b: ^Link, now: ^Time, buf: []byte) {
		for _ in 0 ..< 200 {
			said := false
			for p := link_output(a, buf, now^); p != nil; p = link_output(a, buf, now^) {
				said = true
				link_input(b, p, now^ + 500)
			}
			now^ += 500
			for p := link_output(b, buf, now^); p != nil; p = link_output(b, buf, now^) {
				said = true
				link_input(a, p, now^ + 500)
			}
			now^ += 500
			if !said {
				return
			}
		}
	}
	for _ in 0 ..< 20 {
		link_write(&a, 0, {1, 2, 3, 4})
		both(&a, &b, &now, buf[:])
		if d := link_deadline(&b); d > now {
			now = d
			both(&a, &b, &now, buf[:])
		}
	}
	want := got + 32 << 10
	link_write(&a, 0, make([]byte, 32 << 10, context.temp_allocator))
	paused := now
	for now - paused < 1500 * MS {
		for link_output(&a, buf[:], now) != nil {
		}
		d := link_deadline(&a)
		if d == 0 || d - paused >= 1500 * MS {
			break
		}
		now = max(now + 1000, d)
	}
	testing.expect(t, a.state == .Open)
	if d := link_deadline(&a); d != 0 {
		now = max(now, d)
	}
	both(&a, &b, &now, buf[:])
	for _ in 0 ..< 40 {
		next := link_deadline(&a)
		if d := link_deadline(&b); d != 0 && (next == 0 || d < next) {
			next = d
		}
		if next == 0 {
			break
		}
		now = max(now, next)
		both(&a, &b, &now, buf[:])
	}
	testing.expectf(t, got == want, "%d of %d bytes, window %v, ceiling %v", got, want, a.window, a.ceiling)
}

@(test)
link_to_nobody_is_closed :: proc(t: ^testing.T) {
	for every, n_th in ([]Time{50 * MS, 300 * MS, 1000 * MS, 1700 * MS, 5000 * MS, 1000 * MS}) {
		state := rand.create(u64(every))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.delay = 5 * MS if n_th < 5 else 150 * MS
		for i in 0 ..< 50 {
			link_write(&n.links[i % 2], 0, {1, 2, 3})
			for net_step(&n) {
			}
		}
		testing.expect(t, n.links[0].state == .Open)
		l := &n.links[0]
		start := n.now
		for n.now - start < 60_000 * MS && l.state == .Open {
			link_write(l, 0, {1, 2, 3})
			until := n.now + every
			for l.state == .Open && n.now < until {
				buf: [PACKET_MAX]byte
				for link_output(l, buf[:], n.now) != nil {
				}
				d := link_deadline(l)
				n.now = min(max(d, n.now + 1), until) if d != 0 else until
			}
		}
		testing.expectf(t, l.state == .Closed && n.now - start < 15_000 * MS + every, "after %v ms, saying something every %v", (n.now - start) / MS, every / MS)
	}
}

@(private)
Heard :: struct {
	got:     map[u64][dynamic]byte,
	ends:    map[u64]Stream_Event,
	stopped: map[u64]bool,
	first:   map[u64]int,
	events:  int,
}

@(private)
heard_wire :: proc(l: ^Link, h: ^Heard) {
	l.data = h
	l.on_stream = proc(l: ^Link, id: u64, bytes: []byte, event: Stream_Event) {
		h := (^Heard)(l.data)
		h.events += 1
		switch event {
		case .Data:
			if id not_in h.got {
				h.got[id] = {}
				h.first[id] = len(h.got[0]) if 0 in h.got else 0
			}
			append(&h.got[id], ..bytes)
		case .Fin, .Reset:
			if id not_in h.ends {
				h.ends[id] = event
			}
		case .Stopped:
			h.stopped[id] = true
		}
	}
}

@(private)
heard_destroy :: proc(h: ^Heard) {
	for _, g in h.got {
		delete(g)
	}
	delete(h.got)
	delete(h.ends)
	delete(h.stopped)
	delete(h.first)
}

@(test)
streams_arrive_apart :: proc(t: ^testing.T) {
	Mine :: struct {
		from:    int,
		id:      u64,
		sent:    [dynamic]byte,
		back:    [dynamic]byte,
		after:   int,
		back_after: int,
		ended, back_ended: bool,
		reset, back_reset, stopped, back_stopped: bool,
	}
	for seed in 0 ..< 24 {
		state := rand.create(u64(1000 + seed))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		heard: [2]Heard
		defer heard_destroy(&heard[0])
		defer heard_destroy(&heard[1])
		heard_wire(&n.links[0], &heard[0])
		heard_wire(&n.links[1], &heard[1])
		n.loss = f32(seed % 4) * 0.06
		n.delay = Time(1 + seed % 5 * 9) * MS
		n.jitter = seed % 3 * 15_000
		n.rate = 0 if seed % 2 == 0 else 1.0
		zero: [2][dynamic]byte
		defer delete(zero[0])
		defer delete(zero[1])
		streams: [dynamic]^Mine
		defer {
			for m in streams {
				delete(m.sent)
				delete(m.back)
				free(m)
			}
			delete(streams)
		}
		chunk: [4000]byte
		for step in 0 ..< 600 {
			for &b in chunk[:64] {
				b = byte(rand.uint32())
			}
			for i in 64 ..< len(chunk) {
				chunk[i] = chunk[i % 64] ~ byte(i)
			}
			from := rand.int_max(2)
			l := &n.links[from]
			switch rand.int_max(10) {
			case 0, 1:
				size := min(rand.int_max(300), link_room(l, 0))
				if link_write(l, 0, chunk[:size]) {
					append(&zero[from], ..chunk[:size])
				}
			case 2:
				if id, ok := link_open(l, u8(rand.int_max(8))); ok {
					m := new(Mine)
					m.from, m.id, m.after = from, id, len(zero[from])
					append(&streams, m)
				}
			case 3, 4, 5, 6:
				if len(streams) == 0 {
					break
				}
				m := rand.choice(streams[:])
				opener := rand.int_max(2) == 0
				end := m.from if opener else 1 - m.from
				if opener ? m.ended : m.back_ended {
					break
				}
				if !opener && !(m.id in heard[1 - m.from].got) {
					break
				}
				room := link_room(&n.links[end], m.id)
				size := min(rand.int_max(len(chunk)), room)
				if !opener && len(m.back) == 0 && size > 0 {
					m.back_after = len(zero[end])
				}
				if link_write(&n.links[end], m.id, chunk[:size]) {
					append(&m.sent if opener else &m.back, ..chunk[:size])
				}
			case 7:
				if len(streams) == 0 {
					break
				}
				m := rand.choice(streams[:])
				opener := rand.int_max(2) == 0
				end := m.from if opener else 1 - m.from
				if !opener && !(m.id in heard[end].got) && !(m.id in heard[end].ends) {
					break
				}
				done := &m.ended if opener else &m.back_ended
				if done^ {
					break
				}
				done^ = true
				switch rand.int_max(6) {
				case 0:
					link_reset(&n.links[end], m.id)
					(&m.reset if opener else &m.back_reset)^ = true
				case 1:
					link_stop(&n.links[end], m.id)
					(&m.back_stopped if opener else &m.stopped)^ = true
					link_finish(&n.links[end], m.id)
				case:
					link_finish(&n.links[end], m.id)
				}
			case:
			}
			for _ in 0 ..< rand.int_max(4) {
				net_step(&n)
			}
			_ = step
		}
		for m in streams {
			if !m.ended {
				link_finish(&n.links[m.from], m.id)
				m.ended = true
			}
		}
		steps := 0
		for steps < 400_000 {
			for m in streams {
				if !m.back_ended && (m.id in heard[1 - m.from].got || m.id in heard[1 - m.from].ends) {
					link_finish(&n.links[1 - m.from], m.id)
					m.back_ended = true
				}
			}
			if !net_step(&n) {
				break
			}
			steps += 1
		}
		testing.expectf(t, steps < 400_000, "seed %d did not settle", seed)
		testing.expectf(t, string(heard[1].got[0][:]) == string(zero[0][:]), "seed %d: stream 0", seed)
		testing.expectf(t, string(heard[0].got[0][:]) == string(zero[1][:]), "seed %d: stream 0 back", seed)
		for m in streams {
			there, here := &heard[1 - m.from], &heard[m.from]
			got := there.got[m.id][:] if m.id in there.got else nil
			if m.stopped || m.reset {
				testing.expectf(t, len(got) <= len(m.sent) && string(got) == string(m.sent[:len(got)]), "seed %d stream %d: a prefix", seed, m.id)
			} else {
				testing.expectf(t, string(got) == string(m.sent[:]), "seed %d stream %d: %d of %d", seed, m.id, len(got), len(m.sent))
				if m.id in there.first {
					testing.expectf(t, there.first[m.id] >= m.after, "seed %d stream %d came before stream 0 had", seed, m.id)
				}
			}
			back := here.got[m.id][:] if m.id in here.got else nil
			if m.back_stopped || m.back_reset {
				testing.expectf(t, len(back) <= len(m.back) && string(back) == string(m.back[:len(back)]), "seed %d stream %d: a prefix back", seed, m.id)
			} else {
				testing.expectf(t, string(back) == string(m.back[:]), "seed %d stream %d back: %d of %d", seed, m.id, len(back), len(m.back))
				if len(m.back) > 0 {
					testing.expectf(t, here.first[m.id] >= m.back_after, "seed %d stream %d back came before stream 0 had", seed, m.id)
				}
			}
			if !m.stopped {
				testing.expectf(t, there.ends[m.id] == (.Reset if m.reset else .Fin), "seed %d stream %d: %v", seed, m.id, there.ends[m.id])
			}
			if !m.back_stopped {
				testing.expectf(t, here.ends[m.id] == (.Reset if m.back_reset else .Fin), "seed %d stream %d back: %v", seed, m.id, here.ends[m.id])
			}
		}
		for &l, i in n.links {
			testing.expectf(t, len(l.streams) == 1, "seed %d: %d streams left at %d", seed, len(l.streams), i)
			testing.expectf(t, l.early == 0 && l.held == 0, "seed %d: %d pieces, %d held", seed, l.early, l.held)
			testing.expect_value(t, l.state, Link_State.Open)
		}
	}
}

@(test)
interactive_is_not_held_by_bulk :: proc(t: ^testing.T) {
	for seed in 0 ..< 4 {
		state := rand.create(u64(77 + seed))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		heard: [2]Heard
		defer heard_destroy(&heard[0])
		defer heard_destroy(&heard[1])
		heard_wire(&n.links[0], &heard[0])
		heard_wire(&n.links[1], &heard[1])
		n.rate = 2.5
		n.delay = 20 * MS
		n.loss = 0.02 * f32(seed % 2 + 1)
		for net_step(&n) && n.now < 100 * MS {}
		bulk, ok := link_open(&n.links[0], 6)
		testing.expect(t, ok)
		keys: u64
		keys, ok = link_open(&n.links[0], 1)
		testing.expect(t, ok)
		chunk: [16 << 10]byte
		latencies: [dynamic]Time
		defer delete(latencies)
		sent_at: [dynamic]Time
		defer delete(sent_at)
		start := n.now
		next_key := start + 500 * MS
		for n.now - start < 6000 * MS {
			for link_room(&n.links[0], bulk) >= len(chunk) {
				link_write(&n.links[0], bulk, chunk[:])
			}
			if n.now >= next_key {
				k: [8]byte
				endian.unchecked_put_u64le(k[:], u64(len(sent_at)))
				testing.expect(t, link_write(&n.links[0], keys, k[:]))
				append(&sent_at, n.now)
				next_key += 50 * MS
			}
			net_step(&n)
			if keys in heard[1].got {
				for got := heard[1].got[keys][:]; (len(latencies) + 1) * 8 <= len(got); {
					i := endian.unchecked_get_u64le(got[len(latencies) * 8:])
					append(&latencies, n.now - sent_at[i])
				}
			}
		}
		slice.sort(latencies[:])
		testing.expectf(t, len(latencies) > len(sent_at) - 10, "%d of %d keystrokes arrived", len(latencies), len(sent_at))
		median := latencies[len(latencies) / 2]
		p95 := latencies[len(latencies) * 95 / 100]
		share := f64(len(heard[1].got[bulk])) / (2.5 * 6_000_000)
		testing.expectf(t, median < 45 * MS && p95 < 110 * MS, "seed %d: keystrokes took %v ms at the median, %v at the 95th centile", seed, median / MS, p95 / MS)
		testing.expectf(t, share > 0.6, "seed %d: the bulk had %.2f of the bottleneck", seed, share)
	}
}

@(test)
stream_0_has_its_share :: proc(t: ^testing.T) {
	Case :: struct {
		urgency: u8,
		streams: int,
		loss:    f32,
		rate:    f64,
		delay:   Time,
		jitter:  int,
		rest:    f64,
		size:    int,
		share:   int,
		trickle: u64,
		ahead:   enum u8 {None, Limit, Datagram},
		within:  f64,
	}
	cases := []Case {
		{urgency = 0, streams = 1, rate = 12.5, delay = 5 * MS, rest = 0.75},
		{urgency = 0, streams = 1, rate = 12.5, delay = 5 * MS, loss = 0.02},
		{urgency = 1, streams = 4, rate = 12.5, delay = 5 * MS, rest = 0.75},
		{urgency = 3, streams = 40, rate = 12.5, delay = 5 * MS, rest = 0.75},
		{urgency = 0, streams = 1, rate = 12.5, delay = 40 * MS, rest = 0.75},
		{urgency = 0, streams = 1, rate = 2.5, delay = 20 * MS, rest = 0.75},
		{urgency = 0, streams = 1, rate = 0.0625, delay = 1 * MS, rest = 0.6, size = 64 << 10, share = 6},
		{urgency = 0, streams = 1, rate = 0.0125, delay = 5 * MS, size = 32 << 10, share = 4},
		{urgency = 0, streams = 1, rate = 0.0125, delay = 20 * MS, jitter = 5000, size = 8 << 10, share = 4},
		{urgency = 0, streams = 1, rate = 0.025, delay = 5 * MS, jitter = 5000, size = 8 << 10, share = 4},
		{urgency = 0, streams = 1, rate = 0.025, delay = 20 * MS, size = 32 << 10, share = 4},
		{urgency = 0, streams = 1, rate = 0.0125, delay = 50 * MS, size = 32 << 10, share = 4},
		{urgency = 0, streams = 1, rate = 0.058, delay = 20 * MS, jitter = 5000, size = 200, share = 4},
		{urgency = 0, streams = 5, rate = 12.5, delay = 5 * MS, size = 64 << 10, trickle = 6 << 10, rest = 0.82},
		{urgency = 0, streams = 5, rate = 12.5, delay = 5 * MS, loss = 0.02, size = 64 << 10, trickle = 6 << 10, rest = 0.82},
		{urgency = 0, streams = 1, rate = 0.0375, delay = 5 * MS, size = 8 << 10, share = 4, within = 0.55},
		{urgency = 0, streams = 1, rate = 0.0125, delay = 5 * MS, size = 32 << 10, share = 4, ahead = .Limit},
		{urgency = 0, streams = 1, rate = 0.0125, delay = 5 * MS, size = 32 << 10, share = 4, ahead = .Datagram},
		{urgency = 0, streams = 1, rate = 0.025, delay = 5 * MS, size = 8 << 10, share = 4, ahead = .Limit},
		{urgency = 0, streams = 1, rate = 0.025, delay = 5 * MS, size = 8 << 10, share = 4, ahead = .Datagram},
	}
	for c, i in cases {
		state := rand.create(u64(41 + i))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		n.rate = c.rate
		n.delay = c.delay
		n.jitter = c.jitter
		n.loss = c.loss
		for net_step(&n) && n.now < 50 * MS {}
		a, b := &n.links[0], &n.links[1]
		ids := make([]u64, c.streams, context.temp_allocator)
		for &id in ids {
			ok: bool
			id, ok = link_open(a, c.urgency, 0)
			testing.expect(t, ok)
		}
		chunk: [16 << 10]byte
		app :: proc(b: ^Link, ids: []u64) -> (got: u64) {
			for id in ids {
				if s := stream_find(b, id); s != nil {
					got += s.in_next
				}
			}
			return
		}
		Z := c.size if c.size > 0 else 256 << 10
		rate := c.rate
		granted, given_at, peer := a.out_max, n.now, a.out_max
		if c.trickle > 0 {
			rate = min(rate, f64(c.trickle) / f64(2 * c.delay))
		}
		written, begun, before, round := 0, Time(0), u64(0), Time(0)
		for steps := 0; steps < 4_000_000 && len(n.got[1]) < Z && n.now < 30_000 * MS; steps += 1 {
			for id in ids {
				for {
					k := min(len(chunk), link_room(a, id))
					if k <= 0 {
						break
					}
					link_write(a, id, chunk[:k])
				}
			}
			if a.burst {
				switch c.ahead {
				case .None:
				case .Limit:
					a.limit_due = true
				case .Datagram:
					if len(a.datagrams) == 0 {
						link_datagram(a, chunk[:8])
					}
				}
			}
			if begun == 0 && n.now >= 500 * MS + 40 * c.delay {
				begun, before, round = n.now, app(b, ids), Time(a.srtt)
				if c.trickle > 0 {
					granted, given_at = a.out_total, n.now
				}
			}
			for begun != 0 && written < Z {
				k := min(Z - written, len(chunk), link_room(a, 0))
				if k <= 0 {
					break
				}
				link_write(a, 0, chunk[:k])
				written += k
			}
			if !net_step(&n) {
				if c.trickle == 0 {
					break
				}
				n.now = max(n.now, given_at + 2 * c.delay)
			}
			if c.trickle > 0 {
				if n.now - given_at >= 2 * c.delay {
					granted, given_at = granted + c.trickle, n.now
					for s in a.streams {
						stream_wake(a, s)
					}
				}
				peer = max(peer, a.out_max)
				a.out_max = min(peer, granted)
			}
		}
		took := n.now - begun
		bound := Time((f64(c.share if c.share > 0 else SHARE) * f64(max(Z, a.mtu)) / rate * 1.25 + f64(4 * round)) * (c.within if c.within > 0 else 1))
		testing.expectf(t, len(n.got[1]) == Z && took <= bound, "%v: stream 0 had %d of %d delivered in %v ms, beyond %v ms",
			c, len(n.got[1]), Z, took / MS, bound / MS)
		rest := f64(app(b, ids) - before) / (rate * f64(took))
		testing.expectf(t, rest >= c.rest, "%v: the rest had %.2f of the bottleneck meanwhile", c, rest)
		testing.expect_value(t, a.state, Link_State.Open)
	}
}

@(test)
stream_0_has_its_share_of_a_window_given_back_a_few_bytes_at_a_time :: proc(t: ^testing.T) {
	state := rand.create(61)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.delay = 1 * MS
	for net_step(&n) && n.now < 50 * MS {}
	a, b := &n.links[0], &n.links[1]
	id, _ := link_open(a, 0, 0)
	chunk: [16 << 10]byte
	fill :: proc(a: ^Link, id: u64, chunk: []byte) {
		for {
			k := min(len(chunk), link_room(a, id))
			if k <= 0 {
				break
			}
			link_write(a, id, chunk[:k])
		}
	}
	granted, peer := a.out_max, a.out_max
	for steps := 0; steps < 100_000 && a.out_total < granted; steps += 1 {
		fill(a, id, chunk[:])
		if !net_step(&n) {
			break
		}
		peer = max(peer, a.out_max)
		a.out_max = min(peer, granted)
	}
	testing.expectf(t, a.out_total == granted, "%d of the window's %d taken", a.out_total, granted)
	link_write(a, 0, chunk[:4 << 10])
	before := stream_find(b, id).in_next
	for _ in 0 ..< 6000 {
		fill(a, id, chunk[:])
		granted += 4
		peer = max(peer, a.out_max)
		a.out_max = min(peer, granted)
		for s in a.streams {
			stream_wake(a, s)
		}
		for net_step(&n) && a.in_flight > 0 {}
		peer = max(peer, a.out_max)
		a.out_max = min(peer, granted)
	}
	zero, rest := len(n.got[1]), int(stream_find(b, id).in_next - before)
	testing.expectf(t, zero > 0 && zero * (SHARE - 1) + (SHARE - 1) * a.mtu >= rest,
		"stream 0 had %d B, the rest %d: less than an eighth, by more than a packet", zero, rest)
}

@(test)
interactive_is_not_held_by_stream_0 :: proc(t: ^testing.T) {
	state := rand.create(67)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.rate = 0.0625
	n.delay = 20 * MS
	for net_step(&n) && n.now < 100 * MS {}
	a, b := &n.links[0], &n.links[1]
	keys, _ := link_open(a, 0, 0)
	chunk: [16 << 10]byte
	sent_at, latencies: [dynamic]Time
	defer delete(sent_at)
	defer delete(latencies)
	start := n.now
	next_key := start + 500 * MS
	for n.now - start < 30_000 * MS {
		for {
			k := min(len(chunk), link_room(a, 0))
			if k <= 0 {
				break
			}
			link_write(a, 0, chunk[:k])
		}
		if n.now >= next_key {
			k: [8]byte
			endian.unchecked_put_u64le(k[:], u64(len(sent_at)))
			testing.expect(t, link_write(a, keys, k[:]))
			append(&sent_at, n.now)
			next_key += 50 * MS
		}
		net_step(&n)
		if s := stream_find(b, keys); s != nil {
			for (len(latencies) + 1) * 8 + 2 <= int(s.in_next) {
				append(&latencies, n.now - sent_at[len(latencies)])
			}
		}
		if len(n.got[1]) > 4 << 20 {
			clear(&n.got[1])
		}
	}
	slice.sort(latencies[:])
	testing.expectf(t, len(latencies) > len(sent_at) - 10, "%d of %d keystrokes arrived", len(latencies), len(sent_at))
	p95 := latencies[len(latencies) * 95 / 100]
	most := n.delay + 100 * MS + Time(f64(a.mtu) / n.rate)
	testing.expectf(t, p95 <= most, "keystrokes took %v ms at the 95th centile, beyond %v", p95 / MS, most / MS)
}

@(test)
stream_0_sends_all_it_lost_in_its_turn :: proc(t: ^testing.T) {
	state := rand.create(59)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	n.rate = 12.5
	n.delay = 5 * MS
	for net_step(&n) && n.now < 50 * MS {}
	a, b := &n.links[0], &n.links[1]
	zero := a.streams[0]
	PIECES :: 48
	piece: [32]byte
	buf: [PACKET_MAX]byte
	for i in 0 ..< PIECES {
		link_write(a, 0, piece[:])
		out := link_output(a, buf[:], n.now)
		testing.expect(t, out != nil)
		if i % 2 == 0 {
			link_input(b, out, n.now)
		}
	}
	id, _ := link_open(a, 0, 0)
	chunk: [16 << 10]byte
	lost :: proc(s: ^Stream) -> (n: u64) {
		stream_prune_lost(s)
		for r in s.lost {
			n += r.hi - r.lo
		}
		return
	}
	most, times, carried := 0, 0, 0
	for steps := 0; steps < 200_000 && len(n.got[1]) < PIECES * len(piece); steps += 1 {
		for {
			k := min(len(chunk), link_room(a, id))
			if k <= 0 {
				break
			}
			link_write(a, id, chunk[:k])
		}
		if lost(zero) > 0 {
			most, times = max(most, len(zero.lost)), times + 1
			for lost(zero) > 0 {
				before := lost(zero)
				if !net_push_one(&n, 0) {
					break
				}
				carried += 1 if lost(zero) < before else 0
			}
			if lost(zero) == 0 && stream_end(zero) == zero.out_next {
				testing.expectf(t, zero.list == .None, "stream 0, with nothing to send, is still in line: %v", zero.list)
			}
		}
		if !net_step(&n) {
			break
		}
	}
	testing.expectf(t, len(n.got[1]) == PIECES * len(piece), "stream 0 had %d of %d delivered", len(n.got[1]), PIECES * len(piece))
	testing.expectf(t, most > 1 && carried == times, "what stream 0 lost, %d pieces at the most at once, %d times, took %d packets to send again", most, times, carried)
}

@(test)
stream_fills_the_pipe :: proc(t: ^testing.T) {
	state := rand.create(17)
	context.random_generator = rand.default_random_generator(&state)
	for loss in ([]f32{0, 0.01}) {
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		heard: [2]Heard
		defer heard_destroy(&heard[0])
		defer heard_destroy(&heard[1])
		heard_wire(&n.links[0], &heard[0])
		heard_wire(&n.links[1], &heard[1])
		n.rate = 12.5
		n.delay = 40 * MS
		n.loss = loss
		id, ok := link_open(&n.links[0], 6)
		testing.expect(t, ok)
		chunk: [16 << 10]byte
		start := n.now
		most_held, most_early := 0, 0
		for n.now - start < 6000 * MS {
			for link_room(&n.links[0], id) >= len(chunk) {
				link_write(&n.links[0], id, chunk[:])
			}
			net_step(&n)
			most_held = max(most_held, n.links[0].held)
			most_early = max(most_early, n.links[1].early)
		}
		share := f64(len(heard[1].got[id])) / (12.5 * 6_000_000)
		testing.expectf(t, share > 0.6, "loss %v: used %.2f of the bottleneck", loss, share)
		testing.expectf(t, most_held <= SEND_BUFFER + 16 << 10, "held %d", most_held)
		testing.expect(t, most_early <= MAX_EARLY)
	}
}

@(test)
streams_are_limited :: proc(t: ^testing.T) {
	state := rand.create(18)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	heard: [2]Heard
	defer heard_destroy(&heard[0])
	defer heard_destroy(&heard[1])
	heard_wire(&n.links[0], &heard[0])
	heard_wire(&n.links[1], &heard[1])
	ids: [dynamic]u64
	defer delete(ids)
	for {
		id, ok := link_open(&n.links[0], 3)
		if !ok {
			break
		}
		append(&ids, id)
		link_write(&n.links[0], id, {1})
	}
	testing.expect_value(t, len(ids), STREAMS)
	for net_step(&n) {}
	testing.expect_value(t, len(heard[1].got), STREAMS)
	for id in ids {
		link_finish(&n.links[0], id)
		link_finish(&n.links[1], id)
	}
	for net_step(&n) {}
	testing.expect_value(t, len(n.links[0].streams), 1)
	testing.expect_value(t, len(n.links[1].streams), 1)
	_, ok := link_open(&n.links[0], 3)
	testing.expect(t, ok)
	testing.expect(t, !link_stream(&n.links[1], u64(4 * STREAMS + 8), 0, {3, 0, 1}, false))
	testing.expect(t, link_stream(&n.links[1], ids[0], 0, {3, 0, 1}, false))
	testing.expect_value(t, len(n.links[1].streams), 1)
}

@(test)
stream_waits_for_stream_0 :: proc(t: ^testing.T) {
	state := rand.create(19)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	heard: [2]Heard
	defer heard_destroy(&heard[0])
	defer heard_destroy(&heard[1])
	heard_wire(&n.links[0], &heard[0])
	heard_wire(&n.links[1], &heard[1])
	for net_step(&n) {}
	l := &n.links[0]
	link_write(l, 0, {1, 2, 3, 4, 5})
	buf: [PACKET_MAX]byte
	_ = link_output(l, buf[:], n.now)
	id, _ := link_open(l, 1)
	link_write(l, id, {9})
	out := link_output(l, buf[:], n.now)
	testing.expect(t, out != nil)
	link_input(&n.links[1], out, n.now)
	testing.expect(t, id not_in heard[1].got)
	for net_step(&n) {}
	testing.expect(t, string(heard[1].got[id][:]) == "\x09")
	testing.expect_value(t, heard[1].first[id], 5)
}

@(test)
streams_leave_stream_0_its_window :: proc(t: ^testing.T) {
	Case :: struct {
		urgency: u8,
		streams: int,
		zero:    int,
		first:   bool,
		late:    Time,
	}
	cases := []Case {
		{urgency = 1, streams = 5, zero = 100 << 10, first = true},
		{urgency = 1, streams = 5, zero = 100 << 10},
		{urgency = 3, streams = 15, zero = 100 << 10, first = true},
		{urgency = 3, streams = 60, zero = 100 << 10},
		{urgency = 3, streams = 15, zero = 100 << 10, late = 200 * MS},
		{urgency = 6, streams = 5, zero = 200 << 10},
		{urgency = 6, streams = 5, zero = 200 << 10, late = 200 * MS},
	}
	for c in cases {
		state := rand.create(23)
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		heard: [2]Heard
		defer heard_destroy(&heard[0])
		defer heard_destroy(&heard[1])
		heard_wire(&n.links[0], &heard[0])
		heard_wire(&n.links[1], &heard[1])
		n.rate = 12.5
		n.delay = 5 * MS
		for net_step(&n) && n.now < 50 * MS {}
		a := &n.links[0]
		start := n.now
		chunk: [16 << 10]byte
		zero := 0
		after: Maybe(u64)
		if c.first {
			link_write(a, 0, make([]byte, c.zero, context.temp_allocator))
			zero = c.zero
		} else {
			after = u64(c.zero)
		}
		ids := make([]u64, c.streams, context.temp_allocator)
		written := make([]int, c.streams, context.temp_allocator)
		for &id in ids {
			ok: bool
			id, ok = link_open(a, c.urgency, after)
			testing.expect(t, ok)
		}
		each := int(STREAM_WINDOW)
		for steps := 0; steps < 200_000; steps += 1 {
			for n.now - start >= c.late && zero < c.zero {
				k := min(c.zero - zero, len(chunk), link_room(a, 0))
				if k <= 0 {
					break
				}
				link_write(a, 0, chunk[:k])
				zero += k
			}
			for id, i in ids {
				for written[i] < each {
					k := min(each - written[i], len(chunk), link_room(a, id))
					if k <= 0 {
						break
					}
					link_write(a, id, chunk[:k])
					written[i] += k
				}
				if written[i] == each {
					link_finish(a, id)
					written[i] += 1
				}
			}
			if !net_step(&n) {
				if n.now - start >= c.late {
					break
				}
				n.now = start + c.late
			}
		}
		got := 0
		for id in ids {
			if id in heard[1].got {
				got += len(heard[1].got[id])
				testing.expectf(t, heard[1].first[id] >= c.zero, "%v: stream %d came before stream 0 had", c, id)
			}
		}
		delivered_zero := len(heard[1].got[0]) if 0 in heard[1].got else 0
		testing.expectf(t, delivered_zero == c.zero && got == c.streams * each,
			"%v: stream 0 delivered %d of %d, the rest %d of %d, with %d of the link's %d sent", c, delivered_zero, c.zero,
			got, c.streams * each, a.out_total, a.out_max)
		ended := 0
		for id in ids {
			ended += 1 if heard[1].ends[id] == .Fin else 0
		}
		testing.expectf(t, ended == c.streams, "%v: %d of %d streams ended", c, ended, c.streams)
		testing.expect_value(t, a.state, Link_State.Open)
	}
}

@(private)
given_up_owes_nothing :: proc(t: ^testing.T, seed: u64, peer_finishes: bool) {
	state := rand.create(seed)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	heard: [2]Heard
	defer heard_destroy(&heard[0])
	defer heard_destroy(&heard[1])
	heard_wire(&n.links[0], &heard[0])
	heard_wire(&n.links[1], &heard[1])
	for net_step(&n) {}
	a, b := &n.links[0], &n.links[1]
	zero := a.streams[0]
	limit := zero.out_limit
	zero.out_limit = zero.out_next
	Z :: 600 << 10
	link_write(a, 0, make([]byte, Z, context.temp_allocator))
	id, _ := link_open(a, 1)
	link_write(a, id, {1})
	for net_step(&n) && stream_find(a, id).out_next == 0 {}
	testing.expectf(t, a.out_after == Z, "%v: %d of stream 0 kept", peer_finishes, a.out_after)
	link_reset(a, id)
	for net_step(&n) {
		if peer_finishes && link_has(b, id) {
			link_finish(b, id)
		}
	}
	testing.expectf(t, link_has(a, id) != peer_finishes, "%v: let go of %v", peer_finishes, !link_has(a, id))
	free, _ := link_open(a, 3, 0)
	total := 2 * LINK_WINDOW
	link_write(a, free, make([]byte, total, context.temp_allocator))
	link_finish(a, free)
	for net_step(&n) {}
	testing.expectf(t, len(heard[1].got[free]) == total, "%v: %d of %d delivered, with %d of the link's %d sent and %d of stream 0 kept",
		peer_finishes, len(heard[1].got[free]), total, a.out_total, a.out_max, a.out_after)
	zero.out_limit = limit
	stream_wake(a, zero)
	for net_step(&n) {}
	testing.expectf(t, len(heard[1].got[0]) == Z, "%v: stream 0 %d of %d", peer_finishes, len(heard[1].got[0]), Z)
}

@(test)
stream_let_go_owes_stream_0_nothing :: proc(t: ^testing.T) {
	given_up_owes_nothing(t, 29, peer_finishes = true)
}

@(test)
stream_given_up_owes_stream_0_nothing :: proc(t: ^testing.T) {
	given_up_owes_nothing(t, 31, peer_finishes = false)
}

@(test)
streams_let_go_still_owe_stream_0 :: proc(t: ^testing.T) {
	state := rand.create(53)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	heard: [2]Heard
	defer heard_destroy(&heard[0])
	defer heard_destroy(&heard[1])
	heard_wire(&n.links[0], &heard[0])
	heard_wire(&n.links[1], &heard[1])
	n.rate = 12.5
	n.delay = 5 * MS
	for net_step(&n) && n.now < 50 * MS {}
	a, b := &n.links[0], &n.links[1]
	zero := a.streams[0]
	limit := zero.out_limit
	zero.out_limit = zero.out_next
	Z :: 64 << 10
	link_write(a, 0, make([]byte, Z, context.temp_allocator))
	held: [3]u64
	for &id in held {
		id, _ = link_open(a, 1)
		link_write(a, id, make([]byte, 200 << 10, context.temp_allocator))
		link_finish(a, id)
	}
	for steps := 0; steps < 100_000; steps += 1 {
		gone := true
		for id in held {
			if s := stream_find(b, id); s != nil && s.fin == .None {
				link_finish(b, id)
			}
			gone &&= !link_has(a, id)
		}
		if gone || !net_step(&n) {
			break
		}
	}
	for id in held {
		testing.expectf(t, !link_has(a, id), "stream %d not let go of", id)
	}
	testing.expectf(t, zero.out_next < Z, "stream 0 sent %d", zero.out_next)
	r, _ := link_open(a, 1)
	link_write(a, r, {1})
	for net_step(&n) && stream_find(a, r).out_next == 0 {}
	link_reset(a, r)
	for net_step(&n) {
		if s := stream_find(a, r); s == nil || s.reset == .Acked {
			break
		}
	}
	free, _ := link_open(a, 1, 0)
	total := 2 * LINK_WINDOW
	chunk: [16 << 10]byte
	written := 0
	window_back := false
	for steps := 0; steps < 400_000; steps += 1 {
		for written < total {
			k := min(total - written, len(chunk), link_room(a, free))
			if k <= 0 {
				break
			}
			link_write(a, free, chunk[:k])
			written += k
		}
		if s := stream_find(a, free); written == total && s != nil && s.fin == .None {
			link_finish(a, free)
		}
		if !net_step(&n) {
			if window_back {
				break
			}
			window_back = true
			zero.out_limit = limit
			stream_wake(a, zero)
		}
	}
	testing.expectf(t, len(heard[1].got[0]) == Z, "stream 0: %d of %d delivered, with %d of the link's %d sent", len(heard[1].got[0]), Z, a.out_total, a.out_max)
	testing.expectf(t, len(heard[1].got[free]) == total, "%d of %d delivered", len(heard[1].got[free]), total)
	for id in held {
		testing.expectf(t, len(heard[1].got[id]) == 200 << 10, "held %d: %d delivered", id, len(heard[1].got[id]))
	}
}

@(test)
stream_waiting_for_what_never_comes_keeps_nothing :: proc(t: ^testing.T) {
	state := rand.create(37)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	heard: [2]Heard
	defer heard_destroy(&heard[0])
	defer heard_destroy(&heard[1])
	heard_wire(&n.links[0], &heard[0])
	heard_wire(&n.links[1], &heard[1])
	n.rate = 12.5
	n.delay = 5 * MS
	for net_step(&n) && n.now < 50 * MS {}
	a := &n.links[0]
	link_write(a, 0, make([]byte, 10 << 10, context.temp_allocator))
	Never :: struct {
		urgency: u8,
		after:   u64,
	}
	for x in ([]Never{{1, 20 << 10}, {3, LINK_WINDOW_MAX}, {6, max(u64)}}) {
		never, ok := link_open(a, x.urgency, x.after)
		testing.expect(t, ok)
		link_write(a, never, make([]byte, 64 << 10, context.temp_allocator))
	}
	free, ok := link_open(a, 3, 0)
	testing.expect(t, ok)
	total := 3 * LINK_WINDOW
	chunk: [16 << 10]byte
	written := 0
	for steps := 0; steps < 200_000; steps += 1 {
		for written < total {
			k := min(total - written, len(chunk), link_room(a, free))
			if k <= 0 {
				break
			}
			link_write(a, free, chunk[:k])
			written += k
		}
		if written == total && a.streams[len(a.streams) - 1].fin == .None {
			link_finish(a, free)
		}
		if !net_step(&n) {
			break
		}
	}
	testing.expectf(t, len(heard[1].got[free]) == total, "%d of %d delivered, with %d of the link's %d sent", len(heard[1].got[free]), total, a.out_total, a.out_max)
	testing.expect_value(t, heard[1].ends[free], Stream_Event.Fin)
	testing.expect_value(t, len(heard[1].got[0]), 10 << 10)
	testing.expectf(t, a.out_after == 0, "%d of stream 0 kept for streams that sent nothing", a.out_after)
}

@(test)
stream_owes_stream_0_while_the_peer_may_hold_it :: proc(t: ^testing.T) {
	for reset in ([]bool{true, false}) {
		state := rand.create(41)
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		heard: [2]Heard
		defer heard_destroy(&heard[0])
		defer heard_destroy(&heard[1])
		heard_wire(&n.links[0], &heard[0])
		heard_wire(&n.links[1], &heard[1])
		for net_step(&n) {}
		a, b := &n.links[0], &n.links[1]
		zero :: 64 << 10
		link_write(a, 0, make([]byte, zero, context.temp_allocator))
		id, _ := link_open(a, 1)
		link_write(a, id, {1, 2, 3})
		if !reset {
			link_finish(a, id)
		}
		buf: [PACKET_MAX]byte
		across :: proc(from, to: ^Link, buf: []byte, now: Time) {
			if out := link_output(from, buf, now); out != nil {
				link_input(to, out, now)
			}
		}
		across(a, b, buf[:], n.now)
		testing.expect(t, a.streams[0].out_next < zero && a.out_after == zero)
		testing.expect(t, link_has(b, id) && id not_in heard[1].got)
		if reset {
			link_reset(a, id)
			across(a, b, buf[:], n.now)
		} else {
			link_finish(b, id)
		}
		b.ack_due = n.now
		across(b, a, buf[:], n.now)
		testing.expect(t, a.streams[0].out_next < zero)
		if reset {
			testing.expectf(t, a.out_after == 0, "%d of stream 0 kept for a stream the peer has let go of", a.out_after)
		} else {
			testing.expect(t, !link_has(a, id))
			testing.expectf(t, a.out_after == zero, "%d of stream 0 kept for a stream the peer still holds", a.out_after)
		}
		for net_step(&n) {}
		testing.expect_value(t, len(heard[1].got[0]), zero)
		if !reset {
			testing.expect(t, string(heard[1].got[id][:]) == "\x01\x02\x03" && heard[1].first[id] == zero)
		}
	}
}

@(test)
stream_comes_after_what_it_was_last_told :: proc(t: ^testing.T) {
	state := rand.create(43)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	heard: [2]Heard
	defer heard_destroy(&heard[0])
	defer heard_destroy(&heard[1])
	heard_wire(&n.links[0], &heard[0])
	heard_wire(&n.links[1], &heard[1])
	for net_step(&n) {}
	l := &n.links[0]
	id, _ := link_open(l, 1, 0)
	link_write(l, 0, {1, 2, 3, 4, 5})
	buf: [PACKET_MAX]byte
	_ = link_output(l, buf[:], n.now)
	link_after(l, id, 5)
	link_write(l, id, {9})
	for net_step(&n) {}
	testing.expect(t, string(heard[1].got[id][:]) == "\x09")
	testing.expect_value(t, heard[1].first[id], 5)
}

@(test)
stream_carries_both_ways :: proc(t: ^testing.T) {
	for seed in 0 ..< 6 {
		state := rand.create(u64(31 + seed))
		context.random_generator = rand.default_random_generator(&state)
		n: Net
		net_init(t, &n)
		defer net_destroy(&n)
		heard: [2]Heard
		defer heard_destroy(&heard[0])
		defer heard_destroy(&heard[1])
		heard_wire(&n.links[0], &heard[0])
		heard_wire(&n.links[1], &heard[1])
		n.rate = 0 if seed % 2 == 0 else 50
		n.delay = Time(seed % 3) * MS
		n.loss = 0.01 if seed >= 4 else 0
		for net_step(&n) && n.now < 50 * MS {}
		id, _ := link_open(&n.links[0], 2)
		sent: [2][dynamic]byte
		defer delete(sent[0])
		defer delete(sent[1])
		chunk: [16 << 10]byte
		for &b, i in chunk {
			b = byte(i * 7 + i / 251)
		}
		total := 0
		for steps := 0; steps < 200_000 && total < 6 << 20; steps += 1 {
			for side in 0 ..< 2 {
				if side == 1 && id not_in heard[1].got {
					continue
				}
				room := link_room(&n.links[side], id)
				if room > 0 {
					k := min(room, len(chunk) - rand.int_max(100))
					at := len(sent[side]) % len(chunk)
					piece := make([]byte, k, context.temp_allocator)
					for &b, i in piece {
						b = chunk[(at + i) % len(chunk)]
					}
					link_write(&n.links[side], id, piece)
					append(&sent[side], ..piece)
					total += k
				}
			}
			net_step(&n)
		}
		for net_step(&n) {}
		got0 := heard[1].got[id][:]
		got1 := heard[0].got[id][:]
		testing.expectf(t, string(got0) == string(sent[0][:]), "seed %d: %d of %d one way", seed, len(got0), len(sent[0]))
		testing.expectf(t, string(got1) == string(sent[1][:]), "seed %d: %d of %d the other", seed, len(got1), len(sent[1]))
	}
}

@(test)
link_packet_as_vectors_say :: proc(t: ^testing.T) {
	c: zsp.Channel
	for &b, i in c.recv {
		b = 60 + byte(i)
	}
	frames := [?]byte{3, 4, 0xe8, 0x07, 5, 'h', 'e', 'l', 'l', 'o', 1}
	packet := make([]byte, 13 + len(frames) + zsp.TAG, context.temp_allocator)
	packet[0] = byte(Type.Data)
	endian.unchecked_put_u32le(packet[1:], 0xdecafbad)
	endian.unchecked_put_u64le(packet[5:], 77)
	copy(packet[13:], frames[:])
	sealer := zsp.Channel{send = c.recv}
	zsp.channel_seal_in_place(&sealer, 77, packet[13:], packet[:13])
	plain, ok := zsp.channel_open_at(&c, 77, packet[13:], packet[:13])
	testing.expect(t, ok && string(plain) == string(frames[:]))
	text, err := os.read_entire_file("vectors/vectors.json", context.temp_allocator)
	if err != nil {
		text, err = os.read_entire_file("../vectors/vectors.json", context.temp_allocator)
	}
	testing.expect(t, err == nil)
	sealed := make([]byte, len(packet), context.temp_allocator)
	copy(sealed, packet[:13])
	copy(sealed[13:], frames[:])
	zsp.channel_seal_in_place(&sealer, 77, sealed[13:], sealed[:13])
	testing.expect(t, strings.contains(string(text), string(hex.encode(sealed, context.temp_allocator))))
}

@(private)
seal_test_frames :: proc(from: ^Link, frames: []byte) -> []byte {
	num := link_next(from)
	append(&from.sent, Sent{})
	out := make([]byte, HEAD + len(frames) + zsp.TAG, context.temp_allocator)
	out[0] = byte(Type.Data)
	endian.unchecked_put_u32le(out[1:], from.remote)
	endian.unchecked_put_u64le(out[5:], num)
	copy(out[HEAD:], frames)
	zsp.channel_seal_in_place(&from.channel, num, out[HEAD:], out[:HEAD])
	return out
}

@(test)
link_rejects_empty_and_malformed_acks :: proc(t: ^testing.T) {
	state := rand.create(201)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	for net_step(&n) {}
	a, b := &n.links[0], &n.links[1]

	buf: [PACKET_MAX]byte
	for i in 0 ..< 5 {
		link_write(a, 0, {byte(i + 1)})
		testing.expect(t, link_output(a, buf[:], n.now) != nil)
	}
	newest := link_next(a) - 1
	a.probes = 2
	a.heard_from = newest
	before_largest := a.largest_acked
	before_flight := a.in_flight

	f1 := make([dynamic]byte, context.temp_allocator)
	append(&f1, byte(Frame.Ack))
	zsp.write_varint(&f1, newest)
	zsp.write_varint(&f1, 0)
	zsp.write_varint(&f1, 0)
	zsp.write_varint(&f1, 0)
	testing.expect(t, !link_input(a, seal_test_frames(b, f1[:]), n.now + MS), "Ack with run == 0 was accepted")
	testing.expect_value(t, a.largest_acked, before_largest)
	testing.expect_value(t, a.heard_from, newest)
	testing.expect_value(t, a.probes, 2)
	testing.expect_value(t, a.in_flight, before_flight)

	slot_before := link_sent(a)[newest - a.sent_base].time
	testing.expect(t, slot_before != 0)
	f2 := make([dynamic]byte, context.temp_allocator)
	append(&f2, byte(Frame.Ack))
	zsp.write_varint(&f2, newest)
	zsp.write_varint(&f2, 0)
	zsp.write_varint(&f2, 1)
	zsp.write_varint(&f2, newest + 100)
	testing.expect(t, !link_input(a, seal_test_frames(b, f2[:]), n.now + 2 * MS), "Ack with impossible gap was accepted")
	testing.expect_value(t, a.in_flight, before_flight)
	testing.expect_value(t, link_sent(a)[newest - a.sent_base].time, slot_before)
	testing.expect_value(t, a.largest_acked, before_largest)

	f3 := make([dynamic]byte, context.temp_allocator)
	append(&f3, byte(Frame.Ack))
	zsp.write_varint(&f3, newest)
	zsp.write_varint(&f3, 0)
	zsp.write_varint(&f3, 1)
	testing.expect(t, !link_input(a, seal_test_frames(b, f3[:]), n.now + 3 * MS), "Ack with truncated gap was accepted")
	testing.expect_value(t, a.in_flight, before_flight)
	testing.expect_value(t, link_sent(a)[newest - a.sent_base].time, slot_before)
	testing.expect_value(t, a.largest_acked, before_largest)

	f4 := make([dynamic]byte, context.temp_allocator)
	append(&f4, byte(Frame.Ack))
	zsp.write_varint(&f4, newest)
	zsp.write_varint(&f4, 0)
	zsp.write_varint(&f4, 1)
	zsp.write_varint(&f4, newest)
	zsp.write_varint(&f4, 1)
	zsp.write_varint(&f4, 0)
	testing.expect(t, !link_input(a, seal_test_frames(b, f4[:]), n.now + 4 * MS), "Ack with gap == hi - run was accepted")
	testing.expect_value(t, a.in_flight, before_flight)
	testing.expect_value(t, link_sent(a)[newest - a.sent_base].time, slot_before)
}

@(test)
link_stream_keeps_nothing_of_refused_frame :: proc(t: ^testing.T) {
	state := rand.create(202)
	context.random_generator = rand.default_random_generator(&state)
	n: Net
	net_init(t, &n)
	defer net_destroy(&n)
	for net_step(&n) {}
	a, b := &n.links[0], &n.links[1]

	id, ok := link_open(b, 1)
	testing.expect(t, ok)
	testing.expect(t, link_stream(a, id, 0, {1, 0}, false))
	for i in 0 ..< MAX_EARLY {
		off := u64(4 + i * 2)
		testing.expect(t, link_stream(a, id, off, {byte(i)}, false))
	}
	testing.expect_value(t, a.early, MAX_EARLY)
	s := stream_find(a, id)
	testing.expect(t, s != nil)
	before_total := a.in_total
	before_high := s.in_high
	testing.expect(t, !s.ended)

	payload := make([]byte, 400, context.temp_allocator)
	testing.expect(t, !link_stream(a, id, before_high + 1000, payload, true), "Fin frame past MAX_EARLY was accepted")
	testing.expect_value(t, a.in_total, before_total)
	testing.expect_value(t, s.in_high, before_high)
	testing.expect(t, !s.ended, "refused Fin frame set s.ended")
	testing.expect_value(t, s.in_end, u64(0))
}
