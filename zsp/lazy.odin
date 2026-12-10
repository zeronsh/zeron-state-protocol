package zsp

import "base:runtime"
import "core:slice"

EMPTY_PAGE: Page

@(private)
Step :: struct {
	active:  bool,
	missed:  int,
	roots:   [8]Page_No,
	voided:  int,
	next:    Page_No,
	pending: int,
	clock:   u64,
	forgot:  u64,
	tail:    u64,
	base:    u64,
	used:    int,
	flushed: int,
	ring:    u64,
}

@(require_results)
store_lazy :: #force_inline proc(s: ^Store) -> bool {
	return s.disk.missed != nil
}

@(private)
store_misses :: #force_inline proc(s: ^Store) -> int {
	return s.disk.missed(s.disk.data) if s.disk.missed != nil else 0
}

@(private)
store_begin :: proc(s: ^Store) -> (t: Step) {
	if !store_lazy(s) {
		return
	}
	t.missed = store_misses(s)
	if s.pager.step {
		return
	}
	t.active = true
	s.step_missed = t.missed
	t.roots = {s.shelf.root, s.cells.root, s.waste.root, s.outbox.root, s.repair.root, 0, s.numbers.root, s.voids.root}
	t.voided = len(s.voided)
	if s.remote != nil {
		t.roots[5] = s.remote.packs.root
		remote_untouch(s.remote)
	}
	t.next = s.next
	t.pending = len(s.pending)
	t.clock, t.forgot = s.clock, s.forgot
	t.tail, t.base, t.used, t.flushed = store_tail(s), s.buf_base, len(s.buf), s.flushed
	t.ring = s.events.next
	s.pager.step = true
	return
}

@(private, require_results)
step_doubtful :: proc(s: ^Store) -> bool {
	return store_lazy(s) && s.pager.step && store_misses(s) != s.step_missed
}

@(private, require_results)
store_missed :: #force_inline proc(s: ^Store, t: ^Step) -> bool {
	return store_lazy(s) && store_misses(s) != t.missed
}

@(private)
store_end :: proc(s: ^Store, t: ^Step, keep: bool) {
	if !t.active {
		return
	}
	p := &s.pager
	p.step = false
	if keep {
		for no in p.retired {
			if pg, ok := p.dirty[no]; ok {
				free(pg)
				delete_key(&p.dirty, no)
			}
		}
		clear(&p.retired)
		clear(&p.fresh)
		return
	}
	for no in p.fresh {
		free(p.dirty[no])
		delete_key(&p.dirty, no)
	}
	clear(&p.fresh)
	clear(&p.retired)
	s.shelf.root, s.cells.root, s.waste.root, s.outbox.root, s.repair.root = t.roots[0], t.roots[1], t.roots[2], t.roots[3], t.roots[4]
	s.numbers.root, s.voids.root = t.roots[6], t.roots[7]
	resize(&s.voided, t.voided)
	if s.remote != nil {
		s.remote.packs.root = t.roots[5]
	}
	p.next = t.next
	resize(&p.pending, t.pending)
	s.clock, s.forgot = t.clock, t.forgot
	if s.buf_base == t.base && s.flushed <= t.used {
		resize(&s.buf, t.used)
	} else {
		s.disk.log_truncate(s.disk.data, t.tail)
		s.buf_base = t.tail
		clear(&s.buf)
		s.flushed = 0
	}
	r := &s.events
	for i in t.ring ..< r.next {
		if k, ok := r.spill[i]; ok {
			delete(k)
			delete_key(&r.spill, i)
		}
	}
	r.next = t.ring
	r.first = min(r.first, r.next)
	r.again = min(r.again, r.next)
	for len(r.gone) > 0 && r.gone[len(r.gone) - 1].from >= r.first {
		pop(&r.gone)
	}
	if r.known > r.first {
		r.known = r.first
	}
}

@(private)
Session_Mark :: struct {
	out, tasks, task_head, peer_tasks, refused, refused_cells, unacked, first, first_head, hurried, said, heard, early: int,
	fills, fills_head:                        [2]int,
	restart_at:                               int,
	fill_gen:                                 u64,
	fill_stale:                               [2]bool,
	head, first_task:                         Task,
	cells:                                    Cells_Frame,
	seq_out, cursor, seq_in, ack_at, rough:   u64,
	ack_prior:                                type_of(Session{}.ack_prior),
	judged:                                   u64,
	fault:                                    Fault,
	closing, ready, settled, told, missed:    bool,
	scanned, last, made:                      u64,
	marks_rosters, part:                      int,
}

