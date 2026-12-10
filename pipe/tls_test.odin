#+build !js
package pipe

import "base:runtime"
import "core:crypto"
import "core:crypto/aes"
import "core:crypto/ecdh"
import "core:crypto/sha2"
import "core:strings"
import "core:testing"
import "../zsp"

@(private = "file")
Fake_Server :: struct {
	client:    Tls,
	w:         [dynamic]byte,
	plain:     [dynamic]byte,
	send:      Tls_Key,
	sent:      sha2.Context_256,
	suite:     Tls_Suite,
	group:     Tls_Group,
	client_hs: zsp.Key32,
	server_hs: zsp.Key32,
	master:    zsp.Key32,
	hellos:    [dynamic][]byte,
	versions:  [dynamic]u16,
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
VERSION := []byte{0, 43, 0, 2, 3, 4}
@(private = "file")
SUITES := []Tls_Suite{.Aes_128_Gcm, .Chacha20_Poly1305}
@(private = "file")
GROUPS := []Tls_Group{.X25519, .P256}

@(private = "file")
fake_server_hello :: proc(session: []byte, suite: Tls_Suite, retry: bool, extensions: ..[]byte) -> []byte {
	m := make([dynamic]byte, context.temp_allocator)
	append(&m, 2, 0, 0, 0, 3, 3)
	random: [32]byte
	if retry {
		random = TLS_RETRY
	} else {
		crypto.rand_bytes(random[:])
	}
	append(&m, ..random[:])
	append(&m, byte(len(session)))
	append(&m, ..session)
	append(&m, byte(u16(suite) >> 8), byte(suite), 0, 0, 0)
	at := len(m)
	for e in extensions {
		append(&m, ..e)
	}
	put_u16(m[at - 2:], len(m) - at)
	put_u24(m[1:], len(m) - 4)
	return m[:]
}

@(private = "file")
fake_share :: proc(group: Tls_Group, public: []byte) -> []byte {
	e := make([dynamic]byte, context.temp_allocator)
	append(&e, 0, 51, 0, 0, byte(u16(group) >> 8), byte(group), 0, 0)
	append(&e, ..public)
	put_u16(e[2:], len(e) - 4)
	put_u16(e[6:], len(public))
	return e[:]
}

@(private = "file")
fake_asks :: proc(group: Tls_Group) -> []byte {
	e := make([]byte, 6, context.temp_allocator)
	copy(e, []byte{0, 51, 0, 2, byte(u16(group) >> 8), byte(group)})
	return e
}

@(private = "file")
fake_cookie :: proc(cookie: []byte) -> []byte {
	e := make([dynamic]byte, context.temp_allocator)
	append(&e, 0, 44, 0, 0, 0, 0)
	append(&e, ..cookie)
	put_u16(e[2:], len(cookie) + 2)
	put_u16(e[4:], len(cookie))
	return e[:]
}

@(private = "file")
fake_plain :: proc(type: byte, m: []byte) -> []byte {
	r := make([dynamic]byte, context.temp_allocator)
	append(&r, type, 3, 3, 0, 0)
	append(&r, ..m)
	put_u16(r[3:], len(m))
	return r[:]
}

@(private = "file")
fake_heard :: proc(f: ^Fake_Server) -> []byte {
	m := make([dynamic]byte, context.temp_allocator)
	w := f.w[:]
	if f.versions == nil {
		f.versions = make([dynamic]u16, context.temp_allocator)
	}
	for len(w) >= 5 && w[0] == 22 {
		append(&f.versions, u16(w[1]) << 8 | u16(w[2]))
		n := int(w[3]) << 8 | int(w[4])
		append(&m, ..w[5:][:n])
		w = w[5 + n:]
	}
	clear(&f.w)
	append(&f.hellos, m[:])
	return m[:]
}

@(private = "file")
Fake_Hello :: struct {
	random:     []byte,
	session:    []byte,
	suites:     []byte,
	extensions: [dynamic]u16,
	groups:     []byte,
	shares:     [dynamic]Tls_Group,
	share:      []byte,
	cookie:     []byte,
}

@(private = "file")
fake_parse :: proc(m: []byte) -> (h: Fake_Hello, ok: bool) {
	h.extensions = make([dynamic]u16, context.temp_allocator)
	h.shares = make([dynamic]Tls_Group, context.temp_allocator)
	r := zsp.Reader{buf = m, pos = 6}
	h.random = zsp.read_take(&r, 32)
	h.session = zsp.read_take(&r, int(zsp.read_u8(&r)))
	h.suites = zsp.read_take(&r, tls_u16(&r))
	_ = zsp.read_take(&r, int(zsp.read_u8(&r)))
	ext := zsp.Reader{buf = zsp.read_take(&r, tls_u16(&r))}
	for !ext.bad && ext.pos < len(ext.buf) {
		type := u16(tls_u16(&ext))
		body := zsp.Reader{buf = zsp.read_take(&ext, tls_u16(&ext))}
		append(&h.extensions, type)
		switch type {
		case 10:
			h.groups = zsp.read_take(&body, tls_u16(&body))
		case 44:
			h.cookie = zsp.read_take(&body, tls_u16(&body))
		case 51:
			list := zsp.Reader{buf = zsp.read_take(&body, tls_u16(&body))}
			for !list.bad && list.pos < len(list.buf) {
				append(&h.shares, Tls_Group(tls_u16(&list)))
				h.share = zsp.read_take(&list, tls_u16(&list))
			}
			if list.bad {
				return
			}
		case:
			body.pos = len(body.buf)
		}
		if body.bad || body.pos != len(body.buf) {
			return
		}
	}
	ok = !r.bad && !ext.bad && r.pos == len(m) && m[0] == 1 && tls_u24(m[1:]) == len(m) - 4
	return
}

@(private = "file")
tls_u24 :: proc(b: []byte) -> int {
	return int(b[0]) << 16 | int(b[1]) << 8 | int(b[2])
}

@(private = "file")
fake_hash :: proc(ctx: sha2.Context_256) -> (out: zsp.Key32) {
	ctx := ctx
	sha2.final(&ctx, out[:])
	return
}

@(private = "file")
fake_say_hello :: proc(f: ^Fake_Server, hello: []byte) -> bool {
	h := fake_parse(hello) or_return
	if len(h.shares) != 1 || h.shares[0] != f.group {
		return false
	}
	key: ecdh.Private_Key
	defer ecdh.private_key_clear(&key)
	theirs: ecdh.Public_Key
	defer ecdh.public_key_clear(&theirs)
	ecdh.private_key_generate(&key, tls_curve(f.group)) or_return
	ecdh.public_key_set_bytes(&theirs, tls_curve(f.group), h.share) or_return
	shared: zsp.Key32
	ecdh.ecdh(&key, &theirs, shared[:ecdh.SHARED_SECRET_SIZES[tls_curve(f.group)]]) or_return
	public: [65]byte
	size := ecdh.PUBLIC_KEY_SIZES[tls_curve(f.group)]
	ecdh.private_key_public_bytes(&key, public[:size])
	sh := fake_server_hello(h.session, f.suite, false, VERSION, fake_share(f.group, public[:size]))
	sha2.update(&f.sent, sh)
	hash := fake_hash(f.sent)
	zero: zsp.Key32
	empty := zsp.sha256()
	early := zsp.hmac256(zero[:], zero[:])
	salt := tls_expand(early, "derived", empty[:])
	hs := zsp.hmac256(salt[:], shared[:])
	f.client_hs = tls_expand(hs, "c hs traffic", hash[:])
	f.server_hs = tls_expand(hs, "s hs traffic", hash[:])
	salt = tls_expand(hs, "derived", empty[:])
	f.master = zsp.hmac256(salt[:], zero[:])
	ok := tls_input(&f.client, fake_plain(22, sh), &f.plain, &f.w) && f.client.state == .Flight
	tls_key(&f.send, f.server_hs, f.suite)
	return ok
}

@(private = "file")
fake_start :: proc(f: ^Fake_Server, suite := Tls_Suite.Chacha20_Poly1305, group := Tls_Group.X25519, cookie: []byte = nil) -> bool {
	f.w = make([dynamic]byte, context.temp_allocator)
	f.plain = make([dynamic]byte, context.temp_allocator)
	f.hellos = make([dynamic][]byte, context.temp_allocator)
	f.suite, f.group = suite, group
	tls_start(&f.client, "", &f.w)
	sha2.init_256(&f.sent)
	hello := fake_heard(f)
	if group != .X25519 || cookie != nil {
		sha2.update(&f.sent, hello)
		first := fake_hash(f.sent)
		sha2.init_256(&f.sent)
		sha2.update(&f.sent, {254, 0, 0, 32})
		sha2.update(&f.sent, first[:])
		extensions := make([dynamic][]byte, context.temp_allocator)
		append(&extensions, VERSION)
		if group != .X25519 {
			append(&extensions, fake_asks(group))
		}
		if cookie != nil {
			append(&extensions, fake_cookie(cookie))
		}
		h, _ := fake_parse(hello)
		hrr := fake_server_hello(h.session, suite, true, ..extensions[:])
		sha2.update(&f.sent, hrr)
		tls_input(&f.client, fake_plain(22, hrr), &f.plain, &f.w) or_return
		hello = fake_heard(f)
	}
	sha2.update(&f.sent, hello)
	return fake_say_hello(f, hello)
}

@(private = "file")
fake_finished :: proc(f: ^Fake_Server) -> []byte {
	hash := fake_hash(f.sent)
	key := tls_expand(f.server_hs, "finished", nil)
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
fake_unseal :: proc(suite: Tls_Suite, secret: zsp.Key32, n: u64, record: []byte) -> (plain: []byte, ok: bool) {
	if len(record) < 5 + 16 || record[0] != 23 {
		return
	}
	sealed := make([]byte, len(record) - 5 - 16, context.temp_allocator)
	tag := record[len(record) - 16:]
	iv := tls_expand_to(secret, "iv", nil, 12)
	for i in 0 ..< 8 {
		iv[4 + i] ~= byte(n >> uint(56 - 8 * i))
	}
	switch suite {
	case .Aes_128_Gcm:
		key := tls_expand_to(secret, "key", nil, 16)
		ctx: aes.Context_GCM
		aes.init_gcm(&ctx, key[:16])
		defer aes.reset_gcm(&ctx)
		ok = aes.open_gcm(&ctx, sealed, iv[:12], record[:5], record[5:][:len(sealed)], tag)
	case .Chacha20_Poly1305:
		key := tls_expand(secret, "key", nil)
		ok = zsp.chacha_open(key[:], iv[:12], sealed, record[:5], record[5:][:len(sealed)], tag)
	case .None:
	}
	return sealed, ok
}

@(private = "file")
fake_records :: proc(w: []byte) -> [][]byte {
	out := make([dynamic][]byte, context.temp_allocator)
	w := w
	for len(w) >= 5 {
		n := int(w[3]) << 8 | int(w[4])
		if len(w) < 5 + n {
			break
		}
		append(&out, w[:5 + n])
		w = w[5 + n:]
	}
	return out[:]
}

@(private = "file")
fake_opened :: proc(t: ^testing.T, f: ^Fake_Server, asked: bool) -> (client_app: zsp.Key32, server_app: zsp.Key32) {
	asked := asked
	testing.expect_value(t, f.client.state, Tls_State.Open)
	w := f.w[:]
	testing.expect(t, len(w) >= 6 && w[0] == 20 && w[5] == 1)
	w = w[6:]
	server_hash := fake_hash(f.sent)
	transcript := f.sent
	n: u64
	for record in fake_records(w) {
		body, ok := fake_unseal(f.suite, f.client_hs, n, record)
		n += 1
		testing.expect(t, ok && len(body) > 0 && body[len(body) - 1] == 22, "a record of the client's flight is not sealed with the suite chosen")
		m := body[:len(body) - 1] if len(body) > 0 else body
		if asked {
			testing.expectf(t, string(m) == string(CERT), "the client's certificate was %v", m)
			sha2.update(&transcript, m)
			asked = false
		} else {
			hash := fake_hash(transcript)
			key := tls_expand(f.client_hs, "finished", nil)
			mac := zsp.hmac256(key[:], hash[:])
			testing.expect(t, len(m) == 36 && m[0] == 20 && string(m[4:]) == string(mac[:]), "the client's Finished is not over what was said")
		}
		w = w[len(record):]
	}
	testing.expect(t, !asked && len(w) == 0, "the client's flight is not a certificate, if asked, then its Finished")
	client_app = tls_expand(f.master, "c ap traffic", server_hash[:])
	server_app = tls_expand(f.master, "s ap traffic", server_hash[:])
	return
}

@(private = "file")
fake_open :: proc(t: ^testing.T, f: ^Fake_Server, suite := Tls_Suite.Chacha20_Poly1305, group := Tls_Group.X25519) -> (client_app: zsp.Key32) {
	testing.expect(t, fake_start(f, suite, group) && fake_say(f, EE, CERT, CV) && fake_say(f, fake_finished(f)))
	server_app: zsp.Key32
	client_app, server_app = fake_opened(t, f, false)
	tls_key(&f.send, server_app, suite)
	clear(&f.w)
	return
}

@(private = "file")
fake_alert :: proc(f: ^Fake_Server, secret: zsp.Key32 = {}, n: u64 = 0) -> (alert: Tls_Alert, sealed: bool) {
	records := fake_records(f.w[:])
	if len(records) != 1 {
		return
	}
	r := records[0]
	if r[0] == 21 {
		if len(r) == 7 && r[5] == 2 {
			return Tls_Alert(r[6]), false
		}
		return
	}
	body, ok := fake_unseal(f.client.suite, secret, n, r)
	if ok && len(body) == 3 && body[2] == 21 && body[0] == 2 {
		return Tls_Alert(body[1]), true
	}
	return
}

@(test)
tls_offers_both_suites_both_groups_and_no_tickets :: proc(t: ^testing.T) {
	f: Fake_Server
	defer tls_destroy(&f.client)
	f.w = make([dynamic]byte, context.temp_allocator)
	f.hellos = make([dynamic][]byte, context.temp_allocator)
	tls_start(&f.client, "relay.example", &f.w)
	testing.expectf(t, f.w[0] == 22 && f.w[1] == 3 && f.w[2] == 1, "the first hello's record is %v", f.w[:3])
	h, ok := fake_parse(fake_heard(&f))
	testing.expect(t, ok, "the ClientHello does not parse")
	testing.expectf(t, string(h.suites) == "\x13\x03\x13\x01", "suites offered: %v", h.suites)
	testing.expectf(t, string(h.groups) == "\x00\x1d\x00\x17", "groups offered: %v", h.groups)
	testing.expectf(t, len(h.shares) == 1 && h.shares[0] == .X25519 && len(h.share) == 32, "shares: %v", h.shares[:])
	for e in h.extensions {
		testing.expectf(t, e != 45 && e != 41 && e != 42, "extension %d offered", e)
	}
	testing.expect_value(t, len(h.session), 32)
}

@(test)
tls_each_suite_and_group_opens_and_carries :: proc(t: ^testing.T) {
	for suite in SUITES {
		for group in GROUPS {
			for asked in ([]bool{false, true}) {
				f: Fake_Server
				defer tls_destroy(&f.client)
				ok := fake_start(&f, suite, group)
				testing.expectf(t, ok, "%v %v: the ServerHello refused, alert %v", suite, group, f.client.alert)
				testing.expect_value(t, f.client.suite, suite)
				testing.expect_value(t, f.client.retried, group != .X25519)
				if asked {
					testing.expect(t, fake_say(&f, EE, CR, CERT, CV))
				} else {
					testing.expect(t, fake_say(&f, EE, CERT, CV))
				}
				testing.expect(t, fake_say(&f, fake_finished(&f)), "the server's Finished refused")
				client_app, server_app := fake_opened(t, &f, asked)
				clear(&f.w)
				tls_key(&f.send, server_app, suite)
				said := make([dynamic]byte, context.temp_allocator)
				tls_seal(&f.send, 23, transmute([]byte)string("GET / HTTP/1.1"), &said)
				testing.expect(t, tls_input(&f.client, said[:], &f.plain, &f.w))
				testing.expectf(t, string(f.plain[:]) == "GET / HTTP/1.1", "%v %v: heard %q", suite, group, string(f.plain[:]))
				tls_write(&f.client, transmute([]byte)string("pong"), &f.w)
				body, opened := fake_unseal(suite, client_app, 0, f.w[:])
				testing.expectf(t, opened && string(body) == "pong\x17", "%v %v: the client's data is not sealed with the suite chosen", suite, group)
			}
		}
	}
}

@(test)
tls_retry_rebuilds_the_hello_and_its_transcript :: proc(t: ^testing.T) {
	cookie := []byte{7, 7, 7, 1, 2, 3}
	for c in ([]struct {
			group:  Tls_Group,
			cookie: []byte,
		}{{.P256, nil}, {.P256, cookie}, {.X25519, cookie}}) {
		for suite in SUITES {
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expectf(t, fake_start(&f, suite, c.group, c.cookie), "%v %v cookie %v: refused, alert %v", suite, c.group, c.cookie, f.client.alert)
			testing.expect(t, fake_say(&f, EE, CERT, CV) && fake_say(&f, fake_finished(&f)), "the flight after a retry refused")
			fake_opened(t, &f, false)
			testing.expect_value(t, len(f.hellos), 2)
			testing.expectf(t, len(f.versions) == 2 && f.versions[0] == 0x0301 && f.versions[1] == 0x0303, "the hellos' records were versions %x", f.versions[:])
			first, _ := fake_parse(f.hellos[0])
			second, ok := fake_parse(f.hellos[1])
			testing.expect(t, ok, "the second hello does not parse")
			testing.expect(t, string(first.random) == string(second.random) && string(first.session) == string(second.session), "the second hello's random or session differ")
			testing.expect(t, string(second.cookie) == string(c.cookie), "the cookie not echoed")
			testing.expect(t, len(second.shares) == 1 && second.shares[0] == c.group)
			if c.group == .X25519 {
				testing.expect(t, string(first.share) == string(second.share), "a new share made for a retry that asked for no group")
			}
			want := len(first.extensions) + (1 if c.cookie != nil else 0)
			testing.expect_value(t, len(second.extensions), want)
		}
	}
}

@(test)
tls_retry_refused :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		suite:  Tls_Suite,
		exts:   [][]byte,
		second: bool,
		alert:  Tls_Alert,
	}
	cases := []Case {
		{"a second retry", .Aes_128_Gcm, {VERSION, fake_asks(.P256)}, true, .Unexpected_Message},
		{"a group not offered", .Aes_128_Gcm, {VERSION, fake_asks(Tls_Group(24))}, false, .Illegal_Parameter},
		{"the group already shared", .Aes_128_Gcm, {VERSION, fake_asks(.X25519)}, false, .Illegal_Parameter},
		{"nothing to change", .Aes_128_Gcm, {VERSION}, false, .Illegal_Parameter},
		{"no version", .Aes_128_Gcm, {fake_asks(.P256)}, false, .Protocol_Version},
		{"a suite not offered", Tls_Suite(0x1302), {VERSION, fake_asks(.P256)}, false, .Illegal_Parameter},
		{"an extension not offered", .Aes_128_Gcm, {VERSION, fake_asks(.P256), {0, 45, 0, 2, 1, 1}}, false, .Unsupported_Extension},
		{"a key share twice", .Aes_128_Gcm, {VERSION, fake_asks(.P256), fake_asks(.P256)}, false, .Illegal_Parameter},
		{"an empty cookie", .Aes_128_Gcm, {VERSION, {0, 44, 0, 2, 0, 0}}, false, .Decode_Error},
	}
	for c in cases {
		f: Fake_Server
		defer tls_destroy(&f.client)
		f.w = make([dynamic]byte, context.temp_allocator)
		f.plain = make([dynamic]byte, context.temp_allocator)
		f.hellos = make([dynamic][]byte, context.temp_allocator)
		tls_start(&f.client, "", &f.w)
		h, _ := fake_parse(fake_heard(&f))
		hrr := fake_server_hello(h.session, c.suite, true, ..c.exts)
		if c.second {
			testing.expect(t, tls_input(&f.client, fake_plain(22, hrr), &f.plain, &f.w))
			_ = fake_heard(&f)
		}
		testing.expectf(t, !tls_input(&f.client, fake_plain(22, hrr), &f.plain, &f.w), "%s: taken", c.name)
		alert, sealed := fake_alert(&f)
		testing.expectf(t, alert == c.alert && !sealed, "%s: alert %v, sealed %v, not %v in the clear", c.name, alert, sealed, c.alert)
		testing.expect_value(t, f.client.state, Tls_State.Refused)
	}
	for suite in ([]Tls_Suite{.Aes_128_Gcm, .Chacha20_Poly1305}) {
		f: Fake_Server
		defer tls_destroy(&f.client)
		f.w = make([dynamic]byte, context.temp_allocator)
		f.plain = make([dynamic]byte, context.temp_allocator)
		f.hellos = make([dynamic][]byte, context.temp_allocator)
		tls_start(&f.client, "", &f.w)
		h, _ := fake_parse(fake_heard(&f))
		hrr := fake_server_hello(h.session, .Aes_128_Gcm, true, VERSION, fake_asks(.P256))
		testing.expect(t, tls_input(&f.client, fake_plain(22, hrr), &f.plain, &f.w))
		second, _ := fake_parse(fake_heard(&f))
		key: ecdh.Private_Key
		defer ecdh.private_key_clear(&key)
		group := Tls_Group.P256 if suite == .Chacha20_Poly1305 else .X25519
		testing.expect(t, ecdh.private_key_generate(&key, tls_curve(group)))
		public: [65]byte
		size := ecdh.PUBLIC_KEY_SIZES[tls_curve(group)]
		ecdh.private_key_public_bytes(&key, public[:size])
		sh := fake_server_hello(second.session, suite, false, VERSION, fake_share(group, public[:size]))
		testing.expect(t, !tls_input(&f.client, fake_plain(22, sh), &f.plain, &f.w), "a ServerHello unlike its retry taken")
		alert, sealed := fake_alert(&f)
		testing.expectf(t, alert == .Illegal_Parameter && !sealed, "%v %v: alert %v", suite, group, alert)
	}
}

