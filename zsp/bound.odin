package zsp

import "base:runtime"
import "core:hash/xxhash"
import "core:slice"

@(private)
VARIANT :: u64(2)

@(private)
VOID_BUNDLE :: u64(4)

@(private)
void_key :: proc "contextless" (key: Key, kind: Kind, variant: u64) -> Key {
	k := key
	k[2] |= variant | (VOID_BUNDLE if kind == .Bundle else 0)
	return k
}

@(private)
void_base :: proc "contextless" (key: Key) -> Key {
	k := key
	k[2] &~= VARIANT | VOID_BUNDLE
	return k
}

@(private)
VOIDS_MOST :: 2

@(private)
Signer :: struct {
	author: u64,
	number: Number,
}

@(private)
Kin :: struct {
	key:      Key,
	val:      Print,
	live:     bool,
	same:     bool,
	numbered: bool,
}

@(private, require_results)
store_signer :: proc(s: ^Store, c: ^Cell, held := false) -> (g: Signer, ok: bool) {
	if s.scope_roster == nil {
		return
	}
	info := roster_scope(s.scope_roster, row_scope(c.row))
	if info == nil || !info.bounded || !cell_numbered(info, c) {
		return
	}
	sg := cell_signing(info, c) or_return
	if sg.author >= 1 << 32 || (!author_bounded(s.scope_roster, sg.author, info.id) && !(held && ended_holds(s.scope_roster, sg.author, info.id, c.stamp.time, sg.number))) {
		return
	}
	return {sg.author, sg.number}, true
}

@(private, require_results)
scope_bounds :: proc(s: ^Store, scope: Scope) -> bool {
	if s.scope_roster == nil {
		return false
	}
	info := roster_scope(s.scope_roster, scope)
	return info != nil && info.bounded
}

@(private, require_results)
leaf_head :: proc(s: ^Store, key: Key, val: Print) -> (c: Cell, ok: bool) {
	at: Place
	c, at = cell_unkey({key, val})
	head := log_bytes(s, at.off, min(at.len, 4))
	if head == nil && at.len > 0 {
		return
	}
	clear := clear_size(c.kind, head)
	if clear > at.len {
		return
	}
	c.body = log_bytes(s, at.off, min(at.len, clear + 24))
	return c, c.body != nil || at.len == 0
}

@(private, require_results)
leaf_signer :: proc(s: ^Store, key: Key, val: Print) -> (g: Signer, ok: bool) {
	c := leaf_head(s, key, val) or_return
	return store_signer(s, &c)
}

@(private, require_results)
number_key :: proc(g: Signer, c: ^Cell) -> Key {
	return {u64(row_scope(c.row)) << 32 | g.author, g.number.run, u64(g.number.k) << 16 | u64(c.slot) << 8 | u64(c.kind), c.stamp.time, c.stamp.salt}
}

@(private)
SPENT :: u64(0xff)

@(private)
SPENT_RANGE :: u64(1) << 63

@(private)
number_spend :: proc(s: ^Store, key: Key, val: Print) {
	if s.scope_roster == nil {
		return
	}
	info := roster_scope(s.scope_roster, row_scope({key[0], key[1]}))
	if info == nil || .Signed not_in info.flags || key[3] < info.numbered {
		return
	}
	if c, ok := leaf_head(s, key, val); ok {
		cell_spend(s, info, &c)
	}
}

@(private)
cell_spend :: proc(s: ^Store, info: ^Scope_Info, c: ^Cell) {
	if !cell_numbered(info, c) {
		return
	}
	g, ok := cell_signing(info, c)
	if !ok || g.author >= 1 << 32 {
		return
	}
	at := u64(info.id) << 32 | g.author
	k := u64(g.number.k)
	first, last := k, k
	gone: [2]Key
	n := 0
	scan := tree_scan(s, s.numbers, {at, g.number.run, SPENT_RANGE | (k - 1) << 16, 0, 0}, {at, g.number.run, max(u64), max(u64), max(u64)})
	for leaf in tree_next(&scan) {
		f, l := leaf.key[3], (leaf.key[2] &~ SPENT_RANGE) >> 16
		if f <= k && k <= l {
			return
		}
		if l + 1 == k {
			first = f
			gone[n] = leaf.key
			n += 1
			continue
		}
		if f == k + 1 {
			last = l
			gone[n] = leaf.key
			n += 1
		}
		break
	}
	for key in gone[:n] {
		tree_delete(s, &s.numbers, key)
	}
	tree_put(s, &s.numbers, {at, g.number.run, SPENT_RANGE | last << 16 | SPENT, first, 0}, {})
}

