#+build !js
package zsp

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"

@(private)
Sim_Node :: struct {
	node:   Node,
	disk:   Memory_Disk,
	keys:   Keyring,
	secret: Key32,
	relay:  bool,
	full:   bool,
	slow:   ^Slow_Disk,
	remote: ^Remote_Store,
	missed: int,
	roster, roster_old, kept: []byte,
	skew:   i64,
	ui:     ^Session,
	relayed: [dynamic]Sim_Relayed,
	bare:   bool,
}

@(private)
Sim_Relayed :: struct {
	device: Key32,
	session: ^Session,
	mine:   bool,
	via:    u32,
}

@(private)
sim_relayed_find :: proc(x: ^Sim_Node, device: Key32, mine: bool) -> ^Sim_Relayed {
	for &r in x.relayed {
		if r.device == device && r.mine == mine {
			return &r
		}
	}
	return nil
}

@(private)
sim_relay_with :: proc(x: ^Sim_Node, device: Key32) -> u32 {
	for s in x.node.sessions {
		if s.ready && s.peer_relay && !s.closing && slice.contains(s.online[:], device) {
			return s.id
		}
	}
	return max(u32)
}

@(private)
sim_relayed_pump :: proc(s: ^Sim) -> (busy: bool) {
	for x in s.nodes {
		for i := len(x.relayed) - 1; i >= 0; i -= 1 {
			r := &x.relayed[i]
			if node_session(&x.node, r.via) == nil {
				r.via = sim_relay_with(x, r.device)
			}
			if r.via == max(u32) || r.session.closing {
				session_close(r.session)
				unordered_remove(&x.relayed, i)
				busy = true
				continue
			}
			out := session_output(r.session)
			if len(out) == 0 {
				continue
			}
			n := min(len(out), 8192)
			blob := make([]byte, n + 1, context.temp_allocator)
			blob[0] = 0 if r.mine else 1
			copy(blob[1:], out[:n])
			if node_post_link(&x.node, r.via, r.device, blob) {
				session_sent(r.session, n)
				busy = true
			}
		}
	}
	return
}

@(private)
Sim_Storage :: enum u8 {
	Quick,
	Slow,
	Remote,
}

@(private)
Sim_Link :: struct {
	a, b:   ^Session,
	an, bn: int,
	lanes:  ^Sim_Lanes,
}

@(private)
Sim_Lanes :: struct {
	ends:    [2]Sim_Lane_End,
	moved:   [2]u64,
	flight:  [2][dynamic]Sim_Chunk,
	opened:  int,
}

@(private)
Sim_Lane_End :: struct {
	lanes: ^Sim_Lanes,
	side:  int,
	next:  u64,
}

@(private)
Sim_Chunk :: struct {
	id:      u64,
	urgency: u8,
	after:   u64,
	bytes:   []byte,
	end:     bool,
}

@(private)
Sim :: struct {
	t:      ^testing.T,
	nodes:  [dynamic]^Sim_Node,
	links:  [dynamic]Sim_Link,
	space:  Key32,
	roster: []byte,
	root:   Key32,
	now:    u64,
	rows:   [dynamic]Id,
	ring:   int,
	bytes:  int,
	lazy:   Sim_Storage,
	lanes:  bool,
	forge:  bool,
	denied: bool,
}

@(private)
sim_init :: proc(t: ^testing.T, s: ^Sim, full, partial, relays, ring: int, first := false) {
	s.t = t
	s.now = 1_700_000_000_000
	s.ring = ring
	root, space := test_root()
	s.space = space
	s.root = root
	admin: Keyring
	defer keyring_destroy(&admin)
	none: Roster
	d := draft_from(&none, 100)
	d.random = sim_random
	home := draft_scope(&d)
	shown := draft_scope(&d, {.Signed})
	for i in 0 ..< full + partial + relays {
		x := new(Sim_Node)
		for &b in x.secret {
			b = byte(rand.uint32())
		}
		keyring_init(&x.keys, x.secret)
		x.relay = i >= full + partial
		x.full = i < full || x.relay
		if x.relay && s.lazy == .Slow {
			x.slow = new(Slow_Disk)
			x.slow.stingy = true
		}
		if x.relay && s.lazy == .Remote {
			x.remote = new(Remote_Store)
			x.remote.host.fail = 6
			x.remote.host.stingy = true
		}
		x.skew = rand.int63_max(600_000) - 300_000
		append(&s.nodes, x)
		if !x.relay {
			m := draft_grant(&d, x.keys.device, x.keys.signer, home, {.Write, .Call})
			m.owner, m.admin = i == 0, i == 1
			draft_grant(&d, x.keys.device, x.keys.signer, shown, {.Write} if i < 2 else {.Read})
		}
	}
	ok: bool
	s.roster, ok = roster_sign(&admin, root, &d)
	assert(ok)
	if first {
		was := s.roster
		s.roster = test_first(was, root)
		delete(was)
	}
	for x in s.nodes {
		sim_boot(s, x)
	}
}

@(private)
sim_boot :: proc(s: ^Sim, x: ^Sim_Node) {
	disk := slow_disk(x.slow) if x.slow != nil else memory_disk(&x.disk)
	if x.remote != nil {
		assert(remote_open(&x.remote.remote, model_host(&x.remote.host), 8, 2))
		x.node.store.remote = &x.remote.remote
		disk = remote_disk(&x.remote.remote)
	}
	assert(node_init(&x.node, disk, s.space, nil if x.relay else &x.keys, x.full, s.ring, x.roster))
	if x.slow != nil {
		x.slow.store = &x.node.store
	}
	if x.remote != nil {
		x.remote.remote.store = &x.node.store
	}
	x.node.host.random = proc(_: rawptr, into: []byte) {
		sim_random(into)
	}
	x.node.host.authenticate = proc(_: rawptr, s: ^Session, credential: []byte) {
		if s.role != .Open {
			session_accept(s)
		} else if string(credential) == "let me in" {
			session_accept(s, {{0, {.Read, .Write, .Call}, 0, nil}})
		} else if strings.has_prefix(string(credential), "as ") {
			session_accept(s, {{0, {.Read, .Write, .Call}, 0, nil}}, string(credential[3:]))
		} else {
			session_refuse(s)
		}
	}
	x.node.now = sim_now(s, x)
	if !x.full {
		node_keep(&x.node, {age = 300, bytes = 3000})
	}
	if x.roster != nil {
		assert(node_resume(&x.node, x.roster_old, x.roster) && !x.node.failed)
	} else if !x.relay && !x.bare {
		assert(node_adopt(&x.node, s.roster))
	}
	x.node.host.data = x
	if !x.relay {
		x.node.host.reach = proc(data: rawptr, device: Key32) -> ^Session {
			x := (^Sim_Node)(data)
			if r := sim_relayed_find(x, device, true); r != nil {
				return r.session
			}
			via := sim_relay_with(x, device)
			if via == max(u32) {
				return nil
			}
			session := session_open(&x.node, .Calls, true, device)
			append(&x.relayed, Sim_Relayed{device, session, true, via})
			return session
		}
		x.node.host.link = proc(data: rawptr, relay: u32, from: Key32, packet: []byte) {
			x := (^Sim_Node)(data)
			if len(packet) == 0 {
				return
			}
			mine := packet[0] == 1
			r := sim_relayed_find(x, from, mine)
			if r == nil {
				if mine {
					return
				}
				append(&x.relayed, Sim_Relayed{from, session_open(&x.node, .Calls, false, from), false, relay})
				r = &x.relayed[len(x.relayed) - 1]
			}
			r.via = relay
			session_input(r.session, packet[1:])
		}
	}
	x.node.host.save = proc(data: rawptr, _: u64, roster, keys: []byte) -> Save {
		x := (^Sim_Node)(data)
		delete(x.roster_old)
		x.roster_old = x.roster
		x.roster = slice.clone(roster)
		if keys != nil {
			delete(x.kept)
			x.kept = slice.clone(keys)
		}
		return .Kept
	}
}

@(private)
sim_random :: proc(into: []byte) {
	for &b in into {
		b = byte(rand.uint32())
	}
}

@(private)
sim_now :: proc(s: ^Sim, x: ^Sim_Node) -> u64 {
	return u64(i64(s.now) + x.skew)
}

@(private)
sim_rotate :: proc(s: ^Sim, restore := false) {
	x := s.nodes[0] if restore || len(s.nodes) < 2 || s.nodes[1].relay else s.nodes[rand.int_max(2)]
	x.node.now = sim_now(s, x)
	d := node_draft(&x.node)
	d.random = sim_random
	who := s.nodes[1 + rand.int_max(len(s.nodes) - 1)]
	switch r := rand.int_max(6); {
	case restore:
		for y, i in s.nodes {
			if !y.relay {
				draft_grant(&d, y.keys.device, y.keys.signer, 1, {.Write, .Call})
				draft_grant(&d, y.keys.device, y.keys.signer, 2, {.Write} if i < 2 else {.Read})
				for z in d.scopes[2:] {
					draft_grant(&d, y.keys.device, y.keys.signer, z.id, {.Write})
				}
			}
		}
	case r < 2:
		d.scopes[rand.int_max(2)].rotate = true
	case r == 2 && !who.relay:
		draft_grant(&d, who.keys.device, who.keys.signer, 2, {.Read})
	case r == 3 && !who.relay:
		draft_grant(&d, who.keys.device, who.keys.signer, 2, {.Write})
	case r == 4 && !who.relay:
		draft_revoke(&d, who.keys.device, 1)
	case r == 5 && len(d.scopes) < 4:
		id := draft_scope(&d)
		for y in s.nodes {
			if !y.relay {
				draft_grant(&d, y.keys.device, y.keys.signer, id, {.Write})
			}
		}
	case !who.relay:
		draft_grant(&d, who.keys.device, who.keys.signer, 1, {.Write, .Call})
	}
	root: Maybe(Key32)
	if x == s.nodes[0] {
		root = s.root
	}
	bytes, ok := roster_sign(&x.keys, root, &d)
	defer delete(bytes)
	testing.expect(s.t, ok || x != s.nodes[0])
	if ok {
		testing.expect(s.t, node_adopt(&x.node, bytes))
	}
}

@(private)
sim_destroy :: proc(s: ^Sim) {
	for len(s.links) > 0 {
		sim_cut(s, 0)
	}
	for x in s.nodes {
		for r in x.relayed {
			session_close(r.session)
		}
		delete(x.relayed)
		node_destroy(&x.node)
		keyring_destroy(&x.keys)
		memory_disk_destroy(&x.disk)
		if x.slow != nil {
			slow_disk_destroy(x.slow)
			free(x.slow)
		}
		if x.remote != nil {
			remote_close(&x.remote.remote)
			model_host_destroy(&x.remote.host)
			free(x.remote)
		}
		delete(x.roster)
		delete(x.roster_old)
		delete(x.kept)
		free(x)
	}
	delete(s.nodes)
	delete(s.links)
	delete(s.roster)
	delete(s.rows)
}

@(private)
sim_link :: proc(s: ^Sim, a, b: int) {
	for l in s.links {
		if (l.an == a && l.bn == b) || (l.an == b && l.bn == a) {
			return
		}
	}
	x, y := s.nodes[a], s.nodes[b]
	l := Sim_Link {
		session_open(&x.node, .Peer, true, x25519_public(y.secret), relay = y.relay),
		session_open(&y.node, .Peer, false, x25519_public(x.secret)),
		a,
		b,
		nil,
	}
	if s.lanes && !x.relay && !y.relay {
		l.lanes = new(Sim_Lanes)
		for &e, i in l.lanes.ends {
			e = {l.lanes, i, u64(2 if i == 0 else 1)}
			session := l.a if i == 0 else l.b
			session.lane_data = &e
			session.lane_open = proc(data: rawptr, urgency: u8, after: u64) -> (id: u64, ok: bool) {
				e := (^Sim_Lane_End)(data)
				id = e.next
				e.next += 2
				e.lanes.opened += 1
				return id, true
			}
		}
	}
	append(&s.links, l)
}

@(private)
sim_lanes :: proc(s: ^Sim, l: ^Sim_Lanes, from, to: ^Session, way: int) -> (busy: bool) {
	lanes := session_lanes(from)
	for i := 0; i < len(lanes); i += 1 {
		lane := lanes[i]
		if out := session_lane_output(from, lane); len(out) > 0 {
			n := len(out) if rand.int_max(2) == 0 else 1 + rand.int_max(len(out))
			append(&l.flight[way], Sim_Chunk{lane.id, lane.urgency, lane.after, slice.clone(out[:n]), false})
			session_lane_sent(from, lane, n)
			busy = true
		}
		if session_lane_done(from, lane) {
			append(&l.flight[way], Sim_Chunk{id = lane.id, after = lane.after, end = true})
			session_lane_closed(from, lane)
			lanes = session_lanes(from)
			i -= 1
			busy = true
		}
	}
	flight := &l.flight[way]
	for _ in 0 ..< len(flight) {
		i := rand.int_max(len(flight))
		c := flight[i]
		first := true
		for j in 0 ..< i {
			first &&= flight[j].id != c.id
		}
		if !first || l.moved[way] < c.after {
			continue
		}
		ordered_remove(flight, i)
		if c.end {
			session_lane_heard(to, c.id, false)
		} else {
			if !testing.expectf(s.t, session_lane_input(to, c.id, c.urgency, c.bytes), "lane input failed: %v", to.fault) {
				testing.fail_now(s.t, "a lane failed")
			}
			delete(c.bytes)
		}
		busy = true
	}
	return
}

@(private)
sim_cut :: proc(s: ^Sim, i: int) {
	l := s.links[i]
	unordered_remove(&s.links, i)
	session_close(l.a)
	session_close(l.b)
	if l.lanes != nil {
		for f in l.lanes.flight {
			for c in f {
				delete(c.bytes)
			}
			delete(f)
		}
		free(l.lanes)
	}
}

@(private)
sim_pass :: proc(s: ^Sim, from, to: ^Session, lanes: ^Sim_Lanes = nil, way := 0) -> bool {
	out := session_output(from)
	busy := false
	if lanes != nil {
		busy = sim_lanes(s, lanes, from, to, way)
	}
	if len(out) == 0 {
		return busy
	}
	n := 1 + rand.int_max(len(out))
	if rand.int_max(3) > 0 {
		n = len(out)
	}
	n = min(n, session_handable(from))
	if n <= 0 {
		return busy
	}
	copied := make([]byte, n)
	defer delete(copied)
	copy(copied, out)
	session_sent(from, n)
	s.bytes += n
	if lanes != nil {
		lanes.moved[way] += u64(n)
	}
	ok := session_input(to, copied)
	if !ok && s.denied && (to.fault == .Denied || from.fault == .Denied) {
		return true
	}
	if !testing.expectf(s.t, ok, "session failed: %v", to.fault) {
		testing.fail_now(s.t, "a session failed")
	}
	return true
}

@(private)
sim_settle :: proc(s: ^Sim) {
	for round := 0; ; round += 1 {
		busy := false
		for x in s.nodes {
			if x.remote != nil {
				answered := model_tick(&x.remote.host, &x.remote.remote, 1 << 20)
				waiting := node_retry(&x.node)
				waiting = remote_work(&x.remote.remote) || waiting
				busy |= waiting || answered > 0
			}
			if x.slow != nil {
				if rand.int_max(4) == 0 {
					slow_evict(x.slow, 64)
				}
				fetched := slow_fetch(x.slow, all = true)
				waiting := node_retry(&x.node)
				busy |= fetched > 0 || waiting
			}
		}
		for l in s.links {
			busy |= sim_pass(s, l.a, l.b, l.lanes, 0)
			busy |= sim_pass(s, l.b, l.a, l.lanes, 1)
		}
		busy |= sim_relayed_pump(s)
		for x in s.nodes {
			if x.remote != nil {
				remote_ops(&x.remote.remote)
				remote_rest(&x.remote.remote)
				busy |= len(x.remote.host.ops) > 0
			}
			if x.slow != nil {
				busy |= len(x.slow.want_pages) + len(x.slow.want_blocks) > 0
			}
			if store_unsynced(&x.node.store) {
				node_sync(&x.node)
				busy = true
			}
			if x.ui != nil {
				out := len(session_output(x.ui))
				session_sent(x.ui, out)
				busy |= out > 0
			}
		}
		if !busy {
			return
		}
		if round > 20_000 {
			for x, i in s.nodes {
				if x.remote != nil {
					r := &x.remote.remote
					stalled := 0
					for ss in x.node.sessions {
						stalled += int(ss.stalled)
					}
					testing.expectf(s.t, false, "relay %d: replaying %v stalled %d inflight %v acc %d/%d entry %v gc %v slot %d/%d asked %v hints %d dirty %d failed %v unguarded %d evac %v sweep %d repair %v",
						i, x.node.store.replaying, stalled, r.inflight != nil, r.accounted, len(x.node.store.pending), r.entry, r.gc.active, r.gc.slot, r.gc.total, r.gc.asked, len(r.gc.hints), len(x.node.store.dirty), x.node.failed, r.unguarded, x.node.store.evac, len(x.node.sweep.plans), x.node.store.repair.root)
				}
			}
			testing.fail_now(s.t, "network never settles")
		}
	}
}

@(private)
sim_write :: proc(s: ^Sim, x: ^Sim_Node) {
	s.now += u64(rand.int_max(30))
	x.node.now = sim_now(s, x)
	body := make([]byte, 24 + rand.int_max(200), context.temp_allocator)
	for &b in body {
		b = byte(rand.uint32())
	}
	scope := Scope(1 + rand.int_max(9) / 4)
	if !node_may_write(&x.node, scope) {
		scope = 1
	}
	if !node_may_write(&x.node, scope) {
		return
	}
	put_u64(body, u64(scope) << 32 | u64(1 + rand.int_max(6)))
	put_u64(body[8:], 77)
	put_u64(body[16:], u64(rand.int_max(1000)))
	place := Cell{kind = .Place, slot = PLACE + Slot(rand.int_max(2)), body = body[:24]}
	value := Cell{kind = .Value, slot = DATA + Slot(rand.int_max(3)), body = body[24:]}
	piece := Cell{kind = .Piece, slot = DATA + 9, body = body[24:]}
	cells := make([dynamic]Cell, context.temp_allocator)
	if len(s.rows) == 0 || rand.int_max(3) == 0 {
		append(&s.rows, node_id(&x.node, scope))
		append(&cells, place, value)
		for &c in cells {
			c.row = s.rows[len(s.rows) - 1]
		}
	} else {
		row := rand.choice(s.rows[:])
		if row_places(&x.node.store, row).count == 0 || !node_may_write(&x.node, row_scope(row)) {
			return
		}
		put_u64(body, u64(row_scope(row)) << 32 | u64(1 + rand.int_max(6)))
		switch r := rand.int_max(20); {
		case r == 0:
			append(&cells, Cell{kind = .Grave, slot = GRAVE})
		case r < 5:
			append(&cells, place)
		case r < 12:
			append(&cells, value)
		case r == 12:
			info := roster_scope(&x.node.roster, row_scope(row))
			signed := info != nil && .Signed in info.flags
			me, has_me := author_index(&x.keys, &x.node.roster)
			some := make([dynamic]Cell, context.temp_allocator)
			scan := row_scan(&x.node.store, row, DATA + 9, DATA + 9)
			for old in row_next(&x.node.store, &scan) {
				if old.kind != .Piece && old.kind != .Bundle {
					continue
				}
				if signed {
					if !has_me {
						continue
					}
					rd := Reader{buf = old.body, pos = clear_size(old.kind, old.body)}
					if read_varint(&rd) != me {
						continue
					}
				}
				open := old
				by: By
				if cell_open(&x.keys, &x.node.roster, &open, &by) && (!signed || len(by.as) == 0) {
					append(&some, open)
				}
			}
			if len(some) == 0 {
				return
			}
			bundled := text_bundle(some[:], context.temp_allocator)
			if len(bundled.body) > MAX_OPEN || !bundle_body_valid(bundled.body) {
				return
			}
			append(&cells, Cell{kind = .Bundle, slot = DATA + 9, body = bundled.body})
		case:
			append(&cells, piece)
		}
		for &c in cells {
			c.row = row
		}
	}
	for &c in cells {
		c.stamp = node_stamp_row(&x.node, c.row)
	}
	testing.expect(s.t, node_write(&x.node, cells[:]))
}

