package main

import "base:runtime"
import "core:encoding/hex"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "../../host"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../../zsp"

METHOD :: "forward"
READ :: 32 << 10
DIAL_WAIT :: 15 * time.Second
ACCEPT_AGAIN :: 100 * time.Millisecond

Forward :: struct {
	scope:   zsp.Scope,
	urgency: u8,
	allowed: [dynamic]net.Endpoint,
	space:   ^host.Space,
}

Connect :: struct {
	at:        net.Endpoint,
	listener:  net.TCP_Socket,
	listening: bool,
	accepting: ^nbio.Operation,
	device:    zsp.Key32,
	to:        string,
}

forward: Forward

Join :: struct {
	using handler: host.Call_Handler,
	sp:        ^host.Space,
	call:      u64,
	socket:    net.TCP_Socket,
	connected: bool,
	dialling:  ^nbio.Operation,
	reading:   ^nbio.Operation,
	writing:   ^nbio.Operation,
	buf:       [READ]byte,
	out:       [dynamic]byte,
	sending:   [dynamic]byte,
	eof:       bool,
	heard_end: bool,
	shut:      bool,
	over:      bool,
	accepted:  bool,
	peer:      net.Endpoint,
	read:      int,
	written:   int,
}

join_new :: proc(sp: ^host.Space, accepted: bool, peer: net.Endpoint) -> ^Join {
	j := new(Join)
	j.sp, j.data = sp, j
	j.accepted, j.peer = accepted, peer
	j.on_data = proc(h: ^host.Call_Handler, call: u64, bytes: []byte) -> bool {
		j := (^Join)(h.data)
		if j.heard_end || j.over {
			return true
		}
		append(&j.out, ..bytes)
		join_write(j)
		return false
	}
	j.on_room = proc(h: ^host.Call_Handler, call: u64) {join_read((^Join)(h.data))}
	j.on_end = proc(h: ^host.Call_Handler, call: u64) {
		j := (^Join)(h.data)
		j.heard_end = true
		join_write(j)
	}
	j.on_fault = proc(h: ^host.Call_Handler, call: u64, fault: zsp.Call_Fault) {
		j := (^Join)(h.data)
		j.call = 0
		if fault == .Cancelled {
			join_reset(j, fmt.tprintf("call %d was cancelled by its other end", call))
		} else {
			join_reset(j, fmt.tprintf("call %d failed: %v", call, fault))
		}
	}
	return j
}

join_reset :: proc(j: ^Join, why: string) {
	log.warnf("forward: reset the connection %s %s%s: %s, after %d bytes read from it and %d written to it", "from" if j.accepted else "to", net.endpoint_to_string(j.peer, context.temp_allocator), fmt.tprintf(" (call %d)", j.call) if j.call != 0 else "", why, j.read, j.written)
	join_close(j)
}

system_said :: proc(op: ^nbio.Operation, err: any) -> string {
	return fmt.tprintf("%v (system error %d)", err, op.system_error)
}

join_attach :: proc(j: ^Join, socket: net.TCP_Socket) {
	j.socket, j.connected = socket, true
	nbio.set_socket_option(socket, .TCP_Nodelay, true)
	join_read(j)
	join_write(j)
}

join_read :: proc(j: ^Join) {
	if j.over || !j.connected || j.eof || j.reading != nil {
		return
	}
	room := min(host.call_room(j.sp, j.call), len(j.buf))
	if room <= 0 {
		return
	}
	j.reading = nbio.recv_poly(j.socket, {j.buf[:room]}, j, proc(op: ^nbio.Operation, j: ^Join) {
		j.reading = nil
		switch {
		case j.over:
			join_free(j)
		case op.recv.err != nil:
			join_reset(j, fmt.tprintf("reading it failed: %s", system_said(op, op.recv.err)))
		case op.recv.received == 0:
			j.eof = true
			host.call_end(j.sp, j.call)
			join_finish(j)
		case !host.call_send(j.sp, j.call, j.buf[:op.recv.received]):
			join_reset(j, fmt.tprintf("the call would not take the %d bytes read (room for %d)", op.recv.received, host.call_room(j.sp, j.call)))
		case:
			j.read += op.recv.received
			join_read(j)
		}
	})
}

