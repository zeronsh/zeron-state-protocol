package web

import "core:slice"
import "core:time"
import "../../pipe"
import "../../zsp"

foreign import host "host"

// Direct links between devices, where the host has UDP, as Node does and a browser does not: host/links.odin, with the
// sockets lent. Those who share a relay swap addresses through it, sealed to each other, and knock on each other's doors
// at the same moment; those who share a network hear each other's beacon and need no relay at all. Links that cross a
// NAT are let go before the NAT forgets them, and knocked for again when there is something to say.

@(default_calling_convention = "contextless")
foreign host {
	// A packet to an address: 16 bytes of IPv6, IPv4 mapped, and a port; by IPv6, from (16 bytes) the address it is to
	// be sent from, of those udp_bind6 said, or nil to ::1, or by IPv4.
	udp_send :: proc(ip: [^]byte, port: u32, ptr: [^]byte, len: int, from: [^]byte) ---
	// The only addresses to send from by IPv6, n of 16 bytes, each to have a socket bound to it: whether the host does.
	udp_bind6 :: proc(ptr: [^]byte, n: int) -> bool ---
	// The same to everyone on a network, by what may broadcast, which what udp_send sends by may not.
	udp_announce :: proc(ip: [^]byte, port: u32, ptr: [^]byte, len: int) ---
	// This machine's addresses, as many as there is room for (see interfaces): how many there are.
	udp_interfaces :: proc(into: [^]byte, most: int) -> int ---
}

KNOCK_EVERY :: 200 * time.Millisecond
KNOCKS :: 25
RETRY_AFTER :: 15 * time.Second
NAT_IDLE :: 25 * time.Second
CALL_ALIVE :: #config(ZSP_CALL_ALIVE, 15_000) * time.Millisecond
STUN_WAIT :: 400 * time.Millisecond
BEACON_PORT :: 9083
ANNOUNCES :: 4 // at once, then 0.3, 1.2 and 4.8 seconds apart
ANNOUNCE_AFTER :: 300 * time.Millisecond
MAX_CANDIDATES :: 16
BEACON :: pipe.Type(0x44)
// What a link that may be to a process gone is given to answer a poke, before another is sought: long enough for a busy
// machine to say something, short enough that a device that started again is reached again soon. As zspd's (host).
SUSPECT_WAIT :: 3 * time.Second

@(private)
Udp :: struct {
	open:      bool,
	port:      int,
	announces: int, // yet to make
	announce:  time.Tick, // when the next is due
	links:     [dynamic]^Peer,
	ask:       [pipe.STUN_REQUEST]byte,
	asked:     time.Tick,
	asking:    bool,
	outside:   Maybe(pipe.Address),
	stun:      Maybe(pipe.Address),
	stun_limit: pipe.Stun_Limit, // who has been answered lately
	v6_at:     [dynamic]pipe.V6_Bound, // the addresses the host has sockets bound to for IPv6, as udp_bind6 was last told
	v6_bound:  bool, // and whether it binds them: if not, nothing is sent by IPv6 but to ::1
	v6_stale:  bool, // what the system says of its addresses may have changed: read again before anything is told or sent
	seen:      u64, // events already noticed
	admitted:  u64, // the roster whose members links were last held to: see peers_admitted
}

// What this host knows of reaching one device. Survives the link itself.
@(private)
Peer :: struct {
	device:     zsp.Key32,
	candidates: [dynamic]pipe.Address,
	link:       ^pipe.Link, // open, or being dialled
	answer:     ^pipe.Link, // answered, not yet confirmed
	session:    ^zsp.Session,
	knocked:    u64, // the latest knock heard, by the knocker's clock
	path:       pipe.Path, // where the link's packets go: where it was last heard from, once that is proven, and at
	// which address of this machine's (path.via), by IPv6: answered from that, while it is bound
	// Where this device sent the handshake under way, if to one address alone: an answer from there proves it, for only
	// who got it could answer. One sent to many (each candidate, or a knock answered by another door) proves none of
	// them: whichever got it, the answer may seem to come from any; nor does a knock's source, which anyone may rewrite.
	told:       pipe.Address,
	told_many:  bool,
	told_link:  ^pipe.Link, // the link whose handshake it is: an answered one was told of nothing
	far:        bool, // beyond a NAT
	used:       time.Tick,
	answered:   time.Tick, // something was heard, last
	knocks:     int, // left
	next_knock: time.Tick,
	tried:      time.Tick, // when candidates were last sent
	ever_tried: bool,
	heard:      time.Tick, // a beacon, last answered
	owed:       bool, // candidates are to be sent once the outside address is known
	suspect:    time.Tick, // since when the link may be to a process gone (a beacon came while it has a session), if set
	suspect_at: pipe.Address, // where that beacon said the device is
	reknocks:   int, // left, of knocking anew beside a link that did not answer
	next_reknock: time.Tick,
}

