/*
A device's node as a WebAssembly module, for a browser or Node: packages zsp and find behind a handful of
exports. The host gives it files, a clock, entropy and WebSockets; it gives back bytes to send, and says when it
next has something to do. Its local clients are in the same process, and speak to it over a pipe of messages.
*/
package web

import "base:runtime"
import "core:crypto"
import "core:time"
import "../../find"
import "../../zsp"

foreign import host "host"

@(default_calling_convention = "contextless")
foreign host {
	log_write :: proc(off: f64, ptr: [^]byte, len: int) -> bool ---
	log_read :: proc(off: f64, ptr: [^]byte, len: int) -> i32 --- // 1 read whole, 0 not all there, -1 failed
	log_end :: proc() -> f64 --- // -1 if it could not be told
	log_drop :: proc(segment: f64) ---
	log_truncate :: proc(off: f64) ---
	log_sync :: proc() -> bool ---
	page_read :: proc(no: u32, ptr: rawptr) -> bool ---
	page_write :: proc(no: u32, ptr: [^]byte, len: int) -> bool ---
	page_sync :: proc() -> bool ---
	find_read :: proc(no: u32, ptr: rawptr) -> bool ---
	find_write :: proc(no: u32, ptr: [^]byte, len: int) -> bool ---
	find_sync :: proc() -> bool ---
	// What is to be given back at the next start: 0 the keys learnt, 1 the roster. Durable when it returns.
	keep :: proc(what: u32, ptr: [^]byte, len: int) -> bool ---
	now :: proc() -> f64 --- // milliseconds since 1970
	// A WebSocket to a relay, binary. `opened`, `input` and `closed` follow.
	dial :: proc(conn: u32, url: [^]byte, len: int) ---
	send :: proc(conn: u32, ptr: [^]byte, len: int) ---
	room :: proc(conn: u32) -> int --- // what may be sent now without piling up
	backlog :: proc(conn: u32) -> int --- // what was sent and is not yet on its way; the host is woken as it goes
	ping :: proc(conn: u32) --- // a text message "ping", for a browser cannot send a WebSocket's own
	hangup :: proc(conn: u32) ---
	say :: proc(level: u32, ptr: [^]byte, len: int) ---
}

// Milliseconds: a connection quiet for so long is pinged, to keep middleboxes and edges from forgetting it; and one that
// does not answer in so long is gone.
ping_idle: f64 = 45_000
pong_wait: f64 = 15_000
// Milliseconds from dialling a relay to a session it is ready for, or, standing by, has let in, at most: one that is not by
// then, its handshake stalled or never begun, or its relay saying its hello and answering pings and going no further, is
// let go of, and dialled again in a while, as any that fails. As host/stream.odin's HANDSHAKE_WAIT.
handshake_wait: f64 = 15_000
SYNC_MOST :: 100 * time.Millisecond // the longest a commit waits to share a sync with others
MAX_PLAIN :: 60 << 10 // per Noise message
// What a relay says in one WebSocket message, at most (SPEC.md §7): its handshake's answer (zsp.HANDSHAKE_2), and then
// Noise transport messages of no more than this. The host lets go of a relay that says more, and never hands it in.
NOISE_MOST :: 65535
// The most the host is to hand in at once: no more than the start's two rosters whole and the keys kept, by far; so that
// nothing it is given, however garbled, has the node take memory it never gives back.
MAX_GIVEN :: 64 << 20
PAGES_KEPT :: 2048 // of each kind, before the coldest are let go
FIND_LINGER :: 10 * time.Second

Conn :: struct {
	id:        u32,
	session:   ^zsp.Session,
	dialer:    ^Dialer, // if it is a relay this end dialled; else a local client
	handshake: ^zsp.Handshake,
	channel:   zsp.Channel,
	quiet_at:  f64, // last heard from
	pinged:    bool,
	gone:      bool, // the host has been told to let go of it
	admitted:  bool, // its session has been let in, and ready
	gen:       u64, // of the credential its session presented; until it has one, of that when it was dialled
	due:       f64, // a relay's, to have a session ready, or standing by to be let in, by: see handshake_wait; 0 once it has
}

Dialer :: struct {
	key:      zsp.Key32,
	url:      string, // owned
	conn:     ^Conn,
	failures: int,
	due:      f64, // when to try again, while there is no conn, or to dial standby while renewing
	dialed:   f64, // when it last dialled, conn or standby
	// While renewing: conn's session, admitted before the credential changed, has been asked whether it is still there,
	// and standby, presenting the new one, stands by carrying nothing: dropped should conn answer, and put in its place,
	// conn let go of in the same step, should the relay let it in first.
	standby:  ^Conn,
	renewing: bool,
	pinned:   bool, // named by whoever runs this rather than by the roster
	dropped:  bool, // no longer in the roster
}

// Pages read from the host, in two generations: what is touched is kept, and what is not touched for a generation goes.
Pages :: struct {
	hot, cold: map[u32]rawptr,
}

node: zsp.Node
keys: zsp.Keyring
credential: []byte
credential_gen: u64 // how often it has changed
conns: map[u32]^Conn
next_conn: u32 = 1
dialers: [dynamic]^Dialer
tree_pages, find_pages: Pages
message: [dynamic]byte // handed in and out
synced_at: time.Tick // when the log was last synced
sync_took: time.Duration // and how long that took
sync_due: Maybe(time.Tick)
found: ^Found
failed: bool
started: bool
clock_said: bool // that a session ended for clocks that disagree: said once, as zspd says it
kept_roster: bool // since adopting began: what says whether a roster was taken is whether it was kept

@(private)
Found :: struct {
	finder:  find.Finder,
	more:    bool, // there is more to do
	idle:    time.Tick, // since when nobody has asked anything
	resting: bool,
}

@(private)
ctx :: proc "contextless" () -> runtime.Context {
	c := runtime.default_context()
	c.logger = {
		procedure = proc(_: rawptr, level: runtime.Logger_Level, text: string, _: runtime.Logger_Options, _ := #caller_location) {
			say(u32(level), raw_data(text), len(text))
		},
		lowest_level = .Debug,
	}
	return c
}

@(private)
report :: proc(level: runtime.Logger_Level, text: string) {
	say(u32(level), raw_data(text), len(text))
}

// ---------------------------------------------------------------- pages

@(private)
pages_get :: proc(p: ^Pages, no: u32, read: proc "contextless" (no: u32, ptr: rawptr) -> bool) -> rawptr {
	if pg, ok := p.hot[no]; ok {
		return pg
	}
	if pg, ok := p.cold[no]; ok {
		delete_key(&p.cold, no)
		p.hot[no] = pg
		return pg
	}
	pg := new([zsp.PAGE_SIZE]byte)
	if !read(no, pg) {
		free(pg)
		return nil
	}
	p.hot[no] = pg
	return pg
}

