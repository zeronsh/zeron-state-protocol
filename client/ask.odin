package client

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import "../zsp"

// ---------------------------------------------------------------- questions, as values to be composed: SPEC.md 15

Where_Op :: enum u8 {
	All,
	Any,
	None,
	Is, // a value that is this, whatever the case of text
	Exactly, // byte for byte
	Between, // both included; either may be nil
	Over,
	Under,
	Among,
	Begins,
	Contains,
	Has,
	Matches,
	In_List,
	Ids,
	Refers, // refers, by a column of row ids, to a row of a scope that ...
	Referred, // is referred to, by so many of a scope that ...
}

Match :: struct {
	any:    bool, // one of the words will do
	phrase: bool, // in a row
	prefix: bool, // the last may be only begun
	inside: bool, // they may be parts of words
	typos:  int, // letters that may be wrong in each: 0 to 3
}

// A condition. Made by the procedures below, which put what they are given in temporary memory: a question is
// written down as it is asked.
Where :: struct {
	op:      Where_Op,
	column:  string,
	lo, hi:  Value,
	values:  []Value,
	of:      []Where,
	match:   Match,
	text:    string,
	ids:     []Id,
	scope:   u32,
	columns: Table, // of what refers or is referred to, if not the question's
	least:   u64,
	most:    u64,
}

all :: proc(of: ..Where) -> Where {return {op = .All, of = slice.clone(of, context.temp_allocator)}}
any_of :: proc(of: ..Where) -> Where {return {op = .Any, of = slice.clone(of, context.temp_allocator)}}
none :: proc(w: Where) -> Where {return {op = .None, of = slice.clone([]Where{w}, context.temp_allocator)}}
is :: proc(column: string, v: Value) -> Where {return {op = .Is, column = column, lo = v}}
exactly :: proc(column: string, v: Value) -> Where {return {op = .Exactly, column = column, lo = v}}
between :: proc(column: string, lo, hi: Value) -> Where {return {op = .Between, column = column, lo = lo, hi = hi}}
over :: proc(column: string, than: Value) -> Where {return {op = .Over, column = column, lo = than}}
under :: proc(column: string, than: Value) -> Where {return {op = .Under, column = column, lo = than}}
among :: proc(column: string, values: ..Value) -> Where {return {op = .Among, column = column, values = slice.clone(values, context.temp_allocator)}}
begins :: proc(column: string, with: string) -> Where {return {op = .Begins, column = column, text = with}}
contains :: proc(column: string, what: string) -> Where {return {op = .Contains, column = column, text = what}}
has :: proc(column: string) -> Where {return {op = .Has, column = column}}
matches :: proc(column: string, text: string, how := Match{}) -> Where {return {op = .Matches, column = column, text = text, match = how}}
in_list :: proc(name: string) -> Where {return {op = .In_List, text = name}}
ids :: proc(of: ..Id) -> Where {return {op = .Ids, ids = slice.clone(of, context.temp_allocator)}}
refers :: proc(column: string, scope: u32, to: Where, columns: Table = nil) -> Where {
	return {op = .Refers, column = column, scope = scope, of = slice.clone([]Where{to}, context.temp_allocator), columns = columns}
}
referred :: proc(scope: u32, column: string, by: Where, least: u64 = 1, most: u64 = max(u64), columns: Table = nil) -> Where {
	return {op = .Referred, column = column, scope = scope, of = slice.clone([]Where{by}, context.temp_allocator), least = least, most = most, columns = columns}
}

Total_Fn :: enum u8 {
	Sum = 1,
	Min,
	Max,
	Count,
	Facet,
}

Total :: struct {
	name:   string,
	fn:     Total_Fn,
	column: string,
	n:      int, // of a facet, how many values at most: 100 if 0
}

Question :: struct {
	scope:    u32,
	table:    Table,
	filter:   Maybe(Where), // all, if nil
	// "best", "newest", "oldest", a column, or one after a minus for the greatest first: in order of weight. Newest if none.
	order:    []string,
	offset:   int,
	limit:    int, // 50 if 0
	from_end: bool, // offset and limit count back from the end
	totals:   []Total,
}

