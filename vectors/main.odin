/*
Prints vectors.json: every deterministic thing two implementations must agree on. `./x test` checks that
the file is current and that the other implementations agree with it.
*/
package vectors

import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "../find"
import "../zsp"

h :: proc(b: []byte) -> string {
	return string(hex.encode(b))
}

key_of :: proc(n: byte) -> (k: zsp.Key32) {
	for &b, i in k {
		b = n + byte(i)
	}
	return
}

main :: proc() {
	// `./x selftest` sets ZSP_FAIL, to see that ./x test says what it made failed.
	if os.get_env("ZSP_FAIL", context.temp_allocator) != "" {
		fmt.eprintln("failing, as ZSP_FAIL asks")
		os.exit(1)
	}
	state := rand.create(42)
	context.random_generator = rand.default_random_generator(&state)
	fmt.println("{")
	keys()
	cells()
	lists()
	handshake()
	texts()
	refused()
	links()
	calls()
	json_cases()
	fmt.println(`  "version": 1`)
	fmt.println("}")
}

keys :: proc() {
	fmt.println(`  "keys": [`)
	list := zsp.List{7 << 32 | 9, 11}
	all := []zsp.Key{zsp.KEY_MIN, zsp.list_lo(list), zsp.list_hi(list), zsp.place_key(list, 1000, {7 << 32, 5}), zsp.scope_lo(7), zsp.scope_hi(7), zsp.KEY_MAX}
	for k, i in all {
		w: [dynamic]byte
		zsp.write_key(&w, k)
		raw: [40]byte
		for v, j in k {
			zsp.put_u64(raw[j * 8:], v)
		}
		fmt.printfln(`    {{"key": "%s", "wire": "%s"}}%s`, h(raw[:]), h(w[:]), "," if i + 1 < len(all) else "")
	}
	fmt.println("  ],")
}

cells :: proc() {
	k: zsp.Keyring
	zsp.keyring_init(&k, key_of(1))
	sk := zsp.Scope_Keys{scope = 3, list_key = zsp.derive(key_of(50), "zsp-list")}
	append(&sk.epochs, key_of(50))
	zsp.scope_keys_index(&sk)
	append(&k.scopes, sk)
	r: zsp.Roster
	r.scopes = {{id = 3, epoch = 1}, {id = 4, flags = {.Signed}, epoch = 1}}
	signed := zsp.Scope_Keys{scope = 4, list_key = zsp.derive(key_of(90), "zsp-list")}
	append(&signed.epochs, key_of(90))
	zsp.scope_keys_index(&signed)
	append(&k.scopes, signed)
	r.members = {{device = k.device, signer = k.signer, grants = {{4, {.Read, .Write}, 0}}}}

	fmt.printfln(`  "device": {{"secret": "%s", "device": "%s", "signer": "%s"}},`, h(k.secret[:]), h(k.device[:]), h(k.signer[:]))
	fmt.println(`  "cells": [`)
	place: [24]byte
	tag := zsp.list_tag(&k.scopes[0], "chat/1")
	zsp.put_u64(place[0:], tag[0])
	zsp.put_u64(place[8:], tag[1])
	zsp.put_u64(place[16:], 1700000000000)
	bundle: [4 + 32 + 5]byte
	zsp.put_u32(bundle[:], 2)
	zsp.put_u64(bundle[4:], 5)
	zsp.put_u64(bundle[12:], 6)
	zsp.put_u64(bundle[20:], 5)
	zsp.put_u64(bundle[28:], 7)
	row := zsp.Id{3 << 32 | 1700000000, 0x0123456789abcdef}
	all := []zsp.Cell {
		{row, zsp.PLACE, .Place, {1700000000000 << 16, 1}, place[:]},
		{row, zsp.DATA, .Value, {1700000000000 << 16 | 1, 2}, transmute([]byte)string("hello")},
		{row, zsp.DATA + 1, .Piece, {1700000000000 << 16 | 2, 3}, {0, 0, 0, 0, 0, 0, 0, 9, 1, 0, 0, 2, 'h', 'i'}},
		{row, zsp.DATA + 1, .Bundle, {1700000000000 << 16 | 3, 4}, bundle[:]},
		{row, zsp.GRAVE, .Grave, {1700000000000 << 16 | 4, 5}, nil},
		{{4 << 32 | 1700000000, 1}, zsp.DATA, .Value, {1700000000000 << 16 | 5, 6}, transmute([]byte)string("signed")},
		{{4 << 32 | 1700000000, 1}, zsp.DATA, .Value, {1700000000000 << 16 | 6, 7}, transmute([]byte)string("signed for another")},
	}
	for &c, i in all {
		sealing := key_of(50) if i < 5 else key_of(90)
		open := c
		w: [dynamic]byte
		zsp.write_cell(&w, &open, false)
		as := "zoe" if i == 6 else ""
		_ = zsp.cell_seal(&k, &r, &c, 0, transmute([]byte)as)
		s: [dynamic]byte
		zsp.write_cell(&s, &c, false)
		print := zsp.cell_print(&c)
		pb: [16]byte
		zsp.put_u64(pb[:], print[0])
		zsp.put_u64(pb[8:], print[1])
		fmt.printfln(`    {{"key": "%s", "open": "%s", "sealed": "%s", "print": "%s", "as": "%s"}}%s`, h(sealing[:]), h(w[:]), h(s[:]), h(pb[:]), h(transmute([]byte)as), "," if i + 1 < len(all) else "")
	}
	fmt.println("  ],")
}

