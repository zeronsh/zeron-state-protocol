package zsp

import "base:runtime"
import "core:hash/xxhash"
import "core:slice"
import "core:sync"

SEGMENT :: #config(ZSP_SEGMENT, 16 << 20)
RECORD_HEAD :: 8
ROLLED :: 0xffff_ffff_7a73_7021
MAX_RECORD :: SEGMENT / 2
MAX_COMMIT :: min(MAX_RECORD, MAX_FRAME - 64)
CHECKPOINT_TAIL :: SEGMENT / 4
CHECKPOINT_DIRTY :: #config(ZSP_CHECKPOINT_DIRTY, 1024)
#assert(CHECKPOINT_DIRTY >= 64, "ZSP_CHECKPOINT_DIRTY: fewer than 64 pages, and a checkpoint is due at nearly every commit")
BUFFER_KEEP :: 64 << 10

Store :: struct {
	using pager: Pager,
	shelf:       Tree,
	cells:       Tree,
	waste:       Tree,
	outbox:      Tree,
	repair:      Tree,
	used:        Tree,
	numbers:     Tree,
	voids:       Tree,
	mine:        u64,
	voided:      [dynamic]Id,
	void_gen:    u64,
	void_stale:  ^[dynamic]Id,
	own:         bool,
	unmarked:    bool,
	whole:       bool,
	whole_kept:  bool,
	entire:      bool,
	entire_kept: bool,
	stale:       ^[dynamic]Id,
	revealed:    ^[dynamic]Key,
	replayed:    [dynamic]Key,
	clock:       u64,
	generation:  u64,

	buf:         [dynamic]byte,
	buf_base:    u64,
	flushed:     int,
	checkpoint:  u64,
	synced:      u64,
	serial:      u64,
	serial_kept: u64,
	forgot:      u64,

	events:      Ring,
	scope_roster: ^Roster,

	replaying:   bool,
	remote:      ^Remote,
	more:        bool,
	replay_at:   u64,
	replay_tail: u64,
	repair_at:   Key,
	repair_added: [dynamic]Id,
	evac:        Evacuation,
	evacuated:   [dynamic]u64,
	dropped:     [dynamic]u64,

	flight:      Flight,
}

Flight :: struct {
	log:        u64,
	log_upto:   u64,
	again:      bool,
	step:       enum u8 {
		None,
		Durable,
		Header,
	},
	pages:      u64,
	point:      Header,
	point_tail: Header_Tail,
	reuse:      [dynamic]Page_No,
	victims:    [dynamic]u64,
}

FLIGHT_DIRTY :: 2 * CHECKPOINT_DIRTY

@(private)
flight_tokens: u64

@(private)
flight_token :: proc() -> u64 {
	return sync.atomic_add(&flight_tokens, 1) + 1
}

Header :: struct {
	magic:      [8]byte,
	generation: u64,
	log:        u64,
	clock:      u64,
	serial:     u64,
	forgot:     u64,
	shelf:      Page_No,
	cells:      Page_No,
	waste:      Page_No,
	outbox:     Page_No,
	repair:     Page_No,
	next:       Page_No,
	sum:        u64,
}
MAGIC :: [8]byte{'z', 's', 'p', '-', 't', 'r', 'e', '4'}
MAGIC_FIRST :: [8]byte{'z', 's', 'p', '-', 't', 'r', 'e', '3'}
HEADER_PAGES :: 2

Header_Tail :: struct {
	flags:   Tail_Flags,
	used:    Page_No,
	numbers: Page_No,
	voids:   Page_No,
	mine:    u64,
	sum:     u64,
}

Tail_First :: struct {
	flags: Tail_Flags,
	used:  Page_No,
	sum:   u64,
}
Tail_Flags :: bit_field u64 {
	whole:  bool | 1,
	entire: bool | 1,
	_:      u64  | 62,
}

@(private)
Place :: struct {
	off: u64,
	len: int,
	kind: Kind,
}

@(private)
place_pack :: proc(p: Place) -> Print {
	return {p.off, u64(p.len) << 8 | u64(p.kind)}
}

@(private)
place_unpack :: proc(v: Print) -> Place {
	return {v[0], int(v[1] >> 8), Kind(v[1] & 0xff)}
}

@(private)
cell_key :: proc(row: Id, slot: Slot, kind: Kind, stamp: Stamp) -> Key {
	piece := u64(1) if kind == .Piece else 0
	return {row[0], row[1], u64(slot) << 8 | piece, stamp.time, stamp.salt}
}

@(private)
kind_outranks :: proc(kind, held: Kind) -> bool {
	return kind == .Value && held == .Bundle
}

@(private)
cell_unkey :: proc(l: Leaf) -> (c: Cell, at: Place) {
	at = place_unpack(l.val)
	c.row = {l.key[0], l.key[1]}
	c.slot = Slot(l.key[2] >> 8)
	c.kind = at.kind
	c.stamp = {l.key[3], l.key[4]}
	return
}

@(require_results)
cell_print :: proc(c: ^Cell) -> (p: Print) {
	b: [34]byte = ---
	put_u64(b[0:], c.row[0])
	put_u64(b[8:], c.row[1])
	b[16] = byte(c.slot)
	b[17] = byte(c.kind)
	put_u64(b[18:], c.stamp.time)
	put_u64(b[26:], c.stamp.salt)
	h := sha256(b[:])
	return {get_u64(h[0:]), get_u64(h[8:])}
}

@(require_results)
store_open :: proc(s: ^Store, disk: Disk, ring := 256) -> bool {
	s.disk = disk
	ring_init(&s.events, ring)

	best, tail, sound := store_header(disk)
	if !sound {
		s.failed = true
		return false
	}
	s.generation = best.generation
	s.clock = best.clock
	s.serial, s.serial_kept = best.serial, best.serial
	s.forgot = best.forgot
	s.checkpoint = best.log
	s.shelf.root, s.cells.root = best.shelf, best.cells
	s.waste.root, s.outbox.root = best.waste, best.outbox
	s.repair.root = best.repair
	s.used.root = tail.used
	s.numbers.root, s.voids.root = tail.numbers, tail.voids
	s.mine = tail.mine
	s.whole, s.whole_kept = tail.flags.whole, tail.flags.whole
	s.entire, s.entire_kept = tail.flags.entire, tail.flags.entire
	s.next = max(best.next, HEADER_PAGES)
	if s.remote != nil {
		s.next = TEMP_PAGES
	}
	if store_lazy(s) {
		s.buf_base = max(u64)
		s.replaying = true
		s.replay_at, s.replay_tail = s.checkpoint, s.checkpoint
		return true
	}
	if best.generation > 0 && !s.disk.page_sync(s.disk.data) {
		s.failed = true
		return false
	}
	if !find_free(s) {
		s.failed = true
		return false
	}
	s.revealed = &s.replayed if s.own else nil
	replayed := replay(s)
	s.revealed = nil
	replayed or_return
	if s.failed {
		return false
	}
	if best.generation == 0 && s.own && !s.unmarked {
		s.whole = true
	}
	return true
}

