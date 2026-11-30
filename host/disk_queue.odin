package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "../zsp"

// The disk's work the loop does not wait for: the writes of the log and of the page file (zsp.Disk.log_write,
// page_write, page_take), the fsyncs of them (log_sync_start, page_sync_start), and of the store's directory with them
// where names were made or removed in it since it was last synced (see disk_names). A thread of the host's makes each by file_durable, dir_durable or dir_removed_durable, the
// same calls the loop makes of a sync it must have at once, so each is as strong as there: F_FULLFSYNC on macOS. Here
// it is only not waited for.
//
// What each file is asked is done in the order it was asked, one thing at a time (Disk_File.queue). An fsync's answer
// is handed to the store at the next settle, by the token the store gave (disk_collect); one asked of several files, as
// a log's of the segments it went on from and the one it is in, is done once all are, and failed if any failed. One
// that failed fails every fsync of its file after it, whoever asked, the store waiting or not: on Linux an fsync's
// failure is told once, to whichever fsync comes first, and a later one would say all is well of what was lost
// (Disk_File.failed). A file let go of (disk_release) is closed once nothing asked of it is left to do: its handle
// could otherwise be another file's by then.
//
// A directory's sync, asked with a store's, is of the names as they are when it is made: of every one made or removed
// before it was asked, which the loop made or removed before asking, and perhaps of some after, which the next is
// asked for. A sync asked while one of the directory is still to be done, with no names of its own to keep, waits for
// that one (Disk_Op.wait): else it could be said done before the names made or removed before it were kept. One that
// failed fails its disk for good, as a file's does.
//
// A write of the log is made by the loop itself, as before, while nothing of its file is under way; else, as one of
// the pages always is, by the writer, a thread of its own, by os.write_at, the same call, of its own copy of what it
// writes or of a page the store has let go of to it (page_take). The writer makes writes one at a time in the order
// given, each given once every write asked of its file before it is (disk_next), not waiting for an fsync under way;
// the fsyncs are another thread's. What fails of a write fails its file and its disk for good, as an fsync's failure
// does, so that no sync after it is said to be done. An fsync is given only once all asked of its file before it is
// done: so it keeps every write asked before it. Until a write is done, what reads the file on the loop's thread reads
// what it writes as though it were (see File_Disk.pages, log_read): none is waited for to be read. What is asked to be
// written and not yet is held in memory, WRITES_HELD of it at most: past that, the loop waits, as when it wrote.
//
// The log is written in the order asked, whatever the files: a write of a segment the log went on in is made only once
// every write of the one before is (Disk_File.after), and nothing of a disk is made once anything of it failed
// (Disk_Op.doomed). So what any process, killed at any point, leaves of the log is all it asked to be written up to some
// point, perhaps torn there, and nothing after: replay, which steps over what is damaged within, never finds a later
// commit without every one before it.
//
// What is durable as each acknowledgement goes out, and what a crash leaves (see zsp.Flight): a commit is acknowledged
// only once `synced` reaches it, which it does only when an fsync of the log asked after its write is done and said so,
// of every segment the log was in since the last; that fsync was made after the write (same file, in order), and said
// done only if no write or fsync of that disk had failed (failed, doomed). Power lost before that leaves the write
// perhaps torn or not made, and nothing counted on it. A checkpoint's pages are written to numbers the durable one does
// not use, and their fsync made after them; its header is asked only once that fsync and the log's as far as it names
// are done, and its fsync after it; pages it no longer uses are reused, and segments dropped, only once that is done:
// their writes are asked after it, so made after it. Power lost at any point of that leaves the header before standing,
// with all it names, or the new one with all it names; a torn header does not sum. A process killed outright leaves
// whatever was written, of each file a beginning of what was asked of it, and of the log, as above, a beginning of it.
//
// What waits (disk_drain) is only what must: a sync the store cannot go on without, or the host's end. It waits for
// the thread, never for the loop, whose callbacks would be the store's own work again, under it.

@(private)
Disk_Op :: struct {
	file:  ^Disk_File,
	sync:  bool, // an fsync, of a file or a directory; else a write
	removed: bool, // of a directory, names removed from it: as dir_removed_durable keeps them
	wait:  bool, // of a directory, nothing made: done once what was asked of it before is
	bytes: [dynamic]byte, // a write's own copy of what it writes
	page:  ^zsp.Page, // or a page taken, which it writes in a block of zsp.PAGE_SIZE
	at:    i64, // where the write goes
	doomed: bool, // given once its file or disk had failed: not made, and failed (see disk_give)
	given:  bool, // to a thread: see disk_next
	seq:    u64, // the order given in: writes are made in it
	wake:   bool, // the loop, once done, as something waits for it: see disk_next (guarded by Disk_Queue.lock)
	finished: bool, // by the thread, not yet seen to (guarded by Disk_Queue.lock)
	kept:  bool, // the disk's still once done, which reads from it until it lets go of it (see File_Disk.pages)
	done:  bool, // of one kept, done, and seen to
	token: u64, // from the store
	ok:    bool,
	next:  ^Disk_Op, // of those done, not yet seen to
}

