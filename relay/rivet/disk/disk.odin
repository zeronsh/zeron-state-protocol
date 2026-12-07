/*
A zsp.Disk kept in a database that is a round trip away, as a Rivet actor's SQLite is: every statement goes to the
engine and back (rivet's db.odin). So it keeps what it can in memory and asks as seldom as it can:

  - what is written is kept here until a sync, and then all of it, log and pages alike, goes in one transaction, or in
    several in order should it be large (BATCH_MOST); nothing is said to be durable before the database has it;
  - pages are kept in memory once read or written, branches read all at once as the disk opens (find_free walks them);
  - the log is read in blocks, kept for later reads, and what a sync made durable is kept as read already;
  - what is kept in memory is bounded for the process, not for each disk: one process serves every space of its pool, so
    a Pool's budgets are shared evenly among the disks open in it, each letting go of what it used least lately past its
    share, at its syncs, and when asked to (trim) as another opens.

What the database holds is three tables (see Backend): the log, as the rows each sync appended, by where each begins;
pages, by number, each with its level; and named values the relay keeps beside them, as its roster.

The database is reached through a Backend: ../relay's is the actor's SQLite, and fake.odin's, which the tests here use,
is memory that can lose what was not committed, as a process killed does.
*/
package sql_disk

import "base:runtime"
import "core:slice"
import atomics "core:sync"
import "libs:zsp/zsp"

// Of the log, so much in one row at most: what is appended in one sync is cut into rows of this.
ROW_MOST :: 1 << 20
// So much at most in one transaction: more, and a sync is several, one after another. Each request to the engine is one
// message, and one of more than 16 MiB ends the envoy's connection (rivetdev/engine 3.1.2).
BATCH_MOST :: 4 << 20
// What one `keep` holds at most, in all: two rosters, the one before and the one now. It is one transaction, which is
// one message to the engine, under the 16 MiB that ends the envoy's connection: rivetdev/engine 3.1.2 kept 8 MiB in one
// so, and 12 MiB, and gave both back whole.
KEEP_MOST :: 2 * zsp.MAX_ROSTER
// And in one read of the log at most, its rows given whole: one row may begin before what was asked and one end past it.
READ_MOST :: 4 << 20
// The log is read, and kept, in blocks of this.
BLOCK :: 64 << 10
#assert(zsp.SEGMENT % BLOCK == 0, "a segment is a whole number of blocks")
#assert(ROW_MOST <= READ_MOST)

// Named values kept beside the store, by Disk.keep: the format of what is kept, first.
FORMAT :: "format"
FORMAT_VERSION :: "zsp-sql-disk-1"

Op_Kind :: enum u8 {
	Log_Put, // bytes, appended at `at`: a row of the log
	Log_Cut, // everything of the log from `at` on goes
	Log_Drop, // segment `at` goes
	Page_Put, // page `at`, of `level`
	Keep, // `name` is `bytes`; none, with no bytes: keep's together in a transaction of their own, and FORMAT in every one
}

Op :: struct {
	kind:  Op_Kind,
	at:    u64,
	level: u16,
	name:  string,
	bytes: []byte,
}

Backend :: struct {
	data:      rawptr,
	// All or nothing: true once every op is durable, in order.
	commit:    proc(data: rawptr, ops: []Op) -> bool,
	// Each segment's end: where the last row of the log in it ends.
	log_ends:  proc(data: rawptr, into: ^map[u64]u64) -> bool,
	// The rows that hold what lies from `lo` up to `hi`, each whole, in order, from the one `lo` is in: each by where it
	// begins and its bytes, which may be the context's temporary memory.
	log_rows:  proc(data: rawptr, lo, hi: u64, each: proc(data: rawptr, off: u64, bytes: []byte), each_data: rawptr) -> bool,
	// Pages of levels above zero, and header pages, which are kept as of level 1: those numbered from `from` on, in order,
	// at most `most` of them, each with its bytes, which may be the context's temporary memory. How many it gave.
	branches:  proc(data: rawptr, from: zsp.Page_No, most: int, each: proc(data: rawptr, no: zsp.Page_No, bytes: []byte), each_data: rawptr) -> (n: int, ok: bool),
	page_read: proc(data: rawptr, no: zsp.Page_No, into: []byte) -> (found: bool, ok: bool),
	kept:      proc(data: rawptr, name: string, allocator: runtime.Allocator) -> (bytes: []byte, found: bool, ok: bool),
}

