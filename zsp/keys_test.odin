#+build !js
package zsp

import "base:intrinsics"
import "base:runtime"

import "core:crypto"
import "core:crypto/ecdh"
import "core:crypto/noise"
import "core:crypto/ed25519"
import "core:mem"
import "core:slice"
import "core:testing"

@(private)
test_keyring :: proc() -> (k: Keyring) {
	secret: Key32
	crypto.rand_bytes(secret[:])
	keyring_init(&k, secret)
	return
}

@(private)
test_root :: proc() -> (root, space: Key32) {
	crypto.rand_bytes(root[:])
	sk: ed25519.Private_Key
	assert(ed25519.private_key_set_bytes(&sk, root[:]))
	ed25519.private_key_public_bytes(&sk, space[:])
	return
}

@(private)
test_cell :: proc(scope: Scope) -> Cell {
	body := make([]byte, 30, context.temp_allocator)
	put_u64(body, u64(scope) << 32)
	put_u64(body[8:], 9)
	return {{u64(scope) << 32, 2}, PLACE, .Place, {3, 4}, body}
}

@(private)
test_publish :: proc(t: ^testing.T, k: ^Keyring, root, space: Key32, d: ^Draft) -> (r: Roster) {
	bytes, signed := roster_sign(k, root, d)
	defer delete(bytes)
	testing.expect(t, signed)
	ok: bool
	r, ok = roster_parse(bytes, space)
	testing.expect(t, ok)
	if len(bytes) > 0 {
		bytes[50] ~= 1
		_, forged := roster_parse(bytes, space)
		testing.expect(t, !forged)
	}
	return
}

@(test)
roster_grants_and_revokes :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b, c := test_keyring(), test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	defer keyring_destroy(&c)

	none: Roster
	d := draft_from(&none, 100)
	home := draft_scope(&d)
	shown := draft_scope(&d, {.Signed})
	draft_grant(&d, a.device, a.signer, home, {.Write}).owner = true
	draft_grant(&d, b.device, b.signer, home, {.Write})
	draft_grant(&d, a.device, a.signer, shown, {.Write})
	draft_grant(&d, c.device, c.signer, shown, {.Read}).subject = transmute([]byte)string("user:c")
	r1 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r1)
	testing.expect(t, roster_unwrap(&a, &r1) && roster_unwrap(&b, &r1) && roster_unwrap(&c, &r1))
	testing.expect(t, a.root == root && b.root == nil && c.root == nil)
	testing.expect(t, keyring_scope(&b, shown) == nil && keyring_scope(&c, home) == nil)
	testing.expect_value(t, string(roster_member(&r1, c.device).subject), "user:c")
	testing.expect_value(t, list_tag(keyring_scope(&a, home), "x"), list_tag(keyring_scope(&b, home), "x"))
	testing.expect_value(t, list_scope(list_tag(keyring_scope(&a, home), "x")), home)

	bad := draft_from(&r1, 100)
	draft_grant(&bad, c.device, c.signer, home, {.Read})
	bytes, signed := roster_sign(&a, root, &bad, context.temp_allocator)
	_, parsed := roster_parse(bytes, space)
	testing.expect(t, signed && !parsed)

	cell := test_cell(home)
	open := string(cell.body)
	testing.expect(t, test_seal(&a, &r1, &cell))
	got := cell
	testing.expect(t, cell_open(&b, &r1, &got) && string(got.body) == open)
	got = cell
	testing.expect(t, !cell_open(&c, &r1, &got))
	cell.body[20] ~= 1
	got = cell
	testing.expect(t, !cell_open(&b, &r1, &got))
	cell.body[20] ~= 1

	post := test_cell(shown)
	testing.expect(t, test_seal(&a, &r1, &post) && cell_authentic(&r1, &post))
	got = post
	testing.expect(t, cell_open(&c, &r1, &got) && string(got.body) == string(test_cell(shown).body))
	forged := test_cell(shown)
	testing.expect(t, test_seal(&c, &r1, &forged) && !cell_authentic(&r1, &forged))
	post.stamp.time += 1
	testing.expect(t, !cell_authentic(&r1, &post))
	post.stamp.time -= 1

	d = draft_from(&r1, 100)
	held := test_number(&r1, &post)
	test_holding(&d, &held)
	draft_revoke(&d, b.device)
	draft_revoke(&d, a.device, shown)
	r2 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r2)
	testing.expect(t, roster_unwrap(&a, &r2) && !roster_unwrap(&b, &r2))
	testing.expect_value(t, len(keyring_scope(&a, home).epochs), 2)
	got = cell
	testing.expect(t, cell_open(&a, &r2, &got))
	later := test_cell(home)
	later.stamp.time = 200
	testing.expect(t, test_seal(&a, &r2, &later))
	testing.expect(t, !cell_open(&b, &r2, &later))
	testing.expect(t, cell_authentic(&r2, &post))
	testing.expect(t, keyring_scope(&a, shown) != nil)
	testing.expect(t, roster_unwrap(&c, &r2))
	got = post
	testing.expect(t, cell_open(&c, &r2, &got))
}

