package zsp_rivet

import "core:log"
import "core:net"
import "core:strings"
import "core:time"
import "libs:odinlibs/async"
import "libs:odinlibs/nbio"

/*
The front: a relay address with no credential in it. Rivet's gateway lets nobody in without a token, and a self-hosted
engine (rivetdev/engine 3.1.2) has none that is good only for connecting and lasts: its admin token can list every
space's actor and destroy it, and the JWTs it mints, which can be held to the gateway alone, last a day at most. A
space's relay address is in its roster, which every member of the space holds, and keeps.

So the relay takes devices' connections itself, at `ws://<front>/<space>` as zspd's relay does, and passes each to the
gateway with the token it serves the engine with, which never leaves it: the request it makes is its own, naming the
space's actor in the relay's namespace and pool, and nothing else; what follows it, both ways, is passed on as it comes.
It answers `GET /` with the relay's key, as the relay on Durable Objects does, and anything that names no space with 404,
so that a key that is no space's never reaches the engine.

The engine is reached as RIVET_ENDPOINT says, over plain HTTP: the front belongs where the relay's own connection to the
engine is, beside it. Devices reach the front over plain WebSockets, as they do zspd's relay; what they say is sealed to
the relay's key whatever carries it. Put TLS before it for browsers on https pages, as for zspd's.
*/

Front :: struct {
	listen:    net.Endpoint,
	engine:    string, // RIVET_ENDPOINT: http://host:port, perhaps with a path
	token:     string,
	namespace: string,
	pool:      string,
	key:       [32]byte, // the relay's, which GET / answers
	listener:  net.TCP_Socket, // front_listen's
	upstream:  Upstream,
}

// Most a request's head may be, from a device.
FRONT_HEAD_MOST :: 16 << 10
// How long a device has to say its request.
FRONT_HEAD_MS :: 15_000

// Listens where the front is to, having found the engine: on an async task. False, and said, if it cannot.
front_listen :: proc(f: ^Front) -> bool {
	upstream, ok := front_engine(f.engine)
	if !ok {
		log.errorf("zsp-relay front: the engine's endpoint %q is not http://host[:port]: the front reaches it over plain HTTP", f.engine)
		return false
	}
	listener, err := async.listen_tcp(f.listen)
	if err != nil {
		log.errorf("zsp-relay front: cannot listen on %s: %v", net.endpoint_to_string(f.listen, context.temp_allocator), err)
		return false
	}
	f.listener, f.upstream = listener, upstream
	return true
}

// Serves devices until cancelled, on what front_listen made: on an async task.
front_serve :: proc(f: Front) {
	defer async.close(f.listener)
	for {
		client, _, accept_err := async.accept_tcp(f.listener)
		#partial switch accept_err {
		case nil:
			// What either end says goes on at once: a device's message is one small send, and waiting to fill a
			// segment would hold it until the other end's delayed acknowledgement, some 40 ms.
			nbio.set_socket_option(client, .TCP_Nodelay, true)
			async.go(front_pass, client, f, f.upstream)
		case .Interrupted, .Timeout:
			return
		case:
			log.warnf("zsp-relay front: accept failed: %v", accept_err)
			async.sleep(10 * time.Millisecond)
		}
	}
}

@(private)
Upstream :: struct {
	at:   net.Endpoint,
	host: string, // as the Host header says it
	base: string, // the endpoint's path, if any, without a trailing slash
}

@(private)
front_engine :: proc(endpoint: string) -> (u: Upstream, ok: bool) {
	rest := strings.trim_prefix(endpoint, "http://")
	if rest == endpoint {
		return
	}
	host := rest
	if i := strings.index_byte(rest, '/'); i >= 0 {
		host, u.base = rest[:i], strings.trim_right(rest[i:], "/")
	}
	u.host = host
	at, parsed := net.parse_endpoint(host)
	if !parsed {
		resolved, err := net.resolve_ip4(host)
		if err != nil {
			return
		}
		at = resolved
	}
	if at.port == 0 {
		at.port = 80
	}
	u.at = at
	return u, true
}

