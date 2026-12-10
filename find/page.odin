package find

import "base:runtime"
import "core:crypto"
import "core:crypto/aegis"
import "../zsp"

PAGE_SIZE :: 4096
@(private)
NONCE :: 16
@(private)
TAG :: 16
CACHE :: 256

Disk :: struct {
	data:  rawptr,
	view:  proc(data: rawptr, no: u32) -> []byte,
	write: proc(data: rawptr, no: u32, bytes: []byte) -> bool,
	sync:  proc(data: rawptr) -> bool,
	close: proc(data: rawptr),
}

@(private)
Page :: struct #align (8) {
	nonce: [NONCE]byte,
	tag:   [TAG]byte,
	level: u16,
	count: u16,
	used:  u16,
	_:     u16,
	data:  [PAGE_SIZE - 40]byte,
}
#assert(size_of(Page) == PAGE_SIZE)

@(private)
Frame :: struct {
	page:       Page,
	no:         u32,
	prev, next: ^Frame,
}

Pager :: struct {
	disk:    Disk,
	key:     zsp.Key32,
	salt:    [16]byte,
	cipher:  aegis.Context,
	pages:   aegis.Context,
	marks:   [dynamic]u32,
	altered: map[u32]bool,
	open:    map[u32]^Frame,
	newest, oldest: ^Frame,
	dirty:   map[u32]^Frame,
	next:    u32,
	free:    [dynamic]u32,
	pending: [dynamic]u32,
	fresh:   Set,
	spare:   [dynamic]^Frame,
	failed:  bool,
	unwritten: bool,
}

@(private)
pager_open :: proc(p: ^Pager, disk: Disk, key: zsp.Key32) {
	key := key
	defer crypto.zero_explicit(&key, size_of(key))
	p.disk = disk
	p.key = key
	aegis.init(&p.cipher, key[:aegis.KEY_SIZE_128L])
	p.next = HEADERS
	pager_salt(p)
}

@(private)
pager_salt :: proc(p: ^Pager, salt: Maybe([16]byte) = nil) {
	s, given := salt.?
	if !given {
		crypto.rand_bytes(s[:])
	}
	p.salt = s
	key := zsp.hkdf256(p.salt[:], p.key[:], transmute([]byte)string("zsp-pages"))
	aegis.reset(&p.pages)
	aegis.init(&p.pages, key[:aegis.KEY_SIZE_128L])
	crypto.zero_explicit(&key, size_of(key))
	clear(&p.marks)
	clear(&p.altered)
}

@(private)
pager_close :: proc(p: ^Pager) {
	for frames in ([]map[u32]^Frame{p.open, p.dirty}) {
		for _, f in frames {
			crypto.zero_explicit(f, size_of(Frame))
			free(f)
		}
		delete(frames)
	}
	for f in p.spare {
		free(f)
	}
	delete(p.spare)
	delete(p.free)
	delete(p.pending)
	set_destroy(&p.fresh)
	aegis.reset(&p.cipher)
	aegis.reset(&p.pages)
	delete(p.marks)
	delete(p.altered)
	if p.disk.close != nil {
		p.disk.close(p.disk.data)
	}
	crypto.zero_explicit(p, size_of(Pager))
}

@(private)
page_bind :: proc(no: u32) -> (b: [4]byte) {
	zsp.put_u32(b[:], no)
	return
}

@(private)
page_get :: proc(p: ^Pager, no: u32) -> ^Page {
	if len(p.dirty) > 0 {
		if f, ok := p.dirty[no]; ok {
			return &f.page
		}
	}
	if f, ok := p.open[no]; ok {
		if f != p.newest {
			frame_unlink(p, f)
			frame_link(p, f)
		}
		return &f.page
	}
	f: ^Frame
	if len(p.open) < CACHE {
		f = frame_new(p)
	} else {
		f = p.oldest
		frame_unlink(p, f)
		delete_key(&p.open, f.no)
	}
	f.no = no
	mark: Maybe(u32)
	if no >= HEADERS {
		mark = p.marks[no] if int(no) < len(p.marks) else 0
	}
	if !page_read(p, no, mark, &f.page) {
		p.failed = true
	}
	p.open[no] = f
	frame_link(p, f)
	return &f.page
}

@(private)
page_read :: proc(p: ^Pager, no: u32, mark: Maybe(u32), into: ^Page) -> bool {
	bind := page_bind(no)
	body := ([^]byte)(into)[NONCE + TAG:PAGE_SIZE]
	rests := p.disk.view(p.disk.data, no)
	ok := len(rests) == PAGE_SIZE
	if m, given := mark.?; ok && given {
		ok = zsp.get_u32(rests) == m && m != 0
	}
	if !ok || !aegis.open(&p.pages if no >= HEADERS else &p.cipher, body, rests[:NONCE], bind[:], rests[NONCE + TAG:], rests[NONCE:][:TAG]) {
		into^ = {}
		return false
	}
	return true
}

