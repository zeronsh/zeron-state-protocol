package zsp

import "core:math/rand"
import "core:slice"

// What the store needs from the outside world. Every call is synchronous; errors are fatal to the
// store and surface as `false`, because a log that cannot be written must not be acknowledged.

// What a read of the log came to. A read that failed says nothing of what is there, and is never taken for one of
// nothing: a store that took it so would open short, cut the log where the failure began, and checkpoint what it had
// lost (see log_scan).
Log_Read :: enum u8 {
	Read, // all of what was asked
	Absent, // not all of it is there: it lies past the end of what is, or, where storage may answer "not yet", is not here yet (Disk.missed)
	Failed, // the read itself failed, as a segment that could not be opened, or an error reading it
}

Disk :: struct {
	data:       rawptr,
	// Append-only segments of SEGMENT bytes, addressed by a flat 64-bit offset.
	log_write:  proc(data: rawptr, off: u64, bytes: []byte) -> bool,
	log_read:   proc(data: rawptr, off: u64, into: []byte) -> Log_Read,
	// One past the last byte that may have been written; or that it could not be told, as when what holds the log could
	// not be listed, which says nothing of where it ends: never taken for a log that is empty.
	log_end:    proc(data: rawptr) -> (end: u64, known: bool),
	log_drop:   proc(data: rawptr, segment: u64), // delete a whole segment
	log_truncate: proc(data: rawptr, off: u64), // forget everything from here on
	log_sync:   proc(data: rawptr) -> bool,
	// Pages of PAGE_SIZE bytes. `page` returns memory valid until the next `page_sync`.
	page:       proc(data: rawptr, no: Page_No) -> ^Page,
	page_write: proc(data: rawptr, no: Page_No, bytes: []byte) -> bool,
	page_sync:  proc(data: rawptr) -> bool,
	close:      proc(data: rawptr),
	// Storage that may answer "not yet", as a cache over object storage does: a page that is not yet here reads as
	// EMPTY_PAGE, log_read says .Absent, and this counts both. Nil for storage that always answers. See lazy.odin.
	missed:     proc(data: rawptr) -> int,
	// Storage that can make what was written to the log durable without the caller waiting, as log_sync does with it:
	// begins that, for everything written to the log so far, and says whether it could. Whoever drives the store then
	// says how it ended, by store_disk_synced with the same token, once it has: never before this returns. Nil where
	// a sync is had only by waiting for it. See Flight.
	log_sync_start: proc(data: rawptr, token: u64) -> bool,
	// The same, for pages written: what `page` returned is no longer valid once this returns, and every page written is
	// read by it from then on, durable or not. Nil where there is no log_sync_start, or a page sync must be waited for.
	page_sync_start: proc(data: rawptr, token: u64) -> bool,
	// Told, as a store opens, that the log from here to its end was found there and replayed, and so may be in the
	// system's keeping rather than the disk's, as when whoever wrote it was killed before its sync: whatever syncs the log
	// next makes it durable too, all of it, before the store counts on any of it. Nil where log_sync does that anyway.
	log_replayed: proc(data: rawptr, from: u64) -> bool, // false if it cannot be: the store fails to open
}

// A disk in memory, which can also forget everything that was not synced.
Memory_Disk :: struct {
	log:         map[u64][dynamic]byte, // by segment
	pages:       map[Page_No]^Page,
	writes:      int,
	bytes:       int,
	syncs:       int,
	kept:        u64, // the log's end when it was last synced
	fail:        bool, // writes and syncs, from now on
	// Reads of the log that fail, as a disk's may, said as such: those of these segments, every one; and any, one in
	// this many, drawn from the context's generator, as a sim has them.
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
