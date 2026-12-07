package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "../zsp"

// The disk's work the loop does not wait for: the writes of the log (zsp.Disk.log_write), and the fsyncs of the log and
// of the page file (zsp.Disk.log_sync_start, page_sync_start), and of the store's directory with them where names were
// made or removed in it since it was last synced (see disk_names). Threads of the host's make each by os.write_at,
// file_durable, dir_durable or dir_removed_durable, the same calls the loop makes of a write or sync it must have at
// once, so each is as strong as there: F_FULLFSYNC on macOS. Here it is only not waited for. One thread makes the
// writes, and another the fsyncs, so that what is written goes on while a file is flushed, as it did from the loop.
//
// A write is the loop's no more than an fsync is: on Windows an append to a file waits for a flush of it under way, which
// may take tens of milliseconds, and the whole loop with it. So the loop hands the writer a copy of what it writes, and
// the writer writes it, in its turn. Nothing written is counted on before an fsync of it is done, and an fsync of a file
// is made only after every write of it asked before it (see below): what an acknowledgement says is as it was. What the
// log is still to have written is read back from what was handed over (disk_overlay), as though it were there. The
// copies handed over and not yet written come to DISK_QUEUED at most: past that, the loop waits for the writer, as it
// would for a disk that cannot keep up. And what is written or handed over and not yet kept by an fsync comes to
// DISK_UNSYNCED at most, where there is such a bound: from half of it the loop asks an fsync, if none that keeps more is
// under way, and past it waits for one, as its own writes were held up by the fsyncs under way. Else the writer, never
// held up, gets far ahead of the fsyncs: on Linux the kernel then holds up whatever next writes to the disk, the loop
// writing pages at a checkpoint among them, for all that is left dirty; and each fsync has that much more to flush, for
// whatever waits for it, a checkpoint landing, or the 0 -> 1 roll.
//
// What each file is asked is done in the order it was asked (Disk_File.queue), one thing at a time but for this: a write
// asked after an fsync is made while the fsync is, which keeps at least all written before it, as when the loop wrote
// the file under an fsync the thread made. An fsync is given once all asked of its file before it is done, and a write
// once every write of it before is; and a write asked while another waits its turn is added to that one. And the
// writes of a disk's log are made in the order asked, whatever segment's file each is of, one at a time, and none after
// one that failed (disk_offer): so that what a process killed leaves of its log is all that was asked to be written up
// to somewhere, as when the loop wrote it, and never a later record after a hole.
//
// An fsync's answer is handed to the store at the next settle, by the token the store gave (disk_collect); one asked of
// several files, as a log's of the segments it went on from and the one it is in, is done once all are, and failed if
// any failed. A write or fsync that failed fails every fsync of its file after it, whoever asked, the store waiting or
// not: on Linux an fsync's failure is told once, to whichever fsync comes first, and a later one would say all is well
// of what was lost (Disk_File.failed); and every write and fsync of its disk's from then on (Disk_Queue.failed). A file
// let go of (disk_release) is closed once nothing asked of it is left to do: its handle could otherwise be another
// file's by then.
//
// A directory's sync, asked with a store's, is of the names as they are when it is made: of every one made or removed
// before it was asked, which the loop made or removed before asking, and perhaps of some after, which the next is
// asked for. A sync asked while one of the directory is still to be done, with no names of its own to keep, waits for
// that one (Disk_Op.wait): else it could be said done before the names made or removed before it were kept. One that
// failed fails its disk for good, as a file's does.
//
// The writer makes the log's files too, each before the log needs it (disk_make_ask, and segment_ahead in disk.odin): the
// loop makes one only where the writer could not, which on Windows, with every core busy, was seen to take up to 690 ms.
// A file made is the loop's once it is handed back (Disk_Made). The log may go on in one still being made, nor does the
// loop wait for that (File_Disk.coming): what is asked of it meanwhile is given the writer once it is made, and its
// name's sync once it is (Disk_Op.after). One the writer could not make is made by the loop: when it is needed, as it was
// before, and fails nothing until then; or, where something was asked of it meanwhile, as soon as the loop sees the
// writer could not (disk_advanced), which failing too fails all asked of it, and its disk. What it holds is written, and
// kept by an fsync, as any file's is, and its name by a sync of the directory given only once it was made.
//
// What waits (disk_drain) is only what must: a sync the store cannot go on without, a cut of the log, the host's end,
// or more handed over than may be held. It waits for the threads, never for the loop, whose callbacks would be the
// store's own work again, under it.