@(test)
tls_server_hello_refusals_say_why_in_the_clear :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	defer ecdh.private_key_clear(&key)
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))
	public: [32]byte
	ecdh.private_key_public_bytes(&key, public[:])
	share := fake_share(.X25519, public[:])
	off_curve := make([]byte, 65, context.temp_allocator)
	off_curve[0], off_curve[64] = 4, 1
	Case :: struct {
		name:    string,
		session: bool,
		suite:   Tls_Suite,
		exts:    [][]byte,
		alert:   Tls_Alert,
	}
	cases := []Case {
		{"no supported_versions", true, .Aes_128_Gcm, {share}, .Protocol_Version},
		{"an extension cut short", true, .Aes_128_Gcm, {VERSION, share[:len(share) - 1]}, .Decode_Error},
		{"the session not echoed", false, .Aes_128_Gcm, {VERSION, share}, .Illegal_Parameter},
		{"a suite not offered", true, Tls_Suite(0x1302), {VERSION, share}, .Illegal_Parameter},
		{"no key share", true, .Aes_128_Gcm, {VERSION}, .Missing_Extension},
		{"a share for a group not shared", true, .Aes_128_Gcm, {VERSION, fake_share(.P256, off_curve)}, .Illegal_Parameter},
		{"a ticket mode not offered", true, .Aes_128_Gcm, {VERSION, share, {0, 45, 0, 2, 1, 1}}, .Unsupported_Extension},
		{"a cookie outside a retry", true, .Aes_128_Gcm, {VERSION, share, fake_cookie({1})}, .Unsupported_Extension},
		{"a zero share", true, .Aes_128_Gcm, {VERSION, fake_share(.X25519, make([]byte, 32, context.temp_allocator))}, .Illegal_Parameter},
		{"a short share", true, .Aes_128_Gcm, {VERSION, fake_share(.X25519, public[:31])}, .Illegal_Parameter},
	}
	for c in cases {
		f: Fake_Server
		defer tls_destroy(&f.client)
		f.w = make([dynamic]byte, context.temp_allocator)
		f.plain = make([dynamic]byte, context.temp_allocator)
		f.hellos = make([dynamic][]byte, context.temp_allocator)
		tls_start(&f.client, "", &f.w)
		h, _ := fake_parse(fake_heard(&f))
		session := h.session if c.session else make([]byte, 32, context.temp_allocator)
		sh := fake_server_hello(session, c.suite, false, ..c.exts)
		testing.expectf(t, !tls_input(&f.client, fake_plain(22, sh), &f.plain, &f.w), "%s: taken", c.name)
		alert, sealed := fake_alert(&f)
		testing.expectf(t, alert == c.alert && !sealed, "%s: alert %v, sealed %v, not %v in the clear", c.name, alert, sealed, c.alert)
	}

	f: Fake_Server
	defer tls_destroy(&f.client)
	f.w = make([dynamic]byte, context.temp_allocator)
	f.plain = make([dynamic]byte, context.temp_allocator)
	tls_start(&f.client, "", &f.w)
	clear(&f.w)
	testing.expect(t, !tls_input(&f.client, fake_plain(23, {1, 2, 3}), &f.plain, &f.w))
	alert, _ := fake_alert(&f)
	testing.expect_value(t, alert, Tls_Alert.Unexpected_Message)

	empty: Tls
	defer tls_destroy(&empty)
	clear(&f.w)
	tls_start(&empty, "", &f.w)
	clear(&f.w)
	testing.expect(t, !tls_input(&empty, fake_plain(22, {2, 0, 0, 0}), &f.plain, &f.w))
	testing.expectf(t, string(f.w[:]) == "\x15\x03\x03\x00\x02\x02\x32", "a ServerHello with nothing in it answered with %v", f.w[:])
}