@(private)
pages_forget :: proc(p: ^Pages, no: u32) {
	if pg, ok := p.hot[no]; ok {
		free(pg)
		delete_key(&p.hot, no)
	}
	if pg, ok := p.cold[no]; ok {
		free(pg)
		delete_key(&p.cold, no)
	}
}

// Between bursts, and so never while anyone holds a page.
@(private)
pages_rest :: proc(p: ^Pages) {
	if len(p.hot) + len(p.cold) <= PAGES_KEPT {
		return
	}
	for _, pg in p.cold {
		free(pg)
	}
	clear(&p.cold)
	p.hot, p.cold = p.cold, p.hot
}

@(private)
pages_destroy :: proc(p: ^Pages) {
	for _, pg in p.hot {
		free(pg)
	}
	for _, pg in p.cold {
		free(pg)
	}
	delete(p.hot)
	delete(p.cold)
	p^ = {}
}

// ---------------------------------------------------------------- starting

// What the buffer held of a secret, once it is copied where it is kept.
@(private)
wipe :: proc(size: int) {
	if n := min(size, len(message)); n > 0 {
		crypto.zero_explicit(raw_data(message), n)
	}
}

// Where the host should put bytes for the next call; nil should it ask for less than none or more than MAX_GIVEN, or for
// more than can be had, when it puts nothing there.
@(export)
buffer :: proc "c" (size: int) -> [^]byte {
	context = ctx()
	if size < 0 || size > MAX_GIVEN || resize(&message, size) != nil {
		return nil
	}
	return raw_data(message)
}

// What the host says it put in the buffer: nothing, ok false, should it say less than none or more than the buffer holds,
// whatever it is garbled by.
@(private)
given :: proc(size: int, least := 0) -> ([]byte, bool) {
	if size < least || size > len(message) {
		return nil, false
	}
	return message[:size], true
}

// The start of the buffer, which may have moved.
@(export)
data :: proc "c" () -> [^]byte {
	return raw_data(message)
}

// What the node holds of its memory, in bytes, but for the pages it keeps read from the host, which it lets go of as it
// needs: what something taking and not giving back would add to. Counted only when asked, from the allocator's own
// books, so costing nothing meanwhile.
@(export)
held_bytes :: proc "c" () -> f64 {
	context = ctx()
	used := runtime.wasm_allocator_size() - runtime.wasm_allocator_free_space()
	pages := uint(len(tree_pages.hot) + len(tree_pages.cold) + len(find_pages.hot) + len(find_pages.cold)) * zsp.PAGE_SIZE
	return f64(used - min(used, pages))
}

// How long a segment of the log is: the host's files must agree.
@(export)
segment :: proc "c" () -> f64 {
	return f64(zsp.SEGMENT)
}

// What an admin needs to admit a device, from its secret: its key and its signer's, 64 bytes into `into`.
@(export)
identity :: proc "c" (secret: ^zsp.Key32, into: [^]byte) {
	context = ctx()
	k: zsp.Keyring
	zsp.keyring_init(&k, secret^)
	copy(into[:32], k.device[:])
	copy(into[32:64], k.signer[:])
	zsp.keyring_destroy(&k)
}

// The buffer holds: secret (32), space (32), then the credential, the keys kept, the roster and the one before it,
// each a u32 length, little-endian, and that many bytes. A partial replica keeps what it no longer watches for `age`
// milliseconds, and no more than about `bytes` of all it holds: see zsp/retain.odin; 0 for no bound. `local`, it is its
// device's local space (zsp.Node.local), from before anything is dialled: see dial_relay.
@(export)
start :: proc "c" (full: bool, age, bytes: f64, local: bool) -> bool {
	context = ctx()
	defer wipe(len(message)) // the secret and the credential, copied to where they are kept
	r := zsp.Reader{buf = message[:]}
	secret, space: zsp.Key32
	copy(secret[:], zsp.read_take(&r, 32))
	copy(space[:], zsp.read_take(&r, 32))
	part :: proc(r: ^zsp.Reader) -> []byte {
		b := zsp.read_take(r, 4)
		if r.bad {
			return nil
		}
		return zsp.read_take(r, int(b[0]) | int(b[1]) << 8 | int(b[2]) << 16 | int(b[3]) << 24)
	}
	cred, kept, roster, before := part(&r), part(&r), part(&r), part(&r)
	if r.bad {
		return false
	}
	credential = make([]byte, len(cred))
	copy(credential, cred)
	zsp.keyring_init(&keys, secret)
	crypto.zero_explicit(&secret, size_of(secret))
	if len(kept) > 0 {
		zsp.keyring_load(&keys, kept)
	}
	node.now = u64(now())
	disk := zsp.Disk {
		log_write = proc(_: rawptr, off: u64, bytes: []byte) -> bool {
			return log_write(f64(off), raw_data(bytes), len(bytes))
		},
		log_read = proc(_: rawptr, off: u64, into: []byte) -> zsp.Log_Read {
			switch log_read(f64(off), raw_data(into), len(into)) {
			case 1:
				return .Read
			case 0:
				return .Absent
			}
			return .Failed // never taken for nothing there: see zsp.Log_Read
		},
		log_end = proc(_: rawptr) -> (u64, bool) {
			end := log_end()
			return u64(max(end, 0)), end >= 0 // never taken for an empty log: see zsp.Disk
		},
		log_drop = proc(_: rawptr, segment: u64) {log_drop(f64(segment))},
		log_truncate = proc(_: rawptr, off: u64) {log_truncate(f64(off))},
		log_sync = proc(_: rawptr) -> bool {return log_sync()},
		// A store on a volume of its own uses its pages again, and so never numbers one past 2^32: 16 TiB of tree.
		page = proc(_: rawptr, no: zsp.Page_No) -> ^zsp.Page {
			assert(no <= zsp.Page_No(max(u32)))
			return (^zsp.Page)(pages_get(&tree_pages, u32(no), page_read))
		},
		page_write = proc(_: rawptr, no: zsp.Page_No, bytes: []byte) -> bool {
			assert(no <= zsp.Page_No(max(u32)))
			pages_forget(&tree_pages, u32(no))
			return page_write(u32(no), raw_data(bytes), len(bytes))
		},
		page_sync = proc(_: rawptr) -> bool {return page_sync()},
		close = proc(_: rawptr) {},
	}
	zsp.node_init(&node, disk, space, &keys, full, roster = roster) or_return
	node.local = local
	if len(roster) > 0 && !zsp.node_resume(&node, before, roster) {
		report(.Warning, "the saved roster is not sound")
	}
	if node.becoming {
		report(.Info, "this store was a full replica's: it is one until it is level with another, and partial from then on")
	}
	zsp.node_keep(&node, {u64(min(age, 1e15)), u64(min(bytes, 1e18))})
	node.host = {
		save = proc(_: rawptr, _: u64, roster, keys: []byte) -> zsp.Save {
			// The roster first, then the keys, which the next start makes again of it and of the keys kept before should
			// their save be lost; and nothing after what could not be kept, which is storage failed. Kept, the roster is
			// what the device holds at the next start, whatever happens after (adopt_kept).
			if failed {
				return .Failed
			}
			if !keep(1, raw_data(roster), len(roster)) {
				report(.Error, "could not keep the roster; stopping rather than going on with what may be lost")
				failed = true
				return .Failed
			}
			kept_roster = true
			if keys != nil && !keep(0, raw_data(keys), len(keys)) {
				report(.Error, "could not keep the keys; stopping rather than going on with what may be lost")
				failed = true
				return .Failed
			}
			return .Kept
		},
		adopted = proc(_: rawptr) {
			dialers_refresh()
		},
		authenticate = proc(_: rawptr, s: ^zsp.Session, _: []byte) {
			if s.role == .Open {
				// A client in this very process, which the host has already let in by opening it.
				zsp.session_accept(s, {{0, {.Read, .Write, .Call}, 0}})
			} else {
				zsp.session_accept(s) // what it may do is the roster's to say
			}
		},
		questions = questions(),
		reach = relayed_reach,
		link = relayed_input,
		backlog = proc(_: rawptr, s: ^zsp.Session) -> int {
			c := conn_of(s)
			return backlog(c.id) if c != nil else 0
		},
		flush = proc(_: rawptr, s: ^zsp.Session) {
			if c := conn_of(s); c != nil {
				conn_push(c)
			}
		},
	}
	synced_at = time.tick_now()
	started = true
	dialers_refresh()
	free_all(context.temp_allocator)
	return true
}

