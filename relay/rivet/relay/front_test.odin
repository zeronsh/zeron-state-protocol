package zsp_rivet

import "core:container/queue"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "libs:odinlibs/async"
import "libs:odinlibs/nbio"
import "libs:rivet"
import "libs:zsp/zsp"
import "../../../tests/asleep"
import "../../../tests/testlog"

@(private = "file")
TEST_DEADLINE :: 60 * time.Second

@(private = "file")
SPACE :: "/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private = "file")
upgrade_head :: proc(extra := "", path := SPACE, connection := "Connection: Upgrade\r\n") -> string {
	return strings.concatenate({
		"GET ", path, " HTTP/1.1\r\nHost: relay.example\r\nUpgrade: websocket\r\n", connection,
		"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n", extra, "\r\n",
	}, context.temp_allocator)
}

@(test)
front_takes_a_websocket_upgrade :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	r, refusal := front_parse(upgrade_head("Sec-WebSocket-Protocol: zsp, rivet_token.secret\r\nOrigin: https://app\r\nX-Other: dropped\r\n", SPACE))
	testing.expect_value(t, refusal, "")
	testing.expect(t, r.upgrade)
	testing.expect_value(t, r.path, SPACE)
	queried, _ := front_parse(upgrade_head("", SPACE + "?rvt-key=other"))
	testing.expect_value(t, queried.path, SPACE + "?rvt-key=other")
	testing.expect(t, !strings.contains(r.pass, "rivet_token"), "a device's token is never passed on")
	testing.expect(t, !strings.contains(r.pass, "X-Other"), "nor a header the engine has no use for")
	testing.expect(t, strings.contains(r.pass, "Origin: https://app\r\n"))
	testing.expect(t, strings.contains(r.pass, "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"))
	_, refusal = front_parse(upgrade_head("", SPACE, "Connection: keep-alive, UPGRADE\r\n"))
	testing.expect_value(t, refusal, "")

	plain, plain_refusal := front_parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	testing.expect_value(t, plain_refusal, "")
	testing.expect(t, !plain.upgrade)
	testing.expect_value(t, plain.path, "/")
}

@(test)
front_refuses_what_could_reach_the_engine_as_another_request :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	Case :: struct {
		head, refusal: string,
	}
	cases := []Case {
		{upgrade_head("", SPACE, ""), "400 Bad Request"},
		{upgrade_head("", SPACE, "Connection: keep-alive\r\n"), "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: c2hvcnQ=\r\nSec-WebSocket-Version: 13\r\n\r\n", "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n", "426 Upgrade Required"},
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", "426 Upgrade Required"},
		{upgrade_head(), ""},
		{upgrade_head("Upgrade: h2c\r\n"), "400 Bad Request"},
		{upgrade_head("Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"), "400 Bad Request"},
		{upgrade_head("Host: other\r\n"), "400 Bad Request"},
		{upgrade_head("Content-Length: 30\r\n"), "400 Bad Request"},
		{upgrade_head("Transfer-Encoding: chunked\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\rGET /namespaces HTTP/1.1\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\nGET /namespaces HTTP/1.1\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\x00\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\x7f\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\r\n folded\r\n"), "400 Bad Request"},
		{upgrade_head("X-A : b\r\n"), "400 Bad Request"},
		{upgrade_head("no colon\r\n"), "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", "400 Bad Request"},
		{"POST " + SPACE + " HTTP/1.1\r\nHost: x\r\n\r\n", "405 Method Not Allowed"},
		{"GET " + SPACE + " HTTP/1.0\r\nHost: x\r\n\r\n", "505 HTTP Version Not Supported"},
		{"GET  " + SPACE + " HTTP/1.1\r\nHost: x\r\n\r\n", "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1 x\r\nHost: x\r\n\r\n", "400 Bad Request"},
		{"GET http://engine/namespaces HTTP/1.1\r\nHost: x\r\n\r\n", "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\n", "400 Bad Request"},
	}
	for c in cases {
		_, refusal := front_parse(c.head)
		testing.expectf(t, refusal == c.refusal, "%q: %q, not %q", c.head, refusal, c.refusal)
	}
}

@(test)
front_reads_a_head_from_what_is_new :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		client, dial_err := async.dial_tcp(at)
		if dial_err != nil {
			return false
		}
		defer async.close(client)
		server, accept_err := accept_from(listener, client)
		if accept_err != nil {
			return false
		}
		defer async.close(server)
		for part in ([]string{"GET / HTTP/1.1\r\nHost: x\r", "\n\r", "\n"}) {
			send_all(client, transmute([]byte)part)
			async.sleep(10 * time.Millisecond)
		}
		buf: [64]byte
		n, end, ok := read_head(server, buf[:], 5 * time.Second)
		testing.expect(t, ok)
		testing.expect_value(t, end, n)
		testing.expect_value(t, string(buf[:end]), "GET / HTTP/1.1\r\nHost: x\r\n\r\n")
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_passes_a_half_close_on :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		device, _ := async.dial_tcp(at)
		client, _ := accept_from(listener, device)
		front, _ := async.dial_tcp(at)
		engine, _ := accept_from(listener, front)
		defer {
			async.close(device)
			async.close(client)
			async.close(front)
			async.close(engine)
		}
		back := async.go(front_pump, front, client)
		forth := async.go(front_pump, client, front)
		buf: [64]byte
		send_all(device, transmute([]byte)string("last"))
		net.shutdown(device, .Send)
		n, _ := async.recv_tcp(engine, buf[:])
		testing.expect_value(t, string(buf[:n]), "last")
		n, _ = async.recv_tcp(engine, buf[:])
		testing.expect_value(t, n, 0)
		send_all(engine, transmute([]byte)string("still here"))
		n, _ = async.recv_tcp(device, buf[:])
		testing.expect_value(t, string(buf[:n]), "still here")
		net.shutdown(engine, .Send)
		n, _ = async.recv_tcp(device, buf[:])
		testing.expect_value(t, n, 0)
		async.await(back)
		async.await(forth)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_lingers_no_longer_than_it_may :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	for flood in ([]bool{true, false}) {
		took, ok := linger_under(flood)
		testing.expect(t, ok)
		testing.expectf(t, took < FRONT_LINGER_MS * time.Millisecond + time.Second, "a client that %s after a 404 held the front %v", "sent 16 KiB at a time" if flood else "sent a byte every 100 ms", took)
	}
}

@(test)
front_lets_go_of_a_device_that_does_not_read :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	Case :: struct {
		t:      ^testing.T,
		reads:  bool,
		most:   int,
		budget: int,
	}
	for c in ([]Case{{t, true, 256 << 10, FRONT_BUDGET}, {t, false, 256 << 10, FRONT_BUDGET}, {t, false, 16 << 20, 512 << 10}}) {
		result, err := async.run(proc(c: Case) -> bool {
			t := c.t
			listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
			if listen_err != nil {
				return false
			}
			defer async.close(listener)
			at, _ := net.bound_endpoint(listener)
			engine, _ := async.dial_tcp(at)
			front, _ := accept_plainly(listener, engine)
			device, _ := async.dial_tcp(at)
			client, _ := accept_plainly(listener, device)
			defer {
				async.close(device)
				async.close(engine)
			}
			if !c.reads {
				small := i32(16 << 10)
				posix.setsockopt(posix.FD(device), posix.SOL_SOCKET, .RCVBUF, &small, size_of(small))
				send_buffer(client, 16 << 10)
			}
			MOST := c.most
			ALL :: 16 << 20
			budget := Front_Budget{most = c.budget}
			defer delete(budget.all)
			Way :: struct {
				engine: net.TCP_Socket,
				got:    int,
				reads:  bool,
				most:   int,
			}
			way := Way{engine, 0, c.reads, MOST}
			holding := async.go(front_hold, front, client, MOST, &budget, Client_Address{})
			sending := async.go(proc(w: ^Way) -> int {
				piece := make([]byte, 64 << 10, context.temp_allocator)
				sent := 0
				for sent < ALL {
					if w.reads && sent - sync.atomic_load(&w.got) >= w.most / 2 {
						async.yield()
						continue
					}
					if !send_all(w.engine, piece) {
						break
					}
					sent += len(piece)
				}
				net.shutdown(w.engine, .Send)
				return sent
			}, &way)
			got := 0
			if c.reads {
				buf: [64 << 10]byte
				for {
					n, recv_err := async.recv_tcp(device, buf[:])
					if recv_err != nil || n == 0 {
						break
					}
					got += n
					sync.atomic_store(&way.got, got)
				}
			}
			cut, _ := async.await(holding)
			async.close(front)
			async.close(client)
			sent, _ := async.await(sending)
			if c.reads {
				testing.expectf(t, !cut && got == ALL && sent == ALL, "a device that reads got %d of %d, cut %v", got, sent, cut)
			} else {
				testing.expectf(t, cut && sent < ALL / 2, "a device that reads nothing was let go of %v, once %d was sent it", cut, sent)
			}
			testing.expectf(t, budget.held == 0, "%d bytes still counted as held once the front let go", budget.held)
			return true
		}, c)
		testing.expect(t, err == nil && result)
	}
}