@(test)
tls_refusals_after_the_hello_are_sealed_under_the_keys_in_use :: proc(t: ^testing.T) {
	for suite in SUITES {
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f, suite))
			wire := fake_seal(&f, EE)
			wire[len(wire) - 1] ~= 1
			testing.expect(t, !tls_input(&f.client, wire, &f.plain, &f.w))
			alert, sealed := fake_alert(&f, f.client_hs)
			testing.expectf(t, alert == .Bad_Record_Mac && sealed, "%v: alert %v sealed %v under the handshake keys", suite, alert, sealed)
			n := len(f.w)
			testing.expect(t, !tls_input(&f.client, fake_seal(&f, CERT), &f.plain, &f.w), "input taken after a refusal")
			testing.expect(t, len(f.w) == n, "said more after a refusal")
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f, suite))
			testing.expect(t, !fake_say(&f, CERT, EE))
			alert, sealed := fake_alert(&f, f.client_hs)
			testing.expectf(t, alert == .Unexpected_Message && sealed, "%v: alert %v", suite, alert)
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f, suite))
			testing.expect(t, fake_say(&f, EE, CERT, CV))
			finished := fake_finished(&f)
			finished[10] ~= 1
			testing.expect(t, !fake_say(&f, finished))
			alert, sealed := fake_alert(&f, f.client_hs)
			testing.expectf(t, alert == .Decrypt_Error && sealed, "%v: alert %v", suite, alert)
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f, suite))
			testing.expect(t, !fake_say(&f, {8, 0, 0, 3, 0, 0, 0}))
			alert, sealed := fake_alert(&f, f.client_hs)
			testing.expectf(t, alert == .Decode_Error && sealed, "%v: alert %v", suite, alert)
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			client_app := fake_open(t, &f, suite)
			testing.expect(t, !fake_say(&f, {24, 0, 0, 1, 2}))
			alert, sealed := fake_alert(&f, client_app)
			testing.expectf(t, alert == .Illegal_Parameter && sealed, "%v: alert %v sealed %v under the application keys", suite, alert, sealed)
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			fake_open(t, &f, suite)
			testing.expect(t, !tls_input(&f.client, fake_plain(22, EE), &f.plain, &f.w))
			testing.expect_value(t, f.client.alert, Tls_Alert.Unexpected_Message)
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			client_app := fake_open(t, &f, suite)
			said := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 21, {2, 40}, &said)
			testing.expect(t, !tls_input(&f.client, said[:], &f.plain, &f.w), "a fatal alert taken")
			testing.expect(t, len(f.w) == 0, "an alert answered with one")
			_ = client_app
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			client_app := fake_open(t, &f, suite)
			said := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 21, {1, 0}, &said)
			testing.expect(t, tls_input(&f.client, said[:], &f.plain, &f.w) && f.client.state == .Closed)
			body, ok := fake_unseal(suite, client_app, 0, f.w[:])
			testing.expect(t, ok && string(body) == "\x01\x00\x15", "a close_notify not answered with one")
		}
	}
}

