#+build linux
package host

import "core:net"
import "core:os"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(test)
host_done_holds_no_port :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	for round in 0 ..< 10 {
		dir, err := os.make_directory_temp(base, "zsp-ports-*", context.allocator)
		if !testing.expect(t, err == nil) {
			return
		}
		defer delete(dir)
		defer os.remove_all(dir)

		h: Host
		if !testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}, udp_port = 0})) {
			return
		}
		listening, _ := net.bound_endpoint(h.listener)
		udp := h.udp.port
		if client, derr := nbio.dial_tcp_blocking(listening); testing.expect(t, derr == nil) {
			for start := time.tick_now(); len(h.streams) == 0 && time.tick_since(start) < 10 * time.Second; {
				nbio.tick(10 * time.Millisecond)
			}
			testing.expect(t, len(h.streams) == 1, "the node did not accept the connection")
			net.close(client)
			for start := time.tick_now(); len(h.streams) > 0 && time.tick_since(start) < 10 * time.Second; {
				nbio.tick(10 * time.Millisecond)
			}
			testing.expect(t, len(h.streams) == 0, "the node never heard the connection end")
		}
		ring, rerr := linux.dup(h.loop.ring.fd)
		testing.expect(t, rerr == .NONE)
		host_destroy(&h)

		s, e := net.listen_tcp(listening)
		testing.expectf(t, e == nil, "round %d: the port %d the node listened on is held once it is done: %v", round, listening.port, e)
		if e == nil {
			net.close(s)
		}
		if u, ue := net.create_socket(.IP4, .UDP); testing.expect(t, ue == nil) {
			be := net.bind(u, {net.IP4_Any, udp})
			testing.expectf(t, be == nil, "round %d: the node's UDP port %d is held once it is done: %v", round, udp, be)
			net.close(u)
		}
		linux.close(ring)
	}
}