store_close :: proc(s: ^Store) {
	for _, pg in s.dirty {
		free(pg)
	}
	delete(s.dirty)
	delete(s.replayed)
	delete(s.free)
	delete(s.pending)
	delete(s.buf)
	delete(s.repair_added)
	delete(s.evacuated)
	delete(s.dropped)
	delete(s.voided)
	delete(s.flight.reuse)
	delete(s.flight.victims)
	delete(s.fresh)
	delete(s.retired)
	ring_destroy(&s.events)
	s.disk.close(s.disk.data)
	s^ = {}
}

@(private)
store_header :: proc(disk: Disk) -> (best: Header, tail: Header_Tail, sound: bool) {
	there := 0
	older := 0
	for i in Page_No(0) ..< HEADER_PAGES {
		pg := disk.page(disk.data, i)
		if pg == nil {
			continue
		}
		if !slice.all_of(([^]byte)(pg)[:size_of(Page)], 0) {
			there += 1
		}
		h := (^Header)(pg)^
		if h.sum != header_sum(&h) {
			continue
		}
		if (h.magic == MAGIC || h.magic == MAGIC_FIRST) && h.generation >= best.generation {
			best = h
			tail = header_tail(&best, rawptr(uintptr(pg) + size_of(Header)))
		} else {
			magic := MAGIC
			if slice.equal(h.magic[:7], magic[:7]) && h.magic[7] >= '0' && h.magic[7] < magic[7] && h.generation > 0 {
				older += 1
			}
		}
	}
	if best.generation > 0 {
		return best, tail, true
	}
	if there >= HEADER_PAGES && older != there {
		return best, tail, false
	}
	if disk.missed != nil {
		return best, tail, there == 0 || older == there
	}
	end, known := disk.log_end(disk.data)
	if !known {
		return best, tail, false
	}
	if end == 0 {
		return best, tail, there < HEADER_PAGES || older == there
	}
	first: [1]byte
	return best, tail, disk.log_read(disk.data, 0, first[:]) == .Read
}

store_since :: proc(s: ^Store, from: u64, budget: int, data: rawptr, each: proc(data: rawptr, c: ^Cell)) -> u64 {
	WINDOW :: 1 << 20
	end := store_tail(s)
	at := from
	for at < end && at - from < u64(budget) {
		limit := min(end, (at / SEGMENT + 1) * SEGMENT)
		size := min(limit - at, WINDOW)
		for {
			got := size
			part := make([]byte, size)
			defer delete(part)
			if read := s.disk.log_read(s.disk.data, at, part); read != .Read {
				failed: bool
				if read == .Absent {
					got, failed = log_size(s.disk, at, size)
				}
				if !failed && got > 0 {
					read = s.disk.log_read(s.disk.data, at, part[:got])
					failed = read == .Failed
					got = got if read == .Read else 0
				}
				if read == .Failed || failed {
					s.failed = true
					return at
				}
			}
			pos := 0
			for pos < int(got) {
				n := record_at(part[pos:got])
				if n == 0 {
					break
				}
				r := Reader{buf = part[pos + RECORD_HEAD:][:n]}
				row: Id
				for r.pos < len(r.buf) {
					c := read_cell(&r, row) or_break
					row = c.row
					each(data, &c)
				}
				pos += RECORD_HEAD + n
			}
			if pos > 0 {
				at += u64(pos)
				break
			}
			if got == size && size < limit - at {
				size = limit - at
				continue
			}
			next := limit
			for p in 1 ..< int(got) {
				if record_at(part[p:got]) > 0 {
					next = at + u64(p)
					break
				}
			}
			at = next
			break
		}
	}
	return min(at, end)
}

@(require_results)
store_clock :: proc(disk: Disk) -> (clock: u64, ok: bool) {
	h, _, sound := store_header(disk)
	if !sound {
		return 0, false
	}
	_, failed := log_scan(disk, h.log, &h.clock, proc(data: rawptr, _: u64, body: []byte) {
		clock := (^u64)(data)
		r := Reader{buf = body}
		row: Id
		for r.pos < len(r.buf) {
			c := read_cell(&r, row) or_break
			row = c.row
			clock^ = max(clock^, c.stamp.time)
		}
	})
	return h.clock, !failed
}

@(private)
header_sum :: proc(h: ^Header) -> u64 {
	b := ([^]byte)(h)[:offset_of(Header, sum)]
	return xxhash.XXH64(b)
}

@(private)
tail_sum :: proc(h: ^Header, t: ^$T) -> u64 {
	b: [offset_of(T, sum) + 8]byte
	copy(b[:], ([^]byte)(t)[:offset_of(T, sum)])
	put_u64(b[offset_of(T, sum):], h.sum)
	return xxhash.XXH64(b[:]) | 1
}

@(private)
header_tail :: proc(h: ^Header, at: rawptr) -> (tail: Header_Tail) {
	if h.magic == MAGIC {
		tail = (^Header_Tail)(at)^
		return tail if tail.sum == tail_sum(h, &tail) else {}
	}
	first := (^Tail_First)(at)^
	if first.sum != tail_sum(h, &first) {
		return {}
	}
	return {flags = first.flags, used = first.used}
}

