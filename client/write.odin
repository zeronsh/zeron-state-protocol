package client

import "core:fmt"
import "core:slice"
import "../zsp"

@(private)
Written :: struct {
	row:   Id,
	slot:  u8,
	kind:  u8,
	stamp: [16]byte,
	body:  []byte, // temporary
}

// A change: several writes in one scope, made as one. All of it shows at once, in the same turn, and is durable together,
// or none of it is.
Change :: struct {
	client: ^Client,
	scope:  u32,
	now:    u64, // when it is made, for all of it
	mine:   ^Device, // whose what it writes is, where the scope says
	cells:  [dynamic]Written,
	fresh:  [dynamic]Id, // rows made in it
	rows:   [dynamic]Id, // touched in it
	edited: [dynamic][17]byte, // texts edited in it, by row and slot
	err:    string, // the first thing asked of it that cannot be done: it is not made, nor anything of it
}

// Applies several changes as one: `f` makes them on the change it is given (insert, set, place, delete_row, edit_text).
// All of it shows at once, and `done` is told, once this turn is done, when it is durable on the node, or that it never
// will be, or that it is Uncertain. False, and why, with nothing of it done, if any of it cannot be: in a scope this client
// may not write in, of a row of another, a value too big, a column there is not, or once the client is closed, as it is
// once there is no loop for it, its host let go of: `done` is not told then.
write :: proc(c: ^Client, scope: u32, f: proc(ch: ^Change, data: rawptr), data: rawptr = nil, done: proc(data: rawptr, out: Outcome) = nil, done_data: rawptr = nil) -> (ok: bool, err: string) {
	if c.gone {
		return false, c.abandoned // as "the host went"
	}
	if c.closed {
		return false, "this client is closed: it writes nothing more"
	}
	// Before the node has said where it may, it writes as it will be let: what it may not is refused once it is said.
	if c.ready && !may(c, scope, .Write) {
		return false, "this client may not write there"
	}
	ch := Change{client = c, scope = scope, now = now_ms()}
	ch.cells = make([dynamic]Written, context.temp_allocator)
	ch.fresh = make([dynamic]Id, context.temp_allocator)
	ch.rows = make([dynamic]Id, context.temp_allocator)
	ch.edited = make([dynamic][17]byte, context.temp_allocator)
	if s, known := c.scopes[scope]; known && s.rights & 128 != 0 {
		ch.mine = me(c)
	}
	f(&ch, data)
	// A change is said in one frame, which a node applies whole or not at all.
	if ch.err == "" {
		size := 1 + 10
		for w in ch.cells {
			size += 1 + 16 + 1 + 16 + 5 + len(w.body)
		}
		if size > MAX_FRAME {
			ch.err = "a change may be 4 MiB at most, as it is said"
		}
	}
	if ch.err != "" {
		// All or nothing: what it typed in texts is taken back, as they were before it; nothing else was done.
		for &e in ch.edited {
			id: Id
			copy(id[:], e[:16])
			if row, held := c.rows[id]; held {
				ts := text_slot(row, e[16])
				if ts != nil && ts.text != nil {
					zsp.text_destroy(ts.text)
					free(ts.text)
					ts.text = nil
				}
				unview(c, row)
				if row.pages <= 0 && row.editors == 0 && !(id in c.unacked) {
					row_drop(c, row)
				}
			}
		}
		return false, keep(c, ch.err)
	}
	for &w in ch.cells {
		row := row_get(c, w.row)
		if w.kind == PIECE {
			// Typed in its text already: only held, as an editor's sealed piece is.
			if !merge(row, w.slot, held_make(w.kind, w.stamp, w.body, ch.mine)) {
				continue
			}
			unview(c, row)
			continue
		}
		accept(c, row, w.slot, held_make(w.kind, w.stamp, w.body, ch.mine))
	}
	if len(ch.cells) > 0 {
		send_cells(c, ch.cells[:], done, done_data)
	} else if done != nil {
		// A change of nothing is a barrier: it is done once all written before it is durable.
		barrier(c, done, done_data)
	}
	touched := make([dynamic]^Stored, context.temp_allocator)
	for id in ch.rows {
		if row, held := c.rows[id]; held && !slice.contains(touched[:], row) {
			append(&touched, row)
		}
	}
	rows_place(c, touched[:])
	return true, ""
}

