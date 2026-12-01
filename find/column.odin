package find

import "core:math"
import "core:slice"
import "core:strconv"
import "core:unicode/utf8"
import "../zsp"

// What can be asked about: a slot read some way, or something true of every row.

Kind :: enum u8 {
	Bytes    = 1, // compared as they are
	Fold     = 2, // as text, without case or marks
	Number   = 3, // eight bytes, big-endian, or a number in JSON
	Bool     = 4,
	Id       = 5, // of another row
	Words    = 6, // text, to be searched
	Created  = 7, // seconds, from the row's id
	Modified = 8, // seconds, from its latest stamp
	Order    = 9, // its place in a list
	Author   = 10, // whose what is in a slot is: whom those who wrote it go by
}

// A path reaches into JSON: names with dots between. An array along the way stands for all it holds.
Column :: struct {
	kind: Kind,
	slot: zsp.Slot,
	path: string,
	list: zsp.List, // of Order
}

@(require_results)
column_same :: proc(a, b: ^Column) -> bool {
	return a.kind == b.kind && a.slot == b.slot && a.path == b.path && a.list == b.list
}

@(require_results)
column_sorted :: proc(k: Kind) -> bool {
	return k != .Words
}

Value :: struct {
	key:  Key,
	rest: u64, // 0 if that is all there is of it; or else, a hash of the whole; or SEVERAL, of which one or more are longer
}

SEVERAL :: 1

// Whether a column's keys may be only how its values begin.
@(private)
kind_long :: proc(k: Kind) -> bool {
	return k == .Bytes || k == .Fold || k == .Author
}

// Whether what changed in a slot may change a column.
@(private)
column_reads :: proc(c: ^Column, slot: zsp.Slot) -> bool {
	switch c.kind {
	case .Bytes, .Fold, .Number, .Bool, .Id, .Words, .Author:
		return c.slot == slot
	case .Modified:
		return true
	case .Created:
		return false
	case .Order:
		return slot < zsp.DATA
	}
	return false
}

// A row's cells, opened as they are asked for. Temporary memory.
Row :: struct {
	n:     ^zsp.Node,
	x:     ^Index, // which may have some of it open
	id:    zsp.Id,
	slots: [8]struct {
		slot:  zsp.Slot,
		bytes: []byte,
		have:  bool,
	}, // lately read
	next:  int,
	new:   ^Arrived, // pieces that have come since it was last read, where that is known
}

// What a slot holds, as bytes: a value, or a text as it stands. Temporary memory.
row_slot :: proc(r: ^Row, slot: zsp.Slot) -> (bytes: []byte, have: bool) {
	for &s in r.slots[:min(r.next, len(r.slots))] {
		if s.slot == slot {
			return s.bytes, s.have
		}
	}
	if r.x != nil {
		if hot := hot_find(r.x, r.id, slot); hot != nil && hot.level {
			out := make([dynamic]byte, context.temp_allocator)
			zsp.text_read(&hot.text, &out)
			r.slots[r.next % len(r.slots)] = {slot, out[:], true}
			r.next += 1
			return out[:], true
		}
	}
	scan := zsp.row_scan(&r.n.store, r.id, slot, slot)
	only: zsp.Cell
	count := 0
	text: zsp.Text
	for c in zsp.row_next(&r.n.store, &scan) {
		c := c
		if !zsp.cell_open(r.n.keys, &r.n.roster, &c) {
			continue
		}
		count += 1
		if count == 1 {
			only = c
			continue
		}
		if count == 2 {
			zsp.text_apply(&text, &only)
		}
		zsp.text_apply(&text, &c)
	}
	switch {
	case count == 0:
	case count == 1 && only.kind == .Value:
		bytes, have = only.body, true
	case:
		if count == 1 {
			zsp.text_apply(&text, &only)
		}
		out := make([dynamic]byte, context.temp_allocator)
		zsp.text_read(&text, &out)
		bytes, have = out[:], true
	}
	zsp.text_destroy(&text)
	r.slots[r.next % len(r.slots)] = {slot, bytes, have}
	r.next += 1
	return
}