@(private)
find_free :: proc(s: ^Store) -> bool {
	used := make([]bool, s.next, context.temp_allocator)
	for i in 0 ..< HEADER_PAGES {
		used[i] = true
	}
	mark :: proc(s: ^Store, used: []bool, no: Page_No, level: int) -> bool {
		if no < HEADER_PAGES || no >= u64(len(used)) || used[no] {
			return false
		}
		used[no] = true
		if level == 0 {
			return true
		}
		pg := page(s, no)
		if !page_ok(s, pg, level) {
			return false
		}
		for &e in pg.branch[:pg.count] {
			mark(s, used, e.child, level - 1) or_return
		}
		return true
	}
	for t in ([]Tree{s.shelf, s.cells, s.waste, s.outbox, s.repair, s.used, s.numbers, s.voids}) {
		if t.root != 0 {
			pg := page(s, t.root)
			if !page_ok(s, pg) {
				return false
			}
			mark(s, used, t.root, int(pg.level)) or_return
		}
	}
	#reverse for u, i in used {
		if !u {
			append(&s.free, Page_No(i))
		}
	}
	return true
}

@(private)
replay :: proc(s: ^Store) -> bool {
	s.buf_base = max(u64)
	tail, failed := log_scan(s.disk, s.checkpoint, s, proc(data: rawptr, pos: u64, body: []byte) {
		replay_record((^Store)(data), pos, body)
	})
	if failed {
		s.failed = true
		return false
	}
	end, known := s.disk.log_end(s.disk.data)
	if !known {
		s.failed = true
		return false
	}
	if tail < end {
		s.disk.log_truncate(s.disk.data, tail)
	}
	ring_clear(&s.events)
	s.buf_base = tail
	s.synced = s.checkpoint
	if tail > s.checkpoint && s.disk.log_replayed != nil && !s.disk.log_replayed(s.disk.data, s.checkpoint) {
		s.failed = true
		return false
	}
	return true
}

@(private)
log_scan :: proc(disk: Disk, from: u64, data: rawptr, each: proc(data: rawptr, pos: u64, body: []byte)) -> (tail: u64, failed: bool) {
	tail = from
	end, known := disk.log_end(disk.data)
	if !known {
		return tail, true
	}
	for at := from; at < end; at = (at / SEGMENT + 1) * SEGMENT {
		size := min(end, (at / SEGMENT + 1) * SEGMENT) - at
		part := make([]byte, size)
		defer delete(part)
		for {
			switch disk.log_read(disk.data, at, part[:size]) {
			case .Read:
			case .Failed:
				return tail, true
			case .Absent:
				if size, failed = log_size(disk, at, size); failed {
					return
				}
				if size > 0 {
					continue
				}
			}
			break
		}
		last := 0
		for pos := 0; pos < int(size); {
			n := record_at(part[pos:size])
			if n == 0 {
				pos += 1
				continue
			}
			each(data, at + u64(pos), part[pos + RECORD_HEAD:][:n])
			pos += RECORD_HEAD + n
			last = pos
			tail = at + u64(pos)
		}
		if int(size) - last >= RECORD_HEAD && rolled(part[int(size) - RECORD_HEAD:size]) {
			tail = (at / SEGMENT + 1) * SEGMENT
		}
	}
	return
}

@(private)
rolled :: proc(last: []byte) -> bool {
	return len(last) == RECORD_HEAD && get_u64(last) == ROLLED
}

@(private)
log_size :: proc(disk: Disk, at, size: u64) -> (n: u64, failed: bool) {
	lo, hi := u64(0), size
	b: [1]byte
	for lo < hi {
		mid := (lo + hi + 1) / 2
		switch disk.log_read(disk.data, at + mid - 1, b[:]) {
		case .Read:
			lo = mid
		case .Absent:
			hi = mid - 1
		case .Failed:
			return lo, true
		}
	}
	return lo, false
}

@(private)
record_at :: proc(b: []byte) -> int {
	if len(b) <= RECORD_HEAD {
		return 0
	}
	size := get_u32(b)
	kind := b[RECORD_HEAD]
	if size == 0 || u64(size) > u64(len(b) - RECORD_HEAD) || kind < u8(min(Kind)) || kind > u8(max(Kind)) {
		return 0
	}
	n := int(size)
	return n if record_sum(b[RECORD_HEAD:][:n]) == get_u32(b[4:]) else 0
}

OWN_MARK :: u8(0)

@(private)
replay_record :: proc(s: ^Store, pos: u64, body: []byte) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	r := Reader{buf = body}
	row: Id
	applied := make([dynamic]Id, context.temp_allocator)
	own := false
	for r.pos < len(r.buf) {
		if r.pos == len(r.buf) - 1 && r.buf[r.pos] == OWN_MARK {
			own = true
			break
		}
		c := read_cell(&r, row) or_break
		row = c.row
		off := pos + RECORD_HEAD + u64(r.pos - len(c.body))
		if !apply(s, &c, off, 0, true) {
			waste_add(s, off, len(c.body))
		} else {
			append(&applied, c.row)
		}
	}
	s.unmarked ||= !own
	if own && s.own {
		for id in applied {
			tree_put(s, &s.outbox, {id[0], id[1], 0, 0, 0}, {})
		}
	}
}

@(private)
record_sum :: proc(b: []byte) -> u32 {
	return u32(xxhash.XXH64(b))
}

@(require_results)
store_tail :: proc(s: ^Store) -> u64 {
	return s.buf_base + u64(len(s.buf))
}

RECORD_EMPTY :: RECORD_HEAD + 1
RECORD_CELL :: 48

@(require_results)
record_cost :: #force_inline proc "contextless" (body: int) -> int {
	return RECORD_CELL + body
}

@(require_results)
record_fits :: #force_inline proc "contextless" (size: int) -> bool {
	return size <= MAX_COMMIT
}

@(require_results)
record_size :: proc(cells: []Cell) -> int {
	size := RECORD_EMPTY
	for &c in cells {
		size += record_cost(len(c.body))
	}
	return size
}

store_commit :: proc(s: ^Store, cells: []Cell, origin: u32 = 0, own := false) -> (accepted: int) {
	if s.failed {
		return 0
	}
	if s.flight.step != .None && len(s.dirty) > FLIGHT_DIRTY {
		if !flight_land(s) {
			return 0
		}
	}
	size := record_size(cells)
	assert(size <= MAX_RECORD)
	tail := store_tail(s)
	if tail % SEGMENT + u64(size) > SEGMENT {
		if !log_roll(s) {
			return 0
		}
	} else if len(s.buf) > BUFFER_KEEP && s.flushed == len(s.buf) {
		s.buf_base = tail
		clear(&s.buf)
		s.flushed = 0
	}

	start := len(s.buf)
	append(&s.buf, 0, 0, 0, 0, 0, 0, 0, 0)
	row: Id
	ring_begin(&s.events)
	for &c in cells {
		at := len(s.buf)
		write_cell(&s.buf, &c, accepted > 0 && c.row == row)
		off := s.buf_base + u64(len(s.buf) - len(c.body))
		if apply(s, &c, off, origin, false) {
			accepted += 1
			row = c.row
		} else {
			resize(&s.buf, at)
		}
	}
	ring_end(&s.events)
	if accepted == 0 {
		resize(&s.buf, start)
		return
	}
	if own {
		append(&s.buf, OWN_MARK)
	}
	body := s.buf[start + RECORD_HEAD:]
	put_u32(s.buf[start:], u32(len(body)))
	put_u32(s.buf[start + 4:], record_sum(body))
	return
}

