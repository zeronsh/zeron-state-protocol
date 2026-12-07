/*
A Zeron State Protocol relay as Rivet actors: one actor for each space, keyed by the space's id in hex, kept in the actor's
own SQLite (../disk), asleep whenever nobody is connected and nothing is due.

Devices connect to it as to any relay, over a raw WebSocket each: the same frames, the text "ping" answered "pong". Rivet's
gateway routes one to the actor by the actor's name and key, which it reads from the query, so a space's relay address
names the space: see README.md. What happens on a connection is ../../conn's, as it is for the relay on Durable
Objects (../../wasm); this file is the plumbing between it and Rivet: who may connect, what is kept, when to settle and
when to sleep.

Every hook runs on the actor's mailbox, one at a time, as a task of its own that may wait for the engine (each SQL statement
is a round trip): so the node is only ever touched by one at a time, and what arrives meanwhile waits its turn.
*/
package zsp_rivet

import "base:runtime"
import "core:crypto"
import "core:log"
import "core:slice"
import "core:strings"
import "core:time"
import "libs:rivet"
import rc "libs:zsp/relay/conn"
import "libs:zsp/zsp"
import sd "../disk"

NAME :: "zsp-relay"

// Decides whether a device that has proven its key may use the relay for a space: the credential is what it presented,
// sealed to the relay in transit. It runs on a task of its own and may wait, as for a service asked over HTTP: the
// device's input waits meanwhile, and nobody else's. What it may then do is not its business: the space's signed roster
// says.
Authenticate :: proc(data: rawptr, space, device: zsp.Key32, credential: []byte) -> bool

Config :: struct {
	secret:       zsp.Key32, // the relay's: devices pin its public key
	authenticate: Authenticate, // nil serves anyone
	data:         rawptr, // passed to authenticate
	quiet_ms:     int, // nothing for so long, and a checkpoint, if one is worth it: 0 for 1000
	quiet_tail:   u64, // worth it, once the log has grown so much past the last: 0 for zsp.QUIET_TAIL
	handshake_ms: int, // a connection with no session ready so long after it opened is let go of: 0 for 15000
	unready_most: int, // connections not ready, at most, the oldest let go of for the newest: 0 for 32
	sockets_most: int, // connections, at most: 0 for 256
	pool:         ^sd.Pool, // whose memory budgets the disks of every space open share: nil for the process's (sd.process_pool)
	options:      rivet.Options, // the actor's: how soon it sleeps, among others
}

// What each connection is given to send in one turn, at most: the rest waits for the next, which comes at once, so that
// one with much to say does not keep every other waiting, nor what comes in (as the relay on Durable Objects has it).
DRAIN_TURN :: 128 << 10

Space :: struct {}
actor :: rivet.Actor(Space, rivet.None, rivet.None){name = NAME}

// As registered, for every actor: read only, once serving.
@(private)
config: Config

register :: proc(registry: ^rivet.Registry, c: Config) {
	config = c
	if config.quiet_ms <= 0 {
		config.quiet_ms = 1000
	}
	if config.quiet_tail == 0 {
		config.quiet_tail = zsp.QUIET_TAIL
	}
	if config.handshake_ms <= 0 {
		config.handshake_ms = 15000
	}
	if config.unready_most <= 0 {
		config.unready_most = 32
	}
	if config.sockets_most <= 0 {
		config.sockets_most = 256
	}
	rivet.register(
		registry,
		actor,
		Vars,
		{
			on_migrate = migrate,
			on_websocket = opened,
			on_socket_message = received,
			on_socket_close = gone,
			on_sleep = sleeping,
			on_destroy = destroyed,
		},
		config.options,
	)
}

// The public key devices pin, for the relay's secret.
public_key :: proc(secret: zsp.Key32) -> zsp.Key32 {
	return zsp.x25519_public(secret)
}

// Bytes in hex, as keys and spaces are written: in the context's temporary memory.
hex :: proc(b: []byte) -> string {
	DIGITS := "0123456789abcdef"
	out := make([]byte, 2 * len(b), context.temp_allocator)
	for x, i in b {
		out[2 * i], out[2 * i + 1] = DIGITS[x >> 4], DIGITS[x & 15]
	}
	return string(out)
}

