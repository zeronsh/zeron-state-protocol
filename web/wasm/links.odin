package web

import "core:slice"
import "core:time"
import "../../pipe"
import "../../zsp"

foreign import host "host"

@(default_calling_convention = "contextless")
foreign host {
	udp_send :: proc(ip: [^]byte, port: u32, ptr: [^]byte, len: int, from: [^]byte) ---
	udp_bind6 :: proc(ptr: [^]byte, n: int) -> bool ---
	udp_announce :: proc(ip: [^]byte, port: u32, ptr: [^]byte, len: int) ---
	udp_interfaces :: proc(into: [^]byte, most: int) -> int ---
}

KNOCK_EVERY :: 200 * time.Millisecond
KNOCKS :: 25
RETRY_AFTER :: 15 * time.Second
NAT_IDLE :: 25 * time.Second
CALL_ALIVE :: #config(ZSP_CALL_ALIVE, 15_000) * time.Millisecond
STUN_WAIT :: 400 * time.Millisecond
BEACON_PORT :: 9083
ANNOUNCES :: 4
ANNOUNCE_AFTER :: 300 * time.Millisecond
MAX_CANDIDATES :: 16
BEACON :: pipe.Type(0x44)
SUSPECT_WAIT :: 3 * time.Second

@(private)
Udp :: struct {
	open:      bool,
	port:      int,
	announces: int,
	announce:  time.Tick,
	links:     [dynamic]^Peer,
	ask:       [pipe.STUN_REQUEST]byte,
	asked:     time.Tick,
	asking:    bool,
	outside:   Maybe(pipe.Address),
	stun:      Maybe(pipe.Address),
	stun_limit: pipe.Stun_Limit,
	v6_at:     [dynamic]pipe.V6_Bound,
	v6_bound:  bool,
	v6_stale:  bool,
	seen:      u64,
	admitted:  u64,
}

@(private)
Peer :: struct {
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

udp: Udp

@(private)
now_us :: proc() -> pipe.Time {
	return pipe.Time(time.tick_now()._nsec / 1000)
}

@(private)
send_to :: proc(packet: []byte, to: pipe.Address, local: [16]byte = {}) {
	to := to
	from: [^]byte
	if !pipe.address_is_v4(to) && to.ip != {15 = 1} {
		i, ok := source6(to, local)
		if !ok {
			return
		}
		from = &udp.v6_at[i].ip[0]
	}
	udp_send(&to.ip[0], u32(to.port), raw_data(packet), len(packet), from)
}

@(private)
source6 :: proc(to: pipe.Address, local: [16]byte) -> (int, bool) {
	if !udp.v6_bound {
		return -1, false
	}
	if local != {} {
		for b, i in udp.v6_at {
			if b.ip == local {
				return i, true
			}
		}
	}
	return pipe.v6_source(udp.v6_at[:], to.ip)
}

@(export)
links_open :: proc "c" (port: int, size: int) {
	context = ctx()
	udp.open = true
	udp.port = port
	if size >= 18 && size <= len(message) {
		a: pipe.Address
		copy(a.ip[:], message[:16])
		a.port = u16(message[16]) << 8 | u16(message[17])
		if pipe.address_usable(a) {
			udp.stun = a
		}
	}
	_ = v6_rebind()
	node.host.signal = links_signalled
	node.host.presence = proc(_: rawptr, online: []zsp.Key32) {
		links_greet(online)
	}
	links_announce()
}

@(export)
links_announce :: proc "c" () {
	if udp.open {
		udp.announces = ANNOUNCES
		udp.announce = time.tick_now()
		udp.v6_stale = true
	}
}

@(export)
packet :: proc "c" (size: int) {
	context = ctx()
	defer free_all(context.temp_allocator)
	b, ok := given(size, 35)
	if !udp.open || !started || !ok || failed {
		return
	}
	node.now = u64(now())
	from: pipe.Address
	copy(from.ip[:], b[:16])
	from.port = u16(b[16]) << 8 | u16(b[17])
	local: [16]byte
	copy(local[:], b[18:34])
	udp_input(slice.clone(b[34:], context.temp_allocator), from, local)
	zsp.store_flush(&node.store)
	if zsp.store_wants_checkpoint(&node.store) {
		sync()
	}
}

@(private)
udp_input :: proc(packet: []byte, from: pipe.Address, local: [16]byte = {}) {
	if !pipe.address_usable(from) {
		return
	}
	if pipe.is_stun(packet) {
		reply: [pipe.STUN_REPLY]byte
		if out := pipe.stun_answer(packet, from, reply[:]); out != nil {
			can := pipe.address_is_v4(from) || from.ip == {15 = 1}
			if !can {
				_, can = source6(from, local)
			}
			if can && pipe.stun_allowed(&udp.stun_limit, from, now_us()) {
				send_to(out, from, local)
			}
		} else if a, ok := pipe.stun_address(udp.ask[:], packet); ok {
			udp.outside = a
			udp.asking = false
		}
		return
	}
	if id, ok := pipe.packet_receiver(packet); ok {
		for p in udp.links {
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
					report(.Debug, "linked directly")
				}
				return
			}
		}
		return
	}
	#partial switch pipe.Type(packet[0]) {
	case .First:
		peer_answer(packet, from, local)
	case BEACON:
		beacon_heard(packet, from)
	}
}