@(private)
BYTES, FOLD, NUMBER, BOOL, ID, WORDS, CREATED, MODIFIED, ORDER, BY_AUTHOR :: u8(1), u8(2), u8(3), u8(4), u8(5), u8(6), u8(7), u8(8), u8(9), u8(10)

@(private)
Patch :: struct {
	at:    int, // where in the head a list's tag goes
	scope: u32,
	name:  string, // owned
}

@(private)
Told :: struct {
	name:  string, // the table's, or the question's: kept as the question is
	facet: bool,
	kind:  u8,
}

@(private)
Writing :: struct {
	w:       ^[dynamic]byte,
	columns: Table,
	scope:   u32, // whose lists are named
	patches: ^[dynamic]Patch,
	err:     string,
}

@(private)
find_column :: proc(x: ^Writing, name: string) -> (slot: u8, path: string, is: string, ok: bool) {
	if name == "@created" {
		return 0, "", "created", true
	} else if name == "@modified" {
		return 0, "", "modified", true
	}
	if c, found := column(x.columns, name); found {
		return c.slot, "", kind_name(c.kind), true
	}
	dot := strings.index_byte(name, '.')
	if dot < 0 {
		return
	}
	c, found := column(x.columns, name[:dot])
	if !found {
		return
	}
	path = name[dot + 1:]
	if colon := strings.index_byte(path, ':'); colon >= 0 {
		is = path[colon + 1:]
		path = path[:colon]
		if kind_by_name(is) == 0 {
			return
		}
	}
	return c.slot, path, is, true
}

@(private)
kind_name :: proc(k: Column_Kind) -> string {
	switch k {
	case .String, .Text:
		return "string"
	case .Number:
		return "number"
	case .Boolean:
		return "boolean"
	case .Row:
		return "id"
	case .Bytes:
		return "bytes"
	case .Author, .Authors:
		return "author"
	}
	return ""
}

@(private)
kind_by_name :: proc(is: string) -> u8 {
	switch is {
	case "string", "text":
		return FOLD
	case "number":
		return NUMBER
	case "boolean":
		return BOOL
	case "id", "row":
		return ID
	case "bytes":
		return BYTES
	}
	return 0
}

@(private)
kind_of_value :: proc(is: string, v: Value) -> u8 {
	if k := kind_by_name(is); k != 0 {
		return k
	}
	#partial switch _ in v {
	case f64:
		return NUMBER
	case bool:
		return BOOL
	case Id:
		return ID
	}
	return FOLD
}

// Writes a column, read as a kind of value, and says which.
@(private)
put_column :: proc(x: ^Writing, name: string, v: Value, want: u8 = 0) -> u8 {
	slot, path, is, ok := find_column(x, name)
	if !ok {
		if x.err == "" {
			x.err = fmt.tprintf("no column %s", name)
		}
		return FOLD
	}
	switch is {
	case "created":
		append(x.w, CREATED)
		return CREATED
	case "modified":
		append(x.w, MODIFIED)
		return MODIFIED
	case "author":
		append(x.w, BY_AUTHOR, slot)
		return BY_AUTHOR
	}
	kind := want if want != 0 else kind_of_value(is, v)
	append(x.w, kind, slot)
	zsp.write_bytes(x.w, transmute([]byte)path)
	return kind
}

@(private)
put_value :: proc(x: ^Writing, kind: u8, v: Value) {
	switch kind {
	case NUMBER, CREATED, MODIFIED:
		n, _ := v.(f64)
		b: [8]byte
		zsp.put_u64(b[:], transmute(u64)n)
		zsp.write_bytes(x.w, b[:])
	case BOOL:
		t, _ := v.(bool)
		zsp.write_bytes(x.w, {1} if t else {0})
	case:
		switch y in v {
		case string:
			zsp.write_bytes(x.w, transmute([]byte)y)
		case []byte:
			zsp.write_bytes(x.w, y)
		case Id:
			id := y
			zsp.write_bytes(x.w, id[:])
		case f64, bool, []string:
			if x.err == "" {
				x.err = "a value of another kind than its column's"
			}
		}
	}
}

@(private)
put_range :: proc(x: ^Writing, name: string, lo, hi: Value, lo_in, hi_in: bool, want: u8 = 0) {
	append(x.w, 4)
	kind := put_column(x, name, lo if lo != nil else hi, want)
	append(x.w, (1 if lo != nil else 0) | (2 if hi != nil else 0) | (4 if lo_in else 0) | (8 if hi_in else 0))
	if lo != nil {
		put_value(x, kind, lo)
	}
	if hi != nil {
		put_value(x, kind, hi)
	}
}

