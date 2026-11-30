package zsp

// What is made for a peer is held to a window: so much at most made and not yet said by the peer to have been taken.
// Whatever lies between the two ends, a socket's buffers, a proxy's, the network's, a runtime's that takes all it is
// given, then holds no more than the window, and what is to go first, made now, is taken within about a round trip,
// rather than after all that was handed over before it. The window is what keeps the way busy and no more: two and a
// half times the most delivered in a while, per millisecond, times the least a round trip has ever taken on the
// session, as BBR reckons it (which twice is, and which, of a peer that says what it took a little late, or in a
// lump, leaves the way idle now and then). (Ever: a round trip taken later may have waited behind what the window let
// wait, and taken for the least, would let more wait, and so on.)
//
// And a peer may say what it took in lumps, as one that a busy machine runs but now and then does: all it took while it
// was kept from running, at once, and between, nothing; some of its round trips short, as of what it was sent just
// before it woke, so that the least round trip is no measure of how long it sleeps. Then what the window let come is all
// that came while it slept, and the way idles until it wakes again. So the window holds at least the most that was said
// to be taken in a while beyond what the rate had foretold, as BBR's extra_acked: reckoned from when what was said to be
// taken last fell behind what the rate foretold, for 2 s at most, and foretold a Took at a time, at the rate then, so
// that a rate that falls, or a lump said long ago, says nothing of it now. At least that, not that besides: a lump the
// window holds already, as of a host that says what it took a batch at a time, whose round trips the batches lengthen,
// adds nothing. While a lump is all the window let come, the peer may take more, and the window doubles, as BBR's
// startup does; and as BBR's startup ends once the pipe is full, it doubles no more once doubling it brought no quarter
// more in the lump after, the way, not the window, having held back what came. Once a lump is less than the window let
// come, or the way is full, the window holds that lump, and an eighth more, at once: as BBR, past its startup, drains.
// (So against one that takes in a message at a time, the message as large as the window, it may double once, and
// learn so.)
//
// But never as less than WINDOW_RTT_LEAST. A peer says what it took once it has taken in a whole message, and a round
// trip shorter than taking one in is no round trip of the way: on a way of a millisecond, a window of a few
// milliseconds' worth holds a message or two, and the two ends take turns, the peer taking in what was made while this
// end waits for word of it, and then this end making more while the peer waits for it; which takes the rate measured
// down, and with it the window, until a message at a time goes. Whatever goes first then waits behind no more than
// that much of taking in.
//
// What is taken is what has come, whole frames or not: a frame of 400 KB, said to be taken only once it had all come,
// would keep the window shut for as long as it took to come, and then the way idle for a round trip.
//
// A peer says what it took, in bytes of frames, those saying what was taken aside, by Took, and only if it said it
// would in its Hello; nor over a link, which carries a session on streams of its own, under its own control.

WINDOW_MIN :: 64 << 10
WINDOW_START :: 256 << 10
WINDOW_MAX :: 64 << 20
WINDOW_HEADROOM :: 64 << 10 // what goes first may go so far beyond it
WINDOW_SAMPLE :: 16 << 10 // a round trip is timed once for so many bytes
WINDOW_GAIN :: 5 // halves: the window is so many halves of what is delivered in a round trip
WINDOW_RTT_LEAST :: 20 // ms: the least round trip the window is reckoned for
WINDOW_RATE_KEPT :: 2000 // ms: the most delivered is that of this long
WINDOW_PROBE_WAIT :: 10_000 // ms: once a probe of a full window brought nothing, at least so long until it is tried again
WINDOW_PROBE_WAIT_MOST :: 80_000 // and, as it keeps bringing nothing, at most so long
WINDOW_LUMP_LEAST :: 64 << 10 // what a lump must be more than: a host seals 60 KiB a message (MAX_PLAIN), and one message is no lump

