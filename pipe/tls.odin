package pipe

import "core:crypto"
import "core:crypto/aes"
import "core:crypto/ecdh"
import "core:crypto/sha2"
import "core:encoding/endian"
import "../zsp"

Tls :: struct {
	state:      Tls_State,
	suite:      Tls_Suite,
	group:      Tls_Group,
	retried:    bool,
	alert:      Tls_Alert,
	key:        ecdh.Private_Key,
	session:    [32]byte,
	hello:      [dynamic]byte,
	shares:     int,
	transcript: sha2.Context_256,
	hs, master: zsp.Key32,
	client_hs:  zsp.Key32,
	server_hs:  zsp.Key32,
	client_app: zsp.Key32,
	server_app: zsp.Key32,
	send, recv: Tls_Key,
	input:      [dynamic]byte,
	messages:   [dynamic]byte,
	update_due: bool,
	update_ask: bool,
	flight:     Tls_Flight,
	cert_asked: bool,
}

Tls_Flight :: enum u8 {
	Hello,
	Extensions,
	Request,
	Certificate,
	Verify,
}

Tls_State :: enum {
	Hello,
	Flight,
	Open,
	Closed,
	Refused,
}

Tls_Suite :: enum u16 {
	None              = 0,
	Aes_128_Gcm       = 0x1301,
	Chacha20_Poly1305 = 0x1303,
}

Tls_Group :: enum u16 {
	None   = 0,
	P256   = 23,
	X25519 = 29,
}

Tls_Alert :: enum u8 {
	None                  = 0,
	Unexpected_Message    = 10,
	Bad_Record_Mac        = 20,
	Record_Overflow       = 22,
	Illegal_Parameter     = 47,
	Decode_Error          = 50,
	Decrypt_Error         = 51,
	Protocol_Version      = 70,
	Internal_Error        = 80,
	Missing_Extension     = 109,
	Unsupported_Extension = 110,
}

@(private)
Tls_Key :: struct {
	suite: Tls_Suite,
	key:   zsp.Key32,
	gcm:   aes.Context_GCM,
	iv:    [12]byte,
	n:     u64,
}

TLS_RECORD :: 16384

