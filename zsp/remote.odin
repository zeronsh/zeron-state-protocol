package zsp

import "base:runtime"
import "core:hash/xxhash"
import "core:slice"

// A store in object storage, with the host's own storage as its cache: how a relay keeps a space that has no size.
//
// The log is written to the host's own storage, as any store's is, and is durable there. Once a stretch of it (an
// extent) is whole and durable it is put in object storage, and once the checkpoint is past it too, the host lets
// its own copy go. The trees are copy-on-write: at a checkpoint every changed page is put in object storage in one
// object, a pack, under numbers that say where it is (a page's number is its pack's generation << 20 | its slot),
// and no page is ever written twice. A small manifest in the host's own storage names the roots. A pack whose pages
// are all superseded is deleted; one that is mostly superseded has the rest copied on, by touching them, so that
// it soon is. Nothing is ever listed, and nothing is ever overwritten.
//
// Reads of what is not at hand answer "not yet" (see lazy.odin): the pages and stretches of log they wanted are
// fetched, several at a time and with their neighbours, and whatever waited for them is done again. The host's own
// storage keeps recently used pages and stretches too, so that a host woken from sleep has them at once.
//
// The host is a Remote_Host: synchronous calls on its own storage, and operations on object storage that it starts
// and answers with remote_done whenever they finish, in any order. Nothing is ever waited for.

PACK_SHIFT :: 20 // a pack holds at most 2^20 pages
TEMP_PAGES :: Page_No(1) << 62 // numbers for pages not yet in any pack
EXTENT :: #config(ZSP_EXTENT, min(SEGMENT / 4, 1 << 20)) // the log is put in object storage in pieces of this size
#assert(SEGMENT % EXTENT == 0 && EXTENT % LOG_BLOCK == 0)
LOG_BLOCK :: #config(ZSP_LOG_BLOCK, min(64 << 10, EXTENT)) // a read of the log fetches at least this much
LOCAL_KEEP :: #config(ZSP_LOCAL_KEEP, 4 << 20) // the log's latest bytes, kept by the host though in object storage: what is shown
// Checkpoints, each a put, wait while writing goes on until the log waking would replay is CHECKPOINT_TAIL long; once
// writing stops, there is one if it is longer than this. What hibernates wakes with little to replay, and what is
// written on and on is put a checkpoint every few megabytes, not every few hundred kilobytes.
QUIET_TAIL :: #config(ZSP_QUIET_TAIL, min(256 << 10, CHECKPOINT_TAIL / 4))
LOCAL_MOST :: 64 << 20 // the most of the log the host holds, should object storage fall behind, before writing waits for it
PAGE_RUN :: 16 // a read of a page fetches its neighbours in the pack too
HINT_SIZE :: 48
PACK_MAGIC :: 0x7a73_7070_6163_6b31 // "zsppack1", ending a pack
MANIFEST_MAGIC :: [8]byte{'z', 's', 'p', '-', 'm', 'a', 'n', '1'}
CHECKPOINT_HARD :: 4 * CHECKPOINT_DIRTY // changed pages past which writing waits for the checkpoint under way
REDELETE_AFTER :: #config(ZSP_REDELETE_AFTER, 60 * 60 * 1000) // milliseconds after which what was deleted is deleted again

Remote_Op_Kind :: enum u8 {
	Get_Pages, // number: pack; off, len: bytes of it
	Get_Log, // number: extent; off, len: bytes of it
	Get_Hints, // number: pack; off, len: its hints and what ends it
	Put_Pack, // number: pack; body
	Put_Extent, // number: extent; off, len: the log's bytes to put, from the host's own storage
	Delete, // objects
}

Remote_Object :: struct {
	number: u64,
	pack:   b64, // else an extent; as wide as the number, so that nothing lies between them
}

Remote_Op :: struct {
	id:      u32,
	kind:    Remote_Op_Kind,
	number:  u64,
	off:     u64,
	len:     u64,
	body:    []byte, // owned by the Remote
	objects: []Remote_Object, // owned by the Remote
}

Cached :: enum u8 {
	Page, // keyed by page number; a run of a pack's pages under the first
	Log, // keyed by offset
	Top, // as Page, of branches alone: kept whatever else is let go of, so that only leaves are ever fetched
}

Remote_Host :: struct {
	data:           rawptr,
	// The host's own storage, synchronous. The log there holds what is not yet in object storage, or is past the
	// checkpoint; writes are durable once log_sync has said so.
	log_write:      proc(data: rawptr, off: u64, bytes: []byte) -> bool,
	log_read:       proc(data: rawptr, off: u64, into: []byte) -> Log_Read, // a failure never taken for nothing there
	log_end:        proc(data: rawptr) -> (end: u64, known: bool), // never 0 for a log it could not look at
	log_cut:        proc(data: rawptr, lo, hi: u64), // forget lo <= offset < hi
	log_sync:       proc(data: rawptr) -> bool,
	manifest_read:  proc(data: rawptr) -> []byte, // temporary memory; nil if there is none
	manifest_write: proc(data: rawptr, bytes: []byte) -> bool, // durable when it returns
	// A cache in it, which may keep what it is given or not, and let it go whenever it likes.
	cache_get:      proc(data: rawptr, kind: Cached, key: u64, into: []byte) -> bool, // all of into, or nothing
	cache_put:      proc(data: rawptr, kind: Cached, key: u64, bytes: []byte),
	cache_drop:     proc(data: rawptr, kind: Cached, lo, hi: u64),
	// Object storage, asynchronous: answered by remote_done, whenever, in any order.
	start:          proc(data: rawptr, op: ^Remote_Op),
	now:            proc(data: rawptr) -> u64, // milliseconds
}

// What it cost, for whoever measures.
Remote_Stats :: struct {
	gets, puts, deletes:       int, // operations started on object storage
	got, put:                  u64, // bytes
	checkpoints, extents:      int,
	fetched_pages, local_hits: int,
	relocated:                 int, // pages copied on out of packs mostly superseded
	log_gets:                  int, // of the gets, of the log
}

Redelete :: struct {
	object: Remote_Object,
	at:     u64, // milliseconds
}

@(private)
Upload :: struct {
	op:       u32, // zero for nothing to put: a segment that ended before
	from, to: u64,
	done:     bool,
}

UPLOADS :: 4 // extents put at once

@(private)
Cached_Page :: struct {
	pg:   ^Page,
	used: u64,
}

@(private)
Log_Block :: struct {
	bytes: []byte, // shorter than LOG_BLOCK where the object ends
	used:  u64,
	read:  bool, // since it came: else it was read ahead, and is yet to be
}

// A reader reading on through the log, as a device catching up does: read further ahead of each time it reads on.
@(private)
Read_Stream :: struct {
	to:    u64, // where what was last fetched for it ends
	ahead: u64, // how far beyond what is wanted it reads
	used:  u64,
}

READ_STREAMS :: 4 // readers read ahead of at once, each as though alone
UNREAD_KEPT :: 2 * EXTENT / LOG_BLOCK // blocks read ahead and not yet read, kept whatever the budget

@(private)
Inflight :: struct {
	op:        u32,
	gen:       u64,
	header:    Header,
	packs:     Page_No, // its root
	pages:     u64, // in its pack
	accounted: int, // of pending
	dead:      int, // of dead
	victims:   []u64, // segments dropped once it is durable
	deletes:   [dynamic]Remote_Object,
}

@(private)
Pack_GC :: struct {
	gen:     u64, // the pack being emptied, if any
	total:   u64, // its pages
	active:  bool,
	hints:   []byte, // owned
	slot:    int,
	asked:   bool,
}

