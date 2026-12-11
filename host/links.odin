package host

import "core:crypto"
import "core:encoding/endian"
import "core:fmt"
import "core:net"
import "core:slice"
import "core:sync"
import "core:time"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

KNOCK_EVERY :: 200 * time.Millisecond
KNOCKS :: 25
RETRY_AFTER :: 15 * time.Second
NAT_IDLE :: 25 * time.Second
CALL_ALIVE :: #config(ZSP_CALL_ALIVE, 15_000) * time.Millisecond
STUN_WAIT :: 400 * time.Millisecond
BEACON_PORT :: 9083
ANNOUNCES :: 4
ANNOUNCE_AFTER :: 300 * time.Millisecond
SUSPECT_WAIT :: 3 * time.Second
MAX_CANDIDATES :: 16

@(private)
Udp :: struct {
	open:     bool,
	socket:   net.UDP_Socket,
	v6_at:    [dynamic]pipe.V6_Bound,
	v6:       [dynamic]Udp6,
	local6:   Udp6,
	have_local6: bool,
	v6_stale: bool,
	v6_changed: bool,
	watch:    V6_Watch,
	announces: int,
	announce: time.Tick,
	beacon:   net.UDP_Socket,
	have_beacon: bool,
	listening: ^nbio.Operation,
	beacon_listening: ^nbio.Operation,
	port:     int,
	links:    [dynamic]^Peer,
	ask:      [pipe.STUN_REQUEST]byte,
	asked:    time.Tick,
	asking:   bool,
	outside:  Maybe(pipe.Address),
	no_gso:   bool,
	stun:     net.Endpoint,
	have_stun: bool,
	stun_limit: pipe.Stun_Limit,
}

@(private)
Udp6 :: struct {
	socket: net.UDP_Socket,
	op:     ^nbio.Operation,
}

@(private)
Peer :: struct {
	space:      ^Space,
	device:     zsp.Key32,
	candidates: [dynamic]pipe.Address,
	link:       ^pipe.Link,
	answer:     ^pipe.Link,
	session:    ^zsp.Session,
	knocked:    u64,
	path:       pipe.Path,
	told:       pipe.Address,
	told_many:  bool,
	told_link:  ^pipe.Link,
	far:        bool,
	used:       time.Tick,
	answered:   time.Tick,
	knocks:     int,
	next_knock: time.Tick,
	tried:      time.Tick,
	ever_tried: bool,
	heard:      time.Tick,
	owed:       bool,
	suspect:    time.Tick,
	suspect_at: pipe.Address,
	reknocks:   int,
	next_reknock: time.Tick,
}

@(private)
udp_open :: proc(h: ^Host, port: int) -> bool {
	u := &h.udp
	err: net.Create_Socket_Error
	u.socket, err = nbio.create_udp_socket(.IP4)
	if err != nil {
		report(.Error, "could not make a UDP socket")
		return false
	}
	if berr := net.bind(u.socket, {net.IP4_Any, port}); berr != nil {
		report(.Error, "could not bind a UDP port")
		return false
	}
	net.set_blocking(u.socket, false)
	udp_receive_buffer(u.socket)
	if at, e := net.bound_endpoint(u.socket); e == nil {
		u.port = at.port
	}
	u.listening = udp_listen(h, u.socket)
	if u.local6, u.have_local6 = udp6_open(h, {} if h.relay else {15 = 1}); !h.relay {
		_ = udp_v6(h)
		v6_watch_open(h)
	}
	if !h.relay {
		if u.beacon, err = nbio.create_udp_socket(.IP4); err == nil {
			nbio.set_socket_option(u.beacon, .Reuse_Address, true)
			port_share(u.beacon)
			if berr := net.bind(u.beacon, {net.IP4_Any, BEACON_PORT}); berr != nil {
				report(.Debug, "cannot listen for those nearby: ", fmt.tprint(berr))
				net.close(u.beacon)
				if u.beacon, err = nbio.create_udp_socket(.IP4); err == nil && net.bind(u.beacon, {net.IP4_Any, 0}) != nil {
					net.close(u.beacon)
					err = .Insufficient_Resources
				}
			}
			if err == nil {
				net.set_blocking(u.beacon, false)
				nbio.set_socket_option(u.beacon, .Broadcast, true)
				u.have_beacon = true
				u.beacon_listening = udp_listen(h, u.beacon)
			}
		}
	}
	u.open = true
	if h.stun != "" {
		if ep4, _, rerr := net.resolve(h.stun); rerr == nil && ep4.address != nil {
			u.stun, u.have_stun = ep4, pipe.address_usable(address_from(ep4))
			if !u.have_stun {
				report(.Warning, "the STUN server's address is no one to ask: ", net.endpoint_to_string(ep4, context.temp_allocator))
			}
		}
	}
	return true
}