Window :: struct {
	size:       u64, // zero until first reckoned: WINDOW_START
	samples:    [64]Window_Sample,
	head, held: int,
	next:       u64, // of what the peer counts, where the next is timed
	counted:    u64, // of what the peer counts, the most the host had taken when it last took any
	slept:      u64, // of what the peer counts, so much was on its way when the session slept: nothing is timed until it has come
	rate:       u64, // most delivered lately, bytes per ms
	rate_at:    u64,
	rtt:        u64, // least round trip, ms
	lump_at:    u64, // since when what is said to be taken has kept up with what the rate foretells, ms
	lump:       u64, // what has been said to be taken since
	foretold:   u64, // and what the rate foretold since, a Took at a time, at the rate then
	took_at:    u64, // when the peer last said what it took, ms
	lump_most:  u64, // of the lump being said, the most beyond what was foretold, so far
	extra:      u64, // the most said to be taken beyond what the rate foretold, lately
	extra_at:   u64,
	full:       bool, // the window grew, and no more was delivered: the way, or the peer, holds back what comes
	full_most:  u64, // while full, the most held for a lump
	filled:     bool, // a lump was all the window let come, this period
	quiet:      u64, // the longest the peer said nothing, this period, ms
	period_at:  u64, // when the period began, ms: what was delivered is reckoned so long at a time
	period_acked: u64, // and `acked` then
	period_rate: u64, // what was delivered in the period before, bytes per ms
	grow_at:    u64, // when the window began to grow, not yet seen to bring more, ms
	grow_hold:  u64, // what was held for a lump then
	grow_rate:  u64, // and what was delivered in the period before
	probe:      Window_Probe, // what is being tried of a window that is full, this period
	probe_hold: u64, // what was held for a lump before
	probe_rate: u64, // and what was delivered in the period before
	fell_rate:  u64, // what was delivered before it fell by half, in the period before this, if it did
	less_at:    u64, // while full, from when it may hold for no lump, to see whether as much is delivered, ms
	more_at:    u64, // and twice as much, to see whether more is
	less_wait:  u64, // how long, the last time either brought nothing, until it was tried again, ms
	more_wait:  u64,
	grow_nays:  u8, // periods since it began to grow that were not a quarter more
	needed:     bool, // holding for no lump, less was delivered: what it holds is needed, and more may be
}

@(private)
Window_Probe :: enum u8 {
	None,
	Less, // held for no lump, as BBR probes for less
	More, // held for twice as much, as BBR probes for more
}

@(private)
Window_Sample :: struct {
	at:    u64, // of what the peer counts, the first byte of what was taken then
	time:  u64, // ms
	acked: u64, // `acked` then
}

// Whether what is made for the peer is held to a window.
@(private)
window_held :: proc(s: ^Session) -> bool {
	return s.peer_took && s.lane_open == nil
}

// Bytes made for the peer, but Took frames, which it does not count: as it counts what it says it took.
@(private)
window_made :: proc(s: ^Session) -> u64 {
	made := s.taken + u64(len(s.out) - s.sent)
	return made - min(s.took_out, made)
}

// Bytes made for the peer, and not yet said to have been taken.
@(private)
window_in_flight :: proc(s: ^Session) -> u64 {
	made := window_made(s)
	return made - min(s.acked, made)
}

// Whether more may be made: of what goes first, beyond the window by WINDOW_HEADROOM.
@(private)
window_open :: proc(s: ^Session, first := false) -> bool {
	if !window_held(s) {
		return true
	}
	size := s.window.size if s.window.size > 0 else WINDOW_START
	// And as far beyond it as live text given this turn: it overtakes the rest, and never takes its place (see pump).
	return window_in_flight(s) < size + (WINDOW_HEADROOM if first else 0) + u64(s.bulk_more)
}

// The host took bytes: a round trip is timed now and then, of the first byte taken now that the peer counts. (Not of
// what was taken before: that would be timed from now, and taken to have come back sooner; nor of the last taken now,
// which comes only after all taken with it, at the rate the way allows, which is not the way's round trip.)
@(private)
window_sent :: proc(s: ^Session) {
	w := &s.window
	// What the peer counts, as the host has taken it: less, now and then, than before, while a Took frame is part taken,
	// it being counted out whole as it is made. What was the most is kept: the first byte of what is taken now is
	// past it, never before, and is not taken for what came before a sleep.
	counted := s.taken - min(s.took_out, s.taken)
	if counted <= w.counted {
		return
	}
	first := w.counted + 1
	w.counted = counted
	// Nor timed while what was on its way before a sleep has yet to be said to have come: said to have come, it would be
	// taken for what was delivered in a round trip of what was sent after.
	if !window_held(s) || counted < w.next || s.acked < w.slept {
		return
	}
	w.next = counted + WINDOW_SAMPLE
	if w.held == len(w.samples) {
		return // so many on their way: this one goes untimed
	}
	w.samples[(w.head + w.held) % len(w.samples)] = {first, s.node.now, s.acked}
	w.held += 1
}