@(test)
front_holds_many_small_pieces_for_a_device_that_reads_late :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		engine, _ := async.dial_tcp(at)
		front, _ := accept_plainly(listener, engine)
		device, _ := async.dial_tcp(at)
		client, _ := accept_plainly(listener, device)
		defer {
			async.close(device)
			async.close(engine)
		}
		small := i32(16 << 10)
		posix.setsockopt(posix.FD(device), posix.SOL_SOCKET, .RCVBUF, &small, size_of(small))
		send_buffer(client, 16 << 10)
		nbio.set_socket_option(engine, .TCP_Nodelay, true)
		MOST :: 2 << 20
		PIECES :: 16_384
		PIECE :: 50
		budget := Front_Budget{most = FRONT_BUDGET}
		defer delete(budget.all)
		holding := async.go(front_hold, front, client, MOST, &budget, Client_Address{})
		sending := async.go(proc(engine: net.TCP_Socket) -> int {
			piece: [PIECE]byte
			sent := 0
			for _ in 0 ..< PIECES {
				if !send_all(engine, piece[:]) {
					break
				}
				sent += PIECE
				async.yield()
			}
			net.shutdown(engine, .Send)
			return sent
		}, engine)
		sent, _ := async.await(sending)
		got := 0
		buf: [64 << 10]byte
		for {
			n, recv_err := async.recv_tcp(device, buf[:])
			if recv_err != nil || n == 0 {
				break
			}
			got += n
		}
		cut, _ := async.await(holding)
		async.close(front)
		async.close(client)
		testing.expectf(t, !cut && sent == PIECES * PIECE && got == sent, "a device that read late got %d of %d, cut %v", got, sent, cut)
		testing.expectf(t, budget.held == 0, "%d bytes still counted as held", budget.held)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_lets_go_of_the_device_holding_most_not_the_one_that_spoke_last :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		Pair :: struct {
			engine, front, device, client: net.TCP_Socket,
		}
		pair :: proc(listener: net.TCP_Socket, at: net.Endpoint) -> (p: Pair) {
			p.engine, _ = async.dial_tcp(at)
			p.front, _ = accept_plainly(listener, p.engine)
			p.device, _ = async.dial_tcp(at)
			p.client, _ = accept_plainly(listener, p.device)
			small := i32(16 << 10)
			posix.setsockopt(posix.FD(p.device), posix.SOL_SOCKET, .RCVBUF, &small, size_of(small))
			send_buffer(p.client, 16 << 10)
			return
		}
		EACH :: 768 << 10
		send :: proc(engine: net.TCP_Socket) -> int {
			piece := make([]byte, 64 << 10, context.temp_allocator)
			sent := 0
			for sent < EACH {
				if !send_all(engine, piece) {
					break
				}
				sent += len(piece)
			}
			return sent
		}
		budget := Front_Budget{most = 1 << 20}
		defer delete(budget.all)
		stopped := pair(listener, at)
		honest := pair(listener, at)
		stopped_holding := async.go(front_hold, stopped.front, stopped.client, FRONT_HELD, &budget, Client_Address{})
		honest_holding := async.go(front_hold, honest.front, honest.client, FRONT_HELD, &budget, Client_Address{})
		stopped_sent, _ := async.await(async.go(send, stopped.engine))
		for sync.atomic_load(&budget.held) + queued_between(stopped.client, stopped.device) < stopped_sent {
			async.yield()
		}
		stopped_held := sync.atomic_load(&budget.held)
		honest_sent, _ := async.await(async.go(send, honest.engine))
		net.shutdown(honest.engine, .Send)
		got := 0
		buf: [64 << 10]byte
		for {
			n, recv_err := async.recv_tcp(honest.device, buf[:])
			if recv_err != nil || n == 0 {
				break
			}
			got += n
		}
		front_shut(stopped.engine)
		front_shut(stopped.device)
		stopped_cut, _ := async.await(stopped_holding)
		honest_cut, _ := async.await(honest_holding)
		for p in ([]Pair{stopped, honest}) {
			async.close(p.front)
			async.close(p.client)
			async.close(p.device)
			async.close(p.engine)
		}
		testing.expectf(t, stopped_sent == EACH && stopped_held > FRONT_HELD_LEAST, "the stopped device was sent %d and held %d", stopped_sent, stopped_held)
		testing.expectf(t, stopped_cut, "the stopped device holding %d was kept", stopped_held)
		testing.expectf(t, !honest_cut && got == honest_sent && honest_sent == EACH, "the device that reads got %d of %d, cut %v", got, honest_sent, honest_cut)
		testing.expectf(t, budget.held == 0, "%d bytes still counted as held", budget.held)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_lets_no_device_go_for_what_another_space_holds :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		Pair :: struct {
			engine, front, device, client: net.TCP_Socket,
		}
		pair :: proc(listener: net.TCP_Socket, at: net.Endpoint) -> (p: Pair) {
			p.engine, _ = async.dial_tcp(at)
			p.front, _ = accept_plainly(listener, p.engine)
			p.device, _ = async.dial_tcp(at)
			p.client, _ = accept_plainly(listener, p.device)
			small := i32(16 << 10)
			posix.setsockopt(posix.FD(p.device), posix.SOL_SOCKET, .RCVBUF, &small, size_of(small))
			send_buffer(p.client, 16 << 10)
			return
		}
		send :: proc(engine: net.TCP_Socket, size: int) -> int {
			piece := make([]byte, 64 << 10, context.temp_allocator)
			sent := 0
			for sent < size {
				if !send_all(engine, piece) {
					break
				}
				sent += len(piece)
			}
			return sent
		}
		spaces := Front_Spaces{most = 1 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		budgets := [2]^Front_Budget{front_space_budget(&spaces, "a"), front_space_budget(&spaces, "b")}
		pairs := [2]Pair{pair(listener, at), pair(listener, at)}
		holding: [2]async.Task(bool)
		sizes := [2]int{896 << 10, 640 << 10}
		sent, held: [2]int
		for i in 0 ..< 2 {
			holding[i] = async.go(front_hold, pairs[i].front, pairs[i].client, FRONT_HELD, budgets[i], Client_Address{})
			sent[i], _ = async.await(async.go(send, pairs[i].engine, sizes[i]))
			for sync.atomic_load(&budgets[i].held) + queued_between(pairs[i].client, pairs[i].device) < sent[i] {
				async.yield()
			}
			held[i] = sync.atomic_load(&budgets[i].held)
		}
		cut: [2]bool
		for i in 0 ..< 2 {
			net.shutdown(pairs[i].engine, .Send)
			got := 0
			buf: [64 << 10]byte
			for {
				n, recv_err := async.recv_tcp(pairs[i].device, buf[:])
				if recv_err != nil || n == 0 {
					break
				}
				got += n
			}
			cut[i], _ = async.await(holding[i])
			testing.expectf(t, !cut[i] && got == sent[i] && sent[i] == sizes[i], "the device of space %d, held %d, got %d of %d, cut %v", i, held[i], got, sent[i], cut[i])
		}
		for p in pairs {
			async.close(p.front)
			async.close(p.client)
			async.close(p.device)
			async.close(p.engine)
		}
		testing.expectf(t, held[0] + held[1] > spaces.most && held[0] > FRONT_HELD_LEAST, "the two spaces held only %d and %d", held[0], held[1])
		front_space_done(&spaces, budgets[0])
		front_space_done(&spaces, budgets[1])
		testing.expectf(t, len(spaces.budgets) == 0, "%d budgets kept once their spaces were done", len(spaces.budgets))
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(private = "file")
Front_Way :: struct {
	engine, front, device, client: net.TCP_Socket,
	budget:                        ^Front_Budget,
	holding:                       async.Task(bool),
	sent, held:                    int,
	seen, gone:                    bool,
}

@(private = "file")
front_way_open :: proc(listener: net.TCP_Socket, at: net.Endpoint, budget: ^Front_Budget) -> (w: Front_Way) {
	w.budget = budget
	w.engine, _ = async.dial_tcp(at)
	w.front, _ = accept_plainly(listener, w.engine)
	w.device, _ = async.dial_tcp(at)
	w.client, _ = accept_plainly(listener, w.device)
	small := i32(16 << 10)
	posix.setsockopt(posix.FD(w.device), posix.SOL_SOCKET, .RCVBUF, &small, size_of(small))
	send_buffer(w.client, 16 << 10)
	w.holding = async.go(front_hold, w.front, w.client, FRONT_HELD, budget, Client_Address{})
	return
}

@(private = "file")
front_way_send :: proc(w: ^Front_Way, size: int) {
	piece := make([]byte, 64 << 10, context.temp_allocator)
	for w.sent < size && send_all(w.engine, piece) {
		w.sent += len(piece)
	}
}

@(private = "file")
front_way_settled :: proc(w: ^Front_Way) -> bool {
	found := false
	sync.mutex_lock(&w.budget.mutex)
	for x in w.budget.all {
		if x.client == w.client {
			found, w.seen = true, true
			w.gone ||= sync.atomic_load(&x.cut)
			sync.mutex_lock(&x.mutex)
			w.held = len(x.queue) - x.head + x.giving
			sync.mutex_unlock(&x.mutex)
		}
	}
	sync.mutex_unlock(&w.budget.mutex)
	w.gone ||= !found && w.seen
	return w.gone || w.seen && w.held + queued_between(w.client, w.device) >= w.sent
}

@(private = "file")
front_ways_settle :: proc(ways: []Front_Way) {
	for {
		all := true
		for &w in ways {
			all = front_way_settled(&w) && all
		}
		if all {
			return
		}
		async.yield()
	}
}

@(private = "file")
front_way_end :: proc(w: ^Front_Way) -> (got: int, cut: bool) {
	if w.gone {
		front_shut(w.engine)
		front_shut(w.device)
	} else {
		net.shutdown(w.engine, .Send)
		buf: [64 << 10]byte
		for {
			n, recv_err := async.recv_tcp(w.device, buf[:])
			if recv_err != nil || n == 0 {
				break
			}
			got += n
		}
	}
	cut, _ = async.await(w.holding)
	async.close(w.front)
	async.close(w.client)
	async.close(w.device)
	async.close(w.engine)
	return
}

@(test)
front_lets_go_of_a_stopped_device_first_once_all_spaces_hold_too_much :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		spaces := Front_Spaces{most = 1 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		a, b, c := front_space_budget(&spaces, "a"), front_space_budget(&spaces, "b"), front_space_budget(&spaces, "c")
		budgets := [4]^Front_Budget{c, b, b, a}
		sizes := [4]int{320 << 10, 512 << 10, 384 << 10, 768 << 10}
		ways: [4]Front_Way
		for i in 0 ..< 4 {
			ways[i] = front_way_open(listener, at, budgets[i])
		}
		for i in 0 ..< 4 {
			front_way_send(&ways[i], sizes[i])
			front_ways_settle(ways[:i + 1])
		}
		held: [4]int
		for w, i in ways {
			held[i] = w.held
		}
		async.mutex_lock(&spaces.mutex)
		for x in spaces.holders {
			if x.client == ways[0].client {
				sync.mutex_lock(&x.mutex)
				x.since -= 3_600_000
				sync.mutex_unlock(&x.mutex)
			}
		}
		async.mutex_unlock(&spaces.mutex)
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - 1)
		send_all(ways[2].engine, {1})
		ways[2].sent += 1
		start := time.tick_now()
		for sync.atomic_load(&spaces.scans) == 0 && time.tick_since(start) < 20 * time.Second {
			async.yield()
		}
		testing.expectf(t, spaces.scans == 1, "%d scans once all spaces held one byte too much", spaces.scans)
		front_ways_settle(ways[:])
		for &w, i in ways {
			got, cut := front_way_end(&w)
			if i == 0 {
				testing.expectf(t, cut, "the device that had stopped, holding %d, was kept; all held %v", held[0], held)
			} else {
				testing.expectf(t, !cut && got == w.sent, "device %d, held %d, got %d of %d, cut %v; all held %v", i, held[i], got, w.sent, cut, held)
			}
		}
		testing.expectf(t, sync.atomic_load(&spaces.held) == 0 && sync.atomic_load(&spaces.live) == 0 && sync.atomic_load(&spaces.cuttable) == 0, "%d, %d and %d bytes still counted for all spaces", spaces.held, spaces.live, spaces.cuttable)
		testing.expectf(t, len(spaces.holders) == 0, "%d devices still listed", len(spaces.holders))
		front_space_done(&spaces, a)
		front_space_done(&spaces, b)
		front_space_done(&spaces, c)
		testing.expectf(t, len(spaces.budgets) == 0, "%d budgets kept once their spaces were done", len(spaces.budgets))
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(private = "file")
Front_Fake :: struct {
	spaces:  ^Front_Spaces,
	budgets: [dynamic]^Front_Budget,
	held:    [dynamic]^Front_Held,
}

@(private = "file")
front_fake :: proc(f: ^Front_Fake, space: string, queued: int, late: i64, rate := FRONT_RATE_SEED, rated_ago: i64 = 0, group := "") -> ^Front_Held {
	b := front_space_budget(f.spaces, space)
	append(&f.budgets, b)
	now := front_now()
	h := new(Front_Held)
	h.budget = b
	h.engine, h.client = net.TCP_Socket(-1), net.TCP_Socket(-1)
	if group != "" {
		h.group = front_group(client_address(net.parse_address(group)))
	}
	h.queue = make([dynamic]byte, queued)
	h.since = now - late
	h.rate, h.rated = rate, now - rated_ago
	append(&f.spaces.holders, h)
	append(&f.held, h)
	front_settle(h)
	return h
}

@(private = "file")
front_fake_end :: proc(f: ^Front_Fake) {
	for h in f.held {
		h.gone = true
		front_settle(h)
		delete(h.queue)
		free(h)
	}
	clear(&f.spaces.holders)
	for b in f.budgets {
		front_space_done(f.spaces, b)
	}
	delete(f.held)
	delete(f.budgets)
}

@(test)
front_lets_go_of_who_trickles_or_reads_in_bursts_before_a_device_that_paused :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		bursts: Front_Held
		now := front_now()
		bursts.rated = now - 30_000
		for at := now - 30_000; at <= now; at += 2_000 {
			front_rated(&bursts, 16 << 10, at)
		}
		trickling: [30]^Front_Held
		for &x, i in trickling {
			x = front_fake(&f, fmt.tprintf("trickle-%d", i), 1 << 20, 500, 9 << 10, 0, "198.51.100.1")
		}
		bursting: [20]^Front_Held
		for &x, i in bursting {
			x = front_fake(&f, fmt.tprintf("burst-%d", i), 512 << 10, 0, bursts.rate, 0, "198.51.100.2")
		}
		paused: [10]^Front_Held
		for &x, i in paused {
			x = front_fake(&f, fmt.tprintf("honest-%d", i), 512 << 10, 1_500, 12.8 * 1024, 1_500, fmt.tprintf("2001:db8:%x::1", i))
		}
		shared_trickling := front_fake(&f, "shared-trickle", 1 << 20, 500, 9 << 10, 0, "198.51.100.3")
		shared_paused := front_fake(&f, "shared-honest", 512 << 10, 1_500, 12.8 * 1024, 1_500, "198.51.100.3")
		attackers := shared_trickling.memory
		for x in trickling {
			attackers += x.memory
		}
		for x in bursting {
			attackers += x.memory
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - attackers)
		front_shed_all(&spaces)
		for x, i in paused {
			testing.expectf(t, !x.cut, "honest device %d, 512 KiB behind at 12.8 KiB/s and paused 1.5 s, was let go of", i)
		}
		testing.expect(t, shared_trickling.cut && !shared_paused.cut, "behind one address, the device that trickles was kept or the one that paused let go of")
		for x, i in trickling {
			testing.expectf(t, x.cut, "trickling device %d was kept", i)
		}
		for x, i in bursting {
			testing.expectf(t, x.cut, "device %d, reading 16 KiB in a burst every 2 s, the last just now, was kept", i)
		}
		testing.expectf(t, spaces.scans == len(trickling) + len(bursting) + 1, "%d scans to let go of %d devices", spaces.scans, len(trickling) + len(bursting) + 1)
		front_fake_end(&f)
		testing.expectf(t, spaces.held == 0 && spaces.live == 0 && spaces.cuttable == 0 && spaces.waiting == 0 && len(spaces.budgets) == 0, "%d, %d, %d and %d bytes and %d spaces left", spaces.held, spaces.live, spaces.cuttable, spaces.waiting, len(spaces.budgets))
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_spares_a_shared_address_of_readers_over_attackers_spread_thin :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		readers: [40]^Front_Held
		for &x, i in readers {
			x = front_fake(&f, fmt.tprintf("reader-%d", i), 300 << 10, 50, 1 << 20, 50, "198.51.100.9")
		}
		attackers: [40]^Front_Held
		held := 0
		for &x, i in attackers {
			x = front_fake(&f, fmt.tprintf("attacker-%d", i), 4 << 20, 500, 9 << 10, 0, fmt.tprintf("203.0.113.%d", i / 2 + 1))
			held += x.memory
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - held)
		front_shed_all(&spaces)
		cut, kept := 0, 0
		for x in readers {
			cut += 1 if x.cut else 0
		}
		for x in attackers {
			kept += 0 if x.cut else 1
		}
		testing.expectf(t, cut == 0 && kept == 0, "%d of 40 devices behind one address, each 300 KiB behind at 1 MiB/s, were let go of, and %d of 40 attackers trickling 4 MiB at 9 KiB/s from 20 addresses kept", cut, kept)
		testing.expectf(t, spaces.scans == len(attackers), "%d scans to let go of %d devices", spaces.scans, len(attackers))
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_spares_a_device_that_paused_behind_a_busy_address_over_a_trickler_alone :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		busy: [40]^Front_Held
		for &x, i in busy {
			x = front_fake(&f, fmt.tprintf("busy-%d", i), 2 << 20, 50, 1 << 20, 50, "198.51.100.9")
		}
		paused := front_fake(&f, "paused", 2 << 20, 4_000, 1 << 20, 4_000, "198.51.100.9")
		trickler := front_fake(&f, "trickler", 1 << 20, 500, 9 << 10, 0, "203.0.113.1")
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - trickler.memory)
		front_shed_all(&spaces)
		testing.expect(t, trickler.cut, "a device alone at its address, trickling 1 MiB at 9 KiB/s, was kept")
		testing.expect(t, !paused.cut, "a device silent 4 s behind an address holding 82 MiB for its devices was let go of")
		for x, i in busy {
			testing.expectf(t, !x.cut, "busy device %d was let go of", i)
		}
		testing.expectf(t, spaces.scans == 1, "%d scans to let go of 1 device", spaces.scans)
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_weighs_a_client_by_what_it_holds_for_each_connection :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		heavy: [4]^Front_Held
		held := 0
		for &x, i in heavy {
			x = front_fake(&f, fmt.tprintf("heavy-%d", i), 8 << 20, 50, 512 << 10, 50, "198.51.100.7")
			held += x.memory
		}
		phones: [20]^Front_Held
		for &x, i in phones {
			x = front_fake(&f, fmt.tprintf("phone-%d", i), 256 << 10, 200, 12.8 * 1024, 200, fmt.tprintf("2001:db8:%x::1", i))
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - held)
		front_shed_all(&spaces)
		for x, i in heavy {
			testing.expectf(t, x.cut, "device %d, one of 4 behind an address holding 8 MiB each and reading 512 KiB/s, was kept", i)
		}
		for x, i in phones {
			testing.expectf(t, !x.cut, "phone %d, 256 KiB behind at 12.8 KiB/s, was let go of", i)
		}
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_weighs_a_client_by_each_connection_not_by_how_many_it_has :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		readers: [40]^Front_Held
		for &x, i in readers {
			x = front_fake(&f, fmt.tprintf("reader-%d", i), 3 << 19, 50, 1 << 20, 50, "198.51.100.9")
		}
		alone: [10]^Front_Held
		held := 0
		for &x, i in alone {
			x = front_fake(&f, fmt.tprintf("alone-%d", i), 2 << 20, 50, 1 << 20, 50, fmt.tprintf("2001:db8:%x::1", i))
			held += x.memory
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - held)
		front_shed_all(&spaces)
		cut, kept := 0, 0
		for x in readers {
			cut += 1 if x.cut else 0
		}
		for x in alone {
			kept += 0 if x.cut else 1
		}
		testing.expectf(t, cut == 0 && kept == 0, "%d of 40 devices behind one address, each 1.5 MiB behind at 1 MiB/s, were let go of, and %d of 10 devices each alone at its network, 2 MiB behind at 1 MiB/s, kept", cut, kept)
		testing.expectf(t, spaces.scans == len(alone), "%d scans to let go of %d devices", spaces.scans, len(alone))
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_spares_heavy_readers_over_attackers_padded_with_idle_connections :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		readers: [10]^Front_Held
		for &x, i in readers {
			x = front_fake(&f, fmt.tprintf("reader-%d", i), 1 << 20, 50, 1 << 20, 50, fmt.tprintf("198.51.100.%d", i + 1))
		}
		attackers: [40]^Front_Held
		held := 0
		for &x, i in attackers {
			x = front_fake(&f, fmt.tprintf("attacker-%d", i), 4 << 20, 50, 1 << 20, 50, fmt.tprintf("203.0.113.%d", i / 2 + 1))
			held += x.memory
		}
		for i in 0 ..< 2000 {
			front_fake(&f, "idle", 0, 0, FRONT_RATE_SEED, 0, fmt.tprintf("203.0.113.%d", i / 100 + 1))
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - held)
		front_shed_all(&spaces)
		cut, kept := 0, 0
		for x in readers {
			cut += 1 if x.cut else 0
		}
		for x in attackers {
			kept += 0 if x.cut else 1
		}
		testing.expectf(t, cut == 0 && kept == 0, "%d of 10 readers, each 1 MiB behind at 1 MiB/s on its own address, were let go of, and %d of 40 devices 4 MiB behind at 1 MiB/s from 20 addresses, each padded with 100 idle connections, kept", cut, kept)
		testing.expectf(t, spaces.scans == len(attackers), "%d scans to let go of %d devices", spaces.scans, len(attackers))
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_weighs_a_client_alike_however_many_connections_hold_little_or_nothing :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		heavy: [4]^Front_Held
		held := 0
		for &x, i in heavy {
			x = front_fake(&f, fmt.tprintf("heavy-%d", i), 8 << 20, 50, 512 << 10, 50, "198.51.100.7")
			held += x.memory
		}
		phones: [20]^Front_Held
		for &x, i in phones {
			x = front_fake(&f, fmt.tprintf("phone-%d", i), 256 << 10, 200, 12.8 * 1024, 200, fmt.tprintf("2001:db8:%x::1", i))
		}
		little: [500]^Front_Held
		for &x, i in little {
			front_fake(&f, "idle", 0, 0, FRONT_RATE_SEED, 0, fmt.tprintf("2001:db9:%x::1", i))
			x = front_fake(&f, "little", 1, 0, FRONT_RATE_SEED, 0, fmt.tprintf("2001:dba:%x::1", i))
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - held)
		front_shed_all(&spaces)
		for x, i in heavy {
			testing.expectf(t, x.cut, "device %d, one of 4 behind an address holding 8 MiB each and reading 512 KiB/s, was kept", i)
		}
		for x, i in phones {
			testing.expectf(t, !x.cut, "phone %d, 256 KiB behind at 12.8 KiB/s, was let go of beside 500 idle connections and 500 holding a byte", i)
		}
		for x, i in little {
			testing.expectf(t, !x.cut, "connection %d, holding a byte, was let go of", i)
		}
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_spares_readers_over_attackers_padded_with_connections_that_hold_a_little_more_than_least :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		readers: [10]^Front_Held
		for &x, i in readers {
			x = front_fake(&f, fmt.tprintf("reader-%d", i), 3 << 19, 50, 1 << 20, 50, fmt.tprintf("198.51.100.%d", i + 1))
		}
		attackers: [10]^Front_Held
		held := 0
		for &x, i in attackers {
			x = front_fake(&f, fmt.tprintf("attacker-%d", i), 4 << 20, 50, 1 << 20, 50, fmt.tprintf("203.0.113.%d", i / 2 + 1))
			held += x.memory
		}
		pads: [250]^Front_Held
		for &x, i in pads {
			x = front_fake(&f, "pad", FRONT_HELD_LEAST + 2 << 10, 50, 1 << 20, 50, fmt.tprintf("203.0.113.%d", i / 50 + 1))
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - held)
		front_shed_all(&spaces)
		cut, kept, pads_cut := 0, 0, 0
		for x in readers {
			cut += 1 if x.cut else 0
		}
		for x in attackers {
			kept += 0 if x.cut else 1
		}
		for x in pads {
			pads_cut += 1 if x.cut else 0
		}
		testing.expectf(t, cut == 0 && kept == 0 && pads_cut == 0, "%d of 10 readers, each 1.5 MiB behind at 1 MiB/s on its own address, were let go of, %d of 10 devices 4 MiB behind at 1 MiB/s from 5 addresses, each padded with 50 connections holding 130 KiB, kept, and %d of those connections let go of", cut, kept, pads_cut)
		testing.expectf(t, spaces.scans == len(attackers), "%d scans to let go of %d devices", spaces.scans, len(attackers))
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_keeps_a_devices_rate_while_it_has_nothing_to_read :: proc(t: ^testing.T) {
	now := front_now()
	fast := Front_Held{rate = 1 << 20, rated = now - 60_000}
	front_refill(&fast, now)
	got := front_rate_now(&fast, now)
	testing.expectf(t, got > 0.99 * (1 << 20), "a device that read 1 MiB/s, then had nothing to read for 60 s, reads at %.0f bytes a second once more comes", got)
	slow := Front_Held{rate = 1 << 10, rated = now - 60_000}
	front_refill(&slow, now)
	got = front_rate_now(&slow, now)
	testing.expectf(t, got >= FRONT_RATE_SEED, "a device that last read 1 KiB/s reads at %.0f bytes a second once more comes, not at least %.0f", got, FRONT_RATE_SEED)
	testing.expect(t, slow.since == now && fast.since == now, "a device that had nothing to read is late from when more came")
}