@(private)
put_tag :: proc(x: ^Writing, scope: u32, name: string) {
	append(x.patches, Patch{len(x.w), scope, strings.clone(name)})
	append(x.w, ..make([]byte, 16, context.temp_allocator))
}

@(private)
put_where :: proc(x: ^Writing, c: Where) {
	w := x.w
	switch c.op {
	case .All:
		if len(c.of) == 0 {
			append(w, 0)
		} else {
			append(w, 1)
			zsp.write_varint(w, u64(len(c.of)))
			for y in c.of {
				put_where(x, y)
			}
		}
	case .Any:
		append(w, 2)
		zsp.write_varint(w, u64(len(c.of)))
		for y in c.of {
			put_where(x, y)
		}
	case .None:
		append(w, 3)
		put_where(x, c.of[0])
	case .Is:
		put_range(x, c.column, c.lo, c.lo, true, true)
	case .Exactly:
		_, is_text := c.lo.(string)
		put_range(x, c.column, c.lo, c.lo, true, true, BYTES if is_text else 0)
	case .Between:
		put_range(x, c.column, c.lo, c.hi, true, true)
	case .Over:
		put_range(x, c.column, c.lo, nil, false, true)
	case .Under:
		put_range(x, c.column, nil, c.lo, true, false)
	case .Among:
		append(w, 5)
		kind := put_column(x, c.column, c.values[0] if len(c.values) > 0 else nil)
		zsp.write_varint(w, u64(len(c.values)))
		for v in c.values {
			put_value(x, kind, v)
		}
	case .Begins, .Contains:
		append(w, 6 if c.op == .Begins else 7)
		// A column of bytes is compared byte for byte; any other as text, without case or marks.
		_, _, is, _ := find_column(x, c.column)
		put_column(x, c.column, c.text, BYTES if is == "bytes" else FOLD)
		zsp.write_bytes(w, transmute([]byte)c.text)
	case .Has:
		append(w, 8)
		put_column(x, c.column, nil)
	case .In_List:
		append(w, 9)
		put_tag(x, x.scope, c.text)
	case .Matches:
		append(w, 10)
		put_column(x, c.column, c.text, WORDS)
		append(w, 2 if c.match.phrase else 1 if c.match.any else 0)
		append(w, (1 if c.match.prefix else 0) | (2 if c.match.inside else 0) | u8(clamp(c.match.typos, 0, 3)) * 4)
		zsp.write_bytes(w, transmute([]byte)c.text)
	case .Ids:
		append(w, 11)
		zsp.write_varint(w, u64(len(c.ids)))
		for id in c.ids {
			id := id
			append(w, ..id[:])
		}
	case .Refers, .Referred:
		inner := Writing{w = w, columns = c.columns if c.columns != nil else x.columns, scope = c.scope, patches = x.patches}
		append(w, 12 if c.op == .Refers else 13)
		put_column(x if c.op == .Refers else &inner, c.column, nil, ID)
		zsp.write_varint(w, u64(c.scope))
		if c.op == .Referred {
			zsp.write_varint(w, c.least)
			if c.most >= 1 << 53 {
				append(w, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01)
			} else {
				zsp.write_varint(w, c.most)
			}
		}
		put_where(&inner, c.of[0])
		if inner.err != "" && x.err == "" {
			x.err = inner.err
		}
	}
}

// ---------------------------------------------------------------- asking

@(private)
Asked :: struct {
	id:       u64,
	scope:    u32,
	table:    Table,
	head:     []byte, // the question to its order, with room for its lists' tags
	tail:     []byte, // its totals
	patches:  [dynamic]Patch,
	from_end: bool,
	offset:   int,
	limit:    int,
	told:     [dynamic]Told,
	observer: proc(data: rawptr, a: ^Answer),
	data:     rawptr,
	ids:      [dynamic]Id,
	said:     ^Said, // while being sent afresh
	acked:    ^Said,
	once:     bool, // to be answered once
	fetched:  bool, // and it has been
	stopped:  bool, // though the node may not know yet, and count on its rows being held
	for_row:  ^Stored, // asked for an editor's row: kept while it is edited
	answer:   ^Answer,
	status:   Answer_Status,
	progress: f64,
	total:    int,
	first:    int,
	totals:   rawptr, // the block the latest totals are in
	totals_n: int,
	changed:  bool,
}

