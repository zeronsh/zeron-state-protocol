package zsp_rivet

import "base:runtime"
import "core:log"
import "libs:rivet"
import "libs:zsp/zsp"
import sd "../disk"

// ../disk's database, as the actor's SQLite: the tables migrate makes. Every call is a round trip to the engine, on the
// context of the hook that is running (Vars.ctx).
@(private)
sql_backend :: proc(v: ^Vars) -> sd.Backend {
	return {
		data = v,
		commit = proc(data: rawptr, ops: []sd.Op) -> bool {
			v := (^Vars)(data)
			statements := make([dynamic]rivet.Statement, 0, len(ops) + 4, context.temp_allocator)
			for op in ops {
				at := rivet.Sql_Value(i64(op.at))
				switch op.kind {
				case .Log_Put:
					append(&statements, rivet.Statement{"INSERT INTO log (off, data) VALUES (?, ?)", params(at, op.bytes)})
				case .Log_Cut:
					append(&statements, rivet.Statement{"DELETE FROM log WHERE off >= ?", params(at)})
					append(&statements, rivet.Statement{"UPDATE log SET data = substr(data, 1, ? - off) WHERE off < ? AND off + length(data) > ?", params(at, at, at)})
				case .Log_Drop:
					append(&statements, rivet.Statement{"DELETE FROM log WHERE off >= ? AND off < ?", params(i64(op.at * zsp.SEGMENT), i64((op.at + 1) * zsp.SEGMENT))})
				case .Page_Put:
					append(&statements, rivet.Statement{"INSERT OR REPLACE INTO pages (no, level, data) VALUES (?, ?, ?)", params(at, i64(op.level), op.bytes)})
				case .Keep:
					if op.bytes == nil {
						append(&statements, rivet.Statement{"DELETE FROM kept WHERE name = ?", params(op.name)})
					} else {
						append(&statements, rivet.Statement{"INSERT OR REPLACE INTO kept (name, data) VALUES (?, ?)", params(op.name, op.bytes)})
					}
				}
			}
			// One transaction: the engine runs a batch as one, all of it or none.
			_, err := rivet.sql_batch(v.ctx, statements[:], context.temp_allocator)
			return said(v, "a commit", err)
		},
		log_ends = proc(data: rawptr, into: ^map[u64]u64) -> bool {
			v := (^Vars)(data)
			result, err := rivet.sql_execute(v.ctx, "SELECT off, length(data) FROM log WHERE off IN (SELECT max(off) FROM log GROUP BY off / ?)", i64(zsp.SEGMENT), allocator = context.temp_allocator)
			said(v, "reading where the log ends", err) or_return
			for row in result.rows {
				off, n := integer(row[0]) or_return, integer(row[1]) or_return
				into[off / zsp.SEGMENT] = off + n
			}
			return true
		},
		log_rows = proc(data: rawptr, lo, hi: u64, each: proc(data: rawptr, off: u64, bytes: []byte), each_data: rawptr) -> bool {
			v := (^Vars)(data)
			result, err := rivet.sql_execute(v.ctx, "SELECT off, data FROM log WHERE off >= coalesce((SELECT max(off) FROM log WHERE off <= ?), ?) AND off < ? ORDER BY off", i64(lo), i64(lo), i64(hi), allocator = context.temp_allocator)
			said(v, "reading the log", err) or_return
			for row in result.rows {
				off := integer(row[0]) or_return
				bytes := row[1].([]byte) or_return
				each(each_data, off, bytes)
			}
			return true
		},
		branches = proc(data: rawptr, from: zsp.Page_No, most: int, each: proc(data: rawptr, no: zsp.Page_No, bytes: []byte), each_data: rawptr) -> (n: int, ok: bool) {
			v := (^Vars)(data)
			result, err := rivet.sql_execute(v.ctx, "SELECT no, data FROM pages WHERE level > 0 AND no >= ? ORDER BY no LIMIT ?", i64(from), i64(most), allocator = context.temp_allocator)
			said(v, "reading branches", err) or_return
			for row in result.rows {
				no := integer(row[0]) or_return
				bytes := row[1].([]byte) or_return
				each(each_data, no, bytes)
			}
			return len(result.rows), true
		},
		page_read = proc(data: rawptr, no: zsp.Page_No, into: []byte) -> (found: bool, ok: bool) {
			v := (^Vars)(data)
			result, err := rivet.sql_execute(v.ctx, "SELECT data FROM pages WHERE no = ?", i64(no), allocator = context.temp_allocator)
			said(v, "reading a page", err) or_return
			if len(result.rows) == 0 {
				return false, true
			}
			bytes := result.rows[0][0].([]byte) or_return
			copy(into, bytes)
			return true, true
		},
		kept = proc(data: rawptr, name: string, allocator: runtime.Allocator) -> (bytes: []byte, found: bool, ok: bool) {
			v := (^Vars)(data)
			result, err := rivet.sql_execute(v.ctx, "SELECT data FROM kept WHERE name = ?", name, allocator = allocator)
			said(v, "reading what is kept", err) or_return
			if len(result.rows) == 0 {
				return nil, false, true
			}
			bytes = result.rows[0][0].([]byte) or_return
			return bytes, true, true
		},
	}
}

@(private)
params :: proc(values: ..rivet.Sql_Value) -> []rivet.Sql_Value {
	p := make([]rivet.Sql_Value, len(values), context.temp_allocator)
	copy(p, values)
	return p
}

@(private)
integer :: proc(value: rivet.Sql_Value) -> (u64, bool) {
	n, ok := value.(i64)
	return u64(n), ok && n >= 0
}

// Whether a request was answered: if not, said in the log, once, as storage failed.
@(private)
said :: proc(v: ^Vars, what: string, err: rivet.Error) -> bool {
	if err == nil {
		return true
	}
	log.errorf("zsp-relay %s: %s failed: %s", hex(v.space[:]), what, rivet.error_string(err))
	return false
}
