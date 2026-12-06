package live

// How the in-process client and its host turn the loop together: what one turn must send, what may not turn it again,
// and what is left of a client once there is no loop to turn.

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import zc "../"
import "../../host"
import "../../tests/testlog"

@(private)
Layout := zc.Table{zc.string_column("panel", 16)}

@(private)
expect_flushed :: proc(t: ^testing.T, c: ^zc.Client, loc := #caller_location) {
	ok, why := zc.flushed(c, 10 * time.Second)
	testing.expectf(t, ok, "not flushed: %s", why, loc = loc)
}

// A host of its own, in a directory of its own, without `full`: as an embedder's.
@(private)
Lone :: struct {
	root: string,
	dir:  string,
	h:    host.Host,
}

@(private)
lone_init :: proc(t: ^testing.T, l: ^Lone) -> bool {
	base, _ := os.temp_directory(context.temp_allocator)
	err: os.Error
	l.root, err = os.make_directory_temp(base, "zsp-turns-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return false
	}
	l.dir, _ = filepath.join({l.root, "device"}, context.allocator)
	return testing.expect(t, host.host_init(&l.h, {dir = l.dir, authenticate = credential}))
}

@(private)
lone_destroy :: proc(l: ^Lone) {
	os.remove_all(l.root)
	delete(l.root)
	delete(l.dir)
}

// A turn as an embedder's loop might take it: waiting up to 3 s for something to come, whatever the client would wait.
@(private)
slow_turn :: proc(data: rawptr, _: time.Duration) -> bool {
	return host.host_turn((^host.Host)(data), 3 * time.Second)
}

// All a turn gives the local clients in this process to say goes to them that turn, whichever pipe was opened first:
// a call to a method served by the first, from the second, and a row the second writes into the first's window, come
// at once, though the loop would wait 3 s for anything else to wake it, and the host's sync is 100 ms off.
@(test)
pipes_say_all_a_turn_gives :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	l := new(Lone)
	defer free(l)
	if !lone_init(t, l) {
		return
	}
	defer lone_destroy(l)
	defer host.host_destroy(&l.h)
	first := zc.local_space(&l.h, ALL)
	second := zc.local_space(&l.h, ALL)
	zc.turn_with(first, slow_turn, &l.h)
	zc.turn_with(second, slow_turn, &l.h)
	testing.expect(t, zc.wait_ready(first, 10 * time.Second))
	testing.expect(t, zc.wait_ready(second, 10 * time.Second))

	_, err := zc.serve(first, 1, "echo", proc(_: rawptr, call: ^zc.Call, first: []byte) {
		zc.call_send(call, first)
		zc.call_finish(call)
	})
	testing.expect(t, err == "", err)
	expect_flushed(t, first) // the offer is had: what follows is ordered after it
	start := time.tick_now()
	answer, fault, ok := zc.request(second, zc.me(first).id, 1, "echo", transmute([]byte)string("ping"), 10 * time.Second)
	took := time.tick_since(start)
	testing.expectf(t, ok && string(answer) == "ping", "no answer: %v", fault)
	testing.expectf(t, took < 500 * time.Millisecond, "the answer took %v", took)
	delete(answer)

	Seen :: struct {
		rows:   int,
		status: zc.Status,
	}
	seen := new(Seen)
	defer free(seen)
	w := zc.window(first, {scope = 1, list = "layout", table = Layout}, proc(data: rawptr, s: ^zc.State) {
		seen := (^Seen)(data)
		seen.rows, seen.status = len(s.rows), s.status
	}, seen)
	testing.expect(t, zc.wait_until(first, proc(data: rawptr) -> bool {return (^Seen)(data).status == .Ready}, seen, 10 * time.Second))
	start = time.tick_now()
	ok, err = zc.write(second, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Layout, "layout", 1, {{"panel", "left"}})
	})
	testing.expect(t, ok, err)
	testing.expect(t, zc.wait_until(first, proc(data: rawptr) -> bool {return (^Seen)(data).rows == 1}, seen, 10 * time.Second))
	took = time.tick_since(start)
	testing.expectf(t, took < 50 * time.Millisecond, "the row showed in %v: as the sync woke the loop, not as it was written", took)
	zc.window_stop(w)

	for c in ([]^zc.Client{first, second}) {
		zc.close(c)
		expect_flushed(t, c)
		zc.destroy(c)
	}
}

