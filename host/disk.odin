/*
Package host runs nodes on a real machine: files, sockets, one thread, one event loop.
*/
package host

import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "../find"
import "../zsp"

// Segments are files named by number; pages live in one file, mapped for reading so that the
// operating system decides what stays in memory.
File_Disk :: struct {
	dir:     string, // owned
	tree:    ^os.File,
	mapped:  []byte,
	active:  ^os.File, // the segment being appended to
	number:  u64,
	reading: ^os.File, // the segment last read, if another
	read_no: u64,
	dirty:   bool,
	named:   bool, // a name made, or perhaps made, or removed in the directory since it was last synced: see disk_names
	removed: bool, // and of those, one removed
	failed:  bool, // a sync of the log that failed where it could not say so: every sync fails from then on
	hold:    bool, // the directory, from before anything in it is read or written: see hold.odin
	lock:    Maybe(Dir_Lock),
	look:    bool, // only: nothing is made, nor opened to be written
	host:    ^Host, // whose loop makes its fsyncs without waiting for them; none to make them as they are asked
	rolled:  [dynamic]Rolled, // segments the log has gone on from, written since last synced: made durable with it
	released: [dynamic]Released, // segments' files let go of, that the host's thread may still have something to do of
	unremoved: [dynamic]u64, // segments dropped whose files could not yet be removed, as on Windows one open elsewhere
	id:      u64, // what the host's thread knows its files' failures by: see disk_owner_failed
	// Pages asked of the host's thread to be written, read from what it writes until the store may no longer count on
	// what `page` gave it, at its next page sync, once each is written; and those a later write of the same page
	// overtook, let go of once they are written.
	pages:   map[zsp.Page_No]^Disk_Op,
	writer:  u64, // the host's thread's file the log was last written to
	overtaken: [dynamic]^Disk_Op,
}

@(private)
file_disks: u64 // atomic: the last File_Disk.id given

@(private)
Rolled :: struct {
	number: u64,
	file:   ^os.File,
}

@(private)
Released :: struct {
	number: u64,
	id:     u64, // as disk_release said: a closed handle's address may be another's by now
}

// Nothing is created until there is something to keep: merely asking about a space leaves no trace. With `hold`, the
// directory is held from then on, until the disk is closed, as by whoever keeps a store there; without, as by a command
// that only looks, it is not. What was opened of it is let go of should opening fail.
file_disk_open :: proc(d: ^File_Disk, dir: string, hold := false) -> bool {
	d.dir = strings.clone(dir)
	d.number = max(u64)
	d.read_no = max(u64)
	d.hold = hold
	d.id = sync.atomic_add(&file_disks, 1) + 1
	if !os.exists(dir) {
		return true
	}
	if !file_disk_make(d) {
		file_disk_close(d)
		return false
	}
	// What a disk before this one removed here, it may have stopped or been let go of before it kept removed: so the
	// first sync keeps them, as it keeps any removed since (disk_names). On Windows, a flush of the directory, there
	// the only one a removal needs; elsewhere the sync of it that the tree's name needs anyway.
	d.named, d.removed = !d.look, !d.look
	return true
}

