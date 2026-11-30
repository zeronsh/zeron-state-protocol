package pipe

import "../zsp"

// Where a link's packets go. The peer may come to be heard from another address, as when a NAT on the way forgets it and
// maps it anew; and so may anyone on the path make it seem, by rewriting where a packet of the peer's came from, to have
// the link send all it has to someone else, who never asked for it. So a link goes on to an address only once it is
// proven: once a packet sent there is acknowledged, which only one who got it can do. Until then it sends there no more
// than three times what came from there (as QUIC does, RFC 9000 §8 and §9), and first a check, a Ping alone, asking for
// that acknowledgement; what else it would send is dropped, as lost on the way, and sent again once there is room. An
// address proven before is gone back to at once, when heard from again, or when a check goes unanswered for the path's
// timeout.
Path :: struct {
	address:    Address, // where the link's packets go
	via:        [16]byte, // and this side's address they came to, for the host to answer from
	proven:     Address, // the last address proven to reach the peer
	proven_via: [16]byte,
	trusted:    bool, // address is that
	from:       u64, // the first packet number sent to address since it was taken, unproven
	credit:     int, // what may yet be sent there, in bytes, until it is proven
	checked:    Time, // when a check last went there; zero for not yet
}

// What a check is: a Ping alone, sealed.
CHECK_SIZE :: HEAD + 1 + zsp.TAG

// A link has opened, its handshake answered from `at`, by a packet of `size`: proven if that is where this side sent its
// own handshake, which the answer could only be to; else as any address newly heard from.
path_open :: proc(p: ^Path, l: ^Link, at: Address, via: [16]byte, told: bool, size: int) {
	p^ = {}
	if told {
		p.address, p.via, p.proven, p.proven_via, p.trusted = at, via, at, via, true
		return
	}
	p.address, p.via, p.from, p.credit = at, via, link_next(l), 3 * size
}

// A packet of `size`, the newest the link has had, came from `at` to `via`, once the link was open.
path_heard :: proc(p: ^Path, l: ^Link, at: Address, via: [16]byte, size: int) {
	switch {
	case at == p.address:
		p.via = via
		if p.trusted {
			p.proven_via = via
		} else {
			p.credit += 3 * size
		}
	case p.proven != {} && at == p.proven:
		p.address, p.via, p.proven_via, p.trusted, p.checked = at, via, via, true, 0
	case:
		p.address, p.via, p.trusted, p.from, p.credit, p.checked = at, via, false, link_next(l), 3 * size, 0
	}
}

// After what the link was given is taken in: an acknowledgement of something sent to the address since it was taken
// proves it.
path_answered :: proc(p: ^Path, l: ^Link) {
	if !p.trusted && l.acked_most > p.from {
		p.proven, p.proven_via, p.trusted = p.address, p.via, true
	}
}

// Whether a packet of `size` may go to the address; and if it may, takes it from what may.
@(require_results)
path_send :: proc(p: ^Path, size: int) -> bool {
	if p.trusted {
		return true
	}
	if p.credit < size {
		return false
	}
	p.credit -= size
	return true
}

// To an address not yet proven: the check to send, if one is due (none sent yet, or the last unanswered for the path's
// timeout, and there is credit for it). One unanswered so long, with an address proven before, sends the link back there.
@(require_results)
path_check :: proc(p: ^Path, l: ^Link, into: []byte, now: Time) -> []byte {
	if p.trusted {
		return nil
	}
	if p.checked != 0 && now - p.checked < link_pto(l) {
		return nil
	}
	if p.checked != 0 && p.proven != {} {
		p.address, p.via, p.trusted, p.checked = p.proven, p.proven_via, true, 0
		return nil
	}
	if p.credit < CHECK_SIZE {
		return nil
	}
	out := link_check(l, into, now)
	if out != nil {
		p.checked = now
		p.credit -= len(out)
	}
	return out
}

// When path_check must next be called, absent other reasons; zero for never.
@(require_results)
path_deadline :: proc(p: ^Path, l: ^Link) -> Time {
	if p.trusted || l.state != .Open {
		return 0
	}
	if p.checked != 0 {
		return p.checked + link_pto(l)
	}
	return l.now + 1 if p.credit >= CHECK_SIZE else 0
}

// A packet asking only for an acknowledgement: a Ping alone, waited for as any Ping is.
@(require_results)
link_check :: proc(l: ^Link, into: []byte, now: Time) -> []byte {
	if l.state != .Open || l.closing || len(into) < CHECK_SIZE {
		return nil
	}
	into[HEAD] = byte(Frame.Ping)
	out := link_seal(l, into, HEAD + 1)
	p: Sent
	p.chunk = l.chunk_base + u64(len(l.chunks) - l.chunk_head)
	p.time, p.size, p.ping = now, i32(len(out)), true
	if l.in_flight == 0 {
		l.delivered_at = now
		l.waiting = now
	}
	p.delivered, p.delivered_at = l.delivered, l.delivered_at
	p.idle = !link_sendable(l)
	append(&l.sent, p)
	l.in_flight += len(out)
	l.round_sent += len(out)
	l.sent_packets += 1
	return out
}
