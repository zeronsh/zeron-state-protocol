package zsp

import "base:runtime"
import "core:container/avl"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

VERSION :: 1
OUT_HIGH :: 64 << 10 // stop producing bulk when this much is waiting
OUT_LIVE :: 16 << 10 // drop live frames when this much is waiting
LIVE_OWED :: 32 << 10 // of live frames a relay could not send at once, so much at most is kept for when it can
CELLS_FRAME :: 16 << 10 // close a cells frame past this
RECON_FRAME :: 128 << 10 // say no more than this at once; the rest is said next time
WANT_FRAME :: 64 << 10
CELL_LISTED :: 2 + size_of(Stamp) // a cell as a Want lists it: kind, slot and stamp
// Past this much queued by a peer's frames, what it asks to have compared is put off, to be gone into next time, and a
// row it wants is sent whole, once, however it says what it holds (see on_recon, on_want); and past TASKS_MAX, more
// than a few for every watch it may hold, the session ends, to be dialled again, as it does past MAX_REFUSED. The
// node's own outbox and pushes are never counted here.
TASKS_HELD :: 4096
TASKS_MAX :: 8 * MAX_INTERESTS
WANT_HELD :: 2048 // do not list more of a row than this: have it sent whole
MAX_LIVE :: 64 << 10
MAX_LIVE_OPEN :: MAX_LIVE - 128 // before it is sealed
TYPING_KEPT :: 64 // pieces a node keeps of what its clients are typing, for readers who come late
TYPING_BYTES :: 16 << 10 // of each: one longer is not kept, and its readers wait for it to be sealed
TYPING_MS :: 10_000 // nor one not typed in for as long as a reader keeps live text unconfirmed
LIVE_LATE :: 60 << 26 // a minute of stamp time: 60 * 1024 ms * 2^16
LIST_MAX :: 32 // reconcile ranges this small by listing them
FANOUT :: 16
MAX_REFUSED :: 4096
MAX_STALLED :: 4 * MAX_FRAME // input held while storage fetches what a frame needs
// What a session holds of its peer's input, and the longest frame it takes, before the peer's Hello: the Hello, credential
// and all, and no more. Anyone may finish a handshake with a key of their own, and what each held, up to a frame of
// MAX_FRAME, a relay's Durable Object, whose memory never shrinks, held for good: 17 such sockets were past its 128 MiB.
MAX_HELLO :: 8 << 10
// What all the peers' sessions not ready hold of their input, in all, at most: a frame each may be had only where a roster
// is to come, which may be as long as one, and anyone may say one is; so many saying so are held to this between them.
MAX_UNREADY_HELD :: 12 << 20

Role :: enum u8 {
	Peer, // sealed cells over an authenticated channel
	Open, // plain cells over a trusted pipe
	Calls, // a peer's, over a link through a relay, for calls and nothing else: the relay carries everything else
}

Fault :: enum u8 {
	None      = 0,
	Malformed = 1,
	Denied    = 2,
	Version   = 3,
	Failed    = 4,
	Clock     = 5, // one end's clock is wrong by more than can be allowed for
}

Session :: struct {
	node:      ^Node,
	id:        u32,
	// What it brings in is tagged with this, and what is so tagged goes not back by it: its id; or, of a relay this node
	// dialled, a tag every session it dialled to that relay shares, so that what comes in by one goes back by no other,
	// as when one relay is reached two ways for a moment. Only there: a relay is one relay, by the key it proves, as
	// this node's dialling has it (one way to it at a time); but two sessions of one device's key may be two stores,
	// as a directory copied or a backup restored and run beside the first, and each must have what the other writes.
	// Never 0, which is what is written here.
	from:      u32,
	role:      Role,
	initiator: bool,
	peer:      Key32,
	relay:     bool, // dialled as a relay, at a key known to be one's
	// Dialled to stand by, carrying nothing, until its host promotes it (session_promote): it says hello, and hears the
	// other end's, but is never ready, and reads nothing more meanwhile; and held, should it have been ready but for
	// standing by. Of any session, admitted once a whole frame comes after the other end's hello that is neither a hello
	// nor an error, as nothing else is said until the other end has let it in.
	standby:   bool,
	admitted:  bool,
	held:      bool,
	peer_full: bool,
	peer_relay: bool, // and says it is
	peer_serial: u64, // known to be held by them, or on its way to them
	promised:  u64, // what their hello said they held
	wait_serial: u64, // of a local client: the roster it brought, taken and yet to be kept, which it waits for
	narrowed:  bool, // the roster taken and yet to be kept allows it less: nothing more is said to it until then
	narrowed_at: u64, // what had been made for it then (session_produced), which goes
	judged:    u64, // the roster it was last judged by (session_authorize): one since, as a step undone may leave, again
	credential: []byte, // owned; presented in our hello
	grants:    [dynamic]Grant, // what the peer may do; scope zero stands for every scope
	greeted:   bool, // their hello arrived
	accepted:  bool, // the host vouches for the connection
	ready:     bool, // and the roster for the peer
	fault:     Fault, // ours with them, or theirs with us
	closing:   bool, // send what is queued, then close
	roots:     [dynamic]Scope, // scopes this end watches whole
	roots_gen: u64,
	roots_due: int, // how many of them are yet to be brought level
	roots_level: [dynamic]Scope, // of them, those said to be level, or not held there: each counts once, however often it is said
	settled:   bool, // none
	told:      bool, // and the responder has been told that all of it was sent
	level_at:  u64, // the last cells sent by then, plus one, if what was watched whole was every scope this one writes in
	refused_out: bool, // something sent under these whole-scope watches was refused: never level by them
	acked_out: u64, // the last cells the peer has said are durable
	hushed:    u64, // roster serial under which it was paused
	paused:    bool, // everyone who could write is reachable without this session

	input:     [dynamic]byte, // an incomplete frame, or frames awaiting the host's verdict
	busy:      bool, // within session_input
	stalled:   bool, // a frame in input read what storage did not yet have: see lazy.odin
	recompare: bool, // session_recompare is owed, where storage may answer "not yet"
	typing_due: bool, // what is being typed where it watches is to be given it, once its pipe has room
	live_owed:  [dynamic]byte, // of a relay, live frames as they came, whole, that its pipe had no room for when they did
	bulk_more:  int, // within pump, what live text it just gave: so much more of the rest may be made, as though it were not
	counts_due: bool, // changes have been sent since what lies beyond its windows was last counted
	out:       [dynamic]byte,
	sent:      int,
	tasks:     [dynamic]Task, // bulk work, done as the pipe drains
	task_head: int,
	first:     [dynamic]Task, // what goes before all of it, in its own order (see `queue`)
	first_head: int,
	peer_tasks: int, // pending tasks across `tasks` and `first` queued by peer frames (not outbox or own pushes)
	in_first:  bool, // a task of `first` is being run
	hurried:   [dynamic]u64, // watches whose tasks go first, as the comparing of them goes on
	compares:  u64, // comparisons this end has begun as the owner, each called by the next
	// What this end has said as the owner of comparisons, by name, each a Recon the watcher always replies to; and what
	// replies it had: those it has yet to have are the one less the other. Each only grows within a step, so that a step
	// undone takes back what it added; and both are made over, as they come to be the same, between steps (replies_owed).
	said_names, heard_names: [dynamic]u64,
	queued:    [2]map[Id]Queued, // where a row's task was queued, in `tasks` and in `first`, believed only while that task is there and still to do
	fills:     [2][dynamic]int, // where Fill tasks were queued, in `tasks` and in `first`, likewise
	fills_head: [2]int, // those before, done
	fill_index: [2]avl.Tree(Fill_Entry), // of those still to come, for whether one will send all of a range
	fill_ready: bool, // the index is made
	fill_stale: [2]bool, // to be made again from `fills` before it is next looked at, of `tasks` and of `first`
	fill_gen:   u64, // counts what the index let go of for a Fill queued, which a step undone would have to put back
	restart_at: int, // in `tasks`, the last Synced that says a window begins again: see restart_pending
	hurrying:  bool, // within on_recon, of one of them
	cells:     Cells_Frame,
	cursor:    u64, // into the event ring
	missed:    bool, // something fell off the ring before the cursor reached it that would have been said
	whole:     Id, // a row lately sent whole, covering its events before whole_to
	whole_to:  u64,
	watches:   [dynamic]Watch, // theirs on us
	seq_out:   u64,
	seq_in:    u64,
	ack_at:    u64, // log position that makes seq_in durable
	acked_in:  u64,
	// What a sync under way, begun before seq_in came, makes durable: acknowledged once it is done, though more has come
	// since, which the next sync makes durable. Else, while a sync is never done before more comes, nothing would be.
	ack_prior: struct {
		seq, at: u64,
		refused: int, // of `refused`, those it says
		cells:   int, // and of `refused_cells`
	},
	refused:   [dynamic]Id, // rows something of which was not taken since
	// A local client's Cells taken none of since, by their sequence: named so, not by their rows, as a row may be in one
	// taken and one not, under one Ack, when its right to write there ends between them.
	refused_cells: [dynamic]u64,
	unacked:   [dynamic]Unacked,
	reoffer:   [dynamic]Id, // kept for what was still to be sent of them, which may yet send nothing: offered again after
	owed:      [dynamic]u64, // interests this peer has yet to say are level
	online:    [dynamic]Key32, // latest presence
	as:        string, // owned; whom the host says a local client is for
	authors:   map[Author]u32, // that it has been told of, by the numbers it knows them by
	next_author: u32,
	wants_authors: bool,
	// Where live frames go when the pipe has a faster, lossier way to carry them.
	datagram_data: rawptr,
	datagram:  proc(data: rawptr, frame: []byte) -> bool,
	// Where the pipe carries many streams, a call's own (see lane.odin).
	lanes:     [dynamic]^Lane,
	lane_data: rawptr,
	lane_open: proc(data: rawptr, urgency: u8, after: u64) -> (id: u64, ok: bool),
	taken:     u64, // bytes of `out` the host has taken, ever
	peer_took: bool, // the peer says what it took: what is made for it is held to a window
	took:      u64, // bytes come in, ever, whole frames or not
	took_frames: u64, // of them, those of Took frames, which are not said to be taken
	took_said: u64, // what was said to be taken, ever
	took_held: u64, // of what has come and is not yet taken in, what is or may be of Took frames
	acked:     u64, // what the peer has said it took, of what was made for it but Took frames
	took_out:  u64, // bytes of Took frames made, which the peer does not count
	window:    Window,
	lane_held: int, // bytes waiting on lanes, all of them together
	calls_held: [dynamic]byte, // what was said of calls on its own stream before it was ready, which goes once it is
}

Watch :: struct {
	id:     u64,
	lo, hi: Key,
	data:   bool,
	live:   bool,
	level:  bool, // the watcher is known to hold all that lies within
	counts: bool, // and is told whenever what lies beyond changes
	settled: bool,
	before, after: int, // as last told
	far:    bool, // what lies beyond is known from a full replica:
	far_before, far_after: int,
	compare: u64, // of a watch this end answers, what its comparison under way is called, if one is (see recon_prepare)
}

Watch_Flags :: bit_field u8 {
	data:   bool | 1, // send cells
	live:   bool | 1, // send live frames
	back:   bool | 1, // the limit counts from the upper end
	adopt:  bool | 1, // the watcher is already current
	known:  bool | 1, // a count and fingerprint follow
	counts: bool | 1, // say again when what lies beyond changes
	_:      u8   | 2,
}

Synced_Flags :: bit_field u8 {
	settled: bool | 1, // a full replica has confirmed this, and none has gone since
	restart: bool | 1, // not an end but a beginning: the range is about to be sent afresh
	denied:  bool | 1, // the watcher may not read this
	_:       u8   | 5,
}

Hello_Flags :: bit_field u8 {
	full:  bool | 1,
	relay: bool | 1,
	authors: bool | 1, // a local client's, which wants to be told who wrote what
	calls: bool | 1, // for calls only, over a link through a relay
	took:  bool | 1, // says what it took, so that what is sent to it may be held to a window (see `Window`)
	local: bool | 1, // of a local client, that it is for its device's local space; of a node, that it is that space
	_:     u8   | 2,
}

Task :: struct {
	kind:   enum u8 {
		Row, // every cell of a row
		Cell, // cells of a row, from lo to hi
		Fill, // every row in a range, from lo to hi: what is left of it, as it is when it is sent
		Synced,
	},
	settled: bool,
	restart: bool,
	denied:  bool,
	// Of a Fill, whose it is: owed to the peer's watch `watch`, what is said of which is queued after it; or to nothing
	// of the peer's, as one of this end's own watch is. It sends the rows the peer would keep, as they are when they are
	// sent: every row of the range to a full replica, and to anyone else those it then watches (see fill_keeps). What it
	// has still to reach is from `lo` on: a row begun, and left off for want of room, lies before that, its cells from
	// `at` on still to be sent. None is queued where one still to come will send all of its range (see queue).
	owed:    bool,
	peer:    bool, // queued in response to a peer frame, counted against TASKS_HELD and TASKS_MAX
	at:      Key,
	row:     Id,
	watch:   u64,
	lo, hi:  Key,
	before, after: int,
}

Unacked :: struct {
	seq: u64,
	row: Id,
}

@(private)
Cells_Frame :: struct {
	start: int, // zero when no frame is open
	row:   Id,
}

// `peer` is the key the channel proved, and nothing for open sessions. `credential` is for the other
// end's host to judge. `relay` says the key dialled is known to be a relay's: no peer can say so itself.
session_open :: proc(n: ^Node, role: Role, initiator: bool, peer: Key32 = {}, credential: []byte = nil, relay := false) -> ^Session {
	s := new(Session)
	s.node = n
	s.id = n.next_id
	n.next_id += 1
	s.role = role
	s.initiator = initiator
	s.peer = peer
	s.relay = relay
	s.credential = slice.clone(credential)
	s.cursor = n.events.next
	session_tag(s)
	append(&n.sessions, s)
	send_hello(s)
	return s
}

// The host vouches for a connection. Open sessions get exactly these grants; a peer's come from the
// roster, and these are not consulted.
session_accept :: proc(s: ^Session, grants: []Grant = nil, as: string = "") {
	if s.accepted || s.closing {
		return
	}
	if len(as) > MAX_AS || !utf8.valid_string(as) {
		session_refuse(s)
		return
	}
	s.accepted = true
	if s.role == .Open {
		append(&s.grants, ..grants)
		s.as = strings.clone(as)
	}
	session_settle_membership(s)
	if !s.busy {
		session_input(s, nil) // whatever waited for the verdict
	}
}

session_refuse :: proc(s: ^Session) {
	session_fail(s, .Denied)
}

// What the peer may do in a scope.
@(require_results)
session_rights :: proc(s: ^Session, scope: Scope) -> Rights {
	return grants_rights(s.grants[:], scope)
}

@(private)
grants_rights :: proc(grants: []Grant, scope: Scope) -> Rights {
	for g in grants {
		if (g.scope == scope || g.scope == 0) && g.until == 0 {
			return g.rights
		}
	}
	return {}
}

// The host's name for whoever is at the other end, as the roster records it.
@(require_results)
session_subject :: proc(s: ^Session) -> []byte {
	m := roster_member(&s.node.roster, s.peer)
	return m.subject if m != nil else nil
}

// What a session said of interests stands no longer, and what it owed them it never will say, as when it is gone, or a
// relay hushed: what is here is all that can be had of it.
@(private)
session_forget :: proc(s: ^Session) {
	n := s.node
	for &it in n.interests {
		for r, i in it.reports {
			if r.session != s.id {
				continue
			}
			unordered_remove(&it.reports, i)
			if len(it.reports) == 0 {
				wanted_tell(n, &it)
			}
			// The last to be heard stands, though it is gone: nobody knows better. But what is here is kept up by
			// nobody now, and is said to be no more than what is here.
			if to := node_session(n, it.session); to != nil {
				for &w in to.watches {
					if w.id == it.watch.id && w.data && len(it.reports) > 0 {
						interest_beyond(n, &it, &w)
					} else if w.id == it.watch.id && w.data && !slice.contains(s.owed[:], it.id) {
						// Or, of a full replica that now reaches none, all there is, as it says.
						append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = interest_sure(n, &it)})
					}
				}
			}
			break
		}
	}
	owed := slice.clone(s.owed[:], context.temp_allocator)
	clear(&s.owed)
	for id in owed {
		interest_settled(n, id) // it never will: what is here is all that can be had
	}
}

session_close :: proc(s: ^Session) {
	n := s.node
	for x, i in n.sessions {
		if x == s {
			unordered_remove(&n.sessions, i)
			break
		}
	}
	session_untag(s)
	#reverse for it, i in n.interests {
		if it.session == s.id {
			interest_remove(n, i)
		}
	}
	#reverse for &x, i in n.typing {
		if x.mine && x.session == s.id {
			delete(x.ops)
			unordered_remove(&n.typing, i)
		}
	}
	rpc_session_closed(n, s)
	lanes_destroy(s)
	if q := &n.host.questions; s.role == .Open && q.ended != nil {
		q.ended(q.data, s)
	}
	delete(s.credential)
	delete(s.grants)
	delete(s.roots)
	delete(s.roots_level)
	delete(s.input)
	delete(s.out)
	delete(s.calls_held)
	delete(s.live_owed)
	delete(s.tasks)
	delete(s.watches)
	delete(s.unacked)
	delete(s.reoffer)
	delete(s.first)
	delete(s.hurried)
	delete(s.said_names)
	delete(s.heard_names)
	delete(s.queued[0])
	delete(s.queued[1])
	delete(s.fills[0])
	delete(s.fills[1])
	if s.fill_ready {
		avl.destroy(&s.fill_index[0], false)
		avl.destroy(&s.fill_index[1], false)
	}
	delete(s.refused)
	delete(s.refused_cells)
	session_forget(s)
	delete(s.owed)
	delete(s.online)
	delete(s.as)
	authors_clear(s)
	delete(s.authors)
	ready := s.ready
	free(s)
	if ready && n.keys == nil {
		presence_send(n)
	}
	// The others may now have to say what this one was saying.
	node_balance(n)
	reach_tell(n)
}

@(private)
session_fail :: proc(s: ^Session, f: Fault) {
	session_end(s, f, say = true)
}

// A session ends, for this end's reason, which it says, or for the other end's, which it said: either way it is ready no
// more, and gone for the others now.
@(private)
session_end :: proc(s: ^Session, f: Fault, say: bool) {
	if s.fault != .None {
		return
	}
	s.fault = f
	s.closing = true
	was := s.ready
	s.ready = false
	if say {
		cells_close(s)
		at := frame_begin(&s.out, .Error)
		write_u8(&s.out, u8(f))
		frame_end(&s.out, at)
	}
	if was {
		// It is gone for the others now, not once its host has said why and let it go, which may be later, and at a
		// relay, by then no longer ready, would tell nobody (session_close).
		if s.node.keys == nil {
			presence_send(s.node)
		}
		reach_tell(s.node)
	}
}

// A session that stood by carries what it would have from now on: ready, if it would have been, and reading on from what
// came while it stood by. False means close the pipe.
session_promote :: proc(s: ^Session) -> bool {
	s.standby = false
	// One a roster taken and yet to be kept would allow less is let in once it is (node_switch), not by the one before.
	if s.held && !s.closing && !s.narrowed {
		s.held = false
		session_authorize(s)
	}
	return session_input(s, nil)
}

// Session tags of peers: apart from session ids, which never come so high.
PEER_TAG :: u32(1) << 31

