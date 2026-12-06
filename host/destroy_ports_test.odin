package host

import "core:net"
import "core:os"
import "core:testing"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// A host done beside another on its thread, which shares its event loop and goes on, holds none of its ports: once
// host_destroy returns its listener's port and its UDP port are another's to bind at once, as an embedder restarting a
// node at its ports would. On Linux io_uring's accept and poll held the sockets host_destroy had closed until its
// removals reached the kernel, at the loop's next tick, which in a host's own thread may be long after or never: each
// round failed both binds. And nothing of the other host is called meanwhile: a connection it is dialled as the first
// is done is taken in at the loop's next tick, not from within host_destroy.
@(test)
host_done_beside_another_holds_no_port :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.allocator) // not the temporary allocator, which each host_turn empties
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
		// A connection accepted, and let go of by its client first (as in host_hands_a_child_nothing), so that what is
		// left of it is nothing that holds the node's port: the accept under way is the one made again after it.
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

		// One for the other host, dialled as the first is done.
		to_other, oerr := nbio.dial_tcp_blocking(other_at)
		testing.expect(t, oerr == nil)
		before := len(other.streams)
		host_destroy(&h)
		testing.expectf(t, len(other.streams) == before, "round %d: host_destroy called the other host back", round)

		// The listening port as a listener binds it (with SO_REUSEADDR, but on Windows, where that would share it); the
		// UDP port plainly.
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

		// The other host takes its connection in at a turn, and hears it end.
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
