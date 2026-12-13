package zsp

import "base:runtime"
import "core:crypto"
import "core:slice"
import "core:unicode/utf8"

Node :: struct {
	using store: Store,
	keys:        ^Keyring,
	roster:      Roster,
	space:       Key32,
	full:        bool,
	becoming:    bool,
	local:       bool,
	marks_needed: bool,
	hand_least:   int,
	hand_most:    int,
	hand_budget:  int,
	charged:      int,
	waiting_most: int,
	peer_sessions_most: int,
	rosters_out:  [dynamic]Roster_Out,
	rewant:      [dynamic]Id,
	now:         u64,
	sessions:    [dynamic]^Session,
	peers:       map[Key32]Peer_Tag,
	next_tag:    u32,
	interests:   [dynamic]Interest,
	next_id:     u32,
	next_watch:  u64,
	calls:       [dynamic]Call,
	serving:     [dynamic]Serving,
	next_call:   u64,
	recent:      [64]u64,
	recent_at:   int,
	live_seq:    u16,
	typing:      [dynamic]Typing,
	host:        Host,
	current:     ^Step,
	sweep:       Sweep,
	keep:        Keep,
	retain:      Retain,
	staged:      ^Staged,
	next_save:   u64,
	holding:     bool,
	wake:        [dynamic]u32,
	judge:       [dynamic]Judge,
	stepping:    ^Session,
	run:         u64,
	run_process: u64,
	ahead:       u64,
	ahead_row:   Id,
	numbering:   map[Scope]u32,
	lost:        Roster,
	merging:     bool,
}

Staged :: struct {
	roster: Roster,
	keys:   Keyring,
	member: bool,
	token:  u64,
}

Save :: enum u8 {
	Kept,
	Asked,
	Failed,
}

Host :: struct {
	data:         rawptr,
	random:       proc(data: rawptr, into: []byte),
	authenticate: proc(data: rawptr, s: ^Session, credential: []byte),
	save:         proc(data: rawptr, token: u64, roster, keys: []byte) -> Save,
	adopted:      proc(data: rawptr),
	signal:       proc(data: rawptr, from: Key32, blob: []byte),
	presence:     proc(data: rawptr, online: []Key32),
	questions:    Questions,
	method:       proc(data: rawptr, call: u64, from: Caller_Info, scope: Scope, method: string, first: []byte) -> Maybe(Call_Fault),
	flow:         proc(data: rawptr, call: u64, kind: Flow, payload: []byte),
	reach:        proc(data: rawptr, device: Key32) -> ^Session,
	link:         proc(data: rawptr, relay: u32, from: Key32, packet: []byte),
	backlog:      proc(data: rawptr, s: ^Session) -> int,
	flush:        proc(data: rawptr, s: ^Session),
	process:      proc(data: rawptr) -> u64,
}

Questions :: struct {
	data:  rawptr,
	asked: proc(data: rawptr, s: ^Session, type: u8, payload: []byte) -> bool,
	shows: proc(data: rawptr, s: ^Session, row: Id) -> bool,
	again: proc(data: rawptr, s: ^Session),
	ended: proc(data: rawptr, s: ^Session),
	called: proc(data: rawptr, call: u64, device: Key32, scope: Scope, body: []byte),
	flow:   proc(data: rawptr, call: u64, kind: Flow, payload: []byte),
	wanted: proc(data: rawptr, s: ^Session),
}

QUESTION :: 32

@(private)
INTEREST :: u64(1) << 62

Interest :: struct {
	id:          u64,
	session:     u32,
	watch:       Watch,
	asked_lo:    Key,
	asked_hi:    Key,
	base_lo:     Key,
	base_hi:     Key,
	limit:       u64,
	asked_limit: u64,
	back:        bool,
	waiting:     int,
	reports:     [dynamic]Report,
}

@(private)
Report :: struct {
	session:       u32,
	relay:         bool,
	lo, hi:        Key,
	before, after: int,
}

node_init :: proc(n: ^Node, disk: Disk, space: Key32, keys: ^Keyring, full: bool, ring := 256, roster: []byte = nil) -> bool {
	if disk.missed != nil && (keys != nil || !full) {
		return false
	}
	n.space = space
	n.keys = keys
	n.full = full
	n.next_id = 1
	n.own = keys != nil && !full
	hint: Roster
	defer {
		n.store.scope_roster = &n.roster
		roster_destroy(&hint)
	}
	if len(roster) > 0 {
		if parsed, ok := roster_parse(roster, space, nil); ok {
			hint = parsed
			n.store.scope_roster = &hint
		}
	}
	if n.store.scope_roster == nil {
		n.store.scope_roster = &n.roster
	}
	store_open(&n.store, disk, ring) or_return
	n.store.scope_roster = &n.roster
	n.store.events.dropped, n.store.events.low, n.store.events.dropped_data = node_dropped, node_low, n
	if keys != nil && full && n.whole {
		n.whole = false
		store_checkpoint(&n.store) or_return
	}
	if keys != nil && n.generation == 0 {
		store_checkpoint(&n.store) or_return
	}
	if n.own && !n.whole {
		n.full, n.becoming = true, true
	}
	n.store.entire = keys != nil && n.full && !n.becoming
	if n.store.entire_kept && !n.store.entire && !store_lazy(&n.store) {
		store_checkpoint(&n.store) or_return
	}
	return true
}

@(require_results)
node_tracks :: proc(n: ^Node) -> bool {
	return n.own
}

node_destroy :: proc(n: ^Node) {
	for len(n.sessions) > 0 {
		session_close(n.sessions[0])
	}
	rpc_destroy(n)
	sweep_reset(&n.sweep)
	retain_reset(&n.retain)
	for it in n.interests {
		delete(it.reports)
	}
	delete(n.sessions)
	for x in n.rosters_out {
		delete(x.bytes)
	}
	delete(n.rosters_out)
	delete(n.peers)
	delete(n.interests)
	for &x in n.typing {
		delete(x.ops)
	}
	delete(n.typing)
	delete(n.rewant)
	delete(n.numbering)
	staged_free(n.staged)
	n.staged = nil
	delete(n.wake)
	delete(n.judge)
	roster_destroy(&n.roster)
	roster_destroy(&n.lost)
	store_close(&n.store)
	n^ = {}
}