@(test)
front_reads_a_device_that_reads_in_bursts_at_its_rate_over_seconds :: proc(t: ^testing.T) {
	steady, bursty: Front_Held
	now := front_now()
	steady.rated, bursty.rated = now - 30_000, now - 30_000
	for at := now - 30_000; at <= now; at += 100 {
		front_rated(&steady, 100 << 10, at)
	}
	for at := now - 30_000; at <= now; at += 2_000 {
		front_rated(&bursty, 1 << 20, at)
	}
	s, b := front_rate_now(&steady, now), front_rate_now(&bursty, now)
	testing.expectf(t, s > 0.9 * (1000 << 10) && s < 1.1 * (1000 << 10), "a device reading 100 KiB every 100 ms reads at %.0f bytes a second", s)
	testing.expectf(t, b < 0.7 * s, "a device reading 1 MiB every 2 s, the last just now, reads at %.0f bytes a second against %.0f", b, s)
	later := front_rate_now(&steady, now + FRONT_RATE_TAU_MS)
	testing.expectf(t, later < 0.4 * s && later > 0.3 * s, "a device that stopped for %d ms still reads at %.0f bytes a second", FRONT_RATE_TAU_MS, later)
}

@(test)
front_lets_go_of_a_device_late_however_fast_it_read :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		stopped := front_fake(&f, "a", 200 << 10, 30_000, 10 << 20, 30_000)
		reading := front_fake(&f, "b", 4 << 20, 50, 1 << 20, 50)
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - 1)
		front_shed_all(&spaces)
		testing.expect(t, stopped.cut, "a device that read 10 MiB a second and then nothing for 30 s was kept")
		testing.expect(t, !reading.cut, "a device reading 1 MiB a second was let go of")
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_lets_go_of_a_stopped_device_however_little_it_holds_and_looks_again_seldom :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		f := Front_Fake{spaces = &spaces}
		reading, stopped, paused: [4]^Front_Held
		for &x, i in reading {
			x = front_fake(&f, fmt.tprintf("reading-%d", i), FRONT_HELD_LEAST, 10)
		}
		for &x, i in stopped {
			x = front_fake(&f, fmt.tprintf("stopped-%d", i), 1 << 10, FRONT_STOPPED_MS + 1_000)
		}
		for &x, i in paused {
			x = front_fake(&f, fmt.tprintf("paused-%d", i), 1 << 10, 2_000)
		}
		sync.atomic_store(&spaces.all, sync.atomic_load(&spaces.live) - len(stopped) * stopped[0].memory)
		front_shed_all(&spaces)
		for x, i in stopped {
			testing.expectf(t, x.cut, "device %d, holding 1 KiB and silent for 4 s, was kept", i)
		}
		for x, i in paused {
			testing.expectf(t, !x.cut, "device %d, holding 1 KiB and silent for 2 s, was let go of", i)
		}
		for x, i in reading {
			testing.expectf(t, !x.cut, "device %d, holding %d and reading, was let go of", i, FRONT_HELD_LEAST)
		}
		testing.expectf(t, spaces.scans == len(stopped), "%d scans to let go of %d devices", spaces.scans, len(stopped))
		sync.atomic_store(&spaces.all, 0)
		for _ in 0 ..< 1000 {
			front_shed_all(&spaces)
		}
		testing.expectf(t, spaces.scans == len(stopped) + 1, "%d scans once only devices that read were left", spaces.scans)
		for x, i in reading {
			testing.expectf(t, !x.cut, "device %d, holding %d and reading, was let go of", i, FRONT_HELD_LEAST)
		}
		front_fake_end(&f)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_keeps_room_no_one_client_or_network_can_take :: proc(t: ^testing.T) {
	Case :: struct {
		most, per_client: int,
		chosen:           bool,
	}
	for c in ([]Case{{409, FRONT_PER_CLIENT, false}, {FRONT_MOST, FRONT_PER_CLIENT, false}, {409, 200, true}}) {
		most := c.most
		f := Front{most = most, per_client = c.per_client}
		front_shares(&f, c.chosen)
		least := c.per_client if c.chosen else most / FRONT_CLIENT_SHARE
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
		address :: proc(s: string) -> Client_Address {
			return client_group(client_address(net.parse_address(s)))
		}
		one := 0
		for front_admit(f, address("198.51.100.7")) {
			one += 1
		}
		network := 0
		for i in 0 ..< most {
			if front_admit(f, address(fmt.tprintf("2001:db8:1:%x::1", i))) {
				network += 1
			}
		}
		testing.expectf(t, one <= least && network <= most / FRONT_NETWORK_SHARE, "of %d connections, %d each chosen %v, one address took %d and one /48 %d", most, c.per_client, c.chosen, one, network)
		testing.expectf(t, !c.chosen || one == c.per_client, "one address took %d of the %d chosen", one, c.per_client)
		testing.expectf(t, most == FRONT_MOST && one == FRONT_PER_CLIENT || most != FRONT_MOST, "at %d connections one address may hold only %d", most, one)
		others := 0
		for i in 0 ..< most {
			if front_admit(f, address(fmt.tprintf("203.0.%d.%d", i / 200, i % 200 + 1))) {
				others += 1
			}
		}
		testing.expectf(t, others == most - one - network, "with one address and one /48 holding all they may, %d of the other %d connections were let in", others, most - one - network)
	}
}