// Pages read at once as the disk opens, so many in a request.
BRANCHES_AT_ONCE :: 512

// A page kept, and when it was last given out.
Cached :: struct {
	page: [zsp.PAGE_SIZE]byte,
	used: u64,
}

// Disks among which budgets of memory are shared: those of a process, which serves every space of its pool. Each disk
// open in it keeps an even share, past which it lets go of what it used least lately: of pages, at every page sync, and
// of the log's blocks, at every sync and read; and, as another disk opens and its share shrinks, when asked to (trim).
// Besides the pages: the HEADER_PAGES each keeps always, and those written since its last sync.
Pool :: struct {
	pages_most:  int, // pages, in all: 0 for 65536 (256 MiB)
	blocks_most: int, // bytes of the log, in all: 0 for 64 MiB
	mutex:       atomics.Mutex,
	disks:       [dynamic]^Sql_Disk,
	count:       int, // len(disks), read without the mutex
}

// The process's, for disks opened with no pool of their own.
process_pool: Pool

// What a pool held, once no disk is open in it.
pool_destroy :: proc(p: ^Pool) {
	assert(len(p.disks) == 0, "disks are open in the pool")
	delete(p.disks)
	p.disks = nil
}

@(private)
budgets :: proc(p: ^Pool) -> (pages, blocks: int) {
	return p.pages_most if p.pages_most > 0 else 65536, p.blocks_most if p.blocks_most > 0 else 64 << 20
}

Block :: struct {
	bytes: [dynamic]byte, // from the block's start: what is durable of it
	used:  u64,
}

// What a segment has had written to it since the last sync: everything of it from `from` on.
Fresh :: struct {
	from:  u64,
	bytes: [dynamic]byte,
}

Sql_Disk :: struct {
	backend:     Backend,
	failed:      bool,
	ends:        map[u64]u64, // of each segment, where what is written of it ends, synced or not
	durable:     map[u64]u64, // and where what the database holds of it ends
	fresh:       map[u64]^Fresh,
	ops:         [dynamic]Op, // cuts, drops and pages, in order, since the last sync: the log's bytes are in `fresh`
	pages:       map[zsp.Page_No]^Cached,
	absent:      map[zsp.Page_No]struct{}, // known not there
	page_count:  int, // len(pages), for other disks' threads to read (atomic)
	blocks:      map[u64]^Block,
	block_bytes: int, // in blocks (atomic: other disks' threads read it)
	pool:        ^Pool, // whose budgets it shares
	counted:     bool, // among the pool's disks, which its budgets are shared among (count)
	trim_wanted: proc(data: rawptr),
	trim_data:   rawptr,
	trim_asked:  bool, // and not trimmed since (atomic)
	tick:        u64,
	stats:       Stats,
}

Stats :: struct {
	commits:    int, // transactions
	committed:  int, // bytes in them
	log_reads:  int, // requests
	log_read:   int, // bytes asked for
	page_reads: int,
	branches:   int, // pages read as the disk opened
}

Options :: struct {
	pool:        ^Pool, // whose budgets the disk shares: nil for the process's
	// Not counted among the pool's disks until `count` is called: for one that may never hold anything, as a space's that
	// a stranger's connection opened, so that strangers by the hundred do not shrink every other disk's share. Until
	// then it is held to the share the counted ones have, and never asked to trim.
	count_later: bool,
	// Called on another disk's thread, as that one is counted, once this one holds more than its share: the disk is to
	// be trimmed (trim) soon, on its own thread, between uses of it. Nil, and it lets go of what is past its share as it
	// syncs.
	trim_wanted: proc(data: rawptr),
	trim_data:   rawptr,
}

