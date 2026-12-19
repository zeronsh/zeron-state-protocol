#+build !wasi
#+build !js
#+build !freestanding
package client

import "core:net"
import "core:strings"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../pipe"

@(private)
Ws :: struct {
	c:        ^Client,
	socket:   net.TCP_Socket,
	has:      bool,
	dial_op:  ^nbio.Operation,
	recv_op:  ^nbio.Operation,
	send_op:  ^nbio.Operation,
	hello:    []byte,
	open:     bool,
	input:    [dynamic]byte,
	message:  [dynamic]byte,
	out:      [dynamic]byte,
	sent:     int,
	reading:  bool,
	dead:     bool,
}

@(private)
WS_READ :: 64 << 10

@(private)
WS_POLLS_MEET :: ODIN_OS == .Windows

@(private)
ws_dial :: proc(c: ^Client, hello: []byte) {
	ep, parsed := net.parse_endpoint(c.address)
	if !parsed {
		found, err := net.resolve_ip4(c.address)
		if err != nil {
			found, err = net.resolve_ip6(c.address)
		}
		if err != nil {
			c.ws = nil
			lost(c)
			return
		}
		ep = found
	}
	w := new(Ws)
	w.c = c
	w.hello = make([]byte, len(hello))
	copy(w.hello, hello)
	c.ws = w
	w.dial_op = nbio.dial_poly(ep, w, proc(op: ^nbio.Operation, w: ^Ws) {
		w.dial_op = nil
		c := w.c
		if op.dial.err != nil {
			ws_free(w)
			c.ws = nil
			lost(c)
			return
		}
		w.socket, w.has = op.dial.socket, true
		net.set_blocking(w.socket, false)
		nbio.set_socket_option(w.socket, .TCP_Nodelay, true)
		request := pipe.ws_request(c.address, "/")
		append(&w.out, ..transmute([]byte)request)
		if !ws_push(w) {
			ws_gone(w)
			return
		}
		ws_listen(w)
	}, timeout = 10 * time.Second)
}

@(private)
ws_listen :: proc(w: ^Ws) {
	w.recv_op = nbio.poll_poly(w.socket, .Receive, w, proc(op: ^nbio.Operation, w: ^Ws) {
		w.recv_op = nil
		when WS_POLLS_MEET {
			if w.send_op != nil {
				nbio.remove(w.send_op)
				w.send_op = nil
				defer if !w.dead && w.c.ws == w {
					if !ws_push(w) {
						ws_gone(w)
					}
				}
			}
		}
		ws_readable(w)
	})
}

@(private)
ws_readable :: proc(w: ^Ws) {
	c := w.c
	w.reading = true
	defer {
		w.reading = false
		if w.dead {
			ws_free(w)
		}
	}
	for _ in 0 ..< 16 {
		at := len(w.input)
		non_zero_resize(&w.input, at + WS_READ)
		n, err := net.recv_tcp(w.socket, w.input[at:])
		resize(&w.input, at + max(n, 0))
		if err == .Would_Block {
			break
		}
		if err != nil || n == 0 {
			ws_gone(w)
			return
		}
		if !ws_take(w) {
			if !w.dead {
				ws_gone(w)
			}
			return
		}
		if w.dead || c.ws != w {
			return
		}
		if n < WS_READ {
			break
		}
	}
	if len(w.input) == 0 && cap(w.input) > 4 * WS_READ {
		shrink(&w.input)
	}
	ws_listen(w)
}