@(private)
udp_close :: proc(h: ^Host) {
	u := &h.udp
	if !u.open {
		return
	}
	for len(u.links) > 0 {
		p := pop(&u.links)
		peer_drop(p)
		delete(p.candidates)
		free(p)
	}
	delete(u.links)
	pipe.stun_limit_destroy(&u.stun_limit)
	if u.listening != nil {
		nbio.remove(u.listening)
	}
	net.close(u.socket)
	v6_watch_close(h)
	for s in u.v6 {
		udp6_close(s)
	}
	delete(u.v6)
	delete(u.v6_at)
	if u.have_local6 {
		udp6_close(u.local6)
	}
	if u.have_beacon {
		if u.beacon_listening != nil {
			nbio.remove(u.beacon_listening)
		}
		net.close(u.beacon)
	}
}

@(private)
udp_listen :: proc(h: ^Host, socket: net.UDP_Socket) -> ^nbio.Operation {
	return nbio.poll_poly2(socket, .Receive, h, socket, proc(op: ^nbio.Operation, h: ^Host, socket: net.UDP_Socket) {
		again: ^nbio.Operation
		if op.poll.result == .Ready {
			udp_receive(h, socket)
			again = udp_listen(h, socket)
		}
		u := &h.udp
		if u.socket == socket {
			u.listening = again
		}
		if u.have_beacon && u.beacon == socket {
			u.beacon_listening = again
		}
		if u.have_local6 && u.local6.socket == socket {
			u.local6.op = again
		}
		for &s in u.v6 {
			if s.socket == socket {
				s.op = again
			}
		}
	})
}

@(private)
udp6_open :: proc(h: ^Host, ip: [16]byte) -> (s: Udp6, ok: bool) {
	err: net.Create_Socket_Error
	if s.socket, err = nbio.create_udp_socket(.IP6); err != nil {
		return
	}
	nbio.set_socket_option(s.socket, .IPv6_Only, true)
	if net.bind(s.socket, address_to({ip, u16(h.udp.port)})) != nil {
		net.close(s.socket)
		return {}, false
	}
	net.set_blocking(s.socket, false)
	udp_receive_buffer(s.socket)
	s.op = udp_listen(h, s.socket)
	return s, true
}

@(private)
udp6_close :: proc(s: Udp6) {
	if s.op != nil {
		nbio.remove(s.op)
	}
	net.close(s.socket)
}

@(private)
address_from :: proc(ep: net.Endpoint) -> (a: pipe.Address) {
	a.port = u16(ep.port)
	switch ip in ep.address {
	case net.IP4_Address:
		return pipe.address_v4(ip[0], ip[1], ip[2], ip[3], a.port)
	case net.IP6_Address:
		for part, i in ip {
			endian.unchecked_put_u16be(a.ip[i * 2:], u16(part))
		}
	}
	return
}

@(private)
address_to :: proc(a: pipe.Address) -> net.Endpoint {
	if pipe.address_is_v4(a) {
		return {net.IP4_Address{a.ip[12], a.ip[13], a.ip[14], a.ip[15]}, int(a.port)}
	}
	a := a
	ip: net.IP6_Address
	for &part, i in ip {
		part = u16be(endian.unchecked_get_u16be(a.ip[i * 2:]))
	}
	return {ip, int(a.port)}
}

@(private)
udp_send :: proc(h: ^Host, packet: []byte, to: pipe.Address, local: [16]byte = {}) {
	u := &h.udp
	if pipe.address_is_v4(to) {
		net.send_udp(u.socket, packet, address_to(to))
	} else if socket, ok := udp_socket6(h, to, local); ok {
		net.send_udp(socket, packet, address_to(to))
	}
}

