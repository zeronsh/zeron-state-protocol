package sql_disk

import "base:runtime"
import "core:slice"
import atomics "core:sync"
import "libs:zsp/zsp"

ROW_MOST :: 1 << 20
BATCH_MOST :: 4 << 20
KEEP_MOST :: 2 * zsp.MAX_ROSTER
READ_MOST :: 4 << 20
BLOCK :: 64 << 10
#assert(zsp.SEGMENT % BLOCK == 0, "a segment is a whole number of blocks")
#assert(ROW_MOST <= READ_MOST)

FORMAT :: "format"
FORMAT_VERSION :: "zsp-sql-disk-1"

Op_Kind :: enum u8 {
	Log_Put,
	Log_Cut,
	Log_Drop,
	Page_Put,
	Keep,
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
	commit:    proc(data: rawptr, ops: []Op) -> bool,
	log_ends:  proc(data: rawptr, into: ^map[u64]u64) -> bool,
	log_rows:  proc(data: rawptr, lo, hi: u64, each: proc(data: rawptr, off: u64, bytes: []byte), each_data: rawptr) -> bool,
	branches:  proc(data: rawptr, from: zsp.Page_No, most: int, each: proc(data: rawptr, no: zsp.Page_No, bytes: []byte), each_data: rawptr) -> (n: int, ok: bool),
	page_read: proc(data: rawptr, no: zsp.Page_No, into: []byte) -> (found: bool, ok: bool),
	kept:      proc(data: rawptr, name: string, allocator: runtime.Allocator) -> (bytes: []byte, found: bool, ok: bool),
}

BRANCHES_AT_ONCE :: 512

Cached :: struct {
	page: [zsp.PAGE_SIZE]byte,
	used: u64,
}

Pool :: struct {
	pages_most:  int,
	blocks_most: int,
	mutex:       atomics.Mutex,
	disks:       [dynamic]^Sql_Disk,
	count:       int,
}

process_pool: Pool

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
	bytes: [dynamic]byte,
	used:  u64,
}

Fresh :: struct {
	from:  u64,
	bytes: [dynamic]byte,
}

Sql_Disk :: struct {
	backend:     Backend,
	failed:      bool,
	ends:        map[u64]u64,
	durable:     map[u64]u64,
	fresh:       map[u64]^Fresh,
	ops:         [dynamic]Op,
	pages:       map[zsp.Page_No]^Cached,
	absent:      map[zsp.Page_No]struct{},
	page_count:  int,
	blocks:      map[u64]^Block,
	block_bytes: int,
	pool:        ^Pool,
	counted:     bool,
	trim_wanted: proc(data: rawptr),
	trim_data:   rawptr,
	trim_asked:  bool,
	tick:        u64,
	stats:       Stats,
}

Stats :: struct {
	commits:    int,
	committed:  int,
	log_reads:  int,
	log_read:   int,
	page_reads: int,
	branches:   int,
}

Options :: struct {
	pool:        ^Pool,
	count_later: bool,
	trim_wanted: proc(data: rawptr),
	trim_data:   rawptr,
}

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
	for no in zsp.Page_No(0) ..< zsp.HEADER_PAGES {
		if no not_in d.pages {
			d.absent[no] = {}
		}
	}
	return true
}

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

trim :: proc(d: ^Sql_Disk) {
	atomics.atomic_store(&d.trim_asked, false)
	if d.pool != nil {
		pages_rest(d)
		blocks_rest(d)
	}
}

trim_not_taken :: proc(d: ^Sql_Disk) {
	atomics.atomic_store(&d.trim_asked, false)
}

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
		return false
	}
	end := d.ends[seg] if seg in d.ends else seg * zsp.SEGMENT
	if off < end {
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

@(private)
durable_read :: proc(d: ^Sql_Disk, off: u64, into: []byte) -> bool {
	hi := off + u64(len(into))
	seg := off / zsp.SEGMENT
	durable := d.durable[seg]
	first, last := off / BLOCK, (hi - 1) / BLOCK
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
			return false
		}
		copy(into[lo - off:up - off], blk.bytes[lo - k * BLOCK:up - k * BLOCK])
	}
	blocks_rest(d)
	return true
}

@(private)
blocks_read :: proc(d: ^Sql_Disk, lo, hi: u64) -> bool {
	Into :: struct {
		d:      ^Sql_Disk,
		lo, hi: u64,
		at:     u64,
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
			return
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
			blocks_forget(d, b * BLOCK, (b + 1) * BLOCK)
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
		d.failed = true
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
	level := u16(1) if no < zsp.HEADER_PAGES else (^zsp.Page)(&d.pages[no].page).level
	append(&d.ops, Op{kind = .Page_Put, at = no, level = level, bytes = slice.clone(bytes)})
	return true
}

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

@(private)
share :: proc(d: ^Sql_Disk, budget: int) -> int {
	return budget / max(atomics.atomic_load(&d.pool.count), 1)
}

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
		append(&batch, format)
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
