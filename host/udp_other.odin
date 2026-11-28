#+build !linux
package host

import "core:net"
import "../pipe"

UDP_GSO :: false

// One at a time, each refused as too large said in b.too_big.
@(private)
udp_send_batch :: proc(h: ^Host, b: ^Batch, to: pipe.Address, local: [16]byte = {}) {
	for i in 0 ..< b.n {
		b.too_big[i] = udp_send(h, b.packets[i][:b.sizes[i]], to, local)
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