@(test)
front_counts_the_room_a_queue_keeps_not_what_it_holds :: proc(t: ^testing.T) {
	budget: Front_Budget
	h := Front_Held{budget = &budget}
	reserve(&h.queue, 1 << 20)
	resize(&h.queue, 1 << 10)
	defer delete(h.queue)
	front_settle(&h)
	testing.expectf(t, h.memory == front_fixed + cap(h.queue) && cap(h.queue) >= 1 << 20 && budget.held == 1 << 10, "1024 held in room for %d counted as %d memory and %d held", cap(h.queue), h.memory, budget.held)
}

@(test)
front_keeps_little_room_for_a_queue_that_holds_little :: proc(t: ^testing.T) {
	h: Front_Held
	h.queue = make([dynamic]byte, 1 << 20)
	defer delete(h.queue)
	for &c, i in h.queue {
		c = byte(i)
	}
	h.head = len(h.queue) - (100 << 10)
	front_fit(&h)
	testing.expectf(t, h.head == 0 && len(h.queue) == 100 << 10 && cap(h.queue) <= FRONT_QUEUE_SMALL, "head %d, %d held in room for %d", h.head, len(h.queue), cap(h.queue))
	whole := true
	for c, i in h.queue {
		whole &&= c == byte(i + (1 << 20) - (100 << 10))
	}
	testing.expect(t, whole, "the bytes kept are not the last ones held")
	resize(&h.queue, 2 << 20)
	h.head = 64 << 10
	front_fit(&h)
	testing.expectf(t, cap(h.queue) >= 2 << 20 && h.head == 64 << 10, "a queue holding much kept room for %d, head %d", cap(h.queue), h.head)
	h.head = len(h.queue)
	front_fit(&h)
	testing.expectf(t, cap(h.queue) == FRONT_QUEUE_KEPT && len(h.queue) == 0 && h.head == 0, "an emptied queue kept room for %d, not %d", cap(h.queue), FRONT_QUEUE_KEPT)
}

@(test)
front_counts_the_memory_a_connection_keeps_and_lets_it_go_after_a_burst :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		budget := front_space_budget(&spaces, "s")
		w := front_way_open(listener, at, budget)
		for sync.atomic_load(&spaces.held) == 0 {
			async.yield()
		}
		testing.expectf(t, spaces.held == front_fixed && spaces.live == front_fixed, "an idle connection counted as %d and %d, not %d", spaces.held, spaces.live, front_fixed)
		front_way_send(&w, 192 << 10)
		front_ways_settle({w})
		room, piece := 0, 0
		async.mutex_lock(&spaces.mutex)
		for x in spaces.holders {
			sync.mutex_lock(&x.mutex)
			room, piece = cap(x.queue), x.piece
			testing.expectf(t, x.memory == front_fixed + room + x.piece && room >= w.held - (64 << 10), "a connection holding %d in room for %d counted as %d", w.held, room, x.memory)
			sync.mutex_unlock(&x.mutex)
		}
		async.mutex_unlock(&spaces.mutex)
		testing.expectf(t, sync.atomic_load(&spaces.held) == front_fixed + room + piece, "all spaces counted %d for a connection keeping %d", spaces.held, front_fixed + room + piece)
		buf: [64 << 10]byte
		got := 0
		for got < w.sent {
			n, recv_err := async.recv_tcp(w.device, buf[:])
			if recv_err != nil || n == 0 {
				break
			}
			got += n
		}
		testing.expectf(t, got == w.sent, "the device got %d of %d", got, w.sent)
		start := time.tick_now()
		kept := sync.atomic_load(&spaces.held)
		for kept != front_fixed + FRONT_QUEUE_KEPT + FRONT_PIECE && kept != front_fixed && time.tick_since(start) < 10 * time.Second {
			async.yield()
			kept = sync.atomic_load(&spaces.held)
		}
		testing.expectf(t, kept == front_fixed + FRONT_QUEUE_KEPT + FRONT_PIECE, "once the burst was read, the connection counted %d, not %d: its piece and 64 KiB of room are kept a while", kept, front_fixed + FRONT_QUEUE_KEPT + FRONT_PIECE)
		for sync.atomic_load(&spaces.held) != front_fixed && time.tick_since(start) < 10 * time.Second {
			async.yield()
		}
		rested := time.tick_since(start)
		testing.expectf(t, spaces.held == front_fixed && spaces.live == front_fixed, "once the burst was read, the connection still counted %d and %d, not %d", spaces.held, spaces.live, front_fixed)
		testing.expectf(t, rested >= FRONT_KEEP_MS * time.Millisecond / 2, "the connection let go of its piece and room %v after the burst was read, not after about %d ms", rested, FRONT_KEEP_MS)
		_, cut := front_way_end(&w)
		testing.expect(t, !cut, "the device was let go of")
		testing.expectf(t, spaces.held == 0 && spaces.live == 0, "%d and %d left counted", spaces.held, spaces.live)
		front_space_done(&spaces, budget)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_lifts_a_devices_rate_when_more_comes_after_nothing :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		budget := front_space_budget(&spaces, "s")
		w := front_way_open(listener, at, budget)
		for sync.atomic_load(&spaces.held) == 0 {
			async.yield()
		}
		async.mutex_lock(&spaces.mutex)
		x := spaces.holders[0]
		async.mutex_unlock(&spaces.mutex)
		sync.mutex_lock(&x.mutex)
		x.rate, x.rated = 1 << 10, front_now() - 60_000
		sync.mutex_unlock(&x.mutex)
		front_way_send(&w, 64 << 10)
		start := time.tick_now()
		for time.tick_since(start) < 10 * time.Second {
			sync.mutex_lock(&x.mutex)
			came := x.given + len(x.queue) - x.head + x.giving
			sync.mutex_unlock(&x.mutex)
			if came > 0 {
				break
			}
			async.yield()
		}
		sync.mutex_lock(&x.mutex)
		rate := front_rate_now(x, front_now())
		sync.mutex_unlock(&x.mutex)
		testing.expectf(t, rate >= 0.99 * FRONT_RATE_SEED, "a device that read 1 KiB/s a minute ago and then had nothing to read reads at %.0f bytes a second once more comes, not about %.0f", rate, f64(FRONT_RATE_SEED))
		_, cut := front_way_end(&w)
		testing.expect(t, !cut, "the device was let go of")
		front_space_done(&spaces, budget)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(private = "file")