join_write :: proc(j: ^Join) {
	if j.over || !j.connected || j.writing != nil {
		return
	}
	if len(j.out) == 0 {
		if j.heard_end && !j.shut {
			j.shut = true
			if err := net.shutdown(j.socket, .Send); err != nil {
				log.warnf("forward: could not end what is said on the connection %s %v (call %d): %v", "from" if j.accepted else "to", net.endpoint_to_string(j.peer, context.temp_allocator), j.call, err)
			}
			join_finish(j)
		}
		return
	}
	j.out, j.sending = j.sending, j.out
	j.writing = nbio.send_poly(j.socket, {j.sending[:]}, j, proc(op: ^nbio.Operation, j: ^Join) {
		j.writing = nil
		if j.over {
			join_free(j)
			return
		}
		if op.send.err != nil {
			join_reset(j, fmt.tprintf("writing to it failed, %d of %d bytes taken: %s", op.send.sent, len(j.sending), system_said(op, op.send.err)))
			return
		}
		j.written += op.send.sent
		host.call_consumed(j.sp, j.call, op.send.sent)
		clear(&j.sending)
		join_write(j)
	})
}

join_finish :: proc(j: ^Join) {
	if j.eof && j.shut && !j.over {
		j.call = 0
		join_close(j)
	}
}

join_close :: proc(j: ^Join) {
	if j.over {
		return
	}
	j.over = true
	if j.call != 0 {
		host.call_cancel(j.sp, j.call)
		j.call = 0
	}
	if j.connected {
		net.shutdown(j.socket, .Both)
		socket_cancel(j.socket)
	}
	join_free(j)
}

join_free :: proc(j: ^Join) {
	if !j.over || j.dialling != nil || j.reading != nil || j.writing != nil {
		return
	}
	if j.connected {
		net.close(j.socket)
	}
	delete(j.out)
	delete(j.sending)
	free(j)
}

serve_forward :: proc(sp: ^host.Space, call: u64, from: host.Caller, scope: zsp.Scope, first: []byte) -> (^host.Call_Handler, zsp.Call_Fault) {
	to, parsed := net.parse_endpoint(string(first))
	allowed := false
	for a in forward.allowed {
		allowed ||= parsed && a == to
	}
	if scope != forward.scope || !allowed {
		log.warnf("forward: refused call %d, to %q in scope %d: not allowed", call, string(first), scope)
		return nil, .Denied
	}
	j := join_new(sp, false, to)
	j.call = call
	j.dialling = nbio.dial_poly(to, j, proc(op: ^nbio.Operation, j: ^Join) {
		j.dialling = nil
		if j.over {
			if op.dial.err == nil {
				net.close(op.dial.socket)
			}
			join_free(j)
			return
		}
		if op.dial.err != nil {
			join_reset(j, fmt.tprintf("connecting failed: %s", system_said(op, op.dial.err)))
			return
		}
		join_attach(j, op.dial.socket)
	}, timeout = DIAL_WAIT)
	return j, .Cancelled
}

accepted :: proc(op: ^nbio.Operation, c: ^Connect) {
	c.accepting = nil
	if op.accept.err != nil {
		log.warnf("forward: could not accept a connection at %s: %s", net.endpoint_to_string(c.at, context.temp_allocator), system_said(op, op.accept.err))
		c.accepting = nbio.timeout_poly(ACCEPT_AGAIN, c, proc(_: ^nbio.Operation, c: ^Connect) {
			c.accepting = nbio.accept_poly(c.listener, c, accepted)
		})
		return
	}
	c.accepting = nbio.accept_poly(c.listener, c, accepted)
	j := join_new(forward.space, true, op.accept.client_endpoint)
	j.call = host.host_call(forward.space, c.device, forward.scope, METHOD, transmute([]byte)c.to, &j.handler, forward.urgency)
	if j.call == 0 {
		log.warnf("forward: refused the connection from %s at once: no call to %s could be made (no right, or no way there)", net.endpoint_to_string(op.accept.client_endpoint, context.temp_allocator), c.to)
		net.close(op.accept.client)
		free(j)
		return
	}
	join_attach(j, op.accept.client)
}

main :: proc() {
	os.exit(run())
}

USAGE :: "forward <dir> [--allow=<host:port>]... [--connect=<port>/<device>/<host:port>]... [--scope=N] [--urgency=N] [--no-udp] [--verbose]\n"