@(test)
channel_round_trip :: proc(t: ^testing.T) {
	_, space := test_root()
	a, b := test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	h: Handshake
	first, _ := handshake_start(&h, a.secret, b.device, space)
	second, cb, ok := handshake_answer(b.secret, space, first[:])
	testing.expect(t, ok && cb.peer == a.device)
	ca, done := handshake_finish(&h, second[:], b.device)
	testing.expect(t, done)
	for i in 0 ..< 3 {
		w: [dynamic]byte
		defer delete(w)
		append(&w, byte(i), 9, 9)
		msg: [dynamic]byte
		defer delete(msg)
		channel_seal(&ca, &msg, w[:])
		plain, opened := channel_open(&cb, msg[:])
		testing.expect(t, opened && string(plain) == string(w[:]))
	}
	_, _, wrong := handshake_answer(b.secret, a.device, first[:])
	testing.expect(t, !wrong)
}

@(test)
handshake_is_noise :: proc(t: ^testing.T) {
	i, r, ie, re, space: Key32
	for n in 0 ..< 32 {
		i[n], r[n], ie[n], re[n], space[n] = byte(n + 1), byte(n * 3 + 5), byte(n * 7 + 2), byte(n * 11 + 9), byte(n)
	}
	h: Handshake
	first, ok := handshake_start(&h, i, x25519_public(r), space, ie, 0x0102030405060708)
	second, answerer, answered := handshake_answer(r, space, first[:], re)
	c, done := handshake_finish(&h, second[:], x25519_public(r))
	testing.expect(t, ok && answered && done)
	testing.expect_value(t, answerer.began, 0x0102030405060708)

	s, e: ecdh.Private_Key
	rs: ecdh.Public_Key
	public := x25519_public(r)
	testing.expect(t, ecdh.private_key_set_bytes(&s, .X25519, i[:]) && ecdh.private_key_set_bytes(&e, .X25519, ie[:]))
	testing.expect(t, ecdh.public_key_set_bytes(&rs, .X25519, public[:]))
	prologue := make([dynamic]byte, context.temp_allocator)
	append(&prologue, "zsp-1")
	append(&prologue, ..space[:])
	state: noise.Handshake_State
	testing.expect_value(t, noise.handshake_init(&state, true, prologue[:], &s, &rs, NOISE, nil, &e), noise.Status.Ok)
	payload := [8]byte{1, 2, 3, 4, 5, 6, 7, 8}
	theirs, _ := noise.handshake_write_message(&state, payload[:], nil, context.temp_allocator)
	testing.expect(t, string(theirs) == string(first[:]))
	_, status := noise.handshake_read_message(&state, second[:], nil, context.temp_allocator)
	testing.expect_value(t, status, noise.Status.Handshake_Complete)
	cs: noise.Cipher_States
	testing.expect_value(t, noise.handshake_split(&state, &cs), noise.Status.Ok)
	wrote, _ := noise.seal_message(&cs, nil, payload[:], nil, context.temp_allocator)
	sealed := make([dynamic]byte, context.temp_allocator)
	channel_seal(&c, &sealed, payload[:])
	testing.expect(t, string(wrote) == string(sealed[:]))
	plain, opened := channel_open(&answerer, sealed[:])
	testing.expect(t, opened && string(plain) == string(payload[:]))
}