// What the log's writes handed to the writer and not yet written may come to, of all a host's stores: past it, the loop
// waits for the writer to write them. Four times what the writer is given in a second at 200 MB/s, through an fsync of
// 80 ms, and a segment, at the default sizes.
DISK_QUEUED :: #config(ZSP_DISK_QUEUED, 16 << 20)

// What the log's writes made or handed over and not yet kept by an fsync may come to, of all a host's stores, before
// the loop waits for an fsync to keep enough of it (asked at half of it): so what a sync had at once flushes of the log,
// at most. None on macOS (0), where F_FULLFSYNC flushes the drive's cache, which costs much the same whatever it keeps,
// and the loop's writes of pages at a checkpoint are slowed while one is under way: each fsync more costs the loop
// there, and what is left dirty does not, nothing holding a writer up for it.
DISK_UNSYNCED :: #config(ZSP_DISK_UNSYNCED, 0 when ODIN_OS == .Darwin else 8 << 20)

// What one write handed over may come to, of writes added to one waiting its turn: past it, the next is a write of its
// own. So that adding to one never copies more than this, and what is held for one is never twice what may be held.
DISK_WRITE_MOST :: 1 << 20

@(private)
Disk_Op :: struct {
	file:    ^Disk_File,
	sync:    bool, // an fsync, of the file or the directory; else a write of the file, or its making
	make:    bool, // the file made, or opened if it is there, at `path`, and handed back by `into`
	path:    string, // owned: of a file to make
	made:    ^os.File, // the file made, by the thread, once it is
	into:    ^Disk_Made, // where the loop is handed it, as it sees the making done
	removed: bool, // of a directory, names removed from it: as dir_removed_durable keeps them
	wait:    bool, // of a directory, nothing made: done once what was asked of it before is
	// Of a directory's sync, a file of its being made (Disk_File.id), as the segment the log goes on in may still be:
	// given once that file is made, so that its name is among those the sync keeps.
	after:   u64,
	// A write's, its own copy: read by the thread as it writes it, and by the loop as what it holds is read back
	// (disk_overlay). Added to by the loop, as more is written after it, only while it is not yet given.
	bytes:   [dynamic]byte,
	at:      i64, // where in the file a write is
	segment: u64, // of the log, the one the file is: as what is yet to be written of it is read back (disk_overlay)
	owner:   u64, // of a write, the disk whose log it is of (File_Disk.id)
	seq:     u64, // in the order asked, of all a host's
	token:   u64, // from the store
	covers:  u64, // of an fsync of a file, what of Disk_File.written it keeps, once done
	given:   bool, // to the thread, or to a test's hook; or seen to as a write after one that failed, which is not made
	ok:      bool,
	next:    ^Disk_Op, // of those done, not yet seen to
}

// A file the writer is to make, then made, and handed back to the loop: or that it could not be, which the loop then
// makes itself, if it still wants it. Its `x` is what the making is asked of, while it is under way.
@(private)
Disk_Made :: struct {
	number: u64, // of the segment
	file:   ^os.File,
	x:      ^Disk_File,
	disk:   ^File_Disk, // whose log goes on in it already, which has it as soon as it is seen made (coming_had)
	state:  enum u8 {
		None,
		Making,
		Made,
		Failed,
	},
}

@(private)
Disk_File :: struct {
	file:    ^os.File, // or nil, of a directory
	dir:     string, // owned: the directory's, if it is one; let go of once nothing is asked of it
	queue:   [dynamic]^Disk_Op, // in order; those given are its first, or fsyncs first and then a write (disk_offer)
	failed:  bool, // a write or fsync of it failed: no fsync after is said to have succeeded
	closing: bool, // let go of: closed once its queue is empty
	id:      u64, // never another's, as a handle's address may be once the handle is closed
	owner:   u64, // the disk whose file it is (File_Disk.id), which a failure of it fails for good: see disk_owner_failed
	written: u64, // bytes of writes of it handed over, ever
	kept:    u64, // of them, those an fsync done kept: all asked before it (Disk_Op.covers)
}