// Reads what the disk needs to begin with: where the log ends, and every branch. False if the backend failed, or what it
// holds is of another format. `d` is the backend's to call back into until `close`.
open :: proc(d: ^Sql_Disk, backend: Backend, options := Options{}) -> bool {
	d^ = {backend = backend, trim_wanted = options.trim_wanted, trim_data = options.trim_data}
	d.pool = options.pool if options.pool != nil else &process_pool
	if !options.count_later {
		count(d)
	}
	format, found, ok := backend.kept(backend.data, FORMAT, context.temp_allocator)
	if !ok || found && string(format) != FORMAT_VERSION {
		return false
	}
	ends := make(map[u64]u64, context.temp_allocator)
	backend.log_ends(backend.data, &ends) or_return
	for seg, end in ends {
		d.ends[seg] = end
		d.durable[seg] = end
	}
	Into :: struct {
		d:    ^Sql_Disk,
		next: zsp.Page_No,
	}
	into := Into{d = d}
	for {
		n := backend.branches(backend.data, into.next, BRANCHES_AT_ONCE, proc(data: rawptr, no: zsp.Page_No, bytes: []byte) {
			into := (^Into)(data)
			page_keep(into.d, no, bytes)
			into.next = no + 1
			into.d.stats.branches += 1
		}, &into) or_return
		if n < BRANCHES_AT_ONCE {
			break
		}
	}
	// Header pages not given are none: asked for at once as the store opens.
	for no in zsp.Page_No(0) ..< zsp.HEADER_PAGES {
		if no not_in d.pages {
			d.absent[no] = {}
		}
	}
	return true
}

// Counts the disk among its pool's, which the budgets are shared among, if it is not yet: every other one now past its
// smaller share is asked to trim, once until it has.
count :: proc(d: ^Sql_Disk) {
	if d.counted {
		return
	}
	d.counted = true
	p := d.pool
	atomics.mutex_lock(&p.mutex)
	defer atomics.mutex_unlock(&p.mutex)
	if p.disks == nil {
		p.disks = make([dynamic]^Sql_Disk, runtime.heap_allocator())
	}
	append(&p.disks, d)
	atomics.atomic_store(&p.count, len(p.disks))
	pages, blocks := budgets(p)
	pages, blocks = pages / len(p.disks), blocks / len(p.disks)
	for o in p.disks {
		if o == d || o.trim_wanted == nil {
			continue
		}
		over := atomics.atomic_load(&o.page_count) > pages || atomics.atomic_load(&o.block_bytes) > blocks
		if over && !atomics.atomic_exchange(&o.trim_asked, true) {
			o.trim_wanted(o.trim_data)
		}
	}
}

// Lets go of what is past the disk's share of its pool now, as a sync does: on its own thread, between uses of it, as
// trim_wanted asked. Pages written since the last sync stay. Between uses means between calls of the store's: it frees
// pages, which is sound only because zsp holds no ^Page that `page` gave across calls into it, only between a call's
// start and its page_sync (a scan, say, keeps the key it is at, not the page); were zsp to keep one, trimming here would
// leave it pointing at freed memory.
trim :: proc(d: ^Sql_Disk) {
	atomics.atomic_store(&d.trim_asked, false)
	if d.pool != nil {
		pages_rest(d)
		blocks_rest(d)
	}
}

// What trim_wanted asked could not be done (the job that would have trimmed was not taken): it is asked again when
// another disk is counted.
trim_not_taken :: proc(d: ^Sql_Disk) {
	atomics.atomic_store(&d.trim_asked, false)
}