@(private)
sim_fetch_all :: proc(s: ^Sim, x: ^Sim_Node) {
	st := &x.node.store
	for tries := 0; ; tries += 1 {
		t := store_begin(st)
		_ = census(st, shelved = true, reader = s.nodes[0])
		scan := tree_scan(st, st.shelf, KEY_MIN, KEY_MAX)
		for _ in tree_next(&scan) {}
		cells := tree_scan(st, st.cells, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&cells) {
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			_, at := cell_unkey(leaf)
			_ = log_bytes(st, at.off, at.len)
		}
		if !store_missed(st, &t) {
			store_end(st, &t, true)
			return
		}
		store_end(st, &t, false)
		remote_ops(&x.remote.remote)
		model_tick(&x.remote.host, &x.remote.remote, 1 << 20)
		if tries > 10_000 {
			testing.fail_now(s.t, "a relay never has what it keeps")
		}
	}
}

@(private)
sim_check :: proc(s: ^Sim, looked := false) {
	want: Maybe(Census)
	for x in s.nodes {
		if x.remote != nil {
			testing.expectf(s.t, x.remote.remote.unguarded == 0, "a relay read %d times what it did not have, outside a step", x.remote.remote.unguarded)
			sim_fetch_all(s, x)
		}
		if x.slow != nil {
			testing.expectf(s.t, x.slow.unguarded == 0, "a relay read %d times what it did not have, outside a step", x.slow.unguarded)
			x.slow.all = true
		}
	}
	defer for x in s.nodes {
		if x.slow != nil {
			x.slow.all = false
		}
	}
	for x, i in s.nodes {
		testing.expectf(s.t, !x.node.failed && x.node.roster.serial == s.nodes[0].node.roster.serial, "node %d missed a roster, or failed", i)
		scan := tree_scan(&x.node, x.node.cells, KEY_MIN, KEY_MAX)
		for leaf in tree_next(&scan) {
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			c, at := cell_unkey(leaf)
			c.body = log_bytes(&x.node.store, at.off, at.len)
			sound := cell_valid(&c) && (cell_authentic(&x.node.roster, &c) if i == 0 else cell_lawful(&x.node.roster, &c))
			sound &&= (x.relay || (cell_open(&x.keys, &x.node.roster, &c) && (c.kind != .Bundle || bundle_body_valid(c.body))))
			testing.expectf(s.t, sound, "node %d holds what nobody may", i)
		}
		if !x.full && !looked {
			scan = tree_scan(&x.node, x.node.cells, KEY_MIN, KEY_MAX)
			for leaf in tree_next(&scan) {
				runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
				c, at := cell_unkey(leaf)
				c.body = log_bytes(&x.node.store, at.off, at.len)
				news := store_news(&s.nodes[0].node.store, c.row, c.slot, c.kind, c.stamp, c.body)
				testing.expectf(s.t, !news, "node %d kept %v to itself", i, c)
			}
			continue
		}
		check_shelf(s.t, &x.node.store)
		got := census(&x.node.store, shelved = true, reader = s.nodes[0])
		w, have := want.?
		if !have {
			want = got
			continue
		}
		testing.expectf(s.t, got == w, "node %d differs: %v %v", i, got, w)
	}
}

@(private)
sim_look :: proc(s: ^Sim) {
	lookers := make([dynamic]^Session, context.temp_allocator)
	for x in s.nodes {
		if !x.full {
			ui := sim_client(s, x)
			for info in x.node.roster.scopes {
				sim_watch(ui, u64(info.id), scope_lo(info.id), scope_hi(info.id), 0, {data = true, known = true})
			}
			append(&lookers, ui)
		}
	}
	sim_settle(s)
	sim_check(s, looked = true)
	for ui in lookers {
		session_close(ui)
	}
	for x in s.nodes {
		testing.expect(s.t, x.full || x.node.outbox.root == 0)
		testing.expect(s.t, x.relay || len(x.keys.before) == 0)
	}
	sim_settle(s)
}

@(private)
sim_chaos :: proc(s: ^Sim, steps: int) {
	n := len(s.nodes)
	for _ in 0 ..< steps {
		if s.forge && rand.int_max(25) == 0 {
			sim_forge(s)
			free_all(context.temp_allocator)
			continue
		}
		switch r := rand.int_max(100); {
		case r < 40:
			x := rand.choice(s.nodes[:])
			if !x.relay {
				sim_write(s, x)
			}
		case r < 46:
			a, b := rand.int_max(n), rand.int_max(n)
			if a != b && !s.nodes[a].relay && (s.nodes[b].relay || s.nodes[b].full) {
				sim_link(s, a, b)
			}
		case r < 49:
			if len(s.links) > 0 {
				sim_cut(s, rand.int_max(len(s.links)))
			}
		case r < 50 && rand.int_max(4) == 0:
			sim_rotate(s)
		case r >= 95 && rand.int_max(2) == 0:
			if x := rand.choice(s.nodes[:]); !x.full {
				if x.ui == nil {
					x.ui = sim_client(s, x)
				}
				id := u64(1 + rand.int_max(4))
				if rand.int_max(3) == 0 {
					f: [dynamic]byte
					at := frame_begin(&f, .Unwatch)
					write_varint(&f, id)
					frame_end(&f, at)
					session_input(x.ui, f[:])
					delete(f)
				} else {
					scope := Scope(1 + rand.int_max(2))
					list: List = {u64(scope) << 32 | u64(1 + rand.int_max(6)), 77}
					limit := u64(rand.choice([]int{0, 3, 20}))
					sim_watch(x.ui, id, list_lo(list), list_hi(list), limit, {data = true, live = true, back = rand.int_max(2) == 0})
				}
				session_sent(x.ui, len(session_output(x.ui)))
				s.now += u64(rand.int_max(1000))
				x.node.now = sim_now(s, x)
				test_retain(s.t, &x.node)
			}
		case r < 50:
			i := rand.int_max(n)
			#reverse for l, j in s.links {
				if l.an == i || l.bn == i {
					sim_cut(s, j)
				}
			}
			x := s.nodes[i]
			if rand.int_max(2) == 0 {
				store_checkpoint(&x.node.store)
			}
			if rand.int_max(2) == 0 {
				store_flush(&x.node.store)
			}
			if x.remote != nil {
				if rand.int_max(2) == 0 {
					x.remote.remote.want_checkpoint = true
					remote_work(&x.remote.remote)
					remote_ops(&x.remote.remote)
				}
				model_crash(&x.remote.host)
			}
			node_destroy(&x.node)
			x.ui = nil
			if x.remote != nil {
				x.missed += x.remote.remote.missed
				remote_close(&x.remote.remote)
			}
			m := &x.slow.m if x.slow != nil else &x.disk
			if end := memory_disk_end(m); end > m.kept && m.kept / SEGMENT == end / SEGMENT {
				d := memory_disk(m)
				d.log_truncate(m, m.kept + u64(rand.int_max(int(end - m.kept) + 1)))
			}
			if x.slow != nil {
				clear(&x.slow.pages)
				clear(&x.slow.blocks)
				clear(&x.slow.want_pages)
				clear(&x.slow.want_blocks)
				x.slow.store = nil
			}
			newest := &s.nodes[0].node.roster
			if x != s.nodes[0] && newest.serial > 0 && rand.int_max(3) == 0 {
				if serial, _ := roster_claims(x.roster, s.space); serial < newest.serial {
					delete(x.roster_old)
					x.roster_old = x.roster
					x.roster = slice.clone(newest.bytes)
				}
			}
			if i != 0 && !x.relay && rand.int_max(3) == 0 {
				x.full = !x.full
			}
			keyring_destroy(&x.keys)
			keyring_init(&x.keys, x.secret)
			if x.kept != nil {
				testing.expect(s.t, keyring_load(&x.keys, x.kept))
			}
			sim_boot(s, x)
		case r < 60 && s.lazy != .Quick:
			x := rand.choice(s.nodes[:])
			if x.remote != nil {
				node_retry(&x.node)
				remote_work(&x.remote.remote)
				remote_ops(&x.remote.remote)
				model_tick(&x.remote.host, &x.remote.remote, rand.int_max(8))
				remote_rest(&x.remote.remote)
			}
			if x.slow != nil {
				switch rand.int_max(4) {
				case 0:
					slow_evict(x.slow, 3)
				case 1:
					store_sync(&x.node.store)
					store_checkpoint(&x.node.store)
				}
				slow_fetch(x.slow)
				node_retry(&x.node)
			}
		case:
			if len(s.links) > 0 {
				l := rand.choice(s.links[:])
				if rand.int_max(2) == 0 {
					sim_pass(s, l.a, l.b, l.lanes, 0)
				} else {
					sim_pass(s, l.b, l.a, l.lanes, 1)
				}
			}
		}
		free_all(context.temp_allocator)
	}
}

@(test)
network_converges :: proc(t: ^testing.T) {
	sim_worlds(t, .Quick)
}

@(test)
network_converges_seed_98 :: proc(t: ^testing.T) {
	sim_worlds(t, .Slow, 98, 1)
}

@(test)
network_converges_seed_1038 :: proc(t: ^testing.T) {
	sim_worlds(t, .Quick, 1038, 1)
}

@(test)
network_converges_seed_1056 :: proc(t: ^testing.T) {
	sim_worlds(t, .Slow, 1056, 1)
}

@(test)
network_converges_through_slow_relays :: proc(t: ^testing.T) {
	sim_worlds(t, .Slow)
}

@(test)
network_converges_through_remote_relays :: proc(t: ^testing.T) {
	sim_worlds(t, .Remote)
}

@(test)
a_relays_row_shelved_nowhere_is_fetched_to_be_looked_at :: proc(t: ^testing.T) {
	state := seeded(23)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	s.lazy = .Remote
	sim_init(t, &s, 1, 0, 1, 64)
	defer sim_destroy(&s)
	a, relay := s.nodes[0], s.nodes[1]
	r := &relay.remote.remote
	remote_limits(r, 0, 1)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	kept := node_id(&a.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	put_u64(place[16:], 1)
	testing.expect(t, node_write(&a.node, {{kept, PLACE, .Place, node_stamp(&a.node), place[:]}}))
	big := make([]byte, 4 << 10)
	defer delete(big)
	write_over :: proc(t: ^testing.T, s: ^Sim, kept: Id, big: []byte, past: u64) {
		a, relay := s.nodes[0], s.nodes[1]
		for i := 0; store_tail(&relay.node.store) < past; i += 1 {
			test_rounds(t, i, 10_000, "the relay takes none of it")
			s.now += 3
			a.node.now = sim_now(s, a)
			big[0] += 1
			testing.expect(t, node_write(&a.node, {{kept, DATA, .Value, node_stamp(&a.node), big}}))
			sim_settle(s)
			free_all(context.temp_allocator)
		}
	}
	write_over(t, &s, kept, big, store_tail(&relay.node.store) + 2 * LOG_BLOCK)
	nowhere := node_id(&a.node, 1)
	testing.expect(t, node_write(&a.node, {{nowhere, DATA, .Value, node_stamp(&a.node), {1, 2, 3}}}))
	sim_settle(&s)
	mark := store_tail(&relay.node.store)
	write_over(t, &s, kept, big, mark + 2 * LOG_BLOCK)
	for i := 0; r.local_from < mark + 2 * LOG_BLOCK; i += 1 {
		test_rounds(t, i, 1000, "the host lets none of the log go")
		write_over(t, &s, kept, big, store_tail(&relay.node.store) + LOG_BLOCK)
	}
	for _, b in r.blocks {
		delete(b.bytes)
	}
	clear(&r.blocks)
	for _, b in relay.remote.host.cache[.Log] {
		delete(b)
	}
	clear(&relay.remote.host.cache[.Log])
	sim_check(&s)
	scan := tree_scan(&relay.node, relay.node.cells, {nowhere[0], nowhere[1], 0, 0, 0}, {nowhere[0], nowhere[1] + 1, 0, 0, 0})
	leaf, held := tree_next(&scan)
	c, at := cell_unkey(leaf)
	testing.expect(t, held && c.row == nowhere && row_places(&relay.node.store, nowhere).count == 0, "the relay keeps the row, shelved nowhere")
	testing.expectf(t, at.off < r.local_from, "its body is in object storage alone: at %d, the host's from %d", at.off, r.local_from)
	testing.expect_value(t, r.unguarded, 0)
}

@(test)
network_converges_seeds_3136_and_3951 :: proc(t: ^testing.T) {
	sim_worlds(t, .Slow, 3136, 1)
	sim_worlds(t, .Remote, 3951, 1)
}

@(private)
sim_worlds :: proc(t: ^testing.T, lazy: Sim_Storage, first := #config(ZSP_FIRST_SEED, 0), seeds := #config(ZSP_SEEDS, 6), loc := #caller_location) {
	defined := first == #config(ZSP_FIRST_SEED, 0) && seeds == #config(ZSP_SEEDS, 6)
	missed, writes, reads := 0, 0, 0
	defer testing.expectf(t, lazy == .Quick || seeds < 6 || (missed > 100 && writes > 10 && reads > 10), "the relays missed %d reads, wrote %d times and read %d times", missed, writes, reads)
	for seed in first ..< first + seeds {
		sweep_seed(t, "ZSP_FIRST_SEED" if defined else "", "ZSP_SEEDS", u64(seed), loc)
		state := seeded(u64(seed) + 100 + 200 * u64(lazy))
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		s.lazy = lazy
		sim_init(t, &s, full = 3, partial = 1, relays = 1 + seed % 2, ring = 8 if seed % 3 == 0 else 256)
		s.lanes = seed % 5 == 2
		defer sim_destroy(&s)
		sim_chaos(&s, 800)
		direct := seed % 4 == 3
		for i in 0 ..< len(s.nodes) {
			for j in 0 ..< len(s.nodes) {
				if !s.nodes[i].relay && (s.nodes[j].relay || (direct && s.nodes[j].full && i != j)) {
					sim_link(&s, i, j)
				}
			}
		}
		sim_settle(&s)
		sim_rotate(&s, restore = true)
		sim_settle(&s)
		sim_look(&s)
		for _ in 0 ..< 30 {
			switch rand.int_max(8) {
			case 0:
				sim_rotate(&s)
			case 1:
				sim_settle(&s)
			case:
				if x := rand.choice(s.nodes[:]); !x.relay {
					sim_write(&s, x)
				}
			}
			free_all(context.temp_allocator)
		}
		sim_settle(&s)
		sim_rotate(&s, restore = true)
		sim_settle(&s)
		sim_look(&s)
		for x in s.nodes {
			if x.slow != nil {
				missed += x.slow.missed
				reads += 100
				writes += 100
			}
			if x.remote != nil {
				missed += x.missed + x.remote.remote.missed
				writes += x.remote.host.class_a
				reads += x.remote.host.class_b
			}
		}
		if testing.failed(t) {
			fmt.println("seed", seed)
			return
		}
	}
}

@(test)
reconcile_is_logarithmic :: proc(t: ^testing.T) {
	state := seeded(9)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, 2, 0, 0, 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 20_000 {
		s.now += 3
		x.node.now = sim_now(&s, x)
		body: [24]byte
		put_u64(body[:], 1 << 32 | u64(i % 10) + 1)
		put_u64(body[16:], u64(i))
		_ = node_write(&x.node, {{node_id(&x.node, 1), PLACE, .Place, node_stamp(&x.node), body[:]}})
		free_all(context.temp_allocator)
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	sim_check(&s)
	first := s.bytes
	sim_cut(&s, 0)

	s.bytes = 0
	sim_link(&s, 1, 0)
	sim_settle(&s)
	testing.expectf(t, s.bytes < 400, "level reconnect took %d bytes", s.bytes)
	sim_cut(&s, 0)

	sim_write(&s, s.nodes[1])
	s.bytes = 0
	sim_link(&s, 0, 1)
	sim_settle(&s)
	sim_check(&s)
	testing.expectf(t, s.bytes < 6000, "one difference in 20000 took %d bytes (all took %d)", s.bytes, first)
}

@(test)
partial_replica :: proc(t: ^testing.T) {
	state := seeded(11)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	for i in 0 ..< 1000 {
		sim_put(&s, big, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 0)

	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo({1 << 32 | 5, 5}), list_hi({1 << 32 | 5, 5}), 50, {data = true, live = true, back = true, known = true})
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 50)

	sim_put(&s, big, 2000)
	sim_put(&s, big, 3)
	sim_put(&s, phone, 2001)
	sim_put(&s, phone, 4)
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 53)
	testing.expect_value(t, store_range(&big.node.store, KEY_MIN, KEY_MAX).count, 1004)
	sim_check(&s)
	testing.expect_value(t, phone.node.outbox.root, 0)

	at := frame_begin(&ui.input, .Unwatch)
	write_varint(&ui.input, 1)
	frame_end(&ui.input, at)
	testing.expect(t, session_input(ui, nil))
	sim_settle(&s)
	sim_put(&s, big, 2002)
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 53)

	session_sent(ui, len(session_output(ui)))
	last :: proc(ui: ^Session, watch: u64) -> (lo: Key, before, after: int, settled: bool) {
		out := session_output(ui)
		r := Reader{buf = out}
		for r.pos < len(out) {
			frame := read_bytes(&r)
			f := Reader{buf = frame[1:]}
			if Message(frame[0]) == .Synced && read_varint(&f) == watch {
				settled = Synced_Flags(read_u8(&f)).settled
				lo = read_key(&f)
				_ = read_key(&f)
				before, after = int(read_varint(&f)), int(read_varint(&f))
			}
		}
		session_sent(ui, len(out))
		return
	}
	for i in 3000 ..< 3100 {
		sim_put(&s, big, u64(i))
	}
	sim_settle(&s)
	sim_watch(ui, 3, list_lo({1 << 32 | 5, 5}), list_hi({1 << 32 | 5, 5}), 50, {data = true, back = true, counts = true})
	_, early, _, whole := last(ui, 3)
	testing.expect(t, early < 1055 && !whole)
	sim_settle(&s)
	lo, before, after, sure := last(ui, 3)
	testing.expect(t, sure && before == 1055 && after == 0)
	testing.expect_value(t, store_range(&phone.node.store, lo, list_hi({1 << 32 | 5, 5})).count, 50)
	sim_put(&s, big, 7)
	sim_put(&s, big, 8)
	sim_settle(&s)
	_, before, _, _ = last(ui, 3)
	testing.expect_value(t, before, 1057)

	session_sent(ui, len(session_output(ui)))
	sim_watch(ui, 2, list_lo({1 << 32 | 6, 5}), list_hi({1 << 32 | 6, 5}), 50, {data = true})
	settled :: proc(ui: ^Session, watch: u64) -> (said, settled: bool) {
		out := session_output(ui)
		r := Reader{buf = out}
		for r.pos < len(out) {
			frame := read_bytes(&r)
			if Message(frame[0]) == .Synced {
				f := Reader{buf = frame[1:]}
				if read_varint(&f) == watch {
					said = true
					settled = Synced_Flags(read_u8(&f)).settled
				}
			}
		}
		session_sent(ui, len(out))
		return
	}
	said, done := settled(ui, 2)
	testing.expect(t, said && !done)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	said, done = settled(ui, 2)
	testing.expect(t, said && !done)

	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	said, done = settled(ui, 3)
	testing.expect(t, said && done)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	said, done = settled(ui, 3)
	testing.expect(t, said && !done)
	sim_watch(ui, 4, list_lo({1 << 32 | 5, 5}), list_hi({1 << 32 | 5, 5}), 10, {data = true, back = true})
	said, done = settled(ui, 4)
	testing.expect(t, said && !done)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	out := session_output(ui)
	r := Reader{buf = out}
	latest: [5]Maybe(bool)
	for r.pos < len(out) {
		frame := read_bytes(&r)
		if Message(frame[0]) == .Synced {
			f := Reader{buf = frame[1:]}
			if id := read_varint(&f); id < len(latest) {
				latest[id] = Synced_Flags(read_u8(&f)).settled
			}
		}
	}
	session_sent(ui, len(out))
	for id in ([]int{3, 4}) {
		testing.expectf(t, latest[id] == true, "watch %d is not settled again: %v", id, latest[id])
	}
}