// What an ask gives: what moves it and stops it.
Asking :: struct {
	client: ^Client,
	asked:  ^Asked,
}

// Writes a question down, as an Asked: nil, and why not, if it cannot be asked.
@(private)
question_write :: proc(c: ^Client, q: Question) -> (a: ^Asked, err: string) {
	a = new(Asked)
	a.scope, a.table, a.from_end, a.offset = q.scope, q.table, q.from_end, q.offset
	a.limit = q.limit if q.limit != 0 else 50
	head := make([dynamic]byte)
	x := Writing{w = &head, columns = q.table, scope = q.scope, patches = &a.patches}
	zsp.write_varint(&head, u64(q.scope))
	put_where(&x, q.filter.? or_else Where{op = .All})
	order := q.order if len(q.order) > 0 else []string{"newest"}
	zsp.write_varint(&head, u64(len(order)))
	for name in order {
		desc := strings.has_prefix(name, "-")
		switch {
		case name == "best":
			append(&head, 1, 0)
		case name == "newest":
			append(&head, 2, 1)
		case name == "oldest":
			append(&head, 2, 0)
		case strings.has_prefix(name, "@list:") || strings.has_prefix(name, "-@list:"):
			append(&head, 0, 1 if desc else 0)
			append(&head, ORDER)
			put_tag(&x, q.scope, name[7:] if desc else name[6:])
		case:
			append(&head, 0, 1 if desc else 0)
			put_column(&x, name[1:] if desc else name, nil)
		}
	}
	tail := make([dynamic]byte)
	tx := Writing{w = &tail, columns = q.table, scope = q.scope, patches = &a.patches}
	names := make([dynamic]Total, context.temp_allocator)
	append(&names, ..q.totals)
	slice.sort_by(names[:], proc(a, b: Total) -> bool {return a.name < b.name})
	zsp.write_varint(&tail, u64(len(names)))
	for t in names {
		if t.fn < .Sum || t.fn > .Facet {
			tx.err = "no such total"
			break
		}
		append(&tail, u8(t.fn))
		kind := put_column(&tx, t.column, nil, NUMBER if t.fn == .Sum else 0)
		append(&a.told, Told{t.name, t.fn == .Facet, kind})
		n := t.n
		if n == 0 && t.fn == .Facet {
			n = 100
		}
		zsp.write_varint(&tail, u64(n))
	}
	a.head, a.tail = head[:], tail[:]
	err = x.err if x.err != "" else tx.err
	if err == "" && (q.offset < 0 || a.limit < 0) {
		err = "a stretch of a question is whole numbers, 0 or more"
	}
	if err != "" {
		asked_free(c, a)
		return nil, keep(c, err)
	}
	return a, ""
}

@(private)
asked_free :: proc(c: ^Client, a: ^Asked) {
	delete(a.head)
	delete(a.tail)
	for p in a.patches {
		delete(p.name)
	}
	delete(a.patches)
	delete(a.told)
	delete(a.ids)
	said_free(a.said)
	said_free(a.acked)
	if a.answer != nil {
		append(&c.retired_states, a.answer)
	}
	if a.totals != nil {
		append(&c.retired_states, a.totals)
	}
	free(a)
}

// Asks a question, which stays asked: the observer hears the answer at once, and again whenever it changes, at most once
// a turn. What it is given is valid until it is next told. Nil, and why, if it cannot be asked.
ask :: proc(c: ^Client, q: Question, observer: proc(data: rawptr, a: ^Answer), data: rawptr = nil) -> (asking: ^Asking, err: string) {
	a: ^Asked
	a, err = question_write(c, q)
	if a == nil {
		return
	}
	a.observer, a.data = observer, data
	c.next_ask += 1
	a.id = c.next_ask
	c.asked[a.id] = a
	if c.ready {
		ask_send(c, a)
	}
	c.handing += 1
	observer(data, answer_of(c, a))
	c.handing -= 1
	asking = new(Asking)
	asking^ = {c, a}
	return
}

