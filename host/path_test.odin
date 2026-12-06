package host

import "core:net"
import "core:testing"
import "core:time"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

@(private = "file")
sunk_here: int

@(private = "file")
sink_here :: proc(sp: ^Space, call: u64, from: Caller, scope: zsp.Scope, first: []byte) -> (^Call_Handler, zsp.Call_Fault) {
	@(static) sink := Call_Handler {
		on_data = proc(h: ^Call_Handler, call: u64, bytes: []byte) -> bool {
			sunk_here += len(bytes)
			return true
		},
		on_end = proc(h: ^Call_Handler, call: u64) {
			call_end((^Space)(h.data), call)
		},
	}
	sink.data = sp
	sunk_here += len(first)
	return &sink, .Cancelled
}

// Someone on the path rewrites where one of B's packets came from, to a third party's address. The packet is B's own,
// sealed, and new, so A takes it in; but A sends that address only a check and what that packet earned it, three times
// itself, rather than all it has for B; goes back to B, which the check never reaching B leaves unproven; and B gets all.
// Before, A sent there everything until B was next heard, and B, hearing nothing, said nothing.
@(test)
a_link_goes_only_where_it_is_proven_to_reach :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = true))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = true))
	host_serve(&w.hosts[2], "sink", sink_here)
	sp := world_space(&w, 1)
	handler: Call_Handler
	call := host_call(sp, w.keys[2].device, 1, "sink", nil, &handler)
	if !testing.expect(t, call != 0) {
		return
	}
	peer :: proc(h: ^Host, device: zsp.Key32) -> ^Peer {
		for p in h.udp.links {
			if p.device == device && p.session != nil {
				return p
			}
		}
		return nil
	}
	a, b := peer(&w.hosts[1], w.keys[2].device), peer(&w.hosts[2], w.keys[1].device)
	if !testing.expect(t, a != nil && b != nil) {
		return
	}
	real := a.path.address
	victim, err := net.make_bound_udp_socket(net.IP4_Loopback, 0)
	testing.expect(t, err == nil)
	defer net.close(victim)
	net.set_blocking(victim, false)
	at, _ := net.bound_endpoint(victim)

	buf: [pipe.PACKET_MAX]byte
	b.link.want_probe = true // a Ping, of B's own
	rewritten := pipe.link_output(b.link, buf[:], now_us())
	size := len(rewritten)
	testing.expect(t, size > 0)
	udp_input(&w.hosts[1], rewritten, address_from(at))
	sunk_here = 0
	msg: [16 << 10]byte
	sent := 0
	for _ in 0 ..< 32 {
		if call_send(sp, call, msg[:]) {
			sent += len(msg)
		}
		world_run(&w, proc(_: ^World, _: rawptr) -> bool {return false}, nil, 20 * time.Millisecond)
	}
	all := proc(w: ^World, sent: rawptr) -> bool {return sunk_here >= (^int)(sent)^}
	testing.expectf(t, world_run(&w, all, &sent, 10 * time.Second), "B got %v of %v", sunk_here, sent)
	there := 0
	for {
		got: [pipe.PACKET_MAX]byte
		n, _, rerr := net.recv_udp(victim, got[:])
		if rerr != nil || n <= 0 {
			break
		}
		there += n
	}
	testing.expectf(t, there <= 3 * size, "%v bytes sent where one packet of %v came from", there, size)
	testing.expectf(t, a.path.address == real && a.path.trusted, "the link is at %v, trusted %v, not %v", a.path.address, a.path.trusted, real)
	call_end(sp, call)
	world_run(&w, nobody_left)
	_ = nbio.tick(0)
}
