#+build !js
package zsp

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"

// Whole networks in one thread, under a seeded scheduler that fragments, delays, partitions and
// crashes. Every run must end with every replica identical.

@(private)
Sim_Node :: struct {
	node:   Node,
	disk:   Memory_Disk,
	keys:   Keyring,
	secret: Key32,
	relay:  bool,
	full:   bool,
	slow:   ^Slow_Disk, // a relay whose storage may answer "not yet"; else disk
	remote: ^Remote_Store, // or one kept in object storage
	missed: int, // reads it missed, before it last crashed
	roster, roster_old, kept: []byte, // as persisted
	skew:   i64, // of its clock, in milliseconds
	ui:     ^Session, // of a partial replica: a client of its own, watching this and that
	relayed: [dynamic]Sim_Relayed, // sessions for calls, carried through a relay
	bare:   bool, // joined, and given no roster yet: as one that has only its space's id and its relay's
}

// A session for calls with a device reached only through a relay, its bytes carried in links' packets there. (The
// host carries them in a link, with its loss recovery; here the relay drops nothing it is not made to.)
@(private)
Sim_Relayed :: struct {
	device: Key32,
	session: ^Session,
	mine:   bool, // this end began it
	via:    u32, // the session with the relay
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

// A session with the relay where a device is present.
@(private)
sim_relay_with :: proc(x: ^Sim_Node, device: Key32) -> u32 {
	for s in x.node.sessions {
		if s.ready && s.peer_relay && !s.closing && slice.contains(s.online[:], device) {
			return s.id
		}
	}
	return max(u32)
}

// Moves what relayed sessions have to say into their relays; lets go of those no relay can carry any longer.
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
			n := min(len(out), 8192) // as large as a link's packet through a relay, at most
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
	Quick, // a disk that always answers
	Slow, // one that answers "not yet" until fetched
	Remote, // object storage, under a host that crashes and fails
}

@(private)
Sim_Link :: struct {
	a, b:   ^Session, // a dialled
	an, bn: int,
	lanes:  ^Sim_Lanes, // when the pipe carries many streams
}

// A pipe of many streams, as a link is: each lane's bytes arrive in order, in any order with the others', but
// never before as much of the session's own stream as its first bytes said.
@(private)
Sim_Lanes :: struct {
	ends:    [2]Sim_Lane_End,
	moved:   [2]u64, // of the sessions' own streams, delivered each way
	flight:  [2][dynamic]Sim_Chunk, // each way
	opened:  int, // lanes, ever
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
	bytes:   []byte, // owned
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
	lazy:   Sim_Storage, // what relays keep things in
	lanes:  bool, // links between devices carry many streams
}

@(private)
sim_init :: proc(t: ^testing.T, s: ^Sim, full, partial, relays, ring: int) {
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
			// The first owns the space, and the second helps run it.
			m.owner, m.admin = i == 0, i == 1
			// The first two devices publish; the others only read.
			draft_grant(&d, x.keys.device, x.keys.signer, shown, {.Write} if i < 2 else {.Read})
		}
	}
	ok: bool
	s.roster, ok = roster_sign(&admin, root, &d)
	assert(ok)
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
	assert(node_init(&x.node, disk, s.space, nil if x.relay else &x.keys, x.full, s.ring))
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
			session_accept(s, {{0, {.Read, .Write, .Call}, 0}})
		} else if strings.has_prefix(string(credential), "as ") {
			session_accept(s, {{0, {.Read, .Write, .Call}, 0}}, string(credential[3:]))
		} else {
			session_refuse(s)
		}
	}
	x.node.now = sim_now(s, x)
	if !x.full {
		node_keep(&x.node, {age = 300, bytes = 3000}) // and so lets go of a great deal, often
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
			// What the other end began comes to the session this end answers with, and the other way about.
			mine := packet[0] == 1
			r := sim_relayed_find(x, from, mine)
			if r == nil {
				if mine {
					return // this end has let it go
				}
				append(&x.relayed, Sim_Relayed{from, session_open(&x.node, .Calls, false, from), false, relay})
				r = &x.relayed[len(x.relayed) - 1]
			}
			r.via = relay
			session_input(r.session, packet[1:])
		}
	}
	x.node.host.roster = proc(data: rawptr, bytes: []byte) {
		x := (^Sim_Node)(data)
		delete(x.roster_old)
		x.roster_old = x.roster
		x.roster = slice.clone(bytes)
	}
	x.node.host.keep = proc(data: rawptr, bytes: []byte) {
		x := (^Sim_Node)(data)
		delete(x.kept)
		x.kept = slice.clone(bytes)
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

// One of those who may changes who may do what, or draws new keys, perhaps both at once; the others hear of it when they hear of it.
@(private)
sim_rotate :: proc(s: ^Sim, restore := false) {
	x := s.nodes[0] if restore || len(s.nodes) < 2 || s.nodes[1].relay else s.nodes[rand.int_max(2)]
	x.node.now = sim_now(s, x)
	d := draft_from(&x.node.roster, max(x.node.clock, x.node.now << 16))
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
		// All but the scope it stays a member by.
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
	// The second cannot while it is shut out of something.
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

// Moves some of what lanes have to say one way, and delivers some of what is on its way, in any order the pipe
// allows. Returns whether anything moved.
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
		// Any chunk that is first of its lane, and whose lane may be delivered.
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
			testing.expectf(s.t, session_lane_input(to, c.id, c.urgency, c.bytes), "lane input failed: %v", to.fault)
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

// Moves some bytes one way. Returns whether there were any.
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
	copied := make([]byte, n)
	defer delete(copied)
	copy(copied, out)
	session_sent(from, n)
	s.bytes += n
	if lanes != nil {
		lanes.moved[way] += u64(n)
	}
	ok := session_input(to, copied)
	testing.expectf(s.t, ok, "session failed: %v", to.fault)
	return true
}

@(private)
sim_settle :: proc(s: ^Sim) {
	for round := 0; ; round += 1 {
		busy := false
		// What was fetched has come, and what waited for it goes on, before bytes move: what it says moves with them.
		for x in s.nodes {
			if x.remote != nil {
				answered := model_tick(&x.remote.host, &x.remote.remote, 1 << 20)
				waiting := node_retry(&x.node)
				waiting = remote_work(&x.remote.remote) || waiting
				busy |= waiting || answered > 0
			}
			if x.slow != nil {
				// The host brings what was asked for, and what waited for it goes on; and its cache lets things go.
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
	x.node.now = sim_now(s, x) // clocks disagree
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
		// Nobody edits what they have never seen.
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
			// Bundle whatever pieces this node can see.
			stamps := make([dynamic]Stamp, context.temp_allocator)
			scan := row_scan(&x.node.store, row, DATA + 9, DATA + 9)
			for old in row_next(&x.node.store, &scan) {
				if old.kind == .Bundle {
					for i in 0 ..< int(get_u32(old.body)) {
						append(&stamps, bundle_at(old.body, i))
					}
				}
				if old.kind != .Value {
					append(&stamps, old.stamp)
				}
			}
			if len(stamps) == 0 {
				return
			}
			slice.sort_by(stamps[:], proc(a, b: Stamp) -> bool {return stamp_less(a, b)})
			unique := slice.unique(stamps[:])
			bundle := make([]byte, 4 + 16 * len(unique) + 20, context.temp_allocator)
			put_u32(bundle, u32(len(unique)))
			for p, i in unique {
				put_u64(bundle[4 + i * 16:], p.time)
				put_u64(bundle[12 + i * 16:], p.salt)
			}
			append(&cells, Cell{kind = .Bundle, slot = DATA + 9, body = bundle})
		case:
			append(&cells, piece)
		}
		for &c in cells {
			c.row = row
		}
	}
	for &c in cells {
		c.stamp = node_stamp(&x.node)
	}
	testing.expect(s.t, node_write(&x.node, cells[:]))
}

// Brings everything a relay keeps in object storage to hand, so that it may be looked at outside any step.
@(private)
sim_fetch_all :: proc(s: ^Sim, x: ^Sim_Node) {
	st := &x.node.store
	for tries := 0; ; tries += 1 {
		t := store_begin(st)
		_ = census(st, shelved = true, reader = s.nodes[0])
		scan := tree_scan(st, st.shelf, KEY_MIN, KEY_MAX)
		for _ in tree_next(&scan) {}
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
			// Signatures are checked once: the others hold the very same bytes, as will be seen.
			sound := cell_valid(&c) && (cell_authentic(&x.node.roster, &c) if i == 0 else cell_lawful(&x.node.roster, &c))
			sound &&= (x.relay || cell_open(&x.keys, &x.node.roster, &c))
			testing.expectf(s.t, sound, "node %d holds what nobody may", i)
		}
		if !x.full && !looked {
			// A partial replica may lag a full one, but never knows better.
			scan = tree_scan(&x.node, x.node.cells, KEY_MIN, KEY_MAX)
			for leaf in tree_next(&scan) {
				c, _ := cell_unkey(leaf)
				news := store_news(&s.nodes[0].node.store, c.row, c.slot, c.kind, c.stamp)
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

// Has every partial replica look at everything, which is to say that it must come to hold the same as a full one.
// What it only happens to have cached may be more than anyone else has kept: a writer that died before its
// disk had what it had already said.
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
			// A partial replica's client looks at something, or no longer, and it lets go of what it may.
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
				for node_retain(&x.node) {}
			}
		case r < 50:
			// Power loss: the last synced state comes back, and nothing after it was acknowledged.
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
				// Mid-checkpoint, perhaps: its pack under way, and landing after.
				if rand.int_max(2) == 0 {
					x.remote.remote.want_checkpoint = true
					remote_work(&x.remote.remote)
					remote_ops(&x.remote.remote)
				}
				model_crash(&x.remote.host)
			}
			node_destroy(&x.node)
			x.ui = nil // gone with it
			if x.remote != nil {
				x.missed += x.remote.remote.missed
				remote_close(&x.remote.remote)
			}
			// Of what was written and not synced, some may be there and some not.
			m := &x.slow.m if x.slow != nil else &x.disk
			if end := memory_disk_end(m); end > m.kept && m.kept / SEGMENT == end / SEGMENT {
				d := memory_disk(m)
				d.log_truncate(m, m.kept + u64(rand.int_max(int(end - m.kept) + 1)))
			}
			if x.slow != nil {
				// What was fetched was in memory, and is gone with it.
				clear(&x.slow.pages)
				clear(&x.slow.blocks)
				clear(&x.slow.want_pages)
				clear(&x.slow.want_blocks)
				x.slow.store = nil
			}
			newest := &s.nodes[0].node.roster
			if x != s.nodes[0] && newest.serial > 0 && rand.int_max(3) == 0 {
				if serial, _ := roster_claims(x.roster, s.space); serial < newest.serial {
					// And someone gave it a later roster meanwhile.
					delete(x.roster_old)
					x.roster_old = x.roster
					x.roster = slice.clone(newest.bytes)
				}
			}
			// And it may come back the other kind of replica: what it wrote as the one, the other must not lose.
			if i != 0 && !x.relay && rand.int_max(3) == 0 {
				x.full = !x.full
			}
			// What it had learnt, it has kept.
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
					// What it holds goes out to where it must be fetched from.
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

// A world in which a device becoming partial was acknowledged what it had still to send of a row, which, its cell
// killed meanwhile, sent nothing: the row stayed in its outbox, though held, until it next connected.
@(test)
network_converges_seed_98 :: proc(t: ^testing.T) {
	sim_worlds(t, .Slow, 98, 1)
}

// Worlds in which a partial device fell behind its ring of changes by what its full peer had sent it alone, and was
// acknowledged meanwhile: it went on, rather than comparing all again, and so it must know then what it may let go
// of, or what was acknowledged stays in its outbox for good.
@(test)
network_converges_seed_1038 :: proc(t: ^testing.T) {
	sim_worlds(t, .Quick, 1038, 1)
}

@(test)
network_converges_seed_1056 :: proc(t: ^testing.T) {
	sim_worlds(t, .Slow, 1056, 1)
}

// And through relays whose storage holds only some of what they keep at hand, fetching the rest as it is wanted.
@(test)
network_converges_through_slow_relays :: proc(t: ^testing.T) {
	sim_worlds(t, .Slow)
}

// And through relays that keep everything in object storage, under hosts that fail and crash.
@(test)
network_converges_through_remote_relays :: proc(t: ^testing.T) {
	sim_worlds(t, .Remote)
}

// Worlds in which a relay started again with more than one roster still to look over, the one it held its cells against
// being neither of the two its host kept: and so not known to have been drawn up at once with another that won. Cells
// sealed under a key only that one had were kept.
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
		// Heal, through the relays alone, or with them hushed.
		direct := seed % 4 == 3
		for i in 0 ..< len(s.nodes) {
			for j in 0 ..< len(s.nodes) {
				if !s.nodes[i].relay && (s.nodes[j].relay || (direct && s.nodes[j].full && i != j)) {
					sim_link(&s, i, j)
				}
			}
		}
		// Whichever roster won is known to all, and then the owner's is the only one drawn up.
		sim_settle(&s)
		sim_rotate(&s, restore = true)
		sim_settle(&s)
		sim_look(&s)
		// And go on, whole, through changes of everything.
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
		// The relays' storage was put to work: reads missed, and object storage was written and read.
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

// Reconnecting two equal replicas of any size costs one fingerprint; one difference among thousands
// costs a logarithmic exchange.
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

// A partial replica holds exactly what it watches, keeps it live, and its own writes reach everyone.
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

	// A client on the phone opens the tail of the list.
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo({1 << 32 | 5, 5}), list_hi({1 << 32 | 5, 5}), 50, {data = true, live = true, back = true, known = true})
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 50)

	sim_put(&s, big, 2000) // into view
	sim_put(&s, big, 3) // far above it
	sim_put(&s, phone, 2001)
	sim_put(&s, phone, 4)
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 53)
	testing.expect_value(t, store_range(&big.node.store, KEY_MIN, KEY_MAX).count, 1004)
	sim_check(&s)
	testing.expect_value(t, phone.node.outbox.root, 0)

	// Scrolling away ends the subscription.
	at := frame_begin(&ui.input, .Unwatch)
	write_varint(&ui.input, 1)
	frame_end(&ui.input, at)
	testing.expect(t, session_input(ui, nil))
	sim_settle(&s)
	sim_put(&s, big, 2002)
	sim_settle(&s)
	testing.expect_value(t, store_range(&phone.node.store, KEY_MIN, KEY_MAX).count, 53)

	// What a page says lies beyond it is what a full replica says, and stays true as it changes; and
	// what is cached here with gaps in it never shows beside what is whole.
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
	testing.expect(t, early < 1055 && !whole) // cached, and said to be so
	sim_settle(&s)
	lo, before, after, sure := last(ui, 3)
	testing.expect(t, sure && before == 1055 && after == 0)
	testing.expect_value(t, store_range(&phone.node.store, lo, list_hi({1 << 32 | 5, 5})).count, 50)
	sim_put(&s, big, 7)
	sim_put(&s, big, 8)
	sim_settle(&s)
	_, before, _, _ = last(ui, 3)
	testing.expect_value(t, before, 1057)

	// A relay that dies owing an answer leaves the client with what there is, and told so: that it is no more than that.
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

	// So does one that dies having said so; and one that comes back says so again.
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
	// Nor is a window first watched with nobody to ask settled.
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

