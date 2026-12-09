package inherit

import "core:crypto"
import "core:net"
import "core:os"
import "core:testing"
import "core:time"
import "../../host"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../../zsp"

@(test)
host_hands_a_child_nothing :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-inherit-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)

	a: host.Host
	if !testing.expect(t, host.host_init(&a, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}, udp_port = 0}), "the node does not start") {
		return
	}
	destroyed := false
	defer if !destroyed {
		host.host_destroy(&a)
	}
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	testing.expect(t, host.space_open(&a, space) != nil, "the space does not open")
	listening, lerr := net.bound_endpoint(a.listener)
	testing.expect(t, lerr == nil)
	udp := a.udp.port
	testing.expect(t, udp != 0)

	client, derr := nbio.dial_tcp_blocking(listening)
	dialled := 0
	if testing.expect(t, derr == nil, "could not connect to the node") {
		for start := time.tick_now(); len(a.streams) == 0 && time.tick_since(start) < 10 * time.Second; {
			nbio.tick(10 * time.Millisecond)
		}
		testing.expect(t, len(a.streams) == 1, "the node did not accept the connection")
		if at, e := net.bound_endpoint(client); e == nil {
			dialled = at.port
		}
	}

	command := []string{"ping", "-n", "60", "127.0.0.1"} when ODIN_OS == .Windows else []string{"/bin/sleep", "60"}
	child, serr := os.process_start({command = command})
	if !testing.expectf(t, serr == nil, "could not start a child: %v", serr) {
		return
	}
	defer {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child)
	}
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		for what in child_holds(child.pid, dir, {listening.port, dialled}, udp) {
			testing.expectf(t, false, "the child holds %s", what)
		}
	}

	if derr == nil {
		net.close(client)
		for start := time.tick_now(); len(a.streams) > 0 && time.tick_since(start) < 10 * time.Second; {
			nbio.tick(10 * time.Millisecond)
		}
		testing.expect(t, len(a.streams) == 0, "the connection dialled to the node is held by the child: the node never heard its end")
	}

	host.host_destroy(&a)
	destroyed = true
	b: host.Host
	resumed := host.host_init(&b, {dir = dir, relay = true, full = true})
	testing.expect(t, resumed, "the store is held by the child after its node was done")
	if resumed {
		testing.expect(t, host.space_open(&b, space) != nil, "the space is held by the child after its node was done")
		host.host_destroy(&b)
	}
	when ODIN_OS == .Windows {
		if s, e := net.create_socket(.IP4, .TCP); testing.expect(t, e == nil) {
			testing.expectf(t, net.bind(s, listening) == nil, "the port the node listened on, %d, is held by the child", listening.port)
			net.close(s)
		}
	} else {
		if s, e := net.listen_tcp(listening); testing.expectf(t, e == nil, "the port the node listened on, %d, is held by the child: %v", listening.port, e) {
			net.close(s)
		}
	}
	if s, e := net.create_socket(.IP4, .UDP); testing.expect(t, e == nil) {
		testing.expectf(t, net.bind(s, {net.IP4_Any, udp}) == nil, "the node's UDP port, %d, is held by the child", udp)
		net.close(s)
	}
}
