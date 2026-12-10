#+build !js
package pipe

import "core:crypto"
import "core:crypto/sha2"
import "core:math/rand"
import "core:testing"
import "../zsp"

@(test)
websocket_round_trip :: proc(t: ^testing.T) {
	for size in ([]int{0, 5, 125, 126, 70_000}) {
		payload := make([]byte, size, context.temp_allocator)
		for &b, i in payload {
			b = byte(i * 7)
		}
		for client in ([]bool{false, true}) {
			w := make([dynamic]byte, context.temp_allocator)
			ws_put(&w, .Binary, payload, client)
			_, _, _, _, partial := ws_take(w[:len(w) - 1], masked = client)
			testing.expect_value(t, partial, Ws_Result.More)
			op, got, used, fin, result := ws_take(w[:], masked = client)
			testing.expect(t, fin && op == .Binary && result == .Message && used == len(w) && string(got) == string(payload))
		}
	}
	response := ws_response("dGhlIHNhbXBsZSBub25jZQ==")
	h, ok := http_head(transmute([]byte)response)
	testing.expect(t, ok && h.size == len(response))
	found := false
	for i in 0 ..< len(response) - 28 {
		found ||= response[i:][:28] == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
	}
	testing.expect(t, found)
}

@(test)
urls :: proc(t: ^testing.T) {
	u, ok := url_parse("wss://relay.example.com/abc")
	testing.expect(t, ok && u.secure && u.port == 443 && u.name == "relay.example.com" && u.path == "/abc")
	u, ok = url_parse("ws://127.0.0.1:8787")
	testing.expect(t, ok && !u.secure && u.port == 8787 && u.name == "127.0.0.1" && u.host == "127.0.0.1:8787" && u.path == "/")
	_, ok = url_parse("http://x/")
	testing.expect(t, !ok)
	u, ok = url_parse("ws://[::1]:8787/abc")
	testing.expect(t, ok && u.name == "::1" && u.port == 8787 && u.host == "[::1]:8787" && u.path == "/abc")
	u, ok = url_parse("wss://[2001:db8::1]")
	testing.expect(t, ok && u.name == "2001:db8::1" && u.port == 443 && u.path == "/")
	u, ok = url_parse("ws://example.com:65535/x?y")
	testing.expect(t, ok && u.port == 65535 && u.path == "/x?y")
	for bad in ([]string{
		"ws://example.com:18446744073709551696/abc",
		"ws://example.com:65536/",
		"ws://example.com:/",
		"ws://example.com:80:80/",
		"ws://::1:8787/",
		"ws://[::1/",
		"ws://[::1]8787/",
		"ws://[example.com]/",
		"ws://[]/",
		"ws://example.com/a\r\nX-Injected: 1",
		"ws://example.com\r\nX: 1/",
		"ws://example.com/a b",
		"ws://exa\x00mple.com/",
		"ws://example.com/\x7f",
		"ws://user@example.com/",
		"ws://example.com?x",
		"ws:///path",
	}) {
		_, ok = url_parse(bad)
		testing.expectf(t, !ok, "%q was taken", bad)
	}
}

@(test)
stun_round_trip :: proc(t: ^testing.T) {
	v6: Address
	for &b, i in v6.ip {
		b = byte(i + 1)
	}
	v6.port = 9999
	for want in ([]Address{address_v4(203, 0, 113, 9, 4242), v6}) {
		ask := stun_request()
		buf: [STUN_REPLY]byte
		got, ok := stun_address(ask[:], stun_answer(ask[:], want, buf[:]))
		testing.expect(t, ok && got == want)
	}
}