// What the threads are given, and give back. Guarded by `lock`, but for `files` and `answers`, the loop's alone.
@(private)
Disk_Queue :: struct {
	syncer:   ^thread.Thread, // which makes the fsyncs
	writer:   ^thread.Thread, // and the writes
	lock:     sync.Mutex,
	cond:     sync.Cond,
	todo:     [dynamic]^Disk_Op, // given the threads, each taking its own in turn
	done:     ^Disk_Op,
	stopping: bool,
	files:    [dynamic]^Disk_File,
	ids:      u64, // the last given a file
	failed:   map[u64]bool, // disks a write or fsync of a file of failed, whatever has become of the file since
	groups:   map[u64]Disk_Group, // syncs asked of several files at once, by token
	answers:  [dynamic]Disk_Answer, // what is to be handed to the stores
	queued:   int, // bytes of writes handed over and not yet seen done: DISK_QUEUED at most, but for the last handed over
	writes:   int, // writes handed over and not yet seen done
	asked:    u64, // the last Disk_Op.seq
	// Where set, what would be given the thread is given this instead, which does it whenever, and says so by
	// disk_done: so that a test decides what is done when, and what power lost leaves (see disk_power_test.odin).
	hook:     proc(h: ^Host, op: ^Disk_Op),
	waiting:  proc(h: ^Host, for_: ^Disk_File), // and this does something, when the loop must wait: for that file, if one
	// Told of each write made, by the thread (or the hook's) as it makes it, or by the loop where it makes it at once; and
	// of each cut short of a file, by the loop.
	noted:    proc(h: ^Host, f: ^os.File, at: i64, bytes: []byte, truncated: bool),
	named:    proc(h: ^Host, f: ^os.File, path: string, made: bool), // and of each file it opens to write, or removes (f nil)
	// And of each read the loop makes of a disk's log, with the handle it reads with: so that a test may hold one, as
	// Windows holds a read through a handle a write through it is under way of.
	reads:    proc(h: ^Host, f: ^os.File),
}

// Tells a test what was written, or cut short, of a file, where one asks.
@(private)
disk_noted :: #force_inline proc(h: ^Host, f: ^os.File, at: i64, bytes: []byte, truncated := false) {
	if h != nil && h.disk.noted != nil {
		h.disk.noted(h, f, at, bytes, truncated)
	}
}

// Tells a test what the loop reads the log with, where one asks.
@(private)
disk_reads :: #force_inline proc(h: ^Host, f: ^os.File) {
	if h != nil && h.disk.reads != nil {
		h.disk.reads(h, f)
	}
}

// Tells a test what the loop opened to write, made there or not, or removed, where one asks.
@(private)
disk_named :: #force_inline proc(h: ^Host, f: ^os.File, path: string, made := false) {
	if h != nil && h.disk.named != nil {
		h.disk.named(h, f, path, made)
	}
}

// Whether a file is there, where a test is told what is made: else nobody asks.
@(private)
disk_named_there :: #force_inline proc(h: ^Host, path: string) -> bool {
	return h != nil && h.disk.named != nil && os.exists(path)
}

@(private)
Disk_Group :: struct {
	left: int,
	ok:   bool,
}

@(private)
Disk_Answer :: struct {
	token: u64,
	ok:    bool,
}

@(private)
disk_file :: proc(h: ^Host, f: ^os.File, owner: u64 = 0) -> ^Disk_File {
	for x in h.disk.files {
		if x.file == f && !x.closing {
			x.owner = max(x.owner, owner)
			return x
		}
	}
	x := new(Disk_File)
	h.disk.ids += 1
	x.file, x.id, x.owner = f, h.disk.ids, owner
	append(&h.disk.files, x)
	return x
}

@(private)
disk_find :: proc(h: ^Host, f: ^os.File) -> ^Disk_File {
	if h != nil {
		for x in h.disk.files {
			if x.file == f && !x.closing {
				return x
			}
		}
	}
	return nil
}

// A directory's, as the files asked of are: one that something is asked of, else a new one.
@(private)
disk_dir :: proc(h: ^Host, dir: string, owner: u64) -> ^Disk_File {
	if x := disk_find_dir(h, dir); x != nil {
		x.owner = max(x.owner, owner)
		return x
	}
	x := new(Disk_File)
	h.disk.ids += 1
	x.dir, x.id, x.owner = strings.clone(dir), h.disk.ids, owner
	append(&h.disk.files, x)
	return x
}

@(private)
disk_find_dir :: proc(h: ^Host, dir: string) -> ^Disk_File {
	if h != nil {
		for x in h.disk.files {
			if x.file == nil && x.dir == dir {
				return x
			}
		}
	}
	return nil
}