State :: enum u8 {
	Closed, // nothing opened yet: the first connection opens the space
	Open,
	Failed, // storage failed: nobody is served until the actor has slept and woken
	Stopping, // asleep or destroyed, all let go of
}

Vars :: struct {
	ctx:          ^rivet.Context, // of the hook running now, which is the backend's to call the engine with
	state:        State,
	space:        zsp.Key32,
	node:         zsp.Node,
	disk:         sd.Sql_Disk,
	roster:       []byte, // as kept, which the next one keeps beside it as roster.old
	devices:      map[u64]^Device,
	next:         u64,
	out:          [dynamic]byte,
	settle_due:   bool, // a settle is posted, and comes after what has arrived meanwhile
	quiet:        rivet.Timer,
	handshake:    rivet.Timer,
	handshake_at: i64,
	ref:          rivet.Ref, // the actor's, for its disk's trim_wanted to post to
}

Device :: struct {
	id:          u64,
	conn:        ^rivet.Conn,
	using state: rc.Conn,
	due:         i64, // when it is let go of unless its session is ready by then; 0 once it is
	ending:      bool, // its input failed: let go of once what it has to hear is said
}

@(private)
now_ms :: proc() -> i64 {
	return time.time_to_unix_nano(time.now()) / 1e6
}

@(private)
migrate :: proc(ctx: ^rivet.Context, is_new: bool) -> rivet.Error {
	// The gateway makes an actor for any key it is asked for, before the actor has a say: one whose key is no space's
	// keeps nothing, and is gone at once (its connection refused as it opens).
	if _, ok := space_of(ctx); !ok {
		log.warnf("zsp-relay: an actor of key %q, which is no space's: destroyed", ctx.key[0] if len(ctx.key) > 0 else "")
		rivet.destroy_actor(ctx)
		return nil
	}
	// The log, as rows each sync appended, by where each begins; pages, with their levels, so that branches are read as
	// one; and what the relay keeps beside them: its roster, and the one before. See ../disk.
	rivet.sql_exec(ctx, "CREATE TABLE IF NOT EXISTS log (off INTEGER PRIMARY KEY, data BLOB NOT NULL)") or_return
	rivet.sql_exec(ctx, "CREATE TABLE IF NOT EXISTS pages (no INTEGER PRIMARY KEY, level INTEGER NOT NULL, data BLOB NOT NULL)") or_return
	rivet.sql_exec(ctx, "CREATE INDEX IF NOT EXISTS branches ON pages (no) WHERE level > 0") or_return
	rivet.sql_exec(ctx, "CREATE TABLE IF NOT EXISTS kept (name TEXT PRIMARY KEY, data BLOB NOT NULL)") or_return
	// Woken by what is no device (a plain HTTP request through the gateway, an upgrade given up before it reached the
	// actor), it never opens the space, and an actor that keeps nothing would stay, asleep, for good: so once a device
	// would have had to come, it is looked at (unclaimed). Kept awake until then.
	rivet.spawn(ctx, awaiting_a_device, struct {}{})
	return nil
}

@(private)
awaiting_a_device :: proc(task: ^rivet.Task, _: struct {}) {
	if rivet.task_wait(task, time.Duration(config.handshake_ms) * time.Millisecond) {
		rivet.post(task.ref, unclaimed, struct {}{})
	}
}

// No device came this wake, and the actor keeps nothing: no log, no pages, no roster, nothing ever kept by any wake
// before. It is a key nobody made a space of, or one nobody gave anything, and it goes, as one would once its last
// device left (settle). A space that holds anything is never destroyed so.
@(private)
unclaimed :: proc(ctx: ^rivet.Context, v: ^Vars, _: struct {}) {
	context.allocator = runtime.heap_allocator()
	if v.state != .Closed {
		return
	}
	result, err := rivet.sql_execute(ctx, "SELECT EXISTS (SELECT 1 FROM log) OR EXISTS (SELECT 1 FROM pages) OR EXISTS (SELECT 1 FROM kept)", allocator = context.temp_allocator)
	if err != nil || len(result.rows) != 1 || len(result.rows[0]) != 1 {
		log.warnf("zsp-relay %s: could not tell whether it keeps anything: %s", ctx.key[0], rivet.error_string(err))
		return
	}
	if kept, ok := integer(result.rows[0][0]); !ok || kept != 0 {
		return
	}
	log.infof("zsp-relay %s: woken, but no device came, and it keeps nothing: destroyed", ctx.key[0])
	v.state = .Stopping
	rivet.destroy_actor(ctx)
}