udp: Udp

@(private)
now_us :: proc() -> pipe.Time {
	return pipe.Time(time.tick_now()._nsec / 1000)
}

// By IPv6, from the address what is answered came to (local), where that is still bound, as host/links.odin's
// udp_socket6 has it.
@(private)
send_to :: proc(packet: []byte, to: pipe.Address, local: [16]byte = {}) {
	to := to
	from: [^]byte // by IPv4, and to ::1
	if !pipe.address_is_v4(to) && to.ip != {15 = 1} {
		i, ok := source6(to, local)
		if !ok {
			return
		}
		from = &udp.v6_at[i].ip[0]
	}
	udp_send(&to.ip[0], u32(to.port), raw_data(packet), len(packet), from)
}

// Which bound address to send to an IPv6 address from, but ::1: local, where what is answered came to it and it is
// bound, else one told of (pipe.v6_source); none where the host binds none, and nothing is sent: the system is never
// left to pick the source.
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

// The host has UDP sockets, on this port, and whether it hears beacons on BEACON_PORT; and perhaps a STUN server's
// address (18 bytes) in the buffer. Announces this device to the local network.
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

// Announces this device to the local network again: for when the network has changed.
@(export)
links_announce :: proc "c" () {
	if udp.open {
		udp.announces = ANNOUNCES
		udp.announce = time.tick_now()
		udp.v6_stale = true
	}
}

// A packet lies in the buffer: from (16 bytes of address, and a port, big-endian, 2), the address of this machine's it
// came to by IPv6 (16, zero if not said), and then the packet. Taken as of now, as what comes by a relay is: a node that
// has had nothing else to do for a quarter of an hour would find the stamps of what a peer has written since too new.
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
	// A copy: what is answered as it is read is sent by the host, which might hand in another before this is done with.
	udp_input(slice.clone(b[34:], context.temp_allocator), from, local)
	// What was committed goes to the files now, as what comes by a relay does (input).
	zsp.store_flush(&node.store)
	if zsp.store_wants_checkpoint(&node.store) {
		sync()
	}
}

@(private)
udp_input :: proc(packet: []byte, from: pipe.Address, local: [16]byte = {}) {
	if !pipe.address_usable(from) {
		return // from nowhere a packet could be sent back to, as port 0, or everyone: answered by nothing, nor believed
	}
	if pipe.is_stun(packet) {
		reply: [pipe.STUN_REPLY]byte
		if out := pipe.stun_answer(packet, from, reply[:]); out != nil {
			// From where it was asked; and counted only where it would be sent: an IPv6 sender only where there is an
			// address to answer it from.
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
				// Whether this link is opening, as it was before what it was given is taken in: the packet that proves a
				// new link may carry its first bytes, which make it the peer's (peer_opened) before peer_heard.
				opening := p.session == nil || l != p.link
				if pipe.link_input(l, packet, now_us()) {
					peer_heard(p, l, from, local, len(packet), opening)
				} else if l == p.link && p.session != nil {
					pipe.path_answered(&p.path, l, from) // an answer to a check, though not in the newest packet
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

// What is known of reaching a device the roster admits; nil for any other, however well it was known before.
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

// The roster has changed: a device it no longer admits is let go of, with all that was on its way to it, but a session,
// which the node ends itself, saying why, and which goes with its link.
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

// Of two devices, the one with the lesser key dials.
@(private)
peer_dials :: proc(p: ^Peer) -> bool {
	return string(keys.device[:]) < string(p.device[:])
}

@(private)
peer_answer :: proc(packet: []byte, from: pipe.Address, local: [16]byte) {
	for p in udp.links {
		// The same knock, by another door.
		if p.answer != nil && pipe.link_answers(p.answer, packet) {
			buf: [pipe.PACKET]byte
			send_to(pipe.link_hello(p.answer, buf[:], now_us()), from, local) // told of nothing: see Peer.told
			return
		}
	}
	l: pipe.Link
	if !pipe.link_answer(&l, keys.secret, node.space, packet) {
		return
	}
	p := peer_for(l.channel.peer)
	// A stranger; or a knock heard before, which anyone may have kept. And a live link is not disturbed even by a new
	// one until that proves itself.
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
		peer_untold(p) // a handshake that was this one's, before it was let go of and the memory had again
	}
	buf: [pipe.PACKET]byte
	send_to(pipe.link_hello(p.answer, buf[:], now_us()), from, local) // told of nothing: see Peer.told
}

// Sends the handshake this device dialled to an address it chose, and keeps where (Peer.told).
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

// A handshake begins: where one before was sent proves nothing of it.
@(private)
peer_untold :: proc(p: ^Peer) {
	p.told, p.told_many, p.told_link = {}, false, nil
}

// A packet of `size` came for a link of the peer's from `from`, and is the newest it has had. A link not yet the peer's
// session's is opening: where its handshake was answered from. Else the link goes on there only once that is proven
// (pipe.Path).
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
			peer_drop(p) // told so: its session ends now, and no call is put on it meanwhile
		}
		return
	}
	peer_opened(p, l)
}

