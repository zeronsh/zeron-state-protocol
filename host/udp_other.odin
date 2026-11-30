#+build !linux
package host

import "core:net"
import "../pipe"
import "../third_party/nbio"

UDP_GSO :: false

// One at a time (send_whole), by the system.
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
	By :: struct {
		socket: net.UDP_Socket,
		option: nbio.Socket_Option,
		to:     net.Endpoint,
	}
	by := By{socket, .IPv4_Dont_Fragment if v4 else .IPv6_Dont_Fragment, address_to(to)}
	send_whole(b, {
		data = &by,
		send = proc(data: rawptr, packet: []byte) -> bool {
			by := (^By)(data)
			return udp_refused(by.socket, packet, by.to)
		},
		pieces = proc(data: rawptr, let: bool) -> bool {
			by := (^By)(data)
			if !let {
				whole(by.socket, by.option)
				return true
			}
			return in_pieces(by.socket, by.option)
		},
	})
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