@(private)
apply :: proc(s: ^Store, c: ^Cell, off: u64, origin: u32, replaying: bool) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	key := cell_key(c.row, c.slot, c.kind, c.stamp)
	bounds := scope_bounds(s, row_scope(c.row))
	g, bounded := Signer{}, false
	if bounds {
		g, bounded = store_signer(s, c)
	}
	if old, ok := tree_get(s, s.cells, key); ok && !kind_outranks(c.kind, place_unpack(old).kind) {
		if body_same(s, old, c) && place_unpack(old).kind == c.kind {
			at := place_unpack(old)
			if !replaying || at.off >= off {
				return false
			}
			waste_add(s, at.off, at.len)
			tree_put(s, &s.cells, key, place_pack({off, len(c.body), c.kind}))
			return true
		}
		if !bounded {
			if !cell_equivocates(s, old, key, c) && !bound_twins(s, old, key, c) {
				return false
			}
			before := row_places(s, c.row)
			return void_heard(s, c, origin, replaying, before, void_twin(s, c, key, off, old))
		}
		if void_holds(s, key, c) {
			return false
		}
		kin := number_kin(s, c, g, key)
		if len(kin) == 0 {
			return false
		}
		before := row_places(s, c.row)
		return void_heard(s, c, origin, replaying, before, number_clash(s, c, key, off, g, kin[:]))
	}
	if s.voids.root != 0 {
		for variant in ([]u64{0, VARIANT}) {
			vk := void_key(key, c.kind, variant)
			if old, ok := tree_get(s, s.voids, vk); ok && (!bounded || body_same(s, old, c)) {
				at := place_unpack(old)
				if replaying && at.off < off && body_same(s, old, c) {
					waste_add(s, at.off, at.len)
					tree_put(s, &s.voids, vk, place_pack({off, len(c.body), c.kind}))
					return true
				}
				if !replaying {
					void_told(s, c.row)
				}
				if !bounded {
					before := row_places(s, c.row)
					return void_heard(s, c, origin, replaying, before, void_rival(s, c, key, off))
				}
				if !void_revives(s, c, key, g) {
					return false
				}
				tree_delete(s, &s.voids, vk)
				waste_add(s, at.off, at.len)
				s.void_gen += 1
				break
			}
		}
	}
	if bounded {
		if kin := number_kin(s, c, g, key); len(kin) > 0 {
			before := row_places(s, c.row)
			return void_heard(s, c, origin, replaying, before, number_clash(s, c, key, off, g, kin[:]))
		}
	}
	if grave, ok := row_grave(s, c.row); (ok && (c.kind != .Grave || !stamp_less(grave, c.stamp))) || slot_refuses(s, c.row, c.slot, c.kind, c.stamp, c.body) {
		stale_add(s, c.row)
		if bounded && void_keep(s, c, key, off, g) {
			return true
		}
		if info := roster_scope(s.scope_roster, row_scope(c.row)) if s.scope_roster != nil else nil; info != nil {
			cell_spend(s, info, c)
		}
		return false
	}
	dead := make([dynamic]Leaf, context.temp_allocator)
	switch c.kind {
	case .Piece:
	case .Bundle:
		signed := scope_signed(s, row_scope(c.row))
		c_author, c_ok := u64(0), false
		if signed {
			c_author, c_ok = cell_signed_author(.Bundle, c.body)
		}
		for i in 0 ..< int(get_u32(c.body)) {
			k := cell_key(c.row, c.slot, .Piece, bundle_at(c.body, i))
			if v, ok := tree_get(s, s.cells, k); ok {
				at := place_unpack(v)
				if at.kind != .Piece {
					continue
				}
				if signed {
					old_head := log_bytes(s, at.off, min(at.len, 10))
					if old_head == nil {
						continue
					}
					old_author, old_ok := cell_signed_author(.Piece, old_head)
					if !c_ok || !old_ok || old_author != c_author {
						continue
					}
				}
				append(&dead, Leaf{k, v})
			}
		}
		scan := tree_scan(s, s.cells, {c.row[0], c.row[1], u64(c.slot) << 8, 0, 0}, {c.row[0], c.row[1], u64(c.slot) << 8 | 1, 0, 0})
		for leaf in tree_next(&scan) {
			old, at := cell_unkey(leaf)
			if old.kind != .Bundle || !stamp_less(old.stamp, c.stamp) {
				continue
			}
			head := log_bytes(s, at.off, 4)
			if head == nil {
				continue
			}
			clear := clear_size(.Bundle, head)
			if clear > at.len {
				continue
			}
			need := min(at.len, clear + 10) if signed else clear
			old.body = log_bytes(s, at.off, need)
			if old.body == nil {
				continue
			}
			if signed {
				old_author, old_ok := cell_signed_author(.Bundle, old.body)
				if !c_ok || !old_ok || old_author != c_author {
					continue
				}
			}
			if bundle_subset(old.body, c.body) {
				append(&dead, leaf)
			}
		}
	case .Grave, .Place, .Value:
		hi := Key{c.row[0], c.row[1], (u64(c.slot) + 1) << 8, 0, 0}
		if c.kind == .Grave {
			hi[2] = max(u64)
		}
		scan := tree_scan(s, s.cells, {c.row[0], c.row[1], u64(c.slot) << 8, 0, 0}, hi)
		for leaf in tree_next(&scan) {
			old, _ := cell_unkey(leaf)
			if c.kind == .Grave || !stamp_less(c.stamp, old.stamp) {
				append(&dead, leaf)
			}
		}
	}

	before := row_places(s, c.row)
	print, shelved := Print{}, false
	if before.count > 0 {
		print, shelved = tree_get(s, s.shelf, before.keys[0])
	}
	if !shelved {
		print = row_print(s, c.row)
	}

	for leaf in dead {
		old, at := cell_unkey(leaf)
		print -= cell_print(&old)
		tree_delete(s, &s.cells, leaf.key)
		if bounds && void_retain(s, leaf) {
			continue
		}
		number_spend(s, leaf.key, leaf.val)
		waste_add(s, at.off, at.len)
	}
	s.clock = max(s.clock, c.stamp.time)
	print += cell_print(c)
	tree_put(s, &s.cells, key, place_pack({off, len(c.body), c.kind}))
	if bounded {
		tree_put(s, &s.numbers, number_key(g, c), {c.row[0], c.row[1]})
	}

	after := before
	#partial switch c.kind {
	case .Grave:
		after = {count = 1}
		after.keys[0] = place_key(graveyard(row_scope(c.row)), c.stamp.time, c.row)
	case .Place:
		after = row_places(s, c.row)
	}
	for k in before.keys[:before.count] {
		if !slice.contains(after.keys[:after.count], k) {
			tree_delete(s, &s.shelf, k)
		}
	}
	for k in after.keys[:after.count] {
		tree_put(s, &s.shelf, k, print)
	}
	unseen := before.count == 0 && print != cell_print(c)
	if unseen && after.count > 0 && s.revealed != nil {
		scan := row_scan(s, c.row)
		for leaf in tree_next(&scan) {
			if leaf.key != key {
				append(s.revealed, leaf.key)
			}
		}
	}
	if !replaying {
		origin := origin
		if unseen {
			origin = 0
		}
		ring_push(&s.events, {c.row, c.slot, c.kind, c.stamp, origin}, &before, &after, u32(record_cost(len(c.body))))
	}
	return true
}

