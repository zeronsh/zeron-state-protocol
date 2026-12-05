package client

import "core:mem"
import "core:slice"
import "../zsp"

// ---------------------------------------------------------------- cells

@(private)
held_make :: proc(kind: u8, stamp: [16]byte, body: []byte, author: ^Device) -> ^Held {
	raw, _ := mem.alloc(size_of(Held) + len(body), align_of(Held))
	h := (^Held)(raw)
	h^ = {kind = kind, stamp = stamp, author = author, len = len(body)}
	if len(body) > 0 {
		mem.copy(rawptr(uintptr(raw) + size_of(Held)), raw_data(body), len(body))
	}
	return h
}

@(private)
body_of :: proc(h: ^Held) -> []byte {
	return ([^]byte)(rawptr(uintptr(h) + size_of(Held)))[:h.len]
}

@(private)
stamp_less :: proc(a, b: [16]byte) -> bool {
	a, b := a, b
	return mem.compare(a[:], b[:]) < 0
}

@(private)
as_stamp :: proc(s: [16]byte) -> zsp.Stamp {
	s := s
	return {zsp.get_u64(s[:]), zsp.get_u64(s[8:])}
}

// ---------------------------------------------------------------- rows

@(private)
versions: u64

@(private)
row_get :: proc(c: ^Client, id: Id) -> ^Stored {
	if row, ok := c.rows[id]; ok {
		return row
	}
	row := new(Stored)
	row.id = id
	versions += 1
	row.version = versions
	c.rows[id] = row
	return row
}

@(private)
row_free :: proc(c: ^Client, row: ^Stored) {
	for &s in row.slots {
		slot_clear(&s)
	}
	delete(row.slots)
	for &t in row.texts {
		if t.text != nil {
			zsp.text_destroy(t.text)
			free(t.text)
		}
	}
	delete(row.texts)
	for v in row.views {
		retire(c, v.row)
	}
	delete(row.views)
	delete(row.awaited)
	free(row)
}

// Let go of, once nothing is held of it, nothing is shown of it and nothing written to it waits.
@(private)
row_drop :: proc(c: ^Client, row: ^Stored) {
	if c.rows[row.id] == row {
		delete_key(&c.rows, row.id)
	}
	row_free(c, row)
}

@(private)
slot_clear :: proc(s: ^Slot_Held) {
	if s.one != nil {
		free(s.one)
		s.one = nil
	}
	for h in s.more {
		free(h)
	}
	delete(s.more)
	s.more = nil
}

@(private)
slot_find :: proc(row: ^Stored, slot: u8) -> ^Slot_Held {
	for &s in row.slots {
		if s.slot == slot {
			return &s
		}
	}
	return nil
}

@(private)
slot_cells :: proc(s: ^Slot_Held) -> []^Held {
	if s == nil {
		return nil
	}
	if s.one != nil {
		return ([^]^Held)(&s.one)[:1]
	}
	return s.more[:]
}

// A slot's cells as compact as they go: one held as itself, none not at all.
@(private)
slot_compact :: proc(row: ^Stored, slot: u8) {
	for &s, i in row.slots {
		if s.slot != slot {
			continue
		}
		if s.one == nil && len(s.more) == 1 {
			s.one = s.more[0]
			delete(s.more)
			s.more = nil
		}
		if s.one == nil && len(s.more) == 0 {
			delete(s.more)
			unordered_remove(&row.slots, i)
		}
		return
	}
}

@(private)
slot_add :: proc(row: ^Stored, slot: u8, h: ^Held) {
	s := slot_find(row, slot)
	if s == nil {
		append(&row.slots, Slot_Held{slot = slot, one = h})
		return
	}
	if s.one != nil {
		append(&s.more, s.one)
		s.one = nil
	}
	append(&s.more, h)
}