// How much the store holds, about, in bytes: of cells, and what each costs to keep.
@(export)
held :: proc "c" () -> f64 {
	context = ctx()
	return f64(zsp.store_held(&node.store)) if started else 0
}

// Whether this device belongs to the space, by the roster it holds.
@(export)
member :: proc "c" () -> bool {
	context = ctx()
	return zsp.node_member(&node)
}

// Whether the buffer holds a genuine roster, signed for the space it names; it need not be held by a node to be asked.
@(export)
genuine :: proc "c" (size: int) -> bool {
	context = ctx()
	defer free_all(context.temp_allocator)
	b, ok := given(size, 38)
	if !ok {
		return false
	}
	space: zsp.Key32
	copy(space[:], b[6:38])
	r, sound := zsp.roster_parse(b, space)
	if sound {
		zsp.roster_destroy(&r)
	}
	return sound
}

// Adopts a roster in the buffer, if it is genuine and newer: how a device joins without a relay.
@(export)
adopt :: proc "c" (size: int) -> bool {
	context = ctx()
	b, ok := given(size)
	return ok && !failed && adopt_kept(b)
}

// Adopts a roster: taken if it is kept, whatever happens after, for at the next start it is what the device holds; and not
// taken if it is not, though held for now, for then it is not.
@(private)
adopt_kept :: proc(bytes: []byte) -> bool {
	kept_roster = false
	zsp.node_adopt(&node, bytes)
	return kept_roster
}

// Keeps a session with a relay, whether or not the roster names it: how a new device reaches the first one it was
// told of. The buffer holds its key (32) and then its URL.
@(export)
relay :: proc "c" (size: int) {
	context = ctx()
	b, ok := given(size, 32)
	if !ok {
		return
	}
	key: zsp.Key32
	copy(key[:], b[:32])
	dial_relay(key, string(b[32:]), true)
}

// The credential to present to relays from now on, in the buffer, which is wiped: one given by the host as the old one
// expires. The same as it is changes nothing, however often it is given, as every tab that opens a device gives its own.
// Another is presented by whatever is dialled from now on, and by what is dialled already once its handshake ends; and
// nothing dialled is cut short for it, nor dialled again but as a dialler's wait allows, so that credentials however often
// changed are presented one dial at a time, a second apart at most. A relay that has not admitted this device yet is
// awaited, and should it refuse the one before, dialled again with this soon, a second after it was last dialled at the
// soonest, though the wait after that refusal be longer. A session one has admitted is asked at once whether it is still
// there, as it is when it has been quiet for long, and its relay dialled again with this meanwhile, as soon, to stand by:
// carrying nothing, never ready, reading nothing past the relay's hello (see zsp's Session.standby). Should the session
// answer, it goes on as it is, presenting this when it is next dialled, and what stands by is let go of; should the relay
// refuse what stands by, the session goes on too. Should the relay let what stands by in first, as it says anything past
// its hello only once it has, as when the session's relay has gone without a word, a machine or a network gone, that takes
// the session's place in the same step (dialer_hand_over), the session let go of: in a round trip or so of its being let
// in. A session is never let go of for what stands by until that is let in: one slow to answer, as a relay whose loop has
// stalled, goes on, given up on only as any is, pong_wait after it was pinged. A session yet to hear its verdict on the
// credential before is asked and stood by for the same way, rather than awaited for as long as an idle one is.
// So a relay is reached by one session at a time, which carries all: never by two, which relayed calls and windows would
// wait on, and which all that came in by one would go back by. (A dialler is not told that a relay admits it, but by what
// the relay says after: so a session that answers is not let go of for one that may yet be refused.)
@(export)
credential_set :: proc "c" (size: int) {
	context = ctx()
	defer wipe(size)
	if !started {
		return // the host gives it at the start
	}
	b, ok := given(size)
	if !ok {
		return
	}
	if len(b) == len(credential) && crypto.compare_constant_time(b, credential) == 1 {
		return // presented already
	}
	if len(credential) > 0 {
		crypto.zero_explicit(raw_data(credential), len(credential))
	}
	delete(credential)
	credential = make([]byte, size)
	copy(credential, b)
	credential_gen += 1
	t := mono()
	for d in dialers {
		c := d.conn
		switch {
		case d.dropped:
		case c == nil:
			d.due = min(d.due, max(t, d.dialed + REDIAL_SOONEST)) // waiting after the one before failed
		case c.session == nil:
			// dialled, and to present this once its handshake ends; refused before then, dialled again soon (conn_drop)
		case c.session.closing || c.gen == credential_gen:
			// going, or presenting this already
		case d.renewing:
			// Stood by for already, with what presents this, or one before it, which presents this as well once its
			// handshake ends: or to be, once a wait after what stood by failed, which is no longer than this allows.
			if d.standby == nil {
				d.due = min(d.due, max(t, d.dialed + REDIAL_SOONEST))
			}
		case:
			// Let in, or yet to hear its verdict, presenting one before this: asked whether it is still there, and stood by
			// for, with this. (One whose verdict is yet to come is dialled again with this should the relay refuse it.)
			if !c.pinged {
				c.pinged = true
				c.quiet_at = t
				ping(c.id)
			}
			d.renewing = true
			d.due = max(t, d.dialed + REDIAL_SOONEST)
		}
	}
}

