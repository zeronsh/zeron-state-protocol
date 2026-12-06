package host

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import "../pipe"
import "pkg:github.com/zeronsh/odinlibs/nbio"
import "../zsp"

// One thread, one event loop, no polling: between events the process is asleep in the kernel, and the
// only clock it ever sets is the nearest deadline something in flight has asked for.

SYNC_DELAY :: 100 * time.Millisecond // how long commits may wait to share an fsync
SHARED_BUFFER :: 64 << 10

Config :: struct {
	dir:          string,
	full:         bool, // replicate everything
	keep:         zsp.Keep, // if not, what to keep of what local clients no longer watch: see zsp/retain.odin
	relay:        bool, // hold no keys and serve any space the authenticator lets in
	listen:       Maybe(net.Endpoint), // WebSockets
	udp_port:     Maybe(int), // links, on this port or any if zero
	stun:         string, // host:port to ask for this machine's outside address
	credential:   string, // presented to relays
	// Authentication, which is wholly the embedder's: see zsp.Host.authenticate. `data` is passed back.
	data:         rawptr,
	authenticate: proc(data: rawptr, s: ^zsp.Session, credential: []byte),
	// On a relay, whether it serves a space at all: asked before anything is opened for it, or said to whoever asks for
	// it. Nil for any.
	serves:       proc(data: rawptr, space: zsp.Key32) -> bool,
	// No local space beside the spaces it opens (see local.odin): for a host that keeps only those, as a test of one
	// store's files does.
	no_local:     bool,
}

Host :: struct {
	using config: Config,
	secret:       zsp.Key32,
	device:       zsp.Key32,
	spaces:       [dynamic]^Space, // that it is of, and meets others in: every one but local
	local:        ^Space, // the device's own, which nothing but its local clients is let near: see local.odin
	local_refused: bool, // that it would not open, and was said: not tried again
	streams:      [dynamic]^Stream,
	inprocs:      [dynamic]^Inproc, // local clients in this process: see inproc.odin
	handshaking:  int, // of them, with no session ready yet
	failing:      int, // of them, whose WebSocket connection this end failed: see stream_fail
	listener:     net.TCP_Socket,
	dialers:      [dynamic]^Dialer,
	udp:          Udp,
	shared:       []byte, // everything is received into this
	sync_due:     time.Tick,
	syncing:      bool, // sync_due is set
	stopping:     bool, // atomic, as host_stop may be called from anywhere
	loop:         ^nbio.Event_Loop,
	waker:        Waker, // what host_stop wakes the loop by
	more:         bool, // a stream had more to send than one turn's worth: the loop does not wait
	turned:       bool, // host_turn has begun: dialers set up
	turning:      bool, // within host_turn: another, from what it calls, is refused
	loop_failed:  bool, // the event loop failed: host_run says so
	methods:      map[string]Host_Method, // that the host answers itself, in-process: see host_serve
	accepting:    ^nbio.Operation,
	accept_paused: bool, // the system had no room for another connection: accepting waits (see stream_accepted)
	accept_resume: time.Tick,
	accept_said:  bool, // and said so, once until one is accepted again
	streams_most: int, // streams at once, at most, leaving descriptors for the spaces' files: see stream_admit
	lock:         Dir_Lock, // of dir, held from host_init until host_destroy: see hold.odin
	disk:         Disk_Queue, // what the disk is doing that the loop does not wait for: see disk_queue.odin
}

Space :: struct {
	host: ^Host,
	node: zsp.Node,
	keys: zsp.Keyring,
	disk: File_Disk,
	dir:  string,
	seen: u64, // events already noticed by links_poke
	admitted: u64, // the roster whose members links were last held to: see peers_admitted
	warned: bool, // of a clock
	found: ^Found, // while anyone is asking anything
	retaining: bool, // has more to let go of at once
	calls: [dynamic]Host_Call, // whose end is the host
	relayed: [dynamic]^Relayed, // links through relays
	knocked: map[zsp.Key32]u64, // the newest knock heard from each device through relays: its dialler's stamp time
}

@(private)
file_in :: proc(dir, name: string) -> string {
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	return path
}

// What a read of a file came to: its bytes; that there certainly is none; or neither, a read that failed, which is no
// file's absence and is never taken for one (see read_file_said).
Read :: enum {
	Read,
	Absent,
	Failed,
}

