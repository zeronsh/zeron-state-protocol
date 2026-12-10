package relay

import "base:runtime"
import "../../zsp"
import rc "../conn"

foreign import host "host"

@(default_calling_convention = "contextless")
foreign host {
	log_write :: proc(off: f64, ptr: [^]byte, len: int) -> bool ---
	log_read :: proc(off: f64, ptr: [^]byte, len: int) -> i32 ---
	log_end :: proc() -> f64 ---
	log_cut :: proc(lo, hi: f64) ---
	manifest_size :: proc() -> int ---
	manifest_read :: proc(ptr: [^]byte) ---
	manifest_write :: proc(ptr: [^]byte, len: int) -> bool ---
	cache_get :: proc(kind: u8, key: f64, ptr: [^]byte, len: int) -> bool ---
	cache_put :: proc(kind: u8, key: f64, ptr: [^]byte, len: int) ---
	cache_drop :: proc(kind: u8, lo, hi: f64) ---
	start :: proc(id: u32, kind: u8, number, off, len: f64, ptr: [^]byte, size: int) ---
	save_roster :: proc(ptr: [^]byte, len: int) ---
	authenticate :: proc(conn: u32, device: ^zsp.Key32, ptr: [^]byte, len: int) ---
	now :: proc() -> f64 ---
}

Conn :: struct {
	id:          u32,
	using state: rc.Conn,
}

node: zsp.Node
remote: zsp.Remote
secret: zsp.Key32
conns: map[u32]^Conn
message: [dynamic]byte

held_most: int
allowed_most: int

@(export)
init :: proc "c" (space_ptr, secret_ptr: ^zsp.Key32, before: [^]byte, before_len: int, roster: [^]byte, roster_len: int, page_budget, block_budget: int, local_keep, local_most, quiet_tail: f64) -> bool {
	context = runtime.default_context()
	secret = secret_ptr^
	h := zsp.Remote_Host {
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
		log_cut = proc(_: rawptr, lo, hi: u64) {log_cut(f64(lo), f64(hi))},
		log_sync = proc(_: rawptr) -> bool {return true},
		manifest_read = proc(_: rawptr) -> []byte {
			n := manifest_size()
			if n < 0 {
				return nil
			}
			b := make([]byte, n, context.temp_allocator)
			manifest_read(raw_data(b))
			return b
		},
		manifest_write = proc(_: rawptr, bytes: []byte) -> bool {
			return manifest_write(raw_data(bytes), len(bytes))
		},
		cache_get = proc(_: rawptr, kind: zsp.Cached, key: u64, into: []byte) -> bool {
			return cache_get(u8(kind), f64(key), raw_data(into), len(into))
		},
		cache_put = proc(_: rawptr, kind: zsp.Cached, key: u64, bytes: []byte) {
			cache_put(u8(kind), f64(key), raw_data(bytes), len(bytes))
		},
		cache_drop = proc(_: rawptr, kind: zsp.Cached, lo, hi: u64) {
			cache_drop(u8(kind), f64(lo), f64(hi))
		},
		start = proc(_: rawptr, op: ^zsp.Remote_Op) {
			ptr, size := raw_data(op.body), len(op.body)
			if op.kind == .Delete {
				ptr, size = ([^]byte)(raw_data(op.objects)), len(op.objects) * size_of(zsp.Remote_Object)
			}
			start(op.id, u8(op.kind), f64(op.number), f64(op.off), f64(op.len), ptr, size)
		},
		now = proc(_: rawptr) -> u64 {return u64(now())},
	}
	zsp.remote_open(&remote, h, page_budget, block_budget, u64(local_keep), u64(local_most)) or_return
	if quiet_tail > 0 {
		remote.quiet_tail = u64(quiet_tail)
	}
	node.store.remote = &remote
	disk := zsp.remote_disk(&remote)
	node.now = u64(now())
	zsp.node_init(&node, disk, space_ptr^, nil, true) or_return
	node.marks_needed = true
	remote.store = &node.store
	if roster_len > 0 {
		zsp.node_resume(&node, before[:before_len], roster[:roster_len])
	}
	node.host.save = proc(_: rawptr, _: u64, bytes, _: []byte) -> zsp.Save {
		save_roster(raw_data(bytes), len(bytes))
		return .Kept
	}
	node.host.authenticate = proc(_: rawptr, s: ^zsp.Session, credential: []byte) {
		for id, c in conns {
			if c.session == s {
				authenticate(id, &s.peer, raw_data(credential), len(credential))
				return
			}
		}
		zsp.session_refuse(s)
	}
	free_all(context.temp_allocator)
	return true
}

@(export)
failed :: proc "c" () -> bool {
	return node.store.failed
}

@(export)
buffer :: proc "c" (size: int) -> [^]byte {
	context = runtime.default_context()
	resize(&message, size)
	return raw_data(message)
}

@(export)
public :: proc "c" (secret_ptr, into: ^zsp.Key32) {
	context = runtime.default_context()
	into^ = zsp.x25519_public(secret_ptr^)
}

@(export)
opened :: proc "c" (id: u32) {
	context = runtime.default_context()
	c := new(Conn)
	c.id = id
	conns[id] = c
}

@(export)
most :: proc "contextless" (id: u32) -> int {
	c, ok := conns[id]
	return 0 if !ok else rc.most(c)
}

@(export)
ready :: proc "contextless" (id: u32) -> bool {
	c, ok := conns[id]
	return ok && rc.ready(c)
}