// Its tag, Session.from: of a relay this node dialled, the one its other sessions it dialled to that relay have, if any.
@(private)
session_tag :: proc(s: ^Session) {
	n := s.node
	if !session_dialled_relay(s) {
		s.from = s.id
		return
	}
	if t, ok := &n.peers[s.peer]; ok {
		t.users += 1
		s.from = t.tag
		return
	}
	n.next_tag += 1
	s.from = PEER_TAG | n.next_tag
	n.peers[s.peer] = {s.from, 1}
}

@(private)
session_untag :: proc(s: ^Session) {
	n := s.node
	if !session_dialled_relay(s) {
		return
	}
	if t, ok := &n.peers[s.peer]; ok {
		t.users -= 1
		if t.users <= 0 {
			delete_key(&n.peers, s.peer)
		}
	}
}

// What a session may hold of its peer's input: a Hello, until one has come; then a frame, once ready, or of a session
// that is not a peer's, or that this end dialled. A peer's not ready holds a frame only where a roster is to come, which may be as long: one newer
// than this end has, or any where it has none; else what a Hello may be, which is enough for whatever it says while its
// credential is judged.
@(private)
session_held_most :: proc(s: ^Session) -> int {
	n := s.node
	switch {
	case !s.greeted:
		return MAX_HELLO + 16
	case s.ready || s.role != .Peer || s.initiator || s.promised > n.roster.serial || n.roster.serial == 0:
		return MAX_FRAME + 16 // or one this end dialled, and chose
	}
	return MAX_HELLO + 16
}

@(private)
session_dialled_relay :: proc(s: ^Session) -> bool {
	return s.role == .Peer && s.initiator && s.relay
}

// Feeds bytes from the pipe, in any fragmentation. False means close the pipe.
session_input :: proc(s: ^Session, bytes: []byte) -> bool {
	if s.closing {
		return false
	}
	s.busy = true
	defer s.busy = false
	s.took += u64(len(bytes))
	bytes := bytes
	if len(s.input) > 0 {
		// Room grows by doubling, so a frame come in many pieces is copied O(log n) times, not once a piece;
		// but never past what the session may hold, so what it holds is never twice that.
		need := len(s.input) + len(bytes)
		if need > cap(s.input) {
			most := MAX_STALLED if s.stalled || session_held(s) else session_held_most(s)
			reserve(&s.input, need if need > most else min(max(cap(s.input) * 2, need), most))
		}
		append(&s.input, ..bytes)
		bytes = s.input[:]
	}
	used := 0
	stalled, held := false, false
	frames: for !s.closing && (s.accepted || !s.greeted) {
		r := Reader{buf = bytes[used:]}
		n := read_varint(&r)
		if r.bad {
			if len(bytes) - used >= 10 {
				session_fail(s, .Malformed)
			}
			break
		}
		if n == 0 || n > MAX_FRAME || (!s.greeted && n > MAX_HELLO) {
			session_fail(s, .Malformed)
			break
		}
		if int(n) > len(r.buf) - r.pos {
			break
		}
		frame := r.buf[r.pos:][:n]
		if s.greeted && !s.admitted {
			// A whole frame after the hello says the other end let this one in, unless it says why not, or is a hello
			// again, which nothing says twice: nothing else is said before it has (see session_accept). So it is known,
			// of any session, whether it was let in, rather than whether it is ready, which a dialler that holds the
			// roster is as soon as the other end's hello comes, before it is judged.
			#partial switch Message(frame[0]) {
			case .Error:
			case .Hello:
				if s.standby {
					session_fail(s, .Malformed)
					break frames
				}
			case:
				s.admitted = true
			}
		}
		if s.standby && s.admitted {
			// Standing by: read once the session is promoted, as all after it is; held meanwhile as a stalled read is.
			stalled = true
			break frames
		}
		// One judged by a roster before the one this node goes by is judged again before anything more it says is taken,
		// whatever roster is being kept meanwhile: outside any step, as node_after_step judges, judging reading no storage.
		if s.ready && s.judged != s.node.roster.serial {
			session_authorize(s)
			if s.closing {
				break frames
			}
		}
		if session_held(s) && Message(frame[0]) != .Error && (s.role == .Open || Message(frame[0]) != .Roster) {
			held = true // and taken once the roster is kept: a peer's roster, which may stand in for it, at once, and an error, which ends it
			break frames
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if !frame_step(s, frame) {
			stalled = true // and again when what it read has come
			break
		}
		if s.peer_tasks > TASKS_MAX {
			// More than the peer could have been owed for all it may watch: ended, to be dialled again.
			session_fail(s, .Failed)
			break
		}
		if Message(frame[0]) == .Took { // what says what was taken is not itself said to be
			s.took_frames += u64(r.pos + int(n))
		}
		used += r.pos + int(n)
	}
	s.stalled = stalled
	// What waits for the roster taken to be kept waits so though it is not yet whole: it is held as the frame will be.
	held ||= session_held(s)
	rest := bytes[used:]
	if !s.closing {
		s.took_held = took_held(rest)
	}
	// What may be held: a Hello, before one has come; then what a session may hold, or what waits for storage or a
	// roster kept.
	most := MAX_STALLED if stalled || held else session_held_most(s)
	if len(rest) > most {
		session_fail(s, .Failed if stalled || held else .Malformed)
	}
	if !s.closing && !s.ready && s.role == .Peer && !s.initiator && s.greeted && len(rest) > 0 && most > MAX_HELLO + 16 {
		// Held long only for a roster to come: so the first frame after the Hello is one, or the peer is denied at once;
		// unless the roster it brought is taken and what comes after it waits for that to be kept.
		r := Reader{buf = rest}
		_ = read_varint(&r)
		if !held && !r.bad && r.pos < len(rest) && Message(rest[r.pos]) != .Roster {
			session_fail(s, .Denied)
		}
		// And what all such hold, between them, is bounded.
		all := len(rest)
		for x in s.node.sessions {
			if x != s && !x.ready && x.role == .Peer && !x.initiator {
				all += cap(x.input)
			}
		}
		if all > MAX_UNREADY_HELD {
			session_fail(s, .Failed)
		}
	}
	if s.closing {
		clear(&s.input) // nothing more is read: what is left is never kept
	} else if len(s.input) > 0 {
		copy(s.input[:], rest)
		resize(&s.input, len(rest))
	} else {
		append(&s.input, ..rest)
	}
	if len(s.input) == 0 && cap(s.input) > 4096 {
		shrink(&s.input)
	}
	s.busy = false
	if s.ready && len(s.lanes) > 0 {
		lanes_take(s) // what waited on lanes for the session to be ready
	}
	return !s.closing
}

@(private)
live_owed_clear :: proc(s: ^Session) {
	clear(&s.live_owed)
	if cap(s.live_owed) > 4096 {
		shrink(&s.live_owed)
	}
}

// What is owed of live text, once the pipe has room for it.
@(private)
live_give :: proc(s: ^Session) {
	if len(s.out) - s.sent > OUT_LIVE {
		return
	}
	if len(s.live_owed) > 0 {
		cells_close(s)
		append(&s.out, ..s.live_owed[:])
		live_owed_clear(s)
	}
	if s.typing_due {
		s.typing_due = false
		typing_give(s)
	}
}

// How many replies this end has yet to have to what it said as the owner of comparisons: and, between steps, what is
// kept of them made over to only those.
@(private)
replies_owed :: proc(s: ^Session, between_steps := false) -> int {
	owed := len(s.said_names) - len(s.heard_names)
	if between_steps && len(s.heard_names) > 0 {
		// Each said as often as it was had, let go of: by a count of each had, so that it costs as many as there are.
		had := make(map[u64]int, len(s.heard_names), context.temp_allocator)
		for name in s.heard_names {
			had[name] += 1
		}
		kept := 0
		for name in s.said_names {
			if had[name] > 0 {
				had[name] -= 1
			} else {
				s.said_names[kept] = name
				kept += 1
			}
		}
		resize(&s.said_names, kept)
		clear(&s.heard_names)
	}
	return owed
}

// Bytes ready for the pipe. Producing them is when work happens: an idle or blocked pipe costs nothing.
@(require_results)
session_output :: proc(s: ^Session) -> []byte {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if s.node.failed {
		return nil // storage failed: nothing more is said, whoever asks, of what may be lost
	}
	_ = replies_owed(s, between_steps = true)
	// Nothing more is made for one judged by a roster before the one this node goes by, until it is judged again.
	if s.ready && !s.closing && !s.narrowed && s.judged == s.node.roster.serial {
		pump(s)
	}
	return session_sayable(s)
}

// What of what is queued may go: of a local client that waits for the roster it brought to be kept, nothing, not even
// what was queued before it brought it, which its answer would be taken to be; of one the roster taken allows less,
// what was made for it before it was taken, and the roster itself.
@(private)
session_sayable :: proc(s: ^Session) -> []byte {
	out := s.out[s.sent:]
	switch {
	case s.role == .Open && s.wait_serial > s.node.roster.serial:
		return nil
	case s.narrowed:
		return out[:min(u64(len(out)), s.narrowed_at - min(s.narrowed_at, s.taken))]
	}
	return out
}

// Whether what a session's peer says is to wait, as frames whose storage has yet to come do, for the roster taken to be
// kept: a peer that holds it, or that it is on its way to, may say what counts on it, sealed under its keys or by
// rights it grants; a local client that brought it is answered only once it is kept; and whoever it would allow less
// is answered nothing meanwhile. A peer's roster is taken all the same (session_input).
session_held :: proc(s: ^Session) -> bool {
	n := s.node
	if n.staged == nil || !s.greeted || !s.accepted {
		return false
	}
	if s.narrowed {
		return true
	}
	if s.role == .Open {
		return s.wait_serial > n.roster.serial
	}
	return max(s.peer_serial, s.promised) > n.roster.serial
}

// What is queued for the peer already, without making more: for a host to send in the midst of the session's work.
session_queued :: proc(s: ^Session) -> []byte {
	if s.node.failed {
		return nil
	}
	cells_close(s) // whole frames only: cells being gathered are ended here, and go on in another
	return session_sayable(s)
}

session_sent :: proc(s: ^Session, n: int) {
	s.sent += n
	s.taken += u64(n)
	window_sent(s)
	if s.sent == len(s.out) {
		s.sent = 0
		clear(&s.out)
		if cap(s.out) > 4096 {
			shrink(&s.out)
		}
	} else if s.sent > OUT_HIGH && s.sent >= len(s.out) - s.sent {
		// As a lane's are, once what is sent is at least what is left.
		resize(&s.out, copy(s.out[:], s.out[s.sent:]))
		s.sent = 0
	}
}

@(private)
session_frame :: proc(s: ^Session, frame: []byte) -> Fault {
	n := s.node
	r := Reader{buf = frame[1:]}
	type := Message(frame[0])
	if !s.greeted && type != .Hello {
		return .Malformed
	}
	if !s.ready && type != .Hello && type != .Roster && type != .Error {
		// Nothing is accepted before both sides agree on membership; a peer that is merely early
		// is told by the roster already on its way.
		return .Denied
	}
	if s.role == .Calls && type != .Hello && type != .Roster && type != .Call && type != .Flow && type != .Error {
		return .Malformed // it carries calls, and nothing else
	}
	#partial switch type {
	case .Hello:
		return on_hello(s, &r)
	case .Roster:
		return on_roster(s, &r)
	case .Watch:
		on_watch(s, &r)
	case .Unwatch:
		id := read_varint(&r)
		if r.bad {
			break
		}
		watched := false
		for w in s.watches {
			if w.id == id {
				watched = true
				break
			}
		}
		if watched {
			// What was committed while the watch stood is owed to it, as far as the pipe and window allow.
			if !flush_changes(s) {
				return .None // to be done again, when what it needs has come
			}
			on_unwatch(s, id)
		}
	case .Recon:
		on_recon(s, &r)
	case .Want:
		on_want(s, &r)
	case .Cells:
		on_cells(s, &r)
	case .Ack:
		on_ack(s, &r)
	case .Live:
		on_live(s, &r)
	case .Synced:
		on_synced(s, &r)
	case .Signal:
		on_signal(s, &r)
	case .Presence:
		if fault := on_presence(s, &r); fault != .None {
			return fault
		}
	case .Error:
		// The other end ends it, at whatever stage after its hello, saying why if it can: as this end's failing would.
		code := read_u8(&r)
		session_end(s, Fault(code) if code <= u8(max(Fault)) else .None, say = false)
	case .Serve:
		on_serve(s, &r)
	case .Call:
		on_call(s, &r)
	case .Flow:
		on_flow(s, &r)
	case .Took:
		on_took(s, &r)
	case:
		if q := &n.host.questions; frame[0] >= QUESTION && s.role == .Open && q.asked != nil {
			return .None if q.asked(q.data, s, frame[0], frame[1:]) else .Malformed
		}
		return .None // unknown messages are for a later version
	}
	return .Malformed if r.bad else .None
}

// ---------------------------------------------------------------- greeting

@(private)
send_hello :: proc(s: ^Session) {
	n := s.node
	at := frame_begin(&s.out, .Hello)
	write_u8(&s.out, VERSION)
	// One becoming partial is a full replica only for itself: nobody is to count on what it says it holds, nor be brought
	// level with it as with one that will go on holding everything.
	write_u8(&s.out, u8(Hello_Flags{full = n.full && !n.becoming && s.role != .Calls, relay = n.keys == nil, calls = s.role == .Calls, took = s.role == .Peer, local = n.local}))
	append(&s.out, ..n.space[:])
	write_varint(&s.out, n.roster.serial)
	write_bytes(&s.out, s.credential)
	frame_end(&s.out, at)
}

// The flags of the Hello a message begins with: what a host reads of a local client's first message, before any
// session is opened for it, to know which space it is for (Hello_Flags.local). False unless it begins with a whole one.
@(require_results)
hello_flags :: proc(message: []byte) -> (flags: Hello_Flags, ok: bool) {
	r := Reader{buf = message}
	frame := read_bytes(&r)
	if r.bad || len(frame) < 3 || Message(frame[0]) != .Hello {
		return
	}
	return Hello_Flags(frame[2]), true
}

@(private)
on_hello :: proc(s: ^Session, r: ^Reader) -> Fault {
	n := s.node
	if s.greeted {
		return .Malformed
	}
	if read_u8(r) != VERSION {
		return .Version
	}
	flags := Hello_Flags(read_u8(r))
	s.wants_authors = flags.authors && s.role == .Open
	space := read_key32(r)
	s.promised = read_varint(r)
	s.peer_serial = min(s.promised, n.roster.serial)
	credential := read_bytes(r)
	if r.bad {
		return .Malformed
	}
	s.greeted = true
	if s.role != .Open && (space != n.space || n.local) {
		return .Denied // a device's local space is never another's to be in, by a peer, a relay or a call
	}
	if s.role == .Open && flags.local != n.local {
		return .Denied // bound by the host to the other space than the one it asked for
	}
	if flags.calls != (s.role == .Calls) {
		return .Denied
	}
	s.peer_full = flags.full && s.role == .Peer // a replica is a peer: a client or a call that says so is not one
	s.peer_took = flags.took && s.role == .Peer
	s.peer_relay = s.relay && flags.relay
	if s.relay != s.peer_relay {
		return .Denied
	}
	switch {
	case s.initiator && s.role != .Open:
		session_accept(s) // the dialler chose whom to dial
	case n.host.authenticate != nil:
		n.host.authenticate(n.host.data, s, credential)
	case s.role != .Open:
		session_accept(s)
	case:
		return .Denied
	}
	return .None
}

// Both ends must agree on the roster before either counts on it.
@(private)
session_settle_membership :: proc(s: ^Session) {
	n := s.node
	// One that a roster taken and yet to be kept would allow less is let in only once it is kept: judged by the one
	// before, it would be told and given what it is to have no more (session_authorize at the switch).
	if n.staged != nil && staged_narrows(n, s) {
		session_narrow(s)
		if s.role != .Open {
			send_roster(s)
		}
		return
	}
	if s.role == .Open {
		if n.keys == nil {
			session_fail(s, .Denied)
			return
		}
		session_authorize(s)
		return
	}
	send_roster(s)
	if s.promised <= n.roster.serial && n.roster.serial != 0 {
		session_authorize(s)
	} // else a newer roster is on its way, and decides; or, where this end knows none, whoever brings one first
}

// Whether a session waited, or waits, for a roster that neither end had: the peer has said hello, and been let in,
// and nothing could be judged of it yet. A dialler let go of by a relay only for waiting so long has failed at nothing.
session_waited :: proc(s: ^Session) -> bool {
	return s.greeted && s.accepted && !s.ready && s.node.roster.serial == 0 && s.promised == 0
}

// Peers get the roster; open sessions get what it means for them.
@(private)
send_roster :: proc(s: ^Session) {
	send_roster_of(s, &s.node.roster)
}

@(private)
send_roster_of :: proc(s: ^Session, r: ^Roster) {
	if s.role == .Open {
		return
	}
	if s.peer_serial >= r.serial {
		return
	}
	s.peer_serial = r.serial
	cells_close(s)
	if !s.narrowed {
		at := frame_begin(&s.out, .Roster)
		append(&s.out, ..r.bytes)
		frame_end(&s.out, at)
		return
	}
	// To one said nothing more meanwhile, as a newer roster passed on while one taken is kept: ahead of what was made for
	// it since, which waits, and with what was made before, which goes. Nothing made since is a frame cut short there:
	// frames are closed as it is marked (session_narrow).
	frame: [dynamic]byte
	defer delete(frame)
	at := frame_begin(&frame, .Roster)
	append(&frame, ..r.bytes)
	frame_end(&frame, at)
	mark := s.sent + int(s.narrowed_at - s.taken)
	inject_at_elems(&s.out, mark, ..frame[:])
	s.narrowed_at += u64(len(frame))
}

// Says nothing more to a session, from what has been made for it now, until the roster taken is kept: see
// session_sayable, and narrowed_release.
@(private)
session_narrow :: proc(s: ^Session) {
	if s.narrowed {
		return
	}
	cells_close(s)
	s.narrowed = true
	s.narrowed_at = session_produced(s)
}

// The roster taken is kept: what was made for a session said nothing more meanwhile goes, if it carries nothing of
// what the session may no longer have. Nothing that does should have been made (see session_narrow's callers, and what
// each that makes anything for a session does while it is so), but whatever way it was, it does not go: the session ends
// there, what was made before goes, and it begins again, told by the roster kept. Frames that carry nothing of any
// scope go as made: a peer's rosters, presence, acknowledgements and what was taken, an error, and what this node asks
// of it (watches, and rows it wants), which says what this node wants and nothing of what it holds.
@(private)
narrowed_release :: proc(s: ^Session) {
	cells_close(s) // cells being gathered are a frame like any: looked at whole
	mark := s.sent + int(s.narrowed_at - s.taken)
	r := Reader{buf = s.out[mark:]}
	for r.pos < len(r.buf) {
		frame := read_bytes(&r)
		if r.bad || len(frame) == 0 {
			resize(&s.out, mark) // what is not a frame here is nothing to send
			s.narrowed = false
			session_fail(s, .Failed)
			return
		}
		#partial switch Message(frame[0]) {
		case .Roster:
			if s.role != .Open {
				continue // a peer's: a roster, signed; a local client's says what it may read, and with which keys
			}
		case .Presence, .Ack, .Took, .Error:
			continue
		case .Watch, .Unwatch, .Want:
			continue // what this node asks of it: ranges and rows it wants, and nothing of what it holds
		}
		resize(&s.out, mark)
		s.narrowed = false
		session_fail(s, .Failed)
		return
	}
	s.narrowed = false
}