// A device that was a full replica and is now a partial one loses nothing it wrote meanwhile, however long ago its store
// was checkpointed, for it goes on as a full replica until it is level with another, and is partial from its next start;
// and the other way about. So does one whose store was kept before there were outboxes.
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

	// A full replica writes while it reaches nobody, its store is checkpointed, and it starts again as a partial one: a
	// full one until it is level, and partial at its next start.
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

	// A partial replica writes while it reaches nobody, and starts again as a full one, and then as a partial one.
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

	// A store kept as a full replica's before there were outboxes, which writes while it reaches nobody.
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	sim_restart(&s, laptop, full = true)
	for i in 200 ..< 205 {
		sim_put(&s, laptop, u64(i))
	}
	clear_map_outbox(&laptop.node)
	sim_restart(&s, laptop, full = false, older = true)
	testing.expect(t, laptop.node.full && laptop.node.becoming && !laptop.node.whole) // full until level with one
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

// One becoming partial is level with a full replica, and partial from its next start, only once it has said all that
// came to it since it reached it: not once its pipe is full with more still to say, nor its window shut. What another
// full one gave it meanwhile, and which its outbox does not name, it would otherwise let go of once it starts again,
// while the one it said it was level with never had it.
@(test)
becoming_is_level_once_all_is_said :: proc(t: ^testing.T) {
	becoming_level(t, window = false)
}

@(test)
becoming_is_level_once_all_is_said_through_a_shut_window :: proc(t: ^testing.T) {
	becoming_level(t, window = true)
}

// Of the window: what the laptop is given goes on to the big one as it comes, while what the big one says, and what it
// took with it, is still on its way. So the laptop's window is shut, and its pipe empty, when it hears it is level.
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
	// Whether a frame says this end is level with a full replica.
	settling :: proc(frame: []byte) -> bool {
		if Message(frame[0]) != .Synced {
			return false
		}
		f := Reader{buf = frame[1:]}
		return read_varint(&f) < INTEREST && Synced_Flags(read_u8(&f)).settled
	}
	// All one end has to say, to the other, whole, a frame at a time: but for, if `held`, what says it is level, and
	// all after it, which is still on its way (and is the caller's). Whether there was anything.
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
	ROWS := 40 if window else 12 // of 10 KiB: more than a window, or than a pipe holds

	sim_restart(&s, laptop, full = false)
	testing.expect(t, laptop.node.full && laptop.node.becoming && !laptop.node.whole)
	sim_link(&s, 1, 0)
	la, lb := s.links[0].a, s.links[0].b

	// The laptop and the big one go back and forth until the big one says the laptop is level with it. Then, before it
	// hears so, another full one gives the laptop what it wrote, more than a pipe holds, and is gone before it says the
	// laptop is level with it too.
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
			sent, _ := pass(t, la, lb) // and nothing comes back
			a |= sent
		}
		b, gone := pass(t, oa, ob, held = true)
		if gone != nil {
			delete(gone) // never comes: the other is gone
			break
		}
		if !a && !b || round > 1000 {
			testing.fail_now(t, "the other never says the laptop is level")
		}
	}
	sim_cut(&s, 1)
	testing.expect(t, !laptop.node.whole)
	testing.expect_value(t, count(laptop), ROWS)
	testing.expect_value(t, laptop.node.outbox.root, 0) // what it was given, it names nowhere
	if window {
		testing.expect(t, window_held(la) && !window_open(la) && la.cursor < laptop.node.events.next)
	} else {
		testing.expect(t, laptop.node.events.next - la.cursor >= 2 * u64(ROWS))
	}

	// What the big one said comes at last, and they go on. All is said only once all is, and the laptop is level only
	// once the big one holds all it does.
	testing.expect(t, session_input(la, late))
	if window {
		testing.expect(t, len(session_output(la)) < OUT_HIGH) // not a full pipe that holds it back
	} else {
		testing.expect(t, window_open(la)) // not a shut window
	}
	told := false
	for round := 0; round < 1000; round += 1 {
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

// What a full replica watches whole is level once every scope of it is: not once one of them is said to be level
// twice, as a peer that compares it all afresh says it, while the other is still on its way. Else one becoming partial
// would be partial from its next start, what it wrote in the other scope never compared.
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
	// Which root a frame says is level, if it says one is.
	root_level :: proc(frame: []byte) -> (scope: u64, ok: bool) {
		if Message(frame[0]) != .Synced {
			return
		}
		f := Reader{buf = frame[1:]}
		id := read_varint(&f)
		return id % ROOT, id < INTEREST && id % ROOT != 0 && Synced_Flags(read_u8(&f)).settled
	}
	// Back and forth until nothing more is said, all the big one says passed on but what says `held` is level.
	held := max(u64)
	settle :: proc(t: ^testing.T, s: ^Sim, la, lb: ^Session, held: ^u64) {
		for round := 0; round < 1000; round += 1 {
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

	// The big one compares all it is watched for afresh, and says again that the first is level.
	lb.recompare = true
	settle(t, &s, la, lb, &held)
	testing.expectf(t, !la.settled && !la.told && la.level_at == 0, "level with %d of %d roots answered", len(la.roots) - 1, len(la.roots))
	testing.expect(t, !laptop.node.whole)

	// And then that the other is.
	held = max(u64) - 1
	lb.recompare = true
	settle(t, &s, la, lb, &held)
	testing.expect(t, la.settled && la.told && laptop.node.whole)
}

// A partial replica lets go of what it no longer watches: of a list nobody has watched for long enough, and, when it
// holds more than it may, of the lists watched least lately first. Never of what it wrote and nobody else is known to
// hold, nor of what is watched; and whatever it let go of comes again once it is watched again.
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
	// It reads all of list 0, then all of list 1, and keeps the end of list 2 open.
	look(&s, ui, 1, list(0), 0)
	unlook(&s, ui, 1)
	retain(&s, phone, 6 * HOUR)
	look(&s, ui, 2, list(1), 0)
	unlook(&s, ui, 2)
	look(&s, ui, 3, list(2), 20)
	testing.expect_value(t, held(phone, list(0)), 300)
	testing.expect_value(t, held(phone, list(1)), 300)
	testing.expect_value(t, held(phone, list(2)), 20)
	// It writes in list 3 while it reaches nobody.
	for len(s.links) > 0 {
		sim_cut(&s, 0)
	}
	for i in 0 ..< 5 {
		put(&s, phone, list(3), u64(i), 100)
	}
	// A day after it last looked at list 0, that goes; list 1, looked at later, stays, and so does all the rest.
	retain(&s, phone, 18 * HOUR + 1)
	testing.expect_value(t, held(phone, list(0)), 0)
	testing.expect_value(t, held(phone, list(1)), 300)
	testing.expect_value(t, held(phone, list(2)), 20)
	testing.expect_value(t, held(phone, list(3)), 5)
	// And when it holds more than it may, the lists looked at least lately go first, and what is watched stays.
	node_keep(&phone.node, {age = 24 * HOUR, bytes = u64(store_held(&phone.node.store)) / 2})
	retain(&s, phone, 1)
	testing.expect_value(t, held(phone, list(1)), 0)
	testing.expect_value(t, held(phone, list(2)), 20)
	testing.expect_value(t, held(phone, list(3)), 5)
	// Days later, what it wrote is still there, for nobody has it yet; what is watched is there however long.
	retain(&s, phone, 72 * HOUR)
	testing.expect_value(t, held(phone, list(2)), 20)
	testing.expect_value(t, held(phone, list(3)), 5)
	// Once its writing is held elsewhere, that goes too, in its time; and what went comes back when it is looked at.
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
	// It holds more than it may, all of it watched: once it has found that, it does not go over it again and again,
	// at every checkpoint, but only once it has grown by much since.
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
	// It has nothing to do until the next list comes of age.
	testing.expectf(t, node_retain_due(&phone.node) > phone.node.now, "due %v now %v running %v", node_retain_due(&phone.node), phone.node.now, phone.node.retain.running)
}

// A full replica that has said it holds what a partial one wrote, which therefore forgets it, and then starts again
// as a partial one itself, still offers it: nobody else may have it. (Review 1, 1.)
@(test)
review_full_takes_what_it_acks :: proc(t: ^testing.T) {
	state := seeded(41)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 1, relays = 1, ring = 256)
	defer sim_destroy(&s)
	big, laptop, phone := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 2, 1) // the phone and the laptop, directly, and no relay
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

// What says a window is settled is a full replica that was asked, with bounds within it; nothing else is believed, nor
// passed on. (Review 1, 2.)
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
	write_u8(&f, 1) // settled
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

// What a partial replica lets go of stays gone, though it is stopped at once after, as a host stops it. (Review 1, 3.)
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
	for node_retain(&phone.node) {}
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 0)
	// Stopped as a host stops it, with nothing written since but what letting go did.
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

// A full replica's outbox, filled again from its log when it starts, is emptied once it is level with another: it does
// not grow from one start to the next. (Review 1, 7A.)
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

// A window a full replica has said is settled, and which then goes before the client has been told so, is told that it
// is not, last of all. (Review 1, 8A.)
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
	// What the relay says reaches the phone, which has yet to tell its client.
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

// When a roster leaves nobody who can read a scope among those a partial replica reaches, its windows there are told
// that they are no longer settled. (Review 1, 8B.)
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
	d := draft_from(&owner.node.roster, max(owner.node.clock, owner.node.now << 16))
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

// A device becoming partial is not level with one that cannot read a scope it holds keys for, though it may no longer
// write there: it may have before. (Review 1, 9A.)
@(test)
review_level_in_every_scope :: proc(t: ^testing.T) {
	state := seeded(50)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 3, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	owner, laptop, other := s.nodes[0], s.nodes[1], s.nodes[2]
	owner.node.now = sim_now(&s, owner)
	d := draft_from(&owner.node.roster, max(owner.node.clock, owner.node.now << 16))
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

// An Ack of more than was sent makes no sense, and the session ends: it is not believed. (Review 1, 9B.)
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

// What is kept, however long it is said to be, is no longer than may be reckoned with: nothing wraps, and nothing is
// looked at again and again for having wrapped. (Review 1, 10.)
@(test)
review_keep_bounds :: proc(t: ^testing.T) {
	state := seeded(48)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	phone := s.nodes[1]
	node_keep(&phone.node, {age = max(u64), bytes = max(u64)})
	for node_retain(&phone.node) {}
	sim_put(&s, phone, 1)
	// What it wrote is written down a little after, as when lists were last used is; and then nothing for a long while.
	s.now += 10_000
	phone.node.now = sim_now(&s, phone)
	for node_retain(&phone.node) {}
	due := node_retain_due(&phone.node)
	testing.expectf(t, due == 0 || due > phone.node.now + 24 * 3600 * 1000, "due %v at %v", due, phone.node.now)
}

// Once nothing holds on to what is held beyond what may be, it is let go of soon, and not a month later. (Review 1, 11.)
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
	for node_retain(&phone.node) {}
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 200)
	session_close(ui)
	sim_settle(&s)
	s.now += 2000
	phone.node.now = sim_now(&s, phone)
	testing.expectf(t, node_retain_due(&phone.node) <= phone.node.now, "due %v, now %v", node_retain_due(&phone.node), phone.node.now)
	for node_retain(&phone.node) {}
	testing.expect(t, store_held(&phone.node.store) <= phone.node.keep.bytes)
}

// Brings a device becoming partial to the point where it has sent all it had to a relay, and waits to hear that it is
// durable there: true if it got there before hearing, as is wanted.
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

// What a device becoming partial is written, or given by a partial peer, while it waits to hear that all it sent is
// durable, is not lost when it hears, and goes on to be partial. (Review 2, 1A.)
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
			// A partial peer gives it something, and forgets it once told it is held.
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
		// It hears that what it sent is durable, and the link goes before it says more.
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

// A device becoming partial is not level for an Ack that refuses something, for the whole-scope watches of a roster
// since let go of, nor for watches the other refuses. (Review 2, 1B, 1C, 1D.)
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
			// Before anything is compared, the other says it holds none of what is watched.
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
				write_u8(&f, 4) // denied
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

// Two devices becoming partial, that meet only each other, are not level with each other: neither holds for good what
// the other has. (Review 2, 2.)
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

// What a full peer says of a window is believed only of what was asked for, and only when it says it is settled.
// (Review 2, 3A, 3B.)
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
			sim_pass(&s, s.links[0].a, s.links[0].b) // the watch reaches the peer, which has not answered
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

