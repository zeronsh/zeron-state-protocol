package host

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

SYNC_DELAY :: 100 * time.Millisecond
SHARED_BUFFER :: 64 << 10

Config :: struct {
	dir:          string,
	full:         bool,
	keep:         zsp.Keep,
	relay:        bool,
	listen:       Maybe(net.Endpoint),
	udp_port:     Maybe(int),
	stun:         string,
	credential:   string,
	data:         rawptr,
	authenticate: proc(data: rawptr, s: ^zsp.Session, credential: []byte),
	serves:       proc(data: rawptr, space: zsp.Key32) -> bool,
	no_local:     bool,
}

Host :: struct {
	using config: Config,
	secret:       zsp.Key32,
	device:       zsp.Key32,
	spaces:       [dynamic]^Space,
	local:        ^Space,
	local_refused: bool,
	streams:      [dynamic]^Stream,
	inprocs:      [dynamic]^Inproc,
	handshaking:  int,
	failing:      int,
	listener:     net.TCP_Socket,
	dialers:      [dynamic]^Dialer,
	udp:          Udp,
	shared:       []byte,
	sync_due:     time.Tick,
	syncing:      bool,
	stopping:     bool,
	loop:         ^nbio.Event_Loop,
	waker:        Waker,
	more:         bool,
	turned:       bool,
	turning:      bool,
	loop_failed:  bool,
	methods:      map[string]Host_Method,
	accepting:    ^nbio.Operation,
	accept_paused: bool,
	accept_resume: time.Tick,
	accept_said:  bool,
	streams_most: int,
	lock:         Dir_Lock,
	disk:         Disk_Queue,
}

Space :: struct {
	host: ^Host,
	node: zsp.Node,
	keys: zsp.Keyring,
	disk: File_Disk,
	dir:  string,
	seen: u64,
	admitted: u64,
	warned: bool,
	version_warned: bool,
	found: ^Found,
	retaining: bool,
	forgot_before: u64,
	calls: [dynamic]Host_Call,
	relayed: [dynamic]^Relayed,
	knocked: map[zsp.Key32]u64,
}

@(private)
file_in :: proc(dir, name: string) -> string {
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	return path
}

Read :: enum {
	Read,
	Absent,
	Failed,
}

@(require_results)
device_secret :: proc(dir: string, held := false) -> (secret: zsp.Key32, ok: bool) {
	path := file_in(dir, "device.key")
	staging_clear(dir)
	read: Read
	switch secret, read = device_secret_read(path); read {
	case .Read:
		return secret, true
	case .Failed:
		return
	case .Absent:
	}
	if !held {
		start := dir_starting(dir) or_return
		defer dir_started(start)
		switch secret, read = device_secret_read(path); read {
		case .Read:
			return secret, true
		case .Failed:
			return
		case .Absent:
		}
		lock := dir_hold(dir) or_return
		defer dir_unlock(lock)
		return device_secret(dir, true)
	}
	crypto.rand_bytes(secret[:])
	made, there := save_new(path, secret[:])
	if there {
		secret, read = device_secret_read(path)
		return secret, read == .Read
	}
	if !made {
		report(.Error, path, ": no secret could be made for this device")
	}
	return secret, made
}

@(private)
device_secret_read :: proc(path: string) -> (secret: zsp.Key32, read: Read) {
	data: []byte
	data, read = read_file_said(path, context.temp_allocator)
	defer if len(data) > 0 {
		crypto.zero_explicit(raw_data(data), len(data))
	}
	switch read {
	case .Read:
		if len(data) != len(secret) {
			report(.Error, path, " is not a device's secret, not being 32 bytes: it is left as it is, and nothing starts (see README.md, on a store that will not open)")
			return {}, .Failed
		}
		copy(secret[:], data)
	case .Failed:
		report(.Error, path, " could not be read: it is left as it is, as no other secret may stand in for this device's, and nothing starts (see README.md, on a store that will not open)")
	case .Absent:
	}
	return
}

space_open :: proc(h: ^Host, id: zsp.Key32) -> ^Space {
	id := id
	for s in h.spaces {
		if s.node.space == id {
			return s
		}
	}
	if h.local != nil && h.local.node.space == id {
		return nil
	}
	name := string(hex.encode(id[:], context.temp_allocator))
	s := space_load(h, id, file_in(h.dir, name), local = false)
	if s == nil {
		return nil
	}
	append(&h.spaces, s)
	if !h.relay && !h.no_local && h.local == nil {
		_ = local_open(h)
	}
	return s
}

