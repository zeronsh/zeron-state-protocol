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
	log_read :: proc(off: f64, ptr: [^]byte, len: int) -> i32 ---
	log_end :: proc() -> f64 ---
	log_drop :: proc(segment: f64) ---
	log_truncate :: proc(off: f64) ---
	log_sync :: proc() -> bool ---
	page_read :: proc(no: u32, ptr: rawptr) -> bool ---
	page_write :: proc(no: u32, ptr: [^]byte, len: int) -> bool ---
	page_sync :: proc() -> bool ---
	find_read :: proc(no: u32, ptr: rawptr) -> bool ---
	find_write :: proc(no: u32, ptr: [^]byte, len: int) -> bool ---
	find_sync :: proc() -> bool ---
	keep :: proc(what: u32, ptr: [^]byte, len: int) -> bool ---
	now :: proc() -> f64 ---
	dial :: proc(conn: u32, url: [^]byte, len: int) ---
	send :: proc(conn: u32, ptr: [^]byte, len: int) ---
	room :: proc(conn: u32) -> int ---
	backlog :: proc(conn: u32) -> int ---
	ping :: proc(conn: u32) ---
	hangup :: proc(conn: u32) ---
	say :: proc(level: u32, ptr: [^]byte, len: int) ---
}

ping_idle: f64 = 45_000
pong_wait: f64 = 15_000
handshake_wait: f64 = 15_000
SYNC_MOST :: 100 * time.Millisecond
MAX_PLAIN :: 60 << 10
NOISE_MOST :: 65535
MAX_GIVEN :: 64 << 20
PAGES_KEPT :: 2048
FIND_LINGER :: 10 * time.Second

Conn :: struct {
	id:        u32,
	session:   ^zsp.Session,
	dialer:    ^Dialer,
	handshake: ^zsp.Handshake,
	channel:   zsp.Channel,
	quiet_at:  f64,
	pinged:    bool,
	gone:      bool,
	admitted:  bool,
	gen:       u64,
	due:       f64,
}

Dialer :: struct {
	key:      zsp.Key32,
	url:      string,
	conn:     ^Conn,
	failures: int,
	due:      f64,
	dialed:   f64,
	standby:  ^Conn,
	renewing: bool,
	pinned:   bool,
	dropped:  bool,
}

Pages :: struct {
	hot, cold: map[u32]rawptr,
}

node: zsp.Node
keys: zsp.Keyring
credential: []byte
credential_gen: u64
conns: map[u32]^Conn
next_conn: u32 = 1
dialers: [dynamic]^Dialer
tree_pages, find_pages: Pages
message: [dynamic]byte
synced_at: time.Tick
sync_took: time.Duration
sync_due: Maybe(time.Tick)
found: ^Found
failed: bool
started: bool
clock_said: bool
kept_roster: bool