// The link is proven: make it the peer's, and begin a session on it. One that was there before gives way, for a device
// answers only the knock of one that has no link, or thinks so; and only a proven one.
@(private)
peer_opened :: proc(p: ^Peer, l: ^pipe.Link) {
	if l.state != .Open || (p.session != nil && l != p.answer) || !admitted(p.device) {
		return // and one the roster no longer admits is let go of once links_run sees the roster has changed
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
	// The packet that proves a link may already carry its first bytes.
	l.on_stream = proc(l: ^pipe.Link, id: u64, bytes: []byte, event: pipe.Stream_Event) {
		p := (^Peer)(l.data)
		peer_opened(p, l)
		if l == p.link && p.session != nil {
			link_heard(p.session, l, id, bytes, event) // links_run closes it, once it has heard why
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
	p.path = {} // what was proven of a link let go of is nothing to the next
	peer_untold(p)
}

// On this machine or this network, where nothing in between keeps state that could lapse.
@(private)
address_near :: proc(a: pipe.Address) -> bool {
	if !pipe.address_is_v4(a) {
		return a.ip[0] == 0xfe || (a.ip[0] & 0xfe) == 0xfc || a.ip == {15 = 1}
	}
	b := [4]byte{a.ip[12], a.ip[13], a.ip[14], a.ip[15]}
	return b[0] == 10 || b[0] == 127 || (b[0] == 172 && b[1] & 0xf0 == 16) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
}

// ---------------------------------------------------------------- finding each other

@(private)
Interface :: struct {
	address:   pipe.Address,
	broadcast: Maybe(pipe.Address),
	flags:     pipe.V6_Flags, // of an IPv6 address, what the system said of it
}

// Each is 24 bytes: the address (16), its broadcast address if IPv4 (4, else 0), and of an IPv6 one what the system
// says of it, a byte of 1 told, 2 temporary, 4 deprecated, 8 tentative, 16 duplicate (as pipe.V6_Flag has them), and
// 3 bytes of 0. All of them: none is passed over, which could be one to say nothing of. Temporary memory.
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

// The IPv6 addresses this device tells of, as the system says now, and has the host bind a socket to each, keeping
// those bound before that the system still has (pipe.v6_rebind), and sends from no other; none told of where the host
// binds none, as a Datagrams without bind6: as links open, as the network
// changes (links_announce), and as it tells a peer of its addresses or knocks. Node says nothing of the cards an
// address may be made from but their 6 bytes, whose making pipe.v6_from_hardware knows without them. Temporary memory.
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
	// What is told of is what is bound and sent from: nothing, where the host binds nothing.
	told := make([dynamic][16]byte, context.temp_allocator)
	for b in udp.v6_at {
		if b.told && udp.v6_bound {
			append(&told, b.ip)
		}
	}
	return told[:]
}

// Others have come online at a relay.
@(private)
links_greet :: proc(online: []zsp.Key32) {
	if !udp.open {
		return
	}
	for p in udp.links {
		if p.session != nil && !slice.contains(online, p.device) {
			pipe.link_poke(p.link) // gone from there, and perhaps from here
		}
	}
	for device in online {
		if p := peer_for(device); p != nil && p.session == nil {
			peer_offer(p)
		}
	}
}

// Sends our addresses, once the outside one is known or clearly not coming.
@(private)
peer_offer :: proc(p: ^Peer) {
	if p.ever_tried && time.tick_since(p.tried) < RETRY_AFTER {
		return
	}
	p.ever_tried = true
	p.tried = time.tick_now()
	p.owed = true
	udp.v6_stale = true // read afresh before its candidates are told, or it is knocked on
	if stun, ok := udp.stun.?; ok && !udp.asking {
		// Asked afresh each time: it also opens the NAT's mapping, from the very socket links use.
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
	// IPv4's only: an IPv6 one would be the STUN server's word alone, of an address this machine never sent from.
	if a, ok := udp.outside.?; ok && pipe.address_is_v4(a) {
		put(&w, a)
	}
	for i in interfaces() {
		a := i.address
		if pipe.address_is_v4(a) && a.ip[12] != 127 {
			put(&w, a)
		}
	}
	// IPv6's, as pipe.v6_choose has them: none made from a card's hardware address, temporary ones where there are.
	for ip in v6_rebind() {
		put(&w, {ip, u16(udp.port)})
	}
	zsp.node_signal(&node, p.device, w[:])
}

// The other side's addresses have come: knock on all of them, and answer in kind.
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
		if pipe.address_usable(a) { // nothing is sent where it could reach nobody, or everybody
			append(&p.candidates, a)
		}
	}
	peer_offer(p)
	peer_knock(p)
}

@(private)
peer_knock :: proc(p: ^Peer) {
	udp.v6_stale = true // and the addresses it is knocked from read afresh, before the first knock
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

// A beacon tells members nearby where this device is, and others nothing.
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
	// And on interfaces that are not the default one.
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
		return // a beacon that says it is nowhere
	}
	if p.session != nil {
		peer_suspect(p, at)
		return
	}
	if p.knocks > 0 {
		// Heard by another road, which may be the one that works; or again, our answer having been lost.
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
		beacon_send(at) // so that it knows to: where it says it is, its own socket, for others may share the port it says from
	}
	peer_knock(p)
}