// A client told something within a turn of its host's loop may not turn it again by waiting on another client of the
// same host: the wait gives up at once, and the turn it is told within goes on, unharmed, as does the client.
@(test)
waiting_within_a_turn_turns_nothing :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	l := new(Lone)
	defer free(l)
	if !lone_init(t, l) {
		return
	}
	defer lone_destroy(l)
	defer host.host_destroy(&l.h)
	b := zc.local_space(&l.h, ALL)
	testing.expect(t, zc.wait_ready(b, 10 * time.Second))
	Within :: struct {
		b:        ^zc.Client,
		fired:    bool,
		answered: bool,
		took:     time.Duration,
		flushed:  bool,
		why:      string,
	}
	x := new(Within)
	defer free(x)
	x.b = b
	a := zc.local_space(&l.h, ALL)
	zc.on(a, .Status, proc(data: rawptr, a: ^zc.Client) {
		x := (^Within)(data)
		if x.fired || !a.ready {
			return
		}
		x.fired = true
		zc.drop_pipe(a) // its pipe let go of, within the turn that is telling it
		start := time.tick_now()
		got, _ := zc.fetch(x.b, {scope = 1, table = Layout, filter = zc.in_list("layout")}, time.Second)
		x.took = time.tick_since(start)
		x.answered = got != nil && got.status == .Ready
		x.flushed, x.why = zc.flushed(x.b, time.Second) // nor waited for, and nothing given up on
	}, x)
	testing.expect(t, zc.wait_until(a, proc(data: rawptr) -> bool {return (^Within)(data).fired}, x, 10 * time.Second))
	testing.expect(t, !x.answered)
	testing.expectf(t, x.took < 100 * time.Millisecond, "the wait within a turn took %v", x.took)
	testing.expect(t, !x.flushed && strings.contains(x.why, "nothing is given up"), x.why)
	testing.expect(t, zc.wait_ready(a, 10 * time.Second)) // and dialled again
	got, err := zc.fetch(b, {scope = 1, table = Layout, filter = zc.in_list("layout")}, 10 * time.Second)
	testing.expect(t, got != nil && got.status == .Ready, err)
	for c in ([]^zc.Client{a, b}) {
		zc.close(c)
		expect_flushed(t, c)
		zc.destroy(c)
	}
}

// What a write's outcome is once its host is let go of before its client: told, and at once, and the client let go of
// after, safely.
@(test)
host_let_go_of_first :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	l := new(Lone)
	defer free(l)
	if !lone_init(t, l) {
		return
	}
	defer lone_destroy(l)
	c := zc.local_space(&l.h, ALL)
	testing.expect(t, zc.wait_ready(c, 10 * time.Second))
	Told :: struct {
		told: bool,
		out:  zc.Outcome,
	}
	told := new(Told)
	defer free(told)
	ok, err := zc.write(c, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Layout, "layout", 1, {{"panel", "left"}})
	}, nil, proc(data: rawptr, out: zc.Outcome) {
		t := (^Told)(data)
		t.told, t.out = true, out
	}, told)
	testing.expect(t, ok, err)
	host.host_destroy(&l.h)
	start := time.tick_now()
	flushed, why := zc.flushed(c, time.Second)
	took := time.tick_since(start)
	testing.expect(t, !flushed)
	testing.expectf(t, took < 100 * time.Millisecond, "flushed took %v, with no loop to wait on", took)
	testing.expect(t, told.told && !told.out.ok, "the write was never told")
	testing.expect(t, strings.contains(told.out.why, "the host went"), told.out.why)
	testing.expect(t, !zc.turn(c))
	zc.close(c)
	ok, why = zc.flushed(c, time.Second)
	testing.expect(t, !ok, why)
	zc.destroy(c)
}

// Once its host has stopped, a client's waits give up at once, not spinning until they time out.
@(test)
host_stopped_waits_not :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	l := new(Lone)
	defer free(l)
	if !lone_init(t, l) {
		return
	}
	defer lone_destroy(l)
	defer host.host_destroy(&l.h)
	c := zc.local_space(&l.h, ALL)
	testing.expect(t, zc.wait_ready(c, 10 * time.Second))
	host.host_stop(&l.h)
	ok, err := zc.write(c, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Layout, "layout", 1, {{"panel", "left"}})
	})
	testing.expect(t, ok, err)
	start := time.tick_now()
	flushed, _ := zc.flushed(c, time.Second)
	took := time.tick_since(start)
	testing.expect(t, !flushed)
	testing.expectf(t, took < 100 * time.Millisecond, "flushed took %v, with the host stopped", took)
	testing.expect(t, !zc.turn(c))
	testing.expect(t, !host.host_turn(&l.h, 0))
	zc.destroy(c)
}

// The local space is a full replica, whatever the host's others are: what it holds is all there is, and answers to it
// are Ready, across a restart, on a host started without `full`.
@(test)
local_space_is_whole :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	l := new(Lone)
	defer free(l)
	if !lone_init(t, l) {
		return
	}
	defer lone_destroy(l)
	for round in 0 ..< 2 {
		if round == 1 {
			l.h = {} // a node started anew
			testing.expect(t, host.host_init(&l.h, {dir = l.dir, authenticate = credential}))
		}
		c := zc.local_space(&l.h, ALL)
		if round == 0 {
			testing.expect(t, zc.wait_ready(c, 10 * time.Second))
			ok, err := zc.write(c, 1, proc(ch: ^zc.Change, _: rawptr) {
				zc.insert(ch, Layout, "layout", 1, {{"panel", "left"}})
			})
			testing.expect(t, ok, err)
		}
		got, err := zc.fetch(c, {scope = 1, table = Layout, filter = zc.in_list("layout")}, 10 * time.Second)
		testing.expectf(t, got != nil && got.status == .Ready && len(got.rows) == 1, "round %d: %v %v", round, got.status if got != nil else nil, err)
		zc.close(c)
		expect_flushed(t, c)
		zc.destroy(c)
		host.host_destroy(&l.h)
	}
}
