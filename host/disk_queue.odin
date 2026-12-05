package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "../zsp"

// The disk's work the loop does not wait for: the fsyncs of the log and of the page file (zsp.Disk.log_sync_start,
// page_sync_start), and of the store's directory with them where names were made or removed in it since it was last
// synced (see disk_names). A thread of the host's makes each by file_durable, dir_durable or dir_removed_durable, the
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
// What waits (disk_drain) is only what must: a sync the store cannot go on without, or the host's end. It waits for
// the thread, never for the loop, whose callbacks would be the store's own work again, under it.

@(private)
Disk_Op :: struct {
	file:  ^Disk_File,
	sync:  bool, // always, until writes are made here too
	removed: bool, // of a directory, names removed from it: as dir_removed_durable keeps them
	wait:  bool, // of a directory, nothing made: done once what was asked of it before is
	bytes: [dynamic]byte,
	token: u64, // from the store
	ok:    bool,
	next:  ^Disk_Op, // of those done, not yet seen to
}

@(private)
Disk_File :: struct {
	file:    ^os.File, // or nil, of a directory
	dir:     string, // owned: the directory's, if it is one; let go of once nothing is asked of it
	queue:   [dynamic]^Disk_Op, // in order; the first is the thread's
	failed:  bool, // an fsync of it failed: none after is said to have succeeded
	closing: bool, // let go of: closed once its queue is empty
	id:      u64, // never another's, as a handle's address may be once the handle is closed
	owner:   u64, // the disk whose file it is (File_Disk.id), which a failure of it fails for good: see disk_owner_failed
}

// What the thread is given, and gives back. Guarded by `lock`, but for `files` and `answers`, the loop's alone.
@(private)
Disk_Queue :: struct {
	thread:   ^thread.Thread,
	lock:     sync.Mutex,
	cond:     sync.Cond,
	todo:     [dynamic]^Disk_Op, // given the thread, in turn
	done:     ^Disk_Op,
	stopping: bool,
	files:    [dynamic]^Disk_File,
	ids:      u64, // the last given a file
	failed:   map[u64]bool, // disks a write or fsync of a file of failed, whatever has become of the file since
	groups:   map[u64]Disk_Group, // syncs asked of several files at once, by token
	answers:  [dynamic]Disk_Answer, // what is to be handed to the stores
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
	if len(x.queue) == 1 {
		disk_give(h, op)
	}
}

// Gives the thread what a file is to do next.
@(private)
disk_give :: proc(h: ^Host, op: ^Disk_Op) {
	q := &h.disk
	if q.hook != nil {
		q.hook(h, op)
		return
	}
	if q.thread == nil {
		q.thread = thread.create_and_start_with_poly_data(h, disk_work)
	}
	sync.guard(&q.lock)
	append(&q.todo, op)
	sync.cond_broadcast(&q.cond)
}

@(private = "file")
disk_work :: proc(h: ^Host) {
	q := &h.disk
	sync.lock(&q.lock)
	for {
		for len(q.todo) == 0 && !q.stopping {
			sync.cond_wait(&q.cond, &q.lock)
		}
		if len(q.todo) == 0 {
			break
		}
		op := q.todo[0]
		ordered_remove(&q.todo, 0)
		sync.unlock(&q.lock)
		disk_do(op)
		sync.lock(&q.lock)
		op.next, q.done = q.done, op
		sync.cond_broadcast(&q.cond)
		waker_wake(h)
	}
	sync.unlock(&q.lock)
}

// What the thread does: what the loop does of a sync it must have at once, the same calls.
@(private)
disk_do :: proc(op: ^Disk_Op) {
	switch {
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

// Sees to what the thread has done: each file's next given it, files let go of closed, and what each sync said put
// by to be handed to the stores. On the loop's thread; nothing here is the store's.
@(private)
disk_advance :: proc(h: ^Host) {
	q := &h.disk
	done: ^Disk_Op
	{
		sync.guard(&q.lock)
		done, q.done = q.done, nil
	}
	// In the order done, which is each file's own order.
	ordered: [dynamic]^Disk_Op
	defer delete(ordered)
	for op := done; op != nil; op = op.next {
		append(&ordered, op)
	}
	#reverse for op in ordered {
		x := op.file
		assert(len(x.queue) > 0 && x.queue[0] == op)
		ordered_remove(&x.queue, 0)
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
		delete(op.bytes)
		free(op)
		if len(x.queue) > 0 {
			disk_give(h, x.queue[0])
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
	if q.thread != nil {
		sync.lock(&q.lock)
		q.stopping = true
		sync.cond_broadcast(&q.cond)
		sync.unlock(&q.lock)
		thread.join(q.thread)
		thread.destroy(q.thread)
	}
	delete(q.todo)
	q^ = {}
}