@(test)
those_who_rule_have_every_scope :: proc(t: ^testing.T) {
	root: Key32
	root[0] = 9
	k, a: Keyring
	one, two: Key32
	one[5], two[5] = 1, 2
	keyring_init(&k, one)
	keyring_init(&a, two)
	defer keyring_destroy(&k)
	defer keyring_destroy(&a)
	none: Roster
	d := draft_from(&none, 100)
	home := draft_scope(&d)
	draft_grant(&d, k.device, k.signer, home, {.Read, .Write}).owner = true
	draft_grant(&d, a.device, a.signer, home, {.Read, .Write}).admin = true
	space := ed25519_public(root)
	first, ok := roster_sign(&k, root, &d, context.temp_allocator)
	testing.expect(t, ok)
	r, sound := roster_parse(first, space)
	testing.expect(t, sound && roster_unwrap(&k, &r))
	d = draft_from(&r, 200)
	_ = draft_scope(&d)
	second, again := roster_sign(&k, root, &d, context.temp_allocator)
	testing.expect(t, again)
	roster_destroy(&r)
	r, sound = roster_parse(second, space)
	testing.expect(t, sound && roster_unwrap(&a, &r))
	d = draft_from(&r, 300)
	_, signed := roster_sign(&a, nil, &d, context.temp_allocator)
	testing.expect(t, signed)
	roster_destroy(&r)
}

@(test)
rosters_are_what_they_were :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b := test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	none: Roster
	d := draft_from(&none, 100)
	home := draft_scope(&d)
	draft_grant(&d, a.device, a.signer, home, {.Write}).owner = true
	draft_grant(&d, b.device, b.signer, home, {.Write, .Call, .Vouch})
	plain, signed := roster_sign(&a, root, &d, context.temp_allocator)
	testing.expect(t, signed && string(plain[:6]) == "zsp-r2")
	r, sound := roster_parse(plain, space)
	testing.expect(t, sound)
	roster_destroy(&r)

	resign :: proc(root: Key32, bytes: []byte) -> []byte {
		root := root
		sk: ed25519.Private_Key
		_ = ed25519.private_key_set_bytes(&sk, root[:])
		ed25519.sign(&sk, bytes[:len(bytes) - 64], bytes[len(bytes) - 64:])
		return bytes
	}
	other := slice.clone(plain, context.temp_allocator)
	copy(other, "zsp-r1")
	_, sound = roster_parse(resign(root, other), space)
	testing.expect(t, !sound)
	copy(other, "zsp-r3")
	_, sound = roster_parse(resign(root, other), space)
	testing.expect(t, !sound)
	copy(other, "zsp-r2")
	r, sound = roster_parse(resign(root, other), space)
	testing.expect(t, sound)
	roster_destroy(&r)

	for bit in ([]u8{16, 32, 64, 128}) {
		odd := draft_from(&none, 100)
		scope := draft_scope(&odd)
		draft_grant(&odd, a.device, a.signer, scope, {.Write}).owner = true
		draft_grant(&odd, b.device, b.signer, scope, transmute(Rights)(transmute(u8)Rights{.Read, .Write} | bit))
		bytes, ok := roster_sign(&a, root, &odd, context.temp_allocator)
		testing.expect(t, ok)
		_, sound = roster_parse(bytes, space)
		testing.expectf(t, !sound, "a grant with right %d is refused", bit)
	}
}

@(test)
rosters_fit_in_a_frame :: proc(t: ^testing.T) {
	secret, root: Key32
	secret[0], root[0] = 1, 2
	k: Keyring
	keyring_init(&k, secret)
	defer keyring_destroy(&k)
	none: Roster
	d := draft_from(&none, 100)
	m := draft_grant(&d, k.device, k.signer, draft_scope(&d), {.Read, .Write})
	m.owner = true
	m.subject = make([]byte, MAX_ROSTER, context.temp_allocator)
	_, big := roster_sign(&k, root, &d, context.temp_allocator)
	testing.expect(t, !big)
	m.subject = m.subject[:MAX_ROSTER - 4096]
	bytes, ok := roster_sign(&k, root, &d, context.temp_allocator)
	testing.expect(t, ok)
	r, sound := roster_parse(bytes, ed25519_public(root))
	testing.expect(t, sound)
	roster_destroy(&r)
	_, sound = roster_parse(make([]byte, MAX_ROSTER + 1, context.temp_allocator), ed25519_public(root))
	testing.expect(t, !sound)
}