file_disk_make :: proc(d: ^File_Disk) -> bool {
	if d.tree != nil {
		return true
	}
	path, _ := filepath.join({d.dir, "tree"}, context.temp_allocator)
	err: os.Error
	if d.look {
		if !os.exists(path) {
			return true // no pages, and perhaps a log
		}
		d.tree, err = os.open(path, {.Read})
		if err != nil {
			d.tree = nil
			return false
		}
		return file_remap(d)
	}
	if d.hold && d.lock == nil {
		d.lock = dir_hold(d.dir) or_return // which makes it, as dir_make does
	} else if !os.exists(d.dir) && !dir_make(d.dir) {
		return false
	}
	there := disk_named_there(d.host, path)
	d.tree, err = os.open(path, {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
	if err != nil {
		d.tree = nil
		return false
	}
	disk_named(d.host, d.tree, path, made = !there)
	d.named = true // the tree's name, perhaps made just now: the directory's own was kept as it was made
	return file_remap(d)
}

@(private)
file_remap :: proc(d: ^File_Disk) -> bool {
	if d.mapped != nil {
		virtual.unmap_file(d.mapped)
		d.mapped = nil
	}
	size, err := os.file_size(d.tree)
	if err != nil || size == 0 {
		return err == nil
	}
	merr: virtual.Map_File_Error
	d.mapped, merr = virtual.map_file_from_file(d.tree, {.Read})
	return merr == .None
}

@(private)
segment_path :: proc(d: ^File_Disk, number: u64) -> string {
	// Eight hex digits, and more when there are more, in order either way until there are.
	name: [20]byte
	at := len(name) - 4
	copy(name[at:], ".log")
	for n := number; n > 0 || at > len(name) - 12; n >>= 4 {
		at -= 1
		digit := byte(n & 15)
		name[at] = digit + ('0' if digit < 10 else 'a' - 10)
	}
	path, _ := filepath.join({d.dir, string(name[at:])}, context.temp_allocator)
	return path
}

@(private)
segment_number :: proc(name: string) -> (number: u64, ok: bool) {
	if !strings.has_suffix(name, ".log") {
		return
	}
	return strconv.parse_u64_of_base(name[:len(name) - 4], 16)
}

@(private)
segment_file :: proc(d: ^File_Disk, number: u64) -> ^os.File {
	if number == d.number && d.host == nil {
		return d.active // where the host's thread writes by it, another, as Windows makes each wait for the other
	}
	if number == d.read_no {
		return d.reading
	}
	if d.reading != nil {
		os.close(d.reading)
		d.reading, d.read_no = nil, max(u64)
	}
	f, err := os.open(segment_path(d, number), {.Read})
	if err != nil {
		return nil
	}
	d.reading, d.read_no = f, number
	return f
}

// Lets go of the files of segments from `first` on, before they go: one still open would be written to nothing, its
// writes lost with a sync to say they were kept, or read from as though it were still there; and Windows removes no file
// that is open. Of one the log went on from, too, not yet asked to be made durable: what it held is not wanted either.
@(private)
segments_close :: proc(d: ^File_Disk, first: u64, last := max(u64)) {
	if d.active != nil && d.number >= first && d.number <= last {
		segment_let_go(d, d.number, d.active)
		d.active, d.number, d.dirty = nil, max(u64), false // what it held is not wanted
	}
	if d.reading != nil && d.read_no >= first && d.read_no <= last {
		os.close(d.reading)
		d.reading, d.read_no = nil, max(u64)
	}
	#reverse for r, i in d.rolled {
		if r.number >= first && r.number <= last {
			segment_let_go(d, r.number, r.file)
			ordered_remove(&d.rolled, i)
		}
	}
}

// Lets go of the segment written to, as the log goes on from it to another: made durable with the next sync of the log,
// which is begun, not waited for, where the host's thread makes the fsyncs; else now. Until then nothing written to it
// is counted on, as nothing written since the last sync is.
@(private)
segment_roll :: proc(d: ^File_Disk) -> bool {
	switch {
	case !d.dirty:
		segment_let_go(d, d.number, d.active) // an fsync of it may yet be under way
	case d.host != nil:
		append(&d.rolled, Rolled{d.number, d.active})
	case !disk_sync(d, d.active, .Roll_Sync):
		return false
	case:
		os.close(d.active)
	}
	d.active, d.number, d.dirty = nil, max(u64), false
	return true
}

// Closes a file of the disk's, once the host's thread has done all asked of it, if it is the host's to do.
@(private)
file_let_go :: proc(d: ^File_Disk, f: ^os.File) {
	if d.host != nil {
		disk_release(d.host, f)
	} else {
		os.close(f)
	}
}

// The same, of a segment's file, which is waited for before the segment is removed.
@(private)
segment_let_go :: proc(d: ^File_Disk, number: u64, f: ^os.File) {
	if d.host == nil {
		os.close(f)
		return
	}
	#reverse for r, i in d.released {
		if !disk_known(d.host, r.id) {
			unordered_remove(&d.released, i) // closed since
		}
	}
	if id := disk_release(d.host, f); id != 0 {
		append(&d.released, Released{number, id})
	}
}

// Waits for all asked of a file to be done, before it is synced now: what failed of it fails this.
@(private)
file_drained :: proc(d: ^File_Disk, f: ^os.File) -> bool {
	return d.host == nil || disk_drain(d.host, f)
}