// A row in two lists, of which one was never said to be watched, as one held before lists' ages were kept, is kept as
// long as any, whichever list is gone over first. (Review 2, 6.)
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
	clear_used(&phone.node) // as though held before lists' ages were kept
	ui = sim_client(&s, phone)
	sim_watch(ui, 1, list_lo(a), list_hi(a), 0, {data = true})
	sim_settle(&s)
	session_close(ui)
	sim_settle(&s)
	s.now += 5000
	phone.node.now = sim_now(&s, phone)
	for node_retain(&phone.node) {}
	testing.expect_value(t, store_range(&phone.node.store, list_lo(b), list_hi(b)).count, 1)
}

// What a peer refused is not made up for by a later Ack that refuses nothing: a device becoming partial is not level on
// that session, and offers the row again. (Review 3, 1.)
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
	// Then something more is written, sent, and acknowledged with nothing refused.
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

// A window a full peer is asked for with a limit, narrowed here to what is held, is not emptied by bounds the peer says
// that meet what was asked but not the window. (Review 3, 2.)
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
	sim_link(&s, 1, 0) // to a full peer, which is not to be believed of more than it was asked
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

// A device becoming partial that is brought level by a full peer that is not a relay does not record all it was sent as
// though it were its own: it can let go of it once partial, and does not send it all back. (Review 3, 3.)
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

// A device becoming partial, dialled by a full peer, is brought level as well as one that dials. (Review 3, 5.)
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
	sim_link(&s, 0, 1) // the desk dials
	sim_settle(&s)
	testing.expect_value(t, store_range(&desk.node.store, KEY_MIN, KEY_MAX).count, 2)
	testing.expect_value(t, store_range(&laptop.node.store, KEY_MIN, KEY_MAX).count, 2)
	testing.expect(t, laptop.node.whole)
}

// Something refused before a device becoming partial has sent all it has, however early, means it is not level on that
// session; and what a peer says it refused is not taken on trust into the outbox. (Review 4, 1, 2.)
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
			// The first cells have gone, and there is more to send.
			for _ in 0 ..< 1000 {
				if l.a.seq_out > 0 || l.a.level_at > 0 {
					break
				}
				sim_pass(&s, l.a, l.b)
				sim_pass(&s, l.b, l.a)
			}
			testing.expect(t, l.a.seq_out > 0 && l.a.level_at == 0, "never between")
			// Whatever of a frame from the relay is on its way arrives whole first: frames are cut up as they go.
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

// When lists were last watched is written down soon after, though the node is never stopped, as a browser's tab may go
// without stopping it: a list read the day before is not let go of after, and one read long ago is. (Review 5, 2.)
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
		for node_retain(&x.node) {} // as a host does, when it is due
	}
	look :: proc(s: ^Sim, x: ^Sim_Node, list: List) {
		ui := sim_client(s, x)
		sim_watch(ui, 1, list_lo(list), list_hi(list), 0, {data = true})
		sim_settle(s)
		session_close(ui)
		sim_settle(s)
	}
	// Gone without being stopped: what was synced is there, and what was checkpointed.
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
	testing.expect(t, store_checkpoint(&phone.node.store)) // as it was, on the first day
	tick(&s, phone, 10_000)
	tick(&s, phone, 29 * DAY)
	look(&s, phone, list) // read again on the 29th day
	tick(&s, phone, 10_000)
	gone(&s, phone)
	tick(&s, phone, 2 * DAY)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 1)
	// And one not read again goes when its time is up, however often the device comes and goes.
	tick(&s, phone, 10_000)
	gone(&s, phone)
	tick(&s, phone, 29 * DAY)
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 0)
}

// A row in several places of one list that is let go of is let go of once: what it left behind is counted once.
// (Review 5, 3.)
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
	for node_retain(&phone.node) {}
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 0)
	testing.expectf(t, phone.node.forgot - forgot == 6, "forgot %d cells of 6", phone.node.forgot - forgot)
	_ = held
}

// After a crash, what a partial replica's log has to say of what it held since its last checkpoint is replayed: what it
// was given by others it may let go of, offline, as anything; only what its own clients wrote is kept until a full
// replica holds it.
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
	// It writes, while it reaches nobody, and then loses its power: none of this was checkpointed.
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
	// Days later, still offline: what others wrote goes, and what it wrote stays.
	node_keep(&phone.node, {age = 1000, bytes = 0})
	for node_retain(&phone.node) {} // as it starts: when it last watched the list was lost with the rest, and is now
	s.now += 100_000
	phone.node.now = sim_now(&s, phone)
	for node_retain(&phone.node) {}
	testing.expect_value(t, store_range(&phone.node.store, list_lo(list), list_hi(list)).count, 1)
	// And once it reaches a full replica, that is had there too.
	sim_link(&s, 1, 2)
	sim_link(&s, 0, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&big.node.store, list_lo(list), list_hi(list)).count, 21)
	testing.expect_value(t, phone.node.outbox.root, 0)
}

// A full replica that is being brought level, and is asked meanwhile for the end of a list, shows the end of the list,
// as the one it is brought level by says it is: not as much as it happened to hold of the list when it was asked, and
// all that comes after into the bargain. Its window is settled once that one has said so; and one with nobody to ask
// is the one that says so.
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
	// Alone, it is all there is: settled.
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

// A window of limited size that waits for a full replica to bound it is, meanwhile, what is held: as rows come, from
// wherever, it is bounded again, and stays about its size, rather than growing with all that comes, all of it sent to
// the client (again, whole, whenever the client falls behind), as in a browser being brought level it did.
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
	// The relay is asked, and its answer does not come: nothing passes between them until they settle.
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
	// Once answered, it is as the answer says, and grows with its list from then on.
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

// A full replica being brought level by another that holds much, asked meanwhile for the end of a list, has it at
// once, before the rest: what the other answers a window of limited size with goes before the rest of what it sends.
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
	for !up.a.ready || !up.b.ready {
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

// A row of a list, `tag`, with a value of so many bytes.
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

// Draws all a client is said, until it is said nothing more.
@(private)
sim_drain :: proc(ui: ^Session) {
	for len(session_output(ui)) > 0 {
		session_sent(ui, len(session_output(ui)))
	}
}

// What answers a window hurried goes first, but in its own order: the rows it found the watcher lacked go before what
// says the window is level, however many of them there are, and however the comparing of it went.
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

// What says a window hurried is level waits for what has changed in it to be said first, though what goes first may
// go past a shut window and what has changed may not: else a row moved, while the window was being filled, from what was
// still to be filled to what was filled already would be in neither, and once the window was level only its move would
// be said of it, not what it holds. What has changed goes with it as far as what goes first may: what it all fits in is
// not held back a round trip; and what it does not, waits, all of it.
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
	ROWS :: 100 // of 1000 bytes: what shuts the window, as small as it is (see below), and the rest less than what goes first may go past it
	put :: proc(s: ^Sim, x: ^Sim_Node, order: u64, id: Id = {}) -> Id {
		s.now += 3
		x.node.now = sim_now(s, x)
		place: [24]byte
		put_u64(place[:], 1 << 32 | 5)
		put_u64(place[8:], 5)
		put_u64(place[16:], order)
		if id != {} {
			_ = node_write(&x.node, {{id, PLACE, .Place, node_stamp(&x.node), place[:]}}) // moved, and nothing else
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
	testing.expect(t, window_held(at) && at.window.size == WINDOW_MIN) // the way is quick: as small as it is
	ui := sim_client(&s, phone)
	defer session_close(ui)
	sim_watch(ui, 1, list_lo(list), list_hi(list), 1000, {data = true})
	sim_drain(ui)
	out := slice.clone(session_output(pt))
	session_sent(pt, len(out))
	testing.expect(t, session_input(at, out))
	delete(out)
	testing.expect_value(t, len(at.hurried), 1)

	// The owner fills the window until it is shut, the phone saying nothing of what it took.
	for window_open(at) {
		out = slice.clone(session_output(at))
		session_sent(at, len(out))
		testing.expect(t, len(out) > 0 && session_input(pt, out))
		delete(out)
	}
	testing.expect(t, at.first_head < len(at.first))
	if more {
		// More changes than what goes first may take past the window: the move cannot go with them all.
		value: [1000]byte
		for row in rows[:90] {
			s.now += 3
			owner.node.now = sim_now(&s, owner)
			_ = node_write(&owner.node, {{row, DATA, .Value, node_stamp(&owner.node), value[:]}})
			free_all(context.temp_allocator)
		}
	}
	// The last row, still to be filled, moves to what was filled first.
	put(&s, owner, 5, last)
	testing.expect(t, at.cursor < owner.node.events.next)
	out = slice.clone(session_output(at))
	session_sent(at, len(out))
	testing.expect(t, session_input(pt, out))
	delete(out)
	for task in at.first[at.first_head:] {
		testing.expect(t, task.kind != .Fill) // all it was filled with went past the shut window
	}
	for w in at.watches {
		testing.expectf(t, !w.level || at.cursor == owner.node.events.next, "level with %d of %d changes said", at.cursor, owner.node.events.next)
		// And it is not held back a round trip for that, if the move could go with it, as what goes first may; and if not,
		// it waits.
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

// What says a window hurried is level, waiting for what has changed to be said first, has for it the room live text
// given this turn took, as all else made beside live text has (see pump): live text overtakes what has changed, and never
// takes its place, so the window is not left a turn unlevel for it.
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
	at := s.links[0].b // the owner's end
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

	// Something changes in the window, and what says it is level is next to go first: once what has changed is said.
	sim_put_big(&s, owner, 5, 100, 100)
	testing.expect(t, at.cursor < owner.node.events.next)
	queue(at, true, {kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = true})
	for &x in at.watches {
		x.level = false
	}
	// The pipe holds a little more than OUT_HIGH: what was there, and live text given this turn, 8 KiB of it.
	at.peer_took = false // no window: what bounds it is the pipe alone
	resize(&at.out, len(at.out) + OUT_HIGH + 100)
	at.bulk_more = 8 << 10
	testing.expect(t, run_tasks(at))
	at.bulk_more = 0
	testing.expectf(t, at.cursor == owner.node.events.next, "what changed was not said: %d of %d", at.cursor, owner.node.events.next)
	testing.expect(t, at.watches[0].level, "the window was left unlevel for live text")
}

// A watch replaced is not hurried for the one it was: what replaces it, however large, waits its turn.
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
	at := s.links[0].b // the owner's end
	a, b := List{1 << 32 | 5, 5}, List{1 << 32 | 6, 6}
	sim_watch(at, 10, list_lo(a), list_hi(a), 200, {data = true})
	testing.expect(t, slice.contains(at.hurried[:], 10))
	_ = session_output(at) // some of it, not all
	sim_watch(at, 10, list_lo(b), list_hi(b), 0, {data = true, known = true})
	_ = session_output(at)
	testing.expect(t, !slice.contains(at.hurried[:], 10), "a watch replaced stayed hurried for what replaced it")
}

// A full replica alone says a window is settled: it is all there is. Once it asks another, it says so no longer until
// that one answers; and a window that its client has gone on from with a page before it is not cut short there, before
// the answer or after, or what lay between the two would be in neither.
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
	// The page before it, as a client asks for it when it is scrolled to.
	page := ui.watches[0]
	sim_watch(ui, 2, list_lo(list), page.lo, 50, {data = true, live = true, back = true, counts = true})
	sim_drain(ui)
	// And more, after.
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
	// Until both are ready, and no more: what the relay says once its end is ready is held back, its answer too.
	for !up.a.ready || !up.b.ready {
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

// A relay hushed, as one is once every other device it carries is reached directly, owes nothing more: what it was
// asked and never answered is not waited for for ever.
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
	// Asked of the relay; and, before it answers, the other is reached directly, and the relay hushed.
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

// A new roster asks again of whoever can answer; of a full replica alone, nobody: its windows stay settled.
@(test)
review6_roster_leaves_alone_settled :: proc(t: ^testing.T) {
	state := seeded(99)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256) // the relay is never reached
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

// A row offered again, once all that was to be sent of it has been, is offered then: not when something else is next
// to be said.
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
	// As though it had been acknowledged while a cell of it, killed since, was still to be sent.
	tree_put(&phone.node, &phone.node.outbox, {id[0], id[1], 0, 0, 0}, {})
	append(&ps.tasks, Task{kind = .Cell, row = id, lo = {id[0], id[1], u64(DATA) << 8, 0, 1}})
	append(&ps.reoffer, id)
	testing.expect(t, len(session_output(ps)) > 0, "a row to offer again waited for something else to be said")
	free_all(context.temp_allocator)
}

// A window that its client has gone on from below is not cut short there; and what a full replica said of less than it,
// is not taken for the whole of it: the whole is asked for, and kept up, before it is said to be settled.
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
	// Held by both, and then the phone is away.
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
	// And kept up, all of it.
	sim_put(&s, owner, 166)
	sim_settle(&s)
	sim_drain(ui)
	w = find(ui, 1)
	testing.expect_value(t, store_range(&phone.node.store, w.lo, w.hi).count, store_range(&owner.node.store, w.lo, w.hi).count)
}

// A relay does not sleep with what goes first still to be done.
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
	at := s.links[0].b // the relay's end
	list := List{1 << 32 | 5, 5}
	sim_watch(at, 7, list_lo(list), list_hi(list), 50, {data = true, back = true})
	testing.expect(t, len(at.first) > 0)
	saved: [dynamic]byte
	defer delete(saved)
	testing.expect(t, !session_save(at, &saved), "a relay would sleep with a window's answer still to give")
}

// A full replica that was all there was, asked of another once it reaches it, bounds its window as rows come, though
// what it said of it before has yet to be told.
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
	// Until both are ready, and no more: what the relay says once its end is ready is held back, its answer too.
	for !up.a.ready || !up.b.ready {
		sim_pass(&s, up.a, up.b)
		if !up.a.ready {
			sim_pass(&s, up.b, up.a)
		}
	}
	for i in 10 ..< 410 {
		sim_put(&s, owner, u64(i))
	}
	sim_drain(ui)
	w := ui.watches[0]
	testing.expectf(t, store_range(&owner.node.store, w.lo, w.hi).count <= 100, "a window of 50 spans %d rows", store_range(&owner.node.store, w.lo, w.hi).count)
	testing.expect(t, !w.settled)
}