@(private)
session_mark :: proc(s: ^Session) -> (m: Session_Mark) {
	m = {
		out       = len(s.out),
		scanned   = s.marks.scanned,
		last      = s.marks.last,
		made      = session_made(s),
		marks_rosters = len(s.marks.rosters),
		part      = len(s.part),
		tasks     = len(s.tasks),
		task_head = s.task_head,
		peer_tasks = s.peer_tasks,
		first     = len(s.first),
		first_head = s.first_head,
		hurried   = len(s.hurried),
		said      = len(s.said_names),
		heard     = len(s.heard_names),
		fills     = {len(s.fills[0]), len(s.fills[1])},
		fills_head = s.fills_head,
		restart_at = s.restart_at,
		fill_gen  = s.fill_gen,
		fill_stale = s.fill_stale,
		refused   = len(s.refused),
		refused_cells = len(s.refused_cells),
		unacked   = len(s.unacked),
		early     = len(s.early_held),
		cells     = s.cells,
		seq_out   = s.seq_out,
		cursor    = s.cursor,
		rough     = s.lag.rough,
		seq_in    = s.seq_in,
		ack_at    = s.ack_at,
		ack_prior = s.ack_prior,
		judged    = s.judged,
		fault     = s.fault,
		closing   = s.closing,
		ready     = s.ready,
		settled   = s.settled,
		told      = s.told,
		missed    = s.missed,
	}
	if s.task_head < len(s.tasks) {
		m.head = s.tasks[s.task_head]
	}
	if s.first_head < len(s.first) {
		m.first_task = s.first[s.first_head]
	}
	return
}

@(private)
session_restore :: proc(s: ^Session, m: ^Session_Mark) {
	resize(&s.out, m.out)
	resize(&s.tasks, m.tasks)
	s.task_head = m.task_head
	s.peer_tasks = m.peer_tasks
	resize(&s.first, m.first)
	s.first_head = m.first_head
	if s.first_head < len(s.first) {
		s.first[s.first_head] = m.first_task
	}
	resize(&s.hurried, m.hurried)
	resize(&s.said_names, m.said)
	resize(&s.heard_names, m.heard)
	for which in 0 ..< 2 {
		resize(&s.fills[which], m.fills[which])
	}
	s.fills_head = m.fills_head
	s.restart_at = m.restart_at
	s.fill_stale = m.fill_stale
	if s.fill_gen != m.fill_gen {
		s.fill_stale = {true, true}
	}
	if s.task_head < len(s.tasks) {
		s.tasks[s.task_head] = m.head
	}
	resize(&s.refused, m.refused)
	resize(&s.refused_cells, m.refused_cells)
	resize(&s.unacked, m.unacked)
	if len(s.early_held) > m.early {
		early_free(s, m.early)
	}
	s.cells = m.cells
	s.seq_out, s.cursor, s.seq_in, s.ack_at, s.lag.rough = m.seq_out, m.cursor, m.seq_in, m.ack_at, m.rough
	s.ack_prior, s.judged = m.ack_prior, m.judged
	s.fault, s.closing, s.ready, s.settled, s.told = m.fault, m.closing, m.ready, m.settled, m.told
	s.missed ||= m.missed
	s.marks.scanned, s.marks.last = m.scanned, m.last
	for len(s.marks.held) > s.marks.head && s.marks.held[len(s.marks.held) - 1].at > m.made {
		pop(&s.marks.held)
	}
	s.marks.stamped = min(s.marks.stamped, len(s.marks.held))
	for len(s.marks.took) > 0 && s.marks.took[len(s.marks.took) - 1][0] >= m.made {
		pop(&s.marks.took)
	}
	for len(s.marks.rosters) > m.marks_rosters {
		roster_out_free(s.node, pop(&s.marks.rosters))
	}
	s.part_whole = false
	resize(&s.part, m.part)
}

@(private)
frame_step :: proc(s: ^Session, frame: []byte) -> bool {
	n := s.node
	if !store_lazy(&n.store) {
		if f := session_frame(s, frame); f != .None {
			session_fail(s, f)
		}
		part_done(s)
		return true
	}
	if n.store.replaying || remote_full(n.store.remote) {
		return false
	}
	cells_close(s)
	scan(s)
	m := session_mark(s)
	t := store_begin(&n.store)
	outer := n.current
	n.current = &t
	if outer == nil {
		n.stepping = s
	}
	f := session_frame(s, frame)
	if f != .None {
		session_fail(s, f)
	}
	n.current = outer
	if store_missed(&n.store, &t) {
		store_end(&n.store, &t, false)
		session_restore(s, &m)
		if outer == nil {
			n.stepping = nil
			node_after_step(n)
		}
		return false
	}
	store_end(&n.store, &t, true)
	part_done(s)
	if outer == nil {
		n.stepping = nil
		node_after_step(n)
	}
	return true
}

