package host

import "core:encoding/endian"
import "core:fmt"
import "core:net"
import "core:slice"
import "core:sync"
import "core:time"
import "../pipe"
import "../nbio"
import "../zsp"

// Direct links between devices. Those who share a relay swap addresses through it, sealed to each
// other, and then knock on each other's doors at the same moment; those who share a network hear each
// other's beacon and need no relay at all. Links that cross a NAT are let go before the NAT forgets
// them, and knocked for again when there is something to say, so a quiet link costs nothing.

KNOCK_EVERY :: 200 * time.Millisecond
KNOCKS :: 25
RETRY_AFTER :: 15 * time.Second
NAT_IDLE :: 25 * time.Second
CALL_ALIVE :: #config(ZSP_CALL_ALIVE, 15_000) * time.Millisecond // a call is not left waiting on a link that has been quiet for longer
STUN_WAIT :: 400 * time.Millisecond
BEACON_PORT :: 9083
ANNOUNCES :: 4 // at once, then 0.3, 1.2 and 4.8 seconds apart
ANNOUNCE_AFTER :: 300 * time.Millisecond
// What a link that may be to a process gone is given to answer a poke, before another is sought: long enough for a busy
// machine to say something, short enough that a device that started again is reached again soon.
SUSPECT_WAIT :: 3 * time.Second
MAX_CANDIDATES :: 16

@(private)
Udp :: struct {
	open:     bool,
	socket:   net.UDP_Socket, // IPv4
	// IPv6, by sockets each bound to one address told of, or kept (see pipe.v6_choose): v6_at says which, v6 the socket.
	v6_at:    [dynamic]pipe.V6_Bound,
	v6:       [dynamic]Udp6,
	local6:   Udp6, // bound to ::1, to this machine; or a relay's, to every address (::), which are known to all who use it
	have_local6: bool,
	v6_stale: bool, // what the system says of its addresses may have changed: read again before anything is told or sent
	v6_changed: bool, // set from another thread, by Windows (atomic): as v6_stale
	watch:    V6_Watch, // what tells of changes to this machine's addresses
	announces: int, // yet to make
	announce: time.Tick, // when the next is due
	beacon:   net.UDP_Socket,
	have_beacon: bool,
	listening: ^nbio.Operation, // what waits on socket for what comes to it, while one does: as Udp6.op
	beacon_listening: ^nbio.Operation, // and on beacon
	port:     int,
	links:    [dynamic]^Peer,
	ask:      [pipe.STUN_REQUEST]byte,
	asked:    time.Tick,
	asking:   bool,
	outside:  Maybe(pipe.Address),
	no_gso:   bool, // the kernel cannot cut a buffer into datagrams here
	too_big:  int, // links' packets refused by the system as larger than the path takes, all the host's life
	stun:     net.Endpoint,
	have_stun: bool,
	stun_limit: pipe.Stun_Limit, // who has been answered lately
}

// An IPv6 socket of a host's, and its listening, until it is let go of.
@(private)
Udp6 :: struct {
	socket: net.UDP_Socket,
	op:     ^nbio.Operation,
}

