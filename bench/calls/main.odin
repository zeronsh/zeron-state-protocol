/*
What a call's round trip costs, by the way it goes: run by bench/calls.py (./x bench calls), which starts the processes
it needs and says what this says as a table. Each mode says, on a line of standard output for each size, as JSON: the
round trip's p50, p90, p99 and max, in µs, of `calls` calls one after another once 1,000 have warmed it; calls a second
so; and calls a second with `window` under way at once.

	inproc <calls> <window> <bytes>[+<bytes>...]
		two clients of one host in this process, of its local space, through the host's in-memory pipes
		(zc.local_space): one calls, the other answers (zc.serve, zc.request); and a client calling the host itself,
		which answers in-process (host.host_serve)
	socket <address> <token> <calls> <window> <bytes>[+<bytes>...] [<device> <row name>]
		a client of zspd over its local WebSocket, calling zspd's own "echo" (zspd built with ZSP_BENCH), and another
		client of it, in this process, through zspd; or, given a device, that device's "echo", by whatever path zspd
		has to it
	floor-serve unix|tcp <path or port>
	clock
		what reading the clock costs: core:time's, a system call on Linux, and the C library's, which is not
	floor unix|tcp <path or port> <calls> <bytes>[+<bytes>...]
		the least a round trip between two processes can be: a blocking ping-pong of a message on a Unix or loopback TCP
		socket, with nothing else in the way
*/
package calls

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import zc "../../client"
import "../../host"
import "../../zsp"

WARM :: 1000

// Each call is timed by a clock read through the C library, from the vDSO: core:time's, on Linux a system call each
// time (see `clock`), would add some 0.8 µs to each. The same clock as core:time's, CLOCK_MONOTONIC_RAW.
tick_now :: proc "contextless" () -> time.Tick {
	ts: posix.timespec
	posix.clock_gettime(posix.Clock(4), &ts)
	return {_nsec = i64(ts.tv_sec) * 1e9 + i64(ts.tv_nsec)}
}

tick_since :: proc "contextless" (start: time.Tick) -> time.Duration {
	return time.tick_diff(start, tick_now())
}
WAIT :: 10 * time.Second

main :: proc() {
	args := os.args[1:]
	if len(args) == 0 {
		usage()
	}
	switch args[0] {
	case "inproc":
		if len(args) != 4 {
			usage()
		}
		inproc(number(args[1]), window(args[2]), sizes(args[3]))
	case "socket":
		if len(args) != 6 && len(args) != 8 {
			usage()
		}
		token, err := os.read_entire_file(args[2], context.allocator)
		if err != nil {
			fail("could not read the token")
		}
		device: Maybe(zc.Device_Id)
		name := ""
		if len(args) == 8 {
			bytes, ok := hex.decode(transmute([]byte)args[6])
			if !ok || len(bytes) != 32 {
				fail("a device is 64 hex digits")
			}
			d: zc.Device_Id
			copy(d[:], bytes)
			device, name = d, args[7]
		}
		socket(args[1], string(token), number(args[3]), window(args[4]), sizes(args[5]), device, name)
	case "clock":
		clock()
	case "floor-serve":
		if len(args) != 3 {
			usage()
		}
		floor_serve(args[1], args[2])
	case "floor":
		if len(args) != 5 {
			usage()
		}
		floor(args[1], args[2], number(args[3]), sizes(args[4]))
	case:
		usage()
	}
}

usage :: proc() -> ! {
	fmt.eprintln("bench-calls inproc|socket|floor-serve|floor ...: see bench/calls/main.odin")
	os.exit(2)
}

fail :: proc(why: string) -> ! {
	fmt.eprintln("bench-calls:", why)
	os.exit(1)
}

number :: proc(s: string) -> int {
	n, ok := strconv.parse_int(s)
	if !ok || n <= 0 {
		fail("not a number")
	}
	return n
}

// Calls under way at once, of those kept so: 0 for none kept so, as when profiling those one after another.
window :: proc(s: string) -> int {
	return 0 if s == "0" else number(s)
}

// Whether a row is to be run: all of them, unless BENCH_CALLS_ONLY names some part of its name.
wanted :: proc(row: string) -> bool {
	only := os.get_env("BENCH_CALLS_ONLY", context.temp_allocator)
	return only == "" || strings.contains(row, only)
}

sizes :: proc(s: string) -> []int {
	out: [dynamic]int
	s := s
	for part in strings.split_iterator(&s, "+") {
		n := number(part)
		if n > zsp.CALL_WINDOW {
			fail("a call's first message is 256 KiB at most")
		}
		append(&out, n)
	}
	return out[:]
}