// Lets go of everything; what was not synced is lost.
close :: proc(d: ^Sql_Disk) {
	if p := d.pool; p != nil && d.counted {
		atomics.mutex_lock(&p.mutex)
		if i, found := slice.linear_search(p.disks[:], d); found {
			unordered_remove(&p.disks, i)
		}
		atomics.atomic_store(&p.count, len(p.disks))
		atomics.mutex_unlock(&p.mutex)
	}
	for _, c in d.pages {
		free(c)
	}
	for _, f in d.fresh {
		delete(f.bytes)
		free(f)
	}
	for _, b in d.blocks {
		delete(b.bytes)
		free(b)
	}
	ops_clear(d)
	delete(d.ops)
	delete(d.ends)
	delete(d.durable)
	delete(d.fresh)
	delete(d.pages)
	delete(d.absent)
	delete(d.blocks)
	d^ = {}
}

as_disk :: proc(d: ^Sql_Disk) -> zsp.Disk {
	return {
		data = d,
		log_write = proc(data: rawptr, off: u64, bytes: []byte) -> bool {
			return log_write((^Sql_Disk)(data), off, bytes)
		},
		log_read = proc(data: rawptr, off: u64, into: []byte) -> zsp.Log_Read {
			return log_read((^Sql_Disk)(data), off, into)
		},
		log_end = proc(data: rawptr) -> (u64, bool) {
			d := (^Sql_Disk)(data)
			end: u64
			for _, e in d.ends {
				end = max(end, e)
			}
			return end, !d.failed
		},
		log_drop = proc(data: rawptr, segment: u64) {
			log_drop((^Sql_Disk)(data), segment)
		},
		log_truncate = proc(data: rawptr, off: u64) {
			log_truncate((^Sql_Disk)(data), off)
		},
		log_sync = proc(data: rawptr) -> bool {
			return sync((^Sql_Disk)(data))
		},
		page = proc(data: rawptr, no: zsp.Page_No) -> ^zsp.Page {
			return page((^Sql_Disk)(data), no)
		},
		page_write = proc(data: rawptr, no: zsp.Page_No, bytes: []byte) -> bool {
			return page_write((^Sql_Disk)(data), no, bytes)
		},
		page_sync = proc(data: rawptr) -> bool {
			d := (^Sql_Disk)(data)
			sync(d) or_return
			pages_rest(d)
			return true
		},
		close = proc(data: rawptr) {},
	}
}

// Keeps named values, all of them or none, in a transaction of their own once everything written before is durable:
// durable once it returns true, and if not, the disk has failed. A value of nil is none. At most KEEP_MOST in all.
keep :: proc(d: ^Sql_Disk, names: []string, values: [][]byte) -> bool {
	assert(len(names) == len(values))
	total := 0
	for v in values {
		total += len(v)
	}
	assert(total <= KEEP_MOST, "more than one keep holds")
	sync(d) or_return
	ops := make([dynamic]Op, 0, len(names) + 1, context.temp_allocator)
	append(&ops, Op{kind = .Keep, name = FORMAT, bytes = transmute([]byte)string(FORMAT_VERSION)})
	for name, i in names {
		append(&ops, Op{kind = .Keep, name = name, bytes = values[i]})
	}
	if !d.backend.commit(d.backend.data, ops[:]) {
		d.failed = true
		return false
	}
	d.stats.commits += 1
	d.stats.committed += total
	return true
}

// A named value kept, in the context's temporary memory.
kept :: proc(d: ^Sql_Disk, name: string) -> (bytes: []byte, found: bool, ok: bool) {
	if d.failed {
		return
	}
	bytes, found, ok = d.backend.kept(d.backend.data, name, context.temp_allocator)
	if !ok {
		d.failed = true
	}
	return
}