@(private, require_results)
number_cell_key :: proc(index: Key, val: Print) -> Key {
	return cell_key({val[0], val[1]}, Slot(index[2] >> 8 & 0xff), Kind(index[2] & 0xff), {index[3], index[4]})
}

@(private, require_results)
body_at :: proc(s: ^Store, val: Print) -> []byte {
	at := place_unpack(val)
	return log_bytes(s, at.off, at.len)
}

@(private, require_results)
body_same :: proc(s: ^Store, val: Print, c: ^Cell) -> bool {
	at := place_unpack(val)
	if at.kind != c.kind || at.len != len(c.body) {
		return false
	}
	body := log_bytes(s, at.off, at.len)
	return body != nil && string(body) == string(c.body)
}

@(private, require_results)
void_retain :: proc(s: ^Store, leaf: Leaf) -> bool {
	c := leaf_head(s, leaf.key, leaf.val) or_return
	g := store_signer(s, &c, held = true) or_return
	leaf_lawful(s, leaf.key, leaf.val) or_return
	vk := void_slot(s, leaf.key, c.kind) or_return
	tree_put(s, &s.voids, vk, leaf.val)
	if _, bounded := store_signer(s, &c); bounded {
		tree_put(s, &s.numbers, number_key(g, &c), {c.row[0], c.row[1]})
	}
	s.void_gen += 1
	return true
}

@(require_results)
store_voided :: proc(s: ^Store, key: Key, kind: Kind) -> bool {
	if s.voids.root == 0 {
		return false
	}
	for variant in ([]u64{0, VARIANT}) {
		if _, ok := tree_get(s, s.voids, void_key(key, kind, variant)); ok {
			return true
		}
	}
	return false
}

@(private, require_results)
void_moot :: proc(s: ^Store, c: ^Cell) -> bool {
	if _, bounded := store_signer(s, c); bounded {
		return false
	}
	return void_outranked(s, c)
}

@(private, require_results)
void_outranked :: proc(s: ^Store, c: ^Cell) -> bool {
	if grave, ok := row_grave(s, c.row); ok && (c.kind != .Grave || !stamp_less(grave, c.stamp)) {
		return true
	}
	return slot_refuses(s, c.row, c.slot, c.kind, c.stamp, c.body)
}

@(private, require_results)
held_seen :: proc(row: Id, held: []Held) -> (seen: u64) {
	for h in held {
		key := cell_key(row, h.slot, h.kind, h.stamp)
		seen += xxhash.XXH64(slice.to_bytes(key[:]))
	}
	return seen | 1
}

@(private)
void_told :: proc(s: ^Store, row: Id) {
	if s.void_stale != nil {
		append(s.void_stale, row)
	}
}