// Another stretch of what was asked. One that cannot be asked for is refused, and what was asked stands.
ask_move :: proc(x: ^Asking, offset: int, limit := 0) -> bool {
	a := x.asked
	if a.stopped || offset < 0 || limit < 0 {
		return false
	}
	a.offset = offset
	if limit != 0 {
		a.limit = limit
	}
	if x.client.ready {
		ask_send(x.client, a)
	}
	return true
}

ask_stop :: proc(x: ^Asking) {
	c, a := x.client, x.asked
	free(x)
	if a.stopped {
		return
	}
	a.stopped = true
	if !c.ready {
		unasked(c, a)
		return
	}
	w := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&w, a.id)
	frame(c, UNASK, w[:])
}

// Asks a question once, and waits for the answer, turning the loop: for a connection, should there be none, and for the
// index to be made. Nothing is kept up afterwards. The answer is valid until the loop next turns; nil, and why, if the
// question cannot be asked, or `timeout` passes first.
fetch :: proc(c: ^Client, q: Question, timeout: time.Duration) -> (answer: ^Answer, err: string) {
	a: ^Asked
	a, err = question_write(c, q)
	if a == nil {
		return
	}
	a.once = true
	c.next_ask += 1
	a.id = c.next_ask
	c.asked[a.id] = a
	id := a.id
	if c.closed {
		fetched(c, a)
	} else if c.ready {
		ask_send(c, a)
	}
	W :: struct {
		c:  ^Client,
		id: u64,
		a:  ^Asked,
	}
	w := W{c, id, a}
	done := wait_until(c, proc(data: rawptr) -> bool {
		w := (^W)(data)
		x, still := w.c.asked[w.id]
		return !still || x != w.a || w.a.fetched
	}, &w, timeout)
	x, still := c.asked[id]
	if still && x == a {
		if !done || !a.fetched {
			a.fetched = true
			a.status = .Faulty if a.status == .Loading else a.status
		}
		answer = answer_of(c, a)
		a.answer = nil // the answer stands, for whoever has it, until the loop next turns
		append(&c.retired_states, answer)
		unasked_quiet(c, a)
		if !done {
			return answer, "no answer came in time"
		}
		return answer, ""
	}
	return nil, "no answer came"
}

// Says a question, as it is to be now: faulty, alone and at once, if it cannot be.
@(private)
ask_send :: proc(c: ^Client, a: ^Asked, again := false) {
	may := a.scope in c.scopes
	body := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&body, a.id)
	at := len(body)
	append(&body, ..a.head)
	for p in a.patches {
		if !(p.scope in c.scopes) {
			may = false
			continue
		}
		t := tag(c, p.scope, p.name)
		copy(body[at + p.at:], t[:])
	}
	append(&body, 1 if a.from_end else 0)
	zsp.write_varint(&body, u64(a.offset))
	zsp.write_varint(&body, u64(a.limit))
	append(&body, ..a.tail)
	if !may {
		a.status = .Denied
		show(c, a, nil)
		touch_answer(c, a)
		fetched(c, a)
		return
	}
	frame(c, FETCH if a.once else ASK, body[:])
}