@(private)
slot_remove :: proc(row: ^Stored, slot: u8, stamp: [16]byte) -> bool {
	s := slot_find(row, slot)
	if s == nil {
		return false
	}
	if s.one != nil {
		if s.one.stamp != stamp {
			return false
		}
		free(s.one)
		s.one = nil
	} else {
		found := false
		for h, i in s.more {
			if h.stamp == stamp {
				free(h)
				ordered_remove(&s.more, i)
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	slot_compact(row, slot)
	return true
}

@(private)
slot_held :: proc(row: ^Stored, slot: u8, stamp: [16]byte) -> ^Held {
	for h in slot_cells(slot_find(row, slot)) {
		if h.stamp == stamp {
			return h
		}
	}
	return nil
}

// The latest value in a slot, if any.
@(private)
latest :: proc(row: ^Stored, slot: u8) -> ^Held {
	best: ^Held
	for h in slot_cells(slot_find(row, slot)) {
		if h.kind == VALUE && (best == nil || stamp_less(best.stamp, h.stamp)) {
			best = h
		}
	}
	return best
}

// Whether a bundle holds a piece of this stamp.
@(private)
bundle_has :: proc(body: []byte, stamp: [16]byte) -> bool {
	if len(body) < 4 {
		return false
	}
	n := int(zsp.get_u32(body))
	if len(body) < 4 + n * 16 {
		return false
	}
	return zsp.bundle_has(body, as_stamp(stamp))
}

// The merge rule, for a cell. Returns whether it was news. The cell is the row's, if it was; else it is let go of.
@(private)
merge :: proc(row: ^Stored, slot: u8, h: ^Held) -> bool {
	if row.dead {
		free(h)
		return false
	}
	kind := h.kind
	if kind == GRAVE {
		row.dead = true
		for &s in row.slots {
			slot_clear(&s)
		}
		clear(&row.slots)
		free(h)
		return true
	}
	cells := slot_cells(slot_find(row, slot))
	for x in cells {
		if x.stamp == h.stamp {
			free(h)
			return false
		}
		k := x.kind
		if (k == PLACE || k == VALUE) && !stamp_less(x.stamp, h.stamp) {
			free(h)
			return false
		}
		if k == BUNDLE && (kind == PIECE || kind == BUNDLE) && bundle_has(body_of(x), h.stamp) {
			free(h)
			return false
		}
	}
	// What it supersedes goes.
	drop := make([dynamic][16]byte, context.temp_allocator)
	for x in cells {
		if kind == PLACE || kind == VALUE {
			if stamp_less(x.stamp, h.stamp) {
				append(&drop, x.stamp)
			}
		} else if kind == BUNDLE {
			if (x.kind == PIECE || x.kind == BUNDLE) && bundle_has(body_of(h), x.stamp) {
				append(&drop, x.stamp)
			}
		}
	}
	for s in drop {
		slot_remove(row, slot, s)
	}
	slot_add(row, slot, h)
	return true
}

// A cell had: merged, and what follows from it done. Returns whether it was news.
@(private)
accept :: proc(c: ^Client, row: ^Stored, slot: u8, h: ^Held) -> bool {
	kind, stamp, author := h.kind, h.stamp, h.author
	if held := slot_held(row, slot, stamp); held != nil && !row.dead {
		// Known already; but perhaps not whose it is, or by what name they go now.
		changed := false
		if author != nil && held.author != author {
			held.author = author
			changed = true
		}
		if held.kind == BUNDLE && kind == BUNDLE && string(body_of(held)) != string(body_of(h)) {
			// A bundle with less of it, since its author may no longer have written the rest: in its place.
			less := held_make(BUNDLE, stamp, body_of(h), held.author)
			slot_remove(row, slot, stamp)
			slot_add(row, slot, less)
			rebuild(c, row, slot)
			changed = true
		}
		free(h)
		if changed {
			unview(c, row)
		}
		return false
	}
	if !merge(row, slot, h) {
		return false
	}
	if kind >= VALUE {
		if t := text_slot(row, slot); t != nil && t.text != nil {
			held := slot_held(row, slot, stamp)
			cell := zsp.Cell{slot = zsp.Slot(slot), kind = zsp.Kind(kind), stamp = as_stamp(stamp), body = body_of(held)}
			if zsp.text_apply(t.text, &cell) == .Rebuild {
				rebuild(c, row, slot)
			}
		}
	}
	unview(c, row)
	return true
}

// That a row holds something other than it did: what was read of it is to be read again.
@(private)
unview :: proc(c: ^Client, row: ^Stored) {
	versions += 1
	row.version = versions
	for v in row.views {
		retire(c, v.row)
	}
	clear(&row.views)
}

// A view nobody is to be given again: let go of once this turn's telling is done.
@(private)
retire :: proc(c: ^Client, r: ^Row) {
	append(&c.retired, r)
}

@(private)
text_slot :: proc(row: ^Stored, slot: u8) -> ^Text_Slot {
	for &t in row.texts {
		if t.slot == slot {
			return &t
		}
	}
	return nil
}

// The text in a slot, made from its cells when first wanted.
@(private)
text_of :: proc(c: ^Client, row: ^Stored, slot: u8) -> ^zsp.Text {
	ts := text_slot(row, slot)
	if ts == nil {
		append(&row.texts, Text_Slot{slot = slot})
		ts = &row.texts[len(row.texts) - 1]
	}
	if ts.text == nil {
		ts.text = new(zsp.Text)
		cells := slice.clone(slot_cells(slot_find(row, slot)), context.temp_allocator)
		slice.sort_by(cells, proc(a, b: ^Held) -> bool {return stamp_less(a.stamp, b.stamp)})
		for h in cells {
			cell := zsp.Cell{slot = zsp.Slot(slot), kind = zsp.Kind(h.kind), stamp = as_stamp(h.stamp), body = body_of(h)}
			_ = zsp.text_apply(ts.text, &cell)
		}
	}
	return ts.text
}

// The text in a slot is to be made again from its cells, when next wanted: what this client typed in it, sealed first.
@(private)
rebuild :: proc(c: ^Client, row: ^Stored, slot: u8) {
	ts := text_slot(row, slot)
	if ts == nil || ts.text == nil {
		return
	}
	if ts.text.open != 0 {
		seal(c, row, slot) // nothing typed here may be lost with it
		ts = text_slot(row, slot)
	}
	zsp.text_destroy(ts.text)
	free(ts.text)
	ts.text = nil
	ts.live_at = {}
	unview(c, row)
}

// What a text column reads as. One that nothing has been typed in, only set, is what was set.
@(private)
read_text :: proc(c: ^Client, row: ^Stored, slot: u8, into: ^[dynamic]byte) {
	if ts := text_slot(row, slot); ts != nil && ts.text != nil {
		zsp.text_read(ts.text, into)
		return
	}
	cells := slot_cells(slot_find(row, slot))
	if len(cells) == 0 {
		return
	}
	if len(cells) == 1 && cells[0].kind == VALUE {
		append(into, ..body_of(cells[0]))
		return
	}
	zsp.text_read(text_of(c, row, slot), into)
}

// Whose what is in a slot is: whom the last to write there goes by; or everyone who has, in order of their names.
@(private)
whose :: proc(row: ^Stored, slot: u8, all: bool) -> (last: string, names: [dynamic]string) {
	names = make([dynamic]string, context.temp_allocator)
	newest: ^Held
	for h in slot_cells(slot_find(row, slot)) {
		if newest == nil || stamp_less(newest.stamp, h.stamp) {
			newest = h
		}
		if all && h.author != nil && h.author.subject != "" && !slice.contains(names[:], h.author.subject) {
			append(&names, h.author.subject)
		}
	}
	slice.sort(names[:])
	if newest != nil && newest.author != nil {
		last = newest.author.subject
	}
	return
}

// A row as the application reads it with a table: one allocation, made once, the same until something in it changes.
@(private)
view :: proc(c: ^Client, row: ^Stored, t: Table, order: u64) -> ^Row {
	for v in row.views {
		if v.table == raw_data(t) && v.order == order {
			return v.row
		}
	}
	// What each value is first, in temporary memory; then all of it in one allocation.
	values := make([]Value, len(t), context.temp_allocator)
	size := size_of(Row) + len(t) * size_of(Value)
	for col, i in t {
		switch col.kind {
		case .Author, .Authors:
			last, names := whose(row, col.slot, col.kind == .Authors)
			if col.kind == .Author {
				if last != "" {
					values[i] = last
					size += len(last)
				}
			} else {
				values[i] = names[:]
				size += len(names) * size_of(string)
				for n in names {
					size += len(n)
				}
			}
		case .Text:
			b := make([dynamic]byte, context.temp_allocator)
			read_text(c, row, col.slot, &b)
			if len(b) > 0 || len(slot_cells(slot_find(row, col.slot))) > 0 {
				values[i] = string(b[:])
				size += len(b)
			}
		case .String, .Number, .Boolean, .Row, .Bytes:
			h := latest(row, col.slot)
			if h == nil {
				continue
			}
			body := body_of(h)
			switch col.kind {
			case .String:
				values[i] = string(body)
				size += len(body)
			case .Bytes:
				values[i] = body
				size += len(body)
			case .Number:
				if len(body) == 8 {
					values[i] = transmute(f64)zsp.get_u64(body)
				}
			case .Boolean:
				if len(body) == 1 {
					values[i] = body[0] == 1
				}
			case .Row:
				if len(body) == 16 {
					id: Id
					copy(id[:], body)
					values[i] = id
				}
			case .Text, .Author, .Authors:
			}
		}
	}
	raw, _ := mem.alloc(size, align_of(Row))
	r := (^Row)(raw)
	r.id, r.order = row.id, order
	r.values = ([^]Value)(rawptr(uintptr(raw) + size_of(Row)))[:len(t)]
	at := uintptr(raw) + size_of(Row) + uintptr(len(t) * size_of(Value))
	put :: proc(at: ^uintptr, b: []byte) -> []byte {
		out := ([^]byte)(rawptr(at^))[:len(b)]
		if len(b) > 0 {
			mem.copy(rawptr(at^), raw_data(b), len(b))
		}
		at^ += uintptr(len(b))
		return out
	}
	// Strings' headers first, where they are aligned, and then their bytes.
	for v, i in values {
		if names, ok := v.([]string); ok {
			list := ([^]string)(rawptr(at))[:len(names)]
			at += uintptr(len(names) * size_of(string))
			r.values[i] = list
		}
	}
	for v, i in values {
		switch x in v {
		case string:
			r.values[i] = string(put(&at, transmute([]byte)x))
		case []byte:
			r.values[i] = put(&at, x)
		case []string:
			list := r.values[i].([]string)
			for n, j in x {
				list[j] = string(put(&at, transmute([]byte)n))
			}
		case f64, bool, Id:
			r.values[i] = x
		}
	}
	append(&row.views, View_Of{raw_data(t), order, r})
	return r
}

// ---------------------------------------------------------------- what comes in Cells

// Whether a cell has the shape a node keeps: what has not is passed over, as a node would pass it over.
@(private)
shaped :: proc(id: Id, slot: u8, kind: u8, stamp: [16]byte, body: []byte) -> bool {
	if len(body) > MAX_CELL || stamp[0] >= 128 {
		return false
	}
	switch kind {
	case GRAVE:
		return slot == 0
	case PLACE:
		id := id
		if slot < 1 || slot > 15 || len(body) < 24 || string(body[:4]) != string(id[:4]) {
			return false
		}
		return zsp.get_u32(body[4:]) != 0 || zsp.get_u32(body[8:]) != 0 || zsp.get_u32(body[12:]) != 0 // not the scope's graveyard
	case VALUE, PIECE:
		return slot >= 16
	case BUNDLE:
		if slot < 16 || len(body) < 4 {
			return false
		}
		n := int(zsp.get_u32(body))
		if n == 0 || n > MAX_CELL / 16 || len(body) < 4 + n * 16 {
			return false
		}
		for i in 1 ..< n {
			if string(body[4 + i * 16:][:16]) <= string(body[4 + (i - 1) * 16:][:16]) {
				return false
			}
		}
		stamp := stamp
		return string(body[4 + (n - 1) * 16:][:16]) < string(stamp[:])
	}
	return false
}

// What came in a Cells frame: placed, what came before any nonsense in it, which ends the pipe.
@(private)
on_cells :: proc(c: ^Client, r: ^zsp.Reader) -> bool {
	_ = zsp.read_varint(r)
	touched := make([dynamic]^Stored, context.temp_allocator)
	saying := saying(c)
	id: Id
	have_id := false
	ok := true
	for r.pos < len(r.buf) {
		tag := zsp.read_u8(r)
		if tag < 128 {
			copy(id[:], zsp.read_take(r, 16))
			have_id = true
		} else if !have_id {
			ok = false // the same row as no row before it
			break
		}
		slot := zsp.read_u8(r)
		st: [16]byte
		copy(st[:], zsp.read_take(r, 16))
		body := zsp.read_bytes(r)
		author: ^Device
		if tag & 64 != 0 {
			n := zsp.read_varint(r)
			author = c.authors[n] if n in c.authors else nil
		}
		if r.bad {
			ok = false
			break
		}
		kind := tag & 63
		// What no node could have sent is nonsense, and ends the pipe.
		switch kind {
		case VALUE, PIECE:
			ok = slot >= 16
		case PLACE:
			ok = slot >= 1 && slot <= 15 && len(body) >= 24
		case GRAVE:
			ok = slot == 0
		case BUNDLE:
			ok = slot >= 16 && len(body) >= 4 && 4 + int(zsp.get_u32(body)) * 16 <= len(body)
		case:
			ok = false
		}
		if !ok {
			break
		}
		if !shaped(id, slot, kind, st, body) {
			continue // what a node would not keep is passed over, as it would be
		}
		row := row_get(c, id)
		if len(touched) == 0 || touched[len(touched) - 1] != row {
			if !slice.contains(touched[:], row) {
				append(&touched, row)
			}
		}
		// As late as anything heard of.
		ms, n := zsp.get_u64(st[:]) >> 16, zsp.get_u64(st[:]) & 0xffff
		if ms > c.clock_ms || (ms == c.clock_ms && n > c.clock_n) {
			c.clock_ms, c.clock_n = ms, n
		}
		if saying {
			said(c, id, st)
		}
		accept(c, row, slot, held_make(kind, st, body, author))
	}
	rows_place(c, touched[:])
	return ok
}

// Whether anything listens for what is said again, as a page or a question being sent afresh does.
@(private)
saying :: proc(c: ^Client) -> bool {
	for _, p in c.pages {
		if p.stale != nil {
			return true
		}
	}
	for _, a in c.asked {
		if a.said != nil {
			return true
		}
	}
	return false
}

@(private)
said_add :: proc(s: ^Said, id: Id, stamp: [16]byte) {
	list, ok := &s[id]
	if !ok {
		return
	}
	append(list, stamp)
}

@(private)
said_free :: proc(s: ^Said) {
	if s == nil {
		return
	}
	for _, list in s {
		delete(list)
	}
	delete(s^)
	free(s)
}

@(private)
said_has :: proc(s: ^Said, id: Id, stamp: [16]byte) -> bool {
	if s == nil {
		return false
	}
	list, ok := s[id]
	return ok && slice.contains(list[:], stamp)
}

// That a page or a question being sent afresh has said a cell of a row, which it is not then to let go of.
@(private)
said :: proc(c: ^Client, id: Id, stamp: [16]byte) {
	for _, p in c.pages {
		if p.stale != nil {
			said_add(p.stale, id, stamp)
		}
	}
	for _, a in c.asked {
		if a.said != nil {
			said_add(a.said, id, stamp)
		}
	}
}

// That a cell this client wrote was acknowledged, of a row a page or a question is being sent afresh: never said back,
// it is there all the same.
@(private)
acked :: proc(c: ^Client, id: Id, stamp: [16]byte) {
	add :: proc(into: ^^Said, id: Id, stamp: [16]byte) {
		if into^ == nil {
			into^ = new(Said)
		}
		list, ok := &into^[id]
		if !ok {
			into^[id] = {}
			list = &into^[id]
		}
		append(list, stamp)
	}
	for _, p in c.pages {
		if p.stale != nil && id in p.stale {
			add(&p.acked, id, stamp)
		}
	}
	for _, a in c.asked {
		if a.said != nil && id in a.said {
			add(&a.acked, id, stamp)
		}
	}
}

// A row was said over again, whole: what was not said is there no longer.
@(private)
prune :: proc(c: ^Client, row: ^Stored, said: ^Said, acked: ^Said) {
	if row.id in c.unacked {
		return
	}
	there :: proc(said, acked: ^Said, id: Id, stamp: [16]byte) -> bool {
		return said_has(said, id, stamp) || said_has(acked, id, stamp)
	}
	gone := make([dynamic]u8, context.temp_allocator)
	for &s in row.slots {
		for h in slot_cells(&s) {
			if !there(said, acked, row.id, h.stamp) {
				append(&gone, s.slot)
				break
			}
		}
	}
	for slot in gone {
		stamps := make([dynamic][16]byte, context.temp_allocator)
		for h in slot_cells(slot_find(row, slot)) {
			if !there(said, acked, row.id, h.stamp) {
				append(&stamps, h.stamp)
			}
		}
		for st in stamps {
			slot_remove(row, slot, st)
		}
		rebuild(c, row, slot)
	}
	if len(gone) > 0 {
		unview(c, row)
		row_place(c, row)
	}
}

// A range was said over again and this row was not in it: only its place there is known to be wrong.
@(private)
unplace :: proc(c: ^Client, row: ^Stored, lo, hi: [40]byte, acked: ^Said) {
	lo, hi := lo, hi
	gone := make([dynamic][2]u8, context.temp_allocator)
	stamps := make([dynamic][16]byte, context.temp_allocator)
	for &s in row.slots {
		if s.slot < 1 || s.slot > 15 {
			continue
		}
		for h in slot_cells(&s) {
			key := key_of(h, row.id)
			if string(key[:]) >= string(lo[:]) && string(key[:]) < string(hi[:]) && !said_has(acked, row.id, h.stamp) {
				append(&gone, [2]u8{s.slot, 0})
				append(&stamps, h.stamp)
			}
		}
	}
	for g, i in gone {
		slot_remove(row, g[0], stamps[i])
	}
	if len(gone) > 0 {
		unview(c, row)
	}
	row_place(c, row)
}

// A place's key: the first 24 bytes of its body, and the row's id.
@(private)
key_of :: proc(h: ^Held, id: Id) -> (k: [40]byte) {
	id := id
	copy(k[:24], body_of(h)[:24])
	copy(k[24:], id[:])
	return
}

// Where a row is to be in a window: the least of its places in what the window spans.
@(private)
wanted :: proc(row: ^Stored, lo, hi: [40]byte) -> (want: [40]byte, found: bool) {
	if row.dead {
		return
	}
	lo, hi := lo, hi
	for &s in row.slots {
		if s.slot < 1 || s.slot > 15 {
			continue
		}
		for h in slot_cells(&s) {
			key := key_of(h, row.id)
			if string(key[:]) >= string(lo[:]) && string(key[:]) < string(hi[:]) && (!found || string(key[:]) < string(want[:])) {
				want, found = key, true
			}
		}
	}
	return
}

// Puts a row where its placements say, in every window, and takes it from where they do not.
@(private)
row_place :: proc(c: ^Client, row: ^Stored) {
	left := false
	for w in c.windows {
		if len(w.pages) == 0 {
			continue
		}
		want, wants := wanted(row, w.pages[0].lo, w.pages[len(w.pages) - 1].hi)
		was, held := w.at[row]
		have := -1
		if held {
			have = find(w, was)
			if have >= len(w.keys) || w.keys[have] != was {
				have = -1
			}
		}
		if have >= 0 && (!wants || w.keys[have] != want) {
			ordered_remove(&w.keys, have)
			ordered_remove(&w.held, have)
			delete_key(&w.at, row)
			row.pages -= 1
			left = true
			touch(c, w)
			have = -1
		}
		if wants && have < 0 {
			at := find(w, want)
			inject_at(&w.keys, at, want)
			inject_at(&w.held, at, row)
			w.at[row] = want
			row.pages += 1
			touch(c, w)
		} else if wants {
			touch(c, w)
		}
	}
	// A row moved within a window, or from one to another, never left what shows it: an editor of it needs no question.
	if left && row.pages == 0 && row.asking == nil && !row.dead {
		keep_row(c, row)
	}
	touch_asked(c, row)
	if row.pages <= 0 && row.editors == 0 && (row.dead || !(row.id in c.unacked)) {
		if len(c.asked) > 0 && !row.dead {
			append(&c.loose, row.id)
		} else {
			row_drop(c, row)
		}
	}
}

@(private)
rows_place :: proc(c: ^Client, rows: []^Stored) {
	for row in rows {
		// One let go of by placing another of them is not placed: as one not held.
		if c.rows[row.id] == row {
			row_place(c, row)
		}
	}
}

// Lets go of what was sent for an answer and is not in it.
@(private)
sweep :: proc(c: ^Client) {
	for id in c.loose {
		if row, ok := c.rows[id]; ok && row.pages <= 0 && row.editors == 0 && !(id in c.unacked) {
			row_drop(c, row)
		}
	}
	clear(&c.loose)
}