@(private)
ws_take :: proc(w: ^Ws) -> bool {
	c := w.c
	used := 0
	defer {
		if !w.dead {
			remove_range(&w.input, 0, min(used, len(w.input)))
		}
	}
	if !w.open {
		head, whole := pipe.http_head(w.input[:])
		if !whole {
			return len(w.input) < 16 << 10
		}
		if !strings.contains(head.first, " 101 ") {
			return false
		}
		used = head.size
		w.open = true
		ws_send(c, w.hello)
		delete(w.hello)
		w.hello = nil
		later(c)
	}
	for {
		op, payload, n, fin, result := pipe.ws_take(w.input[used:], false)
		switch result {
		case .More:
			return true
		case .Broken:
			return false
		case .Message:
		}
		used += n
		switch op {
		case .Binary, .Continue:
			if !fin || len(w.message) > 0 {
				append(&w.message, ..payload)
				if len(w.message) > pipe.MAX_MESSAGE {
					return false
				}
				if !fin {
					continue
				}
				receive(c, w.message[:])
				clear(&w.message)
			} else {
				receive(c, payload)
			}
			if w.dead || c.ws != w {
				return true
			}
		case .Ping:
			ws_put(w, .Pong, payload)
		case .Close:
			return false
		case .Text, .Pong:
		}
	}
}

@(private)
ws_put :: proc(w: ^Ws, op: pipe.Opcode, payload: []byte) {
	pipe.ws_put(&w.out, op, payload, true)
	ws_pushed(w)
}

@(private)
ws_pushed :: proc(w: ^Ws) {
	if ws_push(w) {
		return
	}
	if w.reading {
		_ = net.shutdown(w.socket, .Both)
	} else {
		ws_gone(w)
	}
}

@(private)
ws_send :: proc(c: ^Client, bytes: []byte) {
	w := c.ws
	if w == nil || !w.has {
		return
	}
	for at := 0; at < len(bytes); at += MESSAGE_MOST {
		piece := bytes[at:][:min(MESSAGE_MOST, len(bytes) - at)]
		pipe.ws_put(&w.out, .Binary, piece, true)
	}
	ws_pushed(w)
}

@(private)
ws_push :: proc(w: ^Ws) -> bool {
	for w.sent < len(w.out) && w.send_op == nil {
		n, err := net.send_tcp(w.socket, w.out[w.sent:])
		w.sent += max(n, 0)
		if err == .Would_Block {
			w.send_op = nbio.poll_poly(w.socket, .Send, w, proc(op: ^nbio.Operation, w: ^Ws) {
				w.send_op = nil
				when WS_POLLS_MEET {
					if w.recv_op != nil {
						nbio.remove(w.recv_op)
						w.recv_op = nil
						ws_readable(w)
						if w.dead || w.c.ws != w {
							return
						}
					}
				}
				if !ws_push(w) {
					ws_gone(w)
				}
			})
			return true
		}
		if err != nil {
			return false
		}
	}
	if w.sent == len(w.out) {
		w.sent = 0
		clear(&w.out)
		if cap(w.out) > 4 * WS_READ {
			shrink(&w.out)
		}
	}
	return true
}

@(private)
ws_gone :: proc(w: ^Ws) {
	c := w.c
	if c.ws != w {
		return
	}
	ws_close(c)
	lost(c)
}

@(private)
ws_close :: proc(c: ^Client) {
	w := c.ws
	if w == nil {
		return
	}
	c.ws = nil
	if w.dial_op != nil {
		nbio.remove(w.dial_op)
		w.dial_op = nil
	}
	if w.recv_op != nil {
		nbio.remove(w.recv_op)
		w.recv_op = nil
	}
	if w.send_op != nil {
		nbio.remove(w.send_op)
		w.send_op = nil
	}
	if w.has && w.open && len(w.out) == w.sent {
		pipe.ws_put(&w.out, .Close, {0x03, 0xe8}, true)
		_, _ = net.send_tcp(w.socket, w.out[w.sent:])
	}
	if w.has {
		net.close(w.socket)
		w.has = false
	}
	if w.reading {
		w.dead = true
		return
	}
	ws_free(w)
}

@(private)
ws_free :: proc(w: ^Ws) {
	if w.has {
		net.close(w.socket)
	}
	delete(w.hello)
	delete(w.input)
	delete(w.message)
	delete(w.out)
	free(w)
}