Remote :: struct {
	host:          Remote_Host,
	store:         ^Store,
	missed:        int,
	unguarded:     int, // reads that missed outside any step: each a fault, and the store fails
	stats:         Remote_Stats,

	// As the manifest says.
	header:        Header,
	header_page:   Page,
	next_gen:      u64,
	uploaded:      u64, // the log before this is in object storage, or in segments dropped
	local_from:    u64, // the host's own storage holds the log from here on
	packs:         Tree, // generation -> {live pages, pages}
	packs_kept:    Page_No, // its root, as the manifest says
	kept_gen:      u64, // the latest pack the manifest names; those after it, before next_gen, were never made durable
	kept_pages:    u64, // how many pages it has
	deletes:       [dynamic]Remote_Object, // named in the manifest until deleted
	// What was deleted is deleted again an hour later, as is what was put and never named: a put under way when a host
	// died may yet land, and the hour is longer than any put lives.
	redelete:      [dynamic]Redelete,

	// At hand.
	pages:         map[Page_No]Cached_Page,
	blocks:        map[u64]Log_Block,
	ends:          map[u64]u64, // extent -> known short end offset (< EXTENT) in a rolled segment
	tick:          u64,
	rested:        u64, // the tick at the last rest
	page_budget:   int,
	quiet_tail:    u64, // QUIET_TAIL, or as the host says
	local_keep:    u64, // LOCAL_KEEP, or less where the host's storage is small
	local_most:    u64, // LOCAL_MOST, or less: the most of the log the host holds before writing waits; zero, where there is no
	// object storage to wait for, for none: the host's storage fills, and fails, as it would
	block_budget:  int,

	// Being fetched, and wanted.
	next_op:       u32,
	ops:           map[u32]^Remote_Op,
	want_pages:    map[Page_No]struct{},
	asked:         map[Page_No]struct{}, // of those, what a step read first: named, and so in its pack, until fetched
	want_blocks:   map[u64]struct{},
	getting_pages: map[u64]u32, // a run's first page -> op
	getting_blocks: map[u64]u32, // a block -> op
	streams:       [READ_STREAMS]Read_Stream,
	ready:         [dynamic]^Remote_Op, // started by remote_ops

	// The checkpoint under way, if any, and the bookkeeping that precedes one.
	inflight:      Maybe(Inflight),
	flushing:      map[Page_No]^Page, // its pages, under their numbers
	want_checkpoint: bool,
	accounted:     int, // of the store's pending
	dead:          [dynamic]u64, // packs all superseded
	entry:         bool, // the next pack's entry is in packs
	gone:          [dynamic]u64, // segments evacuated whose waste the next pack forgets: what it lets go of

	uploads:       [dynamic]Upload, // extents being put, in order
	upload_next:   u64, // where the next begins
	gc:            Pack_GC,
	gc_after:      u64, // no pack is chosen to be emptied until the one after this is durable
}

// Opens the remote side: what the manifest says, before store_open.
remote_open :: proc(r: ^Remote, host: Remote_Host, page_budget := 4096, block_budget := 256, local_keep: u64 = LOCAL_KEEP, local_most: u64 = LOCAL_MOST) -> bool {
	r.host = host
	r.page_budget, r.block_budget = page_budget, block_budget
	r.quiet_tail = QUIET_TAIL
	remote_limits(r, local_keep, local_most)
	r.next_gen = 1
	if bytes := host.manifest_read(host.data); bytes != nil {
		remote_manifest_read(r, bytes) or_return
	}
	// Pages of a pack never made durable may have been cached by nobody, but are let go of all the same; and the pack,
	// should it have been put, is deleted, now and again a while later.
	host.cache_drop(host.data, .Page, (r.kept_gen + 1) << PACK_SHIFT, max(u64))
	host.cache_drop(host.data, .Top, (r.kept_gen + 1) << PACK_SHIFT, max(u64))
	for g in r.kept_gen + 1 ..< r.next_gen {
		append(&r.deletes, Remote_Object{g, true})
		remote_redelete(r, {g, true})
	}
	// What was being deleted is deleted, and again later, should a put that was under way land after; and whatever the
	// host kept of it goes, as it would have at the commit that named it, had the host lived to.
	for d in r.deletes {
		remote_redelete(r, d)
		if d.pack {
			host.cache_drop(host.data, .Page, d.number << PACK_SHIFT, (d.number + 1) << PACK_SHIFT)
			host.cache_drop(host.data, .Top, d.number << PACK_SHIFT, (d.number + 1) << PACK_SHIFT)
		} else {
			host.cache_drop(host.data, .Log, d.number * EXTENT, (d.number + 1) * EXTENT)
		}
	}
	if len(r.deletes) > 0 {
		remote_delete(r, r.deletes[:])
	}
	// What the host kept of the log before where it now begins, as when it died before letting go of it, goes.
	if r.local_from > 0 {
		host.log_cut(host.data, 0, r.local_from)
	}
	// The latest pack begins with the branches it changed, the roots of every tree among them: asked for at once, they
	// are at hand in one read, rather than a read a level as each tree is first gone down. Unless the host has them.
	// Branches come first in a pack: where the first run is at hand, and its last page is no branch, there are none past it.
	if r.kept_gen > 0 {
		first := r.kept_gen << PACK_SHIFT
		probe: Page
		have := remote_cached(r, first, &probe)
		if !have {
			r.want_pages[first] = {}
		}
		if r.kept_pages > PAGE_RUN {
			bytes := ([^]byte)(&probe)[:size_of(Page)]
			last := first + PAGE_RUN - 1
			branches_on := !have || (host.cache_get(host.data, .Top, last, bytes) && page_sound(&probe, last) && probe.level > 0)
			if branches_on && !remote_cached(r, first + PAGE_RUN, &probe) {
				r.want_pages[first + PAGE_RUN] = {}
			}
		}
	}
	return true
}

// How much of the log the host keeps, and holds before writing waits. Waiting is never for ever: past what is kept,
// there is always a whole extent to put in object storage, which lets the host let go of it.
remote_limits :: proc(r: ^Remote, keep, most: u64) {
	r.local_keep, r.local_most = keep, most
	if most > 0 {
		r.local_most = max(most, keep + 2 * EXTENT)
	}
}

remote_close :: proc(r: ^Remote) {
	for _, c in r.pages {
		free(c.pg)
	}
	for _, b in r.blocks {
		delete(b.bytes)
	}
	for _, pg in r.flushing {
		free(pg)
	}
	for _, op in r.ops {
		remote_op_free(op)
	}
	if f, ok := r.inflight.?; ok {
		delete(f.victims)
		delete(f.deletes)
	}
	delete(r.pages)
	delete(r.blocks)
	delete(r.ends)
	delete(r.flushing)
	delete(r.ops)
	delete(r.want_pages)
	delete(r.asked)
	delete(r.want_blocks)
	delete(r.getting_pages)
	delete(r.getting_blocks)
	delete(r.ready)
	delete(r.deletes)
	delete(r.redelete)
	delete(r.uploads)
	delete(r.dead)
	delete(r.gone)
	delete(r.gc.hints)
	r^ = {}
}

@(private)
remote_op_free :: proc(op: ^Remote_Op) {
	delete(op.body)
	delete(op.objects)
	free(op)
}