@(private)
stores :: proc(h: ^Host) -> []^Space {
	if h.local == nil {
		return h.spaces[:]
	}
	all := make([]^Space, len(h.spaces) + 1, context.temp_allocator)
	copy(all, h.spaces[:])
	all[len(h.spaces)] = h.local
	return all
}

@(private)
space_load :: proc(h: ^Host, id: zsp.Key32, dir: string, local: bool) -> ^Space {
	s := new(Space)
	s.host = h
	s.dir = strings.clone(dir)
	if !file_disk_open(&s.disk, s.dir, true) {
		delete(s.dir)
		free(s)
		return nil
	}
	s.disk.host = h
	staging_clear(s.dir)
	kept_read := Read.Absent
	keys_kept: []byte
	if !h.relay {
		keys_kept, kept_read = read_file_said(file_in(s.dir, "keys"), context.temp_allocator)
	}
	roster, roster_read := read_file_said(file_in(s.dir, "roster"), context.temp_allocator)
	before, before_read := read_file_said(file_in(s.dir, "roster.old"), context.temp_allocator)
	keys: ^zsp.Keyring
	if !h.relay {
		zsp.keyring_init(&s.keys, h.secret)
		keys = &s.keys
	}
	unread := ""
	switch {
	case kept_read == .Failed:
		unread = "keys"
	case kept_read == .Read && !zsp.keyring_load(keys, keys_kept):
		unread = "keys, not being sound,"
	case roster_read == .Failed:
		unread = "roster"
	case before_read == .Failed:
		unread = "roster.old"
	}
	if unread != "" {
		report(.Error, "the space's ", unread, " could not be read in ", s.dir, ": it is left as it is, and the space does not open (see README.md, on a store that will not open)")
		file_disk_close(&s.disk)
		zsp.keyring_destroy(&s.keys)
		delete(s.dir)
		free(s)
		return nil
	}
	s.node.now = now_ms()
	if !zsp.node_init(&s.node, file_disk(&s.disk), id, keys, h.full || h.relay || local, roster = roster if roster_read == .Read else nil) {
		if s.node.store.disk.close != nil {
			zsp.node_destroy(&s.node)
		} else {
			file_disk_close(&s.disk)
		}
		zsp.keyring_destroy(&s.keys)
		delete(s.dir)
		free(s)
		return nil
	}
	if s.node.store.remote == nil && s.node.store.disk.missed == nil {
		file_disk_ahead(&s.disk, zsp.store_tail(&s.node.store))
	}
	if s.node.becoming {
		report(.Info, "this store was a full replica's: it is one until it is level with another, and partial from then on")
	}
	zsp.node_keep(&s.node, h.keep)
	if roster_read == .Read {
		if !zsp.node_resume(&s.node, before, roster) {
			report(.Error, "the space's roster in ", s.dir, " is not sound: it is left as it is, and the space does not open (see README.md, on a store that will not open)")
			zsp.node_destroy(&s.node)
			zsp.keyring_destroy(&s.keys)
			delete(s.dir)
			free(s)
			return nil
		} else if !h.relay && !zsp.node_member(&s.node) {
			report(.Warning, "this device does not belong to the space")
		}
	}
	s.node.host = {
		data         = s,
		authenticate = space_authenticate,
		process      = proc(_: rawptr) -> u64 {return u64(os.get_pid())},
		save         = proc(data: rawptr, _: u64, roster, keys: []byte) -> zsp.Save {
			s := (^Space)(data)
			ticks_roster()
			since := ticks_now()
			made := file_disk_make(&s.disk)
			_, kept := roster_keep(s.dir, s.node.space, roster)
			ticks_disk(.Roster_Save, since)
			if !made || !kept {
				report(.Error, "could not keep the roster; stopping rather than going on with what may be lost")
				return .Failed
			}
			since = ticks_now()
			saved := keys == nil || save(file_in(s.dir, "keys"), keys)
			ticks_disk(.Keys_Save, since)
			if !saved {
				report(.Error, "could not keep the keys; stopping rather than going on with what may be lost")
				return .Failed
			}
			if serial, ok := zsp.roster_claims(roster, s.node.space); ok && debugging() {
				report(.Debug, "roster ", fmt.tprintf("%x", serial), " taken and kept")
			}
			return .Kept
		},
		adopted      = proc(data: rawptr) {
			dialers_refresh((^Space)(data).host)
		},
		signal       = links_signalled,
		presence     = proc(data: rawptr, online: []zsp.Key32) {
			links_greet((^Space)(data), online)
		},
		method       = host_method,
		flow         = host_flow,
		reach        = relayed_reach,
		link         = relayed_input,
		backlog      = stream_backlog,
		flush        = stream_push_for,
	}
	if local {
		s.node.local = true
		s.node.host.authenticate = local_authenticate
		s.node.host.adopted = nil
		s.node.host.signal = nil
		s.node.host.presence = nil
		s.node.host.reach = nil
		s.node.host.link = nil
	}
	if !h.relay {
		s.node.host.questions = questions(s)
	}
	return s
}