Held_Run :: struct {
	front, client: net.TCP_Socket,
	budget:        ^Front_Budget,
	done:          bool,
}

@(private = "file")
held_run :: proc(r: ^Held_Run) {
	front_hold(r.front, r.client, FRONT_HELD, r.budget, Client_Address{})
	sync.atomic_store(&r.done, true)
}

@(private = "file")
Picked :: struct {
	listener:       net.TCP_Socket,
	at:             net.Endpoint,
	run:            ^Held_Run,
	picks:          int,
	left:           bool,
	other, through: net.TCP_Socket,
	reused:         bool,
}

@(test)
front_lets_go_of_a_device_that_cannot_leave_while_it_is_let_go_of :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		spaces := Front_Spaces{most = 64 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		d, e := front_space_budget(&spaces, "d"), front_space_budget(&spaces, "e")
		engine, _ := async.dial_tcp(at)
		front, _ := accept_plainly(listener, engine)
		device, _ := async.dial_tcp(at)
		client, _ := accept_plainly(listener, device)
		small := i32(16 << 10)
		posix.setsockopt(posix.FD(device), posix.SOL_SOCKET, .RCVBUF, &small, size_of(small))
		send_buffer(client, 16 << 10)
		run := Held_Run{front = front, client = client, budget = d}
		running := async.go(held_run, &run)
		piece := make([]byte, 512 << 10, context.temp_allocator)
		send_all(engine, piece)
		for sync.atomic_load(&d.held) + queued_between(client, device) < len(piece) {
			async.yield()
		}
		picked := Picked{listener = listener, at = at, run = &run}
		spaces.picked_data = &picked
		spaces.picked = proc(x: ^Front_Held, data: rawptr) {
			p := (^Picked)(data)
			p.picks += 1
			if x.client != p.run.client {
				return
			}
			front_shut(p.run.front)
			front_shut(p.run.client)
			start := time.tick_now()
			for !sync.atomic_load(&x.gone) && time.tick_since(start) < 10 * time.Second {
				async.yield()
			}
			start = time.tick_now()
			for !sync.atomic_load(&p.run.done) && time.tick_since(start) < 300 * time.Millisecond {
				async.yield()
			}
			p.left = sync.atomic_load(&p.run.done)
			if p.left {
				front, client := p.run.front, p.run.client
				async.close(front)
				async.close(client)
				p.other, _ = async.dial_tcp(p.at)
				p.through, _ = accept_plainly(p.listener, p.other)
				p.reused = p.other == front || p.other == client || p.through == front || p.through == client
			}
		}
		way := front_way_open(listener, at, e)
		sync.atomic_store(&spaces.all, 1)
		front_way_send(&way, 32 << 10)
		front_ways_settle({way})
		_, way_cut := front_way_end(&way)
		async.await(running)
		testing.expect(t, picked.picks == 1 && !way_cut, "the stopped device was not the one picked")
		testing.expectf(t, !picked.left, "the device picked to be let go of left before it was, and the front then shut down sockets it no longer owned (a new connection had their numbers: %v)", picked.reused)
		if picked.left {
			alive := send_all(picked.other, {1})
			n, _ := recv_within(picked.through, time.Second)
			testing.expectf(t, alive && n == 1, "an unrelated connection was cut")
			async.close(picked.other)
			async.close(picked.through)
		} else {
			async.close(front)
			async.close(client)
		}
		async.close(engine)
		async.close(device)
		front_space_done(&spaces, d)
		front_space_done(&spaces, e)
		testing.expectf(t, len(spaces.holders) == 0 && spaces.live == 0, "%d devices and %d bytes left", len(spaces.holders), spaces.live)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_reads_the_memory_it_may_use :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-memory-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(root)
	defer os.remove_all(root)
	Case :: struct {
		name:   string,
		files:  []struct {
			path, text: string,
		},
		limit:  int,
		known:  bool,
	}
	cases := []Case{
		{"a leaf with no limit under a parent with one", {{"/proc/self/cgroup", "0::/a/b\n"}, {"/sys/fs/cgroup/a/b/memory.max", "max\n"}, {"/sys/fs/cgroup/a/memory.max", "1073741824\n"}, {"/proc/meminfo", "MemTotal:       16384000 kB\nMemFree: 1 kB\n"}}, 1 << 30, true},
		{"no cgroup namespace, a limit on the leaf", {{"/proc/self/cgroup", "0::/system.slice/zsp.service\n"}, {"/sys/fs/cgroup/system.slice/zsp.service/memory.max", "536870912\n"}, {"/sys/fs/cgroup/memory.max", "max\n"}, {"/proc/meminfo", "MemTotal:       16384000 kB\n"}}, 512 << 20, true},
		{"cgroup v1, a limit on a parent", {{"/proc/self/cgroup", "12:pids:/docker/x\n4:cpu,memory:/docker/x\n1:name=systemd:/docker/x\n"}, {"/sys/fs/cgroup/memory/docker/x/memory.limit_in_bytes", "9223372036854771712\n"}, {"/sys/fs/cgroup/memory/docker/memory.limit_in_bytes", "805306368\n"}, {"/proc/meminfo", "MemTotal:       16384000 kB\n"}}, 768 << 20, true},
		{"no limit but the machine's", {{"/proc/self/cgroup", "0::/\n"}, {"/sys/fs/cgroup/memory.max", "max\n"}, {"/proc/meminfo", "MemTotal:       524288 kB\n"}}, 512 << 20, true},
		{"nothing to read", {}, 0, false},
	}
	for c, i in cases {
		at := fmt.tprintf("%s/%d", root, i)
		os.make_directory_all(at)
		for file in c.files {
			path := strings.concatenate({at, file.path}, context.temp_allocator)
			os.make_directory_all(path[:strings.last_index_byte(path, '/')])
			_ = os.write_entire_file(path, file.text)
		}
		limit, known := front_memory(at)
		testing.expectf(t, limit == c.limit && known == c.known, "%s: %d (%v), not %d", c.name, limit, known, c.limit)
	}
	fit := 3276 if front_fixed == 80 << 10 else (256 << 20) / front_fixed
	testing.expectf(t, fit < FRONT_MOST && front_connections(FRONT_MOST, 256 << 20) == fit && front_connections(FRONT_MOST, 512 << 20) == FRONT_MOST && front_connections(FRONT_MOST, 0) == 1, "connections fit: %d in 256 MiB, %d in 64 GiB", front_connections(FRONT_MOST, 256 << 20), front_connections(FRONT_MOST, 64 << 30))
	testing.expectf(t, front_all_budget(fmt.tprintf("%s/0", root)) == 256 << 20, "a quarter of 1 GiB is %d", front_all_budget(fmt.tprintf("%s/0", root)))
	testing.expectf(t, front_all_budget(fmt.tprintf("%s/4", root)) == FRONT_ALL_BUDGET, "with nothing known, %d", front_all_budget(fmt.tprintf("%s/4", root)))
}

@(test)
front_sheds_across_the_devices_of_one_space_and_not_another :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		spaces := Front_Spaces{most = 1 << 20, all = FRONT_ALL_BUDGET}
		defer front_spaces_destroy(&spaces)
		budgets := [3]^Front_Budget{front_space_budget(&spaces, "s"), front_space_budget(&spaces, "t"), front_space_budget(&spaces, "s")}
		sizes := [3]int{768 << 10, 896 << 10, 640 << 10}
		ways: [3]Front_Way
		for i in 0 ..< 3 {
			ways[i] = front_way_open(listener, at, budgets[i])
		}
		for i in 0 ..< 3 {
			front_way_send(&ways[i], sizes[i])
			front_ways_settle(ways[:i + 1])
		}
		held: [3]int
		for w, i in ways {
			held[i] = w.held
		}
		for &w, i in ways {
			got, cut := front_way_end(&w)
			if i == 0 {
				testing.expectf(t, cut, "the device holding most of its space's budget, %d, was kept; all held %v", held[0], held)
			} else {
				testing.expectf(t, !cut && got == w.sent && w.sent == sizes[i], "device %d, held %d, got %d of %d, cut %v; all held %v", i, held[i], got, w.sent, cut, held)
			}
		}
		for x in budgets {
			front_space_done(&spaces, x)
		}
		testing.expectf(t, len(spaces.budgets) == 0, "%d budgets kept once their spaces were done", len(spaces.budgets))
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(private = "file")
send_buffer :: proc(socket: net.TCP_Socket, size: int) {
	size := i32(size)
	posix.setsockopt(posix.FD(socket), posix.SOL_SOCKET, .SNDBUF, &size, size_of(size))
}

@(private = "file")
linger_under :: proc(flood: bool) -> (took: time.Duration, ok: bool) {
	Sender :: struct {
		device: net.TCP_Socket,
		flood:  bool,
	}
	Took :: struct {
		took: time.Duration,
		ok:   bool,
	}
	r, err := async.run(proc(flood: bool) -> (got: Took) {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		device, dial_err := async.dial_tcp(at)
		if dial_err != nil {
			return
		}
		defer async.close(device)
		client, accept_err := accept_from(listener, device)
		if accept_err != nil {
			return
		}
		f := Front{most = 8, per_client = 8}
		front_shares(&f)
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
		from: Client_Address
		front_admit(f, from)
		began := time.tick_now()
		passing := async.go(front_pass, client, from, false, f)
		send_all(device, transmute([]byte)string("GET /nothing HTTP/1.1\r\nHost: x\r\n\r\n"))
		sender := async.go(proc(s: Sender) {
			defer net.shutdown(s.device, .Send)
			async.timeout(6 * time.Second)
			chunk := make([]byte, 16 << 10 if s.flood else 1)
			defer delete(chunk)
			for {
				if !s.flood && async.sleep(100 * time.Millisecond) != nil {
					return
				}
				if _, err := async.send_tcp(s.device, chunk); err != nil {
					return
				}
			}
		}, Sender{device, flood})
		async.await(passing)
		got.took = time.tick_since(began)
		async.cancel(sender)
		async.await(sender)
		got.ok = f.counts.total == 0
		return
	}, flood)
	return r.took, err == nil && r.ok
}

@(private = "file")
accept_plainly :: proc(listener, dialer: net.TCP_Socket) -> (net.TCP_Socket, net.Accept_Error) {
	mine, _ := net.bound_endpoint(dialer)
	for {
		c, from, err := async.accept_tcp(listener)
		if err != nil {
			return {}, err
		}
		if from.port == mine.port {
			return c, nil
		}
		async.close(c)
	}
}

@(test)
front_keeps_connections_alive :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	socket, err := net.create_socket(.IP4, .TCP)
	testing.expect(t, err == nil)
	defer net.close(socket)
	tcp := socket.(net.TCP_Socket)
	keep_alive(tcp)
	on: i32
	size := posix.socklen_t(size_of(on))
	posix.getsockopt(posix.FD(tcp), posix.SOL_SOCKET, .KEEPALIVE, &on, &size)
	testing.expect(t, on != 0)
	when ODIN_OS == .Linux {
		idle: i32
		posix.getsockopt(posix.FD(tcp), i32(posix.Protocol.TCP), posix.Sock_Option(4), &idle, &size)
		testing.expect_value(t, idle, 60)
	}
}