// What this host knows of reaching one device. Survives the link itself.
@(private)
Peer :: struct {
	space:      ^Space,
	device:     zsp.Key32,
	candidates: [dynamic]pipe.Address,
	link:       ^pipe.Link, // open, or being dialled
	answer:     ^pipe.Link, // answered, not yet confirmed
	session:    ^zsp.Session,
	knocked:    u64, // the latest knock heard, by the knocker's clock
	path:       pipe.Path, // where the link's packets go: where it was last heard from, once that is proven, and at
	// which address of this machine's (path.via), by IPv6: answered from that, while it is bound
	// Where this host sent the handshake under way, if to one address alone: an answer from there proves it, for only
	// who got it could answer. One sent to many (each candidate, or a knock answered by another door) proves none of
	// them: whichever got it, the answer may seem to come from any; nor does a knock's source, which anyone may rewrite.
	told:       pipe.Address,
	told_many:  bool,
	told_link:  ^pipe.Link, // the link whose handshake it is: an answered one was told of nothing
	far:        bool, // beyond a NAT
	used:       time.Tick, // something was sent or heard, last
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
	whole(u.socket, .IPv4_Dont_Fragment)
	if at, e := net.bound_endpoint(u.socket); e == nil {
		u.port = at.port
	}
	u.listening = udp_listen(h, u.socket)
	// A relay's IPv6 socket hears at every address, a device's only at ::1: its others are bound as udp_v6 finds them.
	// Where the machine has no IPv6 the bind fails, harmlessly.
	if u.local6, u.have_local6 = udp6_open(h, {} if h.relay else {15 = 1}); !h.relay {
		_ = udp_v6(h)
		v6_watch_open(h)
	}
	if !h.relay {
		// Beacons go out by a socket of their own, the only one that may broadcast: so that nothing sent where a peer
		// says, as to a member's candidates, reaches everyone on a network, as its own broadcast address would (as
		// 192.168.1.255, or 127.255.255.255), which only the system knows to refuse. It hears those nearby, at
		// BEACON_PORT, which others on this machine share; or where it cannot, it has a port of its own, and only says.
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
				u.beacon_listening = udp_listen(h, u.beacon) // and what comes to it is heard as any packet is
			}
		}
	}
	u.open = true
	if h.stun != "" {
		// Resolved once, up front; a host without a name server still has its local addresses.
		if ep4, _, rerr := net.resolve(h.stun); rerr == nil && ep4.address != nil {
			u.stun, u.have_stun = ep4, pipe.address_usable(address_from(ep4))
			if !u.have_stun {
				report(.Warning, "the STUN server's address is no one to ask: ", net.endpoint_to_string(ep4, context.temp_allocator))
			}
		}
	}
	return true
}

