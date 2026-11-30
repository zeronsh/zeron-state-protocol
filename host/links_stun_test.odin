package host

import "core:net"
import "core:os"
import "core:testing"
import "core:time"
import "../pipe"
import "../third_party/nbio"

// What came to a socket within a moment, fed to a host as its loop would; false if nothing came.
@(private = "file")
pass_on :: proc(h: ^Host, socket: net.UDP_Socket) -> bool {
	net.set_blocking(socket, true)
	defer net.set_blocking(socket, false)
	nbio.set_socket_option(socket, .Receive_Timeout, time.Duration(500 * time.Millisecond))
	buf: [2048]byte
	n, from, err := net.recv_udp(socket, buf[:])
	if err != nil {
		return false
	}
	udp_input(h, buf[:n], address_from(from))
	return true
}

// Every answer that came to a socket, till none came for a moment.
@(private = "file")
answers :: proc(socket: net.UDP_Socket) -> (n: int) {
	nbio.set_socket_option(socket, .Receive_Timeout, time.Duration(200 * time.Millisecond))
	buf: [2048]byte
	for {
		size, _, err := net.recv_udp(socket, buf[:])
		if err != nil {
			return
		}
		n += int(size > 0 && buf[0] == 1)
	}
}

@(private = "file")
host_for_test :: proc(t: ^testing.T, h: ^Host, stun := "") -> (dir: string, ok: bool) {
	base, _ := os.temp_directory(context.temp_allocator)
	err: os.Error
	dir, err = os.make_directory_temp(base, "zsp-stun-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	if !testing.expect(t, host_init(h, {dir = dir, full = true, udp_port = 0, stun = stun})) {
		os.remove_all(dir)
		delete(dir)
		return
	}
	return dir, true
}

// A host's own request goes to another host, which answers it, and so the first learns where it is: by their sockets
// and what each hears, as their loops would have it. A request no larger than the 20 bytes of its header, as hosts
// sent before, and most clients do, is not answered, nor one a byte short of the answer.
@(test)
stun_ours_answered_and_small_ones_not :: proc(t: ^testing.T) {
	b: Host
	bdir, bok := host_for_test(t, &b)
	if !bok {
		return
	}
	defer delete(bdir)
	defer os.remove_all(bdir)
	defer host_destroy(&b)
	a: Host
	adir, aok := host_for_test(t, &a, net.endpoint_to_string({net.IP4_Loopback, b.udp.port}, context.temp_allocator))
	if !aok {
		return
	}
	defer delete(adir)
	defer os.remove_all(adir)
	defer host_destroy(&a)
	testing.expect(t, a.udp.have_stun)

	// As peer_offer asks.
	a.udp.ask = pipe.stun_request()
	a.udp.asking = true
	a.udp.asked = time.tick_now()
	net.send_udp(a.udp.socket, a.udp.ask[:], a.udp.stun)
	testing.expect(t, pass_on(&b, b.udp.socket), "b heard no request")
	testing.expect(t, pass_on(&a, a.udp.socket), "a heard no answer")
	outside, learned := a.udp.outside.?
	testing.expectf(t, learned && outside == pipe.address_v4(127, 0, 0, 1, u16(a.udp.port)) && !a.udp.asking, "a learned %v", a.udp.outside)

	// Smaller ones: the bare header, and one byte short of an IPv4 answer's 32.
	ask := pipe.stun_request()
	bare := ask
	bare[2], bare[3] = 0, 0
	for small in ([][]byte{bare[:20], ask[:31]}) {
		net.send_udp(a.udp.socket, small, a.udp.stun)
		testing.expect(t, pass_on(&b, b.udp.socket), "b heard no request")
		testing.expectf(t, !pass_on(&a, a.udp.socket), "a request of %d bytes was answered", len(small))
	}
}

// A flood of requests from one address is answered STUN_BURST times, and as many more as the time it took allows; one
// from another address meanwhile is answered.
@(test)
stun_flood_held_by_a_host :: proc(t: ^testing.T) {
	h: Host
	dir, ok := host_for_test(t, &h)
	if !ok {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	defer host_destroy(&h)
	from, err := net.make_bound_udp_socket(net.IP4_Loopback, 0)
	if !testing.expect(t, err == nil) {
		return
	}
	defer net.close(from)
	at, _ := net.bound_endpoint(from)
	ask := pipe.stun_request()
	began := time.tick_now()
	for _ in 0 ..< 2000 {
		udp_input(&h, ask[:], address_from(at))
	}
	took := time.tick_since(began)
	got := answers(from)
	most := pipe.STUN_BURST + int(took / (time.Duration(pipe.STUN_EVERY) * time.Microsecond)) + 1
	testing.expectf(t, got >= pipe.STUN_BURST && got <= most, "2000 asked in %v, %d answered (of %d to %d)", took, got, pipe.STUN_BURST, most)

	// Another sender is answered meanwhile: by IPv6, where this machine has it, whose ::1 is another sender than
	// 127.0.0.1.
	if !h.udp.have_local6 {
		return
	}
	other, oerr := net.make_bound_udp_socket(net.IP6_Loopback, 0)
	if oerr != nil {
		return
	}
	defer net.close(other)
	oat, _ := net.bound_endpoint(other)
	udp_input(&h, ask[:], address_from(oat))
	testing.expect_value(t, answers(other), 1)
}