// The space an actor is: its key, 64 hex digits.
@(private)
space_of :: proc(ctx: ^rivet.Context) -> (space: zsp.Key32, ok: bool) {
	if len(ctx.key) != 1 || !is_space(ctx.key[0]) {
		return
	}
	bytes := zsp.hex_decode(transmute([]byte)ctx.key[0], context.temp_allocator) or_return
	copy(space[:], bytes)
	return space, true
}

// Opens the space: its storage, and the node on it, with the roster it kept.
@(private)
open_space :: proc(v: ^Vars) -> bool {
	began := time.tick_now()
	v.ref = rivet.ref(v.ctx)
	// Counted among the process's spaces, which its memory is shared among, once it holds anything (counted): not for
	// every stranger's connection that opens it, holding nothing.
	if !sd.open(&v.disk, sql_backend(v), {pool = config.pool, trim_wanted = trim_wanted, trim_data = v, count_later = true}) {
		log.errorf("zsp-relay %s: its storage could not be read", hex(v.space[:]))
		sd.close(&v.disk)
		return false
	}
	v.node.now = u64(now_ms())
	if !zsp.node_init(&v.node, sd.as_disk(&v.disk), v.space, nil, true) {
		log.errorf("zsp-relay %s: its store could not be opened", hex(v.space[:]))
		zsp.node_destroy(&v.node)
		sd.close(&v.disk)
		return false
	}
	old, _, ok1 := sd.kept(&v.disk, "roster.old")
	roster, _, ok2 := sd.kept(&v.disk, "roster")
	if !ok1 || !ok2 {
		zsp.node_destroy(&v.node)
		sd.close(&v.disk)
		return false
	}
	if len(roster) > 0 {
		zsp.node_resume(&v.node, old, roster)
		v.roster = slice.clone(roster)
	}
	counted(v)
	v.node.host.data = v
	v.node.host.save = save_roster
	v.node.host.authenticate = authenticate
	st := v.disk.stats
	log.infof("zsp-relay %s: opened in %.1f ms: %d branches, %d log reads of %d bytes, %d pages read, log from %d to %d", hex(v.space[:]), time.duration_milliseconds(time.tick_since(began)), st.branches, st.log_reads, st.log_read, st.page_reads, v.node.store.checkpoint, zsp.store_tail(&v.node.store))
	v.state = .Open
	return true
}

// The space's disk counted among the process's, which its memory budgets are shared among, once the space holds
// anything: a roster, or a log, or pages. One that holds nothing (a stranger's, with no session, or with one that has
// given nothing yet) needs none of the memory, and shrinks nobody's share.
@(private)
counted :: proc(v: ^Vars) {
	if !v.disk.counted && (v.roster != nil || zsp.store_tail(&v.node.store) > 0 || v.disk.stats.branches > 0) {
		sd.count(&v.disk)
	}
}

// Another space's disk counted, and this one's holds more than its share now: trimmed on its mailbox, between hooks, as
// the disk asks. Called on the other's thread, while this disk is open.
@(private)
trim_wanted :: proc(data: rawptr) {
	v := (^Vars)(data)
	posted := rivet.post(v.ref, proc(ctx: ^rivet.Context, v: ^Vars, _: struct {}) {
		if v.state == .Open {
			before_pages, before_bytes := len(v.disk.pages), v.disk.block_bytes
			sd.trim(&v.disk)
			log.debugf("zsp-relay %s: trimmed to its share: %d pages kept of %d, %d bytes of the log of %d", hex(v.space[:]), len(v.disk.pages), before_pages, v.disk.block_bytes, before_bytes)
		} else {
			sd.trim_not_taken(&v.disk)
		}
	}, struct {}{})
	if !posted {
		sd.trim_not_taken(&v.disk)
	}
}