node_adopt :: proc(n: ^Node, bytes: []byte) -> bool {
	if l := roster_lineage(bytes, n.space) or_return; !lineage_follows(node_lineage(n), l) {
		return false
	}
	r := roster_parse(bytes, n.space, node_newest(n)) or_return
	return node_take(n, r)
}

node_resume :: proc(n: ^Node, before, roster: []byte) -> bool {
	l := roster_lineage(roster, n.space) or_return
	if was, ok := roster_lineage(before, n.space); ok && lineage_follows(was, l) && n.serial < l.serial {
		node_adopt(n, before)
	}
	return node_adopt(n, roster)
}

@(require_results)
node_lineage :: proc(n: ^Node) -> Lineage {
	return roster_lineage_of(node_newest(n))
}

@(require_results)
node_serial :: proc(n: ^Node) -> u64 {
	return n.staged.roster.serial if n.staged != nil else n.roster.serial
}

@(private)
node_newest :: proc(n: ^Node) -> ^Roster {
	return &n.staged.roster if n.staged != nil else &n.roster
}

@(private)
node_staged_is :: proc(n: ^Node, bytes: []byte) -> bool {
	return n.staged != nil && string(bytes) == string(n.staged.roster.bytes)
}

@(private)
node_take :: proc(n: ^Node, r: Roster, passed := false) -> bool {
	st := new(Staged)
	st.roster = r
	if n.keys != nil {
		st.keys = keyring_copy(&n.staged.keys if n.staged != nil else n.keys)
		st.member = roster_unwrap(&st.keys, &st.roster)
		keyring_forget(&st.keys)
		if !st.member {
			keyring_clear(&st.keys)
		}
	}
	staged_free(n.staged)
	n.staged = st
	for s in n.sessions {
		if passed && s.role != .Open && s.greeted && s.accepted && !s.closing && s.peer_serial < st.roster.serial {
			m := roster_member(&st.roster, s.peer)
			if !s.ready && ((n.keys != nil && !st.member) || (m != nil && !member_active(m))) {
				continue
			}
			send_roster_of(s, &st.roster)
			if n.host.flush != nil {
				n.host.flush(n.host.data, s)
			}
		}
	}
	for s in n.sessions {
		if !s.narrowed && !s.closing && staged_narrows(n, s) {
			session_narrow(s)
		}
	}
	n.next_save += 1
	st.token = n.next_save
	saved := Save.Kept
	if n.host.save != nil {
		saved = n.host.save(n.host.data, st.token, st.roster.bytes, keyring_save(&st.keys) if n.keys != nil else nil)
	}
	switch saved {
	case .Kept:
		return node_switch(n, later = false)
	case .Failed:
		n.failed = true
		return false
	case .Asked:
	}
	return true
}

node_saved :: proc(n: ^Node, token: u64, ok: bool) -> bool {
	assert(n.current == nil, "node_saved within a step of storage: the host is to call it as it settles")
	for s in n.sessions {
		assert(!s.busy, "node_saved within a session's input: the host is to call it as it settles")
	}
	if !ok {
		n.failed = true
		return false
	}
	if n.staged == nil || n.staged.token != token {
		return !n.failed
	}
	return node_switch(n, later = true)
}

@(private)
node_switch :: proc(n: ^Node, later: bool) -> bool {
	st := n.staged
	held := make([dynamic]u32, context.temp_allocator)
	deferred := make([dynamic]u32, context.temp_allocator)
	for s in n.sessions {
		if later && (session_held(s) || s.narrowed) {
			append(&held, s.id)
		}
		if s.narrowed {
			if !s.ready && s.greeted && s.accepted {
				append(&deferred, s.id)
			}
			narrowed_release(s)
		}
	}
	n.staged = nil
	r := st.roster
	st.roster = {}
	if n.keys != nil {
		keyring_forget(n.keys)
		if st.member {
			n.keys.before = n.keys.scopes
			n.keys.scopes = st.keys.scopes
			st.keys.scopes = {}
		} else {
			keyring_clear(n.keys)
		}
		crypto.zero_explicit(&n.keys.root, size_of(n.keys.root))
		n.keys.root = st.keys.root
	}
	staged_free(st)
	old := n.roster
	n.roster = r
	renamed := false
	for i in 0 ..< min(len(old.members), len(r.members)) {
		renamed ||= member_name(&old.members[i]) != member_name(&r.members[i])
	}
	swept := roster_sweep(n, &old)
	sweeping := len(n.sweep.plans) > 0
	if n.keys != nil {
		keyring_forget(n.keys)
	}
	if old.serial != 0 && lineage_kept(roster_lineage_of(&n.roster), roster_lineage_of(&old)) && node_keeps_lost(n, roster_lineage_of(&old)) {
		roster_destroy(&n.lost)
		n.lost = old
	} else {
		roster_destroy(&old)
	}
	if n.lost.serial != 0 && !lineage_kept(roster_lineage_of(&n.roster), roster_lineage_of(&n.lost)) {
		roster_destroy(&n.lost)
	}
	if len(n.replayed) > 0 {
		node_revealed(n, n.replayed[:])
		delete(n.replayed)
		n.replayed = {}
	}
	if sweeping {
		n.sweep.serial = n.roster.serial
	} else {
		n.serial = n.roster.serial
	}
	ok := n.serial == n.serial_kept || store_lazy(&n.store) || store_checkpoint(&n.store)
	woken := make([dynamic]u32, context.temp_allocator)
	for s in n.sessions {
		judge := Judge{s.id, renamed, swept, slice.contains(deferred[:], s.id)}
		if n.current != nil && s == n.stepping {
			append(&n.judge, judge)
			continue
		}
		if switch_judge(n, s, judge) {
			append(&woken, s.id)
		}
	}
	if n.keys != nil {
		interests_afresh(n)
	}
	node_balance(n)
	rpc_roster_changed(n)
	calls_unheld(n)
	reach_tell(n)
	if n.host.adopted != nil {
		n.host.adopted(n.host.data)
	}
	if n.current != nil {
		append(&n.wake, ..woken[:])
	} else {
		for id in woken {
			if s := node_session(n, id); s != nil && !s.busy && !s.closing {
				session_input(s, nil)
			}
		}
	}
	for id in held {
		if s := node_session(n, id); s != nil && !s.busy && !s.closing {
			session_input(s, nil)
			if s.ready && !s.closing && len(s.lanes) > 0 {
				lanes_take(s)
			}
		}
	}
	node_lost_tell(n)
	node_merge(n)
	return ok
}