@(private, require_results)
number_kin :: proc(s: ^Store, c: ^Cell, g: Signer, key: Key, prune := true) -> [dynamic]Kin {
	out := make([dynamic]Kin, context.temp_allocator)
	stale := make([dynamic]Key, context.temp_allocator)
	lo := Key{u64(row_scope(c.row)) << 32 | g.author, g.number.run, u64(g.number.k) << 16, 0, 0}
	hi := Key{lo[0], lo[1], (u64(g.number.k) + 1) << 16, 0, 0}
	add :: proc(s: ^Store, out: ^[dynamic]Kin, k: Key, v: Print, live: bool, c: ^Cell, kin: bool, g: Signer) {
		for &x in out {
			if x.key == k {
				x.same ||= !kin
				x.numbered ||= kin
				return
			}
		}
		if body_same(s, v, c) {
			return
		}
		numbered := kin
		if !kin {
			if place_unpack(v).kind != c.kind {
				return
			}
			base := void_base(k)
			theirs, known := leaf_author(s, base, v)
			mine, sure := cell_signed_author(c.kind, c.body)
			if !known || !sure || theirs != mine {
				return
			}
			other, signed := leaf_signer(s, base, v)
			numbered = signed && other == g
		}
		append(out, Kin{k, v, live, !kin, numbered})
	}
	scan := tree_scan(s, s.numbers, lo, hi)
	for leaf in tree_next(&scan) {
		if leaf.key[2] & SPENT == SPENT {
			continue
		}
		k := number_cell_key(leaf.key, leaf.val)
		found := false
		if v, ok := tree_get(s, s.cells, k); ok {
			if other, sure := leaf_signer(s, k, v); sure && other == g {
				add(s, &out, k, v, true, c, true, g)
				found = true
			}
		}
		for variant in ([]u64{0, VARIANT}) {
			vk := void_key(k, Kind(leaf.key[2] & 0xff), variant)
			if v, ok := tree_get(s, s.voids, vk); ok {
				if other, sure := leaf_signer(s, k, v); sure && other == g {
					add(s, &out, vk, v, false, c, true, g)
					found = true
				}
			}
		}
		if !found {
			append(&stale, leaf.key)
		}
	}
	for k in stale {
		if prune {
			tree_delete(s, &s.numbers, k)
		}
	}
	if v, ok := tree_get(s, s.cells, key); ok {
		add(s, &out, key, v, true, c, false, g)
	}
	for variant in ([]u64{0, VARIANT}) {
		vk := void_key(key, c.kind, variant)
		if v, ok := tree_get(s, s.voids, vk); ok {
			add(s, &out, vk, v, false, c, false, g)
		}
	}
	return out
}

@(private)
void_take :: proc(s: ^Store, key: Key, val: Print, keep := true) {
	row := Id{key[0], key[1]}
	s.void_gen += 1
	before := row_places(s, row)
	tree_delete(s, &s.cells, key)
	vk, free := void_slot(s, key, place_unpack(val).kind)
	if keep && free {
		tree_put(s, &s.voids, vk, val)
	} else {
		at := place_unpack(val)
		waste_add(s, at.off, at.len)
	}
	after := row_places(s, row)
	for k in before.keys[:before.count] {
		tree_delete(s, &s.shelf, k)
	}
	print := row_print(s, row)
	for k in after.keys[:after.count] {
		tree_put(s, &s.shelf, k, print)
	}
	if !s.replaying {
		c, _ := cell_unkey({void_base(key), val})
		ring_push(&s.events, {c.row, c.slot, c.kind, c.stamp, 0}, &before, &after, u32(record_cost(int(place_unpack(val).len))))
	}
	for r in s.voided {
		if r == row {
			return
		}
	}
	append(&s.voided, row)
}

@(private, require_results)
void_slot :: proc(s: ^Store, key: Key, kind: Kind) -> (Key, bool) {
	for variant in ([]u64{0, VARIANT}) {
		vk := void_key(key, kind, variant)
		if _, ok := tree_get(s, s.voids, vk); !ok {
			return vk, true
		}
	}
	return {}, false
}

@(private)
Seat :: struct {
	key:      Key,
	val:      Print,
	body:     []byte,
	live:     bool,
	fresh:    bool,
	number:   bool,
	identity: bool,
}

@(private, require_results)
number_clash :: proc(s: ^Store, c: ^Cell, key: Key, off: u64, g: Signer, kin: []Kin) -> bool {
	seats := make([dynamic]Seat, context.temp_allocator)
	for k in kin {
		append(&seats, Seat{k.key, k.val, body_at(s, k.val), k.live, false, k.numbered, k.same})
	}
	append(&seats, Seat{key, place_pack({off, len(c.body), c.kind}), c.body, false, true, true, true})
	return number_seat(s, g, c, seats[:])
}