// Milliseconds by a clock that only goes forward: what dialers and connections are timed by, whatever the clock of the
// machine is set to.
@(private)
mono :: proc() -> f64 {
	return f64(time.tick_now()._nsec) / 1e6
}

// The soonest a relay is dialled again after it was last dialled, for a credential changed since.
REDIAL_SOONEST :: 1000

// How many sessions with relays are ready, and how many stand by: for tests, which hold that a relay is reached by one at a
// time, and what stands by carries nothing. The first in the low 16 bits, the second above.
@(export)
relays_ready :: proc "c" () -> u32 {
	ready, standing: u32
	for _, c in conns {
		if c.dialer != nil && c.session != nil {
			if c.session.ready {
				ready += 1
			}
			if c.session.standby {
				standing += 1
			}
		}
	}
	return ready | standing << 16
}

// How long a connection to a relay may be quiet before it is pinged, and how long it then has to answer; and how long one
// dialled has to be ready, or let in (handshake_wait).
@(export)
keepalive :: proc "c" (idle, wait, handshake: f64) {
	ping_idle, pong_wait, handshake_wait = idle, wait, handshake
}

// Lets go of everything, and makes what was written durable. The node is not to be used again.
@(export)
stop :: proc "c" () {
	context = ctx()
	if !started {
		return // of no space yet: there is nothing to stop
	}
	started = false
	relayed_close()
	links_destroy()
	found_close()
	for _, c in conns {
		if c.session != nil {
			zsp.session_close(c.session)
		}
		if c.handshake != nil {
			free(c.handshake)
		}
		free(c)
	}
	clear(&conns)
	// However little was written since: what was let go of, and when lists were last watched, are written down only so.
	if !node.failed {
		if !zsp.store_sync(&node.store) {
			report(.Error, "could not sync the log")
		} else if !zsp.store_checkpoint(&node.store) {
			report(.Error, "could not write a checkpoint")
		}
	}
	zsp.node_destroy(&node)
	zsp.keyring_destroy(&keys)
	if len(credential) > 0 {
		crypto.zero_explicit(raw_data(credential), len(credential))
	}
	delete(credential)
	credential = nil
	for d in dialers {
		delete(d.url)
		free(d)
	}
	clear(&dialers)
	pages_destroy(&tree_pages)
	pages_destroy(&find_pages)
}

// ---------------------------------------------------------------- connections

// A local client, whose messages carry frames in the open. Returns its number.
@(export)
client :: proc "c" () -> u32 {
	context = ctx()
	c := conn_new()
	c.session = zsp.session_open(&node, .Open, false)
	return c.id
}

@(private)
conn_new :: proc() -> ^Conn {
	c := new(Conn)
	c.id = next_conn
	next_conn += 1
	c.quiet_at = mono()
	conns[c.id] = c
	return c
}

// A message from a connection lies in the buffer.
@(export)
input :: proc "c" (id: u32, size: int) {
	context = ctx()
	c := conns[id] or_else nil
	if c == nil || c.gone {
		return
	}
	node.now = u64(now())
	bytes, ok := given(size)
	switch {
	case !ok:
	case c.dialer != nil && len(bytes) > (zsp.HANDSHAKE_2 if c.handshake != nil else NOISE_MOST):
		ok = false // more than a relay says at once: see NOISE_MOST
	case c.dialer == nil:
		ok = zsp.session_input(c.session, bytes)
	case c.handshake != nil:
		channel, done := zsp.handshake_finish(c.handshake, bytes, c.dialer.key)
		free(c.handshake)
		c.handshake = nil
		if ok = done; ok {
			c.channel = channel
			c.session = zsp.session_open(&node, .Peer, true, channel.peer, credential, relay = true)
			c.gen = credential_gen
			c.session.standby = c.dialer.standby == c
		}
	case c.session != nil:
		plain: []byte
		plain, ok = zsp.channel_open(&c.channel, bytes)
		ok = ok && zsp.session_input(c.session, plain)
	case:
		ok = false
	}
	if ok {
		// Heard from, once what it said is taken: nothing refused says it is there, nor lets go of what stands by for it.
		c.quiet_at = mono()
		c.pinged = false
	}
	// One that is closing has its reason said, and is let go once it has.
	if !ok && (c.session == nil || !c.session.closing) {
		conn_drop(c)
	} else if d := c.dialer; ok && d != nil && d.standby == c && c.session != nil && c.session.admitted {
		dialer_hand_over(d) // let in, before what it stands by for answered
	} else if ok {
		dialer_answered(c) // let in as it says this, or before
	}
	// What was committed goes to the files now, rather than at the end of the burst: the store holds no more of it in
	// memory than one input's worth, however much comes at once; and nor do its trees hold more than a checkpoint's.
	zsp.store_flush(&node.store)
	if zsp.store_wants_checkpoint(&node.store) {
		sync()
	}
}

// Anything at all was heard on a connection, such as the answer to a ping.
@(export)
heard :: proc "c" (id: u32) {
	context = ctx()
	if c := conns[id] or_else nil; c != nil && !c.gone {
		conn_heard(c)
	}
}

// A session asked whether it is still there as a credential was set that answers goes on as it is: what was dialled to
// take its place should it not is let go of.
@(private)
conn_heard :: proc(c: ^Conn) {
	c.quiet_at = mono()
	c.pinged = false
	dialer_answered(c)
}

// A relay's WebSocket is open: the handshake begins.
@(export)
opened :: proc "c" (id: u32) {
	context = ctx()
	c := conns[id] or_else nil
	if c == nil || c.dialer == nil || c.gone {
		return
	}
	c.quiet_at = mono()
	c.handshake = new(zsp.Handshake)
	first, ok := zsp.handshake_start(c.handshake, keys.secret, c.dialer.key, node.space)
	if !ok {
		conn_drop(c)
		return
	}
	send(c.id, &first[0], len(first))
}

// The host lost a connection, or let go of it as told.
@(export)
closed :: proc "c" (id: u32) {
	context = ctx()
	c := conns[id] or_else nil
	if c == nil {
		return
	}
	c.gone = true // so that it is not told to hang up what has already gone
	conn_drop(c)
}