@(test)
small_order_keys_share_nothing :: proc(t: ^testing.T) {
	near: [3]Key32
	for &k, i in near {
		k[0] = 0xec + byte(i)
		slice.fill(k[1:31], 0xff)
		k[31] = 0x7f
	}
	small := [?]Key32 {
		{},
		{0 = 1},
		near[0],
		near[1],
		near[2],
		{0xe0, 0xeb, 0x7a, 0x7c, 0x3b, 0x41, 0xb8, 0xae, 0x16, 0x56, 0xe3, 0xfa, 0xf1, 0x9f, 0xc4, 0x6a, 0xda, 0x09, 0x8d, 0xeb, 0x9c, 0x32, 0xb1, 0xfd, 0x86, 0x62, 0x05, 0x16, 0x5f, 0x49, 0xb8, 0x00},
		{0x5f, 0x9c, 0x95, 0xbc, 0xa3, 0x50, 0x8c, 0x24, 0xb1, 0xd0, 0xb1, 0x55, 0x9c, 0x83, 0xef, 0x5b, 0x04, 0x44, 0x5c, 0xc4, 0x58, 0x1c, 0x8e, 0x86, 0xd8, 0x22, 0x4e, 0xdd, 0xd0, 0x9f, 0x11, 0x57},
	}
	secrets := [3]Keyring{test_keyring(), test_keyring(), test_keyring()}
	defer for &k in secrets {
		keyring_destroy(&k)
	}
	for k in small {
		for top in ([]byte{0, 0x80}) {
			k := k
			k[31] |= top
			testing.expect(t, !x25519_sound(k))
			for &s in secrets {
				_, shared := x25519_shared(s.secret, k)
				testing.expect(t, !shared)
			}
		}
	}
	for first in 0 ..< 256 {
		for k in ([]Key32{{}, near[0]}) {
			k := k
			k[0] = byte(first)
			_, shared := x25519_shared(secrets[0].secret, k)
			testing.expect_value(t, x25519_sound(k), shared)
		}
	}
	for &s in secrets {
		testing.expect(t, x25519_sound(s.device))
	}

	root, space := test_root()
	a := test_keyring()
	defer keyring_destroy(&a)
	none: Roster
	d := draft_from(&none, 100)
	home := draft_scope(&d)
	draft_grant(&d, a.device, a.signer, home, {.Write}).owner = true
	append(&d.members, Member{device = {}, signer = secrets[0].signer})
	bytes, signed := roster_sign(&a, root, &d, context.temp_allocator)
	_, sound := roster_parse(bytes, space)
	testing.expect(t, signed && !sound)
}

@(private)
Largest :: struct {
	backing: mem.Allocator,
	most:    int,
}

@(private)
largest_allocator :: proc(l: ^Largest) -> mem.Allocator {
	return {proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
			l := (^Largest)(data)
			l.most = max(l.most, size)
			return l.backing.procedure(l.backing.data, mode, size, alignment, old, old_size, loc)
		}, l}
}