// What may be asked to be written and not yet be, at most: past it, a write waits for those before it (disk_hold). On a
// disk others keep busy, a write itself may take tens of milliseconds: what is written meanwhile either waits in the
// loop, as it did when the loop wrote, or in memory. So much in memory, at most, and then the loop waits, as before:
// it holds no more than this beyond what it did, and waits only once the disk has fallen this far behind.
WRITES_HELD :: 1 << 20

// What a write writes.
@(private)
disk_op_bytes :: proc(op: ^Disk_Op, block: ^[zsp.PAGE_SIZE]byte) -> []byte {
	if op.page != nil {
		copy(block[:], ([^]byte)(op.page)[:size_of(zsp.Page)])
		return block[:]
	}
	return op.bytes[:]
}

// What a write holds of memory.
@(private)
disk_op_size :: proc(op: ^Disk_Op) -> int {
	return size_of(zsp.Page) if op.page != nil else len(op.bytes)
}

// Lets go of a write the disk kept, once it is done.
@(private)
disk_op_free :: proc(op: ^Disk_Op) {
	free(op.page)
	delete(op.bytes)
	free(op)
}

@(private)
Disk_File :: struct {
	file:    ^os.File, // or nil, of a directory
	dir:     string, // owned: the directory's, if it is one; let go of once nothing is asked of it
	queue:   [dynamic]^Disk_Op, // in order; the first is the thread's
	failed:  bool, // an fsync of it failed: none after is said to have succeeded
	closing: bool, // let go of: closed once its queue is empty
	segment: u64, // the log's segment it is the file of, plus one; or 0
	after:   u64, // the file whose writes are all to be made before any write asked of this is: see disk_may
	id:      u64, // never another's, as a handle's address may be once the handle is closed
	owner:   u64, // the disk whose file it is (File_Disk.id), which a failure of it fails for good: see disk_owner_failed
}

// What the thread is given, and gives back. Guarded by `lock`, but for `files` and `answers`, the loop's alone.
@(private)
Disk_Queue :: struct {
	syncer:   ^thread.Thread, // of the fsyncs
	writer:   ^thread.Thread, // and of the writes, which wait for no fsync before them
	lock:     sync.Mutex,
	cond:     sync.Cond,
	todo:     [dynamic]^Disk_Op, // fsyncs given the thread, in turn
	writes:   [dynamic]^Disk_Op, // writes given the writer, in turn
	due:      bool, // what was done waits to be seen to now, though the thread did not wake the loop for it
	gives:    u64, // ops given, ever: each's Disk_Op.seq
	// Of whoever makes the writes, one at a time in the order given (the writer, or a test's hook), the disks a write
	// of has failed: few, as a disk that failed is let go of; past so many, every disk's.
	write_failed:   [16]u64,
	write_failures: int,
	done:     ^Disk_Op,
	stopping: bool,
	files:    [dynamic]^Disk_File,
	ids:      u64, // the last given a file
	failed:   map[u64]bool, // disks a write or fsync of a file of failed, whatever has become of the file since
	groups:   map[u64]Disk_Group, // syncs asked of several files at once, by token
	answers:  [dynamic]Disk_Answer, // what is to be handed to the stores
	held:     int, // bytes asked to be written and not yet seen to: see WRITES_HELD
	held_now: int, // the same, as the threads may read it (guarded by `lock`)
	// Where set, what would be given the thread is given this instead, which does it whenever, and says so by
	// disk_done: so that a test decides what is done when, and what power lost leaves (see disk_power_test.odin).
	hook:     proc(h: ^Host, op: ^Disk_Op),
	waiting:  proc(h: ^Host, for_: ^Disk_File), // and this does something, when the loop must wait: for that file, if one
	noted:    proc(h: ^Host, f: ^os.File, at: i64, bytes: []byte, truncated: bool), // told of each write the loop makes
	named:    proc(h: ^Host, f: ^os.File, path: string, made: bool), // and of each file it opens to write, or removes (f nil)
}

// Tells a test what the loop wrote, or cut short, of a file, where one asks.
@(private)
disk_noted :: #force_inline proc(h: ^Host, f: ^os.File, at: i64, bytes: []byte, truncated := false) {
	if h != nil && h.disk.noted != nil {
		h.disk.noted(h, f, at, bytes, truncated)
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
}