// The store's disk, which store_open is given. Set store.remote to the Remote first.
remote_disk :: proc(r: ^Remote) -> Disk {
	return {
		data = r,
		log_write = proc(data: rawptr, off: u64, bytes: []byte) -> bool {
			r := (^Remote)(data)
			return r.host.log_write(r.host.data, off, bytes)
		},
		log_read = remote_log_read,
		log_end = proc(data: rawptr) -> (u64, bool) {
			r := (^Remote)(data)
			end, known := r.host.log_end(r.host.data)
			return max(end, r.local_from), known
		},
		log_drop = proc(data: rawptr, segment: u64) {
			unreachable() // the remote checkpoint drops what it drops itself
		},
		log_truncate = proc(data: rawptr, off: u64) {
			r := (^Remote)(data)
			assert(off >= r.local_from)
			r.host.log_cut(r.host.data, off, max(u64))
		},
		log_sync = proc(data: rawptr) -> bool {
			r := (^Remote)(data)
			return r.host.log_sync(r.host.data)
		},
		page = remote_page,
		page_write = proc(data: rawptr, no: Page_No, bytes: []byte) -> bool {
			return false // the remote checkpoint writes what it writes itself
		},
		page_sync = proc(data: rawptr) -> bool {return false},
		close = proc(data: rawptr) {},
		missed = proc(data: rawptr) -> int {
			return (^Remote)(data).missed
		},
	}
}

@(private)
remote_miss :: proc(r: ^Remote) {
	r.missed += 1
	if r.store != nil && !r.store.pager.step {
		// Whatever read this would believe what stood in for it. Better to stop than to believe it.
		r.unguarded += 1
		r.store.failed = true
	}
}

// ---------------------------------------------------------------- pages

// Whether the host keeps a page, among the tops or the rest.
@(private)
remote_cached :: proc(r: ^Remote, no: Page_No, into: ^Page) -> bool {
	bytes := ([^]byte)(into)[:size_of(Page)]
	for kind in ([?]Cached{.Page, .Top}) {
		if r.host.cache_get(r.host.data, kind, no, bytes) && page_sound(into, no) {
			return true
		}
	}
	return false
}

// Keeps a run of a pack's pages, its branches (which come first in a pack) among the tops.
@(private)
remote_keep :: proc(r: ^Remote, first: Page_No, bytes: []byte) {
	tops := 0
	for at := 0; at + PAGE_SIZE <= len(bytes); at += PAGE_SIZE {
		probe: Page
		copy(([^]byte)(&probe)[:size_of(Page)], bytes[at:])
		if probe.level == 0 {
			break
		}
		tops += 1
	}
	if tops > 0 {
		r.host.cache_put(r.host.data, .Top, first, bytes[:tops * PAGE_SIZE])
	}
	if tops * PAGE_SIZE < len(bytes) {
		r.host.cache_put(r.host.data, .Page, first + u64(tops), bytes[tops * PAGE_SIZE:])
	}
}

@(private)
remote_page :: proc(data: rawptr, no: Page_No) -> ^Page {
	r := (^Remote)(data)
	if no < HEADER_PAGES {
		return &r.header_page
	}
	if pg, ok := r.flushing[no]; ok {
		return pg
	}
	r.tick += 1
	if c, ok := &r.pages[no]; ok {
		c.used = r.tick
		return c.pg
	}
	pg := new(Page)
	if remote_cached(r, no, pg) {
		r.pages[no] = {pg, r.tick}
		r.stats.local_hits += 1
		return pg
	}
	free(pg)
	r.want_pages[no] = {}
	// Read by a step that has read nothing in place of what was not at hand: the page is named, and must be in its pack.
	// Else what stood in may have named it, and it may be nothing.
	if s := r.store; s != nil && s.pager.step && !step_doubtful(s) {
		r.asked[no] = {}
	}
	remote_miss(r)
	return &EMPTY_PAGE
}

// Whether a page read back is the one that was written under that number.
@(private)
page_sound :: proc(pg: ^Page, no: Page_No) -> bool {
	if pg.number != no {
		return false
	}
	check := pg.check
	pg.check = 0
	sum := xxhash.XXH32(([^]byte)(pg)[:size_of(Page)])
	pg.check = check
	return sum == check
}

@(private)
page_seal :: proc(pg: ^Page, no: Page_No) {
	pg.number = no
	pg.check = 0
	pg.check = xxhash.XXH32(([^]byte)(pg)[:size_of(Page)])
}

// ---------------------------------------------------------------- the log

@(private)
remote_log_read :: proc(data: rawptr, off: u64, into: []byte) -> Log_Read {
	r := (^Remote)(data)
	if len(into) == 0 {
		return .Read
	}
	end := off + u64(len(into))
	if off >= r.local_from {
		return r.host.log_read(r.host.data, off, into)
	}
	ok, missing := true, false
	if end > r.local_from {
		switch r.host.log_read(r.host.data, r.local_from, into[r.local_from - off:]) {
		case .Read:
		case .Absent:
			ok = false
		case .Failed:
			return .Failed
		}
	}
	for at := off; at < min(end, r.local_from); {
		b := at / LOG_BLOCK * LOG_BLOCK
		upto := min(end, r.local_from, b + LOG_BLOCK)
		if end_at, known := r.ends[b / EXTENT]; known && upto > b / EXTENT * EXTENT + end_at {
			ok = false // the extent ended before: there is nothing there
			at = upto
			continue
		}
		block, have := remote_block(r, b)
		if !have {
			missing = true
		} else if u64(len(block)) < upto - b {
			ok = false // the object ends before: there is nothing there
		} else {
			copy(into[at - off:], block[at - b:upto - b])
		}
		at = upto
	}
	if missing {
		remote_miss(r)
		return .Absent
	}
	return .Read if ok else .Absent
}

@(private)
remote_block :: proc(r: ^Remote, b: u64) -> (bytes: []byte, ok: bool) {
	r.tick += 1
	if c, have := &r.blocks[b]; have {
		c.used, c.read = r.tick, true
		// Reading on through what was read ahead: past half of it, the next stretch is asked for, so that it has come
		// by the time it is wanted.
		for st in r.streams {
			if st.ahead >= 2 * LOG_BLOCK && b < st.to && b + st.ahead / 2 >= st.to && st.to < r.local_from && st.to not_in r.blocks && st.to not_in r.getting_blocks {
				r.want_blocks[st.to] = {}
			}
		}
		return c.bytes, true
	}
	// The host's own cache holds whole blocks only.
	buf := make([]byte, LOG_BLOCK)
	if r.host.cache_get(r.host.data, .Log, b, buf) {
		r.blocks[b] = {buf, r.tick, true}
		r.stats.local_hits += 1
		return buf, true
	}
	delete(buf)
	r.want_blocks[b] = {}
	return nil, false
}

// ---------------------------------------------------------------- fetching

