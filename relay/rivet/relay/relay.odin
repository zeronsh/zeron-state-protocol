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

Authenticate :: proc(data: rawptr, space, device: zsp.Key32, credential: []byte) -> bool

Config :: struct {
	secret:       zsp.Key32,
	authenticate: Authenticate,
	data:         rawptr,
	quiet_ms:     int,
	quiet_tail:   u64,
	handshake_ms: int,
	unready_most: int,
	sockets_most: int,
	hand_budget:  int,
	hand_most:    int,
	pool:         ^sd.Pool,
	options:      rivet.Options,
}

DRAIN_TURN :: 128 << 10

Space :: struct {}
actor :: rivet.Actor(Space, rivet.None, rivet.None){name = NAME}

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

public_key :: proc(secret: zsp.Key32) -> zsp.Key32 {
	return zsp.x25519_public(secret)
}

hex :: proc(b: []byte) -> string {
	DIGITS := "0123456789abcdef"
	out := make([]byte, 2 * len(b), context.temp_allocator)
	for x, i in b {
		out[2 * i], out[2 * i + 1] = DIGITS[x >> 4], DIGITS[x & 15]
	}
	return string(out)
}

State :: enum u8 {
	Closed,
	Open,
	Failed,
	Stopping,
}

Vars :: struct {
	ctx:          ^rivet.Context,
	state:        State,
	space:        zsp.Key32,
	node:         zsp.Node,
	disk:         sd.Sql_Disk,
	roster:       []byte,
	devices:      map[u64]^Device,
	next:         u64,
	out:          [dynamic]byte,
	settle_due:   bool,
	quiet:        rivet.Timer,
	handshake:    rivet.Timer,
	handshake_at: i64,
	ref:          rivet.Ref,
	held_most:    int,
	held_said:    int,
}

Device :: struct {
	id:          u64,
	conn:        ^rivet.Conn,
	using state: rc.Conn,
	due:         i64,
	ending:      bool,
	said_handed: int,
	said_waiting: int,
	said_allowed: int,
}

@(private)
now_ms :: proc() -> i64 {
	return time.time_to_unix_nano(time.now()) / 1e6
}

@(private)
migrate :: proc(ctx: ^rivet.Context, is_new: bool) -> rivet.Error {
	if _, ok := space_of(ctx); !ok {
		log.warnf("zsp-relay: an actor of key %q, which is no space's: destroyed", ctx.key[0] if len(ctx.key) > 0 else "")
		rivet.destroy_actor(ctx)
		return nil
	}
	rivet.sql_exec(ctx, "CREATE TABLE IF NOT EXISTS log (off INTEGER PRIMARY KEY, data BLOB NOT NULL)") or_return
	rivet.sql_exec(ctx, "CREATE TABLE IF NOT EXISTS pages (no INTEGER PRIMARY KEY, level INTEGER NOT NULL, data BLOB NOT NULL)") or_return
	rivet.sql_exec(ctx, "CREATE INDEX IF NOT EXISTS branches ON pages (no) WHERE level > 0") or_return
	rivet.sql_exec(ctx, "CREATE TABLE IF NOT EXISTS kept (name TEXT PRIMARY KEY, data BLOB NOT NULL)") or_return
	rivet.spawn(ctx, awaiting_a_device, struct {}{})
	return nil
}

@(private)
awaiting_a_device :: proc(task: ^rivet.Task, _: struct {}) {
	if rivet.task_wait(task, time.Duration(config.handshake_ms) * time.Millisecond) {
		rivet.post(task.ref, unclaimed, struct {}{})
	}
}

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

@(private)
space_of :: proc(ctx: ^rivet.Context) -> (space: zsp.Key32, ok: bool) {
	if len(ctx.key) != 1 || !is_space(ctx.key[0]) {
		return
	}
	bytes := zsp.hex_decode(transmute([]byte)ctx.key[0], context.temp_allocator) or_return
	copy(space[:], bytes)
	return space, true
}