@(test)
parsers_survive_noise :: proc(t: ^testing.T) {
	state := rand.create(3)
	context.random_generator = rand.default_random_generator(&state)
	for _ in 0 ..< 4000 {
		b := make([]byte, rand.int_max(200), context.temp_allocator)
		for &x in b {
			x = byte(rand.uint32()) & (0xff if rand.int_max(3) == 0 else 0x13)
		}
		_, _, _, _, _ = ws_take(b, masked = false)
		_, _, _, _, _ = ws_take(b, masked = true)
		_, _ = http_head(b)
		_, _ = url_parse(string(b))
		ask := stun_request()
		if len(b) >= 20 {
			copy(b, []byte{1, 1})
			copy(b[4:], ask[4:])
		}
		_, _ = stun_address(ask[:], b)
		_, _ = packet_receiver(b)

		tls: Tls
		plain, w: [dynamic]byte
		tls_start(&tls, "x", &w)
		server := make([dynamic]byte, context.temp_allocator)
		append(&server, 22, 3, 3, 0, byte(len(b) + 4), 2, 0, 0, byte(len(b)))
		append(&server, ..b)
		tls_input(&tls, server[:], &plain, &w)
		tls_destroy(&tls)
		delete(plain)
		delete(w)

		l: Link
		link_init(&l)
		l.state = .Open
		zero := l.streams[0]
		for i in 0 ..< 20 {
			append(&l.chunks, Chunk{id = 0, lo = u64(i) * 50, hi = u64(i) * 50 + 50, kind = .Data})
			append(&l.sent, Sent{time = Time(i + 1), size = 100, chunk = u64(i), chunks = 1})
			l.in_flight += 100
		}
		resize(&zero.out, 1000)
		zero.out_next = 1000
		l.held, l.out_total = 1000, 1000
		if len(b) > 0 {
			b[0] = 2 + b[0] % 9
		}
		link_frames(&l, b, 1000)
		buf: [PACKET_MAX]byte
		_ = link_output(&l, buf[:], 2000)
		link_destroy(&l)
		free_all(context.temp_allocator)
	}
}

@(test)
websocket_frames_are_bounded :: proc(t: ^testing.T) {
	head :: proc(op: byte, n: u64) -> [10]byte {
		b: [10]byte
		b[0] = 0x80 | op
		b[1] = 127
		for i in 0 ..< 8 {
			b[2 + i] = byte(n >> uint(56 - 8 * i))
		}
		return b
	}
	for op in ([]Opcode{.Close, .Ping, .Pong}) {
		for size in ([]int{CONTROL_MAX, CONTROL_MAX + 1}) {
			w := make([dynamic]byte, context.temp_allocator)
			ws_put(&w, op, make([]byte, size, context.temp_allocator), true)
			_, _, _, _, result := ws_take(w[:], masked = true)
			testing.expectf(t, result == (.Message if size <= CONTROL_MAX else .Broken), "%v of %d: %v", op, size, result)
		}
		big := head(u8(op), 1 << 20)
		_, _, _, _, result := ws_take(big[:], masked = false)
		testing.expectf(t, result == .Broken, "%v of a mebibyte, by its head: %v", op, result)
	}
	for op in ([]byte{3, 7, 11, 15}) {
		b := [2]byte{0x80 | op, 0}
		_, _, _, _, result := ws_take(b[:], masked = false)
		testing.expectf(t, result == .Broken, "opcode %d: %v", op, result)
	}
	long := head(u8(Opcode.Binary), 200)
	_, _, _, _, result := ws_take(long[:], masked = false, most = 125)
	testing.expect_value(t, result, Ws_Result.Broken)
}

@(test)
tls_key_updates_are_answered_once :: proc(t: ^testing.T) {
	tls: Tls
	defer tls_destroy(&tls)
	crypto.rand_bytes(tls.client_app[:])
	crypto.rand_bytes(tls.server_app[:])
	tls_key(&tls.send, tls.client_app)
	tls_key(&tls.recv, tls.server_app)
	tls.state = .Open
	server, server_app := tls.recv, tls.server_app
	wire := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 1000 {
		tls_seal(&server, 22, {24, 0, 0, 1, 1}, &wire)
		server_app = tls_expand(server_app, "traffic upd", nil)
		tls_key(&server, server_app)
	}
	plain, w: [dynamic]byte
	defer delete(plain)
	defer delete(w)
	testing.expect(t, tls_input(&tls, wire[:], &plain, &w))
	testing.expectf(t, len(w) == 0, "%d bytes said before anything was written", len(w))
	tls_write(&tls, transmute([]byte)string("x"), &w)
	update := 5 + 5 + 1 + 16
	testing.expectf(t, len(w) == update + 5 + 1 + 1 + 16, "%d bytes for one update and one byte", len(w))
}