@(test)
tls_change_cipher_spec_only_as_one_byte_before_open :: proc(t: ^testing.T) {
	f: Fake_Server
	defer tls_destroy(&f.client)
	testing.expect(t, fake_start(&f))
	testing.expect(t, tls_input(&f.client, {20, 3, 3, 0, 1, 1}, &f.plain, &f.w))
	testing.expect(t, !tls_input(&f.client, {20, 3, 3, 0, 1, 2}, &f.plain, &f.w))
	alert, _ := fake_alert(&f, f.client_hs)
	testing.expect_value(t, alert, Tls_Alert.Unexpected_Message)
}

@(test)
tls_key_updates_are_answered_once :: proc(t: ^testing.T) {
	for suite in SUITES {
		tls: Tls
		defer tls_destroy(&tls)
		tls.suite = suite
		crypto.rand_bytes(tls.client_app[:])
		crypto.rand_bytes(tls.server_app[:])
		tls_key(&tls.send, tls.client_app, suite)
		tls_key(&tls.recv, tls.server_app, suite)
		tls.state = .Open
		server: Tls_Key
		server_app := tls.server_app
		tls_key(&server, server_app, suite)
		wire := make([dynamic]byte, context.temp_allocator)
		for _ in 0 ..< 1000 {
			tls_seal(&server, 22, {24, 0, 0, 1, 1}, &wire)
			server_app = tls_expand(server_app, "traffic upd", nil)
			tls_key(&server, server_app, suite)
		}
		plain, w: [dynamic]byte
		defer delete(plain)
		defer delete(w)
		testing.expect(t, tls_input(&tls, wire[:], &plain, &w))
		testing.expectf(t, len(w) == 0, "%d bytes said before anything was written", len(w))
		client_app := tls.client_app
		tls_write(&tls, transmute([]byte)string("x"), &w)
		update := 5 + 5 + 1 + 16
		testing.expectf(t, len(w) == update + 5 + 1 + 1 + 16, "%d bytes for one update and one byte", len(w))
		records := fake_records(w[:])
		if len(records) == 2 {
			u, u_ok := fake_unseal(suite, client_app, 0, records[0])
			x, x_ok := fake_unseal(suite, tls_expand(client_app, "traffic upd", nil), 0, records[1])
			testing.expectf(t, u_ok && string(u) == "\x18\x00\x00\x01\x00\x16", "%v: the answer to the server's ask is %v, not update_not_requested", suite, u)
			testing.expectf(t, x_ok && string(x) == "x\x17", "%v: the byte after the answer not under the next key", suite)
		}
	}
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
tls_nothing_after_the_keys_change_in_their_record :: proc(t: ^testing.T) {
	for suite in SUITES {
		for group in GROUPS {
			f: Fake_Server
			defer tls_destroy(&f.client)
			f.w = make([dynamic]byte, context.temp_allocator)
			f.plain = make([dynamic]byte, context.temp_allocator)
			f.hellos = make([dynamic][]byte, context.temp_allocator)
			tls_start(&f.client, "", &f.w)
			h, _ := fake_parse(fake_heard(&f))
			if group == .P256 {
				hrr := fake_server_hello(h.session, suite, true, VERSION, fake_asks(.P256))
				testing.expect(t, tls_input(&f.client, fake_plain(22, hrr), &f.plain, &f.w))
				_ = fake_heard(&f)
			}
			key: ecdh.Private_Key
			defer ecdh.private_key_clear(&key)
			testing.expect(t, ecdh.private_key_generate(&key, tls_curve(group)))
			public: [65]byte
			size := ecdh.PUBLIC_KEY_SIZES[tls_curve(group)]
			ecdh.private_key_public_bytes(&key, public[:size])
			sh := fake_server_hello(h.session, suite, false, VERSION, fake_share(group, public[:size]))
			both := make([dynamic]byte, context.temp_allocator)
			append(&both, ..sh)
			append(&both, ..EE)
			testing.expect(t, !tls_input(&f.client, fake_plain(22, both[:]), &f.plain, &f.w), "a message that came in the clear, in the ServerHello's record, was taken")
			alert, sealed := fake_alert(&f)
			testing.expectf(t, alert == .Unexpected_Message && !sealed, "alert %v", alert)

			alone: Tls
			defer tls_destroy(&alone)
			clear(&f.w)
			tls_start(&alone, "", &f.w)
			a, _ := fake_parse(fake_heard(&f))
			if group == .P256 {
				hrr := fake_server_hello(a.session, suite, true, VERSION, fake_asks(.P256))
				testing.expect(t, tls_input(&alone, fake_plain(22, hrr), &f.plain, &f.w))
				_ = fake_heard(&f)
			}
			sh = fake_server_hello(a.session, suite, false, VERSION, fake_share(group, public[:size]))
			testing.expect(t, tls_input(&alone, fake_plain(22, sh), &f.plain, &f.w) && alone.state == .Flight)
		}
	}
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
		testing.expectf(t, f.client.alert != .None, "%d: refused with no alert", i)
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

@(private = "file")
fake_plain_split :: proc(type: byte, m: []byte) -> []byte {
	r := make([dynamic]byte, context.temp_allocator)
	for rest := m; len(rest) > 0; {
		n := min(len(rest), TLS_RECORD)
		append(&r, ..fake_plain(type, rest[:n]))
		rest = rest[n:]
	}
	return r[:]
}

@(private = "file")
fake_begun :: proc(f: ^Fake_Server) -> Fake_Hello {
	f.w = make([dynamic]byte, context.temp_allocator)
	f.plain = make([dynamic]byte, context.temp_allocator)
	f.hellos = make([dynamic][]byte, context.temp_allocator)
	tls_start(&f.client, "", &f.w)
	h, _ := fake_parse(fake_heard(f))
	return h
}

@(test)
tls_retry_cookie_as_long_as_fits_and_no_longer :: proc(t: ^testing.T) {
	for group in GROUPS {
		probe: Fake_Server
		defer tls_destroy(&probe.client)
		_ = fake_begun(&probe)
		before := len(probe.hellos[0]) - TLS_EXTENSIONS - (10 + 32)
		most := 0xffff - before - 6 - 10 - ecdh.PUBLIC_KEY_SIZES[tls_curve(group)]
		for size in ([]int{most, most + 1}) {
			f: Fake_Server
			defer tls_destroy(&f.client)
			h := fake_begun(&f)
			cookie := make([]byte, size, context.temp_allocator)
			for &b, i in cookie {
				b = byte(i)
			}
			extensions := make([dynamic][]byte, context.temp_allocator)
			append(&extensions, VERSION, fake_cookie(cookie))
			if group != .X25519 {
				append(&extensions, fake_asks(group))
			}
			hrr := fake_server_hello(h.session, .Aes_128_Gcm, true, ..extensions[:])
			took := tls_input(&f.client, fake_plain_split(22, hrr), &f.plain, &f.w)
			if size == most {
				testing.expectf(t, took, "%v: a cookie of %d bytes, which fits, refused with %v", group, size, f.client.alert)
				second, ok := fake_parse(fake_heard(&f))
				testing.expectf(t, ok && string(second.cookie) == string(cookie), "%v: the second hello, with a cookie of %d bytes, does not parse or lost its cookie", group, size)
				testing.expect(t, len(f.versions) > 2, "a second hello over 2^14 bytes not split into records")
			} else {
				testing.expectf(t, !took, "%v: a cookie of %d bytes, which cannot fit, taken", group, size)
				alert, sealed := fake_alert(&f)
				testing.expectf(t, alert == .Illegal_Parameter && !sealed, "%v: alert %v", group, alert)
			}
		}
	}
}

@(test)
tls_hellos_refuse_a_legacy_version_compression_or_group_zero :: proc(t: ^testing.T) {
	key: ecdh.Private_Key
	defer ecdh.private_key_clear(&key)
	testing.expect(t, ecdh.private_key_generate(&key, .X25519))
	public: [32]byte
	ecdh.private_key_public_bytes(&key, public[:])
	for retry in ([]bool{false, true}) {
		for c in ([]struct {
				name:  string,
				at:    int,
				value: byte,
			}{{"a legacy version of 0x0301", 5, 1}, {"a legacy version of 0x0200", 4, 2}, {"compression", 4 + 2 + 32 + 1 + 32 + 2, 1}}) {
			f: Fake_Server
			defer tls_destroy(&f.client)
			h := fake_begun(&f)
			m: []byte
			if retry {
				m = fake_server_hello(h.session, .Aes_128_Gcm, true, VERSION, fake_asks(.P256))
			} else {
				m = fake_server_hello(h.session, .Aes_128_Gcm, false, VERSION, fake_share(.X25519, public[:]))
			}
			m[c.at] = c.value
			testing.expectf(t, !tls_input(&f.client, fake_plain(22, m), &f.plain, &f.w), "retry %v, %s: taken", retry, c.name)
			alert, _ := fake_alert(&f)
			testing.expectf(t, alert == .Illegal_Parameter, "retry %v, %s: alert %v", retry, c.name, alert)
		}
	}
	for exts, i in ([][][]byte{{VERSION, fake_asks(.None), fake_cookie({1, 2})}, {VERSION, fake_asks(.None)}}) {
		f: Fake_Server
		defer tls_destroy(&f.client)
		h := fake_begun(&f)
		hrr := fake_server_hello(h.session, .Aes_128_Gcm, true, ..exts)
		testing.expectf(t, !tls_input(&f.client, fake_plain(22, hrr), &f.plain, &f.w), "%d: a retry asking for group 0 taken", i)
		alert, _ := fake_alert(&f)
		testing.expectf(t, alert == .Illegal_Parameter, "%d: alert %v", i, alert)
	}
}

@(test)
tls_records_refuse_an_empty_handshake_or_an_inner_plaintext_too_long :: proc(t: ^testing.T) {
	for suite in SUITES {
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			_ = fake_begun(&f)
			testing.expect(t, !tls_input(&f.client, fake_plain(22, {}), &f.plain, &f.w), "an empty handshake record taken in the clear")
			alert, _ := fake_alert(&f)
			testing.expect_value(t, alert, Tls_Alert.Unexpected_Message)
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f, suite))
			said := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 22, {}, &said)
			testing.expect(t, !tls_input(&f.client, said[:], &f.plain, &f.w), "an empty handshake record taken sealed")
			alert, sealed := fake_alert(&f, f.client_hs)
			testing.expectf(t, alert == .Unexpected_Message && sealed, "%v: alert %v", suite, alert)
		}
		for size in ([]int{TLS_RECORD, TLS_RECORD + 1}) {
			f: Fake_Server
			defer tls_destroy(&f.client)
			client_app := fake_open(t, &f, suite)
			said := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 23, make([]byte, size, context.temp_allocator), &said)
			took := tls_input(&f.client, said[:], &f.plain, &f.w)
			if size == TLS_RECORD {
				testing.expectf(t, took && len(f.plain) == size, "%v: a record of 2^14 bytes refused", suite)
			} else {
				testing.expectf(t, !took, "%v: an inner plaintext of 2^14 + 2 bytes taken", suite)
				alert, sealed := fake_alert(&f, client_app)
				testing.expectf(t, alert == .Record_Overflow && sealed, "%v: alert %v", suite, alert)
			}
		}
	}
}