// Removes the file of a segment dropped, once nothing is asked of it; or later, at a settle, if it cannot be now. False
// if it cannot be now. Its name is kept removed by the next sync of the log or pages, made once it is (see disk_names).
@(private)
segment_remove :: proc(d: ^File_Disk, number: u64) -> bool {
	path := segment_path(d, number)
	#reverse for r, i in d.released {
		// Its handles' last fsyncs made, and the handles closed, as they are once none is left: so that the file goes.
		if r.number == number {
			disk_drain_closing(d.host, r.id)
		}
		if r.number == number || !disk_known(d.host, r.id) {
			unordered_remove(&d.released, i)
		}
	}
	if os.remove(path) != nil && os.exists(path) {
		append(&d.unremoved, number)
		return false
	}
	segment_removed(d, path)
	return true
}

// A segment's file removed: as it is, and only once it is, so that the directory's next sync, which keeps it removed, is
// made after it.
@(private)
segment_removed :: proc(d: ^File_Disk, path: string) {
	d.named, d.removed = true, true
	disk_named(d.host, nil, path)
}

// As a settle begins: removes what could not be removed before.
file_disk_settle :: proc(d: ^File_Disk) {
	#reverse for number, i in d.unremoved {
		path := segment_path(d, number)
		if os.remove(path) == nil || !os.exists(path) {
			unordered_remove(&d.unremoved, i)
			segment_removed(d, path)
		}
	}
}

// As a tick begins, outside anything the store does: lets go of the pages written since. Between ticks the store holds
// nothing `page` gave it, so they are read from the mapping from now on, which must reach them: held no longer than it
// takes the writer to write them, as before they were only as long as the loop's own write took.
file_disk_pages_settle :: proc(d: ^File_Disk) {
	if len(d.pages) == 0 && len(d.overtaken) == 0 || disk_owner_failed(d.host, d.id) {
		return
	}
	file_pages_settle(d)
	if d.tree != nil {
		if size, err := os.file_size(d.tree); err == nil && int(size) != len(d.mapped) {
			file_remap(d)
		}
	}
}

// An fsync made now, by the loop, as a sync that must be had at once is: as the host's thread makes one, by the same call.
@(private)
disk_sync :: proc(d: ^File_Disk, f: ^os.File, kind: Tick_Disk) -> bool {
	since := ticks_now()
	defer ticks_disk(kind, since)
	return file_durable(f)
}

// Keeps the names in the directory as they are, should any have been made or removed since this last did: a sync of a
// file keeps what it holds, and not that it is there to be found; nor does it keep a segment that was removed from coming
// back, as one beyond the log's end would, after its tail was cut and written again, to be read as though it followed.
// Once for each file opened to be written, which may or may not have been made then, and after any are removed; before
// anything kept is said to be. The directory's own name was kept when it was made (dir_make). Names removed are kept
// removed as Windows keeps them, by a flush of the directory, which nothing else there needs (see dir_removed_durable).
//
// Made now, by the loop, after what the host's thread was asked of the directory before (disk_drain_dir), as a file's
// sync made now is; or asked of the thread, with the files' (disk_dir_ask). Either is made after every name it is
// to keep was made or removed: as the flags are set only once one is, and cleared only as a sync of them is made or
// asked, after.
@(private)
disk_names :: proc(d: ^File_Disk) -> bool {
	if d.host != nil {
		disk_drain_dir(d.host, d.dir)
		if disk_owner_failed(d.host, d.id) {
			return false
		}
	}
	if !d.named {
		return true
	}
	since := ticks_now()
	defer ticks_disk(.Dir_Sync, since)
	if !(dir_removed_durable(d.dir) if d.removed else dir_durable(d.dir)) {
		return false
	}
	d.named, d.removed = false, false
	return true
}

// What a sync begun asks of the directory (disk_sync_ask): a sync of it, if names are to be kept, those made or removed
// before now, which are then no more to be; else, while a sync of it asked before is still to be done, to wait for
// that, which keeps what this one is to count on; else nothing.
@(private)
disk_dir_ask :: proc(d: ^File_Disk) -> (ask: Disk_Dir_Ask) {
	switch {
	case d.named:
		ask = {dir = d.dir, removed = d.removed}
		d.named, d.removed = false, false
	case disk_find_dir(d.host, d.dir) != nil:
		ask = {dir = d.dir, wait = true}
	}
	return
}

// The host's thread's file of a segment's handle, which writes are asked of.
@(private)
segment_disk_file :: proc(d: ^File_Disk, f: ^os.File, number: u64) -> ^Disk_File {
	x := disk_file(d.host, f, d.id)
	x.segment = number + 1
	return x
}