@(test)
partial_after_full :: proc(t: ^testing.T) {
	state := seeded(12)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, laptop := s.nodes[0], s.nodes[1]
	count :: proc(x: ^Sim_Node) -> int {
		return store_range(&x.node.store, KEY_MIN, KEY_MAX).count
	}

	for i in 0 ..< 20 {
		sim_put(&s, laptop, u64(i))
	}
	sim_restart(&s, laptop, full = false)
	testing.expect(t, laptop.node.full && laptop.node.becoming && !laptop.node.whole)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, count(big), 20)
	testing.expect(t, laptop.node.whole)
	sim_restart(&s, laptop, full = false)
	testing.expect(t, !laptop.node.full && !laptop.node.becoming)
	testing.expect_value(t, laptop.node.outbox.root, 0)

	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	for i in 100 ..< 110 {
		sim_put(&s, laptop, u64(i))
	}
	sim_restart(&s, laptop, full = true)
	sim_restart(&s, laptop, full = false)
	testing.expect(t, laptop.node.becoming)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, count(big), 30)

	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_restart(&s, laptop, full = true)
	for i in 200 ..< 205 {
		sim_put(&s, laptop, u64(i))
	}
	clear_map_outbox(&laptop.node)
	sim_restart(&s, laptop, full = false, older = true)
	testing.expect(t, laptop.node.full && laptop.node.becoming && !laptop.node.whole)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, count(big), 35)
	testing.expect(t, laptop.node.whole)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_restart(&s, laptop, full = false)
	testing.expect(t, !laptop.node.full && !laptop.node.becoming)
	sim_put(&s, laptop, 300)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, count(big), 36)
}

@(test)
becoming_is_level_once_all_is_said :: proc(t: ^testing.T) {
	becoming_level(t, window = false)
}

@(test)
becoming_is_level_once_all_is_said_through_a_shut_window :: proc(t: ^testing.T) {
	becoming_level(t, window = true)
}

@(private)
becoming_level :: proc(t: ^testing.T, window: bool) {
	state := seeded(41)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, laptop, other := s.nodes[0], s.nodes[1], s.nodes[2]
	count :: proc(x: ^Sim_Node) -> int {
		return store_range(&x.node.store, KEY_MIN, KEY_MAX).count
	}
	sync :: proc(s: ^Sim) {
		for x in s.nodes {
			if store_unsynced(&x.node.store) {
				node_sync(&x.node)
			}
		}
	}
	settling :: proc(frame: []byte) -> bool {
		if Message(frame[0]) != .Synced {
			return false
		}
		f := Reader{buf = frame[1:]}
		return read_varint(&f) < INTEREST && Synced_Flags(read_u8(&f)).settled
	}
	pass :: proc(t: ^testing.T, from, to: ^Session, held := false) -> (busy: bool, rest: []byte) {
		out := slice.clone(session_output(from))
		defer delete(out)
		session_sent(from, len(out))
		r := Reader{buf = out}
		for r.pos < len(out) {
			at := r.pos
			if held && settling(read_bytes(&r)) {
				return true, slice.clone(out[at:])
			}
			r.pos = at
			_ = read_bytes(&r)
			testing.expect(t, session_input(to, out[at:r.pos]))
		}
		return len(out) > 0, nil
	}
	ROWS := 40 if window else 12

	sim_restart(&s, laptop, full = false)
	testing.expect(t, laptop.node.full && laptop.node.becoming && !laptop.node.whole)
	sim_link(&s, 1, 0)
	la, lb := s.links[0].a, s.links[0].b

	late: []byte
	defer delete(late)
	for round := 0; ; round += 1 {
		a, _ := pass(t, la, lb)
		sync(&s)
		b: bool
		b, late = pass(t, lb, la, held = true)
		if late != nil {
			break
		}
		if !a && !b || round > 1000 {
			testing.fail_now(t, "the big one never says the laptop is level")
		}
	}
	for i in 0 ..< ROWS {
		sim_put_big(&s, other, 7, u64(i), 10 << 10)
	}
	sim_link(&s, 2, 1)
	oa, ob := s.links[1].a, s.links[1].b
	for round := 0; ; round += 1 {
		a, _ := pass(t, ob, oa)
		sync(&s)
		if window {
			sent, _ := pass(t, la, lb)
			a |= sent
		}
		b, gone := pass(t, oa, ob, held = true)
		if gone != nil {
			delete(gone)
			break
		}
		if !a && !b || round > 1000 {
			testing.fail_now(t, "the other never says the laptop is level")
		}
	}
	sim_cut(&s, 1)
	testing.expect(t, !laptop.node.whole)
	testing.expect_value(t, count(laptop), ROWS)
	testing.expect_value(t, laptop.node.outbox.root, 0)
	if window {
		testing.expect(t, window_held(la) && !window_open(la) && la.cursor < laptop.node.events.next)
	} else {
		testing.expect(t, laptop.node.events.next - la.cursor >= 2 * u64(ROWS))
	}

	testing.expect(t, session_input(la, late))
	if window {
		testing.expect(t, len(session_output(la)) < OUT_HIGH)
	} else {
		testing.expect(t, window_open(la))
	}
	told := false
	for round := 0; round < 1000; round += 1 {
		test_halt(t)
		a, _ := pass(t, la, lb)
		if la.told && !told {
			told = true
			testing.expectf(t, la.cursor == laptop.node.events.next, "all said at %d of %d", la.cursor, laptop.node.events.next)
		}
		if laptop.node.whole {
			testing.expectf(t, count(big) == count(laptop), "level with %d of %d rows", count(big), count(laptop))
		}
		sync(&s)
		b, _ := pass(t, lb, la)
		if laptop.node.whole {
			testing.expectf(t, count(big) == count(laptop), "level with %d of %d rows", count(big), count(laptop))
		}
		if !a && !b {
			break
		}
	}
	testing.expect(t, told && laptop.node.whole)
	testing.expect_value(t, count(big), ROWS)
}

@(test)
roots_are_level_each_once :: proc(t: ^testing.T) {
	state := seeded(43)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	laptop := s.nodes[1]
	for i in 0 ..< 5 {
		sim_put(&s, laptop, u64(i))
	}
	sim_restart(&s, laptop, full = false)
	testing.expect(t, laptop.node.becoming && !laptop.node.whole)
	sim_link(&s, 1, 0)
	la, lb := s.links[0].a, s.links[0].b
	root_level :: proc(frame: []byte) -> (scope: u64, ok: bool) {
		if Message(frame[0]) != .Synced {
			return
		}
		f := Reader{buf = frame[1:]}
		id := read_varint(&f)
		return id % ROOT, id < INTEREST && id % ROOT != 0 && Synced_Flags(read_u8(&f)).settled
	}
	held := max(u64)
	settle :: proc(t: ^testing.T, s: ^Sim, la, lb: ^Session, held: ^u64) {
		for round := 0; round < 1000; round += 1 {
			test_halt(t)
			out := slice.clone(session_output(la))
			session_sent(la, len(out))
			testing.expect(t, len(out) == 0 || session_input(lb, out))
			a := len(out) > 0
			delete(out)
			for x in s.nodes {
				if store_unsynced(&x.node.store) {
					node_sync(&x.node)
				}
			}
			out = slice.clone(session_output(lb))
			defer delete(out)
			session_sent(lb, len(out))
			r := Reader{buf = out}
			for r.pos < len(out) {
				at := r.pos
				scope, level := root_level(read_bytes(&r))
				if level && held^ == max(u64) && len(la.roots) > 1 && scope != u64(la.roots[0]) {
					held^ = scope
				}
				if level && scope == held^ {
					continue
				}
				testing.expect(t, session_input(la, out[at:r.pos]))
			}
			if !a && len(out) == 0 {
				return
			}
		}
		testing.fail(t)
	}
	settle(t, &s, la, lb, &held)
	testing.expect(t, len(la.roots) >= 2 && held != max(u64))
	testing.expect_value(t, la.roots_due, 1)
	testing.expect(t, !la.settled && !la.told)

	lb.recompare = true
	settle(t, &s, la, lb, &held)
	testing.expectf(t, !la.settled && !la.told && la.level_at == 0, "level with %d of %d roots answered", len(la.roots) - 1, len(la.roots))
	testing.expect(t, !laptop.node.whole)

	held = max(u64) - 1
	lb.recompare = true
	settle(t, &s, la, lb, &held)
	testing.expect(t, la.settled && la.told && laptop.node.whole)
}

@(test)
partial_lets_go :: proc(t: ^testing.T) {
	state := seeded(13)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	HOUR :: 3600 * 1000
	node_keep(&phone.node, {age = 24 * HOUR, bytes = 0})
	list :: proc(i: u64) -> List {
		return {1 << 32 | 100 + i, i}
	}
	put :: proc(s: ^Sim, x: ^Sim_Node, l: List, order: u64, size: int) {
		s.now += 3
		x.node.now = sim_now(s, x)
		place: [24]byte
		put_u64(place[:], l[0])
		put_u64(place[8:], l[1])
		put_u64(place[16:], order)
		body := make([]byte, size, context.temp_allocator)
		row := node_id(&x.node, 1)
		_ = node_write(&x.node, {{row, PLACE, .Place, node_stamp(&x.node), place[:]}, {row, DATA, .Value, node_stamp(&x.node), body}})
		free_all(context.temp_allocator)
	}
	held :: proc(x: ^Sim_Node, l: List) -> int {
		return store_range(&x.node.store, list_lo(l), list_hi(l)).count
	}
	retain :: proc(s: ^Sim, x: ^Sim_Node, after: u64) {
		s.now += after
		for y in s.nodes {
			y.node.now = sim_now(s, y)
		}
		for _ in 0 ..< 10_000 {
			if !node_retain(&x.node) {
				break
			}
		}
	}
	for i in 0 ..< 300 {
		for l in u64(0) ..< 3 {
			put(&s, big, list(l), u64(i), 1000)
		}
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	look :: proc(s: ^Sim, ui: ^Session, id: u64, l: List, limit: u64) {
		sim_watch(ui, id, list_lo(l), list_hi(l), limit, {data = true, live = true, back = true})
		sim_settle(s)
	}
	unlook :: proc(s: ^Sim, ui: ^Session, id: u64) {
		f: [dynamic]byte
		defer delete(f)
		at := frame_begin(&f, .Unwatch)
		write_varint(&f, id)
		frame_end(&f, at)
		session_input(ui, f[:])
		sim_settle(s)
	}
	look(&s, ui, 1, list(0), 0)
	unlook(&s, ui, 1)
	retain(&s, phone, 6 * HOUR)
	look(&s, ui, 2, list(1), 0)
	unlook(&s, ui, 2)
	look(&s, ui, 3, list(2), 20)
	testing.expect_value(t, held(phone, list(0)), 300)
	testing.expect_value(t, held(phone, list(1)), 300)
	testing.expect_value(t, held(phone, list(2)), 20)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	for i in 0 ..< 5 {
		put(&s, phone, list(3), u64(i), 100)
	}
	retain(&s, phone, 18 * HOUR + 1)
	testing.expect_value(t, held(phone, list(0)), 0)
	testing.expect_value(t, held(phone, list(1)), 300)
	testing.expect_value(t, held(phone, list(2)), 20)
	testing.expect_value(t, held(phone, list(3)), 5)
	node_keep(&phone.node, {age = 24 * HOUR, bytes = u64(store_held(&phone.node.store)) / 2})
	retain(&s, phone, 1)
	testing.expect_value(t, held(phone, list(1)), 0)
	testing.expect_value(t, held(phone, list(2)), 20)
	testing.expect_value(t, held(phone, list(3)), 5)
	retain(&s, phone, 72 * HOUR)
	testing.expect_value(t, held(phone, list(2)), 20)
	testing.expect_value(t, held(phone, list(3)), 5)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, held(big, list(3)), 5)
	testing.expect_value(t, phone.node.outbox.root, 0)
	retain(&s, phone, 25 * HOUR)
	testing.expect_value(t, held(phone, list(3)), 0)
	testing.expect_value(t, held(phone, list(2)), 20)
	look(&s, ui, 4, list(0), 0)
	testing.expect_value(t, held(phone, list(0)), 300)
	sim_check(&s)
	grow :: proc(s: ^Sim, x: ^Sim_Node, rows: int) {
		for i in 0 ..< rows {
			put(s, x, list(2), u64(1000 + i), 10)
		}
		testing.expect(s.t, node_sync(&x.node) && store_checkpoint(&x.node.store))
		retain_grown(&x.node)
	}
	grow(&s, phone, 1)
	retain(&s, phone, 1)
	testing.expect_value(t, held(phone, list(0)), 300)
	grow(&s, phone, 5)
	testing.expect(t, node_retain_due(&phone.node) > phone.node.now)
	grow(&s, phone, 2000)
	testing.expect(t, node_retain_due(&phone.node) <= phone.node.now)
	retain(&s, phone, 1)
	testing.expectf(t, node_retain_due(&phone.node) > phone.node.now, "due %v now %v running %v", node_retain_due(&phone.node), phone.node.now, phone.node.retain.running)
}

@(test)
review_full_takes_what_it_acks :: proc(t: ^testing.T) {
	state := seeded(41)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, laptop, phone := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 2, 1)
	sim_settle(&s)
	sim_put(&s, phone, 7)
	sim_settle(&s)
	testing.expect_value(t, phone.node.outbox.root, 0)
	testing.expect_value(t, store_range(&laptop.node.store, KEY_MIN, KEY_MAX).count, 1)
	sim_restart(&s, laptop, full = false)
	sim_link(&s, 1, 3)
	sim_link(&s, 0, 3)
	sim_link(&s, 2, 3)
	sim_settle(&s)
	testing.expect_value(t, store_range(&big.node.store, KEY_MIN, KEY_MAX).count, 1)
}

@(test)
review_settled_is_not_forged :: proc(t: ^testing.T) {
	state := seeded(42)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 0, partial = 2, relays = 1, ring = 256)
	defer sim_destroy(&s)
	victim := s.nodes[0]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	ui := sim_client(&s, victim)
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true, live = true})
	sim_settle(&s)
	testing.expect(t, len(victim.node.interests) == 1)
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Synced)
	write_varint(&f, victim.node.interests[0].id)
	write_u8(&f, 1)
	write_key(&f, list_hi(list))
	write_key(&f, list_lo(list))
	write_varint(&f, 0)
	write_varint(&f, 0)
	frame_end(&f, at)
	session_input(s.links[0].a, f[:])
	sim_settle(&s)
	testing.expect(t, !interest_sure(&victim.node, &victim.node.interests[0]), "a partial peer made a window settled")
	w := victim.node.interests[0].watch
	testing.expect(t, key_less(w.lo, w.hi), "and made it nothing")
	sim_link(&s, 0, 2)
	sim_settle(&s)
	for l in s.links {
		testing.expect(t, !l.a.closing && !l.b.closing, "and broke a session with a relay")
	}
}

@(test)
review_letting_go_is_kept :: proc(t: ^testing.T) {
	state := seeded(43)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	for i in 0 ..< 50 {
		sim_put(&s, big, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	node_keep(&phone.node, {age = 1000, bytes = 0})
	ui := sim_client(&s, phone)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	testing.expect(t, store_checkpoint(&phone.node.store))
	session_close(ui)
	sim_settle(&s)
	s.now += 5000
	phone.node.now = sim_now(&s, phone)
	test_retain(t, &phone.node)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 0)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	testing.expect(t, store_sync(&phone.node.store))
	node_destroy(&phone.node)
	keyring_destroy(&phone.keys)
	keyring_init(&phone.keys, phone.secret)
	if phone.kept != nil {
		testing.expect(t, keyring_load(&phone.keys, phone.kept))
	}
	sim_boot(&s, phone)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 0)
}

@(test)
review_full_outbox_empties :: proc(t: ^testing.T) {
	state := seeded(44)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	laptop := s.nodes[1]
	for i in 0 ..< 20 {
		sim_put(&s, laptop, u64(i))
	}
	sim_link(&s, 1, 2)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	testing.expect_value(t, laptop.node.outbox.root, 0)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	testing.expect(t, store_sync(&laptop.node.store))
	node_destroy(&laptop.node)
	keyring_destroy(&laptop.keys)
	keyring_init(&laptop.keys, laptop.secret)
	if laptop.kept != nil {
		testing.expect(t, keyring_load(&laptop.keys, laptop.kept))
	}
	sim_boot(&s, laptop)
	sim_link(&s, 1, 2)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	testing.expect_value(t, laptop.node.outbox.root, 0)
}

@(test)
review_settled_race :: proc(t: ^testing.T) {
	state := seeded(45)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	phone := s.nodes[1]
	sim_put(&s, s.nodes[0], 1)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	session_sent(ui, len(session_output(ui)))
	sim_link(&s, 1, 2)
	for _ in 0 ..< 50 {
		for l in s.links {
			sim_pass(&s, l.a, l.b)
			sim_pass(&s, l.b, l.a)
		}
	}
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	out := session_output(ui)
	r := Reader{buf = out}
	last: Maybe(bool)
	for r.pos < len(out) {
		frame := read_bytes(&r)
		if Message(frame[0]) == .Synced {
			f := Reader{buf = frame[1:]}
			if read_varint(&f) == 1 {
				last = Synced_Flags(read_u8(&f)).settled
			}
		}
	}
	session_sent(ui, len(out))
	testing.expectf(t, last == false, "last said of the window: settled %v", last)
}

@(test)
review_settled_roster :: proc(t: ^testing.T) {
	state := seeded(46)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner, helper, phone := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_put(&s, helper, 1)
	sim_link(&s, 2, 1)
	sim_settle(&s)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	session_sent(ui, len(session_output(ui)))
	owner.node.now = sim_now(&s, owner)
	d := node_draft(&owner.node)
	d.random = sim_random
	draft_revoke(&d, helper.keys.device, 1)
	bytes, ok := roster_sign(&owner.keys, s.root, &d)
	defer delete(bytes)
	testing.expect(t, ok && node_adopt(&owner.node, bytes) && node_adopt(&phone.node, bytes) && node_adopt(&helper.node, bytes))
	sim_settle(&s)
	out := session_output(ui)
	r := Reader{buf = out}
	last: Maybe(bool)
	for r.pos < len(out) {
		frame := read_bytes(&r)
		if Message(frame[0]) == .Synced {
			f := Reader{buf = frame[1:]}
			if read_varint(&f) == 1 {
				last = Synced_Flags(read_u8(&f)).settled
			}
		}
	}
	session_sent(ui, len(out))
	testing.expectf(t, last == false, "last said of the window: settled %v", last)
}

@(test)
review_level_in_every_scope :: proc(t: ^testing.T) {
	state := seeded(50)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner, laptop, other := s.nodes[0], s.nodes[1], s.nodes[2]
	owner.node.now = sim_now(&s, owner)
	d := node_draft(&owner.node)
	d.random = sim_random
	draft_revoke(&d, other.keys.device, 2)
	draft_grant(&d, laptop.keys.device, laptop.keys.signer, 2, {.Read})
	bytes, ok := roster_sign(&owner.keys, s.root, &d)
	defer delete(bytes)
	testing.expect(t, ok)
	for x in s.nodes {
		testing.expect(t, node_adopt(&x.node, bytes))
	}
	sim_restart(&s, laptop, full = false, older = true)
	testing.expect(t, laptop.node.becoming)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect(t, !laptop.node.whole, "level with one that cannot read all it may hold")
	sim_link(&s, 1, 0)
	sim_settle(&s)
	testing.expect(t, laptop.node.whole)
}

@(test)
review_ack_beyond :: proc(t: ^testing.T) {
	state := seeded(47)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Ack)
	write_varint(&f, max(u64))
	frame_end(&f, at)
	testing.expect(t, !session_input(s.links[0].a, f[:]), "an Ack of what was never sent was taken")
}

@(test)
review_keep_bounds :: proc(t: ^testing.T) {
	state := seeded(48)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	phone := s.nodes[1]
	node_keep(&phone.node, {age = max(u64), bytes = max(u64)})
	test_retain(t, &phone.node)
	sim_put(&s, phone, 1)
	s.now += 10_000
	phone.node.now = sim_now(&s, phone)
	test_retain(t, &phone.node)
	due := node_retain_due(&phone.node)
	testing.expectf(t, due == 0 || due > phone.node.now + 24 * 3600 * 1000, "due %v at %v", due, phone.node.now)
}