@(private, require_results)
number_seat :: proc(s: ^Store, g: Signer, c: ^Cell, seats: []Seat, index := true) -> (kept: bool) {
	slice.sort_by(seats, proc(a, b: Seat) -> bool {
		x, y := void_base(a.key), void_base(b.key)
		if x != y {
			return key_less(x, y)
		}
		return string(a.body) < string(b.body)
	})
	keep := make([]bool, len(seats), context.temp_allocator)
	numbers, identities := 0, 0
	for seat, i in seats {
		keep[i] = (!seat.number || numbers < VOIDS_MOST) && (!seat.identity || identities < VOIDS_MOST)
		numbers += 1 if seat.number else 0
		identities += 1 if seat.identity else 0
	}
	dropped := false
	recheck := make([dynamic]Id, context.temp_allocator)
	for seat, i in seats {
		append(&recheck, Id{seat.key[0], seat.key[1]})
		if keep[i] || seat.fresh {
			continue
		}
		base := void_base(seat.key)
		x := leaf_head(s, base, seat.val) or_continue
		x.body = seat.body
		xg := store_signer(s, &x) or_continue
		for k in number_kin(s, &x, xg, base, prune = false) {
			append(&recheck, Id{k.key[0], k.key[1]})
		}
	}
	for seat, i in seats {
		void_told(s, {seat.key[0], seat.key[1]})
		if !keep[i] {
			number_spend(s, void_base(seat.key), seat.val)
		}
		switch {
		case keep[i]:
		case seat.live:
			void_take(s, seat.key, seat.val, keep = false)
			dropped = true
		case !seat.fresh:
			tree_delete(s, &s.voids, seat.key)
			at := place_unpack(seat.val)
			waste_add(s, at.off, at.len)
			s.void_gen += 1
			dropped = true
		}
	}
	for row in recheck {
		if dropped && !slice.contains(s.voided[:], row) {
			append(&s.voided, row)
		}
	}
	for seat, i in seats {
		switch {
		case !keep[i]:
		case seat.live:
			void_take(s, seat.key, seat.val)
		case seat.fresh:
			vk := void_slot(s, seat.key, c.kind) or_continue
			tree_put(s, &s.voids, vk, seat.val)
			if index {
				tree_put(s, &s.numbers, number_key(g, c), {c.row[0], c.row[1]})
			}
			s.void_gen += 1
			kept = true
		}
	}
	return
}

@(private, require_results)
void_rival :: proc(s: ^Store, c: ^Cell, key: Key, off: u64) -> bool {
	seats := make([dynamic]Seat, context.temp_allocator)
	for variant in ([]u64{0, VARIANT}) {
		vk := void_key(key, c.kind, variant)
		if v, ok := tree_get(s, s.voids, vk); ok {
			if body_same(s, v, c) {
				return false
			}
			append(&seats, Seat{vk, v, body_at(s, v), false, false, true, true})
		}
	}
	append(&seats, Seat{key, place_pack({off, len(c.body), c.kind}), c.body, false, true, true, true})
	return number_seat(s, {}, c, seats[:], index = false)
}

@(private, require_results)
void_keep :: proc(s: ^Store, c: ^Cell, key: Key, off: u64, g: Signer) -> bool {
	kin := number_kin(s, c, g, key)
	if len(kin) > 0 {
		return number_clash(s, c, key, off, g, kin[:])
	}
	vk := void_slot(s, key, c.kind) or_return
	tree_put(s, &s.voids, vk, place_pack({off, len(c.body), c.kind}))
	tree_put(s, &s.numbers, number_key(g, c), {c.row[0], c.row[1]})
	s.void_gen += 1
	return true
}

@(private, require_results)
void_revives :: proc(s: ^Store, c: ^Cell, key: Key, g: Signer) -> bool {
	if len(number_kin(s, c, g, key)) > 0 {
		return false
	}
	if grave, ok := row_grave(s, c.row); ok && (c.kind != .Grave || !stamp_less(grave, c.stamp)) {
		return false
	}
	return !slot_refuses(s, c.row, c.slot, c.kind, c.stamp, c.body)
}