// What a sync asks of a store's directory: a sync of it, of names removed from it too, or only to wait for one asked
// before; or nothing, with no directory.
@(private)
Disk_Dir_Ask :: struct {
	dir:     string,
	removed: bool,
	wait:    bool,
	after:   u64, // a file being made there whose name it is to keep: see Disk_Op.after
}

// Asks an fsync of each of these files, after all asked of it before, and what it asks of the directory, if it names
// one, as one sync for the store whose token this is. With none, the sync is done at once, said so at the next settle
// (host_deadline comes at once).
@(private)
disk_sync_ask :: proc(h: ^Host, token: u64, owner: u64, dir: Disk_Dir_Ask, files: ..^os.File) {
	xs := make([]^Disk_File, len(files), context.temp_allocator)
	for f, i in files {
		xs[i] = disk_file(h, f, owner)
	}
	disk_sync_ask_of(h, token, owner, dir, xs)
}

// The same, of files as the queue knows them: one still being made among them, whose fsync is made once it is, and
// what was asked of it before (see disk_make_ask).
@(private)
disk_sync_ask_of :: proc(h: ^Host, token: u64, owner: u64, dir: Disk_Dir_Ask, xs: []^Disk_File) {
	n := len(xs) + int(dir.dir != "")
	if n == 0 {
		append(&h.disk.answers, Disk_Answer{token, !h.disk.failed[owner]})
		return
	}
	if n > 1 {
		h.disk.groups[token] = {left = n, ok = true}
	}
	for x in xs {
		x.owner = max(x.owner, owner)
		op := new(Disk_Op)
		op.file, op.sync, op.token, op.covers = x, true, token, x.written
		disk_ask(h, x, op)
	}
	if dir.dir != "" {
		x := disk_dir(h, dir.dir, owner)
		op := new(Disk_Op)
		op.file, op.sync, op.token, op.removed, op.wait, op.after = x, true, token, dir.removed, dir.wait, dir.after
		disk_ask(h, x, op)
	}
}

// Asks a write of a segment of a disk's log, of a copy of these bytes, after all asked of its file before; then, should
// what is handed over come to more than DISK_QUEUED, waits for the writer to write enough of it. What failed of it is
// told by every fsync of the disk's after it, and by disk_owner_failed.
@(private)
disk_write_ask :: proc(h: ^Host, f: ^os.File, owner: u64, segment: u64, at: i64, bytes: []byte) {
	disk_write_ask_of(h, disk_file(h, f, owner), owner, segment, at, bytes)
}

// The same, of a file as the queue knows it: one still being made, written once it is, by the same thread, after it
// (see disk_make_ask). So the loop never waits for a segment's making to write the log, as the writer makes it.
@(private)
disk_write_ask_of :: proc(h: ^Host, x: ^Disk_File, owner: u64, segment: u64, at: i64, bytes: []byte) {
	q := &h.disk
	x.owner = max(x.owner, owner)
	q.queued += len(bytes)
	x.written += u64(len(bytes))
	// Behind one that waits its turn, and goes on from it: as one write, up to DISK_WRITE_MOST. Never one given, which the
	// writer may be making.
	if n := len(x.queue); n > 0 {
		if last := x.queue[n - 1]; !last.given && !last.sync && last.at + i64(len(last.bytes)) == at && len(last.bytes) + len(bytes) <= DISK_WRITE_MOST {
			append(&last.bytes, ..bytes)
			disk_held_back(h)
			return
		}
	}
	op := new(Disk_Op)
	op.file, op.at, op.segment, op.owner = x, at, segment, owner
	op.bytes = make([dynamic]byte, len(bytes))
	copy(op.bytes[:], bytes)
	q.writes += 1
	disk_ask(h, x, op)
	disk_held_back(h)
}

// Asks the writer to make the file at `path` of a disk's, and hand it back by `into`: after all asked of it before, but
// not waiting for any write. Nothing fails if it cannot be: `into` says so, and the loop makes it, if it still wants it.
// What is asked of the file meanwhile (disk_write_ask_of, disk_sync_ask_of), as of the segment the log goes on in before
// it is made, is given once it is, in the order asked: nothing of it is given before (disk_offer, the making being its
// first, and given). Should it not be made, the loop makes it then, as it would have when it was needed; and should
// that fail too, all asked of it fails, and its disk with it.
@(private)
disk_make_ask :: proc(h: ^Host, owner: u64, path: string, into: ^Disk_Made) {
	x := new(Disk_File)
	h.disk.ids += 1
	x.id, x.owner = h.disk.ids, owner
	append(&h.disk.files, x)
	op := new(Disk_Op)
	op.file, op.make, op.path, op.into = x, true, strings.clone(path), into
	into.x, into.state = x, .Making
	disk_ask(h, x, op)
}