@(private, require_results)
node_keeps_lost :: proc(n: ^Node, l: Lineage) -> bool {
	if n.lost.serial == 0 {
		return true
	}
	held := roster_lineage_of(&n.lost)
	return serial_term(l.serial) > serial_term(held.serial) || (serial_term(l.serial) == serial_term(held.serial) && (l.base > held.base || (l.base == held.base && l.serial > held.serial)))
}

@(private)
node_lose :: proc(n: ^Node, bytes: []byte, l: Lineage) -> bool {
	if string(bytes) == string(n.lost.bytes) || !node_keeps_lost(n, l) {
		return true
	}
	r, sound := roster_parse(bytes, n.space, nil)
	if !sound || roster_lineage_of(&r) != l {
		roster_destroy(&r)
		return false
	}
	roster_destroy(&n.lost)
	n.lost = r
	node_lost_tell(n)
	node_merge(n)
	return true
}

@(private)
node_lost_tell :: proc(n: ^Node) {
	for s in n.sessions {
		send_lineage(s)
	}
}

node_merge :: proc(n: ^Node) -> bool {
	if n.lost.serial == 0 || n.merging || n.staged != nil || n.keys == nil || n.failed {
		return false
	}
	held, lost := roster_lineage_of(&n.roster), roster_lineage_of(&n.lost)
	onto, over := &n.roster, &n.lost
	if lineage_apart(held, lost) {
		onto, over = &n.lost, &n.roster
	} else if n.roster.serial & SERIAL_R2 == 0 || !lineage_newer(held, lost) {
		roster_destroy(&n.lost)
		return false
	}
	admins := over.admins if over.term > onto.term else onto.admins
	if n.keys.root == nil && !slice.contains(admins, n.keys.signer) {
		return false
	}
	d := draft_from(onto, node_floor(n) + 1)
	d.held, d.spent, d.holder = store_holder, store_spender, &n.store
	if over.term > d.term {
		d.charter, d.term, d.owners, d.admins = over.charter, over.term, over.owners, over.admins
		for &m in d.members {
			m.owner, m.admin = false, slice.contains(over.admins, m.signer)
			for o in over.owners {
				m.owner ||= o.device == m.device
			}
		}
		for o in over.owners {
			if draft_member(&d, o.device) == nil {
				append(&d.members, Member{device = o.device, signer = o.signer, owner = true})
			}
		}
	}
	d.absorb = over.base
	base := d.basis
	d.basis = roster_basis(over)
	draft_merge(&d, over, base)
	if draft_ends_writer(&d) && !store_whole(&n.store) {
		return false
	}
	keys := n.keys
	onto_keys: Keyring
	defer keyring_destroy(&onto_keys)
	if onto != &n.roster {
		onto_keys = keyring_copy(n.keys)
		if !roster_unwrap(&onto_keys, onto) {
			return false
		}
		keys = &onto_keys
	}
	bytes, signed := roster_sign(keys, keys.root, &d, context.temp_allocator)
	if !signed {
		return false
	}
	n.merging = true
	defer n.merging = false
	return node_adopt(n, bytes)
}

@(private)
Judge :: struct {
	id:              u32,
	renamed, swept:  bool,
	deferred:        bool,
}

@(private)
switch_judge :: proc(n: ^Node, s: ^Session, j: Judge) -> (woken: bool) {
	m := roster_member(&n.roster, s.peer)
	revoked := s.role != .Open && ((n.keys != nil && !node_member(n)) || (m != nil && !member_active(m)))
	if s.greeted && s.accepted && (s.ready || !revoked) {
		send_roster(s)
	}
	if !s.ready {
		let_in := s.role != .Open && (s.promised <= n.roster.serial || revoked) || s.role == .Open && j.deferred
		if s.greeted && s.accepted && !s.closing && let_in {
			session_authorize(s)
			return s.ready
		}
		return false
	}
	session_authorize(s)
	if j.renamed {
		authors_renew(s)
	}
	if j.swept {
		session_recompare(s)
	}
	return false
}

@(private)
node_after_step :: proc(n: ^Node) {
	for len(n.judge) > 0 {
		judges := slice.clone(n.judge[:], context.temp_allocator)
		clear(&n.judge)
		for j in judges {
			if s := node_session(n, j.id); s != nil && !s.closing && switch_judge(n, s, j) {
				append(&n.wake, s.id)
			}
		}
	}
	node_wake(n)
}

@(private)
node_wake :: proc(n: ^Node) {
	for len(n.wake) > 0 {
		ids := slice.clone(n.wake[:], context.temp_allocator)
		clear(&n.wake)
		for id in ids {
			if s := node_session(n, id); s != nil && !s.busy && !s.closing {
				session_input(s, nil)
			}
		}
	}
}

@(private)
staged_free :: proc(st: ^Staged) {
	if st == nil {
		return
	}
	roster_destroy(&st.roster)
	keyring_destroy(&st.keys)
	free(st)
}

@(private)
staged_narrows :: proc(n: ^Node, s: ^Session) -> bool {
	st := n.staged
	if st == nil || !s.greeted || !s.accepted {
		return false
	}
	if n.keys != nil && !st.member && node_member(n) {
		return true
	}
	if s.role == .Open {
		if n.keys == nil {
			return false
		}
		for info in n.roster.scopes {
			if card(device_rights(n, n.keys.device, info.id) - roster_rights(&st.roster, n.keys.device, info.id)) > 0 {
				return true
			}
		}
		return false
	}
	m := roster_member(&st.roster, s.peer)
	was := roster_member(&n.roster, s.peer)
	if m == nil && s.peer_relay && was == nil {
		return false
	}
	before :: proc(s: ^Session, was: ^Member, scope: Scope) -> Rights {
		switch {
		case s.ready:
			return session_rights(s, scope)
		case was != nil && member_active(was):
			return member_rights(was, scope)
		case was == nil && s.peer_relay:
			return {.Read, .Write}
		}
		return {}
	}
	for info in n.roster.scopes {
		now := before(s, was, info.id)
		if m == nil || !member_active(m) {
			if now != {} {
				return true
			}
			continue
		}
		if card(now - member_rights(m, info.id)) > 0 {
			return true
		}
	}
	return false
}