@(private)
voids_revived :: proc(s: ^Store, rows: []Id) -> (revived: [dynamic]Cell) {
	revived = make([dynamic]Cell, context.temp_allocator)
	if s.voids.root == 0 {
		return
	}
	gone := make([dynamic]Leaf, context.temp_allocator)
	for row in rows {
		scan := store_voids(s, row)
		for leaf in tree_next(&scan) {
			base := void_base(leaf.key)
			if v, held := tree_get(s, s.cells, base); held && !kind_outranks(place_unpack(leaf.val).kind, place_unpack(v).kind) {
				continue
			}
			c, _ := cell_unkey({base, leaf.val})
			c.body = body_at(s, leaf.val)
			if c.body == nil {
				continue
			}
			g := store_signer(s, &c, held = true) or_continue
			if void_revives(s, &c, base, g) {
				append(&gone, leaf)
				c.body = clone_bytes(c.body)
				append(&revived, c)
			}
		}
	}
	s.void_gen += u64(len(gone))
	for leaf in gone {
		tree_delete(s, &s.voids, leaf.key)
		at := place_unpack(leaf.val)
		waste_add(s, at.off, at.len)
	}
	return
}

@(private)
number_note :: proc(s: ^Store, key: Key, val: Print) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if _, live := tree_get(s, s.cells, key); !live {
		return
	}
	c, ok := leaf_head(s, key, val)
	if !ok {
		return
	}
	g, bounded := store_signer(s, &c)
	if !bounded {
		return
	}
	at := place_unpack(val)
	c.body = log_bytes(s, at.off, at.len)
	if c.body == nil {
		return
	}
	kin := number_kin(s, &c, g, key)
	tree_put(s, &s.numbers, number_key(g, &c), {c.row[0], c.row[1]})
	if len(kin) == 0 {
		return
	}
	seats := make([dynamic]Seat, context.temp_allocator)
	for k in kin {
		append(&seats, Seat{k.key, k.val, body_at(s, k.val), k.live, false, k.numbered, k.same})
	}
	append(&seats, Seat{key, val, c.body, true, false, true, true})
	_ = number_seat(s, g, &c, seats[:])
}

@(private)
voids_release :: proc(s: ^Store, scope: Scope) -> (released: [dynamic]Cell) {
	released = make([dynamic]Cell, context.temp_allocator)
	unlawful := make([dynamic]Leaf, context.temp_allocator)
	scan := tree_scan(s, s.voids, scope_lo(scope), scope_hi(scope))
	for leaf in tree_next(&scan) {
		if !leaf_lawful(s, leaf.key, leaf.val) {
			append(&unlawful, leaf)
		}
	}
	recheck := make([dynamic]Id, context.temp_allocator)
	for leaf in unlawful {
		base := void_base(leaf.key)
		append(&recheck, Id{base[0], base[1]})
		x := leaf_head(s, base, leaf.val) or_continue
		x.body = body_at(s, leaf.val)
		xg := store_signer(s, &x) or_continue
		for k in number_kin(s, &x, xg, base, prune = false) {
			append(&recheck, Id{k.key[0], k.key[1]})
		}
	}
	for leaf in unlawful {
		tree_delete(s, &s.voids, leaf.key)
		at := place_unpack(leaf.val)
		waste_add(s, at.off, at.len)
	}
	for row in recheck {
		if !slice.contains(s.voided[:], row) {
			append(&s.voided, row)
		}
	}
	gone :=make([dynamic]Leaf, context.temp_allocator)
	scan = tree_scan(s, s.voids, scope_lo(scope), scope_hi(scope))
	for leaf in tree_next(&scan) {
		base := void_base(leaf.key)
		c, ok := leaf_head(s, base, leaf.val)
		if !ok {
			continue
		}
		if _, bounded := store_signer(s, &c); bounded {
			continue
		}
		if _, held := store_signer(s, &c, held = true); held {
			c.body = body_at(s, leaf.val)
			if c.body != nil && void_outranked(s, &c) {
				continue
			}
		}
		other := leaf.key
		other[2] ~= VARIANT
		if v, twin := tree_get(s, s.voids, other); twin {
			c.body = body_at(s, leaf.val)
			if c.body != nil && (cell_equivocates(s, v, base, &c) || bound_twins(s, v, base, &c)) {
				continue
			}
		}
		if v, held := tree_get(s, s.cells, base); held && !kind_outranks(c.kind, place_unpack(v).kind) && leaf_lawful(s, base, v) {
			continue
		}
		append(&gone, leaf)
	}
	slice.sort_by(gone[:], proc(a, b: Leaf) -> bool {
		x, y := void_base(a.key), void_base(b.key)
		if x != y {
			return key_less(x, y)
		}
		return place_unpack(a.val).off < place_unpack(b.val).off
	})
	s.void_gen += u64(len(gone) + len(unlawful))
	for leaf in gone {
		c, _ := cell_unkey({void_base(leaf.key), leaf.val})
		c.body = body_at(s, leaf.val)
		tree_delete(s, &s.voids, leaf.key)
		if c.body == nil {
			continue
		}
		at := place_unpack(leaf.val)
		waste_add(s, at.off, at.len)
		c.body = clone_bytes(c.body)
		append(&released, c)
	}
	return
}