@(private)
Found :: struct {
	finder:  find.Finder,
	more:    bool,
	idle:    time.Tick,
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

@(private)
wipe :: proc(size: int) {
	if n := min(size, len(message)); n > 0 {
		crypto.zero_explicit(raw_data(message), n)
	}
}

@(export)
buffer :: proc "c" (size: int) -> [^]byte {
	context = ctx()
	if size < 0 || size > MAX_GIVEN || resize(&message, size) != nil {
		return nil
	}
	return raw_data(message)
}

@(private)
given :: proc(size: int, least := 0) -> ([]byte, bool) {
	if size < least || size > len(message) {
		return nil, false
	}
	return message[:size], true
}

@(export)
data :: proc "c" () -> [^]byte {
	return raw_data(message)
}

@(export)
held_bytes :: proc "c" () -> f64 {
	context = ctx()
	used := runtime.wasm_allocator_size() - runtime.wasm_allocator_free_space()
	pages := uint(len(tree_pages.hot) + len(tree_pages.cold) + len(find_pages.hot) + len(find_pages.cold)) * zsp.PAGE_SIZE
	return f64(used - min(used, pages))
}

@(export)
segment :: proc "c" () -> f64 {
	return f64(zsp.SEGMENT)
}

@(export)
identity :: proc "c" (secret: ^zsp.Key32, into: [^]byte) {
	context = ctx()
	k: zsp.Keyring
	zsp.keyring_init(&k, secret^)
	copy(into[:32], k.device[:])
	copy(into[32:64], k.signer[:])
	zsp.keyring_destroy(&k)
}

@(export)
start :: proc "c" (full: bool, age, bytes: f64, local: bool) -> bool {
	context = ctx()
	defer wipe(len(message))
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
			return .Failed
		},
		log_end = proc(_: rawptr) -> (u64, bool) {
			end := log_end()
			return u64(max(end, 0)), end >= 0
		},
		log_drop = proc(_: rawptr, segment: u64) {log_drop(f64(segment))},
		log_truncate = proc(_: rawptr, off: u64) {log_truncate(f64(off))},
		log_sync = proc(_: rawptr) -> bool {return log_sync()},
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
				zsp.session_accept(s, {{0, {.Read, .Write, .Call}, 0, nil}})
			} else {
				zsp.session_accept(s)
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

@(export)
held :: proc "c" () -> f64 {
	context = ctx()
	return f64(zsp.store_held(&node.store)) if started else 0
}

@(export)
member :: proc "c" () -> bool {
	context = ctx()
	return zsp.node_member(&node)
}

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

@(export)
adopt :: proc "c" (size: int) -> bool {
	context = ctx()
	b, ok := given(size)
	return ok && !failed && adopt_kept(b)
}

@(private)
adopt_kept :: proc(bytes: []byte) -> bool {
	kept_roster = false
	zsp.node_adopt(&node, bytes)
	return kept_roster
}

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

@(export)
credential_set :: proc "c" (size: int) {
	context = ctx()
	defer wipe(size)
	if !started {
		return
	}
	b, ok := given(size)
	if !ok {
		return
	}
	if len(b) == len(credential) && crypto.compare_constant_time(b, credential) == 1 {
		return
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
			d.due = min(d.due, max(t, d.dialed + REDIAL_SOONEST))
		case c.session == nil:
		case c.session.closing || c.gen == credential_gen:
		case d.renewing:
			if d.standby == nil {
				d.due = min(d.due, max(t, d.dialed + REDIAL_SOONEST))
			}
		case:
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

@(private)
mono :: proc() -> f64 {
	return f64(time.tick_now()._nsec) / 1e6
}

REDIAL_SOONEST :: 1000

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

@(export)
keepalive :: proc "c" (idle, wait, handshake: f64) {
	ping_idle, pong_wait, handshake_wait = idle, wait, handshake
}

@(export)
stop :: proc "c" () {
	context = ctx()
	if !started {
		return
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
		ok = false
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
		c.quiet_at = mono()
		c.pinged = false
	}
	if !ok && (c.session == nil || !c.session.closing) {
		conn_drop(c)
	} else if d := c.dialer; ok && d != nil && d.standby == c && c.session != nil && c.session.admitted {
		dialer_hand_over(d)
	} else if ok {
		dialer_answered(c)
	}
	zsp.store_flush(&node.store)
	if zsp.store_wants_checkpoint(&node.store) {
		sync()
	}
}

@(export)
heard :: proc "c" (id: u32) {
	context = ctx()
	if c := conns[id] or_else nil; c != nil && !c.gone {
		conn_heard(c)
	}
}

@(private)
conn_heard :: proc(c: ^Conn) {
	c.quiet_at = mono()
	c.pinged = false
	dialer_answered(c)
}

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

@(export)
closed :: proc "c" (id: u32) {
	context = ctx()
	c := conns[id] or_else nil
	if c == nil {
		return
	}
	c.gone = true
	conn_drop(c)
}

@(private)
conn_drop :: proc(c: ^Conn) {
	delete_key(&conns, c.id)
	if !c.gone {
		hangup(c.id)
	}
	stale := c.gen < credential_gen
	clean, waited, faulted := false, false, false
	if c.session != nil {
		faulted = c.session.fault != .None
		clean = c.session.admitted && !faulted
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
			d.renewing = false
		} else if d.renewing {
			dialer_failed(d, waited, stale)
		}
	} else if d != nil && d.conn == c {
		d.conn = nil
		if clean {
			d.failures = 0
		}
		if d.standby != nil {
			dialer_hand_over(d)
		} else {
			d.renewing = false
			dialer_failed(d, waited, stale)
		}
	}
	free(c)
}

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
		conn_drop(c)
	}
}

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

@(private)
dialer_failed :: proc(d: ^Dialer, waited := false, stale := false) {
	wait := 200 * f64(u64(1) << uint(min(d.failures, 8)))
	if waited {
		wait = 1000
	} else {
		d.failures += 1
	}
	jitter: [1]byte
	crypto.rand_bytes(jitter[:])
	t := mono()
	d.due = t + wait + wait * f64(jitter[0] % 64) / 128
	if stale {
		d.due = min(d.due, max(t, d.dialed + REDIAL_SOONEST))
	}
}

@(private)
dialer_twin :: proc(d: ^Dialer, t: f64) -> bool {
	for x in dialers {
		if x != d && x.key == d.key && dialer_alive(x, t) {
			return true
		}
	}
	return false
}

