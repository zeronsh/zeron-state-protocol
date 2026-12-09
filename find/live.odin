package find

import "base:runtime"
import "core:slice"
import "core:time"
import "../zsp"

ASK :: 32
UNASK :: 33
ANSWER :: 34
FETCH :: 35

Answer_Flags :: bit_field u8 {
	settled: bool | 1,
	denied:  bool | 1,
	faulty:  bool | 1,
	waiting: bool | 1,
	ended:   bool | 1,
	last:    bool | 1,
	_:       u8   | 2,
}

Finder :: struct {
	x:       Index,
	n:       ^zsp.Node,
	live:    [dynamic]^Live,
	by_value: map[Anchor][dynamic]^Live,
	others:  [dynamic]^Live,
	anchors: [dynamic]^Held,
	backs:   [dynamic]^Held,
	before:  map[u32][dynamic]Anchor,
	changed: [dynamic]Changed,
	batch:   u64,
	settled: bool,
	again:   [dynamic]^zsp.Session,
	calls:   [dynamic]Called,
	pace:    bool,
	wake:    Maybe(time.Tick),
	failed:  time.Tick,
	asked:   int,
	worked:  int,
	spare:   int,
}

@(private)
Called :: struct {
	call:   u64,
	device: zsp.Key32,
	body:   []byte,
}

@(private)
Far :: struct {
	call:   u64,
	before: u64,
	device: zsp.Key32,
	source: []byte,
	tried:  [dynamic]zsp.Key32,
	over:   Maybe(u8),
	next:   []byte,
	spent:  int,
	answer: []byte,
	due:    bool,
	have:   bool,
	keys:   [dynamic]zsp.Key,
	near:   [dynamic]zsp.List,
	sure:   bool,
	unfetchable: bool,
}

@(private)
Anchor :: struct {
	held: ^Held,
	key:  Key,
}

@(private)
Changed :: struct {
	s:     ^Scope,
	row:   u32,
	id:    zsp.Id,
	slots: Slots,
	gone:  bool,
}

Live :: struct {
	f:       ^Finder,
	id:      u64,
	session: ^zsp.Session,
	call:    u64,
	device:  zsp.Key32,
	far:     Far,
	arena:   Arena,
	q:       Query,
	anchor:  Maybe(Anchor),
	once:    bool,
	done:    bool,
	ready:   bool,
	joined:  bool,
	rows:    Set,
	shown:   [dynamic]zsp.Id,
	lives:   [dynamic][2]zsp.Key,
	moved:   bool,
	due:     time.Tick,
	over:    bool,
	first:   int,
	said:    []byte,
	stale:   bool,
	renew:   bool,
	waited:  int,
	judged:     u64,
	job:        ^Job,
	restarts:   int,
	match_keys: map[^Pred]Match_Keys,
}

@(private)
Job :: struct {
	eval:       Eval,
	rows:       Set,
	match_keys: map[^Pred]Match_Keys,
	done:       bool,
	changed:    Set,
	asked:      int,
	eval_work:  int,
	drain_work: int,
}

EVAL_STEP :: #config(ZSP_FIND_EVAL, 2048)

CHANGED_STEP :: EVAL_STEP

@(private)
MAX_RESTARTS :: 2

@(private)
live_reask :: proc(l: ^Live, s: ^Scope, row: u32) -> (holds, ok: bool) {
	f := l.f
	if f.spare <= 0 {
		return
	}
	used: int
	holds, ok, used = pred_holds_within(s, &l.q.where_, row, f.spare)
	f.spare -= used
	f.worked += used
	return
}