@(private)
on_answer :: proc(c: ^Client, r: ^zsp.Reader) -> bool {
	a, ok := c.asked[zsp.read_varint(r)]
	if !ok {
		return !r.bad
	}
	flags := zsp.read_u8(r)
	if flags & 16 != 0 {
		unasked(c, a)
		return !r.bad
	} else if flags & 14 != 0 {
		if flags & 8 != 0 {
			a.status, a.progress = .Indexing, f64(zsp.read_u8(r)) / 100
		} else {
			a.status = .Denied if flags & 2 != 0 else .Faulty
			show(c, a, nil)
		}
		touch_answer(c, a)
		if a.status != .Indexing {
			fetched(c, a)
		}
		return !r.bad
	}
	a.status, a.progress = .Ready if flags & 1 != 0 else .Stale, 1
	a.total, a.first = int(zsp.read_varint(r)), int(zsp.read_varint(r))
	n := zsp.read_count(r, 16)
	got := make([dynamic]Id, 0, n, context.temp_allocator)
	for _ in 0 ..< n {
		id: Id
		copy(id[:], zsp.read_take(r, 16))
		append(&got, id)
	}
	if r.bad {
		return false
	}
	again, acked := a.said, a.acked
	a.said, a.acked = nil, nil
	show(c, a, got[:])
	for id in got {
		if row, held := c.rows[id]; held && again != nil {
			if list, said := again[id]; said && len(list) > 0 {
				prune(c, row, again, acked)
			}
		}
	}
	said_free(again)
	said_free(acked)
	sweep(c)
	// Its totals: one block, with the names and what each holds.
	Raw :: struct {
		some:   bool,
		number: f64,
		facets: [dynamic]struct {
			count: int,
			value: []byte,
		},
	}
	raws := make([dynamic]Raw, context.temp_allocator)
	count := int(zsp.read_varint(r))
	size := 0
	for i in 0 ..< count {
		some := zsp.read_u8(r) != 0
		b := zsp.read_take(r, 8)
		x := Raw{some = some}
		if b != nil {
			x.number = transmute(f64)zsp.get_u64(b)
		}
		x.facets = make([dynamic]struct {
				count: int,
				value: []byte,
			}, context.temp_allocator)
		facets := zsp.read_count(r) // once: a range's end is read again each time round
		for _ in 0 ..< facets {
			k := int(zsp.read_varint(r))
			v := zsp.read_bytes(r)
			append(&x.facets, struct {
					count: int,
					value: []byte,
				}{k, v})
			size += len(v)
		}
		if r.bad {
			return false
		}
		if i < len(a.told) {
			append(&raws, x)
		}
	}
	if a.totals != nil {
		append(&c.retired_states, a.totals)
		a.totals = nil
	}
	for x in raws {
		size += len(x.facets) * size_of(Facet)
	}
	if len(raws) > 0 {
		block, _ := mem.alloc(len(raws) * size_of(Total_Value) + size + 64, align_of(Total_Value))
		values := ([^]Total_Value)(block)[:len(raws)]
		at := uintptr(block) + uintptr(len(raws) * size_of(Total_Value))
		for x, i in raws {
			t := a.told[i]
			facets := ([^]Facet)(rawptr(at))[:len(x.facets)]
			at += uintptr(len(x.facets) * size_of(Facet))
			values[i] = {name = t.name}
			for f, j in x.facets {
				facets[j] = {value = total_read(t.kind, f.value), count = f.count}
			}
			if t.facet {
				values[i].facets = facets
			} else if len(facets) > 0 {
				values[i].value = facets[0].value // the least or the most, as it is
			} else if x.some {
				values[i].value = x.number
			}
		}
		// Bytes facets hold are copied into the block, after the facets.
		for &v in values {
			for &f in v.facets {
				if s, is := f.value.(string); is {
					mem.copy(rawptr(at), raw_data(s), len(s))
					f.value = string(([^]byte)(rawptr(at))[:len(s)])
					at += uintptr(len(s))
				}
			}
			if s, is := v.value.(string); is && len(v.facets) == 0 {
				mem.copy(rawptr(at), raw_data(s), len(s))
				v.value = string(([^]byte)(rawptr(at))[:len(s)])
				at += uintptr(len(s))
			}
		}
		a.totals, a.totals_n = block, len(raws)
	} else {
		a.totals_n = 0
	}
	touch_answer(c, a)
	fetched(c, a)
	return !r.bad
}

@(private)
total_read :: proc(kind: u8, b: []byte) -> Value {
	switch kind {
	case NUMBER, CREATED, MODIFIED:
		if len(b) == 8 {
			return transmute(f64)zsp.get_u64(b)
		}
		return nil
	case BOOL:
		return len(b) == 1 && b[0] == 1
	}
	return string(b)
}

// What was asked once has been answered: of no more concern but to whoever waits for it.
@(private)
fetched :: proc(c: ^Client, a: ^Asked) {
	if a.once && !a.fetched {
		a.fetched = true
		a.stopped = true
	}
	// An editor's row is here, or known not to be anywhere: what its editors typed before is typed in it.
	if row := a.for_row; row != nil && len(row.awaited) > 0 {
		if len(a.ids) > 0 || a.status == .Ready || a.status == .Denied || a.status == .Faulty || c.closed {
			editors_arrived(c, row)
		}
	}
}