run :: proc() -> int {
	args := os.args[1:]
	if len(args) < 1 {
		os.write_string(os.stderr, USAGE)
		return 2
	}
	dir := args[0]
	forward = {scope = 1, urgency = zsp.URGENCY}
	config := host.Config{dir = dir, full = true, udp_port = 0}
	connects: [dynamic]^Connect
	defer {
		for c in connects {
			free(c)
		}
		delete(connects)
	}
	rest := args[1:]
	verbose := false
	for a in rest {
		switch {
		case strings.has_prefix(a, "--allow="):
			to, ok := net.parse_endpoint(a[8:])
			if !ok {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			append(&forward.allowed, to)
		case strings.has_prefix(a, "--connect="):
			parts := strings.split(a[10:], "/", context.temp_allocator)
			if len(parts) != 3 {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			port, parsed := strconv.parse_int(parts[0])
			key, hexed := zsp.hex_decode(transmute([]byte)parts[1], context.temp_allocator)
			if !parsed || port < 0 || port > 65535 || !hexed || len(key) != 32 {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			c := new(Connect)
			copy(c.device[:], key)
			c.to = parts[2]
			c.at, _ = net.parse_endpoint("127.0.0.1:0")
			c.at.port = port
			append(&connects, c)
		case strings.has_prefix(a, "--scope="):
			n, ok := strconv.parse_u64(a[8:])
			if !ok || n == 0 || n >= 1 << 32 - 1 {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			forward.scope = zsp.Scope(n)
		case strings.has_prefix(a, "--urgency="):
			n, ok := strconv.parse_u64(a[10:])
			if !ok || n > u64(zsp.URGENCY_LEAST) {
				os.write_string(os.stderr, USAGE)
				return 2
			}
			forward.urgency = u8(n)
		case a == "--no-udp":
			config.udp_port = nil
		case a == "--verbose":
			verbose = true
		case:
			os.write_string(os.stderr, USAGE)
			return 2
		}
	}
	context.logger = {
		lowest_level = .Debug if verbose else .Info,
		procedure    = proc(_: rawptr, level: runtime.Logger_Level, text: string, _: runtime.Logger_Options, _ := #caller_location) {
			fmt.eprintln(text)
		},
	}

	space: zsp.Key32
	name, err := os.read_entire_file(in_dir(dir, "space"), context.temp_allocator)
	if bytes, hexed := zsp.hex_decode(transmute([]byte)strings.trim_space(string(name)), context.temp_allocator); err != nil || !hexed || copy(space[:], bytes) != 32 {
		os.write_string(os.stderr, "no space here: make or join one with zspd first\n")
		return 1
	}
	h: host.Host
	if !host.host_init(&h, config) {
		return 1
	}
	defer host.host_destroy(&h)
	forward.space = host.space_open(&h, space)
	if forward.space == nil {
		os.write_string(os.stderr, "could not open the space\n")
		return 1
	}
	if line, rerr := os.read_entire_file(in_dir(dir, "relay"), context.temp_allocator); rerr == nil {
		parts := strings.fields(string(line), context.temp_allocator)
		key: []byte
		hexed: bool
		if len(parts) == 2 {
			key, hexed = zsp.hex_decode(transmute([]byte)parts[0], context.temp_allocator)
		}
		relay: zsp.Key32
		if !hexed || copy(relay[:], key) != 32 {
			os.write_string(os.stderr, "the relay file makes no sense\n")
			return 1
		}
		host.dial(&h, forward.space, relay, parts[1])
	}

	host.host_serve(&h, METHOD, serve_forward)
	defer for c in connects {
		nbio.remove(c.accepting)
		if c.listening {
			net.close(c.listener)
		}
	}
	lines := make([dynamic]string, context.temp_allocator)
	for c in connects {
		lerr: net.Network_Error
		if c.listener, lerr = nbio.listen_tcp(c.at); lerr != nil {
			os.write_string(os.stderr, "could not listen there\n")
			return 1
		}
		c.listening = true
		c.accepting = nbio.accept_poly(c.listener, c, accepted)
		bound, _ := net.bound_endpoint(c.listener)
		append(&lines, fmt.tprintf("listening on %s for %s", net.endpoint_to_string(bound, context.temp_allocator), c.to))
	}
	fmt.printfln("%s ready", hex.encode(h.device[:], context.temp_allocator))
	for line in lines {
		fmt.println(line)
	}
	os.flush(os.stdout)
	host.links_announce(&h)
	return 0 if host.host_run(&h) else 1
}

in_dir :: proc(dir, name: string) -> string {
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	return path
}
