package live

// How the in-process client and its host turn the loop together: what one turn must send, what may not turn it again,
// and what is left of a client once there is no loop to turn.

import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import zc "../"
import "../../host"
import "../../nbio"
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
	// And the log begun, so that what is timed below is how soon the loop turns, not how long making the log's first
	// file takes: on Windows, with every core busy, that alone was seen to take 50 to 690 ms, as long before the log was
	// written on the host's threads as since.
	ok, err = zc.write(second, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Layout, "before", 1, {{"panel", "top"}})
	})
	testing.expect(t, ok, err)
	expect_flushed(t, second)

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
	// Something under way on the loop, as a host with a listener or a link always has: a loop with nothing under way does
	// not wait at all on Windows (nor, as its code reads, on macOS), and a row comes at once only as the loop spins. And
	// the host left with nothing due, its sync done and its disk's answers had, so that nothing but what the write does
	// wakes the loop, which would wait 3 s. Without both, the row came at once, or after the sync's 100 ms, by luck.
	socket, serr := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, serr == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	buf: [16]byte
	read := nbio.recv_poly(socket, {buf[:]}, &buf, proc(_: ^nbio.Operation, _: ^[16]byte) {})
	defer nbio.remove(read)
	for quiet := time.tick_now(); time.tick_since(quiet) < 500 * time.Millisecond; {
		host.host_turn(&l.h, 100 * time.Millisecond)
	}
	start = time.tick_now()
	ok, err = zc.write(second, 1, proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Layout, "layout", 1, {{"panel", "left"}})
	})
	testing.expect(t, ok, err)
	testing.expect(t, zc.wait_until(first, proc(data: rawptr) -> bool {return (^Seen)(data).rows == 1}, seen, 10 * time.Second))
	took = time.tick_since(start)
	testing.expectf(t, took < 50 * time.Millisecond, "the row showed in %v: as something else woke the loop, not as it was written", took)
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

// Once its host is let go of, a client takes nothing more: a write is refused, saying the host went, and never told; one
// written before is told once that it never will be; and flushed says the host went.
@(test)
nothing_taken_once_the_host_went :: proc(t: ^testing.T) {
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
		times: int,
		out:   zc.Outcome,
	}
	before, after := new(Told), new(Told)
	defer free(before)
	defer free(after)
	told :: proc(data: rawptr, out: zc.Outcome) {
		t := (^Told)(data)
		t.times += 1
		t.out = out
	}
	insert :: proc(ch: ^zc.Change, _: rawptr) {
		zc.insert(ch, Layout, "layout", 1, {{"panel", "left"}})
	}
	ok, err := zc.write(c, 1, insert, nil, told, before)
	testing.expect(t, ok, err)
	host.host_destroy(&l.h)
	ok, err = zc.write(c, 1, insert, nil, told, after)
	testing.expect(t, !ok && err == "the host went", err)
	_, err = zc.serve(c, 1, "echo", proc(_: rawptr, _: ^zc.Call, _: []byte) {})
	testing.expect(t, err == "the host went", err)
	flushed, why := zc.flushed(c, time.Second)
	testing.expect(t, !flushed && strings.contains(why, "the host went"), why)
	for _ in 0 ..< 3 {
		zc.turn(c)
	}
	testing.expectf(t, before.times == 1 && !before.out.ok, "the write before was told %d times", before.times)
	testing.expect(t, strings.contains(before.out.why, "the host went"), before.out.why)
	testing.expectf(t, after.times == 0, "the write refused was told %d times", after.times)
	zc.destroy(c)
	testing.expectf(t, before.times == 1 && after.times == 0, "told after destroy: %d, %d", before.times, after.times)
}

// Two hosts on one thread, turned by the embedder itself: what one host's client is told may not turn the other's loop,
// which is the same event loop, by waiting on a client of that one.
@(test)
two_hosts_one_thread :: proc(t: ^testing.T) {
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	l1, l2 := new(Lone), new(Lone)
	defer free(l1)
	defer free(l2)
	if !lone_init(t, l1) || !lone_init(t, l2) {
		return
	}
	defer lone_destroy(l1)
	defer lone_destroy(l2)
	defer host.host_destroy(&l1.h)
	defer host.host_destroy(&l2.h)
	c1 := zc.local_space(&l1.h, ALL)
	c2 := zc.local_space(&l2.h, ALL)
	testing.expect(t, zc.wait_ready(c1, 10 * time.Second))
	testing.expect(t, zc.wait_ready(c2, 10 * time.Second))
	Within :: struct {
		c2:       ^zc.Client,
		armed:    bool,
		told:     int,
		answered: int,
		longest:  time.Duration,
	}
	x := new(Within)
	defer free(x)
	x.c2 = c2
	w := zc.window(c1, {scope = 1, list = "layout", table = Layout}, proc(data: rawptr, _: ^zc.State) {
		x := (^Within)(data)
		if !x.armed {
			return
		}
		x.told += 1
		start := time.tick_now()
		got, _ := zc.fetch(x.c2, {scope = 1, table = Layout, filter = zc.in_list("layout")}, time.Second)
		x.longest = max(x.longest, time.tick_since(start))
		if got != nil && got.status == .Ready {
			x.answered += 1
		}
	}, x)
	x.armed = true
	for i in 0 ..< 20 {
		n := i
		ok, err := zc.write(c1, 1, proc(ch: ^zc.Change, data: rawptr) {
			zc.insert(ch, Layout, "layout", u64((^int)(data)^), {{"panel", "left"}})
		}, &n)
		testing.expect(t, ok, err)
		for _ in 0 ..< 3 {
			host.host_turn(&l1.h, 10 * time.Millisecond)
			host.host_turn(&l2.h, 10 * time.Millisecond)
		}
	}
	testing.expect(t, x.told > 0, "the window was never told")
	testing.expectf(t, x.answered == 0, "%d fetches within a turn of another host turned the loop again", x.answered)
	testing.expectf(t, x.longest < 100 * time.Millisecond, "a wait within a turn took %v", x.longest)
	zc.window_stop(w)
	for c in ([]^zc.Client{c1, c2}) {
		zc.close(c)
		expect_flushed(t, c)
		zc.destroy(c)
	}
}