// A relay hushed is forgotten as one gone is: what it said stands for nothing once it no longer keeps it up.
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
	// The other goes: the relay is asked again, and until it answers the window is not settled.
	sim_cut(&s, len(s.links) - 1)
	sim_drain(ui)
	testing.expect(t, !to_relay.paused)
	testing.expect(t, !ui.watches[0].settled, "a window was settled while the relay it waits for had yet to answer")
	sim_settle(&s)
	sim_drain(ui)
	testing.expect(t, ui.watches[0].settled)
}

// A peer that says, again and again, that a window gone on from is less than it is, is not believed: the window is not
// asked for again on its word, nor are what others said of it forgotten.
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
	// A key within the window, past where it begins.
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
	rogue := s.links[1].a // the phone's end of the link to the second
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

// A full replica brought level by a relay while the relay is still taking in what was written, both falling behind
// what comes in (rings of 256 changes): what it is sent is what there is, about once; not all it lacks again whenever
// either falls behind, and again, while what it lacked is still on its way.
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
	for _ in 0 ..< 4 { // the writing on its way to the relay, and some there
		sim_pass(&s, up.a, up.b)
		sim_pass(&s, up.b, up.a)
	}
	sim_link(&s, 1, 2)
	sim_settle(&s)
	testing.expect_value(t, store_range(&fresh.node.store, list_lo(list), list_hi(list)).count, 3000)
	sent: u64
	for l in s.links {
		if l.an == 1 {
			sent = l.b.taken // what the relay said to it
		}
	}
	whole := u64(3000 * 300) // about what the rows come to, said
	testing.expectf(t, sent < 2 * whole, "%d bytes were sent to bring level %d bytes' worth", sent, whole)
}

// A full replica taking in much from one peer, faster than its ring of changes keeps, misses only what came from that
// peer, which it would never send back: it goes on, rather than asking for everything afresh as though it had missed
// what it should send.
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

// What is queued to be sent is not queued again: a row, nor what a Fill still to come will send; but what a step undone
// took back is, and so is what one begun has passed, and what goes first is not taken to be sent by what goes after it.
@(test)
queued_once :: proc(t: ^testing.T) {
	state := seeded(108)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b // the relay's end: its peer is a full replica, to which every row may be pushed
	list := List{1 << 32 | 5, 5}
	key := Key{list_lo(list)[0], list_lo(list)[1], 7, 1, 2}
	other := Key{list_lo(list)[0], list_lo(list)[1], 9, 3, 4}
	base := len(at.tasks)
	push_row(at, key_row(key), false)
	push_row(at, key_row(key), false)
	testing.expect_value(t, len(at.tasks) - base, 1)
	// Taken back, as by a step undone: then queued again.
	resize(&at.tasks, base)
	push_row(at, key_row(key), false)
	testing.expect_value(t, len(at.tasks) - base, 1)
	// Begun, it sent some of the row as it was then: the rest is not all of it.
	at.tasks[base].lo = key_next(Key{key[0], key[1], 0, 0, 0})
	push_row(at, key_row(key), false)
	testing.expect_value(t, len(at.tasks) - base, 2)
	// What a Fill still to come will send.
	queue(at, false, {kind = .Fill, lo = list_lo(list), hi = list_hi(list)})
	push_range(at, other, key_next(other), 0, false)
	push_range(at, key, list_hi(list), 0, false)
	testing.expect_value(t, len(at.tasks) - base, 3)
	// But not what it has gone past.
	at.tasks[len(at.tasks) - 1].lo = key_next(other)
	push_range(at, key, list_hi(list), 0, false)
	testing.expect_value(t, len(at.tasks) - base, 4)
	// Hurried: only what goes first counts.
	at.hurrying = true
	push_row(at, key_row(other), true)
	push_range(at, other, key_next(other), 0, false)
	at.hurrying = false
	testing.expect_value(t, len(at.first), 2)
	clear(&at.tasks)
	clear(&at.first)
	at.task_head, at.first_head = 0, 0
}

// What was done of a queue still being added to is let go of, once it is most of it: a session drained a turn at a time
// while its peer asks more is seldom idle, and held every task it ever had, and what said where each was, until it was.
// What is still to do is still found where it is: a row queued is not queued again, nor what a Fill still to come sends.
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
	at.task_head = base + 150 // done, as if sent, with more yet to do
	// Its pipe full, so that nothing more is done now: only what is done is let go of.
	sent := len(at.out)
	resize(&at.out, len(at.out) + OUT_HIGH + 1)
	_ = session_output(at)
	testing.expectf(t, len(at.tasks) == 51 && at.task_head == 0, "%d tasks held, %d of them done, of 51 still to do", len(at.tasks), at.task_head)
	testing.expectf(t, len(at.queued[0]) <= 50, "%d rows said to be queued, of 50 still to be sent", len(at.queued[0]))
	// What is still to do is found where it is now.
	n := len(at.tasks)
	push_row(at, row(170), false)
	testing.expect_value(t, len(at.tasks), n)
	testing.expect(t, fill_covers(at, list_lo(list), list_hi(list), false), "what a Fill still to come sends is not found")
	push_row(at, row(10), false) // done: queued again
	testing.expect_value(t, len(at.tasks), n + 1)
	resize(&at.out, sent)
	clear(&at.tasks)
	clear(&at.queued[0])
	clear(&at.fills[0])
	at.task_head, at.fills_head[0] = 0, 0
	at.fill_stale[0] ||= at.fill_ready
}

// Letting go of what was done of one queue costs what that queue holds, not what the other does: a big first sync's
// rows in `tasks`, while windows asked meanwhile are hurried in `first`, each of whose compactions walked all of them
// before, and had the other's index made again. Counted as work, not as time.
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
		push_row(at, row(i), false) // still to do, in `tasks`
	}
	sent := len(at.out)
	resize(&at.out, len(at.out) + OUT_HIGH + 1) // its pipe full: nothing more is done now
	most := 0
	for round in 0 ..< 10 {
		for i in 0 ..< 128 {
			push_row(at, row(100_000 + round * 128 + i), true)
		}
		at.first_head = len(at.first) // done, as if sent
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

// A watch compared afresh is not compared where a Fill still to come will send all of it.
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
			at = l.b // the relay's end of the second's link: the second watches it whole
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

// A row of the outbox that a Fill left off in the midst of, for want of room, stays in the outbox when what was sent of
// it is acknowledged: the rest is still to be sent, and would otherwise be lost with the session. (Review of #16 at
// 7803ee4, 1.)
@(test)
a_row_left_off_stays_in_the_outbox :: proc(t: ^testing.T) {
	state := seeded(123)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 256)
	defer sim_destroy(&s)
	desk, dev := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1) // the desk dials
	sim_settle(&s)
	l := s.links[0]
	at := l.b // the partial replica's end: its peer is full, and is sent what its outbox holds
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
	for i in 0 ..< 120 { // a write at a time, as no segment holds them all at once where segments are small
		testing.expect(t, node_write(&dev.node, {{row, DATA + Slot(i), .Value, node_stamp(&dev.node), value}}))
	}
	in_outbox :: proc(x: ^Sim_Node, row: Id) -> bool {
		_, ok := tree_get(&x.node, x.node.outbox, {row[0], row[1], 0, 0, 0})
		return ok
	}
	testing.expect(t, in_outbox(dev, row), "the row is not in the outbox")
	// Sent by a Fill, as after a resync, which passes over what changed and compares afresh.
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
	// What came of it is kept, and acknowledged.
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

// A Fill that answers a partial peer's watch sends it only what it still watches when each row is sent: let go of the
// watch, and the rest is not sent. (Review of #16 at 7803ee4, 2.)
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
	sim_link(&s, 1, 0) // the partial replica dials
	sim_settle(&s)
	at := s.links[0].b // the full replica's end: its peer is partial
	testing.expect(t, !at.peer_full)
	at.peer_took = false // as with a peer that says nothing of what it took: nothing is held to a window
	list := List{1 << 32 | 5, 5}
	// Said to hold nothing of it: what answers is a Fill.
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

// A watch asked for over and over, said to hold nothing of what it watches, is answered by one Fill while that one is
// still to come. (Review of #16 at 7803ee4, 2.)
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
	at := s.links[0].b // the relay's end: its peer is a full replica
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

// Whether a Fill still to come will send all of a range is known however many are queued: more than one list holds
// (LIST_MAX), and whatever a step undone took back. (Review of #16 at 7803ee4, 3.)
@(test)
fills_queued_are_all_looked_at :: proc(t: ^testing.T) {
	state := seeded(126)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	GAPS :: LIST_MAX + 10
	for i in 0 ..= GAPS {
		sim_put(&s, s.nodes[0], u64(2 * i)) // with a key it does not list between each two
	}
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b // the relay's end: its peer is a full replica
	list := List{1 << 32 | 5, 5}
	tasks :: proc(s: ^Session) -> int {
		return len(s.tasks) - s.task_head + len(s.first) - s.first_head
	}
	// Listing a key between each two it holds: a range it lacks at each, in reply to a comparison begun again.
	sim_compare_again(t, at, 1)
	recon := make([dynamic]byte, context.temp_allocator)
	at_ := frame_begin(&recon, .Recon)
	write_varint(&recon, sim_compared(t, at, 1) << 1) // a reply to its comparison of the scope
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
	// And then that it holds nothing of the scope, over and over: one Fill, however many are before it.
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

	// A step undone takes back a Fill for which one within it was let go of: that one is still to come, and found.
	ranges :: proc(i: int) -> (lo, hi: Key) {
		lo = Key{1 << 32 | 5, 5, u64(10 * i), 0, 0}
		return lo, key_next(lo)
	}
	queue(at, false, {kind = .Synced, watch = 999}) // under way, and no Fill
	small_lo, small_hi := ranges(1)
	push_range(at, small_lo, small_hi, 0, false)
	m := session_mark(at)
	push_range(at, scope_lo(1), scope_hi(1), 0, false)
	testing.expect_value(t, len(at.tasks), 3)
	session_restore(at, &m)
	push_range(at, small_lo, small_hi, 0, false)
	testing.expect_value(t, len(at.tasks), 2)
	// Fills taken back, and their places taken by Rows: what is queued after them is found.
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

// A client's window begun again, as when it fell behind, is sent what it is asked for after that, though a Fill queued
// before would send it all: that goes before what says the window begins again, and the client lets go of what came
// of it. (Neon's review of #16 at 5c8c38b, P16R2-1.)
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
	queue(ui, false, {kind = .Fill, watch = 8, owed = true, lo = list_lo(list), hi = list_hi(list)}) // of another window
	resync(ui) // it fell behind
	restart := -1
	for x, i in ui.tasks[ui.task_head:] {
		if x.kind == .Synced && x.restart && x.watch == 7 {
			restart = ui.task_head + i
		}
	}
	testing.expect(t, restart >= 0, "nothing says the window begins again: the test does not test")
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true}) // and asks for more of it
	after := false
	for x, i in ui.tasks[ui.task_head:] {
		at := ui.task_head + i
		after ||= at > restart && x.kind == .Fill && !key_less(list_lo(list), x.lo) && !key_less(x.hi, list_hi(list))
	}
	testing.expect(t, after, "nothing after what says the window begins again sends what it asked for")
	sim_drain(ui)
	free_all(context.temp_allocator)
}

// While what says a window begins again is still to be said, a Row queued before it counts for nothing asked for after
// it, in `first` or in `tasks`; nor is a window a client asks for taken to be level with what it says it holds, which it
// lets go of then; but the Fill that says the window over, after it, counts. (Review of #16 at d6b8bed, 2, 3.)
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
	// Asked for again as it was, and said to hold what it held: compared, not taken to be level.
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
	// Nor compared, which would be said at once, before that: sent whole, after it, by resync's Fill, which counts.
	// (Neon 2's review at 426440f, 1.)
	testing.expect_value(t, len(ui.out), out)
	testing.expect(t, fill_covers(ui, list_lo(list), list_hi(list), false), "the window was taken to be level with what the client held before it began again")
	synced := false
	for x in ui.tasks[tasks:] {
		synced ||= x.kind == .Synced && x.watch == 7 && !x.restart
	}
	testing.expect(t, synced, "nothing says the window asked for is level")
	tasks = len(ui.tasks)
	// Asked for again as it was, holding nothing: the Fill after what says it begins again sends it.
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true})
	fills := 0
	for x in ui.tasks[tasks:] {
		fills += int(x.kind == .Fill)
	}
	testing.expect_value(t, fills, 0)
	sim_drain(ui)
	free_all(context.temp_allocator)
}

// All a client is told from now on, drawn as it is made.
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

// Of what a client was told, in order: whether watch 7 was compared before it began again (if it did), how many rows
// were sent since (or from the first) before it was first said to be level with [lo, hi), and whether it was.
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

// A window a client asks for again while what says its windows begin again is still to be said, saying what it holds of
// it, is not compared: a Recon would be said at once, before that, and answered from what the client lets go of then,
// and the window found level with what it was, not what it is. It is sent whole, after. (Neon 2's review of #16 at
// 426440f, 1.)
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
	resync(ui) // it fell behind
	testing.expect(t, restart_pending(ui) >= 0, "nothing says the window begins again: the test does not test")
	// Before that is said, it asks for all of the list, saying it holds what it held, and all of it.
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

