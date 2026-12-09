#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private = "file")
Read_Fail :: struct {
	m:     Memory_Disk,
	cells: int,
	segs:  u64,
}

@(private = "file")
read_fail_store :: proc(t: ^testing.T, r: ^Read_Fail) {
	state := seeded(7)
	context.random_generator = rand.default_random_generator(&state)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&r.m)))
	for store_tail(&s) < 5 * SEGMENT + SEGMENT / 2 {
		cells := make([]Cell, 8, context.temp_allocator)
		for &c in cells {
			c = random_cell(1_000_000, 1_000_000)
		}
		store_commit(&s, cells)
	}
	testing.expect(t, store_sync(&s))
	r.cells = census(&s).cells.count
	r.segs = store_tail(&s) / SEGMENT + 1
	store_close(&s)
}

@(private = "file")
read_fail_held :: proc(t: ^testing.T, r: ^Read_Fail) -> int {
	clear(&r.m.unreadable)
	r.m.read_fails = 0
	s: Store
	defer store_close(&s)
	if !testing.expect(t, store_open(&s, memory_disk(&r.m)), "the store does not open on a disk that reads") {
		return -1
	}
	return census(&s).cells.count
}

@(test)
store_refuses_to_open_on_an_unreadable_last_segment :: proc(t: ^testing.T) {
	r: Read_Fail
	defer memory_disk_destroy(&r.m)
	read_fail_store(t, &r)
	append(&r.m.unreadable, r.segs - 1)
	s: Store
	opened := store_open(&s, memory_disk(&r.m))
	store_close(&s)
	testing.expect(t, !opened, "the store opened with its last segment unreadable")
	held := read_fail_held(t, &r)
	testing.expectf(t, held == r.cells, "%d of %d cells held after the last segment could not be read once", held, r.cells)
}

@(test)
store_refuses_to_open_on_an_unreadable_middle_segment :: proc(t: ^testing.T) {
	r: Read_Fail
	defer memory_disk_destroy(&r.m)
	read_fail_store(t, &r)
	append(&r.m.unreadable, 2)
	s: Store
	opened := store_open(&s, memory_disk(&r.m))
	if opened {
		state := seeded(8)
		context.random_generator = rand.default_random_generator(&state)
		cells := make([]Cell, 1, context.temp_allocator)
		cells[0] = random_cell(1_000_000, 1_000_000)
		store_commit(&s, cells)
		store_checkpoint(&s)
		r.cells += 1
	}
	store_close(&s)
	testing.expect(t, !opened, "the store opened with a segment in the middle unreadable")
	held := read_fail_held(t, &r)
	testing.expectf(t, held == r.cells, "%d of %d cells held after a segment in the middle could not be read once", held, r.cells)
}

@(test)
store_refuses_to_open_on_damaged_headers :: proc(t: ^testing.T) {
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	state := seeded(9)
	context.random_generator = rand.default_random_generator(&state)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	for round in 0 ..< 2 {
		cells := make([]Cell, 8, context.temp_allocator)
		for &c in cells {
			c = random_cell(1_000, 1_000)
		}
		store_commit(&s, cells)
		s.serial = 42
		testing.expectf(t, store_checkpoint(&s), "checkpoint %d", round)
	}
	cells := census(&s).cells.count
	store_close(&s)
	testing.expect(t, m.pages[0] != nil && m.pages[1] != nil, "both headers written")
	for i in Page_No(0) ..< HEADER_PAGES {
		([^]byte)(m.pages[i])[17] ~= 0xff
	}
	writes := m.writes
	opened := store_open(&s, memory_disk(&m))
	testing.expectf(t, !opened, "the store opened on damaged headers, its serial %d of 42, generation %d", s.serial, s.generation)
	store_close(&s)
	testing.expect_value(t, m.writes, writes)
	_, told := store_clock(memory_disk(&m))
	testing.expect(t, !told, "a store's time was told from damaged headers")
	for i in Page_No(0) ..< HEADER_PAGES {
		([^]byte)(m.pages[i])[17] ~= 0xff
		([^]byte)(m.pages[i])[7] = '2'
	}
	opened = store_open(&s, memory_disk(&m))
	testing.expect(t, !opened, "a bit flip in magic[7] was taken for an earlier format")
	store_close(&s)
	for i in Page_No(0) ..< HEADER_PAGES {
		([^]byte)(m.pages[i])[7] = MAGIC[7]
	}
	testing.expect(t, store_open(&s, memory_disk(&m)))
	testing.expect_value(t, s.serial, 42)
	testing.expect_value(t, census(&s).cells.count, cells)
	store_close(&s)
}

