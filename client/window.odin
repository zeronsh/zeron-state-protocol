package client

import "core:fmt"
import "core:strings"
import "../zsp"

@(private)
Page :: struct {
	id:      u64,
	window:  ^Window,
	lo, hi:  [40]byte,
	open:    bool, // still owed its first sync
	settled: bool,
	before:  int,
	after:   int,
	limit:   int, // as first asked for, until the node says what the page spans
	back:    bool,
	stale:   ^Said, // while being sent afresh: rows, and which cells of each are there still
	acked:   ^Said, // and of those rows, cells this client wrote that were acknowledged meanwhile
}

@(private)
Window :: struct {
	key:       string,
	scope:     u32,
	list:      string,
	table:     Table,
	size:      int,
	back:      bool, // it begins at the end
	bare:      bool,
	pages:     [dynamic]^Page,
	keys:      [dynamic][40]byte, // of the rows it holds, in order,
	held:      [dynamic]^Stored, // and the rows, each where its key is
	at:        map[^Stored][40]byte, // where each of them is among them
	observers: [dynamic]^Window_Observer,
	state:     ^State,
	changed:   bool,
	denied:    bool,
	linger:    ^Timer,
}

// One observer of a window: what it was opened with gives this, and it is what moves the window and stops it.
Window_Observer :: struct {
	client:   ^Client,
	window:   ^Window,
	observer: proc(data: rawptr, state: ^State),
	data:     rawptr,
	stopped:  bool,
}

Query :: struct {
	scope: u32,
	list:  string,
	table: Table,
	size:  int, // rows to a page: 50 if 0; -1 for all of them, as one page
	from_start: bool, // where to begin: the end, unless this
	bare:  bool, // observers are only told that it changed, with a nil state
}

// Observes a list: the observer hears the current state at once, and every change after, at most once a turn. What it
// is given is valid until it is next told, or stopped. Returns what moves it, and stops it.
window :: proc(c: ^Client, q: Query, observer: proc(data: rawptr, state: ^State), data: rawptr = nil) -> ^Window_Observer {
	size := q.size
	if size == 0 {
		size = 50
	} else if size < 0 {
		size = 0
	}
	key := fmt.tprintf("%d/%v/%d/%p/%s/%v", q.scope, q.from_start, size, raw_data(q.table), q.list, q.bare)
	w: ^Window
	for x in c.windows {
		if x.key == key {
			w = x
		}
	}
	if w == nil {
		w = new(Window)
		w.key = strings.clone(key)
		w.scope, w.list, w.table, w.size = q.scope, strings.clone(q.list), q.table, size
		w.back, w.bare = !q.from_start, q.bare
		append(&c.windows, w)
		if c.ready {
			window_open(c, w)
		}
	}
	if w.linger != nil {
		cancel(c, w.linger)
		w.linger = nil
	}
	o := new(Window_Observer)
	o^ = {client = c, window = w, observer = observer, data = data}
	append(&w.observers, o)
	c.handing += 1
	observer(data, nil if w.bare else state_of(c, w))
	c.handing -= 1
	return o
}

// The rows now on screen, by position from 1. Loads what is near, lets go of what is far.
window_visible :: proc(o: ^Window_Observer, first, last: int) {
	if !o.stopped {
		visible(o.client, o.window, first, last)
	}
}

window_load_before :: proc(o: ^Window_Observer) {
	if !o.stopped {
		load_before(o.client, o.window)
	}
}

window_load_after :: proc(o: ^Window_Observer) {
	if !o.stopped {
		load_after(o.client, o.window)
	}
}

// Stops observing. Whoever comes back to the same window soon finds it still warm.
window_stop :: proc(o: ^Window_Observer) {
	if o.stopped {
		return
	}
	o.stopped = true
	c, w := o.client, o.window
	for x, i in w.observers {
		if x == o {
			ordered_remove(&w.observers, i)
			break
		}
	}
	free(o)
	if len(w.observers) == 0 {
		after(c, LINGER, proc(c: ^Client, data: rawptr) {
			forget(c, (^Window)(data))
		}, w, owner = &w.linger)
		if w.linger == nil {
			forget(c, w) // a client closed keeps nothing for later
		}
	}
}