lists :: proc() {
	fmt.println(`  "lists": [`)
	s := zsp.Scope_Keys{scope = 258, list_key = key_of(7)}
	names := []string{"", "chat", "chat/8f2c", "ünïcode"}
	for name, i in names {
		tag := zsp.list_tag(&s, name)
		b: [16]byte
		zsp.put_u64(b[:], tag[0])
		zsp.put_u64(b[8:], tag[1])
		fmt.printfln(`    {{"scope": 258, "list_key": "%s", "name": "%s", "tag": "%s"}}%s`, h(s.list_key[:]), name, h(b[:]), "," if i + 1 < len(names) else "")
	}
	fmt.println("  ],")
}

handshake :: proc() {
	hs: zsp.Handshake
	i, r, ie, re, space := key_of(1), key_of(40), key_of(80), key_of(120), key_of(200)
	first, _ := zsp.handshake_start(&hs, i, zsp.x25519_public(r), space, ie, 1700000000000 << 16)
	second, _, _ := zsp.handshake_answer(r, space, first[:], re)
	said: [8]byte
	zsp.put_u64(said[:], 1700000000000 << 16)
	c, _ := zsp.handshake_finish(&hs, second[:], zsp.x25519_public(r))
	fmt.printfln(
		`  "handshake": {{"initiator": "%s", "responder": "%s", "initiator_ephemeral": "%s", "responder_ephemeral": "%s", "space": "%s", "when": "%s", "first": "%s", "second": "%s", "send": "%s", "recv": "%s"}},`,
		h(i[:]), h(r[:]), h(ie[:]), h(re[:]), h(space[:]), h(said[:]), h(first[:]), h(second[:]), h(c.send[:]), h(c.recv[:]),
	)
}