@(test)
store_opens_on_a_first_header_torn :: proc(t: ^testing.T) {
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	state := seeded(10)
	context.random_generator = rand.default_random_generator(&state)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	cells := make([]Cell, 8, context.temp_allocator)
	for &c in cells {
		c = random_cell(1_000, 1_000)
	}
	store_commit(&s, cells)
	testing.expect(t, store_sync(&s))
	testing.expect(t, store_checkpoint(&s))
	held := census(&s).cells.count
	store_close(&s)
	written := Page_No(1) if m.pages[0] == nil else Page_No(0)
	if !testing.expect(t, m.pages[1 - written] == nil, "one header written") {
		return
	}
	([^]byte)(m.pages[written])[17] ~= 0xff
	testing.expect(t, store_open(&s, memory_disk(&m)), "the store did not open on its log, its first header torn")
	testing.expect_value(t, census(&s).cells.count, held)
	store_close(&s)
	marker := [1]byte{1}
	testing.expect(t, memory_disk(&m).log_write(&m, SEGMENT, marker[:]))
	if seg0, ok := m.log[0]; ok {
		delete(seg0)
		delete_key(&m.log, 0)
	}
	testing.expect(t, !store_open(&s, memory_disk(&m)), "the store opened with its only header torn and no log start")
	store_close(&s)
}

@(test)
store_opens_when_first_header_is_torn_on_an_empty_log :: proc(t: ^testing.T) {
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	s.serial = 1
	testing.expect(t, store_checkpoint(&s))
	gen := s.generation
	store_close(&s)
	pg := m.pages[Page_No(gen % HEADER_PAGES)]
	b := ([^]byte)(pg)[:size_of(Page)]
	for i in 24 ..< 512 {
		b[i] = 0
	}
	again: Store
	testing.expect(t, store_open(&again, memory_disk(&m)), "a new store whose first header was torn, with nothing in its log, does not open")
	store_close(&again)
	other := new(Page)
	([^]byte)(other)[0] = 0xff
	m.pages[Page_No((gen + 1) % HEADER_PAGES)] = other
	refused: Store
	testing.expect(t, !store_open(&refused, memory_disk(&m)), "a store with both header pages damaged on an empty log opened as new")
	store_close(&refused)
}

@(test)
store_refuses_to_open_when_headers_and_log_start_are_gone :: proc(t: ^testing.T) {
	state := seeded(7)
	context.random_generator = rand.default_random_generator(&state)
	m: Memory_Disk
	defer memory_disk_destroy(&m)
	s: Store
	testing.expect(t, store_open(&s, memory_disk(&m)))
	for store_tail(&s) < 3 * SEGMENT + SEGMENT / 2 {
		cells := make([]Cell, 8, context.temp_allocator)
		for &c in cells {
			c = random_cell(1_000_000, 1_000_000)
		}
		store_commit(&s, cells)
	}
	testing.expect(t, store_sync(&s))
	testing.expect(t, store_checkpoint(&s))
	store_close(&s)
	for no in Page_No(0) ..< HEADER_PAGES {
		if pg, ok := m.pages[no]; ok {
			free(pg)
			delete_key(&m.pages, no)
		}
	}
	if b, ok := m.log[0]; ok {
		delete(b)
		delete_key(&m.log, 0)
	}
	again: Store
	opened := store_open(&again, memory_disk(&m))
	testing.expect(t, !opened, "a store whose headers are gone and whose log no longer starts at 0 opened as new")
	store_close(&again)
	_, told := store_clock(memory_disk(&m))
	testing.expect(t, !told, "a store's time was told though its headers and log start are gone")
}