@(private)
peer_for :: proc(device: zsp.Key32) -> ^Peer {
	if !admitted(device) {
		return nil
	}
	for p in udp.links {
		if p.device == device {
			return p
		}
	}
	p := new(Peer)
	p.device = device
	append(&udp.links, p)
	return p
}

@(private)
admitted :: proc(device: zsp.Key32) -> bool {
	m := zsp.roster_member(&node.roster, device)
	return m != nil && zsp.member_active(m) && device != keys.device
}

@(private)
peers_admitted :: proc() {
	#reverse for p, i in udp.links {
		if admitted(p.device) || p.session != nil {
			continue
		}
		peer_drop(p)
		delete(p.candidates)
		free(p)
		ordered_remove(&udp.links, i)
	}
}

@(private)
peer_dials :: proc(p: ^Peer) -> bool {
	return string(keys.device[:]) < string(p.device[:])
}

@(private)
peer_answer :: proc(packet: []byte, from: pipe.Address, local: [16]byte) {
	for p in udp.links {
		if p.answer != nil && pipe.link_answers(p.answer, packet) {
			buf: [pipe.PACKET]byte
			send_to(pipe.link_hello(p.answer, buf[:], now_us()), from, local)
			return
		}
	}
	l: pipe.Link
	if !pipe.link_answer(&l, keys.secret, node.space, packet) {
		return
	}
	p := peer_for(l.channel.peer)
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
	peer_wire(p, p.answer)
	if p.told_link == p.answer {
		peer_untold(p)
	}
	buf: [pipe.PACKET]byte
	send_to(pipe.link_hello(p.answer, buf[:], now_us()), from, local)
}