// A page asked to be written: read from what is written, until it is written and the store's next page sync.
@(private)
file_page_hold :: proc(d: ^File_Disk, no: zsp.Page_No, op: ^Disk_Op) {
	if was, held := d.pages[no]; held {
		append(&d.overtaken, was)
	}
	d.pages[no] = op
}

// Lets go of the pages written since they were asked, as the store's page sync does of what `page` gave it: read
// from the mapping from now on, which must reach them (file_remap).
@(private)
file_pages_settle :: proc(d: ^File_Disk) {
	done := make([dynamic]zsp.Page_No, context.temp_allocator)
	for no, op in d.pages {
		// Written, that is: one that failed was not, and is still read from what it was to write, the disk failed
		// for good, until it is let go of.
		if op.done && op.ok {
			append(&done, no)
		}
	}
	for no in done {
		disk_op_free(d.pages[no])
		delete_key(&d.pages, no)
	}
	#reverse for op, i in d.overtaken {
		if op.done {
			disk_op_free(op)
			unordered_remove(&d.overtaken, i)
		}
	}
}

@(require_results)
file_disk :: proc(d: ^File_Disk) -> zsp.Disk {
	disk := file_disk_waiting(d)
	if d.host != nil {
		disk.log_sync_start = proc(data: rawptr, token: u64) -> bool {
			d := (^File_Disk)(data)
			since := ticks_now()
			defer ticks_disk(.Log_Sync_Start, since)
			if d.failed || disk_owner_failed(d.host, d.id) {
				return false
			}
			// Every segment the log went on from since, then the one it goes on in, and the directory if names were
			// made or removed in it: all, as one sync, for one token.
			files := make([dynamic]^os.File, context.temp_allocator)
			for r in d.rolled {
				append(&files, r.file)
			}
			if d.active != nil && d.dirty {
				append(&files, d.active)
				d.dirty = false // what is written from now on is for the next
			}
			disk_sync_ask(d.host, token, d.id, disk_dir_ask(d), ..files[:])
			for r in d.rolled {
				segment_let_go(d, r.number, r.file) // closed once it is durable
			}
			clear(&d.rolled)
			return true
		}
		disk.page_sync_start = proc(data: rawptr, token: u64) -> bool {
			d := (^File_Disk)(data)
			since := ticks_now()
			defer ticks_disk(.Page_Sync_Start, since)
			if d.failed || disk_owner_failed(d.host, d.id) {
				return false
			}
			if d.tree == nil {
				disk_sync_ask(d.host, token, d.id, disk_dir_ask(d))
				return true
			}
			// Read from the mapping from now on, durable or not, of those written: so it must reach every one.
			file_pages_settle(d)
			size, err := os.file_size(d.tree)
			if err != nil || (int(size) != len(d.mapped) && !file_remap(d)) {
				return false
			}
			disk_sync_ask(d.host, token, d.id, disk_dir_ask(d), d.tree)
			return true
		}
		disk.page_take = proc(data: rawptr, no: zsp.Page_No, page: ^zsp.Page) -> bool {
			d := (^File_Disk)(data)
			if !file_disk_make(d) || d.failed || disk_owner_failed(d.host, d.id) {
				free(page)
				return false
			}
			since := ticks_now()
			defer ticks_disk(.Page_Write, since)
			file_page_hold(d, no, disk_write(d.host, disk_file(d.host, d.tree, d.id), i64(no) * zsp.PAGE_SIZE, page = page, kept = true))
			disk_hold(d.host) // no more held than any write may be
			return true
		}
	}
	return disk
}

