package zsp

import "base:runtime"
import "core:crypto"
import "core:slice"
import "core:unicode/utf8"

// A node is a store, perhaps a keyring, and the sessions that feed on them. A node without a
// keyring is a relay: it merges, pages and forwards exactly like any other node, and can read nothing.
//
// The host owns all I/O. It feeds bytes to `session_input`, takes bytes from `session_output`
// whenever the pipe can accept some, and calls `node_sync` when a deadline it chose passes.

Node :: struct {
	using store: Store,
	keys:        ^Keyring,
	roster:      Roster,
	space:       Key32,
	full:        bool, // replicate everything, rather than what local clients watch
	becoming:    bool, // asked to be partial, and full until the outbox is whole
	local:       bool, // its space is its device's own (host/local.odin): no session but a local client's is taken
	rewant:      [dynamic]Id, // rows replay let go of cells of, to be wanted of the first full replica reached: see node_revealed
	now:         u64, // milliseconds; the host advances this
	sessions:    [dynamic]^Session,
	peers:       map[Key32]Peer_Tag, // the tag of the sessions to each relay this node dialled, while it has any: see Session.from
	next_tag:    u32,
	interests:   [dynamic]Interest,
	next_id:     u32,
	next_watch:  u64,
	calls:       [dynamic]Call,
	serving:     [dynamic]Serving,
	next_call:   u64,
	recent:      [64]u64, // salts of live frames lately passed on
	recent_at:   int,
	live_seq:    u16, // sub-millisecond counter for outgoing live frame stamps
	typing:      [dynamic]Typing, // pieces this node's clients are typing, as far as they have gone
	host:        Host,
	current:     ^Step, // the step under way, where storage may answer "not yet"
	sweep:       Sweep, // what a roster has made unlawful, yet to be gone over
	keep:        Keep, // of a partial replica: what it keeps of what it no longer watches, and for how long
	retain:      Retain,
	staged:      ^Staged, // a roster taken and not yet kept, if any: see node_take
	next_save:   u64,
	holding:     bool, // some call's end has what was said to it kept, until the roster taken is: see call_held
	wake:        [dynamic]u32, // sessions let in within another's step, whose input is taken once it is over: node_wake
	judge:       [dynamic]Judge, // the session of the step under way, to be judged by a roster taken within it
	stepping:    ^Session, // whose step is under way, if any
}

// A roster taken, and its keys, until the host has kept them: the node goes on by the one it kept last until then, and
// switches to this once they are (node_saved). Nothing it does in the meantime counts on this one, but that it was
// passed on, as it was had, to peers that were behind: see session_held.
Staged :: struct {
	roster: Roster,
	keys:   Keyring, // what it gives this device, unwrapped onto the newest it had: of a relay, nothing
	member: bool, // whether it allows this device anything
	token:  u64, // of its saves
}

// What a host says of what it was asked to keep.
Save :: enum u8 {
	Kept, // durable already
	Asked, // to be, as the host will say by node_saved
	Failed,
}

// Everything this package leaves to whoever embeds it. Any field may be nil.
Host :: struct {
	data:         rawptr,
	random:       proc(data: rawptr, into: []byte), // defaults to the operating system
	// Decides whether a connection may be served at all: accounts, tokens, quotas, billing. The peer
	// has already proven it holds `s.peer`; the credential is whatever it chose to present. Answer with
	// session_accept or session_refuse, now or whenever the answer is known; until then the session's
	// input waits. When nil, peers are judged by the roster alone and open sessions are refused.
	authenticate: proc(data: rawptr, s: ^Session, credential: []byte),
	// Keeps a roster the node took, then the keys it gives this device (what keyring_load is to be given at the next
	// start; nil for a relay), each durable before the next is begun, and nothing after one that failed. The roster
	// first: the keys are what roster_unwrap makes of it and of the keys kept before, as the next start makes them again
	// should their save be lost. Neither is the node's until both are kept, and nothing it does before counts on them.
	// Says which: if .Asked, the host calls node_saved with the token once it knows.
	save:         proc(data: rawptr, token: u64, roster, keys: []byte) -> Save,
	adopted:      proc(data: rawptr), // the node now goes by the roster it kept last: its relays, members and all
	signal:       proc(data: rawptr, from: Key32, blob: []byte), // from another member, via a relay
	presence:     proc(data: rawptr, online: []Key32),
	questions:    Questions,
	// A call to this device, from another or from a local client, which the host may answer itself: take it, answering
	// nil, or say why not; .Unserved passes it on to a local client that serves the method, if any. What the host says
	// in it goes by node_flow, and may be said at once. The node has checked rights to call already.
	method:       proc(data: rawptr, call: u64, from: Caller_Info, scope: Scope, method: string, first: []byte) -> Maybe(Call_Fault),
	// What is said in calls whose end is the host: as a method's server, or as a caller by node_call_method.
	flow:         proc(data: rawptr, call: u64, kind: Flow, payload: []byte),
	// A session for calls to a device there is no session with, if the host can make one: a link through a relay.
	// It need not be open yet; what is said on it waits until it is.
	reach:        proc(data: rawptr, device: Key32) -> ^Session,
	// A packet of a link, through the relay this node dialled by the session `relay`, from a device present there.
	link:         proc(data: rawptr, relay: u32, from: Key32, packet: []byte),
	// How many bytes the host's pipe holds for a session, not yet sent: on a relay, so as to drop rather than queue.
	backlog:      proc(data: rawptr, s: ^Session) -> int,
	// Puts what a session has to say into the host's pipe now, as far as the pipe takes it at once: so that a backlog
	// is judged by what could not go, not by what came all in one turn. It ends nothing, whatever it finds.
	flush:        proc(data: rawptr, s: ^Session),
}

