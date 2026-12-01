package host

import "core:slice"
import "core:time"
import "../pipe"
import "../zsp"

// Links that relays carry: for calls between devices that have no direct link, or none yet. Each is a link like any
// other (§14), with its streams, windows and loss recovery, whose packets travel in signals through a relay both
// devices are present at. The relay keeps nothing of them and may drop any, as a router would, when one of them has
// more waiting than it can take; the link sends it again and slows. Should the relay go, the link goes on through
// another both are present at, and its calls with it.
//
// Over such a link runs a session for calls alone: everything else the relay already carries. A device begins one
// when it has a call to make and no other way; whoever is called answers. One is let go once its calls have been
// over for a while.

RELAY_PACKET :: 8192 // no path between here and a relay fragments, nor drops for size
RELAY_KNOCK_EVERY :: 500 * time.Millisecond
RELAY_KNOCKS :: 20
RELAY_IDLE :: 30 * time.Second

@(private)
Relayed :: struct {
	space:      ^Space,
	device:     zsp.Key32,
	mine:       bool, // this end dialled
	link:       ^pipe.Link,
	session:    ^zsp.Session,
	via:        u32, // the session with the relay it goes through
	knocks:     int, // left, while dialling
	next_knock: time.Tick,
	used:       time.Tick, // last heard from, or said to
	began:      u64, // the dialler's stamp time of its first message
	proven:     bool, // the other end has been heard from over it, genuinely
}

// A session for calls to a device, through a relay: the one there is, or one begun now.
@(private)
relayed_reach :: proc(data: rawptr, device: zsp.Key32) -> ^zsp.Session {
	sp := (^Space)(data)
	if !admitted(sp, device) {
		return nil
	}
	// One this end dialled, or has heard from: never one only knocked for, which may be a knock played again and go
	// nowhere, and whose calls would wait on it for ever. Without such a one, another is dialled.
	for r in sp.relayed {
		if r.device == device && r.session != nil && !r.session.closing && r.link.state != .Closed && (r.proven || r.mine) {
			return r.session
		}
	}
	via, ok := relay_with(sp, device)
	if !ok {
		return nil
	}
	h := sp.host
	r := new(Relayed)
	r.space, r.device, r.mine, r.via = sp, device, true, via
	r.link = new(pipe.Link)
	r.began = zsp.node_stamp(&sp.node).time
	if !pipe.link_dial(r.link, h.secret, device, sp.node.space, r.began) {
		free(r.link)
		free(r)
		return nil
	}
	relayed_wire(r)
	r.knocks = RELAY_KNOCKS
	r.next_knock = time.tick_now()
	r.used = r.next_knock
	append(&sp.relayed, r)
	return r.session
}

// A relay both devices are present at, and dialled by this one.
@(private)
relay_with :: proc(sp: ^Space, device: zsp.Key32) -> (via: u32, ok: bool) {
	for s in sp.node.sessions {
		if s.ready && s.peer_relay && !s.closing && slice.contains(s.online[:], device) {
			return s.id, true
		}
	}
	return
}

@(private)
relayed_wire :: proc(r: ^Relayed) {
	l := r.link
	l.mtu = RELAY_PACKET
	l.path_probes = pipe.MAX_PATH_PROBES // its size is known
	l.data = r
	l.on_stream = proc(l: ^pipe.Link, id: u64, bytes: []byte, event: pipe.Stream_Event) {
		r := (^Relayed)(l.data)
		if r.session != nil {
			link_heard(r.session, l, id, bytes, event)
		}
	}
	r.session = zsp.session_open(&r.space.node, .Calls, r.mine, r.device)
	session_link(r.session, l)
	r.session.datagram = nil // a relay is no faster for them, and they are only hints
}