@(require_results)
node_member :: proc(n: ^Node) -> bool {
	m := roster_member(&n.roster, n.keys.device) if n.keys != nil else nil
	return m != nil && member_active(m)
}

@(private)
roster_sweep :: proc(n: ^Node, old: ^Roster) -> (swept: bool) {
	if old.serial == 0 && n.serial >= n.roster.serial {
		return
	}
	unknown := old.serial == 0 && (n.serial != 0 || n.cells.root != 0 || n.replaying)
	fork := unknown || (old.serial != 0 && !roster_extends(old, &n.roster))
	plans := make([dynamic]Sweep_Plan, context.temp_allocator)
	lifted := false
	for &info in n.roster.scopes {
		was := roster_scope(old, info.id)
		epoch := was.epoch if was != nil else 1
		from := max(u64)
		graves := false
		if .Signed not_in info.flags && info.epoch > epoch {
			from = info.closed[epoch - 1]
		}
		if fork {
			from = 0
		}
		for e in 1 ..= int(info.epoch) {
			if epoch_void(&info, e) && (was == nil || !epoch_void(was, e)) {
				from = 0
			}
		}
		if .Signed in info.flags {
			for m, author in n.roster.members {
				before := roster_member(old, m.device)
				for g, i in m.grants {
					if g.scope == info.id && .Write in g.rights && g.until != 0 && (before == nil || i >= len(before.grants) || before.grants[i].until == 0) {
						from = min(from, g.until)
					}
					if g.scope == info.id && g.until != 0 && before != nil && i < len(before.grants) && before.grants[i].until != 0 && !slice.equal(before.grants[i].held, g.held) {
						from = min(from, info.numbered)
					}
				}
				was_bounded := was != nil && author < len(old.members) && author_bounded(old, u64(author), info.id)
				if author_bounded(&n.roster, u64(author), info.id) != was_bounded {
					from = min(from, info.numbered)
					graves ||= info.numbered != NEVER
					lifted ||= was_bounded
				}
			}
			if was != nil && was.numbered != info.numbered {
				from = min(from, info.numbered)
			}
		}
		if from != max(u64) {
			append(&plans, Sweep_Plan{scope = info.id, from = from, graves = graves})
		}
	}
	if fork {
		for was in old.scopes {
			if roster_scope(&n.roster, was.id) == nil {
				append(&plans, Sweep_Plan{scope = was.id, last = was.id, gone = true})
			}
		}
	}
	if unknown {
		next := Scope(1)
		for info in n.roster.scopes {
			if info.id > next {
				append(&plans, Sweep_Plan{scope = next, last = info.id - 1, gone = true})
			}
			next = info.id + 1
		}
		if next < max(Scope) {
			append(&plans, Sweep_Plan{scope = next, last = max(Scope) - 1, gone = true})
		}
	}
	w := &n.sweep
	w.fork ||= fork
	w.swept ||= lifted
	for p in plans {
		merged := false
		for &q in w.plans {
			if q.scope == p.scope {
				q.from, q.last, q.gone, q.graves, merged = min(q.from, p.from), max(q.last, p.last), q.gone || p.gone, q.graves || p.graves, true
			}
		}
		if !merged {
			append(&w.plans, p)
		}
	}
	sweep_trim(w, &n.roster)
	if len(w.plans) == 0 {
		return
	}
	w.at, w.cursor, w.started = 0, {}, false
	if !store_lazy(&n.store) {
		for !sweep_step(n, old, max(int)) {}
		swept = w.swept
		sweep_reset(w)
	}
	return
}

@(private)
Sweep_Plan :: struct {
	scope:  Scope,
	last:   Scope,
	from:   u64,
	gone:   bool,
	graves: bool,
}

@(private)
Sweep :: struct {
	plans:   [dynamic]Sweep_Plan,
	fork:    bool,
	at:      int,
	cursor:  Key,
	started: bool,
	swept:   bool,
	serial:  u64,
}

@(private)
sweep_trim :: proc(w: ^Sweep, r: ^Roster) {
	out := make([dynamic]Sweep_Plan, 0, len(w.plans))
	put :: proc(out: ^[dynamic]Sweep_Plan, p: Sweep_Plan) {
		for &q in out {
			if q.scope == p.scope && !q.gone && !p.gone {
				q.from = min(q.from, p.from)
				q.graves ||= p.graves
				return
			}
		}
		append(out, p)
	}
	for p in w.plans {
		if !p.gone {
			put(&out, p)
			continue
		}
		next, last := p.scope, max(p.scope, p.last)
		for info in r.scopes {
			if info.id < next || info.id > last {
				continue
			}
			if info.id > next {
				put(&out, {scope = next, last = info.id - 1, gone = true})
			}
			put(&out, {scope = info.id})
			next = info.id + 1
		}
		if next <= last {
			put(&out, {scope = next, last = last, gone = true})
		}
	}
	delete(w.plans)
	w.plans = out
}

@(private)
sweep_reset :: proc(w: ^Sweep) {
	delete(w.plans)
	w^ = {}
}