@(test)
tls_names_no_address :: proc(t: ^testing.T) {
	named, unnamed: Tls
	w, v: [dynamic]byte
	defer {
		tls_destroy(&named)
		tls_destroy(&unnamed)
		delete(w)
		delete(v)
	}
	tls_start(&named, "example.com", &w)
	tls_start(&unnamed, "", &v)
	testing.expect_value(t, len(w) - len(v), 9 + len("example.com"))
	for b in ([][dynamic]byte{w, v}) {
		testing.expect_value(t, int(b[3]) << 8 | int(b[4]), len(b) - 5)
		testing.expect_value(t, int(b[6]) << 16 | int(b[7]) << 8 | int(b[8]), len(b) - 9)
	}
}

@(test)
tls_writes_nothing_before_open :: proc(t: ^testing.T) {
	tls: Tls
	w: [dynamic]byte
	defer {
		tls_destroy(&tls)
		delete(w)
	}
	tls_start(&tls, "x", &w)
	hello := len(w)
	tls_write(&tls, transmute([]byte)string("ping"), &w)
	testing.expectf(t, len(w) == hello && tls.send.n == 0, "%d bytes written in state %v", len(w) - hello, tls.state)
}

@(test)
addresses_usable :: proc(t: ^testing.T) {
	v6: Address
	v6.ip = {0 = 0x20, 1 = 0x01, 15 = 1}
	v6.port = 9
	group := v6
	group.ip[0] = 0xff
	nobody: Address
	nobody.port = 9
	this_machine := Address{ip = {15 = 1}, port = 9}
	link, site, below := v6, v6, v6
	link.ip[0], link.ip[1] = 0xfe, 0x80
	site.ip[0], site.ip[1] = 0xfe, 0xc0
	below.ip[0], below.ip[1] = 0xfe, 0x7f
	compatible := Address{ip = {12 = 192, 13 = 168, 14 = 1, 15 = 2}, port = 9}
	for a, i in ([]Address{address_v4(192, 168, 1, 2, 9), address_v4(127, 0, 0, 1, 1), v6, this_machine, address_v4(169, 254, 3, 4, 9), below}) {
		testing.expectf(t, address_usable(a), "%d: %v refused", i, a)
	}
	for a, i in ([]Address{address_v4(192, 168, 1, 2, 0), address_v4(0, 0, 0, 0, 9), address_v4(255, 255, 255, 255, 9), address_v4(224, 0, 0, 1, 9), group, nobody, link, site, compatible}) {
		testing.expectf(t, !address_usable(a), "%d: %v taken", i, a)
	}
}

@(test)
ws_close_code_said_only_if_it_may_be :: proc(t: ^testing.T) {
	code :: proc(c: u16) -> [2]byte {return {byte(c >> 8), byte(c)}}
	for c in ([?]u16{1000, 1001, 1002, 1003, 1007, 1011, 1012, 1014, 3000, 3999, 4000, 4999}) {
		b := code(c)
		testing.expectf(t, len(ws_close_code(b[:])) == 2, "%d not given again", c)
	}
	for c in ([?]u16{0, 999, 1004, 1005, 1006, 1015, 1016, 2000, 2999, 5000, 65535}) {
		b := code(c)
		testing.expectf(t, ws_close_code(b[:]) == nil, "%d given again", c)
	}
	testing.expect(t, ws_close_code(nil) == nil)
	testing.expect(t, ws_close_code([]byte{3}) == nil, "a lone byte given again")
	with_reason := []byte{3, 232, 'b', 'y', 'e'}
	testing.expect_value(t, len(ws_close_code(with_reason)), 2)
}

