package host

import "core:fmt"
import "core:net"
import "../pipe"
import "../third_party/nbio"

// A link socket's datagrams go whole or not at all, never in fragments: so that a probe of the path's size that arrives
// proves the path carries that size unbroken (pipe.link_output), and a packet larger than the path takes is refused, and
// its link told (links_send), rather than cut up or, sent by GSO, whose segments cannot be cut, dropped (udp_linux.odin).
// Where the system has no such option, as OpenBSD's IPv4, a probe may arrive in pieces, as it did everywhere before.
//
// How large a datagram the system lets go whole is, but on Linux and on Windows that has IP_PMTUDISC_PROBE, what it was
// last told of the path, by ICMP's Fragmentation Needed or Packet Too Big, which anyone may forge: and for IPv4 it may
// be told less than PACKET and its header (Windows takes as little as 576), when every packet of a link would be
// refused, and the link given up for dead. So one of PACKET or less that is refused as too large goes again, fragments
// let be: it proves nothing of the path, as a probe must, and every path carries it, in pieces if it must. Only one
// larger is said to be refused, and its link falls back to PACKET (pipe.link_too_big), whoever's word made it.
@(private)
whole :: proc(socket: net.UDP_Socket, option: nbio.Socket_Option) {
	if err, code := nbio.set_socket_option(socket, option, true); err != nil {
		report(.Debug, "datagrams may be fragmented: ", fmt.tprint(option, err, code))
	}
}

// Lets the system fragment what the socket sends, until it is whole again: true if it may.
@(private)
in_pieces :: proc(socket: net.UDP_Socket, option: nbio.Socket_Option) -> bool {
	err, _ := nbio.set_socket_option(socket, option, false)
	return err == nil
}

// Sends a datagram by a socket that fragments nothing: true if the system refused it as larger than the path takes, as
// only one larger than PACKET is.
@(private)
udp_send_whole :: proc(socket: net.UDP_Socket, option: nbio.Socket_Option, packet: []byte, to: net.Endpoint) -> (too_big: bool) {
	if !udp_refused(socket, packet, to) {
		return false
	}
	if len(packet) > pipe.PACKET {
		return true
	}
	if in_pieces(socket, option) {
		net.send_udp(socket, packet, to)
		whole(socket, option)
	}
	return false
}

// Whether the system refused a datagram as larger than the path takes.
@(private)
udp_refused :: proc(socket: net.UDP_Socket, packet: []byte, to: net.Endpoint) -> bool {
	_, err := net.send_udp(socket, packet, to)
	return err != nil && net.last_platform_error() == TOO_BIG_CODE
}

// What sends a batch's datagrams one at a time: the system, or a test's stand-in for it.
@(private)
Sends :: struct {
	data:   rawptr,
	send:   proc(data: rawptr, packet: []byte) -> (too_big: bool),
	pieces: proc(data: rawptr, let: bool) -> bool, // fragments let be, or not: true if the system took it
}

// A batch, one datagram at a time, each refused as too large said in b.too_big, as udp_send_whole would: but fragments
// let be at most once for each run of those of PACKET or less after one refused whole, not once for each.
@(private)
send_whole :: proc(b: ^Batch, s: Sends) {
	pieces := false
	for i in 0 ..< b.n {
		packet := b.packets[i][:b.sizes[i]]
		if pieces && len(packet) > pipe.PACKET {
			s.pieces(s.data, false)
			pieces = false
		}
		if !s.send(s.data, packet) || pieces {
			continue
		}
		if len(packet) > pipe.PACKET {
			b.too_big[i] = true
		} else if pieces = s.pieces(s.data, true); pieces {
			s.send(s.data, packet)
		}
	}
	if pieces {
		s.pieces(s.data, false)
	}
}
