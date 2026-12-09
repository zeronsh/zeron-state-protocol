package pipe

import "core:crypto"
import "../zsp"

Path :: struct {
	address:    Address,
	via:        [16]byte,
	proven:     Address,
	proven_via: [16]byte,
	trusted:    bool,
	credit:     int,
	checked:    Time,
	tried:      Address,
	tried_via:  [16]byte,
	check:      u64,
	tries:      int,
	went_back:  bool,
}

CHECK_SIZE :: HEAD + 1 + 8 + zsp.TAG

CHECK_WAIT :: 1000 * MS

@(private)
path_wait :: proc(l: ^Link, tries: int) -> Time {
	return min(max(link_pto(l), CHECK_WAIT) << uint(clamp(tries - 1, 0, 20)), LINK_GIVE_UP)
}

path_open :: proc(p: ^Path, l: ^Link, at: Address, via: [16]byte, told: bool, size: int) {
	p^ = {}
	if told {
		p.address, p.via, p.proven, p.proven_via, p.trusted = at, via, at, via, true
		return
	}
	p.address, p.via, p.credit = at, via, 3 * size
}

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
		p.address, p.via, p.trusted, p.credit = at, via, false, 3 * size
	}
}

path_answered :: proc(p: ^Path, l: ^Link, from: Address) {
	answered := l.check_answered
	l.check_answered = false
	if answered && p.check != 0 && l.check == p.check && from == p.tried {
		p.address, p.via, p.proven, p.proven_via, p.trusted, p.check, p.tries = p.tried, p.tried_via, p.tried, p.tried_via, true, 0, 0
	}
}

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