@(export)
most_handed :: proc "c" (id: u32) -> int {
	context = runtime.default_context()
	c, ok := conns[id]
	return 0 if !ok else c.most_handed
}

@(export)
most_waiting :: proc "c" (id: u32) -> int {
	context = runtime.default_context()
	c, ok := conns[id]
	return 0 if !ok else c.most_waiting
}

@(export)
most_allowed :: proc "c" (id: u32) -> int {
	context = runtime.default_context()
	c, ok := conns[id]
	return 0 if !ok else c.most_allowed
}

@(export)
limits :: proc "c" (budget, most: f64) {
	node.hand_budget = int(budget)
	node.hand_most = int(most)
}

@(export)
now_held :: proc "c" (id: u32) -> f64 {
	context = runtime.default_context()
	c, ok := conns[id]
	if !ok {
		return -1
	}
	return f64(rc.handed(c)) * 1e9 + f64(rc.waiting(c))
}

@(export)
now_allowed :: proc "c" (id: u32) -> int {
	context = runtime.default_context()
	c, ok := conns[id]
	return 0 if !ok else rc.allowance(c)
}

@(export)
most_held :: proc "c" () -> int {
	return held_most
}

@(export)
most_allowed_all :: proc "c" () -> int {
	return allowed_most
}

@(export)
due :: proc "c" (id: u32) -> f64 {
	context = runtime.default_context()
	c, ok := conns[id]
	if !ok {
		return 0
	}
	at := rc.due(c)
	return 0 if at == 0 else f64(at + 1)
}

@(export)
received :: proc "c" (id: u32, size: int) -> bool {
	context = runtime.default_context()
	c := conns[id] or_return
	if size > rc.most(c) {
		return false
	}
	node.now = u64(now())
	return rc.received(c, &node, secret, message[:size])
}

@(export)
present :: proc "c" () {
	context = runtime.default_context()
	zsp.presence_send(&node)
}

@(export)
verdict :: proc "c" (id: u32, yes: bool) {
	context = runtime.default_context()
	node.now = u64(now())
	c, ok := conns[id]
	if !ok || c.session == nil {
		return
	}
	if yes {
		zsp.session_accept(c.session)
	} else {
		zsp.session_refuse(c.session)
	}
}

@(export)
closed :: proc "c" (id: u32) {
	context = runtime.default_context()
	c, ok := conns[id]
	if !ok {
		return
	}
	delete_key(&conns, id)
	rc.closed(c)
	free(c)
}

@(export)
settle :: proc "c" () -> int {
	context = runtime.default_context()
	node.now = u64(now())
	defer free_all(context.temp_allocator)
	if !node.store.replaying {
		zsp.store_sync(&node.store)
	}
	zsp.node_retry(&node)
	zsp.remote_work(&remote)
	zsp.remote_ops(&remote)
	return 1 if node.store.more else 0
}

@(export)
quiet_due :: proc "c" () -> bool {
	context = runtime.default_context()
	return zsp.remote_quiet_due(&remote)
}

@(export)
quiet :: proc "c" () {
	context = runtime.default_context()
	zsp.remote_quiet(&remote)
}

@(export)
ops :: proc "c" () {
	context = runtime.default_context()
	zsp.remote_ops(&remote)
	free_all(context.temp_allocator)
}

@(export)
done :: proc "c" (id: u32, ok, absent: bool, size: int) {
	context = runtime.default_context()
	node.now = u64(now())
	zsp.remote_done(&remote, id, ok, absent, message[:size])
	free_all(context.temp_allocator)
}

@(export)
stats :: proc "c" () -> int {
	context = runtime.default_context()
	clear(&message)
	st := remote.stats
	for v in ([?]u64{u64(st.gets), u64(st.puts), u64(st.deletes), st.got, st.put, u64(st.checkpoints), u64(st.extents), u64(st.fetched_pages), u64(st.local_hits), u64(st.relocated), u64(len(node.store.dirty)), u64(st.log_gets), remote.uploaded, remote.local_from, zsp.store_tail(&node.store) if !node.store.replaying else 0, node.store.checkpoint, node.roster.serial}) {
		zsp.write_u64(&message, v)
	}
	return len(message)
}

@(export)
take :: proc "c" (id: u32) -> int {
	context = runtime.default_context()
	c, ok := conns[id]
	if !ok {
		return -1
	}
	node.now = u64(now())
	n := rc.take(c, &message)
	held_most = max(held_most, zsp.node_held(&node))
	allowed_most = max(allowed_most, c.most_allowed)
	return n
}

@(export)
data :: proc "c" () -> [^]byte {
	return raw_data(message)
}

@(export)
save :: proc "c" (id: u32) -> int {
	context = runtime.default_context()
	clear(&message)
	c, ok := conns[id]
	if !ok || !rc.save(c, &message) {
		return 0
	}
	return len(message)
}

@(export)
load :: proc "c" (id: u32, size: int) -> bool {
	context = runtime.default_context()
	c := new(Conn)
	c.id = id
	if !rc.load(c, &node, message[:size]) {
		free(c)
		return false
	}
	conns[id] = c
	return true
}

@(export)
rest :: proc "c" () {
	context = runtime.default_context()
	free_all(context.temp_allocator)
	zsp.remote_rest(&remote)
	if cap(message) > 64 << 10 {
		delete(message)
		message = {}
	}
}
