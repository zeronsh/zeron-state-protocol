package zsp

// A copy-on-write B+tree whose branches carry the count and fingerprint sum of their subtrees.
//
// One pager hosts several trees. Pages are never modified on disk: a changed page moves to a free
// page number, and the header flip at checkpoint makes the new roots durable atomically.

PAGE_SIZE :: 4096
LEAF_CAP :: 72
BRANCH_CAP :: 56

// Pages are numbered with 64 bits, and subtrees counted with 64 too: no tree runs out of either.
Page_No :: u64

Page :: struct #align (8) {
	level:   u16, // zero for leaves
	count:   u16,
	check:   u32, // set and believed only by storage that checks what it reads back: see remote.odin
	number:  Page_No, // the same

	using _: struct #raw_union {
		leaf:   [LEAF_CAP]Leaf,
		branch: [BRANCH_CAP]Branch,
	},
}
#assert(size_of(Page) <= PAGE_SIZE)

Leaf :: struct {
	key: Key,
	val: Print,
}

Branch :: struct {
	key:   Key, // smallest key the child may hold; the first is never consulted
	sum:   Print,
	count: u64,
	child: Page_No,
}

Sum :: struct {
	count: int,
	print: Print,
}

Pager :: struct {
	disk:    Disk,
	dirty:   map[Page_No]^Page,
	free:    [dynamic]Page_No, // reusable now
	pending: [dynamic]Page_No, // reusable once the checkpoint that abandoned them is durable
	next:    Page_No, // first page number never used
	failed:  bool,
	// Within a step that may be undone (see lazy.odin), pages dirty before it are copied rather than changed, and
	// none is dropped until the step is kept.
	step:        bool,
	step_missed: int, // reads that missed before the step under way began (Disk.missed)
	fresh:       map[Page_No]struct{}, // dirtied within it
	retired: [dynamic]Page_No, // dirty before it, and given up by it
}

Tree :: struct {
	root: Page_No, // zero when empty
	last: Key, // the key last put, kept only while open: where a run of puts is going (see put)
}

@(require_results)
page :: #force_inline proc(p: ^Pager, no: Page_No) -> ^Page {
	if len(p.dirty) != 0 {
		if pg, ok := p.dirty[no]; ok {
			return pg
		}
	}
	return p.disk.page(p.disk.data, no)
}

// Whether a page read from storage is well-formed (and, when descending from a parent, at the expected level).
// EMPTY_PAGE is what lazy storage returns on a cache miss (level 0, count 0): allowed without failing the pager.
@(private, require_results)
page_ok :: #force_inline proc(p: ^Pager, pg: ^Page, expected_level := -1) -> bool {
	if pg == &EMPTY_PAGE {
		return true
	}
	if pg == nil {
		p.failed = true
		return false
	}
	if expected_level >= 0 && int(pg.level) != expected_level ||
	   pg.level == 0 && int(pg.count) > LEAF_CAP ||
	   pg.level > 0 && (int(pg.level) >= MAX_DEPTH || pg.count == 0 || int(pg.count) > BRANCH_CAP) {
		page_bad(p)
		return false
	}
	return true
}

// A tree found malformed: the store fails, unless something read in the step under way was not yet at hand. Then
// what stood in for it (EMPTY_PAGE, a leaf) may have been copied and written to where a branch is, and the step,
// which is undone, read the nonsense it made itself (see step_doubtful).
@(private)
page_bad :: proc(p: ^Pager) {
	if p.step && p.disk.missed != nil && p.disk.missed(p.disk.data) != p.step_missed {
		return
	}
	p.failed = true
}

@(private)
page_new :: proc(p: ^Pager, level: u16) -> (no: Page_No, pg: ^Page) {
	if len(p.free) > 0 && !p.step {
		no = pop(&p.free)
	} else {
		no = p.next
		p.next += 1
	}
	pg = new(Page)
	pg.level = level
	p.dirty[no] = pg
	if p.step {
		p.fresh[no] = {}
	}
	return
}

@(private)
page_drop :: proc(p: ^Pager, no: Page_No) {
	if pg, ok := p.dirty[no]; ok {
		if p.step {
			if no not_in p.fresh {
				append(&p.retired, no)
				return
			}
			delete_key(&p.fresh, no)
			free(pg)
			delete_key(&p.dirty, no)
			return
		}
		free(pg)
		delete_key(&p.dirty, no)
		append(&p.free, no)
	} else {
		append(&p.pending, no)
	}
}