@(test)
websocket_masked_as_it_must_be :: proc(t: ^testing.T) {
	for client in ([]bool{false, true}) {
		w := make([dynamic]byte, context.temp_allocator)
		ws_put(&w, .Binary, []byte{1, 2, 3}, client)
		_, _, _, _, as_must := ws_take(w[:], masked = client)
		testing.expectf(t, as_must == .Message, "from a %s: %v", "client" if client else "server", as_must)
		_, _, _, _, not := ws_take(w[:], masked = !client)
		testing.expectf(t, not == .Broken, "%s to a %s: %v", "masked" if client else "unmasked", "client" if client else "server", not)
		testing.expect_value(t, ws_fault(w[:], masked = !client), WS_PROTOCOL_ERROR)
	}
	long :: proc(first, second: byte, n: u64) -> [14]byte {
		b: [14]byte
		b[0], b[1] = first, second
		for i in 0 ..< 8 {
			b[2 + i] = byte(n >> uint(56 - 8 * i))
		}
		return b
	}
	too_big := long(0x82, 0x80 | 127, MAX_MESSAGE + 1)
	testing.expect_value(t, ws_fault(too_big[:], masked = true), WS_TOO_BIG)
	unmasked_big := long(0x82, 127, MAX_MESSAGE + 1)
	testing.expect_value(t, ws_fault(unmasked_big[:], masked = true), WS_PROTOCOL_ERROR)
	reserved_big := long(0xc2, 0x80 | 127, MAX_MESSAGE + 1)
	testing.expect_value(t, ws_fault(reserved_big[:], masked = true), WS_PROTOCOL_ERROR)
	top_bit := long(0x82, 0x80 | 127, 1 << 63)
	_, _, _, _, result := ws_take(top_bit[:], masked = true)
	testing.expect_value(t, result, Ws_Result.Broken)
	testing.expect_value(t, ws_fault(top_bit[:], masked = true), WS_PROTOCOL_ERROR)
}

@(test)
tls_nothing_after_the_keys_change_in_their_record :: proc(t: ^testing.T) {
	tls: Tls
	defer tls_destroy(&tls)
	w := make([dynamic]byte, context.temp_allocator)
	tls_start(&tls, "", &w)
	theirs: zsp.Key32
	crypto.rand_bytes(theirs[:])
	public := zsp.x25519_public(theirs)
	hello := make([dynamic]byte, context.temp_allocator)
	append(&hello, 2, 0, 0, 0, 3, 3)
	random: [32]byte
	append(&hello, ..random[:])
	append(&hello, 32)
	append(&hello, ..random[:])
	append(&hello, 0x13, 0x03, 0)
	append(&hello, 0, 46, 0, 43, 0, 2, 3, 4, 0, 51, 0, 36, 0, 29, 0, 32)
	append(&hello, ..public[:])
	put_u24(hello[1:], len(hello) - 4)
	record := make([dynamic]byte, context.temp_allocator)
	append(&record, 22, 3, 3, 0, 0)
	append(&record, ..hello[:])
	append(&record, 8, 0, 0, 2, 0, 0)
	put_u16(record[3:], len(record) - 5)
	plain := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, !tls_input(&tls, record[:], &plain, &w), "a message that came in the clear, in the ServerHello's record, was taken")

	alone: Tls
	defer tls_destroy(&alone)
	tls_start(&alone, "", &w)
	clear(&record)
	append(&record, 22, 3, 3, 0, 0)
	append(&record, ..hello[:])
	put_u16(record[3:], len(record) - 5)
	testing.expect(t, tls_input(&alone, record[:], &plain, &w) && alone.state == .Flight)
}

@(private = "file")
Fake_Server :: struct {
	client: Tls,
	w:      [dynamic]byte,
	plain:  [dynamic]byte,
	send:   Tls_Key,
	sent:   sha2.Context_256,
}

@(private = "file")
EE := []byte{8, 0, 0, 2, 0, 0}
@(private = "file")
CR := []byte{13, 0, 0, 3, 0, 0, 0}
@(private = "file")
CERT := []byte{11, 0, 0, 4, 0, 0, 0, 0}
@(private = "file")
CV := []byte{15, 0, 0, 4, 8, 7, 0, 0}

