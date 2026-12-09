package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
pattern :: proc(at: int) -> byte {
	return byte(at % 251)
}

@(test)
files_read_whole :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-read-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "file")
	for size in ([]int{0, 1, 4095, 4096, 4097, 65536, 1 << 20 + 3}) {
		b := make([]byte, size, context.temp_allocator)
		for &x, i in b {
			x = pattern(i)
		}
		testing.expect(t, os.write_entire_file(path, b) == nil)
		data, ok := read_file(path)
		testing.expectf(t, ok && string(data) == string(b), "%d bytes: read %v, %d bytes", size, ok, len(data))
		delete(data)
	}
	_, missing := read_file(file_in(dir, "none"))
	testing.expect(t, !missing, "a file that is not there is read")

	Shared :: struct {
		path:   string,
		done:   bool,
		shrunk: int,
		opened: os.Error,
	}
	sh := Shared{path = path}
	writer := thread.create_and_start_with_poly_data(&sh, proc(sh: ^Shared) {
		f, ferr := os.open(sh.path, {.Read, .Write})
		if ferr == nil {
			ferr = os.truncate(f, 0)
		}
		sh.opened = ferr
		if f == nil {
			return
		}
		defer os.close(f)
		if ferr != nil {
			return
		}
		chunk: [3001]byte
		size := 0
		for round := 0; !sync.atomic_load(&sh.done); round += 1 {
			if round % 128 == 127 {
				size = size / 4 * (round / 128 % 4) / (64 << 10) * (64 << 10)
				os.truncate(f, i64(size))
				if size > 0 {
					sync.atomic_add(&sh.shrunk, 1)
				}
			}
			for &x, i in chunk {
				x = pattern(size + i)
			}
			n, _ := os.write_at(f, chunk[:], i64(size))
			size += n
			if size > 4 << 20 {
				size = 0
				os.truncate(f, 0)
			}
		}
	})
	reads, failed, wrong := 0, 0, 0
	for start := time.tick_now(); (reads < 2000 || sync.atomic_load(&sh.shrunk) < 3) && time.tick_since(start) < 20 * time.Second; {
		data, ok := read_file(path)
		reads += 1
		if !ok {
			failed += 1
			continue
		}
		for x, i in data {
			if x != pattern(i) {
				wrong += 1
				break
			}
		}
		delete(data)
	}
	sync.atomic_store(&sh.done, true)
	thread.join(writer)
	thread.destroy(writer)
	testing.expectf(t, failed == 0 && wrong == 0, "of %d reads while it changed, %d failed and %d were not what it held", reads, failed, wrong)
	testing.expectf(t, sh.opened == nil, "the writer could not begin: %v", sh.opened)
	testing.expectf(t, sh.shrunk >= 3, "the file was shrunk to more than nothing only %d times while it was read", sh.shrunk)
}

@(private = "file", thread_local)
drawn: byte

@(test)
files_left_behind :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-left-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, "roster")

	drawn = 0
	staging_random = proc(into: []byte) {
		for &b in into {
			b = drawn
		}
		drawn += 1
	}
	taken := staging_name(path)
	drawn = 0
	testing.expect(t, os.write_entire_file(taken, transmute([]byte)string("left")) == nil)
	testing.expect(t, save(path, transmute([]byte)string("kept")), "a save fails for a file left at its name")
	staging_random = nil
	kept, _ := read_file(path, context.temp_allocator)
	testing.expect(t, string(kept) == "kept")

	writing, held := staging_make(path)
	testing.expect(t, held)
	other := strings.concatenate({path, ".1234.0.new"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(other, nil) == nil)
	for _ in 0 ..< 3 {
		testing.expect(t, os.write_entire_file(staging_name(path), transmute([]byte)string("left")) == nil)
	}
	_, _ = device_secret(dir)
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	left := 0
	for f in files {
		left += 1 if staging_named(f.name) else 0
	}
	testing.expectf(t, left == 1, "%d staging files are left, of the one being written and four left behind", left)
	testing.expect(t, os.exists(other), "a file that is no staging file was removed")
	if held {
		staging_drop(writing)
	}
}

@(private = "file")
waited: int

@(test)
files_lock_says_it_waits :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-waits-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := strings.clone(file_in(dir, "start.lock"))
	defer delete(path)
	say :: proc(_: string) {
		sync.atomic_add(&waited, 1)
	}
	sync.atomic_store(&waited, 0)
	free, had := file_lock(path, say)
	testing.expect(t, had, "a free lock was not had")
	testing.expectf(t, sync.atomic_load(&waited) == 0, "a free lock was said to be waited for")
	Taker :: struct {
		path: string,
		had:  bool,
	}
	taker := Taker{path = path}
	other := thread.create_and_start_with_poly_data(&taker, proc(t: ^Taker) {
		lock, ok := file_lock(t.path, say)
		if ok {
			file_unlock(lock)
		}
		sync.atomic_store(&t.had, ok)
	})
	for start := time.tick_now(); sync.atomic_load(&waited) == 0 && time.tick_since(start) < 10 * time.Second; {
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, sync.atomic_load(&waited) == 1, "a held lock was said to be waited for %d times", sync.atomic_load(&waited))
	testing.expect(t, !sync.atomic_load(&taker.had), "a held lock was had")
	file_unlock(free)
	thread.join(other)
	thread.destroy(other)
	testing.expect(t, sync.atomic_load(&taker.had), "a lock let go of was not had")
	testing.expectf(t, sync.atomic_load(&waited) == 1, "said to be waited for %d times", sync.atomic_load(&waited))
}