@(private = "file")
fake_wiped :: proc(t: ^testing.T, c: ^Tls, what: string) {
	zero :: proc(p: rawptr, n: int) -> bool {
		for b in ([^]byte)(p)[:n] {
			if b != 0 {
				return false
			}
		}
		return true
	}
	testing.expectf(t, zero(&c.hs, size_of(c.hs)) && zero(&c.master, size_of(c.master)), "%s: the handshake or master secret kept", what)
	testing.expectf(t, zero(&c.client_hs, size_of(c.client_hs)) && zero(&c.server_hs, size_of(c.server_hs)), "%s: a handshake traffic secret kept", what)
	testing.expectf(t, zero(&c.client_app, size_of(c.client_app)) && zero(&c.server_app, size_of(c.server_app)), "%s: an application traffic secret kept", what)
	testing.expectf(t, zero(&c.send, size_of(c.send)) && zero(&c.recv, size_of(c.recv)), "%s: a record key kept", what)
	testing.expectf(t, zero(&c.key, size_of(c.key)), "%s: the key share's secret kept", what)
}

@(test)
tls_secrets_wiped_once_refused_or_closed :: proc(t: ^testing.T) {
	for suite in SUITES {
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			testing.expect(t, fake_start(&f, suite))
			testing.expect(t, !fake_say(&f, CERT))
			fake_wiped(t, &f.client, "refused in the flight")
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			client_app := fake_open(t, &f, suite)
			testing.expect(t, !fake_say(&f, {24, 0, 0, 1, 2}))
			alert, sealed := fake_alert(&f, client_app)
			testing.expectf(t, alert == .Illegal_Parameter && sealed, "%v: the alert not sealed before the keys went: %v", suite, alert)
			fake_wiped(t, &f.client, "refused when open")
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			fake_open(t, &f, suite)
			said := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 21, {2, 40}, &said)
			testing.expect(t, !tls_input(&f.client, said[:], &f.plain, &f.w))
			fake_wiped(t, &f.client, "told of a fatal alert")
		}
		{
			f: Fake_Server
			defer tls_destroy(&f.client)
			fake_open(t, &f, suite)
			said := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 21, {1, 0}, &said)
			testing.expect(t, tls_input(&f.client, said[:], &f.plain, &f.w) && f.client.state == .Closed)
			fake_wiped(t, &f.client, "closed")
		}
	}
	f: Fake_Server
	defer tls_destroy(&f.client)
	_ = fake_begun(&f)
	testing.expect(t, !tls_input(&f.client, fake_plain(22, {2, 0, 0, 0}), &f.plain, &f.w))
	fake_wiped(t, &f.client, "refused at the ServerHello")
}