TLS_UPDATE_AT :: u64(#config(ZSP_TLS_UPDATE_AT, 1 << 24))

@(private)
TLS_RETRY := [32]byte {
	0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11, 0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91,
	0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e, 0x07, 0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c,
}

@(private)
TLS_EXTENSIONS :: 4 + 2 + 32 + 1 + 32 + 2 + 4 + 2 + 2

tls_destroy :: proc(t: ^Tls) {
	tls_free(&t.input)
	tls_free(&t.messages)
	tls_forget_hello(t)
	ecdh.private_key_clear(&t.key)
	aes.reset_gcm(&t.send.gcm)
	aes.reset_gcm(&t.recv.gcm)
	crypto.zero_explicit(t, size_of(Tls))
}

tls_start :: proc(t: ^Tls, name: string, w: ^[dynamic]byte) {
	sha2.init_256(&t.transcript)
	random: [32]byte
	crypto.rand_bytes(random[:])
	crypto.rand_bytes(t.session[:])
	m := &t.hello
	append(m, 1, 0, 0, 0, 3, 3)
	append(m, ..random[:])
	append(m, 32)
	append(m, ..t.session[:])
	append(m, 0, 4, 0x13, 0x03, 0x13, 0x01)
	append(m, 1, 0)
	append(m, 0, 0)
	if n := len(name); n > 0 {
		append(m, 0, 0, byte((n + 5) >> 8), byte(n + 5), byte((n + 3) >> 8), byte(n + 3), 0, byte(n >> 8), byte(n))
		append(m, name)
	}
	append(m, 0, 10, 0, 6, 0, 4, 0, 29, 0, 23)
	append(m, 0, 13, 0, 14, 0, 12, 4, 3, 8, 4, 8, 5, 8, 7, 4, 1, 5, 3)
	append(m, 0, 16, 0, 11, 0, 9, 8)
	append(m, "http/1.1")
	append(m, 0, 43, 0, 3, 2, 3, 4)
	t.shares = len(m)
	if !tls_new_key(t, .X25519) {
		t.state = .Refused
		return
	}
	tls_hello(t, nil, w)
}

@(private)
tls_new_key :: proc(t: ^Tls, group: Tls_Group) -> bool {
	t.group = group
	return ecdh.private_key_generate(&t.key, tls_curve(group))
}

@(private)
tls_hello :: proc(t: ^Tls, cookie: []byte, w: ^[dynamic]byte) {
	m := &t.hello
	resize(m, t.shares)
	if n := len(cookie); n > 0 {
		append(m, 0, 44, byte((n + 2) >> 8), byte(n + 2), byte(n >> 8), byte(n))
		append(m, ..cookie)
	}
	public: [65]byte
	size := ecdh.PUBLIC_KEY_SIZES[tls_curve(t.group)]
	ecdh.private_key_public_bytes(&t.key, public[:size])
	append(m, 0, 51, byte((size + 6) >> 8), byte(size + 6), byte((size + 4) >> 8), byte(size + 4))
	append(m, byte(u16(t.group) >> 8), byte(t.group), byte(size >> 8), byte(size))
	append(m, ..public[:size])
	put_u16(m[TLS_EXTENSIONS - 2:], len(m) - TLS_EXTENSIONS)
	put_u24(m[1:], len(m) - 4)
	sha2.update(&t.transcript, m[:])
	for rest := m[:]; len(rest) > 0; {
		n := min(len(rest), TLS_RECORD)
		append(w, 22, 3, 3 if t.retried else 1, byte(n >> 8), byte(n))
		append(w, ..rest[:n])
		rest = rest[n:]
	}
}

@(private)
tls_forget_hello :: proc(t: ^Tls) {
	if len(t.hello) > 0 {
		crypto.zero_explicit(raw_data(t.hello), len(t.hello))
	}
	delete(t.hello)
	t.hello = nil
}

@(private)
tls_curve :: proc(group: Tls_Group) -> ecdh.Curve {
	#partial switch group {
	case .X25519:
		return .X25519
	case .P256:
		return .SECP256R1
	}
	return .Invalid
}

tls_input :: proc(t: ^Tls, bytes: []byte, plain, w: ^[dynamic]byte) -> bool {
	if t.state == .Refused {
		return false
	}
	if t.state == .Closed {
		return true
	}
	append(&t.input, ..bytes)
	used := 0
	alert := tls_records(t, &used, plain, w)
	if alert != .None {
		tls_alert(t, alert, w)
	}
	if t.state == .Closed || t.state == .Refused {
		tls_free(&t.input)
		tls_free(&t.messages)
		tls_forget_hello(t)
		tls_forget_secrets(t)
	} else {
		tls_drop(&t.input, used)
		if len(t.input) == 0 && cap(t.input) > 4096 {
			shrink(&t.input)
		}
	}
	return t.state != .Refused
}

@(private)
tls_drop :: proc(b: ^[dynamic]byte, used: int) {
	if used == 0 {
		return
	}
	n := len(b) - used
	copy(b[:], b[used:])
	crypto.zero_explicit(&b[n], used)
	resize(b, n)
}

@(private)
tls_free :: proc(b: ^[dynamic]byte) {
	if cap(b) > 0 {
		crypto.zero_explicit(raw_data(b^), cap(b))
	}
	delete(b^)
	b^ = nil
}

@(private)
tls_forget_secrets :: proc(t: ^Tls) {
	ecdh.private_key_clear(&t.key)
	aes.reset_gcm(&t.send.gcm)
	aes.reset_gcm(&t.recv.gcm)
	crypto.zero_explicit(&t.send, size_of(t.send))
	crypto.zero_explicit(&t.recv, size_of(t.recv))
	crypto.zero_explicit(&t.hs, size_of(t.hs))
	crypto.zero_explicit(&t.master, size_of(t.master))
	crypto.zero_explicit(&t.client_hs, size_of(t.client_hs))
	crypto.zero_explicit(&t.server_hs, size_of(t.server_hs))
	crypto.zero_explicit(&t.client_app, size_of(t.client_app))
	crypto.zero_explicit(&t.server_app, size_of(t.server_app))
	crypto.zero_explicit(&t.transcript, size_of(t.transcript))
}

