package host

import "core:net"
import "core:os"
import "core:testing"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(test)
host_done_beside_another_holds_no_port :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.allocator)
	defer delete(base)
	other_dir, err := os.make_directory_temp(base, "zsp-beside-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(other_dir)
	defer os.remove_all(other_dir)
	other: Host
	if !testing.expect(t, host_init(&other, {dir = other_dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}, udp_port = 0})) {
		return
	}
	defer host_destroy(&other)
	other_at, _ := net.bound_endpoint(other.listener)

	for round in 0 ..< 10 {
		dir, derr := os.make_directory_temp(base, "zsp-ports-*", context.allocator)
		if !testing.expect(t, derr == nil) {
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
		if client, cerr := nbio.dial_tcp_blocking(listening); testing.expect(t, cerr == nil) {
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

		to_other, oerr := nbio.dial_tcp_blocking(other_at)
		testing.expect(t, oerr == nil)
		before := len(other.streams)
		host_destroy(&h)
		testing.expectf(t, len(other.streams) == before, "round %d: host_destroy called the other host back", round)

		when ODIN_OS == .Windows {
			if s, e := net.create_socket(.IP4, .TCP); testing.expect(t, e == nil) {
				be := net.bind(s, listening)
				testing.expectf(t, be == nil, "round %d: the port %d the node listened on is held once it is done: %v", round, listening.port, be)
				net.close(s)
			}
		} else {
			s, e := net.listen_tcp(listening)
			testing.expectf(t, e == nil, "round %d: the port %d the node listened on is held once it is done: %v", round, listening.port, e)
			if e == nil {
				net.close(s)
			}
		}
		if u, ue := net.create_socket(.IP4, .UDP); testing.expect(t, ue == nil) {
			be := net.bind(u, {net.IP4_Any, udp})
			testing.expectf(t, be == nil, "round %d: the node's UDP port %d is held once it is done: %v", round, udp, be)
			net.close(u)
		}

		if oerr == nil {
			for start := time.tick_now(); len(other.streams) == before && time.tick_since(start) < 10 * time.Second; {
				host_turn(&other, 10 * time.Millisecond)
			}
			testing.expectf(t, len(other.streams) == before + 1, "round %d: the other host never took its connection in", round)
			net.close(to_other)
			for start := time.tick_now(); len(other.streams) > before && time.tick_since(start) < 10 * time.Second; {
				host_turn(&other, 10 * time.Millisecond)
			}
		}
	}
}