@(private, require_results)
udp_socket6 :: proc(h: ^Host, to: pipe.Address, local: [16]byte = {}) -> (net.UDP_Socket, bool) {
	u := &h.udp
	if u.have_local6 && (h.relay || to.ip == {15 = 1}) {
		return u.local6.socket, true
	}
	if to.ip == {15 = 1} {
		return {}, false
	}
	if local != {} {
		for b, i in u.v6_at {
			if b.ip == local {
				return u.v6[i].socket, true
			}
		}
	}
	if i, ok := pipe.v6_source(u.v6_at[:], to.ip); ok {
		return u.v6[i].socket, true
	}
	return {}, false
}

@(private)
udp_local :: proc(h: ^Host, socket: net.UDP_Socket) -> [16]byte {
	u := &h.udp
	if u.have_local6 && u.local6.socket == socket && !h.relay {
		return {15 = 1}
	}
	for s, i in u.v6 {
		if s.socket == socket {
			return u.v6_at[i].ip
		}
	}
	return {}
}

@(private)
udp_v6 :: proc(h: ^Host) -> [][16]byte {
	u := &h.udp
	u.v6_stale = false
	chosen := make([dynamic][16]byte, context.temp_allocator)
	all, cards, ok := v6_addresses()
	if !ok || !u.have_local6 {
		all = nil
	}
	pipe.v6_choose(all, cards, &chosen)
	want := make([dynamic]pipe.V6_Bound, context.temp_allocator)
	pipe.v6_rebind(u.v6_at[:], all, cards, chosen[:], &want)
	#reverse for at, i in u.v6_at {
		keep := false
		for w in want {
			keep ||= w.ip == at.ip
		}
		if !keep {
			udp6_close(u.v6[i])
			ordered_remove(&u.v6, i)
			ordered_remove(&u.v6_at, i)
		}
	}
	at := make([dynamic]pipe.V6_Bound, 0, len(want))
	sockets := make([dynamic]Udp6, 0, len(want))
	for w in want {
		s: Udp6
		found := false
		for b, i in u.v6_at {
			if b.ip == w.ip {
				s, found = u.v6[i], true
			}
		}
		if !found {
			s = udp6_open(h, w.ip) or_continue
		}
		append(&at, w)
		append(&sockets, s)
	}
	delete(u.v6_at)
	delete(u.v6)
	u.v6_at, u.v6 = at, sockets
	told := make([dynamic][16]byte, context.temp_allocator)
	for b in u.v6_at {
		if b.told {
			append(&told, b.ip)
		}
	}
	return told[:]
}


@(private)
udp_input :: proc(h: ^Host, packet: []byte, from: pipe.Address, local: [16]byte = {}) {
	u := &h.udp
	if len(packet) == 0 || !pipe.address_usable(from) {
		return
	}
	if pipe.is_stun(packet) {
		reply: [pipe.STUN_REPLY]byte
		if out := pipe.stun_answer(packet, from, reply[:]); out != nil {
			can := pipe.address_is_v4(from)
			if !can {
				_, can = udp_socket6(h, from, local)
			}
			if can && pipe.stun_allowed(&u.stun_limit, from, now_us()) {
				udp_send(h, out, from, local)
			}
		} else if a, ok := pipe.stun_address(u.ask[:], packet); ok {
			u.outside = a
			u.asking = false
		}
		return
	}
	if id, ok := pipe.packet_receiver(packet); ok {
		for p in u.links {
			for l in ([]^pipe.Link{p.link, p.answer}) {
				if l == nil || l.local != id {
					continue
				}
				session := p.session
				opening := p.session == nil || l != p.link
				if pipe.link_input(l, packet, now_us()) {
					peer_heard(p, l, from, local, len(packet), opening)
				} else if l == p.link && p.session != nil {
					pipe.path_answered(&p.path, l, from)
				}
				if p.session != nil && p.session != session {
					report(.Debug, "linked directly ", net.endpoint_to_string(address_to(from), context.temp_allocator))
				}
				return
			}
		}
		return
	}
	if h.relay {
		return
	}
	#partial switch pipe.Type(packet[0]) {
	case .First:
		peer_answer(h, packet, from, local)
	case BEACON:
		beacon_heard(h, packet, from)
	}
}

@(private)
peer_for :: proc(s: ^Space, device: zsp.Key32) -> ^Peer {
	if !admitted(s, device) {
		return nil
	}
	u := &s.host.udp
	for p in u.links {
		if p.space == s && p.device == device {
			return p
		}
	}
	p := new(Peer)
	p.space, p.device = s, device
	append(&u.links, p)
	return p
}