// Whoever answers questions about what is here, if anyone does: see package find. Open sessions ask them.
Questions :: struct {
	data:  rawptr,
	asked: proc(data: rawptr, s: ^Session, type: u8, payload: []byte) -> bool, // false if it makes no sense
	shows: proc(data: rawptr, s: ^Session, row: Id) -> bool, // whether an answer is showing a row
	again: proc(data: rawptr, s: ^Session), // a session fell behind, or its rights have changed
	ended: proc(data: rawptr, s: ^Session),
	// A call from another node, and what is said in those this node is an end of. Nothing may be said in return until later.
	called: proc(data: rawptr, call: u64, device: Key32, scope: Scope, body: []byte),
	flow:   proc(data: rawptr, call: u64, kind: Flow, payload: []byte),
	// What a session wants shown may have come to be confirmed by a full replica, or be no longer: see session_wanted.
	wanted: proc(data: rawptr, s: ^Session),
}

// The least message type that is a question.
QUESTION :: 32

// Interest ids never meet the ids of root watches.
@(private)
INTEREST :: u64(1) << 62

// A range some session watches that this node asks others about in turn.
Interest :: struct {
	id:          u64,
	session:     u32,
	watch:       Watch,
	asked_lo:    Key, // range asked for under `id`
	asked_hi:    Key,
	base_lo:     Key, // initial local bound of the client's watch under `id`
	base_hi:     Key,
	limit:       u64,
	asked_limit: u64, // limit asked for under `id` (preserved once `limit` is cleared)
	back:        bool,
	waiting:     int, // upstreams yet to settle
	reports:     [dynamic]Report, // what full replicas last said of it
}

@(private)
Report :: struct {
	session:       u32,
	relay:         bool,
	lo, hi:        Key,
	before, after: int,
}

node_init :: proc(n: ^Node, disk: Disk, space: Key32, keys: ^Keyring, full: bool, ring := 256, roster: []byte = nil) -> bool {
	// Storage that may answer "not yet" is a relay's: what a node does on behalf of its clients, and what a partial
	// replica does to stay so, is not undone a step at a time.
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
	n.store.events.dropped, n.store.events.dropped_data = node_dropped, n
	if keys != nil && full && n.whole {
		// A full replica says it holds what others give it, and they forget it: its outbox names none of that, and is
		// said not to be whole before anything is said at all.
		n.whole = false
		store_checkpoint(&n.store) or_return
	}
	if keys != nil && n.generation == 0 {
		// Written down at once, as a full replica's or a partial one's: so that a store is never taken for one whose
		// every record its own clients wrote, but because it says so.
		store_checkpoint(&n.store) or_return
	}
	if n.own && !n.whole {
		// What it was given or wrote as a full replica, or before there were outboxes, may be held by nobody else, and
		// is not named in the outbox: it goes on as a full replica until it is level with one, and so has offered all
		// it holds; it keeps its outbox from then on, and is a partial one from its next start. See node_level.
		n.full, n.becoming = true, true
	}
	return true
}

// Whether this replica keeps on record what its clients write until a full replica holds it: a partial one, and one
// becoming partial, from the first. No peer forgets what it gives either, for neither says it is full.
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
	delete(n.peers)
	delete(n.interests)
	for &x in n.typing {
		delete(x.ops)
	}
	delete(n.typing)
	delete(n.rewant)
	staged_free(n.staged)
	n.staged = nil
	delete(n.wake)
	delete(n.judge)
	roster_destroy(&n.roster)
	store_close(&n.store)
	n^ = {}
}