payload_of :: proc(size: int) -> []byte {
	p := make([]byte, size)
	for &b, i in p {
		b = byte(i)
	}
	return p
}

// Says a row's figures, as JSON on a line.
report :: proc(row: string, size: int, samples: []time.Duration, sequential, pipelined: time.Duration, window: int, faults: int) {
	slice.sort(samples)
	us :: proc(d: time.Duration) -> f64 {return f64(d) / f64(time.Microsecond)}
	at :: proc(d: []time.Duration, p: f64) -> time.Duration {return d[min(int(f64(len(d)) * p), len(d) - 1)]}
	n := len(samples)
	pipe_rate := 0.0
	if pipelined > 0 {
		pipe_rate = f64(n) / time.duration_seconds(pipelined)
	}
	fmt.printfln(
		`{{"row":"%s","size":%d,"n":%d,"p50":%.2f,"p90":%.2f,"p99":%.2f,"max":%.2f,"seq_per_s":%.0f,"pipe_per_s":%.0f,"window":%d,"faults":%d}}`,
		row, size, n, us(at(samples, 0.5)), us(at(samples, 0.9)), us(at(samples, 0.99)), us(samples[n - 1]),
		f64(n) / time.duration_seconds(sequential), pipe_rate, window, faults,
	)
	os.flush(os.stdout)
}

// ---------------------------------------------------------------- calls by the Odin client

// Answers "echo-client": the first message, said back, and the call finished.
serve_echo :: proc(c: ^zc.Client, method: string) {
	_, err := zc.serve(c, 1, method, proc(_: rawptr, call: ^zc.Call, first: []byte) {
		zc.call_send(call, first)
		zc.call_finish(call)
	})
	if err != "" {
		fail(err)
	}
}

// Calls kept under way, `window` at once, until `count` are answered.
Pipelined :: struct {
	c:               ^zc.Client,
	device:          zc.Device_Id,
	method:          string,
	payload:         []byte,
	count, window:   int,
	started, done:   int,
	faults:          int,
}

pipelined_next :: proc(p: ^Pipelined) {
	call, err := zc.call(p.c, p.device, 1, p.method, p.payload)
	if err != "" {
		fail(err)
	}
	p.started += 1
	call.data = p
	call.on_data = proc(data: rawptr, _: ^zc.Call, message: []byte) -> bool {
		p := (^Pipelined)(data)
		if len(message) != len(p.payload) {
			p.faults += 1
		}
		return false
	}
	call.on_end = proc(data: rawptr, _: ^zc.Call) {
		p := (^Pipelined)(data)
		p.done += 1
		if p.started < p.count {
			pipelined_next(p)
		}
	}
	call.on_fault = proc(data: rawptr, _: ^zc.Call, _: zc.Fault) {
		p := (^Pipelined)(data)
		p.faults += 1
		p.done += 1
		if p.started < p.count {
			pipelined_next(p)
		}
	}
	zc.call_finish(call)
}

// Of each size: WARM calls, then `count` timed one after another by zc.request, then `count` kept `window` at once.
client_calls :: proc(row: string, c: ^zc.Client, device: zc.Device_Id, method: string, count, window: int, sizes: []int) {
	if !wanted(row) {
		return
	}
	samples := make([]time.Duration, count)
	defer delete(samples)
	for size in sizes {
		payload := payload_of(size)
		defer delete(payload)
		faults := 0
		for _ in 0 ..< WARM {
			answer, fault, ok := zc.request(c, device, 1, method, payload, WAIT)
			if !ok {
				fail(fmt.tprintf("%s: a call failed, %v", row, fault))
			}
			delete(answer)
		}
		began := tick_now()
		for i in 0 ..< count {
			start := tick_now()
			answer, _, ok := zc.request(c, device, 1, method, payload, WAIT)
			samples[i] = tick_since(start)
			if !ok || len(answer) != size {
				faults += 1
			}
			delete(answer)
		}
		sequential := tick_since(began)
		p := Pipelined {
			c       = c,
			device  = device,
			method  = method,
			payload = payload,
			count   = count,
			window  = window,
		}
		if window == 0 {
			report(row, size, samples, sequential, 0, window, faults)
			continue
		}
		began = tick_now()
		for p.started < min(window, count) {
			pipelined_next(&p)
		}
		if !zc.wait_until(c, proc(data: rawptr) -> bool {p := (^Pipelined)(data); return p.done >= p.count}, &p, 120 * time.Second) {
			fail(fmt.tprintf("%s: pipelined calls never all came back (%d of %d)", row, p.done, p.count))
		}
		report(row, size, samples, sequential, tick_since(began), window, faults + p.faults)
	}
}