// A writable version of the page, which may live under a new number.
@(private)
page_own :: proc(p: ^Pager, no: Page_No, expected_level := -1) -> (Page_No, ^Page) {
	if pg, ok := p.dirty[no]; ok {
		if !page_ok(p, pg, expected_level) {
			return no, nil
		}
		if !p.step || no in p.fresh {
			return no, pg
		}
		fresh, copy := page_new(p, 0)
		copy^ = pg^
		append(&p.retired, no)
		return fresh, copy
	}
	old := p.disk.page(p.disk.data, no)
	if !page_ok(p, old, expected_level) {
		return no, nil
	}
	fresh, pg := page_new(p, 0)
	pg^ = old^
	append(&p.pending, no)
	return fresh, pg
}

// First leaf index whose key is not less than `key`.
@(private)
leaf_find :: proc(pg: ^Page, key: ^Key) -> int #no_bounds_check {
	lo, hi := 0, int(pg.count)
	for lo < hi {
		mid := (lo + hi) / 2
		if key_cmp(&pg.leaf[mid].key, key) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// Index of the child that would hold `key`.
@(private)
branch_find :: proc(pg: ^Page, key: ^Key) -> int #no_bounds_check {
	lo, hi := 1, int(pg.count)
	for lo < hi {
		mid := (lo + hi) / 2
		if key_cmp(&pg.branch[mid].key, key) <= 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo - 1
}

@(private)
page_sum :: proc(pg: ^Page) -> (s: Sum) #no_bounds_check {
	if pg.level == 0 {
		for &e in pg.leaf[:pg.count] {
			s.print += e.val
		}
		s.count = int(pg.count)
	} else {
		for &e in pg.branch[:pg.count] {
			s.print += e.sum
			s.count += int(e.count)
		}
	}
	return
}

@(private)
branch_of :: proc(key: Key, no: Page_No, pg: ^Page) -> Branch {
	s := page_sum(pg)
	return {key, s.print, u64(s.count), no}
}

@(require_results)
tree_get :: proc(p: ^Pager, t: Tree, key: Key) -> (val: Print, ok: bool) #no_bounds_check {
	key := key
	if t.root == 0 {
		return
	}
	pg := page(p, t.root)
	if !page_ok(p, pg) {
		return
	}
	for pg.level > 0 {
		child := page(p, pg.branch[branch_find(pg, &key)].child)
		if !page_ok(p, child, int(pg.level) - 1) {
			return
		}
		pg = child
	}
	i := leaf_find(pg, &key)
	if i < int(pg.count) && pg.leaf[i].key == key {
		return pg.leaf[i].val, true
	}
	return
}

// Inserts or replaces.
tree_put :: proc(p: ^Pager, t: ^Tree, key: Key, val: Print) {
	key := key
	if t.root == 0 {
		no, pg := page_new(p, 0)
		pg.leaf[0] = {key, val}
		pg.count = 1
		t.root = no
		t.last = key
		return
	}
	left, split, right, _, ok := put(p, t.root, &key, val, t.last)
	if !ok {
		return
	}
	t.last = key
	t.root = left
	if right.child != 0 {
		lp := page(p, left)
		if !page_ok(p, lp) {
			return
		}
		if int(lp.level) + 1 >= MAX_DEPTH {
			page_bad(p)
			return
		}
		no, pg := page_new(p, lp.level + 1)
		pg.branch[0] = branch_of({}, left, lp)
		pg.branch[1] = right
		pg.branch[1].key = split
		pg.count = 2
		t.root = no
	}
}