@(private)
admitted :: proc(s: ^Space, device: zsp.Key32) -> bool {
	m := zsp.roster_member(&s.node.roster, device)
	return m != nil && zsp.member_active(m) && device != s.host.device
}

@(private)
peers_admitted :: proc(s: ^Space) {
	u := &s.host.udp
	#reverse for p, i in u.links {
		if p.space != s || admitted(s, p.device) || p.session != nil {
			continue
		}
		peer_drop(p)
		delete(p.candidates)
		free(p)
		ordered_remove(&u.links, i)
	}
}

@(private)
peer_dials :: proc(p: ^Peer) -> bool {
	mine, theirs := p.space.host.device, p.device
	return string(mine[:]) < string(theirs[:])
}

@(private)
peer_answer :: proc(h: ^Host, packet: []byte, from: pipe.Address, local: [16]byte = {}) {
	for p in h.udp.links {
		if p.answer != nil && pipe.link_answers(p.answer, packet) {
			buf: [pipe.PACKET]byte
			udp_send(h, pipe.link_hello(p.answer, buf[:], now_us()), from, local)
			return
		}
	}
	for s in h.spaces {
		l: pipe.Link
		if !pipe.link_answer(&l, h.secret, s.node.space, packet) {
			continue
		}
		p := peer_for(s, l.channel.peer)
		if p == nil || l.channel.began <= p.knocked {
			pipe.link_destroy(&l)
			return
		}
		p.knocked = l.channel.began
		if p.answer == nil {
			p.answer = new(pipe.Link)
		} else {
			pipe.link_destroy(p.answer)
		}
		p.answer^ = l
		crypto.zero_explicit(&l, size_of(l))
		peer_wire(p, p.answer)
		if p.told_link == p.answer {
			peer_untold(p)
		}
		buf: [pipe.PACKET]byte
		udp_send(h, pipe.link_hello(p.answer, buf[:], now_us()), from, local)
		return
	}
}

@(private)
peer_hello :: proc(h: ^Host, p: ^Peer, l: ^pipe.Link, to: pipe.Address, local: [16]byte = {}) {
	buf: [pipe.PACKET]byte
	udp_send(h, pipe.link_hello(l, buf[:], now_us()), to, local)
	peer_told(p, l, to)
}

@(private)
peer_told :: proc(p: ^Peer, l: ^pipe.Link, to: pipe.Address) {
	if p.told_link != l {
		peer_untold(p)
		p.told_link = l
	}
	if p.told == {} {
		p.told = to
	} else if p.told != to {
		p.told_many = true
	}
}

@(private)
peer_untold :: proc(p: ^Peer) {
	p.told, p.told_many, p.told_link = {}, false, nil
}

@(private)
peer_heard :: proc(p: ^Peer, l: ^pipe.Link, from: pipe.Address, local: [16]byte, size: int, opening: bool) {
	if opening {
		pipe.path_open(&p.path, l, from, local, l == p.told_link && !p.told_many && p.told != {} && from == p.told, size)
	} else {
		pipe.path_heard(&p.path, l, from, local, size)
	}
	pipe.path_answered(&p.path, l, from)
	p.far = !address_near(p.space.host, p.path.address)
	p.used = tick_now()
	p.answered = p.used
	if l.state == .Closed {
		if l == p.link {
			peer_drop(p)
		}
		return
	}
	peer_opened(p, l)
}

@(private)
peer_opened :: proc(p: ^Peer, l: ^pipe.Link) {
	if l.state != .Open || (p.session != nil && l != p.answer) || !admitted(p.space, p.device) {
		return
	}
	if l == p.answer {
		if p.session != nil {
			session := p.session
			p.session = nil
			session_end(session)
		}
		if p.link != nil {
			pipe.link_destroy(p.link)
			free(p.link)
		}
		p.link, p.answer = p.answer, nil
	}
	p.knocks, p.reknocks, p.suspect = 0, 0, {}
	p.session = zsp.session_open(&p.space.node, .Peer, peer_dials(p), p.device)
	session_link(p.session, p.link)
}

@(private)
session_link :: proc(session: ^zsp.Session, l: ^pipe.Link) {
	session.datagram_data = l
	session.datagram = proc(data: rawptr, frame: []byte) -> bool {
		return pipe.link_datagram((^pipe.Link)(data), frame)
	}
	session.lane_data = l
	session.lane_open = proc(data: rawptr, urgency: u8, after: u64) -> (id: u64, ok: bool) {
		return pipe.link_open((^pipe.Link)(data), urgency, after)
	}
}