@(private)
voids_number :: proc(s: ^Store, scope: Scope) {
	scan := tree_scan(s, s.voids, scope_lo(scope), scope_hi(scope))
	for leaf in tree_next(&scan) {
		c := leaf_head(s, void_base(leaf.key), leaf.val) or_continue
		g := store_signer(s, &c) or_continue
		tree_put(s, &s.numbers, number_key(g, &c), {c.row[0], c.row[1]})
	}
}

@(private)
clone_bytes :: proc(b: []byte) -> []byte {
	out := make([]byte, len(b), context.temp_allocator)
	copy(out, b)
	return out
}

@(private)
voids_lose :: proc(s: ^Store, lo, hi: Key, seg := max(u64)) {
	gone := make([dynamic]Leaf, context.temp_allocator)
	scan := tree_scan(s, s.voids, lo, hi)
	for leaf in tree_next(&scan) {
		if seg == max(u64) || place_unpack(leaf.val).off / SEGMENT == seg {
			append(&gone, leaf)
		}
	}
	s.void_gen += u64(len(gone))
	for leaf in gone {
		tree_delete(s, &s.voids, leaf.key)
		if seg == max(u64) {
			at := place_unpack(leaf.val)
			waste_add(s, at.off, at.len)
		}
	}
}

@(require_results)
store_voids :: proc(s: ^Store, row: Id) -> Cursor {
	return tree_scan(s, s.voids, {row[0], row[1], 0, 0, 0}, {row[0], row[1], max(u64), max(u64), max(u64)})
}

@(require_results)
void_next :: proc(s: ^Store, scan: ^Cursor) -> (c: Cell, ok: bool) {
	leaf := tree_next(scan) or_return
	c, _ = cell_unkey({void_base(leaf.key), leaf.val})
	c.body = body_at(s, leaf.val)
	return c, true
}

@(private)
void_kin :: proc(s: ^Store, c: ^Cell) -> [dynamic]Cell {
	out := make([dynamic]Cell, context.temp_allocator)
	if s.scope_roster == nil {
		return out
	}
	info := roster_scope(s.scope_roster, row_scope(c.row))
	if info == nil || !cell_numbered(info, c) {
		return out
	}
	sg, ok := cell_signing(info, c)
	if !ok || sg.author >= 1 << 32 {
		return out
	}
	lo := Key{u64(info.id) << 32 | sg.author, sg.number.run, u64(sg.number.k) << 16, 0, 0}
	hi := Key{lo[0], lo[1], (u64(sg.number.k) + 1) << 16, 0, 0}
	scan := tree_scan(s, s.numbers, lo, hi)
	for leaf in tree_next(&scan) {
		row := Id{leaf.val[0], leaf.val[1]}
		if row == c.row || leaf.key[2] & SPENT == SPENT {
			continue
		}
		k := number_cell_key(leaf.key, leaf.val)
		if v, held := tree_get(s, s.cells, k); held {
			x, _ := cell_unkey({k, v})
			x.body = body_at(s, v)
			if x.body != nil {
				append(&out, x)
			}
		}
		for variant in ([]u64{0, VARIANT}) {
			vk := void_key(k, Kind(leaf.key[2] & 0xff), variant)
			if v, held := tree_get(s, s.voids, vk); held {
				x, _ := cell_unkey({k, v})
				x.body = body_at(s, v)
				if x.body != nil {
					append(&out, x)
				}
			}
		}
	}
	return out
}