// Starts fetching what steps have wanted, a run at a time, and whatever else is due: call after every burst.
remote_ops :: proc(r: ^Remote) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if len(r.want_pages) > 0 {
		runs := make([dynamic]u64, context.temp_allocator)
		for no in r.want_pages {
			first := no &~ (PAGE_RUN - 1) // the run it is in, of its pack
			if first not_in r.getting_pages && !slice.contains(runs[:], first) {
				append(&runs, first)
			}
		}
		clear(&r.want_pages)
		slice.sort(runs[:])
		for i := 0; i < len(runs); {
			// Adjacent runs of one pack, one read.
			j := i + 1
			for j < len(runs) && runs[j] == runs[j - 1] + PAGE_RUN && runs[j] >> PACK_SHIFT == runs[i] >> PACK_SHIFT && j - i < 32 {
				j += 1
			}
			first := runs[i]
			op := remote_op(r, .Get_Pages)
			op.number = first >> PACK_SHIFT
			op.off = (first & (1 << PACK_SHIFT - 1)) * PAGE_SIZE
			op.len = u64(j - i) * PAGE_RUN * PAGE_SIZE
			for k in i ..< j {
				r.getting_pages[runs[k]] = op.id
			}
			remote_start(r, op)
			i = j
		}
	}
	if len(r.want_blocks) > 0 {
		blocks := make([dynamic]u64, context.temp_allocator)
		for b in r.want_blocks {
			if b not_in r.getting_blocks {
				append(&blocks, b)
			}
		}
		clear(&r.want_blocks)
		slice.sort(blocks[:])
		for i := 0; i < len(blocks); {
			j := i + 1
			for j < len(blocks) && blocks[j] == blocks[j - 1] + LOG_BLOCK && blocks[j] / EXTENT == blocks[i] / EXTENT {
				j += 1
			}
			// Reading on from where the last read ended, as a device catching up does: read further ahead each time, up
			// to the rest of the extent; else a little.
			first, end := blocks[i], blocks[j - 1] + LOG_BLOCK
			st: ^Read_Stream
			for &c in r.streams {
				if c.to == first {
					st = &c
					break
				}
			}
			if st != nil {
				st.ahead = min(max(st.ahead, LOG_BLOCK) * 2, EXTENT)
			} else {
				// A reader not reading on from where any other was: in place of the one longest unheard of.
				st = &r.streams[0]
				for &c in r.streams[1:] {
					if c.used < st.used {
						st = &c
					}
				}
				st.ahead = 2 * LOG_BLOCK
			}
			end = min(max(end, first + st.ahead), (first / EXTENT + 1) * EXTENT)
			for b := blocks[j - 1] + LOG_BLOCK; b < end; b += LOG_BLOCK {
				if b in r.blocks || b in r.getting_blocks {
					end = b
					break
				}
				if end_at, known := r.ends[first / EXTENT]; known && b % EXTENT >= end_at {
					end = b
					break
				}
			}
			r.tick += 1
			st.to, st.used = end, r.tick
			op := remote_op(r, .Get_Log)
			r.stats.log_gets += 1
			op.number = first / EXTENT
			op.off = first % EXTENT
			op.len = end - first
			for b := first; b < end; b += LOG_BLOCK {
				r.getting_blocks[b] = op.id
			}
			remote_start(r, op)
			i = j
		}
	}
}

@(private)
remote_op :: proc(r: ^Remote, kind: Remote_Op_Kind) -> ^Remote_Op {
	r.next_op += 1
	if r.next_op == 0 {
		r.next_op = 1
	}
	op := new(Remote_Op)
	op.id, op.kind = r.next_op, kind
	r.ops[op.id] = op
	return op
}

@(private)
remote_start :: proc(r: ^Remote, op: ^Remote_Op) {
	switch op.kind {
	case .Get_Pages, .Get_Log, .Get_Hints:
		r.stats.gets += 1
	case .Put_Pack, .Put_Extent:
		r.stats.puts += 1
	case .Delete:
		r.stats.deletes += 1
	}
	r.host.start(r.host.data, op)
}

// An operation has finished. For a get, `bytes` is what was there (shorter where the object ends, nothing where
// there is none, which `absent` says); `ok` is false for a failure worth trying again.
remote_done :: proc(r: ^Remote, id: u32, ok: bool, absent := false, bytes: []byte = nil) {
	op, known := r.ops[id]
	if !known {
		return
	}
	delete_key(&r.ops, id)
	defer remote_op_free(op)
	s := r.store
	switch op.kind {
	case .Get_Pages:
		first := op.number << PACK_SHIFT | op.off / PAGE_SIZE
		pages := op.len / PAGE_SIZE
		for i in 0 ..< pages / PAGE_RUN {
			delete_key(&r.getting_pages, first + i * PAGE_RUN)
		}
		if !ok {
			remote_asked(r, first, pages) // asked for again by whoever still wants it
			return
		}
		got := 0
		for at := 0; at + PAGE_SIZE <= len(bytes); at += PAGE_SIZE {
			no := first + u64(at / PAGE_SIZE)
			if no in r.pages || no in r.flushing {
				continue
			}
			pg := new(Page)
			copy(([^]byte)(pg)[:size_of(Page)], bytes[at:])
			if !page_sound(pg, no) {
				free(pg) // past the last page, or not a page at all
				continue
			}
			r.tick += 1
			r.pages[no] = {pg, r.tick}
			got += 1
		}
		r.stats.fetched_pages += got
		r.stats.got += u64(len(bytes))
		// Kept by the host as read: the pages from the first on that are sound, whether or not some were at hand.
		sound := 0
		for at := 0; at + PAGE_SIZE <= len(bytes); at += PAGE_SIZE {
			probe: Page
			copy(([^]byte)(&probe)[:size_of(Page)], bytes[at:])
			if !page_sound(&probe, first + u64(at / PAGE_SIZE)) {
				break
			}
			sound += 1
		}
		if sound > 0 {
			remote_keep(r, first, bytes[:sound * PAGE_SIZE])
		}
		// A page that is named and not there, in a pack not there at all, or cut short, or damaged: the store cannot be
		// read, and asking again would only find the same, at once, for ever. (Of a pack deleted since it was asked
		// for, it is no longer named: whatever asked for it will ask for something else.)
		missing := remote_asked(r, first, pages) || absent
		if missing && s != nil && !remote_deleted(r, {op.number, true}) {
			s.failed = true
		}
	case .Get_Log:
		first := op.number * EXTENT + op.off
		for i in 0 ..< op.len / LOG_BLOCK {
			delete_key(&r.getting_blocks, first + i * LOG_BLOCK)
		}
		if !ok {
			return
		}
		r.stats.got += u64(len(bytes))
		// An uploaded extent that comes back absent, empty, or cut short (without ending a rolled segment) fails the
		// store rather than caching zero-byte blocks that look like EOF or an empty segment.
		seg_off := (op.number * EXTENT) % SEGMENT
		seg_end := (op.number * EXTENT / SEGMENT + 1) * SEGMENT
		end_off := op.off + u64(len(bytes))
		bad := false
		switch {
		case absent:
			bad = r.uploaded < seg_end || seg_off == 0
		case len(bytes) == 0:
			bad = r.uploaded < seg_end || op.off == 0
		case u64(len(bytes)) < op.len:
			if r.uploaded < seg_end {
				bad = true
			} else if seg_off + end_off <= SEGMENT - RECORD_HEAD {
				if len(bytes) >= RECORD_HEAD {
					bad = get_u64(bytes[len(bytes) - RECORD_HEAD:]) != ROLLED
				} else if seg_off == 0 && op.off == 0 {
					bad = true
				}
			}
		}
		if bad {
			if s != nil && !remote_deleted(r, {op.number, false}) {
				s.failed = true
			}
			return
		}
		if absent || u64(len(bytes)) < op.len {
			if remote_deleted(r, {op.number, false}) {
				return
			}
			limit := u64(0) if absent else end_off
			if prev, have := r.ends[op.number]; !have || limit < prev {
				r.ends[op.number] = limit
			}
		}
		for i in 0 ..< op.len / LOG_BLOCK {
			b := first + i * LOG_BLOCK
			lo := min(int(i * LOG_BLOCK), len(bytes))
			hi := min(lo + LOG_BLOCK, len(bytes))
			if hi == lo || b in r.blocks {
				continue
			}
			r.tick += 1
			r.blocks[b] = {slice.clone(bytes[lo:hi]), r.tick, false}
			// Kept by the host when read here and there, as for a window: what is shown is shown again. Not when read
			// on and on, as a device catching up reads: that is seldom read twice, and a row written costs more than
			// reading it again.
			if op.len <= 2 * LOG_BLOCK && hi - lo == LOG_BLOCK {
				r.host.cache_put(r.host.data, .Log, b, bytes[lo:hi])
			}
		}
	case .Get_Hints:
		g := &r.gc
		if !g.active || g.gen != op.number || g.hints != nil {
			return
		}
		g.asked = false
		r.stats.got += u64(len(bytes))
		n := (len(bytes) - 16) / HINT_SIZE
		if ok && len(bytes) >= 16 && get_u64(bytes[len(bytes) - 8:]) == PACK_MAGIC && get_u64(bytes[len(bytes) - 16:]) == u64(n) && (len(bytes) - 16) % HINT_SIZE == 0 {
			g.hints = slice.clone(bytes[:n * HINT_SIZE])
		} else if !ok {
			return // asked again
		} else {
			g^ = {} // not what it should be: let it be
		}
	case .Put_Pack:
		if f, flying := r.inflight.?; flying && f.op == id {
			if ok {
				remote_commit(r)
			} else {
				// Again, under the same name: nothing names it yet.
				again := remote_op(r, .Put_Pack)
				again.number = op.number
				again.body, op.body = op.body, nil
				f.op = again.id
				r.inflight = f
				remote_start(r, again)
			}
		}
	case .Put_Extent:
		for &u in r.uploads {
			if u.op != id {
				continue
			}
			if !ok {
				// Again, in its turn: what is uploaded must be all that comes before.
				again := remote_op(r, .Put_Extent)
				again.number, again.off, again.len = op.number, op.off, op.len
				u.op = again.id
				remote_start(r, again)
				return
			}
			u.done = true
			r.stats.extents += 1
		}
		remote_uploaded(r)
	case .Delete:
		if !ok {
			remote_delete(r, op.objects)
			return
		}
		for o in op.objects {
			for d, i in r.deletes {
				if d == o {
					unordered_remove(&r.deletes, i)
					break
				}
			}
		}
	}
}