@(private, require_results)
scope_signed :: proc(s: ^Store, scope: Scope) -> bool {
	if s.scope_roster == nil {
		return false
	}
	info := roster_scope(s.scope_roster, scope)
	return info != nil && .Signed in info.flags
}

@(private, require_results)
cell_signed_author :: proc(kind: Kind, body: []byte) -> (author: u64, ok: bool) {
	n := clear_size(kind, body)
	if n > len(body) {
		return 0, false
	}
	rd := Reader{buf = body, pos = n}
	author = read_varint(&rd)
	return author, !rd.bad
}

@(private)
stale_add :: proc(s: ^Store, row: Id) {
	if s.stale != nil {
		append(s.stale, row)
	}
}

@(require_results)
store_news :: proc(s: ^Store, row: Id, slot: Slot, kind: Kind, stamp: Stamp, body: []byte = nil) -> bool {
	key := cell_key(row, slot, kind, stamp)
	if v, ok := tree_get(s, s.cells, key); ok && !kind_outranks(kind, place_unpack(v).kind) {
		return false
	}
	if store_voided(s, key, kind) {
		return false
	}
	if grave, ok := row_grave(s, row); ok && (kind != .Grave || !stamp_less(grave, stamp)) {
		return false
	}
	return !slot_refuses(s, row, slot, kind, stamp, body)
}

@(private)
slot_refuses :: proc(s: ^Store, row: Id, slot: Slot, kind: Kind, stamp: Stamp, body: []byte = nil) -> bool {
	signed := scope_signed(s, row_scope(row))
	in_author, has_author := u64(0), false
	if signed && body != nil && (kind == .Piece || kind == .Bundle) {
		in_author, has_author = cell_signed_author(kind, body)
	}
	scan := tree_scan(s, s.cells, {row[0], row[1], u64(slot) << 8, 0, 0}, {row[0], row[1], u64(slot) << 8 | 1, 0, 0})
	for leaf in tree_next(&scan) {
		c, at := cell_unkey(leaf)
		if c.kind == .Bundle {
			if kind != .Piece && kind != .Bundle {
				continue
			}
			if signed && !has_author {
				continue
			}
			head := log_bytes(s, at.off, 4)
			if head == nil {
				continue
			}
			clear := clear_size(.Bundle, head)
			if clear > at.len {
				continue
			}
			need := min(at.len, clear + 10) if signed else clear
			c.body = log_bytes(s, at.off, need)
			if c.body == nil {
				continue
			}
			if signed {
				c_author, c_ok := cell_signed_author(.Bundle, c.body)
				if !c_ok || c_author != in_author {
					continue
				}
			}
			if kind == .Piece && bundle_has(c.body, stamp) {
				return true
			}
			if kind == .Bundle && body != nil && stamp_less(stamp, c.stamp) && bundle_subset(body, c.body) {
				return true
			}
		} else if !stamp_less(cell_floor(&c), stamp) {
			return true
		}
	}
	return false
}

Places :: struct {
	keys:  [MAX_PLACES]Key,
	count: int,
}

@(require_results)
row_places :: proc(s: ^Store, row: Id) -> (p: Places) {
	if grave, ok := row_grave(s, row); ok {
		p.keys[0] = place_key(graveyard(row_scope(row)), grave.time, row)
		p.count = 1
		return
	}
	scan := tree_scan(s, s.cells, {row[0], row[1], u64(PLACE) << 8, 0, 0}, {row[0], row[1], u64(DATA) << 8, 0, 0})
	for leaf in tree_next(&scan) {
		c, at := cell_unkey(leaf)
		c.body = log_bytes(s, at.off, 24)
		if len(c.body) < 24 {
			continue
		}
		k := place_key(cell_list(&c), cell_order(&c), row)
		if !slice.contains(p.keys[:p.count], k) {
			p.keys[p.count] = k
			p.count += 1
		}
	}
	return
}

@(require_results)
row_grave :: proc(s: ^Store, row: Id) -> (stamp: Stamp, ok: bool) {
	scan := tree_scan(s, s.cells, {row[0], row[1], 0, 0, 0}, {row[0], row[1], u64(PLACE) << 8, 0, 0})
	leaf := tree_next(&scan) or_return
	return {leaf.key[3], leaf.key[4]}, true
}

@(private)
row_print :: proc(s: ^Store, row: Id) -> (p: Print) {
	scan := row_scan(s, row)
	for leaf in tree_next(&scan) {
		c, _ := cell_unkey(leaf)
		p += cell_print(&c)
	}
	return
}