// A window asked for again over more, while what was said of it as it was is still to go, is said to be level only once
// all of it is sent: not by what was to say it of what it was, which comes after only so much. (Found with Neon 2's 1.)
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
	sim_watch(ui, 7, list_lo(list), list_hi(list), 0, {data = true, live = true}) // before any of that is sent
	_, rows, level := sim_rows_by_level(sim_said(ui), list_lo(list), list_hi(list), restart = false)
	testing.expect(t, level, "the window was never said to be level with all of the list")
	testing.expectf(t, rows == 20, "%d rows sent before the window was said to be level with all 20", rows)
	free_all(context.temp_allocator)
}

// A Fill is listed among those still to come, whenever the index is made again: resync's, and one queued while what says
// a window begins again is still to be said, which goes first, where nothing is looked at before it is queued. So it is
// owed no longer once its watch is let go of. Listed before it was in its place, the index made again took it for done.
// (Neon's review of #16 at 75115dd, P16R3-1.)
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
	// The index to be made again, as a step undone may leave it, and the window begun again.
	ui.fill_stale = {true, true}
	resync(ui)
	testing.expect(t, restart_pending(ui) >= 0, "nothing says the window begins again: the test does not test")
	testing.expect_value(t, listed(ui, false), 1)
	testing.expect(t, fill_covers(ui, list_lo(list), list_hi(list), false), "resync's Fill was not found to send the window")
	// Then one that goes first, the index again to be made again: what goes first counts for nothing until the window
	// has begun again, and is not looked at before it is queued.
	ui.fill_stale = {true, true}
	queue(ui, true, {kind = .Fill, watch = 7, owed = true, lo = list_lo(list), hi = list_hi(list)})
	testing.expect_value(t, listed(ui, true), 1)
	testing.expect_value(t, owed(ui), 2)
	on_unwatch(ui, 7)
	testing.expect_value(t, owed(ui), 0)
	// And one listed as the index is made again with it there lets go of nothing: it does not lie within itself. (Taken
	// to, it would have whatever step is undone next make the index again for nothing.)
	ui.fill_stale = {true, true}
	append(&ui.tasks, Task{kind = .Fill, lo = key_next(list_lo(list)), hi = list_hi(list)})
	gen := ui.fill_gen
	fill_listed(ui, false, len(ui.tasks) - 1)
	testing.expect_value(t, ui.fill_gen, gen)
	testing.expect(t, fill_covers(ui, key_next(list_lo(list)), list_hi(list), false))
	sim_drain(ui)
	free_all(context.temp_allocator)
}