@(private)
log_write :: proc(d: ^Sql_Disk, off: u64, bytes: []byte) -> bool {
	if d.failed {
		return false
	}
	if len(bytes) == 0 {
		return true
	}
	seg := off / zsp.SEGMENT
	if (off + u64(len(bytes)) - 1) / zsp.SEGMENT != seg {
		return false // no write spans segments: each is a file of its own elsewhere (see zsp.Disk)
	}
	end := d.ends[seg] if seg in d.ends else seg * zsp.SEGMENT
	if off < end {
		// Written over: as a file is, keeping what lies past it.
		after: []byte
		if off + u64(len(bytes)) < end {
			after = make([]byte, int(end - off - u64(len(bytes))), context.temp_allocator)
			if log_read(d, off + u64(len(bytes)), after) != .Read {
				d.failed = true
				return false
			}
		}
		log_truncate(d, off)
		log_append(d, seg, bytes)
		log_append(d, seg, after)
		return !d.failed
	}
	if off > end {
		// Past the end, as a file is: what lies between reads as zeroes.
		gap := make([]byte, int(off - end), context.temp_allocator)
		log_append(d, seg, gap)
	}
	log_append(d, seg, bytes)
	return true
}

@(private)
log_append :: proc(d: ^Sql_Disk, seg: u64, bytes: []byte) {
	if len(bytes) == 0 {
		return
	}
	end := d.ends[seg] if seg in d.ends else seg * zsp.SEGMENT
	f := d.fresh[seg]
	if f == nil {
		f = new(Fresh)
		f.from = end
		d.fresh[seg] = f
	}
	append(&f.bytes, ..bytes)
	d.ends[seg] = end + u64(len(bytes))
}

@(private)
log_drop :: proc(d: ^Sql_Disk, seg: u64) {
	if d.failed {
		return
	}
	delete_key(&d.ends, seg)
	delete_key(&d.durable, seg)
	fresh_forget(d, seg)
	blocks_forget(d, seg * zsp.SEGMENT, (seg + 1) * zsp.SEGMENT)
	append(&d.ops, Op{kind = .Log_Drop, at = seg})
}

@(private)
log_truncate :: proc(d: ^Sql_Disk, off: u64) {
	if d.failed {
		return
	}
	cut := off / zsp.SEGMENT
	segs := slice.map_keys(d.ends, context.temp_allocator) or_else nil
	for seg in segs {
		switch {
		case seg > cut:
			delete_key(&d.ends, seg)
			fresh_forget(d, seg)
		case seg == cut && off == seg * zsp.SEGMENT:
			// Cut to nothing: a segment no more, as host/disk.odin's empty files are none, and as the database has it
			// once it holds no row of it.
			delete_key(&d.ends, seg)
			fresh_forget(d, seg)
		case seg == cut && d.ends[seg] > off:
			d.ends[seg] = off
			if f := d.fresh[seg]; f != nil && f.from <= off {
				resize(&f.bytes, int(off - f.from))
			} else {
				fresh_forget(d, seg)
			}
		}
	}
	// What the database holds past the cut is read no more, from blocks kept nor from the database: what is written there
	// from now on is fresh, until the cut and it are committed together.
	for seg, e in d.durable {
		if seg > cut || seg == cut && e > off {
			d.durable[seg] = max(off, seg * zsp.SEGMENT)
		}
	}
	blocks_forget(d, off, max(u64))
	append(&d.ops, Op{kind = .Log_Cut, at = off})
}

@(private)
fresh_forget :: proc(d: ^Sql_Disk, seg: u64) {
	if f, ok := d.fresh[seg]; ok {
		delete(f.bytes)
		free(f)
		delete_key(&d.fresh, seg)
	}
}

@(private)
log_read :: proc(d: ^Sql_Disk, off: u64, into: []byte) -> zsp.Log_Read {
	if d.failed {
		return .Failed
	}
	if len(into) == 0 {
		return .Read
	}
	seg := off / zsp.SEGMENT
	hi := off + u64(len(into))
	end, there := d.ends[seg]
	if !there || hi > end || (hi - 1) / zsp.SEGMENT != seg {
		return .Absent
	}
	// Of what is asked: the part the database holds, then the part written since.
	durable := d.durable[seg] if seg in d.durable else seg * zsp.SEGMENT
	f := d.fresh[seg]
	upto := min(hi, durable)
	if f != nil {
		upto = min(upto, f.from)
	}
	upto = max(upto, off)
	if off < upto && !durable_read(d, off, into[:upto - off]) {
		d.failed = true
		return .Failed
	}
	if upto < hi {
		assert(f != nil && f.from <= upto)
		copy(into[upto - off:], f.bytes[upto - f.from:])
	}
	return .Read
}