@(test)
made_up_rosters_cost_little :: proc(t: ^testing.T) {
	root, space := test_root()
	a := test_keyring()
	defer keyring_destroy(&a)
	none: Roster
	d := draft_from(&none, 100)
	draft_grant(&d, a.device, a.signer, draft_scope(&d), {.Write}).owner = true
	genuine, signed := roster_sign(&a, root, &d, context.temp_allocator)
	r, sound := roster_parse(genuine, space)
	testing.expect(t, signed && sound)
	defer roster_destroy(&r)
	Forged :: struct {
		scopes, grants, members, claimed, padding: int,
	}
	forge :: proc(r: ^Roster, f: Forged) -> []byte {
		w := make([dynamic]byte, context.temp_allocator)
		append(&w, ROSTER_MAGIC)
		append(&w, ..r.space[:])
		write_bytes(&w, r.charter)
		write_varint(&w, r.serial + 1)
		write_varint(&w, r.base)
		write_varint(&w, 0)
		write_varint(&w, u64(f.scopes))
		for i in 1 ..= f.scopes {
			write_varint(&w, u64(i))
			append(&w, 0)
			write_varint(&w, 1)
			commit: Key32
			crypto.rand_bytes(commit[:])
			append(&w, ..commit[:])
		}
		write_varint(&w, u64(f.claimed))
		for i in 0 ..< f.members {
			keys: [64]byte
			crypto.rand_bytes(keys[:])
			append(&w, ..keys[:])
			write_bytes(&w, nil)
			grants := f.grants if i == 0 else 0
			write_varint(&w, u64(grants))
			for g in 1 ..= grants {
				write_varint(&w, u64(g))
				append(&w, transmute(u8)Rights{.Read, .Write})
				write_varint(&w, 0)
			}
		}
		for _ in 0 ..< f.padding {
			append(&w, 0)
		}
		write_varint(&w, 0)
		eph: Key32
		crypto.rand_bytes(eph[:])
		append(&w, ..eph[:])
		write_varint(&w, 0)
		resize(&w, len(w) + 64)
		return w[:]
	}
	big := forge(&r, {claimed = 200_000, padding = 200_000})
	l := Largest{backing = context.allocator}
	{
		context.allocator = largest_allocator(&l)
		_, sound = roster_parse(big, space)
	}
	testing.expect(t, !sound)
	testing.expectf(t, l.most <= 2 * len(big), "made %d bytes at once of a roster of %d", l.most, len(big))
	for f in ([]Forged{{members = 60_000, claimed = 60_000}, {scopes = 60_000, grants = 60_000, members = 1, claimed = 1}}) {
		forged := forge(&r, f)
		roster_work = {}
		_, sound = roster_parse(forged, space)
		testing.expect(t, !sound)
		testing.expectf(t, roster_work.steps > 0 && roster_work.steps < len(forged), "a made-up roster of %d bytes took %d steps", len(forged), roster_work.steps)
		testing.expectf(t, roster_work.verified <= 2 && roster_work.compared == 0, "a made-up roster of %d bytes had %d signatures checked (%d steps), and its parts compared %d times", len(forged), roster_work.verified, roster_work.steps, roster_work.compared)
	}
}

@(test)
call_is_taken_away_in_place :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b := test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	none: Roster
	d := draft_from(&none, 100)
	home := draft_scope(&d)
	shown := draft_scope(&d, {.Signed})
	draft_grant(&d, a.device, a.signer, home, {.Write}).owner = true
	draft_grant(&d, b.device, b.signer, home, {.Write, .Call, .Vouch})
	draft_grant(&d, b.device, b.signer, shown, {.Write, .Call, .Vouch})
	r1 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r1)
	d = draft_from(&r1, 200)
	draft_grant(&d, b.device, b.signer, home, {.Write})
	draft_grant(&d, b.device, b.signer, shown, {.Write, .Vouch})
	r2 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r2)
	testing.expect_value(t, len(roster_member(&r2, b.device).grants), len(roster_member(&r1, b.device).grants))
	testing.expect(t, member_rights(roster_member(&r2, b.device), home) == {.Read, .Write})
	testing.expect(t, roster_extends(&r1, &r2))
	d = draft_from(&r2, 300)
	draft_grant(&d, b.device, b.signer, shown, {.Write})
	r3 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r3)
	testing.expect(t, roster_extends(&r2, &r3) && len(roster_member(&r3, b.device).grants) == 3)
	for scope in ([]Scope{home, shown}) {
		d = draft_from(&r2, 300)
		for &m in d.members {
			for &g in m.grants {
				if m.device == b.device && g.scope == scope {
					g.rights -= {.Write} if scope == home else {.Vouch}
				}
			}
		}
		bytes, signed := roster_sign(&a, root, &d, context.temp_allocator)
		r, sound := roster_parse(bytes, space)
		if scope == home {
			testing.expect(t, signed && !sound)
		} else {
			testing.expect(t, signed && sound && !roster_extends(&r2, &r))
			roster_destroy(&r)
		}
	}
}