@(private)
live_evaluate :: proc(l: ^Live, work: ^int) -> bool {
	s := index_scope(&l.f.x, l.q.scope)
	if l.job == nil {
		if !pred_hard(&l.q.where_) {
			match_keys_destroy(&l.match_keys)
			set_destroy(&l.rows)
			l.rows = pred_rows(s, &l.q.where_)
			l.restarts = 0
			return true
		}
		if work^ <= 0 {
			return false
		}
		if l.restarts >= MAX_RESTARTS {
			e: Eval
			eval_begin(&e, s, &l.q.where_)
			defer eval_destroy(&e)
			limit :: max(int) / 2
			unbounded, asked := limit, 0
			eval_step(&e, &unbounded, &asked)
			l.f.worked += limit - unbounded
			l.f.asked += asked
			work^ = 0
			set_destroy(&l.rows)
			l.rows = e.done[&l.q.where_]
			delete_key(&e.done, &l.q.where_)
			match_keys_destroy(&l.match_keys)
			l.match_keys, e.match_keys = e.match_keys, nil
			l.restarts = 0
			return true
		}
		l.job = new(Job)
		eval_begin(&l.job.eval, s, &l.q.where_)
	}
	j := l.job
	if !j.done {
		before, asked := work^, j.asked
		done := eval_step(&j.eval, work, &j.asked)
		used := before - work^
		j.eval_work += used
		l.f.worked += used
		l.f.asked += j.asked - asked
		if !done {
			return false
		}
		j.rows = j.eval.done[&l.q.where_]
		delete_key(&j.eval.done, &l.q.where_)
		j.match_keys, j.eval.match_keys = j.eval.match_keys, nil
		eval_destroy(&j.eval)
		j.done = true
	}
	for j.changed.count > 0 {
		if work^ <= 0 {
			return false
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		it := set_iterator(&j.changed)
		row, _ := set_next(&it)
		if !set_has(&s.all, row) {
			set_remove(&j.rows, row)
			set_remove(&j.changed, row)
			work^ -= 1
			l.f.worked += 1
			j.drain_work += 1
			continue
		}
		work_before := work^
		holds, ok, used := pred_holds_within(s, &l.q.where_, row, work^)
		work^ -= used
		l.f.worked += used
		j.drain_work += used
		if !ok {
			if work_before == EVAL_STEP || j.drain_work > max(j.eval_work, EVAL_STEP) {
				job_drop(l)
				l.restarts += 1
			}
			return false
		}
		if holds {
			set_add(&j.rows, row)
		} else {
			set_remove(&j.rows, row)
		}
		set_remove(&j.changed, row)
		if j.changed.count > 0 && j.drain_work > max(j.eval_work, EVAL_STEP) {
			job_drop(l)
			l.restarts += 1
			return false
		}
	}
	set_destroy(&l.rows)
	l.rows = j.rows
	j.rows = {}
	match_keys_destroy(&l.match_keys)
	l.match_keys, j.match_keys = j.match_keys, nil
	l.restarts = 0
	job_drop(l)
	return true
}

@(private)
job_drop :: proc(l: ^Live) {
	if j := l.job; j != nil {
		eval_destroy(&j.eval)
		match_keys_destroy(&j.match_keys)
		set_destroy(&j.rows)
		set_destroy(&j.changed)
		free(j)
		l.job = nil
	}
}

finder_open :: proc(f: ^Finder, n: ^zsp.Node, disk: Disk, key: zsp.Key32) {
	f.n = n
	index_open(&f.x, n, disk, key)
	append(&f.x.watchers, Watcher{f, finder_before, finder_after, finder_done})
}

finder_close :: proc(f: ^Finder) {
	for len(f.live) > 0 {
		live_free(f.live[0])
	}
	delete(f.live)
	for _, l in f.by_value {
		delete(l)
	}
	delete(f.by_value)
	delete(f.others)
	delete(f.anchors)
	delete(f.backs)
	for _, a in f.before {
		delete(a)
	}
	delete(f.before)
	delete(f.changed)
	delete(f.again)
	for c in f.calls {
		delete(c.body)
	}
	delete(f.calls)
	index_close(&f.x)
	f^ = {}
}

@(private)
finder_many :: proc(f: ^Finder, s: ^zsp.Session, device: zsp.Key32) -> (many: int) {
	for l in f.live {
		many += 1 if l.session == s && l.device == device else 0
	}
	return
}

finder_asked :: proc(f: ^Finder, s: ^zsp.Session, type: u8, payload: []byte) -> bool {
	r := zsp.Reader{buf = payload}
	id := zsp.read_varint(&r)
	if r.bad {
		return false
	}
	switch type {
	case ASK, FETCH:
		old := live_find(f, s, id)
		if finder_many(f, s, {}) >= 1024 && old == nil {
			return false
		}
		l := new(Live)
		l.f, l.id, l.session, l.once = f, id, s, type == FETCH
		if live_start(l, r.buf[r.pos:]) && old != nil {
			l.shown, old.shown = old.shown, nil
			l.lives, old.lives = old.lives, nil
			if l.far.source != nil {
				l.far.keys, old.far.keys = old.far.keys, nil
				l.far.before, old.far.call = old.far.call, 0
			}
			l.moved = true
		}
		if old != nil {
			live_free(old)
		}
	case UNASK:
		if l := live_find(f, s, id); l != nil {
			live_free(l)
		}
		w := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&w, id)
		append(&w, flag_byte({ended = true}))
		zsp.session_post(s, ANSWER, w[:])
	}
	return true
}

@(private)
live_start :: proc(l: ^Live, source: []byte) -> bool {
	f := l.f
	append(&f.live, l)
	ok: bool
	l.q, ok = query_parse(source, arena_allocator(&l.arena))
	if !ok {
		answer_flag(l, {faulty = true})
		live_free(l)
		return false
	}
	if !live_allowed(l) {
		answer_flag(l, {denied = true})
		live_free(l)
		return false
	}
	if l.session != nil && !f.settled {
		l.far.source = slice.clone(source)
	}
	if len(f.x.scopes) == 0 {
		index_follow(&f.x)
	}
	query_prepare(&f.x, &l.q)
	query_uses(&l.q, 1)
	live_place(l)
	l.renew = true
	if f.x.tailing && query_ready(&f.x, &l.q) {
		for other in f.live {
			if other != l && other.ready && !other.renew && !other.far.have && string(other.q.which) == string(l.q.which) {
				l.rows = set_clone(&other.rows)
				if len(other.match_keys) > 0 {
					runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
					ours := make([dynamic]^Pred, context.temp_allocator)
					theirs := make([dynamic]^Pred, context.temp_allocator)
					pred_matches(&l.q.where_, &ours)
					pred_matches(&other.q.where_, &theirs)
					if len(ours) == len(theirs) {
						for p, i in theirs {
							if mk, had := other.match_keys[p]; had {
								ks := make([dynamic]Key, len(mk.keys))
								copy(ks[:], mk.keys[:])
								l.match_keys[ours[i]] = {ver = mk.ver, keys = ks}
							}
						}
					}
				}
				l.ready, l.renew, l.stale, l.moved = true, false, true, true
				break
			}
		}
	}
	return true
}

finder_called :: proc(f: ^Finder, call: u64, device: zsp.Key32, body: []byte) {
	append(&f.calls, Called{call, device, slice.clone(body)})
}

