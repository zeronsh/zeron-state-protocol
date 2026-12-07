package zsp_rivet

import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "libs:odinlibs/async"
import "../../../tests/testlog"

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
	r, refusal := front_parse(upgrade_head("Sec-WebSocket-Protocol: zsp, rivet_token.secret\r\nOrigin: https://app\r\nX-Other: dropped\r\n", SPACE))
	testing.expect_value(t, refusal, "")
	testing.expect(t, r.upgrade)
	testing.expect_value(t, r.path, SPACE)
	queried, _ := front_parse(upgrade_head("", SPACE + "?rvt-key=other"))
	testing.expect_value(t, queried.path, SPACE + "?rvt-key=other") // the target as it is, which names no space: 404
	testing.expect(t, !strings.contains(r.pass, "rivet_token"), "a device's token is never passed on")
	testing.expect(t, !strings.contains(r.pass, "X-Other"), "nor a header the engine has no use for")
	testing.expect(t, strings.contains(r.pass, "Origin: https://app\r\n"))
	testing.expect(t, strings.contains(r.pass, "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"))
	// Connection may name upgrade among others, in any case.
	_, refusal = front_parse(upgrade_head("", SPACE, "Connection: keep-alive, UPGRADE\r\n"))
	testing.expect_value(t, refusal, "")

	plain, plain_refusal := front_parse("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	testing.expect_value(t, plain_refusal, "")
	testing.expect(t, !plain.upgrade)
	testing.expect_value(t, plain.path, "/")
}

@(test)
front_refuses_what_could_reach_the_engine_as_another_request :: proc(t: ^testing.T) {
	Case :: struct {
		head, refusal: string,
	}
	cases := []Case {
		// As the review sent it: Upgrade, but no Connection: upgrade (the gateway then read on, as requests of its own).
		{upgrade_head("", SPACE, ""), "400 Bad Request"},
		{upgrade_head("", SPACE, "Connection: keep-alive\r\n"), "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", "400 Bad Request"}, // no key
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: c2hvcnQ=\r\nSec-WebSocket-Version: 13\r\n\r\n", "400 Bad Request"}, // not 16 bytes
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n", "426 Upgrade Required"},
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n", "426 Upgrade Required"}, // no version
		{upgrade_head(), ""}, // the control: as it must be
		{upgrade_head("Upgrade: h2c\r\n"), "400 Bad Request"}, // said twice
		{upgrade_head("Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"), "400 Bad Request"},
		{upgrade_head("Host: other\r\n"), "400 Bad Request"},
		{upgrade_head("Content-Length: 30\r\n"), "400 Bad Request"}, // a body
		{upgrade_head("Transfer-Encoding: chunked\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\rGET /namespaces HTTP/1.1\r\n"), "400 Bad Request"}, // a bare CR
		{upgrade_head("X-A: b\nGET /namespaces HTTP/1.1\r\n"), "400 Bad Request"}, // a bare LF
		{upgrade_head("X-A: b\x00\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\x7f\r\n"), "400 Bad Request"},
		{upgrade_head("X-A: b\r\n folded\r\n"), "400 Bad Request"}, // obs-fold
		{upgrade_head("X-A : b\r\n"), "400 Bad Request"}, // space before the colon
		{upgrade_head("no colon\r\n"), "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", "400 Bad Request"}, // no Host
		{"POST " + SPACE + " HTTP/1.1\r\nHost: x\r\n\r\n", "405 Method Not Allowed"},
		{"GET " + SPACE + " HTTP/1.0\r\nHost: x\r\n\r\n", "505 HTTP Version Not Supported"},
		{"GET  " + SPACE + " HTTP/1.1\r\nHost: x\r\n\r\n", "400 Bad Request"},
		{"GET " + SPACE + " HTTP/1.1 x\r\nHost: x\r\n\r\n", "400 Bad Request"},
		{"GET http://engine/namespaces HTTP/1.1\r\nHost: x\r\n\r\n", "400 Bad Request"}, // not origin-form
		{"GET " + SPACE + " HTTP/1.1\r\nHost: x\r\n", "400 Bad Request"}, // no end
	}
	for c in cases {
		_, refusal := front_parse(c.head)
		testing.expectf(t, refusal == c.refusal, "%q: %q, not %q", c.head, refusal, c.refusal)
	}
}