@(private)
page_write :: proc(p: ^Pager, no: u32, pg: ^Page) -> (mark: u32, ok: bool) {
	sealed := new(Page, context.temp_allocator)
	sealed^ = pg^
	for mark == 0 {
		crypto.rand_bytes(sealed.nonce[:])
		mark = zsp.get_u32(sealed.nonce[:])
	}
	bytes := ([^]byte)(sealed)[:PAGE_SIZE]
	bind := page_bind(no)
	body := bytes[NONCE + TAG:]
	aegis.seal(&p.pages if no >= HEADERS else &p.cipher, body, sealed.tag[:], sealed.nonce[:], bind[:], body)
	if !p.disk.write(p.disk.data, no, bytes) {
		p.failed, p.unwritten = true, true
		return 0, false
	}
	return mark, true
}

MARKS :: 1000

@(private)
mark_set :: proc(p: ^Pager, no, mark: u32) {
	if int(no) >= len(p.marks) {
		reserve(&p.marks, (int(no) | 0x3fff) + 1)
		resize(&p.marks, int(no) + 1)
	}
	p.marks[no] = mark
	p.altered[no / MARKS] = true
}

@(private)
frame_link :: proc(p: ^Pager, f: ^Frame) {
	f.prev, f.next = p.newest, nil
	if p.newest != nil {
		p.newest.next = f
	} else {
		p.oldest = f
	}
	p.newest = f
}

@(private)
frame_unlink :: proc(p: ^Pager, f: ^Frame) {
	if f.prev != nil {
		f.prev.next = f.next
	} else {
		p.oldest = f.next
	}
	if f.next != nil {
		f.next.prev = f.prev
	} else {
		p.newest = f.prev
	}
}

@(private)
frame_new :: proc(p: ^Pager) -> ^Frame {
	if len(p.spare) == 0 {
		return new(Frame)
	}
	f := pop(&p.spare)
	f^ = {}
	return f
}

@(private)
frame_free :: proc(p: ^Pager, no: u32) {
	if f, ok := p.open[no]; ok {
		frame_unlink(p, f)
		delete_key(&p.open, no)
		append(&p.spare, f)
	}
}

@(private)
page_new :: proc(p: ^Pager) -> (no: u32, pg: ^Page) {
	no = page_take(p)
	f := frame_new(p)
	f.no = no
	p.dirty[no] = f
	set_add(&p.fresh, no)
	return no, &f.page
}

@(private)
page_take :: proc(p: ^Pager) -> (no: u32) {
	if len(p.free) > 0 {
		no = pop(&p.free)
	} else {
		no = p.next
		p.next += 1
	}
	frame_free(p, no)
	return
}

@(private)
page_drop :: proc(p: ^Pager, no: u32) {
	if f, ok := p.dirty[no]; ok {
		delete_key(&p.dirty, no)
		append(&p.spare, f)
	}
	if set_remove(&p.fresh, no) {
		append(&p.free, no)
	} else {
		append(&p.pending, no)
	}
}

@(private)
pager_write :: proc(p: ^Pager) -> bool {
	for no, f in p.dirty {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		mark := page_write(p, no, &f.page) or_return
		if no >= HEADERS {
			mark_set(p, no, mark)
		}
	}
	for _, f in p.dirty {
		append(&p.spare, f)
	}
	clear(&p.dirty)
	return true
}

Memory_Disk :: struct {
	pages:  map[u32]^[PAGE_SIZE]byte,
	writes: int,
}

memory_disk :: proc(m: ^Memory_Disk) -> Disk {
	return {
		data = m,
		view = proc(data: rawptr, no: u32) -> []byte {
			pg, ok := (^Memory_Disk)(data).pages[no]
			return pg[:] if ok else nil
		},
		write = proc(data: rawptr, no: u32, bytes: []byte) -> bool {
			m := (^Memory_Disk)(data)
			pg, ok := m.pages[no]
			if !ok {
				pg = new([PAGE_SIZE]byte)
				m.pages[no] = pg
			}
			copy(pg[:], bytes)
			m.writes += 1
			return true
		},
		sync = proc(data: rawptr) -> bool {return true},
		close = nil,
	}
}

memory_disk_destroy :: proc(m: ^Memory_Disk) {
	for _, pg in m.pages {
		free(pg)
	}
	delete(m.pages)
}