SAYS_WHOSE :: 0x80 // with the rights in a scope: what is written there says who wrote it

@(private)
send_scopes :: proc(s: ^Session) {
	n := s.node
	cells_close(s)
	at := frame_begin(&s.out, .Roster)
	write_u64(&s.out, n.clock)
	for &k in n.keys.scopes {
		rights := session_rights(s, k.scope) & device_rights(n, n.keys.device, k.scope)
		// What it may do as on_cells and on_call judge it: for whom it writes and calls is believed, where it must be.
		if _, may := session_as(s, k.scope); !may {
			rights -= {.Write}
		}
		if _, may := session_as(s, k.scope, call = true); !may {
			rights -= {.Call}
		}
		if rights == {} {
			continue
		}
		write_varint(&s.out, u64(k.scope))
		signed := .Signed in roster_scope(&n.roster, k.scope).flags
		write_u8(&s.out, transmute(u8)rights | (SAYS_WHOSE if signed else 0))
		append(&s.out, ..k.list_key[:])
	}
	frame_end(&s.out, at)
}

@(private)
on_roster :: proc(s: ^Session, r: ^Reader) -> Fault {
	n := s.node
	bytes := r.buf[r.pos:]
	if s.role == .Open {
		// The signature is all the authority a roster needs, whoever brings it. Taken and yet to be kept, by this or as
		// brought before, the client is answered once it is: its answer is read as saying it is kept (zspd's announce).
		node_adopt(n, bytes)
		if node_staged_is(n, bytes) {
			s.wait_serial = n.staged.roster.serial
		}
		return .None
	}
	serial, ok := roster_claims(bytes, n.space)
	if !ok {
		return .Malformed
	}
	if !s.ready && serial < s.promised {
		return .Malformed // it said it had a later one
	}
	took := false
	if node_staged_is(n, bytes) {
		s.peer_serial = max(s.peer_serial, serial) // the one taken, again: as a relay passes it back
	} else if serial > node_serial(n) {
		roster, sound := roster_parse(bytes, n.space, node_newest(n))
		if !sound {
			return .Malformed
		}
		s.peer_serial = max(s.peer_serial, serial)
		node_take(n, roster, passed = true)
		took = true
	}
	// Judged, it and this device, by the roster taken once it is kept, and not before; and by one taken now, as kept at
	// once, by node_switch, or once this step is over (node_after_step): not again here, within a step that may be undone.
	if n.staged != nil || took {
		return .None
	}
	if n.keys != nil && !node_member(n) {
		return .Denied // a device that does not belong has no peers
	}
	send_roster(s)
	if !s.ready {
		session_authorize(s)
	}
	return .None
}

// Derives what the peer may do, now and whenever the roster changes.
@(private)
session_authorize :: proc(s: ^Session) {
	if s.standby {
		s.held = true // ready once promoted, not before
		return
	}
	n := s.node
	s.judged = n.roster.serial
	// Whatever it may read now: what a relay was keeping of live text for it was had under what it might read before.
	live_owed_clear(s)
	before := slice.clone(s.grants[:], context.temp_allocator)
	if s.role != .Open {
		// A device that does not belong has no peers, as on_roster says: neither a relay nor anyone. (One that knows no
		// roster yet, as one that has only joined, is not judged so: its relay brings it one.)
		if n.keys != nil && n.roster.serial != 0 && !node_member(n) {
			session_fail(s, .Denied)
			return
		}
		clear(&s.grants)
		m := roster_member(&n.roster, s.peer)
		switch {
		case m != nil && member_active(m):
			append(&s.grants, ..m.grants)
		case m == nil && s.peer_relay:
			// Not a member: trusted only to be the relay whose key was dialled, and to carry.
			append(&s.grants, Grant{0, {.Read, .Write}, 0})
		case:
			session_fail(s, .Denied)
			return
		}
	}
	#reverse for w in s.watches {
		if .Read not_in session_rights(s, key_scope(w.lo)) || (s.role == .Open && keyring_scope(n.keys, key_scope(w.lo)) == nil) {
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, denied = true})
			on_unwatch(s, w.id)
		}
	}
	if s.role == .Calls {
		s.ready = true
		calls_release(s)
		return
	}
	if s.role == .Open {
		s.ready = true
		send_scopes(s)
		authors_tell(s)
		reach_tell(n, s)
		if n.host.questions.again != nil {
			n.host.questions.again(n.host.questions.data, s)
		}
		return
	}
	if s.ready {
		// Either end may have dropped what the other watched, or begun to withhold it, under a roster in between
		// that the other never heard. Asking again costs a fingerprint.
		if !s.paused {
			roots_send(s, afresh = true)
		}
		if n.keys == nil {
			// A relay's are never dropped; but there may be more it can ask now.
			for &it in n.interests {
				scope := key_scope(it.watch.lo)
				if interest_concerns(n, it.session, s) && .Read in session_rights(s, scope) && .Read not_in grants_rights(before, scope) {
					interest_send(s, &it)
				}
			}
		}
		if node_tracks(n) && s.peer_full {
			outbox_send(s)
		}
		return
	}
	s.ready = true
	calls_release(s)
	s.cursor, s.missed = n.events.next, false
	roots_send(s)
	if node_tracks(n) && s.peer_full {
		outbox_send(s)
		node_rewant(s)
	}
	for &it in n.interests {
		if interest_concerns(n, it.session, s) {
			interest_send(s, &it)
		}
	}
	if n.keys == nil {
		presence_send(n)
	}
	node_balance(n)
	reach_tell(n)
}

@(private)
ROOT :: u64(1) << 32

// Watches whole every scope that this node replicates and the peer may serve.
@(private)
roots_send :: proc(s: ^Session, afresh := false) {
	n := s.node
	if n.keys == nil || !n.full || !s.peer_full || !(s.initiator || n.becoming) {
		return
	}
	if s.paused && !afresh {
		return
	}
	if afresh {
		roots_drop(s)
	}
	for &k in n.keys.scopes {
		if slice.contains(s.roots[:], k.scope) || .Read not_in session_rights(s, k.scope) {
			continue
		}
		append(&s.roots, k.scope)
		s.roots_due += 1
		s.told = false
		send_watch(s, s.roots_gen * ROOT + u64(k.scope), scope_lo(k.scope), scope_hi(k.scope), {data = true})
	}
	s.settled = s.roots_due == 0
}

@(private)
roots_drop :: proc(s: ^Session) {
	for scope in s.roots {
		send_unwatch(s, s.roots_gen * ROOT + u64(scope))
	}
	clear(&s.roots)
	clear(&s.roots_level)
	s.roots_gen += 1 // answers to the old watches no longer count
	s.roots_due = 0
	s.settled = false
	s.told = false
	s.level_at = 0 // nor does what was sent for them make it level
	s.refused_out = false
}

// ---------------------------------------------------------------- watching

@(private)
send_watch :: proc(s: ^Session, id: u64, lo, hi: Key, flags: Watch_Flags, limit: u64 = 0) {
	n := s.node
	flags := flags
	sum: Sum
	// A window of limited size is asked for whole: it is small, and compared, it would be had only after a round trip
	// more for each step of comparing, each behind whatever lies on the way.
	if flags.data && !flags.adopt && limit == 0 {
		sum = store_range(&n.store, lo, hi)
		flags.known = true
	}
	cells_close(s)
	at := frame_begin(&s.out, .Watch)
	write_varint(&s.out, id)
	write_u8(&s.out, u8(flags))
	write_key(&s.out, lo)
	write_key(&s.out, hi)
	write_varint(&s.out, limit)
	if flags.known {
		write_varint(&s.out, u64(sum.count))
		write_pair(&s.out, sum.print)
	}
	frame_end(&s.out, at)
}

@(private)
send_unwatch :: proc(s: ^Session, id: u64) {
	cells_close(s)
	at := frame_begin(&s.out, .Unwatch)
	write_varint(&s.out, id)
	frame_end(&s.out, at)
}

@(private)
on_watch :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	id := read_varint(r)
	flags := Watch_Flags(read_u8(r))
	lo, hi := read_key(r), read_key(r)
	limit := read_varint(r)
	theirs: Sum
	if flags.known {
		theirs.count = read_count31(r)
		theirs.print = read_pair(r, Print)
	}
	scope := key_scope(lo)
	// Of as many as may stand, one it replaces is not one more.
	standing := len(s.watches)
	for w in s.watches {
		standing -= int(w.id == id)
	}
	if r.bad || !key_less(lo, hi) || key_less(scope_hi(scope), hi) || standing >= (MAX_WATCHES if s.role == .Open else MAX_INTERESTS) {
		r.bad = true
		return
	}
	if .Read not_in session_rights(s, scope) || (s.role == .Open && keyring_scope(n.keys, scope) == nil) {
		queue(s, false, {kind = .Synced, watch = id, lo = lo, hi = hi, denied = true, peer = true})
		return
	}
	asked := [2]Key{lo, hi}
	missed := store_misses(&n.store)
	if limit > 0 && flags.data {
		from, to := tree_prefix(n, n.shelf, lo).count, tree_prefix(n, n.shelf, hi).count
		if u64(to - from) > limit {
			if flags.back {
				lo, _ = tree_select(n, n.shelf, to - int(limit))
			} else {
				hi, _ = tree_select(n, n.shelf, from + int(limit))
			}
		}
	}
	// Everything read is read before anything is done, so that a step undone has done nothing beyond this session.
	mine: Sum
	recon: Recon_Writer
	same := false
	// What the client says it holds counts for nothing while what says a window begins again is still to be said: it lets
	// go of it then. Nor is it compared: a Recon is said at once, before that, and answered from what is let go of, so
	// that what is found to be level is only what goes before. It is sent the window whole, after.
	known := flags.known && restart_pending(s) < 0
	if flags.data && !flags.adopt {
		mine = store_range(&n.store, lo, hi)
		same = known && asked == {lo, hi} && mine == theirs
		if !same && known && !(theirs.count == 0 && s.role == .Open) {
			recon = recon_prepare(s, id, lo, hi, theirs, mine)
		}
	}
	if store_misses(&n.store) != missed {
		return
	}
	// A window of limited size goes before whatever else is queued, as a whole scope may be, being sent to one brought
	// level: it is small, and someone is waiting to see it. Not one that replaces another, whose tasks must go first.
	first := limit > 0 && limit <= HURRY_LIMIT && flags.data && len(s.hurried) < 64
	for w in s.watches {
		first &&= w.id != id
	}
	for t in s.tasks[s.task_head:] {
		first &&= t.kind != .Synced || t.watch != id
	}
	for t in s.first[s.first_head:] {
		first &&= t.kind != .Synced || t.watch != id
	}
	// What this asks its own peers for, as an interest. One asked for again just as it stands stays as it is, told to
	// nobody again: else a watch asked for over and over, as anyone may, would say Unwatch and Watch to every peer each time.
	interested := s.role == .Open || n.keys == nil
	up := Watch{id = id, lo = asked[0], hi = asked[1], data = flags.data, live = flags.live, counts = flags.counts}
	// What a relay asks for is live text: data it has, as it is given it. And what a full replica is brought level by is
	// sent anyway, and a window that is all of a range has no bounds to learn: asked for, it would be sent twice.
	up.data &&= n.keys != nil && !(n.full && limit == 0)
	kept: ^Interest
	if interested {
		for &it in n.interests {
			if it.session == s.id && it.watch.id == id {
				alike := it.watch.lo == up.lo && it.watch.hi == up.hi && it.watch.data == up.data && it.watch.live == up.live
				if alike && it.watch.counts == up.counts && it.limit == limit && it.back == flags.back {
					kept = &it
				}
				break
			}
		}
	}
	on_unwatch(s, id, kept)
	if first {
		append(&s.hurried, id)
	}
	if !s.initiator && id < INTEREST {
		s.settled = false
	}
	w := Watch{id = id, lo = lo, hi = hi, data = flags.data, live = flags.live, counts = flags.counts, compare = recon.id}
	append(&s.watches, w)
	// What is being typed there goes once the pipe has room; of a row it has yet to be sent, again once it is (emit_row).
	s.typing_due ||= w.live && len(n.typing) > 0

	// Data interests spread outward from clients, and live ones through relays.
	settled := true
	if kept != nil {
		settled = interest_sure(n, kept)
	} else if interested {
		if it := interest_add(s, up, limit, flags.back); it != nil {
			it.base_lo, it.base_hi = lo, hi
			settled = interest_sure(n, it)
		}
	}
	if !flags.data {
		return
	}
	if flags.adopt {
		queue(s, false, {kind = .Synced, watch = id, lo = lo, hi = hi, settled = settled, peer = true})
		return
	}
	switch {
	case same:
		queue(s, first, {kind = .Synced, watch = id, lo = lo, hi = hi, settled = settled, peer = true})
	case !known || (theirs.count == 0 && s.role == .Open):
		queue(s, first, {kind = .Fill, watch = id, owed = true, lo = lo, hi = hi, peer = true}, {kind = .Synced, watch = id, lo = lo, hi = hi, settled = settled, peer = true})
	case:
		recon_finish(&recon, lo, hi, theirs)
	}
}

// The most a window may be limited to, and be hurried: what a client shows at once is no more.
HURRY_LIMIT :: 1024

// Queues tasks after all others; or, of a watch hurried, in `first`, which is done before them, and before the rest of
// one of them under way, which goes on after: in its own order, so that what a watch hurried is owed goes before what
// is said once it has been. A Fill is not queued where one still to come will send all of its range, as it is when it
// is sent (fill_covers): comparing a range over and over, or being asked for it over and over, while what was found to
// be lacking is still on its way, would queue it over and over. That one goes before whatever is queued now, after it,
// in its queue, so what is said of a watch after this is still said after those rows. (It may be owed to another
// watch, or none: then the watch is only compared again, if it is, and found to lack nothing more than is queued.)
@(private)
queue :: proc(s: ^Session, first: bool, tasks: ..Task) {
	list := &s.first if first else &s.tasks
	for t in tasks {
		if t.kind == .Fill && fill_covers(s, t.lo, t.hi, first) {
			continue
		}
		at := len(list)
		append(list, t)
		if t.peer {
			s.peer_tasks += 1
		}
		#partial switch t.kind {
		case .Row:
			s.queued[int(first)][t.row] = {first, at}
		case .Fill:
			fill_listed(s, first, at)
		}
	}
}

// A Fill was put in its queue at `at`: it is one of those still to come, in `fills` and in the index. Only once it is
// in its place: the index may be made again here (fill_index), from `fills`, and would take a place not yet filled for
// one done, and pass over it from then on (fills_pending).
@(private)
fill_listed :: proc(s: ^Session, first: bool, at: int) {
	t := (s.first if first else s.tasks)[at]
	append(&s.fills[int(first)], at)
	fill_index_put(s, first, at, t.lo, t.hi)
}

// Where a task was queued: believed only while the task there is still to be done, and is the one it was. So what a
// step undone took back is not believed, nor what was done since.
@(private)
Queued :: struct {
	first: bool,
	at:    int,
}

@(private)
queued_task :: proc(s: ^Session, q: Queued) -> ^Task {
	list, head := s.tasks[:], s.task_head
	if q.first {
		list, head = s.first[:], s.first_head
	}
	return &list[q.at] if q.at >= head && q.at < len(list) else nil
}

// Compares afresh what a watch covers, but what a Fill still to come for it will send as it is then, to its end: that
// need not be, as comparing it while it is still on its way would only find it lacking, and queue it again. What says
// the watch is level is queued after that Fill already. (A Fill for another watch says nothing of this one, nor is
// what says this one is level queued after it.)
@(private)
recon_unfilled :: proc(s: ^Session, w: ^Watch) {
	n := s.node
	hi := w.hi
	for which in 0 ..< 2 {
		for at in fills_pending(s, which == 1) {
			t := queued_task(s, {which == 1, at})
			if t != nil && t.kind == .Fill && t.owed && t.watch == w.id && key_less(t.lo, hi) && !key_less(t.hi, w.hi) {
				hi = t.lo if key_less(w.lo, t.lo) else w.lo
			}
		}
	}
	if key_less(w.lo, hi) {
		w.compare = recon_start(s, w.id, w.lo, hi, {count = 1}, store_range(&n.store, w.lo, hi))
	}
}

// Whether a Row task still to come will send this row whole, as it is when it is sent, whoever asked: then it is not
// queued again, as being asked for it over and over, while it is still on its way, would have it queued over and over.
// One begun has sent some of it as it was then, and is not counted on for the rest. Of what goes first, only what goes
// first counts: what goes after it would come after what says a window is level; and none that goes before what says a
// window begins again (restart_pending). (What a Fill still to come will send is a range: see fill_covers.)
@(private)
row_queued :: proc(s: ^Session, row: Id, first: bool) -> bool {
	barrier := restart_pending(s)
	for which in ([]bool{true, false} if !first else []bool{true}) {
		if q, ok := s.queued[int(which)][row]; ok && (barrier < 0 || (!q.first && q.at > barrier)) {
			if t := queued_task(s, q); t != nil && t.kind == .Row && t.row == row && t.lo == {} {
				return true
			}
		}
	}
	return false
}

// Sends a row whole, unless a Row task still to come will.
@(private)
push_row :: proc(s: ^Session, row: Id, first: bool, peer := false) {
	if !row_queued(s, row, first) {
		queue(s, first, {kind = .Row, row = row, peer = peer})
	}
}

// Where in `tasks` the last Synced that says a window begins again is, while it is still to be said; else -1. Until it
// is, what goes before it, everything in `first` and what is before it in `tasks`, is no part of what that window is
// shown after it, which begins with nothing: nothing queued since may count on that to send what it would. (Only resync
// says a window begins again, all of a client's windows at once.)
@(private)
restart_pending :: proc(s: ^Session) -> int {
	r := s.restart_at
	return r if r >= s.task_head && r < len(s.tasks) && s.tasks[r].kind == .Synced && s.tasks[r].restart else -1
}

// A Synced that says a window begins again was put in `tasks` at `at`: the Fills of the index, all before it, count for
// nothing queued after (restart_pending), and are let go of; by the time it is said, they are done. So, while it is
// still to be said, the index holds only Fills queued after it (and in `first`, which fill_covers passes over): the
// index made again (fill_index) passes over those before it too.
@(private)
restart_begun :: proc(s: ^Session, at: int) {
	s.restart_at = at
	if s.fill_ready {
		for &t in s.fill_index {
			if avl.len(&t) > 0 {
				avl.destroy(&t, false)
				s.fill_gen += 1 // a step undone puts them back
			}
		}
	}
}

// What says a window begins again, and the Fill after it that says the window over. Not through queue, which would find
// what was queued before to send it: that goes before what says the window begins again, and is no part of what it is
// shown after. But it is one of the Fills still to come, after it, that what is asked for later may count on.
@(private)
queue_begun_again :: proc(s: ^Session, watch: u64, lo, hi: Key) {
	append(&s.tasks, Task{kind = .Synced, watch = watch, lo = lo, hi = hi, restart = true})
	restart_begun(s, len(s.tasks) - 1)
	append(&s.tasks, Task{kind = .Fill, watch = watch, owed = true, lo = lo, hi = hi})
	fill_listed(s, false, len(s.tasks) - 1)
}

// Where Fills were queued, of those not yet done: they are done in order, so those done are those before the first not.
@(private)
fills_pending :: proc(s: ^Session, first: bool) -> []int {
	fills, head := &s.fills[int(first)], &s.fills_head[int(first)]
	for head^ < len(fills) {
		if t := queued_task(s, {first, fills[head^]}); t != nil && t.kind == .Fill {
			break
		}
		head^ += 1
	}
	return fills[head^:]
}