finder_flow :: proc(f: ^Finder, call: u64, kind: zsp.Flow, payload: []byte) {
	for l in f.live {
		if l.call == call {
			#partial switch kind {
			case .End, .Fault, .Cancel:
				l.call = 0
			case .Credit:
				l.stale = true
			}
			return
		}
		if l.far.call != call {
			continue
		}
		#partial switch kind {
		case .Data:
			delete(l.far.next)
			l.far.next = slice.clone(payload)
			l.far.spent += len(payload)
		case .End, .Cancel:
			l.far.over = 0
		case .Fault:
			l.far.over = payload[0] if len(payload) > 0 else 0
		}
		return
	}
	for c, i in f.calls {
		if c.call == call && (kind == .End || kind == .Fault || kind == .Cancel) {
			delete(c.body)
			ordered_remove(&f.calls, i)
			return
		}
	}
}

@(private)
live_find :: proc(f: ^Finder, s: ^zsp.Session, id: u64) -> ^Live {
	for l in f.live {
		if l.session == s && l.id == id {
			return l
		}
	}
	return nil
}

finder_ended :: proc(f: ^Finder, s: ^zsp.Session) {
	#reverse for l in f.live {
		if l.session == s {
			live_free(l)
		}
	}
	#reverse for other, i in f.again {
		if other == s {
			unordered_remove(&f.again, i)
		}
	}
}

finder_again :: proc(f: ^Finder, s: ^zsp.Session) {
	if !slice.contains(f.again[:], s) {
		append(&f.again, s)
	}
}

finder_shows :: proc(f: ^Finder, s: ^zsp.Session, row: zsp.Id) -> bool {
	for l in f.live {
		if l.session == s && slice.contains(l.shown[:], row) {
			return true
		}
	}
	return false
}

@(private)
live_allowed :: proc(l: ^Live) -> bool {
	may :: proc(l: ^Live, scope: zsp.Scope) -> bool {
		n := l.f.n
		rights := zsp.session_rights(l.session, scope) if l.session != nil else zsp.device_rights(n, l.device, scope)
		return .Read in rights && zsp.keyring_scope(n.keys, scope) != nil
	}
	parts :: proc(l: ^Live, p: ^Pred) -> bool {
		if p.op == .Ref || p.op == .Back {
			may(l, p.scope) or_return
		}
		for &k in p.kids {
			parts(l, &k) or_return
		}
		return true
	}
	return may(l, l.q.scope) && parts(l, &l.q.where_)
}

@(private)
live_place :: proc(l: ^Live) {
	f := l.f
	best: Maybe(Anchor)
	look :: proc(p: ^Pred, best: ^Maybe(Anchor)) {
		#partial switch p.op {
		case .And:
			for &k in p.kids {
				look(&k, best)
			}
		case .Range:
			b := &p.range
			if best^ == nil && p.held != nil && b.has_lo && b.has_hi && b.lo_in && b.hi_in && b.lo.key == b.hi.key {
				best^ = Anchor{p.held, b.lo.key}
			}
		case .In:
			if best^ == nil && p.held != nil && len(p.set) == 1 {
				best^ = Anchor{p.held, p.set[0].key}
			}
		}
	}
	look(&l.q.where_, &best)
	joins :: proc(p: ^Pred) -> bool {
		if p.op == .Ref || p.op == .Back {
			return true
		}
		for &k in p.kids {
			if joins(&k) {
				return true
			}
		}
		return false
	}
	l.joined = joins(&l.q.where_)
	l.anchor = best
	if a, ok := best.?; ok && !l.joined {
		if a not_in f.by_value {
			f.by_value[a] = {}
		}
		append(&f.by_value[a], l)
		if !slice.contains(f.anchors[:], a.held) {
			append(&f.anchors, a.held)
		}
	} else {
		l.anchor = nil
		append(&f.others, l)
		finder_backs(f)
	}
}

@(private)
live_free :: proc(l: ^Live) {
	f := l.f
	take :: proc(from: ^[dynamic]^Live, l: ^Live) {
		for other, i in from {
			if other == l {
				unordered_remove(from, i)
				return
			}
		}
	}
	take(&f.live, l)
	take(&f.others, l)
	if l.joined {
		finder_backs(f)
	}
	if a, ok := l.anchor.?; ok {
		if at := &f.by_value[a]; at != nil {
			take(at, l)
			if len(at) == 0 {
				delete(at^)
				delete_key(&f.by_value, a)
				used := false
				for other in f.by_value {
					used ||= other.held == a.held
				}
				if !used {
					for h, i in f.anchors {
						if h == a.held {
							unordered_remove(&f.anchors, i)
							break
						}
					}
				}
			}
		}
	}
	if l.call != 0 {
		zsp.node_flow(f.n, l.call, .Fault, {u8(zsp.Call_Fault.Unserved)})
	}
	query_uses(&l.q, -1)
	job_drop(l)
	match_keys_destroy(&l.match_keys)
	set_destroy(&l.rows)
	for at in l.lives {
		zsp.session_unwants(l.session, at[0], at[1])
	}
	delete(l.lives)
	far_drop(l)
	near_drop(l)
	delete(l.far.near)
	delete(l.far.source)
	delete(l.far.tried)
	delete(l.far.next)
	delete(l.far.answer)
	delete(l.far.keys)
	delete(l.shown)
	delete(l.said)
	arena_destroy(&l.arena)
	free(l)
}