@(private)
sweep_step :: proc(n: ^Node, old: ^Roster, budget: int) -> (done: bool) {
	w := &n.sweep
	if w.at >= len(w.plans) {
		return true
	}
	plan := w.plans[w.at]
	info := roster_scope(&n.roster, plan.scope)
	if !w.started {
		w.started = true
		w.cursor = scope_lo(plan.scope)
		if info != nil && !plan.gone && n.voids.root != 0 {
			released := voids_release(&n.store, plan.scope)
			for i := 0; i < len(released); {
				j := i + 1
				for j < len(released) && record_size(released[i:j + 1]) <= MAX_RECORD {
					j += 1
				}
				_ = store_commit(&n.store, released[i:j])
				i = j
			}
			for c in released {
				if !slice.contains(n.voided[:], c.row) {
					append(&n.voided, c.row)
				}
			}
			voids_number(&n.store, plan.scope)
		}
		if info != nil && node_tracks(n) && node_wrote(n, info) {
			scan := tree_scan(n, n.shelf, scope_lo(plan.scope), scope_hi(plan.scope))
			for leaf in tree_next(&scan) {
				row := key_row(leaf.key)
				tree_put(n, &n.outbox, {row[0], row[1], 0, 0, 0}, {})
			}
		}
	}
	late := make([dynamic]Leaf, context.temp_allocator)
	lost: [dynamic]Leaf
	defer delete(lost)
	restored: [dynamic]Cell
	defer {
		for c in restored {
			delete(c.body)
		}
		delete(restored)
	}
	scan := tree_scan(n, n.cells, w.cursor, scope_hi(max(plan.scope, plan.last)))
	finished := true
	seen := 0
	for leaf in tree_next(&scan) {
		if seen == budget {
			w.cursor = leaf.key
			finished = false
			break
		}
		seen += 1
		if plan.gone {
			append(&lost, leaf)
		} else if leaf.key[3] >= plan.from || (plan.graves && leaf.key[2] >> 8 == u64(GRAVE)) {
			append(&late, leaf)
		}
	}
	for leaf in late {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c, at := cell_unkey(leaf)
		c.body = log_bytes(&n.store, at.off, at.len)
		if c.body == nil || info == nil {
			continue
		}
		if cell_authentic(&n.roster, &c) if w.fork else cell_lawful(&n.roster, &c) {
			if c.kind == .Bundle && .Signed in info.flags {
				w.swept = true
				n.forgot += 1
			}
			if info.bounded {
				number_note(&n.store, leaf.key, leaf.val)
			}
			continue
		}
		w.swept = true
		epoch := 1
		for epoch < int(info.epoch) && (c.stamp.time > info.closed[epoch - 1] || epoch_void(info, epoch)) {
			epoch += 1
		}
		mine := .Signed not_in info.flags || cell_mine(n, old, &c)
		by: By
		if mine && cell_reopen(n, old, &c, &by) && node_seal(n, &c, epoch, by.as, by.number if cell_numbered(info, &c) else {}, again = true) && cell_lawful(&n.roster, &c) {
			if !store_replace(&n.store, &c) {
				return true
			}
			places := row_places(&n.store, c.row)
			ring_push(&n.events, {c.row, c.slot, c.kind, c.stamp, 0}, &places, &places, u32(record_cost(len(c.body))), again = true)
			if node_tracks(n) {
				tree_put(n, &n.outbox, {c.row[0], c.row[1], 0, 0, 0}, {})
			}
		} else {
			if .Signed in info.flags && c.kind == .Bundle && !mine {
				bundle_unpack(n, old, info, &c, &restored)
			}
			append(&lost, leaf)
		}
	}
	w.swept ||= len(lost) > 0
	forget(&n.store, lost[:], read = true)
	if len(restored) > 0 {
		for i := 0; i < len(restored); {
			j := i + 1
			for j < len(restored) && record_fits(record_size(restored[i:j + 1])) {
				j += 1
			}
			node_commit(n, restored[i:j], nil)
			i = j
		}
	}
	if finished {
		w.at += 1
		w.started = false
	}
	w.swept ||= len(n.voided) > 0
	node_voided(n)
	return w.at >= len(w.plans)
}

@(private)
bundle_unpack :: proc(n: ^Node, old: ^Roster, info: ^Scope_Info, c: ^Cell, restored: ^[dynamic]Cell) {
	if n.keys == nil || len(c.body) < 4 || get_u32(c.body) == 0 {
		return
	}
	old_r := old if old != nil && old.serial != 0 else &n.roster
	then, had := author_index(n.keys, old_r)
	now, have := author_index(n.keys, &n.roster)
	r := Reader{buf = c.body, pos = clear_size(.Bundle, c.body)}
	author := read_varint(&r)
	scope := row_scope(c.row)
	if !had || !have || r.bad || author != then || !author_allowed(&n.roster, now, scope, bundle_at(c.body, 0).time) {
		return
	}
	open := c^
	by: By
	if !cell_reopen(n, old, &open, &by) {
		return
	}
	rd := Reader{buf = open.body, pos = clear_size(.Bundle, open.body)}
	for rd.pos < len(rd.buf) {
		stamp := read_stamp(&rd)
		id := read_u64(&rd)
		ops := read_bytes(&rd)
		if rd.bad {
			break
		}
		if stamp.time < row_born(c.row) || !author_allowed(&n.roster, now, scope, stamp.time) {
			continue
		}
		pbody := make([]byte, 8 + len(ops), context.temp_allocator)
		put_u64(pbody, id)
		copy(pbody[8:], ops)
		p := Cell{c.row, c.slot, .Piece, stamp, pbody}
		pe := 1
		for pe < int(info.epoch) && (p.stamp.time > info.closed[pe - 1] || epoch_void(info, pe)) {
			pe += 1
		}
		if cell_valid(&p) && node_seal(n, &p, pe, by.as, again = true) && cell_lawful(&n.roster, &p) {
			p.body = slice.clone(p.body)
			append(restored, p)
		}
	}
}

@(private)
cell_mine :: proc(n: ^Node, old: ^Roster, c: ^Cell) -> bool {
	if n.keys == nil {
		return false
	}
	then, had := author_index(n.keys, old if old != nil && old.serial != 0 else &n.roster)
	now, have := author_index(n.keys, &n.roster)
	r := Reader{buf = c.body, pos = clear_size(c.kind, c.body)}
	author := read_varint(&r)
	scope := row_scope(c.row)
	return had && have && !r.bad && author == then && author_allowed(&n.roster, now, scope, cell_written(c)) && !author_bounded(&n.roster, now, scope)
}

@(private)
cell_reopen :: proc(n: ^Node, old: ^Roster, c: ^Cell, by: ^By) -> bool {
	if n.keys == nil {
		return false
	}
	r := old if old != nil && old.serial != 0 else &n.roster
	if cell_open(n.keys, r, c, by) {
		return true
	}
	then := Keyring{scopes = n.keys.before}
	return cell_open(&then, r, c, by)
}

@(private)
node_wrote :: proc(n: ^Node, info: ^Scope_Info) -> bool {
	m := roster_member(&n.roster, n.keys.device) if n.keys != nil else nil
	if m == nil {
		return false
	}
	for g in m.grants {
		if g.scope == info.id && .Write in g.rights {
			return true
		}
	}
	return false
}