@(private)
tag :: proc(c: ^Client, scope: u32, list: string) -> (out: [16]byte) {
	s := c.scopes[scope]
	t, ok := &c.tags[scope]
	if !ok || t.key != s.key {
		if ok {
			for name in t.lists {
				delete(name)
			}
			delete(t.lists)
		}
		c.tags[scope] = Tags{key = s.key}
		t = &c.tags[scope]
	}
	if v, had := t.lists[list]; had {
		return v
	}
	key := s.key
	h := zsp.sha256(key[:], transmute([]byte)list)
	zsp.put_u32(out[:], scope)
	copy(out[4:], h[:12])
	t.lists[strings.clone(list)] = out
	return
}

// The least key above every key beginning with the prefix.
@(private)
key_after :: proc(prefix: []byte) -> (k: [40]byte) {
	n := len(prefix)
	for n > 0 && prefix[n - 1] == 255 {
		n -= 1
	}
	if n == 0 {
		return KEY_MAX
	}
	copy(k[:], prefix[:n])
	k[n - 1] += 1
	return
}

@(private)
window_open :: proc(c: ^Client, w: ^Window) {
	if !(w.scope in c.scopes) {
		w.denied = true
		touch(c, w)
		return
	}
	w.denied = false
	t := tag(c, w.scope, w.list)
	lo: [40]byte
	copy(lo[:16], t[:])
	p := page_make(c, w, lo, key_after(t[:]))
	append(&w.pages, p)
	watch(c, p, w.size, w.back, limit_set = true)
}

@(private)
page_make :: proc(c: ^Client, w: ^Window, lo, hi: [40]byte) -> ^Page {
	c.next_page += 1
	p := new(Page)
	p^ = {id = c.next_page, window = w, lo = lo, hi = hi, open = true}
	c.pages[p.id] = p
	return p
}

@(private)
page_free :: proc(p: ^Page) {
	said_free(p.stale)
	said_free(p.acked)
	free(p)
}

@(private)
watch :: proc(c: ^Client, p: ^Page, limit := 0, back := false, adopt := false, limit_set := false) {
	if limit_set {
		p.limit, p.back = limit, back
	}
	w := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&w, p.id)
	append(&w, W_DATA | W_LIVE | W_COUNTS | (W_BACK if p.back else 0) | (W_ADOPT if adopt else 0))
	put_key(&w, p.lo)
	put_key(&w, p.hi)
	zsp.write_varint(&w, u64(p.limit))
	if !adopt {
		mark(c, p)
	}
	frame(c, WATCH, w[:])
}

@(private)
put_key :: proc(w: ^[dynamic]byte, k: [40]byte) {
	if k == KEY_MAX {
		append(w, 0xff)
		return
	}
	n := 40
	for n > 0 && k[n - 1] == 0 {
		n -= 1
	}
	k := k
	append(w, byte(n))
	append(w, ..k[:n])
}

@(private)
read_key :: proc(r: ^zsp.Reader) -> (k: [40]byte) {
	n := zsp.read_u8(r)
	if n == 0xff {
		return KEY_MAX
	}
	if n > 40 {
		r.bad = true
		return
	}
	copy(k[:], zsp.read_take(r, int(n)))
	return
}

// What is not mentioned before the next sync is gone.
@(private)
mark :: proc(c: ^Client, p: ^Page) {
	said_free(p.stale)
	said_free(p.acked)
	p.acked = nil
	p.stale = new(Said)
	for &key, i in p.window.keys {
		if string(key[:]) >= string(p.lo[:]) && string(key[:]) < string(p.hi[:]) {
			p.stale[p.window.held[i].id] = {}
		}
	}
}

@(private)
drop_page :: proc(c: ^Client, p: ^Page) {
	delete_key(&c.pages, p.id)
	w := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&w, p.id)
	frame(c, UNWATCH, w[:])
	page_free(p)
}

