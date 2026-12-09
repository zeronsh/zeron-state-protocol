package zsp

import "base:runtime"
import "core:slice"

@(private)
VARIANT :: u64(2)

@(private)
Signer :: struct {
	author: u64,
	number: u64,
}

@(private)
Kin :: struct {
	key:  Key,
	val:  Print,
	live: bool,
	same: bool,
}

@(private, require_results)
store_signer :: proc(s: ^Store, c: ^Cell) -> (g: Signer, ok: bool) {
	if s.scope_roster == nil {
		return
	}
	info := roster_scope(s.scope_roster, row_scope(c.row))
	if info == nil || !info.bounded || !cell_numbered(info, c) {
		return
	}
	sg := cell_signing(info, c) or_return
	if sg.author >= 1 << 32 || !author_bounded(s.scope_roster, sg.author, info.id) {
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
	c.body = log_bytes(s, at.off, min(at.len, clear + 20))
	return c, c.body != nil || at.len == 0
}

@(private, require_results)
leaf_signer :: proc(s: ^Store, key: Key, val: Print) -> (g: Signer, ok: bool) {
	c := leaf_head(s, key, val) or_return
	return store_signer(s, &c)
}

@(private, require_results)
number_key :: proc(g: Signer, c: ^Cell) -> Key {
	return {u64(row_scope(c.row)) << 32 | g.author, g.number, u64(c.slot) << 8 | u64(c.kind), c.stamp.time, c.stamp.salt}
}

@(private, require_results)
number_cell_key :: proc(index: Key, val: Print) -> Key {
	return cell_key({val[0], val[1]}, Slot(index[2] >> 8), Kind(index[2] & 0xff), {index[3], index[4]})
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
	g := store_signer(s, &c) or_return
	vk := void_slot(s, leaf.key) or_return
	tree_put(s, &s.voids, vk, leaf.val)
	tree_put(s, &s.numbers, number_key(g, &c), {c.row[0], c.row[1]})
	s.void_gen += 1
	return true
}

@(require_results)
store_voided :: proc(s: ^Store, key: Key) -> bool {
	if s.voids.root == 0 {
		return false
	}
	for variant in ([]u64{0, VARIANT}) {
		vk := key
		vk[2] |= variant
		if _, ok := tree_get(s, s.voids, vk); ok {
			return true
		}
	}
	return false
}

@(private)
void_told :: proc(s: ^Store, row: Id) {
	if s.void_stale != nil {
		append(s.void_stale, row)
	}
}

@(private, require_results)
number_kin :: proc(s: ^Store, c: ^Cell, g: Signer, key: Key) -> [dynamic]Kin {
	out := make([dynamic]Kin, context.temp_allocator)
	stale := make([dynamic]Key, context.temp_allocator)
	lo := Key{u64(row_scope(c.row)) << 32 | g.author, g.number, 0, 0, 0}
	hi := Key{lo[0], g.number + 1, 0, 0, 0} if g.number < max(u64) else Key{lo[0] + 1, 0, 0, 0, 0}
	add :: proc(s: ^Store, out: ^[dynamic]Kin, k: Key, v: Print, live: bool, c: ^Cell, kin: bool) {
		for &x in out {
			if x.key == k {
				x.same ||= !kin
				return
			}
		}
		if body_same(s, v, c) {
			return
		}
		if !kin {
			base := k
			base[2] &~= VARIANT
			theirs, known := leaf_author(s, base, v)
			mine, sure := cell_signed_author(c.kind, c.body)
			if !known || !sure || theirs != mine {
				return
			}
		}
		append(out, Kin{k, v, live, !kin})
	}
	scan := tree_scan(s, s.numbers, lo, hi)
	for leaf in tree_next(&scan) {
		k := number_cell_key(leaf.key, leaf.val)
		found := false
		if v, ok := tree_get(s, s.cells, k); ok {
			if other, sure := leaf_signer(s, k, v); sure && other == g {
				add(s, &out, k, v, true, c, true)
				found = true
			}
		}
		for variant in ([]u64{0, VARIANT}) {
			vk := k
			vk[2] |= variant
			if v, ok := tree_get(s, s.voids, vk); ok {
				if other, sure := leaf_signer(s, k, v); sure && other == g {
					add(s, &out, vk, v, false, c, true)
					found = true
				}
			}
		}
		if !found {
			append(&stale, leaf.key)
		}
	}
	for k in stale {
		tree_delete(s, &s.numbers, k)
	}
	if v, ok := tree_get(s, s.cells, key); ok {
		add(s, &out, key, v, true, c, false)
	}
	for variant in ([]u64{0, VARIANT}) {
		vk := key
		vk[2] |= variant
		if v, ok := tree_get(s, s.voids, vk); ok {
			add(s, &out, vk, v, false, c, false)
		}
	}
	return out
}

@(private)
void_take :: proc(s: ^Store, key: Key, val: Print) {
	row := Id{key[0], key[1]}
	s.void_gen += 1
	before := row_places(s, row)
	tree_delete(s, &s.cells, key)
	if vk, free := void_slot(s, key); free {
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
	for r in s.voided {
		if r == row {
			return
		}
	}
	append(&s.voided, row)
}

@(private, require_results)
void_slot :: proc(s: ^Store, key: Key) -> (Key, bool) {
	for variant in ([]u64{0, VARIANT}) {
		vk := key
		vk[2] |= variant
		if _, ok := tree_get(s, s.voids, vk); !ok {
			return vk, true
		}
	}
	return {}, false
}

@(private, require_results)
number_clash :: proc(s: ^Store, c: ^Cell, key: Key, off: u64, g: Signer, kin: []Kin) -> bool {
	void_told(s, c.row)
	voids, twin := 0, false
	for k in kin {
		void_told(s, {k.key[0], k.key[1]})
		if k.live {
			void_take(s, k.key, k.val)
		}
		if !k.same {
			voids += 1
		}
		twin ||= k.same
	}
	if voids >= 2 && !twin {
		return false
	}
	vk := void_slot(s, key) or_return
	tree_put(s, &s.voids, vk, place_pack({off, len(c.body), c.kind}))
	tree_put(s, &s.numbers, number_key(g, c), {c.row[0], c.row[1]})
	s.void_gen += 1
	return true
}

@(private, require_results)
void_keep :: proc(s: ^Store, c: ^Cell, key: Key, off: u64, g: Signer) -> bool {
	kin := number_kin(s, c, g, key)
	if len(kin) > 0 {
		return number_clash(s, c, key, off, g, kin[:])
	}
	vk := void_slot(s, key) or_return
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
			base := leaf.key
			base[2] &~= VARIANT
			if _, held := tree_get(s, s.cells, base); held {
				continue
			}
			c, _ := cell_unkey({base, leaf.val})
			c.body = body_at(s, leaf.val)
			if c.body == nil {
				continue
			}
			g := store_signer(s, &c) or_continue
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
	if len(kin) == 0 {
		tree_put(s, &s.numbers, number_key(g, &c), {c.row[0], c.row[1]})
		return
	}
	void_take(s, key, val)
	for k in kin {
		if k.live {
			void_take(s, k.key, k.val)
		}
	}
	tree_put(s, &s.numbers, number_key(g, &c), {c.row[0], c.row[1]})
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
	for leaf in unlawful {
		tree_delete(s, &s.voids, leaf.key)
		at := place_unpack(leaf.val)
		waste_add(s, at.off, at.len)
	}
	gone := make([dynamic]Leaf, context.temp_allocator)
	scan = tree_scan(s, s.voids, scope_lo(scope), scope_hi(scope))
	for leaf in tree_next(&scan) {
		base := leaf.key
		base[2] &~= VARIANT
		c, ok := leaf_head(s, base, leaf.val)
		if !ok {
			continue
		}
		if _, bounded := store_signer(s, &c); bounded {
			continue
		}
		other := base
		if leaf.key[2] & VARIANT == 0 {
			other[2] |= VARIANT
		}
		if _, twin := tree_get(s, s.voids, other); twin {
			continue
		}
		if v, held := tree_get(s, s.cells, base); held && leaf_lawful(s, base, v) {
			continue
		}
		append(&gone, leaf)
	}
	s.void_gen += u64(len(gone) + len(unlawful))
	for leaf in gone {
		base := leaf.key
		base[2] &~= VARIANT
		c, _ := cell_unkey({base, leaf.val})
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
		base := leaf.key
		base[2] &~= VARIANT
		c := leaf_head(s, base, leaf.val) or_continue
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
	base := leaf.key
	base[2] &~= VARIANT
	c, _ = cell_unkey({base, leaf.val})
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
	lo := Key{u64(info.id) << 32 | sg.author, sg.number, 0, 0, 0}
	hi := Key{lo[0], sg.number + 1, 0, 0, 0} if sg.number < max(u64) else Key{lo[0] + 1, 0, 0, 0, 0}
	scan := tree_scan(s, s.numbers, lo, hi)
	for leaf in tree_next(&scan) {
		row := Id{leaf.val[0], leaf.val[1]}
		if row == c.row {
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
			vk := k
			vk[2] |= variant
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
	return cell_equivocates(s, held, cell_key(c.row, c.slot, c.kind, c.stamp), c)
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
	if !scope_signed(s, row_scope(c.row)) || body_same(s, held, c) {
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
leaf_lawful :: proc(s: ^Store, key: Key, val: Print) -> bool {
	base := key
	base[2] &~= VARIANT
	c, _ := cell_unkey({base, val})
	c.body = body_at(s, val)
	return c.body != nil && s.scope_roster != nil && cell_lawful(s.scope_roster, &c)
}

@(private, require_results)
void_heard :: proc(s: ^Store, c: ^Cell, origin: u32, replaying, kept: bool) -> bool {
	if kept && !replaying {
		places := row_places(s, c.row)
		ring_push(&s.events, {c.row, c.slot, c.kind, c.stamp, origin}, &places, &places, u32(record_cost(len(c.body))))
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
		vk := key
		vk[2] |= variant
		if v, ok := tree_get(s, s.voids, vk); ok {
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
	vk := void_slot(s, key) or_return
	tree_put(s, &s.voids, vk, place_pack({off, len(c.body), c.kind}))
	s.void_gen += 1
	return true
}

@(require_results)
row_top :: proc(s: ^Store, row: Id) -> (top: Stamp) {
	scan := row_scan(s, row)
	for leaf in tree_next(&scan) {
		if stamp := (Stamp{leaf.key[3], leaf.key[4]}); stamp_less(top, stamp) {
			top = stamp
		}
	}
	return
}

store_numbers :: proc(s: ^Store, scope: Scope, author: u64, allocator := context.allocator) -> []Numbers {
	if s.scope_roster == nil {
		return nil
	}
	info := roster_scope(s.scope_roster, scope)
	if info == nil || .Signed not_in info.flags {
		return nil
	}
	numbers := make([dynamic]u64, context.temp_allocator)
	scan := tree_scan(s, s.cells, scope_lo(scope), scope_hi(scope))
	for leaf in tree_next(&scan) {
		if leaf.key[3] < info.numbered {
			continue
		}
		c := leaf_head(s, leaf.key, leaf.val) or_continue
		g, ok := cell_signing(info, &c)
		if ok && g.author == author && g.number != 0 {
			append(&numbers, g.number)
		}
	}
	slice.sort(numbers[:])
	ranges := make([dynamic]Numbers, allocator)
	for x in numbers {
		if len(ranges) > 0 && x <= ranges[len(ranges) - 1].last + 1 {
			ranges[len(ranges) - 1].last = max(ranges[len(ranges) - 1].last, x)
			continue
		}
		append(&ranges, Numbers{x, x})
	}
	return ranges[:]
}

store_holder :: proc(data: rawptr, scope: Scope, author: u64, allocator: runtime.Allocator) -> []Numbers {
	return store_numbers((^Store)(data), scope, author, allocator)
}
