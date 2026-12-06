package host

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// What the event loop's timers give on this machine, run by `./x bench timers` (a test that does nothing otherwise):
// - how late a timeout fires, and how late a tick asked to wait returns (as host_run waits for its next deadline);
// - what a loop waiting with nothing due costs, and one whose one deadline is far: wakeups and CPU;
// - how long a lone message waits to be acknowledged: its receiver's ACK_DELAY is a timer.

@(private = "file")
TIMER_SAMPLES :: 200

@(test)
bench_timers :: proc(t: ^testing.T) {
	when !BENCH {
		return
	}
	context.allocator = runtime.heap_allocator()
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	fmt.eprintln("\n  what                                    late by: median    90th    99th     max (ms)")
	late := make([dynamic]time.Duration, 0, TIMER_SAMPLES)
	defer delete(late)
	waits := []time.Duration{250 * time.Microsecond, time.Millisecond, 2 * time.Millisecond, 5 * time.Millisecond, 20 * time.Millisecond}
	for d in waits {
		clear(&late)
		for _ in 0 ..< TIMER_SAMPLES {
			fired: time.Tick
			start := time.tick_now()
			nbio.timeout_poly(d, &fired, proc(_: ^nbio.Operation, fired: ^time.Tick) {fired^ = time.tick_now()})
			for fired == {} {
				testing.expect(t, nbio.tick() == nil)
			}
			append(&late, time.tick_diff(start, fired) - d)
		}
		row(fmt.tprintf("a timeout of %v fires", d), late[:])
	}
	waiting := nbio.timeout(time.Hour, proc(_: ^nbio.Operation) {}) // so that a tick waits on the system
	for d in waits {
		clear(&late)
		for _ in 0 ..< TIMER_SAMPLES {
			start := time.tick_now()
			testing.expect(t, nbio.tick(d) == nil)
			append(&late, time.tick_since(start) - d)
		}
		row(fmt.tprintf("a tick of %v returns", d), late[:])
	}
	nbio.remove(waiting)
	_ = nbio.tick(0)

	fmt.eprintln("\n  a loop waiting, 5 s                     wakeups a second   CPU of its thread a second")
	for far in ([]bool{false, true}) {
		wakes, cpu := idle(t, far)
		fmt.eprintfln("  %-40s%8.1f              %8.3f ms", "with a deadline an hour away" if far else "with nothing due", wakes, cpu)
	}

	acked(t)
}

@(private = "file")
row :: proc(what: string, late: []time.Duration) {
	fmt.eprintfln("  %-40s%14.3f %7.3f %7.3f %7.3f", what, percentile(late, 50), percentile(late, 90), percentile(late, 99), percentile(late, 100))
}

// A loop on a thread of its own with a read under way and nothing due (or, `far`, a timeout an hour away), left to
// wait 5 s: how often it woke, and what its thread spent meanwhile.
@(private = "file")
idle :: proc(t: ^testing.T, far: bool) -> (wakes_a_second, cpu_ms_a_second: f64) {
	Idler :: struct {
		far:                  bool,
		at:                   net.Endpoint,
		ready, failed, heard: bool,
		ticks:                int,
		cpu:                  time.Duration, // of its thread, since it was ready
	}
	i := Idler{far = far}
	idler := thread.create_and_start_with_poly_data(&i, proc(i: ^Idler) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&i.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		socket, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&i.failed, true)
			return
		}
		defer net.close(socket)
		i.at, _ = net.bound_endpoint(socket)
		buf: [16]byte
		nbio.recv_poly(socket, {buf[:]}, i, proc(_: ^nbio.Operation, i: ^Idler) {sync.atomic_store(&i.heard, true)})
		later: ^nbio.Operation
		if i.far {
			later = nbio.timeout(time.Hour, proc(_: ^nbio.Operation) {})
		}
		_ = nbio.tick(0)
		cpu := thread_cpu()
		sync.atomic_store(&i.ready, true)
		for !sync.atomic_load(&i.heard) {
			if nbio.tick() != nil {
				sync.atomic_store(&i.failed, true)
				break
			}
			sync.atomic_add(&i.ticks, 1)
		}
		i.cpu = thread_cpu() - cpu
		if later != nil {
			nbio.remove(later)
			_ = nbio.tick(0)
		}
	}, init_context = context)
	for !sync.atomic_load(&i.ready) && !sync.atomic_load(&i.failed) {
		time.sleep(time.Millisecond)
	}
	start := time.tick_now()
	time.sleep(5 * time.Second)
	woke := sync.atomic_load(&i.ticks)
	took := time.tick_since(start)
	if sender, err := net.make_unbound_udp_socket(.IP4); err == nil {
		net.send_udp(sender, {1}, i.at)
		net.close(sender)
	}
	thread.join(idler)
	thread.destroy(idler)
	testing.expect(t, !i.failed)
	s := time.duration_seconds(took)
	return f64(woke) / s, time.duration_milliseconds(i.cpu) / s // the CPU of the wakeup that ends it too, at most
}

// A lone small message, over UDP, from when it is sent until its link has nothing in flight: the receiver acknowledges
// a lone packet ACK_DELAY after it came, by a timer, if nothing else of its goes back sooner.
@(private = "file")
acked :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = true))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = true))
	host_serve(&w.hosts[2], "sink", bench_sink)
	handler: Call_Handler
	sp := world_space(&w, 1)
	call := host_call(sp, w.keys[2].device, 1, "sink", nil, &handler)
	if !testing.expect(t, call != 0) {
		return
	}
	quiet :: proc(w: ^World, _: rawptr) -> bool {
		for &h in w.hosts[:w.count] {
			for p in h.udp.links {
				for l in ([]^pipe.Link{p.link, p.answer}) {
					if l != nil && l.in_flight > 0 {
						return false
					}
				}
			}
		}
		return true
	}
	took := make([dynamic]time.Duration, 0, TIMER_SAMPLES)
	defer delete(took)
	msg: [64]byte
	for _ in 0 ..< TIMER_SAMPLES {
		testing.expect(t, world_run(&w, quiet))
		start := time.tick_now()
		testing.expect(t, call_send(sp, call, msg[:]))
		testing.expect(t, world_run(&w, quiet))
		append(&took, time.tick_since(start))
	}
	call_end(sp, call)
	world_run(&w, nobody_left)
	fmt.eprintfln("\n  a lone message acknowledged after %.3f ms median, %.3f at the 90th, %.3f at the 99th (ACK_DELAY %v)", percentile(took[:], 50), percentile(took[:], 90), percentile(took[:], 99), time.Duration(pipe.ACK_DELAY) * time.Microsecond)
}