// The peer says it took so many more bytes.
@(private)
on_took :: proc(s: ^Session, r: ^Reader) {
	n := read_varint(r)
	if r.bad {
		return
	}
	if n == 0 || r.pos != len(r.buf) {
		r.bad = true // nothing taken, or more than the count: no peer says so
		return
	}
	if !window_held(s) {
		return // nothing is held to a window here, and nothing is counted against one
	}
	// No more than is in flight: the peer counts what it took as it was said, and may count a little more than is
	// counted here, but no more is let go than was sent. Else, of a peer not to be believed, what was taken would be
	// reckoned past what was sent, the rate past what a u64 holds, and in a second Took wrapped back to nought.
	s.acked += min(n, window_in_flight(s))
	w := &s.window
	now := s.node.now
	for w.held > 0 && w.samples[w.head].at <= s.acked {
		x := w.samples[w.head]
		w.head = (w.head + 1) % len(w.samples)
		w.held -= 1
		rtt := max(now - min(x.time, now), 1)
		rate := (s.acked - x.acked) / rtt
		if rate >= w.rate || now - min(w.rate_at, now) > WINDOW_RATE_KEPT {
			w.rate, w.rate_at = rate, now
		}
		if w.rtt == 0 || rtt < w.rtt {
			w.rtt = rtt
		}
	}
	if w.rate == 0 {
		return // nothing reckoned yet: WINDOW_START
	}
	// What the rate foretells is reckoned a Took at a time, at the rate then: a rate that falls says nothing of what
	// was foretold before it did.
	gap := now - min(w.took_at, now) // since the peer last said what it took
	if w.lump_at != 0 {
		w.foretold += w.rate * gap
	}
	w.took_at = now
	w.quiet = max(w.quiet, gap)
	held := w.size if w.size > 0 else WINDOW_START // the window as it is now
	size := WINDOW_GAIN * w.rate * max(w.rtt, WINDOW_RTT_LEAST) / 2
	if w.period_at == 0 {
		w.period_at, w.period_acked = now, s.acked - min(n, s.acked)
	}
	if now - min(w.period_at, now) >= (WINDOW_RATE_KEPT / 2 if w.probe == .Less else WINDOW_RATE_KEPT) {
		window_period(w, s.acked, now, size, gap > WINDOW_RATE_KEPT && w.took_at != 0)
	}
	if w.lump_at == 0 || w.lump <= w.foretold || now - min(w.lump_at, now) > WINDOW_RATE_KEPT {
		// A lump is said whole, as what is said falls behind what the rate foretells, or a while has gone by. Less than
		// the window let come, the peer takes no more than the lump, and the window holds a quarter more than it, at
		// once, not twice it for another 2 s, which would leave so much of what was made waiting on the way, ahead of
		// what goes first; as BBR, past its startup, drains.
		if w.lump_most > 0 && w.lump_most < held - held / 8 && w.probe == .None {
			w.extra, w.extra_at = w.lump_most + w.lump_most / 4, now
		}
		w.lump_at, w.lump, w.foretold, w.lump_most = now, 0, 0, 0
	}
	w.lump += n
	whole := w.lump - min(w.foretold, w.lump)
	extra := min(whole, max(held, size))
	w.lump_most = max(w.lump_most, extra)
	if extra >= held - held / 8 && whole > WINDOW_LUMP_LEAST {
		// It took all the window let come, and may take more: as BBR's startup doubles, but to no more than four times
		// what was held when it began to, until more is seen to be delivered of it.
		w.filled = true
		if !w.full && w.probe == .None {
			if w.grow_at == 0 {
				w.grow_at, w.grow_hold, w.grow_rate = now, max(w.extra, size, WINDOW_MIN), w.period_rate
			}
			extra = min(extra * 2, w.grow_hold * 4)
		}
	}
	if w.full || w.probe != .None {
		extra = min(extra, w.full_most) // a peer may say more in a lump the more the window lets come, and take no more
	}
	if w.period_rate > 0 {
		// Nor more than is delivered in a period: what goes first waits behind no more than that, whatever a peer that
		// sleeps, or one busy taking in, says in a lump.
		most := w.period_rate * WINDOW_RATE_KEPT
		extra, w.extra = min(extra, most), min(w.extra, most)
	}
	expired := now - min(w.extra_at, now) > WINDOW_RATE_KEPT
	if expired && w.extra < held / 8 && w.probe == .None {
		w.full, w.grow_at = false, 0 // nothing said in a lump for a while: should it be again, the window may grow
	}
	if extra >= w.extra || expired {
		w.extra, w.extra_at = extra, now
	}
	w.size = clamp(max(size, w.extra), WINDOW_MIN, WINDOW_MAX) // what it holds already, not held for twice
}