@(test)
review_over_when_let_go :: proc(t: ^testing.T) {
	state := seeded(49)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	for i in 0 ..< 200 {
		sim_put(&s, big, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	ui := sim_client(&s, phone)
	list := List{1 << 32 | 5, 5}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	node_keep(&phone.node, {age = 30 * 24 * 3600 * 1000, bytes = store_held(&phone.node.store) / 4})
	test_retain(t, &phone.node)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 200)
	session_close(ui)
	sim_settle(&s)
	s.now += 2000
	phone.node.now = sim_now(&s, phone)
	testing.expectf(t, node_retain_due(&phone.node) <= phone.node.now, "due %v, now %v", node_retain_due(&phone.node), phone.node.now)
	test_retain(t, &phone.node)
	testing.expect(t, store_held(&phone.node.store) <= phone.node.keep.bytes)
}

@(private)
sim_to_level :: proc(s: ^Sim, l: Sim_Link) -> bool {
	for _ in 0 ..< 10_000 {
		if l.a.level_at > 0 {
			return !l.a.node.whole
		}
		busy := sim_pass(s, l.a, l.b)
		if l.a.level_at > 0 {
			return !l.a.node.whole
		}
		busy |= sim_pass(s, l.b, l.a)
		if store_unsynced(&l.b.node.store) {
			node_sync(l.b.node)
			busy = true
		}
		if !busy {
			return false
		}
	}
	return false
}

@(test)
review2_becoming_window :: proc(t: ^testing.T) {
	for given in ([]bool{false, true}) {
		state := seeded(51)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 256)
		defer sim_destroy(&s)
		big, dev, phone := s.nodes[0], s.nodes[1], s.nodes[2]
		sim_put(&s, dev, 1)
		sim_restart(&s, dev, full = false)
		testing.expect(t, dev.node.becoming)
		sim_link(&s, 1, 3)
		testing.expect(t, sim_to_level(&s, s.links[0]), "never got to the point where it waits")
		if given {
			sim_link(&s, 2, 1)
			sim_put(&s, phone, 2)
			l := s.links[1]
			for _ in 0 ..< 20 {
				sim_pass(&s, l.a, l.b)
				node_sync(&dev.node)
				sim_pass(&s, l.b, l.a)
			}
		} else {
			sim_put(&s, dev, 2)
		}
		l := s.links[0]
		for _ in 0 ..< 20 {
			node_sync(l.b.node)
			sim_pass(&s, l.b, l.a)
		}
		testing.expect(t, dev.node.whole)
		for len(s.links) > 0 {
			sim_cut(&s, 0)
		}
		sim_restart(&s, dev, full = false)
		testing.expect(t, !dev.node.becoming)
		sim_link(&s, 1, 3)
		sim_link(&s, 0, 3)
		sim_link(&s, 2, 3)
		sim_settle(&s)
		testing.expectf(t, store_range(&big.node.store, KEY_MIN, KEY_MAX).count == 2, "given %v: big has %d of 2", given, store_range(&big.node.store, KEY_MIN, KEY_MAX).count)
	}
}

@(test)
review2_level_is_earned :: proc(t: ^testing.T) {
	for way in 0 ..< 3 {
		state := seeded(52)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
		defer sim_destroy(&s)
		dev := s.nodes[1]
		sim_put(&s, dev, 1)
		sim_restart(&s, dev, full = false)
		sim_link(&s, 1, 2)
		l := s.links[0]
		switch way {
		case 0, 1:
			testing.expect(t, sim_to_level(&s, l))
			f: [dynamic]byte
			defer delete(f)
			if way == 0 {
				at := frame_begin(&f, .Ack)
				write_varint(&f, l.a.seq_out)
				scan := tree_scan(&dev.node, dev.node.cells, KEY_MIN, KEY_MAX)
				leaf, _ := tree_next(&scan)
				write_pair(&f, Id{leaf.key[0], leaf.key[1]})
				frame_end(&f, at)
			} else {
				roots_drop(l.a)
				at := frame_begin(&f, .Ack)
				write_varint(&f, l.a.seq_out)
				frame_end(&f, at)
			}
			session_input(l.a, f[:])
		case 2:
			for _ in 0 ..< 50 {
				if len(l.a.roots) > 0 {
					break
				}
				sim_pass(&s, l.a, l.b)
				sim_pass(&s, l.b, l.a)
			}
			f: [dynamic]byte
			defer delete(f)
			for scope in l.a.roots {
				at := frame_begin(&f, .Synced)
				write_varint(&f, l.a.roots_gen * ROOT + u64(scope))
				write_u8(&f, 4)
				write_key(&f, {})
				write_key(&f, {})
				write_varint(&f, 0)
				write_varint(&f, 0)
				frame_end(&f, at)
			}
			session_input(l.a, f[:])
			_ = session_output(l.a)
		}
		testing.expectf(t, !dev.node.whole, "way %d: level without having earned it", way)
	}
}

@(test)
review2_becoming_pair :: proc(t: ^testing.T) {
	state := seeded(53)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_put(&s, a, 1)
	sim_put(&s, b, 2)
	sim_restart(&s, a, full = false)
	sim_restart(&s, b, full = false)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	sim_cut(&s, 0)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	testing.expect(t, !a.node.whole && !b.node.whole)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_restart(&s, a, full = false)
	sim_restart(&s, b, full = false)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&relay.node.store, KEY_MIN, KEY_MAX).count, 2)
}

@(test)
review2_settled_from_a_full_peer :: proc(t: ^testing.T) {
	for way in 0 ..< 2 {
		state := seeded(54)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
		defer sim_destroy(&s)
		victim := s.nodes[1]
		sim_link(&s, 1, 0)
		sim_settle(&s)
		ui := sim_client(&s, victim)
		defer session_close(ui)
		list, other := List{1 << 32 | 5, 5}, List{1 << 32 | 6, 6}
		sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true, live = true})
		for _ in 0 ..< 3 {
			sim_pass(&s, s.links[0].a, s.links[0].b)
		}
		it := &victim.node.interests[0]
		f: [dynamic]byte
		defer delete(f)
		at := frame_begin(&f, .Synced)
		write_varint(&f, it.id)
		if way == 0 {
			write_u8(&f, 1)
			write_key(&f, list_lo(other))
			write_key(&f, list_hi(other))
		} else {
			write_u8(&f, 0)
			write_key(&f, list_lo(list))
			write_key(&f, list_hi(list))
		}
		write_varint(&f, 0)
		write_varint(&f, 0)
		frame_end(&f, at)
		session_input(s.links[0].a, f[:])
		w := victim.node.interests[0].watch
		testing.expectf(t, key_less(w.lo, w.hi), "way %d: the window came to nothing", way)
		testing.expectf(t, way == 0 || len(victim.node.interests[0].reports) == 0, "an unsettled Synced counted")
		sim_link(&s, 1, 2)
		sim_settle(&s)
		for l in s.links {
			testing.expect(t, !l.a.closing && !l.b.closing)
		}
	}
}

@(test)
review2_unstamped_list :: proc(t: ^testing.T) {
	state := seeded(55)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	a, b := List{1 << 32 | 5, 5}, List{1 << 32 | 6, 6}
	big.node.now = sim_now(&s, big)
	row := node_id(&big.node, 1)
	place :: proc(l: List) -> []byte {
		body := make([]byte, 24, context.temp_allocator)
		put_u64(body, l[0])
		put_u64(body[8:], l[1])
		return body
	}
	testing.expect(t, node_write(&big.node, {{row, PLACE, .Place, node_stamp(&big.node), place(a)}, {row, PLACE + 1, .Place, node_stamp(&big.node), place(b)}}))
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	node_keep(&phone.node, {age = 2000, bytes = 0})
	ui := sim_client(&s, phone)
	sim_watch(ui, 1, list_lo(b), list_hi(b), 0, {data = true})
	sim_settle(&s)
	session_close(ui)
	sim_settle(&s)
	clear_used(&phone.node)
	ui = sim_client(&s, phone)
	sim_watch(ui, 1, list_lo(a), list_hi(a), 0, {data = true})
	sim_settle(&s)
	session_close(ui)
	sim_settle(&s)
	s.now += 5000
	phone.node.now = sim_now(&s, phone)
	test_retain(t, &phone.node)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(b), list_hi(b)).count, 1)
}

@(test)
review3_refused_then_clean :: proc(t: ^testing.T) {
	state := seeded(61)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	dev := s.nodes[1]
	sim_put(&s, dev, 1)
	sim_restart(&s, dev, full = false)
	sim_link(&s, 1, 2)
	l := s.links[0]
	testing.expect(t, sim_to_level(&s, l))
	scan := tree_scan(&dev.node, dev.node.cells, KEY_MIN, KEY_MAX)
	leaf, _ := tree_next(&scan)
	w1 := Id{leaf.key[0], leaf.key[1]}
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Ack)
	write_varint(&f, l.a.seq_out)
	write_pair(&f, w1)
	frame_end(&f, at)
	session_input(l.a, f[:])
	testing.expect(t, !dev.node.whole)
	sim_put(&s, dev, 2)
	for _ in 0 ..< 10 {
		sim_pass(&s, l.a, l.b)
	}
	clear(&f)
	at = frame_begin(&f, .Ack)
	write_varint(&f, l.a.seq_out)
	frame_end(&f, at)
	session_input(l.a, f[:])
	_, offered := tree_get(&dev.node, dev.node.outbox, {w1[0], w1[1], 0, 0, 0})
	testing.expectf(t, !dev.node.whole || offered, "level, with what was refused offered nowhere")
}

@(test)
review3_limit_window :: proc(t: ^testing.T) {
	state := seeded(62)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, victim := s.nodes[0], s.nodes[1]
	for i in 0 ..< 20 {
		sim_put(&s, big, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, victim)
	defer session_close(ui)
	sim_watch(ui, 9, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	sim_watch(ui, 9, list_lo(list), list_hi(list), 0, {})
	sim_settle(&s)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	keys := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(&victim.node, victim.node.shelf, list_lo(list), list_hi(list))
	for leaf in tree_next(&scan) {
		append(&keys, leaf.key)
	}
	testing.expect_value(t, len(keys), 20)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 5, {data = true})
	for _ in 0 ..< 3 {
		sim_pass(&s, s.links[0].a, s.links[0].b)
	}
	var_it: ^Interest
	for &it in victim.node.interests {
		if it.watch.data {
			var_it = &it
		}
	}
	testing.expect(t, var_it != nil)
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Synced)
	write_varint(&f, var_it.id)
	write_u8(&f, 1)
	write_key(&f, keys[10])
	write_key(&f, list_hi(list))
	write_varint(&f, 0)
	write_varint(&f, 0)
	frame_end(&f, at)
	session_input(s.links[0].a, f[:])
	for w in ui.watches {
		w := w
		testing.expectf(t, key_less(w.lo, w.hi), "the window %d came to nothing", w.id)
	}
	for it in victim.node.interests {
		it := it
		testing.expect(t, key_less(it.watch.lo, it.watch.hi))
	}
	sim_link(&s, 1, 2)
	sim_settle(&s)
	for l in s.links {
		testing.expectf(t, !l.a.closing && !l.b.closing, "closing %d->%d: %v %v %v %v", l.an, l.bn, l.a.closing, l.a.fault, l.b.closing, l.b.fault)
	}
}

@(test)
review3_becoming_takes_only_its_own :: proc(t: ^testing.T) {
	state := seeded(63)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	desk, laptop := s.nodes[0], s.nodes[1]
	for i in 0 ..< 50 {
		sim_put(&s, desk, u64(i))
	}
	sim_restart(&s, laptop, full = false)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	testing.expect(t, laptop.node.whole)
	testing.expect_value(t, laptop.node.outbox.root, 0)
}

@(test)
review3_becoming_dialled :: proc(t: ^testing.T) {
	state := seeded(64)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	desk, laptop := s.nodes[0], s.nodes[1]
	sim_put(&s, desk, 1)
	sim_put(&s, laptop, 2)
	sim_restart(&s, laptop, full = false)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	testing.expect_value(t, store_range(&desk.node.store, KEY_MIN, KEY_MAX).count, 2)
	testing.expect_value(t, store_range(&laptop.node.store, KEY_MIN, KEY_MAX).count, 2)
	testing.expect(t, laptop.node.whole)
}

@(test)
review4_refused_early :: proc(t: ^testing.T) {
	for way in 0 ..< 2 {
		state := seeded(71)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
		defer sim_destroy(&s)
		dev := s.nodes[1]
		dev.node.now = sim_now(&s, dev)
		big_value := make([]byte, 16 << 10)
		defer delete(big_value)
		for i in 0 ..< (6 if way == 0 else 1) {
			sim_put(&s, dev, u64(i))
			scan := tree_scan(&dev.node, dev.node.shelf, KEY_MIN, KEY_MAX)
			last: Key
			for leaf in tree_next(&scan) {
				last = leaf.key
			}
			row := key_row(last)
			testing.expect(t, node_write(&dev.node, {{row, DATA, .Value, node_stamp(&dev.node), big_value}}))
		}
		sim_restart(&s, dev, full = false)
		sim_link(&s, 1, 2)
		l := s.links[0]
		f: [dynamic]byte
		defer delete(f)
		if way == 0 {
			for _ in 0 ..< 1000 {
				if l.a.seq_out > 0 || l.a.level_at > 0 {
					break
				}
				sim_pass(&s, l.a, l.b)
				sim_pass(&s, l.b, l.a)
			}
			testing.expect(t, l.a.seq_out > 0 && l.a.level_at == 0, "never between")
			for len(l.a.input) > 0 {
				out := session_output(l.b)
				if len(out) == 0 {
					break
				}
				copied := slice.clone(out, context.temp_allocator)
				session_sent(l.b, len(out))
				testing.expect(t, session_input(l.a, copied))
			}
			testing.expect(t, l.a.level_at == 0 && len(l.a.input) == 0, "no longer between")
			scan := tree_scan(&dev.node, dev.node.cells, KEY_MIN, KEY_MAX)
			leaf, _ := tree_next(&scan)
			at := frame_begin(&f, .Ack)
			write_varint(&f, l.a.seq_out)
			write_pair(&f, Id{leaf.key[0], leaf.key[1]})
			frame_end(&f, at)
			session_input(l.a, f[:])
			sim_settle(&s)
			testing.expect(t, !dev.node.whole, "level, though something was refused")
		} else {
			testing.expect(t, sim_to_level(&s, l))
			at := frame_begin(&f, .Ack)
			write_varint(&f, 0)
			for i in 0 ..< 500 {
				write_pair(&f, Id{u64(1) << 32 | 7, u64(i)})
			}
			frame_end(&f, at)
			session_input(l.a, f[:])
			n := 0
			scan := tree_scan(&dev.node, dev.node.outbox, KEY_MIN, KEY_MAX)
			for _ in tree_next(&scan) {
				n += 1
			}
			testing.expectf(t, n < 10, "a peer put %d rows in the outbox", n)
		}
	}
}

@(test)
review5_ages_are_kept :: proc(t: ^testing.T) {
	state := seeded(81)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	DAY :: 24 * 3600 * 1000
	sim_put(&s, big, 1)
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	list := List{1 << 32 | 5, 5}
	tick :: proc(s: ^Sim, x: ^Sim_Node, after: u64) {
		s.now += after
		for y in s.nodes {
			y.node.now = sim_now(s, y)
		}
		test_retain(s.t, &x.node)
	}
	look :: proc(s: ^Sim, x: ^Sim_Node, list: List) {
		ui := sim_client(s, x)
		sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
		sim_settle(s)
		session_close(ui)
		sim_settle(s)
	}
	gone :: proc(s: ^Sim, x: ^Sim_Node) {
		#reverse for l, j in s.links {
			if l.a.node == &x.node || l.b.node == &x.node {
				sim_cut(s, j)
			}
		}
		testing.expect(s.t, store_sync(&x.node.store))
		node_destroy(&x.node)
		keyring_destroy(&x.keys)
		keyring_init(&x.keys, x.secret)
		if x.kept != nil {
			testing.expect(s.t, keyring_load(&x.keys, x.kept))
		}
		sim_boot(s, x)
		node_keep(&x.node, {age = 30 * DAY, bytes = 0})
	}
	node_keep(&phone.node, {age = 30 * DAY, bytes = 0})
	look(&s, phone, list)
	testing.expect(t, store_checkpoint(&phone.node.store))
	tick(&s, phone, 10_000)
	tick(&s, phone, 29 * DAY)
	look(&s, phone, list)
	tick(&s, phone, 10_000)
	gone(&s, phone)
	tick(&s, phone, 2 * DAY)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 1)
	tick(&s, phone, 10_000)
	gone(&s, phone)
	tick(&s, phone, 29 * DAY)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 0)
}

@(test)
review5_let_go_once :: proc(t: ^testing.T) {
	state := seeded(82)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	big.node.now = sim_now(&s, big)
	row := node_id(&big.node, 1)
	cells := make([dynamic]Cell, context.temp_allocator)
	for slot in PLACE ..< PLACE + 5 {
		body := make([]byte, 24, context.temp_allocator)
		put_u64(body, list[0])
		put_u64(body[8:], list[1])
		put_u64(body[16:], u64(slot))
		append(&cells, Cell{row, slot, .Place, node_stamp(&big.node), body})
	}
	append(&cells, Cell{row, DATA, .Value, node_stamp(&big.node), make([]byte, 10_000, context.temp_allocator)})
	testing.expect(t, node_write(&big.node, cells[:]))
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	node_keep(&phone.node, {age = 1000, bytes = 0})
	ui := sim_client(&s, phone)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	session_close(ui)
	sim_settle(&s)
	held := store_held(&phone.node.store)
	forgot := phone.node.forgot
	s.now += 5000
	phone.node.now = sim_now(&s, phone)
	test_retain(t, &phone.node)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 0)
	testing.expectf(t, phone.node.forgot - forgot == 6, "forgot %d cells of 6", phone.node.forgot - forgot)
	_ = held
}

@(test)
crash_tail_lets_go :: proc(t: ^testing.T) {
	state := seeded(91)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, phone := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 20 {
		sim_put(&s, big, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect(t, store_checkpoint(&phone.node.store))
	ui := sim_client(&s, phone)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
	sim_settle(&s)
	session_close(ui)
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 20)
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_put(&s, phone, 1000)
	testing.expect(t, store_sync(&phone.node.store))
	node_destroy(&phone.node)
	keyring_destroy(&phone.keys)
	keyring_init(&phone.keys, phone.secret)
	if phone.kept != nil {
		testing.expect(t, keyring_load(&phone.keys, phone.kept))
	}
	sim_boot(&s, phone)
	n := 0
	scan := tree_scan(&phone.node, phone.node.outbox, KEY_MIN, KEY_MAX)
	for _ in tree_next(&scan) {
		n += 1
	}
	testing.expectf(t, n == 1, "%d rows in the outbox, of which one is its own", n)
	node_keep(&phone.node, {age = 1000, bytes = 0})
	test_retain(t, &phone.node)
	s.now += 100_000
	phone.node.now = sim_now(&s, phone)
	test_retain(t, &phone.node)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 1)
	sim_link(&s, 1, 2)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&big.node.store, list_lo(list), list_hi(list)).count, 21)
	testing.expect_value(t, phone.node.outbox.root, 0)
}

@(test)
full_window_while_catching_up :: proc(t: ^testing.T) {
	state := seeded(92)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 1000 {
		sim_put(&s, big, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_settle(&s)
	ui := sim_client(&s, fresh)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
	out := session_output(ui)
	settled_now := false
	r := Reader{buf = out}
	for r.pos < len(out) {
		frame := read_bytes(&r)
		if Message(frame[0]) == .Synced {
			f := Reader{buf = frame[1:]}
			_ = read_varint(&f)
			settled_now = Synced_Flags(read_u8(&f)).settled
		}
	}
	session_sent(ui, len(out))
	testing.expect(t, settled_now, "a full replica with nobody to ask did not say its window was settled")
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&fresh.node.store, KEY_MIN, KEY_MAX).count, 1000)
	w := ui.watches[0]
	testing.expectf(t, store_range(&fresh.node.store, w.lo, w.hi).count == 50, "the window spans %d rows, not 50", store_range(&fresh.node.store, w.lo, w.hi).count)
	testing.expect(t, w.settled)
}

