package host

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import "../nbio"
import "../tests/testlog"

// What it costs a loop to take a burst of readiness from many sockets at once, each of whose callbacks asks for the next
// at once, as a node's streams and links do: N sockets polled, a datagram sent to each, and the loop ticked until every
// poll has been called back and polled again. On Linux each poll again is an entry of io_uring's ring, and a burst of
// more than the ring holds (ODIN_NBIO_QUEUE_SIZE, 2048 unless this build says otherwise) overflows it. Run by
// `./x bench ring`; a test that does nothing otherwise.
@(test)
bench_ring :: proc(t: ^testing.T) {
	when !BENCH {
		return
	}
	context.allocator = runtime.heap_allocator()
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	RING :: #config(ODIN_NBIO_QUEUE_SIZE, 2048)
	fmt.eprintfln("\n  ring of %d; each row the median of 20 bursts", RING)
	fmt.eprintln("  sockets    a burst took     CPU of the loop      ticks   the ring said full")
	sender, serr := net.make_unbound_udp_socket(.IP4)
	if !testing.expect(t, serr == nil) {
		return
	}
	defer net.close(sender)
	Burst :: struct {
		heard: int,
	}
	for n in ([]int{512, 1024, 2000, 2048, 2100, 3000, 4096, 8192}) {
		sockets := make([]net.UDP_Socket, n)
		ats := make([]net.Endpoint, n)
		polls := make([]^nbio.Operation, n)
		defer delete(sockets)
		defer delete(ats)
		defer delete(polls)
		b: Burst
		buf: [16]byte
		for i in 0 ..< n {
			socket, err := nbio.create_udp_socket(.IP4)
			if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
				return
			}
			sockets[i] = socket
			ats[i], _ = net.bound_endpoint(socket)
		}
		Slot :: struct {
			b:      ^Burst,
			socket: net.UDP_Socket,
			poll:   ^^nbio.Operation,
			buf:    []byte,
		}
		slots := make([]Slot, n)
		defer delete(slots)
		on_ready :: proc(op: ^nbio.Operation, s: ^Slot) {
			// Read what came, and poll again at once, as a stream does.
			net.recv_udp(s.socket, s.buf)
			s.b.heard += 1
			s.poll^ = nbio.poll_poly(s.socket, .Receive, s, on_ready)
		}
		for i in 0 ..< n {
			slots[i] = {&b, sockets[i], &polls[i], buf[:]}
			polls[i] = nbio.poll_poly(sockets[i], .Receive, &slots[i], on_ready)
		}
		_ = nbio.tick(0)
		took := make([]time.Duration, 20, context.temp_allocator)
		cpu := make([]time.Duration, 20, context.temp_allocator)
		ticks := make([]time.Duration, 20, context.temp_allocator)
		full_before := strings.count(testlog.kept(&heard), "the ring is full")
		for r in 0 ..< 20 {
			for at in ats {
				net.send_udp(sender, {1}, at)
			}
			time.sleep(20 * time.Millisecond) // all of them there before the loop looks
			b.heard = 0
			start, c0 := time.tick_now(), thread_cpu()
			k := 0
			for b.heard < n && time.tick_since(start) < 10 * time.Second {
				testing.expect(t, nbio.tick() == nil)
				k += 1
			}
			took[r], cpu[r], ticks[r] = time.tick_since(start), thread_cpu() - c0, time.Duration(k)
		}
		full := strings.count(testlog.kept(&heard), "the ring is full") - full_before
		fmt.eprintfln("  %7d  %10.3f ms  %12.3f ms  %9d   %d times in 20", n, percentile(took, 50), percentile(cpu, 50), int(percentile(ticks, 50) * 1e6), full)
		for p in polls {
			nbio.remove(p)
		}
		for nbio.num_waiting() > 0 {
			_ = nbio.tick(10 * time.Millisecond)
		}
		for s in sockets {
			net.close(s)
		}
		free_all(context.temp_allocator)
	}
}