@(private)
on_synced :: proc(c: ^Client, r: ^zsp.Reader) {
	p, ok := c.pages[zsp.read_varint(r)]
	if !ok {
		return
	}
	w := p.window
	flags := zsp.read_u8(r)
	if flags & 4 != 0 {
		w.denied = true
		touch(c, w)
		return
	}
	if flags & 2 != 0 {
		mark(c, p)
		return
	}
	was_lo, was_hi := p.lo, p.hi
	p.lo, p.hi = read_key(r), read_key(r)
	p.limit = 0 // from here on it is a range, however many are in it
	p.before, p.after = int(zsp.read_varint(r)), int(zsp.read_varint(r))
	p.settled = flags & 1 != 0
	p.open = false
	stale, acked := p.stale, p.acked
	p.stale, p.acked = nil, nil
	if stale != nil {
		for id, list in stale {
			row, held := c.rows[id]
			if !held {
				continue
			}
			if len(list) > 0 {
				prune(c, row, stale, acked)
			} else if !(id in c.unacked) {
				unplace(c, row, p.lo, p.hi, acked)
			}
		}
	}
	said_free(stale)
	said_free(acked)
	// A page at an end of the window may come to end short of where it was first said to: what the window showed
	// beyond it is had again by the page that follows, rather than let go of unseen.
	cut :: proc(w: ^Window, lo, hi: [40]byte) -> bool {
		lo, hi := lo, hi
		if string(lo[:]) >= string(hi[:]) {
			return false
		}
		for &key in w.keys {
			if string(key[:]) >= string(lo[:]) && string(key[:]) < string(hi[:]) {
				return true
			}
		}
		return false
	}
	if c.pages[p.id] != p {
		return // let go of meanwhile, as what was pruned let go of its window
	}
	later_after := p == w.pages[len(w.pages) - 1] && cut(w, p.hi, was_hi)
	later_before := p == w.pages[0] && cut(w, was_lo, p.lo)
	trim(c, w)
	if later_after {
		load_after(c, w)
	}
	if later_before {
		load_before(c, w)
	}
}

@(private)
load_before :: proc(c: ^Client, w: ^Window) {
	if len(w.pages) == 0 {
		return
	}
	first := w.pages[0]
	if first.open || !first.settled || first.before == 0 || !c.ready {
		return
	}
	lo: [40]byte
	copy(lo[:16], first.lo[:16])
	p := page_make(c, w, lo, first.lo)
	inject_at(&w.pages, 0, p)
	watch(c, p, w.size, true, limit_set = true)
	touch(c, w)
}

@(private)
load_after :: proc(c: ^Client, w: ^Window) {
	if len(w.pages) == 0 {
		return
	}
	last := w.pages[len(w.pages) - 1]
	if last.open || !last.settled || last.after == 0 || !c.ready {
		return
	}
	p := page_make(c, w, last.hi, key_after(last.lo[:16]))
	append(&w.pages, p)
	watch(c, p, w.size, false, limit_set = true)
	touch(c, w)
}

@(private)
visible :: proc(c: ^Client, w: ^Window, first, last: int) {
	// A window of all of a list is one page, however long it grows, and has nothing beyond it to load.
	if len(w.pages) == 0 || !c.ready || w.size == 0 {
		return
	}
	first, last := first, last
	near := w.size / 2
	if first <= near {
		load_before(c, w)
	}
	if last > len(w.keys) - near {
		load_after(c, w)
	}
	// A page that has grown far past its size is two pages.
	for p, i in w.pages {
		lo, hi := span(w, p)
		if !p.open && hi - lo > w.size * 2 {
			middle := w.keys[(lo + hi) / 2 - 1] // positions count from 1, as Luau's
			upper := page_make(c, w, middle, p.hi)
			upper.open, upper.settled, upper.after = false, p.settled, p.after
			p.hi = middle
			inject_at(&w.pages, i + 1, upper)
			watch(c, upper, 0, false, adopt = true, limit_set = true)
			watch(c, p, 0, false, adopt = true, limit_set = true)
			break
		}
	}
	// And pages far from anything visible are let go, outermost first.
	for len(w.pages) > 1 {
		_, hi := span(w, w.pages[0])
		if w.pages[0].open || hi + w.size * 2 >= first {
			break
		}
		gone := w.pages[0]
		ordered_remove(&w.pages, 0)
		w.pages[0].before = max(w.pages[0].before, gone.before + hi - 1)
		drop_page(c, gone)
		trim(c, w)
		first -= hi - 1
		last -= hi - 1
	}
	for len(w.pages) > 1 {
		p := w.pages[len(w.pages) - 1]
		lo, _ := span(w, p)
		if p.open || lo - w.size * 2 <= last {
			break
		}
		count := len(w.keys) - lo + 1
		pop(&w.pages)
		edge := w.pages[len(w.pages) - 1]
		edge.after = max(edge.after, p.after + count)
		drop_page(c, p)
		trim(c, w)
	}
}

// Positions [lo, hi) of a page's entries, from 1.
@(private)
span :: proc(w: ^Window, p: ^Page) -> (int, int) {
	return find(w, p.lo) + 1, find(w, p.hi) + 1
}