// Adopts a roster if it is genuine and newer than any this node has, kept or taken. Sessions it no longer allows end; if
// this device is the one it no longer allows, its keys go and its clients are told. (What it already holds is the host's
// to keep or wipe.) Taken, it is the node's once it is kept: see node_take.
node_adopt :: proc(n: ^Node, bytes: []byte) -> bool {
	if serial := roster_claims(bytes, n.space) or_return; serial <= node_serial(n) {
		return false
	}
	r := roster_parse(bytes, n.space, node_newest(n)) or_return
	return node_take(n, r)
}

// Adopts what was persisted, at the start. Should the last roster not have been looked over in full, the one
// before says what it changed: if it is before it. One that is the same, as hosts once kept it at every start, says
// nothing, and taken first would leave the roster itself not newer, and so not taken.
node_resume :: proc(n: ^Node, before, roster: []byte) -> bool {
	serial := roster_claims(roster, n.space) or_return
	if was, ok := roster_claims(before, n.space); ok && was < serial && n.serial < serial {
		node_adopt(n, before)
	}
	return node_adopt(n, roster)
}

// The serial of the newest roster this node has: taken, if one is yet to be kept, else kept.
@(require_results)
node_serial :: proc(n: ^Node) -> u64 {
	return n.staged.roster.serial if n.staged != nil else n.roster.serial
}

@(private)
node_newest :: proc(n: ^Node) -> ^Roster {
	return &n.staged.roster if n.staged != nil else &n.roster
}

// Whether these are the bytes of the roster taken and not yet kept. By its bytes, not its serial: anyone can claim a
// serial, and what is not this one is not counted as its peer holding it.
@(private)
node_staged_is :: proc(n: ^Node, bytes: []byte) -> bool {
	return n.staged != nil && string(bytes) == string(n.staged.roster.bytes)
}

// Takes a roster that is genuine and newer: from a peer, as `passed`, or made here. It is staged: checked, its keys
// unwrapped onto the newest this device has, and its saves asked of the host; and the node goes on by the roster it
// kept last until they are kept (node_saved), so that nothing it says counts on one that may yet be lost. Of a host
// that keeps them at once, as all do that cannot wait, it is the node's before this returns. One taken while another is
// yet to be kept stands in for it: that one's saves are let finish, and this one's come after them.
@(private)
node_take :: proc(n: ^Node, r: Roster, passed := false) -> bool {
	st := new(Staged)
	st.roster = r
	if n.keys != nil {
		st.keys = keyring_copy(&n.staged.keys if n.staged != nil else n.keys)
		st.member = roster_unwrap(&st.keys, &st.roster)
		keyring_forget(&st.keys) // what it was unwrapped onto
		if !st.member {
			keyring_clear(&st.keys)
		}
	}
	staged_free(n.staged)
	n.staged = st
	// One a peer passed on is passed on at once to every other peer that is to have it, before it is kept here: keeping it,
	// and the checkpoint after, take as long as the disk takes to flush three times, which a busy one may take seconds
	// over, at every node it passes through; and a peer that waits for it, as a device that reached a relay before the
	// roster did waits, would wait that long, and then as long again for its own keeping of it. It is signed, and stands
	// on that, kept here or not; and it is out already. Nothing else changes: this node goes by the roster it kept last
	// until this one is kept, and takes nothing from a peer that has this one meanwhile (session_held), for what it says
	// may count on it. One made here goes only once it is kept: should keeping it fail, the node stops, and it is not to
	// have gone anywhere, as whoever made it is told.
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
	// And whoever it would allow less is said nothing more meanwhile: after the forward, which it is to have.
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
		n.failed = true // and nothing that counts on it was said: the host stops
		return false
	case .Asked:
	}
	return true
}

// The host says whether what it was asked to keep (Host.save) is kept. Once the newest roster taken is, the node goes by
// it, and takes what was held meanwhile. One that could not be kept has failed the node: nothing that counted on it was
// said, and the host stops. Called by the host as it settles, never from within a session's input: taking what was held
// is a frame's work of its own, and within another's step, which storage may have undone and done again, would not be.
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
		return !n.failed // one stood in for since, whose saves come after
	}
	return node_switch(n, later = true)
}