// A link's packet, from a device, through a relay.
@(private)
relayed_input :: proc(data: rawptr, relay: u32, from: zsp.Key32, packet: []byte) {
	sp := (^Space)(data)
	h := sp.host
	if len(packet) == 0 {
		return
	}
	if pipe.Type(packet[0]) == .First {
		// The same knock again: its answer was lost, or is on its way; it goes back the way this one came.
		for r in sp.relayed {
			if !r.mine && r.device == from && pipe.link_answers(r.link, packet) {
				r.via = relay
				relayed_hello(r)
				return
			}
		}
		l: pipe.Link
		if !pipe.link_answer(&l, h.secret, sp.node.space, packet) {
			return
		}
		if l.channel.peer != from {
			pipe.link_destroy(&l)
			return
		}
		// A knock no newer than the newest heard from that device, however long ago, is anyone's to have kept:
		// ignored. A newer one is answered with a link beside any there is, which goes on until the new one proves
		// itself: a knock alone proves nothing, for one kept back may be played later.
		if began, heard := sp.knocked[from]; heard && l.channel.began <= began {
			pipe.link_destroy(&l)
			return
		}
		sp.knocked[from] = l.channel.began
		// One knocked for before and not yet heard from gives way: at most one waits to prove itself at a time.
		for i := len(sp.relayed) - 1; i >= 0; i -= 1 {
			if x := sp.relayed[i]; !x.mine && !x.proven && x.device == from {
				ordered_remove(&sp.relayed, i)
				relayed_drop(x)
			}
		}
		r := new(Relayed)
		r.space, r.device, r.via, r.began = sp, from, relay, l.channel.began
		r.link = new(pipe.Link)
		r.link^ = l
		relayed_wire(r)
		r.used = time.tick_now()
		append(&sp.relayed, r)
		relayed_hello(r)
		return
	}
	id, ok := pipe.packet_receiver(packet)
	if !ok {
		return
	}
	for r, i in sp.relayed {
		if r.device != from || r.link.local != id {
			continue
		}
		if pipe.link_input(r.link, packet, now_us()) {
			if r.link.state == .Closed {
				ordered_remove(&sp.relayed, i) // told so: its session ends now, and no call is put on it meanwhile
				relayed_drop(r)
				return
			}
			// Newest yet, and genuine: answer by the relay it came through.
			r.via = relay
			r.used = time.tick_now()
			r.knocks = 0
			if !r.proven {
				r.proven = true
				relayed_supersede(sp, r)
			}
		}
		return
	}
}

// A link the other end has now spoken over replaces any it knocked for before, whose calls are lost: it began again.
@(private)
relayed_supersede :: proc(sp: ^Space, r: ^Relayed) {
	for i := len(sp.relayed) - 1; i >= 0; i -= 1 {
		x := sp.relayed[i]
		if x != r && !x.mine && !r.mine && x.device == r.device && x.began < r.began {
			ordered_remove(&sp.relayed, i)
			relayed_drop(x)
		}
	}
}

// Its handshake packet, to go through the relay.
@(private)
relayed_hello :: proc(r: ^Relayed) {
	buf: [pipe.SECOND_SIZE + pipe.FIRST_SIZE]byte
	if hello := pipe.link_hello(r.link, buf[:], now_us()); hello != nil {
		zsp.node_post_link(&r.space.node, r.via, r.device, hello)
	}
}

@(private)
relayed_drop :: proc(r: ^Relayed) {
	if r.session != nil {
		session := r.session
		r.session = nil
		session_end(session)
	}
	pipe.link_destroy(r.link)
	free(r.link)
	free(r)
}

@(private)
relayed_close :: proc(sp: ^Space) {
	for r in sp.relayed {
		relayed_drop(r)
	}
	delete(sp.relayed)
	delete(sp.knocked)
}