// This machine's secret, created on first use: by whoever holds the directory (see hold.odin), as `held` says the caller
// does, or else holds it for the while, as a node starting does.
//
// It is this device, for good: a secret made in place of one that could not be read would end the device as every
// roster knows it, and nothing could bring it back. So one is made only where there certainly is none (.Absent), and
// made as a new file, never in place of one, not even of one another made meanwhile, which is then this device's
// (save_new). Any other failure to read it, as of a file this process may not read, a disk that fails, a file another
// holds open on Windows, or one of the wrong size, fails, and leaves the file as it is.
@(require_results)
device_secret :: proc(dir: string, held := false) -> (secret: zsp.Key32, ok: bool) {
	path := file_in(dir, "device.key")
	staging_clear(dir) // whatever a process that ended mid-save left there, as of zspd's files beside this one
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
		// Made, it may be, by whoever was starting meanwhile, which may hold the directory still, as a node does.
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
		// Made by another meanwhile, as by a process that did not hold the directory: that one is this device's.
		secret, read = device_secret_read(path)
		return secret, read == .Read
	}
	if !made {
		report(.Error, path, ": no secret could be made for this device")
	}
	return secret, made
}

// The device's secret as kept; or that there certainly is none; or neither, which is said: a secret not read.
@(private)
device_secret_read :: proc(path: string) -> (secret: zsp.Key32, read: Read) {
	data: []byte
	data, read = read_file_said(path, context.temp_allocator)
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

// Opens a space held by this machine. On a relay, any space may be opened by name.
space_open :: proc(h: ^Host, id: zsp.Key32) -> ^Space {
	id := id
	for s in h.spaces {
		if s.node.space == id {
			return s
		}
	}
	if h.local != nil && h.local.node.space == id {
		return nil // never one to meet others in
	}
	name := string(hex.encode(id[:], context.temp_allocator))
	s := space_load(h, id, file_in(h.dir, name), local = false)
	if s == nil {
		return nil
	}
	append(&h.spaces, s)
	// And beside it, a device's own: every node has one (see local.odin), and opens it with the first it is of. Should it
	// not open, this goes on without it, which is said.
	if !h.relay && !h.no_local && h.local == nil {
		_ = local_open(h)
	}
	return s
}

// Every space whose store the host keeps: those it is of, and its local one. Of this tick.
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

// A space's store, roster and keys, in dir, opened: the device's local space (see local.odin) or one it is of.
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
	// What the space keeps beside its store, read before anything else: the keys learnt, without which all sealed under
	// them is lost, and the roster, and the one before it. One that could not be read, or is not sound, is none of them
	// all the same: taken for none, as it was, the space went on without it, and kept what it learnt next in its place,
	// the keys learnt before and every roster's changes since lost for good. So the space does not open, and it is all
	// left as it is. Only one certainly not there is none.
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
	// The local space is full, whatever the host's others are: it has no other replica, to be level with or fetch from.
	if !zsp.node_init(&s.node, file_disk(&s.disk), id, keys, h.full || h.relay || local, roster = roster if roster_read == .Read else nil) {
		// What its store made of what it read is let go of, and the disk with it, and the directory, which a later try
		// would find held: as when the store opened, then could not go on, as on a log it could not make durable.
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
		file_disk_ahead(&s.disk, zsp.store_tail(&s.node.store)) // made before the log needs it, by the host's thread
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
		save         = proc(data: rawptr, _: u64, roster, keys: []byte) -> zsp.Save {
			// The roster first, then the keys: the keys are what the next start makes again of the roster and of the keys
			// kept before it, should their save be lost; the other way round, keys kept beside a roster that was not would
			// be held to without it, an empty keyring among them. What could not be kept is storage failed, and nothing
			// after it is kept: the node takes up nothing of it, says nothing more, an acknowledgement least of all, and
			// the host stops.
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
		// Nobody to dial, link to, signal or reach: whatever would, is not there to be called.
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

// Keeps a space's roster in its directory, and the one it follows as roster.old, unless what is kept there is it already,
// or later: as when whoever handed it over kept it first, or a later one is on its way to the node. Never the other way,
// which would make roster.old the newer, or keep one older than is had. With `after`, only if what is kept is that, as
// what it was drawn up from: else another's change made meanwhile would be lost. One keeps at a time, in any process,
// so that none decides on what another is replacing. Whether the roster kept is this one, and false for `ok` if what
// was to be written could not be.
roster_keep :: proc(dir: string, space: zsp.Key32, bytes: []byte, after: []byte = nil) -> (this, ok: bool) {
	serial := zsp.roster_claims(bytes, space) or_return
	sync.guard(&keeping) // as another process's lock does not keep out another thread of this one
	lock := file_lock(file_in(dir, "roster.lock")) or_return
	defer file_unlock(lock)
	path := file_in(dir, "roster")
	old, said := read_file_said(path, context.temp_allocator)
	if said == .Failed {
		// Which may be newer than this one: replaced, a roster's changes since, as who was let go of, would be undone.
		report(.Error, path, " could not be read: it is left as it is, and no roster is kept in its place (see README.md, on a store that will not open)")
		return false, false
	}
	read := said == .Read
	if after != nil && (!read || string(old) != string(after)) {
		return string(old) == string(bytes), true
	}
	if read {
		if kept, sound := zsp.roster_claims(old, space); sound && kept >= serial {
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
		// Its last checkpoint stands, and what it has kept: nothing is written to say more was.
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
	return u64(time.time_to_unix_nano(time.now()) / 1_000_000)
}

@(private)
now_us :: proc() -> pipe.Time {
	return pipe.Time(time.tick_now()._nsec / 1000)
}

// Holds the directory before anything in it is read or written, and lets go of it should anything fail: whoever comes
// second to a directory is told it is in use, and touches nothing there.
host_init :: proc(h: ^Host, config: Config) -> (started: bool) {
	h.config = config
	// Where the directory is as the system takes it, which is what is made and held, and all is kept in from then on.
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
	h.device = zsp.x25519_public(h.secret)
	h.shared = make([]byte, SHARED_BUFFER)
	// The event loop's first failure is its last, for the thread: so whether it can be made is found out first. Where it
	// is a ring the kernel keeps, one let go of by a process that has just ended may still count against what may be
	// kept, a while, and so many starting at once, as tests do, may wait for it.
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
		// nbio's listener, which, unlike core:net's, no process this one starts is handed (see host_hands_a_child_nothing),
		// may reuse a port its last owner died holding, as core:net's may.
		listener, err := nbio.listen_tcp(at)
		for tries := 0; err == net.Bind_Error.Address_In_Use && tries < 20; tries += 1 {
			// A process that died is still letting go of its ring.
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

// Turns the loop until the host stops: false if its event loop failed.
host_run :: proc(h: ^Host) -> bool {
	for host_turn(h) {
	}
	return !h.loop_failed
}

// Within a turn of any host on this thread: which shares one event loop, that no turn of any host may turn again.
@(private, thread_local)
turning_here: bool

// Whether this thread is within a turn of a host's: what waits for the loop may not, then.
host_turning :: proc() -> bool {
	return turning_here
}

// One turn of the loop, as host_run takes them: everything that follows from what came is done, and then the loop waits
// for what comes next, `most` at most, and takes it. For an embedder that turns the loop itself, as a game's frame does,
// with what is in this process speaking to the host (inproc.odin) on its thread, between turns. False, with nothing
// done, once the host is stopping, as it is once its storage fails, or if the loop failed; and if called from within a
// turn of any host on this thread, as by what a local client in this process is told, which must not wait for the loop
// it is called from.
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
		return false // as settling found storage failed, or a stop came meanwhile: nothing would wake a wait for it
	}
	wait := most if most == nbio.NO_TIMEOUT else max(most, 0)
	if due, ok := host_deadline(h); ok {
		until := max(time.tick_diff(time.tick_now(), due), 0)
		wait = until if wait == nbio.NO_TIMEOUT else min(wait, until) // NO_TIMEOUT is -1: no less than any
	}
	if h.more {
		wait = 0 // a stream had more to send than its turn: what came in meanwhile, and then its next turn
	}
	if loop_held_back() {
		wait = 0 // what it holds back goes to the system only by a tick that does not wait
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

// Has host_run return once what it is doing is done, from any thread, as one that hears a signal to stop: host_destroy
// then lets go of everything, writing down what was kept, as a process that stops politely should.
host_stop :: proc(h: ^Host) {
	sync.atomic_store(&h.stopping, true)
	waker_wake(h)
}

host_destroy :: proc(h: ^Host) {
	// Not turned meanwhile, as by what a local client in this process is told as it goes: as within a turn.
	h.turning = true
	defer h.turning = false
	if h.accepting != nil {
		nbio.remove(h.accepting)
	}
	// Closed whether or not an accept is under way: none is while accepting waits for room (see stream_accepted).
	if h.listener != {} {
		net.close(h.listener)
	}
	for len(h.streams) > 0 {
		stream_close(h.streams[0])
	}
	for len(h.inprocs) > 0 {
		inproc_free(h.inprocs[0], gone = true) // told it ended, as a WebSocket's client is by its socket closing
	}
	udp_close(h)
	for len(h.spaces) > 0 {
		space_close(pop(&h.spaces))
	}
	if h.local != nil {
		space_close(h.local)
		h.local = nil
	}
	disk_end(h) // each closed made all it had durable already: what was under way is only waited for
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
	// What was removed above (the accept, each stream's receive and send, the UDP sockets' polls, a dial) the system has
	// done with, so that the sockets closed with it are closed now, their ports another's to bind, though the loop goes
	// on, as it does for another host on this thread: on Linux io_uring's operations hold their sockets until the
	// removals reach the kernel, at the loop's next tick, and are done. Nothing is called back, of this host or another.
	nbio.end_removed()
	nbio.release_thread_event_loop()
	dir_unlock(h.lock) // last, once all it kept is written and let go of
	delete(h.dir)
}

@(private)
session_end :: proc(session: ^zsp.Session) {
	s := (^Space)(session.node.host.data)
	if session.fault == .Clock && !s.warned {
		s.warned = true // once is enough: dialling again is all there is to do until it is set
		report(.Warning, "this machine's clock and another's differ by more than a quarter of an hour: nothing passes between them")
	}
	report(.Debug, fmt.tprint("a session ended: ", session.role, " ", session.fault))
	zsp.session_close(session)
}

// Everything that follows from the events of one tick, once.
@(private)
host_settle :: proc(h: ^Host) {
	now := time.tick_now()
	ms := now_ms()
	// First, and then nothing more: whatever has failed may have let the store count as durable what is not, and what
	// would be said of it is not said.
	if host_failed(h) {
		return
	}
	// What the disk has made durable, which releases what waits for it: acknowledgements above all.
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
		// And at once, of a store with as many pages changed as a checkpoint is wanted for: else what one writes, which
		// the loop waits for, grows with how fast the log is written between syncs SYNC_DELAY apart.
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
		s.retaining = false
		if due := zsp.node_retain_due(&s.node); due != 0 && due <= ms {
			s.retaining = zsp.node_retain(&s.node) // a step at a time, others' turns between
		}
		ticks_mark(.Retain)
		found_run(s, now)
		ticks_mark(.Found)
		relayed_run(s, now)
		ticks_mark(.Relayed)
	}
	// Retaining or saving an index may have found storage failed: nothing goes out after that.
	if host_failed(h) {
		return
	}
	// What local clients in this process said, before anything goes out: so that all it has anyone told, peers, streams
	// and the pipes themselves, goes out this turn.
	inprocs_take(h)
	links_flush(h)
	ticks_mark(.Links_Flush)
	for s in h.spaces {
		#reverse for r, i in s.relayed {
			relayed_flush(r)
			if r.link.state == .Closed {
				ordered_remove(&s.relayed, i) // given up, or closed, as it sent: let go now, not when next looked at
				relayed_drop(r)
			}
		}
	}
	ticks_mark(.Relayed_Flush)
	// Last, so that what links had to say through relays goes out at once.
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
	// And again, for what failed meanwhile, as keeping a roster a link or a relay brought: the host stops now, not when
	// something next wakes it, and before a relay closes a space nobody is in, which would leave nothing to say so.
	if host_failed(h) {
		return
	}
	if h.relay {
		// A space nobody is in costs nothing.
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

// Whether a space's storage has failed, which stops the host.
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
		earliest(&due, &ok, time.tick_now())
	}
	for d in h.dialers {
		if t, set := dialer_deadline(d); set {
			earliest(&due, &ok, t)
		}
	}
	for s in stores(h) {
		if t, set := found_deadline(s, time.tick_now()); set {
			earliest(&due, &ok, t)
		}
		if s.retaining {
			earliest(&due, &ok, time.tick_now())
		} else if at := zsp.node_retain_due(&s.node); at != 0 {
			ms := now_ms()
			wait := min(at - min(at, ms), 24 * 3600 * 1000) // and looked at again in a day, which is soon enough
			earliest(&due, &ok, time.tick_add(time.tick_now(), time.Duration(wait) * time.Millisecond))
		}
	}
	if h.accept_paused {
		earliest(&due, &ok, h.accept_resume)
	}
	if inprocs_due(h) {
		earliest(&due, &ok, time.tick_now()) // said since the loop last looked, or to be said: at once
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