roster_keep :: proc(dir: string, space: zsp.Key32, bytes: []byte, after: []byte = nil) -> (this, ok: bool) {
	serial := zsp.roster_claims(bytes, space) or_return
	sync.guard(&keeping)
	lock := file_lock(file_in(dir, "roster.lock")) or_return
	defer file_unlock(lock)
	path := file_in(dir, "roster")
	old, said := read_file_said(path, context.temp_allocator)
	if said == .Failed {
		report(.Error, path, " could not be read: it is left as it is, and no roster is kept in its place (see README.md, on a store that will not open)")
		return false, false
	}
	read := said == .Read
	if after != nil && (!read || string(old) != string(after)) {
		return string(old) == string(bytes), true
	}
	if read {
		if kept, sound := zsp.roster_claims(old, space); sound && !zsp.serial_follows(kept, serial) {
			return string(old) == string(bytes), true
		}
		save(file_in(dir, "roster.old"), old) or_return
	}
	this = save(path, bytes)
	return this, this
}

@(private)
keeping: sync.Mutex

@(private)
space_authenticate :: proc(data: rawptr, s: ^zsp.Session, credential: []byte) {
	h := (^Space)(data).host
	switch {
	case h.authenticate != nil:
		h.authenticate(h.data, s, credential)
	case s.role != .Open:
		zsp.session_accept(s)
	case:
		zsp.session_refuse(s)
	}
}

space_close :: proc(s: ^Space) {
	found_close(s)
	calls_close(s)
	relayed_close(s)
	if s.node.failed {
		zsp.node_destroy(&s.node)
		zsp.keyring_destroy(&s.keys)
		delete(s.dir)
		free(s)
		return
	}
	if !zsp.store_sync(&s.node.store) {
		report(.Error, "could not sync the log")
	} else if s.node.keys != nil || zsp.store_tail(&s.node.store) - s.node.checkpoint > 1 << 20 {
		if !zsp.store_checkpoint(&s.node.store) {
			report(.Error, "could not write a checkpoint")
		}
	}
	zsp.node_destroy(&s.node)
	zsp.keyring_destroy(&s.keys)
	delete(s.dir)
	free(s)
}

@(require_results)
now_ms :: proc() -> u64 {
	return u64(time.time_to_unix_nano(wall_now()) / 1_000_000)
}

@(private)
now_us :: proc() -> pipe.Time {
	return pipe.Time(tick_now()._nsec / 1000)
}

host_init :: proc(h: ^Host, config: Config) -> (started: bool) {
	h.config = config
	real, found := dir_real(config.dir)
	if !found {
		report(.Error, "no directory is named" if config.dir == "" else "could not find ", config.dir)
		return false
	}
	h.dir = strings.clone(real)
	lock, held := dir_hold(h.dir)
	if !held {
		delete(h.dir)
		return false
	}
	h.lock = lock
	defer if !started {
		dir_unlock(h.lock)
		delete(h.dir)
	}
	secret, kept := device_secret(h.dir, true)
	if !kept {
		report(.Error, "could not read or make the device's key in ", h.dir)
		return false
	}
	h.secret = secret
	crypto.zero_explicit(&secret, size_of(secret))
	defer if !started {
		crypto.zero_explicit(&h.secret, size_of(h.secret))
	}
	h.device = zsp.x25519_public(h.secret)
	h.shared = make([]byte, SHARED_BUFFER)
	for tries := 0; !ring_free() && tries < 40; tries += 1 {
		time.sleep(50 * time.Millisecond)
	}
	if err := nbio.acquire_thread_event_loop(); err != nil {
		report(.Error, "the event loop failed: ", fmt.tprint(err))
		return false
	}
	h.loop = nbio.current_thread_event_loop()
	if !waker_init(h) {
		report(.Error, "the event loop failed")
		return false
	}
	if at, ok := h.listen.?; ok {
		listener, err := nbio.listen_tcp(at)
		for tries := 0; err == net.Bind_Error.Address_In_Use && tries < 20; tries += 1 {
			time.sleep(50 * time.Millisecond)
			listener, err = nbio.listen_tcp(at)
		}
		if err != nil {
			report(.Error, "could not listen there")
			return false
		}
		h.listener = listener
		h.streams_most = streams_most()
		h.accepting = nbio.accept_poly(listener, h, stream_accepted)
	}
	if port, ok := h.udp_port.?; ok {
		udp_open(h, port) or_return
	}
	return true
}