@(private)
tls_alert :: proc(t: ^Tls, alert: Tls_Alert, w: ^[dynamic]byte) {
	body := [2]byte{2 if alert != .None else 1, byte(alert)}
	if t.state == .Hello {
		append(w, 21, 3, 3, 0, 2)
		append(w, ..body[:])
	} else {
		tls_seal(&t.send, 21, body[:], w)
	}
	t.alert = alert
	t.state = .Refused if alert != .None else .Closed
}

@(private)
tls_records :: proc(t: ^Tls, used: ^int, plain, w: ^[dynamic]byte) -> Tls_Alert {
	for t.state != .Closed && t.state != .Refused {
		rest := t.input[used^:]
		if len(rest) < 5 {
			return .None
		}
		n := int(endian.unchecked_get_u16be(rest[3:]))
		if n > TLS_RECORD + 256 || (n > TLS_RECORD && rest[0] != 23) {
			return .Record_Overflow
		}
		if len(rest) < 5 + n {
			return .None
		}
		type, body := rest[0], rest[5:][:n]
		used^ += 5 + n
		if type == 20 {
			if t.state == .Open || n != 1 || body[0] != 1 {
				return .Unexpected_Message
			}
			continue
		}
		if t.state != .Hello {
			if type != 23 {
				return .Unexpected_Message
			}
			ok: bool
			body, ok = tls_open(&t.recv, body, rest[:5])
			if !ok {
				return .Bad_Record_Mac
			}
			if len(body) > TLS_RECORD + 1 {
				return .Record_Overflow
			}
			for len(body) > 0 && body[len(body) - 1] == 0 {
				body = body[:len(body) - 1]
			}
			if len(body) == 0 {
				return .Unexpected_Message
			}
			type = body[len(body) - 1]
			body = body[:len(body) - 1]
		}
		switch type {
		case 21:
			if len(body) != 2 {
				return .Decode_Error
			}
			if body[1] != 0 {
				t.state = .Refused
				return .None
			}
			tls_alert(t, .None, w)
			return .None
		case 22:
			if len(body) == 0 {
				return .Unexpected_Message
			}
			append(&t.messages, ..body)
			tls_messages(t, w) or_return
		case 23:
			if t.state != .Open {
				return .Unexpected_Message
			}
			append(plain, ..body)
		case:
			return .Unexpected_Message
		}
	}
	return .None
}

tls_write :: proc(t: ^Tls, plain: []byte, w: ^[dynamic]byte) {
	if t.state != .Open {
		return
	}
	plain := plain
	for len(plain) > 0 {
		tls_update(t, w)
		n := min(len(plain), TLS_RECORD)
		tls_seal(&t.send, 23, plain[:n], w)
		plain = plain[n:]
	}
}

@(private)
tls_update :: proc(t: ^Tls, w: ^[dynamic]byte) {
	ask := t.send.n >= TLS_UPDATE_AT || (t.recv.n >= TLS_UPDATE_AT && !t.update_ask)
	if !t.update_due && !ask {
		return
	}
	request: byte = 0 if t.update_due else 1
	t.update_due = false
	t.update_ask ||= request == 1
	tls_seal(&t.send, 22, {24, 0, 0, 1, request}, w)
	t.client_app = tls_expand(t.client_app, "traffic upd", nil)
	tls_key(&t.send, t.client_app, t.suite)
}