// Lets go of what steps asked for of the pages fetched from first on: whether any of it is not at hand now. By whichever
// is fewer, those asked for or those fetched: seldom more than one is asked for, and a fetch may be hundreds.
@(private)
remote_asked :: proc(r: ^Remote, first, pages: u64) -> (missing: bool) {
	if len(r.asked) == 0 {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	these := make([dynamic]Page_No, context.temp_allocator)
	if u64(len(r.asked)) < pages {
		for no in r.asked {
			if no >= first && no < first + pages {
				append(&these, no)
			}
		}
	} else {
		for no in first ..< first + pages {
			if no in r.asked {
				append(&these, no)
			}
		}
	}
	for no in these {
		delete_key(&r.asked, no)
		if no not_in r.pages && no not_in r.flushing {
			missing = true
		}
	}
	return
}

@(private)
remote_delete :: proc(r: ^Remote, objects: []Remote_Object) {
	for i := 0; i < len(objects); i += 1000 {
		op := remote_op(r, .Delete)
		op.objects = slice.clone(objects[i:min(i + 1000, len(objects))])
		remote_start(r, op)
	}
}

// ---------------------------------------------------------------- work

// Everything due that is not a fetch: checkpoints, extents, deletes, emptying packs. Returns whether some of it
// waits for what is being fetched. Call after the store's own work, outside any step.
remote_work :: proc(r: ^Remote) -> (waiting: bool) {
	s := r.store
	if s.failed {
		return false
	}
	if s.replaying {
		// A long replay, as of a store made again from a whole log, is checkpointed as it goes, where it has got to.
		if r.inflight == nil && len(s.dirty) > CHECKPOINT_DIRTY {
			if remote_account_steps(r) {
				return true
			}
			remote_begin(r)
		}
		return false
	}
	// Writing waits for the host's storage to hold less of the log: a checkpoint lets it go, once object storage has it.
	// And where the host has little room, writing that goes on is checkpointed often enough that it need seldom wait.
	tail := store_tail(s)
	// That is, once it holds half the room it has past what it keeps, and a checkpoint would let some of it go: what object
	// storage has, as soon as it has it.
	if r.local_most > 0 && !s.replaying && tail - r.local_from > r.local_keep + (r.local_most - min(r.local_most, r.local_keep)) / 2 &&
	   min(r.uploaded, tail - min(tail, r.local_keep)) > r.local_from {
		r.want_checkpoint = true
	}
	if remote_full(r) && min(r.uploaded, tail - min(tail, r.local_keep)) > r.local_from {
		r.want_checkpoint = true
	}
	if r.inflight == nil && (r.want_checkpoint || remote_wants_checkpoint(s) || len(r.dead) > 0) {
		if !store_sync(s) {
			return false
		}
		if remote_account_steps(r) {
			return true
		}
		remote_begin(r)
		r.want_checkpoint = false
	}
	remote_upload(r)
	remote_redeletes(r)
	if remote_gc_steps(r) {
		waiting = true
	}
	return
}

// Whether a checkpoint is due at once: as store_wants_checkpoint says, but for a roster alone. The host keeps a roster
// itself, and trees last held against an older one are held against it at the next start, so a roster is no reason for
// a put while anything goes on: it waits for quiet (remote_quiet_due), as a little to replay does. Put at once, it held
// up more than R2: under workerd, which flushes the disk its R2 is kept on with the one thread everything runs on, a
// device that reached the relay as the roster did was not heard until the put was kept (test_durable_object on CI's
// Windows, whose joining device had its roster 13 s after it reached the relay).
@(private)
remote_wants_checkpoint :: proc(s: ^Store) -> bool {
	return store_tail(s) - s.checkpoint > CHECKPOINT_TAIL || len(s.dirty) > CHECKPOINT_DIRTY || s.whole != s.whole_kept
}

// Whether, should writing stop now, a checkpoint would be worth one: call when nothing has happened for a while. One
// is, for a roster taken since the last, whatever there is to replay: else each waking would look it over again.
@(require_results)
remote_quiet_due :: proc(r: ^Remote) -> bool {
	s := r.store
	return !s.replaying && !s.failed && r.inflight == nil && !r.want_checkpoint && (store_tail(s) - s.checkpoint > r.quiet_tail || s.serial != s.serial_kept)
}

// Writing has stopped: a checkpoint, if one is worth it, begun by the next remote_work.
remote_quiet :: proc(r: ^Remote) {
	if remote_quiet_due(r) {
		r.want_checkpoint = true
	}
}

// Whether writing should wait: so much has changed while a checkpoint was under way that memory would run short, or
// object storage has fallen so far behind that the host's own storage would fill. It goes on once that is put right,
// which is heard of: never by failing for want of room that object storage has.
@(require_results)
remote_full :: proc(r: ^Remote) -> bool {
	if r == nil {
		return false
	}
	s := r.store
	return len(s.dirty) > CHECKPOINT_HARD || (r.local_most > 0 && !s.replaying && store_tail(s) - min(store_tail(s), r.local_from) > r.local_most)
}

// Lets go of what is least lately used, past the budget. Call between bursts, never within a step. What was used
// or fetched since the last rest is kept whatever the budget: a step waiting for something reads again, each time it
// is tried, all it read before, and letting that go would have it wait forever.
remote_rest :: proc(r: ^Remote) {
	Use :: struct {
		key:  u64,
		used: u64,
	}
	by_use :: proc(a, b: Use) -> bool {return a.used < b.used}
	if len(r.pages) > r.page_budget {
		order := make([dynamic]Use, 0, len(r.pages), context.temp_allocator)
		for no, c in r.pages {
			if c.used < r.rested {
				append(&order, Use{no, c.used})
			}
		}
		slice.sort_by(order[:], by_use)
		for o in order[:min(len(order), len(r.pages) - r.page_budget * 3 / 4)] {
			free(r.pages[o.key].pg)
			delete_key(&r.pages, o.key)
		}
	}
	if len(r.blocks) > r.block_budget {
		// What has been read goes first: a block read ahead is about to be, and letting it go before it is would have
		// it fetched again. Of those, only more than UNREAD_KEPT, as of a reader that went away.
		read := make([dynamic]Use, 0, len(r.blocks), context.temp_allocator)
		unread := make([dynamic]Use, 0, len(r.blocks), context.temp_allocator)
		waiting := 0
		for b, c in r.blocks {
			waiting += 0 if c.read else 1
			if c.used < r.rested {
				append(&read if c.read else &unread, Use{b, c.used})
			}
		}
		slice.sort_by(read[:], by_use)
		slice.sort_by(unread[:], by_use)
		target := r.block_budget * 3 / 4
		for o in read {
			if len(r.blocks) <= target {
				break
			}
			delete(r.blocks[o.key].bytes)
			delete_key(&r.blocks, o.key)
		}
		for o in unread {
			if len(r.blocks) <= target || waiting <= UNREAD_KEPT {
				break
			}
			delete(r.blocks[o.key].bytes)
			delete_key(&r.blocks, o.key)
			waiting -= 1
		}
	}
	r.rested = r.tick
}

// ---------------------------------------------------------------- checkpoints

// The bookkeeping a checkpoint needs first, in steps: every page given up since the last counts against its pack,
// and the next pack has its entry.
@(private)
remote_account_steps :: proc(r: ^Remote) -> (waiting: bool) {
	s := r.store
	for r.accounted < len(s.pending) || !r.entry || len(r.gone) < len(s.evacuated) {
		accounted, dead, entry, gone := r.accounted, len(r.dead), r.entry, len(r.gone)
		t := store_begin(s)
		remote_account(r)
		if store_missed(s, &t) {
			store_end(s, &t, false)
			r.accounted, r.entry = accounted, entry
			resize(&r.dead, dead)
			resize(&r.gone, gone)
			return true
		}
		store_end(s, &t, true)
	}
	return false
}

@(private)
remote_account :: proc(r: ^Remote) {
	s := r.store
	for r.accounted < len(s.pending) {
		no := s.pending[r.accounted]
		r.accounted += 1
		key := Key{0, 0, 0, 0, no >> PACK_SHIFT}
		v, ok := tree_get(s, r.packs, key)
		if !ok {
			if !step_doubtful(s) {
				s.failed = true // a page of no pack: the books do not balance
			}
			return
		}
		v[0] -= 1
		if v[0] == 0 {
			tree_delete(s, &r.packs, key)
			append(&r.dead, key[4])
		} else {
			tree_put(s, &r.packs, key, v)
		}
	}
	// Segments evacuated are said to be gone in the same checkpoint as lets them go, and that lets go of just those:
	// else, until another, they would be evacuated again on waking, and found empty, and every cell sought out of them.
	for seg in s.evacuated {
		if !slice.contains(r.gone[:], seg) {
			tree_delete(s, &s.waste, {0, 0, 0, 0, seg})
			append(&r.gone, seg)
		}
	}
	if !r.entry {
		tree_put(s, &r.packs, {0, 0, 0, 0, r.next_gen}, {})
		r.entry = true
	}
}

// Renumbers what has changed into the next pack, and puts it. Reads nothing that may not be at hand.
@(private)
remote_begin :: proc(r: ^Remote) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	s := r.store
	gen := r.next_gen
	// The generation is spent before anything is put under it: a put that lands late lands on nothing named.
	r.next_gen = gen + 1
	if !remote_manifest_write(r, r.header, r.packs_kept, r.kept_gen, r.kept_pages, r.deletes[:]) {
		s.failed = true
		return
	}

	Node :: struct {
		no:    Page_No,
		tree:  u8,
		level: u16,
		low:   Key,
	}
	nodes := make([dynamic]Node, context.temp_allocator)
	roots := [?]^Tree{&s.shelf, &s.cells, &s.waste, &s.outbox, &s.repair, &r.packs}
	for t, ti in roots {
		if t.root == 0 || t.root not_in s.dirty {
			continue
		}
		start := len(nodes)
		append(&nodes, Node{t.root, u8(ti), s.dirty[t.root].level, KEY_MIN})
		for i := start; i < len(nodes); i += 1 {
			pg := s.dirty[nodes[i].no]
			if pg.level == 0 {
				continue
			}
			for e, j in pg.branch[:pg.count] {
				if child, ok := s.dirty[e.child]; ok {
					append(&nodes, Node{e.child, u8(ti), child.level, nodes[i].low if j == 0 else e.key})
				}
			}
		}
	}
	assert(len(nodes) == len(s.dirty), "a changed page that no tree reaches")
	// Branches first, then leaves, each in the order of their keys: neighbours in a tree are neighbours in the pack.
	slice.sort_by(nodes[:], proc(a, b: Node) -> bool {
		if a.level != b.level {
			return a.level > b.level
		}
		if a.tree != b.tree {
			return a.tree < b.tree
		}
		return key_less(a.low, b.low)
	})
	n := len(nodes)
	assert(n < 1 << PACK_SHIFT)
	// The pack's own entry, which is among its pages: every page in it lives, until superseded.
	{
		key := Key{0, 0, 0, 0, gen}
		pg := page(s, r.packs.root)
		for pg.level > 0 {
			pg = page(s, pg.branch[branch_find(pg, &key)].child)
		}
		i := leaf_find(pg, &key)
		assert(i < int(pg.count) && pg.leaf[i].key == key)
		pg.leaf[i].val = {u64(n), u64(n)}
		// Sums above it change with it.
		remote_resum(s, r.packs.root, &key)
	}
	renumber := make(map[Page_No]Page_No, n, context.temp_allocator)
	for node, slot in nodes {
		renumber[node.no] = gen << PACK_SHIFT | Page_No(slot)
	}
	for node in nodes {
		pg := s.dirty[node.no]
		if pg.level > 0 {
			for &e in pg.branch[:pg.count] {
				if to, ok := renumber[e.child]; ok {
					e.child = to
				}
			}
		}
	}
	for t in roots {
		if to, ok := renumber[t.root]; ok {
			t.root = to
		}
	}
	body := make([]byte, n * PAGE_SIZE + n * HINT_SIZE + 16)
	for node, slot in nodes {
		no := gen << PACK_SHIFT | Page_No(slot)
		pg := s.dirty[node.no]
		page_seal(pg, no)
		copy(body[slot * PAGE_SIZE:], ([^]byte)(pg)[:size_of(Page)])
		h := body[n * PAGE_SIZE + slot * HINT_SIZE:]
		h[0], h[1] = node.tree, u8(node.level)
		for k, i in node.low {
			put_u64(h[8 + i * 8:], k)
		}
		r.flushing[no] = pg
	}
	put_u64(body[len(body) - 16:], u64(n))
	put_u64(body[len(body) - 8:], PACK_MAGIC)
	clear(&s.dirty)

	h := Header {
		magic      = MAGIC,
		generation = s.generation + 1,
		log        = s.replay_at if s.replaying else store_tail(s),
		clock      = s.clock,
		serial     = s.serial,
		forgot     = s.forgot,
		shelf      = s.shelf.root,
		cells      = s.cells.root,
		waste      = s.waste.root,
		outbox     = s.outbox.root,
		repair     = s.repair.root,
	}
	h.sum = header_sum(&h)
	f := Inflight {
		gen       = gen,
		header    = h,
		packs     = r.packs.root,
		pages     = u64(n),
		accounted = r.accounted,
		dead      = len(r.dead),
		victims   = slice.clone(r.gone[:]),
	}
	// What this checkpoint lets go of is named in its manifest until it is gone.
	append(&f.deletes, ..r.deletes[:])
	for g in r.dead {
		append(&f.deletes, Remote_Object{number = g, pack = true})
	}
	for seg in r.gone {
		for e := seg * SEGMENT / EXTENT; e < (seg + 1) * SEGMENT / EXTENT; e += 1 {
			append(&f.deletes, Remote_Object{number = e})
		}
	}
	op := remote_op(r, .Put_Pack)
	op.number = gen
	op.body = body
	f.op = op.id
	r.inflight = f
	r.stats.checkpoints += 1
	r.stats.put += u64(len(body))
	remote_start(r, op)
}