@(require_results)
cell_twin :: proc(s: ^Store, held: Print, c: ^Cell) -> bool {
	key := cell_key(c.row, c.slot, c.kind, c.stamp)
	if cell_equivocates(s, held, key, c) || bound_twins(s, held, key, c) {
		return true
	}
	if body_same(s, held, c) || !scope_bounds(s, row_scope(c.row)) {
		return false
	}
	g := store_signer(s, c) or_return
	return !void_holds(s, key, c) && len(number_kin(s, c, g, key, prune = false)) > 0
}

@(private, require_results)
void_holds :: proc(s: ^Store, key: Key, c: ^Cell) -> bool {
	for variant in ([]u64{0, VARIANT}) {
		if v, ok := tree_get(s, s.voids, void_key(key, c.kind, variant)); ok && body_same(s, v, c) {
			return true
		}
	}
	return false
}

@(private, require_results)
leaf_author :: proc(s: ^Store, key: Key, val: Print) -> (author: u64, ok: bool) {
	c := leaf_head(s, key, val) or_return
	if !scope_signed(s, row_scope(c.row)) {
		return
	}
	return cell_signed_author(c.kind, c.body)
}

@(private, require_results)
cell_equivocates :: proc(s: ^Store, held: Print, key: Key, c: ^Cell) -> bool {
	if !scope_signed(s, row_scope(c.row)) || place_unpack(held).kind != c.kind || body_same(s, held, c) {
		return false
	}
	info := roster_scope(s.scope_roster, row_scope(c.row))
	if !cell_numbered(info, c) {
		return false
	}
	head := leaf_head(s, key, held) or_return
	theirs := cell_signing(info, &head) or_return
	mine := cell_signing(info, c) or_return
	return theirs.author == mine.author && theirs.number == mine.number && leaf_lawful(s, key, held)
}

@(private, require_results)
bound_twins :: proc(s: ^Store, held: Print, key: Key, c: ^Cell) -> bool {
	if s.scope_roster == nil || !scope_signed(s, row_scope(c.row)) || place_unpack(held).kind != c.kind || body_same(s, held, c) {
		return false
	}
	info := roster_scope(s.scope_roster, row_scope(c.row))
	if !cell_numbered(info, c) {
		return false
	}
	head := leaf_head(s, key, held) or_return
	theirs := cell_signing(info, &head) or_return
	mine := cell_signing(info, c) or_return
	if theirs.author != mine.author || theirs.number == mine.number {
		return false
	}
	r := s.scope_roster
	return ended_holds(r, mine.author, info.id, c.stamp.time, mine.number) && ended_holds(r, mine.author, info.id, c.stamp.time, theirs.number) && leaf_lawful(s, key, held)
}

@(private, require_results)
leaf_lawful :: proc(s: ^Store, key: Key, val: Print) -> bool {
	c, _ := cell_unkey({void_base(key), val})
	c.body = body_at(s, val)
	return c.body != nil && s.scope_roster != nil && cell_lawful(s.scope_roster, &c)
}

@(private, require_results)
void_heard :: proc(s: ^Store, c: ^Cell, origin: u32, replaying: bool, before: Places, kept: bool) -> bool {
	if kept && !replaying {
		before := before
		after := row_places(s, c.row)
		ring_push(&s.events, {c.row, c.slot, c.kind, c.stamp, origin}, &before, &after, u32(record_cost(len(c.body))))
	}
	return kept
}

