package zsp

import "core:math/rand"
import "core:slice"

Log_Read :: enum u8 {
	Read,
	Absent,
	Failed,
}

Disk :: struct {
	data:       rawptr,
	log_write:  proc(data: rawptr, off: u64, bytes: []byte) -> bool,
	log_read:   proc(data: rawptr, off: u64, into: []byte) -> Log_Read,
	log_end:    proc(data: rawptr) -> (end: u64, known: bool),
	log_drop:   proc(data: rawptr, segment: u64),
	log_truncate: proc(data: rawptr, off: u64),
	log_sync:   proc(data: rawptr) -> bool,
	page:       proc(data: rawptr, no: Page_No) -> ^Page,
	page_write: proc(data: rawptr, no: Page_No, bytes: []byte) -> bool,
	page_sync:  proc(data: rawptr) -> bool,
	close:      proc(data: rawptr),
	missed:     proc(data: rawptr) -> int,
	log_sync_start: proc(data: rawptr, token: u64) -> bool,
	page_sync_start: proc(data: rawptr, token: u64) -> bool,
	log_replayed: proc(data: rawptr, from: u64) -> bool,
}

Memory_Disk :: struct {
	log:         map[u64][dynamic]byte,
	pages:       map[Page_No]^Page,
	writes:      int,
	bytes:       int,
	syncs:       int,
	kept:        u64,
	fail:        bool,
	unreadable:  [dynamic]u64,
	read_fails:  int,
}

memory_disk :: proc(m: ^Memory_Disk) -> Disk {
	return {
		data = m,
		log_write = proc(data: rawptr, off: u64, bytes: []byte) -> bool {
			m := (^Memory_Disk)(data)
			if m.fail {
				return false
			}
			seg := off / SEGMENT
			if seg not_in m.log {
				m.log[seg] = make([dynamic]byte)
			}
			at := int(off % SEGMENT)
			b := &m.log[seg]
			if len(b) < at + len(bytes) {
				resize(b, at + len(bytes))
			}
			copy(b[at:], bytes)
			m.writes += 1
			m.bytes += len(bytes)
			return true
		},
		log_read = proc(data: rawptr, off: u64, into: []byte) -> Log_Read {
			m := (^Memory_Disk)(data)
			if slice.contains(m.unreadable[:], off / SEGMENT) || (m.read_fails > 0 && rand.int_max(m.read_fails) == 0) {
				return .Failed
			}
			b, ok := m.log[off / SEGMENT]
			at := int(off % SEGMENT)
			if !ok || at > len(b) {
				return .Absent
			}
			return .Read if copy(into, b[at:]) == len(into) else .Absent
		},
		log_end = proc(data: rawptr) -> (u64, bool) {
			m := (^Memory_Disk)(data)
			if m.read_fails > 0 && rand.int_max(m.read_fails) == 0 {
				return 0, false
			}
			return memory_disk_end(m), true
		},
		log_drop = proc(data: rawptr, segment: u64) {
			m := (^Memory_Disk)(data)
			if segment in m.log {
				delete(m.log[segment])
				delete_key(&m.log, segment)
			}
		},
		log_truncate = proc(data: rawptr, off: u64) {
			m := (^Memory_Disk)(data)
			for seg, &b in m.log {
				if seg == off / SEGMENT {
					resize(&b, min(len(b), int(off % SEGMENT)))
				} else if seg > off / SEGMENT {
					clear(&b)
				}
			}
		},
		log_sync = proc(data: rawptr) -> bool {
			m := (^Memory_Disk)(data)
			m.syncs += 1
			m.kept = memory_disk_end(m)
			return !m.fail
		},
		page = proc(data: rawptr, no: Page_No) -> ^Page {
			return (^Memory_Disk)(data).pages[no]
		},
		page_write = proc(data: rawptr, no: Page_No, bytes: []byte) -> bool {
			m := (^Memory_Disk)(data)
			pg, ok := m.pages[no]
			if !ok {
				pg = new(Page)
				m.pages[no] = pg
			}
			copy(([^]byte)(pg)[:size_of(Page)], bytes)
			m.writes += 1
			m.bytes += len(bytes)
			return true
		},
		page_sync = proc(data: rawptr) -> bool {
			m := (^Memory_Disk)(data)
			m.syncs += 1
			return !m.fail
		},
		close = proc(data: rawptr) {},
	}
}

@(private)
memory_disk_end :: proc(m: ^Memory_Disk) -> (end: u64) {
	for seg, b in m.log {
		end = max(end, seg * SEGMENT + u64(len(b)))
	}
	return
}

memory_disk_destroy :: proc(m: ^Memory_Disk) {
	for _, b in m.log {
		delete(b)
	}
	for _, pg in m.pages {
		free(pg)
	}
	delete(m.log)
	delete(m.pages)
	delete(m.unreadable)
}