@(private)
conn_drop :: proc(c: ^Conn) {
	delete_key(&conns, c.id)
	if !c.gone {
		hangup(c.id)
	}
	// A session the relay let in and that ended of nothing but the connection going is no failure: dialled again soon. One
	// that ended for a reason, the relay's or this end's, as a device the relay turns away has, is. One that
	// only waited for a roster neither end had is neither: see dialer_failed.
	// Stale, presenting or to present a credential changed since, whether or not its handshake ended: one dialled before
	// the change and refused before it presented anything, as a relay restarting refuses it, failed for nothing to do with
	// what it is to present now, and is dialled again as soon as a change allows, not once its wait after refusals is up.
	stale := c.gen < credential_gen
	clean, waited, faulted := false, false, false
	if c.session != nil {
		faulted = c.session.fault != .None
		clean = c.session.admitted && !faulted // not merely ready, as one that holds the roster is at the relay's hello
		waited = !clean && zsp.session_waited(c.session) && !faulted
		session_ending(c.session)
		zsp.session_close(c.session)
	}
	if c.handshake != nil {
		free(c.handshake)
	}
	if d := c.dialer; d != nil && d.standby == c {
		d.standby = nil
		if faulted && !stale {
			d.renewing = false // refused: what it stood by for carries on, answering or not
		} else if d.renewing {
			dialer_failed(d, waited, stale) // and tried again, while what it stands by for is unanswered
		}
	} else if d != nil && d.conn == c {
		d.conn = nil
		if clean {
			d.failures = 0
		}
		if d.standby != nil {
			dialer_hand_over(d) // what stood by for it is the way to the relay now, as though dialled once it went
		} else {
			d.renewing = false
			dialer_failed(d, waited, stale)
		}
	}
	free(c)
}

// Said of a session as it ends, once: that it ended for clocks that disagree, as nothing else says, for dialling again is
// all there is to do until one is set right.
@(private)
session_ending :: proc(s: ^zsp.Session) {
	if s.fault == .Clock && !clock_said {
		clock_said = true
		report(.Warning, "this machine's clock and another's differ by more than a quarter of an hour: nothing passes between them")
	}
}

@(private)
conn_of :: proc(s: ^zsp.Session) -> ^Conn {
	for _, c in conns {
		if c.session == s {
			return c
		}
	}
	return nil
}

// What a session has queued already, to the host now, as far as it has room: in the midst of the session's own work or
// another's, so nothing more is made and nothing is let go (see zsp.Host.flush).
@(private)
conn_push :: proc(c: ^Conn) {
	for {
		out := zsp.session_queued(c.session)
		space := room(c.id)
		if len(out) == 0 || space <= 0 {
			return
		}
		n := min(len(out), MAX_PLAIN, space)
		if !conn_send(c, out[:n]) {
			return
		}
		zsp.session_sent(c.session, n)
	}
}

// Whether the connection is still there once the host has been handed what is sent: a host that lets go of it as it is
// sent, as one whose socket says it closed in the midst of being written to, may have had the node let go of it (closed),
// and then neither it nor its session is to be touched. (The host waits until the node is done, and Node does, but the
// node does not count on it.)
@(private)
conn_send :: proc(c: ^Conn, out: []byte) -> bool {
	id := c.id
	if c.dialer == nil {
		send(id, raw_data(out), len(out))
	} else {
		sealed := make([dynamic]byte, 0, len(out) + zsp.TAG, context.temp_allocator)
		zsp.channel_seal(&c.channel, &sealed, out)
		send(id, raw_data(sealed), len(sealed))
	}
	return (conns[id] or_else nil) == c
}

// Draws what a connection's session has to say, for as long as the host has room.
@(private)
conn_flush :: proc(c: ^Conn) {
	s := c.session
	if s == nil {
		return
	}
	for {
		out := zsp.session_output(s)
		space := room(c.id)
		if len(out) == 0 || space <= 0 {
			break
		}
		n := min(len(out), MAX_PLAIN, space)
		if !conn_send(c, out[:n]) {
			return
		}
		zsp.session_sent(s, n)
	}
	if s.closing && len(zsp.session_output(s)) == 0 {
		conn_drop(c) // all has been said, the reason last
	}
}

// ---------------------------------------------------------------- relays

@(private)
dialers_refresh :: proc() {
	for r in node.roster.relays {
		dial_relay(r.key, r.url, false)
	}
	for d in dialers {
		d.dropped = !d.pinned
		for r in node.roster.relays {
			if d.key == r.key && d.url == r.url {
				d.dropped = false
			}
		}
	}
}

// Never for the device's local space, whatever its roster names, nor however it is told to: a dial would say its id to a
// relay in its Hello before being denied, as host/stream.odin's dial has it.
@(private)
dial_relay :: proc(key: zsp.Key32, url: string, pinned: bool) {
	if node.local {
		return
	}
	for d in dialers {
		if d.key == key && d.url == url {
			d.pinned ||= pinned
			return
		}
	}
	d := new(Dialer)
	d.key, d.pinned, d.due = key, pinned, mono()
	d.url = string(make([]byte, len(url)))
	copy(transmute([]byte)d.url, url)
	append(&dialers, d)
}

// Tries again, soon at first and then ever less often.
@(private)
dialer_failed :: proc(d: ^Dialer, waited := false, stale := false) {
	wait := 200 * f64(u64(1) << uint(min(d.failures, 8)))
	if waited {
		wait = 1000 // as host/stream.odin's WAITED_REDIAL: soon after a roster comes, and never in a storm
	} else {
		d.failures += 1
	}
	jitter: [1]byte
	crypto.rand_bytes(jitter[:])
	t := mono()
	d.due = t + wait + wait * f64(jitter[0] % 64) / 128
	if stale {
		// What failed presented a credential changed since: this one is tried soon, whatever the one before came to.
		d.due = min(d.due, max(t, d.dialed + REDIAL_SOONEST))
	}
}

// Whether another way to the same relay is admitted: then this one is not tried. One relay is reached one way at a
// time: through two, all that came in by one would go back by the other.
@(private)
dialer_twin :: proc(d: ^Dialer, t: f64) -> bool {
	for x in dialers {
		if x != d && x.key == d.key && dialer_alive(x, t) {
			return true
		}
	}
	return false
}

// Whether a way to a relay is admitted, and still to be had: not dropped, nor closing, nor unanswered for too long,
// though that is yet to be seen to in its turn. Let in, not merely ready, as a device that holds the roster is at the
// relay's hello, before it is judged.
@(private)
dialer_alive :: proc(x: ^Dialer, t: f64) -> bool {
	c := x.conn
	if x.dropped || c == nil || c.session == nil || !c.session.ready || !c.session.admitted || c.session.closing {
		return false
	}
	return !c.pinged || t - c.quiet_at < pong_wait
}

// Of two ways to one relay, both admitted, the one kept: one named by whoever runs this before one the roster names;
// else the first.
@(private)
dialer_preferred :: proc(a, b: ^Dialer) -> bool {
	if a.pinned != b.pinned {
		return a.pinned
	}
	for x in dialers {
		if x == a || x == b {
			return x == a
		}
	}
	return false
}