// Whom those who wrote what is in a slot go by, perhaps more than once. Temporary memory.
row_authors :: proc(r: ^Row, slot: zsp.Slot) -> [][]byte {
	out := make([dynamic][]byte, context.temp_allocator)
	scan := zsp.row_scan(&r.n.store, r.id, slot, slot)
	for c in zsp.row_next(&r.n.store, &scan) {
		c := c
		by: zsp.By
		if !zsp.cell_open(r.n.keys, &r.n.roster, &c, &by) {
			continue
		}
		_, subject, _ := zsp.cell_author(&r.n.roster, &c, by) or_continue
		if len(subject) > 0 {
			append(&out, slice.clone(subject, context.temp_allocator))
		}
	}
	return out[:]
}

// The values a row has in a column: none, one, or for what reaches into arrays any number. Ascending, each
// once. Temporary memory.
row_values :: proc(r: ^Row, c: ^Column) -> []Value {
	out := make([dynamic]Value, context.temp_allocator)
	switch c.kind {
	case .Created:
		append(&out, Value{key = number_key(f64(u32(r.id[0])))})
	case .Modified:
		latest: u64
		scan := zsp.row_scan(&r.n.store, r.id)
		for leaf in zsp.tree_next(&scan) {
			latest = max(latest, leaf.key[3])
		}
		append(&out, Value{key = number_key(f64(latest >> 16) / 1000)})
	case .Order:
		places := zsp.row_places(&r.n.store, r.id)
		for k in places.keys[:places.count] {
			if zsp.key_list(k) == c.list {
				append(&out, Value{key = {k[2], 0}})
			}
		}
	case .Words:
	case .Author:
		for subject in row_authors(r, c.slot) {
			append(&out, bytes_value(subject))
		}
	case .Bytes, .Fold, .Number, .Bool, .Id:
		bytes, have := row_slot(r, c.slot)
		if !have {
			return nil
		}
		if c.path == "" {
			value_add(&out, c.kind, bytes)
		} else {
			json_each(bytes, c.path, proc(data: rawptr, kind: Json, raw: []byte, c: ^Column) {
				json_value((^[dynamic]Value)(data), c.kind, kind, raw)
			}, &out, c)
		}
	}
	if len(out) > 1 {
		slice.sort_by(out[:], proc(a, b: Value) -> bool {return key_less(a.key, b.key)})
		n := 0
		for v in out {
			if n == 0 || out[n - 1].key != v.key {
				out[n] = v
				n += 1
			} else {
				out[n - 1].rest = v.rest if out[n - 1].rest == v.rest else SEVERAL
			}
		}
		resize(&out, n)
	}
	return out[:]
}

// What a value written by a client comes to. False when it is not one of its kind.
@(require_results)
value_key :: proc(kind: Kind, bytes: []byte) -> (v: Value, ok: bool) {
	switch kind {
	case .Bytes, .Author:
		v = bytes_value(bytes)
		return v, true
	case .Fold:
		folded := make([dynamic]byte, 0, len(bytes), context.temp_allocator)
		fold(bytes, &folded)
		v = bytes_value(folded[:])
		return v, true
	case .Number, .Created, .Modified:
		if len(bytes) == 8 {
			return {key = number_key(transmute(f64)zsp.get_u64(bytes))}, true
		}
	case .Bool:
		if len(bytes) == 1 {
			return {key = {1 if bytes[0] != 0 else 0, 0}}, true
		}
	case .Id:
		if len(bytes) == 16 {
			return {key = {zsp.get_u64(bytes), zsp.get_u64(bytes[8:])}}, true
		}
	case .Order:
		if len(bytes) == 8 {
			return {key = {zsp.get_u64(bytes), 0}}, true
		}
	case .Words:
	}
	return
}

@(private)
value_add :: proc(out: ^[dynamic]Value, kind: Kind, bytes: []byte) {
	if v, ok := value_key(kind, bytes); ok {
		append(out, v)
	}
}

// ---------------------------------------------------------------- JSON