@(private = "file")
Fake_Watch :: struct {
	backing: runtime.Allocator,
	marker:  string,
	freed:   int,
}

@(private = "file")
fake_watch :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	w := (^Fake_Watch)(data)
	if old != nil && old_size > 0 && (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed) {
		if strings.contains(string(([^]byte)(old)[:old_size]), w.marker) {
			w.freed += 1
		}
	}
	return w.backing.procedure(w.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
fake_kept :: proc(b: [dynamic]byte, marker: string) -> bool {
	return cap(b) > 0 && strings.contains(string(([^]byte)(raw_data(b))[:cap(b)]), marker)
}

@(test)
tls_input_wiped_as_it_is_used_and_when_freed :: proc(t: ^testing.T) {
	marker := strings.repeat("the words the server said, to be kept by no one; ", 4, context.temp_allocator)
	for suite in SUITES {
		watch := Fake_Watch{backing = context.allocator, marker = marker}
		context.allocator = runtime.Allocator{fake_watch, &watch}
		{
			f: Fake_Server
			f.w = make([dynamic]byte, context.temp_allocator)
			f.plain = make([dynamic]byte, context.temp_allocator)
			defer tls_destroy(&f.client)
			fake_open(t, &f, suite)
			said := make([dynamic]byte, context.temp_allocator)
			tls_seal(&f.send, 23, transmute([]byte)marker, &said)
			first := len(said)
			tls_seal(&f.send, 23, transmute([]byte)marker, &said)
			testing.expect(t, tls_input(&f.client, said[:first + 10], &f.plain, &f.w))
			testing.expect_value(t, len(f.client.input), 10)
			testing.expectf(t, !fake_kept(f.client.input, marker), "%v: the text opened in place kept past what is left", suite)
			testing.expect(t, tls_input(&f.client, said[first + 10:], &f.plain, &f.w))
			testing.expect(t, string(f.plain[:]) == strings.concatenate({marker, marker}, context.temp_allocator))
			testing.expectf(t, !fake_kept(f.client.input, marker), "%v: the text opened in place kept once all was used", suite)
			clear(&said)
			body := make([dynamic]byte, context.temp_allocator)
			append(&body, marker)
			append(&body, 99)
			n := len(body) + 16
			append(&said, 23, 3, 3, byte(n >> 8), byte(n))
			append(&said, ..body[:])
			resize(&said, 5 + n)
			iv := tls_nonce(&f.send)
			sealed := said[5:][:len(body)]
			if suite == .Aes_128_Gcm {
				aes.seal_gcm(&f.send.gcm, sealed, said[5 + len(body):], iv[:], said[:5], sealed)
			} else {
				zsp.chacha_seal(f.send.key[:], iv[:], sealed, said[5 + len(body):], said[:5], sealed)
			}
			testing.expect(t, !tls_input(&f.client, said[:], &f.plain, &f.w))
		}
		testing.expectf(t, watch.freed == 0, "%v: %d blocks freed with the text opened in place", suite, watch.freed)
	}
}

@(private = "file")
fake_is :: proc(body, data: []byte) -> bool {
	return len(body) == len(data) + 1 && string(body[:len(data)]) == string(data) && body[len(data)] == 23
}

@(test)
tls_keys_updated_before_their_limit :: proc(t: ^testing.T) {
	testing.expectf(t, TLS_UPDATE_AT <= 23_726_566, "%d records under one AES-GCM key, past RFC 8446's 2^24.5", TLS_UPDATE_AT)
	for suite in SUITES {
		f: Fake_Server
		defer tls_destroy(&f.client)
		client_app := fake_open(t, &f, suite)
		server_app := f.client.server_app
		at := TLS_UPDATE_AT
		f.client.send.n = at - 1
		tls_write(&f.client, {'a'}, &f.w)
		tls_write(&f.client, {'b'}, &f.w)
		next := tls_expand(client_app, "traffic upd", nil)
		records := fake_records(f.w[:])
		testing.expectf(t, len(records) == 3, "%v: %d records for two bytes across the limit", suite, len(records))
		if len(records) == 3 {
			a, a_ok := fake_unseal(suite, client_app, at - 1, records[0])
			u, u_ok := fake_unseal(suite, client_app, at, records[1])
			b, b_ok := fake_unseal(suite, next, 0, records[2])
			testing.expectf(t, a_ok && string(a) == "a\x17", "%v: the last record under the old key is %v", suite, a)
			testing.expectf(t, u_ok && string(u) == "\x18\x00\x00\x01\x01\x16", "%v: the update is %v", suite, u)
			testing.expectf(t, b_ok && string(b) == "b\x17", "%v: the first record under the new key is %v", suite, b)
		}
		clear(&f.w)
		testing.expect(t, f.client.update_ask)
		tls_seal(&f.send, 22, {24, 0, 0, 1, 0}, &f.w)
		server_app = tls_expand(server_app, "traffic upd", nil)
		tls_key(&f.send, server_app, suite)
		tls_seal(&f.send, 23, {'c'}, &f.w)
		said := make([dynamic]byte, context.temp_allocator)
		append(&said, ..f.w[:])
		clear(&f.w)
		testing.expect(t, tls_input(&f.client, said[:], &f.plain, &f.w))
		testing.expect(t, string(f.plain[:]) == "c" && len(f.w) == 0 && !f.client.update_ask)
		tls_write(&f.client, {'d'}, &f.w)
		records = fake_records(f.w[:])
		d, d_ok := fake_unseal(suite, next, 1, records[0] if len(records) == 1 else nil)
		testing.expectf(t, len(records) == 1 && d_ok && string(d) == "d\x17", "%v: a second update, or the record after it not under the new key", suite)
		clear(&f.w)

		f.client.recv.n = TLS_UPDATE_AT
		f.send.n = TLS_UPDATE_AT
		tls_write(&f.client, {'e'}, &f.w)
		tls_write(&f.client, {'f'}, &f.w)
		after := tls_expand(next, "traffic upd", nil)
		records = fake_records(f.w[:])
		testing.expectf(t, len(records) == 3, "%v: %d records once the server's key is at its limit", suite, len(records))
		if len(records) == 3 {
			u, u_ok := fake_unseal(suite, next, 2, records[0])
			e, e_ok := fake_unseal(suite, after, 0, records[1])
			g, g_ok := fake_unseal(suite, after, 1, records[2])
			testing.expectf(t, u_ok && string(u) == "\x18\x00\x00\x01\x01\x16", "%v: the server not asked to update: %v", suite, u)
			testing.expectf(t, e_ok && g_ok && string(e) == "e\x17" && string(g) == "f\x17", "%v: asked more than once, or the records after not under the new key", suite)
		}
	}
	for suite in SUITES {
		f: Fake_Server
		defer tls_destroy(&f.client)
		client_app := fake_open(t, &f, suite)
		at := TLS_UPDATE_AT
		f.client.send.n = at - 1
		long := make([]byte, 2 * TLS_RECORD + 1, context.temp_allocator)
		for &b, i in long {
			b = byte(i)
		}
		tls_write(&f.client, long, &f.w)
		next := tls_expand(client_app, "traffic upd", nil)
		records := fake_records(f.w[:])
		testing.expectf(t, len(records) == 4, "%v: %d records for one write of three across the limit", suite, len(records))
		if len(records) == 4 {
			r0, ok0 := fake_unseal(suite, client_app, at - 1, records[0])
			u, u_ok := fake_unseal(suite, client_app, at, records[1])
			r1, ok1 := fake_unseal(suite, next, 0, records[2])
			r2, ok2 := fake_unseal(suite, next, 1, records[3])
			testing.expectf(t, ok0 && fake_is(r0, long[:TLS_RECORD]), "%v: the first record of the write not the last under the old key", suite)
			testing.expectf(t, u_ok && string(u) == "\x18\x00\x00\x01\x01\x16", "%v: no update between the write's first and second records: %v", suite, u[:min(len(u), 6)])
			testing.expectf(t, ok1 && ok2 && fake_is(r1, long[TLS_RECORD:2 * TLS_RECORD]) && fake_is(r2, long[2 * TLS_RECORD:]), "%v: the rest of the write not under the new key, in order", suite)
		}
	}
}