@(private)
finder_before :: proc(data: rawptr, s: ^Scope, row: u32) {
	f := (^Finder)(data)
	for list, i in ([]^[dynamic]^Held{&f.anchors, &f.backs}) {
		for h in list {
			if h.scope != s || !h.built || (i == 1 && slice.contains(f.anchors[:], h)) {
				continue
			}
			for v in held_values(h, row) {
				if row not_in f.before {
					f.before[row] = {}
				}
				append(&f.before[row], Anchor{h, v.key})
			}
		}
	}
}

@(private)
finder_after :: proc(data: rawptr, s: ^Scope, row: u32, id: zsp.Id, slots: ^Slots, gone: bool) {
	f := (^Finder)(data)
	append(&f.changed, Changed{s, row, id, slots^, gone})
}

@(private)
finder_done :: proc(data: rawptr) {
	f := (^Finder)(data)
	if len(f.changed) > 0 {
		f.batch += 1
		for l in f.others {
			if l.joined {
				live_touched(l)
			}
			for &c in f.changed {
				live_changed(l, &c)
			}
		}
		for &c in f.changed {
			for h in f.anchors {
				if h.scope != c.s || !h.built || c.gone {
					continue
				}
				for v in held_values(h, c.row) {
					for l in f.by_value[Anchor{h, v.key}] {
						live_changed(l, &c)
					}
				}
			}
			for a in f.before[c.row] {
				for l in f.by_value[a] {
					live_changed(l, &c)
				}
			}
		}
	}
	clear(&f.changed)
	for _, a in f.before {
		delete(a)
	}
	clear(&f.before)
}

@(private)
live_changed :: proc(l: ^Live, c: ^Changed) {
	if c.s.id != l.q.scope {
		return
	}
	affects := c.gone || slots_overlap(c.slots, l.q.where_.slots)
	if l.job != nil {
		if affects {
			set_add(&l.job.changed, c.row)
		}
		return
	}
	if !l.ready || l.renew || l.far.have {
		return
	}
	if !affects {
		if set_has(&l.rows, c.row) && live_ordered(l, c) {
			l.stale = true
		}
		return
	}
	if l.judged != l.f.batch {
		if !query_ready(&l.f.x, &l.q) {
			l.renew = true
			return
		}
		l.judged = l.f.batch
	}
	was := set_has(&l.rows, c.row)
	now := false
	if !c.gone {
		ok: bool
		if now, ok = live_reask(l, c.s, c.row); !ok {
			l.renew = true
			return
		}
	}
	if now && !was {
		set_add(&l.rows, c.row)
	} else if was && !now {
		set_remove(&l.rows, c.row)
	}
	l.moved ||= now && c.slots[0] & 0xffff != 0
	l.stale ||= l.moved || now != was || (now && live_ordered(l, c))
}

@(private)
live_ordered :: proc(l: ^Live, c: ^Changed) -> bool {
	reads :: proc(col: ^Column, slots: ^Slots) -> bool {
		if col.kind == .Modified {
			return true
		}
		for slot in 0 ..= 255 {
			if slots[slot >> 6] >> (u64(slot) & 63) & 1 != 0 && column_reads(col, zsp.Slot(slot)) {
				return true
			}
		}
		return false
	}
	for &o in l.q.order {
		if o.by == .Relevance || (o.by == .Column && reads(&o.col, &c.slots)) {
			return true
		}
	}
	for &a in l.q.totals {
		if reads(&a.col, &c.slots) {
			return true
		}
	}
	return false
}

@(private)
live_touched :: proc(l: ^Live) {
	if l.job != nil {
		if !pred_touched(l.f, index_scope(&l.f.x, l.q.scope), &l.q.where_, &l.job.changed) {
			job_drop(l)
			l.restarts += 1
		}
		return
	}
	if !l.ready || l.renew || l.far.have {
		return
	}
	if l.judged != l.f.batch {
		if !query_ready(&l.f.x, &l.q) {
			l.renew = true
			return
		}
		l.judged = l.f.batch
	}
	s := index_scope(&l.f.x, l.q.scope)
	touched: Set
	defer set_destroy(&touched)
	if !pred_touched(l.f, s, &l.q.where_, &touched) {
		l.renew = true
		return
	}
	it := set_iterator(&touched)
	for row in set_next(&it) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		was := set_has(&l.rows, row)
		now, ok := live_reask(l, s, row)
		if !ok {
			l.renew = true
			return
		}
		now &&= set_has(&s.all, row)
		if now && !was {
			set_add(&l.rows, row)
		} else if was && !now {
			set_remove(&l.rows, row)
		}
		l.stale ||= now != was
	}
}