@(require_results)
row_scan :: proc(s: ^Store, row: Id, lo := GRAVE, hi := Slot(255)) -> Cursor {
	return tree_scan(
		s,
		s.cells,
		{row[0], row[1], u64(lo) << 8, 0, 0},
		{row[0], row[1], (u64(hi) + 1) << 8, 0, 0},
	)
}

@(require_results)
row_next :: proc(s: ^Store, scan: ^Cursor) -> (c: Cell, ok: bool) {
	leaf := tree_next(scan) or_return
	at: Place
	c, at = cell_unkey(leaf)
	c.body = log_bytes(s, at.off, at.len)
	return c, true
}

@(require_results)
store_cell :: proc(s: ^Store, row: Id, slot: Slot, kind: Kind, stamp: Stamp) -> (c: Cell, ok: bool) {
	v := tree_get(s, s.cells, cell_key(row, slot, kind, stamp)) or_return
	at := place_unpack(v)
	if at.kind != kind {
		return
	}
	return {row, slot, kind, stamp, log_bytes(s, at.off, at.len)}, true
}

@(private)
log_bytes :: proc(s: ^Store, off: u64, n: int) -> []byte {
	if off >= s.buf_base {
		return s.buf[off - s.buf_base:][:n]
	}
	b := make([]byte, n, context.temp_allocator)
	if read := s.disk.log_read(s.disk.data, off, b); read != .Read {
		if read == .Absent && step_doubtful(s) {
			return b
		}
		s.failed = true
		return nil
	}
	return b
}

@(private)
waste_add :: proc(s: ^Store, off: u64, n: int) {
	k := Key{0, 0, 0, 0, off / SEGMENT}
	v, _ := tree_get(s, s.waste, k)
	tree_put(s, &s.waste, k, v + {u64(n + 36), 0})
}

WASTE_GONE :: u64(1)

@(private)
waste_gone :: proc(s: ^Store, seg: u64) {
	k := Key{0, 0, 0, 0, seg}
	v, _ := tree_get(s, s.waste, k)
	tree_put(s, &s.waste, k, {v[0], WASTE_GONE})
}

@(private)
log_roll :: proc(s: ^Store) -> bool {
	tail := store_tail(s)
	before := len(s.buf)
	if SEGMENT - tail % SEGMENT >= RECORD_HEAD {
		mark: [RECORD_HEAD]byte
		put_u64(mark[:], ROLLED)
		append(&s.buf, ..mark[:])
	}
	if !store_flush(s) {
		resize(&s.buf, before)
		return false
	}
	s.buf_base = (tail / SEGMENT + 1) * SEGMENT
	clear(&s.buf)
	s.flushed = 0
	return true
}

store_flush :: proc(s: ^Store) -> bool {
	if s.failed {
		return false
	}
	if s.flushed < len(s.buf) {
		if !s.disk.log_write(s.disk.data, s.buf_base + u64(s.flushed), s.buf[s.flushed:]) {
			s.failed = true
			return false
		}
		s.flushed = len(s.buf)
	}
	return true
}

@(require_results)
store_unsynced :: proc(s: ^Store) -> bool {
	return s.synced != store_tail(s)
}

store_sync_start :: proc(s: ^Store) -> bool {
	if s.disk.log_sync_start == nil || store_lazy(s) || s.remote != nil {
		return store_sync(s)
	}
	store_flush(s) or_return
	f := &s.flight
	switch {
	case s.failed:
		return false
	case s.synced == store_tail(s):
	case f.log != 0:
		f.again ||= f.log_upto != store_tail(s)
	case:
		f.log, f.log_upto, f.again = flight_token(), store_tail(s), false
		if !s.disk.log_sync_start(s.disk.data, f.log) {
			f.log = 0
			s.failed = true
			return false
		}
	}
	return true
}

store_disk_synced :: proc(s: ^Store, token: u64, ok: bool) -> bool {
	f := &s.flight
	switch {
	case token == 0:
		return !s.failed
	case token == f.log:
		f.log = 0
		if !ok || s.failed {
			s.failed = true
			return false
		}
		s.synced = max(s.synced, f.log_upto)
		if f.again {
			store_sync_start(s) or_return
		}
	case token == f.pages:
		f.pages = 0
		if !ok || s.failed {
			s.failed = true
			return false
		}
	case:
		return !s.failed
	}
	return flight_advance(s)
}

@(require_results)
store_awaits :: proc(s: ^Store, token: u64) -> bool {
	return token != 0 && (token == s.flight.log || token == s.flight.pages)
}

@(require_results)
store_flying :: proc(s: ^Store) -> bool {
	return s.flight.log != 0 || s.flight.step != .None
}

store_sync :: proc(s: ^Store) -> bool {
	if s.failed {
		return false
	}
	store_flush(s) or_return
	if s.synced != store_tail(s) {
		if !s.disk.log_sync(s.disk.data) {
			s.failed = true
			return false
		}
		s.synced = store_tail(s)
	}
	return true
}

@(require_results)
store_checkpoint_due :: proc(s: ^Store) -> bool {
	return len(s.dirty) > CHECKPOINT_DIRTY && s.flight.step == .None && !s.failed && !s.replaying && s.remote == nil && !store_lazy(s) && s.disk.log_sync_start != nil && s.disk.page_sync_start != nil
}

@(require_results)
store_whole :: proc(s: ^Store) -> bool {
	return s.entire
}

@(require_results)
store_wants_checkpoint :: proc(s: ^Store) -> bool {
	return store_tail(s) - s.checkpoint > CHECKPOINT_TAIL || len(s.dirty) > CHECKPOINT_DIRTY || s.serial != s.serial_kept || s.whole != s.whole_kept || (s.entire_kept && !s.entire)
}

store_checkpoint :: proc(s: ^Store) -> bool {
	if s.remote != nil {
		s.remote.want_checkpoint = true
		return !s.failed
	}
	flight_land(s) or_return
	if s.replaying || !checkpoint_wanted(s) {
		return true
	}
	victims := s.evacuated[:] if store_lazy(s) else evacuate(s)
	store_sync(s) or_return
	if s.failed {
		return false
	}
	point_write(s, victims) or_return
	if !s.disk.page_sync(s.disk.data) {
		clear(&s.flight.victims)
		s.failed = true
		return false
	}
	point_written(s)
	if !point_header(s) || !s.disk.page_sync(s.disk.data) {
		s.failed = true
		return false
	}
	point_done(s)
	return true
}