// A link socket's datagrams go whole or not at all, never in fragments: so that a probe of the path's size that arrives
// proves the path carries that size unbroken (pipe.link_output), and a packet larger than the path takes is refused, and
// its link told (links_send), rather than cut up or, sent by GSO, whose segments cannot be cut, dropped (udp_linux.odin).
// Where the system has no such option, as OpenBSD's IPv4, a probe may arrive in pieces, as it did everywhere before.
@(private)
whole :: proc(socket: net.UDP_Socket, option: nbio.Socket_Option) {
	if err, code := nbio.set_socket_option(socket, option, true); err != nil {
		report(.Debug, "datagrams may be fragmented: ", fmt.tprint(option, err, code))
	}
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
	// What waits on each socket is removed before it is closed, as udp6_close does: else it stays on the thread's loop,
	// which may outlive the host, holding the socket and calling back to a host let go of.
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
		// A socket's listening, kept so that it can be let go of: none, where it ended.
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

// An IPv6 socket bound to one address (or to every one, ::), at the host's port, that it sends from and hears at.
@(private)
udp6_open :: proc(h: ^Host, ip: [16]byte) -> (s: Udp6, ok: bool) {
	err: net.Create_Socket_Error
	if s.socket, err = nbio.create_udp_socket(.IP6); err != nil {
		return
	}
	// IPv6 alone: one of both families may not share the IPv4 socket's port, which Linux refuses it (EADDRINUSE).
	nbio.set_socket_option(s.socket, .IPv6_Only, true)
	if net.bind(s.socket, address_to({ip, u16(h.udp.port)})) != nil {
		net.close(s.socket)
		return {}, false
	}
	net.set_blocking(s.socket, false)
	whole(s.socket, .IPv6_Dont_Fragment)
	udp_receive_buffer(s.socket) // as much room for what arrives by IPv6 as by IPv4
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

// Sends a datagram, which may be lost, as any may: by IPv6, from the address what is answered came to (local), where
// that is still bound, else see udp_socket6. True if the system refused it as larger than the path takes, as it may a
// link's packets, whose sockets fragment nothing (whole).
@(private)
udp_send :: proc(h: ^Host, packet: []byte, to: pipe.Address, local: [16]byte = {}) -> (too_big: bool) {
	u := &h.udp
	err: net.UDP_Send_Error
	if pipe.address_is_v4(to) {
		_, err = net.send_udp(u.socket, packet, address_to(to))
	} else if socket, ok := udp_socket6(h, to, local); ok {
		_, err = net.send_udp(socket, packet, address_to(to))
	}
	return err != nil && net.last_platform_error() == TOO_BIG_CODE
}

// The socket to send to an IPv6 address by, and so the address sent from: ::1's to ::1; to others, the one bound to
// local, the address what is answered came to (RFC 8489 has a STUN answer come from where it was asked, and a peer
// knows this machine by it), while that is bound, else one bound to an address told of (pipe.v6_source); a relay's,
// which hears at every address, to anyone. Not ok where there is none, and nothing is sent: the system is never left to
// pick the source.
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

// The address an IPv6 socket of this host's is bound to, which what comes to it came to: none for the IPv4 ones, nor
// for a relay's, bound to every address, whose answers the system sends from where they came.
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

// The IPv6 addresses this host tells of, as the system says now, each with a socket bound to it; those bound before and
// still the system's kept, the rest let go of. Called where no socket is being read (links_run): as the host opens, as
// the system says its addresses changed, and as it tells a peer of its addresses or knocks. Temporary memory.
@(private)
udp_v6 :: proc(h: ^Host) -> [][16]byte {
	u := &h.udp
	u.v6_stale = false
	chosen := make([dynamic][16]byte, context.temp_allocator)
	all, cards, ok := v6_addresses()
	if !ok || !u.have_local6 {
		all = nil // nothing said, or no IPv6 here: none bound
	}
	pipe.v6_choose(all, cards, &chosen)
	want := make([dynamic]pipe.V6_Bound, context.temp_allocator)
	pipe.v6_rebind(u.v6_at[:], all, cards, chosen[:], &want)
	// Let go of what is no longer wanted; then bind what is new, in want's order, keeping what is still wanted.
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
			s = udp6_open(h, w.ip) or_continue // as one the system has just let go of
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


// What came, from where, to which of this machine's IPv6 addresses (local: none by IPv4).
@(private)
udp_input :: proc(h: ^Host, packet: []byte, from: pipe.Address, local: [16]byte = {}) {
	u := &h.udp
	if len(packet) == 0 || !pipe.address_usable(from) {
		return // from nowhere a packet could be sent back to, as port 0, or everyone: answered by nothing, nor believed
	}
	if pipe.is_stun(packet) {
		reply: [pipe.STUN_REPLY]byte
		if out := pipe.stun_answer(packet, from, reply[:]); out != nil {
			// From where it was asked; and counted only where it would be sent: an IPv6 sender only where there is a
			// socket to answer it by.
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
				if pipe.link_input(l, packet, now_us()) {
					peer_heard(p, l, from, local, len(packet))
				} else if l == p.link && p.session != nil {
					pipe.path_answered(&p.path, l) // an acknowledgement, though not of the newest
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
		return // it says where others are, and links to nobody: its spaces come and go
	}
	#partial switch pipe.Type(packet[0]) {
	case .First:
		peer_answer(h, packet, from, local)
	case BEACON:
		beacon_heard(h, packet, from)
	}
}

// What is known of reaching a device the roster admits; nil for any other, however well it was known before.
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

// The roster has changed: a device it no longer admits is let go of, with all that was on its way to it, but a session,
// which its node ends itself, saying why, and which goes with its link.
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

// Of two devices, the one with the lesser key dials.
@(private)
peer_dials :: proc(p: ^Peer) -> bool {
	mine, theirs := p.space.host.device, p.device
	return string(mine[:]) < string(theirs[:])
}

@(private)
peer_answer :: proc(h: ^Host, packet: []byte, from: pipe.Address, local: [16]byte = {}) {
	for p in h.udp.links {
		// The same knock, by another door.
		if p.answer != nil && pipe.link_answers(p.answer, packet) {
			buf: [pipe.PACKET]byte
			udp_send(h, pipe.link_hello(p.answer, buf[:], now_us()), from, local) // told of nothing: see Peer.told
			return
		}
	}
	for s in h.spaces {
		l: pipe.Link
		if !pipe.link_answer(&l, h.secret, s.node.space, packet) {
			continue
		}
		p := peer_for(s, l.channel.peer)
		// A stranger; or a knock heard before, which anyone may have kept. And a live link is not disturbed
		// even by a new one until that proves itself.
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
		udp_send(h, pipe.link_hello(p.answer, buf[:], now_us()), from, local) // told of nothing: see Peer.told
		return
	}
}

// Sends the handshake this host dialled to an address it chose, and keeps where (Peer.told).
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

// A handshake begins: where one before was sent proves nothing of it.
@(private)
peer_untold :: proc(p: ^Peer) {
	p.told, p.told_many, p.told_link = {}, false, nil
}

// A packet of `size` came for a link of the peer's from `from`, and is the newest it has had. A link not yet the peer's
// session's is opening: where its handshake was answered from. Else the link goes on there only once that is proven.
@(private)
peer_heard :: proc(p: ^Peer, l: ^pipe.Link, from: pipe.Address, local: [16]byte, size: int) {
	if p.session == nil || l != p.link {
		pipe.path_open(&p.path, l, from, local, l == p.told_link && !p.told_many && p.told != {} && from == p.told, size)
	} else {
		pipe.path_heard(&p.path, l, from, local, size)
	}
	pipe.path_answered(&p.path, l)
	p.far = !address_near(p.space.host, p.path.address)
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

// The link is proven: make it the peer's, and begin a session on it. One that was there before gives way,
// for a device answers only the knock of one that has no link, or thinks so; and only a proven one.
@(private)
peer_opened :: proc(p: ^Peer, l: ^pipe.Link) {
	if l.state != .Open || (p.session != nil && l != p.answer) || !admitted(p.space, p.device) {
		return // and one the roster no longer admits is let go of once links_run sees the roster has changed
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

// Lets a session over a link send each call on a stream of its own.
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

// What came on a link's streams: the session's own, or a call's.
@(private)
link_heard :: proc(session: ^zsp.Session, l: ^pipe.Link, id: u64, bytes: []byte, event: pipe.Stream_Event) {
	if id == 0 {
		if event == .Data {
			session.node.now = now_ms()
			zsp.session_input(session, bytes) // its owner closes it, once it has heard why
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

// Hands a link what a session has to say, on its own stream and its calls', as far as the link has room.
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
			// The link has let it go, so both ends are done with it.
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
	// The packet that proves a link may already carry its first bytes.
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
	peer_untold(p)
}

// On this machine or this network, where nothing in between keeps state that could lapse.
@(private)
address_near :: proc(h: ^Host, a: pipe.Address) -> bool {
	if !pipe.address_is_v4(a) {
		return a.ip[0] == 0xfe || (a.ip[0] & 0xfe) == 0xfc || a.ip == {15 = 1}
	}
	b := [4]byte{a.ip[12], a.ip[13], a.ip[14], a.ip[15]}
	return b[0] == 10 || b[0] == 127 || (b[0] == 172 && b[1] & 0xf0 == 16) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
}

// ---------------------------------------------------------------- finding each other

// Others have come online at a relay.
@(private)
links_greet :: proc(s: ^Space, online: []zsp.Key32) {
	if !s.host.udp.open {
		return
	}
	for p in s.host.udp.links {
		if p.space == s && p.session != nil && !slice.contains(online, p.device) {
			pipe.link_poke(p.link) // gone from there, and perhaps from here
		}
	}
	for device in online {
		if p := peer_for(s, device); p != nil && p.session == nil {
			peer_offer(p)
		}
	}
}

// Sends our addresses, once the outside one is known or clearly not coming.
@(private)
peer_offer :: proc(p: ^Peer) {
	h := p.space.host
	u := &h.udp
	if p.ever_tried && time.tick_since(p.tried) < RETRY_AFTER {
		return
	}
	p.ever_tried = true
	p.tried = time.tick_now()
	p.owed = true
	u.v6_stale = true // read afresh before its candidates are told, or it is knocked on
	if u.have_stun && !u.asking {
		// Asked afresh each time: it also opens the NAT's mapping, from the very socket links use.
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

// This host's addresses, as candidates are told (18 bytes each), as they stand now. Temporary memory.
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
	// IPv4's only: an IPv6 one would be the STUN server's word alone, of an address this machine never sent from.
	if a, ok := u.outside.?; ok && pipe.address_is_v4(a) {
		put(&w, a)
	}
	for i in interfaces() {
		a := address_from({i.address, u.port})
		if pipe.address_is_v4(a) && a.ip[12] != 127 {
			put(&w, a)
		}
	}
	// IPv6's, as pipe.v6_choose has them now: none made from a card's hardware address, temporary ones where there are.
	for ip in udp_v6(h) {
		put(&w, {ip, u16(u.port)})
	}
	return w[:]
}

// The other side's addresses have come: knock on all of them, and answer in kind.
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
		if pipe.address_usable(a) { // nothing is sent where it could reach nobody, or everybody
			append(&p.candidates, a)
		}
	}
	peer_offer(p)
	peer_knock(p)
}

@(private)
peer_knock :: proc(p: ^Peer) {
	p.space.host.udp.v6_stale = true // and the addresses it is knocked from read afresh, before the first knock
	if peer_dials(p) && p.link == nil {
		p.link = new(pipe.Link)
		if !pipe.link_dial(p.link, p.space.host.secret, p.device, p.space.node.space, zsp.node_stamp(&p.space.node).time) {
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

BEACON :: pipe.Type(0x44)
BEACON_SIZE :: 1 + 8 + 32 + 2 + 16

// A beacon tells members nearby where this device is, and others nothing.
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
	// And on interfaces that are not the default one.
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
				beacon_send(s, at)
			}
			return
		}
		p.heard = time.tick_now()
		clear(&p.candidates)
		append(&p.candidates, at)
		if !peer_dials(p) {
			beacon_send(s, at) // so that it knows to: where it says it is, its own socket, for others may share the port it says from
		}
		peer_knock(p)
		return
	}
}

// A beacon from a device this one has a session with. A device with a session says none but when it starts, or its
// network changes; so it may have started again, and the link here be to a process that is gone, which a quiet link
// would not find out for a long while, nor would the other dial, not being the one to. Or the beacon may be an old one,
// said again by anyone, for none is bound to a time. So nothing is believed of it: the link is poked, and a live peer
// answers that at once, which settles it. Only if nothing comes back on the link for SUSPECT_WAIT is another sought
// (peer_silent), and the link it makes gives way only once it is proven.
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
	report(.Debug, "a link that answered nothing, sought anew at ", net.endpoint_to_string(address_to(p.suspect_at), context.temp_allocator))
	if !peer_dials(p) {
		beacon_send(p.space, p.suspect_at)
		return
	}
	if p.answer == nil {
		l := new(pipe.Link)
		if !pipe.link_dial(l, p.space.host.secret, p.device, p.space.node.space, zsp.node_stamp(&p.space.node).time) {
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

// Announces this device to the local network. Call at start, and when the network changes. A broadcast may be
// lost and nobody the wiser, so it is said a few times, ever less often, and then no more.
links_announce :: proc(h: ^Host) {
	if h.udp.open && !h.relay {
		h.udp.announces = ANNOUNCES
		h.udp.announce = time.tick_now()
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

// ---------------------------------------------------------------- running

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
		_ = udp_v6(h) // here, where no socket is being read, which it may let go of
	}
	now := time.tick_now()
	announce_run(h, now)
	if u.asking && time.tick_diff(u.asked, now) > STUN_WAIT {
		u.asking = false
	}
	for s in h.spaces {
		if s.node.roster.serial != s.admitted {
			s.admitted = s.node.roster.serial
			peers_admitted(s)
		}
		// Something was written here: worth trying for a direct path to whoever is listening.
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
					peer_hello(h, p, p.answer, p.suspect_at)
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
		// To an address not yet proven, a check first, and no more than it has earned (pipe.Path).
		if check := pipe.path_check(&p.path, p.link, b.packets[b.n][:], now); check != nil {
			b.sizes[b.n] = len(check)
			b.n += 1
		}
		for {
			link_feed(p.session, p.link)
			packet := pipe.link_output(p.link, b.packets[b.n][:], now)
			if packet == nil {
				// Done, unless the system refused some as too large: what they carried goes again now, smaller.
				if b.n == 0 || !links_send(h, &b, p, now) {
					break
				}
				continue
			}
			if !pipe.path_send(&p.path, len(packet)) {
				continue // dropped, as on the way: the link sends it again
			}
			b.sizes[b.n] = len(packet)
			b.n += 1
			p.used = time.tick_now()
			if b.n == UDP_BATCH {
				links_send(h, &b, p, now)
			}
		}
		if p.link.state == .Closed {
			peer_drop(p) // given up, or closed, as it sent: let go now, not when next looked at, nor a call put on it meanwhile
		}
	}
}

// In microseconds; zero for never.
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
	return
}

// Packets to send to one address, together.
UDP_BATCH :: 32

@(private)
Batch :: struct {
	packets: [UDP_BATCH][pipe.PACKET_MAX]byte,
	sizes:   [UDP_BATCH]int,
	n:       int,
	too_big: [UDP_BATCH]bool, // refused by the system as larger than the path takes: udp_send_batch says
}

// Sends a batch of one link's packets, and tells the link of each the system refused as larger than the path takes,
// so that it sends no more such and gives again what they carried, in packets that fit (pipe.link_too_big): as when a
// route comes to go by a narrower link, as a VPN's, after a probe proved a wider path. True if any was refused.
@(private)
links_send :: proc(h: ^Host, b: ^Batch, p: ^Peer, now: pipe.Time) -> (refused: bool) {
	b.too_big = {}
	udp_send_batch(h, b, p.path.address, p.path.via)
	for i in 0 ..< b.n {
		if b.too_big[i] {
			pipe.link_too_big(p.link, b.packets[i][:b.sizes[i]], now)
			h.udp.too_big += 1
			refused = true
		}
	}
	b.n = 0
	return
}

// What the system may hold for the host's UDP socket of what has come and is not yet read: a burst beyond it is lost
// before the loop sees it, and sent again. Sized to hold, while the loop is away, all a peer's link may send it before
// hearing from it, LINK_WINDOW (1 MiB) of stream data, which is some 750 datagrams of PACKET_MAX, with room over:
// measured, Windows and macOS hold what they are granted in datagrams' bytes (1 MiB held 706 to 723 of them, 2 MiB
// 1413 to 1444), where their defaults (64 KiB, 768 KiB) held 46 and 530. Linux grants twice what it is asked within
// twice net.core.rmem_max (212992 by default, so 425984, some 185 datagrams), which a stalled loop overflows: a reader
// stalled 5 ms of every 50 lost 5.3% of a paced 1 Gbit/s, 10 ms 13.1% (0.0% up to 2 ms; at 300 Mbit/s 0.0% up to 5 ms,
// 10 ms 4.8%), where 2 MiB forced (SO_RCVBUFFORCE, granted 4 MiB) lost none at 10 ms. So it is forced where the host
// may (CAP_NET_ADMIN), and asked within rmem_max where not. What was granted is said once, at debug. core:net's set_option gave it whatever the low bytes of a pointer said (see
// nbio/socket_option.odin).
UDP_RECEIVE_BUFFER :: 2 << 20

@(private)
udp_receive_buffer :: proc(socket: net.UDP_Socket) {
	// On Linux, beyond net.core.rmem_max where the host may (CAP_NET_ADMIN), else within it.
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
