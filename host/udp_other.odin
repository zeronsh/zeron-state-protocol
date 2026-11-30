#+build !linux
package host

import "core:net"
import "../pipe"
import "../third_party/nbio"

UDP_GSO :: false

// One at a time, each refused as too large said in b.too_big, as by udp_send_whole, but fragments let be once a
// batch at most, for all of PACKET or less after the first refused whole.
@(private)
udp_send_batch :: proc(h: ^Host, b: ^Batch, to: pipe.Address, local: [16]byte = {}) {
	u := &h.udp
	v4 := pipe.address_is_v4(to)
	socket := u.socket
	if !v4 {
		ok: bool
		if socket, ok = udp_socket6(h, to, local); !ok {
			return // where there is none to send it from, nothing is sent: see udp_socket6
		}
	}
	option := nbio.Socket_Option.IPv4_Dont_Fragment if v4 else .IPv6_Dont_Fragment
	at := address_to(to)
	pieces := false // fragments let be
	for i in 0 ..< b.n {
		packet := b.packets[i][:b.sizes[i]]
		if pieces && len(packet) > pipe.PACKET {
			whole(socket, option)
			pieces = false
		}
		if _, err := net.send_udp(socket, packet, at); err == nil || pieces || net.last_platform_error() != TOO_BIG_CODE {
			continue
		}
		if len(packet) > pipe.PACKET {
			b.too_big[i] = true
		} else if pieces = in_pieces(socket, option); pieces {
			net.send_udp(socket, packet, at)
		}
	}
	if pieces {
		whole(socket, option)
	}
}

@(private)
udp_receive :: proc(h: ^Host, socket: net.UDP_Socket) {
	local := udp_local(h, socket)
	for _ in 0 ..< 256 {
		n, from, err := net.recv_udp(socket, h.shared)
		if err == .Would_Block {
			break
		}
		if err != nil {
			continue // an unreachable peer, reported late; the link will notice
		}
		udp_input(h, h.shared[:n], address_from(from), local)
	}
}