// Puts right the sums on the way down to a key, after a value beneath changed in place.
@(private)
remote_resum :: proc(p: ^Pager, no: Page_No, key: ^Key) {
	pg := page(p, no)
	if pg.level == 0 {
		return
	}
	i := branch_find(pg, key)
	remote_resum(p, pg.branch[i].child, key)
	pg.branch[i] = branch_of(pg.branch[i].key, pg.branch[i].child, page(p, pg.branch[i].child))
}

// The pack is in object storage: the manifest names it, and what it superseded can go.
@(private)
remote_commit :: proc(r: ^Remote) {
	s := r.store
	f := r.inflight.?
	r.inflight = nil
	defer delete(f.victims)
	defer delete(f.deletes)
	local_from := max(r.local_from, min(r.uploaded, f.header.log, f.header.log - min(f.header.log, r.local_keep)))
	r.local_from, local_from = local_from, r.local_from
	// What it lets go of, with whatever came to be deleted while it was being put, is named in its manifest until gone,
	// and to be deleted again later: named there too, before the manifest is written, should the host die just after.
	for o in r.deletes {
		if !slice.contains(f.deletes[:], o) {
			append(&f.deletes, o)
		}
	}
	for o in f.deletes {
		remote_redelete(r, o)
	}
	if !remote_manifest_write(r, f.header, f.packs, f.gen, f.pages, f.deletes[:]) {
		r.local_from = local_from
		s.failed = true
		return
	}
	r.header = f.header
	r.packs_kept, r.kept_gen, r.kept_pages = f.packs, f.gen, f.pages
	remote_header_page(r)
	s.checkpoint = f.header.log
	s.generation = f.header.generation
	s.serial_kept = f.header.serial
	// Its pages are at hand, and kept by the host too, in runs.
	first := f.gen << PACK_SHIFT
	run := make([dynamic]byte, context.temp_allocator)
	at := first
	for no := first; ; no += 1 {
		pg, ok := r.flushing[no]
		if ok {
			r.tick += 1
			r.pages[no] = {pg, r.tick}
			delete_key(&r.flushing, no)
			append(&run, ..([^]byte)(pg)[:size_of(Page)])
			resize(&run, len(run) + PAGE_SIZE - size_of(Page))
		}
		if !ok || len(run) >= 512 * PAGE_SIZE {
			if len(run) > 0 {
				remote_keep(r, at, run[:])
				clear(&run)
			}
			at = no + 1
		}
		if !ok {
			break
		}
	}
	remove_range(&s.pending, 0, f.accounted)
	r.accounted -= f.accounted
	for g in r.dead[:f.dead] {
		r.host.cache_drop(r.host.data, .Page, g << PACK_SHIFT, (g + 1) << PACK_SHIFT)
		r.host.cache_drop(r.host.data, .Top, g << PACK_SHIFT, (g + 1) << PACK_SHIFT)
	}
	remove_range(&r.dead, 0, f.dead)
	r.entry = false
	clear(&r.gone)
	for seg in f.victims {
		r.host.log_cut(r.host.data, seg * SEGMENT, (seg + 1) * SEGMENT)
		r.host.cache_drop(r.host.data, .Log, seg * SEGMENT, (seg + 1) * SEGMENT)
		for b := seg * SEGMENT; b < (seg + 1) * SEGMENT; b += LOG_BLOCK {
			if c, have := r.blocks[b]; have {
				delete(c.bytes)
				delete_key(&r.blocks, b)
			}
		}
		for e := seg * SEGMENT / EXTENT; e < (seg + 1) * SEGMENT / EXTENT; e += 1 {
			delete_key(&r.ends, e)
		}
		for x, i in s.evacuated {
			if x == seg {
				ordered_remove(&s.evacuated, i)
				break
			}
		}
	}
	// The host's own copy of the log is let go where object storage has it and the checkpoint is past it.
	if r.local_from > local_from {
		r.host.log_cut(r.host.data, local_from, r.local_from)
	}
	// Deleted now, and again a while later, should a put that was under way land after.
	clear(&r.deletes)
	append(&r.deletes, ..f.deletes[:])
	if len(r.deletes) > 0 {
		remote_delete(r, r.deletes[:])
	}
}