// Lets go of the node and its storage: what was not synced was not acknowledged.
@(private)
close_space :: proc(v: ^Vars) {
	for _, d in v.devices {
		free(d)
	}
	clear(&v.devices)
	if v.state == .Open {
		zsp.node_destroy(&v.node)
		sd.close(&v.disk)
	}
	delete(v.roster)
	v.roster = nil
	v.node = {}
}

// The one before kept with it, or neither: else, with this one lost, the one before would be lost to the latest standing in
// for it.
@(private)
save_roster :: proc(data: rawptr, _: u64, roster, _: []byte) -> zsp.Save {
	v := (^Vars)(data)
	ok: bool
	if v.roster != nil {
		ok = sd.keep(&v.disk, {"roster.old", "roster"}, {v.roster, roster}) // each at most zsp.MAX_ROSTER
	} else {
		ok = sd.keep(&v.disk, {"roster"}, {roster})
	}
	if !ok {
		return .Failed
	}
	delete(v.roster)
	v.roster = slice.clone(roster)
	return .Kept
}

@(private)
Judge :: struct {
	id:           u64,
	space, peer:  zsp.Key32,
	credential:   []byte,
}

@(private)
authenticate :: proc(data: rawptr, s: ^zsp.Session, credential: []byte) {
	v := (^Vars)(data)
	for id, d in v.devices {
		if d.session != s {
			continue
		}
		if config.authenticate == nil {
			zsp.session_accept(s)
			return
		}
		judge := Judge{id = id, space = v.space, peer = s.peer, credential = slice.clone(credential, runtime.heap_allocator())}
		if !rivet.spawn(v.ctx, judging, judge) {
			delete(judge.credential, runtime.heap_allocator())
			zsp.session_refuse(s)
		}
		return
	}
	zsp.session_refuse(s) // greeted before anyone knows it by name: cannot be, for input comes later
}

// The policy, on a task of its own; its verdict is heard on the mailbox, as any event is.
@(private)
judging :: proc(task: ^rivet.Task, judge: Judge) {
	context.allocator = runtime.heap_allocator()
	yes := config.authenticate(config.data, judge.space, judge.peer, judge.credential)
	crypto.zero_explicit(raw_data(judge.credential), len(judge.credential))
	delete(judge.credential)
	rivet.post(task.ref, verdict, Verdict{judge.id, yes})
}

@(private)
Verdict :: struct {
	id:  u64,
	yes: bool,
}

@(private)
verdict :: proc(ctx: ^rivet.Context, v: ^Vars, said: Verdict) {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	d := v.devices[said.id]
	if d == nil || d.session == nil || v.state != .Open {
		return
	}
	v.node.now = u64(now_ms()) // what it sends now is timed from now (see zsp's window)
	if said.yes {
		zsp.session_accept(d.session)
	} else {
		zsp.session_refuse(d.session)
	}
	settle_soon(v)
}

@(private)
device_of :: proc(v: ^Vars, conn: ^rivet.Conn) -> ^Device {
	for _, d in v.devices {
		if d.conn == conn {
			return d
		}
	}
	return nil
}

@(private)
opened :: proc(ctx: ^rivet.Context, v: ^Vars, conn: ^rivet.Conn) -> rivet.Error {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	space, ok := space_of(ctx)
	// The space it asks for, the last part of its path, is the actor's: a relay address for another space would else
	// reach this one, and be refused only by the handshake.
	asked := conn.request.path[strings.last_index_byte(conn.request.path, '/') + 1:]
	if !ok || asked != ctx.key[0] {
		rivet.socket_close(conn, 1008, "no such space")
		return nil
	}
	switch v.state {
	case .Stopping:
		rivet.socket_close(conn, 1012, "resume by reconnecting")
		return nil
	case .Failed:
		rivet.socket_close(conn, 1011, "this relay could not keep the space")
		rivet.sleep(ctx)
		return nil
	case .Closed:
		v.space = space
		if !open_space(v) {
			v.state = .Failed
			rivet.socket_close(conn, 1011, "this relay could not keep the space")
			rivet.sleep(ctx) // and opened again as it wakes
			return nil
		}
	case .Open:
	}
	// Room for it: else the oldest not ready is let go of for it, or it is refused. One not ready touches no other
	// session as it goes: none was told of it, nor said anything to it.
	unready := 0
	oldest: ^Device
	for _, d in v.devices {
		if d.due > 0 {
			unready += 1
			if oldest == nil || d.due < oldest.due {
				oldest = d
			}
		}
	}
	if unready >= config.unready_most || len(v.devices) >= config.sockets_most {
		if oldest == nil {
			rivet.socket_close(conn, 1013, "this relay has no room for another connection")
			return nil
		}
		drop(v, oldest, 1008)
	}
	v.next += 1
	d := new(Device)
	d.id, d.conn = v.next, conn
	d.due = now_ms() + i64(config.handshake_ms)
	v.devices[d.id] = d
	overdue(v, false)
	return nil
}