host_run :: proc(h: ^Host) -> bool {
	for host_turn(h) {
	}
	return !h.loop_failed
}

@(private, thread_local)
turning_here: bool

host_turning :: proc() -> bool {
	return turning_here
}

host_turn :: proc(h: ^Host, most := nbio.NO_TIMEOUT) -> bool {
	if sync.atomic_load(&h.stopping) || h.loop_failed || h.turning || turning_here {
		return false
	}
	h.turning, turning_here = true, true
	defer h.turning, turning_here = false, false
	if !h.turned {
		h.turned = true
		dialers_refresh(h)
		ticks_woke()
	}
	h.more = false
	host_settle(h)
	if sync.atomic_load(&h.stopping) {
		return false
	}
	wait := most if most == nbio.NO_TIMEOUT else max(most, 0)
	if due, ok := host_deadline(h); ok {
		until := max(time.tick_diff(tick_now(), due), 0)
		wait = until if wait == nbio.NO_TIMEOUT else min(wait, until)
	}
	if h.more {
		wait = 0
	}
	if loop_held_back() {
		wait = 0
	}
	ticks_end()
	if err := nbio.tick(wait); err != nil {
		report(.Error, "the event loop failed")
		h.loop_failed = true
		return false
	}
	ticks_woke()
	free_all(context.temp_allocator)
	ticks_mark(.Free)
	return true
}

host_stop :: proc(h: ^Host) {
	sync.atomic_store(&h.stopping, true)
	waker_wake(h)
}

host_destroy :: proc(h: ^Host) {
	h.turning = true
	defer h.turning = false
	if h.accepting != nil {
		nbio.remove(h.accepting)
	}
	if h.listener != {} {
		net.close(h.listener)
	}
	for len(h.streams) > 0 {
		stream_close(h.streams[0])
	}
	for len(h.inprocs) > 0 {
		inproc_free(h.inprocs[0], gone = true)
	}
	udp_close(h)
	for len(h.spaces) > 0 {
		space_close(pop(&h.spaces))
	}
	if h.local != nil {
		space_close(h.local)
		h.local = nil
	}
	disk_end(h)
	for d in h.dialers {
		dialer_free(d)
	}
	delete(h.streams)
	delete(h.inprocs)
	delete(h.spaces)
	delete(h.dialers)
	delete(h.shared)
	for method in h.methods {
		delete(method)
	}
	delete(h.methods)
	waker_destroy(h)
	nbio.end_removed()
	nbio.release_thread_event_loop()
	dir_unlock(h.lock)
	delete(h.dir)
	crypto.zero_explicit(&h.secret, size_of(h.secret))
}

@(private)
session_end :: proc(session: ^zsp.Session) {
	s := (^Space)(session.node.host.data)
	if session.fault == .Clock && !s.warned {
		s.warned = true
		report(.Warning, "this machine's clock and another's differ by more than a quarter of an hour: nothing passes between them")
	}
	if session.fault == .Version && !s.version_warned {
		s.version_warned = true
		report(.Warning, "a peer or relay of this space speaks a version of the protocol this build does not, and the session ended: the older of the two needs updating")
	}
	report(.Debug, fmt.tprint("a session ended: ", session.role, " ", session.fault))
	zsp.session_close(session)
}