@(test)
front_reads_a_head_from_what_is_new :: proc(t: ^testing.T) {
	// The end of a head split across reads is found, as is one in the first.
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
		server, _, accept_err := async.accept_tcp(listener)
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
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, listen_err := async.listen_tcp({net.IP4_Loopback, 0})
		if listen_err != nil {
			return false
		}
		defer async.close(listener)
		at, _ := net.bound_endpoint(listener)
		// device <-> front's client end; front's engine end <-> engine
		device, _ := async.dial_tcp(at)
		client, _, _ := async.accept_tcp(listener)
		front, _ := async.dial_tcp(at)
		engine, _, _ := async.accept_tcp(listener)
		defer {
			async.close(device)
			async.close(client)
			async.close(front)
			async.close(engine)
		}
		back := async.go(front_pump, front, client)
		forth := async.go(front_pump, client, front)
		buf: [64]byte
		// The device says its last and is done saying: the engine hears it, and its end.
		send_all(device, transmute([]byte)string("last"))
		net.shutdown(device, .Send)
		n, _ := async.recv_tcp(engine, buf[:])
		testing.expect_value(t, string(buf[:n]), "last")
		n, _ = async.recv_tcp(engine, buf[:])
		testing.expect_value(t, n, 0)
		// And the engine may go on saying, which the device hears, until it is done too.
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
front_keeps_connections_alive :: proc(t: ^testing.T) {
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
	// A name is looked up as it is dialled.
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

// A device's connection through front_pass to an engine of the test's: what the engine got, and what the device got.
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
		conn, _, err := async.accept_tcp(e.listener)
		if err != nil {
			return
		}
		defer async.close(conn)
		buf: [4096]byte
		n, end, ok := read_head(conn, buf[:], 5 * time.Second)
		if !ok || end < 0 {
			return
		}
		append(e.got, ..buf[:n])
		// The answer and what follows it in one send, so that the front reads them together, as it may any time.
		send_all(conn, transmute([]byte)strings.concatenate({e.answer, e.then}, context.temp_allocator))
		// Whatever else comes, until the front is done.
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
	client, _, _ := async.accept_tcp(front_listener)
	f := Front{token = "tok", namespace = "ns", pool = "pl", most = 8, per_client = 8}
	f.upstream = {host = "engine", name = "127.0.0.1", port = engine_at.port}
	f.counts = new(Front_Counts, context.temp_allocator)
	f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
	from: Client_Address
	front_admit(f, from)
	passing := async.go(front_pass, client, from, false, f)
	send_all(device, transmute([]byte)upgrade_head())
	if then_device != "" {
		async.sleep(50 * time.Millisecond) // after the request, as a client's frames come
		send_all(device, transmute([]byte)then_device)
	}
	read_to_end(device, &got.device_got, 3 * time.Second)
	net.shutdown(device, .Both)
	async.await(passing)
	async.await(engine)
	testing.expect_value(t, f.counts.total, 0)
	return got, true
}

@(test)
front_passes_on_only_after_the_engine_switches :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		// Not switched: the answer as it is, so far as its length goes, and then the end; nothing of the device's after
		// its request reaches the engine, nor anything the engine says after its answer the device.
		refused := "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 5\r\n\r\nbusy!"
		got, ok := through_front(t, refused, "GET /namespaces HTTP/1.1\r\nHost: x\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nno")
		testing.expect(t, ok)
		testing.expect_value(t, string(got.device_got[:]), refused)
		request := string(got.engine_got[:])
		testing.expect(t, strings.has_prefix(request, "GET /gateway/zsp-relay" + SPACE + "?rvt-namespace=ns&rvt-method=getOrCreate&rvt-key=" + SPACE[1:] + "&rvt-runner=pl HTTP/1.1\r\n"), request)
		testing.expect(t, strings.contains(request, "\r\nx-rivet-token: tok\r\n"), request)
		testing.expect(t, strings.has_suffix(request, "\r\n\r\n") && strings.count(request, "\r\n\r\n") == 1, "the engine got the front's request and nothing more")

		// Switched: what either end says passes, the 101 first.
		SWITCHED :: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
		got, ok = through_front(t, SWITCHED, "frames up", "frames down")
		testing.expect(t, ok)
		testing.expect_value(t, string(got.device_got[:]), SWITCHED + "frames down")
		testing.expect(t, strings.has_suffix(string(got.engine_got[:]), "\r\n\r\nframes up"), string(got.engine_got[:]))
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

// What the engine answers other than a 101: interim answers let go of, and a final one passed back only if it can be
// whole and alone.
@(test)
front_passes_back_only_a_whole_answer :: proc(t: ^testing.T) {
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

// The acceptor, failing, tries again after a pause, said; cancelled, it ends at once, its listener closed.
@(test)
front_accept_waits_out_failures_and_ends_when_cancelled :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		q: testlog.Quiet
		defer testlog.destroy(&q)
		context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true)
		// A socket that is not listening: every accept fails.
		socket, socket_err := net.create_socket(.IP4, .TCP)
		testing.expect(t, socket_err == nil)
		f := Front{listener = socket.(net.TCP_Socket), most = 8, per_client = 8}
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		accepted, _ := async.chan_make(Accepted, 1, context.temp_allocator)
		defer async.chan_destroy(accepted)
		acceptor := async.go(front_accept, f, accepted)
		async.sleep(300 * time.Millisecond)
		testing.expect(t, !async.chan_is_closed(accepted), "a failure is no end")
		said := testlog.kept(&q)
		// Said as the pauses begin, and again only once they reach a second.
		testing.expectf(t, strings.count(said, "accept failed") == 1, "%s", said)
		began := time.tick_now()
		async.cancel(acceptor)
		async.await(acceptor)
		testing.expectf(t, time.tick_since(began) < 100 * time.Millisecond, "ended in %v", time.tick_since(began))
		testing.expect(t, async.chan_is_closed(accepted))
		return true
	}, t)
	testing.expect(t, err == nil && result)
}