step_consume :: proc(n: ^Node) {
	if n.current != nil {
		n.current.missed = store_misses(&n.store)
	}
}

@(private)
unit_step :: proc(s: ^Session, unit: proc(s: ^Session, t: ^Task), t: ^Task = nil) -> bool {
	n := s.node
	if !store_lazy(&n.store) {
		unit(s, t)
		return true
	}
	if n.store.replaying {
		return false
	}
	cells_close(s)
	scan(s)
	m := session_mark(s)
	step := store_begin(&n.store)
	unit(s, t)
	if store_missed(&n.store, &step) {
		store_end(&n.store, &step, false)
		session_restore(s, &m)
		return false
	}
	store_end(&n.store, &step, true)
	return true
}

node_retry :: proc(n: ^Node) -> (waiting: bool) {
	if !store_lazy(&n.store) {
		return false
	}
	n.store.more = false
	if store_work(&n.store) || sweep_work(n) {
		return true
	}
	for i := 0; i < len(n.sessions); i += 1 {
		s := n.sessions[i]
		if s.stalled && !s.busy {
			session_input(s, nil)
			waiting ||= s.stalled && !s.early
		}
	}
	return
}

@(private)
store_work :: proc(s: ^Store) -> (waiting: bool) {
	if s.replaying {
		return replay_steps(s)
	}
	for {
		if len(s.dropped) > 0 {
			t := store_begin(s)
			for seg in s.dropped {
				tree_delete(s, &s.waste, {0, 0, 0, 0, seg})
			}
			if store_missed(s, &t) {
				store_end(s, &t, false)
				return true
			}
			store_end(s, &t, true)
			clear(&s.dropped)
		}
		if s.repair.root != 0 && repair_steps(s) {
			return true
		}
		if evac_steps(s) {
			return true
		}
		if len(s.dropped) == 0 {
			return false
		}
	}
}

SWEEP_STEP :: 2048

@(private)
sweep_work :: proc(n: ^Node) -> (waiting: bool) {
	w := &n.sweep
	for len(w.plans) > 0 {
		at, cursor, started, swept := w.at, w.cursor, w.started, w.swept
		t := store_begin(&n.store)
		done := sweep_step(n, nil, SWEEP_STEP)
		if store_missed(&n.store, &t) {
			store_end(&n.store, &t, false)
			w.at, w.cursor, w.started, w.swept = at, cursor, started, swept
			return true
		}
		store_end(&n.store, &t, true)
		if done {
			n.serial = w.serial
			if w.swept {
				for s in n.sessions {
					s.recompare ||= s.ready
				}
			}
			sweep_reset(w)
		}
	}
	return false
}

EVAC_STEP :: 64 << 10

@(private)
Evacuation :: struct {
	seg:      u64,
	active:   bool,
	pos:      int,
	damaged:  bool,
	scanning: bool,
	cursor:   Key,
}