// ---------------------------------------------------------------- in process

ALL :: "all"

credential :: proc(_: rawptr, s: ^zsp.Session, credential: []byte) {
	if s.role != .Open {
		zsp.session_accept(s)
		return
	}
	if string(credential) == ALL {
		@(static) grants := [?]zsp.Grant{{scope = 0, rights = {.Read, .Write, .Call}}}
		zsp.session_accept(s, grants[:])
		return
	}
	zsp.session_refuse(s)
}

inproc :: proc(count, window: int, sizes: []int) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-calls-*", context.allocator)
	if err != nil {
		fail("could not make a directory")
	}
	defer os.remove_all(root)
	dir, _ := filepath.join({root, "device"}, context.allocator)
	h: host.Host
	if !host.host_init(&h, {dir = dir, authenticate = credential}) {
		fail("the host would not start")
	}
	defer host.host_destroy(&h)
	host.host_serve(&h, "echo", proc(sp: ^host.Space, call: u64, from: host.Caller, scope: zsp.Scope, first: []byte) -> (^host.Call_Handler, zsp.Call_Fault) {
		@(static) done: host.Call_Handler
		host.call_send(sp, call, first)
		host.call_end(sp, call)
		return &done, .Cancelled
	})
	a := zc.local_space(&h, ALL)
	b := zc.local_space(&h, ALL)
	if !zc.wait_ready(a, WAIT) || !zc.wait_ready(b, WAIT) {
		fail("the clients never came up")
	}
	serve_echo(b, "echo-client")
	// Once the offer is had: a call after it, from b, is had after it.
	if _, _, ok := zc.request(b, h.device, 1, "echo", {1}, WAIT); !ok {
		fail("the host's echo never answered")
	}
	client_calls("inproc client>client", a, h.device, "echo-client", count, window, sizes)
	client_calls("inproc client>host", a, h.device, "echo", count, window, sizes)
	zc.close(a)
	zc.close(b)
	zc.flushed(a, WAIT)
	zc.flushed(b, WAIT)
	zc.destroy(a)
	zc.destroy(b)
}

// ---------------------------------------------------------------- over zspd's local WebSocket

socket :: proc(address, token_file: string, count, window: int, sizes: []int, device: Maybe(zc.Device_Id), name: string) {
	token := strings.trim_space(token_file)
	a := zc.open_websocket(address, token)
	if !zc.wait_ready(a, WAIT) {
		fail("the client never came up")
	}
	if to, ok := device.?; ok {
		// Until there is a path, which through a relay is dialled as it is first wanted.
		start := tick_now()
		for {
			_, _, answered := zc.request(a, to, 1, "echo", {1}, WAIT)
			if answered {
				break
			}
			if tick_since(start) > 30 * time.Second {
				fail("the other device never answered")
			}
			time.sleep(50 * time.Millisecond)
		}
		client_calls(name, a, to, "echo", count, window, sizes)
	} else {
		me := zc.me(a)
		if me == nil {
			fail("the node never said who it is")
		}
		self := me.id
		client_calls("socket client>zspd", a, self, "echo", count, window, sizes)
		b := zc.open_websocket(address, token)
		if !zc.wait_ready(b, WAIT) {
			fail("the second client never came up")
		}
		serve_echo(b, "echo-client")
		if _, _, answered := zc.request(b, self, 1, "echo", {1}, WAIT); !answered {
			fail("zspd's echo never answered")
		}
		client_calls("socket client>zspd>client", a, self, "echo-client", count, window, sizes)
		zc.close(b)
		zc.flushed(b, WAIT)
		zc.destroy(b)
	}
	zc.close(a)
	zc.flushed(a, WAIT)
	zc.destroy(a)
}

// ---------------------------------------------------------------- the floor