@(private)
open_space :: proc(v: ^Vars) -> bool {
	began := time.tick_now()
	v.ref = rivet.ref(v.ctx)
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
	v.node.marks_needed = true
	v.node.hand_budget = config.hand_budget
	v.node.hand_most = config.hand_most
	v.node.host.data = v
	v.node.host.save = save_roster
	v.node.host.authenticate = authenticate
	st := v.disk.stats
	log.infof("zsp-relay %s: opened in %.1f ms: %d branches, %d log reads of %d bytes, %d pages read, log from %d to %d", hex(v.space[:]), time.duration_milliseconds(time.tick_since(began)), st.branches, st.log_reads, st.log_read, st.page_reads, v.node.store.checkpoint, zsp.store_tail(&v.node.store))
	v.state = .Open
	return true
}

@(private)
counted :: proc(v: ^Vars) {
	if !v.disk.counted && (v.roster != nil || zsp.store_tail(&v.node.store) > 0 || v.disk.stats.branches > 0) {
		sd.count(&v.disk)
	}
}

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

@(private)
save_roster :: proc(data: rawptr, _: u64, roster, _: []byte) -> zsp.Save {
	v := (^Vars)(data)
	ok: bool
	if v.roster != nil {
		ok = sd.keep(&v.disk, {"roster.old", "roster"}, {v.roster, roster})
	} else {
		ok = sd.keep(&v.disk, {"roster"}, {roster})
	}
	if !ok {
		return .Failed
	}
	delete(v.roster)
	v.roster = slice.clone(roster)
	log.infof("zsp-relay %s: kept a roster of %d bytes", hex(v.space[:]), len(roster))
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
	zsp.session_refuse(s)
}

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
	v.node.now = u64(now_ms())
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
			rivet.sleep(ctx)
			return nil
		}
	case .Open:
	}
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

@(private)
drop :: proc(v: ^Vars, d: ^Device, code: u16, reason := "") {
	delete_key(&v.devices, d.id)
	if v.state == .Open {
		rc.closed(d)
	}
	rivet.socket_close(d.conn, code, reason)
	free(d)
}

@(private)
most :: proc(v: ^Vars, d: ^Device) {
	if context.logger.lowest_level > .Debug {
		return
	}
	v.held_most = max(v.held_most, zsp.node_held(&v.node))
	if v.held_most >= v.held_said + 64 << 10 {
		v.held_said = v.held_most
		log.debugf("zsp-relay %s: at most %d bytes held for its devices at once", hex(v.space[:]), v.held_most)
	}
	if d.most_handed < d.said_handed + 64 << 10 && d.most_waiting < d.said_waiting + 64 << 10 && d.most_allowed <= d.said_allowed {
		return
	}
	d.said_handed, d.said_waiting, d.said_allowed = d.most_handed, d.most_waiting, d.most_allowed
	log.debugf("zsp-relay %s: device %d: at most %d bytes handed it and not marked as come, at most %d waiting, at most %d allowed", hex(v.space[:]), d.id, d.most_handed, d.most_waiting, d.most_allowed)
}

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

@(private)
settle :: proc(v: ^Vars) {
	if v.state != .Open {
		return
	}
	v.node.now = u64(now_ms())
	if !zsp.node_sync(&v.node) || v.node.store.failed || v.disk.failed {
		fail(v)
		return
	}
	counted(v)
	overdue(v, true)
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
			if d2, still := v.devices[id]; still {
				most(v, d2)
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
	if len(v.devices) == 0 && v.roster == nil && zsp.store_tail(&v.node.store) == 0 {
		log.infof("zsp-relay %s: nobody is connected, nobody gave it a roster, and its log is empty: destroyed", hex(v.space[:]))
		close_space(v)
		v.state = .Stopping
		rivet.destroy_actor(v.ctx)
		return
	}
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
	for _, d in v.devices {
		if at := i64(rc.due(d)); at != 0 && (soonest == 0 || at + 1 < soonest) {
			soonest = max(at + 1, now + 1)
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