// The Fills of a queue still to come, by where each begins, for whether one will send all of a range, however many there
// are. None in the index lies within another but the one under way, which has gone on from where it began: one that
// lies within one queued after it is let go of, since that is done after it, and one within one queued before it is not
// queued at all (queue). So of those that begin at or before a key, the one that begins last ends last, and one look
// finds whether any holds a range. What is done, or was taken back, is let go of as it is come upon. Kept beside
// `fills`, and made again from them where a step undone takes back one that another was let go of for.
@(private)
Fill_Entry :: struct {
	lo, hi: Key, // as queued
	at:     int, // in its queue
}

@(private)
fill_index :: proc(s: ^Session, first: bool) -> ^avl.Tree(Fill_Entry) {
	if !s.fill_ready {
		for &t in s.fill_index {
			avl.init_cmp(&t, proc(a, b: Fill_Entry) -> slice.Ordering {
				a, b := a, b
				if c := key_cmp(&a.lo, &b.lo); c != 0 {
					return .Less if c < 0 else .Greater
				}
				return slice.cmp(a.at, b.at)
			})
		}
		s.fill_ready = true
	}
	// Made again only of the queue looked at: the other's, when it is (so that looking at one costs what it holds).
	which := int(first)
	if s.fill_stale[which] {
		barrier := restart_pending(s)
		s.fill_stale[which] = false
		avl.destroy(&s.fill_index[which], false)
		for at in fills_pending(s, first) {
			if barrier >= 0 && (first || at <= barrier) {
				continue // before what says a window begins again: see restart_pending
			}
			if t := queued_task(s, {first, at}); t != nil && t.kind == .Fill {
				fill_index_put(s, first, at, t.lo, t.hi)
			}
		}
	}
	return &s.fill_index[which]
}

// An entry's Fill, if it is still to be done and is the one it was: as queued, or, under way, gone on from there.
@(private)
fill_entry_task :: proc(s: ^Session, first: bool, e: Fill_Entry, head: int) -> ^Task {
	t := queued_task(s, {first, e.at})
	if t == nil || t.kind != .Fill || t.hi != e.hi || (t.lo != e.lo && (e.at != head || key_less(t.lo, e.lo))) {
		return nil
	}
	return t
}

// Goes over the index from `lo`: back from the last that begins at or before it, or on from the first that begins at or
// after it. Through the tree's own ways: something is put where `lo` would be, at no place in a queue, and taken out
// again as soon as the way from it is had. Should that not be had, nothing is gone over: then no Fill is found to send
// a range, and one is queued that need not have been, but none is ever taken to send what it does not.
@(private)
fill_walk :: proc(tree: ^avl.Tree(Fill_Entry), lo: Key, after: bool) -> (it: avl.Iterator(Fill_Entry)) {
	at, _, err := avl.find_or_insert(tree, Fill_Entry{lo = lo, at = -1 if after else max(int)})
	if err != nil || at == nil {
		return
	}
	it = avl.iterator_from_pos(tree, at, .Forward if after else .Backward)
	_, _ = avl.iterator_next(&it)
	avl.iterator_remove(&it)
	return
}

// Whether a Fill still to come will send all of a range, as it is when it is sent. Of what goes first, only what goes
// first counts, as for a row.
@(private)
fill_covers :: proc(s: ^Session, lo, hi: Key, first: bool) -> bool {
	// Nor any that goes before what says a window begins again, while that is still to be said: in `first`, all of them.
	barrier := restart_pending(s)
	for which in ([]bool{true, false} if !first else []bool{true}) {
		if which && barrier >= 0 {
			continue
		}
		tree := fill_index(s, which)
		head := s.first_head if which else s.task_head
		list := s.first[:] if which else s.tasks[:]
		if head > barrier && head < len(list) && list[head].kind == .Fill && !key_less(lo, list[head].lo) && !key_less(list[head].hi, hi) {
			return true // the one under way, from as far as it has gone
		}
		it := fill_walk(tree, lo, after = false)
		for node in avl.iterator_next(&it) {
			e := node.value
			if fill_entry_task(s, which, e, head) == nil {
				avl.iterator_remove(&it) // done, or taken back
			} else if e.at != head {
				if !key_less(e.hi, hi) {
					return true
				}
				break // of those before it, none ends later
			}
		}
	}
	return false
}

// A Fill queued, as fill_covers found none to send all of it: of those that begin within it, those that end within it
// are let go of, being done before it.
@(private)
fill_index_put :: proc(s: ^Session, first: bool, at: int, lo, hi: Key) {
	tree := fill_index(s, first)
	head := s.first_head if first else s.task_head
	it := fill_walk(tree, lo, after = true)
	for node in avl.iterator_next(&it) {
		e := node.value
		if fill_entry_task(s, first, e, head) == nil {
			avl.iterator_remove(&it)
		} else if e.at != head && e.at != at { // nor this one, put in already if the index was made again from `fills`
			if key_less(hi, e.hi) {
				break // nor any after it
			}
			avl.iterator_remove(&it)
			s.fill_gen += 1
		}
	}
	// One left of a Fill taken back from the same place, beginning at the same key, is this one now.
	if node, inserted, _ := avl.find_or_insert(tree, Fill_Entry{lo, hi, at}); node != nil && !inserted {
		node.value.hi = hi
	}
}

// Lets go of what was done of a queue still being added to, once it is most of it: a queue drained a turn at a time
// while more is asked is seldom idle, and until it is, all it ever held is held, and what said where each task was.
// What is still to do moves to the front, and what says where it is (`queued`, `fills`, the index, `restart_at`) with it.
@(private)
tasks_compact :: proc(s: ^Session, first: bool) {
	list := &s.first if first else &s.tasks
	head := &s.first_head if first else &s.task_head
	if head^ < 64 || 2 * head^ < len(list) {
		return
	}
	n := head^
	copy(list[:], list[n:])
	resize(list, len(list) - n)
	head^ = 0
	fills, fills_head := &s.fills[int(first)], &s.fills_head[int(first)]
	kept := 0
	for at in fills[fills_head^:] {
		if at >= n {
			fills[kept] = at - n
			kept += 1
		}
	}
	resize(fills, kept)
	fills_head^ = 0
	s.fill_stale[int(first)] ||= s.fill_ready // the index says where each was: made again from `fills` (fill_index)
	if !first {
		s.restart_at = s.restart_at - n if s.restart_at >= n else -1
	}
	gone := make([dynamic]Id, context.temp_allocator)
	queued := &s.queued[int(first)] // its own, not the other queue's: so a compaction costs what its queue holds
	for row, &q in queued {
		tasks_compact_work += 1
		if q.at < n {
			append(&gone, row)
		} else {
			q.at -= n
		}
	}
	for row in gone {
		delete_key(queued, row)
	}
}

// What tasks_compact has looked at, ever, of this thread's sessions: so that a test counts its work, not its time.
@(private, thread_local)
tasks_compact_work: int

// A task is done, of whichever queue it was.
@(private)
task_done :: proc(s: ^Session) {
	if s.in_first {
		if s.first[s.first_head].peer {
			s.peer_tasks -= 1
		}
		s.first_head += 1
	} else {
		if s.tasks[s.task_head].peer {
			s.peer_tasks -= 1
		}
		s.task_head += 1
	}
}

// What is queued and yet to do, of both queues.
@(private)
tasks_pending :: proc(s: ^Session) -> int {
	return len(s.tasks) - s.task_head + len(s.first) - s.first_head
}

// Nothing is queued.
@(private)
tasks_idle :: proc(s: ^Session) -> bool {
	return s.task_head == len(s.tasks) && s.first_head == len(s.first)
}

@(private)
hurried :: proc(s: ^Session, id: u64) -> bool {
	return slice.contains(s.hurried[:], id)
}

@(private)
on_unwatch :: proc(s: ^Session, id: u64, kept: ^Interest = nil) {
	for w, i in s.watches {
		if w.id == id {
			unordered_remove(&s.watches, i)
			// What a relay was keeping of live text for it may have been of this watch, which is no more: it goes.
			// What still matters of it comes once sealed. Not for a watch only now asked for, which was none.
			live_owed_clear(s)
			break
		}
	}
	// What was queued for it is owed to it no longer: nor to what may come by its name.
	for which in 0 ..< 2 {
		for at in fills_pending(s, which == 1) {
			if t := queued_task(s, {which == 1, at}); t != nil && t.kind == .Fill && t.watch == id {
				t.owed = false
			}
		}
	}
	// What was hurried of it goes on first; what may replace it is not hurried for it.
	if i, found := slice.linear_search(s.hurried[:], id); found {
		ordered_remove(&s.hurried, i)
	}
	if (s.role == .Open && id != SHOWN) || s.node.keys == nil {
		for &it, i in s.node.interests {
			if it.session == s.id && it.watch.id == id {
				if &it != kept {
					interest_remove(s.node, i)
				}
				break
			}
		}
	}
}

@(private)
on_synced :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	id := read_varint(r)
	if id < INTEREST {
		// One becoming partial watches whole, whichever end dialled: the other does not, for it says it is not full.
		if !s.initiator && !n.becoming {
			// The dialler has compared everything and sent what this end lacked: this end is level too.
			flags := Synced_Flags(read_u8(r))
			_, _ = read_key(r), read_key(r)
			_, _ = read_varint(r), read_varint(r)
			compared := false
			for &w in s.watches {
				compared ||= w.data && w.id < INTEREST
			}
			if !r.bad && s.peer_full && flags.settled && compared {
				s.settled = true
				node_balance(n)
			}
			return
		}
		if id / ROOT == s.roots_gen && s.roots_due > 0 && slice.contains(s.roots[:], Scope(id % ROOT)) {
			flags := Synced_Flags(read_u8(r))
			if r.bad || flags.restart || !(flags.settled || flags.denied) {
				return
			}
			scope := Scope(id % ROOT)
			if flags.denied {
				// Not held there, and so not level there: never level, on this session, in what it holds keys for.
				for x, i in s.roots {
					if x == scope {
						ordered_remove(&s.roots, i)
						break
					}
				}
			}
			// Said again, as a peer that compares all it is watched for afresh says it, it is not one more brought
			// level: the others are still to be.
			if slice.contains(s.roots_level[:], scope) {
				return
			}
			append(&s.roots_level, scope)
			s.roots_due -= 1
			s.settled = s.roots_due == 0
			node_balance(n)
		}
		return
	}
	flags := Synced_Flags(read_u8(r))
	lo, hi := read_key(r), read_key(r)
	before, after := read_count31(r), read_count31(r)
	if r.bad || !interest_asked(s, id, lo, hi, flags) {
		return // nobody else's to say: not believed, nor passed on
	}
	if !flags.denied {
		interest_bound(s, id, lo, hi, before, after)
	}
	for x, i in s.owed {
		if x == id {
			unordered_remove(&s.owed, i)
			interest_settled(n, id)
			break
		}
	}
}

// Whether a client has gone on from a watch of its own, as it does a page at a time: on below, with a page that ends where
// this one begins, and above, with one that begins where this one ends. A window is not cut short on a side it has gone
// on from, by what anyone says: what lay between would be in neither page.
@(private)
extended :: proc(s: ^Session, w: Watch) -> (below, above: bool) {
	for x in s.watches {
		if x.id != w.id && x.data && key_scope(x.lo) == key_scope(w.lo) {
			below ||= x.hi == w.lo
			above ||= x.lo == w.hi
		}
	}
	return
}

// Whether a peer's report of a limited window is backed by the relay, covers the whole asked range, matches the already
// bounded range (for a peer asked with limit == 0), or is confirmed by at least the asked number of rows held locally.
@(private)
report_confirmed :: proc(n: ^Node, it: ^Interest, r: Report, repeated: bool) -> bool {
	if r.relay || repeated || it.asked_limit == 0 || (r.lo == it.asked_lo && r.hi == it.asked_hi) || (it.limit == 0 && r.lo == it.watch.lo && r.hi == it.watch.hi) {
		return true
	}
	return store_range(&n.store, r.lo, r.hi).count >= int(it.asked_limit)
}

// The span confirmed by reports: relay reports when any exist, otherwise the widest confirmed narrowed span
// (falling back to un-narrowed reports if none narrowed).
@(private)
interest_span :: proc(it: ^Interest) -> (lo, hi: Key, ok: bool) {
	if len(it.reports) == 0 {
		return
	}
	has_relay, has_narrow := false, false
	for r in it.reports {
		has_relay ||= r.relay
		has_narrow ||= r.lo != it.asked_lo || r.hi != it.asked_hi
	}
	for r in it.reports {
		if has_relay {
			if !r.relay {
				continue
			}
		} else if has_narrow && r.lo == it.asked_lo && r.hi == it.asked_hi {
			continue
		}
		if !ok {
			lo, hi, ok = r.lo, r.hi, true
		} else {
			if key_less(r.lo, lo) {
				lo = r.lo
			}
			if key_less(hi, r.hi) {
				hi = r.hi
			}
		}
	}
	return
}

// Applies confirmed peer reports to a client's watch: narrowing or widening a limited watch to the relay's or widest
// confirmed bound (clamped to the watch's initial local bound), queuing Fill for any newly exposed strip on widening,
// locking `it.limit` once no upstreams remain owed (`final`), and updating what lies beyond it.
@(private)
interest_apply :: proc(n: ^Node, it: ^Interest, to: ^Session, w: ^Watch, final: bool) {
	if it.limit > 0 {
		if lo, hi, ok := interest_span(it); ok {
			if key_less(lo, it.base_lo) {
				lo = it.base_lo
			}
			if key_less(it.base_hi, hi) {
				hi = it.base_hi
			}
			below, above := extended(to, w^)
			new_lo := lo if !below else w.lo
			new_hi := hi if !above else w.hi
			if key_less(new_lo, new_hi) {
				old_lo, old_hi := w.lo, w.hi
				w.lo, w.hi = new_lo, new_hi
				if key_less(w.lo, old_lo) {
					queue(to, false, {kind = .Fill, watch = w.id, owed = true, lo = w.lo, hi = old_lo})
				}
				if key_less(old_hi, w.hi) {
					queue(to, false, {kind = .Fill, watch = w.id, owed = true, lo = old_hi, hi = w.hi})
				}
				if final {
					it.watch.lo, it.watch.hi, it.limit = w.lo, w.hi, 0
				}
			}
		}
	}
	interest_beyond(n, it, w)
}

// A full replica has said what a client's window spans and what lies beyond it. A watch asked without a limit is never
// narrowed below what was asked; a limited one requires the relay or local rows to confirm any narrowing, applying the
// relay's or widest confirmed bound on each report (and locking it only once every owed replica has answered).
@(private)
interest_bound :: proc(s: ^Session, id: u64, lo, hi: Key, before, after: int) {
	n := s.node
	for &it in n.interests {
		if it.id != id || !it.watch.data {
			continue
		}
		to := node_session(n, it.session)
		if to == nil {
			return
		}
		// Asked without a limit, no peer may narrow or shift the range. Asked with one, only the moving edge may move
		// inward, within the range asked for.
		if it.asked_limit == 0 {
			if lo != it.asked_lo || hi != it.asked_hi {
				return
			}
		} else if it.back {
			if hi != it.asked_hi || key_less(lo, it.asked_lo) {
				return
			}
		} else {
			if lo != it.asked_lo || key_less(it.asked_hi, hi) {
				return
			}
		}
		// Whatever it says, a window closes only to where it meets what was said: if that would leave nothing, it says
		// nothing of this window, and is not believed.
		for w in to.watches {
			if w.id == it.watch.id && w.data {
				meet_lo := lo if key_less(w.lo, lo) else w.lo
				meet_hi := hi if key_less(hi, w.hi) else w.hi
				if !key_less(meet_lo, meet_hi) {
					return
				}
			}
		}
		mine: ^Report
		for &r in it.reports {
			if r.session == s.id {
				mine = &r
			}
		}
		// Once a peer has reported its span, it does not narrow or shift that span on later count updates. A peer asked
		// after the window was already bounded was asked without a limit, and must match that bound.
		if mine != nil && (lo != mine.lo || hi != mine.hi) {
			return
		}
		if mine == nil && it.limit == 0 && (lo != it.watch.lo || hi != it.watch.hi) {
			return
		}
		said := Report{s.id, s.peer_relay, lo, hi, before, after}
		if !report_confirmed(n, &it, said, mine != nil) {
			return
		}
		// On a side its client has gone on from, a window is not cut short: an answer of less than it, to its asking with
		// a limit, is not taken for it, and it is asked for again, once, whole, as a range; and any other of less than it,
		// which nobody asked as it was asked would say, is not believed.
		for w in to.watches {
			if w.id != it.watch.id || !w.data {
				continue
			}
			below, above := extended(to, w)
			if (below && key_less(w.lo, lo)) || (above && key_less(hi, w.hi)) {
				if it.asked_limit > 0 && slice.contains(s.owed[:], id) {
					it.watch.lo, it.watch.hi, it.limit = w.lo, w.hi, 0
					interest_renew(n, &it)
					append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi}) // not settled
				}
				return
			}
		}
		if mine == nil {
			append(&it.reports, Report{session = s.id})
			mine = &it.reports[len(it.reports) - 1]
		}
		mine^ = said
		owed_here := slice.contains(s.owed[:], id)
		still_waiting := it.waiting - (1 if owed_here else 0)
		if owed_here && still_waiting == 0 {
			return // on_synced calls interest_settled immediately next, applying with final = true
		}
		for &w in to.watches {
			if w.id != it.watch.id || !w.data {
				continue
			}
			was := w
			interest_apply(n, &it, to, &w, final = still_waiting == 0)
			// If nothing visible changed (including ignored count updates from a read-only or non-relay peer), say nothing again.
			unchanged := w.lo == was.lo && w.hi == was.hi && w.far == was.far && w.far_before == was.far_before && w.far_after == was.far_after
			ready := w.settled if still_waiting == 0 else w.level
			if ready && !unchanged {
				append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = w.settled && still_waiting == 0})
			}
		}
	}
}

// What lies beyond a window, from all that has been reported of it. Relay reports win when present; otherwise only peers
// holding Write in the scope contribute counts (combined by max), with read-only peers' counts ignored. Always clamped
// to list edges and local rows.
@(private)
interest_beyond :: proc(n: ^Node, it: ^Interest, w: ^Watch) {
	w.far, w.far_before, w.far_after = false, 0, 0
	if len(it.reports) == 0 {
		return
	}
	scope := key_scope(w.lo)
	list := key_list(w.lo)
	local_before := store_range(&n.store, list_lo(list), w.lo).count
	local_after := store_range(&n.store, w.hi, list_hi(list)).count
	has_relay := false
	for r in it.reports {
		has_relay ||= r.relay
	}
	for r in it.reports {
		if has_relay {
			if !r.relay {
				continue
			}
		} else {
			peer := node_session(n, r.session)
			if peer == nil || .Write not_in session_rights(peer, scope) {
				continue
			}
		}
		// Of what it said lay beyond, what the window shows is not; and what lies between is.
		before := r.before - store_range(&n.store, w.lo, r.lo).count if key_less(w.lo, r.lo) else r.before + store_range(&n.store, r.lo, w.lo).count
		after := r.after - store_range(&n.store, r.hi, w.hi).count if key_less(r.hi, w.hi) else r.after + store_range(&n.store, w.hi, r.hi).count
		w.far = true
		w.far_before = max(w.far_before, before)
		w.far_after = max(w.far_after, after)
	}
	if !w.far {
		return
	}
	w.far_before = 0 if !key_less(list_lo(list), w.lo) else max(w.far_before, local_before)
	w.far_after = 0 if !key_less(w.hi, list_hi(list)) else max(w.far_after, local_after)
}

