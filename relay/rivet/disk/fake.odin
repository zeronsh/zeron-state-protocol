package sql_disk

import "base:runtime"
import "core:slice"
import "libs:zsp/zsp"

// A database in memory, as ../relay's SQL has it, row for row: what tests open a disk on. It holds only what was
// committed, so a disk let go of without a sync is a process killed; and it can be made to fail.
Fake :: struct {
	rows:         map[u64][]byte, // the log, by where each row begins
	pages:        map[zsp.Page_No]Fake_Page,
	kept:         map[string][]byte,
	fail:         bool, // every request, from now on
	failing:      int, // the commit that fails, counted from 1 from when this is set, and every request after it: 0 for none
	requests:     int, // round trips, as each is one to the engine
	commits:      int,
	header_lost:  int, // commits made to fail that would have put a header page
}

Fake_Page :: struct {
	level: u16,
	bytes: []byte,
}

fake_backend :: proc(f: ^Fake) -> Backend {
	return {
		data = f,
		commit = proc(data: rawptr, ops: []Op) -> bool {
			f := (^Fake)(data)
			f.requests += 1
			if f.fail {
				return false
			}
			if f.failing > 0 {
				f.failing -= 1
				if f.failing == 0 {
					f.fail = true
					for op in ops {
						if op.kind == .Page_Put && op.at < zsp.HEADER_PAGES {
							f.header_lost += 1
							break
						}
					}
					return false
				}
			}
			// All or nothing: as the database refuses a row where one begins already, and then commits none of them.
			for op in ops {
				if op.kind == .Log_Put && op.at in f.rows && !fake_cut_before(ops, op) {
					return false
				}
			}
			for op in ops {
				switch op.kind {
				case .Log_Put:
					f.rows[op.at] = slice.clone(op.bytes)
				case .Log_Cut:
					fake_rows_drop(f, op.at, max(u64))
					for off, &row in f.rows {
						if off < op.at && off + u64(len(row)) > op.at {
							row = row[:op.at - off] // the rest leaks, as is no matter in a test
						}
					}
				case .Log_Drop:
					fake_rows_drop(f, op.at * zsp.SEGMENT, (op.at + 1) * zsp.SEGMENT)
				case .Page_Put:
					if old, ok := f.pages[op.at]; ok {
						delete(old.bytes)
					}
					f.pages[op.at] = {op.level, slice.clone(op.bytes)}
				case .Keep:
					if old, ok := f.kept[op.name]; ok {
						delete(old)
						delete_key(&f.kept, op.name)
					}
					if op.bytes != nil {
						f.kept[op.name] = slice.clone(op.bytes)
					}
				}
			}
			f.commits += 1
			return true
		},
		log_ends = proc(data: rawptr, into: ^map[u64]u64) -> bool {
			f := (^Fake)(data)
			f.requests += 1
			if f.fail {
				return false
			}
			last := make(map[u64]u64, context.temp_allocator)
			for off, _ in f.rows {
				seg := off / zsp.SEGMENT
				if seg not_in last || off > last[seg] {
					last[seg] = off
				}
			}
			for seg, off in last {
				into[seg] = off + u64(len(f.rows[off]))
			}
			return true
		},
		log_rows = proc(data: rawptr, lo, hi: u64, each: proc(data: rawptr, off: u64, bytes: []byte), each_data: rawptr) -> bool {
			f := (^Fake)(data)
			f.requests += 1
			if f.fail {
				return false
			}
			// From the row `lo` is in, should one begin before it, as the database's lower bound has it.
			start := lo
			found := false
			for off, _ in f.rows {
				if off <= lo && (!found || off > start) {
					start, found = off, true
				}
			}
			offs := make([dynamic]u64, context.temp_allocator)
			for off, _ in f.rows {
				if off >= start && off < hi {
					append(&offs, off)
				}
			}
			slice.sort(offs[:])
			for off in offs {
				each(each_data, off, f.rows[off])
			}
			return true
		},
		branches = proc(data: rawptr, from: zsp.Page_No, most: int, each: proc(data: rawptr, no: zsp.Page_No, bytes: []byte), each_data: rawptr) -> (n: int, ok: bool) {
			f := (^Fake)(data)
			f.requests += 1
			if f.fail {
				return 0, false
			}
			nos := make([dynamic]zsp.Page_No, context.temp_allocator)
			for no, pg in f.pages {
				if no >= from && pg.level > 0 {
					append(&nos, no)
				}
			}
			slice.sort(nos[:])
			for no in nos[:min(most, len(nos))] {
				each(each_data, no, f.pages[no].bytes)
				n += 1
			}
			return n, true
		},
		page_read = proc(data: rawptr, no: zsp.Page_No, into: []byte) -> (found: bool, ok: bool) {
			f := (^Fake)(data)
			f.requests += 1
			if f.fail {
				return false, false
			}
			pg, there := f.pages[no]
			if !there {
				return false, true
			}
			copy(into, pg.bytes)
			return true, true
		},
		kept = proc(data: rawptr, name: string, allocator: runtime.Allocator) -> (bytes: []byte, found: bool, ok: bool) {
			f := (^Fake)(data)
			f.requests += 1
			if f.fail {
				return nil, false, false
			}
			b, there := f.kept[name]
			if !there {
				return nil, false, true
			}
			return slice.clone(b, allocator), true, true
		},
	}
}

// Whether a cut or a drop earlier in the same transaction takes away the row a put would find where it begins.
@(private = "file")
fake_cut_before :: proc(ops: []Op, put: Op) -> bool {
	for o in ops {
		if o.kind == .Log_Put && o.at == put.at {
			return false
		}
		if o.kind == .Log_Cut && o.at <= put.at || o.kind == .Log_Drop && o.at == put.at / zsp.SEGMENT {
			return true
		}
	}
	return false
}

@(private = "file")
fake_rows_drop :: proc(f: ^Fake, lo, hi: u64) {
	gone := make([dynamic]u64, context.temp_allocator)
	for off, _ in f.rows {
		if off >= lo && off < hi {
			append(&gone, off)
		}
	}
	for off in gone {
		delete(f.rows[off])
		delete_key(&f.rows, off)
	}
}

fake_destroy :: proc(f: ^Fake) {
	for _, b in f.rows {
		delete(b)
	}
	for _, pg in f.pages {
		delete(pg.bytes)
	}
	for _, b in f.kept {
		delete(b)
	}
	delete(f.rows)
	delete(f.pages)
	delete(f.kept)
}
