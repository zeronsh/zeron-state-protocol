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
	full:       bool, // the window doubled, and the rate did not rise with it: the way is full, and it doubles no more
	grew:       bool, // the window doubled in the lump being said
	grown:      bool, // it doubled in the lump said last, and is yet to be seen to have brought more
	grow_lump:  u64, // that lump, beyond what was foretold, whole
	lump_whole: u64, // of the lump being said, the most beyond what was foretold, so far, however large
	busy:       u8, // of the last lumps said, a bit for each that left the peer so much more it had and did not take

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
	s.acked += n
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
	if w.lump_at != 0 {
		w.foretold += w.rate * (now - min(w.took_at, now))
	}
	w.took_at = now
	held := w.size if w.size > 0 else WINDOW_START // the window as it is now
	if w.lump_at == 0 || w.lump <= w.foretold || now - min(w.lump_at, now) > WINDOW_RATE_KEPT {
		// A lump is said whole, as what is said falls behind what the rate foretells, or a while has gone by.
		if w.lump_most > 0 {
			// It doubled for the lump said before this one: if this one, which what the doubling let come brought, is not
			// a quarter more, the way, not the window, held back what came, and it doubles no more; as BBR's startup ends
			// once the pipe is full. (Of the lumps themselves: a rate kept from before they began says nothing of them.)
			if w.grown {
				w.full ||= w.lump_whole < w.grow_lump + w.grow_lump / 4
			}
			w.grown = w.grew
			if w.grew {
				w.grow_lump = w.lump_whole
			}
			if w.full && w.lump_most >= held - held / 8 {
				// Full, and yet the lump is all the window let come, though it holds a quarter more than the lump that
				// last was: the window holds it back again, as of a way become faster, and may double again.
				w.full, w.grown = false, false
			} else if w.lump_most < held - held / 8 || w.full {
				// Less than the window let come, or the way full: the peer takes no more than the lump, and the window
				// holds a quarter more than it, at once, not twice it for another 2 s, which would leave so much of what
				// was made waiting on the way, ahead of what goes first; as BBR, past its startup, drains.
				w.extra, w.extra_at = w.lump_most + w.lump_most / 4, now
			}
		}
		w.lump_at, w.lump, w.foretold, w.lump_most, w.lump_whole, w.grew = now, 0, 0, 0, 0, false
	}
	w.lump += n
	size := WINDOW_GAIN * w.rate * max(w.rtt, WINDOW_RTT_LEAST) / 2
	whole := w.lump - min(w.foretold, w.lump)
	if whole > WINDOW_LUMP_LEAST {
		// What the peer had, as it said it took this, and did not take: of what went long enough ago to have come,
		// what it has not said it took. A peer that wakes now and then takes all it has as it does. One busy taking
		// in, a lump at a time, all that has come as it begins one, and as long over it as it is large, has the next
		// lump, or the most of it, as it says it took this one, or the one before: so the more the window lets come,
		// the more it says in a lump, and the longer what goes first waits behind it, and it takes in no more. What
		// such a peer says in a lump is not held for, nor doubled, and what was held for before fades, an eighth a
		// lump: its window is the way's own. (Of Neon's review: on f0d0d8a, its window grew an eighth a lump, past
		// 2 MB, against 166 KiB on main.) A peer that sleeps on a way slower than the window lets come may be taken
		// for one so busy, and its window then held less, a little, than it might.
		backlog: u64
		for i in 0 ..< w.held {
			x := w.samples[(w.head + i) % len(w.samples)]
			if now - min(x.time, now) < 2 * WINDOW_RTT_LEAST {
				break
			}
			backlog = x.at - min(s.acked, x.at)
		}
		w.busy = w.busy << 1 | (1 if backlog > held / 4 else 0)
		if w.busy & 0b11 != 0 {
			w.extra -= w.extra / 8
			w.size = clamp(max(size, w.extra), WINDOW_MIN, WINDOW_MAX)
			return
		}
	}
	extra := min(whole, max(held, size))
	w.lump_most = max(w.lump_most, extra)
	w.lump_whole = max(w.lump_whole, whole)
	if extra >= held - held / 8 && whole > WINDOW_LUMP_LEAST && !w.full {
		// It took all the window let come, and may take more: as BBR's startup doubles.
		extra *= 2
		w.grew = true
	}
	expired := now - min(w.extra_at, now) > WINDOW_RATE_KEPT
	if expired && w.extra < held / 8 {
		w.full, w.grown = false, false // nothing said in a lump for a while: should it be again, the window may grow
	}
	if extra >= w.extra || expired {
		w.extra, w.extra_at = extra, now
	}
	w.size = clamp(max(size, w.extra), WINDOW_MIN, WINDOW_MAX) // what it holds already, not held for twice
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