Json :: enum u8 {
	String, // between its quotes, still escaped
	Number,
	True,
	False,
	Null,
	Object,
	Array,
}

// Calls `each` for every value a path reaches. What is not valid RFC 8259 JSON reaches nothing; where an object has
// duplicate keys, the last wins; a string containing a lone surrogate matches nothing at its path.
json_each :: proc(s: []byte, path: string, each: proc(data: rawptr, kind: Json, raw: []byte, c: ^Column), data: rawptr, c: ^Column) {
	j := Json_Reader{
		s    = s,
		hits = make([dynamic]Json_Hit, context.temp_allocator),
	}
	json_walk(&j, path, false, 0)
	if !j.bad && json_space(&j) == 0 {
		for hit in j.hits {
			each(data, hit.kind, hit.raw, c)
		}
	}
}

@(private)
Json_Hit :: struct {
	kind: Json,
	raw:  []byte,
}

@(private)
Json_Reader :: struct {
	s:    []byte,
	pos:  int,
	bad:  bool,
	hits: [dynamic]Json_Hit,
}

@(private)
json_space :: proc(j: ^Json_Reader) -> byte {
	for j.pos < len(j.s) {
		switch j.s[j.pos] {
		case ' ', '\t', '\n', '\r':
			j.pos += 1
		case:
			return j.s[j.pos]
		}
	}
	return 0
}

@(private)
json_hex4 :: proc(s: []byte) -> (r: rune, ok: bool) {
	if len(s) < 4 {
		return
	}
	v: rune
	for i in 0 ..< 4 {
		d: rune
		switch s[i] {
		case '0' ..= '9':
			d = rune(s[i] - '0')
		case 'a' ..= 'f':
			d = rune(s[i] - 'a' + 10)
		case 'A' ..= 'F':
			d = rune(s[i] - 'A' + 10)
		case:
			return 0, false
		}
		v = v << 4 | d
	}
	return v, true
}

@(private)
utf8_valid_len :: proc(s: []byte) -> int {
	if len(s) == 0 {
		return 0
	}
	b0 := s[0]
	switch {
	case b0 < 0x80:
		return 1
	case b0 >= 0xc2 && b0 <= 0xdf:
		if len(s) >= 2 && s[1] >= 0x80 && s[1] <= 0xbf {
			return 2
		}
	case b0 == 0xe0:
		if len(s) >= 3 && s[1] >= 0xa0 && s[1] <= 0xbf && s[2] >= 0x80 && s[2] <= 0xbf {
			return 3
		}
	case (b0 >= 0xe1 && b0 <= 0xec) || b0 == 0xee || b0 == 0xef:
		if len(s) >= 3 && s[1] >= 0x80 && s[1] <= 0xbf && s[2] >= 0x80 && s[2] <= 0xbf {
			return 3
		}
	case b0 == 0xed:
		if len(s) >= 3 && s[1] >= 0x80 && s[1] <= 0x9f && s[2] >= 0x80 && s[2] <= 0xbf {
			return 3
		}
	case b0 == 0xf0:
		if len(s) >= 4 && s[1] >= 0x90 && s[1] <= 0xbf && s[2] >= 0x80 && s[2] <= 0xbf && s[3] >= 0x80 && s[3] <= 0xbf {
			return 4
		}
	case b0 >= 0xf1 && b0 <= 0xf3:
		if len(s) >= 4 && s[1] >= 0x80 && s[1] <= 0xbf && s[2] >= 0x80 && s[2] <= 0xbf && s[3] >= 0x80 && s[3] <= 0xbf {
			return 4
		}
	case b0 == 0xf4:
		if len(s) >= 4 && s[1] >= 0x80 && s[1] <= 0x8f && s[2] >= 0x80 && s[2] <= 0xbf && s[3] >= 0x80 && s[3] <= 0xbf {
			return 4
		}
	}
	return 0
}

