#+build !windows
package exhausted

import "core:crypto"
import "core:encoding/hex"
import "core:os"
import "core:path/filepath"
import "core:sys/posix"
import "core:testing"
import "../../host"
import "../../tests/testlog"
import "../../zsp"

@(test)
space_opened_out_of_descriptors_loses_nothing :: proc(t: ^testing.T) {
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test)
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-exhausted-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	id: zsp.Key32
	crypto.rand_bytes(id[:])
	space, _ := filepath.join({dir, string(hex.encode(id[:], context.temp_allocator))}, context.temp_allocator)
	rows := log_of_segments(t, space)
	full, end := rows_held(t, space)
	if !testing.expectf(t, full == rows, "%d of %d rows held, with descriptors to spare", full, rows) {
		return
	}

	limit: posix.rlimit
	testing.expect(t, posix.getrlimit(.NOFILE, &limit) == .OK)
	defer posix.setrlimit(.NOFILE, &limit)
	low := limit
	low.rlim_cur = min(limit.rlim_cur, 256)
	testing.expect(t, posix.setrlimit(.NOFILE, &low) == .OK)

	h: host.Host
	if !testing.expect(t, host.host_init(&h, {dir = dir, relay = true})) {
		return
	}
	defer host.host_destroy(&h)
	opened, refused := 0, 0
	for free in 0 ..< 16 {
		taken := descriptors_taken(t, free)
		s := host.space_open(&h, id)
		descriptors_given_back(taken)
		if s == nil {
			refused += 1
		} else {
			opened += 1
			had := rows_in(&s.node.store)
			testing.expectf(t, had == rows && !s.node.store.failed, "with %d descriptors free, the space opened holding %d of %d rows", free, had, rows)
			for o, i in h.spaces {
				if o == s {
					unordered_remove(&h.spaces, i)
					break
				}
			}
			host.space_close(s)
		}
		got, now := rows_held(t, space)
		testing.expectf(t, got == rows, "with %d descriptors free, %d of %d rows held after (opened: %v)", free, got, rows, s != nil)
		testing.expectf(t, now == end, "with %d descriptors free, the log was cut to %d of %d (opened: %v)", free, now, end, s != nil)
		if got != rows || now != end {
			return
		}
	}
	testing.expectf(t, opened > 0 && refused > 0, "opened %d times, refused %d", opened, refused)
}

@(private = "file")
descriptors_taken :: proc(t: ^testing.T, free: int) -> (taken: [dynamic]posix.FD) {
	taken = make([dynamic]posix.FD, context.temp_allocator)
	for {
		fd := posix.open("/dev/null", {.CLOEXEC})
		if fd < 0 {
			testing.expectf(t, posix.errno() == .EMFILE, "/dev/null could not be opened: %v", posix.errno())
			break
		}
		append(&taken, fd)
	}
	for _ in 0 ..< min(free, len(taken)) {
		posix.close(pop(&taken))
	}
	return
}

@(private = "file")
descriptors_given_back :: proc(taken: [dynamic]posix.FD) {
	for fd in taken {
		posix.close(fd)
	}
}

@(private = "file")
log_of_segments :: proc(t: ^testing.T, dir: string) -> (rows: int) {
	d: host.File_Disk
	testing.expect(t, host.file_disk_open(&d, dir))
	s: zsp.Store
	testing.expect(t, zsp.store_open(&s, host.file_disk(&d)))
	defer zsp.store_close(&s)
	body := make([]byte, zsp.SEGMENT / 64, context.temp_allocator)
	for n := u64(1); zsp.store_tail(&s) < 2 * zsp.SEGMENT + zsp.SEGMENT / 4; n += 1 {
		for &b, i in body {
			b = byte(n + u64(i))
		}
		place := make([]byte, 24, context.temp_allocator)
		zsp.put_u64(place, 1 << 32)
		zsp.put_u64(place[8:], 1)
		zsp.put_u64(place[16:], n)
		batch := []zsp.Cell {
			{row = {1 << 32, n}, slot = zsp.PLACE, kind = .Place, stamp = {2 * n, 0}, body = place},
			{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {2 * n + 1, 0}, body = body},
		}
		testing.expect(t, zsp.store_commit(&s, batch) == len(batch))
		rows += 1
	}
	testing.expect(t, zsp.store_sync(&s))
	return
}

@(private = "file")
rows_held :: proc(t: ^testing.T, dir: string) -> (rows: int, end: u64) {
	d: host.File_Disk
	testing.expect(t, host.file_disk_open(&d, dir))
	s: zsp.Store
	defer zsp.store_close(&s)
	opened := zsp.store_open(&s, host.file_disk(&d)) && !s.failed
	end, _ = s.disk.log_end(s.disk.data)
	if !opened {
		return -1, end
	}
	return rows_in(&s), end
}

@(private = "file")
rows_in :: proc(s: ^zsp.Store) -> (rows: int) {
	for n := u64(1); ; n += 1 {
		scan := zsp.row_scan(s, {1 << 32, n}, 16, 16)
		found := false
		for _ in zsp.row_next(s, &scan) {
			found = true
		}
		if !found {
			return
		}
		rows += 1
	}
}