// A page that is full splits in two halves; but appended to, at the right edge, it stays full and the new key begins
// another; and put to where the key last put went, just after it, as keys in order are put before others already there
// (the end of a list, had first, and then all that comes before it), it splits there, and the run goes on in the left
// page until it is full, and then in pages of its own, each left full: in halves, every one would stay half empty.
@(private)
put :: proc(p: ^Pager, no: Page_No, key: ^Key, val: Print, last: Key, expected_level := -1) -> (left: Page_No, split: Key, right: Branch, run: bool, ok: bool) {
	pg: ^Page
	left, pg = page_own(p, no, expected_level)
	if pg == nil {
		return
	}

	if pg.level == 0 {
		i := leaf_find(pg, key)
		n := int(pg.count)
		if i < n && pg.leaf[i].key == key^ {
			pg.leaf[i].val = val
			ok = true
			return
		}
		if n < LEAF_CAP {
			copy(pg.leaf[i + 1:n + 1], pg.leaf[i:n])
			pg.leaf[i] = {key^, val}
			pg.count += 1
			ok = true
			return
		}
		// A run, though at the right edge: so that the branches above it, before what comes after, fill too.
		run = i > 0 && pg.leaf[i - 1].key == last
		at := n if i == n else i if run else n / 2
		r_no, r := page_new(p, 0)
		r.count = u16(copy(r.leaf[:], pg.leaf[at:n]))
		pg.count = u16(at)
		into, j := pg, i
		if i >= at && (i > at || at == n) {
			into, j = r, i - at
		}
		m := int(into.count)
		copy(into.leaf[j + 1:m + 1], into.leaf[j:m])
		into.leaf[j] = {key^, val}
		into.count += 1
		split = r.leaf[0].key
		right = branch_of(split, r_no, r)
		ok = true
		return
	}

	i := branch_find(pg, key)
	child, child_split, child_right, child_run, child_ok := put(p, pg.branch[i].child, key, val, last, int(pg.level) - 1)
	if !child_ok {
		return
	}
	cp := page(p, child)
	if cp == nil {
		p.failed = true
		return
	}
	pg.branch[i] = branch_of(pg.branch[i].key, child, cp)
	if child_right.child == 0 {
		ok = true
		return
	}
	child_right.key = child_split
	i += 1
	n := int(pg.count)
	if n < BRANCH_CAP {
		copy(pg.branch[i + 1:n + 1], pg.branch[i:n])
		pg.branch[i] = child_right
		pg.count += 1
		ok = true
		return
	}
	run = child_run
	at := n if i == n else i if run else n / 2
	r_no, r := page_new(p, pg.level)
	r.count = u16(copy(r.branch[:], pg.branch[at:n]))
	pg.count = u16(at)
	into, j := pg, i
	if i >= at && (i > at || at == n) {
		into, j = r, i - at
	}
	m := int(into.count)
	copy(into.branch[j + 1:m + 1], into.branch[j:m])
	into.branch[j] = child_right
	into.count += 1
	split = r.branch[0].key
	right = branch_of(split, r_no, r)
	ok = true
	return
}

tree_delete :: proc(p: ^Pager, t: ^Tree, key: Key) -> bool {
	key := key
	if _, ok := tree_get(p, t^, key); !ok {
		return false
	}
	root, ok := del(p, t.root, &key)
	if !ok {
		return false
	}
	t.root = root
	for t.root != 0 {
		pg := page(p, t.root)
		if pg == nil || pg == &EMPTY_PAGE {
			if pg == nil {
				p.failed = true
			}
			break
		}
		if pg.count == 0 {
			page_drop(p, t.root)
			t.root = 0
		} else if !page_ok(p, pg) {
			break
		} else if pg.level > 0 && pg.count == 1 {
			child := pg.branch[0].child
			page_drop(p, t.root)
			t.root = child
		} else {
			break
		}
	}
	return true
}

@(private)
del :: proc(p: ^Pager, old: Page_No, key: ^Key, expected_level := -1) -> (Page_No, bool) {
	no, pg := page_own(p, old, expected_level)
	if pg == nil {
		return old, false
	}
	if pg.level == 0 {
		i := leaf_find(pg, key)
		n := int(pg.count)
		if i >= n || pg.leaf[i].key != key^ {
			return no, true
		}
		copy(pg.leaf[i:n - 1], pg.leaf[i + 1:n])
		pg.count -= 1
		return no, true
	}

	i := branch_find(pg, key)
	child, ok := del(p, pg.branch[i].child, key, int(pg.level) - 1)
	if !ok {
		return no, false
	}
	cp := page(p, child)
	if cp == nil {
		p.failed = true
		return no, false
	}
	pg.branch[i] = branch_of(pg.branch[i].key, child, cp)

	cap := LEAF_CAP if cp.level == 0 else BRANCH_CAP
	if int(cp.count) >= cap / 4 {
		return no, true
	}
	if cp.count == 0 {
		page_drop(p, child)
		branch_remove(pg, i)
		return no, true
	}
	// Merge with a neighbour when both fit with room to spare.
	l := i - 1 if i > 0 else i
	if l + 1 >= int(pg.count) {
		return no, true
	}
	a, b := pg.branch[l].child, pg.branch[l + 1].child
	ap0, bp0 := page(p, a), page(p, b)
	if !page_ok(p, ap0, int(pg.level) - 1) || !page_ok(p, bp0, int(pg.level) - 1) {
		return no, false
	}
	if ap0 == &EMPTY_PAGE || bp0 == &EMPTY_PAGE {
		return no, true
	}
	if int(ap0.count) + int(bp0.count) > cap * 3 / 4 {
		return no, true
	}
	a_no, ap := page_own(p, a, int(pg.level) - 1)
	if ap == nil {
		return no, false
	}
	bp := page(p, b)
	if !page_ok(p, bp, int(pg.level) - 1) || bp == &EMPTY_PAGE {
		return no, bp == &EMPTY_PAGE
	}
	n := int(ap.count)
	if ap.level == 0 {
		copy(ap.leaf[n:], bp.leaf[:bp.count])
	} else {
		copy(ap.branch[n:], bp.branch[:bp.count])
		ap.branch[n].key = pg.branch[l + 1].key
	}
	ap.count += bp.count
	page_drop(p, b)
	pg.branch[l] = branch_of(pg.branch[l].key, a_no, ap)
	branch_remove(pg, l + 1)
	return no, true
}