@(private)
link_heard :: proc(session: ^zsp.Session, l: ^pipe.Link, id: u64, bytes: []byte, event: pipe.Stream_Event) {
	if id == 0 {
		if event == .Data {
			session.node.now = now_ms()
			zsp.session_input(session, bytes)
		}
		return
	}
	switch event {
	case .Data:
		zsp.session_lane_input(session, id, pipe.link_urgency(l, id), bytes)
	case .Fin:
		zsp.session_lane_heard(session, id, false)
	case .Reset:
		zsp.session_lane_heard(session, id, true)
	case .Stopped:
		zsp.session_lane_stopped(session, id)
	}
}

@(private)
link_feed :: proc(session: ^zsp.Session, l: ^pipe.Link) {
	if room := pipe.link_room(l, 0); room > 0 {
		out := zsp.session_output(session)
		if n := min(len(out), room); n > 0 {
			pipe.link_write(l, 0, out[:n])
			zsp.session_sent(session, n)
		}
	}
	lanes := zsp.session_lanes(session)
	for i := 0; i < len(lanes); i += 1 {
		lane := lanes[i]
		if !pipe.link_has(l, lane.id) {
			lane.heard = true
			zsp.session_lane_closed(session, lane)
			lanes = zsp.session_lanes(session)
			i -= 1
			continue
		}
		out := zsp.session_lane_output(session, lane)
		if len(out) > 0 {
			pipe.link_after(l, lane.id, lane.after)
			if n := min(len(out), pipe.link_room(l, lane.id)); n > 0 {
				pipe.link_write(l, lane.id, out[:n])
				zsp.session_lane_sent(session, lane, n)
			}
		}
		if zsp.session_lane_done(session, lane) {
			pipe.link_after(l, lane.id, lane.after)
			pipe.link_finish(l, lane.id)
			zsp.session_lane_closed(session, lane)
			lanes = zsp.session_lanes(session)
			i -= 1
		}
	}
}

@(private)
peer_wire :: proc(p: ^Peer, l: ^pipe.Link) {
	l.data = p
	l.on_stream = proc(l: ^pipe.Link, id: u64, bytes: []byte, event: pipe.Stream_Event) {
		p := (^Peer)(l.data)
		peer_opened(p, l)
		if l == p.link && p.session != nil {
			link_heard(p.session, l, id, bytes, event)
		}
	}
	l.on_datagram = proc(l: ^pipe.Link, bytes: []byte) {
		p := (^Peer)(l.data)
		if l == p.link && p.session != nil {
			zsp.session_datagram(p.session, bytes)
		}
	}
}

@(private)
peer_drop :: proc(p: ^Peer) {
	if p.session != nil {
		session := p.session
		p.session = nil
		session_end(session)
	}
	for l in ([]^pipe.Link{p.link, p.answer}) {
		if l != nil {
			pipe.link_destroy(l)
			free(l)
		}
	}
	p.link, p.answer = nil, nil
	p.suspect, p.reknocks = {}, 0
	p.path = {}
	peer_untold(p)
}

@(private)
address_near :: proc(h: ^Host, a: pipe.Address) -> bool {
	if !pipe.address_is_v4(a) {
		return a.ip[0] == 0xfe || (a.ip[0] & 0xfe) == 0xfc || a.ip == {15 = 1}
	}
	b := [4]byte{a.ip[12], a.ip[13], a.ip[14], a.ip[15]}
	return b[0] == 10 || b[0] == 127 || (b[0] == 172 && b[1] & 0xf0 == 16) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
}

@(private)
links_greet :: proc(s: ^Space, online: []zsp.Key32) {
	if !s.host.udp.open {
		return
	}
	for p in s.host.udp.links {
		if p.space == s && p.session != nil && !slice.contains(online, p.device) {
			pipe.link_poke(p.link)
		}
	}
	for device in online {
		if p := peer_for(s, device); p != nil && p.session == nil {
			peer_offer(p)
		}
	}
}