@(test)
waiting_window_stays_its_size :: proc(t: ^testing.T) {
	state := seeded(93)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	device := s.nodes[0]
	list := List{1 << 32 | 5, 5}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	ui := sim_client(&s, device)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true, counts = true})
	session_sent(ui, len(session_output(ui)))
	widest := 0
	for i in 0 ..< 2000 {
		sim_put(&s, device, u64(i))
		if i % 40 == 39 {
			session_sent(ui, len(session_output(ui)))
			w := ui.watches[0]
			widest = max(widest, store_range(&device.node.store, w.lo, w.hi).count)
		}
	}
	testing.expectf(t, widest <= 2 * 50 + 40, "a window of 50 came to span %d rows", widest)
	w := ui.watches[0]
	testing.expect(t, !w.settled)
	sim_settle(&s)
	for len(session_output(ui)) > 0 {
		session_sent(ui, len(session_output(ui)))
	}
	w = ui.watches[0]
	testing.expect(t, w.settled)
	for i in 2000 ..< 2200 {
		sim_put(&s, device, u64(i))
	}
	sim_settle(&s)
	for len(session_output(ui)) > 0 {
		session_sent(ui, len(session_output(ui)))
	}
	w = ui.watches[0]
	testing.expect(t, store_range(&device.node.store, w.lo, w.hi).count > 200, "an answered window stopped growing with its list")
}

@(test)
window_goes_before_the_rest :: proc(t: ^testing.T) {
	state := seeded(94)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 10_000 {
		sim_put(&s, big, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_settle(&s)
	ui := sim_client(&s, fresh)
	defer session_close(ui)
	sim_link(&s, 1, 2)
	up := s.links[1]
	for turn := 0; !up.a.ready || !up.b.ready; turn += 1 {
		test_rounds(t, turn, 100_000, "the link is never ready")
		sim_pass(&s, up.a, up.b)
		sim_pass(&s, up.b, up.a)
	}
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
	held_when_settled := -1
	for round := 0; round < 10_000; round += 1 {
		busy := false
		for l in s.links {
			busy |= sim_pass(&s, l.a, l.b)
			busy |= sim_pass(&s, l.b, l.a)
		}
		session_sent(ui, len(session_output(ui)))
		if held_when_settled < 0 && len(ui.watches) > 0 && ui.watches[0].settled {
			held_when_settled = store_range(&fresh.node.store, list_lo(list), list_hi(list)).count
		}
		if !busy {
			break
		}
	}
	testing.expect_value(t, store_range(&fresh.node.store, list_lo(list), list_hi(list)).count, 10_000)
	testing.expectf(t, held_when_settled >= 0 && held_when_settled < 5000, "the end of the list was had once %d rows of 10,000 were", held_when_settled)
	w := ui.watches[0]
	testing.expect_value(t, store_range(&fresh.node.store, w.lo, w.hi).count, 50)
}

@(private)
sim_put_big :: proc(s: ^Sim, x: ^Sim_Node, tag, order: u64, size: int) {
	s.now += 3
	x.node.now = sim_now(s, x)
	place: [24]byte
	put_u64(place[:], 1 << 32 | tag)
	put_u64(place[8:], tag)
	put_u64(place[16:], order)
	value := make([]byte, size)
	defer delete(value)
	id := node_id(&x.node, 1)
	_ = node_write(&x.node, {{id, PLACE, .Place, node_stamp(&x.node), place[:]}, {id, DATA, .Value, node_stamp(&x.node), value}})
	free_all(context.temp_allocator)
}

@(private)
sim_drain :: proc(ui: ^Session) {
	for len(session_output(ui)) > 0 {
		session_sent(ui, len(session_output(ui)))
	}
}

@(test)
review6_hurried_window_settles_after_its_rows :: proc(t: ^testing.T) {
	state := seeded(95)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner, phone := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	sim_put_big(&s, phone, 5, 0, 20_000)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	for i in 1 ..= 20 {
		sim_put_big(&s, owner, 5, u64(i), 20_000)
	}
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
	held_when_settled := -1
	for round := 0; round < 10_000; round += 1 {
		busy := false
		for l in s.links {
			busy |= sim_pass(&s, l.a, l.b)
			busy |= sim_pass(&s, l.b, l.a)
		}
		sim_drain(ui)
		if held_when_settled < 0 && ui.watches[0].settled {
			held_when_settled = store_range(&phone.node.store, list_lo(list), list_hi(list)).count
		}
		if !busy {
			break
		}
	}
	testing.expect_value(t, held_when_settled, 21)
}

@(test)
hurried_level_waits_for_what_changed :: proc(t: ^testing.T) {
	hurried_level(t, more = false)
}

@(test)
hurried_level_waits_for_more_than_goes_first :: proc(t: ^testing.T) {
	hurried_level(t, more = true)
}

@(private)
hurried_level :: proc(t: ^testing.T, more: bool) {
	state := seeded(98)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner, phone := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	ROWS :: 100
	put :: proc(s: ^Sim, x: ^Sim_Node, order: u64, id: Id = {}) -> Id {
		s.now += 3
		x.node.now = sim_now(s, x)
		place: [24]byte
		put_u64(place[:], 1 << 32 | 5)
		put_u64(place[8:], 5)
		put_u64(place[16:], order)
		if id != {} {
			_ = node_write(&x.node, {{id, PLACE, .Place, node_stamp(&x.node), place[:]}})
			free_all(context.temp_allocator)
			return id
		}
		value: [1000]byte
		row := node_id(&x.node, 1)
		_ = node_write(&x.node, {{row, PLACE, .Place, node_stamp(&x.node), place[:]}, {row, DATA, .Value, node_stamp(&x.node), value[:]}})
		free_all(context.temp_allocator)
		return row
	}
	rows: [ROWS]Id
	for i in 0 ..< ROWS {
		rows[i] = put(&s, owner, 10 * u64(i))
	}
	last := rows[ROWS - 1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	pt, at := s.links[0].a, s.links[0].b
	testing.expect(t, window_held(at) && at.window.size == WINDOW_MIN)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 1000, {data = true})
	sim_drain(ui)
	out := slice.clone(session_output(pt))
	session_sent(pt, len(out))
	testing.expect(t, session_input(at, out))
	delete(out)
	testing.expect_value(t, len(at.hurried), 1)

	for turn := 0; window_open(at); turn += 1 {
		test_rounds(t, turn, 100_000, "the window never shuts")
		out = slice.clone(session_output(at))
		session_sent(at, len(out))
		passed := testing.expect(t, len(out) > 0 && session_input(pt, out))
		delete(out)
		if !passed {
			return
		}
	}
	testing.expect(t, at.first_head < len(at.first))
	if more {
		value: [1000]byte
		for row in rows[:90] {
			s.now += 3
			owner.node.now = sim_now(&s, owner)
			_ = node_write(&owner.node, {{row, DATA, .Value, node_stamp(&owner.node), value[:]}})
			free_all(context.temp_allocator)
		}
	}
	put(&s, owner, 5, last)
	testing.expect(t, at.cursor < owner.node.events.next)
	out = slice.clone(session_output(at))
	session_sent(at, len(out))
	testing.expect(t, session_input(pt, out))
	delete(out)
	for task in at.first[at.first_head:] {
		testing.expect(t, task.kind != .Fill)
	}
	for w in at.watches {
		testing.expectf(t, !w.level || at.cursor == owner.node.events.next, "level with %d of %d changes said", at.cursor, owner.node.events.next)
		testing.expect(t, w.level != more)
	}

	sim_settle(&s)
	sim_drain(ui)
	count :: proc(x: ^Sim_Node, row: Id) -> (n: int) {
		cells := row_scan(&x.node.store, row)
		for _ in tree_next(&cells) {
			n += 1
		}
		return
	}
	testing.expect(t, count(owner, last) > 0)
	testing.expectf(t, count(phone, last) == count(owner, last), "the row moved has %d of its %d cells", count(phone, last), count(owner, last))
}

@(test)
hurried_level_has_the_room_live_text_took :: proc(t: ^testing.T) {
	state := seeded(99)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner, phone := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 10 {
		sim_put_big(&s, owner, 5, u64(i), 100)
	}
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at := s.links[0].b
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 1000, {data = true})
	for _ in 0 ..< 4 {
		sim_settle(&s)
		sim_drain(ui)
	}
	testing.expect_value(t, len(at.watches), 1)
	if len(at.watches) != 1 {
		return
	}
	w := at.watches[0]

	sim_put_big(&s, owner, 5, 100, 100)
	testing.expect(t, at.cursor < owner.node.events.next)
	queue(at, true, {kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = true})
	for &x in at.watches {
		x.level = false
	}
	at.peer_took = false
	resize(&at.out, len(at.out) + OUT_HIGH + 100)
	at.bulk_more = 8 << 10
	testing.expect(t, run_tasks(at))
	at.bulk_more = 0
	testing.expectf(t, at.cursor == owner.node.events.next, "what changed was not said: %d of %d", at.cursor, owner.node.events.next)
	testing.expect(t, at.watches[0].level, "the window was left unlevel for live text")
}

@(test)
review6_replaced_watch_is_not_hurried :: proc(t: ^testing.T) {
	state := seeded(96)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner := s.nodes[0]
	for i in 0 ..< 100 {
		sim_put_big(&s, owner, 5, u64(i), 20_000)
		sim_put_big(&s, owner, 6, u64(i), 100)
	}
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at := s.links[0].b
	a, b := List{1 << 32 | 5, 5}, List{1 << 32 | 6, 6}
	sim_watch(at, 10, list_lo(a), list_hi(a), 200, {data = true})
	testing.expect(t, slice.contains(at.hurried[:], 10))
	_ = session_output(at)
	sim_watch(at, 10, list_lo(b), list_hi(b), 0, {data = true, known = true})
	_ = session_output(at)
	testing.expect(t, !slice.contains(at.hurried[:], 10), "a watch replaced stayed hurried for what replaced it")
}

@(test)
review6_window_gone_on_from_is_not_cut :: proc(t: ^testing.T) {
	state := seeded(97)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	owner := s.nodes[0]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 100 {
		sim_put(&s, owner, u64(100 + i))
	}
	ui := sim_client(&s, owner)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true, counts = true})
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
	page := ui.watches[0]
	sim_watch(ui, 2, list_lo(list), page.lo, 50, {data = true, live = true, back = true, counts = true})
	sim_drain(ui)
	for i in 200 ..< 300 {
		sim_put(&s, owner, u64(i))
	}
	sim_drain(ui)
	find :: proc(ui: ^Session, id: u64) -> Watch {
		for w in ui.watches {
			if w.id == id {
				return w
			}
		}
		return {}
	}
	testing.expect(t, find(ui, 1).lo == page.lo)
	sim_link(&s, 0, 1)
	up := s.links[0]
	for turn := 0; !up.a.ready || !up.b.ready; turn += 1 {
		test_rounds(t, turn, 100_000, "the link is never ready")
		sim_pass(&s, up.a, up.b)
		if !up.a.ready {
			sim_pass(&s, up.b, up.a)
		}
	}
	sim_put(&s, owner, 300)
	sim_drain(ui)
	testing.expect(t, !find(ui, 1).settled, "a full replica said its window was settled while it waited for another")
	testing.expect(t, find(ui, 1).lo == page.lo, "a window gone on from was cut short before the answer")
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, find(ui, 1).settled)
	testing.expect(t, find(ui, 1).lo == find(ui, 2).hi, "a window gone on from was cut short by the answer")
}

@(test)
review6_hushed_relay_owes_nothing :: proc(t: ^testing.T) {
	state := seeded(98)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	a := s.nodes[0]
	list := List{1 << 32 | 5, 5}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	sim_put(&s, a, 1)
	ui := sim_client(&s, a)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
	to_relay: ^Session
	for l in s.links {
		if l.an == 0 && l.bn == 2 {
			to_relay = l.a
		}
	}
	testing.expect(t, len(to_relay.owed) == 1)
	sim_link(&s, 0, 1)
	direct := s.links[len(s.links) - 1]
	for round := 0; round < 1000 && !to_relay.paused; round += 1 {
		sim_pass(&s, direct.a, direct.b)
		sim_pass(&s, direct.b, direct.a)
	}
	testing.expect(t, to_relay.paused, "the relay was not hushed")
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled, "a window stayed waiting for a relay hushed")
	testing.expect(t, !to_relay.paused || len(to_relay.owed) == 0, "a relay hushed was still owed")
}

@(test)
review6_roster_leaves_alone_settled :: proc(t: ^testing.T) {
	state := seeded(99)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	owner := s.nodes[0]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 10 {
		sim_put(&s, owner, u64(i))
	}
	ui := sim_client(&s, owner)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
	sim_rotate(&s, restore = true)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled, "a new roster unsettled a full replica's window, with nobody to settle it again")
}

@(test)
review6_reoffer_goes_at_once :: proc(t: ^testing.T) {
	state := seeded(100)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	phone := s.nodes[1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	phone.node.now = sim_now(&s, phone)
	id := node_id(&phone.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	_ = node_write(&phone.node, {{id, PLACE, .Place, node_stamp(&phone.node), place[:]}})
	sim_settle(&s)
	ps := s.links[0].a
	testing.expect(t, len(session_output(ps)) == 0)
	tree_put(&phone.node, &phone.node.outbox, {id[0], id[1], 0, 0, 0}, {})
	append(&ps.tasks, Task{kind = .Cell, row = id, lo = {id[0], id[1], u64(DATA) << 8, 0, 1}})
	append(&ps.reoffer, id)
	testing.expect(t, len(session_output(ps)) > 0, "a row to offer again waited for something else to be said")
	free_all(context.temp_allocator)
}

@(test)
reoffered_is_queued_once :: proc(t: ^testing.T) {
	state := seeded(152)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	phone := s.nodes[1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	phone.node.now = sim_now(&s, phone)
	id := node_id(&phone.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	_ = node_write(&phone.node, {{id, PLACE, .Place, node_stamp(&phone.node), place[:]}})
	value := make([]byte, 4096, context.temp_allocator)
	for i in 0 ..< 120 {
		_ = node_write(&phone.node, {{id, DATA + Slot(i), .Value, node_stamp(&phone.node), value}})
	}
	sim_settle(&s)
	ps := s.links[0].a
	testing.expect(t, len(session_output(ps)) == 0)
	tree_put(&phone.node, &phone.node.outbox, {id[0], id[1], 0, 0, 0}, {})
	append(&ps.tasks, Task{kind = .Cell, row = id, lo = {id[0], id[1], u64(DATA) << 8, 0, 1}})
	append(&ps.reoffer, id)
	testing.expect(t, len(session_output(ps)) > 0)
	_, found := ps.queued[0][id]
	testing.expect(t, found, "a row offered again, still to be sent, is not where queue would find it")
	free_all(context.temp_allocator)
}

@(test)
outbox_is_queued_once :: proc(t: ^testing.T) {
	state := seeded(153)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	phone := s.nodes[1]
	sim_link(&s, 1, 0)
	sim_settle(&s)
	phone.node.now = sim_now(&s, phone)
	id := node_id(&phone.node, 1)
	place: [24]byte
	put_u64(place[:], 1 << 32 | 5)
	put_u64(place[8:], 5)
	_ = node_write(&phone.node, {{id, PLACE, .Place, node_stamp(&phone.node), place[:]}})
	sim_settle(&s)
	ps := s.links[0].a
	tree_put(&phone.node, &phone.node.outbox, {id[0], id[1], 0, 0, 0}, {})
	rows :: proc(s: ^Session, id: Id) -> (n: int) {
		for task in s.tasks[s.task_head:] {
			n += int(task.kind == .Row && task.row == id)
		}
		return
	}
	outbox_send(ps)
	outbox_send(ps)
	testing.expect_value(t, rows(ps, id), 1)
	sim_settle(&s)
	free_all(context.temp_allocator)
}

@(test)
review7_uncut_window_is_asked_for_whole :: proc(t: ^testing.T) {
	state := seeded(101)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner, phone := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 100 ..< 200 {
		sim_put(&s, phone, u64(i))
	}
	sim_link(&s, 1, 0)
	sim_settle(&s)
	sim_cut(&s, 0)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true, counts = true})
	sim_drain(ui)
	page := ui.watches[0]
	sim_watch(ui, 2, list_lo(list), page.lo, 50, {data = true, live = true, back = true, counts = true})
	sim_drain(ui)
	sim_put(&s, owner, 165)
	for i in 200 ..< 230 {
		sim_put(&s, owner, u64(i))
	}
	sim_link(&s, 1, 0)
	sim_settle(&s)
	sim_drain(ui)
	find :: proc(ui: ^Session, id: u64) -> Watch {
		for w in ui.watches {
			if w.id == id {
				return w
			}
		}
		return {}
	}
	w := find(ui, 1)
	testing.expect(t, w.lo == page.lo)
	testing.expect(t, w.settled)
	testing.expect_value(t, store_range(&phone.node.store, w.lo, w.hi).count, store_range(&owner.node.store, w.lo, w.hi).count)
	sim_put(&s, owner, 166)
	sim_settle(&s)
	sim_drain(ui)
	w = find(ui, 1)
	testing.expect_value(t, store_range(&phone.node.store, w.lo, w.hi).count, store_range(&owner.node.store, w.lo, w.hi).count)
}

@(test)
review7_no_sleep_with_first :: proc(t: ^testing.T) {
	state := seeded(102)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 100 {
		sim_put(&s, s.nodes[0], u64(i))
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	list := List{1 << 32 | 5, 5}
	sim_watch(at, 7, list_lo(list), list_hi(list), 50, {data = true, back = true})
	testing.expect(t, len(at.first) > 0)
	saved: [dynamic]byte
	defer delete(saved)
	testing.expect(t, !session_save(at, &saved), "a relay would sleep with a window's answer still to give")
}

@(test)
review7_bounded_before_told :: proc(t: ^testing.T) {
	state := seeded(103)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	owner := s.nodes[0]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 10 {
		sim_put(&s, owner, u64(i))
	}
	ui := sim_client(&s, owner)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true, counts = true})
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
	sim_link(&s, 0, 1)
	up := s.links[0]
	for turn := 0; !up.a.ready || !up.b.ready; turn += 1 {
		test_rounds(t, turn, 100_000, "the link is never ready")
		sim_pass(&s, up.a, up.b)
		if !up.a.ready {
			sim_pass(&s, up.b, up.a)
		}
	}
	for i := 10; i < 410 || !ui.missed; i += 1 {
		sim_put(&s, owner, u64(i))
	}
	sim_drain(ui)
	w := ui.watches[0]
	testing.expectf(t, store_range(&owner.node.store, w.lo, w.hi).count <= 100, "a window of 50 spans %d rows", store_range(&owner.node.store, w.lo, w.hi).count)
	testing.expect(t, !w.settled)
}

@(test)
review7_hushed_relay_said_nothing :: proc(t: ^testing.T) {
	state := seeded(104)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	a := s.nodes[0]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 100 {
		sim_put(&s, a, u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	ui := sim_client(&s, a)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true, counts = true})
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
	to_relay := s.links[0].a
	sim_link(&s, 0, 1)
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, to_relay.paused, "the relay was not hushed")
	for it in a.node.interests {
		for r in it.reports {
			testing.expect(t, r.session != to_relay.id, "a relay hushed still stood for a window")
		}
	}
	sim_cut(&s, len(s.links) - 1)
	sim_drain(ui)
	testing.expect(t, !to_relay.paused)
	testing.expect(t, !ui.watches[0].settled, "a window was settled while the relay it waits for had yet to answer")
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
}

@(test)
review8_narrow_answers_not_believed :: proc(t: ^testing.T) {
	state := seeded(105)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	phone := s.nodes[2]
	list := List{1 << 32 | 5, 5}
	for i in 100 ..< 200 {
		sim_put(&s, phone, u64(i))
	}
	sim_link(&s, 2, 0)
	sim_link(&s, 2, 1)
	sim_settle(&s)
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true, counts = true})
	sim_settle(&s)
	sim_drain(ui)
	page := ui.watches[0]
	testing.expect(t, page.settled)
	sim_watch(ui, 2, list_lo(list), page.lo, 50, {data = true, live = true, back = true, counts = true})
	sim_settle(&s)
	sim_drain(ui)
	it := &phone.node.interests[0]
	for &x in phone.node.interests {
		if x.watch.id == 1 {
			it = &x
		}
	}
	id, reports := it.id, len(it.reports)
	testing.expect_value(t, reports, 2)
	inside: Key
	scan := tree_scan(&phone.node, phone.node.shelf, page.lo, page.hi)
	seen := 0
	for leaf in tree_next(&scan) {
		if seen == 10 {
			inside = leaf.key
			break
		}
		seen += 1
	}
	rogue := s.links[1].a
	for _ in 0 ..< 5 {
		f: [dynamic]byte
		at := frame_begin(&f, .Synced)
		write_varint(&f, it.id)
		flags := Synced_Flags{settled = true}
		write_u8(&f, u8(flags))
		write_key(&f, inside)
		write_key(&f, list_hi(list))
		write_varint(&f, 60)
		write_varint(&f, 0)
		frame_end(&f, at)
		testing.expect(t, session_input(rogue, f[:]))
		delete(f)
		sim_drain(ui)
	}
	testing.expect(t, it.id == id, "a window was asked for again on the word of one that was not asked")
	testing.expect_value(t, len(it.reports), reports)
	testing.expect(t, ui.watches[0].settled)
	free_all(context.temp_allocator)
}

