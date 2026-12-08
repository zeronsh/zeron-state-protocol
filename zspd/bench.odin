package main

@(require) import "core:fmt"
@(require) import "core:os"
@(require) import "core:strconv"
@(require) import "core:strings"
@(require) import "core:slice"
@(require) import "core:sys/posix"
import "core:time"
import "../host"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

// What bench/stalls.py runs zspd with, built with -define:ZSP_BENCH=true, and nothing otherwise: every procedure here
// is empty unless so built. A node so built serves "sink", which takes whatever it is told and counts it; and, as its
// environment says,
//
//   ZSP_STALL=<ms>,<every ms>   holds its loop that long, that often, as a tick that does that much work would
//   ZSP_BULK=<device>,<MiB>     calls that device's sink once a direct link to it is ready, and pours that much in
//   ZSP_CALLS=<device>,<calls>,<window>,<bytes>[+<bytes>...]
//                               calls that device's "echo" once it answers, as bench/calls.py has it: of each size,
//                               <calls> one after another, each timed, then <calls> with <window> under way at once
//                               (none, if <window> is 0);
//                               each size's said on a line of standard error after "bench calls ", and then
//                               "bench: calls over"
//
// and says, as it stops, what it did and what its loop did, as JSON on one line of standard error after "bench ". It
// serves "echo" too, which answers a call's first message with itself and ends.

BENCH :: #config(ZSP_BENCH, false)

@(private = "file")
Bench :: struct {
	using handler: host.Call_Handler,
	h:            ^host.Host,
	stall, every: time.Duration,
	stalls:       int,
	stalled:      time.Duration,
	// The bulk call this node makes.
	to:           zsp.Key32,
	total, sent:  int,
	call:         u64,
	began, ended: time.Tick, // the first byte sent, and the other side's end heard
	done:         bool,
	// What its sink was told.
	sunk:         int,
	first, last:  time.Tick,
}

@(private = "file")
bench: Bench

bench_start :: proc(h: rawptr) {
	when BENCH {
		bench.h = (^host.Host)(h)
		host.host_serve(bench.h, "sink", proc(sp: ^host.Space, call: u64, from: host.Caller, scope: zsp.Scope, first: []byte) -> (^host.Call_Handler, zsp.Call_Fault) {
			@(static) sink := host.Call_Handler {
				on_data = proc(h: ^host.Call_Handler, call: u64, bytes: []byte) -> bool {
					sink_took(len(bytes))
					return true
				},
				on_end = proc(h: ^host.Call_Handler, call: u64) {
					host.call_end((^host.Space)(h.data), call)
				},
			}
			sink.data = sp
			sink_took(len(first))
			return &sink, .Cancelled
		})
		host.host_serve(bench.h, "echo", echo_answer)
		if calls, ok := os.lookup_env("ZSP_CALLS", context.temp_allocator); ok {
			calls_start(calls)
		}
		if stall, ok := os.lookup_env("ZSP_STALL", context.temp_allocator); ok {
			ms, _, every := strings.partition(stall, ",")
			a, aok := strconv.parse_f64(ms)
			b, bok := strconv.parse_f64(every)
			if aok && bok && a > 0 && b > a {
				bench.stall, bench.every = time.Duration(a * 1e6), time.Duration(b * 1e6)
				nbio.timeout(bench.every, stall_now)
			}
		}
		if bulk, ok := os.lookup_env("ZSP_BULK", context.temp_allocator); ok {
			device, _, mib := strings.partition(bulk, ",")
			key, kok := parse_hex(device, 32)
			n, nok := strconv.parse_int(mib)
			if kok && nok && n > 0 {
				copy(bench.to[:], key)
				bench.total = n << 20
				nbio.timeout(50 * time.Millisecond, bulk_try)
			}
		}
	}
}

@(private = "file")
sink_took :: proc(n: int) {
	now := time.tick_now()
	if bench.sunk == 0 {
		bench.first = now
	}
	bench.sunk += n
	bench.last = now
}

// Holds the loop as a long tick would: busy, not asleep, as work is.
@(private = "file")
stall_now :: proc(_: ^nbio.Operation) {
	start := time.tick_now()
	for time.tick_since(start) < bench.stall {
	}
	bench.stalls += 1
	bench.stalled += time.tick_since(start)
	nbio.timeout(max(bench.every - time.tick_since(start), 0), stall_now)
}

