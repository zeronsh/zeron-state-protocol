package zsp

Event :: struct {
	row:    Id,
	slot:   Slot,
	kind:   Kind,
	stamp:  Stamp,
	origin: u32,
}

Change :: struct {
	using event: Event,
	before:      []Key,
	after:       []Key,
}

Ring :: struct {
	items: []Slotted,
	first: u64,
	next:  u64,
	spill: map[u64][]Key,
	gone:  [dynamic]Gone,
	known: u64,
	open:  bool,
	local: bool,
	opened: u64,
	again: u64,
	base:  int,
	most:  int,
	dropped:      proc(data: rawptr, c: ^Change, at: u64),
	low:          proc(data: rawptr) -> u64,
	dropped_data: rawptr,
}

@(private)
Gone :: struct {
	from:   u64,
	origin: u32,
}

INLINE_KEYS :: 2

@(private)
Slotted :: struct {
	using event: Event,
	keys:        [INLINE_KEYS]Key,
	size:        u32,
	old, new:    u8,
	end:         bool,
	again:       bool,
	local:       bool,
}

RING_GROWS :: 32

ring_init :: proc(r: ^Ring, size: int) {
	r.items = make([]Slotted, size)
	r.base, r.most = size, size * RING_GROWS
}

ring_destroy :: proc(r: ^Ring) {
	ring_clear(r)
	delete(r.items)
	delete(r.spill)
	delete(r.gone)
}

ring_clear :: proc(r: ^Ring) {
	for _, k in r.spill {
		delete(k)
	}
	clear(&r.spill)
	r.first = r.next
	r.open = false
	clear(&r.gone)
	r.known = r.first
}

ring_begin :: proc(r: ^Ring) {
	r.open = true
	r.opened = r.next
}

ring_end :: proc(r: ^Ring) {
	if r.open && r.next > r.opened {
		r.items[(r.next - 1) % u64(len(r.items))].end = true
	}
	r.open = false
}

@(private)
ring_resize :: proc(r: ^Ring, size: int) {
	for r.next - r.first > u64(size) {
		ring_drop(r)
	}
	items := make([]Slotted, size)
	for i in r.first ..< r.next {
		items[i % u64(len(items))] = r.items[i % u64(len(r.items))]
	}
	delete(r.items)
	r.items = items
}

@(private)
ring_drop :: proc(r: ^Ring) {
	if r.dropped != nil {
		c := ring_at(r, r.first)
		r.dropped(r.dropped_data, &c, r.first)
	}
	if k, ok := r.spill[r.first]; ok {
		delete(k)
		delete_key(&r.spill, r.first)
	}
	origin := r.items[r.first % u64(len(r.items))].origin
	if len(r.gone) == 0 || r.gone[len(r.gone) - 1].origin != origin {
		if len(r.gone) == 1024 {
			remove_range(&r.gone, 0, 512)
			r.known = r.gone[0].from
		}
		append(&r.gone, Gone{r.first, origin})
	}
	r.first += 1
}

ring_push :: proc(r: ^Ring, e: Event, before, after: ^Places, size: u32, again := false) {
	if n := len(r.items); r.next - r.first == u64(n) {
		low := r.low(r.dropped_data) if r.low != nil else r.next
		if low <= r.first && (n < r.most || r.open && r.first >= r.opened) {
			ring_resize(r, 2 * n)
		} else if n > r.base && low > r.first && r.next - low <= u64(n / 4) {
			ring_resize(r, n / 2)
		}
	}
	if r.next - r.first == u64(len(r.items)) {
		ring_drop(r)
	}
	it := &r.items[r.next % u64(len(r.items))]
	it.event = e
	it.size = size
	it.end = !r.open
	it.again = again
	it.local = r.local
	if again {
		r.again = r.next + 1
	}
	it.old, it.new = u8(before.count), u8(after.count)
	same := before.count == after.count && before.keys == after.keys
	if same {
		it.old = 0xff
	}
	n := after.count + (0 if same else before.count)
	into := it.keys[:]
	if n > INLINE_KEYS {
		into = make([]Key, n)
		r.spill[r.next] = into
	}
	copy(into, after.keys[:after.count])
	if !same {
		copy(into[after.count:], before.keys[:before.count])
	}
	r.next += 1
}

@(require_results)
ring_lost :: proc(r: ^Ring, from: u64, origin: u32) -> bool {
	if from >= r.first {
		return false
	}
	if from < r.known || len(r.gone) == 0 {
		return true
	}
	for g, i in r.gone {
		end := r.gone[i + 1].from if i + 1 < len(r.gone) else r.first
		if end > from && g.origin != origin {
			return true
		}
	}
	return false
}

@(require_results)
ring_at :: proc(r: ^Ring, i: u64) -> (c: Change) {
	it := &r.items[i % u64(len(r.items))]
	c.event = it.event
	keys := r.spill[i] or_else it.keys[:]
	c.after = keys[:it.new]
	c.before = c.after if it.old == 0xff else keys[it.new:][:it.old]
	return
}