@(private)
host_settle :: proc(h: ^Host) {
	now := tick_now()
	ms := now_ms()
	if host_failed(h) {
		return
	}
	disk_collect(h)
	for s in stores(h) {
		file_disk_settle(&s.disk)
	}
	if host_failed(h) {
		return
	}
	syncing := h.syncing && time.tick_diff(h.sync_due, now) >= 0
	if syncing {
		h.syncing = false
	}
	for s in stores(h) {
		if (syncing || zsp.store_checkpoint_due(&s.node.store)) && !zsp.node_sync_start(&s.node) {
			report(.Error, "storage failed; stopping rather than acknowledging what may be lost")
			sync.atomic_store(&h.stopping, true)
			return
		}
	}
	ticks_mark(.Sync)
	dialers_run(h, now)
	ticks_mark(.Dialers)
	links_run(h)
	ticks_mark(.Links)
	for s in stores(h) {
		s.node.now = ms
		if s.node.roster.serial & zsp.SERIAL_R2 == 0 && s.node.roster.serial != 0 && !s.node.local && !s.node.failed && zsp.node_renew(&s.node) {
			s.host.more = true
		}
		if !s.retaining {
			s.forgot_before = s.node.forgot
		}
		s.retaining = false
		if due := zsp.node_retain_due(&s.node); due != 0 && due <= ms {
			s.retaining = zsp.node_retain(&s.node)
			if !s.retaining && s.node.forgot != s.forgot_before && debugging() {
				report(.Debug, "forgot ", fmt.tprint(s.node.forgot - s.forgot_before), " cells no longer watched")
			}
		}
		ticks_mark(.Retain)
		found_run(s, now)
		ticks_mark(.Found)
		relayed_run(s, now)
		ticks_mark(.Relayed)
	}
	if host_failed(h) {
		return
	}
	inprocs_take(h)
	links_flush(h)
	ticks_mark(.Links_Flush)
	for s in h.spaces {
		#reverse for r, i in s.relayed {
			relayed_flush(r)
			if r.link.state == .Closed {
				ordered_remove(&s.relayed, i)
				relayed_drop(r)
			}
		}
	}
	ticks_mark(.Relayed_Flush)
	accept_resume(h, now)
	#reverse for s in h.streams {
		if s.due != {} && !stream_due(s, now) {
			stream_close(s)
			continue
		}
		if s.failing != {} && time.tick_diff(now, s.failing) <= 0 {
			stream_close(s)
			continue
		}
		stream_flush(s)
	}
	inprocs_give(h)
	ticks_mark(.Streams)
	if host_failed(h) {
		return
	}
	if h.relay {
		#reverse for s, i in h.spaces {
			busy := len(s.node.sessions) > 0
			for x in h.streams {
				busy ||= x.space == s
			}
			if !busy {
				unordered_remove(&h.spaces, i)
				space_close(s)
			}
		}
		ticks_mark(.Spaces)
	}
	for s in stores(h) {
		zsp.store_flush(&s.node.store)
		if zsp.store_unsynced(&s.node.store) && !h.syncing {
			h.syncing = true
			h.sync_due = time.tick_add(now, SYNC_DELAY)
		}
	}
	ticks_mark(.Store_Flush)
}

@(private)
host_failed :: proc(h: ^Host) -> bool {
	for s in stores(h) {
		if s.node.failed {
			report(.Error, "storage failed; stopping rather than going on with what may be lost")
			sync.atomic_store(&h.stopping, true)
			return true
		}
	}
	return false
}

@(private)
host_deadline :: proc(h: ^Host) -> (due: time.Tick, ok: bool) {
	earliest :: proc(due: ^time.Tick, ok: ^bool, t: time.Tick) {
		if !ok^ || t._nsec < due._nsec {
			due^ = t
			ok^ = true
		}
	}
	if h.syncing {
		earliest(&due, &ok, h.sync_due)
	}
	if len(h.disk.answers) > 0 {
		earliest(&due, &ok, tick_now())
	}
	for d in h.dialers {
		if t, set := dialer_deadline(d); set {
			earliest(&due, &ok, t)
		}
	}
	for s in stores(h) {
		if t, set := found_deadline(s, tick_now()); set {
			earliest(&due, &ok, t)
		}
		if s.retaining {
			earliest(&due, &ok, tick_now())
		} else if at := zsp.node_retain_due(&s.node); at != 0 {
			ms := now_ms()
			wait := min(at - min(at, ms), 24 * 3600 * 1000)
			earliest(&due, &ok, time.tick_add(tick_now(), time.Duration(wait) * time.Millisecond))
		}
	}
	if h.accept_paused {
		earliest(&due, &ok, h.accept_resume)
	}
	if inprocs_due(h) {
		earliest(&due, &ok, tick_now())
	}
	if h.handshaking > 0 || h.failing > 0 {
		for s in h.streams {
			if s.due != {} {
				earliest(&due, &ok, s.due)
			}
			if s.failing != {} {
				earliest(&due, &ok, s.failing)
			}
		}
	}
	if t := links_deadline(h); t != 0 {
		earliest(&due, &ok, time.Tick{i64(t) * 1000})
	}
	for s in h.spaces {
		if t := relayed_deadline(s); t != 0 {
			earliest(&due, &ok, time.Tick{i64(t) * 1000})
		}
	}
	return
}