@(private)
node_random :: proc(n: ^Node, into: []byte) {
	if n.host.random != nil {
		n.host.random(n.host.data, into)
	} else {
		crypto.rand_bytes(into)
	}
}

@(require_results)
node_floor :: proc(n: ^Node) -> u64 {
	return max(n.mine, n.now << 16)
}

@(require_results)
node_stamp :: proc(n: ^Node) -> (s: Stamp) {
	salt: [8]byte
	node_random(n, salt[:])
	n.mine = max(n.mine + 1, node_floor(n))
	return {n.mine, get_u64(salt[:])}
}

@(require_results)
node_stamp_row :: proc(n: ^Node, row: Id) -> (s: Stamp) {
	s = node_stamp(n)
	floor := max(row_born(row), row_top(&n.store, row).time + 1, node_scope_floor(n, row_scope(row)))
	if n.ahead_row == row {
		floor = max(floor, n.ahead + 1)
	}
	if s.time < floor {
		s.time = floor
	}
	n.ahead_row, n.ahead = row, s.time
	return
}

@(private, require_results)
node_live_stamp :: proc(n: ^Node) -> Stamp {
	salt: [8]byte
	node_random(n, salt[:])
	n.live_seq += 1
	return {n.now << 16 | u64(n.live_seq), get_u64(salt[:])}
}

@(require_results)
node_id :: proc(n: ^Node, scope: Scope) -> Id {
	b: [8]byte
	node_random(n, b[:])
	n.mine = node_floor(n)
	born := (n.mine >> 16) / 1000
	if floor := node_scope_floor(n, scope); floor != 0 {
		born = max(born, ((floor - 1) >> 16) / 1000 + 1)
	}
	return {u64(scope) << 32 | u64(u32(born)), get_u64(b[:])}
}

@(require_results)
node_scope_floor :: proc(n: ^Node, scope: Scope) -> u64 {
	floor := scope_floor(&n.roster, scope)
	return floor if floor >> 16 <= n.now + SKEW_MS else 0
}

@(require_results)
scope_floor :: proc(r: ^Roster, scope: Scope) -> (floor: u64) {
	info := roster_scope(r, scope)
	if info == nil {
		return
	}
	if .Signed not_in info.flags {
		for c in info.closed {
			floor = max(floor, c + 1)
		}
		return
	}
	if info.numbered != NEVER {
		return info.numbered
	}
	for m in r.members {
		for g in m.grants {
			if g.scope == scope && g.until != 0 {
				floor = max(floor, g.until + 1)
			}
		}
	}
	return
}

node_write :: proc(n: ^Node, cells: []Cell, as: []byte = nil) -> bool {
	if len(as) > MAX_AS || !utf8.valid_string(string(as)) {
		return false
	}
	for &c, i in cells {
		if !stamp_fits(n, &c, cells[:i]) {
			return false
		}
		if len(c.body) > MAX_OPEN || !cell_valid(&c) || (c.kind == .Bundle && !bundle_body_valid(c.body)) || !node_may_write(n, row_scope(c.row)) || !node_seal(n, &c, 0, as) {
			return false
		}
	}
	if !record_fits(record_size(cells)) {
		return false
	}
	node_commit(n, cells, nil)
	for c in cells {
		text_tidy(n, c, as)
	}
	return true
}

@(require_results)
node_draft :: proc(n: ^Node, allocator := context.temp_allocator) -> (d: Draft) {
	d = draft_from(&n.roster, node_floor(n) + 1, allocator)
	d.held, d.spent, d.holder = store_holder, store_spender, &n.store
	return
}

node_renew :: proc(n: ^Node) -> bool {
	r := &n.roster
	if n.keys == nil || r.serial == 0 || r.serial & SERIAL_R2 != 0 || n.staged != nil || !roster_signed_by(r, n.keys) {
		return false
	}
	if r.by == 0 && len(r.owners) > 0 && r.owners[0].device != n.keys.device {
		return false
	}
	compared := false
	for s in n.sessions {
		compared ||= s.role == .Peer && s.ready && !s.closing && s.judged == r.serial
	}
	if !compared {
		return false
	}
	d := node_draft(n)
	bytes := roster_sign(n.keys, n.keys.root, &d, context.temp_allocator) or_return
	return node_adopt(n, bytes)
}

@(private, require_results)
node_complete :: proc(n: ^Node, bytes: []byte) -> (adopt: []byte, ok: bool) {
	adopt = bytes
	l, claims := roster_lineage(bytes, n.space)
	if !claims || !lineage_follows(node_lineage(n), l) {
		return adopt, true
	}
	newest := node_newest(n)
	r, sound := roster_parse(bytes, n.space, newest)
	if !sound {
		return adopt, true
	}
	defer roster_destroy(&r)
	d := draft_from(&r, node_floor(n) + 1)
	d.held, d.spent, d.holder = store_holder, store_spender, &n.store
	for &m, author in d.members {
		was := roster_member(newest, m.device)
		for &g, i in m.grants {
			info := roster_scope(&r, g.scope)
			if info == nil || .Signed not_in info.flags || .Write not_in g.rights || g.until == 0 || len(g.held) > 0 {
				continue
			}
			if was == nil || i >= len(was.grants) || was.grants[i].until != 0 || !author_bounded(&r, u64(author), g.scope) {
				continue
			}
			g.until = d.now
			append(&d.ending, Ending{m.device, g.scope})
		}
	}
	if len(d.ending) == 0 {
		return adopt, true
	}
	if n.keys == nil || !store_whole(&n.store) || !keyring_rules(n.keys, &n.roster) || !roster_signed_by(&r, n.keys) {
		return nil, false
	}
	fault: Sign_Fault
	adopt, fault = roster_sign_fault(n.keys, n.keys.root, &d, context.temp_allocator)
	return adopt, fault == .None
}

@(private, require_results)
node_number :: proc(n: ^Node, scope: Scope) -> (number: Number, ok: bool) {
	if !node_may_write(n, scope) {
		return
	}
	k := n.numbering[scope] + 1
	process := n.host.process(n.host.data) if n.host.process != nil else 0
	if n.run == 0 || k == 0 || process != n.run_process {
		b: [8]byte
		node_random(n, b[:])
		n.run, n.run_process = get_u64(b[:]) | 1, process
		clear(&n.numbering)
		k = 1
	}
	n.numbering[scope] = k
	return {n.run, k}, true
}