@(require_results)
store_void_cells :: proc(s: ^Store, row: Id, slot: Slot, kind: Kind, stamp: Stamp) -> [dynamic]Cell {
	out := make([dynamic]Cell, context.temp_allocator)
	if s.voids.root == 0 {
		return out
	}
	key := cell_key(row, slot, kind, stamp)
	for variant in ([]u64{0, VARIANT}) {
		if v, ok := tree_get(s, s.voids, void_key(key, kind, variant)); ok {
			if body := body_at(s, v); body != nil {
				append(&out, Cell{row, slot, kind, stamp, body})
			}
		}
	}
	return out
}


@(private, require_results)
void_twin :: proc(s: ^Store, c: ^Cell, key: Key, off: u64, held: Print) -> bool {
	void_told(s, c.row)
	void_take(s, key, held)
	vk := void_slot(s, key, c.kind) or_return
	tree_put(s, &s.voids, vk, place_pack({off, len(c.body), c.kind}))
	s.void_gen += 1
	return true
}

@(require_results)
row_top :: proc(s: ^Store, row: Id) -> (top: Stamp) {
	end := Key{row[0], row[1], 256 << 8, 0, 0}
	for lo := (Key{row[0], row[1], 0, 0, 0}); key_less(lo, end); {
		scan := tree_scan(s, s.cells, lo, end)
		leaf := tree_next(&scan) or_break
		lo = {row[0], row[1], leaf.key[2] + 1, 0, 0}
		last, ok := tree_select(s, s.cells, tree_prefix(s, s.cells, lo).count - 1)
		if ok && stamp_less(top, Stamp{last[3], last[4]}) {
			top = {last[3], last[4]}
		}
	}
	return
}

store_numbers :: proc(s: ^Store, scope: Scope, author: u64, until := max(u64), allocator := context.allocator, spent := false) -> []Numbers {
	if s.scope_roster == nil {
		return nil
	}
	info := roster_scope(s.scope_roster, scope)
	if info == nil || .Signed not_in info.flags {
		return nil
	}
	numbers := make([dynamic]Numbers, context.temp_allocator)
	if spent {
		marks := tree_scan(s, s.numbers, {u64(scope) << 32 | author, 0, 0, 0, 0}, {u64(scope) << 32 | author, max(u64), max(u64), max(u64), max(u64)})
		for leaf in tree_next(&marks) {
			if leaf.key[2] & SPENT_RANGE != 0 {
				append(&numbers, Numbers{leaf.key[1], u32(leaf.key[3]), u32((leaf.key[2] &~ SPENT_RANGE) >> 16)})
			}
		}
	}
	scan := tree_scan(s, s.voids if spent else s.cells, scope_lo(scope), scope_hi(scope))
	for leaf in tree_next(&scan) {
		key := void_base(leaf.key) if spent else leaf.key
		if key[3] < info.numbered || key[3] > until {
			continue
		}
		c := leaf_head(s, key, leaf.val) or_continue
		g, ok := cell_signing(info, &c)
		if ok && g.author == author && number_sound(g.number) {
			append(&numbers, Numbers{g.number.run, g.number.k, g.number.k})
		}
	}
	slice.sort_by(numbers[:], proc(a, b: Numbers) -> bool {return a.run < b.run || (a.run == b.run && a.first < b.first)})
	ranges := make([dynamic]Numbers, allocator)
	for x in numbers {
		if n := len(ranges); n > 0 && ranges[n - 1].run == x.run && u64(x.first) <= u64(ranges[n - 1].last) + 1 {
			ranges[n - 1].last = max(ranges[n - 1].last, x.last)
			continue
		}
		append(&ranges, x)
	}
	return ranges[:]
}

store_holder :: proc(data: rawptr, scope: Scope, author, until: u64, allocator: runtime.Allocator) -> []Numbers {
	return store_numbers((^Store)(data), scope, author, until, allocator)
}

store_spender :: proc(data: rawptr, scope: Scope, author, until: u64, allocator: runtime.Allocator) -> []Numbers {
	return store_numbers((^Store)(data), scope, author, until, allocator, spent = true)
}