@(private = "file")
fake_start :: proc(f: ^Fake_Server) -> bool {
	f.w = make([dynamic]byte, context.temp_allocator)
	f.plain = make([dynamic]byte, context.temp_allocator)
	tls_start(&f.client, "", &f.w)
	theirs: zsp.Key32
	crypto.rand_bytes(theirs[:])
	public := zsp.x25519_public(theirs)
	hello := make([dynamic]byte, context.temp_allocator)
	append(&hello, 2, 0, 0, 0, 3, 3)
	random: [32]byte
	append(&hello, ..random[:])
	append(&hello, 32)
	append(&hello, ..random[:])
	append(&hello, 0x13, 0x03, 0)
	append(&hello, 0, 46, 0, 43, 0, 2, 3, 4, 0, 51, 0, 36, 0, 29, 0, 32)
	append(&hello, ..public[:])
	put_u24(hello[1:], len(hello) - 4)
	record := make([dynamic]byte, context.temp_allocator)
	append(&record, 22, 3, 3, 0, 0)
	append(&record, ..hello[:])
	put_u16(record[3:], len(record) - 5)
	ok := tls_input(&f.client, record[:], &f.plain, &f.w) && f.client.state == .Flight
	tls_key(&f.send, f.client.server_hs)
	f.sent = f.client.transcript
	clear(&f.w)
	return ok
}

@(private = "file")
fake_finished :: proc(f: ^Fake_Server) -> []byte {
	ctx := f.sent
	hash: zsp.Key32
	sha2.final(&ctx, hash[:])
	key := tls_expand(f.client.server_hs, "finished", nil)
	mac := zsp.hmac256(key[:], hash[:])
	m := make([dynamic]byte, context.temp_allocator)
	append(&m, 20, 0, 0, 32)
	append(&m, ..mac[:])
	return m[:]
}

@(private = "file")
fake_seal :: proc(f: ^Fake_Server, messages: ..[]byte) -> []byte {
	body := make([dynamic]byte, context.temp_allocator)
	for m in messages {
		append(&body, ..m)
		sha2.update(&f.sent, m)
	}
	out := make([dynamic]byte, context.temp_allocator)
	tls_seal(&f.send, 22, body[:], &out)
	return out[:]
}

@(private = "file")
fake_say :: proc(f: ^Fake_Server, messages: ..[]byte) -> bool {
	return tls_input(&f.client, fake_seal(f, ..messages), &f.plain, &f.w)
}

@(private = "file")
fake_opened :: proc(t: ^testing.T, f: ^Fake_Server, asked: bool) {
	asked := asked
	testing.expect_value(t, f.client.state, Tls_State.Open)
	w := f.w[:]
	testing.expect(t, len(w) >= 6 && w[0] == 20 && w[5] == 1)
	w = w[6:]
	client: Tls_Key
	tls_key(&client, f.client.client_hs)
	transcript := f.sent
	for len(w) >= 5 {
		n := int(w[3]) << 8 | int(w[4])
		body, ok := tls_open(&client, w[5:][:n], w[:5])
		testing.expect(t, ok && len(body) > 0 && body[len(body) - 1] == 22)
		m := body[:len(body) - 1]
		if asked {
			testing.expectf(t, string(m) == string(CERT), "the client's certificate was %v", m)
			sha2.update(&transcript, m)
			asked = false
		} else {
			ctx := transcript
			hash: zsp.Key32
			sha2.final(&ctx, hash[:])
			key := tls_expand(f.client.client_hs, "finished", nil)
			mac := zsp.hmac256(key[:], hash[:])
			testing.expect(t, len(m) == 36 && m[0] == 20 && string(m[4:]) == string(mac[:]), "the client's Finished is not over what was said")
		}
		w = w[5 + n:]
	}
	testing.expect(t, !asked && len(w) == 0, "the client's flight is not a certificate, if asked, then its Finished")
}