// Asks an fsync of each of these files, after all asked of it before, and what it asks of the directory, if it names
// one, as one sync for the store whose token this is. With none, the sync is done at once, said so at the next settle
// (host_deadline comes at once).
@(private)
disk_sync_ask :: proc(h: ^Host, token: u64, owner: u64, dir: Disk_Dir_Ask, files: ..^os.File) {
	n := len(files) + int(dir.dir != "")
	if n == 0 {
		append(&h.disk.answers, Disk_Answer{token, !h.disk.failed[owner]})
		return
	}
	if n > 1 {
		h.disk.groups[token] = {left = n, ok = true}
	}
	for f in files {
		x := disk_file(h, f, owner)
		op := new(Disk_Op)
		op.file, op.sync, op.token = x, true, token
		disk_ask(h, x, op)
	}
	if dir.dir != "" {
		x := disk_dir(h, dir.dir, owner)
		op := new(Disk_Op)
		op.file, op.sync, op.token, op.removed, op.wait = x, true, token, dir.removed, dir.wait
		disk_ask(h, x, op)
	}
}

@(private)
disk_ask :: proc(h: ^Host, x: ^Disk_File, op: ^Disk_Op) {
	append(&x.queue, op)
	disk_next(h, x)
}

// Gives the threads what of a file may be done now. An fsync, once all asked of the file before it is done: so it
// keeps every write asked before it. A write, once every write asked of the file before it is done, whatever fsyncs
// are under way: so a disk whose fsyncs take long does not hold writes in memory meanwhile, waiting for them, as one
// thread for both did, a device brought level holding 8 MiB of them, not what a write takes. What an fsync under way
// keeps of a write made meanwhile is nothing anyone counts on: the next one is asked for it. And no write of a
// segment until every write of the one the log went on from is done (Disk_File.after): so that a log written on in
// a segment after another is written in the order asked, whatever becomes of the process. Its writes of one segment
// made after those of the next, killed between, it would leave the next with what follows a gap, which it would read
// back as following on: commits without some made before them.
@(private)
disk_next :: proc(h: ^Host, x: ^Disk_File) {
	// Writes are made by one thread, in the order given: so each is given as soon as asked, after those before it, of
	// its file and of the segment before (disk_may), and none waits for the loop to see the one before done.
	last: ^Disk_Op // the last given, not yet seen done
	blocked := false // an fsync before, not yet given: what follows waits for it, writes too, so as not to pass it
	for op in x.queue {
		if op.given {
			last = op
			continue
		}
		if !op.sync {
			if blocked || !disk_may(h, x) {
				break
			}
			disk_give(h, op)
			last = op
			continue
		}
		if last != nil {
			// It waits for what is under way, which wakes the loop once done, that it may be given then.
			q := &h.disk
			sync.guard(&q.lock)
			last.wake = true
			q.due = q.due || last.finished
			blocked = true
			continue
		}
		disk_give(h, op)
		last = op
	}
}

// Whether a write of a file may be given: whether every write asked of the file it waits for is, which the writer
// makes before it.
@(private)
disk_may :: proc(h: ^Host, x: ^Disk_File) -> bool {
	if x.after == 0 {
		return true
	}
	for y in h.disk.files {
		if y.id != x.after {
			continue
		}
		for op in y.queue {
			if !op.sync && !op.given {
				return false
			}
		}
	}
	x.after = 0 // all given, or let go of and closed
	return true
}

// Whether every write asked of the file a file's writes wait for (Disk_File.after) is made, and none is to be: so that
// a write made now, by the loop, follows all before it.
@(private)
disk_writes_done :: proc(h: ^Host, x: ^Disk_File) -> bool {
	if x.after == 0 {
		return true
	}
	for y in h.disk.files {
		if y.id != x.after {
			continue
		}
		for op in y.queue {
			if !op.sync {
				return false
			}
		}
	}
	x.after = 0
	return true
}

// Gives the thread what a file is to do next.
@(private)
disk_give :: proc(h: ^Host, op: ^Disk_Op) {
	q := &h.disk
	// Nothing more is made of a file, nor of its disk, once anything of either failed: a write made after one that was
	// not would leave a gap in the log, which, killed before the failure was seen to, a process would read past as
	// though it were whole, and so take later commits without some made before them.
	op.doomed = op.file.failed || q.failed[op.file.owner]
	op.given = true
	q.gives += 1
	op.seq = q.gives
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
	append(&q.writes if !op.sync else &q.todo, op)
	sync.cond_broadcast(&q.cond)
}

@(private = "file")
disk_work :: proc(h: ^Host, writes: bool) {
	q := &h.disk
	todo := &q.writes if writes else &q.todo
	sync.lock(&q.lock)
	for {
		for len(todo) == 0 && !q.stopping {
			sync.cond_wait(&q.cond, &q.lock)
		}
		if len(todo) == 0 {
			break
		}
		op := todo[0]
		ordered_remove(todo, 0)
		sync.unlock(&q.lock)
		disk_do(q, op)
		sync.lock(&q.lock)
		op.next, q.done = q.done, op
		op.finished = true
		sync.cond_broadcast(&q.cond)
		// An fsync's answer, or a write something waits for, or one of more held than may be: the loop is woken for
		// it. Of the rest, what is done is seen to at its next turn, which costs no turn of its own.
		if !writes || op.wake || !op.ok || q.held_now > WRITES_HELD / 2 {
			waker_wake(h)
		}
	}
	sync.unlock(&q.lock)
}