@(test)
catching_up_is_sent_once :: proc(t: ^testing.T) {
	state := seeded(106)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	writer, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 3000 {
		sim_put_big(&s, writer, 5, u64(i), 200)
	}
	sim_link(&s, 0, 2)
	up := s.links[0]
	for _ in 0 ..< 4 {
		sim_pass(&s, up.a, up.b)
		sim_pass(&s, up.b, up.a)
	}
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&fresh.node.store, list_lo(list), list_hi(list)).count, 3000)
	sent: u64
	for l in s.links {
		if l.an == 1 {
			sent = l.b.taken
		}
	}
	whole := u64(3000 * 300)
	testing.expectf(t, sent < 2 * whole, "%d bytes were sent to bring level %d bytes' worth", sent, whole)
}

@(test)
missing_only_theirs_is_missing_nothing :: proc(t: ^testing.T) {
	state := seeded(107)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	writer, fresh := s.nodes[0], s.nodes[1]
	for i in 0 ..< 3000 {
		sim_put_big(&s, writer, 5, u64(i), 200)
	}
	sim_link(&s, 0, 2)
	sim_settle(&s)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	list := List{1 << 32 | 5, 5}
	testing.expect_value(t, store_range(&fresh.node.store, list_lo(list), list_hi(list)).count, 3000)
	for l in s.links {
		if l.an == 1 {
			testing.expectf(t, l.a.roots_gen == 0, "it asked for everything afresh %d times", l.a.roots_gen)
		}
	}
}

@(test)
queued_once :: proc(t: ^testing.T) {
	state := seeded(108)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	list := List{1 << 32 | 5, 5}
	key := Key{list_lo(list)[0], list_lo(list)[1], 7, 1, 2}
	other := Key{list_lo(list)[0], list_lo(list)[1], 9, 3, 4}
	base := len(at.tasks)
	push_row(at, key_row(key), false)
	push_row(at, key_row(key), false)
	testing.expect_value(t, len(at.tasks) - base, 1)
	resize(&at.tasks, base)
	push_row(at, key_row(key), false)
	testing.expect_value(t, len(at.tasks) - base, 1)
	at.tasks[base].lo = key_next(Key{key[0], key[1], 0, 0, 0})
	push_row(at, key_row(key), false)
	testing.expect_value(t, len(at.tasks) - base, 2)
	queue(at, false, {kind = .Fill, lo = list_lo(list), hi = list_hi(list)})
	push_range(at, other, key_next(other), 0, false)
	push_range(at, key, list_hi(list), 0, false)
	testing.expect_value(t, len(at.tasks) - base, 3)
	at.tasks[len(at.tasks) - 1].lo = key_next(other)
	push_range(at, key, list_hi(list), 0, false)
	testing.expect_value(t, len(at.tasks) - base, 4)
	at.hurrying = true
	push_row(at, key_row(other), true)
	push_range(at, other, key_next(other), 0, false)
	at.hurrying = false
	testing.expect_value(t, len(at.first), 2)
	clear(&at.tasks)
	clear(&at.first)
	at.task_head, at.first_head = 0, 0
}

@(test)
tasks_done_let_go_of :: proc(t: ^testing.T) {
	state := seeded(109)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	list := List{1 << 32 | 5, 5}
	row :: proc(i: int) -> Id {return {1 << 32 | 5, u64(1000 + i)}}
	base := len(at.tasks)
	for i in 0 ..< 200 {
		push_row(at, row(i), false)
	}
	queue(at, false, {kind = .Fill, lo = list_lo(list), hi = list_hi(list)})
	at.task_head = base + 150
	sent := len(at.out)
	resize(&at.out, len(at.out) + OUT_HIGH + 1)
	_ = session_output(at)
	testing.expectf(t, len(at.tasks) == 51 && at.task_head == 0, "%d tasks held, %d of them done, of 51 still to do", len(at.tasks), at.task_head)
	testing.expectf(t, len(at.queued[0]) <= 50, "%d rows said to be queued, of 50 still to be sent", len(at.queued[0]))
	n := len(at.tasks)
	push_row(at, row(170), false)
	testing.expect_value(t, len(at.tasks), n)
	testing.expect(t, fill_covers(at, list_lo(list), list_hi(list), false), "what a Fill still to come sends is not found")
	push_row(at, row(10), false)
	testing.expect_value(t, len(at.tasks), n + 1)
	resize(&at.out, sent)
	clear(&at.tasks)
	clear(&at.queued[0])
	clear(&at.fills[0])
	at.task_head, at.fills_head[0] = 0, 0
	at.fill_stale[0] ||= at.fill_ready
}

@(test)
tasks_compacted_alone :: proc(t: ^testing.T) {
	state := seeded(110)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	row :: proc(i: int) -> Id {return {1 << 32 | 5, u64(1000 + i)}}
	for i in 0 ..< 5000 {
		push_row(at, row(i), false)
	}
	sent := len(at.out)
	resize(&at.out, len(at.out) + OUT_HIGH + 1)
	most := 0
	for round in 0 ..< 10 {
		for i in 0 ..< 128 {
			push_row(at, row(100_000 + round * 128 + i), true)
		}
		at.first_head = len(at.first)
		at.task_head = 0
		work := tasks_compact_work
		_ = session_output(at)
		most = max(most, tasks_compact_work - work)
	}
	testing.expectf(t, most <= 2 * 128, "letting go of 128 tasks done in `first` looked at %d, with 5000 in `tasks`", most)
	testing.expect(t, !at.fill_stale[0], "the index of `tasks` is made again for what was let go of in `first`")
	resize(&at.out, sent)
	clear(&at.tasks)
	clear(&at.first)
	clear(&at.queued[0])
	clear(&at.queued[1])
	at.task_head, at.first_head = 0, 0
}

@(test)
a_queue_emptied_keeps_nothing :: proc(t: ^testing.T) {
	state := seeded(151)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	row :: proc(i: int) -> Id {return {1 << 32 | 5, u64(1000 + i)}}
	push_row(at, row(0), false)
	sent := len(at.out)
	resize(&at.out, len(at.out) + OUT_HIGH + 1)
	for round in 0 ..< 200 {
		for i in 0 ..< 10 {
			push_row(at, row(1 + round * 10 + i), true)
		}
		at.first_head = len(at.first)
		_ = session_output(at)
	}
	testing.expectf(t, len(at.queued[1]) <= 10, "%d rows said to be queued in `first`, which is empty", len(at.queued[1]))

	list := List{1 << 32 | 5, 5}
	queue(at, false, {kind = .Fill, lo = list_lo(list), hi = list_hi(list)})
	queue(at, true, {kind = .Fill, lo = list_lo(list), hi = list_hi(list)})
	at.fill_stale = {true, true}
	testing.expect(t, fill_covers(at, list_lo(list), list_hi(list), true))
	testing.expect(t, at.fill_stale[0], "the index of `tasks` made again for a look at `first`")
	_ = fill_index(at, false)
	testing.expect(t, !at.fill_stale[0])
	resize(&at.out, sent)
	clear(&at.tasks)
	clear(&at.first)
	clear(&at.queued[0])
	clear(&at.queued[1])
	clear(&at.fills[0])
	clear(&at.fills[1])
	at.task_head, at.first_head, at.fills_head = 0, 0, {}
	at.fill_stale = {at.fill_ready, at.fill_ready}
}

@(test)
unfilled_only_compared :: proc(t: ^testing.T) {
	state := seeded(109)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 100 {
		sim_put(&s, s.nodes[0], u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	at: ^Session
	for l in s.links {
		if l.an == 1 {
			at = l.b
		}
	}
	testing.expect(t, len(at.watches) > 0)
	w := &at.watches[0]
	queue(at, false, {kind = .Fill, watch = w.id, owed = true, lo = w.lo, hi = w.hi})
	before := len(at.out)
	recon_unfilled(at, w)
	testing.expect_value(t, len(at.out), before)
	clear(&at.tasks)
	at.task_head = 0
	free_all(context.temp_allocator)
}

@(test)
a_value_and_a_bundle_of_one_stamp_settle_alike :: proc(t: ^testing.T) {
	for way in 0 ..< 2 {
		state := seeded(77 + u64(way))
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
		defer sim_destroy(&s)
		a, b := s.nodes[way], s.nodes[1 - way]
		list := List{1 << 32 | 5, 5}
		row := node_id(&a.node, 1)
		place: [24]byte
		put_u64(place[:], list[0])
		put_u64(place[8:], list[1])
		put_u64(place[16:], 1)
		s.now += 3
		a.node.now = sim_now(&s, a)
		b.node.now = sim_now(&s, b)
		body := []byte{1, 2, 3, 4}
		testing.expect(t, node_write(&a.node, {{row, PLACE, .Place, node_stamp(&a.node), place[:]}}))
		testing.expect(t, node_write(&a.node, {{row, DATA, .Value, node_stamp(&a.node), body}}))
		first, second := node_stamp(&a.node), node_stamp(&a.node)
		testing.expect(t, node_write(&a.node, {{row, DATA, .Piece, first, body}}))
		testing.expect(t, node_write(&a.node, {{row, DATA, .Piece, second, body}}))
		named := make([dynamic]byte, context.temp_allocator)
		write_u32(&named, 2)
		write_stamp(&named, first)
		write_stamp(&named, second)
		for stamp in ([]Stamp{first, second}) {
			write_stamp(&named, stamp)
			write_u64(&named, 0)
			write_bytes(&named, body)
		}
		shared := node_stamp(&a.node)
		testing.expect(t, node_write(&a.node, {{row, DATA, .Bundle, shared, named[:]}}))
		b.node.clock = max(b.node.clock, shared.time)
		testing.expect(t, node_write(&b.node, {{row, DATA, .Value, shared, body}}))
		later := node_stamp(&a.node)
		testing.expect(t, node_write(&a.node, {{row, DATA, .Piece, later, body}}))
		testing.expect(t, row_print(&a.node.store, row) != row_print(&b.node.store, row))
		sim_link(&s, 0, 1)
		sim_settle(&s)
		testing.expectf(t, row_print(&a.node.store, row) == row_print(&b.node.store, row), "the two nodes hold different cells, way %d", way)
		for x in ([]^Sim_Node{a, b}) {
			_, value := store_cell(&x.node.store, row, DATA, .Value, shared)
			_, bundle := store_cell(&x.node.store, row, DATA, .Bundle, shared)
			_, piece := store_cell(&x.node.store, row, DATA, .Piece, first)
			_, after := store_cell(&x.node.store, row, DATA, .Piece, later)
			testing.expectf(t, value && !bundle && !piece && after, "way %d: value %v, bundle %v, piece %v, later piece %v", way, value, bundle, piece, after)
		}
		l := s.links[0]
		at := l.a if l.an == way else l.b
		want := make([dynamic]byte, context.temp_allocator)
		write_u8(&want, 1)
		write_varint(&want, 1)
		write_pair(&want, row)
		scan := row_scan(&a.node.store, row)
		held := make([dynamic]Cell, context.temp_allocator)
		for leaf in tree_next(&scan) {
			c, _ := cell_unkey(leaf)
			if c.stamp == shared {
				c.kind = .Bundle
			}
			append(&held, c)
		}
		write_varint(&want, u64(len(held)))
		for c in held {
			write_u8(&want, u8(c.kind))
			write_u8(&want, u8(c.slot))
			write_stamp(&want, c.stamp)
		}
		before := len(at.tasks)
		r := Reader{buf = want[:]}
		on_want(at, &r)
		key := cell_key(row, DATA, .Value, shared)
		asked := false
		for x in at.tasks[before:] {
			asked ||= x.kind == .Cell && x.row == row && !key_less(key, x.lo) && !key_less(x.hi, key)
		}
		testing.expectf(t, asked, "way %d: a peer that holds the bundle is not sent the value", way)
		free_all(context.temp_allocator)
	}
}

@(test)
a_row_left_off_stays_in_the_outbox :: proc(t: ^testing.T) {
	state := seeded(123)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	desk, dev := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	l := s.links[0]
	at := l.b
	list := List{1 << 32 | 5, 5}
	row := node_id(&dev.node, 1)
	place: [24]byte
	put_u64(place[:], list[0])
	put_u64(place[8:], list[1])
	put_u64(place[16:], 1)
	s.now += 3
	dev.node.now = sim_now(&s, dev)
	testing.expect(t, node_write(&dev.node, {{row, PLACE, .Place, node_stamp(&dev.node), place[:]}}))
	value := make([]byte, 4096, context.temp_allocator)
	for i in 0 ..< 120 {
		testing.expect(t, node_write(&dev.node, {{row, DATA + Slot(i), .Value, node_stamp(&dev.node), value}}))
	}
	in_outbox :: proc(x: ^Sim_Node, row: Id) -> bool {
		_, ok := tree_get(&x.node, x.node.outbox, {row[0], row[1], 0, 0, 0})
		return ok
	}
	testing.expect(t, in_outbox(dev, row), "the row is not in the outbox")
	at.cursor = dev.node.store.events.next
	key := place_key(list, 1, row)
	queue(at, false, {kind = .Fill, lo = key, hi = key_next(key)})
	out := slice.clone(session_output(at), context.temp_allocator)
	session_sent(at, len(out))
	left_off := false
	for x in at.tasks[at.task_head:] {
		left_off ||= x.kind == .Fill && x.at != {}
	}
	testing.expect(t, left_off, "the Fill did not leave off in the midst of the row: the test does not test")
	testing.expect(t, session_input(l.a, out))
	testing.expect(t, node_sync(&desk.node))
	ack := slice.clone(session_output(l.a), context.temp_allocator)
	session_sent(l.a, len(ack))
	testing.expect(t, session_input(at, ack))
	testing.expect(t, in_outbox(dev, row), "the outbox let go of a row of which most was still to be sent")
	sim_settle(&s)
	testing.expect_value(t, row_print(&desk.node.store, row), row_print(&dev.node.store, row))
	free_all(context.temp_allocator)
}

@(test)
a_fill_sends_only_what_is_still_watched :: proc(t: ^testing.T) {
	state := seeded(124)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 300 {
		sim_put_big(&s, s.nodes[0], 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at := s.links[0].b
	testing.expect(t, !at.peer_full)
	at.peer_took = false
	list := List{1 << 32 | 5, 5}
	sim_watch(at, 7, list_lo(list), list_hi(list), 0, {data = true, known = true})
	first := len(session_output(at))
	session_sent(at, first)
	testing.expect(t, !tasks_idle(at), "the Fill was done at once: the test does not test")
	f: [dynamic]byte
	defer delete(f)
	frame := frame_begin(&f, .Unwatch)
	write_varint(&f, 7)
	frame_end(&f, frame)
	testing.expect(t, session_input(at, f[:]))
	testing.expect_value(t, len(at.watches), 0)
	after := 0
	for len(session_output(at)) > 0 {
		after += len(session_output(at))
		session_sent(at, len(session_output(at)))
	}
	testing.expectf(t, after < 1024, "%d bytes were sent after the watch was let go of (%d before)", after, first)
	free_all(context.temp_allocator)
}

@(test)
watched_again_is_filled_once :: proc(t: ^testing.T) {
	state := seeded(125)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 100 {
		sim_put(&s, s.nodes[0], u64(i))
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	list := List{1 << 32 | 5, 5}
	fills :: proc(s: ^Session) -> (n: int) {
		for x in s.tasks[s.task_head:] {
			n += int(x.kind == .Fill)
		}
		for x in s.first[s.first_head:] {
			n += int(x.kind == .Fill)
		}
		return
	}
	for _ in 0 ..< 50 {
		sim_watch(at, 7, list_lo(list), list_hi(list), 0, {data = true, known = true})
	}
	testing.expect_value(t, fills(at), 1)
	sim_settle(&s)
	free_all(context.temp_allocator)
}

@(test)
fills_queued_are_all_looked_at :: proc(t: ^testing.T) {
	state := seeded(126)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	GAPS :: LIST_MAX + 10
	for i in 0 ..= GAPS {
		sim_put(&s, s.nodes[0], u64(2 * i))
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	list := List{1 << 32 | 5, 5}
	tasks :: proc(s: ^Session) -> int {
		return len(s.tasks) - s.task_head + len(s.first) - s.first_head
	}
	sim_compare_again(t, at, 1)
	recon := make([dynamic]byte, context.temp_allocator)
	at_ := frame_begin(&recon, .Recon)
	write_varint(&recon, sim_compared(t, at, 1) << 1)
	write_key(&recon, scope_lo(1))
	write_key(&recon, scope_hi(1))
	append(&recon, u8(Part.List))
	write_varint(&recon, GAPS)
	prev: Key
	for i in 0 ..< GAPS {
		key := place_key(list, u64(2 * i + 1), {1 << 32, 1000 + u64(i)})
		write_key_delta(&recon, prev, key)
		write_u64(&recon, 0)
		prev = key
	}
	frame_end(&recon, at_)
	before := tasks(at)
	testing.expect(t, session_input(at, recon[:]))
	testing.expect_value(t, tasks(at) - before, GAPS + 1)
	whole := make([dynamic]byte, context.temp_allocator)
	at_ = frame_begin(&whole, .Recon)
	write_varint(&whole, sim_compared(t, at, 1) << 1)
	write_key(&whole, scope_lo(1))
	write_key(&whole, scope_hi(1))
	append(&whole, u8(Part.Print))
	write_varint(&whole, 0)
	write_u64(&whole, 0)
	write_u64(&whole, 0)
	frame_end(&whole, at_)
	before = tasks(at)
	for _ in 0 ..< 50 {
		testing.expect(t, session_input(at, whole[:]))
	}
	testing.expect_value(t, tasks(at) - before, 1)
	clear(&at.tasks)
	clear(&at.first)
	at.task_head, at.first_head = 0, 0
	free_all(context.temp_allocator)

	ranges :: proc(i: int) -> (lo, hi: Key) {
		lo = Key{1 << 32 | 5, 5, u64(10 * i), 0, 0}
		return lo, key_next(lo)
	}
	queue(at, false, {kind = .Synced, watch = 999})
	small_lo, small_hi := ranges(1)
	push_range(at, small_lo, small_hi, 0, false)
	m := session_mark(at)
	push_range(at, scope_lo(1), scope_hi(1), 0, false)
	testing.expect_value(t, len(at.tasks), 3)
	session_restore(at, &m)
	push_range(at, small_lo, small_hi, 0, false)
	testing.expect_value(t, len(at.tasks), 2)
	m = session_mark(at)
	for i in 2 ..< 18 {
		lo, hi := ranges(i)
		push_range(at, lo, hi, 0, false)
	}
	session_restore(at, &m)
	for i in 0 ..< 16 {
		queue(at, false, {kind = .Row, row = {1 << 32, 5000 + u64(i)}})
	}
	push_range(at, scope_lo(1), scope_hi(1), 0, false)
	n := len(at.tasks)
	push_range(at, scope_lo(1), scope_hi(1), 0, false)
	testing.expect_value(t, len(at.tasks), n)
	clear(&at.tasks)
	at.task_head = 0
	free_all(context.temp_allocator)
}

@(test)
a_window_begun_again_is_filled_after :: proc(t: ^testing.T) {
	state := seeded(128)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 100 {
		sim_put(&s, x, u64(i))
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	mid := Key{list[0], list[1], 10, 0, 0}
	sim_watch(ui, 7, list_lo(list), mid, 0, {data = true, live = true})
	sim_drain(ui)
	for &w in ui.watches {
		testing.expect(t, w.id != 7 || w.level, "the window was never level")
	}
	queue(ui, false, {kind = .Fill, watch = 8, owed = true, lo = list_lo(list), hi = list_hi(list)})
	resync(ui)
	restart := -1
	for x, i in ui.tasks[ui.task_head:] {
		if x.kind == .Synced && x.restart && x.watch == 7 {
			restart = ui.task_head + i
		}
	}
	testing.expect(t, restart >= 0, "nothing says the window begins again: the test does not test")
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true})
	after := false
	for x, i in ui.tasks[ui.task_head:] {
		at := ui.task_head + i
		after ||= at > restart && x.kind == .Fill && !key_less(list_lo(list), x.lo) && !key_less(x.hi, list_hi(list))
	}
	testing.expect(t, after, "nothing after what says the window begins again sends what it asked for")
	sim_drain(ui)
	free_all(context.temp_allocator)
}

@(test)
nothing_before_a_window_begun_again_counts :: proc(t: ^testing.T) {
	state := seeded(129)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 20 {
		sim_put(&s, x, u64(i))
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true})
	sim_drain(ui)
	row := Id{1 << 32, 77}
	push_row(ui, row, false)
	push_row(ui, row, true)
	resync(ui)
	testing.expect(t, restart_pending(ui) >= 0, "nothing says the window begins again: the test does not test")
	tasks, first := len(ui.tasks), len(ui.first)
	push_row(ui, row, false)
	push_row(ui, row, true)
	testing.expect_value(t, len(ui.tasks), tasks + 1)
	testing.expect_value(t, len(ui.first), first + 1)
	mine := store_range(&x.node.store, list_lo(list), list_hi(list))
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Watch)
	write_varint(&f, 7)
	flags := Watch_Flags{data = true, live = true, known = true}
	write_u8(&f, u8(flags))
	write_key(&f, list_lo(list))
	write_key(&f, list_hi(list))
	write_varint(&f, 0)
	write_varint(&f, u64(mine.count))
	write_pair(&f, mine.print)
	frame_end(&f, at)
	out := len(ui.out)
	tasks = len(ui.tasks)
	testing.expect(t, session_input(ui, f[:]))
	testing.expect_value(t, len(ui.out), out)
	testing.expect(t, fill_covers(ui, list_lo(list), list_hi(list), false), "the window was taken to be level with what the client held before it began again")
	synced := false
	for x in ui.tasks[tasks:] {
		synced ||= x.kind == .Synced && x.watch == 7 && !x.restart
	}
	testing.expect(t, synced, "nothing says the window asked for is level")
	tasks = len(ui.tasks)
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true})
	fills := 0
	for x in ui.tasks[tasks:] {
		fills += int(x.kind == .Fill)
	}
	testing.expect_value(t, fills, 0)
	sim_drain(ui)
	free_all(context.temp_allocator)
}

@(private)
sim_said :: proc(ui: ^Session) -> []byte {
	said := make([dynamic]byte, context.temp_allocator)
	for {
		out := session_output(ui)
		if len(out) == 0 {
			break
		}
		append(&said, ..out)
		session_sent(ui, len(out))
	}
	return said[:]
}

@(private)
sim_rows_by_level :: proc(said: []byte, lo, hi: Key, restart: bool) -> (compared_before: bool, rows: int, level: bool) {
	begun := !restart
	seen := make(map[Id]bool, context.temp_allocator)
	r := Reader{buf = said}
	for r.pos < len(r.buf) && !r.bad && !level {
		frame := read_bytes(&r)
		g := Reader{buf = frame[1:]}
		#partial switch Message(frame[0]) {
		case .Recon:
			compared_before ||= !begun && read_varint(&g) >> 1 == 7
		case .Cells:
			_ = read_varint(&g)
			prev: Id
			for g.pos < len(g.buf) {
				c, ok := read_cell(&g, prev)
				if !ok {
					break
				}
				prev = c.row
				seen[c.row] = true
			}
		case .Synced:
			if read_varint(&g) != 7 {
				continue
			}
			flags := Synced_Flags(read_u8(&g))
			from, to := read_key(&g), read_key(&g)
			if flags.restart && restart {
				begun = true
				clear(&seen)
			} else if begun && !flags.restart && from == lo && to == hi {
				level = true
			}
		}
	}
	return compared_before, len(seen), level
}