@(private = "file")
bulk_try :: proc(_: ^nbio.Operation) {
	h := bench.h
	if len(h.spaces) == 0 || !host.host_linked(h.spaces[0], bench.to) {
		nbio.timeout(50 * time.Millisecond, bulk_try)
		return
	}
	bench.on_room = proc(_: ^host.Call_Handler, _: u64) {bulk_fill()}
	bench.on_end = proc(_: ^host.Call_Handler, _: u64) {
		bench.done = true
		bench.ended = time.tick_now()
		say(os.stderr, "bench: bulk over\n") // for whoever waits for it
	}
	bench.on_fault = proc(_: ^host.Call_Handler, _: u64, _: zsp.Call_Fault) {bench.done = true}
	bench.call = host.host_call(h.spaces[0], bench.to, 1, "sink", nil, &bench.handler, 6)
	if bench.call == 0 {
		nbio.timeout(50 * time.Millisecond, bulk_try)
		return
	}
	bench.began = time.tick_now()
	bulk_fill()
}

@(private = "file")
bulk_fill :: proc() {
	@(static) zeros: [64 << 10]byte
	sp := bench.h.spaces[0]
	for bench.sent < bench.total {
		n := min(bench.total - bench.sent, host.call_room(sp, bench.call), len(zeros))
		if n <= 0 || !host.call_send(sp, bench.call, zeros[:n]) {
			return
		}
		bench.sent += n
	}
	host.call_end(sp, bench.call)
}

bench_report :: proc(h: ^host.Host) {
	when BENCH {
		ms :: proc(d: time.Duration) -> f64 {return f64(d) / f64(time.Millisecond)}
		direct, direct_lost, relayed, relayed_lost := host.host_link_packets(h)
		ticks := host.host_ticks_json(context.temp_allocator)
		line := fmt.tprintf(
			`bench {{"stalls":%d,"stalled_ms":%.3f,"bulk":{{"sent":%d,"ms":%.3f,"done":%v},"sink":{{"bytes":%d,"ms":%.3f},"packets":{{"direct":%d,"direct_lost":%d,"relayed":%d,"relayed_lost":%d},"loop":%s}}`,
			bench.stalls, ms(bench.stalled),
			bench.sent, ms(time.tick_diff(bench.began, bench.ended)) if bench.done else 0, bench.done,
			bench.sunk, ms(time.tick_diff(bench.first, bench.last)),
			direct, direct_lost, relayed, relayed_lost,
			ticks if ticks != "" else "null",
		)
		say(os.stderr, line, "\n")
	}
}

// "echo": a call's first message, said back, and the call ended.
@(private = "file")
echo_answer :: proc(sp: ^host.Space, call: u64, from: host.Caller, scope: zsp.Scope, first: []byte) -> (^host.Call_Handler, zsp.Call_Fault) {
	@(static) done: host.Call_Handler // nothing more is waited for: the caller's End lets the call go
	host.call_send(sp, call, first)
	host.call_end(sp, call)
	return &done, .Cancelled
}

// Each call timed by a clock read through the C library, from the vDSO, as bench/calls/main.odin's is: core:time's is a
// system call each time on Linux, and would add some 0.8 µs to each.
@(private = "file")
calls_tick :: proc "contextless" () -> time.Tick {
	when ODIN_OS == .Linux {
		ts: posix.timespec
		posix.clock_gettime(posix.Clock(4), &ts) // CLOCK_MONOTONIC_RAW, core:time's
		return {_nsec = i64(ts.tv_sec) * 1e9 + i64(ts.tv_nsec)}
	} else {
		return time.tick_now()
	}
}

@(private = "file")
calls_since :: proc "contextless" (start: time.Tick) -> time.Duration {
	return time.tick_diff(start, calls_tick())
}

// The calls ZSP_CALLS makes: to another device's "echo", through whatever path there is to it (a relay, run with
// --no-udp), as bench/calls.py has it.
@(private = "file")
Calls :: struct {
	using handler: host.Call_Handler,
	to:        zsp.Key32,
	count:     int,
	window:    int,
	sizes:     [dynamic]int,
	size_at:   int,
	phase:     enum {
		Probe, // until one is answered
		Warm,
		Sequential,
		Pipelined,
	},
	payload:   []byte,
	started:   int, // of this phase
	done:      int,
	call_at:   time.Tick, // the call under way, one at a time
	began:     time.Tick, // the phase
	samples:   [dynamic]time.Duration,
	sequential: time.Duration, // all of them, one after another
	faults:    int,
}

@(private = "file")
calls: Calls