@(private)
tls_messages :: proc(t: ^Tls, w: ^[dynamic]byte) -> Tls_Alert {
	used := 0
	defer tls_drop(&t.messages, used)
	for {
		rest := t.messages[used:]
		if len(rest) < 4 {
			return .None
		}
		n := int(rest[1]) << 16 | int(rest[2]) << 8 | int(rest[3])
		if n > 1 << 18 {
			return .Decode_Error
		}
		if len(rest) < 4 + n {
			return .None
		}
		m := rest[:4 + n]
		used += len(m)
		switch t.state {
		case .Hello:
			if m[0] != 2 || used < len(t.messages) {
				return .Unexpected_Message
			}
			tls_server_hello(t, m, w) or_return
		case .Flight:
			switch {
			case m[0] == 8 && t.flight == .Hello:
				tls_extensions_sound(m[4:]) or_return
				t.flight = .Extensions
			case m[0] == 13 && t.flight == .Extensions:
				r := zsp.Reader{buf = m[4:]}
				request_context := zsp.read_take(&r, int(zsp.read_u8(&r)))
				_ = zsp.read_take(&r, tls_u16(&r))
				if r.bad || r.pos != len(r.buf) {
					return .Decode_Error
				}
				if len(request_context) != 0 {
					return .Illegal_Parameter
				}
				t.flight = .Request
				t.cert_asked = true
			case m[0] == 11 && (t.flight == .Extensions || t.flight == .Request):
				t.flight = .Certificate
			case m[0] == 15 && t.flight == .Certificate:
				t.flight = .Verify
			case m[0] == 20 && t.flight == .Verify:
				if used < len(t.messages) {
					return .Unexpected_Message
				}
				tls_finished(t, m, w) or_return
				continue
			case:
				return .Unexpected_Message
			}
			sha2.update(&t.transcript, m)
		case .Open:
			switch m[0] {
			case 4:
			case 24:
				if n != 1 {
					return .Decode_Error
				}
				if m[4] > 1 {
					return .Illegal_Parameter
				}
				if used < len(t.messages) {
					return .Unexpected_Message
				}
				t.server_app = tls_expand(t.server_app, "traffic upd", nil)
				tls_key(&t.recv, t.server_app, t.suite)
				t.update_due ||= m[4] == 1
				t.update_ask = false
			case:
				return .Unexpected_Message
			}
		case .Closed, .Refused:
			return .Unexpected_Message
		}
	}
}

@(private)
tls_server_hello :: proc(t: ^Tls, m: []byte, w: ^[dynamic]byte) -> Tls_Alert {
	r := zsp.Reader{buf = m, pos = 4}
	legacy := tls_u16(&r)
	random := zsp.read_take(&r, 32)
	session := zsp.read_take(&r, int(zsp.read_u8(&r)))
	suite := Tls_Suite(tls_u16(&r))
	compression := zsp.read_u8(&r)
	ext := zsp.Reader{buf = zsp.read_take(&r, tls_u16(&r))}
	if r.bad || r.pos != len(r.buf) {
		return .Decode_Error
	}
	retry := string(random) == string(TLS_RETRY[:])
	seen: bit_set[0 ..< 64]
	version := -1
	group := Tls_Group.None
	share, cookie: []byte
	for ext.pos < len(ext.buf) && !ext.bad {
		type := tls_u16(&ext)
		body := zsp.Reader{buf = zsp.read_take(&ext, tls_u16(&ext))}
		if ext.bad {
			break
		}
		if type != 43 && type != 51 && (type != 44 || !retry) {
			return .Unsupported_Extension
		}
		if type in seen {
			return .Illegal_Parameter
		}
		seen += {type}
		switch type {
		case 43:
			version = tls_u16(&body)
		case 44:
			cookie = zsp.read_take(&body, tls_u16(&body))
			if len(cookie) == 0 {
				return .Decode_Error
			}
		case 51:
			group = Tls_Group(tls_u16(&body))
			if !retry {
				share = zsp.read_take(&body, tls_u16(&body))
			}
		}
		if body.bad || body.pos != len(body.buf) {
			return .Decode_Error
		}
	}
	if ext.bad {
		return .Decode_Error
	}
	if version != 0x0304 {
		return .Protocol_Version
	}
	if legacy != 0x0303 {
		return .Illegal_Parameter
	}
	if retry && t.retried {
		return .Unexpected_Message
	}
	if string(session) != string(t.session[:]) || compression != 0 || (suite != .Aes_128_Gcm && suite != .Chacha20_Poly1305) {
		return .Illegal_Parameter
	}
	if t.retried && suite != t.suite {
		return .Illegal_Parameter
	}
	t.suite = suite
	if retry {
		t.retried = true
		asked := 51 in seen
		if asked && group != .X25519 && group != .P256 {
			return .Illegal_Parameter
		}
		if group == t.group || (!asked && cookie == nil) {
			return .Illegal_Parameter
		}
		if t.shares - TLS_EXTENSIONS + 6 + len(cookie) + 10 + ecdh.PUBLIC_KEY_SIZES[tls_curve(group if asked else t.group)] > 0xffff {
			return .Illegal_Parameter
		}
		first := tls_hash(t)
		sha2.init_256(&t.transcript)
		sha2.update(&t.transcript, {254, 0, 0, 32})
		sha2.update(&t.transcript, first[:])
		sha2.update(&t.transcript, m)
		if asked && !tls_new_key(t, group) {
			return .Internal_Error
		}
		tls_hello(t, cookie, w)
		return .None
	}
	if 51 not_in seen {
		return .Missing_Extension
	}
	if group != t.group {
		return .Illegal_Parameter
	}
	theirs: ecdh.Public_Key
	if !ecdh.public_key_set_bytes(&theirs, tls_curve(group), share) {
		return .Illegal_Parameter
	}
	sha2.update(&t.transcript, m)
	hash := tls_hash(t)
	shared: zsp.Key32
	ok := ecdh.ecdh(&t.key, &theirs, shared[:ecdh.SHARED_SECRET_SIZES[tls_curve(group)]])
	ecdh.private_key_clear(&t.key)
	ecdh.public_key_clear(&theirs)
	if !ok {
		return .Illegal_Parameter
	}
	tls_forget_hello(t)
	zero: zsp.Key32
	empty := zsp.sha256()
	early := zsp.hmac256(zero[:], zero[:])
	salt := tls_expand(early, "derived", empty[:])
	t.hs = zsp.hmac256(salt[:], shared[:])
	crypto.zero_explicit(&shared, size_of(shared))
	t.client_hs = tls_expand(t.hs, "c hs traffic", hash[:])
	t.server_hs = tls_expand(t.hs, "s hs traffic", hash[:])
	salt = tls_expand(t.hs, "derived", empty[:])
	t.master = zsp.hmac256(salt[:], zero[:])
	crypto.zero_explicit(&salt, size_of(salt))
	tls_key(&t.send, t.client_hs, t.suite)
	tls_key(&t.recv, t.server_hs, t.suite)
	t.state = .Flight
	return .None
}