@(private)
peer_hello :: proc(p: ^Peer, l: ^pipe.Link, to: pipe.Address, local: [16]byte = {}) {
	buf: [pipe.PACKET]byte
	send_to(pipe.link_hello(l, buf[:], now_us()), to, local)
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
	p.far = !address_near(p.path.address)
	p.used = time.tick_now()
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
	if l.state != .Open || (p.session != nil && l != p.answer) || !admitted(p.device) {
		return
	}
	if l == p.answer {
		if p.session != nil {
			session := p.session
			p.session = nil
			session_ending(session)
			zsp.session_close(session)
		}
		if p.link != nil {
			pipe.link_destroy(p.link)
			free(p.link)
		}
		p.link, p.answer = p.answer, nil
	}
	p.knocks, p.reknocks, p.suspect = 0, 0, {}
	p.session = zsp.session_open(&node, .Peer, peer_dials(p), p.device)
	session_link(p.session, p.link)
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
		session_ending(session)
		zsp.session_close(session)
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
address_near :: proc(a: pipe.Address) -> bool {
	if !pipe.address_is_v4(a) {
		return a.ip[0] == 0xfe || (a.ip[0] & 0xfe) == 0xfc || a.ip == {15 = 1}
	}
	b := [4]byte{a.ip[12], a.ip[13], a.ip[14], a.ip[15]}
	return b[0] == 10 || b[0] == 127 || (b[0] == 172 && b[1] & 0xf0 == 16) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
}

@(private)
Interface :: struct {
	address:   pipe.Address,
	broadcast: Maybe(pipe.Address),
	flags:     pipe.V6_Flags,
}

@(private)
interfaces :: proc() -> []Interface {
	most := 64
	raw := make([]byte, 24 * most, context.temp_allocator)
	n := udp_interfaces(raw_data(raw), most)
	if n > most {
		most = n
		raw = make([]byte, 24 * most, context.temp_allocator)
		n = min(udp_interfaces(raw_data(raw), most), most)
	}
	out := make([]Interface, n, context.temp_allocator)
	for &i, k in out {
		e := raw[k * 24:]
		copy(i.address.ip[:], e[:16])
		i.address.port = u16(udp.port)
		if e[16] | e[17] | e[18] | e[19] != 0 {
			i.broadcast = pipe.address_v4(e[16], e[17], e[18], e[19], BEACON_PORT)
		}
		i.flags = transmute(pipe.V6_Flags)(e[20] & 31)
	}
	return out
}

@(private)
v6_rebind :: proc() -> [][16]byte {
	udp.v6_stale = false
	all := make([dynamic]pipe.V6_Address, context.temp_allocator)
	for i in interfaces() {
		if !pipe.address_is_v4(i.address) {
			append(&all, pipe.V6_Address{i.address.ip, i.flags})
		}
	}
	chosen := make([dynamic][16]byte, context.temp_allocator)
	pipe.v6_choose(all[:], nil, &chosen)
	want := make([dynamic]pipe.V6_Bound, context.temp_allocator)
	pipe.v6_rebind(udp.v6_at[:], all[:], nil, chosen[:], &want)
	clear(&udp.v6_at)
	append(&udp.v6_at, ..want[:])
	ips := make([][16]byte, len(want), context.temp_allocator)
	for w, i in want {
		ips[i] = w.ip
	}
	udp.v6_bound = udp_bind6(([^]byte)(raw_data(ips)), len(ips))
	told := make([dynamic][16]byte, context.temp_allocator)
	for b in udp.v6_at {
		if b.told && udp.v6_bound {
			append(&told, b.ip)
		}
	}
	return told[:]
}

@(private)
links_greet :: proc(online: []zsp.Key32) {
	if !udp.open {
		return
	}
	for p in udp.links {
		if p.session != nil && !slice.contains(online, p.device) {
			pipe.link_poke(p.link)
		}
	}
	for device in online {
		if p := peer_for(device); p != nil && p.session == nil {
			peer_offer(p)
		}
	}
}

@(private)
peer_offer :: proc(p: ^Peer) {
	if p.ever_tried && time.tick_since(p.tried) < RETRY_AFTER {
		return
	}
	p.ever_tried = true
	p.tried = time.tick_now()
	p.owed = true
	udp.v6_stale = true
	if stun, ok := udp.stun.?; ok && !udp.asking {
		udp.ask = pipe.stun_request()
		udp.asking = true
		udp.asked = p.tried
		send_to(udp.ask[:], stun)
	}
}

@(private)
peer_send_candidates :: proc(p: ^Peer) {
	p.owed = false
	w := make([dynamic]byte, context.temp_allocator)
	put :: proc(w: ^[dynamic]byte, a: pipe.Address) {
		a := a
		if len(w) >= MAX_CANDIDATES * 18 || !pipe.address_usable(a) {
			return
		}
		append(w, ..a.ip[:])
		append(w, byte(a.port >> 8), byte(a.port))
	}
	if a, ok := udp.outside.?; ok && pipe.address_is_v4(a) {
		put(&w, a)
	}
	for i in interfaces() {
		a := i.address
		if pipe.address_is_v4(a) && a.ip[12] != 127 {
			put(&w, a)
		}
	}
	for ip in v6_rebind() {
		put(&w, {ip, u16(udp.port)})
	}
	zsp.node_signal(&node, p.device, w[:])
}

@(private)
links_signalled :: proc(_: rawptr, from: zsp.Key32, blob: []byte) {
	if !udp.open {
		return
	}
	p := peer_for(from)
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
	udp.v6_stale = true
	if peer_dials(p) && p.link == nil {
		p.link = new(pipe.Link)
		if !pipe.link_dial(p.link, keys.secret, p.device, node.space, zsp.node_stamp(&node).time) {
			free(p.link)
			p.link = nil
			return
		}
		peer_wire(p, p.link)
		peer_untold(p)
	}
	p.knocks = KNOCKS
	p.next_knock = time.tick_now()
}

@(private)
beacon_send :: proc(to: Maybe(pipe.Address) = nil) {
	packet := zsp.beacon_seal(&node, udp.port)
	if len(packet) == 0 {
		return
	}
	if a, ok := to.?; ok {
		send_to(packet, a)
		return
	}
	say :: proc(packet: []byte, to: pipe.Address) {
		to := to
		udp_announce(&to.ip[0], u32(to.port), raw_data(packet), len(packet))
	}
	say(packet, pipe.address_v4(255, 255, 255, 255, BEACON_PORT))
	for i in interfaces() {
		if all, ok := i.broadcast.?; ok {
			say(packet, all)
		}
	}
}

@(private)
beacon_heard :: proc(packet: []byte, from: pipe.Address) {
	device, port, ok := zsp.beacon_open(&node, packet)
	if !ok || device == keys.device {
		return
	}
	p := peer_for(device)
	report(.Debug, "a beacon")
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
		if !peer_dials(p) && (new || time.tick_since(p.heard) >= ANNOUNCE_AFTER / 2) {
			p.heard = time.tick_now()
			beacon_send(at)
		}
		return
	}
	p.heard = time.tick_now()
	clear(&p.candidates)
	append(&p.candidates, at)
	if !peer_dials(p) {
		beacon_send(at)
	}
	peer_knock(p)
}