// Entries of the list before and after a watched range.
@(private)
watch_beyond :: proc(n: ^Node, w: ^Watch) -> (before, after: int) {
	if w.far {
		return w.far_before, w.far_after
	}
	list := key_list(w.lo)
	return store_range(&n.store, list_lo(list), w.lo).count, store_range(&n.store, w.hi, list_hi(list)).count
}

// A local client's window of limited size, while a full replica asked to bound it has yet to answer, is what is held:
// and what is held may be growing fast, as while this replica is brought level, and would carry the window, and all
// that the client is sent, far past its size. So, once per burst, one twice its size is bounded again, as when it was
// asked for, and the client told, as it is when a full replica answers. Not otherwise: one that has an answer, or
// waits for none, grows with its list.
@(private)
bound_windows :: proc(s: ^Session) {
	n := s.node
	if s.role != .Open {
		return
	}
	missed := store_misses(&n.store)
	bounds, moved := windows_bounded(s, level = true)
	if store_misses(&n.store) != missed {
		return // read before anything is done: to be done again
	}
	for &w, i in s.watches {
		if moved[i] {
			w.lo, w.hi = bounds[i][0], bounds[i][1]
			// Not settled: it waits for an answer, though what it was said before may not have been told it yet.
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi})
		}
	}
}

// Where a local client's windows of limited size, waiting for an answer, would be bounded again, if they span more
// than twice their size (and, with `level`, only those level with it): read, not changed.
@(private)
windows_bounded :: proc(s: ^Session, level: bool) -> (bounds: [][2]Key, moved: []bool) {
	n := s.node
	bounds = make([][2]Key, len(s.watches), context.temp_allocator)
	moved = make([]bool, len(s.watches), context.temp_allocator)
	if s.role != .Open {
		return
	}
	for &it in n.interests {
		if it.session != s.id || !it.watch.data || it.limit == 0 || it.waiting == 0 || len(it.reports) > 0 {
			continue
		}
		for &w, i in s.watches {
			if w.id != it.watch.id || !w.data || (level && !w.level) {
				continue
			}
			below, above := extended(s, w)
			if below if it.back else above {
				break
			}
			from, to := tree_prefix(n, n.shelf, w.lo).count, tree_prefix(n, n.shelf, w.hi).count
			if u64(to - from) / 2 > it.limit {
				bounds[i] = {w.lo, w.hi}
				if it.back {
					bounds[i][0], moved[i] = tree_select(n, n.shelf, to - int(it.limit))
				} else {
					bounds[i][1], moved[i] = tree_select(n, n.shelf, from + int(it.limit))
				}
				moved[i] &&= key_less(bounds[i][0], bounds[i][1])
			}
			break
		}
	}
	return
}

// Once per burst of changes, however many there were.
@(private)
tell_counts :: proc(s: ^Session) {
	missed := store_misses(&s.node.store)
	beyond := make([][2]int, len(s.watches), context.temp_allocator)
	for &w, i in s.watches {
		if w.counts && w.level && !w.far && .Read in session_rights(s, key_scope(w.lo)) {
			beyond[i][0], beyond[i][1] = watch_beyond(s.node, &w)
		}
	}
	if store_misses(&s.node.store) != missed {
		return // read before anything is done: to be done again
	}
	for &w, i in s.watches {
		if !w.counts || !w.level || w.far || .Read not_in session_rights(s, key_scope(w.lo)) {
			continue
		}
		before, after := beyond[i][0], beyond[i][1]
		if before != w.before || after != w.after {
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = w.settled})
			w.before, w.after = before, after
		}
	}
}

// One fewer peer stands between a client's window and being settled.
@(private)
interest_settled :: proc(n: ^Node, id: u64) {
	for &it in n.interests {
		if it.id != id {
			continue
		}
		it.waiting -= 1
		to := node_session(n, it.session)
		if it.waiting > 0 || to == nil {
			return
		}
		for &w in to.watches {
			if w.id == it.watch.id && w.data {
				interest_apply(n, &it, to, &w, final = true)
			}
		}
		wanted_tell(n, &it)
		// Settled if a full replica has said so; otherwise none can be reached, and what is here is all there is, as
		// is said.
		for w in to.watches {
			if w.id == it.watch.id {
				append(&to.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = interest_sure(n, &it)})
			}
		}
	}
}

// Whether a peer may say how an interest stands: a full replica asked for its data, and still owing an answer or having
// answered before, of a range within the scope asked about.
@(private)
interest_asked :: proc(s: ^Session, id: u64, lo, hi: Key, flags: Synced_Flags) -> bool {
	if !s.peer_full || flags.restart || !(flags.settled || flags.denied) {
		return false
	}
	for &it in s.node.interests {
		if it.id != id {
			continue
		}
		if flags.denied {
			return slice.contains(s.owed[:], id)
		}
		// Of what was asked for, and some of it: whatever it says, the window closes only to where they meet.
		scope := key_scope(it.watch.lo)
		if !it.watch.data || !key_less(lo, hi) || key_scope(lo) != scope || key_less(scope_hi(scope), hi) {
			return false
		}
		meet_lo := lo if key_less(it.watch.lo, lo) else it.watch.lo
		meet_hi := hi if key_less(hi, it.watch.hi) else it.watch.hi
		if !key_less(meet_lo, meet_hi) {
			return false
		}
		if slice.contains(s.owed[:], id) {
			return true
		}
		for r in it.reports {
			if r.session == s.id {
				return true
			}
		}
		return false
	}
	return slice.contains(s.owed[:], id) // one let go of since, whose debt is still to be cleared
}

// Whether another full replica has confirmed what an interest asks for, and every one asked has answered; or it asks for
// nothing that only one could confirm. A full replica that reaches none, for its scope, is the one that confirms it.
@(private)
interest_sure :: proc(n: ^Node, it: ^Interest) -> bool {
	if it.waiting > 0 {
		return false
	}
	return !it.watch.data || len(it.reports) > 0 || (n.full && !node_fetches(n, key_scope(it.watch.lo)))
}

@(private)
range_has :: proc(w: ^Watch, key: Key) -> bool {
	key := key
	return key_cmp(&w.lo, &key) <= 0 && key_cmp(&key, &w.hi) < 0
}

// ---------------------------------------------------------------- reconciling

@(private)
Part :: enum u8 {
	Skip  = 0,
	Print = 1, // count, fingerprint
	List  = 2, // every key in the part, each with half a fingerprint
}

@(private)
Recon_Writer :: struct {
	s:     ^Session,
	id:    u64, // as it is called
	watch: u64, // of the owner, the watch it compares
	owner: bool, // this end answers the watch
	buf:   [dynamic]byte, // temporary
	skip:  Key, // pending skip, up to here
	skips: bool,
}

@(private)
recon_begin :: proc(s: ^Session, id: u64, owner: bool, lo: Key) -> (w: Recon_Writer) {
	w.s, w.id, w.owner = s, id, owner
	w.buf = make([dynamic]byte, context.temp_allocator)
	write_varint(&w.buf, id << 1 | (1 if owner else 0))
	write_key(&w.buf, lo)
	return
}

// Adjacent skips merge, and trailing ones are implied.
@(private)
recon_part :: proc(w: ^Recon_Writer, hi: Key, part: Part) {
	if part == .Skip {
		w.skip, w.skips = hi, true
		return
	}
	if w.skips {
		write_key(&w.buf, w.skip)
		write_u8(&w.buf, u8(Part.Skip))
		w.skips = false
	}
	write_key(&w.buf, hi)
	write_u8(&w.buf, u8(part))
}

@(private)
recon_print :: proc(w: ^Recon_Writer, hi: Key, sum: Sum) {
	recon_part(w, hi, .Print)
	write_varint(&w.buf, u64(sum.count))
	write_pair(&w.buf, sum.print)
}

@(private)
recon_end :: proc(w: ^Recon_Writer) {
	// No more owed replies than a peer may have watches, each with a comparison of it under way: a watcher that asks
	// and asks, and never replies, would have them grow without end, and each reply gone over them.
	if w.owner && len(w.s.said_names) - len(w.s.heard_names) >= MAX_INTERESTS {
		session_fail(w.s, .Malformed)
		return
	}
	cells_close(w.s)
	at := frame_begin(&w.s.out, .Recon)
	append(&w.s.out, ..w.buf[:])
	frame_end(&w.s.out, at)
	if w.owner {
		append(&w.s.said_names, w.id) // which the watcher always replies to
	}
}

// Describes a range where the sides may differ: by listing it, or by fingerprints of its sixteenths.
@(private)
recon_describe :: proc(w: ^Recon_Writer, lo, hi: Key, mine: Sum) {
	n := w.s.node
	if mine.count <= LIST_MAX {
		recon_part(w, hi, .List)
		write_varint(&w.buf, u64(mine.count))
		scan := tree_scan(n, n.shelf, lo, hi)
		prev: Key
		for leaf in tree_next(&scan) {
			write_key_delta(&w.buf, prev, leaf.key)
			write_u64(&w.buf, leaf.val[0])
			prev = leaf.key
		}
		return
	}
	first := tree_prefix(n, n.shelf, lo).count
	from := lo
	for i in 1 ..= FANOUT {
		to := hi
		if i < FANOUT {
			to, _ = tree_select(n, n.shelf, first + mine.count * i / FANOUT)
		}
		recon_print(w, to, store_range(&n.store, from, to))
		from = to
	}
}

// Opens the comparison of a watched range, from the side that owns the data. What it is called, for the watch to keep.
@(private)
recon_start :: proc(s: ^Session, watch: u64, lo, hi: Key, theirs: Sum, mine: Sum) -> (name: u64) {
	w := recon_prepare(s, watch, lo, hi, theirs, mine)
	recon_finish(&w, lo, hi, theirs)
	return w.id
}

// What recon_start reads, read; recon_finish does what it does. A comparison is called by a name of its own, not the
// watch's, which the watcher's replies say again: so that one begun again, as a watch is asked for again, is not taken
// to be answered by what was said of the one before, still on its way (see on_recon). The watch keeps the name.
@(private)
recon_prepare :: proc(s: ^Session, watch: u64, lo, hi: Key, theirs: Sum, mine: Sum) -> (w: Recon_Writer) {
	s.compares += 1
	w = recon_begin(s, s.compares, true, lo)
	w.watch = watch
	if theirs.count != 0 {
		recon_describe(&w, lo, hi, mine)
	}
	return
}

@(private)
recon_finish :: proc(w: ^Recon_Writer, lo, hi: Key, theirs: Sum) {
	if theirs.count == 0 {
		// Nothing to compare, only to send.
		queue(w.s, w.owner && hurried(w.s, w.watch), {kind = .Fill, watch = w.watch, owed = w.owner, lo = lo, hi = hi, peer = true})
	}
	recon_end(w)
}

// The id's low bit says whether the sender owns the watched data (it answers a watch) or watches.
@(private)
on_recon :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	tag := read_varint(r)
	name, owner_sent := tag >> 1, tag & 1 == 1
	lo := read_key(r)
	scope := key_scope(lo)
	// A reply is had, whatever becomes of it: one owed no longer, though what it says may not be heeded. Only of a name
	// this end said and has yet to have a reply to: anything else is nobody's, and goes for nothing.
	if !r.bad && !owner_sent {
		said, heard := 0, 0
		for x in s.said_names {
			said += int(x == name)
		}
		for x in s.heard_names {
			heard += int(x == name)
		}
		if heard >= said {
			return
		}
		append(&s.heard_names, name)
	}
	if r.bad || .Read not_in session_rights(s, scope) {
		return
	}
	// A reply to this end's comparison is of the watch that compares by that name: none, if the watch was asked for
	// again since, or let go of, and then the reply is of what was asked before, and goes for nothing. (Of the other's,
	// what this end says is called as the other called it, and what it queues is owed to nothing.)
	id := name
	asked := lo // how far what is compared may go
	if !owner_sent {
		found := false
		for w in s.watches {
			if w.compare == name && name != 0 {
				id, found, asked = w.id, true, w.hi
			}
		}
		if !found {
			return
		}
	} else {
		// Of the other's, only what this end asked it for: of anything else it says nothing, but that it is level, as
		// it always replies, though the comparison may be of a watch let go of since. Nor of more than that, at the end.
		asked = asked_of(s, lo)
		if !key_less(lo, asked) {
			out := recon_begin(s, name, false, lo)
			recon_end(&out)
			return
		}
	}
	// What answers a watch hurried goes first, as all it asked for did.
	s.hurrying = !owner_sent && hurried(s, id)
	defer s.hurrying = false
	if r.pos == len(r.buf) && !owner_sent {
		// The watcher agrees with everything: all it asked for is queued before this. The comparison is over, and what
		// says so again is of nothing.
		for &w in s.watches {
			if w.id == id {
				queue(s, s.hurrying, {kind = .Synced, watch = id, lo = w.lo, hi = w.hi, settled = true, peer = true})
				w.compare = 0
			}
		}
		return
	}
	out := recon_begin(s, name, !owner_sent, lo)
	out.watch = id
	wants := want_begin(s)
	rest, rests: Key // parts put off until next time
	put_off := false
	for r.pos < len(r.buf) && !r.bad {
		hi := read_key(r)
		if !key_less(lo, hi) || key_less(scope_hi(scope), hi) {
			r.bad = true
			break
		}
		if key_less(asked, hi) {
			recon_pass(r) // beyond what this end asked for: said to be level
			recon_part(&out, hi, .Skip)
			lo = hi
			continue
		}
		// Put off too, the rest, while much is queued for the peer already: compared now, more would be.
		if len(out.buf) > RECON_FRAME || s.peer_tasks > TASKS_HELD {
			if !put_off {
				put_off = true
				rest = lo
			}
			if recon_pass(r) {
				rests = hi
			}
			lo = hi
			continue
		}
		switch Part(read_u8(r)) {
		case .Skip:
			recon_part(&out, hi, .Skip)
		case .Print:
			theirs: Sum
			theirs.count = read_count31(r)
			theirs.print = read_pair(r, Print)
			mine := store_range(&n.store, lo, hi)
			switch {
			case mine == theirs:
				recon_part(&out, hi, .Skip)
			case theirs.count == 0:
				push_range(s, lo, hi, id, !owner_sent)
				recon_part(&out, hi, .Skip)
			case theirs.count <= LIST_MAX && mine.count > LIST_MAX:
				// They can name theirs more cheaply than this side can narrow it down.
				recon_print(&out, hi, mine)
			case:
				recon_describe(&out, lo, hi, mine)
			}
		case .List:
			recon_compare(s, r, &wants, scope, lo, hi, id, !owner_sent)
			recon_part(&out, hi, .Skip)
		case:
			r.bad = true
		}
		lo = hi
	}
	if r.bad {
		return
	}
	if put_off && key_less(rest, rests) {
		recon_print(&out, rests, store_range(&n.store, rest, rests))
	}
	// Wants precede the reply, so that the reply's acceptance implies their answers.
	want_send(&wants)
	recon_end(&out)
}

// Where the data this end asked a peer for that holds `lo` ends, as far as it goes: `lo` itself if it asked for none.
// It asks a full replica for whole scopes, as roots; and of a relay, any peer, for what its clients watch, which a
// full replica is asked for the data of (see interest_send).
@(private)
asked_of :: proc(s: ^Session, lo: Key) -> Key {
	n := s.node
	hi := lo
	if slice.contains(s.roots[:], key_scope(lo)) {
		hi = scope_hi(key_scope(lo))
	}
	if !s.peer_full {
		return hi
	}
	for &it in n.interests {
		if it.watch.data && range_has(&it.watch, lo) && key_less(hi, it.watch.hi) && interest_concerns(n, it.session, s) {
			hi = it.watch.hi
		}
	}
	return hi
}

// Walks their list beside this side's range, sending what they lack and asking for what differs. What they lack is
// sent for the watch `id`, owed to it if this end answers it, as a range they hold nothing of is (see push_range).
@(private)
recon_compare :: proc(s: ^Session, r: ^Reader, wants: ^Wants, scope: Scope, lo, hi: Key, id: u64, owed: bool) {
	n := s.node
	count := read_count(r)
	scan := tree_scan(n, n.shelf, lo, hi)
	mine, have := tree_next(&scan)
	prev: Key
	gap := lo // what they did not name begins here: what this side has of it is one range to send, however much
	for _ in 0 ..< count {
		key := read_key_delta(r, prev)
		print := read_u64(r)
		if r.bad || key_less(key, lo) || !key_less(key, hi) || !key_less(prev, key) || row_scope(key_row(key)) != scope {
			r.bad = true
			return
		}
		prev = key
		lacks := false
		for have && key_cmp(&mine.key, &key) < 0 {
			lacks = true
			mine, have = tree_next(&scan)
		}
		if lacks {
			push_range(s, gap, key, id, owed)
		}
		gap = key_next(key)
		if have && mine.key == key {
			if mine.val[0] != print {
				want_row(wants, key_row(key))
			}
			mine, have = tree_next(&scan)
		} else if node_wants(n, key) {
			want_row(wants, key_row(key))
		}
	}
	if have {
		push_range(s, gap, hi, id, owed)
	}
}

// Sends a range the peer lacks, as it is when it is done, not now: so that what is queued for it is one task, however
// many rows it has, and none if a Fill still to come will send it, however often it is asked for (see queue). Owed to
// the peer's watch `watch`, if it is the one that answers it (see `Task`).
@(private)
push_range :: proc(s: ^Session, lo, hi: Key, watch: u64, owed: bool) {
	queue(s, s.hurrying, {kind = .Fill, watch = watch, owed = owed, lo = lo, hi = hi, peer = true})
}

// Whether a Fill sends a row it reaches: what the peer would keep. A full replica keeps everything; anyone else, what it
// watches, as it does when the row is sent: what it let go of meanwhile, it is not sent.
@(private)
fill_keeps :: proc(s: ^Session, key: Key) -> bool {
	return s.peer_full || watched(s, key)
}

@(private)
watched :: proc(s: ^Session, key: Key) -> bool {
	for &w in s.watches {
		if w.data && range_has(&w, key) {
			return true
		}
	}
	return false
}

// Steps over a part without acting on it. Whether there was anything in it to act on.
@(private)
recon_pass :: proc(r: ^Reader) -> bool {
	switch Part(read_u8(r)) {
	case .Skip:
		return false
	case .Print:
		_ = read_varint(r)
		_ = read_pair(r, Print)
	case .List:
		count := read_count(r)
		for _ in 0 ..< count {
			_ = read_key_delta(r, KEY_MIN)
			_ = read_u64(r)
			if r.bad {
				break
			}
		}
	case:
		r.bad = true
	}
	return true
}

@(private)
Wants :: struct {
	s:     ^Session,
	buf:   [dynamic]byte,
	count: int,
	final: bool,
}

@(private)
want_begin :: proc(s: ^Session, final := false) -> Wants {
	return {s = s, buf = make([dynamic]byte, context.temp_allocator), final = final}
}

