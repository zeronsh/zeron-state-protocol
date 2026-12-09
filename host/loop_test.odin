package host

import "core:net"
import "core:testing"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(test)
loop_gives_what_it_held_back :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	listener, err := net.listen_tcp({net.IP4_Loopback, 0}, 4096)
	testing.expect(t, err == nil)
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)
	IDLE :: 300 when ODIN_OS == .Linux else 60
	idle, accepted: [IDLE]net.TCP_Socket
	polls: [IDLE]^nbio.Operation
	for &s, i in idle {
		s, err = net.dial_tcp(at)
		testing.expect(t, err == nil)
		accepted[i], _, _ = net.accept_tcp(listener)
	}
	defer for s, i in idle {
		net.close(s)
		net.close(accepted[i])
	}
	for s, i in idle {
		polls[i] = nbio.poll_poly(s, .Receive, &polls[i], proc(op: ^nbio.Operation, p: ^^nbio.Operation) {
			p^ = nil
		})
	}
	defer for p in polls {
		if p != nil {
			nbio.remove(p)
		}
	}
	Dial :: struct {
		done: bool,
		err:  net.Network_Error,
	}
	d: Dial
	nbio.dial_poly(at, &d, proc(op: ^nbio.Operation, d: ^Dial) {
		d.done, d.err = true, op.dial.err
		if op.dial.err == nil {
			net.close(op.dial.socket)
		}
	})
	start := time.tick_now()
	for !d.done && time.tick_since(start) < 20 * time.Second {
		wait := 25 * time.Second
		if loop_held_back() {
			wait = 0
		}
		testing.expect(t, nbio.tick(wait) == nil)
	}
	testing.expectf(t, d.done && d.err == nil, "the dial was not made (%v, after %v): what was held back waited for a wake", d.err, time.tick_since(start))
	for _ in 0 ..< 3 {
		nbio.tick(0)
	}
}
