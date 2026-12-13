package zsp

import "base:intrinsics"

Scope :: distinct u32

Id :: distinct [2]u64

List :: distinct [2]u64

Stamp :: struct {
	time: u64,
	salt: u64,
}

Key :: distinct [5]u64

Print :: distinct [2]u64

Slot :: distinct u8

GRAVE :: Slot(0)
PLACE :: Slot(1)
PLACE_LAST :: Slot(15)
DATA :: Slot(16)

Kind :: enum u8 {
	Grave  = 1,
	Place  = 2,
	Value  = 3,
	Piece  = 4,
	Bundle = 5,
}

Cell :: struct {
	row:   Id,
	slot:  Slot,
	kind:  Kind,
	stamp: Stamp,
	body:  []byte,
}

KEY_MIN :: Key{}
KEY_MAX :: Key{max(u64), max(u64), max(u64), max(u64), max(u64)}

MAX_CELL :: 1 << 20
MAX_OPEN :: MAX_CELL - 192
MAX_AS :: 64

LEAP_MS :: 15 * 60 * 1000
SKEW_MS :: 11 * 60 * 1000
MAX_PLACES :: int(PLACE_LAST)

@(require_results)
stamp_less :: #force_inline proc "contextless" (a, b: Stamp) -> bool {
	return a.time < b.time || (a.time == b.time && a.salt < b.salt)
}

@(require_results)
key_cmp :: #force_inline proc "contextless" (a, b: ^Key) -> int {
	#unroll for i in 0 ..< 5 {
		if a[i] != b[i] {
			return -1 if a[i] < b[i] else 1
		}
	}
	return 0
}

@(require_results)
key_less :: #force_inline proc "contextless" (a, b: Key) -> bool {
	a, b := a, b
	return key_cmp(&a, &b) < 0
}

@(require_results)
place_key :: proc "contextless" (list: List, order: u64, row: Id) -> Key {
	return {list[0], list[1], order, row[0], row[1]}
}

@(require_results)
row_scope :: #force_inline proc "contextless" (row: Id) -> Scope {
	return Scope(row[0] >> 32)
}

MAX_INTERESTS :: 16384
MAX_WATCHES :: 1024
MAX_SESSION_INTERESTS :: MAX_INTERESTS / 4

@(require_results)
row_born :: #force_inline proc "contextless" (row: Id) -> u64 {
	return (row[0] & 0xffff_ffff) * 1000 << 16
}

@(require_results)
list_scope :: #force_inline proc "contextless" (list: List) -> Scope {
	return Scope(list[0] >> 32)
}

@(require_results)
key_scope :: #force_inline proc "contextless" (key: Key) -> Scope {
	return Scope(key[0] >> 32)
}

@(require_results)
graveyard :: proc "contextless" (scope: Scope) -> List {
	return {u64(scope) << 32, 0}
}

@(require_results)
is_graveyard :: proc "contextless" (list: List) -> bool {
	return list[0] & 0xffff_ffff == 0 && list[1] == 0
}

@(require_results)
scope_lo :: proc "contextless" (scope: Scope) -> Key {
	return {u64(scope) << 32, 0, 0, 0, 0}
}

@(require_results)
scope_hi :: proc "contextless" (scope: Scope) -> Key {
	return {(u64(scope) + 1) << 32, 0, 0, 0, 0}
}

@(require_results)
list_lo :: proc "contextless" (list: List) -> Key {
	return {list[0], list[1], 0, 0, 0}
}

@(require_results)
list_hi :: proc "contextless" (list: List) -> Key {
	if list[1] == max(u64) {
		return {list[0] + 1, 0, 0, 0, 0} if list[0] != max(u64) else KEY_MAX
	}
	return {list[0], list[1] + 1, 0, 0, 0}
}

@(require_results)
key_next :: proc "contextless" (key: Key) -> (next: Key) {
	next = key
	#reverse for &v in next {
		v += 1
		if v != 0 {
			break
		}
	}
	return
}

@(require_results)
key_prev :: proc "contextless" (key: Key) -> (prev: Key) {
	prev = key
	#reverse for &v in prev {
		v -= 1
		if v != max(u64) {
			break
		}
	}
	return
}

@(require_results)
key_list :: proc "contextless" (key: Key) -> List {
	return {key[0], key[1]}
}

@(require_results)
key_row :: proc "contextless" (key: Key) -> Id {
	return {key[3], key[4]}
}

@(require_results)
clear_size :: proc "contextless" (kind: Kind, body: []byte) -> int {
	#partial switch kind {
	case .Place:
		return 24
	case .Bundle:
		if len(body) < 4 {
			return 4
		}
		n := get_u32(body)
		return 4 + int(n) * 16 if n <= MAX_CELL / 16 else max(int)
	}
	return 0
}

