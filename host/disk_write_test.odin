package host

import "core:os"
import "core:testing"
import "../zsp"

// The writes the host's thread makes for the loop (disk_queue.odin), each held by a test's thread that makes them only
// when told: what is asked and not yet made.

@(private = "file", thread_local)
held: [dynamic]^Disk_Op

@(private = "file", thread_local)
waits: int

@(private = "file")
held_host :: proc(h: ^Host) {
	h.disk.hook = proc(h: ^Host, op: ^Disk_Op) {append(&held, op)}
	h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
		for op, i in held {
			if for_ == nil || op.file == for_ {
				held_do(h, i)
				return
			}
		}
	}
}

// Makes the write or fsync given, now, as the thread would; failed, if so asked, as a disk that could not.
@(private = "file")
held_do :: proc(h: ^Host, i: int, fail := false) {
	op := held[i]
	ordered_remove(&held, i)
	op.doomed ||= fail // as a disk that could not
	disk_do(&h.disk, op)
	disk_done(h, op)
	disk_advance(h)
}

@(private = "file")
held_end :: proc(h: ^Host, d: ^File_Disk) {
	disk := file_disk(d)
	disk.close(disk.data)
	for len(held) > 0 {
		held_do(h, 0)
	}
	disk_end(h)
	delete(held)
	held = nil
}

@(private = "file")
held_disk :: proc(t: ^testing.T, h: ^Host, d: ^File_Disk, dir: string) -> zsp.Disk {
	held_host(h)
	testing.expect(t, file_disk_open(d, dir))
	d.host = h
	return file_disk(d)
}

@(private = "file")
held_dir :: proc(t: ^testing.T, name: string) -> string {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, name, context.allocator)
	testing.expect(t, err == nil)
	return dir
}

// What the log and the pages were asked to write reads back as written while the host's thread has yet to make it,
// and after: the loop waits for none of it, and nothing read is what was there before.
@(test)
a_write_not_yet_made_reads_back_as_made :: proc(t: ^testing.T) {
	dir := held_dir(t, "zsp-held-*")
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	d: File_Disk
	disk := held_disk(t, &h, &d, file_in(dir, "a"))
	defer held_end(&h, &d)
	first := make([]byte, 3000)
	defer delete(first)
	for &b, i in first {
		b = byte(i * 7 + 1)
	}
	testing.expect(t, disk.log_write(disk.data, 0, first[:1000])) // made now, nothing being done of the file
	testing.expect(t, len(held) == 0)
	testing.expect(t, disk.log_sync_start(disk.data, 1)) // which is under way while what follows is asked
	testing.expect(t, disk.log_write(disk.data, 1000, first[1000:2000]))
	testing.expect(t, disk.log_write(disk.data, 2000, first[2000:]))
	writes := 0
	for op in held {
		writes += int(!op.sync)
	}
	testing.expect_value(t, writes, 2) // given at once, to be made in the order given, as the writer makes them
	back := make([]byte, 2000)
	defer delete(back)
	testing.expect(t, disk.log_read(disk.data, 500, back), "what is asked to be written and not yet is not read back")
	testing.expect(t, string(back) == string(first[500:2500]), "what is asked to be written reads back otherwise")
	held_do(&h, 0) // the fsync made, the writes not yet
	for &b in back {
		b = 0
	}
	testing.expect(t, disk.log_read(disk.data, 500, back) && string(back) == string(first[500:2500]))
	short := make([]byte, 3001)
	defer delete(short)
	testing.expect(t, !disk.log_read(disk.data, 0, short), "the log read past where anything was asked to be written")

	page := new(zsp.Page)
	page.level, page.count = 3, 9
	testing.expect(t, disk.page_take(disk.data, 7, page))
	got := disk.page(disk.data, 7)
	testing.expect(t, got != nil && got.level == 3 && got.count == 9, "a page asked to be written, not yet written, reads back otherwise")
	for len(held) > 0 {
		held_do(&h, 0)
	}
	testing.expect(t, disk.page_sync_start(disk.data, 5))
	for len(held) > 0 {
		held_do(&h, 0)
	}
	got = disk.page(disk.data, 7)
	testing.expect(t, got != nil && got.level == 3 && got.count == 9, "a page written reads back otherwise from the file")
	testing.expect(t, len(d.pages) == 0, "a page written is still held once the store's page sync is made")
}

// The log, gone on from one segment to the next, is written in the order asked: no write of the next is given before
// every write of the one before is, the writer making them in the order given. A process killed between would leave
// the next with what follows a gap, read back as though it followed on.
@(test)
a_log_is_written_in_order_across_segments :: proc(t: ^testing.T) {
	dir := held_dir(t, "zsp-order-*")
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	d: File_Disk
	disk := held_disk(t, &h, &d, file_in(dir, "a"))
	defer held_end(&h, &d)
	bytes := make([]byte, 100)
	defer delete(bytes)
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT - 400, bytes)) // made now
	testing.expect(t, disk.log_sync_start(disk.data, 10)) // under way
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT - 300, bytes)) // given, not yet made
	testing.expect(t, disk.log_sync_start(disk.data, 11)) // which waits for that write
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT - 200, bytes)) // and this for it, not to pass it
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, bytes)) // on in segment 1, neither made now nor given
	for op in held {
		testing.expect(t, op.file.segment != 2, "a write of the next segment is given before every write of the one before")
	}
	early, _ := os.read_entire_file(segment_path(&d, 1), context.temp_allocator)
	testing.expect(t, len(early) == 0, "a write of the next segment is made before every write of the one before")
	for len(held) > 0 {
		held_do(&h, 0)
	}
	// Each given once all before it was, and made in that order.
	data0, _ := os.read_entire_file(segment_path(&d, 0), context.temp_allocator)
	data1, _ := os.read_entire_file(segment_path(&d, 1), context.temp_allocator)
	testing.expectf(t, len(data0) == zsp.SEGMENT - 100 && len(data1) == 100, "the log was not written whole: %d and %d", len(data0), len(data1))
}