// Holds the rows of an answer, and lets go of those of the last.
@(private)
show :: proc(c: ^Client, a: ^Asked, got: []Id) {
	old := a.ids
	a.ids = {}
	for id in got {
		append(&a.ids, id)
		row_get(c, id).pages += 1
	}
	for id in old {
		if row, held := c.rows[id]; held {
			release(c, row)
		}
	}
	delete(old)
}

// A question is no more, here or at the node.
@(private)
unasked :: proc(c: ^Client, a: ^Asked) {
	unasked_quiet(c, a)
	sweep(c)
}

@(private)
unasked_quiet :: proc(c: ^Client, a: ^Asked) {
	if c.asked[a.id] == a {
		delete_key(&c.asked, a.id)
	}
	if a.for_row != nil && a.for_row.asking == a {
		a.for_row.asking = nil
	}
	show(c, a, nil)
	if a.once && !a.stopped {
		a.stopped = true
	}
	if a.once && c.ready {
		// The node forgets a fetch once it has answered it; one given up on before, it is told to.
		w := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&w, a.id)
		frame(c, UNASK, w[:])
	}
	asked_free(c, a)
}

// What a question shows is to be read again, as it was all sent afresh.
@(private)
said_all :: proc(c: ^Client, a: ^Asked) {
	said_free(a.said)
	said_free(a.acked)
	a.acked = nil
	a.said = new(Said)
	for id in a.ids {
		a.said[id] = {}
	}
}

@(private)
touch_answer :: proc(c: ^Client, a: ^Asked) {
	a.changed = true
	if a.answer != nil {
		append(&c.retired_states, a.answer)
		a.answer = nil
	}
	later(c)
}

@(private)
touch_asked :: proc(c: ^Client, row: ^Stored) {
	for _, a in c.asked {
		if !a.changed && slice.contains(a.ids[:], row.id) {
			touch_answer(c, a)
		}
	}
}

@(private)
answer_of :: proc(c: ^Client, a: ^Asked) -> ^Answer {
	if a.answer != nil {
		return a.answer
	}
	rows := make([dynamic]^Row, context.temp_allocator)
	for id in a.ids {
		row, held := c.rows[id]
		if !held || row.dead {
			continue
		}
		// A row's order is that of its first place.
		order: u64
		for slot in u8(1) ..= 15 {
			if cells := slot_cells(slot_find(row, slot)); len(cells) > 0 {
				order = zsp.get_u64(body_of(cells[0])[16:])
				break
			}
		}
		append(&rows, view(c, row, a.table, order))
	}
	raw := make([]byte, size_of(Answer) + len(rows) * size_of(^Row))
	ans := (^Answer)(raw_data(raw))
	list := ([^]^Row)(rawptr(uintptr(raw_data(raw)) + size_of(Answer)))[:len(rows)]
	copy(list, rows[:])
	ans^ = {rows = list, status = a.status, progress = a.progress, total = a.total, first = a.first}
	if a.totals != nil {
		ans.totals = ([^]Total_Value)(a.totals)[:a.totals_n]
	}
	a.answer = ans
	return ans
}

// Has a row that is being edited shown, if nothing else shows it, so that what others write in it is heard of too.
@(private)
keep_row :: proc(c: ^Client, row: ^Stored) {
	if row.pages > 0 || row.editors == 0 || row.asking != nil {
		return
	}
	q := Question{scope = scope_of(row.id), filter = ids(row.id), limit = 1}
	a, _ := question_write(c, q)
	if a == nil {
		return
	}
	a.for_row = row
	a.observer = proc(data: rawptr, ans: ^Answer) {}
	c.next_ask += 1
	a.id = c.next_ask
	c.asked[a.id] = a
	row.asking = a
	if c.ready {
		ask_send(c, a)
	}
}

// Lets go of what keeps a row for its editors, once none edits it.
@(private)
unkeep_row :: proc(c: ^Client, row: ^Stored) {
	a := row.asking
	if a == nil || row.editors > 0 {
		return
	}
	row.asking = nil
	a.for_row = nil
	if a.stopped {
		return
	}
	a.stopped = true
	if !c.ready {
		unasked(c, a)
		return
	}
	w := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&w, a.id)
	frame(c, UNASK, w[:])
}