@(require_results)
cell_valid :: proc(c: ^Cell) -> bool {
	if len(c.body) > MAX_CELL || c.stamp.time >> 63 != 0 || len(c.body) < clear_size(c.kind, c.body) {
		return false
	}
	if scope := row_scope(c.row); scope == 0 || scope == max(Scope) {
		return false
	}
	if c.stamp.time < row_born(c.row) {
		return false
	}
	switch c.kind {
	case .Grave:
		return c.slot == GRAVE
	case .Place:
		return c.slot >= PLACE && c.slot <= PLACE_LAST && list_scope(cell_list(c)) == row_scope(c.row) && !is_graveyard(cell_list(c))
	case .Value, .Piece:
		return c.slot >= DATA
	case .Bundle:
		if c.slot < DATA || get_u32(c.body) == 0 {
			return false
		}
		if bundle_at(c.body, 0).time < row_born(c.row) {
			return false
		}
		for i in 1 ..< int(get_u32(c.body)) {
			if !stamp_less(bundle_at(c.body, i - 1), bundle_at(c.body, i)) {
				return false
			}
		}
		return stamp_less(bundle_at(c.body, int(get_u32(c.body)) - 1), c.stamp)
	}
	return false
}

@(require_results)
stamp_timely :: proc "contextless" (s: Stamp, now_ms: u64) -> bool {
	return s.time >> 16 <= now_ms + LEAP_MS
}

@(require_results)
cell_list :: proc(c: ^Cell) -> List {
	return {get_u64(c.body), get_u64(c.body[8:])}
}

@(require_results)
cell_order :: proc(c: ^Cell) -> u64 {
	return get_u64(c.body[16:])
}

@(require_results)
cell_floor :: proc(c: ^Cell) -> Stamp {
	switch c.kind {
	case .Grave, .Place, .Value:
		return c.stamp
	case .Piece, .Bundle:
	}
	return {}
}

@(require_results)
cell_written :: proc(c: ^Cell) -> u64 {
	return c.stamp.time
}

@(require_results)
cell_reach :: proc(c: ^Cell) -> u64 {
	return bundle_at(c.body, int(get_u32(c.body)) - 1).time if c.kind == .Bundle else c.stamp.time
}

@(require_results)
bundle_at :: proc "contextless" (body: []byte, i: int) -> Stamp {
	at := 4 + i * 16
	return {get_u64(body[at:]), get_u64(body[at + 8:])}
}

@(require_results)
bundle_has :: proc "contextless" (body: []byte, stamp: Stamp) -> bool {
	lo, hi := 0, int(get_u32(body))
	for lo < hi {
		mid := (lo + hi) / 2
		if stamp_less(bundle_at(body, mid), stamp) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo < int(get_u32(body)) && bundle_at(body, lo) == stamp
}

@(require_results)
bundle_subset :: proc "contextless" (a, b: []byte) -> bool {
	if len(a) < 4 || len(b) < 4 {
		return false
	}
	na, nb := int(get_u32(a)), int(get_u32(b))
	if na <= 0 || nb <= 0 || na > nb || na > (len(a) - 4) / 16 || nb > (len(b) - 4) / 16 {
		return false
	}
	i, j := 0, 0
	for i < na && j < nb {
		sa, sb := bundle_at(a, i), bundle_at(b, j)
		if sa == sb {
			i += 1
			j += 1
		} else if stamp_less(sb, sa) {
			j += 1
		} else {
			return false
		}
	}
	return i == na
}

@(require_results)
bundle_body_valid :: proc(body: []byte) -> bool {
	if len(body) < 4 {
		return false
	}
	n := int(get_u32(body))
	if n <= 0 || n > (len(body) - 4) / 16 {
		return false
	}
	r := Reader{buf = body, pos = 4 + n * 16}
	for i in 0 ..< n {
		stamp := read_stamp(&r)
		_ = read_u64(&r)
		_ = read_bytes(&r)
		if r.bad || stamp != bundle_at(body, i) {
			return false
		}
	}
	return r.pos == len(r.buf)
}

@(require_results)
get_u64 :: #force_inline proc "contextless" (b: []byte) -> u64 {
	return u64(intrinsics.unaligned_load((^u64be)(raw_data(b))))
}

@(require_results)
get_u32 :: #force_inline proc "contextless" (b: []byte) -> u32 {
	return u32(intrinsics.unaligned_load((^u32be)(raw_data(b))))
}

put_u32 :: #force_inline proc "contextless" (b: []byte, v: u32) {
	intrinsics.unaligned_store((^u32be)(raw_data(b)), u32be(v))
}

put_u64 :: #force_inline proc "contextless" (b: []byte, v: u64) {
	intrinsics.unaligned_store((^u64be)(raw_data(b)), u64be(v))
}