@(private = "file")
calls_start :: proc(spec: string) {
	parts := strings.split(spec, ",", context.temp_allocator)
	if len(parts) != 4 {
		say(os.stderr, "bench: ZSP_CALLS is <device>,<calls>,<window>,<bytes>[+<bytes>...]\n")
		return
	}
	key, kok := parse_hex(parts[0], 32)
	n, nok := strconv.parse_int(parts[1])
	w, wok := strconv.parse_int(parts[2])
	if !kok || !nok || !wok || n <= 0 || w < 0 {
		say(os.stderr, "bench: ZSP_CALLS makes no sense\n")
		return
	}
	copy(calls.to[:], key)
	calls.count, calls.window = n, w
	sizes := parts[3]
	for s in strings.split_iterator(&sizes, "+") {
		b, ok := strconv.parse_int(s)
		if ok && b > 0 && b <= zsp.CALL_WINDOW {
			append(&calls.sizes, b)
		}
	}
	calls.data = &calls
	calls.on_data = proc(h: ^host.Call_Handler, call: u64, bytes: []byte) -> bool {
		if len(bytes) != len(calls.payload) {
			calls.faults += 1
		}
		return true
	}
	calls.on_end = proc(h: ^host.Call_Handler, call: u64) {calls_answered()}
	calls.on_fault = proc(h: ^host.Call_Handler, call: u64, f: zsp.Call_Fault) {
		if calls.phase == .Probe {
			nbio.timeout(50 * time.Millisecond, proc(_: ^nbio.Operation) {calls_next()})
			return
		}
		calls.faults += 1
		calls_answered()
	}
	calls_phase(.Probe)
	nbio.timeout(50 * time.Millisecond, proc(_: ^nbio.Operation) {calls_next()})
}

@(private = "file")
calls_phase :: proc(phase: type_of(calls.phase)) {
	calls.phase = phase
	calls.started, calls.done = 0, 0
	clear(&calls.samples)
	size := calls.sizes[calls.size_at] if calls.size_at < len(calls.sizes) else 16
	delete(calls.payload)
	calls.payload = make([]byte, size)
	for &b, i in calls.payload {
		b = byte(i)
	}
	calls.began = calls_tick()
}

// Begins the next call: false if none can be made now.
@(private = "file")
calls_next :: proc() -> bool {
	h := bench.h
	if len(h.spaces) == 0 {
		nbio.timeout(50 * time.Millisecond, proc(_: ^nbio.Operation) {calls_next()})
		return false
	}
	sp := h.spaces[0]
	calls.call_at = calls_tick()
	call := host.host_call(sp, calls.to, 1, "echo", calls.payload, &calls.handler)
	if call == 0 {
		if calls.phase == .Probe {
			nbio.timeout(50 * time.Millisecond, proc(_: ^nbio.Operation) {calls_next()})
		}
		return false
	}
	host.call_end(sp, call)
	calls.started += 1
	return true
}

@(private = "file")
calls_answered :: proc() {
	calls.done += 1
	switch calls.phase {
	case .Probe:
		calls_phase(.Warm)
		calls_next()
	case .Warm:
		if calls.done >= 1000 {
			calls_phase(.Sequential)
		}
		calls_next()
	case .Sequential:
		append(&calls.samples, calls_since(calls.call_at))
		if calls.done < calls.count {
			calls_next()
			return
		}
		calls.sequential = calls_since(calls.began)
		if calls.window == 0 {
			calls_said(0) // none kept under way at once, as when profiling those one after another
			return
		}
		samples := slice.clone(calls.samples[:], context.temp_allocator)
		calls_phase(.Pipelined)
		append(&calls.samples, ..samples)
		for calls.started < min(calls.window, calls.count) && calls_next() {
		}
	case .Pipelined:
		if calls.started < calls.count {
			calls_next()
		}
		if calls.done < calls.count {
			return
		}
		calls_said(calls_since(calls.began))
	}
}

// Says what one size's calls took, and goes on to the next.
@(private = "file")
calls_said :: proc(pipelined: time.Duration) {
	d := calls.samples[:]
	slice.sort(d)
	us :: proc(d: time.Duration) -> f64 {return f64(d) / f64(time.Microsecond)}
	at :: proc(d: []time.Duration, p: f64) -> time.Duration {return d[min(int(f64(len(d)) * p), len(d) - 1)]}
	say(os.stderr, fmt.tprintf(
		`bench calls {{"size":%d,"n":%d,"p50":%.2f,"p90":%.2f,"p99":%.2f,"max":%.2f,"seq_per_s":%.0f,"pipe_per_s":%.0f,"window":%d,"faults":%d}}`,
		len(calls.payload), len(d), us(at(d, 0.5)), us(at(d, 0.9)), us(at(d, 0.99)), us(d[len(d) - 1]),
		f64(calls.count) / time.duration_seconds(calls.sequential), f64(calls.count) / time.duration_seconds(pipelined) if pipelined > 0 else 0,
		calls.window, calls.faults,
	), "\n")
	calls.size_at += 1
	if calls.size_at < len(calls.sizes) {
		calls_phase(.Warm)
		calls_next()
		return
	}
	say(os.stderr, "bench: calls over\n")
}