// A period is over: what was delivered in it says whether what was tried of the window should have been. Only by a
// quarter, or by half: a peer that wakes when it will says more or less in a while as it happens to.
@(private)
window_period :: proc(w: ^Window, acked, now, size: u64, long: bool) {
	rate := (acked - min(w.period_acked, acked)) / max(now - min(w.period_at, now), 1)
	before := w.period_rate
	w.period_at, w.period_acked, w.period_rate = now, acked, rate
	filled, quiet := w.filled, w.quiet
	w.filled, w.quiet = false, 0
	switch w.probe {
	case .Less:
		// It held for no lump, for half a period: unless half as much was delivered, so much was not needed, of a
		// peer that takes in no more for it. Else it holds what it did, and holds for none again only after a while.
		if rate * 2 < w.probe_rate {
			w.extra, w.full_most, w.extra_at = w.probe_hold, w.probe_hold, now
			w.less_at, w.less_wait = probe_wait(now, w.less_wait)
			w.needed = true
		} else {
			w.full_most, w.needed = max(size, WINDOW_MIN), false
		}
		w.probe = .None
		return
	case .More:
		// It held for twice as much: a quarter more delivered, and the way has become faster, and it may grow again.
		// Else it holds what it did.
		if rate >= w.probe_rate + w.probe_rate / 4 {
			w.full, w.more_wait, w.less_wait = false, 0, 0
		} else {
			w.extra, w.full_most, w.extra_at = w.probe_hold, w.probe_hold, now
			w.more_at, w.more_wait = probe_wait(now, w.more_wait)
		}
		w.probe = .None
		return
	case .None:
	}
	if w.grow_at != 0 && now - w.grow_at >= WINDOW_RATE_KEPT {
		// It grew a period ago, or more, for lumps all the window let come: unless a quarter more was delivered, the
		// way or the peer, not the window, held back what came. It holds what it did before, and grows no more; as
		// BBR's startup ends once the pipe is full, and drains. (A peer that takes in a lump at a time, and as long over
		// it as it is large, says more in a lump the more the window lets come: only what is delivered says whether the
		// window held it back.)
		if w.grow_rate == 0 || rate + rate / 4 < w.grow_rate {
			// Nothing to judge it by, or less delivered than before, which no more of the window brings: the way or the
			// peer is not as it was, and it is judged by what is delivered from now on.
			w.grow_at, w.grow_rate, w.grow_hold = now, rate, max(w.extra, size, WINDOW_MIN)
		} else if rate < w.grow_rate + w.grow_rate / 4 {
			// Twice: one period may be short of a wake, of a peer that wakes when it will.
			w.grow_nays += 1
			if w.grow_nays >= 2 || rate <= w.grow_rate {
				window_full(w, w.grow_hold, now, now + 2 * WINDOW_RATE_KEPT)
				w.grow_nays = 0
			}
		} else {
			w.grow_at, w.grow_nays = 0, 0
		}
	} else if !w.full && w.grow_at == 0 && !filled && w.extra > max(size, WINDOW_MIN) + WINDOW_LUMP_LEAST {
		// No lump all the window let come, all the period: the window holds back nothing, and may hold more than is
		// needed, of a peer that takes in no more for it. It is taken to be full, and seen to, in a while.
		window_full(w, w.extra, now, now if long else now + 2 * WINDOW_RATE_KEPT) // at once, if it said nothing for a period
	}
	// Half as much delivered as before, two periods in a row: the way or the peer is slower, and what is held for its
	// lumps is so much less, at once, and is seen to.
	if w.full && before > 0 && rate * 2 < max(before, w.fell_rate) {
		if w.fell_rate == 0 {
			w.fell_rate = before
		} else {
			held := max(w.extra, size)
			w.extra = max(size, w.extra * rate / w.fell_rate)
			window_full(w, w.extra, now, now)
			w.extra = min(w.extra, held)
			w.fell_rate = 0
		}
	} else {
		w.fell_rate = 0
	}
	least := max(size, WINDOW_MIN) // the window holding for no lump
	if !w.full {
	} else if now >= w.less_at && w.extra > least {
		w.probe, w.probe_hold, w.probe_rate = .Less, w.extra, rate
		w.extra, w.full_most, w.extra_at = 0, least, now
	} else if now >= w.more_at && filled && (w.needed || w.extra <= least && quiet >= WINDOW_RATE_KEPT * 3 / 8) {
		// (Or at its least, nothing to hold less of, and the peer asleep for a while: a peer busy taking in is not.)
		w.probe, w.probe_hold, w.probe_rate = .More, w.extra, rate
		w.extra = max(w.extra, least) * 2
		w.full_most, w.extra_at = w.extra, now
	}
}