@(private)
received :: proc(ctx: ^rivet.Context, v: ^Vars, conn: ^rivet.Conn, data: []byte, binary: bool) {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	d := device_of(v, conn)
	if d == nil {
		return
	}
	if !binary {
		// A browser cannot send a WebSocket's own ping, so it says this; nothing else is said in text.
		if string(data) == "ping" {
			rivet.socket_send_text(conn, "pong")
		} else {
			d.ending = true
			settle_soon(v)
		}
		return
	}
	if v.state != .Open {
		return
	}
	v.node.now = u64(now_ms())
	// Its last words, if any, are said by the settle, and only once what it came to is kept.
	if !rc.received(d, &v.node, config.secret, data) {
		d.ending = true
	}
	settle_soon(v)
}

@(private)
gone :: proc(ctx: ^rivet.Context, v: ^Vars, conn: ^rivet.Conn, code: u16, reason: string) {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	d := device_of(v, conn)
	if d == nil {
		return
	}
	delete_key(&v.devices, d.id)
	if v.state == .Open {
		v.node.now = u64(now_ms())
		rc.closed(d)
	}
	free(d)
	settle_soon(v)
}

// Lets go of a connection, from this end: what it has said and not been heard of is not.
@(private)
drop :: proc(v: ^Vars, d: ^Device, code: u16, reason := "") {
	delete_key(&v.devices, d.id)
	if v.state == .Open {
		rc.closed(d)
	}
	rivet.socket_close(d.conn, code, reason)
	free(d)
}

// A settle, after whatever else has arrived by now: so that what came together is kept together, in one transaction.
@(private)
settle_soon :: proc(v: ^Vars) {
	if v.settle_due || v.state != .Open {
		return
	}
	v.settle_due = rivet.post(rivet.ref(v.ctx), settle_job, struct {}{})
}

@(private)
settle_job :: proc(ctx: ^rivet.Context, v: ^Vars, _: struct {}) {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	v.settle_due = false
	settle(v)
}

// Makes what has been accepted durable, then says what follows from it, a turn's worth to each, and is ready to sleep.
@(private)
settle :: proc(v: ^Vars) {
	if v.state != .Open {
		return
	}
	v.node.now = u64(now_ms()) // what it sends now is timed from now (see zsp's window)
	if !zsp.node_sync(&v.node) || v.node.store.failed || v.disk.failed {
		fail(v)
		return
	}
	counted(v)
	overdue(v, true)
	// One connection's end may give the others something to hear, so until nobody has anything.
	given := make(map[u64]int, context.temp_allocator)
	left := false
	for said := true; said; {
		said = false
		ids := slice.map_keys(v.devices, context.temp_allocator) or_else nil
		slice.sort(ids)
		for id in ids {
			d := v.devices[id] or_continue
			for given[id] < DRAIN_TURN {
				n := rc.take(d, &v.out)
				if n < 0 {
					drop(v, d, 1008)
					said = true
					break
				}
				if n == 0 {
					break
				}
				rivet.socket_send(d.conn, v.out[:n])
				given[id] += n
				said = true
			}
			if d2, still := v.devices[id]; still && given[id] >= DRAIN_TURN && !d2.ending {
				left = true
			}
		}
		for id in ids {
			if d, ok := v.devices[id]; ok && d.ending {
				drop(v, d, 1008)
				said = true
			}
		}
	}
	if v.node.store.failed || v.disk.failed {
		fail(v)
		return
	}
	overdue(v, false)
	if cap(v.out) > 64 << 10 {
		delete(v.out)
		v.out = nil
	}
	if left {
		settle_soon(v)
	}
	// Nobody connected, no roster ever kept, and nothing in the log: a space this relay serves no one of, perhaps none at
	// all, and which nobody has given anything (a device that sent anything before its roster was kept leaves it here).
	// It keeps nothing then, no more than an actor made for a key that is no space's: an actor that cost nothing durable.
	if len(v.devices) == 0 && v.roster == nil && zsp.store_tail(&v.node.store) == 0 {
		log.infof("zsp-relay %s: nobody is connected, nobody gave it a roster, and its log is empty: destroyed", hex(v.space[:]))
		close_space(v)
		v.state = .Stopping
		rivet.destroy_actor(v.ctx)
		return
	}
	// Writing has perhaps stopped: if nothing more happens for a moment, the log waking would replay is made short.
	if v.quiet != 0 {
		rivet.cancel_timer(v.ctx, v.quiet)
		v.quiet = 0
	}
	s := &v.node.store
	if zsp.store_tail(s) - s.checkpoint > config.quiet_tail || s.serial != s.serial_kept {
		v.quiet = rivet.after(v.ctx, time.Duration(config.quiet_ms) * time.Millisecond, quiet, struct {}{})
	}
}