// The roster taken is kept: the node goes by it from now on, as it would have when it took it had keeping it been
// instant, and, kept `later` than it was taken, takes what its peers said meanwhile. Kept at once, nothing was said
// meanwhile, and nothing more is done than when it was taken: within a frame's step, which may be undone and done again.
@(private)
node_switch :: proc(n: ^Node, later: bool) -> bool {
	st := n.staged
	held := make([dynamic]u32, context.temp_allocator) // by id: what is done for one may let go of another
	deferred := make([dynamic]u32, context.temp_allocator) // let in once this is kept: see session_settle_membership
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
		// As roster_unwrap would have left them, had it been given this roster at once: the keys had before in `before`,
		// for what was sealed under them to be opened by the sweep, or none of them where this device is no longer a
		// member.
		keyring_forget(n.keys)
		if st.member {
			n.keys.before = n.keys.scopes
			n.keys.scopes = st.keys.scopes
			st.keys.scopes = {}
		} else {
			keyring_clear(n.keys)
		}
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
	sweeping := len(n.sweep.plans) > 0 // as a job, where storage may answer "not yet"
	if n.keys != nil {
		keyring_forget(n.keys)
	}
	roster_destroy(&old)
	// What replay found of cells held before their rows were placed, judged by the first roster there is to judge it by,
	// and so kept on record before this is checkpointed.
	if len(n.replayed) > 0 {
		node_revealed(n, n.replayed[:])
		delete(n.replayed)
		n.replayed = {}
	}
	// No row made from here on is older than the end of any right, nor of any key, that has ended.
	ended: u64
	for info in n.roster.scopes {
		for c in info.closed {
			ended = max(ended, c)
		}
	}
	for m in n.roster.members {
		for g in m.grants {
			ended = max(ended, g.until)
		}
	}
	n.clock = max(n.clock, min(((ended >> 16) / 1000 + 1) * 1000, n.now + LEAP_MS) << 16)
	// The roster is kept: should what follows be lost, the trees still say which they were last held against, and are
	// held against this one at the next start.
	if sweeping {
		n.sweep.serial = n.roster.serial // the store says so once the sweep is done
	} else {
		n.serial = n.roster.serial
	}
	// Where storage may answer "not yet", checkpoints are the host's to make, and store_wants_checkpoint says so.
	ok := n.serial == n.serial_kept || store_lazy(&n.store) || store_checkpoint(&n.store)
	woken := make([dynamic]u32, context.temp_allocator)
	for s in n.sessions {
		judge := Judge{s.id, renamed, swept, slice.contains(deferred[:], s.id)}
		if n.current != nil && s == n.stepping {
			// The session whose step this is, as one that brought the roster, is judged by it once its step is over: not
			// within it, whose undoing would undo the verdict and leave the roster taken (node_after_step).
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
	node_balance(n) // there may be scopes a hushed relay was never asked about
	rpc_roster_changed(n)
	calls_unheld(n) // what calls it was to end said meanwhile, of those it did not
	reach_tell(n)
	if n.host.adopted != nil {
		n.host.adopted(n.host.data)
	}
	// What came on a lane of one that waited, as a call, held until it was ready, is taken now: not when it next hears
	// something, which may be never; and what each held while this was being kept. (Not within the loop above: taking it
	// may say anything, a roster included.)
	// Not within another's step, which storage may undo and do again, its own with it, the roster staying taken: once
	// that is over, kept or not (node_wake).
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
	return ok
}

// What the roster kept means for a session, as node_switch judges each: told it, if a peer that has it not; let in, if
// it waited for it (true, then, and what waited is to be taken); judged by it, if it was in.
@(private)
Judge :: struct {
	id:              u32,
	renamed, swept:  bool,
	deferred:        bool, // a local client greeted while it was being kept, and let in only now
}

@(private)
switch_judge :: proc(n: ^Node, s: ^Session, j: Judge) -> (woken: bool) {
	m := roster_member(&n.roster, s.peer)
	revoked := s.role != .Open && ((n.keys != nil && !node_member(n)) || (m != nil && !member_active(m)))
	if s.greeted && s.accepted && (s.ready || !revoked) {
		send_roster(s) // and to one whose own, older, is still on its way
	}
	if !s.ready {
		// One that waits for a roster, as where this end knew none, has it now, whoever brought it, if it is as new as
		// the one the peer said it has: judged by it, both the peer and, at a device, whether this one still belongs.
		// Calls' sessions as peers': each end of one is ready as the other is.
		// One the new roster revokes ends at once regardless of what newer serial it claimed to hold.
		// And a local client let in only now.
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

// A step is over, kept or undone: the session it was of is judged by a roster taken within it, outside anything that
// could be undone (it reads no storage: storage that answers "not yet" is a relay's, and judging reads nothing there);
// then those let in within it are taken.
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

// Takes the input of the sessions let in within a step that is over now: each a step of its own.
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

// Lets go of a roster taken and not kept, and of its keys.
@(private)
staged_free :: proc(st: ^Staged) {
	if st == nil {
		return
	}
	roster_destroy(&st.roster)
	keyring_destroy(&st.keys)
	free(st)
}

// Whether the roster taken would allow a session less than the one kept: a peer, by its own grants; a local client, by
// this device's. Until it is kept, nothing more is said to it.
@(private)
staged_narrows :: proc(n: ^Node, s: ^Session) -> bool {
	st := n.staged
	if st == nil || !s.greeted || !s.accepted {
		return false
	}
	if n.keys != nil && !st.member && node_member(n) {
		return true // this device belongs no longer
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
		return false // a relay that is no member, trusted alike by both
	}
	// What it may do now: by its grants, once it is let in; before, by the roster kept, which would let it in.
	before :: proc(s: ^Session, was: ^Member, scope: Scope) -> Rights {
		switch {
		case s.ready:
			return session_rights(s, scope)
		case was != nil && member_active(was):
			return member_rights(was, scope)
		case was == nil && s.peer_relay:
			return {.Read, .Write} // a relay that is no member, trusted to carry, as session_authorize lets it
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

// Whether the roster allows this device anything at all.
@(require_results)
node_member :: proc(n: ^Node) -> bool {
	m := roster_member(&n.roster, n.keys.device) if n.keys != nil else nil
	return m != nil && member_active(m)
}

// A roster can make unlawful what was accepted before it was heard: cells later than the end of the key
// or the right they were written by. One sealed under an old key by someone who merely had not heard is
// sealed again, under a key that had not, its identity unchanged, by every device that can; what cannot be is
// dropped. Either way all replicas come to hold the same.
//
// Where storage may answer "not yet", the sweep is a job, done a step at a time (sweep_work); until it is done the
// store still says it was last held against the roster before, so that a sweep cut short is begun again.
@(private)
roster_sweep :: proc(n: ^Node, old: ^Roster) -> (swept: bool) {
	if old.serial == 0 && n.serial >= n.roster.serial {
		return // what is held was held against this one, or a later, before a restart
	}
	// Of two rosters drawn up at once, one is dropped: what was held by it is held to nothing. And what was held against a
	// roster that is not here to compare with, as after a start when more than the last change was still to be looked
	// over, may have been held against one that was dropped: as may what a store holds that it has not yet said it holds
	// against any, as when its first sweep was still a job, or its log was not yet written down. A store may hold some
	// while it has any, or has a log still to read again.
	unknown := old.serial == 0 && (n.serial != 0 || n.cells.root != 0 || n.replaying)
	fork := unknown || (old.serial != 0 && !roster_extends(old, &n.roster))
	plans := make([dynamic]Sweep_Plan, context.temp_allocator)
	for &info in n.roster.scopes {
		// With no roster to compare with, every end is new.
		was := roster_scope(old, info.id)
		epoch := was.epoch if was != nil else 1
		from := max(u64)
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
			for m in n.roster.members {
				before := roster_member(old, m.device)
				for g, i in m.grants {
					if g.scope == info.id && .Write in g.rights && g.until != 0 && (before == nil || i >= len(before.grants) || before.grants[i].until == 0) {
						from = min(from, g.until)
					}
				}
			}
		}
		if from != max(u64) {
			append(&plans, Sweep_Plan{scope = info.id, from = from})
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
		// Whatever scopes it had, those there are not now are gone.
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
	for p in plans {
		merged := false
		for &q in w.plans {
			if q.scope == p.scope {
				q.from, q.last, q.gone, merged = min(q.from, p.from), max(q.last, p.last), q.gone || p.gone, true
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
	// Begun again from the first, should it have been under way: what was dropped already is not found again.
	w.at, w.cursor, w.started = 0, {}, false
	if !store_lazy(&n.store) {
		for !sweep_step(n, old, max(int)) {}
		swept = w.swept
		sweep_reset(w)
	}
	return
}

// What a roster may have made unlawful in one scope: cells later than `from`, looked at from `from` itself on, so that
// from 0 is all of them, those made at the first moment there is among them; or, of scopes there are no more, all.
@(private)
Sweep_Plan :: struct {
	scope: Scope,
	last:  Scope, // of scopes gone, the last of them, from `scope` on
	from:  u64,
	gone:  bool,
}

@(private)
Sweep :: struct {
	plans:   [dynamic]Sweep_Plan,
	fork:    bool,
	at:      int, // the plan under way
	cursor:  Key, // and where in its scope
	started: bool,
	swept:   bool, // something was dropped or sealed again
	serial:  u64, // of the roster swept to
}

// No scope the roster has is gone, whatever one before it lacked: what is held there may have been held under one that
// was dropped, and is looked at from the first, as after a fork; what is gone is cut around it.
@(private)
sweep_trim :: proc(w: ^Sweep, r: ^Roster) {
	out := make([dynamic]Sweep_Plan, 0, len(w.plans))
	put :: proc(out: ^[dynamic]Sweep_Plan, p: Sweep_Plan) {
		for &q in out {
			if q.scope == p.scope && !q.gone && !p.gone {
				q.from = min(q.from, p.from)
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

// Goes over up to `budget` cells of what is to be swept. True when all of it has been.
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
		if info != nil && node_tracks(n) && node_wrote(n, info) {
			// Whoever took what this holds may be among those who have gone, and may have told nobody.
			scan := tree_scan(n, n.shelf, scope_lo(plan.scope), scope_hi(plan.scope))
			for leaf in tree_next(&scan) {
				row := key_row(leaf.key)
				tree_put(n, &n.outbox, {row[0], row[1], 0, 0, 0}, {})
			}
		}
	}
	late := make([dynamic]Leaf, context.temp_allocator)
	lost: [dynamic]Leaf // not in temporary memory, which is given back below
	defer delete(lost)
	restored: [dynamic]Cell // surviving pre-revocation pieces unpacked from our own unlawful signed bundles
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
		} else if leaf.key[3] >= plan.from { // from it on: from 0, all, those of the first moment among them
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
				// Some of it may be, and the rest be there no longer, for whoever reads it.
				w.swept = true
				n.forgot += 1
			}
			continue
		}
		w.swept = true
		// Under the key that was in force at its time: the same, whichever rosters a device heard or missed.
		epoch := 1
		for epoch < int(info.epoch) && (c.stamp.time > info.closed[epoch - 1] || epoch_void(info, epoch)) {
			epoch += 1
		}
		mine := .Signed not_in info.flags || cell_mine(n, old, &c)
		by: By
		if mine && cell_reopen(n, old, &c, &by) && cell_seal(n.keys, &n.roster, &c, epoch, by.as) {
			if !store_replace(&n.store, &c) {
				return true // the checkpoint to come fails too
			}
			// Someone who had heard already may have refused it, and will take it now.
			places := row_places(&n.store, c.row)
			ring_push(&n.events, {c.row, c.slot, c.kind, c.stamp, 0}, &places, &places)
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
	forget(&n.store, lost[:], read = true) // as they were, just now
	if len(restored) > 0 {
		for i := 0; i < len(restored); {
			j := i + 1
			for j < len(restored) && record_size(restored[i:j + 1]) <= MAX_RECORD {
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
	return w.at >= len(w.plans)
}

// Unpacks surviving pre-revocation pieces from a signed bundle this device authored before hearing its
// write right ended, so lawful pieces are not lost when the bundle itself is forgotten.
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
		if cell_valid(&p) && cell_seal(n.keys, &n.roster, &p, pe, by.as) {
			p.body = slice.clone(p.body)
			append(restored, p)
		}
	}
}

// Whether this device signed a cell, and so can sign it again.
@(private)
cell_mine :: proc(n: ^Node, old: ^Roster, c: ^Cell) -> bool {
	if n.keys == nil {
		return false
	}
	then, had := author_index(n.keys, old if old != nil && old.serial != 0 else &n.roster)
	now, have := author_index(n.keys, &n.roster)
	r := Reader{buf = c.body, pos = clear_size(c.kind, c.body)}
	author := read_varint(&r)
	return had && have && !r.bad && author == then && author_allowed(&n.roster, now, row_scope(c.row), cell_written(c))
}

// Opens a cell sealed under an earlier roster, perhaps with a key that is no longer what it was.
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

// Whether some of what this holds in a scope may be its own writing.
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

// A stamp greater than any this node has seen. Every cell gets its own.
@(require_results)
node_stamp :: proc(n: ^Node) -> (s: Stamp) {
	salt: [8]byte
	node_random(n, salt[:])
	n.clock = max(n.clock + 1, n.now << 16)
	return {n.clock, get_u64(salt[:])}
}

// A fresh stamp anchored to this node's own wall clock, used for outgoing live frames so
// remote cells cannot push live stamps ahead of peers.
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
	n.clock = max(n.clock, n.now << 16)
	return {u64(scope) << 32 | u64(u32((n.clock >> 16) / 1000)), get_u64(b[:])}
}

// Writes open cells on behalf of this node itself, or of someone it may vouch for. False, and nothing written, if it may not.
node_write :: proc(n: ^Node, cells: []Cell, as: []byte = nil) -> bool {
	if len(as) > MAX_AS || !utf8.valid_string(string(as)) {
		return false
	}
	for &c in cells {
		if c.stamp.time > n.clock && !stamp_timely(c.stamp, n.now) {
			return false // not from node_stamp
		}
		if len(c.body) > MAX_OPEN || !cell_valid(&c) || (c.kind == .Bundle && !bundle_body_valid(c.body)) || !node_may_write(n, row_scope(c.row)) || !cell_seal(n.keys, &n.roster, &c, 0, as) {
			return false
		}
	}
	if record_size(cells) > MAX_RECORD {
		return false
	}
	node_commit(n, cells, nil)
	for c in cells {
		text_tidy(n, c, as)
	}
	return true
}

@(require_results)
node_may_write :: proc(n: ^Node, scope: Scope) -> bool {
	if n.keys == nil {
		return false
	}
	m := roster_member(&n.roster, n.keys.device)
	return m != nil && .Write in member_rights(m, scope)
}

// The tag the sessions to one peer share, and how many there are.
Peer_Tag :: struct {
	tag:   u32,
	users: int,
}

@(private)
node_commit :: proc(n: ^Node, cells: []Cell, from: ^Session, held: []Key = nil) -> int {
	local := from == nil || from.role == .Open
	revealed: [dynamic]Key // not in temporary memory, which merging gives back
	defer delete(revealed)
	n.store.revealed = &revealed if node_tracks(n) else nil
	accepted := store_commit(&n.store, cells, from.from if from != nil else 0, own = node_tracks(n) && local)
	n.store.revealed = nil
	node_revealed(n, revealed[:], cells, held, from)
	if len(n.typing) > 0 {
		typing_committed(n, cells)
	}
	// What its clients write: no peer forgets what it gives this one, which says it is not full however it serves.
	if accepted > 0 && node_tracks(n) && local {
		for c in cells {
			tree_put(n, &n.outbox, {c.row[0], c.row[1], 0, 0, 0}, {})
		}
		used_written(n, cells)
	}
	return accepted
}

// Of a replica that keeps an outbox: cells it held of rows before their first placements, which have come. A full
// replica may not hold them, for whoever gave them may have lost them since: it is told of them as a change, but a
// change can be missed, by a session that falls behind or is gone before it is said. So the row is named in the outbox,
// as what no full replica is known to hold, and offered until one acknowledges it; and so again after a crash, by what
// replay finds (see node_take). Where it cannot be offered, in a scope that is not signed and this replica may not
// write, no peer would take them from it (cell_welcome): they are let go of, as though they had never come, rather
// than held as what no full replica may ever come to hold; but not those given again with the placement (`given`, and
// those of it `held` already), which whoever gave them holds; and what of the rest its sender holds, it is asked for
// again, in case the placement came alone, as a change: told it holds the row, a full replica sends no more of it.
// (Live, that is defence in depth: no real roster lets a replica read a scope that is not signed and not write it, and
// one that ends its grant there rotates the scope's key, so cell_welcome refuses every cell of it from then on. It is
// reached for real by replay, under a roster that ended the grant after the cells were seen and before they were
// checkpointed.)
@(private)
node_revealed :: proc(n: ^Node, cells: []Key, given: []Cell = nil, held: []Key = nil, from: ^Session = nil) {
	lost := make([dynamic]Leaf, context.temp_allocator)
	asked := make([dynamic]Id, context.temp_allocator)
	for k, i in cells {
		row := Id{k[0], k[1]}
		info := roster_scope(&n.roster, row_scope(row))
		if info == nil {
			continue // in no scope it knows of: what holds it is swept, once it is known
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
		// Replayed: which of them came again with the placement is not known, nor is there anyone to ask. The first full
		// replica reached is asked, as soon as it is (see node_rewant): until then the row lacks what it lacks of them.
		for row in asked {
			if !slice.contains(n.rewant[:], row) {
				append(&n.rewant, row)
			}
		}
	} else if from.role == .Peer && from.peer_full && len(asked) > 0 {
		wants := want_begin(from, final = true) // nor is anything wanted back: it would not be taken from here
		for row in asked {
			want_row(&wants, row)
		}
		want_send(&wants)
	}
}

// A full replica is reached: what replay let go of the cells of is wanted of it, as holding the rest (see node_revealed).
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

// Makes commits durable and releases the acknowledgements that were waiting for it.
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

// The same, as far as the disk lets it be done without waiting: the log's sync begun, to release what waits for it once
// the host says it is done (store_disk_synced), and a checkpoint that is due begun likewise. False if storage has failed.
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

// Whether a watch that arrived on `from` concerns `to` as well.
@(private)
interest_concerns :: proc(n: ^Node, from: u32, to: ^Session) -> bool {
	return to.ready && to.role == .Peer && to.id != from
}

@(private)
interest_add :: proc(s: ^Session, w: Watch, limit: u64, back: bool) -> ^Interest {
	n := s.node
	w := w
	// A full replica asks too, where it reaches another: what it holds may yet be short of what there is, as while it is
	// brought level, and its windows are bounded and settled by what that one says. Level, it costs a fingerprint.
	w.data = w.data && n.keys != nil
	if (!w.data && !w.live) || len(n.interests) >= MAX_INTERESTS {
		return nil
	}
	// Nor more than its share for any one peer, as a relay's asked for live text by one over and over: else that one
	// would have all there may be, and what anyone else asks for would go unasked. (A local client's are its own node's.)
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
			interest_send(to, it, tell = false) // what is said of it follows this
		}
	}
	return it
}

// Asks for all of it again, by new names, so that answers to the old asking are not taken for answers to this.
@(private)
interests_afresh :: proc(n: ^Node) {
	for &it in n.interests {
		interest_renew(n, &it)
		// What confirmed it may not stand under this roster: settled again once a full replica says so anew.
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

// Asks for an interest again, by a new name, of all it concerns: what was said of it before, and is yet to be, is not of
// this asking. What is said of it to its client is the caller's to say.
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

// Whether an interest was said to a session, so that letting go of it is said there too: as interest_send says it, to a
// peer that may read its scope and that is asked for its data or its live text, and not while the session is paused, as
// all of them are let go of then. Not to anyone else, who would only be told of what is in a scope it may not read.
@(private)
interest_told :: proc(to: ^Session, it: ^Interest) -> bool {
	if to.paused || .Read not_in session_rights(to, key_scope(it.watch.lo)) {
		return false
	}
	return (it.watch.data && to.peer_full) || it.watch.live
}

// Announces an interest. Data comes from full peers; live frames come from anyone.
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
		// A full replica that was all there was is all there is no longer: what it shows is no more than what it holds,
		// until the one it asks answers, as it is for a partial one.
		// (Said after whatever it has said or is to say of it, which may be that it was settled.)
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

// Whether what a full replica watches whole on a session is every scope it may write in: then, once level, the peer
// holds all it ever wrote there.
@(private)
roots_whole :: proc(s: ^Session) -> bool {
	n := s.node
	for &k in n.keys.scopes {
		// Every one it holds keys for, whether or not it may write there now: it may have, before.
		if !slice.contains(s.roots[:], k.scope) {
			return false
		}
	}
	return true
}

// A full replica has brought another level, sent it all it lacked, and heard that it holds it: whatever this one
// wrote, the other holds, and from now on the outbox names all that nobody else is known to hold. (Rows refused
// were refused for something that killed them, and are sent back.)
@(private)
node_level :: proc(s: ^Session) {
	n := s.node
	if n.whole || !n.own || s.level_at == 0 || s.acked_out + 1 < s.level_at {
		return
	}
	n.whole = true // and, if it is becoming partial, it is one from its next start
	if !store_checkpoint(&n.store) { // so said before anything it takes from now on is counted on
		n.whole = n.whole_kept
	}
}

// Rows awaiting their first full replica go out again on every new connection to one.
@(private)
outbox_send :: proc(s: ^Session) {
	gone := make([dynamic]Key, context.temp_allocator)
	scan := tree_scan(s.node, s.node.outbox, KEY_MIN, KEY_MAX)
	for leaf in tree_next(&scan) {
		// What may not be written now is kept, in case that changes; what is gone is not.
		row := Id{leaf.key[0], leaf.key[1]}
		cells := row_scan(&s.node.store, row)
		if _, any := tree_next(&cells); !any {
			append(&gone, leaf.key)
			continue
		}
		info := roster_scope(&s.node.roster, row_scope(row))
		if info != nil && (.Signed in info.flags || node_may_write(s.node, info.id)) {
			push_row(s, row, false) // where queue says it is, and once
		}
	}
	for k in gone {
		tree_delete(s.node, &s.node.outbox, k)
	}
}

// A beacon for the local network: which device this is and on which port, sealed under a key only
// those who know the space can derive. Temporary memory.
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
