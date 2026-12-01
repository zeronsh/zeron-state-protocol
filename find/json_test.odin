#+build !js
package find

import "core:math"
import "core:testing"
import "../zsp"

// Repro from audit #3: Range(Number, slot 21, path "a") from 1 to 1 must not match duplicate keys where the last
// wins, missing commas, trailing garbage, leading zeros, leading +, hex, or trailing commas.
@(test)
json_range_repro_matches_json_parse :: proc(t: ^testing.T) {
	w: World
	world_make(t, &w)
	defer world_destroy(&w)
	f: Finder
	pages: Memory_Disk
	finder_open(&f, &w.node, memory_disk(&pages), w.secret)
	f.settled, f.pace = true, false
	c := client_open(&w, &f)
	defer {
		zsp.session_close(c.session)
		finder_close(&f)
		client_free(&c)
		memory_disk_destroy(&pages)
	}

	Case :: struct {
		doc:   string,
		match: bool,
	}
	cases := []Case{
		{`{"a":1,"a":2}`, false},
		{`{"a":1 "b":3}`, false},
		{`{"a":1} xyz`, false},
		{`{"a":01}`, false},
		{`{"a":+1}`, false},
		{`{"a":1,}`, false},
		{`{"a":0x1}`, false},
		{`{"a":1,"x":01}`, false},
		{`{"a":1,"x":"\a"}`, false},
		{`{"a":2,"a":1}`, true},
		{`{"a":1}`, true},
	}

	ids := make([]zsp.Id, len(cases), context.temp_allocator)
	for tc, i in cases {
		id := zsp.node_id(&w.node, 1)
		ids[i] = id
		place := make([]byte, 24, context.temp_allocator)
		l := list_of(1, 0)
		zsp.put_u64(place, l[0])
		zsp.put_u64(place[8:], l[1])
		zsp.put_u64(place[16:], u64(i))
		testing.expect(t, zsp.node_write(&w.node, {
			{row = id, slot = 1, kind = .Place, stamp = zsp.node_stamp(&w.node), body = place},
			{row = id, slot = 21, kind = .Value, stamp = zsp.node_stamp(&w.node), body = transmute([]byte)tc.doc},
		}))
	}

	// Range(Number, slot 21, path "a") from 1 to 1 (inclusive both ends).
	q := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&q, 1)
	append(&q, u8(Op.Range), u8(Kind.Number), 21)
	zsp.write_bytes(&q, transmute([]byte)string("a"))
	append(&q, 15) // has_lo | has_hi | lo_in | hi_in
	one: [8]byte
	zsp.put_u64(one[:], transmute(u64)f64(1))
	zsp.write_bytes(&q, one[:])
	zsp.write_bytes(&q, one[:])
	append(&q, 0, 0, 0)
	zsp.write_varint(&q, 100)
	append(&q, 0)

	client_ask(t, &c, 1, q[:])
	for !finder_run(&f, 1 << 16) {
	}
	client_hear(t, &c)

	a := c.answers[1]
	testing.expectf(t, a.flags & 4 == 0, "query failed with flags %x", a.flags)
	for tc, i in cases {
		got := false
		for id in a.ids {
			if id == ids[i] {
				got = true
				break
			}
		}
		testing.expectf(t, got == tc.match, "doc %q: matched=%v, want %v", tc.doc, got, tc.match)
	}
}