@(private)
change_fail :: proc(ch: ^Change, why: string) {
	if ch.err == "" {
		ch.err = why
	}
}

// What is first done to a row in a change: one of another scope, or not to be written, fails the change; what editors
// have open in it is sealed first, their own writing, sent whatever becomes of the change.
@(private)
change_touch :: proc(ch: ^Change, id: Id) -> bool {
	if ch.err != "" {
		return false
	}
	if slice.contains(ch.rows[:], id) {
		return true
	}
	c := ch.client
	if !slice.contains(ch.fresh[:], id) {
		if why := may_write(c, id, ch.scope, true); why != "" {
			change_fail(ch, why)
			return false
		}
	}
	if row, held := c.rows[id]; held {
		for t in row.texts {
			if t.text != nil && t.text.open != 0 {
				seal_shown(c, row, t.slot)
			}
		}
	}
	append(&ch.rows, id)
	return true
}

@(private)
change_put :: proc(ch: ^Change, id: Id, slot: u8, kind: u8, body: []byte) {
	if len(body) > MAX_OPEN {
		change_fail(ch, "a value may be 1 MiB at most, less 192 bytes")
		return
	}
	if !change_touch(ch, id) {
		return
	}
	append(&ch.cells, Written{id, slot, kind, stamp(ch.client, ch.now), slice.clone(body, context.temp_allocator)})
}

// Makes a row in a list, at an order, with these values; returns its id.
insert :: proc(ch: ^Change, t: Table, list: string, order: u64, values: []Field) -> (id: Id) {
	c := ch.client
	// As late as anything heard of: later, then, than any right that is known to have ended.
	if ch.now > c.clock_ms {
		c.clock_ms, c.clock_n = ch.now, 0
	}
	zsp.put_u32(id[:], ch.scope)
	zsp.put_u32(id[4:], u32(c.clock_ms / 1000))
	b := random_u64()
	zsp.put_u64(id[8:], b)
	append(&ch.fresh, id)
	place(ch, id, list, order)
	set(ch, id, t, values)
	return
}

// Sets values of a row, by column.
set :: proc(ch: ^Change, id: Id, t: Table, values: []Field) {
	c := ch.client
	for f in values {
		col, found := column(t, f.name)
		if !found {
			change_fail(ch, keep(c, fmt.tprintf("no column %s to write", f.name)))
			return
		}
		if col.slot < 16 {
			change_fail(ch, keep(c, fmt.tprintf("no value goes in slot %d", col.slot)))
			return
		}
		body: []byte
		switch col.kind {
		case .Author, .Authors:
			change_fail(ch, "whose a row is cannot be written")
			return
		case .String, .Text:
			v, ok := f.value.(string)
			if !ok && f.value != nil {
				change_fail(ch, keep(c, fmt.tprintf("%s is a string", f.name)))
				return
			}
			// Empty text is what a text is before anything is written: it need only be said to clear one.
			if col.kind == .Text && v == "" && slice.contains(ch.fresh[:], id) {
				continue
			}
			body = transmute([]byte)v
		case .Bytes:
			v, ok := f.value.([]byte)
			if !ok && f.value != nil {
				change_fail(ch, keep(c, fmt.tprintf("%s is bytes", f.name)))
				return
			}
			body = v
		case .Number:
			v, ok := f.value.(f64)
			if !ok {
				change_fail(ch, keep(c, fmt.tprintf("%s is a number", f.name)))
				return
			}
			b := make([]byte, 8, context.temp_allocator)
			zsp.put_u64(b, transmute(u64)v)
			body = b
		case .Boolean:
			v, ok := f.value.(bool)
			if !ok {
				change_fail(ch, keep(c, fmt.tprintf("%s is true or false", f.name)))
				return
			}
			b := make([]byte, 1, context.temp_allocator)
			b[0] = 1 if v else 0
			body = b
		case .Row:
			v, ok := f.value.(Id)
			if !ok {
				change_fail(ch, keep(c, fmt.tprintf("%s is a row's id", f.name)))
				return
			}
			body = slice.clone(v[:], context.temp_allocator)
		}
		change_put(ch, id, col.slot, VALUE, body)
	}
}