// Once a write of a file has failed, nothing more is made of it, nor of its disk: else the log would have a gap, which a
// process killed before the failure was seen to would leave to be read past.
@(test)
nothing_is_written_after_a_write_failed :: proc(t: ^testing.T) {
	dir := held_dir(t, "zsp-failed-*")
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	d: File_Disk
	disk := held_disk(t, &h, &d, file_in(dir, "a"))
	defer held_end(&h, &d)
	bytes := make([]byte, 100)
	defer delete(bytes)
	for &b in bytes {
		b = 0xaa
	}
	testing.expect(t, disk.log_write(disk.data, 0, bytes[:1])) // made now
	testing.expect(t, disk.log_sync_start(disk.data, 3)) // under way, so that what follows is the thread's
	testing.expect(t, disk.log_write(disk.data, 1, bytes))
	testing.expect(t, disk.log_write(disk.data, 101, bytes))
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, bytes))
	for op, i in held {
		if !op.sync {
			held_do(&h, i, fail = true) // the first of them
			break
		}
	}
	for len(held) > 0 {
		held_do(&h, 0)
	}
	for number in ([]u64{0, 1}) {
		data, _ := os.read_entire_file(segment_path(&d, number), context.temp_allocator)
		testing.expectf(t, len(data) == (1 if number == 0 else 0), "segment %d was written after a write before it failed: %d bytes", number, len(data))
	}
	testing.expect(t, !disk.log_write(disk.data, zsp.SEGMENT + 100, bytes) || len(held) > 0, "a write is made now of a disk a write of failed")
	testing.expect(t, !disk.log_sync(disk.data), "a sync is had after a write failed")
}

// What is asked to be written and not yet is held in memory WRITES_HELD at most: past it, the loop waits for the thread.
@(test)
writes_held_are_bounded :: proc(t: ^testing.T) {
	dir := held_dir(t, "zsp-bounded-*")
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	d: File_Disk
	disk := held_disk(t, &h, &d, file_in(dir, "a"))
	defer held_end(&h, &d)
	// A disk that makes nothing until the loop waits for it, as one others keep busy: the loop waits, rather than
	// holding more.
	waits = 0
	h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
		waits += 1
		for op, i in held {
			if for_ == nil || op.file == for_ {
				held_do(h, i)
				return
			}
		}
	}
	bytes := make([]byte, 64 << 10)
	defer delete(bytes)
	most := 0
	testing.expect(t, disk.log_write(disk.data, 0, bytes)) // made now
	testing.expect(t, disk.log_sync_start(disk.data, 3)) // under way, so that what follows is the thread's
	for at := len(bytes); at < 8 * WRITES_HELD; at += len(bytes) {
		testing.expect(t, disk.log_write(disk.data, u64(at), bytes))
		most = max(most, h.disk.held)
	}
	testing.expectf(t, most <= WRITES_HELD + len(bytes), "%d bytes held, asked to be written and not yet, beyond %d", most, WRITES_HELD)
	testing.expect(t, waits > 0, "the loop never waited for a disk that fell behind")
	testing.expect(t, WRITES_HELD <= 1 << 20, "more than 1 MiB may be held of writes not yet made")
}

// A write waits for the writes asked of its file before it, not for an fsync: one under way that takes long, as on a
// disk whose fsyncs do, does not hold every write asked meanwhile in memory, waiting for it. The fsync after them waits
// for all before it.
@(test)
writes_are_not_held_behind_an_fsync :: proc(t: ^testing.T) {
	dir := held_dir(t, "zsp-behind-*")
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	d: File_Disk
	disk := held_disk(t, &h, &d, file_in(dir, "a"))
	defer held_end(&h, &d)
	bytes := make([]byte, 100)
	defer delete(bytes)
	testing.expect(t, disk.log_write(disk.data, 0, bytes)) // made now, nothing being done of the file
	testing.expect(t, disk.log_sync_start(disk.data, 9)) // under way, not done
	testing.expect(t, disk.log_write(disk.data, 100, bytes))
	writes, syncs := 0, 0
	for op in held {
		writes += int(!op.sync)
		syncs += int(op.sync && op.file.file != nil)
	}
	testing.expectf(t, syncs == 1 && writes == 1, "a write asked while an fsync of its file is under way waits for it: %d writes and %d fsyncs given", writes, syncs)
	// And an fsync asked after it waits for it.
	testing.expect(t, disk.log_sync_start(disk.data, 10))
	n := 0
	for op in held {
		n += int(op.sync && op.file.file != nil)
	}
	testing.expect_value(t, n, 1)
}