// Waits while more is handed over to be written than may be held, for the writer to write it; and while more is
// written or handed over and not yet kept by an fsync than may be, for an fsync to keep it; having asked one, of each
// file with nothing kept by one under way, at half that. Only of disks that have not failed, whose fsyncs keep nothing.
//
// Written to a segment still being made (File_Disk.coming), what is handed over counts as any write does, and past
// either bound the loop waits for its making too, which comes first. That is the bound doing what it is for, and the
// only way it can: log_write says at once what became of a write, so the loop is what a store writing faster than the
// disk takes is held to. Not counting such writes would only put it off to DISK_QUEUED, which they count towards as they
// must, and let what one fsync flushes past DISK_UNSYNCED by that much. It is reached only where more than DISK_UNSYNCED
// (8 MB) of log, of all a host's stores, is handed over before the segment is made: below that, nothing written to a
// segment still being made waits for its making, however long that takes.
@(private = "file")
disk_held_back :: proc(h: ^Host) {
	q := &h.disk
	for {
		if q.queued > DISK_QUEUED && q.writes > 0 {
			disk_wait(h)
			disk_advance(h)
			continue
		}
		if DISK_UNSYNCED == 0 {
			return
		}
		unsynced: u64
		for x in q.files {
			if x.dir == "" && !x.failed && !q.failed[x.owner] { // a file's, made or being made
				unsynced += x.written - x.kept
			}
		}
		if unsynced <= DISK_UNSYNCED / 2 {
			return
		}
		for x in q.files {
			if x.dir != "" || x.failed || q.failed[x.owner] || x.written == x.kept {
				continue
			}
			under_way := false
			for o in x.queue {
				under_way ||= o.sync && o.covers > x.kept
			}
			if !under_way {
				disk_sync_ask_of(h, 0, x.owner, {}, {x}) // said to none: what fails of it fails every sync of the disk's after
			}
		}
		if unsynced <= DISK_UNSYNCED {
			return // begun at half, so that it is done, or nearly, by the time the loop would wait for it
		}
		disk_wait(h)
		disk_advance(h)
	}
}

// Lays over `into`, read of a segment of a disk's log from `at`, what is yet to be written there, as it will be: and says
// how much of it, from its start, is then had, `got` of it having been read. In the order asked, the latest last.
@(private)
disk_overlay :: proc(h: ^Host, owner: u64, segment: u64, into: []byte, at: i64, got: int) -> int {
	got := got
	if h == nil || h.disk.writes == 0 {
		return got
	}
	end := at + i64(len(into))
	for x in h.disk.files {
		if x.owner != owner || x.dir != "" { // and of a segment still being made: what is to be written there once it is
			continue
		}
		for op in x.queue {
			if op.sync || op.make || op.segment != segment {
				continue
			}
			from, to := max(op.at, at), min(op.at + i64(len(op.bytes)), end)
			if from < to {
				copy(into[from - at:to - at], op.bytes[from - op.at:to - op.at])
			}
		}
	}
	// What is had from the start: what was read, and on from it what is to be written, which goes on from what was
	// written, write after write, as a log does.
	for was := -1; got != was && got < len(into); {
		was = got
		for x in h.disk.files {
			if x.owner != owner || x.dir != "" {
				continue
			}
			for op in x.queue {
				if !op.sync && !op.make && op.segment == segment && op.at <= at + i64(got) && op.at + i64(len(op.bytes)) > at + i64(got) {
					got = int(min(op.at + i64(len(op.bytes)), end) - at)
				}
			}
		}
	}
	return got
}

// Where a disk's log will end once what is yet to be written of it is: of all handed over, the furthest; 0 if none.
@(private)
disk_overlay_end :: proc(h: ^Host, owner: u64) -> (end: u64) {
	if h == nil || h.disk.writes == 0 {
		return
	}
	for x in h.disk.files {
		if x.owner == owner && x.dir == "" {
			for op in x.queue {
				if !op.sync && !op.make {
					end = max(end, op.segment * zsp.SEGMENT + u64(op.at) + u64(len(op.bytes)))
				}
			}
		}
	}
	return
}