// Documents by three writers who see each other late, as their pieces and what they come to.
texts :: proc() {
	DOCS :: 40
	fmt.println(`  "texts": [`)
	for doc in 0 ..< DOCS {
		writers: [3]zsp.Text
		all: [dynamic]zsp.Cell
		clock: u64
		for _ in 0 ..< 120 {
			t := &writers[rand.int_max(3)]
			n := zsp.text_len(t)
			switch r := rand.int_max(10); {
			case r < 5:
				word: [4]byte
				for &b in word {
					b = 'a' + byte(rand.int_max(26))
				}
				zsp.text_insert(t, rand.int_max(n + 1), word[:1 + rand.int_max(4)], rand.uint64() | 1)
			case r < 6:
				if n > 0 {
					pos := rand.int_max(n)
					zsp.text_delete(t, pos, min(1 + rand.int_max(5), n - pos), rand.uint64() | 1)
				}
			case r < 7:
				piece, offset, bytes := zsp.text_flush(t)
				for &o in writers {
					if &o != t && piece != 0 && rand.int_max(2) == 0 {
						zsp.text_live(&o, piece, offset, bytes)
					}
				}
			case r < 8:
				clock += 1
				stamp := zsp.Stamp{clock, rand.uint64()}
				if body, ok := zsp.text_close(t, stamp); ok {
					append(&all, zsp.Cell{{1, 1}, zsp.DATA, .Piece, stamp, body})
				}
			case:
				if len(all) > 0 {
					c := rand.choice(all[:])
					zsp.text_apply(t, &c)
				}
			}
		}
		for &t in writers {
			clock += 1
			stamp := zsp.Stamp{clock, rand.uint64()}
			if body, ok := zsp.text_close(&t, stamp); ok {
				append(&all, zsp.Cell{{1, 1}, zsp.DATA, .Piece, stamp, body})
			}
		}
		if doc % 3 == 0 {
			// Pieces by someone who minds nothing: neighbours in any order, and of any piece. They come to the
			// same in any order.
			ids: [dynamic]u64
			for c in all {
				append(&ids, zsp.get_u64(c.body))
			}
			so_far: zsp.Text
			for &c in all {
				zsp.text_apply(&so_far, &c)
			}
			for _ in 0 ..< 40 {
				clock += 1
				id := rand.uint64() | 1
				w: [dynamic]byte
				zsp.write_u64(&w, id)
				for _ in 0 ..< 2 {
					append(&w, 1) // insert, between two of whatever there is
					for _ in 0 ..< 2 {
						append(&w, 2)
						zsp.write_u64(&w, rand.choice(ids[:]))
						zsp.write_varint(&w, u64(rand.int_max(3)))
					}
					zsp.write_bytes(&w, {'A' + byte(rand.int_max(26)), 'Z'})
				}
				c := zsp.Cell{{1, 1}, zsp.DATA, .Piece, {clock, rand.uint64()}, w[:]}
				if zsp.text_apply(&so_far, &c) != .Changed {
					zsp.text_destroy(&so_far) // it speaks of what there is not: begin again without it
					for &d in all {
						zsp.text_apply(&so_far, &d)
					}
					continue
				}
				append(&all, c)
				append(&ids, id)
			}
		}
		if doc == DOCS - 1 {
			// And a tree as deep and as wide as someone cares to make it: each before the last, or after the first.
			clear(&all)
			first, last: u64
			for i in 0 ..< 400 {
				clock += 1
				id := rand.uint64() | 1
				w: [dynamic]byte
				zsp.write_u64(&w, id)
				append(&w, 1)
				ref :: proc(w: ^[dynamic]byte, id: u64) {
					append(w, 2)
					zsp.write_u64(w, id)
					zsp.write_varint(w, 0)
				}
				switch {
				case i == 0:
					append(&w, 0, 0)
					first = id
				case i % 2 == 0:
					append(&w, 0)
					ref(&w, last)
				case:
					ref(&w, first)
					append(&w, 0)
				}
				zsp.write_bytes(&w, {'a' + byte(rand.int_max(26))})
				append(&all, zsp.Cell{{1, 1}, zsp.DATA, .Piece, {clock, rand.uint64()}, w[:]})
				if i % 2 == 0 {
					last = id
				}
			}
		}
		if doc % 2 == 0 && len(all) > 4 {
			n := len(all) / 2
			bundle := zsp.text_bundle(all[:n])
			clock += 1
			bundle.stamp = {clock, rand.uint64()}
			remove_range(&all, 0, n)
			append(&all, bundle)
		}
		if doc == 0 {
			first_text = all[:] // kept, for what is refused
		}
		result: zsp.Text
		for &c in all {
			zsp.text_apply(&result, &c)
		}
		w: [dynamic]byte
		zsp.text_read(&result, &w)
		fmt.print(`    {"cells": [`)
		for c, i in all {
			s: [16]byte
			zsp.put_u64(s[:], c.stamp.time)
			zsp.put_u64(s[8:], c.stamp.salt)
			fmt.printf(`%s{{"kind": %d, "stamp": "%s", "body": "%s"}}`, ", " if i > 0 else "", int(c.kind), h(s[:]), h(c.body))
		}
		fmt.printfln(`], "text": "%s"}}%s`, string(w[:]), "," if doc + 1 < DOCS else "")
	}
	fmt.println("  ],")
}

first_text: []zsp.Cell // the first text's cells