// A beacon from a device this one has a session with. A device with a session says none but when it starts, or its
// network changes; so it may have started again, and the link here be to a process that is gone, which a quiet link
// would not find out for a long while, nor would the other dial, not being the one to. Or the beacon may be an old one,
// said again by anyone, for none is bound to a time. So nothing is believed of it: the link is poked, and a live peer
// answers that at once, which settles it. Only if nothing comes back on the link for SUSPECT_WAIT is another sought
// (peer_silent), and the link it makes gives way only once it is proven. As zspd's (host).
@(private)
peer_suspect :: proc(p: ^Peer, at: pipe.Address) {
	if p.suspect != {} || p.link == nil {
		return // being looked into already
	}
	p.suspect, p.suspect_at = time.tick_now(), at
	pipe.link_poke(p.link)
}

// The link did not answer: the dialler knocks anew where the beacon said, beside the old link; the other tells the
// dialler where it is, so that it knocks.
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

// ---------------------------------------------------------------- running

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
	// Something was written here: worth trying for a direct path to whoever is listening.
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
					p.suspect = {} // it answered: alive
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
						pipe.link_destroy(p.answer) // never answered: let go
						free(p.answer)
						p.answer = nil
					}
				} else {
					p.reknocks = 0
				}
			}
			// Its last word heard, a session that has ended is done with, and what its calls still had on their way.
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
		// To an address not yet proven, a check first, and no more than it has earned (pipe.Path).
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
				continue // dropped, as on the way: the link sends it again
			}
			send_to(packet, p.path.address, p.path.via)
			p.used = time.tick_now()
		}
		if p.link.state == .Closed {
			peer_drop(p) // given up, or closed, as it sent: let go now, not when next looked at, nor a call put on it meanwhile
		}
	}
}

// How long until links have something to do; ok false for never.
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
				nearer(&due, at(p.used, CALL_ALIVE)) // else its own deadline is what comes next: a poke would do nothing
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