@(private)
front_pass :: proc(client: net.TCP_Socket, f: Front, upstream: Upstream) {
	defer async.close(client)
	buf: [FRONT_HEAD_MOST]byte
	n, end := 0, -1
	{
		async.timeout(FRONT_HEAD_MS * time.Millisecond)
		for end < 0 {
			if n == len(buf) {
				front_answer(client, "431 Request Header Fields Too Large", "")
				return
			}
			got, err := async.recv_tcp(client, buf[n:])
			if err != nil || got == 0 {
				return
			}
			n += got
			if i := strings.index(string(buf[:n]), "\r\n\r\n"); i >= 0 {
				end = i + 4
			}
		}
	}
	head := string(buf[:end])
	line_end := strings.index(head, "\r\n")
	parts := strings.split(head[:line_end], " ", context.temp_allocator)
	if len(parts) != 3 || parts[0] != "GET" {
		front_answer(client, "405 Method Not Allowed", "")
		return
	}
	path := parts[1]
	if q := strings.index_byte(path, '?'); q >= 0 {
		path = path[:q]
	}
	space := path[strings.last_index_byte(path, '/') + 1:]
	upgrade := false
	headers: strings.Builder
	strings.builder_init(&headers, context.temp_allocator)
	for line in strings.split_lines_iterator(&head) {
		colon := strings.index_byte(line, ':')
		if colon < 0 {
			continue
		}
		name := strings.to_lower(strings.trim_space(line[:colon]), context.temp_allocator)
		value := strings.trim_space(line[colon + 1:])
		switch name {
		case "upgrade":
			upgrade = strings.equal_fold(value, "websocket")
			fallthrough
		case "connection", "sec-websocket-key", "sec-websocket-version", "sec-websocket-extensions", "origin", "user-agent":
			strings.write_string(&headers, line)
			strings.write_string(&headers, "\r\n")
		case "sec-websocket-protocol":
			// What a device asks of the relay, and never a token of its own: the front's is the only one that counts.
			if !strings.contains(value, "rivet_token.") {
				strings.write_string(&headers, line)
				strings.write_string(&headers, "\r\n")
			}
		}
	}
	if !upgrade {
		if path == "/" || path == "" {
			key := f.key
			front_answer(client, "200 OK", hex(key[:]))
		} else {
			front_answer(client, "404 Not Found", "")
		}
		return
	}
	if !is_space(space) {
		front_answer(client, "404 Not Found", "")
		return
	}
	engine, err := async.dial_tcp(upstream.at)
	if err != nil {
		log.warnf("zsp-relay front: the engine at %s cannot be reached: %v", upstream.host, err)
		front_answer(client, "502 Bad Gateway", "")
		return
	}
	defer async.close(engine)
	nbio.set_socket_option(engine, .TCP_Nodelay, true)
	request := strings.concatenate({
		"GET ", upstream.base, "/gateway/", NAME, "/", space, "?rvt-namespace=", f.namespace, "&rvt-method=getOrCreate&rvt-key=",
		space, "&rvt-runner=", f.pool, " HTTP/1.1\r\nHost: ", upstream.host, "\r\nx-rivet-token: ", f.token, "\r\n",
		strings.to_string(headers), "\r\n",
	}, context.temp_allocator)
	if !send_all(engine, transmute([]byte)request) || !send_all(engine, buf[end:n]) {
		return
	}
	// Both ways, as it comes, until either end is done: then both are.
	back := async.go(front_pump, engine, client)
	front_pump(client, engine)
	async.await(back)
}

// What one end says, said to the other, until it is done or the other is gone; and then neither says more.
@(private)
front_pump :: proc(from, to: net.TCP_Socket) {
	buf: [32 << 10]byte
	for {
		n, err := async.recv_tcp(from, buf[:])
		if err != nil || n == 0 || !send_all(to, buf[:n]) {
			break
		}
	}
	net.shutdown(from, .Both)
	net.shutdown(to, .Both)
}

@(private)
send_all :: proc(socket: net.TCP_Socket, data: []byte) -> bool {
	for sent := 0; sent < len(data); {
		n, err := async.send_tcp(socket, data[sent:])
		if err != nil || n <= 0 {
			return false
		}
		sent += n
	}
	return true
}

@(private)
front_answer :: proc(client: net.TCP_Socket, status, body: string) {
	answer := strings.concatenate({"HTTP/1.1 ", status, "\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: ", int_text(len(body) + (1 if body != "" else 0)), "\r\n\r\n", body, "\n" if body != "" else ""}, context.temp_allocator)
	send_all(client, transmute([]byte)answer)
}

@(private)
int_text :: proc(n: int) -> string {
	buf := make([]byte, 20, context.temp_allocator)
	i := len(buf)
	for v := n; ; v /= 10 {
		i -= 1
		buf[i] = byte('0' + v % 10)
		if v < 10 {
			break
		}
	}
	return string(buf[i:])
}

// Whether a key is a space's: 64 lowercase hex digits, as devices say them.
is_space :: proc(key: string) -> bool {
	if len(key) != 64 {
		return false
	}
	for c in transmute([]byte)key {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}