@(private)
json_string :: proc(j: ^Json_Reader) -> (raw: []byte, lone: bool) {
	j.pos += 1
	from := j.pos
	for j.pos < len(j.s) {
		b := j.s[j.pos]
		switch b {
		case '"':
			raw = j.s[from:j.pos]
			j.pos += 1
			return
		case '\\':
			j.pos += 1
			if j.pos >= len(j.s) {
				j.bad = true
				return
			}
			switch j.s[j.pos] {
			case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
				j.pos += 1
			case 'u':
				j.pos += 1
				r, ok := json_hex4(j.s[j.pos:])
				if !ok {
					j.bad = true
					return
				}
				j.pos += 4
				if r >= 0xd800 && r < 0xdc00 {
					if j.pos + 6 <= len(j.s) && j.s[j.pos] == '\\' && j.s[j.pos + 1] == 'u' {
						if low, paired := json_hex4(j.s[j.pos + 2:]); paired && low >= 0xdc00 && low < 0xe000 {
							j.pos += 6
							continue
						}
					}
					lone = true
				} else if r >= 0xdc00 && r < 0xe000 {
					lone = true
				}
			case:
				j.bad = true
				return
			}
		case 0x00 ..< 0x20:
			j.bad = true
			return
		case 0x20 ..= 0x7f:
			j.pos += 1
		case:
			n := utf8_valid_len(j.s[j.pos:])
			if n == 0 {
				j.bad = true
				return
			}
			j.pos += n
		}
	}
	j.bad = true
	return
}

@(private)
json_number :: proc(j: ^Json_Reader) -> []byte {
	from := j.pos
	if j.pos < len(j.s) && j.s[j.pos] == '-' {
		j.pos += 1
	}
	if j.pos >= len(j.s) {
		j.bad = true
		return nil
	}
	switch j.s[j.pos] {
	case '0':
		j.pos += 1
	case '1' ..= '9':
		j.pos += 1
		for j.pos < len(j.s) && j.s[j.pos] >= '0' && j.s[j.pos] <= '9' {
			j.pos += 1
		}
	case:
		j.bad = true
		return nil
	}
	if j.pos < len(j.s) && j.s[j.pos] == '.' {
		j.pos += 1
		start := j.pos
		for j.pos < len(j.s) && j.s[j.pos] >= '0' && j.s[j.pos] <= '9' {
			j.pos += 1
		}
		if j.pos == start {
			j.bad = true
			return nil
		}
	}
	if j.pos < len(j.s) && (j.s[j.pos] == 'e' || j.s[j.pos] == 'E') {
		j.pos += 1
		if j.pos < len(j.s) && (j.s[j.pos] == '+' || j.s[j.pos] == '-') {
			j.pos += 1
		}
		start := j.pos
		for j.pos < len(j.s) && j.s[j.pos] >= '0' && j.s[j.pos] <= '9' {
			j.pos += 1
		}
		if j.pos == start {
			j.bad = true
			return nil
		}
	}
	return j.s[from:j.pos]
}

