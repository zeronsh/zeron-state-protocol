package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "../zsp"

DISK_QUEUED :: #config(ZSP_DISK_QUEUED, 16 << 20)

DISK_UNSYNCED :: #config(ZSP_DISK_UNSYNCED, 0 when ODIN_OS == .Darwin else 8 << 20)

DISK_WRITE_MOST :: 1 << 20

@(private)
Disk_Op :: struct {
	file:    ^Disk_File,
	sync:    bool,
	make:    bool,
	path:    string,
	made:    ^os.File,
	into:    ^Disk_Made,
	removed: bool,
	wait:    bool,
	after:   u64,
	bytes:   [dynamic]byte,
	at:      i64,
	segment: u64,
	owner:   u64,
	seq:     u64,
	token:   u64,
	covers:  u64,
	given:   bool,
	ok:      bool,
	next:    ^Disk_Op,
}

@(private)
Disk_Made :: struct {
	number: u64,
	file:   ^os.File,
	x:      ^Disk_File,
	disk:   ^File_Disk,
	state:  enum u8 {
		None,
		Making,
		Made,
		Failed,
	},
}

@(private)
Disk_File :: struct {
	file:    ^os.File,
	dir:     string,
	queue:   [dynamic]^Disk_Op,
	failed:  bool,
	closing: bool,
	id:      u64,
	owner:   u64,
	written: u64,
	kept:    u64,
}

@(private)
Disk_Queue :: struct {
	syncer:   ^thread.Thread,
	writer:   ^thread.Thread,
	lock:     sync.Mutex,
	cond:     sync.Cond,
	todo:     [dynamic]^Disk_Op,
	done:     ^Disk_Op,
	stopping: bool,
	files:    [dynamic]^Disk_File,
	ids:      u64,
	failed:   map[u64]bool,
	groups:   map[u64]Disk_Group,
	answers:  [dynamic]Disk_Answer,
	queued:   int,
	writes:   int,
	asked:    u64,
	hook:     proc(h: ^Host, op: ^Disk_Op),
	waiting:  proc(h: ^Host, for_: ^Disk_File),
	noted:    proc(h: ^Host, f: ^os.File, at: i64, bytes: []byte, truncated: bool),
	named:    proc(h: ^Host, f: ^os.File, path: string, made: bool),
	reads:    proc(h: ^Host, f: ^os.File),
}

@(private)
disk_noted :: #force_inline proc(h: ^Host, f: ^os.File, at: i64, bytes: []byte, truncated := false) {
	if h != nil && h.disk.noted != nil {
		h.disk.noted(h, f, at, bytes, truncated)
	}
}

@(private)
disk_reads :: #force_inline proc(h: ^Host, f: ^os.File) {
	if h != nil && h.disk.reads != nil {
		h.disk.reads(h, f)
	}
}

@(private)
disk_named :: #force_inline proc(h: ^Host, f: ^os.File, path: string, made := false) {
	if h != nil && h.disk.named != nil {
		h.disk.named(h, f, path, made)
	}
}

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

@(private)
Disk_Dir_Ask :: struct {
	dir:     string,
	removed: bool,
	wait:    bool,
	after:   u64,
}

@(private)
disk_sync_ask :: proc(h: ^Host, token: u64, owner: u64, dir: Disk_Dir_Ask, files: ..^os.File) {
	xs := make([]^Disk_File, len(files), context.temp_allocator)
	for f, i in files {
		xs[i] = disk_file(h, f, owner)
	}
	disk_sync_ask_of(h, token, owner, dir, xs)
}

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

@(private)
disk_write_ask :: proc(h: ^Host, f: ^os.File, owner: u64, segment: u64, at: i64, bytes: []byte) {
	disk_write_ask_of(h, disk_file(h, f, owner), owner, segment, at, bytes)
}

@(private)
disk_write_ask_of :: proc(h: ^Host, x: ^Disk_File, owner: u64, segment: u64, at: i64, bytes: []byte) {
	q := &h.disk
	x.owner = max(x.owner, owner)
	q.queued += len(bytes)
	x.written += u64(len(bytes))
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
			if x.dir == "" && !x.failed && !q.failed[x.owner] {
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
				disk_sync_ask_of(h, 0, x.owner, {}, {x})
			}
		}
		if unsynced <= DISK_UNSYNCED {
			return
		}
		disk_wait(h)
		disk_advance(h)
	}
}

@(private)
disk_overlay :: proc(h: ^Host, owner: u64, segment: u64, into: []byte, at: i64, got: int) -> int {
	got := got
	if h == nil || h.disk.writes == 0 {
		return got
	}
	end := at + i64(len(into))
	for x in h.disk.files {
		if x.owner != owner || x.dir != "" {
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
				return
			}
		}
	}
	if !op.sync && !op.make {
		for y in q.files {
			for o in y.queue {
				if !o.sync && !o.make && o.owner == op.owner && o.seq < op.seq {
					return
				}
			}
		}
		if q.failed[op.owner] {
			op.given = true
			disk_done(h, op)
			if q.hook == nil {
				waker_wake(h)
			}
			return
		}
	}
	op.given = true
	disk_give(h, op)
}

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
		op.ok = true
	case op.file.file != nil:
		op.ok = file_durable(op.file.file)
	case op.removed:
		op.ok = dir_removed_durable(op.file.dir)
	case:
		op.ok = dir_durable(op.file.dir)
	}
}

@(private)
disk_done :: proc(h: ^Host, op: ^Disk_Op) {
	q := &h.disk
	sync.guard(&q.lock)
	op.next, q.done = q.done, op
	sync.cond_broadcast(&q.cond)
}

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
		clear(&ordered)
		for op := done; op != nil; op = op.next {
			append(&ordered, op)
		}
		disk_advanced(h, ordered[:])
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
				q.failed[x.owner] = true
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

@(private)
disk_collect :: proc(h: ^Host) {
	disk_advance(h)
	q := &h.disk
	for len(q.answers) > 0 {
		a := q.answers[0]
		ordered_remove(&q.answers, 0)
		for s in stores(h) {
			if zsp.store_awaits(&s.node.store, a.token) {
				zsp.store_disk_synced(&s.node.store, a.token, a.ok)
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

@(private)
disk_drain_dir :: proc(h: ^Host, dir: string) {
	for x := disk_find_dir(h, dir); x != nil; x = disk_find_dir(h, dir) {
		disk_wait(h, x)
		disk_advance(h)
	}
}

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

@(private)
disk_owner_failed :: proc(h: ^Host, owner: u64) -> bool {
	return h != nil && owner != 0 && h.disk.failed[owner]
}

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

@(private)
disk_busy :: proc(h: ^Host, f: ^os.File) -> bool {
	x := disk_find(h, f)
	return x != nil && len(x.queue) > 0
}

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