// "Here is what I hold of this row: send the rest, and ask for what you lack."
@(private)
want_row :: proc(w: ^Wants, row: Id) {
	n := w.s.node
	if len(w.buf) > WANT_FRAME {
		want_send(w)
	}
	write_pair(&w.buf, row)
	scan := row_scan(&n.store, row)
	count := 0
	for _ in tree_next(&scan) {
		count += 1
		if count > WANT_HELD {
			break
		}
	}
	// Listed only while what waits to be sent stays short of OUT_HIGH: else asked for whole, at a few bytes, so that what
	// one frame has this end say is never much more than the frame, however many rows it names, or how often, or how
	// large they are. (What is listed is only what saves sending what this end holds already.)
	if count > WANT_HELD || len(w.s.out) - w.s.sent + len(w.buf) + count * CELL_LISTED > OUT_HIGH {
		count = 0
	}
	write_varint(&w.buf, u64(count))
	w.count += 1
	if count == 0 {
		return
	}
	scan = row_scan(&n.store, row)
	for leaf in tree_next(&scan) {
		c, _ := cell_unkey(leaf)
		write_u8(&w.buf, u8(c.kind))
		write_u8(&w.buf, u8(c.slot))
		write_stamp(&w.buf, c.stamp)
	}
}

@(private)
want_send :: proc(w: ^Wants) {
	if w.count == 0 {
		return
	}
	s := w.s
	cells_close(s)
	at := frame_begin(&s.out, .Want)
	write_u8(&s.out, 1 if w.final else 0)
	write_varint(&s.out, u64(w.count))
	append(&s.out, ..w.buf[:])
	frame_end(&s.out, at)
	clear(&w.buf)
	w.count = 0
}

@(private)
Held :: struct {
	kind:  Kind,
	slot:  Slot,
	stamp: Stamp,
}

@(private)
on_want :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	final := read_u8(r) == 1
	counter := want_begin(s, true)
	// What is asked for while a window is hurried may be what it is owed, which goes before it is said to be level:
	// and so first, which nothing is the worse for.
	first := len(s.hurried) > 0
	rows := read_count(r, 17)
	// A row named again in the same Want is said of once: else asking for one row over and over would have it queued,
	// and wanted back, over and over.
	named := make(map[Id]struct{}, context.temp_allocator)
	for _ in 0 ..< rows {
		row := read_pair(r, Id)
		held := make([]Held, read_count(r, 18), context.temp_allocator) // each a kind, a slot and a stamp
		for &h in held {
			h.kind = Kind(read_u8(r))
			h.slot = Slot(read_u8(r))
			h.stamp = read_stamp(r)
		}
		if r.bad {
			return
		}
		if .Read not_in session_rights(s, row_scope(row)) || row in named {
			continue
		}
		named[row] = {}
		if len(held) == 0 || s.peer_tasks >= TASKS_HELD {
			// Whole: once, while it is still to be sent; past TASKS_HELD, however many runs of it it lacks.
			push_row(s, row, first, peer = true)
		} else if !row_queued(s, row, first) { // else it will be sent whole
			keys := make([]Key, len(held), context.temp_allocator)
			for h, i in held {
				keys[i] = cell_key(row, h.slot, h.kind, h.stamp)
			}
			slice.sort_by(keys, proc(a, b: Key) -> bool {return key_less(a, b)})
			// What it lacks, as runs of cells: so that no more is queued than it said, whatever the row holds.
			scan := row_scan(&n.store, row)
			i := 0
			run: Task
			for leaf in tree_next(&scan) {
				for i < len(keys) && key_less(keys[i], leaf.key) {
					i += 1
				}
				if i < len(keys) && keys[i] == leaf.key {
					if run.kind == .Cell {
						queue(s, first, run)
						run = {}
					}
				} else if run.kind == .Cell {
					run.hi = leaf.key
				} else {
					run = {kind = .Cell, peer = true, row = row, lo = leaf.key, hi = leaf.key}
				}
			}
			if run.kind == .Cell {
				queue(s, first, run)
			}
		}
		if final {
			continue
		}
		for h in held {
			if store_news(&n.store, row, h.slot, h.kind, h.stamp) {
				want_row(&counter, row)
				break
			}
		}
	}
	want_send(&counter)
}

// ---------------------------------------------------------------- cells

@(private)
cells_open :: proc(s: ^Session) {
	if s.cells.start == 0 {
		s.seq_out += 1
		s.cells = {frame_begin(&s.out, .Cells), {}}
		write_varint(&s.out, s.seq_out)
	}
}

@(private)
cells_close :: proc(s: ^Session) {
	if s.cells.start != 0 {
		frame_end(&s.out, s.cells.start)
		s.cells = {}
	}
}

// Who wrote something, as a local client is told it.
@(private)
Author :: struct {
	device: Key32,
	as:     string, // owned; whom the device vouched for, or nothing if it was for its own
}

@(private)
author_tell :: proc(s: ^Session, number: u32, device: Key32, subject: []byte) {
	device := device
	cells_close(s)
	at := frame_begin(&s.out, .Author)
	write_varint(&s.out, u64(number))
	append(&s.out, ..device[:])
	write_bytes(&s.out, subject)
	frame_end(&s.out, at)
}

// The number a local client knows a cell's author by, told it first if need be.
@(private)
session_author :: proc(s: ^Session, c: ^Cell, by: By) -> (number: u32, ok: bool) {
	device, subject, vouched := cell_author(&s.node.roster, c, by) or_return
	a := Author{device, string(subject) if vouched else ""}
	known: bool
	if number, known = s.authors[a]; known {
		return number, true
	}
	a.as = strings.clone(a.as)
	s.next_author += 1 // none is this client's own
	number = s.next_author
	s.authors[a] = number
	author_tell(s, number, device, subject)
	return number, true
}

// Says who the client is, as others will see it.
@(private)
authors_tell :: proc(s: ^Session) {
	n := s.node
	if !s.wants_authors {
		return
	}
	mine := transmute([]byte)s.as
	if m := roster_member(&n.roster, n.keys.device); m != nil && len(mine) == 0 {
		mine = m.subject
	}
	author_tell(s, 0, n.keys.device, mine)
}

// Someone goes by another name: who wrote what is told afresh, with what they wrote.
@(private)
authors_renew :: proc(s: ^Session) {
	if s.wants_authors && s.ready {
		authors_clear(s)
		resync(s)
	}
}

@(private)
authors_clear :: proc(s: ^Session) {
	for a in s.authors {
		delete(a.as)
	}
	clear(&s.authors)
}

// For whom a local client writes or calls in a scope, if for another than this device belongs to; and whether it may.
@(private)
session_as :: proc(s: ^Session, scope: Scope, call := false) -> (as: []byte, ok: bool) {
	n := s.node
	info := roster_scope(&n.roster, scope)
	m := roster_member(&n.roster, n.keys.device) if n.keys != nil else nil
	if s.as == "" || info == nil || m == nil || s.as == string(m.subject) {
		return nil, true
	}
	// Where nobody could tell, nothing is said. Where they are told, it must be so.
	if !call && .Signed not_in info.flags {
		return nil, true
	}
	return transmute([]byte)s.as, .Vouch in member_rights(m, scope)
}

@(private)
emit_cell :: proc(s: ^Session, c: ^Cell) {
	n := s.node
	if .Read not_in session_rights(s, row_scope(c.row)) {
		// Not sent, so no acknowledgement to come is for the row as it now is.
		#reverse for u, i in s.unacked {
			if u.row == c.row {
				ordered_remove(&s.unacked, i)
			}
		}
		return
	}
	by: By
	if s.role == .Open && !cell_open(n.keys, &n.roster, c, &by if s.wants_authors else nil) {
		return
	}
	author, known := session_author(s, c, by)
	cells_open(s)
	at := len(s.out)
	write_cell(&s.out, c, c.row == s.cells.row)
	if known {
		s.out[at] |= 0x40
		write_varint(&s.out, u64(author))
	}
	s.cells.row = c.row
	if c.kind == .Place && len(n.typing) > 0 {
		for x in n.typing {
			if x.row == c.row {
				s.typing_due = true // moved, perhaps to where the session watches what is typed
				break
			}
		}
	}
	if node_tracks(n) && s.peer_full {
		if _, ok := tree_get(n, n.outbox, {c.row[0], c.row[1], 0, 0, 0}); ok {
			append(&s.unacked, Unacked{s.seq_out, c.row})
		}
	}
	if len(s.out) - s.cells.start > CELLS_FRAME {
		cells_close(s)
	}
}

@(private)
emit_row :: proc(s: ^Session, row: Id) {
	scan := row_scan(&s.node.store, row)
	for {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c := row_next(&s.node.store, &scan) or_break
		emit_cell(s, &c)
	}
	typing_owed(s, row)
}

// Sends a row's cells from `from`, or its first, to before `last`, as many as there is room for, one at least; and if
// it left off for want of room with a cell still to send, that cell, to go on from.
@(private)
emit_run :: proc(s: ^Session, row: Id, from, last: Key) -> (next: Key, more: bool) {
	first := Key{row[0], row[1], 0, 0, 0}
	scan := tree_scan(s.node, s.node.cells, from if key_less(first, from) else first, last)
	sent := false
	for leaf in tree_next(&scan) {
		if sent && len(s.out) - s.sent >= OUT_HIGH + s.bulk_more {
			return leaf.key, true
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		c, at := cell_unkey(leaf)
		c.body = log_bytes(&s.node.store, at.off, at.len)
		emit_cell(s, &c)
		sent = true
	}
	return
}

// Now that it holds the row, what is being typed in it, where it watches.
@(private)
typing_owed :: proc(s: ^Session, row: Id) {
	for x in s.node.typing {
		if x.row == row {
			s.typing_due = true
			break
		}
	}
}

@(private)
on_cells :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	// Each Cells is numbered after the one before, from 1: else an Ack, which says all up to its number, would say less than
	// was taken, or name what it refused twice, or what came before an Ack already said.
	seq := read_varint(r)
	if r.bad || seq <= s.seq_in {
		r.bad = true
		return
	}
	// What came before this frame is owed an acknowledgement as far as it is durable, or as far as a sync under way
	// reaches, whatever this frame adds after it: so held, before this moves seq_in and ack_at on. One durable already is
	// never given up for one that is not, which would be said only after the next sync, or never while every sync is
	// overtaken by more; and is acknowledged at the next output, however much more comes before it.
	if s.seq_in > s.acked_in {
		f := &n.flight
		durable := n.synced >= s.ack_at
		pending := f.log != 0 && s.ack_at <= f.log_upto
		held := s.ack_prior.seq > s.acked_in && n.synced >= s.ack_prior.at
		if durable || (pending && !held) {
			s.ack_prior = {s.seq_in, s.ack_at, len(s.refused), len(s.refused_cells)}
		}
	}
	cells := make([dynamic]Cell, context.temp_allocator)
	again: [dynamic]Key // of them, those held already; not in temporary memory, which merging gives back
	defer delete(again)
	row: Id
	refused := false // a local client's frame with a cell where it may not write: refused whole, as frames are taken
	for r.pos < len(r.buf) {
		c, ok := read_cell(r, row)
		if !ok {
			return
		}
		if s.role == .Open && len(c.body) > MAX_OPEN {
			r.bad = true
			return
		}
		if !stamp_timely(c.stamp, n.now) {
			// Nobody's fault for certain. Dialling again, until the clocks agree, sets it right.
			session_fail(s, .Clock)
			return
		}
		row = c.row
		if s.role == .Open {
			scope := row_scope(c.row)
			as, may := session_as(s, scope)
			if !refused && (!may || .Write not_in session_rights(s, scope) || !node_may_write(n, scope) || (c.kind == .Bundle && !bundle_body_valid(c.body)) || !cell_seal(n.keys, &n.roster, &c, 0, as)) {
				refused = true
			}
		} else if _, held := tree_get(&n.store, n.cells, cell_key(c.row, c.slot, c.kind, c.stamp)); held {
			append(&again, cell_key(c.row, c.slot, c.kind, c.stamp)) // the sender holds it: see node_revealed
			continue // whatever it says, it goes no further: most often, it came by two roads
		} else if !cell_welcome(s, c) {
			// Each row once a frame, and once a run of frames, but never across what an acknowledgement owed already says
			// (ack_prior): that one says it of its own frames, and this of these.
			if len(s.refused) == s.ack_prior.refused || s.refused[len(s.refused) - 1] != c.row {
				append(&s.refused, c.row)
			}
			if len(s.refused) > MAX_REFUSED {
				session_fail(s, .Denied)
				return
			}
			continue
		}
		append(&cells, c)
	}
	if refused {
		// A scope it may no longer write in, its right having ended as it wrote, or one it never could: a right in one
		// scope, not the client's. The frame is named in the Ack, by its sequence, and the session goes on, and so does
		// what it wrote elsewhere. (Error 2 is for a client that may do nothing at all.) Not by its rows, as a peer's
		// refused rows are: one taken before the right ended may have written them too, and is durable.
		append(&s.refused_cells, seq)
		if len(s.refused_cells) > MAX_REFUSED {
			// More than an Ack may say: ended, to be dialled again, by when the client has heard where it may write.
			session_fail(s, .Failed)
			return
		}
		s.seq_in = seq
		s.ack_at = store_tail(&n.store) // as durable as all that came before it
		return
	}
	if record_size(cells[:]) > MAX_RECORD {
		r.bad = true
		return
	}
	stale: [dynamic]Id // not in temporary memory, which merging gives back
	defer delete(stale)
	n.stale = &stale
	node_commit(n, cells[:], s, again[:])
	n.stale = nil
	if s.role == .Open {
		for c in cells {
			as, _ := session_as(s, row_scope(c.row))
			text_tidy(n, c, as)
		}
	}
	s.seq_in = seq
	s.ack_at = store_tail(&n.store)
	// The sender holds something older than this side does, and would not otherwise hear of it.
	slice.sort_by(stale[:], proc(a, b: Id) -> bool {return a[0] < b[0] || (a[0] == b[0] && a[1] < b[1])})
	for id in slice.unique(stale[:]) {
		push_row(s, id, false, peer = true) // once, however often a sender says what is older
	}
}

// A cell from a peer must have been allowed to exist. Forgeries, and cells from the far side of a
// revocation, are dropped without ceremony.
@(private)
cell_welcome :: proc(s: ^Session, c: Cell) -> bool {
	n := s.node
	scope := row_scope(c.row)
	info := roster_scope(&n.roster, scope)
	if info == nil {
		return false
	}
	if .Signed not_in info.flags && .Write not_in session_rights(s, scope) {
		return false
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	c := c
	cell_lawful(&n.roster, &c) or_return
	cell_authentic(&n.roster, &c) or_return
	// Where this node holds the key, garbage cannot win by claiming a late stamp,
	// and a bundle may absorb only pieces whose stamps its opened body really contains.
	if n.keys == nil {
		return true
	}
	cell_open(n.keys, &n.roster, &c) or_return
	return c.kind != .Bundle || bundle_body_valid(c.body)
}

@(private)
on_ack :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	seq := read_varint(r)
	refused := make([dynamic]Id, context.temp_allocator)
	for r.pos < len(r.buf) && !r.bad {
		append(&refused, read_pair(r, Id))
	}
	if r.bad {
		return
	}
	if seq > s.seq_out {
		r.bad = true // what was never sent cannot be durable
		return
	}
	if len(refused) == 0 {
		s.acked_out = max(s.acked_out, seq) // durable there, all of it
		node_level(s)
	} else {
		// Something was refused, killed there by what it holds, whenever: not level on this session under these
		// watches, whatever is acknowledged later. It stays a full replica, and is brought level whole again.
		s.refused_out = true
		s.level_at = 0
	}
	done := 0
	for done < len(s.unacked) && s.unacked[done].seq <= seq {
		done += 1
	}
	if done == 0 || ring_lost(&n.events, s.cursor, s.from) {
		remove_range(&s.unacked, 0, done)
		return // what was written since is not known
	}
	// A row refused, or written again since, stays until its latest version is acknowledged too.
	owed := make(map[Id]bool, context.temp_allocator)
	for row in refused {
		owed[row] = true
	}
	for v in s.unacked[done:] {
		owed[v.row] = true
	}
	// What fell off the ring since came from there, if anything did: it would not have gone back.
	for i := max(s.cursor, n.events.first); i < n.events.next; i += 1 {
		if c := ring_at(&n.events, i); c.origin != s.from { // what came from there does not go back
			owed[c.row] = true
		}
	}
	// Rows of which something is still to be sent: by a Row or a Cell task, or by a Fill that left off in the midst of one.
	tasked := make(map[Id]bool, context.temp_allocator)
	for list in ([][]Task{s.tasks[s.task_head:], s.first[s.first_head:]}) {
		for t in list {
			if t.kind == .Row || t.kind == .Cell || (t.kind == .Fill && t.at != {}) {
				tasked[t.row] = true
			}
		}
	}
	for u in s.unacked[:done] {
		switch {
		case u.row in owed:
		case u.row in tasked:
			// Something of it is still to be sent, which is acknowledged in its turn: unless, as of a cell killed since,
			// it sends nothing, and nothing would then say it is held. So it is offered again once all that is sent.
			if !slice.contains(s.reoffer[:], u.row) {
				append(&s.reoffer, u.row)
			}
		case:
			tree_delete(n, &n.outbox, {u.row[0], u.row[1], 0, 0, 0})
		}
	}
	remove_range(&s.unacked, 0, done)
}

// ---------------------------------------------------------------- live

LIVE_KIND :: 0x40

@(private)
Live :: struct {
	row:    Id,
	slot:   Slot,
	piece:  u64,
	offset: u64,
	stamp:  Stamp,
	body:   []byte,
}

@(private)
live_bind :: proc(l: ^Live) -> (b: [33]byte) {
	put_u64(b[0:], l.row[0])
	put_u64(b[8:], l.row[1])
	b[16] = byte(l.slot)
	put_u64(b[17:], l.piece)
	put_u64(b[25:], l.offset)
	return
}

@(private)
send_live :: proc(s: ^Session, l: ^Live, whole := false) -> bool {
	if s.narrowed {
		return true // dropped, as live text may be: nothing more is said to it until the roster taken is kept
	}
	if !whole && (len(s.out) - s.sent > OUT_LIVE || len(s.live_owed) > 0) {
		// No room now: what the node keeps of it is given once there is, and before what else is made then. A relay keeps
		// none of what is typed, which it cannot read: so it keeps the frame, as it came, for this peer alone, as far as
		// it may; past that, the piece itself will follow, once sealed.
		if s.node.keys != nil {
			return false
		}
		if len(s.live_owed) + len(l.body) + 64 > LIVE_OWED {
			live_owed_clear(s) // this, and what was kept before it, of no use without it: given up
			return true
		}
		at := frame_begin(&s.live_owed, .Live)
		write_pair(&s.live_owed, l.row)
		write_u8(&s.live_owed, u8(l.slot))
		write_u64(&s.live_owed, l.piece)
		write_varint(&s.live_owed, l.offset)
		write_stamp(&s.live_owed, l.stamp)
		append(&s.live_owed, ..l.body)
		frame_end(&s.live_owed, at)
		return true
	}
	cells_close(s)
	start := len(s.out)
	at := frame_begin(&s.out, .Live)
	write_pair(&s.out, l.row)
	write_u8(&s.out, u8(l.slot))
	write_u64(&s.out, l.piece)
	write_varint(&s.out, l.offset)
	write_stamp(&s.out, l.stamp)
	append(&s.out, ..l.body)
	frame_end(&s.out, at)
	if s.datagram != nil && !s.node.failed && s.datagram(s.datagram_data, s.out[start:]) {
		resize(&s.out, start)
	}
	return true
}

// A live frame that came by the lossy way.
session_datagram :: proc(s: ^Session, bytes: []byte) {
	r := Reader{buf = bytes}
	frame := read_bytes(&r)
	if s.ready && !session_held(s) && len(frame) > 0 && Message(frame[0]) == .Live && read_done(&r) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		live := Reader{buf = frame[1:]}
		// A step, where storage may answer "not yet": one that reads what is not at hand is dropped, as any live frame may be.
		t := store_begin(&s.node.store)
		on_live(s, &live)
		store_end(&s.node.store, &t, !store_missed(&s.node.store, &t))
	}
}