@(test)
front_reads_the_engines_endpoint :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	u, ok := front_engine("http://localhost:6420/base/")
	testing.expect(t, ok)
	testing.expect_value(t, u.host, "localhost:6420")
	testing.expect_value(t, u.name, "localhost")
	testing.expect_value(t, u.port, 6420)
	testing.expect_value(t, u.base, "/base")
	u, ok = front_engine("http://10.0.0.1")
	testing.expect(t, ok)
	testing.expect_value(t, u.port, 80)
	_, ok = front_engine("https://engine")
	testing.expect(t, !ok)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		engine, dial_err := front_dial({host = "localhost", name = "localhost", port = at.port})
		testing.expect(t, dial_err == nil, "localhost, looked up")
		async.close(engine)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(private = "file")
Through :: struct {
	engine_got, device_got: [dynamic]byte,
}

@(private = "file")
through_front :: proc(t: ^testing.T, answer: string, then_device: string, then_engine: string) -> (got: Through, ok: bool) {
	Engine :: struct {
		listener:   net.TCP_Socket,
		answer:     string,
		then:       string,
		got:        ^[dynamic]byte,
	}
	listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
	if listen_err != nil {
		return
	}
	defer async.close(listener)
	engine_at, _ := net.bound_endpoint(listener)
	got.engine_got = make([dynamic]byte, context.temp_allocator)
	got.device_got = make([dynamic]byte, context.temp_allocator)
	engine := async.go(proc(e: Engine) {
		async.timeout(20 * time.Second)
		conn: net.TCP_Socket
		buf: [4096]byte
		n: int
		for {
			c, _, err := async.accept_tcp(e.listener)
			if err != nil {
				return
			}
			got, end, ok := read_head(c, buf[:], 5 * time.Second)
			if ok && end >= 0 && strings.has_prefix(string(buf[:got]), "GET /gateway/") {
				conn, n = c, got
				break
			}
			async.close(c)
		}
		defer async.close(conn)
		append(e.got, ..buf[:n])
		send_all(conn, transmute([]byte)strings.concatenate({e.answer, e.then}, context.temp_allocator))
		async.timeout(2 * time.Second)
		for {
			got, recv_err := async.recv_tcp(conn, buf[:])
			if recv_err != nil || got == 0 {
				return
			}
			append(e.got, ..buf[:got])
		}
	}, Engine{listener, answer, then_engine, &got.engine_got})

	front_listener, _ := async.listen_tcp({net.IP4_Loopback, 0})
	defer async.close(front_listener)
	front_at, _ := net.bound_endpoint(front_listener)
	device, dial_err := async.dial_tcp(front_at)
	if dial_err != nil {
		return
	}
	defer async.close(device)
	client, _ := accept_from(front_listener, device)
	f := Front{token = "tok", namespace = "ns", pool = "pl", most = 8, per_client = 8}
	front_shares(&f)
	f.upstream = {host = "engine", name = "127.0.0.1", port = engine_at.port}
	f.counts = new(Front_Counts, context.temp_allocator)
	f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
	f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
	from: Client_Address
	front_admit(f, from)
	passing := async.go(front_pass, client, from, false, f)
	send_all(device, transmute([]byte)upgrade_head())
	if then_device != "" {
		async.sleep(50 * time.Millisecond)
		send_all(device, transmute([]byte)then_device)
		async.sleep(50 * time.Millisecond)
	}
	read_to_end(device, &got.device_got, 3 * time.Second)
	net.shutdown(device, .Send)
	async.await(passing)
	async.await(engine)
	testing.expect_value(t, f.counts.total, 0)
	return got, true
}

@(test)
front_passes_on_only_after_the_engine_switches :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		refused := "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 5\r\n\r\nbusy!"
		got, ok := through_front(t, refused, "GET /namespaces HTTP/1.1\r\nHost: x\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nno")
		testing.expect(t, ok)
		testing.expect_value(t, string(got.device_got[:]), refused)
		request := string(got.engine_got[:])
		testing.expect(t, strings.has_prefix(request, "GET /gateway/zsp-relay" + SPACE + "?rvt-namespace=ns&rvt-method=getOrCreate&rvt-key=" + SPACE[1:] + "&rvt-runner=pl HTTP/1.1\r\n"), request)
		testing.expect(t, strings.contains(request, "\r\nx-rivet-token: tok\r\n"), request)
		testing.expect(t, strings.has_suffix(request, "\r\n\r\n") && strings.count(request, "\r\n\r\n") == 1, "the engine got the front's request and nothing more")

		SWITCHED :: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
		forgotten := sync.atomic_load(&front_temp_forgotten)
		got, ok = through_front(t, SWITCHED, "frames up", "frames down")
		testing.expectf(t, sync.atomic_load(&front_temp_forgotten) > forgotten, "the front kept the temporary memory of a connection's handshake while it passed the connection on")
		testing.expect(t, ok)
		testing.expect_value(t, string(got.device_got[:]), SWITCHED + "frames down")
		testing.expect(t, strings.has_suffix(string(got.engine_got[:]), "\r\n\r\nframes up"), string(got.engine_got[:]))
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_passes_back_only_a_whole_answer :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		SWITCHED :: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
		OWN :: "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
		Case :: struct {
			answer, device_got: string,
		}
		cases := []Case{
			{"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n" + SWITCHED, SWITCHED + "frames down"},
			{"HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 503 Service Unavailable\r\nContent-Length: 2\r\n\r\nno", "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 2\r\n\r\nno"},
			{"HTTP/1.1 204 No Content\r\n\r\n", "HTTP/1.1 204 No Content\r\n\r\n"},
			{"HTTP/1.1 503 Service Unavailable\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nno\r\n0\r\n\r\n", OWN},
			{"HTTP/1.1 500 Internal Server Error\r\n\r\nuntil the end", OWN},
			{"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\nno!", OWN},
			{"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 70000\r\n\r\n", OWN},
			{"HTTP/1.0 101 Switching Protocols\r\n\r\n", OWN},
			{"SSH-2.0-nothing like it\r\n\r\n", OWN},
		}
		for c in cases {
			got, ok := through_front(t, c.answer, "", "frames down")
			testing.expect(t, ok)
			testing.expect_value(t, string(got.device_got[:]), c.device_got)
		}
		testing.expect_value(t, status_code("HTTP/1.1 200 OK\r\n"), 200)
		testing.expect_value(t, status_code("HTTP/1.1 101\r\n"), 101)
		testing.expect_value(t, status_code("HTTP/1.1 2000 OK\r\n"), -1)
		testing.expect_value(t, status_code("HTTP/2 200\r\n"), -1)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(test)
front_accept_waits_out_failures_and_ends_when_cancelled :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		q: testlog.Quiet
		defer testlog.destroy(&q)
		context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true)
		socket, socket_err := net.create_socket(.IP4, .TCP)
		testing.expect(t, socket_err == nil)
		f := Front{listener = socket.(net.TCP_Socket), most = 8, per_client = 8}
		front_shares(&f)
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
		accepted, _ := async.chan_make(Accepted, 1, context.temp_allocator)
		defer async.chan_destroy(accepted)
		acceptor := async.go(front_accept, f, accepted)
		for start := time.tick_now(); !testlog.heard(&q, "trying again in 1000 ms") && time.tick_since(start) < TEST_DEADLINE; {
			async.sleep(10 * time.Millisecond)
		}
		testing.expect(t, !async.chan_is_closed(accepted), "a failure is no end")
		said := testlog.kept(&q)
		testing.expectf(t, strings.count(said, "accept failed") == 2 && strings.contains(said, "trying again in 10 ms") && strings.contains(said, "trying again in 1000 ms"), "said once as it began to wait, and once at the longest wait: %s", said)
		lk := new(asleep.Looks)
		defer free(lk)
		asleep.looks_begin(lk)
		defer asleep.looks_end(lk)
		asleep.awaiting(lk)
		async.cancel(acceptor)
		async.await(acceptor)
		if in_time, late := asleep.awaited_within(lk, 100 * time.Millisecond, "the acceptor, cancelled in a wait of a second, ended"); !in_time {
			testing.expect(t, in_time, late)
		}
		testing.expect(t, async.chan_is_closed(accepted))
		return true
	}, t, async.Options{loops = 1})
	testing.expect(t, err == nil && result)
}

@(test)
front_cancelled_lets_go_of_everything :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, _ := async.listen_tcp({net.IP4_Loopback, 0})
		at, _ := net.bound_endpoint(listener)
		f := Front{listener = listener, most = 8, per_client = 8}
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
		serving := async.go(front_serve, f)
		devices: [3]net.TCP_Socket
		for &d in devices {
			d, _ = async.dial_tcp(at)
		}
		for i := 0; i < 100; i += 1 {
			sync.mutex_lock(&f.counts.mutex)
			total := f.counts.total
			sync.mutex_unlock(&f.counts.mutex)
			if total >= 3 {
				break
			}
			async.sleep(10 * time.Millisecond)
		}
		testing.expectf(t, f.counts.total >= 3, "%d held", f.counts.total)
		async.cancel(serving)
		async.await(serving)
		testing.expect_value(t, f.counts.total, 0)
		testing.expect_value(t, len(f.counts.by_client), 0)
		for d in devices {
			n, recv_err := recv_within(d, 5 * time.Second)
			testing.expectf(t, n == 0 && recv_err == nil, "closed, not %d bytes (%v)", n, recv_err)
			async.close(d)
		}
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(private = "file")
accept_from :: proc(listener, dialer: net.TCP_Socket) -> (net.TCP_Socket, net.Accept_Error) {
	mine, _ := net.bound_endpoint(dialer)
	async.timeout(10 * time.Second)
	for {
		c, from, err := async.accept_tcp(listener)
		if err != nil {
			return {}, err
		}
		if from.port == mine.port {
			return c, nil
		}
		async.close(c)
	}
}

@(private = "file")
recv_within :: proc(socket: net.TCP_Socket, within: time.Duration) -> (int, net.TCP_Recv_Error) {
	async.timeout(within)
	buf: [16]byte
	return async.recv_tcp(socket, buf[:])
}

@(private = "file")
read_to_end :: proc(socket: net.TCP_Socket, into: ^[dynamic]byte, within: time.Duration) {
	async.timeout(within)
	buf: [4096]byte
	for {
		n, err := async.recv_tcp(socket, buf[:])
		if err != nil || n == 0 {
			return
		}
		append(into, ..buf[:n])
	}
}