@(private)
peer_offer :: proc(p: ^Peer) {
	h := p.space.host
	u := &h.udp
	if p.ever_tried && tick_since(p.tried) < RETRY_AFTER {
		return
	}
	p.ever_tried = true
	p.tried = tick_now()
	p.owed = true
	u.v6_stale = true
	if u.have_stun && !u.asking {
		u.ask = pipe.stun_request()
		u.asking = true
		u.asked = p.tried
		net.send_udp(u.socket, u.ask[:], u.stun)
	}
}

@(private)
peer_send_candidates :: proc(p: ^Peer) {
	p.owed = false
	zsp.node_signal(&p.space.node, p.device, candidates(p.space.host))
}

@(private)
candidates :: proc(h: ^Host) -> []byte {
	u := &h.udp
	w := make([dynamic]byte, context.temp_allocator)
	put :: proc(w: ^[dynamic]byte, a: pipe.Address) {
		a := a
		if len(w) >= MAX_CANDIDATES * 18 || !pipe.address_usable(a) {
			return
		}
		append(w, ..a.ip[:])
		append(w, byte(a.port >> 8), byte(a.port))
	}
	if a, ok := u.outside.?; ok && pipe.address_is_v4(a) {
		put(&w, a)
	}
	for i in interfaces() {
		a := address_from({i.address, u.port})
		if pipe.address_is_v4(a) && a.ip[12] != 127 {
			put(&w, a)
		}
	}
	for ip in udp_v6(h) {
		put(&w, {ip, u16(u.port)})
	}
	return w[:]
}

@(private)
links_signalled :: proc(data: rawptr, from: zsp.Key32, blob: []byte) {
	s := (^Space)(data)
	if !s.host.udp.open {
		return
	}
	p := peer_for(s, from)
	if p == nil || p.session != nil {
		return
	}
	clear(&p.candidates)
	for at := 0; at + 18 <= len(blob) && len(p.candidates) < MAX_CANDIDATES; at += 18 {
		a: pipe.Address
		copy(a.ip[:], blob[at:])
		a.port = u16(blob[at + 16]) << 8 | u16(blob[at + 17])
		if pipe.address_usable(a) {
			append(&p.candidates, a)
		}
	}
	peer_offer(p)
	peer_knock(p)
}

@(private)
peer_knock :: proc(p: ^Peer) {
	p.space.host.udp.v6_stale = true
	if peer_dials(p) && p.link == nil {
		p.link = new(pipe.Link)
		if !pipe.link_dial(p.link, p.space.host.secret, p.device, p.space.node.space, zsp.node_stamp(&p.space.node).time) {
			pipe.link_destroy(p.link)
			free(p.link)
			p.link = nil
			return
		}
		peer_wire(p, p.link)
		peer_untold(p)
	}
	p.knocks = KNOCKS
	p.next_knock = tick_now()
}

BEACON :: pipe.Type(0x44)
BEACON_SIZE :: 1 + 8 + 32 + 2 + 16

@(private)
beacon_send :: proc(s: ^Space, to: Maybe(pipe.Address) = nil) {
	u := &s.host.udp
	packet := zsp.beacon_seal(&s.node, u.port)
	if len(packet) == 0 {
		return
	}
	if a, ok := to.?; ok {
		udp_send(s.host, packet, a)
		return
	}
	if !u.have_beacon {
		return
	}
	say :: proc(u: ^Udp, packet: []byte, at: net.IP4_Address) {
		_, err := net.send_udp(u.beacon, packet, {at, BEACON_PORT})
		if err != nil {
			report(.Debug, "cannot announce to ", net.address_to_string(at, context.temp_allocator), ": ", fmt.tprint(err))
		}
	}
	say(u, packet, {255, 255, 255, 255})
	for i in interfaces() {
		if all, ok := i.broadcast.?; ok {
			say(u, packet, all)
		}
	}
}

@(private)
beacon_heard :: proc(h: ^Host, packet: []byte, from: pipe.Address) {
	for s in h.spaces {
		device, port, ok := zsp.beacon_open(&s.node, packet)
		if !ok || device == h.device {
			continue
		}
		p := peer_for(s, device)
		report(.Debug, "a beacon from ", net.endpoint_to_string(address_to(from), context.temp_allocator))
		if p == nil {
			return
		}
		at := from
		at.port = u16(port)
		if !pipe.address_usable(at) {
			return
		}
		if p.session != nil {
			peer_suspect(p, at)
			return
		}
		if p.knocks > 0 {
			new := !slice.contains(p.candidates[:], at)
			if new && len(p.candidates) < MAX_CANDIDATES {
				append(&p.candidates, at)
			}
			if !peer_dials(p) && (new || tick_since(p.heard) >= ANNOUNCE_AFTER / 2) {
				p.heard = tick_now()
				beacon_send(s, at)
			}
			return
		}
		p.heard = tick_now()
		clear(&p.candidates)
		append(&p.candidates, at)
		if !peer_dials(p) {
			beacon_send(s, at)
		}
		peer_knock(p)
		return
	}
}