// What the database holds from `off`, which it holds all of, through blocks kept and blocks read now.
@(private)
durable_read :: proc(d: ^Sql_Disk, off: u64, into: []byte) -> bool {
	hi := off + u64(len(into))
	seg := off / zsp.SEGMENT
	durable := d.durable[seg]
	first, last := off / BLOCK, (hi - 1) / BLOCK
	// Those not kept, read in runs, each of at most READ_MOST.
	b := first
	for b <= last {
		if blk, ok := d.blocks[b]; ok && u64(len(blk.bytes)) >= min(durable, (b + 1) * BLOCK) - b * BLOCK {
			b += 1
			continue
		}
		run := b
		for run <= last && (run - b + 1) * BLOCK <= READ_MOST {
			if blk, ok := d.blocks[run]; ok && u64(len(blk.bytes)) >= min(durable, (run + 1) * BLOCK) - run * BLOCK {
				break
			}
			run += 1
		}
		blocks_read(d, b * BLOCK, min(run * BLOCK, durable)) or_return
		b = run
	}
	for k in first ..= last {
		blk := d.blocks[k]
		d.tick += 1
		blk.used = d.tick
		lo := max(off, k * BLOCK)
		up := min(hi, (k + 1) * BLOCK)
		if up - k * BLOCK > u64(len(blk.bytes)) {
			return false // the database said it had less than it was known to hold
		}
		copy(into[lo - off:up - off], blk.bytes[lo - k * BLOCK:up - k * BLOCK])
	}
	blocks_rest(d)
	return true
}

// Reads what lies from `lo` up to `hi`, block-aligned at `lo`, into blocks kept.
@(private)
blocks_read :: proc(d: ^Sql_Disk, lo, hi: u64) -> bool {
	Into :: struct {
		d:      ^Sql_Disk,
		lo, hi: u64,
		at:     u64, // how far the rows given have reached, without a gap
	}
	into := Into{d = d, lo = lo, hi = hi, at = lo}
	d.stats.log_reads += 1
	d.stats.log_read += int(hi - lo)
	for b := lo / BLOCK; b * BLOCK < hi; b += 1 {
		blk := d.blocks[b]
		if blk == nil {
			blk = new(Block)
			d.blocks[b] = blk
		}
		atomics.atomic_sub(&d.block_bytes, len(blk.bytes))
		clear(&blk.bytes)
	}
	d.backend.log_rows(d.backend.data, lo, hi, proc(data: rawptr, off: u64, bytes: []byte) {
		into := (^Into)(data)
		end := off + u64(len(bytes))
		if off > into.at || end <= into.at {
			return // a gap, which leaves the blocks after it short; or nothing new
		}
		for into.at < min(end, into.hi) {
			b := into.at / BLOCK
			upto := min(end, into.hi, (b + 1) * BLOCK)
			blk := into.d.blocks[b]
			append(&blk.bytes, ..bytes[into.at - off:upto - off])
			atomics.atomic_add(&into.d.block_bytes, int(upto - into.at))
			into.at = upto
		}
	}, &into) or_return
	return into.at == hi
}