@(test)
front_reads_a_proxy_header :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	v4 := Client_Address{10 = 0xff, 11 = 0xff, 12 = 192, 13 = 0, 14 = 2, 15 = 7}
	v1 := "PROXY TCP4 192.0.2.7 198.51.100.1 51000 443\r\nGET / HTTP/1.1\r\n"
	n, named, result := proxy_header(transmute([]byte)v1)
	testing.expect_value(t, result, Proxy_Read.Done)
	testing.expect_value(t, n, strings.index(v1, "GET"))
	testing.expect_value(t, named.? or_else {}, v4)
	_, _, result = proxy_header(transmute([]byte)v1[:20])
	testing.expect_value(t, result, Proxy_Read.More)
	six := "PROXY TCP6 2001:db8::1 2001:db8::2 51000 443\r\n"
	_, named, result = proxy_header(transmute([]byte)six)
	testing.expect(t, result == .Done && named != nil && (named.?)[0] == 0x20 && (named.?)[15] == 1)
	_, named, result = proxy_header(transmute([]byte)string("PROXY UNKNOWN\r\n"))
	testing.expect(t, result == .Done && named == nil, "the proxy's own")
	for bad in ([]string{
		"GET / HTTP/1.1\r\n",
		"PROXY TCP4 nonsense 1.2.3.4 1 2\r\n",
		"PROXY TCP5 1.2.3.4 1.2.3.4 1 2\r\n",
		"PROXZ",
		"PROXY TCP4 192.0.2 198.51.100.1 51000 443\r\n",
		"PROXY TCP4 192.0.2.7 198.51.100 51000 443\r\n",
		"PROXY TCP4 192.0.2.7 2001:db8::2 51000 443\r\n",
		"PROXY TCP4 192.0.2.7 198.51.100.1 65536 443\r\n",
		"PROXY TCP4 192.0.2.7 198.51.100.1 51000 0443\r\n",
		"PROXY TCP4 192.0.2.7 198.51.100.1 51000 -1\r\n",
		"PROXY TCP6 2001:db8::1 192.0.2.7 51000 443\r\n",
		"PROXY TCP6 [2001:db8::1] 2001:db8::2 51000 443\r\n",
	}) {
		_, _, result = proxy_header(transmute([]byte)bad)
		testing.expectf(t, result == .Bad, "%q: %v", bad, result)
	}

	v2 := make([dynamic]byte, context.temp_allocator)
	append(&v2, PROXY_V2_SIGNATURE)
	append(&v2, 0x21, 0x11, 0, 12 + 4)
	append(&v2, 192, 0, 2, 7, 198, 51, 100, 1, 0xc7, 0x38, 0x01, 0xbb)
	append(&v2, 0x04, 0, 1, 0)
	whole := len(v2)
	append(&v2, "GET")
	n, named, result = proxy_header(v2[:])
	testing.expect(t, result == .Done && n == whole && named != nil && named.? == v4, "v2, over IPv4")
	_, _, result = proxy_header(v2[:20])
	testing.expect_value(t, result, Proxy_Read.More)
	local := make([dynamic]byte, context.temp_allocator)
	append(&local, PROXY_V2_SIGNATURE)
	append(&local, 0x20, 0x00, 0, 0)
	n, named, result = proxy_header(local[:])
	testing.expect(t, result == .Done && n == 16 && named == nil, "v2 LOCAL: the proxy's own")
	local[12] = 0x31
	_, _, result = proxy_header(local[:])
	testing.expect_value(t, result, Proxy_Read.Bad)

	unix := make([dynamic]byte, context.temp_allocator)
	append(&unix, PROXY_V2_SIGNATURE)
	append(&unix, 0x21, 0x31, 0, 216)
	for _ in 0 ..< 216 {
		append(&unix, 0)
	}
	n, named, result = proxy_header(unix[:])
	testing.expect(t, result == .Done && n == 16 + 216 && named == nil, "v2 over UNIX: the proxy's own")
	for family in ([]byte{0x12, 0x22, 0x32 + 0x10, 0x01}) {
		v2[13] = family
		_, _, result = proxy_header(v2[:])
		testing.expectf(t, result == .Bad, "family %x: %v", family, result)
	}
	v2[13] = 0x11

	long := make([dynamic]byte, context.temp_allocator)
	append(&long, PROXY_V2_SIGNATURE)
	append(&long, 0x21, 0x11, 0xff, 0xff)
	append(&long, 192, 0, 2, 7, 198, 51, 100, 1, 0xc7, 0x38, 0x01, 0xbb)
	_, _, result = proxy_header(long[:20])
	testing.expect_value(t, result, Proxy_Read.More)
	n, named, result = proxy_header(long[:])
	testing.expect(t, result == .Done && n == 16 + 65535 && named.? == v4, "the longest the spec allows")
	result = through_proxy(t, long[:], 65535 - 12)
	testing.expect_value(t, result, Proxy_Read.Done)
}

@(private = "file")
through_proxy :: proc(t: ^testing.T, header: []byte, rest: int) -> Proxy_Read {
	Proxied :: struct {
		header: []byte,
		rest:   int,
	}
	got, err := async.run(proc(p: Proxied) -> Proxy_Read {
		listener, _ := async.listen_tcp({net.IP4_Loopback, 0})
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		proxy, dial_err := async.dial_tcp(at)
		if dial_err != nil {
			return .Bad
		}
		defer async.close(proxy)
		client, _ := accept_from(listener, proxy)
		defer async.close(client)
		async.timeout(10 * time.Second)
		sender := async.go(proc(p: Proxied, proxy: net.TCP_Socket) {
			async.timeout(10 * time.Second)
			send_all(proxy, p.header)
			zeros: [4096]byte
			for left := p.rest; left > 0; left -= min(left, len(zeros)) {
				send_all(proxy, zeros[:min(left, len(zeros))])
			}
			send_all(proxy, transmute([]byte)string("GET"))
		}, p, proxy)
		f := Front{most = 8, per_client = 8}
		front_shares(&f)
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
		buf: [FRONT_HEAD_MOST]byte
		n, _, ok := read_proxy(f, client, buf[:], {})
		async.await(sender)
		after := make([dynamic]byte, context.temp_allocator)
		append(&after, ..buf[:n])
		for len(after) < 3 {
			more: [16]byte
			got, recv_err := async.recv_tcp(client, more[:])
			if recv_err != nil || got == 0 {
				break
			}
			append(&after, ..more[:got])
		}
		return .Done if ok && string(after[:]) == "GET" else .Bad
	}, Proxied{header, rest})
	testing.expect(t, err == nil)
	return got
}

@(test)
front_knows_its_proxies_and_clients :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	list, ok := parse_trusted("10.0.0.0/8, 127.0.0.1,fd00::/8", context.temp_allocator)
	testing.expect(t, ok && len(list) == 3)
	{
		mapped, mapped_ok := parse_trusted("::ffff:10.0.0.0/104,::/0", context.temp_allocator)
		testing.expect(t, mapped_ok && len(mapped) == 2)
		g := Front{trusted = mapped}
		testing.expect(t, is_trusted(g, client_address(net.parse_address("10.1.2.3"))))
		testing.expect(t, !is_trusted(g, client_address(net.parse_address("11.1.2.3"))), "::/0 is IPv6's alone")
		testing.expect(t, is_trusted(g, client_address(net.parse_address("2001:db8::1"))))
	}
	f := Front{trusted = list}
	front_shares(&f)
	at :: proc(s: string) -> Client_Address {
		return client_address(net.parse_address(s))
	}
	testing.expect(t, is_trusted(f, at("10.200.3.4")))
	testing.expect(t, is_trusted(f, at("127.0.0.1")))
	testing.expect(t, !is_trusted(f, at("127.0.0.2")))
	testing.expect(t, !is_trusted(f, at("11.0.0.1")))
	testing.expect(t, is_trusted(f, at("fd12::5")))
	testing.expect(t, !is_trusted(f, at("fe80::1")))
	for bad in ([]string{
		"10.0.0.0/33", "nonsense", "::1/129", "10.0.0.0/x",
		"::ffff:10.0.0.0/8", "::ffff:0:0/95",
		"10.0.0.0/-0", "10.0.0.0/+8", "10.0.0.0/08", "10.0.0.0/", "fd00::/", "10.0.0.0/8/8",
		"10.0.0.1:80", "[::1]:80", "[::1]", "fe80::1%eth0",
		"10.100.1", "10.1", "10", "10.0.0.256", "010.0.0.1", "10.0.0.0.0", "::ffff:10.1",
	}) {
		_, parsed := parse_trusted(bad, context.temp_allocator)
		testing.expectf(t, !parsed, "%q", bad)
	}
	testing.expect_value(t, client_group(at("2001:db8:1:2:aaaa::1")), client_group(at("2001:db8:1:2:bbbb::9")))
	testing.expect(t, client_group(at("2001:db8:1:2::1")) != client_group(at("2001:db8:1:3::1")))
	testing.expect_value(t, client_group(at("192.0.2.7")), at("192.0.2.7"))
	testing.expect(t, client_group(at("192.0.2.7")) != client_group(at("192.0.2.8")))
}

@(test)
front_holds_how_many_spaces_devices_connect_to :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	key :: proc(i: int) -> string {
		digits := "0123456789abcdef"
		k := make([]byte, 64, context.temp_allocator)
		for &x, j in k {
			x = digits[(i + j) % 16]
		}
		k[0] = digits[i / 16 % 16]
		return string(k)
	}
	at :: proc(start: time.Tick, seconds: int) -> time.Tick {
		return time.tick_add(start, time.Duration(seconds) * time.Second)
	}
	address :: proc(s: string) -> Client_Address {
		return client_group(client_address(net.parse_address(s)))
	}
	start := time.tick_now()

	{
		r := space_rate_make({client = 3, network = 5, all = 100})
		defer space_rate_destroy(r)
		a, b := address("192.0.2.1"), address("192.0.2.2")
		for i in 0 ..< 3 {
			refusal, _ := space_admit(r, a, key(i), at(start, i))
			testing.expect_value(t, refusal, Space_Refusal.None)
		}
		refusal, say := space_admit(r, a, key(0), at(start, 10))
		testing.expect(t, refusal == .None && !say, "a space it connected to counts once")
		refusal, say = space_admit(r, a, key(3), at(start, 10))
		testing.expect(t, refusal == .Client && say, "one more is turned away, and said")
		refusal, say = space_admit(r, a, key(4), at(start, 20))
		testing.expect(t, refusal == .Client && !say, "said once a minute")
		refusal, _ = space_admit(r, b, key(3), at(start, 20))
		testing.expect_value(t, refusal, Space_Refusal.None)
		refusal, _ = space_admit(r, a, key(3), at(start, 60))
		testing.expect_value(t, refusal, Space_Refusal.None)
		refusal, _ = space_admit(r, a, key(4), at(start, 60))
		testing.expect_value(t, refusal, Space_Refusal.Client)
		refusal, _ = space_admit(r, b, key(5), at(start, 200))
		testing.expect_value(t, refusal, Space_Refusal.None)
		testing.expect_value(t, queue.len(r.records), 1)
		testing.expect_value(t, len(r.counts[.Client]), 1)
		testing.expect_value(t, len(r.seen[.Client]), 1)
	}
	{
		r := space_rate_make({client = 3, network = 5, all = 100})
		defer space_rate_destroy(r)
		for i in 0 ..< 5 {
			refusal, _ := space_admit(r, address(fmt.tprintf("2001:db8:1:%x::1", i)), key(i), start)
			testing.expect_value(t, refusal, Space_Refusal.None)
		}
		refusal, _ := space_admit(r, address("2001:db8:1:ff::1"), key(5), start)
		testing.expect_value(t, refusal, Space_Refusal.Network)
		refusal, _ = space_admit(r, address("2001:db8:1:ff::1"), key(0), start)
		testing.expect_value(t, refusal, Space_Refusal.None)
		refusal, _ = space_admit(r, address("2001:db8:2::1"), key(5), start)
		testing.expect_value(t, refusal, Space_Refusal.None)
	}
	{
		r := space_rate_make({client = 3, network = 5, all = 4})
		defer space_rate_destroy(r)
		for i in 0 ..< 4 {
			refusal, _ := space_admit(r, address(fmt.tprintf("198.51.100.%d", i)), key(i), start)
			testing.expect_value(t, refusal, Space_Refusal.None)
		}
		refusal, say := space_admit(r, address("198.51.100.9"), key(9), start)
		testing.expect(t, refusal == .All && say)
		refusal, _ = space_admit(r, address("198.51.100.9"), key(1), start)
		testing.expect_value(t, refusal, Space_Refusal.None)
	}
	{
		r := space_rate_make({client = 3, tracked = 2})
		defer space_rate_destroy(r)
		space_admit(r, address("198.51.100.1"), key(1), start)
		space_admit(r, address("198.51.100.2"), key(1), start)
		refusal, say := space_admit(r, address("198.51.100.3"), key(1), start)
		testing.expect(t, refusal == .Full && say)
		refusal, _ = space_admit(r, address("198.51.100.1"), key(1), at(start, 1))
		testing.expect_value(t, refusal, Space_Refusal.None)
		refusal, _ = space_admit(r, address("198.51.100.3"), key(1), at(start, 61))
		testing.expect_value(t, refusal, Space_Refusal.None)
	}
}