@(private)
json_walk :: proc(j: ^Json_Reader, path: string, skip: bool, depth: int) {
	if depth > 64 {
		j.bad = true
	}
	first := json_space(j)
	if j.bad {
		return
	}
	switch first {
	case '{':
		j.pos += 1
		name, rest := path, ""
		for i in 0 ..< len(path) {
			if path[i] == '.' {
				name, rest = path[:i], path[i + 1:]
				break
			}
		}
		if json_space(j) == '}' {
			j.pos += 1
			return
		}
		mark := len(j.hits)
		for !j.bad {
			if json_space(j) != '"' {
				j.bad = true
				return
			}
			key, key_lone := json_string(j)
			if j.bad || json_space(j) != ':' {
				j.bad = true
				return
			}
			j.pos += 1
			hit := !skip && path != "" && !key_lone && string(json_unescape(key)) == name
			if hit {
				// Last duplicate key wins: drop hits collected from any earlier occurrence of `name`.
				resize(&j.hits, mark)
			}
			json_walk(j, rest if hit else "", !hit, depth + 1)
			if j.bad {
				return
			}
			switch json_space(j) {
			case ',':
				j.pos += 1
			case '}':
				j.pos += 1
				return
			case:
				j.bad = true
				return
			}
		}
	case '[':
		j.pos += 1
		if json_space(j) == ']' {
			j.pos += 1
			return
		}
		for !j.bad {
			json_walk(j, path, skip, depth + 1)
			if j.bad {
				return
			}
			switch json_space(j) {
			case ',':
				j.pos += 1
			case ']':
				j.pos += 1
				return
			case:
				j.bad = true
				return
			}
		}
	case '"':
		raw, lone := json_string(j)
		if !j.bad && !skip && path == "" && !lone {
			append(&j.hits, Json_Hit{.String, raw})
		}
	case 't':
		if j.pos + 4 > len(j.s) || string(j.s[j.pos:j.pos + 4]) != "true" {
			j.bad = true
			return
		}
		raw := j.s[j.pos:j.pos + 4]
		j.pos += 4
		if !skip && path == "" {
			append(&j.hits, Json_Hit{.True, raw})
		}
	case 'f':
		if j.pos + 5 > len(j.s) || string(j.s[j.pos:j.pos + 5]) != "false" {
			j.bad = true
			return
		}
		raw := j.s[j.pos:j.pos + 5]
		j.pos += 5
		if !skip && path == "" {
			append(&j.hits, Json_Hit{.False, raw})
		}
	case 'n':
		if j.pos + 4 > len(j.s) || string(j.s[j.pos:j.pos + 4]) != "null" {
			j.bad = true
			return
		}
		raw := j.s[j.pos:j.pos + 4]
		j.pos += 4
		if !skip && path == "" {
			append(&j.hits, Json_Hit{.Null, raw})
		}
	case '-', '0' ..= '9':
		raw := json_number(j)
		if !j.bad && !skip && path == "" {
			append(&j.hits, Json_Hit{.Number, raw})
		}
	case:
		j.bad = true
	}
}

// Parses a validated RFC 8259 JSON number token to f64, matching JSON.parse (including overflow to ±Inf).
json_number_f64 :: proc(raw: []byte) -> (v: f64, ok: bool) {
	nr: int
	v, nr, ok = strconv.parse_f64_prefix(string(raw))
	if nr != len(raw) {
		return 0, false
	}
	return v, ok || math.is_inf(v, 0)
}

@(private)
json_value :: proc(out: ^[dynamic]Value, kind: Kind, is: Json, raw: []byte) {
	#partial switch is {
	case .String:
		text := json_unescape(raw)
		if kind == .Bytes || kind == .Fold || kind == .Id {
			value_add(out, kind, text)
		}
	case .Number:
		if v, ok := json_number_f64(raw); ok && kind == .Number {
			append(out, Value{key = number_key(v)})
		}
	case .True, .False:
		if kind == .Bool {
			append(out, Value{key = {1 if is == .True else 0, 0}})
		}
	}
}

// Temporary memory, when there was anything to unescape.
json_unescape :: proc(raw: []byte) -> []byte {
	if !slice.contains(raw, '\\') {
		return raw
	}
	out := make([dynamic]byte, 0, len(raw), context.temp_allocator)
	for i := 0; i < len(raw); i += 1 {
		if raw[i] != '\\' || i + 1 >= len(raw) {
			append(&out, raw[i])
			continue
		}
		i += 1
		switch raw[i] {
		case 'n':
			append(&out, '\n')
		case 't':
			append(&out, '\t')
		case 'r':
			append(&out, '\r')
		case 'b':
			append(&out, '\b')
		case 'f':
			append(&out, '\f')
		case 'u':
			r, ok := json_hex4(raw[i + 1:])
			if !ok {
				continue
			}
			i += 4
			if r >= 0xd800 && r < 0xdc00 && i + 6 < len(raw) && raw[i + 1] == '\\' && raw[i + 2] == 'u' {
				if low, paired := json_hex4(raw[i + 3:]); paired && low >= 0xdc00 && low < 0xe000 {
					r = 0x10000 + (r - 0xd800) << 10 + (low - 0xdc00)
					i += 6
				}
			}
			b, n := utf8.encode_rune(r)
			append(&out, ..b[:n])
		case:
			append(&out, raw[i])
		}
	}
	return out[:]
}