// What every implementation refuses: varints beyond 2^64 - 1, or of more than ten bytes, and keys of more than 40 bytes,
// rather than taking each for something else; and so a text's operation that says such a varint, which every one takes
// for nonsense, and its piece as waiting, rather than any reading it as a number it is not.
refused :: proc() {
	fmt.println(`  "varints_refused": ["80808080808080808002", "ffffffffffffffffff7f", "8080808080808080808001"],`)
	key: [42]byte
	key[0] = 41
	for &b in key[1:] {
		b = 0x11
	}
	fmt.printfln(`  "keys_refused": ["%s"],`, h(key[:]))
	// The first text, its first cell's first reference's offset, 0, said as varints every implementation must refuse in a
	// text op: 2^64 (ten bytes with tenth byte > 1) and 2^53 (above both JS/Luau safe integers and text's 2^30 bound).
	bad_offsets := [][]byte {
		{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02}, // 2^64
		{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x10},             // 2^53
	}
	fmt.print(`  "texts_refused_op": [`)
	for big, case_i in bad_offsets {
		cells := make([]zsp.Cell, len(first_text))
		copy(cells, first_text)
		body := cells[0].body
		assert(body[8] == 1 && body[9] == 2 && body[18] == 0, "the first text's first cell begins otherwise than it did")
		w: [dynamic]byte
		append(&w, ..body[:18])
		append(&w, ..big)
		append(&w, ..body[19:])
		cells[0].body = w[:]
		result: zsp.Text
		for &c in cells {
			zsp.text_apply(&result, &c)
		}
		read: [dynamic]byte
		zsp.text_read(&result, &read)
		fmt.printf(`%s{{"cells": [`, ", " if case_i > 0 else "")
		for c, i in cells {
			st: [16]byte
			zsp.put_u64(st[:], c.stamp.time)
			zsp.put_u64(st[8:], c.stamp.salt)
			fmt.printf(`%s{{"kind": %d, "stamp": "%s", "body": "%s"}}`, ", " if i > 0 else "", int(c.kind), h(st[:]), h(c.body))
		}
		fmt.printf(`], "text": "%s", "waiting": %d}}`, string(read[:]), len(result.waiting))
	}
	fmt.println("],")
}

// A link's data frames, each with what it encodes (§14), one sealed packet carrying them, and the header that begins a stream.
links :: proc() {
	Frame :: struct {
		name:  string,
		bytes: []byte,
	}
	f :: proc(parts: ..[]byte) -> []byte {
		w: [dynamic]byte
		for p in parts {
			append(&w, ..p)
		}
		return w[:]
	}
	v :: proc(n: u64) -> []byte {
		w: [dynamic]byte
		zsp.write_varint(&w, n)
		return w[:]
	}
	b :: proc(bytes: string) -> []byte {
		w: [dynamic]byte
		zsp.write_bytes(&w, transmute([]byte)bytes)
		return w[:]
	}
	frames := []Frame {
		{"ping", {1}},
		// Packets 100 and 98…99 seen, 40 µs after 100 came; 97 not, nor 95…96 seen: gap 1, run 2, then the end.
		{"ack 100, 98-99 behind a gap of none; then 95-96 after a gap of 1; delay 40", f({2}, v(100), v(40), v(3), v(1), v(2), v(0))},
		{"stream 4 at 1000: hello", f({3}, v(4), v(1000), b("hello"))},
		{"datagram: hi", f({4}, b("hi"))},
		{"close", {5}},
		{"fin 3 at 7: bye", f({6}, v(3), v(7), b("bye"))},
		{"reset 4 at 4096", f({7}, v(4), v(4096))},
		{"stop 5", f({8}, v(5))},
		{"window 0 to 524288", f({9}, v(0), v(524288))},
		{"limit 2097152, 300 streams", f({10}, v(2097152), v(300))},
		{"header: urgency 1, after 300", f({1}, v(300))},
	}
	fmt.println(`  "link_frames": [`)
	for fr, i in frames {
		fmt.printfln(`    {{"frame": "%s", "bytes": "%s"}}%s`, fr.name, h(fr.bytes), "," if i + 1 < len(frames) else "")
	}
	fmt.println("  ],")
	// The packet: type, receiver (little-endian), counter (little-endian), then the frames sealed with that counter as
	// the nonce, the 13 bytes before them associated data.
	c: zsp.Channel
	c.send = key_of(60)
	plain := f(frames[2].bytes, frames[0].bytes)
	packet := make([]byte, 13 + len(plain) + zsp.TAG)
	packet[0] = 0x43
	endian.unchecked_put_u32le(packet[1:], 0xdecafbad)
	endian.unchecked_put_u64le(packet[5:], 77)
	copy(packet[13:], plain)
	zsp.channel_seal_in_place(&c, 77, packet[13:], packet[:13])
	fmt.printfln(`  "link_packet": {{"key": "%s", "receiver": "decafbad", "counter": 77, "frames": "%s", "packet": "%s"}},`, h(c.send[:]), h(plain), h(packet))
}