@(private)
disk_ask :: proc(h: ^Host, x: ^Disk_File, op: ^Disk_Op) {
	h.disk.asked += 1
	op.seq = h.disk.asked
	append(&x.queue, op)
	disk_offer(h, x)
}

// Gives the threads what a file is to do next, if it may be done now: an fsync once all asked of the file before it is
// done; a write once only fsyncs asked of the file before it are left, being made, and every write of its disk's log
// asked before it is done; and one after a write or fsync of the disk failed, never, but seen to as failed.
@(private)
disk_offer :: proc(h: ^Host, x: ^Disk_File) {
	q := &h.disk
	op: ^Disk_Op
	for o, i in x.queue {
		if o.given && o.sync {
			continue
		}
		if !o.given && (!o.sync || i == 0) {
			op = o
		}
		break
	}
	if op == nil {
		return
	}
	if op.after != 0 {
		for y in q.files {
			if y.id == op.after && len(y.queue) > 0 && y.queue[0].make {
				return // given once that file is made (disk_advance)
			}
		}
	}
	if !op.sync && !op.make {
		for y in q.files {
			for o in y.queue {
				if !o.sync && !o.make && o.owner == op.owner && o.seq < op.seq {
					return // given once that one is done (disk_advance)
				}
			}
		}
		if q.failed[op.owner] {
			op.given = true
			disk_done(h, op) // not ok: nothing is written after what failed, so that no hole is left behind
			if q.hook == nil {
				waker_wake(h)
			}
			return
		}
	}
	op.given = true
	disk_give(h, op)
}

// Gives a thread what a file is to do next: the writer a write, the other an fsync.
@(private)
disk_give :: proc(h: ^Host, op: ^Disk_Op) {
	q := &h.disk
	if q.hook != nil {
		q.hook(h, op)
		return
	}
	if op.sync && q.syncer == nil {
		q.syncer = thread.create_and_start_with_poly_data2(h, false, disk_work)
	}
	if !op.sync && q.writer == nil {
		q.writer = thread.create_and_start_with_poly_data2(h, true, disk_work)
	}
	sync.guard(&q.lock)
	append(&q.todo, op)
	sync.cond_broadcast(&q.cond)
}

// A thread's: the writes, or the fsyncs, given it, in the order given.
@(private = "file")
disk_work :: proc(h: ^Host, writes: bool) {
	q := &h.disk
	sync.lock(&q.lock)
	for {
		at := -1
		for {
			for o, i in q.todo {
				if o.sync != writes {
					at = i
					break
				}
			}
			if at >= 0 || q.stopping {
				break
			}
			sync.cond_wait(&q.cond, &q.lock)
		}
		if at < 0 {
			break
		}
		op := q.todo[at]
		ordered_remove(&q.todo, at)
		sync.unlock(&q.lock)
		disk_do(h, op)
		sync.lock(&q.lock)
		op.next, q.done = q.done, op
		sync.cond_broadcast(&q.cond)
		waker_wake(h)
	}
	sync.unlock(&q.lock)
}