floor_socket :: proc(kind, at: string) -> (fd: posix.FD, addr: posix.sockaddr_storage, size: posix.socklen_t) {
	switch kind {
	case "unix":
		fd = posix.socket(.UNIX, .STREAM)
		un := (^posix.sockaddr_un)(&addr)
		un.sun_family = .UNIX
		path := transmute([]byte)at
		if len(path) >= len(un.sun_path) {
			fail("too long a path")
		}
		mem.copy(&un.sun_path[0], raw_data(path), len(path))
		size = posix.socklen_t(size_of(posix.sockaddr_un))
	case "tcp":
		fd = posix.socket(.INET, .STREAM)
		in4 := (^posix.sockaddr_in)(&addr)
		in4.sin_family = .INET
		port := number(at)
		in4.sin_port = posix.in_port_t(u16be(u16(port)))
		in4.sin_addr.s_addr = posix.in_addr_t(u32be(0x7f000001))
		size = posix.socklen_t(size_of(posix.sockaddr_in))
	case:
		usage()
	}
	if fd < 0 {
		fail("no socket")
	}
	return
}

nodelay :: proc(kind: string, fd: posix.FD) {
	if kind == "tcp" {
		one: i32 = 1
		posix.setsockopt(fd, posix.IPPROTO_TCP, posix.Sock_Option(posix.TCP_NODELAY), &one, size_of(one))
	}
}

// Reads exactly len(b) bytes: false at the end.
read_all :: proc(fd: posix.FD, b: []byte) -> bool {
	got := 0
	for got < len(b) {
		n := posix.recv(fd, &b[got], uint(len(b)) - uint(got), {})
		if n <= 0 {
			return false
		}
		got += int(n)
	}
	return true
}

write_all :: proc(fd: posix.FD, b: []byte) -> bool {
	sent := 0
	for sent < len(b) {
		n := posix.send(fd, &b[sent], uint(len(b)) - uint(sent), {})
		if n <= 0 {
			return false
		}
		sent += int(n)
	}
	return true
}

// Answers each message, a 4-byte length and that many bytes, with itself, for as long as the other end is there.
floor_serve :: proc(kind, at: string) {
	fd, addr, size := floor_socket(kind, at)
	one: i32 = 1
	posix.setsockopt(fd, posix.SOL_SOCKET, .REUSEADDR, &one, size_of(one))
	if kind == "unix" {
		os.remove(at)
	}
	if posix.bind(fd, (^posix.sockaddr)(&addr), size) != .OK || posix.listen(fd, 1) != .OK {
		fail("could not listen")
	}
	fmt.println("listening")
	os.flush(os.stdout)
	conn := posix.accept(fd, nil, nil)
	if conn < 0 {
		fail("could not accept")
	}
	nodelay(kind, conn)
	buf := make([]byte, zsp.CALL_WINDOW + 4)
	for {
		if !read_all(conn, buf[:4]) {
			break
		}
		n := int((^u32le)(&buf[0])^)
		if n > zsp.CALL_WINDOW || !read_all(conn, buf[4:][:n]) || !write_all(conn, buf[:4 + n]) {
			break
		}
	}
	posix.close(conn)
	posix.close(fd)
	if kind == "unix" {
		os.remove(at)
	}
}

floor :: proc(kind, at: string, count: int, sizes: []int) {
	fd, addr, size := floor_socket(kind, at)
	if posix.connect(fd, (^posix.sockaddr)(&addr), size) != .OK {
		fail("could not connect")
	}
	nodelay(kind, fd)
	samples := make([]time.Duration, count)
	for n in sizes {
		buf := payload_of(n + 4)
		(^u32le)(&buf[0])^ = u32le(n)
		back := make([]byte, n + 4)
		for _ in 0 ..< WARM {
			if !write_all(fd, buf) || !read_all(fd, back) {
				fail("the other end went")
			}
		}
		began := tick_now()
		for i in 0 ..< count {
			start := tick_now()
			if !write_all(fd, buf) || !read_all(fd, back) {
				fail("the other end went")
			}
			samples[i] = tick_since(start)
		}
		report(fmt.tprintf("floor %s ping-pong", kind), n, samples, tick_since(began), 0, 0, 0)
	}
	posix.close(fd)
}

// What reading the clock costs, in ns: core:time's tick_now, which on Linux is a system call, against the C library's
// clock_gettime, which the vDSO answers without one.
clock :: proc() {
	N :: 1_000_000
	start := time.tick_now()
	for _ in 0 ..< N {
		_ = time.tick_now()
	}
	odin := time.tick_since(start)
	start = time.tick_now()
	ts: posix.timespec
	for _ in 0 ..< N {
		posix.clock_gettime(.MONOTONIC, &ts)
	}
	libc := time.tick_since(start)
	fmt.printfln(`{{"row":"clock","core_time_ns":%.1f,"libc_ns":%.1f}}`, f64(odin) / N, f64(libc) / N)
}