// A local client's Call (§12), which says how urgent it is, and a Flow: frames as a pipe carries them.
calls :: proc() {
	device := key_of(70)
	call := make([dynamic]byte)
	at := zsp.frame_begin(&call, .Call)
	zsp.write_varint(&call, 1)
	append(&call, ..device[:])
	zsp.write_varint(&call, 300)
	zsp.write_bytes(&call, transmute([]byte)string("echo"))
	zsp.write_bytes(&call, nil)
	zsp.write_u8(&call, 1)
	append(&call, "hi")
	zsp.frame_end(&call, at)
	credit := make([dynamic]byte)
	at = zsp.frame_begin(&credit, .Flow)
	zsp.write_varint(&credit, 1 << 1 | 1)
	zsp.write_u8(&credit, u8(zsp.Flow.Credit))
	zsp.write_varint(&credit, 65536)
	zsp.frame_end(&credit, at)
	fmt.printfln(`  "local_call": {{"id": 1, "device": "%s", "scope": 300, "method": "echo", "for": "", "urgency": 1, "first": "6869", "frame": "%s"}},`, h(device[:]), h(call[:]))
	fmt.printfln(`  "credit": {{"id": 1, "callee": true, "bytes": 65536, "frame": "%s"}},`, h(credit[:]))
}