// What the database has been given of a segment since: kept as read, as far as it follows on from blocks kept.
@(private)
blocks_add :: proc(d: ^Sql_Disk, off: u64, bytes: []byte) {
	at := off
	end := off + u64(len(bytes))
	for at < end {
		b := at / BLOCK
		upto := min(end, (b + 1) * BLOCK)
		blk := d.blocks[b]
		if blk == nil && at == b * BLOCK {
			blk = new(Block)
			d.blocks[b] = blk
		}
		if blk == nil || u64(len(blk.bytes)) != at - b * BLOCK {
			blocks_forget(d, b * BLOCK, (b + 1) * BLOCK) // not following on, as after a cut: read again when wanted
		} else {
			append(&blk.bytes, ..bytes[at - off:upto - off])
			atomics.atomic_add(&d.block_bytes, int(upto - at))
			d.tick += 1
			blk.used = d.tick
		}
		at = upto
	}
}

@(private)
blocks_forget :: proc(d: ^Sql_Disk, lo, hi: u64) {
	gone := make([dynamic]u64, context.temp_allocator)
	for b, _ in d.blocks {
		if (b + 1) * BLOCK > lo && b * BLOCK < hi {
			append(&gone, b)
		}
	}
	for b in gone {
		blk := d.blocks[b]
		atomics.atomic_sub(&d.block_bytes, len(blk.bytes))
		delete(blk.bytes)
		free(blk)
		delete_key(&d.blocks, b)
	}
}

// Lets go of the blocks least lately used, past the disk's share, down to three quarters of it.
@(private)
blocks_rest :: proc(d: ^Sql_Disk) {
	_, budget := budgets(d.pool)
	most := share(d, budget)
	if d.block_bytes <= most {
		return
	}
	Use :: struct {
		b, used: u64,
	}
	uses := make([dynamic]Use, 0, len(d.blocks), context.temp_allocator)
	for b, blk in d.blocks {
		append(&uses, Use{b, blk.used})
	}
	slice.sort_by(uses[:], proc(x, y: Use) -> bool {return x.used < y.used || x.used == y.used && x.b < y.b})
	for u in uses {
		if d.block_bytes <= most / 4 * 3 {
			break
		}
		blocks_forget(d, u.b * BLOCK, u.b * BLOCK + 1)
	}
}

@(private)
page :: proc(d: ^Sql_Disk, no: zsp.Page_No) -> ^zsp.Page {
	if c, ok := d.pages[no]; ok {
		d.tick += 1
		c.used = d.tick
		return (^zsp.Page)(&c.page)
	}
	if d.failed || no in d.absent {
		return nil
	}
	buf: [zsp.PAGE_SIZE]byte
	d.stats.page_reads += 1
	found, ok := d.backend.page_read(d.backend.data, no, buf[:])
	if !ok {
		d.failed = true // and nil, which fails the store: see page_ok
		return nil
	}
	if !found {
		d.absent[no] = {}
		return nil
	}
	return page_keep(d, no, buf[:])
}

@(private)
page_keep :: proc(d: ^Sql_Disk, no: zsp.Page_No, bytes: []byte) -> ^zsp.Page {
	c := d.pages[no]
	if c == nil {
		c = new(Cached)
		d.pages[no] = c
	}
	n := copy(c.page[:], bytes)
	slice.zero(c.page[n:])
	d.tick += 1
	c.used = d.tick
	delete_key(&d.absent, no)
	atomics.atomic_store(&d.page_count, len(d.pages))
	return (^zsp.Page)(&c.page)
}

@(private)
page_write :: proc(d: ^Sql_Disk, no: zsp.Page_No, bytes: []byte) -> bool {
	if d.failed || len(bytes) > zsp.PAGE_SIZE {
		return false
	}
	page_keep(d, no, bytes)
	// Header pages are kept as of level 1, as every branch is, so that the disk reads them all as it opens.
	level := u16(1) if no < zsp.HEADER_PAGES else (^zsp.Page)(&d.pages[no].page).level
	append(&d.ops, Op{kind = .Page_Put, at = no, level = level, bytes = slice.clone(bytes)})
	return true
}