// A row whose last cell fills the room there is is sent once: nothing is left of it, and nothing says there is.
// (Review of #16 at d6b8bed, 4.)
@(test)
a_row_that_just_fits_is_done :: proc(t: ^testing.T) {
	state := seeded(130)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	sim_put(&s, s.nodes[0], 1) // a row of one cell
	sim_link(&s, 0, 1)
	sim_settle(&s)
	at := s.links[0].b // the relay's end
	list := List{1 << 32 | 5, 5}
	scan := tree_scan(&s.nodes[1].node, s.nodes[1].node.shelf, list_lo(list), list_hi(list))
	leaf, ok := tree_next(&scan)
	testing.expect(t, ok)
	row := key_row(leaf.key)
	// So much waiting that its one cell fills the room.
	pad := OUT_HIGH - 1 - (len(at.out) - at.sent)
	resize(&at.out, len(at.out) + pad)
	_, more := emit_run(at, row, {}, {row[0], row[1], 256 << 8, 0, 0})
	testing.expect(t, len(at.out) - at.sent >= OUT_HIGH, "the room was not filled: the test does not test")
	testing.expect(t, !more, "a row with nothing left of it was said to have more")
	// And a Fill of it is not left in the midst of it, to be counted as still sending it.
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

// A window's last row, sent in part for want of room, its place now and its value after: what the watch was owed has
// all come only once Synced says so, which comes after the value, as a reader that holds a row whole only then needs.
// (SPEC §9: a row's cells may come apart.)
@(test)
a_last_row_sent_in_part_is_whole_by_synced :: proc(t: ^testing.T) {
	state := seeded(132)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	x := s.nodes[0]
	for i in 0 ..< 2 {
		sim_put_big(&s, x, 5, u64(i), 70_000) // each more than the room there is
	}
	list := List{1 << 32 | 5, 5}
	ui := sim_client(&s, x)
	defer session_close(ui)
	sim_drain(ui)
	// Frames said since `from`: whether Synced of watch 7 was said, and how many bytes of cells came before it.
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
		// So much waits that only `room` is left; then what is made, all of it but that.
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
	one := turn(ui, OUT_HIGH) // the first row, and no room left
	synced, cells := said(one)
	testing.expect(t, !synced && cells > 70_000, "the first row did not go alone")
	two := turn(ui, 16) // room for the last row's place, and not its value
	synced, cells = said(two)
	testing.expect(t, !synced, "the window was said to be level with its last row's value still to come")
	testing.expect(t, cells > 0 && cells < 70_000, "the last row was not sent in part: the test does not test")
	// Then the rest, in as many turns as it takes: the value, and only after it, Synced.
	rest := make([dynamic]byte, context.temp_allocator)
	for _ in 0 ..< 4 {
		append(&rest, ..turn(ui, OUT_HIGH))
	}
	synced, cells = said(rest[:])
	testing.expect(t, synced && cells > 70_000, "Synced did not come, or came before the last row's value")
	free_all(context.temp_allocator)
}

// A Fill that goes on with a row it left off in the midst of, and so fills the room, begins no other: that would go out
// in part, its first cell now and the rest after, where whoever is shown the row would see it without them.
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
	at := s.links[0].b // the relay's end
	x := &s.nodes[1].node
	list := List{1 << 32 | 5, 5}
	scan := tree_scan(x, x.shelf, list_lo(list), list_hi(list))
	one, _ := tree_next(&scan)
	two, _ := tree_next(&scan)
	row := key_row(one.key)
	cells := tree_scan(x, x.cells, {row[0], row[1], 0, 0, 0}, {row[0], row[1], 256 << 8, 0, 0})
	_, _ = tree_next(&cells)
	last, ok := tree_next(&cells) // its value, which is left to send
	testing.expect(t, ok)
	// Left off in the midst of the first row, with its value still to send, and with so much waiting that the value
	// fills the room.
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

// A row a Fill left off in the midst of is gone on with only while the peer would still keep it, as any row it reaches
// is: once a client lets go of the window, not the rest of it. (Neon 2's review of #16 at 426440f, 2.)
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
	first := session_output(ui) // the row, as far as there is room for it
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

// A row sent as there is room for it has for it the room live text given this turn took, as all else made beside live
// text has (see pump): whether it is left off in its midst, and whether a row is begun after one gone on with. Else live
// text would take the place of the rows, which it only overtakes. (So with a window that shuts as a task begins, for
// then what it stops at is not gone on with this turn: with the window open, run_tasks, held to OUT_HIGH + bulk_more,
// would go on with it at once.)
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
	at := s.links[0].b // the relay's end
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
	// What a task makes with 4 KiB of room left in the pipe and a window shut by its first byte, and so much live text
	// given beside what waits, which bulk_more says.
	made :: proc(at: ^Session, task: Task, live: int) -> int {
		cells_close(at)
		session_sent(at, len(at.out) - at.sent)
		resize(&at.out, OUT_HIGH - 4096 + live)
		at.peer_took = true
		at.window.size = window_in_flight(at) - u64(live) + 1
		from := len(at.out)
		at.task_head = len(at.tasks) // nothing else queued
		queue(at, false, task)
		at.bulk_more = live
		_ = run_tasks(at)
		at.bulk_more = 0
		cells_close(at)
		return len(at.out) - from
	}
	tasks := []Task {
		{kind = .Row, row = row}, // left off in its midst, or not
		{kind = .Fill, lo = list_lo(list), hi = list_hi(list)}, // so too, and a row begun after
		{kind = .Fill, lo = key_next(one.key), hi = list_hi(list), row = row, at = value.key}, // one gone on with first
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

// Whether a Fill still to come will send all of a range is what going over every one would say, whatever is queued,
// done, gone on with, or taken back by a step undone, and with nothing counted that goes before what says a window
// begins again while that is still to be said.
@(test)
fills_covered_as_all_would_say :: proc(t: ^testing.T) {
	// So many worlds of so many steps each: ./x sim asks for more.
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
	at := s.links[0].b // the relay's end: its peer is a full replica
	key :: proc(i: int) -> Key {
		return {1 << 32 | 5, 5, u64(i), 0, 0}
	}
	range :: proc() -> (lo, hi: Key) {
		a := rand.int_max(64)
		return key(a), key(a + 1 + rand.int_max(min(64 - a, 1 + rand.int_max(64))))
	}
	every :: proc(s: ^Session, lo, hi: Key, first: bool) -> bool {
		// Nothing before what says a window begins again counts while that is still to be said: in `first`, nothing.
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
		switch rand.int_max(13) {
		case 0 ..< 6:
			push(t, at, seed)
		case 6:
			queue(at, rand.int_max(2) == 0, {kind = .Row, row = {1 << 32, u64(rand.int_max(1000))}})
		case 7, 8:
			// The one under way goes on, or is done: of `first` while there is any, as run_tasks does.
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
			// What says a window begins again, and the Fill after it, as resync queues them.
			lo, hi := range()
			queue_begun_again(at, 1, lo, hi)
		case:
			lo, hi := range()
			first := rand.int_max(3) == 0
			testing.expectf(t, fill_covers(at, lo, hi, first) == every(at, lo, hi, first), "seed %d: covered %v, %v going over every one", seed, fill_covers(at, lo, hi, first), every(at, lo, hi, first))
			// And every Fill still to come is listed as one (fills_pending), as on_unwatch and recon_unfilled need.
			for which in 0 ..< 2 {
				list, head := at.tasks[:], at.task_head
				if which == 1 {
					list, head = at.first[:], at.first_head
				}
				pending, j := fills_pending(at, which == 1), 0 // in order, as they were queued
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

// A way between two sessions as a network is: so many bytes a round at most, arriving so many rounds after they went.
@(private)
Sim_Way :: struct {
	line:   [dynamic]Sim_Held,
	queued: int, // bytes on the way, not yet arrived
}

@(private)
Sim_Held :: struct {
	due:   int, // the round from which it may arrive
	bytes: []byte,
}

// What the session has to say goes onto the way, all of it, as onto a socket that takes it.
@(private)
sim_way_send :: proc(from: ^Session, way: ^Sim_Way, round, latency: int) {
	out := session_output(from)
	if len(out) > 0 {
		append(&way.line, Sim_Held{round + latency, slice.clone(out)})
		way.queued += len(out)
		session_sent(from, len(out))
	}
}

// And comes off it, so many bytes a round, in order.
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

// A full replica brought level over a slow way (8 KiB a round of 10 ms, 150 ms each way: 10 MB takes some 1,200 rounds): whether a window its client
// asks for meanwhile is answered soon, and when it holds everything.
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
	l := s.links[0] // fresh dials: l.a is its, l.b the other's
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
			l.a.peer_took, l.b.peer_took = false, false // as with a peer that says nothing of what it took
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

// What is made for a peer is held to a window, so that a window asked for in the midst of bringing it level goes ahead
// of what was made before, within a few round trips, rather than after all that lay on the way; and so that it is
// brought level no later.
@(test)
held_to_a_window :: proc(t: ^testing.T) {
	answered, whole := slow_way_run(t, held = true)
	answered_unheld, whole_unheld := slow_way_run(t, held = false)
	testing.expectf(t, answered >= 0 && answered <= 150, "a window was answered %d rounds after it was asked for (%d without a window)", answered, answered_unheld)
	testing.expectf(t, answered_unheld > 600, "without a window, it was answered after %d rounds: the test does not test", answered_unheld)
	testing.expectf(t, whole >= 0 && f64(whole) <= 1.05 * f64(whole_unheld), "brought level in %d rounds, %d without a window", whole, whole_unheld)
}

// A peer that comes to say what it took later than it did, as one that is busy does, is sent as much as the way takes
// still: the window grows to what is delivered while word of it comes, rather than shrink to its least and stay there,
// held to the least round trip it ever saw. And one that is not late is not taken to be, however much the window
// lets wait on the way: it stays what keeps the way busy, and no more.
@(test)
window_takes_no_wait_of_its_own_for_the_way :: proc(t: ^testing.T) {
	late_to_say(t, late = false)
}

// A peer kept from running but now and then, as a busy machine keeps one: it takes in all that has come, and says what
// it took, only as it wakes, every half second to a second, and now and then sooner. What it takes in as it wakes is
// what the window let come meanwhile: the window holds what is delivered between its wakings, not in the least round
// trip it ever saw, nor even in one of its round trips, some of which are short.
@(test)
window_follows_a_peer_that_wakes_now_and_then :: proc(t: ^testing.T) {
	late_to_say(t, late = true, lumpy = true, within = 950) // and without the doubling, 1,012; on main, 1,764
}

// And one that wakes only then, never sooner: each time it wakes, all the window let come is all it takes, and the
// rate it is seen to take is no more than that. The window doubles at each, rather than growing at each by what that
// rate delivers in the least round trip, and so 2 MB goes in some 450 rounds: with no more held for a lump than the lump,
// some 780; on main, some 1,740.
@(test)
window_grows_for_a_peer_only_now_and_then_awake :: proc(t: ^testing.T) {
	late_to_say(t, late = true, lumpy = true, only_then = true, rows = 1000, within = 600)
}

@(private)
late_to_say :: proc(t: ^testing.T, late: bool, lumpy := false, only_then := false, rows := 5000, within := 800) {
	state := seeded(113)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	ROWS := rows // of 2000 bytes: 10 MB, unless said otherwise
	for i in 0 ..< ROWS {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0] // fresh dials: l.a is its, l.b the big one's
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	// Rounds of 10 ms; 16 KiB a round each way (1.6 MB/s), arriving a round later: a round trip of 20 ms, but what the
	// fresh one says, from round LATE on, comes 8 rounds later still, as from a peer too busy to say sooner; and for
	// longer than the most delivered is kept (WINDOW_RATE_KEPT).
	LATE :: 40
	whole := -1
	most: u64
	// Of a peer that wakes now and then: what has come to it meanwhile, and when it next wakes.
	held: [dynamic]byte
	defer delete(held)
	wake := LATE
	for round in 0 ..< 20_000 {
		s.now += 10
		big.node.now = sim_now(&s, big)
		fresh.node.now = sim_now(&s, fresh)
		if !lumpy || round < LATE {
			sim_way_send(l.a, &up, round, 9 if late && round >= LATE else 1)
			sim_way_deliver(&down, l.a, round, 16 << 10)
		} else {
			// What comes waits for it, as in a socket's buffer, at the rate the way allows.
			budget := 16 << 10
			for budget > 0 && len(down.line) > 0 && down.line[0].due <= round {
				h := &down.line[0]
				n := min(budget, len(h.bytes))
				append(&held, ..h.bytes[:n])
				budget -= n
				down.queued -= n
				if n == len(h.bytes) {
					delete(h.bytes)
					ordered_remove(&down.line, 0)
				} else {
					rest := slice.clone(h.bytes[n:])
					delete(h.bytes)
					h.bytes = rest
				}
			}
			if round >= wake || (!only_then && rand.int_max(20) == 0) {
				if len(held) > 0 {
					testing.expect(t, session_input(l.a, held[:]))
					clear(&held)
				}
				sim_way_send(l.a, &up, round, 1)
				if round >= wake {
					wake = round + 50 + rand.int_max(61)
				}
			}
		}
		sim_way_send(l.b, &down, round, 1)
		sim_way_deliver(&up, l.b, round, 16 << 10)
		if round > (LATE if only_then else LATE + 300) {
			most = max(most, l.b.window.size)
		}
		if whole < 0 && store_range(&fresh.node.store, list_lo(list), list_hi(list)).count == ROWS {
			whole = round
			break
		}
		free_all(context.temp_allocator)
	}
	// 10 MB at 16 KiB a round is some 640 rounds; with word of it 100 ms late, some 1,000, the window holding what is said
	// late in a lump; of a peer that wakes every 0.5 to 1.1 s, some 690, holding what is delivered in that. Held to the
	// least round trip it ever saw, the window is some 100 or 160 KiB, and it takes some 1,300 rounds, or 1,700.
	fmt.printfln("     %d MB brought level in %d rounds; the window at most %d KiB (rtt %d, rate %d)%s", ROWS / 500, whole, most >> 10, l.b.window.rtt, l.b.window.rate, " of a peer only now and then awake" if only_then else " of a peer that wakes now and then" if lumpy else " once word came late" if late else "")
	testing.expectf(t, whole >= 0 && whole <= within, "brought level in %d rounds", whole)
	if late && !only_then {
		testing.expectf(t, most >= 110 << 10, "the window grew to no more than %d KiB", most >> 10)
	} else if !late {
		// What keeps 1.6 MB/s busy over 20 ms is some 32 KB, and the window is its least, 64 KiB, or 2.5 times what is
		// delivered in the least round trip there is (30 ms here: the round a Took waits to be sent in counts).
		testing.expectf(t, l.b.window.rtt <= 30, "the window took a round trip of %d ms, of its own wait, for the way's", l.b.window.rtt)
		testing.expectf(t, most <= 160 << 10, "the window grew to %d KiB, of its own wait", most >> 10)
	}
}

// A host that is told what its peer took a batch at a time, and draws what its session says after each message of the
// batch, as the web's does, takes its least round trip to be as long as the batches make it; and a window that holds
// so much already holds a batch, and is not made larger for it, a batch besides: else what is made waits on the way
// a batch longer, and a window asked for meanwhile is answered so much later, for nothing.
@(test)
window_holds_no_batch_twice :: proc(t: ^testing.T) {
	state := seeded(113)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 15000 {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0] // fresh dials: l.a is its, l.b the big one's
	ui := sim_client(&s, fresh)
	defer session_close(ui)
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	BATCH :: 20 // rounds of 10 ms: what the fresh one says reaches the big one's host only so often
	ASK :: 900
	answered := -1
	for round in 0 ..< 4000 {
		s.now += 10
		big.node.now = sim_now(&s, big)
		fresh.node.now = sim_now(&s, fresh)
		sim_way_send(l.a, &up, round, 1)
		sim_way_send(l.b, &down, round, 1)
		if round % BATCH == 0 {
			for len(up.line) > 0 && up.line[0].due <= round {
				h := up.line[0]
				ordered_remove(&up.line, 0)
				up.queued -= len(h.bytes)
				testing.expect(t, session_input(l.b, h.bytes))
				delete(h.bytes)
				sim_way_send(l.b, &down, round, 1) // and draws what it says, as after each message
			}
		}
		sim_way_deliver(&down, l.a, round, 16 << 10)
		if round == ASK {
			sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
		}
		for len(session_output(ui)) > 0 {
			session_sent(ui, len(session_output(ui)))
		}
		if round > ASK && len(ui.watches) > 0 && ui.watches[0].settled {
			answered = round - ASK
			break
		}
		free_all(context.temp_allocator)
	}
	// As on main, 61 rounds; with the batch held besides the window, 90.
	testing.expectf(t, answered >= 0 && answered <= 65, "a window asked for was answered %d rounds later", answered)
}

// A peer awake only now and then is let come, at each wake, what it takes in one; once it takes less than it was let,
// the window holds a little more than that, not twice it: else a wake's worth of what was made waits on the way, ahead
// of a window asked for, which is then answered a wake later.
@(test)
window_drains_once_a_peer_takes_less :: proc(t: ^testing.T) {
	state := seeded(113)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 15000 {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0] // fresh dials: l.a is its, l.b the big one's
	ui := sim_client(&s, fresh)
	defer session_close(ui)
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	held: [dynamic]byte
	defer delete(held)
	ASK :: 1200
	wake := 40
	answered := -1
	for round in 0 ..< 6000 {
		s.now += 10
		big.node.now = sim_now(&s, big)
		fresh.node.now = sim_now(&s, fresh)
		// The fresh one wakes every 50 to 110 rounds from the 40th: it takes in what came, and says so, only then.
		awake := round < 40 || round >= wake
		if awake {
			if len(held) > 0 {
				testing.expect(t, session_input(l.a, held[:]))
				clear(&held)
			}
			sim_way_send(l.a, &up, round, 1)
			if round >= wake {
				wake = round + 50 + rand.int_max(61)
			}
		}
		sim_way_send(l.b, &down, round, 1)
		sim_way_deliver(&up, l.b, round, 1 << 30)
		budget := 16 << 10
		for budget > 0 && len(down.line) > 0 && down.line[0].due <= round {
			h := &down.line[0]
			n := min(budget, len(h.bytes))
			append(&held, ..h.bytes[:n])
			budget -= n
			down.queued -= n
			if n == len(h.bytes) {
				delete(h.bytes)
				ordered_remove(&down.line, 0)
			} else {
				rest := slice.clone(h.bytes[n:])
				delete(h.bytes)
				h.bytes = rest
			}
		}
		if round == ASK {
			sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
		}
		for len(session_output(ui)) > 0 {
			session_sent(ui, len(session_output(ui)))
		}
		if round > ASK && awake && len(ui.watches) > 0 && ui.watches[0].settled {
			answered = round - ASK
			break
		}
		free_all(context.temp_allocator)
	}
	// As on main, 160 rounds, a wake or two; held at twice what the peer takes, 250.
	testing.expectf(t, answered >= 0 && answered <= 200, "a window asked for was answered %d rounds later", answered)
}

// A peer awake only now and then for a while, then prompt again: once it is, the window is as it would have been had it
// never slept, within a lump or two, not held to what it took then for minutes (as what it said beyond what the rate
// foretold, reckoned from seconds before, or foretold at a rate since fallen, would hold it); and a way that becomes
// slower after makes it no larger. A window asked for 15 s after, or as the way is slower, is answered as on main.
// (Of Neon's review: on 324d90d, 1,140 ms and 3,751 ms, the window 1.7 MB and 4.5 MB; on main, 120 ms and 138 ms.)
@(test)
window_is_as_before_once_a_peer_is_prompt :: proc(t: ^testing.T) {
	after_sleeping(t, rows = 25000, slower_at = 0, ask = 19_000)
	after_sleeping(t, rows = 15000, slower_at = 7000, ask = 12_000)
}

@(private)
after_sleeping :: proc(t: ^testing.T, rows, slower_at, ask: int) {
	state := seeded(113)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< rows {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0] // fresh dials: l.a is its, l.b the big one's
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	ui := sim_client(&s, fresh)
	defer session_close(ui)
	// Rounds of 1 ms; 1,600 bytes a round each way (1.6 MB/s), 10 rounds each way; the fresh one awake only every 0.5
	// to 1.1 s, and now and then sooner, from 0.4 s to 4 s; and from slower_at, if any, 1,280 bytes a round.
	SLEEPS, WAKES :: 400, 4000
	held: [dynamic]byte
	defer delete(held)
	wake := SLEEPS
	answered := -1
	most: u64
	for ms in 0 ..< 45_000 {
		s.now += 1
		big.node.now = sim_now(&s, big)
		fresh.node.now = sim_now(&s, fresh)
		rate := 1280 if slower_at > 0 && ms >= slower_at else 1600
		if ms < SLEEPS || ms >= WAKES {
			if len(held) > 0 {
				testing.expect(t, session_input(l.a, held[:]))
				clear(&held)
			}
			sim_way_send(l.a, &up, ms, 10)
			sim_way_deliver(&down, l.a, ms, rate)
		} else {
			budget := rate
			for budget > 0 && len(down.line) > 0 && down.line[0].due <= ms {
				h := &down.line[0]
				n := min(budget, len(h.bytes))
				append(&held, ..h.bytes[:n])
				budget -= n
				down.queued -= n
				if n == len(h.bytes) {
					delete(h.bytes)
					ordered_remove(&down.line, 0)
				} else {
					rest := slice.clone(h.bytes[n:])
					delete(h.bytes)
					h.bytes = rest
				}
			}
			if ms >= wake || rand.int_max(200) == 0 {
				if len(held) > 0 {
					testing.expect(t, session_input(l.a, held[:]))
					clear(&held)
				}
				sim_way_send(l.a, &up, ms, 10)
				if ms >= wake {
					wake = ms + 500 + rand.int_max(610)
				}
			}
		}
		if ms == ask {
			sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
		}
		sim_way_send(l.b, &down, ms, 10)
		sim_way_deliver(&up, l.b, ms, rate)
		for len(session_output(ui)) > 0 {
			session_sent(ui, len(session_output(ui)))
		}
		if ms > WAKES + 2000 {
			most = max(most, l.b.window.size)
		}
		if ms > ask && len(ui.watches) > 0 && ui.watches[0].settled {
			answered = ms - ask
			break
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, answered >= 0 && answered <= 300, "a window asked for %d ms after the peer woke was answered in %d ms", ask - WAKES, answered)
	testing.expectf(t, most <= 256 << 10, "the window was %d KiB 2 s after the peer woke", most >> 10)
}

// A host seals what a session says 60 KiB a message, and its peer's host takes in, and its session says what it took,
// a message at a time: one message is all a window of 64 KiB lets come, and it is no lump, nor makes the window larger,
// against a peer that takes in each message as it comes, however slow the way. (Of Neon's review: on 324d90d, the window
// 120 KiB, a window asked for answered up to 74% later.)
@(test)
window_takes_no_message_for_a_lump :: proc(t: ^testing.T) {
	for rate in ([]int{200, 500, 800}) { // bytes a ms, a round being 1 ms
		state := seeded(113)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
		defer sim_destroy(&s)
		big, fresh := s.nodes[0], s.nodes[1]
		list := List{1 << 32 | 5, 5}
		sim_put_big(&s, big, 5, 0, 500)
		sim_link(&s, 1, 0)
		l := s.links[0] // fresh dials: l.a is its, l.b the big one's
		Message :: struct {
			bytes: []byte,
			got:   int,
			due:   int,
		}
		up, down: [dynamic]Message
		defer {
			for m in up {
				delete(m.bytes)
			}
			for m in down {
				delete(m.bytes)
			}
			delete(up)
			delete(down)
		}
		// Sealed 60 KiB a message, arriving 10 ms after it went, at the way's rate, taken in whole.
		send :: proc(from: ^Session, way: ^[dynamic]Message, ms: int) {
			for out := session_output(from); len(out) > 0; out = session_output(from) {
				n := min(len(out), 60 << 10)
				append(way, Message{bytes = slice.clone(out[:n]), due = ms + 10})
				session_sent(from, n)
			}
		}
		deliver :: proc(t: ^testing.T, way: ^[dynamic]Message, to: ^Session, ms, rate: int) {
			budget := rate
			for budget > 0 && len(way) > 0 && way[0].due <= ms {
				m := &way[0]
				n := min(budget, len(m.bytes) - m.got)
				m.got += n
				budget -= n
				if m.got == len(m.bytes) {
					testing.expect(t, session_input(to, m.bytes))
					delete(m.bytes)
					ordered_remove(way, 0)
				}
			}
		}
		most: u64
		for ms in 0 ..< 60_000 {
			s.now += 1
			big.node.now = sim_now(&s, big)
			fresh.node.now = sim_now(&s, fresh)
			if ms == 500 {
				// Something small first, so that the least round trip is the way's; then much.
				for i in 1 ..< 3000 {
					sim_put_big(&s, big, 5, u64(i), 2000)
				}
			}
			send(l.a, &up, ms)
			deliver(t, &down, l.a, ms, rate)
			send(l.b, &down, ms)
			deliver(t, &up, l.b, ms, rate)
			if ms > 2000 {
				most = max(most, l.b.window.size)
			}
			if ms > 500 && store_range(&fresh.node.store, list_lo(list), list_hi(list)).count == 3000 {
				break
			}
			free_all(context.temp_allocator)
		}
		testing.expectf(t, most <= 70 << 10, "at %d KB/s the window grew to %d KiB, a message taken for a lump", rate, most >> 10)
	}
}

// A way between two full replicas of so much a round of 10 ms, from `faster_at` so much more; the fresh one awake from
// `asleep` only every 0.5 to 1.1 s, taking in what came, and saying so, only then. How many rounds until it holds all.
@(private)
lumpy_way :: proc(t: ^testing.T, seed: u64, rows, rate, asleep: int, faster_at := 0, faster := 0) -> (whole: int) {
	state := seeded(seed)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< rows {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0] // fresh dials: l.a is its, l.b the big one's
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	held: [dynamic]byte
	defer delete(held)
	wake := asleep
	for round in 0 ..< 60_000 {
		s.now += 10
		big.node.now = sim_now(&s, big)
		fresh.node.now = sim_now(&s, fresh)
		r := faster if faster_at > 0 && round >= faster_at else rate
		budget := r
		for budget > 0 && len(down.line) > 0 && down.line[0].due <= round {
			h := &down.line[0]
			n := min(budget, len(h.bytes))
			append(&held, ..h.bytes[:n])
			budget -= n
			down.queued -= n
			if n == len(h.bytes) {
				delete(h.bytes)
				ordered_remove(&down.line, 0)
			} else {
				rest := slice.clone(h.bytes[n:])
				delete(h.bytes)
				h.bytes = rest
			}
		}
		if round < asleep || round >= wake {
			if len(held) > 0 {
				testing.expect(t, session_input(l.a, held[:]))
				clear(&held)
			}
			sim_way_send(l.a, &up, round, 1)
			if round >= asleep {
				wake = round + 50 + rand.int_max(61)
			}
		}
		sim_way_send(l.b, &down, round, 1)
		sim_way_deliver(&up, l.b, round, 1 << 30)
		if store_range(&fresh.node.store, list_lo(list), list_hi(list)).count == rows {
			return round
		}
		free_all(context.temp_allocator)
	}
	return -1
}

// One that sleeps once its window is as small as it is (WINDOW_MIN), as on a way of 200 KB/s: what it says at a wake is
// more than a message only as the window lets more than a message come, which it does, what is said in a lump being held
// to the window as it could be, not as it is. 6 MB in some 4,250 rounds; held to the window as it is, as on main, 7,090.
@(test)
window_grows_from_its_least_for_a_peer_asleep :: proc(t: ^testing.T) {
	whole := lumpy_way(t, 113, rows = 3000, rate = 2 << 10, asleep = 400)
	testing.expectf(t, whole >= 0 && whole <= 4600, "brought level in %d rounds", whole)
}

// One prompt, then awake only now and then: what it brought as it was prompt says nothing of what doubling the window
// brings once it sleeps, and the way is taken to be full only as a lump after doubling is no more than the lump before.
// Judged by a rate kept from before it slept, it was taken for full in 14 seeds of 16, 15 to 35% later (f0d0d8a: 1,058
// to 1,515 rounds); here 939 to 1,175; on main, some 12,000.
@(test)
window_is_not_taken_to_be_full_for_what_was_before :: proc(t: ^testing.T) {
	for seed in u64(1) ..= 8 {
		whole := lumpy_way(t, seed, rows = 5000, rate = 16 << 10, asleep = 40)
		testing.expectf(t, whole >= 0 && whole <= 1300, "seed %d: brought level in %d rounds", seed, whole)
	}
}

// And taken to be full, and then the way faster, the window may double again, once a lump is again all the window lets
// come: else it grows an eighth a wake for good. 60 MB, the way four times faster from round 1,500: 4,035 rounds; on
// f0d0d8a, which never doubled again, and on main, not in 60,000.
@(test)
window_doubles_again_for_a_way_become_faster :: proc(t: ^testing.T) {
	whole := lumpy_way(t, 113, rows = 30000, rate = 8 << 10, asleep = 40, faster_at = 1500, faster = 32 << 10)
	testing.expectf(t, whole >= 0 && whole <= 4500, "brought level in %d rounds", whole)
}

// A rate that falls late in a lump says nothing of what was foretold before it did: else, foretold at the rate now for
// all the lump, so much less is foretold of what has long been said that it is taken for a lump.
@(test)
window_foretells_nothing_anew_as_the_rate_falls :: proc(t: ^testing.T) {
	state := seeded(116)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at := s.links[0].b
	w := &at.window
	took :: proc(at: ^Session, n: u64) {
		f: [dynamic]byte
		defer delete(f)
		write_varint(&f, n)
		r := Reader{buf = f[:]}
		on_took(at, &r)
	}
	// 1.6 KB a ms, said as it comes, a Took every 10 ms, for 1.9 s: what is foretold keeps up with what is said.
	now: u64 = 10_000_000
	at.node.now = now
	w.rate, w.rate_at, w.rtt, w.size = 1600, now, 20, 160 << 10
	for _ in 0 ..< 190 {
		now += 10
		at.node.now = now
		took(at, 16_000)
		w.rate_at = now // and the rate is the same
	}
	before := w.size
	// Then the way is a fifth slower.
	w.rate = 1280
	now += 10
	at.node.now = now
	took(at, 12_800)
	testing.expectf(t, w.size <= max(before, 160 << 10), "the window grew from %d to %d KiB as the rate fell", before >> 10, w.size >> 10)
	testing.expectf(t, w.extra < 128 << 10, "%d KiB taken for a lump as the rate fell", w.extra >> 10)
}

// A way of `net` bytes a round of 10 ms down, and the fresh replica, from round `busy_from` on, busy taking in what came:
// so many bytes a round of it, a lump at a time, all that has come as it begins one, and saying what it took as it is
// done; before, awake only every 0.8 s. The window, round by round.
@(private)
busy_way :: proc(t: ^testing.T, net, cpu, busy_from, rounds: int) -> (sizes: [dynamic]u64) {
	state := seeded(7)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big := s.nodes[0]
	for i in 0 ..< 100_000 {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0] // fresh dials: l.a is its, l.b the big one's
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	come, lump: [dynamic]byte
	defer delete(come)
	defer delete(lump)
	done := 0
	for round in 0 ..< rounds {
		s.now += 10
		for x in s.nodes {
			x.node.now = sim_now(&s, x)
		}
		way := net if round >= busy_from else 16 << 10
		for way > 0 && len(down.line) > 0 && down.line[0].due <= round {
			h := &down.line[0]
			n := min(way, len(h.bytes))
			append(&come, ..h.bytes[:n])
			way -= n
			down.queued -= n
			if n == len(h.bytes) {
				delete(h.bytes)
				ordered_remove(&down.line, 0)
			} else {
				rest := slice.clone(h.bytes[n:])
				delete(h.bytes)
				h.bytes = rest
			}
		}
		if round >= busy_from && round >= done {
			if len(lump) > 0 {
				testing.expect(t, session_input(l.a, lump[:]))
				clear(&lump)
			}
			if len(come) > 0 {
				append(&lump, ..come[:])
				clear(&come)
				done = round + (len(lump) + cpu - 1) / cpu
			}
		} else if round < busy_from && round % 80 == 0 && len(come) > 0 {
			testing.expect(t, session_input(l.a, come[:]))
			clear(&come)
		}
		sim_way_send(l.a, &up, round, 1)
		sim_way_send(l.b, &down, round, 1)
		sim_way_deliver(&up, l.b, round, 1 << 30)
		append(&sizes, l.b.window.size)
		free_all(context.temp_allocator)
	}
	return
}

// Of Neon's review: a peer busy taking in, a lump at a time, all that has come as it begins one, and as long over it as
// it is large, says more in a lump the more the window lets come, and takes in no more for it; its window is the way's
// own, as on main, once what is delivered is seen not to rise with the window. On f0d0d8a, the window grew an eighth a
// lump, past 2 MB at 100 KB/s; on main, and here, 166 KiB at 100 KB/s, 131 at 200, 240 at 1 MB/s.
@(test)
window_holds_no_lump_of_a_peer_busy_taking_in :: proc(t: ^testing.T) {
	Case :: struct {
		net, cpu: int,
		most:     u64,
	}
	for c in ([]Case{{500_000, 1_000, 180 << 10}, {50_000, 2_000, 150 << 10}, {500_000, 10_000, 260 << 10}}) {
		sizes := busy_way(t, c.net, c.cpu, busy_from = 0, rounds = 3000)
		defer delete(sizes)
		testing.expectf(t, sizes[2999] <= c.most, "at %d KB/s taken in, behind %d KB/s, the window is %d KiB", c.cpu / 10, c.net / 10, sizes[2999] >> 10)
	}
}

// And once it is busy taking in, after it was awake only every 0.8 s: what was held for its lumps then is not, now, nor
// does the window double for what it says. 20 s on, the window is as main's, 1,662 KiB; holding the lump as it is said,
// 3,770.
@(test)
window_holds_nothing_once_a_peer_is_busy_taking_in :: proc(t: ^testing.T) {
	sizes := busy_way(t, 500_000, 10_000, busy_from = 800, rounds = 3000)
	defer delete(sizes)
	most: u64
	for size in sizes[2000:] {
		most = max(most, size)
	}
	testing.expectf(t, most <= 1750 << 10, "the window was up to %d KiB, 20 s after the peer was busy", most >> 10)
}

// A sleeper's wake as a browser says it: the host seals what is sent 60 KiB a message (MAX_PLAIN), and a web node takes
// in, and says what it took, a message at a time, each in a turn of its own (web/src/node.ts). A way of `rate` bytes a
// round of 10 ms; the fresh one awake from `asleep` only every 0.5 to 1.1 s. Rounds until it holds all.
@(private)
browser_way :: proc(t: ^testing.T, rows, rate, asleep: int) -> int {
	state := seeded(113)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< rows {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0] // fresh dials: l.a is its, l.b the big one's
	up: Sim_Way
	defer sim_way_destroy(&up)
	Message :: struct {
		bytes: []byte,
		got:   int,
		due:   int,
	}
	wire: [dynamic]Message
	come: [dynamic][]byte
	defer {
		for m in wire {
			delete(m.bytes)
		}
		delete(wire)
		for b in come {
			delete(b)
		}
		delete(come)
	}
	seal :: proc(b: ^Session, wire: ^[dynamic]Message, round: int) {
		for out := session_output(b); len(out) > 0; out = session_output(b) {
			n := min(len(out), 60 << 10)
			append(wire, Message{bytes = slice.clone(out[:n]), due = round + 1})
			session_sent(b, n)
		}
	}
	wake := asleep
	for round in 0 ..< 30_000 {
		s.now += 10
		big.node.now = sim_now(&s, big)
		fresh.node.now = sim_now(&s, fresh)
		budget := rate
		for budget > 0 && len(wire) > 0 && wire[0].due <= round {
			m := &wire[0]
			n := min(budget, len(m.bytes) - m.got)
			m.got += n
			budget -= n
			if m.got == len(m.bytes) {
				append(&come, m.bytes)
				ordered_remove(&wire, 0)
			}
		}
		if round < asleep || round >= wake {
			for len(come) > 0 {
				b := come[0]
				ordered_remove(&come, 0)
				testing.expect(t, session_input(l.a, b))
				delete(b)
				sim_way_send(l.a, &up, round, 1)
			}
			if round >= asleep {
				wake = round + 50 + rand.int_max(61)
			}
		}
		seal(l.b, &wire, round)
		for len(up.line) > 0 && up.line[0].due <= round {
			h := up.line[0]
			ordered_remove(&up.line, 0)
			up.queued -= len(h.bytes)
			testing.expect(t, session_input(l.b, h.bytes))
			delete(h.bytes)
			seal(l.b, &wire, round)
		}
		if store_range(&fresh.node.store, list_lo(list), list_hi(list)).count == rows {
			return round
		}
		free_all(context.temp_allocator)
	}
	return -1
}

// Of Neon's audit of d34ecfd (P61R3-1): a browser says what it took a message at a time, and a wake is so many Tooks, not
// one. What it says in a lump is judged as a lump, whatever it is said in. 10 MB at 1.6 MB/s: 852 rounds, as said in one
// Took; on d34ecfd, which took the rest of a wake for what the peer had and did not take, 1,838; on main, 11,236.
@(test)
window_grows_for_a_browser_that_says_each_message :: proc(t: ^testing.T) {
	whole := browser_way(t, rows = 5000, rate = 16 << 10, asleep = 40)
	testing.expectf(t, whole >= 0 && whole <= 1100, "brought level in %d rounds", whole)
}

// A peer prompt for 0.3 s, then awake only every 0.8 s on a way of `net_sleep` bytes a round of 10 ms, sent `chunk` at a
// time; from round 900 busy taking in, `cpu` bytes a round, a lump at a time, behind a way of 5 MB a round. A window
// asked for at round 2,400: rounds until it is answered.
@(private)
asleep_then_busy :: proc(t: ^testing.T, net_sleep, cpu, chunk: int) -> (answered: int) {
	state := seeded(7)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	big, fresh := s.nodes[0], s.nodes[1]
	list := List{1 << 32 | 5, 5}
	for i in 0 ..< 50_000 {
		sim_put_big(&s, big, 5, u64(i), 2000)
	}
	sim_link(&s, 1, 0)
	l := s.links[0]
	ui := sim_client(&s, fresh)
	defer session_close(ui)
	up, down: Sim_Way
	defer sim_way_destroy(&up)
	defer sim_way_destroy(&down)
	come, lump: [dynamic]byte
	defer delete(come)
	defer delete(lump)
	done := 0
	PROMPT, BUSY, ASK :: 30, 900, 2400
	answered = -1
	for round in 0 ..< 4000 {
		s.now += 10
		for x in s.nodes {
			x.node.now = sim_now(&s, x)
		}
		way := 16 << 10 if round < PROMPT else net_sleep if round < BUSY else 500_000
		for way > 0 && len(down.line) > 0 && down.line[0].due <= round {
			h := &down.line[0]
			n := min(way, len(h.bytes))
			append(&come, ..h.bytes[:n])
			way -= n
			down.queued -= n
			if n == len(h.bytes) {
				delete(h.bytes)
				ordered_remove(&down.line, 0)
			} else {
				rest := slice.clone(h.bytes[n:])
				delete(h.bytes)
				h.bytes = rest
			}
		}
		if round < PROMPT || (round < BUSY && round % 80 == 0) {
			if len(come) > 0 {
				testing.expect(t, session_input(l.a, come[:]))
				clear(&come)
			}
		} else if round >= BUSY && round >= done {
			if len(lump) > 0 {
				testing.expect(t, session_input(l.a, lump[:]))
				clear(&lump)
			}
			if len(come) > 0 {
				append(&lump, ..come[:])
				clear(&come)
				done = round + (len(lump) + cpu - 1) / cpu
			}
		}
		if round == ASK {
			sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
		}
		for len(session_output(ui)) > 0 {
			session_sent(ui, len(session_output(ui)))
		}
		sim_way_send(l.a, &up, round, 1)
		for out := session_output(l.b); len(out) > 0; out = session_output(l.b) {
			n := min(len(out), chunk)
			append(&down.line, Sim_Held{due = round + 1, bytes = slice.clone(out[:n])})
			down.queued += n
			session_sent(l.b, n)
		}
		sim_way_deliver(&up, l.b, round, 1 << 30)
		if round > ASK && len(ui.watches) > 0 && ui.watches[0].settled {
			return round - ASK
		}
		free_all(context.temp_allocator)
	}
	return
}

// Of Neon's audit of d34ecfd (P61R3-2): a peer that slept, and then is busy taking in, says more in a lump the more the
// window lets come, and takes in no more: what is delivered falls, and the window holds as much less, and then, holding
// for no lump, is seen to need none. On d34ecfd, which saw no further back than its 64 samples timed, the window held
// megabytes, and a window asked for waited 353 to 818 rounds, or was not answered; here, as on main, 19 to 37.
@(test)
window_lets_go_of_a_lump_once_a_peer_is_busy :: proc(t: ^testing.T) {
	Case :: struct {
		net_sleep, cpu, chunk, most: int,
	}
	for c in ([]Case{{40 << 10, 5_000, 16 << 10, 60}, {60 << 10, 10_000, 16 << 10, 50}, {120 << 10, 10_000, 60 << 10, 50}, {120 << 10, 5_000, 60 << 10, 60}}) {
		answered := asleep_then_busy(t, c.net_sleep, c.cpu, c.chunk)
		testing.expectf(t, answered >= 0 && answered <= c.most, "slept at %d KB/s, then busy at %d KB/s: answered in %d rounds", c.net_sleep / 10, c.cpu / 10, answered)
	}
}

// Of Neon's audit of d34ecfd (P61R3-3): a peer busy taking in all the window lets come at once, with nothing on its way
// meanwhile, looks like one asleep, but more of the window brings no more delivered: the window grows no more, and goes
// back, and is seen to need nothing held for a lump. A window asked for at 15 s, in ms: here as on main, 339 at 500 KB/s
// taken in and 1,002 at 200; on d34ecfd, 6,230, and not at all in 15 s.
@(test)
window_doubles_not_for_a_peer_that_takes_in_all_at_once :: proc(t: ^testing.T) {
	for c in ([][2]int{{500, 420}, {200, 1250}, {1000, 170}}) {
		cpu := c[0] // bytes a ms
		state := seeded(7)
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
		defer sim_destroy(&s)
		big, fresh := s.nodes[0], s.nodes[1]
		list := List{1 << 32 | 5, 5}
		for i in 0 ..< 40_000 {
			sim_put_big(&s, big, 5, u64(i), 2000)
		}
		sim_link(&s, 1, 0)
		l := s.links[0]
		ui := sim_client(&s, fresh)
		defer session_close(ui)
		up, down: Sim_Way
		defer sim_way_destroy(&up)
		defer sim_way_destroy(&down)
		come, lump: [dynamic]byte
		defer delete(come)
		defer delete(lump)
		done := 0
		ASK :: 15_000
		answered := -1
		for ms in 0 ..< 30_000 {
			s.now += 1
			for x in s.nodes {
				x.node.now = sim_now(&s, x)
			}
			budget := 50_000
			for budget > 0 && len(down.line) > 0 && down.line[0].due <= ms {
				h := &down.line[0]
				n := min(budget, len(h.bytes))
				append(&come, ..h.bytes[:n])
				budget -= n
				down.queued -= n
				if n == len(h.bytes) {
					delete(h.bytes)
					ordered_remove(&down.line, 0)
				} else {
					rest := slice.clone(h.bytes[n:])
					delete(h.bytes)
					h.bytes = rest
				}
			}
			if ms < 100 {
				if len(come) > 0 {
					testing.expect(t, session_input(l.a, come[:]))
					clear(&come)
				}
			} else if ms >= 150 && ms >= done {
				if len(lump) > 0 {
					testing.expect(t, session_input(l.a, lump[:]))
					clear(&lump)
				}
				if len(come) > 0 {
					append(&lump, ..come[:])
					clear(&come)
					done = ms + (len(lump) + cpu - 1) / cpu
				}
			}
			if ms == ASK {
				sim_watch(ui, 1, list_lo(list), list_hi(list), 50, {data = true, live = true, back = true})
			}
			for len(session_output(ui)) > 0 {
				session_sent(ui, len(session_output(ui)))
			}
			sim_way_send(l.a, &up, ms, 10)
			sim_way_send(l.b, &down, ms, 10)
			sim_way_deliver(&up, l.b, ms, 1 << 30)
			if ms > ASK && len(ui.watches) > 0 && ui.watches[0].settled {
				answered = ms - ASK
				break
			}
			free_all(context.temp_allocator)
		}
		testing.expectf(t, answered >= 0 && answered <= c[1], "at %d KB/s taken in, answered in %d ms", cpu, answered)
	}
}

// A clock set back says nothing of how long ago what was said in a lump was: it is not let go of for it.
@(test)
window_keeps_a_lump_as_the_clock_goes_back :: proc(t: ^testing.T) {
	state := seeded(115)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 256)
	defer sim_destroy(&s)
	sim_link(&s, 1, 0)
	sim_settle(&s)
	at := s.links[0].b
	at.node.now = 1_000_000
	w := &at.window
	w.rate, w.rate_at, w.rtt = 100, 1_000_000, 20
	w.extra, w.extra_at = 512 << 10, 1_000_000
	at.node.now = 1_000_000 - 150 // the clock set back 150 ms
	took: [dynamic]byte
	defer delete(took)
	write_varint(&took, 1000)
	r := Reader{buf = took[:]}
	on_took(at, &r)
	testing.expectf(t, w.extra >= 512 << 10, "what was held for a lump was let go of as the clock went back: %d KiB", w.extra >> 10)
}

// Both ends count the same bytes: a sender, once all is said, is said to have had all it made taken; and one whose
// peer says nothing of what it took holds nothing back, and is sent no Took.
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
	// One that says nothing of what it took.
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

// A relay does not sleep owing a peer word of what it took, which it holds what it sends to a window by; and woken, it
// goes on saying what it takes to a peer that says what it took. It may sleep with what it sent yet to be said to have
// come: woken, that much is yet to be said, and what the peer says of it is taken for it, not for what is sent after.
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
	at := l.b // the relay's end
	saved := make([dynamic]byte, context.temp_allocator)
	testing.expect(t, session_save(at, &saved))
	// Something comes, which asks for nothing back, and is taken in, but not yet said to have been.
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
	exchange(t, at, l.a) // it says so
	clear(&saved)
	testing.expect(t, session_save(at, &saved))
	// Cells come, are kept, and are acknowledged: and it may sleep before the peer says that has come.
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
		testing.expect_value(t, revived.window.held, 0) // nothing timed: a round trip across a sleep is not the way's
		// The peer says it took it: and then nothing is on its way.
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

// What is not a frame, before anything is agreed, fails the session, and does nothing more: it is not walked as frames
// to see what of it is of Took frames, by lengths that would lead backwards, or nowhere.
@(test)
nonsense_is_not_walked :: proc(t: ^testing.T) {
	state := seeded(114)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 1, ring = 256)
	defer sim_destroy(&s)
	for bytes in ([][]byte{
		{0x80, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01, 0x00}, // a length of 2^64 - 256
		{0xf6, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01, 0x00}, // of 2^64 - 10
		{0xfb, 0xff, 0xff, 0xff, 0x0f, 0x00}, // of 2^32 - 5
		{0x00, 0x12, 0x01, 0x00},
	}) {
		x := session_open(&s.nodes[1].node, .Peer, false)
		_ = session_input(x, bytes)
		testing.expect(t, x.closing)
		session_close(x)
	}
}

// One whose peer says nothing of what it took sleeps as ever: it owes no word of what it took, which it does not say.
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

// A watch compared afresh is compared where a Fill for another watch is still to come: that says nothing of this one,
// nor is what says this one is level queued after it.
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

// A Fill this end queued as a watcher, of its own watch, says nothing of the peer's watch of the same number, though it
// is 0; nor does one queued for a watch since let go of, of a watch by the same name after.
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
	at := s.links[0].b // the first's end; the second dialled
	list := List{1 << 32 | 5, 5}
	find :: proc(s: ^Session, id: u64) -> ^Watch {
		for &w in s.watches {
			if w.id == id {
				return &w
			}
		}
		return nil
	}
	// The peer's watch 0, and a Fill of this end's own, as a watcher, also numbered 0.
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
	// The peer's watch 5, let go of with its Fill still to come, and asked for again.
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

// A client's session that falls behind the ring as its replica takes in, from a peer, more than the ring holds, of
// what lies in none of its windows, missed nothing it would have been told: it goes on, rather than have what it shows
// said over whole, as a text it shows would be, every time. Had anything fallen off that lay in a window, it is.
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
	for i in 0 ..< 100 {
		put(&s, x, other, u64(i), 10)
	}
	testing.expect(t, ui.cursor < x.node.store.events.first, "the client fell behind")
	testing.expect(t, drained(ui) < 20_000, "what it shows was said over, though nothing in it changed")
	for i in 0 ..< 100 {
		put(&s, x, other if i != 50 else shown, u64(100 + i), 10)
	}
	testing.expect(t, ui.cursor < x.node.store.events.first, "the client fell behind")
	testing.expect(t, drained(ui) > 20_000, "what it shows was not said over, though something in it changed")
}

// A replica with an outbox, partial or becoming so, dialled by a full peer, that writes again what it sent while the
// peer's acknowledgment of it is on its way, sends it: as it would to a full peer it dialled, at once, whatever window of
// the peer's it lies in or none; and, should the ring let go of it first, again, for it is not known to have been sent.
// Neither is taken out of the outbox when what came before is acknowledged. (Review 4 of the window, 1; review 5, 1.)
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
			sim_restart(&s, dev, full = false) // becoming partial
		}
		overflow := way < 2
		sim_link(&s, 0, 1) // the desk dials
		l := s.links[0]
		has :: proc(x: ^Sim_Node, row: Id) -> bool {
			return row_print(&x.node.store, row) != {}
		}
		// Until the desk has the row; and what it says of it, its acknowledgment, waits.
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
			for i in 0 ..< 30 {
				sim_put(&s, dev, u64(10 + i))
			}
		}
		testing.expect(t, (l.b.cursor < dev.node.store.events.first) == overflow, "the ring kept it all, or did not")
		_ = session_output(l.b)
		sim_settle(&s)
		testing.expectf(t, row_print(&desk.node.store, row) == row_print(&dev.node.store, row), "what was written again never came, %s, %s", "becoming partial" if way % 2 == 0 else "partial", "the ring overflowing" if overflow else "the ring keeping it")
	}
}