@(private)
quiet :: proc(ctx: ^rivet.Context, v: ^Vars, _: struct {}) {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	v.quiet = 0
	if v.state != .Open {
		return
	}
	if !zsp.store_checkpoint(&v.node.store) {
		fail(v)
		return
	}
	settle(v)
}

// Connections whose session is not ready by their time are let go of, as zspd lets go of one after HANDSHAKE_WAIT: its
// handshake stalled, its Hello never came, or it waits on a policy that never answers. One timer, for the soonest.
// `drop`: let go of those whose time is up, or only time what is left.
@(private)
overdue :: proc(v: ^Vars, drop_late: bool) {
	now := now_ms()
	soonest := i64(0)
	ids := slice.map_keys(v.devices, context.temp_allocator) or_else nil
	for id in ids {
		d := v.devices[id]
		switch {
		case d.due == 0:
		case rc.ready(d):
			d.due = 0
		case drop_late && d.due <= now:
			drop(v, d, 1008)
		case soonest == 0 || d.due < soonest:
			soonest = d.due
		}
	}
	if soonest == v.handshake_at {
		return
	}
	if v.handshake != 0 {
		rivet.cancel_timer(v.ctx, v.handshake)
		v.handshake = 0
	}
	v.handshake_at = soonest
	if soonest != 0 {
		v.handshake = rivet.after(v.ctx, time.Duration(max(soonest - now, 0)) * time.Millisecond, handshake_due, struct {}{})
	}
}

@(private)
handshake_due :: proc(ctx: ^rivet.Context, v: ^Vars, _: struct {}) {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	v.handshake, v.handshake_at = 0, 0
	settle(v)
}

// Storage failed: what was not kept was not acknowledged, and every device still has it. Everyone is let go, and the
// actor sleeps, to open the space again from what is kept as it next wakes.
@(private)
fail :: proc(v: ^Vars) {
	log.errorf("zsp-relay %s: storage failed; letting everyone go, and sleeping", hex(v.space[:]))
	for _, d in v.devices {
		rivet.socket_close(d.conn, 1011, "this relay could not keep the space")
	}
	close_space(v)
	v.state = .Failed
	rivet.sleep(v.ctx)
}

@(private)
sleeping :: proc(ctx: ^rivet.Context, v: ^Vars) {
	context.allocator = runtime.heap_allocator()
	v.ctx = ctx
	defer v.ctx = nil
	// A checkpoint, so that waking replays nothing; it costs nothing if there is nothing since the last.
	if v.state == .Open && !zsp.store_checkpoint(&v.node.store) {
		log.errorf("zsp-relay %s: the checkpoint before sleeping failed: the next wake replays the log", hex(v.space[:]))
	}
	close_space(v)
	v.state = .Stopping
	delete(v.devices)
	delete(v.out)
}

@(private)
destroyed :: proc(ctx: ^rivet.Context, v: ^Vars) {
	sleeping(ctx, v)
}