@(private)
on_live :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	l: Live
	l.row = read_pair(r, Id)
	l.slot = Slot(read_u8(r))
	l.piece = read_u64(r)
	l.offset = read_varint(r)
	l.stamp = read_stamp(r)
	l.body = read_take(r, len(r.buf) - r.pos)
	if r.bad {
		return
	}
	scope := row_scope(l.row)
	info := roster_scope(&n.roster, scope)
	if info == nil || l.offset > MAX_OPEN || len(l.body) > (MAX_LIVE_OPEN if s.role == .Open else MAX_LIVE) {
		return
	}
	signed := .Signed in info.flags
	missed := store_misses(&n.store)
	keys := keyring_scope(n.keys, scope) if n.keys != nil else nil
	sealed, open := l, l
	if s.role == .Open {
		if .Write not_in session_rights(s, scope) || !node_may_write(n, scope) {
			return
		}
		sealed.stamp = node_live_stamp(n)
		if !live_seal(n, keys, signed, &sealed) {
			return
		}
	} else {
		// Late is as good as never, and may be a replay. Freshness is judged against this node's
		// own wall clock, never n.clock, so a future-stamped cell in any scope cannot silence live text.
		if !stamp_timely(l.stamp, n.now) || l.stamp.time + LIVE_LATE < (max(n.now, LEAP_MS) - LEAP_MS) << 16 {
			return
		}
		if !signed && .Write not_in session_rights(s, scope) {
			return
		}
		// The same frame may arrive by two roads.
		for salt in n.recent {
			if salt == l.stamp.salt {
				return
			}
		}
		if !live_open(n, keys, signed, &open) {
			return
		}
	}
	places := row_places(&n.store, l.row)
	if store_misses(&n.store) != missed {
		return // read before anything is done: to be done again
	}
	if s.role != .Open {
		n.recent[n.recent_at] = l.stamp.salt
		n.recent_at = (n.recent_at + 1) % len(n.recent)
		if n.keys != nil {
			typing_keep(n, s, &open, false) // for this node's clients, who may not yet hold the row
		}
	} else {
		typing_keep(n, s, &l, true)
	}
	for to in n.sessions {
		if to == s || !to.ready || .Read not_in session_rights(to, scope) || !(live_watched(to, &places) || session_shows(to, l.row)) {
			continue
		}
		// What a full pipe cannot take now it is given whole once it can, as far as this node keeps it.
		if to.role == .Open {
			to.typing_due ||= !send_live(to, &open)
		} else if s.role == .Open || n.keys == nil {
			to.typing_due ||= !send_live(to, &sealed)
		}
	}
}

// Seals a live frame under its stamp and, in a signed scope, signs it, as a cell is.
@(private)
live_seal :: proc(n: ^Node, keys: ^Scope_Keys, signed: bool, l: ^Live) -> bool {
	if keys == nil || keys.epochs[len(keys.epochs) - 1] == {} {
		return false
	}
	bind := live_bind(l)
	iv := aead_nonce(l.stamp, l.slot, LIVE_KIND)
	w := make([dynamic]byte, context.temp_allocator)
	if signed {
		write_varint(&w, author_index(n.keys, &n.roster) or_return)
	}
	seal_append(&w, keys, &iv, bind[:], l.body)
	if signed {
		sign_append(&w, n.keys, live_signed(l, bind[:], w[:])) or_return
	}
	l.body = w[:]
	return true
}

// Checks a live frame as far as this node can, and opens it if it holds the key.
@(private)
live_open :: proc(n: ^Node, keys: ^Scope_Keys, signed: bool, l: ^Live) -> bool {
	bind := live_bind(l)
	body := l.body
	if signed {
		r := Reader{buf = body}
		author := read_varint(&r)
		// What is live is now: a right that has ended is none.
		if r.bad || len(body) - r.pos < SIGNATURE || author >= u64(len(n.roster.members)) {
			return false
		}
		if .Write not_in member_rights(&n.roster.members[author], row_scope(l.row)) {
			return false
		}
		rest := body[:len(body) - SIGNATURE]
		ed25519_verify(n.roster.members[author].signer, live_signed(l, bind[:], rest), body[len(rest):]) or_return
		body = rest[r.pos:]
	}
	if keys == nil {
		return n.keys == nil
	}
	// Only the key of the moment will do: what is live is now.
	r := Reader{buf = body}
	if last := len(keys.epochs) - 1; keys.epochs[last] == {} || read_u32(&r) != keys.ids[last] {
		return false
	}
	iv := aead_nonce(l.stamp, l.slot, LIVE_KIND)
	w := make([dynamic]byte, context.temp_allocator)
	open_append(&w, keys, &iv, bind[:], body) or_return
	l.body = w[:]
	return true
}

@(private)
live_signed :: proc(l: ^Live, bind, body: []byte) -> []byte {
	m := make([dynamic]byte, context.temp_allocator)
	append(&m, ..bind)
	write_u8(&m, LIVE_KIND)
	write_stamp(&m, l.stamp)
	append(&m, ..body)
	return m[:]
}

@(private)
session_shows :: proc(s: ^Session, row: Id) -> bool {
	q := &s.node.host.questions
	return s.role == .Open && q.shows != nil && q.shows(q.data, s, row)
}

// Says something in answer to a question.
session_post :: proc(s: ^Session, type: u8, payload: []byte) {
	cells_close(s)
	at := frame_begin(&s.out, Message(type))
	append(&s.out, ..payload)
	frame_end(&s.out, at)
}

// Has the whole of a row sent, before whatever is said after.
session_show :: proc(s: ^Session, row: Id) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	emit_row(s, row)
	cells_close(s)
	s.typing_due ||= len(s.node.typing) > 0
}

@(private)
SHOWN :: max(u64) // the window of an interest in what an answer shows

// Wants what is typed in a range of places streamed here, for what a client is shown in answers; and if this is a
// partial replica, perhaps what is there too.
session_wants :: proc(s: ^Session, lo, hi: Key, data := false) -> bool {
	return interest_add(s, {id = SHOWN, lo = lo, hi = hi, live = true, data = data}, 0, false) != nil
}

session_unwants :: proc(s: ^Session, lo, hi: Key, data := false) {
	for it, i in s.node.interests {
		w := it.watch
		if it.session == s.id && w.id == SHOWN && w.lo == lo && w.hi == hi && w.data == (data && s.node.keys != nil) {
			interest_remove(s.node, i)
			return
		}
	}
}

// Whether a session wants the data of a range shown; whether a full replica has confirmed it, and none has gone since;
// and, if not, whether one may yet.
session_wanted :: proc(s: ^Session, lo, hi: Key) -> (wanted, sure, pending: bool) {
	for &it in s.node.interests {
		if it.session == s.id && it.watch.id == SHOWN && it.watch.data && it.watch.lo == lo && it.watch.hi == hi {
			return true, interest_sure(s.node, &it), it.waiting > 0 || len(it.reports) > 0
		}
	}
	return false, false, false
}

// Whether what a full replica holds of a scope can be had here, by watching it: some session with one that may be sent
// it is ready.
node_fetches :: proc(n: ^Node, scope: Scope) -> bool {
	for s in n.sessions {
		if s.ready && s.role == .Peer && s.peer_full && !s.paused && .Read in session_rights(s, scope) {
			return true
		}
	}
	return false
}

@(private)
wanted_tell :: proc(n: ^Node, it: ^Interest) {
	if it.watch.id != SHOWN || !it.watch.data || n.host.questions.wanted == nil {
		return
	}
	if to := node_session(n, it.session); to != nil {
		n.host.questions.wanted(n.host.questions.data, to)
	}
}

// Whether some of what is wanted to be shown has yet to be confirmed by a full replica.
session_awaits :: proc(s: ^Session, at: Key) -> bool {
	for it in s.node.interests {
		if it.session == s.id && it.watch.id == SHOWN && it.watch.data && it.waiting > 0 && it.watch.lo == at {
			return true
		}
	}
	return false
}

@(private)
live_watched :: proc(s: ^Session, places: ^Places) -> bool {
	for &w in s.watches {
		if !w.live {
			continue
		}
		for k in places.keys[:places.count] {
			if range_has(&w, k) {
				return true
			}
		}
	}
	return false
}

// A piece being typed, as far as it has gone: by one of this node's clients, or by another device, as heard from a peer.
// A piece is a stream of operations from its start, and live frames from its middle are of no use to a reader that missed
// the start: so a reader whose watch comes once it has begun, as one does that only now looks, or whose watch has yet to
// reach the writer when typing begins, is given it from the start, and the rest as it comes; and so is a client of this
// node that is sent the row only after the piece began to come, as one is that begins to look at it now. What another
// device typed goes only to this node's clients: to a peer, only what this node's own clients typed, sealed afresh.
Typing :: struct {
	session: u32, // whence it came
	mine:    bool, // typed by a client of this node
	row:     Id,
	slot:    Slot,
	piece:   u64,
	ops:     [dynamic]byte,
	last:    u64, // when it was last typed in
}

// Keeps what was typed, from the start of its piece, as far as it goes on unbroken: a client's in the order it typed it,
// one piece at a time in each place; what peers send, piece by piece, by whichever road and in whatever order it comes.
@(private)
typing_keep :: proc(n: ^Node, s: ^Session, l: ^Live, mine: bool) {
	#reverse for &x, i in n.typing {
		if n.now >= x.last + TYPING_MS {
			delete(x.ops)
			unordered_remove(&n.typing, i)
		}
	}
	at := -1
	for x, i in n.typing {
		if x.mine == mine && x.row == l.row && x.slot == l.slot && (x.session == s.id if mine else x.piece == l.piece) {
			at = i
			break
		}
	}
	if at >= 0 && n.typing[at].piece != l.piece {
		clear(&n.typing[at].ops) // the client's next piece in the same place: the last was sealed
		n.typing[at].piece = l.piece
	}
	if at < 0 {
		if l.offset != 0 {
			return // begun before this node could see it
		}
		if len(n.typing) >= TYPING_KEPT {
			oldest := 0
			for x, i in n.typing {
				if x.last < n.typing[oldest].last {
					oldest = i
				}
			}
			delete(n.typing[oldest].ops)
			unordered_remove(&n.typing, oldest)
		}
		append(&n.typing, Typing{session = s.id, mine = mine, row = l.row, slot = l.slot, piece = l.piece})
		at = len(n.typing) - 1
	}
	x := &n.typing[at]
	have := u64(len(x.ops))
	if l.offset > TYPING_BYTES || u64(len(l.body)) > TYPING_BYTES - l.offset || (mine && l.offset > have) {
		delete(x.ops)
		unordered_remove(&n.typing, at) // what is kept would be too long, or not the piece from its start
		return
	}
	if l.offset <= have && l.offset + u64(len(l.body)) > have {
		append(&x.ops, ..l.body[have - l.offset:])
	}
	x.last = n.now // and what goes on from beyond the end, as a peer's frame may, waits for what comes between
}

// What is written puts an end to what was being typed there: a piece sealed is read whole from now on, a value written over
// the text, or the row gone, leaves nothing of it to show. By whichever road it is written, client or peer.
typing_committed :: proc(n: ^Node, cells: []Cell) {
	for c in cells {
		#partial switch c.kind {
		case .Grave, .Value:
			#reverse for &x, i in n.typing {
				if x.row == c.row && (c.kind == .Grave || x.slot == c.slot) {
					delete(x.ops)
					unordered_remove(&n.typing, i)
				}
			}
		case .Piece, .Bundle:
			kept := false
			for x in n.typing {
				kept ||= x.row == c.row && x.slot == c.slot
			}
			if !kept || n.keys == nil {
				continue
			}
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			open := c
			if !cell_open(n.keys, &n.roster, &open) {
				continue
			}
			// A piece names itself first; a bundle is of pieces, each a stamp, its name and its operations.
			if c.kind == .Piece {
				if len(open.body) >= 8 {
					typing_forget(n, c.row, c.slot, get_u64(open.body))
				}
			} else {
				r := Reader{buf = open.body, pos = clear_size(.Bundle, open.body)}
				for r.pos < len(r.buf) {
					_ = read_stamp(&r)
					piece := read_u64(&r)
					_ = read_bytes(&r)
					if r.bad {
						break
					}
					typing_forget(n, c.row, c.slot, piece)
				}
			}
		}
	}
}

@(private)
typing_forget :: proc(n: ^Node, row: Id, slot: Slot, piece: u64) {
	#reverse for &x, i in n.typing {
		if x.row == row && x.slot == slot && x.piece == piece {
			delete(x.ops)
			unordered_remove(&n.typing, i)
		}
	}
}

// Gives a session what is being typed by others where it watches live text, or in a row it is shown, from the start of
// each piece, whole however full its pipe: to a peer only what this node's own clients type, sealed afresh, as it would
// have been sent had it watched all along. Once the pipe has room (see live_give), whatever rows it has yet to be sent: a
// reader takes no live text for a row it does not hold, and is given it again once it is sent the row (see emit_row).
@(private)
typing_give :: proc(to: ^Session) {
	n := to.node
	if len(n.typing) == 0 || !to.ready {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for &x in n.typing {
		if x.session == to.id || len(x.ops) == 0 || n.now >= x.last + TYPING_MS || (to.role != .Open && !x.mine) || .Read not_in session_rights(to, row_scope(x.row)) {
			continue
		}
		places := row_places(&n.store, x.row)
		if !(live_watched(to, &places) || session_shows(to, x.row)) {
			continue
		}
		l := Live{row = x.row, slot = x.slot, piece = x.piece, body = x.ops[:]}
		if to.role == .Open {
			send_live(to, &l, true)
			continue
		}
		scope := row_scope(x.row)
		info := roster_scope(&n.roster, scope)
		if info == nil || !node_may_write(n, scope) {
			continue
		}
		l.stamp = node_live_stamp(n)
		if live_seal(n, keyring_scope(n.keys, scope) if n.keys != nil else nil, .Signed in info.flags, &l) {
			send_live(to, &l, true)
		}
	}
}

// ---------------------------------------------------------------- signalling

// Asks whichever relay can see the device to pass it a message only it and its peers can read.
node_signal :: proc(n: ^Node, to: Key32, plain: []byte) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if !signal_allowed(n, n.keys.device, to, .Plain) {
		return // which no relay would pass on, nor the other take
	}
	to := to
	for s in n.sessions {
		if !s.ready || !s.peer_relay || !slice.contains(s.online[:], to) {
			continue
		}
		stamp := node_stamp(n)
		bind: [64]byte
		copy(bind[:], n.keys.device[:])
		copy(bind[32:], to[:])
		iv := aead_nonce(stamp, 0, LIVE_KIND + 1)
		key, ok := signal_key(n.keys, to)
		if !ok {
			return
		}
		w := make([dynamic]byte, context.temp_allocator)
		write_stamp(&w, stamp)
		aead_append(&w, key, &iv, bind[:], plain)
		post(s, to, .Plain, w[:])
	}
}

// Whether two members may pass each other a signal of a kind: only where both hold a right in one scope, at least, that the
// kind needs. A link's packet (Link) carries calls (§13), which each must be able to make and answer: .Call, of both, in
// a scope they share. A plain signal (Plain) asks for a direct link between them, which carries whatever they share:
// any right, of both, in a scope they share. Members of the space who share nothing pass each other nothing, so that
// none can make another hold a link, or a session, or hear anything, for its asking (Neon 3: a member who might only
// read in a scope of its own reached another's host with both kinds).
@(require_results)
signal_allowed :: proc(n: ^Node, from, to: Key32, kind: Post) -> bool {
	for info in n.roster.scopes {
		a, b := device_rights(n, from, info.id), device_rights(n, to, info.id)
		switch kind {
		case .Link:
			if .Call in a && .Call in b {
				return true
			}
		case .Plain:
			if a != {} && b != {} {
				return true
			}
		}
	}
	return false
}

// Known to the two devices alone.
@(private)
signal_key :: proc(k: ^Keyring, other: Key32) -> (key: Key32, ok: bool) {
	shared := x25519_shared(k.secret, other) or_return
	return derive(shared, "zsp-signal"), true
}

@(private)
on_signal :: proc(s: ^Session, r: ^Reader) {
	n := s.node
	device := read_key32(r)
	rest := read_take(r, len(r.buf) - r.pos)
	if r.bad {
		return
	}
	if n.keys == nil {
		if len(rest) > MAX_SIGNAL || len(rest) == 0 || !signal_allowed(n, s.peer, device, Post(rest[0])) {
			return // larger than any signal there is, or one these two may not pass each other
		}
		for to in n.sessions {
			// What was committed before goes before: all of it, to everyone it goes to, or nothing yet. Whole frames,
			// whether the signal goes after them or not.
			if to.ready && to.peer == device && !to.narrowed {
				flushed := flush_changes(to)
				cells_close(to)
				if !flushed {
					return
				}
			}
		}
		for to in n.sessions {
			if to.ready && to.peer == device {
				if to.narrowed || session_backlog_beyond(to, len(rest) + 64, LINK_QUEUE) {
					continue // dropped, as a router would: what matters is sent again, and its sender slows
				}
				cells_close(to)
				at := frame_begin(&to.out, .Signal)
				append(&to.out, ..s.peer[:])
				append(&to.out, ..rest)
				frame_end(&to.out, at)
			}
		}
		return
	}
	// Of whatever kind, taken only from members, and only through a relay this device dialled.
	if m := roster_member(&n.roster, device); len(rest) == 0 || m == nil || !member_active(m) || !s.peer_relay {
		return
	}
	// And only of a kind the two may pass each other, whatever a relay passed on.
	if !signal_allowed(n, device, n.keys.device, Post(rest[0])) {
		return
	}
	switch Post(rest[0]) {
	case .Plain:
	case .Link:
		if n.host.link != nil {
			n.host.link(n.host.data, s.id, device, rest[1:])
		}
		return
	case:
		return // what an earlier version said, or a later one will
	}
	rest = rest[1:]
	sealed := Reader{buf = rest}
	stamp := read_stamp(&sealed)
	bind: [64]byte
	copy(bind[:], device[:])
	copy(bind[32:], n.keys.device[:])
	iv := aead_nonce(stamp, 0, LIVE_KIND + 1)
	w := make([dynamic]byte, context.temp_allocator)
	key, ok := signal_key(n.keys, device)
	if ok && !sealed.bad && n.host.signal != nil && aead_open(&w, key, &iv, bind[:], rest[sealed.pos:]) {
		n.host.signal(n.host.data, device, w[:])
	}
}

// Tells every device on a relay who else is there. The node does so itself, but when sessions are lost without
// its knowing, as while it slept. Each member once, however many sessions it has here: so a frame never holds more than
// the roster does, which is held to MAX_ROSTER, short of MAX_FRAME (and is not let past it, should it be otherwise).
presence_send :: proc(n: ^Node) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	members := members_active(n)
	// Who is here, each once however many sessions it has: made out once, for every peer told.
	here := make([dynamic]Key32, 0, len(members), context.temp_allocator)
	told := make(map[Key32]struct{}, len(members), context.temp_allocator)
	for s in n.sessions {
		if s.ready && s.role == .Peer && s.peer in members && s.peer not_in told {
			told[s.peer] = {}
			append(&here, s.peer)
		}
	}
	for to in n.sessions {
		if !to.ready || to.role != .Peer {
			continue
		}
		cells_close(to)
		at := frame_begin(&to.out, .Presence)
		for device in here {
			device := device
			if device == to.peer {
				continue
			}
			if len(to.out) - at + 32 > MAX_FRAME - 16 {
				break
			}
			append(&to.out, ..device[:])
		}
		frame_end(&to.out, at)
	}
}

