package client

import "core:slice"
import "core:time"
import hp "../host"
import "../zsp"

// An editor of a text column of a row. What it types shows here at once, reaches everyone watching as it is typed, and
// becomes durable a piece at a time. Positions count bytes.
Editor :: struct {
	client: ^Client,
	id:     Id,
	slot:   u8,
	row:    ^Stored,
	early:  [dynamic]Early, // typed before the row was here: typed in it once it is
	waiting: bool, // for the row
	closed: bool,
	ended:  bool,
	timer:  ^Timer, // to seal what is typed, PIECE_WAIT after it began
}

@(private)
Early :: struct {
	op:    enum u8 {
		Insert,
		Append,
		Delete,
		Commit,
	},
	pos:   int,
	count: int,
	bytes: []byte, // owned
}

@(private)
NOWHERE :: "no such position"

// An editor for a text column. What is typed before the row is here waits for it, and is typed in it once it comes.
text :: proc(c: ^Client, id: Id, col: Column) -> (e: ^Editor, err: string) {
	if col.kind != .Text {
		return nil, "not a text column"
	}
	if col.slot < 16 {
		return nil, "data slots are 16 to 255"
	}
	was, held := c.rows[id]
	early := !held || was.pages == 0 || len(was.awaited) > 0
	row := row_get(c, id)
	e = new(Editor)
	e^ = {client = c, id = id, slot = col.slot, row = row}
	row.editors += 1
	ts := text_slot(row, col.slot)
	if ts == nil {
		append(&row.texts, Text_Slot{slot = col.slot})
		ts = &row.texts[len(row.texts) - 1]
	}
	ts.held += 1
	if early {
		e.waiting = true
		c.editors_early += 1
		append(&row.awaited, e)
		keep_row(c, row) // answered once it is here, or known not to be anywhere
	}
	return e, ""
}

// What the text reads as now, in temporary memory.
editor_read :: proc(e: ^Editor) -> string {
	b := make([dynamic]byte, context.temp_allocator)
	zsp.text_read(text_of(e.client, e.row, e.slot), &b)
	return string(b[:])
}

editor_insert :: proc(e: ^Editor, pos: int, s: string) -> (ok: bool, err: string) {
	return editor_edit(e, Early{op = .Insert, pos = pos, bytes = transmute([]byte)s})
}

editor_append :: proc(e: ^Editor, s: string) -> (ok: bool, err: string) {
	return editor_edit(e, Early{op = .Append, bytes = transmute([]byte)s})
}

editor_delete :: proc(e: ^Editor, pos, count: int) -> (ok: bool, err: string) {
	return editor_edit(e, Early{op = .Delete, pos = pos, count = count})
}

// Makes what has been written durable now rather than shortly.
editor_commit :: proc(e: ^Editor) {
	if e.waiting {
		append(&e.early, Early{op = .Commit})
		return
	}
	seal_shown(e.client, e.row, e.slot)
}

// Seals what has been written, and waits, turning the loop, until it is acknowledged, durable on the node, and all the
// client wrote before it: true; or false and why, should it never be (see `flushed`), or should `timeout` pass first.
editor_sealed :: proc(e: ^Editor, timeout: time.Duration) -> (ok: bool, why: string) {
	c := e.client
	W :: struct {
		e: ^Editor,
		told: bool,
		out: Outcome,
		asked: bool,
	}
	w := new(W)
	defer free(w)
	w.e = e
	start := hp.tick_now()
	// What was typed before the row was here is sealed once it is.
	wait_until(c, proc(data: rawptr) -> bool {return !(^W)(data).e.waiting}, w, timeout)
	if e.waiting {
		return false, undelivered_said(c, false, c.seq)
	}
	seal_shown(c, e.row, e.slot)
	key: [17]byte
	copy(key[:16], e.id[:])
	key[16] = e.slot
	if refused, was := c.refused_texts[key]; was {
		return false, refused // sealed where the client may no longer write
	}
	up_to := c.seq
	barrier(c, proc(data: rawptr, out: Outcome) {
		w := (^W)(data)
		w.told, w.out = true, out
	}, w)
	if wait_until(c, proc(data: rawptr) -> bool {return (^W)(data).told}, w, timeout - hp.tick_since(start)) {
		return w.out.ok, w.out.why
	}
	for &b in c.barriers {
		if b.data == w {
			b.notify = proc(_: rawptr, _: Outcome) {}
		}
	}
	for &d in c.deferred {
		if d.data == w {
			d.f = proc(_: rawptr, _: Outcome) {}
		}
	}
	return false, undelivered_said(c, false, up_to)
}

// Ends the editor, sealing what was typed. Not to be used after.
editor_close :: proc(e: ^Editor) {
	if e.closed {
		return
	}
	e.closed = true
	if e.waiting {
		return // once the row is here, what was typed is, and then it ends
	}
	editor_finish(e)
}

