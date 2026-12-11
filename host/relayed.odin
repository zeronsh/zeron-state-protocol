package host

import "core:crypto"
import "core:slice"
import "core:time"
import "../pipe"
import "../zsp"

RELAY_PACKET :: 8192
RELAY_KNOCK_EVERY :: 500 * time.Millisecond
RELAY_KNOCKS :: 20
RELAY_IDLE :: 30 * time.Second

@(private)
Relayed :: struct {
	space:      ^Space,
	device:     zsp.Key32,
	mine:       bool,
	link:       ^pipe.Link,
	session:    ^zsp.Session,
	via:        u32,
	knocks:     int,
	next_knock: time.Tick,
	used:       time.Tick,
	began:      u64,
	proven:     bool,
}

@(private)
relayed_reach :: proc(data: rawptr, device: zsp.Key32) -> ^zsp.Session {
	sp := (^Space)(data)
	if !admitted(sp, device) {
		return nil
	}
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
		pipe.link_destroy(r.link)
		free(r.link)
		free(r)
		return nil
	}
	relayed_wire(r)
	r.knocks = RELAY_KNOCKS
	r.next_knock = tick_now()
	r.used = r.next_knock
	append(&sp.relayed, r)
	return r.session
}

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
	l.path_probes = pipe.MAX_PATH_PROBES
	l.data = r
	l.on_stream = proc(l: ^pipe.Link, id: u64, bytes: []byte, event: pipe.Stream_Event) {
		r := (^Relayed)(l.data)
		if r.session != nil {
			link_heard(r.session, l, id, bytes, event)
		}
	}
	r.session = zsp.session_open(&r.space.node, .Calls, r.mine, r.device)
	session_link(r.session, l)
	r.session.datagram = nil
}

@(private)
relayed_input :: proc(data: rawptr, relay: u32, from: zsp.Key32, packet: []byte) {
	sp := (^Space)(data)
	h := sp.host
	if len(packet) == 0 {
		return
	}
	if pipe.Type(packet[0]) == .First {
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
		if began, heard := sp.knocked[from]; heard && l.channel.began <= began {
			pipe.link_destroy(&l)
			return
		}
		sp.knocked[from] = l.channel.began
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
		crypto.zero_explicit(&l, size_of(l))
		relayed_wire(r)
		r.used = tick_now()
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
				ordered_remove(&sp.relayed, i)
				relayed_drop(r)
				return
			}
			r.via = relay
			r.used = tick_now()
			r.knocks = 0
			if !r.proven {
				r.proven = true
				relayed_supersede(sp, r)
			}
		}
		return
	}
}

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

@(private)
relayed_run :: proc(sp: ^Space, now: time.Tick) {
	for i := len(sp.relayed) - 1; i >= 0; i -= 1 {
		r := sp.relayed[i]
		over := r.link.state == .Closed || r.session == nil
		if r.link.state == .Dialling && r.knocks == 0 && time.tick_diff(r.next_knock, now) >= 0 {
			over = true
		}
		calling := r.session != nil && zsp.node_calling(&sp.node, r.session)
		denied := !over && (!admitted(sp, r.device) || r.session.fault == .Denied)
		ended := !over && r.session.closing && len(zsp.session_output(r.session)) == 0 && pipe.link_said(r.link)
		if denied || ended || (!over && !calling && time.tick_diff(r.used, now) >= RELAY_IDLE) {
			pipe.link_close(r.link)
			relayed_flush(r)
			over = true
		}
		if over {
			relayed_drop(r)
			ordered_remove(&sp.relayed, i)
			continue
		}
		if s := zsp.node_session(&sp.node, r.via); s == nil || !s.ready || !slice.contains(s.online[:], r.device) {
			if via, ok := relay_with(sp, r.device); ok {
				r.via = via
				pipe.link_poke(r.link)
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
		if zsp.node_link_backlogged(&r.space.node, r.via, RELAY_PACKET) {
			return
		}
		if r.session != nil {
			link_feed(r.session, r.link)
		}
		packet := pipe.link_output(r.link, buf[:], now)
		if packet == nil {
			return
		}
		zsp.node_post_link(&r.space.node, r.via, r.device, packet)
		r.used = tick_now()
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
		if zsp.node_link_backlogged(&sp.node, r.via, RELAY_PACKET, flush = false) {
			continue
		}
		nearer(&due, pipe.link_deadline(r.link))
		if r.session != nil && zsp.node_calling(&sp.node, r.session) {
			if pipe.link_pokeable(r.link) {
				nearer(&due, at(r.used, CALL_ALIVE))
			}
		} else {
			nearer(&due, at(r.used, RELAY_IDLE))
		}
	}
	return
}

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