// What each has to say, said; what is over, let go.
@(private)
relayed_run :: proc(sp: ^Space, now: time.Tick) {
	for i := len(sp.relayed) - 1; i >= 0; i -= 1 {
		r := sp.relayed[i]
		over := r.link.state == .Closed || r.session == nil
		if r.link.state == .Dialling && r.knocks == 0 && time.tick_diff(r.next_knock, now) >= 0 {
			over = true // nobody answered
		}
		calling := r.session != nil && zsp.node_calling(&sp.node, r.session)
		// A session that has ended, as one that failed has, is done with once its last word is heard: what its calls still
		// had on their way goes with them. And the other end is told, rather than left to find the link dead.
		// A peer the roster no longer admits (or whose session was denied) is gone from the relay already: no wait
		// for its acknowledgement, nor further knocks.
		denied := !over && (!admitted(sp, r.device) || r.session.fault == .Denied)
		ended := !over && r.session.closing && len(zsp.session_output(r.session)) == 0 && pipe.link_said(r.link)
		if denied || ended || (!over && !calling && time.tick_diff(r.used, now) >= RELAY_IDLE) {
			pipe.link_close(r.link) // said once, below, and then let go
			relayed_flush(r)
			over = true
		}
		if over {
			relayed_drop(r)
			ordered_remove(&sp.relayed, i)
			continue
		}
		// The relay it went through is gone, or the device from it: another both are at, if there is one.
		if s := zsp.node_session(&sp.node, r.via); s == nil || !s.ready || !slice.contains(s.online[:], r.device) {
			if via, ok := relay_with(sp, r.device); ok {
				r.via = via
				pipe.link_poke(r.link) // find out at once whether it goes on
			}
		}
		if calling && time.tick_diff(r.used, now) >= CALL_ALIVE {
			pipe.link_poke(r.link)
		}
		if r.link.state == .Dialling && r.knocks > 0 && time.tick_diff(r.next_knock, now) >= 0 {
			r.knocks -= 1
			r.next_knock = time.tick_add(now, RELAY_KNOCK_EVERY)
			relayed_hello(r)
		}
	}
}

@(private)
relayed_flush :: proc(r: ^Relayed) {
	buf: [RELAY_PACKET]byte
	now := now_us()
	for {
		// While its own way to the relay is full, what the link would send waits in it, unsent: dropped here, it would
		// be taken for the path's congestion. It goes when the pipe has drained, as the host runs again then.
		if zsp.node_link_backlogged(&r.space.node, r.via, RELAY_PACKET) {
			return
		}
		if r.session != nil {
			link_feed(r.session, r.link) // closing too: it ends once it has said why, and its calls with it
		}
		packet := pipe.link_output(r.link, buf[:], now)
		if packet == nil {
			return
		}
		zsp.node_post_link(&r.space.node, r.via, r.device, packet) // or dropped, as a relay may
		r.used = time.tick_now()
	}
}

@(private)
relayed_deadline :: proc(sp: ^Space) -> (due: pipe.Time) {
	nearer :: proc(due: ^pipe.Time, t: pipe.Time) {
		if t != 0 && (due^ == 0 || t < due^) {
			due^ = t
		}
	}
	at :: proc(t: time.Tick, d: time.Duration) -> pipe.Time {
		return pipe.Time(time.tick_add(t, d)._nsec / 1000)
	}
	for r in sp.relayed {
		if r.link.state == .Dialling {
			nearer(&due, at(r.next_knock, 0))
		}
		// Held back by its own pipe, it can send nothing when these come, and r.used stands still: the pipe draining
		// wakes the host, which then sees to them.
		if zsp.node_link_backlogged(&sp.node, r.via, RELAY_PACKET, flush = false) {
			continue
		}
		nearer(&due, pipe.link_deadline(r.link))
		if r.session != nil && zsp.node_calling(&sp.node, r.session) {
			if pipe.link_pokeable(r.link) {
				nearer(&due, at(r.used, CALL_ALIVE)) // else its own deadline is what comes next: a poke would do nothing
			}
		} else {
			nearer(&due, at(r.used, RELAY_IDLE))
		}
	}
	return
}

// What a relay's pipe holds for a session, not yet sent: that it may drop links' packets rather than queue them.
@(private)
stream_backlog :: proc(data: rawptr, s: ^zsp.Session) -> int {
	h := (^Space)(data).host
	for st in h.streams {
		if st.session == s {
			return len(st.out) - st.sent
		}
	}
	return 0
}

// What a session has to say, into its pipe now, as far as the socket takes it at once (see zsp.Host.flush).
@(private)
stream_push_for :: proc(data: rawptr, s: ^zsp.Session) {
	h := (^Space)(data).host
	for st in h.streams {
		if st.session == s {
			stream_push(st)
			return
		}
	}
}