// Taken to be full, holding so much for a lump, and seen to whether so much is needed from `less`.
@(private)
window_full :: proc(w: ^Window, hold, now, less: u64) {
	if !w.full {
		w.less_at, w.more_at = less, now + WINDOW_PROBE_WAIT
	} else {
		w.less_at = min(w.less_at, less)
	}
	w.full, w.full_most, w.grow_at = true, hold, 0
	w.extra, w.extra_at = min(w.extra, hold), now
}

// When to try again what brought nothing, and how long that is from now: twice as long as the last time, within bounds.
@(private)
probe_wait :: proc(now, last: u64) -> (at, wait: u64) {
	wait = clamp(last * 2, WINDOW_PROBE_WAIT, WINDOW_PROBE_WAIT_MOST)
	return now + wait, wait
}

// Of what has come and is not yet taken in, whole frames or a part of one, what is or may be of Took frames: what is
// said to be taken is not, until it is known not to be.
@(private)
took_held :: proc(rest: []byte) -> (held: u64) {
	r := Reader{buf = rest}
	for r.pos < len(rest) {
		start := r.pos
		n := read_varint(&r)
		if r.bad || r.pos >= len(rest) {
			return held + u64(len(rest) - start) // its kind not known yet
		}
		if n == 0 || n > MAX_FRAME {
			return // no frame: the session fails on it, and nothing more is said
		}
		end := r.pos + int(min(n, u64(len(rest) - r.pos)))
		if Message(rest[r.pos]) == .Took {
			held += u64(end - start)
		}
		r.pos = end
	}
	return
}

// Whether the peer is owed word of what has come.
@(private)
took_owed :: proc(s: ^Session) -> bool {
	return window_held(s) && s.took - min(s.took_frames + s.took_held, s.took) > s.took_said
}

// Says what has come in since it last said, but Took frames, if anything has: in a frame the peer does not count, nor
// is said to have taken.
@(private)
took_send :: proc(s: ^Session) {
	if !took_owed(s) {
		return
	}
	counted := s.took - min(s.took_frames + s.took_held, s.took)
	cells_close(s)
	before := len(s.out)
	at := frame_begin(&s.out, .Took)
	write_varint(&s.out, counted - s.took_said)
	frame_end(&s.out, at)
	s.took_said = counted
	s.took_out += u64(len(s.out) - before)
}