// A client that says it is a full replica is not taken for one: only a peer may be. Else a partial replica would send it
// its outbox, and take out of it whatever the client acknowledged, never to reach a full replica. (Review 6 of the
// window: peer_full, given weight on any session of a replica with an outbox.)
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
	append(&hello, VERSION, 1) // a full replica, it says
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
	// Nor told of what it watches nothing of, as a full replica is.
	for len(session_output(ui)) > 0 {
		session_sent(ui, len(session_output(ui)))
	}
	sim_put(&s, dev, 2)
	testing.expect_value(t, len(session_output(ui)), 0)
}

// Woken with what was sent before a sleep yet to be said to have come, a relay times nothing until it has: what the peer
// says of that, said after what is sent next, would be taken for what was delivered in a round trip of it. Nor does it
// sleep with more on its way than it would take back. (Review 9 of the window, 1, 3.)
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
	at := l.b // the relay's end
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
	// Something small goes once it wakes, before word of what went before.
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
	// What is sent once that has come is timed.
	session_post(revived, u8(Message.Presence), {})
	session_sent(revived, len(session_output(revived)))
	testing.expect_value(t, revived.window.held, 1)
	free_all(context.temp_allocator)
}

// What the peer counts, as the host takes it, is less than before while less has been taken of what was made than a Took
// frame made with it, that being counted out whole as it is made: the most it was is kept, so that what is timed next
// is not taken to begin before it.
// (Review 9 of the window, 2.)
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
	session_post(at, u8(Message.Presence), {}) // something counted, and then what it took, which is not
	before := at.took_out
	out = session_output(at)
	took := int(at.took_out - before)
	testing.expect(t, took > 1 && len(out) > took, "no Took after something else")
	most := at.window.counted
	session_sent(at, 1) // less than the Took frame, which is counted out whole already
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

// Forgets what is in the outbox, as a store kept before full replicas kept one would never have had it.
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

// Stops a device cleanly, its store checkpointed, and starts it again, as a full replica or a partial one; and, if
// `older`, as though its store had been kept by a node that knew nothing of the tail of its header.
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
	_ = node_write(&x.node, {{node_id(&x.node, 1), PLACE, .Place, node_stamp(&x.node), body[:]}})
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