@(test)
tls_flight_in_order_coalesced_or_split :: proc(t: ^testing.T) {
	for asked in ([]bool{false, true}) {
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f))
			body := make([dynamic]byte, context.temp_allocator)
			for m in ([][]byte{EE, CR, CERT, CV}) {
				if asked || m[0] != 13 {
					append(&body, ..m)
					sha2.update(&f.sent, m)
				}
			}
			finished := fake_finished(&f)
			append(&body, ..finished)
			sha2.update(&f.sent, finished)
			wire := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 22, body[:], &wire)
			testing.expect(t, tls_input(&f.client, wire[:], &f.plain, &f.w))
			fake_opened(t, &f, asked)
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f))
			testing.expect(t, fake_say(&f, EE))
			if asked {
				testing.expect(t, fake_say(&f, CR))
			}
			testing.expect(t, fake_say(&f, CERT[:3]))
			testing.expect(t, fake_say(&f, CERT[3:], CV[:5]))
			testing.expect(t, fake_say(&f, CV[5:]))
			testing.expect(t, fake_say(&f, fake_finished(&f)))
			fake_opened(t, &f, asked)
		}
	}
}

@(test)
tls_flight_out_of_order_refused :: proc(t: ^testing.T) {
	SH :: []byte{2, 0, 0, 0}
	NST :: []byte{4, 0, 0, 0}
	ODD :: []byte{99, 0, 0, 0}
	ASKED_IN_CONTEXT :: []byte{13, 0, 0, 5, 2, 1, 2, 0, 0}
	cases := [][][]byte {
		{CR},
		{CERT},
		{CV},
		{EE, EE},
		{EE, CR, CR},
		{EE, CERT, CR},
		{EE, CERT, CV, CR},
		{EE, CERT, CERT},
		{EE, CERT, CV, CV},
		{EE, ASKED_IN_CONTEXT},
		{EE, SH},
		{SH},
		{EE, NST},
		{EE, CERT, ODD},
		{EE, CV},
	}
	for c, i in cases {
		f: Fake_Server
		defer tls_destroy(&f.client)
		testing.expect(t, fake_start(&f))
		testing.expectf(t, !fake_say(&f, ..c), "%d: %v taken", i, c)
	}
	for finished_after, i in ([][][]byte{{}, {EE}, {EE, CERT}, {EE, CR, CERT}}) {
		f: Fake_Server
		defer tls_destroy(&f.client)
		testing.expect(t, fake_start(&f))
		for m in finished_after {
			testing.expect(t, fake_say(&f, m))
		}
		testing.expectf(t, !fake_say(&f, fake_finished(&f)), "%d: a Finished early taken", i)
	}
}

@(private = "file")
fake_open :: proc(t: ^testing.T, f: ^Fake_Server) {
	testing.expect(t, fake_start(f) && fake_say(f, EE, CERT, CV) && fake_say(f, fake_finished(f)))
	tls_key(&f.send, f.client.server_app)
}

@(test)
tls_after_the_handshake_only_tickets_and_sound_key_updates :: proc(t: ^testing.T) {
	for update, i in ([][][]byte{{{24, 0, 0, 1, 0}}, {{24, 0, 0, 1, 1}}, {{4, 0, 0, 0}, {24, 0, 0, 1, 0}}, {{4, 0, 0, 0}}}) {
		f: Fake_Server
		defer tls_destroy(&f.client)
		fake_open(t, &f)
		testing.expectf(t, fake_say(&f, ..update), "%d: %v refused", i, update)
		testing.expect_value(t, f.client.update_due, i == 1)
	}
	for wrong, i in ([][][]byte {
		{{24, 0, 0, 1, 2}},
		{{24, 0, 0, 2, 0, 0}},
		{{24, 0, 0, 0}},
		{{24, 0, 0, 1, 0}, {4, 0, 0, 0}},
		{{24, 0, 0, 1, 0}, {24, 0, 0, 1, 0}},
		{{13, 0, 0, 3, 0, 0, 0}},
		{{99, 0, 0, 0}},
	}) {
		f: Fake_Server
		defer tls_destroy(&f.client)
		fake_open(t, &f)
		testing.expectf(t, !fake_say(&f, ..wrong), "%d: %v taken", i, wrong)
	}
}

@(test)
tls_nothing_after_the_finished_in_its_record :: proc(t: ^testing.T) {
	f: Fake_Server
	defer tls_destroy(&f.client)
	testing.expect(t, fake_start(&f))
	testing.expect(t, fake_say(&f, EE, CERT, CV))
	finished := fake_finished(&f)
	testing.expect(t, !fake_say(&f, finished, {4, 0, 0, 0}))
}