@(test)
a_window_asked_for_while_begun_again_is_sent_whole :: proc(t: ^testing.T) {
	state := seeded(135)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 20 {
		sim_put(&s, x, u64(i))
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_watch(ui, 7, list_lo(list), {list[0], list[1], 10, 0, 0}, 0, {data = true, live = true})
	sim_drain(ui)
	resync(ui)
	testing.expect(t, restart_pending(ui) >= 0, "nothing says the window begins again: the test does not test")
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Watch)
	write_varint(&f, 7)
	flags := Watch_Flags{data = true, live = true, known = true}
	write_u8(&f, u8(flags))
	write_key(&f, list_lo(list))
	write_key(&f, list_hi(list))
	write_varint(&f, 0)
	theirs := store_range(&x.node.store, list_lo(list), list_hi(list))
	write_varint(&f, u64(theirs.count))
	write_pair(&f, theirs.print)
	frame_end(&f, at)
	testing.expect(t, session_input(ui, f[:]))
	compared_before, rows, level := sim_rows_by_level(sim_said(ui), list_lo(list), list_hi(list), restart = true)
	testing.expect(t, !compared_before, "the window was compared before it began again")
	testing.expect(t, level, "the window was never said to be level with all of the list")
	testing.expectf(t, rows == 20, "%d rows sent after the window began again, before it was said to be level with all 20", rows)
	free_all(context.temp_allocator)
}

@(test)
a_window_asked_for_over_more_is_level_once_all_is_sent :: proc(t: ^testing.T) {
	state := seeded(136)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 20 {
		sim_put(&s, x, u64(i))
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_watch(ui, 7, list_lo(list), {list[0], list[1], 10, 0, 0}, 0, {data = true, live = true})
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true})
	_, rows, level := sim_rows_by_level(sim_said(ui), list_lo(list), list_hi(list), restart = false)
	testing.expect(t, level, "the window was never said to be level with all of the list")
	testing.expectf(t, rows == 20, "%d rows sent before the window was said to be level with all 20", rows)
	free_all(context.temp_allocator)
}

@(test)
a_fill_is_listed_however_the_index_was_left :: proc(t: ^testing.T) {
	state := seeded(133)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 20 {
		sim_put(&s, x, u64(i))
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true})
	sim_drain(ui)
	listed :: proc(s: ^Session, first: bool) -> (fills: int) {
		for at in fills_pending(s, first) {
			if t := queued_task(s, {first, at}); t != nil && t.kind == .Fill && t.watch == 7 && t.owed {
				fills += 1
			}
		}
		return
	}
	owed :: proc(s: ^Session) -> (fills: int) {
		for x in s.tasks[s.task_head:] {
			fills += int(x.kind == .Fill && x.owed)
		}
		for x in s.first[s.first_head:] {
			fills += int(x.kind == .Fill && x.owed)
		}
		return
	}
	ui.fill_stale = {true, true}
	resync(ui)
	testing.expect(t, restart_pending(ui) >= 0, "nothing says the window begins again: the test does not test")
	testing.expect_value(t, listed(ui, false), 1)
	testing.expect(t, fill_covers(ui, list_lo(list), list_hi(list), false), "resync's Fill was not found to send the window")
	ui.fill_stale = {true, true}
	queue(ui, true, {kind = .Fill, watch = 7, owed = true, lo = list_lo(list), hi = list_hi(list)})
	testing.expect_value(t, listed(ui, true), 1)
	testing.expect_value(t, owed(ui), 2)
	on_unwatch(ui, 7)
	testing.expect_value(t, owed(ui), 0)
	ui.fill_stale = {true, true}
	append(&ui.tasks, Task{kind = .Fill, lo = key_next(list_lo(list)), hi = list_hi(list)})
	gen := ui.fill_gen
	fill_listed(ui, false, len(ui.tasks) - 1)
	testing.expect_value(t, ui.fill_gen, gen)
	testing.expect(t, fill_covers(ui, key_next(list_lo(list)), list_hi(list), false))
	sim_drain(ui)
	free_all(context.temp_allocator)
}

@(test)
a_row_that_just_fits_is_done :: proc(t: ^testing.T) {
	state := seeded(130)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_put(&s, s.nodes[0], 1)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	list := List{1 << 32 | 5, 5}
	scan := tree_scan(&s.nodes[1].node, s.nodes[1].node.shelf, list_lo(list), list_hi(list))
	leaf, ok := tree_next(&scan)
	testing.expect(t, ok)
	row := key_row(leaf.key)
	pad := OUT_HIGH - 1 - (len(at.out) - at.sent)
	resize(&at.out, len(at.out) + pad)
	_, more := emit_run(at, row, {}, {row[0], row[1], 256 << 8, 0, 0})
	testing.expect(t, len(at.out) - at.sent >= OUT_HIGH, "the room was not filled: the test does not test")
	testing.expect(t, !more, "a row with nothing left of it was said to have more")
	queue(at, false, {kind = .Fill, lo = leaf.key, hi = key_next(leaf.key)})
	resize(&at.out, len(at.out) - pad)
	pad = OUT_HIGH - 1 - (len(at.out) - at.sent)
	resize(&at.out, len(at.out) + pad)
	run_task(at, &at.tasks[len(at.tasks) - 1])
	testing.expect_value(t, at.tasks[len(at.tasks) - 1].at, Key{})
	clear(&at.tasks)
	at.task_head = 0
	clear(&at.out)
	at.sent = 0
	free_all(context.temp_allocator)
}

@(test)
a_last_row_sent_in_part_is_whole_by_synced :: proc(t: ^testing.T) {
	state := seeded(132)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 2 {
		sim_put_big(&s, x, 5, u64(i), 70_000)
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_drain(ui)
	said :: proc(out: []byte) -> (synced: bool, cells: int) {
		r := Reader{buf = out}
		for r.pos < len(r.buf) {
			n := int(read_varint(&r))
			frame := r.buf[r.pos:][:n]
			r.pos += n
			#partial switch Message(frame[0]) {
			case .Cells:
				if !synced {
					cells += n
				}
			case .Synced:
				f := Reader{buf = frame[1:]}
				synced ||= read_varint(&f) == 7
			}
		}
		return
	}
	turn :: proc(ui: ^Session, room: int) -> []byte {
		said := make([dynamic]byte, context.temp_allocator)
		append(&said, ..ui.out[ui.sent:])
		pad := max(0, OUT_HIGH - room - (len(ui.out) - ui.sent))
		resize(&ui.out, len(ui.out) + pad)
		from := len(ui.out)
		pump(ui)
		append(&said, ..ui.out[from:])
		session_sent(ui, len(ui.out) - ui.sent)
		return said[:]
	}
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true})
	one := turn(ui, OUT_HIGH)
	synced, cells := said(one)
	testing.expect(t, !synced && cells > 70_000, "the first row did not go alone")
	two := turn(ui, 16)
	synced, cells = said(two)
	testing.expect(t, !synced, "the window was said to be level with its last row's value still to come")
	testing.expect(t, cells > 0 && cells < 70_000, "the last row was not sent in part: the test does not test")
	rest := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 4 {
		append(&rest, ..turn(ui, OUT_HIGH))
	}
	synced, cells = said(rest[:])
	testing.expect(t, synced && cells > 70_000, "Synced did not come, or came before the last row's value")
	free_all(context.temp_allocator)
}

@(test)
a_row_gone_on_with_begins_no_other :: proc(t: ^testing.T) {
	state := seeded(131)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 2 {
		sim_put_big(&s, s.nodes[0], 5, u64(i), 60_000)
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	x := &s.nodes[1].node
	list := List{1 << 32 | 5, 5}
	scan := tree_scan(x, x.shelf, list_lo(list), list_hi(list))
	one, _ := tree_next(&scan)
	two, _ := tree_next(&scan)
	row := key_row(one.key)
	cells := tree_scan(x, x.cells, {row[0], row[1], 0, 0, 0}, {row[0], row[1], 256 << 8, 0, 0})
	_, _ = tree_next(&cells)
	last, ok := tree_next(&cells)
	testing.expect(t, ok)
	queue(at, false, {kind = .Fill, lo = key_next(one.key), hi = list_hi(list), row = row, at = last.key})
	pad := OUT_HIGH - 30_000 - (len(at.out) - at.sent)
	resize(&at.out, len(at.out) + pad)
	run_task(at, &at.tasks[len(at.tasks) - 1])
	f := at.tasks[len(at.tasks) - 1]
	testing.expect(t, len(at.out) - at.sent >= OUT_HIGH, "the room was not filled: the test does not test")
	testing.expect_value(t, f.at, Key{})
	testing.expect(t, !key_less(two.key, f.lo), "the next row was begun with no room for it")
	clear(&at.tasks)
	at.task_head = 0
	clear(&at.out)
	at.sent = 0
	free_all(context.temp_allocator)
}

@(test)
a_row_let_go_of_is_not_gone_on_with :: proc(t: ^testing.T) {
	state := seeded(137)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	list := List{1 << 32 | 5, 5}
	big := node_id(&x.node, 1)
	body: [24]byte
	put_u64(body[:], list[0])
	put_u64(body[8:], list[1])
	testing.expect(t, node_write(&x.node, {{big, PLACE, .Place, node_stamp(&x.node), body[:]}}))
	value := make([]byte, 4096, context.temp_allocator)
	for i in 0 ..< 120 {
		testing.expect(t, node_write(&x.node, {{big, DATA + Slot(i), .Value, node_stamp(&x.node), value}}))
	}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_drain(ui)
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true})
	first := session_output(ui)
	testing.expectf(t, len(first) < 120 * len(value), "%d bytes at once: the row was not left off in its midst, and the test does not test", len(first))
	session_sent(ui, len(first))
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Unwatch)
	write_varint(&f, 7)
	frame_end(&f, at)
	testing.expect(t, session_input(ui, f[:]))
	cells := 0
	r := Reader{buf = sim_said(ui)}
	for r.pos < len(r.buf) && !r.bad {
		frame := read_bytes(&r)
		cells += len(frame) if Message(frame[0]) == .Cells else 0
	}
	testing.expectf(t, cells == 0, "%d bytes of the row sent after the window was let go of", cells)
	free_all(context.temp_allocator)
}

@(test)
rows_have_the_room_live_text_took :: proc(t: ^testing.T) {
	state := seeded(134)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 8 {
		sim_put_big(&s, s.nodes[0], 5, u64(i), 2000)
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	took := at.peer_took
	x := &s.nodes[1].node
	list := List{1 << 32 | 5, 5}
	scan := tree_scan(x, x.shelf, list_lo(list), list_hi(list))
	one, _ := tree_next(&scan)
	row := key_row(one.key)
	cells := tree_scan(x, x.cells, {row[0], row[1], 0, 0, 0}, {row[0], row[1], 256 << 8, 0, 0})
	_, _ = tree_next(&cells)
	value, ok := tree_next(&cells)
	testing.expect(t, ok)
	made :: proc(at: ^Session, task: Task, live: int) -> int {
		cells_close(at)
		session_sent(at, len(at.out) - at.sent)
		resize(&at.out, OUT_HIGH - 4096 + live)
		at.peer_took = true
		at.window.size = window_in_flight(at) - u64(live) + 1
		from := len(at.out)
		at.task_head = len(at.tasks)
		queue(at, false, task)
		at.bulk_more = live
		_ = run_tasks(at)
		at.bulk_more = 0
		cells_close(at)
		return len(at.out) - from
	}
	tasks := []Task {
		{kind = .Row, row = row},
		{kind = .Fill, lo = list_lo(list), hi = list_hi(list)},
		{kind = .Fill, lo = key_next(one.key), hi = list_hi(list), row = row, at = value.key},
	}
	for task, i in tasks {
		without := made(at, task, 0)
		testing.expectf(t, without > 2000 + 24, "task %d made %d bytes: the test does not test", i, without)
		testing.expectf(t, task.kind == .Row || len(at.out) - at.sent >= OUT_HIGH, "task %d did not fill the room: the test does not test", i)
		with := made(at, task, 8 << 10)
		testing.expectf(t, with == without, "task %d made %d bytes beside live text, and %d without", i, with, without)
	}
	cells_close(at)
	session_sent(at, len(at.out) - at.sent)
	at.task_head = len(at.tasks)
	at.peer_took, at.window.size = took, 0
	free_all(context.temp_allocator)
}

@(test)
fills_covered_as_all_would_say :: proc(t: ^testing.T) {
	first, seeds := #config(ZSP_FIRST_SEED, 0), max(50, #config(ZSP_SEEDS, 6))
	for seed in first ..< first + seeds {
		fills_covered_world(t, u64(seed))
	}
}

@(private)
fills_covered_world :: proc(t: ^testing.T, seed: u64) {
	state := seeded(seed)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b
	key :: proc(i: int) -> Key {
		return {1 << 32 | 5, 5, u64(i), 0, 0}
	}
	range :: proc() -> (lo, hi: Key) {
		a := rand.int_max(64)
		return key(a), key(a + 1 + rand.int_max(min(64 - a, 1 + rand.int_max(64))))
	}
	every :: proc(s: ^Session, lo, hi: Key, first: bool) -> bool {
		barrier := -1
		for x, i in s.tasks[s.task_head:] {
			if x.kind == .Synced && x.restart {
				barrier = s.task_head + i
			}
		}
		for which in ([]bool{true, false} if !first else []bool{true}) {
			list, head := s.tasks[:], s.task_head
			if which {
				list, head = s.first[:], s.first_head
			}
			for x, i in list[head:] {
				if (barrier < 0 || (!which && head + i > barrier)) && x.kind == .Fill && !key_less(lo, x.lo) && !key_less(x.hi, hi) {
					return true
				}
			}
		}
		return false
	}
	push :: proc(t: ^testing.T, s: ^Session, seed: u64) {
		lo, hi := range()
		first := rand.int_max(3) == 0
		covered := every(s, lo, hi, first)
		n := len(s.first if first else s.tasks)
		s.hurrying = first
		push_range(s, lo, hi, 0, false)
		s.hurrying = false
		testing.expectf(t, (len(s.first if first else s.tasks) == n) == covered, "seed %d: queued %v, where it was %v that one would send it", seed, len(s.first if first else s.tasks) != n, covered)
	}
	for _ in 0 ..< 2000 {
		test_halt(t)
		switch rand.int_max(13) {
		case 0 ..< 6:
			push(t, at, seed)
		case 6:
			queue(at, rand.int_max(2) == 0, {kind = .Row, row = {1 << 32, u64(rand.int_max(1000))}})
		case 7, 8:
			first := at.first_head < len(at.first)
			list, head := &at.tasks, &at.task_head
			if first {
				list, head = &at.first, &at.first_head
			}
			if head^ < len(list) {
				if x := &list[head^]; x.kind == .Fill && rand.int_max(2) == 0 && key_less(key_next(x.lo), x.hi) {
					x.lo = key_next(x.lo)
				} else {
					head^ += 1
				}
			}
		case 9:
			m := session_mark(at)
			for _ in 0 ..< rand.int_max(8) {
				if rand.int_max(4) == 0 {
					lo, hi := range()
					queue_begun_again(at, 1, lo, hi)
				} else {
					push(t, at, seed)
				}
			}
			session_restore(at, &m)
		case 10:
			lo, hi := range()
			queue_begun_again(at, 1, lo, hi)
		case:
			lo, hi := range()
			first := rand.int_max(3) == 0
			testing.expectf(t, fill_covers(at, lo, hi, first) == every(at, lo, hi, first), "seed %d: covered %v, %v going over every one", seed, fill_covers(at, lo, hi, first), every(at, lo, hi, first))
			for which in 0 ..< 2 {
				list, head := at.tasks[:], at.task_head
				if which == 1 {
					list, head = at.first[:], at.first_head
				}
				pending, j := fills_pending(at, which == 1), 0
				for x, i in list[head:] {
					if x.kind == .Fill {
						for j < len(pending) && pending[j] < head + i {
							j += 1
						}
						testing.expectf(t, j < len(pending) && pending[j] == head + i, "seed %d: a Fill still to come is not listed", seed)
					}
				}
			}
		}
		free_all(context.temp_allocator)
	}
	clear(&at.tasks)
	clear(&at.first)
	at.task_head, at.first_head = 0, 0
}

@(private)
Sim_Way :: struct {
	line:   [dynamic]Sim_Held,
	queued: int,
}

@(private)
Sim_Held :: struct {
	due:   int,
	bytes: []byte,
}

@(private)
sim_way_send :: proc(from: ^Session, way: ^Sim_Way, round, latency: int) {
	out := session_output(from)
	if len(out) > 0 {
		append(&way.line, Sim_Held{round + latency, slice.clone(out)})
		way.queued += len(out)
		session_sent(from, len(out))
	}
}

@(private)
sim_way_deliver :: proc(way: ^Sim_Way, to: ^Session, round, rate: int) {
	budget := rate
	for budget > 0 && len(way.line) > 0 && way.line[0].due <= round {
		h := &way.line[0]
		n := min(budget, len(h.bytes))
		_ = session_input(to, h.bytes[:n])
		budget -= n
		way.queued -= n
		if n == len(h.bytes) {
			delete(h.bytes)
			ordered_remove(&way.line, 0)
		} else {
			rest := slice.clone(h.bytes[n:])
			delete(h.bytes)
			h.bytes = rest
		}
	}
}

@(private)
sim_way_destroy :: proc(way: ^Sim_Way) {
	for h in way.line {
		delete(h.bytes)
	}
	delete(way.line)
}

@(private)
slow_way_run :: proc(t: ^testing.T, held: bool) -> (answered, whole: int) {
	state := seeded(112)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 5000 {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0]
	ui := sim_client(&s, fresh)
	defer session_close(ui)
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	answered, whole = -1, -1
	for round in 0 ..< 20_000 {
		s.now += 10
		big.node.now = sim_now(&s, big)
		fresh.node.now = sim_now(&s, fresh)
		if !held {
			l.a.peer_took, l.b.peer_took = false, false
		}
		sim_way_send(l.a, &up, round, 15)
		sim_way_send(l.b, &down, round, 15)
		sim_way_deliver(&up, l.b, round, 8192)
		sim_way_deliver(&down, l.a, round, 8192)
		if round == 300 {
			sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
		}
		for len(session_output(ui)) > 0 {
			session_sent(ui, len(session_output(ui)))
		}
		if answered < 0 && round > 300 && len(ui.watches) > 0 && ui.watches[0].settled {
			answered = round - 300
		}
		if whole < 0 && store_range(&fresh.node.store, list_lo(list), list_hi(list)).count == 5000 {
			whole = round
		}
		if whole >= 0 && answered >= 0 {
			break
		}
		free_all(context.temp_allocator)
	}
	return
}

@(test)
held_to_a_window :: proc(t: ^testing.T) {
	answered, whole := slow_way_run(t, held = true)
	answered_unheld, whole_unheld := slow_way_run(t, held = false)
	testing.expectf(t, answered >= 0 && answered <= 150, "a window was answered %d rounds after it was asked for (%d without a window)", answered, answered_unheld)
	testing.expectf(t, answered_unheld > 600, "without a window, it was answered after %d rounds: the test does not test", answered_unheld)
	testing.expectf(t, whole >= 0 && f64(whole) <= 1.05 * f64(whole_unheld), "brought level in %d rounds, %d without a window", whole, whole_unheld)
}

@(test)
took_counts_alike :: proc(t: ^testing.T) {
	state := seeded(110)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 300 {
		sim_put_big(&s, s.nodes[0], 5, u64(i), 300)
	}
	sim_link(&s, 0, 3)
	sim_link(&s, 1, 3)
	sim_link(&s, 2, 3)
	for _ in 0 ..< 4 {
		sim_settle(&s)
	}
	for l in s.links {
		testing.expect(t, window_held(l.a) && window_held(l.b))
		testing.expect_value(t, l.a.acked, window_made(l.a))
		testing.expect_value(t, l.b.acked, window_made(l.b))
	}
	l := s.links[0]
	l.b.peer_took = false
	l.b.window.size = WINDOW_MIN
	l.b.acked = 0
	testing.expect(t, window_open(l.b))
	before := l.b.took_out
	_ = session_input(l.b, {})
	sim_put(&s, s.nodes[0], 9999)
	sim_settle(&s)
	testing.expect_value(t, l.b.took_out, before)
}

@(test)
sleeps_having_said_what_it_took :: proc(t: ^testing.T) {
	state := seeded(113)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	l := s.links[0]
	at := l.b
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(at, &saved))
	f: [dynamic]byte
	defer delete(f)
	frame := frame_begin(&f, .Unwatch)
	write_varint(&f, 12345)
	frame_end(&f, frame)
	testing.expect(t, session_input(at, f[:]))
	clear(&saved)
	testing.expect(t, !session_save(at, &saved), "a relay would sleep owing word of what it took")
	exchange :: proc(t: ^testing.T, from, to: ^Session) {
		out := session_output(from)
		testing.expect(t, session_input(to, out))
		session_sent(from, len(out))
	}
	exchange(t, at, l.a)
	clear(&saved)
	testing.expect(t, session_save(at, &saved))
	sim_put(&s, s.nodes[0], 2)
	exchange(t, l.a, at)
	testing.expect(t, node_sync(&s.nodes[1].node))
	said := slice.clone(session_output(at), context.temp_allocator)
	session_sent(at, len(said))
	in_flight := window_in_flight(at)
	testing.expect(t, in_flight > 0, "nothing on its way")
	clear(&saved)
	testing.expect(t, session_save(at, &saved), "a relay would not sleep with what it sent not yet said to have come")
	sim_cut(&s, 0)
	revived, ok := session_load(&s.nodes[1].node, saved[:])
	testing.expect(t, ok)
	if ok {
		testing.expect(t, revived.peer_took)
		testing.expect_value(t, window_in_flight(revived), in_flight)
		testing.expect_value(t, revived.window.held, 0)
		took: [dynamic]byte
		defer delete(took)
		at := frame_begin(&took, .Took)
		write_varint(&took, in_flight)
		frame_end(&took, at)
		testing.expect(t, session_input(revived, took[:]))
		testing.expect_value(t, window_in_flight(revived), 0)
		session_close(revived)
	}
	free_all(context.temp_allocator)
}