@(private)
dialers_run :: proc(t: f64) {
	for d in dialers {
		c := d.conn
		switch {
		case c == nil:
			if !d.dropped && t >= d.due && !dialer_twin(d, t) {
				c = conn_new()
				c.dialer = d
				c.due = t + handshake_wait
				c.gen = credential_gen
				d.conn = c
				d.dialed = t
				dial(c.id, raw_data(d.url), len(d.url))
			}
		case d.dropped:
			dialer_let_go(d)
		case:
			if d.renewing && d.standby == nil && t >= d.due {
				x := conn_new()
				x.dialer = d
				x.due = t + handshake_wait
				x.gen = credential_gen
				d.standby = x
				d.dialed = t
				dial(x.id, raw_data(d.url), len(d.url))
			}
			if x := d.standby; x != nil && conn_late(x, t) {
				conn_drop(x) // and dialled again in a while, as any that fails, while what it stood by for is unanswered
			}
			if conn_late(c, t) {
				conn_drop(c) // and what stands by for it, if anything, is the way to it now
				continue
			}
			quiet := t - c.quiet_at
			if c.pinged && quiet >= pong_wait {
				conn_drop(c) // and what stands by for it, if anything, is the way to it now
				continue
			}
			// Let in, and ready: not merely ready, as a device that holds the roster is as soon as the relay's hello comes,
			// before the relay has judged it; nor merely answered.
			if c.session != nil && c.session.ready && c.session.admitted {
				c.admitted = true
				for x in dialers {
					if x != d && x.key == d.key && dialer_alive(x, t) && dialer_preferred(x, d) {
						dialer_let_go(d) // the other way to it is kept
						break
					}
				}
				if d.conn == nil {
					continue
				}
			}
			// Only once it has been let in: until then, handshake_wait is what stands for this, which no answer to a ping puts
			// off, as nothing else said before then does.
			if !c.pinged && quiet >= ping_idle && c.admitted {
				c.pinged = true
				c.quiet_at = t
				ping(c.id)
			}
		}
	}
}

// Whether a connection to a relay has gone handshake_wait without a session on it that the relay has let in, and that is
// ready, or, standing by, let in: ready alone is not enough, which a device that holds the roster is as soon as the
// relay's hello comes, before it is judged, and which a relay that never judges it says forever.
@(private)
conn_late :: proc(c: ^Conn, t: f64) -> bool {
	if c.due == 0 {
		return false
	}
	if s := c.session; s != nil && s.admitted && (s.standby || s.ready) {
		c.due = 0
		return false
	}
	return t >= c.due
}

// A session asked whether it is still there as the credential changed that is there, and let in, answering: what stood by
// for it is let go of. One yet to be let in is not taken to answer by anything it hears, as a relay answers pings and says
// its hello before it judges what it is presented, nor by being ready, which a device that holds a roster already is
// once the relay's hello comes: so what stands by for it goes on standing by, to be let in first.
@(private)
dialer_answered :: proc(c: ^Conn) {
	d := c.dialer
	if d == nil || d.conn != c || !d.renewing || c.session == nil || !c.session.admitted {
		return
	}
	d.renewing = false
	if x := d.standby; x != nil {
		conn_drop(x)
	}
}

// What stood by for a dialer's session takes its place, and that session is let go of, in the same step: so a relay is
// reached by one session at a time, which carries all, and by the one presenting the newest credential once the relay has
// let it in. One still shaking hands takes its place as one dialled anew would.
@(private)
dialer_hand_over :: proc(d: ^Dialer) {
	if d.dropped {
		dialer_let_go(d) // no longer in the roster: nothing takes the place of what goes
		return
	}
	x := d.standby
	was := d.conn
	d.conn, d.standby, d.renewing = x, nil, false
	if was != nil {
		conn_drop(was) // neither the dialer's way to the relay nor what stands by for it now: nothing follows of its going
	}
	if x.session != nil && !zsp.session_promote(x.session) && !x.session.closing {
		conn_drop(x)
	}
}

// Lets go of a dialer's connection, and of what stands by for it first, so that nothing takes its place.
@(private)
dialer_let_go :: proc(d: ^Dialer) {
	d.renewing = false
	if x := d.standby; x != nil {
		conn_drop(x)
	}
	if c := d.conn; c != nil {
		conn_drop(c)
	}
}

// ---------------------------------------------------------------- questions

@(private)
questions :: proc() -> zsp.Questions {
	return {
		asked = proc(_: rawptr, session: ^zsp.Session, type: u8, payload: []byte) -> bool {
			return find.finder_asked(finder(), session, type, payload)
		},
		shows = proc(_: rawptr, session: ^zsp.Session, row: zsp.Id) -> bool {
			return found != nil && find.finder_shows(&found.finder, session, row)
		},
		again = proc(_: rawptr, session: ^zsp.Session) {
			if found != nil {
				found.more = true
				find.finder_again(&found.finder, session)
			}
		},
		ended = proc(_: rawptr, session: ^zsp.Session) {
			if found != nil {
				find.finder_ended(&found.finder, session)
			}
		},
		called = proc(_: rawptr, call: u64, device: zsp.Key32, scope: zsp.Scope, body: []byte) {
			find.finder_called(finder(), call, device, body)
		},
		flow = proc(_: rawptr, call: u64, kind: zsp.Flow, payload: []byte) {
			if found != nil {
				found.more = true
				find.finder_flow(&found.finder, call, kind, payload)
			}
		},
		wanted = proc(_: rawptr, _: ^zsp.Session) {
			if found != nil {
				found.more = true
			}
		},
	}
}

// Nothing is kept for questions until something is asked, nor for long after nothing is.
@(private)
finder :: proc() -> ^find.Finder {
	if found == nil {
		found = new(Found)
		disk := find.Disk {
			view = proc(_: rawptr, no: u32) -> []byte {
				pg := pages_get(&find_pages, no, find_read)
				return ([^]byte)(pg)[:find.PAGE_SIZE] if pg != nil else nil
			},
			write = proc(_: rawptr, no: u32, bytes: []byte) -> bool {
				pages_forget(&find_pages, no)
				return find_write(no, raw_data(bytes), len(bytes))
			},
			sync = proc(_: rawptr) -> bool {return find_sync()},
			close = proc(_: rawptr) {pages_destroy(&find_pages)},
		}
		key := zsp.hkdf256(node.space[:], keys.secret[:], transmute([]byte)string("zsp-find"))
		find.finder_open(&found.finder, &node, disk, key)
		found.finder.settled = node.full
		found.finder.pace = true
	}
	found.more = true
	return &found.finder
}

@(private)
found_run :: proc(t: time.Tick) {
	f := found
	if f == nil {
		return
	}
	f.more = !find.finder_run(&f.finder)
	if len(f.finder.live) > 0 || len(f.finder.calls) > 0 {
		f.resting = false
		if !f.more && f.finder.x.unsaved > 1 << 16 {
			found_save()
		}
	} else if !f.resting {
		f.resting, f.idle = true, t
	} else if time.tick_diff(f.idle, t) >= FIND_LINGER {
		found_close()
	}
}