@(private)
peer_suspect :: proc(p: ^Peer, at: pipe.Address) {
	if p.suspect != {} || p.link == nil {
		return
	}
	p.suspect, p.suspect_at = tick_now(), at
	pipe.link_poke(p.link)
}

@(private)
peer_silent :: proc(p: ^Peer) {
	report(.Debug, "a link that answered nothing, sought anew at ", net.endpoint_to_string(address_to(p.suspect_at), context.temp_allocator))
	if !peer_dials(p) {
		beacon_send(p.space, p.suspect_at)
		return
	}
	if p.answer == nil {
		l := new(pipe.Link)
		if !pipe.link_dial(l, p.space.host.secret, p.device, p.space.node.space, zsp.node_stamp(&p.space.node).time) {
			pipe.link_destroy(l)
			free(l)
			return
		}
		p.answer = l
		peer_wire(p, l)
		peer_untold(p)
	}
	p.reknocks = KNOCKS
	p.next_reknock = tick_now()
}

links_announce :: proc(h: ^Host) {
	if h.udp.open && !h.relay {
		h.udp.announces = ANNOUNCES
		h.udp.announce = tick_now()
		h.udp.v6_stale = true
	}
}

@(private)
announce_run :: proc(h: ^Host, now: time.Tick) {
	u := &h.udp
	if u.announces == 0 || time.tick_diff(u.announce, now) < 0 {
		return
	}
	for s in h.spaces {
		beacon_send(s)
	}
	u.announces -= 1
	u.announce = time.tick_add(now, ANNOUNCE_AFTER << uint(2 * (ANNOUNCES - 1 - u.announces)))
}

@(private)
links_run :: proc(h: ^Host) {
	u := &h.udp
	if !u.open {
		return
	}
	if sync.atomic_exchange(&u.v6_changed, false) {
		u.v6_stale = true
	}
	if u.v6_stale && !h.relay {
		_ = udp_v6(h)
	}
	now := tick_now()
	announce_run(h, now)
	if u.asking && time.tick_diff(u.asked, now) > STUN_WAIT {
		u.asking = false
	}
	for s in h.spaces {
		if s.node.roster.serial != s.admitted {
			s.admitted = s.node.roster.serial
			peers_admitted(s)
		}
		if s.node.events.next != s.seen {
			s.seen = s.node.events.next
			for session in s.node.sessions {
				if session.ready && session.peer_relay {
					links_greet(s, session.online[:])
				}
			}
		}
	}
	for p in u.links {
		if p.owed && !u.asking {
			peer_send_candidates(p)
		}
		if p.link != nil && p.link.state == .Closed {
			report(.Debug, "no longer linked to ", net.endpoint_to_string(address_to(p.path.address), context.temp_allocator))
			peer_drop(p)
		}
		if p.session != nil {
			if p.suspect != {} {
				if time.tick_diff(p.suspect, p.answered) >= 0 {
					p.suspect = {}
				} else if time.tick_diff(p.suspect, now) >= SUSPECT_WAIT {
					p.suspect = {}
					peer_silent(p)
				}
			}
			if p.reknocks > 0 && time.tick_diff(p.next_reknock, now) >= 0 {
				p.reknocks -= 1
				p.next_reknock = time.tick_add(now, KNOCK_EVERY)
				if p.answer != nil && p.answer.state != .Open {
					peer_hello(h, p, p.answer, p.suspect_at)
					if p.reknocks == 0 {
						pipe.link_destroy(p.answer)
						free(p.answer)
						p.answer = nil
					}
				} else {
					p.reknocks = 0
				}
			}
			if p.session.closing && len(zsp.session_output(p.session)) == 0 && pipe.link_said(p.link) {
				pipe.link_close(p.link)
			}
			if time.tick_diff(p.used, now) >= CALL_ALIVE && zsp.node_calling(&p.space.node, p.session) {
				pipe.link_poke(p.link)
			} else if p.far && time.tick_diff(p.used, now) > NAT_IDLE {
				pipe.link_close(p.link)
			}
		} else if p.knocks > 0 && time.tick_diff(p.next_knock, now) >= 0 {
			p.knocks -= 1
			p.next_knock = time.tick_add(now, KNOCK_EVERY)
			buf: [pipe.PACKET]byte
			packet := []byte{byte(pipe.Type.Punch)}
			if p.link != nil {
				packet = pipe.link_hello(p.link, buf[:], now_us())
			}
			for a in p.candidates {
				udp_send(h, packet, a)
				if p.link != nil {
					peer_told(p, p.link, a)
				}
			}
			if p.knocks == 0 {
				peer_drop(p)
			}
		}
	}
}

