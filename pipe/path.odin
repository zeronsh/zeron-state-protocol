package pipe

import "core:crypto"
import "../zsp"

// Where a link's packets go. The peer may come to be heard from another address, as when a NAT on the way forgets it and
// maps it anew; and so may anyone on the path make it seem, by rewriting where a packet of the peer's came from, to have
// the link send all it has to someone else, who never asked for it. So a link goes on to an address only once it is
// proven: once a check sent there (Path_Check, 8 random bytes) is said back (Path_Answer) from there, which only one who
// got it can do. An acknowledgement proves nothing of where: the peer may say it had any number, and numbers come in
// order, so one sent to someone else is known to it in advance. Until then it sends there no more than three times what
// came from there (as QUIC does, RFC 9000 §8 and §9), the check first; what else it would send is dropped, as lost on the
// way, and sent again once there is room. An
// address proven before is gone back to at once, when heard from again, or when a check goes unanswered for the path's
// timeout; and a check answered later still proves where it went, however late (as when the peer moved to a much slower
// path than the one the timeout is of), and the link goes there.
//
// (For #56: wherever `address` changes, here, the link's path may be another, and link_moved is to be told. Each such
// place says so.)
Path :: struct {
	address:    Address, // where the link's packets go
	via:        [16]byte, // and this side's address they came to, for the host to answer from
	proven:     Address, // the last address proven to reach the peer
	proven_via: [16]byte,
	trusted:    bool, // address is that
	credit:     int, // what may yet be sent there, in bytes, until it is proven
	checked:    Time, // when a check last went there; zero for not yet
	tried:      Address, // where the last check went
	tried_via:  [16]byte,
	check:      u64, // the link's check (Link.check) that went there; zero for none
	tries:      int, // checks that went there in a row, each waited for twice as long as the one before
	went_back:  bool, // the last of them went unanswered, and the link back to where it was proven
}

// What a check is: a Path_Check alone, sealed.
CHECK_SIZE :: HEAD + 1 + 8 + zsp.TAG

// How long a first check is waited for, at the least, before the link goes back to where it was proven, or checks again:
// the path's timeout is of the path before, and the peer may have moved to a far slower one. Each check again to the same
// address is waited for twice as long, so that one is waited for as long as the new path takes; and one answered later
// still proves where it went (path_answered).
CHECK_WAIT :: 1000 * MS

@(private)
path_wait :: proc(l: ^Link, tries: int) -> Time {
	return min(max(link_pto(l), CHECK_WAIT) << uint(clamp(tries - 1, 0, 20)), LINK_GIVE_UP)
}

// A link has opened, its handshake answered from `at`, by a packet of `size`: proven if that is where this side sent its
// own handshake, which the answer could only be to; else as any address newly heard from.
path_open :: proc(p: ^Path, l: ^Link, at: Address, via: [16]byte, told: bool, size: int) {
	p^ = {}
	// The address changes: link_moved.
	if told {
		p.address, p.via, p.proven, p.proven_via, p.trusted = at, via, at, via, true
		return
	}
	p.address, p.via, p.credit = at, via, 3 * size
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
		// The address changes: link_moved.
		p.address, p.via, p.proven_via, p.trusted, p.checked = at, via, via, true, 0
	case:
		// The address changes: link_moved. A check still unanswered there stands (path_check).
		p.address, p.via, p.trusted, p.credit = at, via, false, 3 * size
	}
}

// After a packet that came from `from` is taken in: if it said back the last check, and came from where the check went,
// that is proven, though the link went back meanwhile, and the link goes there. Said back from anywhere else, it proves
// nothing: the answer is to come from where the check went, as only one there could have it.
path_answered :: proc(p: ^Path, l: ^Link, from: Address) {
	answered := l.check_answered
	l.check_answered = false
	if answered && p.check != 0 && l.check == p.check && from == p.tried {
		// The address changes, if it went back: link_moved.
		p.address, p.via, p.proven, p.proven_via, p.trusted, p.check, p.tries = p.tried, p.tried_via, p.tried, p.tried_via, true, 0, 0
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

// To an address not yet proven: the check to send, if one is due, and there is credit for it. None is while one sent
// there waits for its answer. One unanswered so long, with an address proven before, sends the link back there, once; and
// if the peer is heard from there again, it is checked again, waited for twice as long.
@(require_results)
path_check :: proc(p: ^Path, l: ^Link, into: []byte, now: Time) -> []byte {
	if p.trusted {
		return nil
	}
	again := p.check != 0 && p.address == p.tried && l.check == p.check
	if again && now - p.checked < path_wait(l, p.tries) {
		return nil
	}
	if again && p.proven != {} && !p.went_back {
		// The address changes: link_moved.
		p.address, p.via, p.trusted, p.went_back = p.proven, p.proven_via, true, true
		return nil
	}
	if p.credit < CHECK_SIZE {
		return nil
	}
	out := link_check(l, into, now)
	if out != nil {
		p.tries = p.tries + 1 if again else 1
		p.checked, p.went_back = now, false
		p.credit -= len(out)
		p.tried, p.tried_via, p.check = p.address, p.via, l.check
	}
	return out
}

// When path_check must next be called, absent other reasons; zero for never.
@(require_results)
path_deadline :: proc(p: ^Path, l: ^Link) -> Time {
	if p.trusted || l.state != .Open {
		return 0
	}
	if p.check != 0 && p.address == p.tried && l.check == p.check {
		return p.checked + path_wait(l, p.tries)
	}
	return l.now + 1 if p.credit >= CHECK_SIZE else 0
}

// A packet asking only for its nonce said back: a Path_Check alone, of 8 random bytes, waited for as a Ping is.
@(require_results)
link_check :: proc(l: ^Link, into: []byte, now: Time) -> []byte {
	if l.state != .Open || l.closing || len(into) < CHECK_SIZE {
		return nil
	}
	l.check += 1
	l.check_answered = false
	crypto.rand_bytes(l.check_nonce[:])
	into[HEAD] = byte(Frame.Path_Check)
	copy(into[HEAD + 1:], l.check_nonce[:])
	out := link_seal(l, into, HEAD + 1 + 8)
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