// As set: the others' name for it is set.
update :: set

// Puts a row in a list, or moves it there; slot 1 unless said, for a row may be in fifteen lists at once.
place :: proc(ch: ^Change, id: Id, list: string, order: u64, slot: u8 = 1) {
	if order > 9007199254740991 {
		change_fail(ch, "an order is a whole number from 0 to 2^53")
		return
	}
	if slot < 1 || slot > 15 {
		change_fail(ch, "a row is placed in slots 1 to 15")
		return
	}
	c := ch.client
	if !(ch.scope in c.scopes) {
		change_fail(ch, "no such scope")
		return
	}
	t := tag(c, ch.scope, list)
	body: [24]byte
	copy(body[:16], t[:])
	zsp.put_u64(body[16:], order)
	change_put(ch, id, slot, PLACE, body[:])
}

delete_row :: proc(ch: ^Change, id: Id) {
	change_put(ch, id, 0, GRAVE, nil)
}

// Edits a text column as one piece of this change: `f` is given the text, and types in it (zsp.text_insert, text_delete,
// naming the piece it begins with `fresh`).
edit_text :: proc(ch: ^Change, id: Id, col: Column, f: proc(t: ^zsp.Text, fresh: u64, data: rawptr), data: rawptr = nil) {
	id := id
	if col.slot < 16 {
		change_fail(ch, "data slots are 16 to 255")
		return
	}
	if !change_touch(ch, id) {
		return
	}
	c := ch.client
	row := row_get(c, id)
	t := text_of(c, row, col.slot)
	key: [17]byte
	copy(key[:16], id[:])
	key[16] = col.slot
	if !slice.contains(ch.edited[:], key) {
		append(&ch.edited, key)
	}
	f(t, random_u64(), data)
	st := stamp(c, ch.now)
	body, closed := zsp.text_close(t, as_stamp(st))
	if !closed {
		return
	}
	if len(body) > MAX_OPEN {
		change_fail(ch, "an edit may be 1 MiB at most, less 192 bytes")
		return
	}
	append(&ch.cells, Written{id, col.slot, PIECE, st, slice.clone(body, context.temp_allocator)})
}

// A row this client may write in now, as far as it knows: "" if it may, else why not.
@(private)
may_write :: proc(c: ^Client, id: Id, scope: u32, asked := false) -> string {
	if scope_of(id) != scope {
		return "that row is of another scope"
	}
	if !asked && c.ready && !may(c, scope, .Write) {
		return "this client may not write there"
	}
	id := id
	born := u64(zsp.get_u32(id[4:]))
	if born * 1000 > c.clock_ms {
		if born > now_ms() / 1000 + LEAP_SECONDS {
			return "that row was made later than any clock may yet say"
		}
		c.clock_ms, c.clock_n = born * 1000, 0
	}
	return ""
}

// Each cell of what a client wrote, as it says it in Cells.
@(private)
written_each :: proc(body: []byte, f: proc(c: ^Client, id: Id, kind, slot: u8, stamp: [16]byte, body: []byte, data: rawptr), c: ^Client, data: rawptr = nil) {
	r := zsp.Reader{buf = body}
	id: Id
	for r.pos < len(r.buf) && !r.bad {
		tag := zsp.read_u8(&r)
		if tag < 128 {
			copy(id[:], zsp.read_take(&r, 16))
		}
		slot := zsp.read_u8(&r)
		st: [16]byte
		copy(st[:], zsp.read_take(&r, 16))
		b := zsp.read_bytes(&r)
		if !r.bad {
			f(c, id, tag & 127, slot, st, b, data)
		}
	}
}