// The devices the roster has as members, and not let go of: the only ones a relay speaks for.
@(private)
members_active :: proc(n: ^Node) -> map[Key32]struct{} {
	members := make(map[Key32]struct{}, len(n.roster.members), context.temp_allocator)
	for &m in n.roster.members {
		if member_active(&m) {
			members[m.device] = {}
		}
	}
	return members
}

// Who else a relay has: said only by a relay this device dialled (presence_send), and only of members. From any other
// peer it is a lie about who can be reached, and the session's fault, Malformed, as a frame of a kind its role never
// sends is. What a relay says of a device that is not a member, or of one twice, is passed over: so what is kept, told
// clients, and gone through again is never more than the roster's members, however long the frame, in a pass of its
// length.
@(private)
on_presence :: proc(s: ^Session, r: ^Reader) -> Fault {
	n := s.node
	if !s.peer_relay {
		return .Malformed
	}
	if (len(r.buf) - r.pos) % 32 != 0 {
		return .Malformed
	}
	members := members_active(n)
	seen := make(map[Key32]struct{}, context.temp_allocator)
	clear(&s.online)
	for r.pos < len(r.buf) {
		device := read_key32(r)
		if device in members && device not_in seen {
			seen[device] = {}
			append(&s.online, device)
		}
	}
	node_balance(n)
	reach_tell(n)
	if n.host.presence != nil {
		n.host.presence(n.host.data, s.online[:])
	}
	return .None
}

// While every other online device is linked directly, a relay has nothing to say that they do not
// say sooner, so it is asked to hush. It is still told everything, for those who are away.
@(private)
node_balance :: proc(n: ^Node) {
	if !n.full {
		return
	}
	for s in n.sessions {
		if !s.ready || !s.peer_relay || !s.initiator {
			continue
		}
		hush := s.settled && len(s.online) > 0
		for device in s.online {
			direct := false
			for d in n.sessions {
				direct ||= d.ready && d.peer == device && d.settled && d.peer_full
			}
			hush &&= direct
		}
		if hush && s.paused && s.hushed != n.roster.serial {
			hush = false // the roster has changed: there may be scopes here never yet compared
		}
		if hush == s.paused {
			continue
		}
		s.paused = hush
		if hush {
			s.hushed = n.roster.serial
			roots_drop(s)
			s.settled = true
		} else {
			roots_send(s, afresh = true)
		}
		for &it in n.interests {
			if interest_concerns(n, it.session, s) {
				if hush {
					send_unwatch(s, it.id)
				} else {
					interest_send(s, &it)
				}
			}
		}
		if hush {
			session_forget(s) // as though it had gone
		}
	}
}

// ---------------------------------------------------------------- producing

// Runs what is queued, `first` first, while the pipe has room. False if a step must wait for storage.
@(private)
run_tasks :: proc(s: ^Session) -> bool {
	for len(s.out) - s.sent < OUT_HIGH + s.bulk_more {
		go := true
		if s.first_head < len(s.first) {
			if !window_open(s, first = true) {
				break
			}
			// What goes first may go past a shut window, and what has changed may not. What says a window is level
			// is said only once what has changed is: a row moved, while the window was filled, from what was still to
			// be filled into what was, is in neither, and is sent whole only as a change while the window is not
			// level. So what has changed goes with it, as far as what goes first may; and if not all of it can, it
			// waits for room, with all after it.
			if s.first[s.first_head].kind == .Synced && s.cursor != s.node.events.next {
				if !flush_changes(s, OUT_HIGH + s.bulk_more, windowed = true, first = true) {
					return false
				}
				if s.cursor != s.node.events.next {
					break
				}
			}
			s.in_first = true
			go = unit_step(s, run_task, &s.first[s.first_head])
			s.in_first = false
		} else if s.task_head < len(s.tasks) {
			if !window_open(s) {
				break
			}
			go = unit_step(s, run_task, &s.tasks[s.task_head])
		} else {
			break
		}
		if !go {
			return false
		}
	}
	return true
}

@(private)
pump :: proc(s: ^Session) {
	n := s.node
	go := true
	// And a watch is hurried only until it is level.
	for i := len(s.hurried) - 1; i >= 0; i -= 1 {
		keep := false
		for w in s.watches {
			keep ||= w.id == s.hurried[i] && !w.level
		}
		if !keep {
			unordered_remove(&s.hurried, i)
		}
	}
	if s.recompare {
		go = flush_changes(s)
		if go && s.cursor == n.events.next && len(s.out) - s.sent < OUT_HIGH && window_open(s) {
			go = unit_step(s, proc(s: ^Session, _: ^Task) {session_recompare(s)})
			s.recompare &&= !go
		} else {
			go = false
		}
	}
	// What is being typed goes first, once the pipe has room: before more is made of what is not, which would fill it
	// again, so that live text waited for all of that. A client is given it now whatever rows it has yet to be sent: of
	// one it does not hold yet it takes none, and is given it again once the row is sent (see emit_row).
	given := len(s.out)
	live_give(s)
	// The rest may still be made as far as it would have been without it: live text overtakes it, and never takes its
	// place, however much is given at once, nor however often.
	s.bulk_more = max(len(s.out) - given, 0)
	defer s.bulk_more = 0
	// And while it waits for room, nothing more is made of the rest: what was made goes, and then it does.
	waits := s.typing_due || len(s.live_owed) > 0
	if go && !waits && (s.cursor != n.events.next || s.counts_due) {
		// Bounded before what has changed is sent, so that what falls outside is not.
		go = unit_step(s, proc(s: ^Session, _: ^Task) {bound_windows(s)})
		go = go && flush_changes(s, OUT_HIGH + s.bulk_more, windowed = true) && unit_step(s, proc(s: ^Session, _: ^Task) {tell_counts(s)})
		s.counts_due &&= !go
	}
	go = go && (waits || run_tasks(s))
	live_give(s) // and what came due as it was made: as a row it is typed in went
	if go && !waits && tasks_idle(s) && len(s.reoffer) > 0 {
		for row in s.reoffer {
			pending := false
			for u in s.unacked {
				pending ||= u.row == row
			}
			if _, kept := tree_get(n, n.outbox, {row[0], row[1], 0, 0, 0}); kept && !pending && node_tracks(n) {
				push_row(s, row, false) // where queue says it is, and once
			}
		}
		clear(&s.reoffer)
		go = run_tasks(s) // now, rather than when something else is next to say
	}
	// All is said only once what has changed is, too: not when flush_changes stopped for a full pipe or a shut window,
	// with more to say, nor while what has changed waits on live text, nor while what is offered again is still to go.
	// Said before, the peer would take it as level, and so would this end once that was acknowledged, what came to it
	// from others since still unsaid.
	if go && !waits && len(s.reoffer) == 0 && s.cursor == n.events.next && (s.initiator || n.becoming) && n.full && s.peer_full && s.settled && !s.told && len(s.roots) > 0 && tasks_idle(s) {
		s.told = true
		cells_close(s)
		at := frame_begin(&s.out, .Synced)
		append(&s.out, 0, 1, 0, 0, 0, 0)
		frame_end(&s.out, at)
		if roots_whole(s) && !s.refused_out {
			s.level_at = s.seq_out + 1
			node_level(s)
		}
	}
	tasks_compact(s, false)
	tasks_compact(s, true)
	if s.task_head == len(s.tasks) && len(s.tasks) > 0 {
		clear(&s.tasks)
		s.task_head = 0
		if cap(s.tasks) > 64 {
			shrink(&s.tasks)
		}
		clear(&s.fills[0])
		s.fills_head[0] = 0
		if s.fill_ready {
			avl.destroy(&s.fill_index[0], false)
		}
		// And what said where its tasks were, as soon as it is emptied, whatever the other holds: a queue drained a few
		// at a time, too few to be compacted, would otherwise keep a row for every task it ever held.
		clear(&s.queued[0])
		s.fill_stale[0] = false
		s.restart_at = -1
	}
	if s.first_head == len(s.first) && len(s.first) > 0 {
		clear(&s.first)
		s.first_head = 0
		if cap(s.first) > 64 {
			shrink(&s.first)
		}
		clear(&s.fills[1])
		s.fills_head[1] = 0
		if s.fill_ready {
			avl.destroy(&s.fill_index[1], false)
		}
		clear(&s.queued[1])
		s.fill_stale[1] = false
	}
	cells_close(s)
	if n.failed {
		// Nothing is acknowledged once storage has failed: what was written may be lost.
	} else if s.seq_in > s.acked_in && n.synced >= s.ack_at {
		at := frame_begin(&s.out, .Ack)
		write_varint(&s.out, s.seq_in)
		for row in s.refused {
			write_pair(&s.out, row)
		}
		for seq in s.refused_cells {
			write_varint(&s.out, seq) // to a local client, which has no refused rows
		}
		frame_end(&s.out, at)
		s.acked_in = s.seq_in
		clear(&s.refused)
		clear(&s.refused_cells)
		s.ack_prior = {}
	} else if p := s.ack_prior; p.seq > s.acked_in && n.synced >= p.at {
		at := frame_begin(&s.out, .Ack)
		write_varint(&s.out, p.seq)
		for row in s.refused[:p.refused] {
			write_pair(&s.out, row)
		}
		for seq in s.refused_cells[:p.cells] {
			write_varint(&s.out, seq)
		}
		frame_end(&s.out, at)
		s.acked_in = p.seq
		remove_range(&s.refused, 0, p.refused)
		remove_range(&s.refused_cells, 0, p.cells)
		s.ack_prior = {}
	}
	took_send(s)
}

// Sends what has changed since the session last heard. False if it stopped at something storage did not yet have.
@(private)
flush_changes :: proc(s: ^Session, high := OUT_HIGH, windowed := true, first := false) -> bool {
	n := s.node
	if s.narrowed {
		return true // nothing more is said to it until the roster taken is kept, and its changes are owed until then
	}
	// Whoever flushes, the counts are owed until pump has told them.
	s.counts_due ||= s.cursor != n.events.next
	if s.cursor < n.events.first && !s.missed && s.cursor >= n.events.known {
		// Nothing it missed would have been said: what came from its peer, and what lies in no window of it, nor in
		// what it was shown. Nothing to compare.
		s.cursor = n.events.first
	}
	if len(s.out) - s.sent >= high || (windowed && !window_open(s, first)) {
		return true
	}
	if s.cursor < n.events.first && !unit_step(s, proc(s: ^Session, _: ^Task) {resync(s)}) {
		return false
	}
	for s.cursor < n.events.next && len(s.out) - s.sent < high && (!windowed || window_open(s, first)) {
		if !unit_step(s, flush_one) {
			return false
		}
	}
	return true
}

@(private)
flush_one :: proc(s: ^Session, _: ^Task) {
	n := s.node
	c := ring_at(&n.events, s.cursor)
	s.cursor += 1
	covered := c.row == s.whole && s.cursor <= s.whole_to
	if c.origin != s.from && !covered {
		emit_change(s, &c)
	}
}

// A change falls off the ring: whoever has yet to be told of it, and would have been, has missed something, and is
// brought level by comparison, once it next says anything; whoever would not have been, has missed nothing, and goes on.
// Such as the session of a client with a window on a text, of a replica taking in, from its peer, a change at a time,
// so many that they fall off the ring before the client's turn comes: were it to compare whenever any did, what it
// shows would be said over, whole, every time. One not ready yet cannot tell what it will be told, and misses
// whatever is not its own.
@(private)
node_dropped :: proc(data: rawptr, c: ^Change, at: u64) {
	n := (^Node)(data)
	for s in n.sessions {
		if s.cursor <= at && !s.missed && c.origin != s.from {
			was, now, _ := change_seen(s, c)
			s.missed = !s.ready || was || now
		}
	}
}

// Whether a change touches what the peer is shown: was the row in view, is it now, and was it level there.
@(private)
change_seen :: proc(s: ^Session, c: ^Change) -> (was, now, level: bool) {
	// Was the row in view before, and is the peer sure to hold it whole?
	// A row that was nowhere until now was in nobody's, and may have cells that came before it did.
	// A full peer is told everything: by one that dialled it; and by one with an outbox, whoever dialled, whatever the
	// peer watches, for what the outbox owes is what the cursor has not passed (see on_ack), and a change passed unsaid
	// would be taken out of it, unsent, once what came before was acknowledged.
	now = (s.initiator || node_tracks(s.node)) && s.peer_full
	was = now && (len(c.before) > 0 || len(c.after) == 0)
	level = was && s.settled
	for &w in s.watches {
		if !w.data {
			continue
		}
		for k in c.before {
			if range_has(&w, k) {
				was = true
				level ||= w.level
			}
		}
		for k in c.after {
			now ||= range_has(&w, k)
		}
	}
	if !now && s.role == .Open && session_shows(s, c.row) {
		was, now, level = true, true, true // it was sent whole when it was found
	}
	return
}

@(private)
emit_change :: proc(s: ^Session, c: ^Change) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	n := s.node
	was, now, level := change_seen(s, c)
	if !was && !now {
		return
	}
	// A row coming into view is sent whole. So is one that moves while its window is still being
	// compared, for it may have slipped from a part not yet reached into one already passed.
	if !was || (!level && c.kind == .Place) {
		emit_row(s, c.row)
		s.whole, s.whole_to = c.row, n.events.next
		return
	}
	// Gone if already superseded; the event that superseded it follows.
	if cell, ok := store_cell(&n.store, c.row, c.slot, c.kind, c.stamp); ok {
		emit_cell(s, &cell)
	}
}

@(private)
run_task :: proc(s: ^Session, t: ^Task) {
	n := s.node
	task := t^
	switch task.kind {
	case .Row, .Cell:
		// Of a row, all of it, or a run of its cells; as much at a time as there is room for, and the rest after.
		last := Key{task.row[0], task.row[1], 256 << 8, 0, 0}
		if task.kind == .Cell {
			last = key_next(task.hi)
		}
		if next, more := emit_run(s, task.row, task.lo, last); more {
			t.lo = next
			return
		}
		task_done(s)
		if task.kind == .Row {
			typing_owed(s, task.row)
		}
	case .Fill:
		// A row, too, as far as there is room for, and the rest after.
		if task.at != {} {
			// Unless the peer has let go of it meanwhile: then not the rest of it either. (It lies just before what is left
			// of the range, where the row was reached.)
			if !fill_keeps(s, key_prev(task.lo)) {
				t.at = {}
			} else if next, more := emit_run(s, task.row, task.at, {task.row[0], task.row[1], 256 << 8, 0, 0}); more {
				t.at = next
				return
			} else {
				t.at = {}
				typing_owed(s, task.row)
				if len(s.out) - s.sent >= OUT_HIGH + s.bulk_more {
					return // no row begun where there is no room, as between rows: it would go out without its cells
				}
			}
		}
		scan := tree_scan(n, n.shelf, task.lo, task.hi)
		for {
			leaf, ok := tree_next(&scan)
			if !ok {
				task_done(s)
				return
			}
			t.lo = key_next(leaf.key)
			if fill_keeps(s, leaf.key) {
				row := key_row(leaf.key)
				if next, more := emit_run(s, row, {}, {row[0], row[1], 256 << 8, 0, 0}); more {
					t.row, t.at = row, next
					return
				}
				typing_owed(s, row)
			}
			if len(s.out) - s.sent >= OUT_HIGH + s.bulk_more {
				return
			}
		}
	case .Synced:
		// Not of a window asked for again since over more than this was said of: what went before this is not all of
		// that, and what answers the window as it is now asked for says so once it is. (A window bounded again is only
		// ever bounded within what it was.)
		if !task.restart && !task.denied {
			for w in s.watches {
				if w.id == task.watch && (key_less(w.lo, task.lo) || key_less(task.hi, w.hi)) {
					task_done(s)
					return
				}
			}
		}
		missed := store_misses(&n.store)
		beyond := make([][2]int, len(s.watches), context.temp_allocator)
		for &w, i in s.watches {
			if w.id == task.watch && !task.restart && w.data {
				beyond[i][0], beyond[i][1] = watch_beyond(n, &w)
			}
		}
		if store_misses(&n.store) != missed {
			return // read before anything is done: to be done again
		}
		task_done(s)
		for &w, i in s.watches {
			if w.id == task.watch {
				w.level = !task.restart
				w.settled = task.settled
				task.lo, task.hi = w.lo, w.hi
				if task.restart || !w.data {
					continue
				}
				w.before, w.after = beyond[i][0], beyond[i][1]
				task.before, task.after = w.before, w.after
			}
		}
		send_synced(s, &task)
	}
}

@(private)
send_synced :: proc(s: ^Session, t: ^Task) {
	cells_close(s)
	at := frame_begin(&s.out, .Synced)
	write_varint(&s.out, t.watch)
	write_u8(&s.out, u8(Synced_Flags{settled = t.settled, restart = t.restart, denied = t.denied}))
	write_key(&s.out, t.lo)
	write_key(&s.out, t.hi)
	// How much of the list lies beyond each end, for scrollbars and for knowing when to stop.
	write_varint(&s.out, u64(t.before))
	write_varint(&s.out, u64(t.after))
	frame_end(&s.out, at)
}

// What this end holds has changed otherwise than by being told: all that either watches is compared again.
@(private)
session_recompare :: proc(s: ^Session) {
	if !s.ready {
		return
	}
	if !flush_changes(s) {
		s.recompare = true
		return // undone, and done again
	}
	if s.cursor != s.node.events.next || len(s.out) - s.sent >= OUT_HIGH || !window_open(s) {
		s.recompare = true
		return
	}
	if s.role == .Open {
		resync(s)
		return
	}
	for &w in s.watches {
		if w.data && key_less(w.lo, w.hi) {
			w.level = false
			recon_unfilled(s, &w)
		}
	}
}

// The session fell off the ring: bring its windows level by comparison instead.
@(private)
resync :: proc(s: ^Session) {
	n := s.node
	// A local client's window of limited size, waiting for an answer, is bounded again before it is said over: said
	// over whole, it would be all that has come since, and again whenever the client fell behind.
	missed := store_misses(&n.store)
	bounds, moved := windows_bounded(s, level = false)
	if store_misses(&n.store) != missed {
		return // read before anything is done: to be done again
	}
	s.cursor, s.missed = n.events.next, false
	if n.host.questions.again != nil && s.role == .Open {
		n.host.questions.again(n.host.questions.data, s)
	}
	for &w, i in s.watches {
		if !w.data {
			continue
		}
		w.level = false
		if s.role == .Open {
			if moved[i] {
				w.lo, w.hi = bounds[i][0], bounds[i][1]
			}
			queue_begun_again(s, w.id, w.lo, w.hi)
			settled := true
			for &it in n.interests {
				settled &&= it.session != s.id || it.watch.id != w.id || interest_sure(n, &it)
			}
			append(&s.tasks, Task{kind = .Synced, watch = w.id, lo = w.lo, hi = w.hi, settled = settled})
		} else {
			recon_unfilled(s, &w)
		}
	}
	// What it holds goes to a full peer afresh, as when it was first reached; and, whoever dialled, so does the outbox,
	// all of it: what was written since it was sent is not known to have been, and would otherwise be taken out of it
	// once what came before is acknowledged.
	if s.peer_full {
		if (s.initiator || n.becoming) && n.full {
			s.paused = false
			roots_send(s, afresh = true)
		}
		if node_tracks(n) {
			outbox_send(s)
		}
	}
}
