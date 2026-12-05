package live

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:testing"
import "core:time"
import zc "../"
import "../../host"
import "../../tests/testlog"
import "../../zsp"

@(private)
BENCH :: #config(ZSP_BENCH, false)
@(private)
BENCH_ROUNDS :: #config(ZSP_BENCH_ROUNDS, 2000)

// What the in-process client costs an embedder: a write, from write() to its being told durable (the node's Ack, after
// the store's sync), and a read, a fetch of one row by its id, from the question to the answer. One at a time, on one
// host's local space, the loop turned by the client as it waits. ./x bench client.
@(test)
bench_in_process :: proc(t: ^testing.T) {
	when !BENCH {
		return
	}
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-bench-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		os.remove_all(root)
		delete(root)
	}
	dir, _ := filepath.join({root, "device"}, context.temp_allocator)
	h: host.Host
	testing.expect(t, host.host_init(&h, {dir = dir, authenticate = credential}))
	defer host.host_destroy(&h)
	c := zc.local_space(&h, ALL)
	testing.expect(t, zc.wait_ready(c, 10 * time.Second))
	writes := make([]time.Duration, BENCH_ROUNDS)
	reads := make([]time.Duration, BENCH_ROUNDS)
	shown := make([]time.Duration, BENCH_ROUNDS)
	defer delete(shown)
	defer delete(writes)
	defer delete(reads)
	ids := make([]zc.Id, BENCH_ROUNDS)
	defer delete(ids)
	One :: struct {
		i:    int,
		id:   zc.Id,
		told: bool,
		out:  zc.Outcome,
	}
	for i in 0 ..< BENCH_ROUNDS {
		one := new(One)
		one.i = i
		start := time.tick_now()
		ok, why := zc.write(c, 1, proc(ch: ^zc.Change, data: rawptr) {
			o := (^One)(data)
			o.id = zc.insert(ch, Message, "bench", u64(o.i), {{"author", "bench"}, {"stars", f64(o.i)}})
		}, one, proc(data: rawptr, out: zc.Outcome) {
			o := (^One)(data)
			o.told, o.out = true, out
		}, one)
		shown[i] = time.tick_since(start)
		testing.expect(t, ok, why)
		zc.wait_until(c, proc(data: rawptr) -> bool {return (^One)(data).told}, one, 10 * time.Second)
		writes[i] = time.tick_since(start)
		testing.expect(t, one.out.ok, one.out.why)
		ids[i] = one.id
		free(one)
	}
	for i in 0 ..< BENCH_ROUNDS {
		start := time.tick_now()
		got, e := zc.fetch(c, {scope = 1, table = Message, filter = zc.ids(ids[i]), limit = 1}, 10 * time.Second)
		reads[i] = time.tick_since(start)
		testing.expect(t, got != nil && len(got.rows) == 1, e)
	}
	zc.close(c)
	zc.flushed(c, 10 * time.Second)
	zc.destroy(c)
	say :: proc(what: string, d: []time.Duration) {
		slice.sort(d)
		ms :: proc(d: time.Duration) -> f64 {return f64(d) / f64(time.Millisecond)}
		fmt.printfln("%s: median %.3f ms, p90 %.3f ms, p99 %.3f ms, of %d", what, ms(d[len(d) / 2]), ms(d[len(d) * 9 / 10]), ms(d[len(d) * 99 / 100]), len(d))
	}
	say("in-process write, shown here (write() returns)", shown)
	say("in-process write, to durable (the host's group commit waits SYNC_DELAY, 100 ms, to share an fsync)", writes)
	say("in-process read, a fetch by id", reads)
	_ = zsp.MAX_FRAME
}