@(private)
send_cells :: proc(c: ^Client, cells: []Written, done: proc(data: rawptr, out: Outcome) = nil, data: rawptr = nil) {
	scope := scope_of(cells[0].row)
	w := make([dynamic]byte)
	p := new(Pending)
	last: Id
	for &x, i in cells {
		if x.kind == PIECE {
			key: [17]byte
			copy(key[:16], x.row[:])
			key[16] = x.slot
			append(&p.texts, key)
		}
		again := i > 0 && x.row == last
		if !again && !slice.contains(p.rows[:], x.row) {
			append(&p.rows, x.row)
		}
		append(&w, x.kind | (128 if again else 0))
		if !again {
			id := x.row
			append(&w, ..id[:])
		}
		append(&w, x.slot)
		st := x.stamp
		append(&w, ..st[:])
		zsp.write_bytes(&w, x.body)
		last = x.row
	}
	p.body = w[:]
	p.scope, p.cells, p.done, p.data = scope, len(cells), done, data
	// What this client may no longer write in, since it began, is never said: a node refuses it.
	if c.ready && !may(c, scope, .Write) {
		c.owed = worse(c.owed, NOT_DELIVERED)
		c.never = worse(c.never, NOT_DELIVERED)
		for t in p.texts {
			c.refused_texts[t] = worse(c.refused_texts[t] if t in c.refused_texts else "", NOT_DELIVERED)
		}
		unwrite(c, scope, p.body)
		defer_outcome(c, done, data, {false, NOT_DELIVERED})
		pending_free(p)
		return
	}
	for id in p.rows {
		c.unacked[id] = (c.unacked[id] if id in c.unacked else 0) + 1
	}
	c.seq += 1
	p.seq = c.seq
	append(&c.pending, p)
	if c.ready {
		f := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&f, p.seq)
		append(&f, ..p.body)
		frame(c, CELLS, f[:])
		c.framed = p.seq
	}
}

@(private)
pending_free :: proc(p: ^Pending) {
	delete(p.body)
	delete(p.rows)
	delete(p.texts)
	free(p)
}

// Each write acknowledged is let go of, and whoever waits for it is told: durable, all of it up to there, but for the
// Cells the node refused, written where this client may no longer write, named by their sequence.
@(private)
on_ack :: proc(c: ^Client, r: ^zsp.Reader) {
	seq := zsp.read_varint(r)
	refused := make([dynamic]u64, context.temp_allocator)
	for r.pos < len(r.buf) && !r.bad {
		append(&refused, zsp.read_varint(r))
	}
	refetching := saying(c)
	for len(c.pending) > 0 && c.pending[0].seq <= seq {
		p := c.pending[0]
		if slice.contains(refused[:], p.seq) {
			fail(c, p, NO_LONGER_WRITES) // and let go of
			continue
		}
		ordered_remove(&c.pending, 0)
		if refetching {
			written_each(p.body, proc(c: ^Client, id: Id, _, _: u8, st: [16]byte, _: []byte, _: rawptr) {
				acked(c, id, st)
			}, c)
		}
		pending_settle(c, p)
		defer_outcome(c, p.done, p.data, {true, ""})
		pending_free(p)
	}
	if len(c.barriers) > 0 {
		unbar(c)
	}
}

// What was written is pending no more: its rows are let go of, unless something else holds them.
@(private)
pending_settle :: proc(c: ^Client, p: ^Pending) {
	for id in p.rows {
		n := c.unacked[id] - 1
		if n > 0 {
			c.unacked[id] = n
		} else {
			delete_key(&c.unacked, id)
			if row, held := c.rows[id]; held && row.pages <= 0 && row.editors == 0 {
				row_drop(c, row)
			}
		}
	}
}

// Tells `notify` once everything written so far is acknowledged, or that some of it never will be.
@(private)
barrier :: proc(c: ^Client, notify: proc(data: rawptr, out: Outcome), data: rawptr) {
	owed := c.owed
	c.owed = ""
	if len(c.pending) == 0 {
		defer_outcome(c, notify, data, {owed == "", owed})
		return
	}
	append(&c.barriers, Barrier{c.pending[len(c.pending) - 1].seq, owed, notify, data})
}