@(private)
branch_remove :: proc(pg: ^Page, i: int) {
	n := int(pg.count)
	copy(pg.branch[i:n - 1], pg.branch[i + 1:n])
	pg.count -= 1
}

// Count and fingerprint of every key less than `key`.
@(require_results)
tree_prefix :: proc(p: ^Pager, t: Tree, key: Key) -> (s: Sum) #no_bounds_check {
	key := key
	if t.root == 0 {
		return
	}
	pg := page(p, t.root)
	if !page_ok(p, pg) {
		return
	}
	for pg.level > 0 {
		i := branch_find(pg, &key)
		for &e in pg.branch[:i] {
			s.count += int(e.count)
			s.print += e.sum
		}
		child := page(p, pg.branch[i].child)
		if !page_ok(p, child, int(pg.level) - 1) {
			return {}
		}
		pg = child
	}
	i := leaf_find(pg, &key)
	for &e in pg.leaf[:i] {
		s.print += e.val
	}
	s.count += i
	return
}

// Count and fingerprint of lo <= key < hi.
@(require_results)
tree_range :: proc(p: ^Pager, t: Tree, lo, hi: Key) -> Sum {
	if !key_less(lo, hi) {
		return {}
	}
	a, b := tree_prefix(p, t, lo), tree_prefix(p, t, hi)
	return {b.count - a.count, b.print - a.print}
}

// The key with exactly `rank` keys below it.
@(require_results)
tree_select :: proc(p: ^Pager, t: Tree, rank: int) -> (key: Key, ok: bool) {
	if t.root == 0 || rank < 0 {
		return
	}
	rank := rank
	pg := page(p, t.root)
	if !page_ok(p, pg) {
		return
	}
	for pg.level > 0 {
		i := 0
		for ; i < int(pg.count) && rank >= int(pg.branch[i].count); i += 1 {
			rank -= int(pg.branch[i].count)
		}
		if i == int(pg.count) {
			return
		}
		child := page(p, pg.branch[i].child)
		if !page_ok(p, child, int(pg.level) - 1) {
			return
		}
		pg = child
	}
	if rank >= int(pg.count) {
		return
	}
	return pg.leaf[rank].key, true
}

MAX_DEPTH :: 12 // 56^11 leaves

// An ordered walk. Invalidated by mutation.
Cursor :: struct {
	pager: ^Pager,
	hi:    Key,
	path:  [MAX_DEPTH]struct {
		pg: ^Page,
		i:  int,
	},
	depth: int,
}

@(require_results)
tree_scan :: proc(p: ^Pager, t: Tree, lo, hi: Key) -> (c: Cursor) {
	lo := lo
	c.pager = p
	c.hi = hi
	if t.root == 0 {
		return
	}
	pg := page(p, t.root)
	if !page_ok(p, pg) {
		return
	}
	for pg.level > 0 {
		i := branch_find(pg, &lo)
		c.path[c.depth] = {pg, i}
		c.depth += 1
		child := page(p, pg.branch[i].child)
		if !page_ok(p, child, int(pg.level) - 1) {
			c.depth = 0
			return
		}
		pg = child
	}
	c.path[c.depth] = {pg, leaf_find(pg, &lo)}
	c.depth += 1
	return
}

@(require_results)
tree_next :: proc(c: ^Cursor) -> (leaf: Leaf, ok: bool) {
	for c.depth > 0 {
		top := &c.path[c.depth - 1]
		if top.i < int(top.pg.count) {
			if top.pg.level == 0 {
				leaf = top.pg.leaf[top.i]
				top.i += 1
				return leaf, key_cmp(&leaf.key, &c.hi) < 0
			}
			// A child past the first begins at its key: one beginning at or past the end holds nothing scanned for, and is
			// not read, as a leaf not at hand would be, empty, and those after it read in turn to the tree's end.
			if top.i > 0 && key_cmp(&top.pg.branch[top.i].key, &c.hi) >= 0 {
				c.depth = 0
				return
			}
			child := page(c.pager, top.pg.branch[top.i].child)
			if !page_ok(c.pager, child, int(top.pg.level) - 1) {
				c.depth = 0
				return
			}
			c.path[c.depth] = {child, 0}
			c.depth += 1
			continue
		}
		c.depth -= 1
		if c.depth > 0 {
			c.path[c.depth - 1].i += 1
		}
	}
	return
}
