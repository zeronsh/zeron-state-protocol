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

File_Disk :: struct {
	dir:     string,
	tree:    ^os.File,
	mapped:  []byte,
	active:  ^os.File,
	number:  u64,
	reading: ^os.File,
	read_no: u64,
	tail:    ^os.File,
	tail_no: u64,
	next_no: u64,
	ahead:   Disk_Made,
	coming:  bool,
	dirty:   bool,
	named:   bool,
	removed: bool,
	failed:  bool,
	hold:    bool,
	lock:    Maybe(Dir_Lock),
	look:    bool,
	host:    ^Host,
	rolled:  [dynamic]Rolled,
	released: [dynamic]Released,
	unremoved: [dynamic]u64,
	id:      u64,
}

@(private)
file_disks: u64

@(private)
Rolled :: struct {
	number: u64,
	file:   ^os.File,
}

@(private)
Released :: struct {
	number: u64,
	id:     u64,
}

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
		report(.Error, "could not tell whether there is a store in ", dir)
		file_disk_close(d)
		return false
	case .Read:
	}
	if !file_disk_make(d) {
		file_disk_close(d)
		return false
	}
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
			return true
		case .Failed:
			return false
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
		d.lock = dir_hold(d.dir) or_return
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
	d.named = true
	if !file_remap(d) {
		file_let_go(d, d.tree)
		d.tree = nil
		return false
	}
	segment_ahead(d)
	return true
}

file_disk_ahead :: proc(d: ^File_Disk, tail: u64) {
	d.next_no = d.number + 1 if d.active != nil || d.coming else tail / zsp.SEGMENT
	segment_ahead(d)
}

@(private)
segment_ahead :: proc(d: ^File_Disk) {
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
			d.ahead.disk = nil
		}
		for d.coming && d.ahead.state == .Making {
			disk_wait(d.host, d.ahead.x)
			disk_advance(d.host)
		}
		if !d.coming {
			return d.active != nil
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

@(private)
coming_file :: proc(d: ^File_Disk) -> ^Disk_File {
	return d.ahead.x if d.coming else nil
}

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

@(private)
segment_number :: proc(name: string) -> (number: u64, ok: bool) {
	if !strings.has_suffix(name, ".log") || len(name) > SEGMENT_NAME_MAX {
		return
	}
	number = strconv.parse_u64_of_base(name[:len(name) - 4], 16) or_return
	buf: [SEGMENT_NAME_MAX]byte
	return number, segment_named(number, buf[:]) == name
}

@(private)
Listed_Segment :: struct {
	number: u64,
	path:   string,
}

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
					return nil, .Absent
				}
				return nil, .Failed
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

@(private)
tail_close :: proc(d: ^File_Disk) {
	if d.tail != nil {
		os.close(d.tail)
		d.tail, d.tail_no = nil, max(u64)
	}
}

@(private)
read_whole :: proc(f: ^os.File, into: []byte, at: i64) -> zsp.Log_Read {
	_, read := read_part(f, into, at)
	return read
}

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