@(private)
links_flush :: proc(h: ^Host) {
	u := &h.udp
	if !u.open {
		return
	}
	now := now_us()
	b: Batch
	for p in u.links {
		if p.session == nil || p.link == nil {
			continue
		}
		if check := pipe.path_check(&p.path, p.link, b.packets[b.n][:], now); check != nil {
			b.sizes[b.n] = len(check)
			b.n += 1
		}
		for {
			link_feed(p.session, p.link)
			packet := pipe.link_output(p.link, b.packets[b.n][:], now)
			if packet == nil {
				break
			}
			if !pipe.path_send(&p.path, len(packet)) {
				continue
			}
			b.sizes[b.n] = len(packet)
			b.n += 1
			p.used = tick_now()
			if b.n == UDP_BATCH {
				udp_send_batch(h, &b, p.path.address, p.path.via)
			}
		}
		udp_send_batch(h, &b, p.path.address, p.path.via)
		if p.link.state == .Closed {
			peer_drop(p)
		}
	}
}

@(private)
links_deadline :: proc(h: ^Host) -> (due: pipe.Time) {
	u := &h.udp
	if !u.open {
		return
	}
	nearer :: proc(due: ^pipe.Time, t: pipe.Time) {
		if t != 0 && (due^ == 0 || t < due^) {
			due^ = t
		}
	}
	at :: proc(t: time.Tick, d: time.Duration) -> pipe.Time {
		return pipe.Time(time.tick_add(t, d)._nsec / 1000)
	}
	if u.asking {
		nearer(&due, at(u.asked, STUN_WAIT + time.Millisecond))
	}
	if u.announces > 0 {
		nearer(&due, at(u.announce, time.Millisecond))
	}
	for p in u.links {
		if p.session != nil {
			nearer(&due, pipe.link_deadline(p.link))
			nearer(&due, pipe.path_deadline(&p.path, p.link))
			if zsp.node_calling(&p.space.node, p.session) && pipe.link_pokeable(p.link) {
				nearer(&due, at(p.used, CALL_ALIVE))
			}
			if p.far {
				nearer(&due, at(p.used, NAT_IDLE + time.Millisecond))
			}
			if p.suspect != {} {
				nearer(&due, at(p.suspect, SUSPECT_WAIT))
			}
			if p.reknocks > 0 {
				nearer(&due, at(p.next_reknock, 0))
			}
		} else if p.knocks > 0 {
			nearer(&due, at(p.next_knock, 0))
		}
	}
	return
}

UDP_BATCH :: 32

@(private)
Batch :: struct {
	packets: [UDP_BATCH][pipe.PACKET_MAX]byte,
	sizes:   [UDP_BATCH]int,
	n:       int,
}

UDP_RECEIVE_BUFFER :: 2 << 20

@(private)
udp_receive_buffer :: proc(socket: net.UDP_Socket) {
	forced, _ := nbio.set_socket_option(socket, .Receive_Buffer_Size_Forced, UDP_RECEIVE_BUFFER)
	if forced != nil {
		if err, code := nbio.set_socket_option(socket, .Receive_Buffer_Size, UDP_RECEIVE_BUFFER); err != nil {
			report(.Debug, "the UDP receive buffer could not be set: ", fmt.tprint(err, code))
		}
	}
	if got, err, _ := nbio.socket_option(socket, .Receive_Buffer_Size); err == nil {
		report(.Debug, "the UDP receive buffer, asked for ", fmt.tprint(UDP_RECEIVE_BUFFER), ", is ", fmt.tprint(got))
	}
}