@(private)
pred_touched :: proc(f: ^Finder, s: ^Scope, p: ^Pred, out: ^Set) -> bool {
	if p.op != .Ref && p.op != .Back {
		for &k in p.kids {
			pred_touched(f, s, &k, out) or_return
		}
		return true
	}
	x := &f.x
	other := index_scope(x, p.scope)
	inner: Set
	defer set_destroy(&inner)
	pred_touched(f, other, &p.kids[0], &inner) or_return
	cost := 0
	refers :: proc(x: ^Index, p: ^Pred, id: zsp.Id, out: ^Set, cost: ^int) -> bool {
		key := Key{id[0], id[1]}
		cost^ += tree_between(x, p.held.by_key, key, key, through = true).count
		if cost^ > TOUCHED + p.held.scope.all.count / 64 {
			return false
		}
		tree_subs(x, p.held.by_key, key, key, out, through = true)
		return true
	}
	referred :: proc(s: ^Scope, key: Key, out: ^Set) {
		if row, ok := row_number(s, {key.hi, key.lo}); ok {
			set_add(out, row)
		}
	}
	want := p.kids[0].slots
	if p.op == .Back {
		want |= column_slots(&p.col)
	}
	for &c in f.changed {
		if c.s != other || (!c.gone && !slots_overlap(c.slots, want)) {
			continue
		}
		if p.op == .Ref {
			refers(x, p, c.id, out, &cost) or_return
			continue
		}
		for v in held_values(p.held, c.row) {
			referred(s, v.key, out)
		}
		for a in f.before[c.row] {
			if a.held == p.held {
				referred(s, a.key, out)
			}
		}
	}
	it := set_iterator(&inner)
	for row in set_next(&it) {
		if p.op == .Ref {
			id := row_id(other, row) or_continue
			refers(x, p, id, out, &cost) or_return
			continue
		}
		for v in held_values(p.held, row) {
			referred(s, v.key, out)
		}
	}
	return true
}

@(private)
TOUCHED :: #config(ZSP_FIND_TOUCHED, 64)

@(private)
finder_backs :: proc(f: ^Finder) {
	look :: proc(f: ^Finder, p: ^Pred) {
		if p.op == .Back && p.held != nil && !slice.contains(f.backs[:], p.held) {
			append(&f.backs, p.held)
		}
		for &k in p.kids {
			look(f, &k)
		}
	}
	clear(&f.backs)
	for l in f.others {
		if l.joined {
			look(f, &l.q.where_)
		}
	}
}

ANSWER_MOST :: zsp.CALL_WINDOW - 16

UNWRITTEN :: 5 * time.Second

PACE :: 9
PACE_OVER :: time.Millisecond
PACE_MOST :: 2 * time.Second

@(private)
finder_remake :: proc(f: ^Finder) {
	for _, list in f.by_value {
		delete(list)
	}
	clear(&f.by_value)
	clear(&f.others)
	clear(&f.anchors)
	clear(&f.backs)
	clear(&f.changed)
	for _, a in f.before {
		delete(a)
	}
	clear(&f.before)
	index_reset(&f.x)
	index_follow(&f.x)
	for l in f.live {
		job_drop(l)
		match_keys_destroy(&l.match_keys)
		l.ready, l.renew, l.waited, l.restarts = false, true, 0, 0
		query_prepare(&f.x, &l.q)
		query_uses(&l.q, 1)
		live_place(l)
	}
}

finder_run :: proc(f: ^Finder, budget := 500) -> bool {
	f.spare = CHANGED_STEP
	for c in f.calls {
		if !f.settled {
			zsp.node_flow(f.n, c.call, .Fault, {u8(zsp.Call_Fault.Unserved)})
		} else if finder_many(f, nil, c.device) >= 1024 {
			zsp.node_flow(f.n, c.call, .Fault, {u8(zsp.Call_Fault.Busy)})
		} else {
			l := new(Live)
			l.f, l.call, l.device = f, c.call, c.device
			live_start(l, c.body)
		}
		delete(c.body)
	}
	clear(&f.calls)
	for s in f.again {
		#reverse for l in f.live {
			if l.session != s {
				continue
			}
			if !live_allowed(l) {
				answer_flag(l, {denied = true})
				live_free(l)
				continue
			}
			clear(&l.shown)
			delete(l.said)
			l.said, l.stale, l.far.due = nil, true, l.far.due || l.far.have
			l.due = {}
		}
	}
	clear(&f.again)
	local := false
	#reverse for l in f.live {
		if l.session == nil && (l.call == 0 || !live_allowed(l)) {
			if l.call != 0 {
				zsp.node_flow(f.n, l.call, .Fault, {u8(zsp.Call_Fault.Denied)})
			}
			live_free(l)
			continue
		}
		if l.far.source != nil {
			far_run(l)
		}
		local ||= !l.far.have
	}
	f.wake = index_cool(&f.x, time.tick_now())
	if f.x.failed && local {
		if f.x.unwritten && time.tick_since(f.failed) < UNWRITTEN && f.failed != {} {
			f.wake = time.tick_add(f.failed, UNWRITTEN)
			return true
		}
		f.failed = time.tick_now()
		finder_remake(f)
	}
	level := !local || index_step(&f.x, budget)
	for l in f.live {
		l.renew ||= l.ready && !query_ready(&f.x, &l.q)
	}
	if f.x.failed {
		return false
	}
	for l in f.live {
		near_check(l)
	}
	now := time.tick_now()
	work, more, starved := EVAL_STEP, false, false
	worked := make([dynamic]^Live, context.temp_allocator)
	for l in f.live {
		if l.far.have || (l.once && l.far.call != 0) {
			continue
		}
		if l.session != nil && zsp.session_held(l.session) {
			continue
		}
		if l.once && len(l.far.near) > 0 && !l.far.sure {
			continue
		}
		if f.pace && (l.stale || l.renew) && time.tick_diff(now, l.due) > 0 {
			if w, some := f.wake.?; !some || time.tick_diff(l.due, w) > 0 {
				f.wake = l.due
			}
			continue
		}
		if f.x.failed {
			break
		}
		if !l.ready || l.renew {
			if !index_level(&f.x) || !query_ready(&f.x, &l.q) {
				job_drop(l)
				if !l.ready {
					answer_wait(l)
				}
				continue
			}
			before := work
			found := live_evaluate(l, &work)
			if work != before {
				append(&worked, l)
			}
			if !found {
				more = true
				starved ||= work == before
				continue
			}
			l.ready, l.renew, l.stale, l.moved = true, false, true, true
		}
		if l.stale && !f.x.checking {
			l.stale = false
			answer_send(l)
			then := time.tick_now()
			if took := time.tick_diff(now, then); took > PACE_OVER {
				l.due = time.tick_add(then, min(PACE * took, PACE_MOST))
			}
			now = then
		}
	}
	if starved {
		for l in worked {
			for x, i in f.live {
				if x == l {
					ordered_remove(&f.live, i)
					break
				}
			}
			append(&f.live, l)
		}
	}
	#reverse for l in f.live {
		if l.session != nil && zsp.session_held(l.session) && !l.session.closing {
			continue
		}
		if l.over {
			answer_flag(l, {faulty = true})
		}
		if l.over || l.done {
			live_free(l)
		}
	}
	return level && !more && !f.x.failed
}

