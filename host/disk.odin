/*
Package host runs nodes on a real machine: files, sockets, one thread, one event loop.
*/
package host

import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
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
	// The segment being appended to, open to be read, where the host's thread writes it: never read through the handle
	// written with, which on Windows waits for the write under way (os.read_at and os.write_at take the same lock of a
	// handle's), and the write, for a flush of the file under way.
	tail:    ^os.File,
	tail_no: u64,
	// The segment the log goes on in next, as far as is known, and that segment made by the host's thread before the log
	// needs it, or being made: see segment_ahead.
	next_no: u64,
	ahead:   Disk_Made,
	// The segment the log goes on in (number) is the one made ahead, still being made: what is written to it, and asked
	// of it, is handed to the host's thread meanwhile, to be done once it is (disk_write_ask_of), and `active` is nil
	// until the loop sees it made (coming_had). So a write of the log does not wait for its segment's making: a store's
	// first write, as soon as it is opened, waited for segment 0's, which on Windows, under a test suite's load, was seen
	// to take 710 ms. What needs the file itself does: going on from it, a cut, a sync had at once, the disk's close; and
	// segment 1, which segment 0 is made durable before (log_write); and more handed over than may be (disk_held_back).
	coming:  bool,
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
	d.tail_no = max(u64)
	d.hold = hold
	d.id = sync.atomic_add(&file_disks, 1) + 1
	switch file_there(dir) {
	case .Absent:
		return true
	case .Failed:
		// Which says nothing of whether a store is there: taken for none, as it was, it was opened as one, unheld.
		report(.Error, "could not tell whether there is a store in ", dir)
		file_disk_close(d)
		return false
	case .Read:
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
		switch file_there(path) {
		case .Absent:
			return true // no pages, and perhaps a log
		case .Failed:
			return false // which may be there: not taken for no pages, as a store of nothing but a log
		case .Read:
		}
		d.tree, err = os.open(path, {.Read})
		if err != nil {
			d.tree = nil
			return false
		}
		if !file_remap(d) {
			os.close(d.tree)
			d.tree = nil
			return false
		}
		return true
	}
	if d.hold && d.lock == nil {
		d.lock = dir_hold(d.dir) or_return // which makes it, as dir_make does
	} else {
		switch file_there(d.dir) {
		case .Failed:
			return false
		case .Absent:
			dir_make(d.dir) or_return
		case .Read:
		}
	}
	there := disk_named_there(d.host, path)
	d.tree, err = os.open(path, {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
	if err != nil {
		d.tree = nil
		return false
	}
	disk_named(d.host, d.tree, path, made = !there)
	d.named = true // the tree's name, perhaps made just now: the directory's own was kept as it was made
	if !file_remap(d) {
		file_let_go(d, d.tree)
		d.tree = nil
		return false
	}
	segment_ahead(d) // there being somewhere to make it now
	return true
}

// Where the log of a store just opened goes on: so that the segment it goes on in is made, or opened, before it is
// needed, by the host's thread (segment_ahead). Where the log goes on in one already, its own or one still being made
// (File_Disk.coming), the next after that: never that one again.
file_disk_ahead :: proc(d: ^File_Disk, tail: u64) {
	d.next_no = d.number + 1 if d.active != nil || d.coming else tail / zsp.SEGMENT
	segment_ahead(d)
}

// Has the host's thread make the segment the log goes on in next, or open it if it is there, before the log needs it:
// the loop never makes a file, which on Windows, with every core busy, was seen to take up to 690 ms. Made with nothing
// in it, it is no part of the log, whatever is lost: a segment with nothing in it reads as none there (read_part), and
// is not where the log ends (log_end). So it may be made at any time, its name kept or not, before what comes before it
// in the log is kept or after: what is written to it is written only once the log goes on in it, and counted on only
// once an fsync of it, and of every segment before, and a sync of the directory asked after it was made, are done.
@(private)
segment_ahead :: proc(d: ^File_Disk) {
	// Nor while the one the log goes on in is still being made ahead: the next is asked once the loop has that.
	if d.host == nil || d.look || d.tree == nil || d.failed || d.coming || disk_owner_failed(d.host, d.id) {
		return
	}
	if d.ahead.state != .None {
		if d.ahead.number == d.next_no {
			return
		}
		ahead_drop(d)
	}
	disk_make_ask(d.host, d.id, segment_path(d, d.next_no), &d.ahead)
	d.ahead.number = d.next_no
}

// The segment made ahead, if it is this one, waited for if it is still being made: else nil, and whatever was made
// ahead let go of. Nil too if it could not be made.
@(private)
ahead_take :: proc(d: ^File_Disk, number: u64) -> ^os.File {
	if d.ahead.state == .None {
		return nil
	}
	if d.ahead.number != number {
		ahead_drop(d)
		return nil
	}
	ahead_wait(d)
	f := d.ahead.file
	d.ahead = {}
	return f
}

@(private)
ahead_wait :: proc(d: ^File_Disk) {
	for d.ahead.state == .Making {
		disk_wait(d.host, d.ahead.x)
		disk_advance(d.host)
	}
}

// The log goes on in segment `number`, its file had now: made by the host's thread before it was needed, as it was
// asked to be when the log went on in the one before it (segment_ahead), and waited for if it is still being made; or
// else made now, as when it could not be made, or there is no such thread.
@(private)
segment_take :: proc(d: ^File_Disk, number: u64) -> bool {
	path := segment_path(d, number)
	f := ahead_take(d, number)
	if f == nil {
		there := disk_named_there(d.host, path)
		err: os.Error
		if f, err = os.open(path, {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User}); err != nil {
			return false
		}
		disk_named(d.host, f, path, made = !there)
	}
	if number == 1 {
		// Make segment 0 and its directory entry durable before anything is written to segment 1 (on POSIX,
		// disk_sync + dir_durable; on Windows, FlushFileBuffers in disk_sync persists both the file and its
		// NTFS directory entry). Otherwise a power cut before the first checkpoint can drop segment 0 while
		// keeping what segment 1 holds, which store_header cannot distinguish from a damaged store whose tree
		// and earliest segment were lost. Segment 1 may be there already, made ahead with nothing in it, which
		// is no part of the log (segment_ahead), as it is not lost with segment 0. Only 0 -> 1 needs this: once
		// segment 0 is durable, every later roll either still has segment 0 on disk or has a checkpoint header
		// past it, so later rolls stay asynchronous.
		size, serr := os.file_size(f)
		if serr != nil {
			segment_let_go(d, number, f)
			return false
		}
		if size == 0 && !segment_zero_kept(d) {
			segment_let_go(d, number, f)
			return false
		}
	}
	d.active, d.number, d.named = f, number, true
	d.next_no = number + 1
	segment_ahead(d)
	return true
}

// The segment the log goes on in, had by the loop as it sees the host's thread has made it (disk_advanced, by
// Disk_Made.disk; see File_Disk.coming): its file the one written to from then on, and the next asked to be made ahead.
// Waited for only with `wait`, as by what needs the file itself: a roll, a cut, a sync made now, the disk's close; and
// then had here, without the next asked to be made, if it is to be let go of (`ahead` false). False only if it could
// not be made, by the thread nor the loop, which has failed all asked of it, and the disk with it (disk_advanced).
@(private)
coming_had :: proc(d: ^File_Disk, wait: bool, ahead := true) -> bool {
	if !d.coming {
		return true
	}
	if d.ahead.state == .Making {
		if !wait {
			return true
		}
		if !ahead {
			d.ahead.disk = nil // had here once made, not as it is seen made, which would ask the next made ahead
		}
		for d.coming && d.ahead.state == .Making {
			disk_wait(d.host, d.ahead.x)
			disk_advance(d.host)
		}
		if !d.coming {
			return d.active != nil // had as it was seen made
		}
	}
	f := d.ahead.file
	d.ahead, d.coming = {}, false
	if f == nil {
		d.number, d.dirty = max(u64), false
		return false
	}
	d.active = f
	if ahead {
		segment_ahead(d)
	}
	return true
}

// Of the segment the log goes on in, while it is still being made: what the host's thread knows it by; else nil.
@(private)
coming_file :: proc(d: ^File_Disk) -> ^Disk_File {
	return d.ahead.x if d.coming else nil
}

// Lets go of the segment made ahead, once it is made, if it was: as of a segment, so that it is closed before it is
// removed. The file is left, with nothing in it.
@(private)
ahead_drop :: proc(d: ^File_Disk) {
	if d.ahead.state == .None {
		return
	}
	ahead_wait(d)
	if d.ahead.file != nil {
		segment_let_go(d, d.ahead.number, d.ahead.file)
	}
	d.ahead = {}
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
	name: [SEGMENT_NAME_MAX]byte
	path, _ := filepath.join({d.dir, segment_named(number, name[:])}, context.temp_allocator)
	return path
}

@(private)
SEGMENT_NAME_MAX :: 16 + len(".log")

// A segment's name, in `buf`: eight hex digits, and more when there are more, in order either way until there are.
@(private)
segment_named :: proc(number: u64, buf: []byte) -> string {
	at := len(buf) - 4
	copy(buf[at:], ".log")
	for n := number; n > 0 || at > len(buf) - 12; n >>= 4 {
		at -= 1
		digit := byte(n & 15)
		buf[at] = digit + ('0' if digit < 10 else 'a' - 10)
	}
	return string(buf[at:])
}

// The number of a segment by its name, which is only ever the name segment_named gives it: of no other name, as of a
// file put there by hand, `5.log` or `+5.log` or `0000000A.log`, which strconv would read as a number, and which a
// store would sync and count to its log's end, but never remove, as it removes a segment by the name it gives it.
@(private)
segment_number :: proc(name: string) -> (number: u64, ok: bool) {
	if !strings.has_suffix(name, ".log") || len(name) > SEGMENT_NAME_MAX {
		return
	}
	number = strconv.parse_u64_of_base(name[:len(name) - 4], 16) or_return
	buf: [SEGMENT_NAME_MAX]byte
	return number, segment_named(number, buf[:]) == name
}

// A segment in the store's directory: its number, and its path, temporary memory.
@(private)
Listed_Segment :: struct {
	number: u64,
	path:   string,
}

// The segments in the store's directory, in the log's order, whatever order the system lists them in: which is another
// on each file system, and on ext4 differs between two of them. What is asked of each, in turn, is then asked in the
// same order everywhere: so a store's course is its own, and a seed of the power sim that failed on one machine fails
// on another (sweep seed 9109717, whose disk failed the fsync of segment 5 in one system's order and of 4 in another's).
@(private)
segments_listed :: proc(d: ^File_Disk) -> (found: []Listed_Segment, err: os.Error) {
	files := os.read_all_directory_by_path(d.dir, context.temp_allocator) or_return
	listed := make([dynamic]Listed_Segment, 0, len(files), context.temp_allocator)
	for f in files {
		if number, ok := segment_number(f.name); ok {
			append(&listed, Listed_Segment{number, f.fullpath})
		}
	}
	slice.sort_by_key(listed[:], proc(l: Listed_Segment) -> u64 {return l.number})
	return listed[:], nil
}

// A segment's file, open to be read: or that there is none, or that it could not be opened, which says nothing of
// whether there is one, as when the process has as many files open as it may, or may not read it.
@(private)
segment_file :: proc(d: ^File_Disk, number: u64) -> (f: ^os.File, read: zsp.Log_Read) {
	if number == d.number && d.host == nil {
		return d.active, .Read
	}
	if number == d.number {
		if d.tail_no != number {
			tail_close(d)
			err: os.Error
			if d.tail, err = os.open(segment_path(d, number), {.Read}); err != nil {
				if d.coming && err == .Not_Exist {
					// Not made yet: all there is of it is yet to be written (disk_overlay). Once there, what it holds is
					// read, as a segment opened ahead, the log going on in it again, holds what was written before.
					return nil, .Absent
				}
				return nil, .Failed // it is there, being written: what could not be opened says nothing of what it holds
			}
			d.tail_no = number
		}
		return d.tail, .Read
	}
	if number == d.read_no {
		return d.reading, .Read
	}
	if d.reading != nil {
		os.close(d.reading)
		d.reading, d.read_no = nil, max(u64)
	}
	err: os.Error
	if f, err = os.open(segment_path(d, number), {.Read}); err != nil {
		return nil, .Absent if err == .Not_Exist else .Failed
	}
	d.reading, d.read_no = f, number
	return f, .Read
}

// Closes the handle the segment being appended to was read with, if it is open.
@(private)
tail_close :: proc(d: ^File_Disk) {
	if d.tail != nil {
		os.close(d.tail)
		d.tail, d.tail_no = nil, max(u64)
	}
}

// All of `into` from a file at an offset: or that the file ends before, or that reading it failed, which says nothing of
// what is there. A read may give back less than was asked, and is asked again for the rest.
@(private)
read_whole :: proc(f: ^os.File, into: []byte, at: i64) -> zsp.Log_Read {
	_, read := read_part(f, into, at)
	return read
}

// The same, and how much of `into`, from its start, was read: all of it, or as much as the file holds.
@(private)
read_part :: proc(f: ^os.File, into: []byte, at: i64) -> (got: int, read: zsp.Log_Read) {
	for got < len(into) {
		n, err := os.read_at(f, into[got:], at + i64(got))
		got += max(n, 0)
		switch {
		case err == .EOF || (err == nil && n <= 0):
			return got, .Absent if got < len(into) else .Read
		case err != nil:
			return got, .Failed
		}
	}
	return got, .Read
}

// Lets go of the files of segments from `first` on, before they go: one still open would be written to nothing, its
// writes lost with a sync to say they were kept, or read from as though it were still there; and Windows removes no file
// that is open. Of one the log went on from, too, not yet asked to be made durable: what it held is not wanted either.
@(private)
segments_close :: proc(d: ^File_Disk, first: u64, last := max(u64)) {
	if d.coming && d.number >= first && d.number <= last {
		coming_had(d, wait = true, ahead = false) // let go of below, once what was asked of it is done
	}
	if d.active != nil && d.number >= first && d.number <= last {
		segment_let_go(d, d.number, d.active)
		d.active, d.number, d.dirty = nil, max(u64), false // what it held is not wanted
	}
	if d.reading != nil && d.read_no >= first && d.read_no <= last {
		os.close(d.reading)
		d.reading, d.read_no = nil, max(u64)
	}
	if d.tail_no >= first && d.tail_no <= last {
		tail_close(d)
	}
	if d.ahead.state != .None && d.ahead.number >= first && d.ahead.number <= last {
		ahead_drop(d)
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
// is counted on, as nothing written since the last sync is. Not before: an fsync of it begun now, as it is let go of,
// would be one more than the next sync of the log makes anyway, which on macOS flushes the drive's cache whatever it
// keeps, and slows the loop's writes of pages at a checkpoint while it is under way (see DISK_UNSYNCED).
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
	tail_close(d)
	return true
}

// Segment 0, and its name, made durable now, as the log goes on from it to segment 1 with nothing yet in that.
@(private)
segment_zero_kept :: proc(d: ^File_Disk) -> bool {
	#reverse for r, i in d.rolled {
		if r.number == 0 {
			if !file_drained(d, r.file) || !disk_sync(d, r.file, .Roll_Sync) {
				return false
			}
			file_let_go(d, r.file)
			ordered_remove(&d.rolled, i)
		}
	}
	#reverse for r, i in d.released {
		if r.number == 0 {
			disk_drain_closing(d.host, r.id)
			unordered_remove(&d.released, i)
		}
	}
	d.named = true
	return disk_names(d)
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
	if os.remove(path) != nil && file_there(path) != .Absent { // gone only if certainly not there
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
		if os.remove(path) == nil || file_there(path) == .Absent {
			unordered_remove(&d.unremoved, i)
			segment_removed(d, path)
		}
	}
}