@(private)
editor_finish :: proc(e: ^Editor) {
	if e.ended {
		return
	}
	e.ended = true
	c, row := e.client, e.row
	cancel(c, e.timer)
	e.timer = nil
	seal(c, row, e.slot)
	if ts := text_slot(row, e.slot); ts != nil {
		ts.held -= 1
	}
	row.editors -= 1
	for x, i in row.awaited {
		if x == e {
			ordered_remove(&row.awaited, i)
			break
		}
	}
	for x in e.early {
		delete(x.bytes)
	}
	delete(e.early)
	free(e)
	if row.editors == 0 {
		unkeep_row(c, row)
	}
	row_place(c, row)
}

@(private)
editor_edit :: proc(e: ^Editor, op: Early) -> (ok: bool, err: string) {
	if e.closed || e.row.dead {
		return false, "the text is closed"
	}
	c := e.client
	if why := may_write(c, e.id, scope_of(e.id)); why != "" {
		return false, why
	}
	if (op.op == .Insert || op.op == .Delete) && (op.pos < 0 || op.count < 0) {
		return false, NOWHERE
	}
	if e.waiting {
		x := op
		x.bytes = slice.clone(op.bytes)
		append(&e.early, x)
		return true, ""
	}
	if !editor_apply(e, op) {
		return false, NOWHERE
	}
	edited(e)
	return true, ""
}

// Types in the text, or deletes: false if there is no such position in it.
@(private)
editor_apply :: proc(e: ^Editor, op: Early) -> bool {
	c, row := e.client, e.row
	t := text_of(c, row, e.slot)
	switch op.op {
	case .Insert:
		if op.pos > zsp.text_len(t) {
			return false
		}
		type_in(e, op.pos, op.bytes)
	case .Append:
		type_in(e, zsp.text_len(t), op.bytes)
	case .Delete:
		if op.pos + op.count > zsp.text_len(t) {
			return false
		}
		left := op.count
		for left > 0 {
			t = text_of(c, row, e.slot)
			// A piece is no longer than a live frame carries: sealed once it would be.
			room := (PIECE_MOST - INSERT_MOST - len(t.ops)) / (1 + 8 + 5 + 5)
			n := min(left, max(room, 0))
			if n == 0 {
				seal(c, row, e.slot)
				continue
			}
			zsp.text_delete(t, op.pos, n, random_u64())
			left -= n
			if left > 0 {
				seal(c, row, e.slot)
			}
		}
	case .Commit:
		seal_shown(c, row, e.slot)
	}
	return true
}

// Types bytes in as many pieces as they need, each sealed once full, each ending where a character does.
@(private)
type_in :: proc(e: ^Editor, from: int, s: []byte) {
	c, row := e.client, e.row
	k := 0
	for k < len(s) {
		t := text_of(c, row, e.slot)
		n := len(s) - k
		room := PIECE_MOST - INSERT_MOST - len(t.ops)
		if n > room {
			n = max(room, 0)
			back := 0
			for back < 3 && n > 0 && s[k + n] & 0xC0 == 0x80 { // to where it begins
				n -= 1
				back += 1
			}
			if n == 0 {
				seal(c, row, e.slot)
				continue
			}
		}
		zsp.text_insert(t, from + k, s[k:][:n], random_u64())
		k += n
	}
}

// What an editor typed: shown, said live, and sealed shortly.
@(private)
edited :: proc(e: ^Editor) {
	c, row := e.client, e.row
	if ts := text_slot(row, e.slot); ts != nil {
		ts.dirty = true
	}
	if !slice.contains(c.typing[:], row) {
		append(&c.typing, row)
	}
	unview(c, row)
	row_place(c, row)
	later(c)
	if e.timer == nil {
		after(c, PIECE_WAIT, proc(c: ^Client, data: rawptr) {
			e := (^Editor)(data)
			seal_shown(c, e.row, e.slot)
		}, e, owner = &e.timer)
	}
}

// The row an editor waited for is here, or known not to be anywhere: what it typed is typed in it.
@(private)
editors_arrived :: proc(c: ^Client, row: ^Stored) {
	waiting := slice.clone(row.awaited[:], context.temp_allocator)
	clear(&row.awaited)
	for e in waiting {
		if !e.waiting {
			continue
		}
		e.waiting = false
		c.editors_early -= 1
		made := false
		if !row.dead {
			for op in e.early {
				// An edit at a place the text did not have once it came is not made, and those after it are made as if it
				// had not been asked for.
				if editor_apply(e, op) && op.op != .Commit {
					made = true
				}
			}
		}
		for op in e.early {
			delete(op.bytes)
		}
		clear(&e.early)
		if made {
			edited(e)
		}
		if e.closed {
			editor_finish(e)
		}
	}
	if c.editors_early == 0 && c.early_done {
		c.early_done = false
		close_deliver(c)
	}
}