@(private)
dialer_alive :: proc(x: ^Dialer, t: f64) -> bool {
	c := x.conn
	if x.dropped || c == nil || c.session == nil || !c.session.ready || !c.session.admitted || c.session.closing {
		return false
	}
	return !c.pinged || t - c.quiet_at < pong_wait
}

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
				conn_drop(x)
			}
			if conn_late(c, t) {
				conn_drop(c)
				continue
			}
			quiet := t - c.quiet_at
			if c.pinged && quiet >= pong_wait {
				conn_drop(c)
				continue
			}
			if c.session != nil && c.session.ready && c.session.admitted {
				c.admitted = true
				for x in dialers {
					if x != d && x.key == d.key && dialer_alive(x, t) && dialer_preferred(x, d) {
						dialer_let_go(d)
						break
					}
				}
				if d.conn == nil {
					continue
				}
			}
			if !c.pinged && quiet >= ping_idle && c.admitted {
				c.pinged = true
				c.quiet_at = t
				ping(c.id)
			}
		}
	}
}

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

@(private)
dialer_hand_over :: proc(d: ^Dialer) {
	if d.dropped {
		dialer_let_go(d)
		return
	}
	x := d.standby
	was := d.conn
	d.conn, d.standby, d.renewing = x, nil, false
	if was != nil {
		conn_drop(was)
	}
	if x.session != nil && !zsp.session_promote(x.session) && !x.session.closing {
		conn_drop(x)
	}
}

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
	if x.unsaved > 0 && x.tailing && sync() && !find.index_save(x) {
		found.more ||= x.failed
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

@(private)
flush_links :: proc(ids: []u32) {
	links_flush()
	#reverse for r, i in relayed {
		relayed_flush(r)
		if r.link.state == .Closed {
			ordered_remove(&relayed, i)
			relayed_drop(r)
		}
	}
	for id in ids {
		if c := conns[id] or_else nil; c != nil {
			conn_flush(c)
		}
	}
}

@(export)
tick :: proc "c" () -> f64 {
	context = ctx()
	defer free_all(context.temp_allocator)
	if failed {
		return -2
	}
	t := now()
	m := mono()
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
		retain_more = zsp.node_retain(&node)
	}
	found_run(time.tick_now())
	ids := make([dynamic]u32, 0, len(conns), context.temp_allocator)
	for id in conns {
		append(&ids, id)
	}
	for id in ids {
		if c := conns[id] or_else nil; c != nil {
			conn_flush(c)
		}
	}
	flush_links(ids[:])
	zsp.store_flush(&node.store)
	if zsp.store_unsynced(&node.store) && sync_due == nil {
		sync_due = time.tick_add(synced_at, min(sync_took, SYNC_MOST))
	}
	if due, ok := sync_due.?; ok && time.tick_diff(due, time.tick_now()) >= 0 {
		if !sync() {
			return -2
		}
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
		if d.conn == nil && !d.dropped && !dialer_twin(d, m) {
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
	Scope = 1,
	Admit,
	Revoke,
	Subject,
	Admin,
	Owner,
	Relay,
}

@(private)
draft_has :: proc(d: ^zsp.Draft, scope: zsp.Scope) -> bool {
	for s in d.scopes {
		if s.id == scope {
			return true
		}
	}
	return false
}

NOT_STARTED :: -1
NO_SUCH :: -2
NOT_ADMIN :: -3
NOT_OWNER :: -4
UNSOUND :: -5
NOT_TAKEN :: -6
STORAGE :: -7
PARTIAL :: -8
BEHIND :: -9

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
	d := zsp.node_draft(&node)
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
			return NO_SUCH
		}
		rights := transmute(zsp.Rights)b[68] + {.Read}
		scope := zsp.Scope(u32le(b, 64))
		if !draft_has(&d, scope) {
			return NO_SUCH
		}
		zsp.draft_grant(&d, key(b, 0), key(b, 32), scope, rights)
	case .Revoke:
		device := key(b, 0)
		if m := zsp.roster_member(&node.roster, device); m == nil || m.owner {
			return NO_SUCH
		}
		scope := zsp.Scope(u32le(b, 32))
		if scope != 0 && !draft_has(&d, scope) {
			return NO_SUCH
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
	if zsp.draft_ends_writer(&d) && !zsp.store_whole(&node.store) {
		return PARTIAL
	}
	bytes, fault := zsp.roster_sign_fault(&keys, keys.root, &d, context.temp_allocator)
	if fault == .Behind {
		return BEHIND
	}
	if fault != .None {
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
	return result
}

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