@(private)
file_disk_waiting :: proc(d: ^File_Disk) -> zsp.Disk {
	return {
		data = d,
		log_write = proc(data: rawptr, off: u64, bytes: []byte) -> bool {
			d := (^File_Disk)(data)
			if !file_disk_make(d) {
				return false
			}
			number := off / zsp.SEGMENT
			if number != d.number {
				if d.active != nil && !segment_roll(d) {
					return false
				}
				path := segment_path(d, number)
				there := disk_named_there(d.host, path)
				f, err := os.open(path, {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
				if err != nil {
					d.active, d.number = nil, max(u64)
					return false
				}
				disk_named(d.host, f, path, made = !there)
				d.active, d.number, d.named = f, number, true
			}
			since := ticks_now()
			defer ticks_disk(.Log_Write, since)
			d.dirty = true
			if d.host != nil {
				x := segment_disk_file(d, d.active, number)
				if x.id != d.writer {
					// Gone on in another segment: written only after all asked of the one before (disk_may).
					x.after, d.writer = d.writer, x.id
				}
				// Written now, as a loop's write to a file nothing else is doing anything of takes no time to speak
				// of: held in memory and handed to a thread only while something of the file is under way, an
				// fsync above all, behind which a write waited for as long as it took, the loop with it.
				if !(len(x.queue) == 0 && disk_writes_done(d.host, x) && !disk_owner_failed(d.host, d.id)) {
					// Written by the host's thread, read meanwhile from what it writes (log_read); and what fails of
					// it fails the next sync, and every one after, as a sync's failure does.
					disk_write(d.host, x, i64(off % zsp.SEGMENT), bytes)
					disk_hold(d.host)
					return true
				}
			}
			n, err := os.write_at(d.active, bytes, i64(off % zsp.SEGMENT))
			disk_noted(d.host, d.active, i64(off % zsp.SEGMENT), bytes[:max(n, 0)])
			return err == nil && n == len(bytes)
		},
		log_read = proc(data: rawptr, off: u64, into: []byte) -> bool {
			d := (^File_Disk)(data)
			number, at := off / zsp.SEGMENT, i64(off % zsp.SEGMENT)
			f := segment_file(d, number)
			if f == nil {
				return false
			}
			n, _ := os.read_at(f, into, at)
			if d.host == nil {
				return n == len(into)
			}
			// And what the host's thread is to write there and has not yet been seen to have, as though it had, in the
			// order asked: so far as all of it reaches on from what the file had.
			end := i64(max(n, 0))
			for x in d.host.disk.files {
				if x.owner != d.id || x.segment != number + 1 {
					continue
				}
				for op in x.queue {
					if op.sync {
						continue
					}
					lo, hi := op.at - at, op.at - at + i64(len(op.bytes))
					if hi <= 0 || lo >= i64(len(into)) {
						continue
					}
					from := max(lo, 0)
					copy(into[from:min(hi, i64(len(into)))], op.bytes[from - lo:])
					if lo <= end {
						end = max(end, hi)
					}
				}
			}
			return end >= i64(len(into))
		},
		log_replayed = proc(data: rawptr, from: u64) -> bool {
			d := (^File_Disk)(data)
			// Each segment from there on, made durable by the next sync of the log, as one the log has gone on from is.
			// One that cannot be had to be made durable fails the store: it would be counted on, and might be lost.
			files, err := os.read_all_directory_by_path(d.dir, context.temp_allocator)
			if err != nil {
				return false
			}
			for f in files {
				if number, ok := segment_number(f.name); ok && number >= from / zsp.SEGMENT {
					g, gerr := os.open(f.fullpath, {.Read, .Write})
					if gerr != nil {
						return false
					}
					disk_named(d.host, g, f.fullpath)
					append(&d.rolled, Rolled{number, g})
				}
			}
			return true
		},
		log_end = proc(data: rawptr) -> (end: u64) {
			d := (^File_Disk)(data)
			if d.host != nil {
				disk_owner_drain(d.host, d.id) // what is asked to be written, written: as a store opens, nothing is
			}
			files, _ := os.read_all_directory_by_path(d.dir, context.temp_allocator)
			for f in files {
				if number, ok := segment_number(f.name); ok && f.size > 0 {
					end = max(end, number * zsp.SEGMENT + u64(f.size))
				}
			}
			return
		},
		log_drop = proc(data: rawptr, segment: u64) {
			d := (^File_Disk)(data)
			segments_close(d, segment, segment)
			segment_remove(d, segment)
		},
		log_truncate = proc(data: rawptr, off: u64) {
			d := (^File_Disk)(data)
			if d.host != nil {
				disk_owner_drain(d.host, d.id) // what is asked to be written, written first: else cut, then written
			}
			last := off / zsp.SEGMENT
			segments_close(d, last + 1)
			// What is not done here is not kept, and fails the log's next sync and every one after: so with any segment
			// past the cut found or not, removed or not, or the cut made or not.
			files, lerr := os.read_all_directory_by_path(d.dir, context.temp_allocator)
			if lerr != nil {
				d.failed = true
			}
			for f in files {
				// Removed now, whatever the host's thread had of it done first, and kept removed by the directory's next
				// sync (disk_names). One that cannot be would be read as though it followed once the log reached it
				// again: so nothing is kept from then on.
				if number, ok := segment_number(f.name); ok && number > last && !segment_remove(d, number) {
					d.failed = true
				}
			}
			// The cut is kept by the next sync of the log, as a write is: the segment cut is the one the log goes on in,
			// none being left past it. Before it is, a sync would keep the log as it was, a torn tail and all.
			if last == d.number {
				if os.truncate(d.active, i64(off % zsp.SEGMENT)) != nil {
					d.failed = true
				}
				disk_noted(d.host, d.active, i64(off % zsp.SEGMENT), nil, truncated = true)
				d.dirty = true
				return
			}
			segments_close(d, last, last) // a handle read from, beside the one written to; or one gone on from
			// One before it, as a log never cuts past where it writes, but a caller of the Disk might: let go of as on
			// going on from it to another, or else the log is not kept, and says so at its next sync.
			if d.active != nil && !segment_roll(d) {
				d.failed = true
				os.close(d.active)
				d.active, d.number, d.dirty = nil, max(u64), false
			}
			path := segment_path(d, last)
			f, err := os.open(path, {.Read, .Write})
			if err != nil {
				d.failed ||= os.exists(path) // one not there has nothing to cut, as when the cut is at the start of a segment
			} else {
				disk_named(d.host, f, path)
				if os.truncate(f, i64(off % zsp.SEGMENT)) != nil {
					d.failed = true
				}
				disk_noted(d.host, f, i64(off % zsp.SEGMENT), nil, truncated = true)
				d.active, d.number, d.dirty = f, last, true
			}
		},
		log_sync = proc(data: rawptr) -> bool {
			d := (^File_Disk)(data)
			if d.failed {
				return false
			}
			// What the host's thread is still making durable of segments let go of, first: a sync made now counts on
			// them as on any, and fails if any of them failed, however long ago.
			if d.host != nil {
				for r in d.released {
					disk_drain_closing(d.host, r.id)
				}
				clear(&d.released)
				if disk_owner_failed(d.host, d.id) {
					return false
				}
			}
			for len(d.rolled) > 0 {
				f := d.rolled[0].file
				if !file_drained(d, f) || !disk_sync(d, f, .Roll_Sync) {
					return false
				}
				ordered_remove(&d.rolled, 0)
				file_let_go(d, f)
			}
			if d.active != nil && !file_drained(d, d.active) {
				return false
			}
			if d.active != nil && d.dirty {
				if !disk_sync(d, d.active, .Log_Sync) {
					return false
				}
				d.dirty = false
			}
			return disk_names(d) && !disk_owner_failed(d.host, d.id)
		},
		page = proc(data: rawptr, no: zsp.Page_No) -> ^zsp.Page {
			d := (^File_Disk)(data)
			if op, held := d.pages[no]; held {
				return op.page if op.page != nil else (^zsp.Page)(raw_data(op.bytes))
			}
			if no >= u64(len(d.mapped) / zsp.PAGE_SIZE) {
				return nil
			}
			return (^zsp.Page)(raw_data(d.mapped[int(no) * zsp.PAGE_SIZE:]))
		},
		page_write = proc(data: rawptr, no: zsp.Page_No, bytes: []byte) -> bool {
			d := (^File_Disk)(data)
			if !file_disk_make(d) {
				return false
			}
			block: [zsp.PAGE_SIZE]byte
			copy(block[:], bytes)
			since := ticks_now()
			if d.host != nil {
				defer ticks_disk(.Page_Write, since)
				if d.failed || disk_owner_failed(d.host, d.id) {
					return false
				}
				file_page_hold(d, no, disk_write(d.host, disk_file(d.host, d.tree, d.id), i64(no) * zsp.PAGE_SIZE, block[:], kept = true))
				disk_hold(d.host)
				return true
			}
			n, err := os.write_at(d.tree, block[:], i64(no) * zsp.PAGE_SIZE)
			ticks_disk(.Page_Write, since)
			disk_noted(d.host, d.tree, i64(no) * zsp.PAGE_SIZE, block[:max(n, 0)])
			return err == nil && n == len(block)
		},
		page_sync = proc(data: rawptr) -> bool {
			d := (^File_Disk)(data)
			if d.failed || disk_owner_failed(d.host, d.id) {
				return false
			}
			if d.tree == nil || d.look {
				return true // nothing to make durable; or, only looked at, nothing it holds is reused
			}
			if !file_drained(d, d.tree) || !disk_sync(d, d.tree, .Page_Sync) || !disk_names(d) {
				return false
			}
			file_pages_settle(d)
			size, err := os.file_size(d.tree)
			return err == nil && (int(size) == len(d.mapped) || file_remap(d))
		},
		close = proc(data: rawptr) {
			file_disk_close((^File_Disk)(data))
		},
	}
}

// Lets go of all a disk has open, and last of its directory, if held.
file_disk_close :: proc(d: ^File_Disk) {
	if d.mapped != nil {
		virtual.unmap_file(d.mapped)
	}
	for f in ([]^os.File{d.tree, d.active}) {
		if f != nil {
			file_let_go(d, f)
		}
	}
	if d.reading != nil {
		os.close(d.reading)
	}
	for r in d.rolled {
		file_let_go(d, r.file) // what was not synced was not counted on
	}
	delete(d.rolled)
	delete(d.released)
	if d.host != nil {
		// No handle outlives the disk, nor its directory's lock: what the host's thread has of them is done, and each
		// closed, before what could not be removed is removed and the directory let go of.
		disk_owner_drain(d.host, d.id)
		delete_key(&d.host.disk.failed, d.id)
	}
	// Every write asked of the host's thread done, by now: what it wrote from is let go of, after.
	for _, op in d.pages {
		disk_op_free(op)
	}
	delete(d.pages)
	for op in d.overtaken {
		disk_op_free(op)
	}
	delete(d.overtaken)
	file_disk_settle(d)
	delete(d.unremoved)
	if lock, held := d.lock.?; held {
		dir_unlock(lock)
	}
	delete(d.dir)
	d^ = {}
}

// The latest stamp time a store nobody is running has seen, as its pages and log say: only looked at, nothing made.
clock_of :: proc(dir: string) -> u64 {
	d: File_Disk
	d.look = true
	if !os.exists(dir) || !file_disk_open(&d, dir) {
		return 0
	}
	disk := file_disk(&d)
	defer disk.close(disk.data)
	return zsp.store_clock(disk)
}

// Where an index rests. It can always be made again, so nothing about it need be careful.
Pages_File :: struct {
	path:   string, // owned
	file:   ^os.File,
	mapped: []byte,
	size:   int, // as far as it has been written
}

pages_file :: proc(p: ^Pages_File, dir: string) -> find.Disk {
	p.path, _ = filepath.join({dir, "find"})
	return {
		data = p,
		view = proc(data: rawptr, no: u32) -> []byte {
			p := (^Pages_File)(data)
			if p.file == nil && (!os.exists(p.path) || !pages_make(p)) {
				return nil
			}
			end := (int(no) + 1) * find.PAGE_SIZE
			if end > p.size {
				return nil
			}
			if end > len(p.mapped) {
				if p.mapped != nil {
					virtual.unmap_file(p.mapped)
				}
				err: virtual.Map_File_Error
				p.mapped, err = virtual.map_file_from_file(p.file, {.Read})
				if err != .None {
					p.mapped = nil
					return nil
				}
			}
			return p.mapped[end - find.PAGE_SIZE:end] if end <= len(p.mapped) else nil
		},
		write = proc(data: rawptr, no: u32, bytes: []byte) -> bool {
			p := (^Pages_File)(data)
			if p.file == nil && !pages_make(p) {
				return false
			}
			at := int(no) * find.PAGE_SIZE
			when ODIN_OS == .Windows {
				// A file does not grow there while it is mapped.
				if at + len(bytes) > p.size && p.mapped != nil {
					virtual.unmap_file(p.mapped)
					p.mapped = nil
				}
			}
			n, err := os.write_at(p.file, bytes, i64(at))
			p.size = max(p.size, at + n)
			return err == nil && n == len(bytes)
		},
		sync = proc(data: rawptr) -> bool {
			p := (^Pages_File)(data)
			return p.file == nil || file_durable(p.file)
		},
		close = proc(data: rawptr) {
			p := (^Pages_File)(data)
			if p.mapped != nil {
				virtual.unmap_file(p.mapped)
			}
			if p.file != nil {
				os.close(p.file)
			}
			delete(p.path)
			p^ = {}
		},
	}
}

@(private)
pages_make :: proc(p: ^Pages_File) -> bool {
	err: os.Error
	p.file, err = os.open(p.path, {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
	if err != nil {
		p.file = nil
		return false
	}
	size, serr := os.file_size(p.file)
	p.size = int(size)
	return serr == nil
}