// Strict RFC 8259 JSON path extraction, held to JSON.parse (web/test/vectors.ts).
json_cases :: proc() {
	Case :: struct {
		name:  string,
		path:  string,
		input: []byte,
	}
	s :: proc(text: string) -> []byte {
		return transmute([]byte)text
	}
	cases := []Case{
		// Repro cases
		{"plain number", "a", s(`{"a":1}`)},
		{"dup key last wins (2)", "a", s(`{"a":1,"a":2}`)},
		{"dup key last wins (1)", "a", s(`{"a":2,"a":1}`)},
		{"missing comma in object", "a", s(`{"a":1 "b":3}`)},
		{"trailing garbage", "a", s(`{"a":1} xyz`)},
		{"leading zero", "a", s(`{"a":01}`)},
		{"leading plus", "a", s(`{"a":+1}`)},
		{"trailing comma in object", "a", s(`{"a":1,}`)},
		{"hex number", "a", s(`{"a":0x1}`)},
		// Duplicate keys
		{"escaped dup key first", "a", s(`{"\u0061":1,"a":2}`)},
		{"escaped dup key second", "a", s(`{"a":1,"\u0061":2}`)},
		{"nested dup drops old subtree", "a.b", s(`{"a":{"b":1},"a":{"c":2}}`)},
		{"nested dup replaces value", "a.b", s(`{"a":{"b":1},"a":{"b":2}}`)},
		{"dup inside array objects", "a", s(`[{"a":1,"a":2},{"a":3,"a":4}]`)},
		{"outer dup replaces array", "a.b", s(`{"a":[{"b":1,"b":2},{"b":3}],"a":[{"b":4}]}`)},
		{"dup changes type", "a", s(`{"a":1,"x":9,"a":"two"}`)},
		{"dup overwritten by lone surrogate", "a", s(`{"a":"ok","a":"\ud800"}`)},
		{"lone surrogate overwritten by ok", "a", s(`{"a":"\ud800","a":"ok"}`)},
		// Lone surrogates and valid surrogate pairs
		{"lone high surrogate", "a", s(`{"a":"\ud800"}`)},
		{"lone low surrogate", "a", s(`{"a":"\udfff"}`)},
		{"lone surrogate in string", "a", s(`{"a":"hi\ud800there"}`)},
		{"lone high before valid pair", "a", s(`{"a":"\ud800\ud83d\ude00"}`)},
		{"sibling of lone surrogate", "b", s(`{"a":"\ud800","b":1}`)},
		{"sibling of lone surrogate key", "a", s(`{"\ud800":1,"a":2}`)},
		{"valid surrogate pair", "a", s(`{"a":"\ud83d\ude00"}`)},
		// Escapes and UTF-8
		{"all valid escapes", "a", s(`{"a":"\u0000\b\f\n\r\t\"\\\/"}`)},
		{"valid multibyte utf8", "a", s(`{"a":"café € 😀"}`)},
		{"del char in string", "a", {'{', '"', 'a', '"', ':', '"', 0x7f, '"', '}'}},
		{"unknown escape \\a", "a", s(`{"a":"\a"}`)},
		{"unknown escape single quote", "a", s(`{"a":"\'"}`)},
		{"unknown escape \\x", "a", s(`{"a":"\x41"}`)},
		{"unknown escape \\0", "a", s(`{"a":"\0"}`)},
		{"truncated \\u", "a", s(`{"a":"\u123"}`)},
		{"bad hex in \\u", "a", s(`{"a":"\u123g"}`)},
		{"plus in \\u", "a", s(`{"a":"\u+041"}`)},
		{"underscore in \\u", "a", s(`{"a":"\u_041"}`)},
		{"unknown escape in sibling", "a", s(`{"a":1,"x":"\a"}`)},
		{"unknown escape in key", "a", s(`{"\a":1,"a":1}`)},
		{"raw nul in string", "a", {'{', '"', 'a', '"', ':', '"', 0x00, '"', '}'}},
		{"raw lf in string", "a", {'{', '"', 'a', '"', ':', '"', '\n', '"', '}'}},
		{"raw tab in string", "a", {'{', '"', 'a', '"', ':', '"', '\t', '"', '}'}},
		{"raw 0x1f in string", "a", {'{', '"', 'a', '"', ':', '"', 0x1f, '"', '}'}},
		{"raw ctrl in sibling", "a", {'{', '"', 'a', '"', ':', '1', ',', '"', 'x', '"', ':', '"', 0x01, '"', '}'}},
		{"invalid utf8 0xff", "a", {'{', '"', 'a', '"', ':', '"', 0xff, '"', '}'}},
		{"invalid utf8 0x80", "a", {'{', '"', 'a', '"', ':', '"', 0x80, '"', '}'}},
		{"overlong utf8 2-byte", "a", {'{', '"', 'a', '"', ':', '"', 0xc0, 0xaf, '"', '}'}},
		{"overlong utf8 3-byte", "a", {'{', '"', 'a', '"', ':', '"', 0xe0, 0x80, 0xaf, '"', '}'}},
		{"raw utf8 surrogate", "a", {'{', '"', 'a', '"', ':', '"', 0xed, 0xa0, 0x80, '"', '}'}},
		{"utf8 above 0x10ffff", "a", {'{', '"', 'a', '"', ':', '"', 0xf4, 0x90, 0x80, 0x80, '"', '}'}},
		{"truncated utf8", "a", {'{', '"', 'a', '"', ':', '"', 0xe2, 0x82, '"', '}'}},
		{"invalid utf8 in sibling", "a", {'{', '"', 'a', '"', ':', '1', ',', '"', 'x', '"', ':', '"', 0xff, '"', '}'}},
		{"invalid utf8 in key", "a", {'{', '"', 0xff, '"', ':', '0', ',', '"', 'a', '"', ':', '1', '}'}},
		// Numbers
		{"valid numbers", "a", s(" \t\n\r{\"a\" : [0, -0, 1.5, -2e+3, 3E-1, 1e309, -1e309, 1e-400, 1e99999999999999999999, 0e99999999999999999999, 9007199254740993]} \r\n")},
		{"negative leading zero", "a", s(`{"a":-01}`)},
		{"double zero", "a", s(`{"a":00}`)},
		{"leading dot", "a", s(`{"a":.5}`)},
		{"negative leading dot", "a", s(`{"a":-.5}`)},
		{"trailing dot", "a", s(`{"a":1.}`)},
		{"dot before exp", "a", s(`{"a":1.e5}`)},
		{"empty exp", "a", s(`{"a":1e}`)},
		{"sign only exp", "a", s(`{"a":1e+}`)},
		{"bare minus", "a", s(`{"a":-}`)},
		{"underscore number", "a", s(`{"a":1_000}`)},
		{"NaN", "a", s(`{"a":NaN}`)},
		{"Infinity", "a", s(`{"a":Infinity}`)},
		{"invalid number in sibling", "a", s(`{"a":1,"x":01}`)},
		// Grammar, containers, whitespace, literals, prototype keys
		{"leading comma object", "a", s(`{,"a":1}`)},
		{"double comma object", "a", s(`{"a":1,,"b":2}`)},
		{"missing comma array", "a", s(`{"a":[1 2]}`)},
		{"trailing comma array", "a", s(`{"a":[1,]}`)},
		{"leading comma array", "a", s(`{"a":[,1]}`)},
		{"double comma array", "a", s(`{"a":[1,,2]}`)},
		{"unclosed object", "a", s(`{"a":1`)},
		{"unclosed array", "a", s(`{"a":[1`)},
		{"mismatched bracket", "a", s(`{"a":[1}`)},
		{"unquoted key", "a", s(`{a:1}`)},
		{"missing colon", "a", s(`{"a" 1}`)},
		{"missing value", "a", s(`{"a":}`)},
		{"extra closing brace", "a", s(`{"a":1}}`)},
		{"utf8 bom", "a", {0xef, 0xbb, 0xbf, '{', '"', 'a', '"', ':', '1', '}'}},
		{"vertical tab ws", "a", {'\v', '{', '"', 'a', '"', ':', '1', '}'}},
		{"form feed ws", "a", {'\f', '{', '"', 'a', '"', ':', '1', '}'}},
		{"nbsp ws", "a", {0xc2, 0xa0, '{', '"', 'a', '"', ':', '1', '}'}},
		{"bools and null", "a", s(`{"a":[true,false,null]}`)},
		{"invalid literal True", "a", s(`{"a":True}`)},
		{"invalid literal tru", "a", s(`{"a":tru}`)},
		{"invalid literal truee", "a", s(`{"a":truee}`)},
		{"invalid literal in sibling", "a", s(`{"a":1,"x":tru}`)},
		{"empty input", "a", s(``)},
		{"whitespace only", "a", s(`   `)},
		{"proto key", "__proto__", s(`{"__proto__":1,"toString":2}`)},
		{"missing constructor key", "constructor", s(`{"a":1}`)},
	}
	fmt.println(`  "json": [`)
	for tc, i in cases {
		out := make([dynamic]string, context.temp_allocator)
		find.json_each(tc.input, tc.path, proc(data: rawptr, kind: find.Json, raw: []byte, _: ^find.Column) {
			out := (^[dynamic]string)(data)
			#partial switch kind {
			case .String:
				text := find.json_unescape(raw)
				append(out, fmt.tprintf(`{{"kind": "string", "value": "%s"}}`, h(text)))
			case .Number:
				if v, ok := find.json_number_f64(raw); ok {
					if v == 0 {
						v = 0 // normalize -0 to +0, matching number_key
					}
					buf: [8]byte
					zsp.put_u64(buf[:], transmute(u64)v)
					append(out, fmt.tprintf(`{{"kind": "number", "value": "%s"}}`, h(buf[:])))
				}
			case .True:
				append(out, `{"kind": "bool", "value": true}`)
			case .False:
				append(out, `{"kind": "bool", "value": false}`)
			case .Null:
				append(out, `{"kind": "null"}`)
			}
		}, &out, nil)
		fmt.printf(`    {{"name": %q, "path": %q, "input": "%s", "values": [`, tc.name, tc.path, h(tc.input))
		for v, j in out {
			fmt.printf("%s%s", ", " if j > 0 else "", v)
		}
		fmt.printfln("]}}%s", "," if i + 1 < len(cases) else "")
		free_all(context.temp_allocator)
	}
	fmt.println("  ],")
}