store_checkpoint_start :: proc(s: ^Store) -> bool {
	if s.disk.log_sync_start == nil || s.disk.page_sync_start == nil || s.remote != nil || store_lazy(s) {
		return store_checkpoint(s)
	}
	if s.failed {
		return false
	}
	if s.flight.step != .None || s.replaying || !checkpoint_wanted(s) {
		return true
	}
	victims := evacuate(s)
	store_flush(s) or_return
	if s.failed {
		return false
	}
	point_write(s, victims) or_return
	f := &s.flight
	f.step = .Durable
	f.pages = flight_token()
	if !s.disk.page_sync_start(s.disk.data, f.pages) {
		f.pages = 0
		f.step = .None
		clear(&f.victims)
		s.failed = true
		return false
	}
	point_written(s)
	store_sync_start(s) or_return
	return flight_advance(s)
}

@(private)
checkpoint_wanted :: proc(s: ^Store) -> bool {
	return s.checkpoint != store_tail(s) || len(s.dirty) != 0 || s.serial != s.serial_kept || s.whole != s.whole_kept || (s.entire_kept && !s.entire)
}

@(private)
point_write :: proc(s: ^Store, victims: []u64) -> bool {
	f := &s.flight
	nos := slice.map_keys(s.dirty, context.temp_allocator) or_else nil
	slice.sort(nos)
	for no in nos {
		pg := s.dirty[no]
		if !s.disk.page_write(s.disk.data, no, ([^]byte)(pg)[:size_of(Page)]) {
			s.failed = true
			return false
		}
	}
	f.point = Header {
		magic      = MAGIC,
		generation = s.generation + 1,
		log        = store_tail(s),
		clock      = s.clock,
		serial     = s.serial,
		forgot     = s.forgot,
		shelf      = s.shelf.root,
		cells      = s.cells.root,
		waste      = s.waste.root,
		outbox     = s.outbox.root,
		repair     = s.repair.root,
		next       = s.next,
	}
	f.point.sum = header_sum(&f.point)
	f.point_tail = Header_Tail{flags = {whole = s.whole, entire = s.entire}, used = s.used.root, numbers = s.numbers.root, voids = s.voids.root, mine = s.mine}
	f.point_tail.sum = tail_sum(&f.point, &f.point_tail)
	clear(&f.victims)
	append(&f.victims, ..victims)
	return true
}

@(private)
point_written :: proc(s: ^Store) {
	f := &s.flight
	for _, pg in s.dirty {
		free(pg)
	}
	clear(&s.dirty)
	append(&f.reuse, ..s.pending[:])
	clear(&s.pending)
}

@(private)
point_header :: proc(s: ^Store) -> bool {
	f := &s.flight
	block: [512]byte
	copy(block[:], ([^]byte)(&f.point)[:size_of(Header)])
	copy(block[size_of(Header):], ([^]byte)(&f.point_tail)[:size_of(Header_Tail)])
	return s.disk.page_write(s.disk.data, Page_No(f.point.generation % HEADER_PAGES), block[:])
}

@(private)
point_done :: proc(s: ^Store) {
	f := &s.flight
	s.generation = f.point.generation
	s.checkpoint, s.serial_kept = f.point.log, f.point.serial
	s.whole_kept = f.point_tail.flags.whole
	s.entire_kept = f.point_tail.flags.entire
	s.synced = max(s.synced, f.point.log)
	append(&s.free, ..f.reuse[:])
	clear(&f.reuse)
	for seg in f.victims {
		s.disk.log_drop(s.disk.data, seg)
		if store_lazy(s) {
			append(&s.dropped, seg)
		} else {
			tree_delete(s, &s.waste, {0, 0, 0, 0, seg})
		}
	}
	clear(&f.victims)
	clear(&s.evacuated)
	f.step = .None
}

@(private)
flight_advance :: proc(s: ^Store) -> bool {
	f := &s.flight
	if s.failed {
		return false
	}
	switch f.step {
	case .None:
	case .Durable:
		if f.pages != 0 || s.synced < f.point.log {
			break
		}
		if !point_header(s) {
			s.failed = true
			return false
		}
		f.step = .Header
		f.pages = flight_token()
		if !s.disk.page_sync_start(s.disk.data, f.pages) {
			f.pages = 0
			s.failed = true
			return false
		}
	case .Header:
		if f.pages == 0 {
			point_done(s)
		}
	}
	return true
}

@(private)
flight_land :: proc(s: ^Store) -> bool {
	f := &s.flight
	if s.failed {
		return false
	}
	switch f.step {
	case .None:
		return !s.failed
	case .Durable:
		f.pages = 0
		if !store_sync(s) || !s.disk.page_sync(s.disk.data) || !point_header(s) || !s.disk.page_sync(s.disk.data) {
			s.failed = true
			return false
		}
	case .Header:
		f.pages = 0
		if !s.disk.page_sync(s.disk.data) {
			s.failed = true
			return false
		}
	}
	point_done(s)
	return true
}

@(private)
evacuate :: proc(s: ^Store) -> []u64 {
	victims := make([dynamic]u64, context.temp_allocator)
	scan := tree_scan(s, s.waste, KEY_MIN, KEY_MAX)
	worst: u64
	gone := make([dynamic]u64, context.temp_allocator)
	for leaf in tree_next(&scan) {
		seg := leaf.key[4]
		if leaf.val[1] == WASTE_GONE {
			append(&gone, seg)
			continue
		}
		if leaf.val[0] >= SEGMENT / 2 && seg != store_tail(s) / SEGMENT && leaf.val[0] > worst {
			worst = leaf.val[0]
			clear(&victims)
			append(&victims, seg)
		}
	}
	for seg in gone {
		s.disk.log_drop(s.disk.data, seg)
		tree_delete(s, &s.waste, {0, 0, 0, 0, seg})
	}
	if len(victims) == 0 {
		return nil
	}
	seg := victims[0]
	base := seg * SEGMENT
	size, failed := log_size(s.disk, base, SEGMENT)
	if failed {
		s.failed = true
		return nil
	}
	part := make([]byte, size)
	defer delete(part)
	if size > 0 && s.disk.log_read(s.disk.data, base, part) != .Read {
		s.failed = true
		return nil
	}
	pos, whole := 0, false
	for pos < len(part) {
		n := record_at(part[pos:])
		if n == 0 {
			whole = len(part) - pos == RECORD_HEAD && get_u64(part[pos:]) == ROLLED
			break
		}
		if !relocate(s, base + u64(pos + RECORD_HEAD), part[pos + RECORD_HEAD:][:n]) {
			return nil
		}
		pos += RECORD_HEAD + n
	}
	if !whole && pos < SEGMENT - RECORD_HEAD {
		for pos < len(part) {
			n := record_at(part[pos:])
			if n == 0 {
				pos += 1
				continue
			}
			if !relocate(s, base + u64(pos + RECORD_HEAD), part[pos + RECORD_HEAD:][:n]) {
				return nil
			}
			pos += RECORD_HEAD + n
		}
		lost := make([dynamic]Leaf, context.temp_allocator)
		all := tree_scan(s, s.cells, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&all) {
			if place_unpack(leaf.val).off / SEGMENT == seg {
				append(&lost, leaf)
			}
		}
		forget(s, lost[:])
		voids_lose(s, KEY_MIN, KEY_MAX, seg)
	}
	waste_gone(s, seg)
	return victims[:]
}