@(private)
segments_close :: proc(d: ^File_Disk, first: u64, last := max(u64)) {
	if d.coming && d.number >= first && d.number <= last {
		coming_had(d, wait = true, ahead = false)
	}
	if d.active != nil && d.number >= first && d.number <= last {
		segment_let_go(d, d.number, d.active)
		d.active, d.number, d.dirty = nil, max(u64), false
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

@(private)
segment_roll :: proc(d: ^File_Disk) -> bool {
	switch {
	case !d.dirty:
		segment_let_go(d, d.number, d.active)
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

@(private)
file_let_go :: proc(d: ^File_Disk, f: ^os.File) {
	if d.host != nil {
		disk_release(d.host, f)
	} else {
		os.close(f)
	}
}

@(private)
segment_let_go :: proc(d: ^File_Disk, number: u64, f: ^os.File) {
	if d.host == nil {
		os.close(f)
		return
	}
	#reverse for r, i in d.released {
		if !disk_known(d.host, r.id) {
			unordered_remove(&d.released, i)
		}
	}
	if id := disk_release(d.host, f); id != 0 {
		append(&d.released, Released{number, id})
	}
}

@(private)
file_drained :: proc(d: ^File_Disk, f: ^os.File) -> bool {
	return d.host == nil || disk_drain(d.host, f)
}

@(private)
segment_remove :: proc(d: ^File_Disk, number: u64) -> bool {
	path := segment_path(d, number)
	#reverse for r, i in d.released {
		if r.number == number {
			disk_drain_closing(d.host, r.id)
		}
		if r.number == number || !disk_known(d.host, r.id) {
			unordered_remove(&d.released, i)
		}
	}
	if os.remove(path) != nil && file_there(path) != .Absent {
		append(&d.unremoved, number)
		return false
	}
	segment_removed(d, path)
	return true
}

@(private)
segment_removed :: proc(d: ^File_Disk, path: string) {
	d.named, d.removed = true, true
	disk_named(d.host, nil, path)
}

file_disk_settle :: proc(d: ^File_Disk) {
	#reverse for number, i in d.unremoved {
		path := segment_path(d, number)
		if os.remove(path) == nil || file_there(path) == .Absent {
			unordered_remove(&d.unremoved, i)
			segment_removed(d, path)
		}
	}
}

@(private)
disk_sync :: proc(d: ^File_Disk, f: ^os.File, kind: Tick_Disk) -> bool {
	since := ticks_now()
	defer ticks_disk(kind, since)
	ok := file_durable(f)
	if x := disk_find(d.host, f); ok && x != nil {
		x.kept = x.written
	}
	return ok
}

@(private)
disk_names :: proc(d: ^File_Disk) -> bool {
	if d.host != nil {
		coming_had(d, wait = true)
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

@(private)
disk_dir_ask :: proc(d: ^File_Disk) -> (ask: Disk_Dir_Ask) {
	switch {
	case d.named:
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
			files := make([dynamic]^Disk_File, context.temp_allocator)
			for r in d.rolled {
				append(&files, disk_file(d.host, r.file, d.id))
			}
			if d.dirty {
				if x := coming_file(d); x != nil {
					append(&files, x)
				} else if d.active != nil {
					append(&files, disk_file(d.host, d.active, d.id))
				}
				d.dirty = false
			}
			disk_sync_ask_of(d.host, token, d.id, disk_dir_ask(d), files[:])
			for r in d.rolled {
				segment_let_go(d, r.number, r.file)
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
				return false
			}
			if !file_disk_make(d) {
				return false
			}
			number := off / zsp.SEGMENT
			if number != d.number {
				if !coming_had(d, wait = true) {
					return false
				}
				if d.active != nil && !segment_roll(d) {
					return false
				}
				if d.host != nil && number != 1 && d.ahead.state == .Making && d.ahead.number == number {
					d.coming, d.number, d.named = true, number, true
					d.next_no = number + 1
					d.ahead.disk = d
				} else if !segment_take(d, number) {
					return false
				}
			}
			since := ticks_now()
			defer ticks_disk(.Log_Write, since)
			d.dirty = true
			if d.host != nil {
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
					return read
				}
				disk_reads(d.host, f)
				return read_whole(f, into, at)
			}
			got := 0
			switch read {
			case .Failed:
				return .Failed
			case .Absent:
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
			return max(end, disk_overlay_end(d.host, d.id)), true
		},
		log_drop = proc(data: rawptr, segment: u64) {
			d := (^File_Disk)(data)
			segments_close(d, segment, segment)
			segment_remove(d, segment)
		},
		log_truncate = proc(data: rawptr, off: u64) {
			d := (^File_Disk)(data)
			if d.host != nil {
				disk_owner_drain(d.host, d.id)
			}
			last := off / zsp.SEGMENT
			segments_close(d, last + 1)
			segments, lerr := segments_listed(d)
			if lerr != nil {
				d.failed = true
			}
			for g in segments {
				if g.number > last && !segment_remove(d, g.number) {
					d.failed = true
				}
			}
			if last == d.number {
				if os.truncate(d.active, i64(off % zsp.SEGMENT)) != nil {
					d.failed = true
				}
				disk_noted(d.host, d.active, i64(off % zsp.SEGMENT), nil, truncated = true)
				d.dirty = true
				d.next_no = last + 1
				segment_ahead(d)
				return
			}
			segments_close(d, last, last)
			if d.active != nil && !segment_roll(d) {
				d.failed = true
				os.close(d.active)
				d.active, d.number, d.dirty = nil, max(u64), false
			}
			path := segment_path(d, last)
			f, err := os.open(path, {.Read, .Write})
			if err != nil {
				d.failed ||= file_there(path) != .Absent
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
			if d.host != nil {
				coming_had(d, wait = true)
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
				return true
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

file_disk_close :: proc(d: ^File_Disk) {
	if d.host != nil {
		coming_had(d, wait = true, ahead = false)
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
		file_let_go(d, r.file)
	}
	delete(d.rolled)
	delete(d.released)
	if d.host != nil {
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

Pages_File :: struct {
	path:   string,
	file:   ^os.File,
	mapped: []byte,
	size:   int,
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