@(private = "file")
looked_up: [2]int

@(test)
front_dials_ipv4_then_ipv6 :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		held, hold_err := net.listen_tcp({net.IP4_Loopback, 0})
		if !testing.expectf(t, hold_err == nil, "%v", hold_err) {
			return false
		}
		defer net.close(held)
		held_at, _ := net.bound_endpoint(held)
		listener: net.TCP_Socket
		holding: net.TCP_Socket
		port := 0
		for attempt := 0; attempt < 20 && port == 0; attempt += 1 {
			s, dial_err := net.dial_tcp(held_at)
			if dial_err != nil {
				continue
			}
			at, _ := net.bound_endpoint(s)
			l, listen_err := async.listen_tcp({net.IP6_Loopback, at.port})
			if listen_err != nil {
				net.close(s)
				continue
			}
			listener, holding, port = l, s, at.port
		}
		if port == 0 {
			testing.expect(t, false, "no port free on both IPv4's loopback and IPv6's")
			return false
		}
		defer async.close(listener)
		defer net.close(holding)

		names := new(Names, context.temp_allocator)
		names.lookup = proc(name: string, six: bool) -> (net.Address, net.Network_Error) {
			looked_up[1 if six else 0] += 1
			return net.IP6_Loopback if six else net.IP4_Loopback, nil
		}
		u := Upstream{name = "engine.example", port = port, names = names}
		accepted := 0
		for _ in 0 ..< 2 {
			engine, dial_err := front_dial(u)
			testing.expectf(t, dial_err == nil, "%v", dial_err)
			if dial_err == nil {
				if c, accept_err := accept_from(listener, engine); accept_err == nil {
					accepted += 1
					async.close(c)
				}
				async.close(engine)
			}
		}
		testing.expect_value(t, accepted, 2)
		testing.expect_value(t, looked_up, [2]int{1, 1})

		names.families[0].at = time.tick_add(time.tick_now(), -FRONT_NAME_MS * time.Millisecond)
		names.families[1].at = names.families[0].at
		front_dial_and_close(u)
		testing.expect_value(t, looked_up, [2]int{2, 2})

		names.lookup = proc(name: string, six: bool) -> (net.Address, net.Network_Error) {
			looked_up[1 if six else 0] += 1
			return nil, net.Resolve_Error.Unable_To_Resolve
		}
		names.families[0].at = time.tick_add(time.tick_now(), -FRONT_NAME_MS * time.Millisecond)
		names.families[1].at = names.families[0].at
		engine, dial_err := front_dial(u)
		testing.expectf(t, dial_err == nil, "%v", dial_err)
		async.close(engine)
		testing.expect_value(t, looked_up, [2]int{3, 3})
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

@(private = "file")
front_dial_and_close :: proc(u: Upstream) {
	if engine, err := front_dial(u); err == nil {
		async.close(engine)
	}
}

@(test)
front_holds_a_48s_connections :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_DEADLINE)
	f := Front{most = 1000, per_client = 2}
	front_shares(&f)
	f.counts = new(Front_Counts, context.temp_allocator)
	f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
	f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
	address :: proc(s: string) -> Client_Address {
		return client_group(client_address(net.parse_address(s)))
	}
	for i in 0 ..< 2 * FRONT_NETWORK_TIMES {
		testing.expect(t, front_admit(f, address(fmt.tprintf("2001:db8:1:%x::1", i / 2))))
	}
	testing.expect(t, !front_admit(f, address("2001:db8:1:ff::1")), "the /48's are full")
	testing.expect(t, front_admit(f, address("2001:db8:2::1")), "another /48's are not")
	testing.expect(t, !front_admit(f, address("2001:db8:1:0::2")), "nor is a full client let in")
	front_release(f.counts, address("2001:db8:1:3::1"))
	testing.expect(t, front_admit(f, address("2001:db8:1:ff::1")), "one let go of makes room")
	for i in 0 ..< 2 * FRONT_NETWORK_TIMES + 2 {
		testing.expect(t, front_admit(f, address(fmt.tprintf("198.51.%d.1", i / 2))), "IPv4 by address alone")
	}
}

@(test)
front_reads_its_environment :: proc(t: ^testing.T) {
	NAMES :: [?]string{"FRONT", "FRONT_MOST", "FRONT_SPACES_PER_MINUTE", "FRONT_TRUSTED"}
	before: [len(NAMES)]Maybe(string)
	for name, i in NAMES {
		if value, had := os.lookup_env(name, context.temp_allocator); had {
			before[i] = value
		}
	}
	defer for name, i in NAMES {
		if value, had := before[i].?; had {
			os.set_env(name, value)
		} else {
			os.unset_env(name)
		}
	}
	key := zsp.Key32{1 = 7}
	engine := rivet.Config{endpoint = "http://engine:6420", token = "t", namespace = "n", pool = "p"}

	os.set_env("FRONT", "127.0.0.1:8787")
	os.set_env("FRONT_MOST", "12")
	os.set_env("FRONT_SPACES_PER_MINUTE", "0")
	os.set_env("FRONT_TRUSTED", "10.0.0.0/8")
	f, problem := front_from_env(engine, key, context.temp_allocator)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, net.endpoint_to_string(f.listen, context.temp_allocator), "127.0.0.1:8787")
	testing.expect_value(t, f.engine, "http://engine:6420")
	testing.expect_value(t, f.token, "t")
	testing.expect_value(t, f.pool, "p")
	testing.expect_value(t, f.key, key)
	testing.expect_value(t, f.most, 12)
	testing.expect_value(t, f.spaces_per_minute, -1)
	testing.expect_value(t, len(f.trusted), 1)

	os.set_env("FRONT_SPACES_PER_MINUTE", "-3")
	_, problem = front_from_env(engine, key, context.temp_allocator)
	testing.expect(t, problem != "", "a negative number of spaces is not taken for the default")
	os.set_env("FRONT_SPACES_PER_MINUTE", "0")

	os.set_env("FRONT", "nowhere")
	_, problem = front_from_env(engine, key, context.temp_allocator)
	testing.expect(t, problem != "", "FRONT that is no host:port is said")

	k, ok := parse_key("0700000000000000000000000000000000000000000000000000000000000000")
	testing.expect(t, ok && k[0] == 7)
	_, ok = parse_key("07")
	testing.expect(t, !ok)
}

FRONT_MEMORY :: #config(FRONT_MEMORY, false)

@(test)
front_keeps_little_memory_for_an_idle_connection :: proc(t: ^testing.T) {
	when !FRONT_MEMORY {
		return
	}
	testing.set_fail_timeout(t, 4 * TEST_DEADLINE)
	result, err := async.run(proc(t: ^testing.T) -> bool {
		WARM :: 64
		MANY :: 1024
		_, files := raise_file_limit()
		if !testing.expectf(t, files >= 4 * (WARM + MANY) + FRONT_FILES_KEPT, "only %d descriptors may be open, not the %d that %d connections through the front take", files, 4 * (WARM + MANY) + FRONT_FILES_KEPT, WARM + MANY) {
			return false
		}
		SWITCHED :: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
		engine_listener, _ := async.listen_tcp({net.IP4_Loopback, 0})
		defer async.close(engine_listener)
		engine_at, _ := net.bound_endpoint(engine_listener)
		front_listener, _ := async.listen_tcp({net.IP4_Loopback, 0})
		defer async.close(front_listener)
		front_at, _ := net.bound_endpoint(front_listener)
		Engines :: struct {
			listener: net.TCP_Socket,
			kept:     [dynamic]net.TCP_Socket,
		}
		engines := Engines{listener = engine_listener}
		answering := async.go(proc(e: ^Engines) {
			buf: [4096]byte
			for {
				c, _, err := async.accept_tcp(e.listener)
				if err != nil {
					return
				}
				got, end, ok := read_head(c, buf[:], 5 * time.Second)
				if !ok || end < 0 || !strings.has_prefix(string(buf[:got]), "GET /gateway/") || !send_all(c, transmute([]byte)string(SWITCHED)) {
					async.close(c)
					continue
				}
				append(&e.kept, c)
			}
		}, &engines)
		f := Front{token = "tok", namespace = "ns", pool = "pl", most = 1 << 20, per_client = 1 << 20}
		front_shares(&f)
		f.upstream = {host = "engine", name = "127.0.0.1", port = engine_at.port}
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		f.counts.by_network = make(map[Client_Address]int, context.temp_allocator)
		all := sync.atomic_load(&front_spaces.all)
		sync.atomic_store(&front_spaces.all, 1 << 40)
		defer sync.atomic_store(&front_spaces.all, all)
		devices := make([dynamic]net.TCP_Socket, context.temp_allocator)
		passing := make([dynamic]async.Task(async.Nothing), context.temp_allocator)
		open :: proc(t: ^testing.T, f: Front, at: net.Endpoint, listener: net.TCP_Socket, devices: ^[dynamic]net.TCP_Socket, passing: ^[dynamic]async.Task(async.Nothing), count: int) -> bool {
			head := upgrade_head()
			for _ in 0 ..< count {
				device, dial_err := async.dial_tcp(at)
				if !testing.expectf(t, dial_err == nil, "%v", dial_err) {
					return false
				}
				client, _ := accept_from(listener, device)
				from: Client_Address
				front_admit(f, from)
				append(passing, async.go(front_pass, client, from, false, f))
				append(devices, device)
				send_all(device, transmute([]byte)head)
				got := 0
				for got < len(SWITCHED) {
					n, _ := recv_within(device, 5 * time.Second)
					if n <= 0 {
						break
					}
					got += n
				}
				if !testing.expectf(t, got == len(SWITCHED), "a device got %d bytes of its answer", got) {
					return false
				}
			}
			return true
		}
		ok := open(t, f, front_at, front_listener, &devices, &passing, WARM)
		async.sleep(time.Second)
		before := resident()
		ok = ok && open(t, f, front_at, front_listener, &devices, &passing, MANY)
		async.sleep(time.Second)
		after := resident()
		each := (after - before) / MANY
		log.infof("an idle connection through the front keeps %d bytes, of the %d counted for it with %d-byte pages (%d before %d connections, %d after)", each, front_fixed, posix.sysconf(._PAGESIZE), before, MANY, after)
		testing.expectf(t, ok && before > 0 && each < front_fixed - FRONT_PUMP_MOST, "an idle connection through the front keeps %d bytes, not under the %d it is counted as with room for what it is sent (%d before %d connections, %d after)", each, front_fixed - FRONT_PUMP_MOST, before, MANY, after)
		for d in devices {
			front_shut(d)
		}
		for c in engines.kept {
			front_shut(c)
		}
		for p in passing {
			async.await(p)
		}
		for d in devices {
			async.close(d)
		}
		async.cancel(answering)
		async.await(answering)
		for c in engines.kept {
			async.close(c)
		}
		delete(engines.kept)
		return true
	}, t)
	testing.expect(t, err == nil && result)
}