@(test)
an_admin_holds_every_scope :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b, c := test_keyring(), test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	defer keyring_destroy(&c)
	none: Roster
	d := draft_from(&none, 100)
	home := draft_scope(&d)
	draft_grant(&d, a.device, a.signer, home, {.Write}).owner = true
	draft_grant(&d, b.device, b.signer, home, {.Write}).admin = true
	draft_grant(&d, c.device, c.signer, home, {.Write}).admin = true
	shown := draft_scope(&d, {.Signed})
	r1 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r1)
	testing.expect(t, roster_unwrap(&c, &r1) && roster_member(&r1, b.device).admin)
	d = draft_from(&r1, 200)
	draft_revoke(&d, b.device, shown)
	_, by_admin := roster_sign(&c, nil, &d, context.temp_allocator)
	testing.expect(t, !by_admin)
	r2 := test_publish(t, &a, root, space, &d)
	defer roster_destroy(&r2)
	m := roster_member(&r2, b.device)
	testing.expect(t, !m.admin && !slice.contains(r2.admins, b.signer) && member_rights(m, home) != {})
	testing.expect(t, roster_member(&r2, c.device).admin)
}

@(test)
roster_refuses_invalid_utf8_subjects :: proc(t: ^testing.T) {
	root, space := test_root()
	a, b := test_keyring(), test_keyring()
	defer keyring_destroy(&a)
	defer keyring_destroy(&b)
	none: Roster

	d := draft_from(&none, 100)
	scope := draft_scope(&d, {.Signed})
	draft_grant(&d, a.device, a.signer, scope, {.Write}).owner = true
	mb := draft_grant(&d, b.device, b.signer, scope, {.Write})
	mb.subject = []byte{0x61, 0x6c, 0xef, 0xbf, 0xbd}
	valid_bytes, signed := roster_sign(&a, root, &d, context.temp_allocator)
	testing.expect(t, signed)
	r, sound := roster_parse(valid_bytes, space)
	testing.expect(t, sound)
	if sound {
		testing.expect_value(t, string(roster_member(&r, b.device).subject), "al\uFFFD")
		roster_destroy(&r)
	}

	for bad in ([][]byte{{0x61, 0x6c, 0xff}, {0x61, 0x6c, 0xfe}, {0x61, 0xc3, 0x20}}) {
		d2 := draft_from(&none, 100)
		s2 := draft_scope(&d2, {.Signed})
		draft_grant(&d2, a.device, a.signer, s2, {.Write}).owner = true
		draft_grant(&d2, b.device, b.signer, s2, {.Write}).subject = bad
		_, ok := roster_sign(&a, root, &d2, context.temp_allocator)
		testing.expectf(t, !ok, "roster_sign accepted invalid UTF-8 subject %x", bad)
	}

	d3 := draft_from(&none, 100)
	s3 := draft_scope(&d3, {.Signed})
	draft_grant(&d3, a.device, a.signer, s3, {.Write}).owner = true
	draft_grant(&d3, b.device, b.signer, s3, {.Write}).subject = transmute([]byte)string("alx")
	base, ok := roster_sign(&a, root, &d3, context.temp_allocator)
	testing.expect(t, ok)
	needle := []byte{0x03, 'a', 'l', 'x'}
	at := -1
	for i in 0 ..= len(base) - len(needle) {
		if slice.equal(base[i:i + len(needle)], needle) {
			at = i
			break
		}
	}
	testing.expect(t, at >= 0)
	sk: ed25519.Private_Key
	_ = ed25519.private_key_set_bytes(&sk, root[:])
	for bad in ([][]byte{{0x61, 0x6c, 0xff}, {0x61, 0x6c, 0xfe}, {0x61, 0xc3, 0x20}}) {
		mut := slice.clone(base, context.temp_allocator)
		copy(mut[at + 1:at + 4], bad)
		ed25519.sign(&sk, mut[:len(mut) - 64], mut[len(mut) - 64:])
		parsed, ok2 := roster_parse(mut, space)
		testing.expectf(t, ok2, "roster_parse refused legacy non-UTF-8 subject %x", bad)
		if ok2 {
			testing.expect(t, slice.equal(roster_member(&parsed, b.device).subject, bad))
			roster_destroy(&parsed)
		}
		disk: Memory_Disk
		n: Node
		testing.expectf(t, node_init(&n, memory_disk(&disk), space, &a, true, 64, mut), "node_init refused legacy roster %x", bad)
		testing.expectf(t, node_adopt(&n, mut), "node_adopt refused legacy roster %x", bad)
		m := roster_member(&n.roster, b.device)
		testing.expect(t, m != nil && slice.equal(m.subject, bad))
		node_destroy(&n)
		memory_disk_destroy(&disk)
	}
}