@(private)
tls_finished :: proc(t: ^Tls, m: []byte, w: ^[dynamic]byte) -> Tls_Alert {
	if len(m) != 36 {
		return .Decode_Error
	}
	hash := tls_hash(t)
	key := tls_expand(t.server_hs, "finished", nil)
	defer crypto.zero_explicit(&key, size_of(key))
	want := zsp.hmac256(key[:], hash[:])
	if crypto.compare_constant_time(want[:], m[4:]) != 1 {
		return .Decrypt_Error
	}
	sha2.update(&t.transcript, m)
	hash = tls_hash(t)
	t.client_app = tls_expand(t.master, "c ap traffic", hash[:])
	t.server_app = tls_expand(t.master, "s ap traffic", hash[:])

	append(w, 20, 3, 3, 0, 1, 1)
	if t.cert_asked {
		c := [?]byte{11, 0, 0, 4, 0, 0, 0, 0}
		tls_seal(&t.send, 22, c[:], w)
		sha2.update(&t.transcript, c[:])
		hash = tls_hash(t)
	}
	key = tls_expand(t.client_hs, "finished", nil)
	mac := zsp.hmac256(key[:], hash[:])
	out: [36]byte
	out[0], out[3] = 20, 32
	copy(out[4:], mac[:])
	tls_seal(&t.send, 22, out[:], w)
	tls_key(&t.send, t.client_app, t.suite)
	tls_key(&t.recv, t.server_app, t.suite)
	t.state = .Open
	return .None
}

@(private)
tls_extensions_sound :: proc(m: []byte) -> Tls_Alert {
	r := zsp.Reader{buf = m}
	ext := zsp.Reader{buf = zsp.read_take(&r, tls_u16(&r))}
	for !ext.bad && ext.pos < len(ext.buf) {
		type := tls_u16(&ext)
		body := zsp.Reader{buf = zsp.read_take(&ext, tls_u16(&ext))}
		if type == 16 {
			list := zsp.Reader{buf = zsp.read_take(&body, tls_u16(&body))}
			name := zsp.read_take(&list, int(zsp.read_u8(&list)))
			if list.bad || body.bad || list.pos != len(list.buf) || body.pos != len(body.buf) {
				return .Decode_Error
			}
			if string(name) != "http/1.1" {
				return .Illegal_Parameter
			}
		}
	}
	if r.bad || ext.bad || r.pos != len(r.buf) {
		return .Decode_Error
	}
	return .None
}