@(private)
found_save :: proc() {
	x := &found.finder.x
	// By a whole sync, which checkpoints and lets go of what is held beyond its bound when it is time to, and stops the node
	// should it fail: not by the store's alone, after which the next tick would think there was nothing to sync.
	if x.unsaved > 0 && x.tailing && sync() && !find.index_save(x) {
		found.more ||= x.failed // it has to be made again
	}
}

@(private)
found_close :: proc() {
	if found == nil {
		return
	}
	found_save()
	find.finder_close(&found.finder)
	free(found)
	found = nil
}

// How long until questions have something to do: zero for at once.
@(private)
found_deadline :: proc(t: time.Tick) -> (wait: time.Duration, ok: bool) {
	switch f := found; {
	case f == nil:
		return
	case f.more:
		return 0, true
	case f.finder.wake != nil:
		return max(time.tick_diff(t, f.finder.wake.?), 0), true
	case f.resting:
		return max(time.tick_diff(t, time.tick_add(f.idle, FIND_LINGER + time.Millisecond)), 0), true
	}
	return
}

// ---------------------------------------------------------------- running

// Makes what was committed durable, and checkpoints if it is time to.
@(private)
sync :: proc() -> bool {
	sync_due = nil
	began := time.tick_now()
	synced := zsp.node_sync(&node)
	synced_at = time.tick_now()
	sync_took = time.tick_diff(began, synced_at)
	if !synced {
		report(.Error, "storage failed; stopping rather than acknowledging what may be lost")
		failed = true
	}
	return synced
}

// What links have to say, over UDP and through relays; and then what every connection has to say, that included.
@(private)
flush_links :: proc(ids: []u32) {
	links_flush()
	#reverse for r, i in relayed {
		relayed_flush(r)
		if r.link.state == .Closed {
			ordered_remove(&relayed, i) // given up, or closed, as it sent: let go now, not when next looked at
			relayed_drop(r)
		}
	}
	for id in ids {
		if c := conns[id] or_else nil; c != nil {
			conn_flush(c)
		}
	}
}

// Everything that follows from what has happened since the last call, once. Returns how many milliseconds until
// there is something to do even if nothing happens; -1 for never, -2 if storage has failed and the node must stop.
@(export)
tick :: proc "c" () -> f64 {
	context = ctx()
	defer free_all(context.temp_allocator)
	if failed {
		return -2
	}
	t := now()
	m := mono() // what dialers and connections are timed by: no clock set back or on holds them
	node.now = u64(t)
	if node.failed {
		report(.Error, "storage failed; stopping rather than going on with what may be lost")
		failed = true
		return -2
	}
	dialers_run(m)
	links_run()
	relayed_run(time.tick_now())
	retain_more := false
	if due := zsp.node_retain_due(&node); due != 0 && f64(due) <= t {
		retain_more = zsp.node_retain(&node) // a step at a time, others' turns between
	}
	found_run(time.tick_now())
	ids := make([dynamic]u32, 0, len(conns), context.temp_allocator)
	for id in conns {
		append(&ids, id)
	}
	for id in ids {
		if c := conns[id] or_else nil; c != nil {
			conn_flush(c) // which may let go of it
		}
	}
	flush_links(ids[:])
	zsp.store_flush(&node.store)
	if zsp.store_unsynced(&node.store) && sync_due == nil {
		// At once, unless syncing would then be busy more than half the time: so one writer waits for one sync, and many
		// writing at once share them, however fast or slow the disk.
		sync_due = time.tick_add(synced_at, min(sync_took, SYNC_MOST))
	}
	if due, ok := sync_due.?; ok && time.tick_diff(due, time.tick_now()) >= 0 {
		if !sync() {
			return -2
		}
		// What was waiting for it may now be said: to clients and relays, and over links, direct or through relays, whose
		// acknowledgments wait for what they acknowledge to be durable as any do.
		flush_links(ids[:])
	}
	pages_rest(&tree_pages)
	pages_rest(&find_pages)
	if cap(message) > 64 << 10 {
		delete(message)
		message = {}
	}

	wait := -1.0
	sooner :: proc(wait: ^f64, ms: f64) {
		if wait^ < 0 || ms < wait^ {
			wait^ = max(ms, 0)
		}
	}
	if due, ok := sync_due.?; ok {
		sooner(&wait, f64(time.tick_diff(time.tick_now(), due)) / f64(time.Millisecond))
	}
	for d in dialers {
		if d.conn == nil && !d.dropped && !dialer_twin(d, m) { // one waiting on its twin is woken by that one's going
			sooner(&wait, d.due - m)
		} else if d.conn != nil {
			c := d.conn
			if c.pinged || c.admitted {
				sooner(&wait, c.quiet_at + (pong_wait if c.pinged else ping_idle) - m)
			}
			if d.renewing && d.standby == nil && !d.dropped {
				sooner(&wait, d.due - m)
			}
			for x in ([]^Conn{c, d.standby}) {
				if x != nil && x.due != 0 {
					sooner(&wait, x.due - m)
				}
			}
		}
	}
	if w, ok := found_deadline(time.tick_now()); ok {
		sooner(&wait, f64(w) / f64(time.Millisecond))
	}
	if retain_more {
		sooner(&wait, 0)
	} else if due := zsp.node_retain_due(&node); due != 0 {
		sooner(&wait, f64(due) - t)
	}
	if w, ok := links_deadline(); ok {
		sooner(&wait, f64(w) / f64(time.Millisecond))
	}
	if due := relayed_deadline(); due != 0 {
		sooner(&wait, f64(i64(due) - i64(now_us())) / 1000)
	}
	return wait
}

// ---------------------------------------------------------------- governing the space

// Makes a space this device owns, as `zspd create` does: the buffer holds the device's secret, and is given back
// holding the space's name (32) and its first roster. Returns that length.
@(export)
create :: proc "c" () -> int {
	context = ctx()
	defer free_all(context.temp_allocator)
	if len(message) < 32 {
		return 0
	}
	secret: zsp.Key32
	copy(secret[:], message[:32])
	root: zsp.Key32
	crypto.rand_bytes(root[:])
	space := zsp.ed25519_public(root)
	k: zsp.Keyring
	zsp.keyring_init(&k, secret)
	defer zsp.keyring_destroy(&k)
	none: zsp.Roster
	d := zsp.draft_from(&none, u64(now()) << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, k.device, k.signer, home, {.Read, .Write, .Call}).owner = true
	bytes, ok := zsp.roster_sign(&k, root, &d, context.temp_allocator)
	crypto.zero_explicit(&root, size_of(root))
	crypto.zero_explicit(&secret, size_of(secret))
	if !ok {
		return 0
	}
	clear(&message)
	append(&message, ..space[:])
	append(&message, ..bytes)
	return len(message)
}