store_lose :: proc(s: ^Store, rows: []Id) {
	lost := make([dynamic]Leaf, context.temp_allocator)
	for row in rows {
		scan := tree_scan(s, s.cells, {row[0], row[1], 0, 0, 0}, {row[0], row[1], max(u64), max(u64), max(u64)})
		for leaf in tree_next(&scan) {
			append(&lost, leaf)
		}
		voids_lose(s, {row[0], row[1], 0, 0, 0}, {row[0], row[1], max(u64), max(u64), max(u64)})
	}
	forget(s, lost[:])
}

@(private)
forget :: proc(s: ^Store, lost: []Leaf, read := false) {
	if len(lost) == 0 {
		return
	}
	s.forgot += u64(len(lost))
	rows := make(map[Id]bool, context.temp_allocator)
	doubt := false
	for leaf in lost {
		c, _ := cell_unkey(leaf)
		shelved := c.kind == .Place || c.kind == .Grave
		rows[c.row] = rows[c.row] || shelved
		doubt ||= shelved
	}
	was := make(map[Id]Places, context.temp_allocator)
	if read && doubt {
		for row, shelved in rows {
			if shelved {
				was[row] = row_places(s, row)
			}
		}
	}
	for leaf in lost {
		_, at := cell_unkey(leaf)
		tree_delete(s, &s.cells, leaf.key)
		waste_add(s, at.off, at.len)
	}
	if read {
		for _, &places in was {
			for k in places.keys[:places.count] {
				tree_delete(s, &s.shelf, k)
			}
		}
	} else if doubt && store_lazy(s) {
		for row, shelved in rows {
			if shelved {
				tree_put(s, &s.repair, {row[0], row[1], 0, 0, 0}, {})
				append(&s.repair_added, row)
			}
		}
	} else if doubt {
		old := make([dynamic]Key, context.temp_allocator)
		scan := tree_scan(s, s.shelf, KEY_MIN, KEY_MAX)
		for entry in tree_next(&scan) {
			if rows[key_row(entry.key)] {
				append(&old, entry.key)
			}
		}
		for k in old {
			tree_delete(s, &s.shelf, k)
		}
	}
	for row in rows {
		places, print := row_places(s, row), row_print(s, row)
		for k in places.keys[:places.count] {
			tree_put(s, &s.shelf, k, print)
		}
		if s.voids.root != 0 && !slice.contains(s.voided[:], row) {
			append(&s.voided, row)
		}
	}
}

@(private)
store_replace :: proc(s: ^Store, c: ^Cell) -> bool {
	key := cell_key(c.row, c.slot, c.kind, c.stamp)
	old := tree_get(s, s.cells, key) or_return
	tail := store_tail(s)
	if tail % SEGMENT + u64(record_size({c^})) > SEGMENT {
		log_roll(s) or_return
	}
	start := len(s.buf)
	append(&s.buf, 0, 0, 0, 0, 0, 0, 0, 0)
	write_cell(&s.buf, c, false)
	out := s.buf[start + RECORD_HEAD:]
	put_u32(s.buf[start:], u32(len(out)))
	put_u32(s.buf[start + 4:], record_sum(out))
	at := place_unpack(old)
	waste_add(s, at.off, at.len)
	tree_put(s, &s.cells, key, place_pack({s.buf_base + u64(len(s.buf) - len(c.body)), len(c.body), c.kind}))
	return true
}

@(private)
relocate :: proc(s: ^Store, base: u64, body: []byte) -> bool {
	tail := store_tail(s)
	if tail % SEGMENT + u64(len(body) * 2 + RECORD_HEAD) > SEGMENT {
		log_roll(s) or_return
	}
	start := len(s.buf)
	append(&s.buf, 0, 0, 0, 0, 0, 0, 0, 0)
	r := Reader{buf = body}
	row, wrote: Id
	for r.pos < len(r.buf) {
		c := read_cell(&r, row) or_break
		row = c.row
		key := cell_key(c.row, c.slot, c.kind, c.stamp)
		was := base + u64(r.pos - len(c.body))
		tree := &s.cells
		v, held := tree_get(s, s.cells, key)
		if !held || place_unpack(v).off != was {
			held = false
			for variant in ([]u64{0, VARIANT}) {
				vk := void_key(key, c.kind, variant)
				if x, ok := tree_get(s, s.voids, vk); ok && place_unpack(x).off == was {
					key, tree, held = vk, &s.voids, true
					break
				}
			}
		}
		if !held {
			continue
		}
		write_cell(&s.buf, &c, wrote == c.row)
		wrote = c.row
		off := s.buf_base + u64(len(s.buf) - len(c.body))
		tree_put(s, tree, key, place_pack({off, len(c.body), c.kind}))
	}
	if len(s.buf) == start + RECORD_HEAD {
		resize(&s.buf, start)
		return true
	}
	out := s.buf[start + RECORD_HEAD:]
	put_u32(s.buf[start:], u32(len(out)))
	put_u32(s.buf[start + 4:], record_sum(out))
	return true
}

@(require_results)
store_range :: proc(s: ^Store, lo, hi: Key) -> Sum {
	return tree_range(s, s.shelf, lo, hi)
}