@(private)
unbar :: proc(c: ^Client) {
	lowest := c.pending[0].seq if len(c.pending) > 0 else max(u64)
	for len(c.barriers) > 0 && c.barriers[0].seq < lowest {
		b := c.barriers[0]
		ordered_remove(&c.barriers, 0)
		defer_outcome(c, b.notify, b.data, {b.failed == "", b.failed})
	}
}

// What was written that can never be durable, or may or may not be, is pending no more, and whoever waits is told so.
@(private)
fail :: proc(c: ^Client, p: ^Pending, why: string) {
	for x, i in c.pending {
		if x == p {
			ordered_remove(&c.pending, i)
			break
		}
	}
	unwrite(c, p.scope, p.body)
	pending_settle(c, p)
	told := false
	for &b in c.barriers {
		if b.seq >= p.seq {
			told = true
			b.failed = worse(b.failed, why)
		}
	}
	if !told {
		c.owed = worse(c.owed, why) // nobody waits for it yet: whoever next does is told
	}
	c.never = worse(c.never, why)
	for t in p.texts {
		c.refused_texts[t] = worse(c.refused_texts[t] if t in c.refused_texts else "", why)
	}
	defer_outcome(c, p.done, p.data, {false, why})
	pending_free(p)
	unbar(c)
}

// What will never be acknowledged, for why: never durable, if never said to a pipe; else Uncertain. Let go of.
@(private)
lose :: proc(c: ^Client, p: ^Pending, why: string) {
	fail(c, p, uncertain_of(c, why) if p.seq <= c.handed else keep(c, why))
}

@(private)
keep_given_up :: proc(c: ^Client, p: ^Pending) {
	// Counted with anything given up on after, as what was given up: a copy, as fail lets the pending go.
	q := new(Pending)
	q^ = p^
	q.body = slice.clone(p.body)
	q.rows = slice.clone_to_dynamic(p.rows[:])
	q.texts = {}
	q.done = nil
	append(&c.given_up, q)
}

// All it holds is given up on, for why.
@(private)
give_up :: proc(c: ^Client, why: string) {
	for len(c.pending) > 0 {
		p := c.pending[0]
		keep_given_up(c, p)
		lose(c, p, why)
	}
}

// Gives up on all it holds, and anything sealed after: why it never will be delivered, counted, or as said.
@(private)
abandon :: proc(c: ^Client, why: string, counted: bool) -> string {
	c.abandoned = keep(c, why if why != "" else "given up on")
	c.abandon_counted = counted
	told := undelivered_said(c, true, max(u64)) if counted else c.abandoned
	give_up(c, told)
	return told
}

// How much is written and not yet acknowledged, as what is said of giving up on it.
@(private)
undelivered_said :: proc(c: ^Client, closed: bool, up_to: u64) -> string {
	rows := make([dynamic]Id, context.temp_allocator)
	cells, bytes := 0, 0
	count :: proc(p: ^Pending, rows: ^[dynamic]Id, cells, bytes: ^int) {
		for id in p.rows {
			if !slice.contains(rows[:], id) {
				append(rows, id)
			}
		}
		cells^ += p.cells
		bytes^ += len(p.body)
	}
	if closed {
		for p in c.given_up {
			count(p, &rows, &cells, &bytes)
		}
	}
	for p in c.pending {
		if p.seq > up_to {
			break
		}
		count(p, &rows, &cells, &bytes)
	}
	return keep(c, fmt.tprintf("%s%s %d cells of %d rows, %d bytes, not yet acknowledged", UNDELIVERED, "the client was closed and gave up on" if closed else "gave up waiting for", cells, len(rows), bytes))
}