// Whether something was deleted lately: named to be deleted, or to be deleted again.
@(private)
remote_deleted :: proc(r: ^Remote, o: Remote_Object) -> bool {
	if slice.contains(r.deletes[:], o) {
		return true
	}
	for d in r.redelete {
		if d.object == o {
			return true
		}
	}
	return false
}

@(private)
remote_redelete :: proc(r: ^Remote, o: Remote_Object) {
	for d in r.redelete {
		if d.object == o {
			return
		}
	}
	append(&r.redelete, Redelete{o, r.host.now(r.host.data) + REDELETE_AFTER})
}

// What is due to be deleted again is deleted, and named until it is.
@(private)
remote_redeletes :: proc(r: ^Remote) {
	now := r.host.now(r.host.data)
	due := make([dynamic]Remote_Object, context.temp_allocator)
	#reverse for d, i in r.redelete {
		if d.at <= now {
			if !slice.contains(r.deletes[:], d.object) {
				append(&r.deletes, d.object)
				append(&due, d.object)
			}
			unordered_remove(&r.redelete, i)
		}
	}
	if len(due) > 0 {
		remote_delete(r, due[:])
	}
}

// ---------------------------------------------------------------- the log, to object storage

// Puts the next extents of the log in object storage, those that are whole and durable, a few at once.
@(private)
remote_upload :: proc(r: ^Remote) {
	s := r.store
	if len(r.uploads) == 0 {
		r.upload_next = r.uploaded
	}
	for len(r.uploads) < UPLOADS {
		e := r.upload_next
		seg_end := (e / SEGMENT + 1) * SEGMENT
		ext_end := min((e / EXTENT + 1) * EXTENT, seg_end)
		n: u64
		to: u64
		switch {
		case s.synced >= seg_end:
			// The segment is done with: as much of the extent as there is, which may be nothing.
			failed: bool
			if n, failed = log_size(remote_disk(r), e, ext_end - e); failed {
				// Not how much there is: what could not be read is neither put nor taken for nothing past it.
				s.failed = true
				return
			}
			to = ext_end if n == ext_end - e else seg_end
		case s.synced >= ext_end:
			n, to = ext_end - e, ext_end
		case:
			return // not yet whole
		}
		u := Upload{from = e, to = to, done = n == 0}
		if n > 0 {
			op := remote_op(r, .Put_Extent)
			op.number = e / EXTENT
			op.off, op.len = e, n
			u.op = op.id
			r.stats.put += n
			remote_start(r, op)
		}
		append(&r.uploads, u)
		r.upload_next = to
		remote_uploaded(r)
	}
}

// What is uploaded is all that comes before the first extent still being put.
@(private)
remote_uploaded :: proc(r: ^Remote) {
	i := 0
	for i < len(r.uploads) && r.uploads[i].done {
		r.uploaded = r.uploads[i].to
		i += 1
	}
	remove_range(&r.uploads, 0, i)
}