@(private, require_results)
node_seal :: proc(n: ^Node, c: ^Cell, epoch := 0, as: []byte = nil, number: Number = {}, again := false) -> bool {
	number := number
	info := roster_scope(&n.roster, row_scope(c.row))
	if !again && info != nil && cell_numbered(info, c) {
		if body, held := node_lawful_body(n, info, c); held {
			c.body = body
			return true
		}
	}
	if number == {} && info != nil && cell_numbered(info, c) {
		number = node_number(n, info.id) or_return
	}
	return cell_seal(n.keys, &n.roster, c, epoch, as, number)
}

@(private, require_results)
node_lawful_body :: proc(n: ^Node, info: ^Scope_Info, c: ^Cell) -> (body: []byte, ok: bool) {
	v := tree_get(&n.store, n.cells, cell_key(c.row, c.slot, c.kind, c.stamp)) or_return
	held := Cell{c.row, c.slot, c.kind, c.stamp, body_at(&n.store, v)}
	if held.body == nil || !cell_lawful(&n.roster, &held) {
		return
	}
	g := cell_signing(info, &held) or_return
	me := author_index(n.keys, &n.roster) or_return
	return clone_bytes(held.body), g.author == me
}

@(private)
node_voided :: proc(n: ^Node) {
	if len(n.voided) == 0 {
		return
	}
	rows := slice.clone(n.voided[:], context.temp_allocator)
	clear(&n.voided)
	for row in rows {
		if !slice.contains(n.rewant[:], row) {
			append(&n.rewant, row)
		}
	}
	revived := voids_revived(&n.store, rows)
	for i := 0; i < len(revived); {
		j := i + 1
		for j < len(revived) && record_size(revived[i:j + 1]) <= MAX_RECORD {
			j += 1
		}
		_ = store_commit(&n.store, revived[i:j])
		i = j
	}
	for s in n.sessions {
		s.recompare ||= s.ready
		if s.ready {
			node_rewant(s)
		}
	}
}

@(require_results)
node_may_write :: proc(n: ^Node, scope: Scope) -> bool {
	if n.keys == nil {
		return false
	}
	m := roster_member(&n.roster, n.keys.device)
	return m != nil && .Write in member_rights(m, scope)
}

Peer_Tag :: struct {
	tag:   u32,
	users: int,
}

@(private)
node_commit :: proc(n: ^Node, cells: []Cell, from: ^Session, held: []Key = nil) -> int {
	local := from == nil || from.role == .Open
	revealed: [dynamic]Key
	defer delete(revealed)
	n.store.revealed = &revealed if node_tracks(n) else nil
	n.events.local = local
	accepted := store_commit(&n.store, cells, from.from if from != nil else 0, own = node_tracks(n) && local)
	n.events.local = false
	n.store.revealed = nil
	node_voided(n)
	node_revealed(n, revealed[:], cells, held, from)
	if len(n.typing) > 0 {
		typing_committed(n, cells)
	}
	if accepted > 0 && node_tracks(n) && local {
		for c in cells {
			tree_put(n, &n.outbox, {c.row[0], c.row[1], 0, 0, 0}, {})
		}
		used_written(n, cells)
	}
	return accepted
}

@(private)
node_revealed :: proc(n: ^Node, cells: []Key, given: []Cell = nil, held: []Key = nil, from: ^Session = nil) {
	lost := make([dynamic]Leaf, context.temp_allocator)
	asked := make([dynamic]Id, context.temp_allocator)
	for k, i in cells {
		row := Id{k[0], k[1]}
		info := roster_scope(&n.roster, row_scope(row))
		if info == nil {
			continue
		}
		if .Signed in info.flags || node_may_write(n, info.id) {
			if i == 0 || (Id{cells[i - 1][0], cells[i - 1][1]}) != row {
				tree_put(n, &n.outbox, {row[0], row[1], 0, 0, 0}, {})
			}
		} else if v, still := tree_get(n, n.cells, k); still {
			again := slice.contains(held, k)
			for &c in given {
				again ||= cell_key(c.row, c.slot, c.kind, c.stamp) == k
			}
			if !again {
				append(&lost, Leaf{k, v})
				if len(asked) == 0 || asked[len(asked) - 1] != row {
					append(&asked, row)
				}
			}
		}
	}
	forget(&n.store, lost[:], read = true)
	if from == nil {
		for row in asked {
			if !slice.contains(n.rewant[:], row) {
				append(&n.rewant, row)
			}
		}
	} else if from.role == .Peer && from.peer_full && len(asked) > 0 {
		wants := want_begin(from, final = true)
		for row in asked {
			want_row(&wants, row)
		}
		want_send(&wants)
	}
}

@(private)
node_rewant :: proc(s: ^Session) {
	n := s.node
	if len(n.rewant) == 0 || !s.peer_full || s.role != .Peer {
		return
	}
	wants := want_begin(s, final = true)
	for row in n.rewant {
		want_row(&wants, row)
	}
	want_send(&wants)
	clear(&n.rewant)
}

node_sync :: proc(n: ^Node) -> bool {
	if !store_sync(&n.store) || n.failed {
		return false
	}
	if store_wants_checkpoint(&n.store) {
		store_checkpoint(&n.store) or_return
	}
	retain_grown(n)
	return true
}

node_sync_start :: proc(n: ^Node) -> bool {
	if !store_sync_start(&n.store) || n.failed {
		return false
	}
	if store_wants_checkpoint(&n.store) {
		store_checkpoint_start(&n.store) or_return
	}
	retain_grown(n)
	return true
}

node_session :: proc(n: ^Node, id: u32) -> ^Session {
	for s in n.sessions {
		if s.id == id {
			return s
		}
	}
	return nil
}

@(private)
node_wants :: proc(n: ^Node, key: Key) -> bool {
	if n.full {
		return true
	}
	for &i in n.interests {
		if i.watch.data && range_has(&i.watch, key) {
			return true
		}
	}
	return false
}

@(private)
interest_concerns :: proc(n: ^Node, from: u32, to: ^Session) -> bool {
	return to.ready && to.role == .Peer && to.id != from
}