// An fsync made now, by the loop, as a sync that must be had at once is: as the host's thread makes one, by the same call.
@(private)
disk_sync :: proc(d: ^File_Disk, f: ^os.File, kind: Tick_Disk) -> bool {
	since := ticks_now()
	defer ticks_disk(kind, since)
	ok := file_durable(f)
	if x := disk_find(d.host, f); ok && x != nil {
		x.kept = x.written // all asked of it was done before (file_drained), as before a sync made now it is
	}
	return ok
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
		coming_had(d, wait = true) // its name made, before the directory is synced now to keep it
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
		// After the segment still being made, if one is, whose name it is to keep.
		after: u64
		if x := coming_file(d); x != nil {
			after = x.id
		}
		ask = {dir = d.dir, removed = d.removed, after = after}
		d.named, d.removed = false, false
	case disk_find_dir(d.host, d.dir) != nil:
		ask = {dir = d.dir, wait = true}
	}
	return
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
			files := make([dynamic]^Disk_File, context.temp_allocator)
			for r in d.rolled {
				append(&files, disk_file(d.host, r.file, d.id))
			}
			if d.dirty {
				if x := coming_file(d); x != nil {
					append(&files, x) // made once it is, and what was written to it
				} else if d.active != nil {
					append(&files, disk_file(d.host, d.active, d.id))
				}
				d.dirty = false // what is written from now on is for the next
			}
			disk_sync_ask_of(d.host, token, d.id, disk_dir_ask(d), files[:])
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
			// Read from the mapping from now on, durable or not: so it must reach every page written.
			size, err := os.file_size(d.tree)
			if err != nil || (int(size) != len(d.mapped) && !file_remap(d)) {
				return false
			}
			disk_sync_ask(d.host, token, d.id, disk_dir_ask(d), d.tree)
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
			if disk_owner_failed(d.host, d.id) {
				return false // a write handed to the host's thread before failed: nothing after it is kept either
			}
			if !file_disk_make(d) {
				return false
			}
			number := off / zsp.SEGMENT
			if number != d.number {
				// Gone on from only once it is made, as a roll needs the file: a whole segment written meanwhile.
				if !coming_had(d, wait = true) {
					return false
				}
				if d.active != nil && !segment_roll(d) {
					return false
				}
				// Still being made ahead by the host's thread, which writes what is written to it once it is: not
				// waited for. But for segment 1, which segment 0 is made durable before, and is waited for anyway.
				if d.host != nil && number != 1 && d.ahead.state == .Making && d.ahead.number == number {
					d.coming, d.number, d.named = true, number, true
					d.next_no = number + 1
					d.ahead.disk = d // had as it is seen made
				} else if !segment_take(d, number) {
					return false
				}
			}
			since := ticks_now()
			defer ticks_disk(.Log_Write, since)
			d.dirty = true
			if d.host != nil {
				// Written by the host's thread, in its turn, before any sync of the file asked from now on: never by the
				// loop, which a write would hold for as long as a flush of the file under way takes, on Windows. What
				// fails of it fails the store at its next write or sync. See disk_queue.odin.
				x := coming_file(d)
				if x == nil {
					x = disk_file(d.host, d.active, d.id)
				}
				disk_write_ask_of(d.host, x, d.id, number, i64(off % zsp.SEGMENT), bytes)
				return true
			}
			n, err := os.write_at(d.active, bytes, i64(off % zsp.SEGMENT))
			return err == nil && n == len(bytes)
		},
		log_read = proc(data: rawptr, off: u64, into: []byte) -> zsp.Log_Read {
			d := (^File_Disk)(data)
			number, at := off / zsp.SEGMENT, i64(off % zsp.SEGMENT)
			f, read := segment_file(d, number)
			if d.host == nil || d.host.disk.writes == 0 {
				if read != .Read {
					return read // none there, or one that could not be opened: never taken for the other
				}
				disk_reads(d.host, f)
				return read_whole(f, into, at)
			}
			// What the host's thread is yet to write there is read as though it were written, as it will be.
			got := 0
			switch read {
			case .Failed:
				return .Failed
			case .Absent: // none there yet: all there is may be yet to be written
			case .Read:
				disk_reads(d.host, f)
				if got, read = read_part(f, into, at); read == .Failed {
					return .Failed
				}
			}
			return .Read if disk_overlay(d.host, d.id, number, into, at, got) == len(into) else .Absent
		},
		log_replayed = proc(data: rawptr, from: u64) -> bool {
			d := (^File_Disk)(data)
			// Each segment from there on, made durable by the next sync of the log, as one the log has gone on from is.
			// One that cannot be had to be made durable fails the store: it would be counted on, and might be lost.
			segments, err := segments_listed(d)
			if err != nil {
				return false
			}
			for g in segments {
				if g.number >= from / zsp.SEGMENT {
					f, ferr := os.open(g.path, {.Read, .Write})
					if ferr != nil {
						return false
					}
					disk_named(d.host, f, g.path)
					append(&d.rolled, Rolled{g.number, f})
				}
			}
			return true
		},
		log_end = proc(data: rawptr) -> (end: u64, known: bool) {
			d := (^File_Disk)(data)
			// A directory that could not be listed, as when the process has as many files open as it may, says nothing of
			// where the log ends: never that there is none. One not there yet has no log.
			files, err := os.read_all_directory_by_path(d.dir, context.temp_allocator)
			if err != nil {
				return 0, err == .Not_Exist
			}
			known = true
			for f in files {
				if number, ok := segment_number(f.name); ok && f.size > 0 {
					end = max(end, number * zsp.SEGMENT + u64(f.size))
				}
			}
			return max(end, disk_overlay_end(d.host, d.id)), true // and what the host's thread is yet to write
		},
		log_drop = proc(data: rawptr, segment: u64) {
			d := (^File_Disk)(data)
			segments_close(d, segment, segment)
			segment_remove(d, segment)
		},
		log_truncate = proc(data: rawptr, off: u64) {
			d := (^File_Disk)(data)
			if d.host != nil {
				// Whatever the host's thread is still to write is written first, never after the cut, where it would
				// be read as though it followed what is kept.
				// And with it the making of the segment the log goes on in, if it was still being made: had as it was seen
				// made (disk_advanced), or failed.
				disk_owner_drain(d.host, d.id)
			}
			last := off / zsp.SEGMENT
			segments_close(d, last + 1)
			// What is not done here is not kept, and fails the log's next sync and every one after: so with any segment
			// past the cut found or not, removed or not, or the cut made or not.
			segments, lerr := segments_listed(d)
			if lerr != nil {
				d.failed = true
			}
			for g in segments {
				// Removed now, whatever the host's thread had of it done first, and kept removed by the directory's next
				// sync (disk_names). One that cannot be would be read as though it followed once the log reached it
				// again: so nothing is kept from then on.
				if g.number > last && !segment_remove(d, g.number) {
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
				d.next_no = last + 1 // made again, if it was made ahead and is gone with what was past the cut
				segment_ahead(d)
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
				d.failed ||= file_there(path) != .Absent // one certainly not there has nothing to cut, as at a segment's start
			} else {
				disk_named(d.host, f, path)
				if os.truncate(f, i64(off % zsp.SEGMENT)) != nil {
					d.failed = true
				}
				disk_noted(d.host, f, i64(off % zsp.SEGMENT), nil, truncated = true)
				d.active, d.number, d.dirty = f, last, true
				d.next_no = last + 1
				segment_ahead(d)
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
				coming_had(d, wait = true) // its file, to drain and sync now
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
	if d.host != nil {
		coming_had(d, wait = true, ahead = false) // let go of below, once what was asked of it is done
		ahead_drop(d)
	}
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
	tail_close(d)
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
	file_disk_settle(d)
	delete(d.unremoved)
	if lock, held := d.lock.?; held {
		dir_unlock(lock)
	}
	delete(d.dir)
	d^ = {}
}

// The latest stamp time a store nobody is running has seen, as its pages and log say: only looked at, nothing made.
// Or false, if it could not be told: never 0 for a store there that could not be looked at, behind whose time whatever is
// signed by it would be.
clock_of :: proc(dir: string) -> (clock: u64, ok: bool) {
	d: File_Disk
	d.look = true
	switch file_there(dir) {
	case .Absent:
		return 0, true
	case .Failed:
		return 0, false
	case .Read:
	}
	if !file_disk_open(&d, dir) {
		return 0, false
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
	if serr != nil {
		os.close(p.file)
		p.file = nil
		return false
	}
	p.size = int(size)
	return true
}