// What the thread does: what the loop does of a sync it must have at once, the same calls; and the writes the loop made
// before, the same call.
@(private)
disk_do :: proc(q: ^Disk_Queue, op: ^Disk_Op) {
	if !op.sync {
		// Nothing more of a disk a write of failed, though given already: so that the log has no gap (see disk_give).
		for i in 0 ..< min(q.write_failures, len(q.write_failed)) {
			op.doomed ||= q.write_failed[i] == op.file.owner
		}
		op.doomed ||= q.write_failures > len(q.write_failed)
	}
	defer if !op.sync && !op.ok {
		if q.write_failures < len(q.write_failed) {
			q.write_failed[q.write_failures] = op.file.owner
		}
		q.write_failures += 1
	}
	switch {
	case op.doomed:
		op.ok = false
	case !op.sync:
		block: [zsp.PAGE_SIZE]byte
		bytes := disk_op_bytes(op, &block)
		n, err := os.write_at(op.file.file, bytes, op.at)
		op.ok = err == nil && n == len(bytes)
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
	op.finished = true
	sync.cond_broadcast(&q.cond)
}

// Sees to what the thread has done: each file's next given it, files let go of closed, and what each sync said put
// by to be handed to the stores. On the loop's thread; nothing here is the store's.
@(private)
disk_advance :: proc(h: ^Host) {
	q := &h.disk
	done: ^Disk_Op
	{
		sync.guard(&q.lock)
		done, q.done = q.done, nil
		q.due = false
	}
	// In the order done: of each file, its writes in their order, and each fsync after all before it.
	ordered: [dynamic]^Disk_Op
	defer delete(ordered)
	for op := done; op != nil; op = op.next {
		append(&ordered, op)
	}
	#reverse for op in ordered {
		x := op.file
		at := -1
		for y, i in x.queue {
			if y == op {
				at = i
				break
			}
		}
		assert(at >= 0)
		ordered_remove(&x.queue, at)
		x.failed ||= !op.ok
		if !op.ok && x.owner != 0 {
			q.failed[x.owner] = true // and so is every sync of that disk's from now on, of whatever file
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
		if !op.sync {
			q.held -= disk_op_size(op)
		}
		if op.kept {
			op.done = true // and let go of by the disk that keeps it
		} else {
			delete(op.bytes)
			free(op)
		}
		if len(x.queue) == 0 && (x.closing || x.file == nil) {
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
	// And what may be done now, of every file: as what waited for another's writes.
	if len(ordered) > 0 {
		for x in q.files {
			disk_next(h, x)
		}
		sync.guard(&q.lock)
		q.held_now = q.held
	}
}

// Whether something the threads did waits to be seen to now: see disk_next.
@(private)
disk_due :: proc(h: ^Host) -> bool {
	q := &h.disk
	sync.guard(&q.lock)
	return q.due
}

// Hands each store what the disk said of what it was making durable. At the start of a settle.
@(private)
disk_collect :: proc(h: ^Host) {
	disk_advance(h)
	q := &h.disk
	for len(q.answers) > 0 {
		a := q.answers[0]
		ordered_remove(&q.answers, 0)
		for s in h.spaces {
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

// Until the thread has done something more: for this file, if one is waited for, whatever it does in fact.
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

// Asks a write of a file, after all asked of it before: of `bytes`, copied, or of a page taken. Kept, it is the disk's to
// let go of once done (disk_op_free); else the queue's.
@(private)
disk_write :: proc(h: ^Host, x: ^Disk_File, at: i64, bytes: []byte = nil, page: ^zsp.Page = nil, kept := false) -> ^Disk_Op {
	op := new(Disk_Op)
	op.file, op.at, op.page, op.kept = x, at, page, kept
	if page == nil {
		append(&op.bytes, ..bytes)
	}
	h.disk.held += disk_op_size(op)
	{
		sync.guard(&h.disk.lock)
		h.disk.held_now = h.disk.held
	}
	disk_ask(h, x, op)
	return op
}

// Waits while more than WRITES_HELD is asked to be written and not yet: so that a disk slower than what is written to
// it holds the loop, at last, rather than all of it in memory.
@(private)
disk_hold :: proc(h: ^Host) {
	for h.disk.held > WRITES_HELD {
		disk_wait(h)
		disk_advance(h)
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
	delete(q.writes)
	q^ = {}
}