@(private)
interest_add :: proc(s: ^Session, w: Watch, limit: u64, back: bool) -> ^Interest {
	n := s.node
	w := w
	w.data = w.data && n.keys != nil
	if (!w.data && !w.live) || len(n.interests) >= MAX_INTERESTS {
		return nil
	}
	if s.role == .Peer {
		held := 0
		for &it in n.interests {
			held += int(it.session == s.id)
		}
		if held >= MAX_SESSION_INTERESTS {
			return nil
		}
	}
	n.next_watch += 1
	append(&n.interests, Interest{id = INTEREST | n.next_watch, session = s.id, watch = w, asked_lo = w.lo, asked_hi = w.hi, base_lo = w.lo, base_hi = w.hi, limit = limit, asked_limit = limit, back = back})
	it := &n.interests[len(n.interests) - 1]
	if w.data {
		used_stamp(n, w.lo, w.hi)
	}
	for to in n.sessions {
		if interest_concerns(n, s.id, to) && !to.paused {
			interest_send(to, it, tell = false)
		}
	}
	return it
}

@(private)
interests_afresh :: proc(n: ^Node) {
	for &it in n.interests {
		interest_renew(n, &it)
		if it.watch.data {
			if to := node_session(n, it.session); to != nil {
				for w in to.watches {
					if w.id == it.watch.id && w.data {
						append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = interest_sure(n, &it)})
					}
				}
			}
			wanted_tell(n, &it)
		}
	}
}

@(private)
interest_renew :: proc(n: ^Node, it: ^Interest) {
	old := it.id
	n.next_watch += 1
	it.id = INTEREST | n.next_watch
	it.asked_lo, it.asked_hi = it.watch.lo, it.watch.hi
	it.base_lo, it.base_hi = it.watch.lo, it.watch.hi
	it.asked_limit = it.limit
	it.waiting = 0
	clear(&it.reports)
	for to in n.sessions {
		for id, i in to.owed {
			if id == old {
				unordered_remove(&to.owed, i)
				break
			}
		}
		if interest_concerns(n, it.session, to) && interest_told(to, it) {
			send_unwatch(to, old)
			interest_send(to, it, tell = false)
		}
	}
}

@(private)
interest_remove :: proc(n: ^Node, i: int) {
	it := n.interests[i]
	delete(it.reports)
	unordered_remove(&n.interests, i)
	if it.watch.data {
		used_stamp(n, it.watch.lo, it.watch.hi)
		retain_released(n)
	}
	for to in n.sessions {
		if interest_concerns(n, it.session, to) && interest_told(to, &it) {
			send_unwatch(to, it.id)
		}
	}
}

@(private)
interest_told :: proc(to: ^Session, it: ^Interest) -> bool {
	if to.paused || .Read not_in session_rights(to, key_scope(it.watch.lo)) {
		return false
	}
	return (it.watch.data && to.peer_full) || it.watch.live
}

@(private)
interest_send :: proc(to: ^Session, it: ^Interest, tell := true) {
	data := it.watch.data && to.peer_full
	if .Read not_in session_rights(to, key_scope(it.watch.lo)) {
		return
	}
	if !data && !it.watch.live {
		return
	}
	if data && !slice.contains(to.owed[:], it.id) {
		it.waiting += 1
		append(&to.owed, it.id)
		if tell && it.waiting == 1 && len(it.reports) == 0 && to.node.full {
			if from := node_session(to.node, it.session); from != nil {
				for w in from.watches {
					if w.id == it.watch.id && w.data {
						append(&from.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi})
					}
				}
			}
		}
	}
	send_watch(to, it.id, it.watch.lo, it.watch.hi, {live = it.watch.live, data = data, back = it.back, counts = data && it.watch.counts}, it.limit)
}

@(private)
roots_whole :: proc(s: ^Session) -> bool {
	n := s.node
	for &k in n.keys.scopes {
		if !slice.contains(s.roots[:], k.scope) {
			return false
		}
	}
	return true
}

@(private)
node_level :: proc(s: ^Session) {
	n := s.node
	if n.whole || !n.own || s.level_at == 0 || s.acked_out + 1 < s.level_at {
		return
	}
	n.whole = true
	if !store_checkpoint(&n.store) {
		n.whole = n.whole_kept
	}
}

@(private)
outbox_send :: proc(s: ^Session) {
	gone := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(s.node, s.node.outbox, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		row := Id{leaf.key[0], leaf.key[1]}
		cells := row_scan(&s.node.store, row)
		if _, any := tree_next(&cells); !any {
			append(&gone, leaf.key)
			continue
		}
		info := roster_scope(&s.node.roster, row_scope(row))
		if info != nil && (.Signed in info.flags || node_may_write(s.node, info.id)) {
			push_row(s, row, false)
		}
	}
	for k in gone {
		tree_delete(s.node, &s.node.outbox, k)
	}
}

@(require_results)
beacon_seal :: proc(n: ^Node, port: int) -> []byte {
	if n.keys == nil {
		return nil
	}
	stamp := Stamp{}
	salt: [8]byte
	node_random(n, salt[:])
	stamp.salt = get_u64(salt[:])
	iv := aead_nonce(stamp, 0, LIVE_KIND + 2)
	plain: [34]byte
	copy(plain[:], n.keys.device[:])
	plain[32], plain[33] = byte(port >> 8), byte(port)
	w := make([dynamic]byte, context.temp_allocator)
	append(&w, 0x44)
	append(&w, ..salt[:])
	aead_append(&w, derive(n.space, "zsp-beacon"), &iv, nil, plain[:])
	return w[:]
}

@(require_results)
beacon_open :: proc(n: ^Node, packet: []byte) -> (device: Key32, port: int, ok: bool) {
	if len(packet) != 9 + 34 + TAG || packet[0] != 0x44 {
		return
	}
	iv := aead_nonce({0, get_u64(packet[1:])}, 0, LIVE_KIND + 2)
	w := make([dynamic]byte, context.temp_allocator)
	aead_open(&w, derive(n.space, "zsp-beacon"), &iv, nil, packet[9:]) or_return
	copy(device[:], w[:32])
	return device, int(w[32]) << 8 | int(w[33]), true
}