@(private)
flag_byte :: proc(f: Answer_Flags) -> u8 {
	return u8(f)
}

@(private)
answer_flag :: proc(l: ^Live, flags: Answer_Flags) {
	w := make([dynamic]byte, context.temp_allocator)
	answer_begin(l, &w, flags)
	answer_post(l, w[:])
}

@(private)
answer_begin :: proc(l: ^Live, w: ^[dynamic]byte, flags: Answer_Flags) {
	if l.session != nil {
		zsp.write_varint(w, l.id)
	}
	append(w, flag_byte(flags))
}

@(private)
answer_post :: proc(l: ^Live, w: []byte) -> bool {
	if l.session != nil {
		zsp.session_post(l.session, ANSWER, w)
		return true
	}
	if len(w) > zsp.node_granted(l.f.n, l.call) {
		return false
	}
	zsp.node_flow(l.f.n, l.call, .Data, w)
	return true
}

@(private)
answer_wait :: proc(l: ^Live) {
	s := index_scope(&l.f.x, l.q.scope)
	done := 0
	if s != nil && s.built {
		parts, whole := 1, 1
		for h in s.columns {
			parts += 1
			if h.built {
				whole += 1
			} else if h.filling != nil && s.next > 0 {
				done += int(u64(h.filling.row) * 90 / u64(s.next))
			}
		}
		done = (done + whole * 100) / parts
	}
	if done == l.waited && l.waited != 0 {
		return
	}
	l.waited = done
	delete(l.said)
	l.said = nil
	w := make([dynamic]byte, context.temp_allocator)
	answer_begin(l, &w, {waiting = true})
	append(&w, u8(min(done, 99)))
	answer_post(l, w[:])
}

@(private)
answer_send :: proc(l: ^Live) {
	f := l.f
	s := index_scope(&f.x, l.q.scope)
	page := query_page(s, &l.q, &l.rows, &l.match_keys)
	totals := query_totals(s, &l.q, &l.rows)
	w := make([dynamic]byte, context.temp_allocator)
	answer_begin(l, &w, {settled = f.settled || (len(l.far.near) > 0 && l.far.sure), last = l.once})
	zsp.write_varint(&w, u64(l.rows.count))
	first := max(l.rows.count - l.q.offset - len(page), 0) if l.q.from_end else min(l.q.offset, l.rows.count)
	zsp.write_varint(&w, u64(first))
	zsp.write_varint(&w, u64(len(page)))
	for hit in page {
		if l.session == nil {
			zsp.write_key(&w, live_key(l, hit.id))
			continue
		}
		zsp.write_u64(&w, hit.id[0])
		zsp.write_u64(&w, hit.id[1])
	}
	zsp.write_varint(&w, u64(len(totals)))
	for t, i in totals {
		append(&w, 1 if t.some else 0)
		zsp.write_u64(&w, transmute(u64)t.number)
		zsp.write_varint(&w, u64(len(t.facets)))
		if len(w) > ANSWER_MOST {
			break
		}
		for facet in t.facets {
			zsp.write_varint(&w, u64(facet.count))
			zsp.write_bytes(&w, facet_bytes(s, &l.q.totals[i], facet))
			if len(w) > ANSWER_MOST {
				break
			}
		}
	}
	if f.x.failed {
		l.stale = true
		return
	}
	if len(w) > ANSWER_MOST {
		l.over = true
		return
	}
	ids := make([]zsp.Id, len(page), context.temp_allocator)
	for hit, i in page {
		ids[i] = hit.id
	}
	if l.session != nil && !l.once {
		live_wants(l, ids)
	}
	l.moved = false
	answer_say(l, ids, w[:])
}

@(private)
answer_say :: proc(l: ^Live, ids: []zsp.Id, w: []byte) {
	if string(l.said) == string(w) {
		return
	}
	if l.session != nil {
		for id in ids {
			if !slice.contains(l.shown[:], id) && !finder_shows(l.f, l.session, id) {
				zsp.session_show(l.session, id)
			}
		}
	}
	if !answer_post(l, w) {
		return
	}
	clear(&l.shown)
	append(&l.shown, ..ids)
	delete(l.said)
	l.said = slice.clone(w)
	l.done = l.once
}

@(private)
live_key :: proc(l: ^Live, id: zsp.Id) -> zsp.Key {
	places := zsp.row_places(&l.f.n.store, id)
	if places.count > 0 {
		return places.keys[0]
	}
	return {id[0] & 0xffff_ffff_0000_0000, 0, 0, id[0], id[1]}
}