@(private)
peer_suspect :: proc(p: ^Peer, at: pipe.Address) {
	if p.suspect != {} || p.link == nil {
		return
	}
	p.suspect, p.suspect_at = time.tick_now(), at
	pipe.link_poke(p.link)
}

@(private)
peer_silent :: proc(p: ^Peer) {
	report(.Debug, "a link that answered nothing, sought anew")
	if !peer_dials(p) {
		beacon_send(p.suspect_at)
		return
	}
	if p.answer == nil {
		l := new(pipe.Link)
		if !pipe.link_dial(l, keys.secret, p.device, node.space, zsp.node_stamp(&node).time) {
			free(l)
			return
		}
		p.answer = l
		peer_wire(p, l)
		peer_untold(p)
	}
	p.reknocks = KNOCKS
	p.next_reknock = time.tick_now()
}

@(private)
announce_run :: proc(now: time.Tick) {
	if udp.announces == 0 || time.tick_diff(udp.announce, now) < 0 {
		return
	}
	beacon_send()
	udp.announces -= 1
	udp.announce = time.tick_add(now, ANNOUNCE_AFTER << uint(2 * (ANNOUNCES - 1 - udp.announces)))
}

@(private)
links_run :: proc() {
	if !udp.open || !started {
		return
	}
	if udp.v6_stale {
		_ = v6_rebind()
	}
	now := time.tick_now()
	announce_run(now)
	if udp.asking && time.tick_diff(udp.asked, now) > STUN_WAIT {
		udp.asking = false
	}
	if node.roster.serial != udp.admitted {
		udp.admitted = node.roster.serial
		peers_admitted()
	}
	if node.events.next != udp.seen {
		udp.seen = node.events.next
		for session in node.sessions {
			if session.ready && session.peer_relay {
				links_greet(session.online[:])
			}
		}
	}
	for p in udp.links {
		if p.owed && !udp.asking {
			peer_send_candidates(p)
		}
		if p.link != nil && p.link.state == .Closed {
			report(.Debug, "no longer linked")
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
					peer_hello(p, p.answer, p.suspect_at)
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
			if time.tick_diff(p.used, now) >= CALL_ALIVE && zsp.node_calling(&node, p.session) {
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
				send_to(packet, a)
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
links_flush :: proc() {
	if !udp.open {
		return
	}
	now := now_us()
	buf: [pipe.PACKET_MAX]byte
	for p in udp.links {
		if p.session == nil || p.link == nil {
			continue
		}
		if check := pipe.path_check(&p.path, p.link, buf[:], now); check != nil {
			send_to(check, p.path.address, p.path.via)
		}
		for {
			link_feed(p.session, p.link)
			packet := pipe.link_output(p.link, buf[:], now)
			if packet == nil {
				break
			}
			if !pipe.path_send(&p.path, len(packet)) {
				continue
			}
			send_to(packet, p.path.address, p.path.via)
			p.used = time.tick_now()
		}
		if p.link.state == .Closed {
			peer_drop(p)
		}
	}
}

@(private)
links_deadline :: proc() -> (wait: time.Duration, ok: bool) {
	if !udp.open {
		return
	}
	due: pipe.Time
	nearer :: proc(due: ^pipe.Time, t: pipe.Time) {
		if t != 0 && (due^ == 0 || t < due^) {
			due^ = t
		}
	}
	at :: proc(t: time.Tick, d: time.Duration) -> pipe.Time {
		return pipe.Time(time.tick_add(t, d)._nsec / 1000)
	}
	if udp.asking {
		nearer(&due, at(udp.asked, STUN_WAIT + time.Millisecond))
	}
	if udp.announces > 0 {
		nearer(&due, at(udp.announce, time.Millisecond))
	}
	for p in udp.links {
		if p.session != nil {
			nearer(&due, pipe.link_deadline(p.link))
			nearer(&due, pipe.path_deadline(&p.path, p.link))
			if zsp.node_calling(&node, p.session) && pipe.link_pokeable(p.link) {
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
	if due == 0 {
		return
	}
	return max(time.Duration(i64(due) - i64(now_us())) * time.Microsecond, 0), true
}

@(private)
links_destroy :: proc() {
	for len(udp.links) > 0 {
		p := pop(&udp.links)
		peer_drop(p)
		delete(p.candidates)
		free(p)
	}
	delete(udp.links)
	pipe.stun_limit_destroy(&udp.stun_limit)
	delete(udp.v6_at)
	udp = {}
}