// Seals what is typed, and has it shown: the text is as it was, but whose it is may not be.
@(private)
seal_shown :: proc(c: ^Client, row: ^Stored, slot: u8) {
	if seal(c, row, slot) {
		row_place(c, row)
	}
}

@(private)
seal :: proc(c: ^Client, row: ^Stored, slot: u8) -> bool {
	ts := text_slot(row, slot)
	if ts == nil || ts.text == nil || ts.text.open == 0 {
		return false
	}
	st := stamp(c)
	body, ok := zsp.text_close(ts.text, as_stamp(st))
	if !ok {
		return false
	}
	mine: ^Device
	if s, known := c.scopes[scope_of(row.id)]; known && s.rights & 128 != 0 {
		mine = me(c)
	}
	_ = merge(row, slot, held_make(PIECE, st, body, mine))
	unview(c, row)
	send_cells(c, []Written{{row.id, slot, PIECE, st, body}})
	return true
}

// What editors have typed and not yet sealed, sealed, as the client ends.
@(private)
seal_all :: proc(c: ^Client) {
	for _, row in c.rows {
		for t in row.texts {
			if t.text != nil && t.text.open != 0 {
				seal(c, row, t.slot)
			}
		}
	}
}

@(private)
send_live :: proc(c: ^Client, row: ^Stored) {
	if c.rows[row.id] != row {
		return // let go of meanwhile
	}
	for &ts in row.texts {
		if !ts.dirty {
			continue
		}
		ts.dirty = false
		t := ts.text
		if t == nil || t.open == 0 {
			continue
		}
		piece, offset, bytes := zsp.text_flush(t)
		if len(bytes) > 0 && c.ready {
			w := make([dynamic]byte, context.temp_allocator)
			id := row.id
			append(&w, ..id[:])
			append(&w, ts.slot)
			p: [8]byte
			zsp.put_u64(p[:], piece)
			append(&w, ..p[:])
			zsp.write_varint(&w, u64(offset))
			append(&w, ..make([]byte, 16, context.temp_allocator))
			append(&w, ..bytes)
			frame(c, LIVE, w[:])
		}
		if len(t.ops) >= PIECE_BYTES {
			slot := ts.slot
			seal_shown(c, row, slot)
			return // what it holds may have moved: the rest next turn
		}
	}
}

@(private)
on_live :: proc(c: ^Client, r: ^zsp.Reader) {
	id: Id
	copy(id[:], zsp.read_take(r, 16))
	slot := zsp.read_u8(r)
	piece := zsp.get_u64(zsp.read_take(r, 8)) if r.pos + 8 <= len(r.buf) else 0
	offset := int(zsp.read_varint(r))
	_ = zsp.read_take(r, 16)
	if r.bad {
		return
	}
	bytes := r.buf[r.pos:]
	row, held := c.rows[id]
	if !held || row.dead || slot < 16 {
		return
	}
	t := text_of(c, row, slot)
	if zsp.text_live(t, piece, offset, bytes) == .Changed {
		unview(c, row)
		row_place(c, row)
		if row2, still := c.rows[id]; !still || row2 != row {
			return
		}
		ts := text_slot(row, slot)
		ts.live_at = hp.tick_now()
		if !ts.expiring {
			ts.expiring = true
			expire(c, id, slot)
		}
	}
}

@(private)
Expiring :: struct {
	id:   Id,
	slot: u8,
}

// Live text whose writer vanished before sealing it is not text.
@(private)
expire :: proc(c: ^Client, id: Id, slot: u8) {
	x := new(Expiring)
	x^ = {id, slot}
	after(c, LIVE_WAIT, proc(c: ^Client, data: rawptr) {
		x := (^Expiring)(data)
		id, slot := x.id, x.slot
		free(x)
		row, held := c.rows[id]
		if !held {
			return
		}
		ts := text_slot(row, slot)
		if ts == nil {
			return
		}
		if ts.text == nil || !provisional(ts.text) {
			ts.expiring = false
			ts.live_at = {}
		} else if hp.tick_since(ts.live_at) >= LIVE_WAIT {
			ts.expiring = false
			rebuild(c, row, slot)
			row_place(c, row)
		} else {
			expire(c, id, slot)
		}
	}, x, owned = true)
}

// Whether a text holds what was only heard live, and not yet sealed.
provisional :: proc(t: ^zsp.Text) -> bool {
	for p, i in t.pieces {
		if i > 0 && p.stamp == {} && p.id != t.open {
			return true
		}
	}
	return false
}

// Whether a row's text in a slot, as held, holds what was only heard live: for tests, as the Luau one's are.
text_provisional :: proc(c: ^Client, id: Id, slot: u8) -> bool {
	row, held := c.rows[id]
	if !held {
		return false
	}
	ts := text_slot(row, slot)
	return ts != nil && ts.text != nil && provisional(ts.text)
}