@(private)
tls_hash :: proc(t: ^Tls) -> (out: zsp.Key32) {
	ctx := t.transcript
	sha2.final(&ctx, out[:])
	return
}

@(private)
tls_expand :: proc(secret: zsp.Key32, label: string, ctx: []byte) -> zsp.Key32 {
	return tls_expand_to(secret, label, ctx, 32)
}

@(private)
tls_expand_to :: proc(secret: zsp.Key32, label: string, ctx: []byte, size: u8) -> zsp.Key32 {
	secret := secret
	defer crypto.zero_explicit(&secret, size_of(secret))
	return zsp.hmac256(
		secret[:],
		{0, size, byte(6 + len(label))},
		transmute([]byte)string("tls13 "),
		transmute([]byte)label,
		{byte(len(ctx))},
		ctx,
		{1},
	)
}

@(private)
tls_key :: proc(k: ^Tls_Key, secret: zsp.Key32, suite: Tls_Suite) {
	aes.reset_gcm(&k.gcm)
	crypto.zero_explicit(&k.key, size_of(k.key))
	k.suite = suite
	if suite == .Aes_128_Gcm {
		key := tls_expand_to(secret, "key", nil, 16)
		aes.init_gcm(&k.gcm, key[:16])
		crypto.zero_explicit(&key, size_of(key))
	} else {
		k.key = tls_expand(secret, "key", nil)
	}
	iv := tls_expand_to(secret, "iv", nil, 12)
	copy(k.iv[:], iv[:])
	crypto.zero_explicit(&iv, size_of(iv))
	k.n = 0
}

@(private)
tls_nonce :: proc(k: ^Tls_Key) -> (iv: [12]byte) {
	iv = k.iv
	endian.unchecked_put_u64be(iv[4:], endian.unchecked_get_u64be(iv[4:]) ~ k.n)
	k.n += 1
	return
}

@(private)
tls_seal :: proc(k: ^Tls_Key, type: byte, plain: []byte, w: ^[dynamic]byte) {
	n := len(plain) + 1 + zsp.TAG
	at := len(w)
	append(w, 23, 3, 3, byte(n >> 8), byte(n))
	append(w, ..plain)
	append(w, type)
	resize(w, at + 5 + n)
	iv := tls_nonce(k)
	body := w[at + 5:][:len(plain) + 1]
	tag := w[at + 5 + len(body):][:zsp.TAG]
	if k.suite == .Aes_128_Gcm {
		aes.seal_gcm(&k.gcm, body, tag, iv[:], w[at:][:5], body)
	} else {
		zsp.chacha_seal(k.key[:], iv[:], body, tag, w[at:][:5], body)
	}
}

@(private)
tls_open :: proc(k: ^Tls_Key, sealed, ad: []byte) -> (plain: []byte, ok: bool) {
	n := len(sealed) - zsp.TAG
	if n < 0 {
		return
	}
	iv := tls_nonce(k)
	if k.suite == .Aes_128_Gcm {
		ok = aes.open_gcm(&k.gcm, sealed[:n], iv[:], ad, sealed[:n], sealed[n:])
	} else {
		ok = zsp.chacha_open(k.key[:], iv[:], sealed[:n], ad, sealed[:n], sealed[n:])
	}
	return sealed[:n], ok
}

@(private)
tls_u16 :: proc(r: ^zsp.Reader) -> int {
	hi := int(zsp.read_u8(r))
	return hi << 8 | int(zsp.read_u8(r))
}

@(private)
put_u16 :: proc(b: []byte, v: int) {
	b[0], b[1] = byte(v >> 8), byte(v)
}

@(private)
put_u24 :: proc(b: []byte, v: int) {
	b[0], b[1], b[2] = byte(v >> 16), byte(v >> 8), byte(v)
}