// At a page sync, nothing returned by `page` before is used again: past the disk's share, pages are let go of, those
// least lately used first, down to three quarters of it. Branches as well as leaves: those the store goes through are
// used at every turn, and one it has let go of, which only the disk opening read, is used never. Header pages stay, and
// those written since the last sync (as there are when it trims), which the database does not have yet.
@(private)
pages_rest :: proc(d: ^Sql_Disk) {
	budget, _ := budgets(d.pool)
	most := share(d, budget)
	if len(d.pages) <= most {
		return
	}
	written := make(map[zsp.Page_No]struct{}, context.temp_allocator)
	for op in d.ops {
		if op.kind == .Page_Put {
			written[zsp.Page_No(op.at)] = {}
		}
	}
	Use :: struct {
		no:   zsp.Page_No,
		used: u64,
	}
	uses := make([dynamic]Use, 0, len(d.pages), context.temp_allocator)
	for no, c in d.pages {
		if no >= zsp.HEADER_PAGES && no not_in written {
			append(&uses, Use{no, c.used})
		}
	}
	slice.sort_by(uses[:], proc(x, y: Use) -> bool {return x.used < y.used || x.used == y.used && x.no < y.no})
	for u in uses {
		if len(d.pages) <= most / 4 * 3 {
			break
		}
		free(d.pages[u.no])
		delete_key(&d.pages, u.no)
	}
	atomics.atomic_store(&d.page_count, len(d.pages))
}

// A disk's share of a budget of its pool's: an even one, of the disks open in it now.
@(private)
share :: proc(d: ^Sql_Disk, budget: int) -> int {
	return budget / max(atomics.atomic_load(&d.pool.count), 1)
}

// Everything written since the last sync, made durable, in order: cuts, drops, pages and named values as they came, then
// the log's bytes, segment by segment. Several transactions, should it be large: each leaves the log whole up to where it
// reaches, the next only beginning once it is committed.
@(private)
sync :: proc(d: ^Sql_Disk) -> bool {
	if d.failed {
		return false
	}
	if len(d.ops) == 0 && len(d.fresh) == 0 {
		return true
	}
	all := make([dynamic]Op, 0, len(d.ops) + len(d.fresh), context.temp_allocator)
	append(&all, ..d.ops[:])
	segs := slice.map_keys(d.fresh, context.temp_allocator) or_else nil
	slice.sort(segs)
	for seg in segs {
		f := d.fresh[seg]
		for at := 0; at < len(f.bytes); at += ROW_MOST {
			append(&all, Op{kind = .Log_Put, at = f.from + u64(at), bytes = f.bytes[at:min(at + ROW_MOST, len(f.bytes))]})
		}
	}
	format := Op{kind = .Keep, name = FORMAT, bytes = transmute([]byte)string(FORMAT_VERSION)}
	for begin := 0; begin < len(all); {
		size := 0
		end := begin
		for end < len(all) && (end == begin || size + len(all[end].bytes) <= BATCH_MOST) {
			size += len(all[end].bytes)
			end += 1
		}
		batch := make([dynamic]Op, 0, end - begin + 1, context.temp_allocator)
		append(&batch, format) // every transaction says what it is kept as: the first among them made that so
		append(&batch, ..all[begin:end])
		if !d.backend.commit(d.backend.data, batch[:]) {
			d.failed = true
			return false
		}
		d.stats.commits += 1
		d.stats.committed += size
		begin = end
	}
	for seg in segs {
		f := d.fresh[seg]
		blocks_add(d, f.from, f.bytes[:])
		d.durable[seg] = f.from + u64(len(f.bytes))
		fresh_forget(d, seg)
	}
	for seg, end in d.ends {
		if seg not_in d.durable || d.durable[seg] < end {
			d.durable[seg] = end
		}
	}
	for seg, _ in d.durable {
		if seg not_in d.ends {
			delete_key(&d.durable, seg)
		}
	}
	ops_clear(d)
	blocks_rest(d)
	return true
}

@(private)
ops_clear :: proc(d: ^Sql_Disk) {
	for op in d.ops {
		delete(op.bytes)
	}
	clear(&d.ops)
}