// ---------------------------------------------------------------- emptying packs

GC_STEP :: 64 // pages touched in a step
GC_LIVE :: 2 // a pack is emptied once fewer than one in this many of its pages live
GC_HOT :: #config(ZSP_GC_HOT, 64) // the latest packs are let be: what is changing will empty them sooner and for nothing
GC_DEAD :: #config(ZSP_GC_DEAD, 64) // nor one with fewer dead pages than this: emptying it costs more than keeping them
GC_WORTH :: CHECKPOINT_DIRTY / 4 // pages copied on that are worth a checkpoint of their own; fewer wait for the next

// Copies on what still lives in a pack mostly superseded, so that it is soon wholly superseded and deleted.
@(private)
remote_gc_steps :: proc(r: ^Remote) -> (waiting: bool) {
	s := r.store
	g := &r.gc
	if !g.active {
		if r.inflight != nil || len(s.dirty) > CHECKPOINT_DIRTY / 2 || r.kept_gen < r.gc_after {
			return false // when there is room in the next checkpoint, and what was last copied on is durable
		}
		t := store_begin(s)
		gen, total, found := remote_gc_victim(r)
		if store_missed(s, &t) {
			store_end(s, &t, false)
			return true
		}
		store_end(s, &t, true)
		if !found {
			return false
		}
		g^ = {gen = gen, active = true, total = total}
	}
	if g.hints == nil {
		if !g.asked {
			g.asked = true
			op := remote_op(r, .Get_Hints)
			op.number = g.gen
			op.off, op.len = g.total * PAGE_SIZE, g.total * HINT_SIZE + 16
			remote_start(r, op)
		}
		return true
	}
	n := len(g.hints) / HINT_SIZE
	for g.slot < n {
		if len(s.dirty) > CHECKPOINT_DIRTY {
			return false // the rest after the next checkpoint
		}
		slot := g.slot
		t := store_begin(s)
		moved := 0
		for i in slot ..< min(slot + GC_STEP, n) {
			h := g.hints[i * HINT_SIZE:]
			key: Key
			for &k, j in key {
				k = get_u64(h[8 + j * 8:])
			}
			roots := [?]^Tree{&s.shelf, &s.cells, &s.waste, &s.outbox, &s.repair, &r.packs}
			if int(h[0]) < len(roots) {
				moved += int(remote_touch(s, roots[h[0]], key, u16(h[1]), g.gen << PACK_SHIFT | Page_No(i)))
			}
		}
		if store_missed(s, &t) {
			store_end(s, &t, false)
			return true
		}
		store_end(s, &t, true)
		r.stats.relocated += moved
		g.slot = min(slot + GC_STEP, n)
	}
	delete(g.hints)
	g^ = {}
	// What was copied on goes into the next checkpoint, made for it if it is worth one; and until it is durable the
	// books are not yet what they will be, so nothing else is chosen.
	r.want_checkpoint ||= len(s.dirty) >= GC_WORTH
	r.gc_after = r.next_gen
	return false
}

@(private)
remote_gc_victim :: proc(r: ^Remote) -> (gen, total: u64, ok: bool) {
	scan := tree_scan(r.store, r.packs, KEY_MIN, KEY_MAX)
	best := f64(1)
	for leaf in tree_next(&scan) {
		g, live, pages := leaf.key[4], leaf.val[0], leaf.val[1]
		if g + GC_HOT >= r.next_gen || pages == 0 || live * GC_LIVE >= pages || pages - live < GC_DEAD {
			continue
		}
		if ratio := f64(live) / f64(pages); ratio < best {
			best, gen, total, ok = ratio, g, pages, true
		}
	}
	return
}

// Copies on the page at a level on the way to a key, if it is the one named: it and the way to it change.
@(private)
remote_touch :: proc(s: ^Store, t: ^Tree, key: Key, level: u16, target: Page_No) -> (found: bool) {
	key := key
	if t.root == 0 {
		return
	}
	no: Page_No
	no, found = touch(s, t.root, &key, level, target)
	if found {
		t.root = no
	}
	return
}

@(private)
touch :: proc(p: ^Pager, no: Page_No, key: ^Key, level: u16, target: Page_No) -> (Page_No, bool) {
	pg := page(p, no)
	if pg.level == level {
		if no != target {
			return no, false
		}
		mine, _ := page_own(p, no)
		return mine, true
	}
	if pg.level < level || pg.count == 0 {
		return no, false
	}
	i := branch_find(pg, key)
	child, found := touch(p, pg.branch[i].child, key, level, target)
	if !found {
		return no, false
	}
	mine, own := page_own(p, no)
	own.branch[i].child = child
	return mine, true
}

// ---------------------------------------------------------------- the manifest

@(private)
remote_manifest_write :: proc(r: ^Remote, h: Header, packs: Page_No, kept_gen, kept_pages: u64, deletes: []Remote_Object) -> bool {
	w := make([dynamic]byte, context.temp_allocator)
	magic := MANIFEST_MAGIC
	append(&w, ..magic[:])
	h := h
	append(&w, ..([^]byte)(&h)[:size_of(Header)])
	write_u64(&w, r.next_gen)
	write_u64(&w, kept_gen)
	write_u64(&w, r.uploaded)
	write_u64(&w, r.local_from)
	write_u64(&w, packs)
	write_u64(&w, u64(len(deletes)))
	for d in deletes {
		write_u8(&w, 1 if d.pack else 0)
		write_u64(&w, d.number)
	}
	write_u64(&w, u64(len(r.redelete)))
	for d in r.redelete {
		write_u8(&w, 1 if d.object.pack else 0)
		write_u64(&w, d.object.number)
		write_u64(&w, d.at)
	}
	write_u64(&w, kept_pages)
	write_u64(&w, xxhash.XXH64(w[:]))
	return r.host.manifest_write(r.host.data, w[:])
}

@(private)
remote_manifest_read :: proc(r: ^Remote, bytes: []byte) -> bool {
	if len(bytes) < 8 + size_of(Header) + 48 || xxhash.XXH64(bytes[:len(bytes) - 8]) != get_u64(bytes[len(bytes) - 8:]) {
		return false
	}
	rd := Reader{buf = bytes[:len(bytes) - 8]}
	magic := MANIFEST_MAGIC
	if string(read_take(&rd, 8)) != string(magic[:]) {
		return false
	}
	copy(([^]byte)(&r.header)[:size_of(Header)], read_take(&rd, size_of(Header)))
	r.next_gen = read_u64(&rd)
	r.kept_gen = read_u64(&rd)
	r.uploaded = read_u64(&rd)
	r.local_from = read_u64(&rd)
	r.packs.root = read_u64(&rd)
	r.packs_kept = r.packs.root
	n := read_u64(&rd)
	for _ in 0 ..< n {
		pack := read_u8(&rd) == 1
		append(&r.deletes, Remote_Object{read_u64(&rd), b64(pack)})
		if rd.bad {
			return false
		}
	}
	n = read_u64(&rd)
	for _ in 0 ..< n {
		pack := read_u8(&rd) == 1
		number := read_u64(&rd)
		append(&r.redelete, Redelete{{number, b64(pack)}, read_u64(&rd)})
		if rd.bad {
			return false
		}
	}
	r.kept_pages = read_u64(&rd)
	remote_header_page(r)
	return !rd.bad
}

@(private)
remote_header_page :: proc(r: ^Remote) {
	r.header_page = {}
	copy(([^]byte)(&r.header_page)[:size_of(Page)], ([^]byte)(&r.header)[:size_of(Header)])
}