// The front, cancelled, lets go of every connection it held, and closes its listener.
@(test)
front_cancelled_lets_go_of_everything :: proc(t: ^testing.T) {
	result, err := async.run(proc(t: ^testing.T) -> bool {
		listener, _ := async.listen_tcp({net.IP4_Loopback, 0})
		at, _ := net.bound_endpoint(listener)
		f := Front{listener = listener, most = 8, per_client = 8}
		f.counts = new(Front_Counts, context.temp_allocator)
		f.counts.by_client = make(map[Client_Address]int, context.temp_allocator)
		serving := async.go(front_serve, f)
		devices: [3]net.TCP_Socket
		for &d in devices {
			d, _ = async.dial_tcp(at)
		}
		for i := 0; i < 100; i += 1 {
			sync.mutex_lock(&f.counts.mutex)
			total := f.counts.total
			sync.mutex_unlock(&f.counts.mutex)
			if total == 3 {
				break
			}
			async.sleep(10 * time.Millisecond)
		}
		testing.expect_value(t, f.counts.total, 3)
		async.cancel(serving)
		async.await(serving)
		testing.expect_value(t, f.counts.total, 0)
		testing.expect_value(t, len(f.counts.by_client), 0)
		for d in devices {
			buf: [16]byte
			n, recv_err := async.recv_tcp(d, buf[:])
			testing.expectf(t, n == 0, "closed, not %d bytes (%v)", n, recv_err)
			async.close(d)
		}
		_, dial_err := async.dial_tcp(at)
		testing.expect(t, dial_err != nil, "the listener is closed")
		return true
	}, t)
	testing.expect(t, err == nil && result)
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

// The PROXY protocol's header, either version, read whole or not yet, and anything else refused.
@(test)
front_reads_a_proxy_header :: proc(t: ^testing.T) {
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
	for bad in ([]string{"GET / HTTP/1.1\r\n", "PROXY TCP4 nonsense 1.2.3.4 1 2\r\n", "PROXY TCP5 1.2.3.4 1.2.3.4 1 2\r\n", "PROXZ"}) {
		_, _, result = proxy_header(transmute([]byte)bad)
		testing.expectf(t, result == .Bad, "%q: %v", bad, result)
	}

	// Version 2: PROXY over TCP and IPv4, with a TLV after the addresses; LOCAL; and one cut short.
	v2 := make([dynamic]byte, context.temp_allocator)
	append(&v2, PROXY_V2_SIGNATURE)
	append(&v2, 0x21, 0x11, 0, 12 + 4)
	append(&v2, 192, 0, 2, 7, 198, 51, 100, 1, 0xc7, 0x38, 0x01, 0xbb)
	append(&v2, 0x04, 0, 1, 0) // a TLV, passed over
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
	local[12] = 0x31 // version 3
	_, _, result = proxy_header(local[:])
	testing.expect_value(t, result, Proxy_Read.Bad)
}

// FRONT_TRUSTED's addresses and blocks; and the clients FRONT_PER_CLIENT counts by: an IPv6 address's /64.
@(test)
front_knows_its_proxies_and_clients :: proc(t: ^testing.T) {
	list, ok := parse_trusted("10.0.0.0/8, 127.0.0.1,fd00::/8", context.temp_allocator)
	testing.expect(t, ok && len(list) == 3)
	f := Front{trusted = list}
	at :: proc(s: string) -> Client_Address {
		return client_address(net.parse_address(s))
	}
	testing.expect(t, is_trusted(f, at("10.200.3.4")))
	testing.expect(t, is_trusted(f, at("127.0.0.1")))
	testing.expect(t, !is_trusted(f, at("127.0.0.2")))
	testing.expect(t, !is_trusted(f, at("11.0.0.1")))
	testing.expect(t, is_trusted(f, at("fd12::5")))
	testing.expect(t, !is_trusted(f, at("fe80::1")))
	for bad in ([]string{"10.0.0.0/33", "nonsense", "::1/129", "10.0.0.0/x"}) {
		_, parsed := parse_trusted(bad, context.temp_allocator)
		testing.expectf(t, !parsed, "%q", bad)
	}
	testing.expect_value(t, client_group(at("2001:db8:1:2:aaaa::1")), client_group(at("2001:db8:1:2:bbbb::9")))
	testing.expect(t, client_group(at("2001:db8:1:2::1")) != client_group(at("2001:db8:1:3::1")))
	testing.expect_value(t, client_group(at("192.0.2.7")), at("192.0.2.7"))
	testing.expect(t, client_group(at("192.0.2.7")) != client_group(at("192.0.2.8")))
}

@(test)
front_holds_how_many_spaces_one_address_connects_to :: proc(t: ^testing.T) {
	c := Front_Counts{spaces = make(map[Client_Address]Client_Spaces, context.temp_allocator)}
	defer for _, spaces in c.spaces {
		delete(spaces.seen)
	}
	a := client_address(net.parse_address("192.0.2.1"))
	b := client_address(net.parse_address("192.0.2.2"))
	key :: proc(i: int) -> string {
		digits := "0123456789abcdef"
		k := make([]byte, 64, context.temp_allocator)
		for &x, j in k {
			x = digits[(i + j) % 16]
		}
		return string(k)
	}
	start := time.tick_now()
	at :: proc(start: time.Tick, seconds: int) -> time.Tick {
		return time.tick_add(start, time.Duration(seconds) * time.Second)
	}
	for i in 0 ..< 3 {
		ok, _ := admit_space(&c, 3, a, key(i), at(start, i))
		testing.expect(t, ok)
	}
	ok, first := admit_space(&c, 3, a, key(0), at(start, 10))
	testing.expect(t, ok && !first, "a space it connected to counts once")
	ok, first = admit_space(&c, 3, a, key(3), at(start, 10))
	testing.expect(t, !ok && first, "one more is turned away, and said")
	ok, first = admit_space(&c, 3, a, key(4), at(start, 20))
	testing.expect(t, !ok && !first, "said once")
	ok, _ = admit_space(&c, 3, b, key(3), at(start, 20))
	testing.expect(t, ok, "another address has its own")
	// A minute after the first, one more may.
	ok, _ = admit_space(&c, 3, a, key(3), at(start, 60))
	testing.expect(t, ok)
	ok, _ = admit_space(&c, 3, a, key(4), at(start, 60))
	testing.expect(t, !ok)
	// And addresses that connected to none within the minute are let go of.
	ok, _ = admit_space(&c, 3, b, key(5), at(start, 200))
	testing.expect(t, ok)
	testing.expect_value(t, len(c.spaces), 1)
	testing.expect_value(t, len(c.spaces[b].seen), 1)
}