@(private)
evac_steps :: proc(s: ^Store) -> (waiting: bool) {
	for {
		if s.failed {
			return false
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		e := &s.evac
		if !e.active {
			if len(s.evacuated) > 0 {
				return false
			}
			t := store_begin(s)
			seg, found, gone := evac_victim(s)
			if store_missed(s, &t) {
				store_end(s, &t, false)
				return true
			}
			store_end(s, &t, true)
			if !found {
				return false
			}
			if gone {
				s.disk.log_drop(s.disk.data, seg)
				append(&s.dropped, seg)
				continue
			}
			e^ = {seg = seg, active = true}
		}
		saved := e^
		t := store_begin(s)
		finished := evac_scan_step(s) if e.scanning else evac_step(s)
		if finished {
			waste_gone(s, e.seg)
		}
		if store_missed(s, &t) {
			store_end(s, &t, false)
			s.evac = saved
			return true
		}
		store_end(s, &t, true)
		if finished {
			append(&s.evacuated, e.seg)
			e^ = {}
		}
		if s.failed {
			return false
		}
	}
}

@(private)
evac_victim :: proc(s: ^Store) -> (seg: u64, ok: bool, gone: bool) {
	scan := tree_scan(s, s.waste, KEY_MIN, KEY_MAX)
	worst: u64
	for leaf in tree_next(&scan) {
		if slice.contains(s.dropped[:], leaf.key[4]) {
			continue
		}
		if leaf.val[1] == WASTE_GONE && s.remote == nil {
			return leaf.key[4], true, true
		}
		if s.remote != nil && (leaf.key[4] + 1) * SEGMENT > s.remote.uploaded {
			continue
		}
		if leaf.val[0] >= SEGMENT / 2 && leaf.key[4] != store_tail(s) / SEGMENT && leaf.val[0] > worst {
			worst, seg, ok = leaf.val[0], leaf.key[4], true
		}
	}
	return
}

@(private)
evac_step :: proc(s: ^Store) -> bool {
	e := &s.evac
	base := e.seg * SEGMENT
	sized, failed := log_size(s.disk, base, SEGMENT)
	if failed {
		s.failed = true
		return false
	}
	size := int(sized)
	if e.pos >= size {
		return evac_end(s, size)
	}
	window := min(size - e.pos, EVAC_STEP)
	head: [RECORD_HEAD]byte
	if size - e.pos >= RECORD_HEAD {
		switch s.disk.log_read(s.disk.data, base + u64(e.pos), head[:]) {
		case .Read:
			if want := int(get_u32(head[:])); want > 0 && want <= MAX_RECORD && RECORD_HEAD + want <= size - e.pos {
				window = max(window, RECORD_HEAD + want)
			}
		case .Absent:
		case .Failed:
			s.failed = true
			return false
		}
	}
	part := make([]byte, window, context.temp_allocator)
	if read := s.disk.log_read(s.disk.data, base + u64(e.pos), part); read != .Read {
		if read == .Failed || !step_doubtful(s) {
			s.failed = true
		}
		return false
	}
	pos := 0
	for pos < len(part) {
		n := record_at(part[pos:])
		if n == 0 {
			if !e.damaged && len(part) - pos == RECORD_HEAD && e.pos + pos + RECORD_HEAD == size && get_u64(part[pos:]) == ROLLED {
				e.pos = size
				return evac_end(s, size)
			}
			if len(part) < size - e.pos {
				if pos + RECORD_HEAD > len(part) {
					break
				}
				if want := int(get_u32(part[pos:])); want > 0 && want <= MAX_RECORD && pos + RECORD_HEAD + want > len(part) && e.pos + pos + RECORD_HEAD + want <= size {
					break
				}
			}
			e.damaged = true
			pos += 1
			continue
		}
		if !relocate(s, base + u64(e.pos + pos + RECORD_HEAD), part[pos + RECORD_HEAD:][:n]) {
			return false
		}
		pos += RECORD_HEAD + n
	}
	e.pos += pos
	return e.pos >= size && evac_end(s, size)
}

@(private)
evac_end :: proc(s: ^Store, size: int) -> bool {
	e := &s.evac
	if !e.damaged && size >= SEGMENT - RECORD_HEAD {
		return true
	}
	if !e.damaged && size >= RECORD_HEAD {
		mark: [RECORD_HEAD]byte
		if e.pos == size {
			switch s.disk.log_read(s.disk.data, e.seg * SEGMENT + u64(size - RECORD_HEAD), mark[:]) {
			case .Read:
				if get_u64(mark[:]) == ROLLED {
					return true
				}
			case .Absent:
			case .Failed:
				s.failed = true
				return false
			}
		}
	}
	if s.remote != nil {
		if !step_doubtful(s) {
			s.failed = true
		}
		return false
	}
	e.scanning, e.cursor = true, KEY_MIN
	return false
}

@(private)
evac_scan_step :: proc(s: ^Store) -> bool {
	e := &s.evac
	lost := make([dynamic]Leaf, context.temp_allocator)
	scan := tree_scan(s, s.cells, e.cursor, KEY_MAX)
	seen := 0
	for leaf in tree_next(&scan) {
		if seen == SWEEP_STEP {
			e.cursor = leaf.key
			forget(s, lost[:])
			return false
		}
		seen += 1
		if place_unpack(leaf.val).off / SEGMENT == e.seg {
			append(&lost, leaf)
		}
	}
	forget(s, lost[:])
	voids_lose(s, KEY_MIN, KEY_MAX, e.seg)
	return true
}

REPAIR_STEP :: 4096

@(private)
repair_steps :: proc(s: ^Store) -> (waiting: bool) {
	for s.repair.root != 0 {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		t := store_begin(s)
		cursor := s.repair_at
		if cursor == {} {
			clear(&s.repair_added)
		}
		stale := make([dynamic]Key, context.temp_allocator)
		scan := tree_scan(s, s.shelf, cursor, KEY_MAX)
		done := true
		seen := 0
		for leaf in tree_next(&scan) {
			if seen == REPAIR_STEP {
				cursor, done = leaf.key, false
				break
			}
			seen += 1
			row := key_row(leaf.key)
			if _, ok := tree_get(s, s.repair, {row[0], row[1], 0, 0, 0}); ok {
				places := row_places(s, row)
				if !slice.contains(places.keys[:places.count], leaf.key) {
					append(&stale, leaf.key)
				}
			}
		}
		for k in stale {
			tree_delete(s, &s.shelf, k)
		}
		if done {
			rows := make([dynamic]Key, context.temp_allocator)
			all := tree_scan(s, s.repair, KEY_MIN, KEY_MAX)
			for leaf in tree_next(&all) {
				if !slice.contains(s.repair_added[:], key_row(leaf.key)) {
					append(&rows, leaf.key)
				}
			}
			for k in rows {
				tree_delete(s, &s.repair, k)
			}
		}
		if store_missed(s, &t) {
			store_end(s, &t, false)
			return true
		}
		store_end(s, &t, true)
		s.repair_at = cursor if !done else {}
		if done {
			clear(&s.repair_added)
		}
	}
	return false
}

REPLAY_AHEAD :: 256

@(private)
replay_steps :: proc(s: ^Store) -> (waiting: bool) {
	WINDOW :: 1 << 20
	end, known := s.disk.log_end(s.disk.data)
	if !known {
		s.failed = true
		return false
	}
	for s.replay_at < end {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		next_seg := (s.replay_at / SEGMENT + 1) * SEGMENT
		sized, failed := log_size(s.disk, s.replay_at, min(end, next_seg) - s.replay_at)
		if failed {
			s.failed = true
			return false
		}
		limit := int(sized)
		if limit == 0 {
			s.replay_at = next_seg
			continue
		}
		size := min(limit, WINDOW)
		head: [RECORD_HEAD]byte
		if limit >= RECORD_HEAD {
			switch s.disk.log_read(s.disk.data, s.replay_at, head[:]) {
			case .Read:
				if want := int(get_u32(head[:])); want > 0 && want <= MAX_RECORD && RECORD_HEAD + want <= limit {
					size = max(size, RECORD_HEAD + want)
				}
			case .Absent:
			case .Failed:
				s.failed = true
				return false
			}
		}
		part := make([]byte, size, context.temp_allocator)
		if s.disk.log_read(s.disk.data, s.replay_at, part) != .Read {
			s.failed = true
			return false
		}
		missed: Step
		missed_at: u64
		ahead := 0
		pos := 0
		scan: for pos < size {
			n := record_at(part[pos:])
			if n == 0 {
				if size < limit {
					if pos + RECORD_HEAD > size {
						break scan
					}
					if want := int(get_u32(part[pos:])); want > 0 && want <= MAX_RECORD && pos + RECORD_HEAD + want > size && pos + RECORD_HEAD + want <= limit {
						break scan
					}
				}
				pos += 1
				continue
			}
			at := s.replay_at + u64(pos)
			if missed.active {
				replay_record(s, at, part[pos + RECORD_HEAD:][:n])
				pos += RECORD_HEAD + n
				if ahead += 1; ahead < REPLAY_AHEAD {
					continue
				}
				break scan
			}
			if s.remote != nil && (len(s.dirty) > CHECKPOINT_HARD || (len(s.dirty) > CHECKPOINT_DIRTY && s.remote.inflight == nil)) {
				s.replay_at = at
				s.more = s.remote.inflight == nil
				return true
			}
			t := store_begin(s)
			replay_record(s, at, part[pos + RECORD_HEAD:][:n])
			if store_missed(s, &t) {
				missed, missed_at = t, at
				pos += RECORD_HEAD + n
				continue
			}
			store_end(s, &t, true)
			pos += RECORD_HEAD + n
			s.replay_tail = at + u64(RECORD_HEAD + n)
		}
		if missed.active {
			store_end(s, &missed, false)
			s.replay_at = missed_at
			return true
		}
		if pos >= size && size == limit && size >= RECORD_HEAD && s.replay_tail + RECORD_HEAD <= s.replay_at + u64(size) && rolled(part[size - RECORD_HEAD:size]) {
			s.replay_tail = max(s.replay_tail, next_seg)
		}
		s.replay_at += u64(pos)
		if pos == limit {
			s.replay_at = next_seg if s.replay_at < end else s.replay_at
		}
	}
	if s.replay_tail < end {
		s.disk.log_truncate(s.disk.data, s.replay_tail)
	}
	ring_clear(&s.events)
	s.buf_base = s.replay_tail
	s.synced = s.checkpoint
	s.replaying = false
	return false
}