// Strict RFC 8259 grammar, UTF-8 validation, duplicate key resolution, and lone surrogate handling.
@(test)
json_strict_rfc8259 :: proc(t: ^testing.T) {
	Hit :: struct {
		kind: Json,
		text: string,
		num:  f64,
		b:    bool,
	}
	collect :: proc(doc: []byte, path: string) -> []Hit {
		hits := make([dynamic]Hit, context.temp_allocator)
		json_each(doc, path, proc(data: rawptr, kind: Json, raw: []byte, _: ^Column) {
			hits := (^[dynamic]Hit)(data)
			#partial switch kind {
			case .String:
				text := json_unescape(raw)
				append(hits, Hit{kind = .String, text = string(text)})
			case .Number:
				if v, ok := json_number_f64(raw); ok {
					append(hits, Hit{kind = .Number, num = v})
				}
			case .True:
				append(hits, Hit{kind = .True, b = true})
			case .False:
				append(hits, Hit{kind = .False, b = false})
			case .Null:
				append(hits, Hit{kind = .Null})
			}
		}, &hits, nil)
		return hits[:]
	}

	// Invalid documents must match nothing (even if path "a" came before the invalid part).
	invalid := [][]byte{
		transmute([]byte)string(``),
		transmute([]byte)string(`   `),
		transmute([]byte)string(`{"a":1 "b":3}`),
		transmute([]byte)string(`{"a":1} xyz`),
		transmute([]byte)string(`{"a":1}}`),
		transmute([]byte)string(`{"a":1,}`),
		transmute([]byte)string(`{,"a":1}`),
		transmute([]byte)string(`{"a":1,,"b":2}`),
		transmute([]byte)string(`{"a":[1 2]}`),
		transmute([]byte)string(`{"a":[1,]}`),
		transmute([]byte)string(`{"a":[,1]}`),
		transmute([]byte)string(`{"a":[1,,2]}`),
		transmute([]byte)string(`{"a":1`),
		transmute([]byte)string(`{"a":[1`),
		transmute([]byte)string(`{"a":[1}`),
		transmute([]byte)string(`{a:1}`),
		transmute([]byte)string(`{"a" 1}`),
		transmute([]byte)string(`{"a":}`),
		transmute([]byte)string(`{"a":01}`),
		transmute([]byte)string(`{"a":-01}`),
		transmute([]byte)string(`{"a":00}`),
		transmute([]byte)string(`{"a":+1}`),
		transmute([]byte)string(`{"a":+0}`),
		transmute([]byte)string(`{"a":.5}`),
		transmute([]byte)string(`{"a":-.5}`),
		transmute([]byte)string(`{"a":1.}`),
		transmute([]byte)string(`{"a":1.e5}`),
		transmute([]byte)string(`{"a":1e}`),
		transmute([]byte)string(`{"a":1e+}`),
		transmute([]byte)string(`{"a":1e-}`),
		transmute([]byte)string(`{"a":-}`),
		transmute([]byte)string(`{"a":0x1}`),
		transmute([]byte)string(`{"a":1_000}`),
		transmute([]byte)string(`{"a":NaN}`),
		transmute([]byte)string(`{"a":Infinity}`),
		transmute([]byte)string(`{"a":-Infinity}`),
		transmute([]byte)string(`{"a":True}`),
		transmute([]byte)string(`{"a":FALSE}`),
		transmute([]byte)string(`{"a":Null}`),
		transmute([]byte)string(`{"a":tru}`),
		transmute([]byte)string(`{"a":truee}`),
		transmute([]byte)string(`{"a":undefined}`),
		transmute([]byte)string(`{"a":1,"x":01}`),
		transmute([]byte)string(`{"a":1,"x":tru}`),
		transmute([]byte)string(`{"a":"\a"}`),
		transmute([]byte)string(`{"a":"\'"}`),
		transmute([]byte)string(`{"a":"\x41"}`),
		transmute([]byte)string(`{"a":"\0"}`),
		transmute([]byte)string(`{"a":"\u123"}`),
		transmute([]byte)string(`{"a":"\u123g"}`),
		transmute([]byte)string(`{"a":"\u+041"}`),
		transmute([]byte)string(`{"a":"\u_041"}`),
		transmute([]byte)string(`{"a":1,"x":"\a"}`),
		transmute([]byte)string(`{"\a":1,"a":1}`),
		// Raw control characters inside strings (< 0x20)
		{'{', '"', 'a', '"', ':', '"', 0x00, '"', '}'},
		{'{', '"', 'a', '"', ':', '"', '\n', '"', '}'},
		{'{', '"', 'a', '"', ':', '"', '\t', '"', '}'},
		{'{', '"', 'a', '"', ':', '"', 0x1f, '"', '}'},
		{'{', '"', 'a', '"', ':', '1', ',', '"', 'x', '"', ':', '"', 0x01, '"', '}'},
		// Non-RFC-8259 whitespace (BOM, \v, \f)
		{0xef, 0xbb, 0xbf, '{', '"', 'a', '"', ':', '1', '}'},
		{'\v', '{', '"', 'a', '"', ':', '1', '}'},
		{'\f', '{', '"', 'a', '"', ':', '1', '}'},
		// Invalid UTF-8 inside matched string, unmatched string, and object key
		{'{', '"', 'a', '"', ':', '"', 0xff, '"', '}'},
		{'{', '"', 'a', '"', ':', '"', 0x80, '"', '}'},
		{'{', '"', 'a', '"', ':', '"', 0xc0, 0xaf, '"', '}'},
		{'{', '"', 'a', '"', ':', '"', 0xe0, 0x80, 0xaf, '"', '}'},
		{'{', '"', 'a', '"', ':', '"', 0xed, 0xa0, 0x80, '"', '}'}, // UTF-8 encoded surrogate U+D800
		{'{', '"', 'a', '"', ':', '"', 0xf4, 0x90, 0x80, 0x80, '"', '}'}, // > U+10FFFF
		{'{', '"', 'a', '"', ':', '"', 0xe2, 0x82, '"', '}'}, // truncated 3-byte
		{'{', '"', 'a', '"', ':', '1', ',', '"', 'x', '"', ':', '"', 0xff, '"', '}'},
		{'{', '"', 0xff, '"', ':', '0', ',', '"', 'a', '"', ':', '1', '}'},
	}
	for doc in invalid {
		got := collect(doc, "a")
		testing.expectf(t, len(got) == 0, "invalid doc %x produced %d hits, want 0", doc, len(got))
	}

	// Duplicate keys: last wins.
	{
		got := collect(transmute([]byte)string(`{"a":1,"a":2}`), "a")
		testing.expectf(t, len(got) == 1 && got[0].kind == .Number && got[0].num == 2, `{"a":1,"a":2} => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"\u0061":1,"a":2}`), "a")
		testing.expectf(t, len(got) == 1 && got[0].kind == .Number && got[0].num == 2, `{"\u0061":1,"a":2} => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":1,"\u0061":2}`), "a")
		testing.expectf(t, len(got) == 1 && got[0].kind == .Number && got[0].num == 2, `{"a":1,"\u0061":2} => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":{"b":1},"a":{"c":2}}`), "a.b")
		testing.expectf(t, len(got) == 0, `{"a":{"b":1},"a":{"c":2}} at a.b => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":{"b":1},"a":{"b":2}}`), "a.b")
		testing.expectf(t, len(got) == 1 && got[0].kind == .Number && got[0].num == 2, `{"a":{"b":1},"a":{"b":2}} at a.b => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`[{"a":1,"a":2},{"a":3,"a":4}]`), "a")
		testing.expectf(t, len(got) == 2 && got[0].num == 2 && got[1].num == 4, `array of dup objects => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":[{"b":1,"b":2},{"b":3}],"a":[{"b":4}]}`), "a.b")
		testing.expectf(t, len(got) == 1 && got[0].num == 4, `outer dup replaces array => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":"ok","a":"\ud800"}`), "a")
		testing.expectf(t, len(got) == 0, `dup overwritten by lone surrogate => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":"\ud800","a":"ok"}`), "a")
		testing.expectf(t, len(got) == 1 && got[0].kind == .String && got[0].text == "ok", `lone surrogate overwritten by ok => %v`, got)
	}

	// Lone surrogates: valid JSON, match nothing at their own path, do not break sibling paths.
	for doc in ([]string{`{"a":"\ud800"}`, `{"a":"\udfff"}`, `{"a":"hi\ud800there"}`, `{"a":"\ud800\ud83d\ude00"}`}) {
		got := collect(transmute([]byte)doc, "a")
		testing.expectf(t, len(got) == 0, "lone surrogate %s => %v", doc, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":"\ud800","b":1}`), "b")
		testing.expectf(t, len(got) == 1 && got[0].kind == .Number && got[0].num == 1, `sibling of lone surrogate => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"\ud800":1,"a":2}`), "a")
		testing.expectf(t, len(got) == 1 && got[0].kind == .Number && got[0].num == 2, `sibling of lone surrogate key => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":"\ud83d\ude00"}`), "a")
		testing.expectf(t, len(got) == 1 && got[0].kind == .String && got[0].text == "😀", `valid surrogate pair => %v`, got)
	}
	{
		got := collect(transmute([]byte)string(`{"a":"\u0000\b\f\n\r\t\"\\\/"}`), "a")
		testing.expectf(t, len(got) == 1 && got[0].kind == .String && got[0].text == "\x00\b\f\n\r\t\"\\/", `all valid escapes => %v`, got)
	}

	// Valid numbers including exponent, negative zero, underflow, and overflow to ±Inf.
	{
		got := collect(transmute([]byte)string(" \t\n\r{\"a\" : [0, -0, 1.5, -2e+3, 3E-1, 1e309, -1e309, 1e-400, 1e99999999999999999999, 0e99999999999999999999]} \r\n"), "a")
		testing.expectf(t, len(got) == 10, "valid numbers count = %d, want 10 (%v)", len(got), got)
		if len(got) == 10 {
			testing.expect(t, got[0].num == 0 && got[1].num == 0 && got[2].num == 1.5 && got[3].num == -2000 && got[4].num == 0.3)
			testing.expect(t, math.is_inf(got[5].num, 1) && math.is_inf(got[6].num, -1) && got[7].num == 0)
			testing.expect(t, math.is_inf(got[8].num, 1) && got[9].num == 0)
		}
	}
}