// What a thread does: what the loop does of a write or sync it must have at once, the same calls.
@(private)
disk_do :: proc(h: ^Host, op: ^Disk_Op) {
	switch {
	case op.make:
		there := disk_named_there(h, op.path)
		f, err := os.open(op.path, {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
		op.ok = err == nil
		if op.ok {
			op.made = f
			disk_named(h, f, op.path, made = !there)
		}
	case !op.sync:
		n, err := os.write_at(op.file.file, op.bytes[:], op.at)
		disk_noted(h, op.file.file, op.at, op.bytes[:max(n, 0)])
		op.ok = err == nil && n == len(op.bytes)
	case op.wait:
		op.ok = true // what came before it says, as it was done
	case op.file.file != nil:
		op.ok = file_durable(op.file.file)
	case op.removed:
		op.ok = dir_removed_durable(op.file.dir)
	case:
		op.ok = dir_durable(op.file.dir)
	}
}

// Where a hook does the work: says it is done.
@(private)
disk_done :: proc(h: ^Host, op: ^Disk_Op) {
	q := &h.disk
	sync.guard(&q.lock)
	op.next, q.done = q.done, op
	sync.cond_broadcast(&q.cond)
}

// Sees to what the threads have done: each file's next given it, files let go of closed, and what each sync said put
// by to be handed to the stores. On the loop's thread; nothing here is the store's.
@(private)
disk_advance :: proc(h: ^Host) {
	q := &h.disk
	ordered: [dynamic]^Disk_Op
	defer delete(ordered)
	for {
		done: ^Disk_Op
		{
			sync.guard(&q.lock)
			done, q.done = q.done, nil
		}
		if done == nil {
			return
		}
		// In the order done, which is each file's own order.
		clear(&ordered)
		for op := done; op != nil; op = op.next {
			append(&ordered, op)
		}
		disk_advanced(h, ordered[:])
		// And a write held back for one of another file's, now done (disk_offer); or one now not to be made, which is
		// seen to as done, and so the loop goes round.
		for x in q.files {
			disk_offer(h, x)
		}
	}
}

@(private = "file")
disk_advanced :: proc(h: ^Host, ordered: []^Disk_Op) {
	q := &h.disk
	#reverse for op in ordered {
		x := op.file
		// Its file's first; or a write made under fsyncs of the file before it, still being made, which go on as they were.
		at := -1
		for o, i in x.queue {
			if o == op {
				at = i
				break
			}
			assert(o.given && o.sync && !op.sync)
		}
		assert(at >= 0)
		ordered_remove(&x.queue, at)
		if op.make {
			// Handed back, the file the disk's from now on, as one it opened itself would be; or not made, which fails
			// nothing: the loop makes it, if it wants it still. One something was asked of meanwhile is wanted now: made
			// by the loop, as it would have been when the log went on in it, had nothing been handed over; and should
			// that fail too, all asked of it fails, and its disk with it, as a write that failed fails it.
			made := op.made if op.ok else nil
			if made == nil && len(x.queue) > 0 {
				there := disk_named_there(h, op.path)
				if f, err := os.open(op.path, {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User}); err == nil {
					made = f
					disk_named(h, f, op.path, made = !there)
				}
			}
			if made != nil {
				x.file = made
				op.into.file, op.into.state = made, .Made
			} else {
				op.into.state = .Failed
				for o in x.queue {
					// Seen to as done, failed, in the order asked, as the loop goes round: which fails the file, and its disk.
					o.given, o.ok = true, false
					disk_done(h, o)
				}
			}
			op.into.x = nil
			if d := op.into.disk; d != nil {
				coming_had(d, wait = false)
			}
		} else {
			x.failed ||= !op.ok
			if op.sync && op.ok && x.file != nil {
				x.kept = max(x.kept, op.covers)
			}
			if !op.ok && x.owner != 0 {
				q.failed[x.owner] = true // and so is every sync of that disk's from now on, of whatever file
			}
			if !op.sync {
				q.queued -= len(op.bytes)
				q.writes -= 1
			}
		}
		if op.sync && op.token != 0 {
			ok := op.ok && !x.failed && !q.failed[x.owner]
			if g, grouped := &q.groups[op.token]; grouped {
				g.left -= 1
				g.ok &&= ok
				if g.left == 0 {
					append(&q.answers, Disk_Answer{op.token, g.ok})
					delete_key(&q.groups, op.token)
				}
			} else {
				append(&q.answers, Disk_Answer{op.token, ok})
			}
		}
		delete(op.bytes)
		delete(op.path)
		free(op)
		if len(x.queue) > 0 {
			disk_offer(h, x)
		} else if x.closing || x.file == nil {
			if x.file != nil {
				os.close(x.file)
			}
			for y, i in q.files {
				if y == x {
					ordered_remove(&q.files, i)
					break
				}
			}
			disk_file_free(x)
		}
	}
}

// Hands each store what the disk said of what it was making durable. At the start of a settle.
@(private)
disk_collect :: proc(h: ^Host) {
	disk_advance(h)
	q := &h.disk
	for len(q.answers) > 0 {
		a := q.answers[0]
		ordered_remove(&q.answers, 0)
		for s in stores(h) {
			if zsp.store_awaits(&s.node.store, a.token) {
				zsp.store_disk_synced(&s.node.store, a.token, a.ok) // which may ask more, answered later
			}
		}
	}
}

@(private)
disk_file_free :: proc(x: ^Disk_File) {
	delete(x.queue)
	delete(x.dir)
	free(x)
}

// Closes a file once all asked of it is done; at once if nothing is. What it is known by until then, or 0 if closed.
@(private)
disk_release :: proc(h: ^Host, f: ^os.File) -> (pending: u64) {
	if x := disk_find(h, f); x != nil {
		if len(x.queue) > 0 {
			x.closing = true
			return x.id
		}
		for y, i in h.disk.files {
			if y == x {
				ordered_remove(&h.disk.files, i)
				break
			}
		}
		disk_file_free(x)
	}
	os.close(f)
	return 0
}

// Waits until all asked of a file is done: for a sync that must be had now, which is made after it. False if any of it
// failed, or ever did. What the syncs said is handed over at the next settle, not now, under whatever the store does.
@(private)
disk_drain :: proc(h: ^Host, f: ^os.File) -> bool {
	x := disk_find(h, f)
	if x == nil {
		return true
	}
	for len(x.queue) > 0 {
		disk_wait(h, x)
		disk_advance(h)
	}
	return !x.failed
}

// Until a thread has done something more: for this file, if one is waited for, whatever it does in fact.
@(private)
disk_wait :: proc(h: ^Host, for_: ^Disk_File = nil) {
	q := &h.disk
	if q.waiting != nil {
		q.waiting(h, for_)
		return
	}
	sync.guard(&q.lock)
	for q.done == nil {
		sync.cond_wait(&q.cond, &q.lock)
	}
}

// Waits until nothing asked of a directory is left to do: before a sync of it made now, which a failure of one asked
// before might otherwise not be told to (see disk_drain). What failed of it fails its disk.
@(private)
disk_drain_dir :: proc(h: ^Host, dir: string) {
	for x := disk_find_dir(h, dir); x != nil; x = disk_find_dir(h, dir) {
		disk_wait(h, x)
		disk_advance(h)
	}
}

// Waits until nothing asked is left to do of a file let go of, and so it is closed: before the file is removed, which on
// Windows fails while a handle of it is open, and elsewhere would leave a sync of it to make of nothing.
@(private)
disk_drain_closing :: proc(h: ^Host, id: u64) {
	for disk_known(h, id) {
		x: ^Disk_File
		for y in h.disk.files {
			if y.id == id {
				x = y
			}
		}
		disk_wait(h, x)
		disk_advance(h)
	}
}

// Whether a file let go of, by what disk_release said it is known by, is still to be closed.
@(private)
disk_known :: proc(h: ^Host, id: u64) -> bool {
	if h != nil && id != 0 {
		for x in h.disk.files {
			if x.id == id {
				return true
			}
		}
	}
	return false
}

// Whether a write or fsync of any file of a disk has failed, however long ago, and whatever has become of the file.
@(private)
disk_owner_failed :: proc(h: ^Host, owner: u64) -> bool {
	return h != nil && owner != 0 && h.disk.failed[owner]
}

// Waits until nothing asked of any file of a disk is left to do, and each it let go of is closed.
@(private)
disk_owner_drain :: proc(h: ^Host, owner: u64) {
	for {
		busy := false
		for x in h.disk.files {
			busy ||= x.owner == owner && (len(x.queue) > 0 || x.closing)
		}
		if !busy {
			return
		}
		disk_wait(h)
		disk_advance(h)
	}
}

// Whether anything is still to be done of a file.
@(private)
disk_busy :: proc(h: ^Host, f: ^os.File) -> bool {
	x := disk_find(h, f)
	return x != nil && len(x.queue) > 0
}

// Waits for everything asked, as the host is let go of: none may outlive what it would hand its answer to.
@(private)
disk_end :: proc(h: ^Host) {
	q := &h.disk
	for len(q.files) > 0 {
		busy := false
		for x in q.files {
			busy ||= len(x.queue) > 0
		}
		if !busy {
			break
		}
		disk_wait(h)
		disk_advance(h)
	}
	for x in q.files {
		if x.closing && x.file != nil {
			os.close(x.file)
		}
		disk_file_free(x)
	}
	delete(q.files)
	delete(q.failed)
	delete(q.groups)
	delete(q.answers)
	sync.lock(&q.lock)
	q.stopping = true
	sync.cond_broadcast(&q.cond)
	sync.unlock(&q.lock)
	for t in ([]^thread.Thread{q.syncer, q.writer}) {
		if t != nil {
			thread.join(t)
			thread.destroy(t)
		}
	}
	delete(q.todo)
	q^ = {}
}