@(test)
nonsense_is_not_walked :: proc(t: ^testing.T) {
	state := seeded(114)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for bytes in ([][]byte{
		{0x80, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01, 0x00},
		{0xf6, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01, 0x00},
		{0xfb, 0xff, 0xff, 0xff, 0x0f, 0x00},
		{0x00, 0x12, 0x01, 0x00},
	}) {
		x := session_open(&s.nodes[1].node, .Peer, false)
		_ = session_input(x, bytes)
		testing.expect(t, x.closing)
		session_close(x)
	}
}

@(test)
sleeps_beside_a_peer_that_says_nothing_of_it :: proc(t: ^testing.T) {
	state := seeded(115)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	l := s.links[0]
	l.a.peer_took, l.b.peer_took = false, false
	sim_put(&s, s.nodes[0], 1)
	sim_settle(&s)
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(l.b, &saved), "a relay would not sleep beside a peer that says nothing of what it took")
	free_all(context.temp_allocator)
}

@(test)
another_watchs_fill_says_nothing :: proc(t: ^testing.T) {
	state := seeded(116)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 100 {
		sim_put(&s, s.nodes[0], u64(i))
	}
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	at: ^Session
	for l in s.links {
		if l.an == 1 {
			at = l.b
		}
	}
	w := &at.watches[0]
	queue(at, false, {kind = .Fill, watch = w.id + 12345, owed = true, lo = w.lo, hi = w.hi})
	before := len(at.out)
	recon_unfilled(at, w)
	testing.expect(t, len(at.out) > before, "a Fill for another watch was taken to say this one would be level")
	clear(&at.tasks)
	at.task_head = 0
	free_all(context.temp_allocator)
}

@(test)
fills_are_owed_by_name_and_standing :: proc(t: ^testing.T) {
	state := seeded(117)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	for i in 0 ..< 100 {
		sim_put(&s, s.nodes[0], u64(i))
	}
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at := s.links[0].b
	list := List{1 << 32 | 5, 5}
	find :: proc(s: ^Session, id: u64) -> ^Watch {
		for &w in s.watches {
			if w.id == id {
				return &w
			}
		}
		return nil
	}
	sim_watch(at, 0, list_lo(list), list_hi(list), 0, {data = true})
	for len(session_output(at)) > 0 {
		session_sent(at, len(session_output(at)))
	}
	queue(at, false, {kind = .Fill, watch = 0, owed = false, lo = list_lo(list), hi = list_hi(list)})
	before := len(at.out)
	recon_unfilled(at, find(at, 0))
	testing.expect(t, len(at.out) > before, "a Fill of this end's own watch 0 was taken for the peer's")
	clear(&at.tasks)
	at.task_head = 0
	sim_watch(at, 5, list_lo(list), list_hi(list), 0, {data = true})
	f: [dynamic]byte
	defer delete(f)
	frame := frame_begin(&f, .Unwatch)
	write_varint(&f, 5)
	frame_end(&f, frame)
	testing.expect(t, session_input(at, f[:]))
	for x in at.tasks[at.task_head:] {
		testing.expect(t, x.kind != .Fill || x.watch != 5 || !x.owed, "a Fill for a watch let go of is still owed to its name")
	}
	clear(&at.tasks)
	at.task_head = 0
	free_all(context.temp_allocator)
}

@(test)
behind_on_what_it_never_sees :: proc(t: ^testing.T) {
	state := seeded(118)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	x := s.nodes[0]
	shown, other := List{1 << 32 | 7, 7}, List{1 << 32 | 8, 8}
	put :: proc(s: ^Sim, x: ^Sim_Node, l: List, order: u64, size: int) {
		s.now += 3
		x.node.now = sim_now(s, x)
		place: [24]byte
		put_u64(place[:], l[0])
		put_u64(place[8:], l[1])
		put_u64(place[16:], order)
		body := make([]byte, size, context.temp_allocator)
		row := node_id(&x.node, 1)
		_ = node_write(&x.node, {{row, PLACE, .Place, node_stamp(&x.node), place[:]}, {row, DATA, .Value, node_stamp(&x.node), body}})
		free_all(context.temp_allocator)
	}
	drained :: proc(ui: ^Session) -> (n: int) {
		for len(session_output(ui)) > 0 {
			n += len(session_output(ui))
			session_sent(ui, len(session_output(ui)))
		}
		return
	}
	put(&s, x, shown, 1, 20_000)
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(shown), list_hi(shown), 0, {data = true, live = true})
	testing.expect(t, drained(ui) > 20_000, "the text is shown")
	for i := 0; i < 100 || ui.cursor >= x.node.store.events.first; i += 1 {
		put(&s, x, other, u64(i), 10)
	}
	testing.expect(t, ui.cursor < x.node.store.events.first, "the client fell behind")
	testing.expect(t, drained(ui) < 20_000, "what it shows was said over, though nothing in it changed")
	for i, after := 0, 0; after < 100; i += 1 {
		put(&s, x, other if i != 50 else shown, u64(100 + i), 10)
		after += int(ui.cursor < x.node.store.events.first)
	}
	testing.expect(t, ui.cursor < x.node.store.events.first, "the client fell behind")
	testing.expect(t, drained(ui) > 20_000, "what it shows was not said over, though something in it changed")
}

@(test)
dialled_outbox_survives_the_ring :: proc(t: ^testing.T) {
	for way in 0 ..< 4 {
		state := seeded(119)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		if way % 2 == 0 {
			sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 16)
		} else {
			sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 16)
		}
		defer sim_destroy(&s)
		desk, dev := s.nodes[0], s.nodes[1]
		sim_put(&s, dev, 1)
		scan := tree_scan(&dev.node, dev.node.shelf, KEY_MIN, KEY_MAX)
		leaf, _ := tree_next(&scan)
		row := key_row(leaf.key)
		if way % 2 == 0 {
			sim_restart(&s, dev, full = false)
		}
		overflow := way < 2
		sim_link(&s, 0, 1)
		l := s.links[0]
		has :: proc(x: ^Sim_Node, row: Id) -> bool {
			return row_print(&x.node.store, row) != {}
		}
		for _ in 0 ..< 1000 {
			sim_pass(&s, l.a, l.b)
			sim_pass(&s, l.b, l.a)
			if has(desk, row) {
				break
			}
		}
		testing.expect(t, has(desk, row), "the row never came")
		testing.expect(t, l.b.seq_out > 0, "not from the outbox")
		s.now += 3
		dev.node.now = sim_now(&s, dev)
		testing.expect(t, node_write(&dev.node, {{row, DATA, .Value, node_stamp(&dev.node), transmute([]byte)string("again")}}))
		if overflow {
			for i := 0; i < 30 || l.b.cursor >= dev.node.store.events.first; i += 1 {
				sim_put(&s, dev, u64(10 + i))
			}
		}
		testing.expect(t, (l.b.cursor < dev.node.store.events.first) == overflow, "the ring kept it all, or did not")
		_ = session_output(l.b)
		sim_settle(&s)
		testing.expectf(t, row_print(&desk.node.store, row) == row_print(&dev.node.store, row), "what was written again never came, %s, %s", "becoming partial" if way % 2 == 0 else "partial", "the ring overflowing" if overflow else "the ring keeping it")
	}
}

@(test)
a_client_is_no_replica :: proc(t: ^testing.T) {
	state := seeded(120)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 0, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	dev := s.nodes[0]
	sim_put(&s, dev, 1)
	testing.expect(t, dev.node.outbox.root != 0, "nothing in the outbox")
	ui := session_open(&dev.node, .Open, false)
	defer session_close(ui)
	hello: [dynamic]byte
	defer delete(hello)
	at := frame_begin(&hello, .Hello)
	append(&hello, VERSION, 1)
	zero: Key32
	append(&hello, ..zero[:])
	write_varint(&hello, 0)
	write_bytes(&hello, transmute([]byte)string("let me in"))
	frame_end(&hello, at)
	testing.expect(t, session_input(ui, hello[:]))
	_ = session_output(ui)
	testing.expect(t, ui.ready, "the client was not let in")
	testing.expect(t, !ui.peer_full, "a client was taken for a full replica")
	testing.expect_value(t, len(ui.unacked), 0)
	for len(session_output(ui)) > 0 {
		session_sent(ui, len(session_output(ui)))
	}
	sim_put(&s, dev, 2)
	testing.expect_value(t, len(session_output(ui)), 0)
}

@(test)
woken_times_only_what_is_sent_after :: proc(t: ^testing.T) {
	state := seeded(121)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	l := s.links[0]
	at := l.b
	out := session_output(l.a)
	testing.expect(t, session_input(at, slice.clone(out, context.temp_allocator)))
	session_sent(l.a, len(out))
	sim_put(&s, s.nodes[0], 2)
	out = session_output(l.a)
	testing.expect(t, session_input(at, slice.clone(out, context.temp_allocator)))
	session_sent(l.a, len(out))
	testing.expect(t, node_sync(&s.nodes[1].node))
	session_sent(at, len(session_output(at)))
	in_flight := window_in_flight(at)
	testing.expect(t, in_flight > 0, "nothing on its way")
	saved := make([dynamic]byte, context.temp_allocator)
	at.taken += 2 * WINDOW_MAX
	testing.expect(t, !session_save(at, &saved), "it would sleep with more on its way than it would take back")
	at.taken -= 2 * WINDOW_MAX
	clear(&saved)
	testing.expect(t, session_save(at, &saved))
	sim_cut(&s, 0)
	relay := &s.nodes[1].node
	revived, ok := session_load(relay, saved[:])
	testing.expect(t, ok)
	if !ok {
		return
	}
	defer session_close(revived)
	took :: proc(t: ^testing.T, s: ^Session, n: u64) {
		f: [dynamic]byte
		defer delete(f)
		at := frame_begin(&f, .Took)
		write_varint(&f, n)
		frame_end(&f, at)
		testing.expect(t, session_input(s, f[:]))
	}
	relay.now = 2000
	session_post(revived, u8(Message.Presence), {})
	small := len(session_output(revived))
	session_sent(revived, small)
	testing.expect_value(t, revived.window.held, 0)
	relay.now = 2005
	took(t, revived, in_flight)
	relay.now = 2020
	took(t, revived, u64(small))
	testing.expect_value(t, revived.window.rate, 0)
	testing.expect_value(t, revived.window.size, 0)
	session_post(revived, u8(Message.Presence), {})
	session_sent(revived, len(session_output(revived)))
	testing.expect_value(t, revived.window.held, 1)
	free_all(context.temp_allocator)
}

@(test)
counted_goes_on :: proc(t: ^testing.T) {
	state := seeded(122)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	l := s.links[0]
	at := l.b
	sim_put(&s, s.nodes[0], 2)
	out := session_output(l.a)
	testing.expect(t, session_input(at, slice.clone(out, context.temp_allocator)))
	session_sent(l.a, len(out))
	session_post(at, u8(Message.Presence), {})
	before := at.took_out
	out = session_output(at)
	took := int(at.took_out - before)
	testing.expect(t, took > 1 && len(out) > took, "no Took after something else")
	most := at.window.counted
	session_sent(at, 1)
	testing.expect(t, at.taken - min(at.took_out, at.taken) < most, "what the peer counts was not less for a while")
	testing.expect(t, at.window.counted >= most, "what the peer counts went back")
	session_sent(at, len(out) - 1)
	testing.expect(t, at.window.counted >= most, "what the peer counts went back")
	free_all(context.temp_allocator)
}

@(private)
clear_used :: proc(n: ^Node) {
	keys := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(n, n.used, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		append(&keys, leaf.key)
	}
	for k in keys {
		tree_delete(n, &n.used, k)
	}
}

@(private)
clear_map_outbox :: proc(n: ^Node) {
	keys := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(n, n.outbox, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		append(&keys, leaf.key)
	}
	for k in keys {
		tree_delete(n, &n.outbox, k)
	}
}

@(private)
sim_restart :: proc(s: ^Sim, x: ^Sim_Node, full: bool, older := false) {
	i := 0
	for y, j in s.nodes {
		if y == x {
			i = j
		}
	}
	#reverse for l, j in s.links {
		if l.an == i || l.bn == i {
			sim_cut(s, j)
		}
	}
	testing.expect(s.t, store_sync(&x.node.store) && store_checkpoint(&x.node.store))
	node_destroy(&x.node)
	x.ui = nil
	if older {
		for no in Page_No(0) ..< HEADER_PAGES {
			if pg := x.disk.pages[no]; pg != nil {
				tail := ([^]byte)(rawptr(uintptr(pg) + size_of(Header)))[:size_of(Header_Tail)]
				slice.zero(tail)
			}
		}
	}
	keyring_destroy(&x.keys)
	keyring_init(&x.keys, x.secret)
	if x.kept != nil {
		testing.expect(s.t, keyring_load(&x.keys, x.kept))
	}
	x.full = full
	sim_boot(s, x)
}

@(private)
sim_put :: proc(s: ^Sim, x: ^Sim_Node, order: u64) {
	s.now += 3
	x.node.now = sim_now(s, x)
	body: [24]byte
	put_u64(body[:], 1 << 32 | 5)
	put_u64(body[8:], 5)
	put_u64(body[16:], order)
	row := node_id(&x.node, 1)
	_ = node_write(&x.node, {{row, PLACE, .Place, node_stamp_row(&x.node, row), body[:]}})
	free_all(context.temp_allocator)
}

@(private)
sim_client :: proc(s: ^Sim, x: ^Sim_Node) -> ^Session {
	ui := session_open(&x.node, .Open, false)
	hello: [dynamic]byte
	defer delete(hello)
	at := frame_begin(&hello, .Hello)
	append(&hello, VERSION, 0)
	zero: Key32
	append(&hello, ..zero[:])
	write_varint(&hello, 0)
	write_bytes(&hello, transmute([]byte)string("let me in"))
	frame_end(&hello, at)
	testing.expect(s.t, session_input(ui, hello[:]))
	return ui
}

@(private)
sim_watch :: proc(ui: ^Session, id: u64, lo, hi: Key, limit: u64, flags: Watch_Flags) {
	f: [dynamic]byte
	defer delete(f)
	at := frame_begin(&f, .Watch)
	write_varint(&f, id)
	write_u8(&f, u8(flags))
	write_key(&f, lo)
	write_key(&f, hi)
	write_varint(&f, limit)
	if flags.known {
		write_varint(&f, 0)
		write_pair(&f, Print{})
	}
	frame_end(&f, at)
	session_input(ui, f[:])
}