@(private)
far_run :: proc(l: ^Live) {
	f, far := l.f, &l.far
	if fault, over := far.over.?; over {
		far.over, far.call = nil, 0
		if zsp.Call_Fault(fault) != .Lost {
			append(&far.tried, far.device)
		}
		far_drop(l)
	}
	if far.next != nil {
		next := far.next
		far.next = nil
		defer delete(next)
		r := zsp.Reader{buf = next}
		flags := Answer_Flags(zsp.read_u8(&r))
		switch {
		case flags == {waiting = true}:
		case u8(flags) > 1 || !far_sound(l, r) || !far_wants(l, &r):
			zsp.node_flow(f.n, far.call, .Cancel)
			far.call = 0
			append(&far.tried, far.device)
			far_drop(l)
		case:
			delete(far.answer)
			far.answer, next = next, nil
			far.due = true
		}
	}
	if far.due && l.once && far_missing(l) {
		zsp.node_flow(f.n, far.call, .Cancel)
		far.call = 0
		append(&far.tried, far.device)
		far_drop(l)
	}
	reach := zsp.node_reach(f.n)
	#reverse for device, i in far.tried {
		if !slice.contains(reach, device) {
			unordered_remove(&far.tried, i)
		}
	}
	if far.call == 0 {
		for device in reach {
			if slice.contains(far.tried[:], device) {
				continue
			}
			if far.call = zsp.node_call(f.n, device, l.q.scope, far.source); far.call != 0 {
				far.device = device
				break
			}
		}
	}
	if far.call == 0 && !far.have && len(far.keys) > 0 {
		far_drop(l)
	}
	if far.have {
		near_drop(l)
	} else {
		near_run(l, start = far.call == 0)
	}
	far_past(l)
	if far.call != 0 && far.spent > 0 {
		w := make([dynamic]byte, context.temp_allocator)
		zsp.write_varint(&w, u64(far.spent))
		zsp.node_flow(f.n, far.call, .Credit, w[:])
		far.spent = 0
	}
	if far.due && far_whole(l) && (l.session == nil || !zsp.session_held(l.session)) {
		far.due, far.have = false, true
		far_say(l)
	}
}

@(private)
far_missing :: proc(l: ^Live) -> bool {
	for k in l.far.keys {
		if zsp.is_graveyard(zsp.key_list(k)) || zsp.row_places(&l.f.n.store, zsp.key_row(k)).count > 0 {
			continue
		}
		if _, sure, _ := zsp.session_wanted(l.session, k, zsp.key_next(k)); sure {
			return true
		}
	}
	return false
}

@(private)
near_run :: proc(l: ^Live, start: bool) {
	f, far := l.f, &l.far
	if far.unfetchable || !zsp.node_fetches(f.n, l.q.scope) {
		near_drop(l)
		return
	}
	if len(far.near) == 0 {
		list, named := query_list(&l.q)
		if !start || !named || !zsp.session_wants(l.session, zsp.list_lo(list), zsp.list_hi(list), true) {
			return
		}
		append(&far.near, list)
	}
}

@(private)
near_check :: proc(l: ^Live) {
	far := &l.far
	if len(far.near) == 0 {
		return
	}
	sure := index_level(&l.f.x)
	for list in far.near {
		wanted, confirmed, pending := zsp.session_wanted(l.session, zsp.list_lo(list), zsp.list_hi(list))
		if !confirmed && !pending && l.once {
			far.unfetchable = true
			near_drop(l)
			return
		}
		sure &&= wanted && confirmed
	}
	if sure != far.sure {
		far.sure = sure
		l.stale = true
	}
}

@(private)
near_drop :: proc(l: ^Live) {
	far := &l.far
	for list in far.near {
		zsp.session_unwants(l.session, zsp.list_lo(list), zsp.list_hi(list), true)
	}
	clear(&far.near)
	if far.sure {
		far.sure = false
		l.stale = true
	}
}

@(private)
far_sound :: proc(l: ^Live, r: zsp.Reader) -> bool {
	MAX_COUNT :: u64(1 << 53) - 1
	r := r
	total, first := zsp.read_varint(&r), zsp.read_varint(&r)
	n := zsp.read_varint(&r)
	if r.bad || total > MAX_COUNT || first > MAX_COUNT || n > u64(l.q.limit) {
		return false
	}
	for _ in 0 ..< n {
		_ = zsp.read_key(&r)
	}
	if zsp.read_varint(&r) != u64(len(l.q.totals)) {
		return false
	}
	for a in l.q.totals {
		some := zsp.read_u8(&r)
		_ = zsp.read_u64(&r)
		facets := zsp.read_varint(&r)
		most := 0
		#partial switch a.fn {
		case .Min, .Max:
			most = 1
		case .Facet:
			most = a.top
		}
		if r.bad || some > 1 || facets > u64(most) {
			return false
		}
		for _ in 0 ..< facets {
			count := zsp.read_varint(&r)
			if r.bad || count > MAX_COUNT {
				return false
			}
			v := zsp.read_bytes(&r)
			switch a.col.kind {
			case .Bytes, .Fold, .Words, .Author:
			case .Number, .Created, .Modified, .Order:
				r.bad ||= len(v) != 8
			case .Bool:
				r.bad ||= len(v) != 1 || v[0] > 1
			case .Id:
				r.bad ||= len(v) != 16
			}
		}
	}
	return !r.bad && r.pos == len(r.buf) && len(r.buf) <= ANSWER_MOST
}