@(test)
secrets_compared_whole :: proc(t: ^testing.T) {
	secret := transmute([]byte)string("sesame")
	testing.expect(t, same_secret(transmute([]byte)string("sesame"), secret))
	for wrong in ([]string{"sesamf", "sesame!", "sesam", "", "Sesame"}) {
		testing.expectf(t, !same_secret(transmute([]byte)wrong, secret), "%q let in", wrong)
	}
	for given in ([]string{"", "sesame"}) {
		testing.expectf(t, !same_secret(transmute([]byte)given, nil), "%q let in by an empty secret", given)
		testing.expectf(t, !same_secret(transmute([]byte)given, transmute([]byte)string("")), "%q let in by an empty secret", given)
	}
	testing.expect(t, !same_secret(nil, nil))
}

@(private = "file", thread_local)
compared: [4][2]int
@(private = "file", thread_local)
compares: int

@(test)
secrets_compared_whole_whatever_the_length_given :: proc(t: ^testing.T) {
	testing.expect(t, compare_secret == nil)
	compare_secret = proc "contextless" (a, b: []byte) -> int {
		if compares < len(compared) {
			compared[compares] = {len(a), len(b)}
		}
		compares += 1
		return crypto.compare_constant_time(a, b)
	}
	defer compare_secret = nil
	secret := transmute([]byte)string("open sesame, and be quick")
	guesses := make([dynamic][]byte, context.temp_allocator)
	append(&guesses, transmute([]byte)string("open sesame, and be quick"), nil, secret[:1], secret[:len(secret) - 1])
	append(&guesses, transmute([]byte)string("open sesame, and be quick!"), make([]byte, 4 * len(secret), context.temp_allocator))
	for at in 0 ..< len(secret) {
		wrong := slice.clone(secret, context.temp_allocator)
		wrong[at] ~= 1
		append(&guesses, wrong)
	}
	for guess, i in guesses {
		compares = 0
		testing.expect_value(t, same_secret(guess, secret), i == 0)
		testing.expectf(t, compares == 1 && compared[0] == {len(secret), len(secret)}, "%d: compared %v", i, compared[:min(compares, len(compared))])
	}
	for guess in ([][]byte{nil, secret}) {
		compares = 0
		testing.expect(t, !same_secret(guess, nil))
		testing.expectf(t, compares == 1 && compared[0] == {0, 0}, "an empty secret: compared %v", compared[:min(compares, len(compared))])
	}
}

@(private)
test_numbers: u64

@(private)
test_seal :: proc(k: ^Keyring, r: ^Roster, c: ^Cell, epoch := 0, as: []byte = nil) -> bool {
	return cell_seal(k, r, c, epoch, as, Number{1, u32(intrinsics.atomic_add(&test_numbers, 1) + 1)})
}

@(private)
test_holding :: proc(d: ^Draft, held: ^[]Numbers) {
	d.held, d.spent, d.holder = proc(data: rawptr, _: Scope, _, _: u64, _: runtime.Allocator) -> []Numbers {return (^[]Numbers)(data)^}, nil, held
}

@(private)
test_number :: proc(r: ^Roster, c: ^Cell) -> []Numbers {
	g, _ := cell_signing(roster_scope(r, row_scope(c.row)), c)
	out := make([]Numbers, 1, context.temp_allocator)
	out[0] = {g.number.run, g.number.k, g.number.k}
	return out
}