// Position, from 0, of the first entry at or past a key.
@(private)
find :: proc(w: ^Window, key: [40]byte) -> int {
	key := key
	lo, hi := 0, len(w.keys)
	for lo < hi {
		mid := (lo + hi) / 2
		if string(w.keys[mid][:]) < string(key[:]) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

@(private)
trim :: proc(c: ^Client, w: ^Window) {
	if len(w.pages) == 0 {
		return
	}
	lo, hi := w.pages[0].lo, w.pages[len(w.pages) - 1].hi
	n := 0
	let_go := make([dynamic]^Stored, context.temp_allocator)
	for &key, i in w.keys {
		row := w.held[i]
		if string(key[:]) >= string(lo[:]) && string(key[:]) < string(hi[:]) {
			w.keys[n], w.held[n] = key, row
			n += 1
		} else {
			delete_key(&w.at, row)
			append(&let_go, row)
		}
	}
	resize(&w.keys, n)
	resize(&w.held, n)
	for row in let_go {
		release(c, row)
	}
	touch(c, w)
}

@(private)
forget :: proc(c: ^Client, w: ^Window) {
	for x, i in c.windows {
		if x == w {
			ordered_remove(&c.windows, i)
			break
		}
	}
	for p in w.pages {
		drop_page(c, p)
	}
	clear(&w.pages)
	held := w.held
	w.held = {}
	for row in held {
		release(c, row)
	}
	delete(held)
	window_free(c, w)
}

@(private)
window_free :: proc(c: ^Client, w: ^Window) {
	for o in w.observers {
		free(o)
	}
	delete(w.observers)
	if w.state != nil {
		append(&c.retired_states, w.state)
	}
	if w.linger != nil {
		cancel(c, w.linger)
	}
	delete(w.pages)
	delete(w.keys)
	delete(w.held)
	delete(w.at)
	delete(w.key)
	delete(w.list)
	free(w)
}

@(private)
release :: proc(c: ^Client, row: ^Stored) {
	row.pages -= 1
	if row.pages == 0 && row.asking == nil && !row.dead {
		keep_row(c, row)
	}
	if row.pages == 0 && row.editors == 0 && !(row.id in c.unacked) {
		row_drop(c, row)
	}
}

// That a window is to be told again. What it was told stands, for whoever was told it, until it is told anew: let go of
// once everything changed is told (see flush).
@(private)
touch :: proc(c: ^Client, w: ^Window) {
	w.changed = true
	if w.state != nil {
		append(&c.retired_states, w.state)
		w.state = nil
	}
	later(c)
}

@(private)
state_of :: proc(c: ^Client, w: ^Window) -> ^State {
	if w.state != nil {
		return w.state
	}
	// One allocation: the state, and its rows after it.
	raw := make([]byte, size_of(State) + len(w.keys) * size_of(^Row))
	s := (^State)(raw_data(raw))
	rows := ([^]^Row)(rawptr(uintptr(raw_data(raw)) + size_of(State)))[:len(w.keys)]
	for &key, i in w.keys {
		rows[i] = view(c, w.held[i], w.table, zsp.get_u64(key[16:]))
	}
	status := Status.Ready
	for p in w.pages {
		if p.open {
			status = .Loading
			break
		} else if !p.settled {
			status = .Stale
		}
	}
	if len(w.pages) == 0 {
		status = .Loading
	}
	if w.denied {
		status = .Denied
	}
	s^ = {rows = rows, status = status}
	if len(w.pages) > 0 {
		s.before, s.after = w.pages[0].before, w.pages[len(w.pages) - 1].after
	}
	w.state = s
	return s
}

@(private)
publish :: proc(c: ^Client, w: ^Window) {
	w.changed = false
	state := nil if w.bare else state_of(c, w)
	// Only to those observing still, and only while it is so: once it changes, the rest are told of it as it is then.
	observers := make([dynamic]^Window_Observer, context.temp_allocator)
	append(&observers, ..w.observers[:])
	for o in observers {
		if w.changed {
			return
		}
		still := false
		for x in w.observers {
			still ||= x == o
		}
		if still {
			o.observer(o.data, state)
		}
	}
}

// The rows as a window holds them, in order: for what is built on the client.
window_rows :: proc(o: ^Window_Observer) -> []Id {
	out := make([]Id, len(o.window.held), context.temp_allocator)
	for row, i in o.window.held {
		out[i] = row.id
	}
	return out
}