Govern :: enum u32 {
	Scope = 1, // signed (1): a new scope, whose number is given back
	Admit, // device (32), signer (32), scope (u32), rights (1: 1 read, 2 write, 4 call, 8 vouch)
	Revoke, // device (32), scope (u32, 0 for every one)
	Subject, // device (32), and the rest: whose it is
	Admin, // device (32), signer (32), on (1)
	Owner, // device (32), signer (32)
	Relay, // key (32), and the rest: its URL, the space's place there included
}

// Whether the space a roster is being drawn up for has a scope by this number.
@(private)
draft_has :: proc(d: ^zsp.Draft, scope: zsp.Scope) -> bool {
	for s in d.scopes {
		if s.id == scope {
			return true
		}
	}
	return false
}

// Why governing failed.
NOT_STARTED :: -1
NO_SUCH :: -2 // nonsense, or no such member
NOT_ADMIN :: -3 // this device may not sign rosters
NOT_OWNER :: -4 // only an owner may do that, or an admin who may read every scope
UNSOUND :: -5 // the roster would not be sound: as readers who do not write, where a scope is not signed
NOT_TAKEN :: -6
STORAGE :: -7 // storage has failed, and the node has stopped

// Amends the roster, as zspd's commands do, and adopts it, which says it to everyone. The buffer holds what the change
// needs. Returns a scope's number for Scope, else zero; or why not, below zero.
@(export)
govern :: proc "c" (op: Govern, size: int) -> int {
	context = ctx()
	defer free_all(context.temp_allocator)
	if !started {
		return NOT_STARTED
	}
	if failed {
		return STORAGE
	}
	// Now, and no earlier: a node told nothing for a while has an old idea of the time, and a grant ended at that time
	// would undo what was rightly written since.
	node.now = u64(now())
	if !zsp.keyring_rules(&keys, &node.roster) {
		return NOT_ADMIN
	}
	b, ok := given(size)
	if !ok {
		return NO_SUCH
	}
	key :: proc(b: []byte, at: int) -> (k: zsp.Key32) {
		copy(k[:], b[at:at + 32])
		return
	}
	u32le :: proc(b: []byte, at: int) -> u32 {
		return u32(b[at]) | u32(b[at + 1]) << 8 | u32(b[at + 2]) << 16 | u32(b[at + 3]) << 24
	}
	need := [Govern]int{.Scope = 1, .Admit = 69, .Revoke = 36, .Subject = 32, .Admin = 65, .Owner = 64, .Relay = 32}
	if op < .Scope || op > .Relay || size < need[op] {
		return NO_SUCH
	}
	// No earlier than anything this device has seen: what others wrote before then stands.
	d := zsp.draft_from(&node.roster, max(node.now << 16, node.clock))
	result := 0
	switch op {
	case .Scope:
		id := zsp.draft_scope(&d, {.Signed} if b[0] != 0 else {})
		for m in d.members {
			if m.owner || m.admin {
				zsp.draft_grant(&d, m.device, m.signer, id, {.Read, .Write, .Call})
			}
		}
		result = int(id)
	case .Admit:
		if b[68] & ~transmute(u8)zsp.RIGHTS_ALL != 0 {
			return NO_SUCH // a right nobody knows: the roster would be none
		}
		rights := transmute(zsp.Rights)b[68] + {.Read}
		scope := zsp.Scope(u32le(b, 64))
		if !draft_has(&d, scope) {
			return NO_SUCH // a scope the space has not: never one a number may be taken for
		}
		zsp.draft_grant(&d, key(b, 0), key(b, 32), scope, rights)
	case .Revoke:
		device := key(b, 0)
		if m := zsp.roster_member(&node.roster, device); m == nil || m.owner {
			return NO_SUCH // an owner holds the key that is the space, and nothing can take that back
		}
		scope := zsp.Scope(u32le(b, 32))
		if scope != 0 && !draft_has(&d, scope) {
			return NO_SUCH // 0 is every scope; any other must be one the space has
		}
		zsp.draft_revoke(&d, device, scope)
	case .Subject:
		device := key(b, 0)
		found_it := false
		for &m in d.members {
			if m.device == device {
				m.subject = b[32:]
				found_it = true
			}
		}
		if !found_it {
			return NO_SUCH
		}
	case .Admin, .Owner:
		device, signer := key(b, 0), key(b, 32)
		owner := op == .Owner
		yes := owner || b[64] != 0
		if yes {
			// An admin or owner draws up rosters, and so must hold every scope's keys; what more it may do stays.
			for s in d.scopes {
				rights := zsp.Rights{.Read, .Write, .Call}
				for &m in d.members {
					if m.device == device {
						rights += zsp.member_rights(&m, s.id)
					}
				}
				zsp.draft_grant(&d, device, signer, s.id, rights)
			}
		}
		found_it := false
		for &m in d.members {
			if m.device == device {
				m.owner ||= owner
				m.admin = yes if !owner else m.admin
				found_it = true
			}
		}
		if !found_it {
			return NO_SUCH
		}
	case .Relay:
		append(&d.relays, zsp.Relay{key(b, 0), string(b[32:])})
	}
	bytes, signed := zsp.roster_sign(&keys, keys.root, &d, context.temp_allocator)
	if !signed {
		return NOT_OWNER
	}
	parsed, sound := zsp.roster_parse(bytes, node.space)
	if !sound {
		return UNSOUND
	}
	zsp.roster_destroy(&parsed)
	if !adopt_kept(bytes) {
		return STORAGE if failed else NOT_TAKEN
	}
	return result // done, though storage failed after: the node stops, and the next start finds it done
}

// Who is in the space, into the buffer: for each member, device (32), signer (32), flags (1: 1 owner, 2 admin, 4 active),
// subject (u32 length and bytes), then its grants in force (u32 count, and each scope (u32) and rights (1)). Returns the length.
@(export)
members :: proc "c" () -> int {
	context = ctx()
	clear(&message)
	if !started {
		return 0
	}
	put32 :: proc(w: ^[dynamic]byte, v: u32) {
		append(w, byte(v), byte(v >> 8), byte(v >> 16), byte(v >> 24))
	}
	for &m in node.roster.members {
		append(&message, ..m.device[:])
		append(&message, ..m.signer[:])
		append(&message, (1 if m.owner else 0) | (2 if m.admin else 0) | (4 if zsp.member_active(&m) else 0))
		put32(&message, u32(len(m.subject)))
		append(&message, ..m.subject)
		n := 0
		for g in m.grants {
			n += 1 if g.until == 0 else 0
		}
		put32(&message, u32(n))
		for g in m.grants {
			if g.until == 0 {
				put32(&message, u32(g.scope))
				append(&message, transmute(u8)g.rights)
			}
		}
	}
	return len(message)
}