// What was written, and never will be durable, or may or may not be, is taken back from what is shown, cell by cell; and
// the windows and questions of its scope are had again, as the node has them.
@(private)
unwrite :: proc(c: ^Client, scope: u32, body: []byte) {
	U :: struct {
		touched: [dynamic]^Stored,
		ids:     [dynamic]Id,
	}
	u := U{make([dynamic]^Stored, context.temp_allocator), make([dynamic]Id, context.temp_allocator)}
	written_each(body, proc(c: ^Client, id: Id, kind, slot: u8, st: [16]byte, _: []byte, data: rawptr) {
		u := (^U)(data)
		if !slice.contains(u.ids[:], id) {
			append(&u.ids, id)
		}
		c.taken_back[id] = true
		row, held := c.rows[id]
		if !held {
			return
		}
		if !slice.contains(u.touched[:], row) {
			append(&u.touched, row)
		}
		if kind == GRAVE {
			row.dead = false // what it killed is had again
			return
		}
		if slot_remove(row, slot, st) {
			if ts := text_slot(row, slot); ts != nil && ts.text != nil {
				rebuild(c, row, slot)
			}
		}
	}, c, &u)
	// What else is pending there, which this may have written over, or killed, is shown again as it was written.
	for q in c.pending {
		mine: ^Device
		if s, ok := c.scopes[q.scope]; ok && s.rights & 128 != 0 {
			mine = me(c)
		}
		V :: struct {
			u:    ^U,
			mine: ^Device,
		}
		v := V{&u, mine}
		written_each(q.body, proc(c: ^Client, id: Id, kind, slot: u8, st: [16]byte, b: []byte, data: rawptr) {
			v := (^V)(data)
			if !slice.contains(v.u.ids[:], id) {
				return
			}
			row := row_get(c, id)
			if !slice.contains(v.u.touched[:], row) {
				append(&v.u.touched, row)
			}
			accept(c, row, slot, held_make(kind, st, b, v.mine))
		}, c, &v)
	}
	for row in u.touched {
		unview(c, row)
	}
	rows_place(c, u.touched[:])
	c.resync[scope] = true
	later(c)
}

// Each window and question of a scope something written in was taken back from is had again, as the node has it.
@(private)
resynced :: proc(c: ^Client) {
	if c.ready && !c.closed {
		for scope in c.resync {
			for w in c.windows {
				if w.scope != scope || w.denied {
					continue
				}
				if len(w.pages) == 0 {
					window_open(c, w)
				} else {
					for p in w.pages {
						watch(c, p)
					}
				}
			}
			// Asked again under other numbers, all of those before ended first.
			again := make([dynamic]^Asked, context.temp_allocator)
			for _, a in c.asked {
				if !a.stopped && a.scope == scope {
					append(&again, a)
				}
			}
			slice.sort_by(again[:], proc(x, y: ^Asked) -> bool {return x.id < y.id})
			for a in again {
				said_all(c, a)
				w := make([dynamic]byte, context.temp_allocator)
				zsp.write_varint(&w, a.id)
				frame(c, UNASK, w[:])
				delete_key(&c.asked, a.id)
			}
			for a in again {
				c.next_ask += 1
				a.id = c.next_ask
				c.asked[a.id] = a
				ask_send(c, a, again = true)
			}
		}
	}
	clear(&c.resync)
}

// What is yet to be said where this client may write no longer, as the node has just said, fails now, and is not said.
@(private)
refuse_unwritable :: proc(c: ^Client) {
	if len(c.out) == 0 {
		return
	}
	unwritable := make([dynamic]^Pending, context.temp_allocator)
	for p in c.pending {
		if !may(c, p.scope, .Write) {
			append(&unwritable, p)
		}
	}
	if len(unwritable) == 0 {
		return
	}
	was := c.out
	c.out = {}
	r := zsp.Reader{buf = was[:]}
	unsaid := make([dynamic]^Pending, context.temp_allocator)
	for r.pos < len(r.buf) && !r.bad {
		at := r.pos
		n := int(zsp.read_varint(&r))
		f := zsp.read_take(&r, n)
		if r.bad {
			break
		}
		is: ^Pending
		if len(f) > 0 && f[0] == CELLS {
			fr := zsp.Reader{buf = f[1:]}
			seq := zsp.read_varint(&fr)
			for p in unwritable {
				if p.seq == seq {
					is = p
				}
			}
		}
		if is != nil {
			append(&unsaid, is)
		} else {
			append(&c.out, ..was[at:r.pos])
		}
	}
	delete(was)
	for p in unsaid {
		lose(c, p, NO_LONGER_WRITES) // yet to be said here, though maybe said to a pipe before
	}
}

