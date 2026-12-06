package host

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import "../zsp"

// What writing the log costs the loop, and what it gives, on this machine's disk: run by `./x bench log`; a test that
// does nothing otherwise.
//
// Paced: a small edit (130 bytes) committed every 50 ms, as one typing makes them, with the host syncing as it does
// (SYNC_DELAY); each turn that writes it timed, from the commit to the end of the settle that hands it to the disk, and
// how long each took to be durable. A turn that writes the log on Windows waits for a flush of it under way: here it is
// counted as over 5, 10 and 20 ms. Then as fast as the loop goes: 64 commits of 1 KB a turn, until so many megabytes
// are durable; their throughput, the longest turn, and what the process used.

BENCH_LOG_WRITES :: #config(ZSP_BENCH_LOG_WRITES, 1000)
BENCH_LOG_MB :: #config(ZSP_BENCH_LOG_MB, 256)

@(test)
bench_log :: proc(t: ^testing.T) {
	when !BENCH {
		return
	}
	// With what zspd allocates with, not the test runner's, which keeps what is freed out of turn until all after it is.
	context.allocator = runtime.heap_allocator()
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-bench-log-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, full = true, no_local = true}))
	defer host_destroy(&h)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := space_open(&h, space)
	st := &sp.node.store
	stamp := u64(1)
	commit :: proc(st: ^zsp.Store, stamp: ^u64, body: []byte) {
		zsp.store_commit(st, {{row = {1, stamp^}, slot = 16, kind = .Value, stamp = {stamp^, 1}, body = body}})
		stamp^ += 1
	}

	// Paced.
	small: [130]byte
	turns := make([]time.Duration, BENCH_LOG_WRITES)
	durable := make([]time.Duration, BENCH_LOG_WRITES)
	ends := make([]u64, BENCH_LOG_WRITES)
	began := make([]time.Tick, BENCH_LOG_WRITES)
	defer delete(turns)
	defer delete(durable)
	defer delete(ends)
	defer delete(began)
	PACE :: 50 * time.Millisecond
	told := 0
	see :: proc(st: ^zsp.Store, upto: int, told: ^int, ends: []u64, began: []time.Tick, durable: []time.Duration) {
		for told^ < upto && st.synced >= ends[told^] {
			durable[told^] = time.tick_since(began[told^])
			told^ += 1
		}
	}
	for i in 0 ..< BENCH_LOG_WRITES {
		began[i] = time.tick_now()
		commit(st, &stamp, small[:])
		ends[i] = zsp.store_tail(st)
		testing.expect(t, host_turn(&h, 0))
		turns[i] = time.tick_since(began[i])
		for time.tick_since(began[i]) < PACE {
			testing.expect(t, host_turn(&h, PACE - time.tick_since(began[i])))
			see(st, i + 1, &told, ends, began, durable)
		}
	}
	for wait := time.tick_now(); told < BENCH_LOG_WRITES && time.tick_since(wait) < 10 * time.Second; {
		testing.expect(t, host_turn(&h, 5 * time.Millisecond))
		see(st, BENCH_LOG_WRITES, &told, ends, began, durable)
	}
	testing.expect_value(t, told, BENCH_LOG_WRITES)
	over: [3]int
	for d in turns {
		over[0] += int(d > 5 * time.Millisecond)
		over[1] += int(d > 10 * time.Millisecond)
		over[2] += int(d > 20 * time.Millisecond)
	}
	fmt.printfln("paced: %d writes of %d bytes every %v; the turn writing each: median %.3f ms, p99 %.3f ms, longest %.3f ms; over 5 ms %d, over 10 ms %d, over 20 ms %d; durable after: median %.1f ms, p99 %.1f ms, longest %.1f ms",
		BENCH_LOG_WRITES, len(small), PACE, percentile(turns, 50), percentile(turns, 99), percentile(turns, 100), over[0], over[1], over[2],
		percentile(durable, 50), percentile(durable, 99), percentile(durable, 100))

	// As fast as the loop goes.
	body := make([]byte, 1000)
	defer delete(body)
	crypto.rand_bytes(body)
	total := u64(BENCH_LOG_MB) << 20
	from := zsp.store_tail(st)
	before, cpu := usage(), thread_cpu()
	start := time.tick_now()
	longest: time.Duration
	for zsp.store_tail(st) - from < total {
		turn := time.tick_now()
		for _ in 0 ..< 64 {
			commit(st, &stamp, body)
		}
		testing.expect(t, host_turn(&h, 0))
		longest = max(longest, time.tick_since(turn))
	}
	written := time.tick_since(start)
	for wait := time.tick_now(); zsp.store_unsynced(st) && time.tick_since(wait) < 60 * time.Second; {
		testing.expect(t, host_turn(&h, 5 * time.Millisecond))
	}
	took := time.tick_since(start)
	after, cpu_after := usage(), thread_cpu()
	testing.expect(t, !zsp.store_unsynced(st) && !st.failed)
	mb := f64(zsp.store_tail(st) - from) / f64(1 << 20)
	fmt.printfln("flat out: %.0f MB in commits of %d bytes, 64 a turn: written by the loop in %.2f s, durable in %.2f s (%.1f MB/s); longest turn %.1f ms; CPU %.2f s, the loop's %.2f s; most resident %.0f MB",
		mb, len(body), time.duration_seconds(written), time.duration_seconds(took), mb / time.duration_seconds(took), f64(longest) / f64(time.Millisecond),
		time.duration_seconds(after.cpu - before.cpu), time.duration_seconds(cpu_after - cpu), f64(after.rss) / f64(1 << 20))
}