@(private)
far_wants :: proc(l: ^Live, r: ^zsp.Reader) -> bool {
	_, _ = zsp.read_varint(r), zsp.read_varint(r)
	n := int(min(zsp.read_varint(r), MAX_LIMIT + 1))
	if r.bad || n > MAX_LIMIT {
		return false
	}
	keys := make([dynamic]zsp.Key, 0, n)
	new := make(map[zsp.Key]bool, context.temp_allocator)
	rows := make(map[zsp.Id]bool, context.temp_allocator)
	for _ in 0 ..< n {
		k := zsp.read_key(r)
		if zsp.key_scope(k) != l.q.scope || zsp.row_scope(zsp.key_row(k)) != l.q.scope || zsp.key_row(k) in rows {
			delete(keys)
			return false
		}
		append(&keys, k)
		new[k], rows[zsp.key_row(k)] = true, true
	}
	had := make([dynamic]zsp.Key, 0, n)
	for k in l.far.keys {
		if k in new {
			delete_key(&new, k)
			append(&had, k)
		} else {
			zsp.session_unwants(l.session, k, zsp.key_next(k), true)
		}
	}
	delete(l.far.keys)
	l.far.keys = had
	for k in keys {
		if k in new {
			if !zsp.session_wants(l.session, k, zsp.key_next(k), true) {
				delete(keys)
				return false
			}
			append(&l.far.keys, k)
		}
	}
	delete(l.far.keys)
	l.far.keys = keys
	return true
}

@(private)
far_whole :: proc(l: ^Live) -> bool {
	for k in l.far.keys {
		if zsp.row_places(&l.f.n.store, zsp.key_row(k)).count == 0 && !zsp.is_graveyard(zsp.key_list(k)) {
			return false
		}
		if l.once && zsp.session_awaits(l.session, k) {
			return false
		}
	}
	return true
}

@(private)
far_say :: proc(l: ^Live) {
	r := zsp.Reader{buf = l.far.answer}
	w := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&w, l.id)
	append(&w, flag_byte({settled = zsp.read_u8(&r) & 1 != 0, last = l.once}))
	zsp.write_varint(&w, zsp.read_varint(&r))
	zsp.write_varint(&w, zsp.read_varint(&r))
	n := int(zsp.read_varint(&r))
	zsp.write_varint(&w, u64(n))
	ids := make([]zsp.Id, n, context.temp_allocator)
	for &id in ids {
		id = zsp.key_row(zsp.read_key(&r))
		zsp.write_u64(&w, id[0])
		zsp.write_u64(&w, id[1])
	}
	append(&w, ..r.buf[r.pos:])
	live_wants(l, nil)
	answer_say(l, ids, w[:])
}

@(private)
far_past :: proc(l: ^Live) {
	if l.far.before != 0 {
		zsp.node_flow(l.f.n, l.far.before, .Cancel)
		l.far.before = 0
	}
}

@(private)
far_drop :: proc(l: ^Live) {
	far := &l.far
	far_past(l)
	if far.call != 0 {
		zsp.node_flow(l.f.n, far.call, .Cancel)
		far.call = 0
	}
	for k in far.keys {
		zsp.session_unwants(l.session, k, zsp.key_next(k), true)
	}
	clear(&far.keys)
	if far.have {
		l.renew, l.moved = true, true
	}
	delete(far.next)
	far.next = nil
	far.have, far.due, far.spent = false, false, 0
}


LIVE_LISTS :: 16

@(private)
live_wants :: proc(l: ^Live, page: []zsp.Id) {
	same := len(page) == len(l.shown) && !l.moved
	for hit, i in page {
		same = same && hit == l.shown[i]
	}
	if same {
		return
	}
	l.moved = false
	n := l.f.n
	want: [LIVE_LISTS + 1][2]zsp.Key
	count := 0
	all := [2]zsp.Key{zsp.KEY_MAX, zsp.KEY_MIN}
	for hit in page {
		places := zsp.row_places(&n.store, hit)
		if places.count == 0 || zsp.is_graveyard(zsp.key_list(places.keys[0])) {
			continue
		}
		lo := places.keys[0]
		hi := zsp.key_next(lo)
		at := 0
		for at < count && zsp.key_list(want[at][0]) != zsp.key_list(lo) {
			at += 1
		}
		if at == count && count <= LIVE_LISTS {
			want[at] = {lo, hi}
			count += 1
		}
		for r in ([]^[2]zsp.Key{&all, &want[min(at, LIVE_LISTS)]}) {
			r[0] = lo if zsp.key_less(lo, r[0]) else r[0]
			r[1] = hi if zsp.key_less(r[1], hi) else r[1]
		}
	}
	if count > LIVE_LISTS {
		want[0], count = all, 1
	}
	#reverse for old, i in l.lives {
		keep := false
		for w, j in want[:count] {
			if !zsp.key_less(w[0], old[0]) && !zsp.key_less(old[1], w[1]) && zsp.store_range(&n.store, old[0], old[1]).count <= 64 + 4 * len(page) {
				keep = true
				count -= 1
				want[j] = want[count]
				break
			}
		}
		if !keep {
			zsp.session_unwants(l.session, old[0], old[1])
			unordered_remove(&l.lives, i)
		}
	}
	for w in want[:count] {
		if zsp.session_wants(l.session, w[0], w[1]) {
			append(&l.lives, w)
		}
	}
}
