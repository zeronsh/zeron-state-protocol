package host

import "core:crypto"
import "core:encoding/hex"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../tests/testlog"

import "../zsp"

_ :: mem

@(test)
hold_one_node_to_a_store :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	a, b: Host
	resumed: bool
	{
		heard: testlog.Quiet
		defer testlog.destroy(&heard)
		context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)

		if !testing.expect(t, host_init(&a, {dir = dir, full = true}), "the first node does not start") {
			return
		}
		key, _ := read_file(file_in(dir, "device.key"), context.temp_allocator)
		second := host_init(&b, {dir = dir, full = true})
		if second {
			host_destroy(&b)
		}
		testing.expect(t, !second, "a second node starts on a store in use")
		testing.expect(t, testlog.heard(&heard, "in use by another process"), "and is not told it is in use")
		if lock, held := dir_hold(dir); held {
			dir_unlock(lock)
			testing.expect(t, false, "the directory is held twice")
		}
		other, _ := os.make_directory_temp(base, "zsp-hold-*", context.temp_allocator)
		defer os.remove_all(other)
		if lock, held := dir_hold(other); testing.expect(t, held) {
			_, made := device_secret(other)
			testing.expect(t, !made, "a device's key is made in a directory another holds, who may be making it")
			testing.expect(t, !os.exists(file_in(other, "device.key")))
			dir_unlock(lock)
		}
		_, made := device_secret(other)
		testing.expect(t, made && os.exists(file_in(other, "device.key")), "nor once it is let go of")
		kept, _ := read_file(file_in(dir, "device.key"), context.temp_allocator)
		testing.expect(t, string(kept) == string(key), "the device's key was changed")

		host_destroy(&a)
		since := len(heard.said)
		resumed = host_init(&b, {dir = dir, full = true})
		testing.expectf(t, resumed, "the store is not let go of when its node is done: %v", heard.said[since:])
	}
	if resumed {
		host_destroy(&b)
	}
}

@(test)
hold_a_space_while_open :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)

	h: Host
	if !testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true})) {
		return
	}
	defer host_destroy(&h)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sdir := file_in(dir, string(hex.encode(space[:], context.temp_allocator)))
	other, held := dir_hold(sdir)
	testing.expect(t, held)
	s := space_open(&h, space)
	testing.expect(t, s == nil, "a space is opened in a directory another holds")
	testing.expect(t, testlog.heard(&heard, "in use by another process"))
	if held {
		dir_unlock(other)
	}
	since := len(heard.said)
	s = space_open(&h, space)
	if !testing.expectf(t, s != nil, "a space is kept from its directory by its own try before: %v", heard.said[since:]) {
		return
	}
	if _, again := dir_hold(sdir); again {
		testing.expect(t, false, "a space's directory is not held while it is open")
	}
	for x, i in h.spaces {
		if x == s {
			unordered_remove(&h.spaces, i)
			break
		}
	}
	space_close(s)
	since = len(heard.said)
	if lock, free := dir_hold(sdir); testing.expectf(t, free, "a space's directory is held once it is closed: %v", heard.said[since:]) {
		dir_unlock(lock)
	}
}

@(test)
hold_let_go_whoever_else_has_it :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	lock, held, _ := dir_try(dir)
	if !testing.expectf(t, held == .Held, "not held: %v", held) {
		return
	}
	other, had := opening_for_test(lock)
	testing.expect(t, had, "the lock file's opening could not be had again")
	dir_unlock(lock)
	again, free, _ := dir_try(dir)
	testing.expectf(t, free == .Held, "a directory let go of is held still, while another has its lock file's opening: %v", free)
	if free == .Held {
		dir_unlock(again)
	}
	if had {
		opening_close_for_test(other)
	}
	start, starting := dir_starting(dir)
	if !testing.expect(t, starting) {
		return
	}
	other, had = opening_for_test(start)
	testing.expect(t, had, "the start's lock file's opening could not be had again")
	dir_started(start)
	testing.expect(t, start_free_for_test(dir), "a node's start let go of is held still, while another has its lock file's opening")
	if had {
		opening_close_for_test(other)
	}
}

@(test)
hold_refuses_what_other_machines_share :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		for magic in ([]u32{0x6969, 0xff534d42, 0xfe534d42, 0x517b, 0x01021997, 0x00c36400}) {
			remote, _ := remote_magic(magic)
			testing.expectf(t, remote, "%x is taken for a disk of this machine's own", magic)
		}
		for magic in ([]u32{0xef53, 0x58465342, 0x9123683e, 0x01021994, 0x794c7630, 0x65735546}) {
			remote, _ := remote_magic(magic)
			testing.expectf(t, !remote, "%x is taken for a file system other machines share", magic)
		}
	}
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	lock, held, _ := dir_try(dir)
	testing.expect(t, held == .Held, "a directory of this machine's own is refused")
	if held == .Held {
		dir_unlock(lock)
	}
	when ODIN_OS == .Windows {
		if len(dir) > 2 && dir[1] == ':' {
			share := strings.concatenate({`\\localhost\`, dir[:1], `$`, dir[2:]}, context.temp_allocator)
			testing.expectf(t, os.is_dir(share), "%s cannot be reached", share)
			_, through, _ := dir_try(share)
			testing.expectf(t, through == .Remote, "%s is taken for a disk of this machine's own: %v", share, through)
		}
	}
}

@(test)
hold_where_the_system_takes_it :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	sep := "\\" if ODIN_OS == .Windows else "/"
	roundabout := strings.concatenate({dir, sep, "none", sep, "..", sep, "there"}, context.temp_allocator)
	lock, held, _ := dir_try(roundabout)
	testing.expectf(t, held == .Held, "%s is not held: %v", roundabout, held)
	if held == .Held {
		dir_unlock(lock)
	}
	testing.expect(t, os.exists(file_in(file_in(dir, "there"), LOCK_FILE)), "the directory is not held where its path leads")
	testing.expect(t, !os.exists(file_in(dir, "none")), "a directory its path only passes through was made")
	start, starting := dir_starting(strings.concatenate({dir, sep, "gone", sep, "..", sep, "starting"}, context.temp_allocator))
	testing.expect(t, starting)
	if starting {
		dir_started(start)
	}
	testing.expect(t, os.exists(file_in(file_in(dir, "starting"), START_FILE)) && !os.exists(file_in(dir, "gone")))
}

@(test)
hold_start_against_another_thread :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	first, ok := dir_starting(dir)
	if !testing.expect(t, ok) {
		return
	}
	Second :: struct {
		dir:  string,
		done: bool,
	}
	second := Second{dir = dir}
	waiter := thread.create_and_start_with_poly_data(&second, proc(s: ^Second) {
		if lock, held := dir_starting(s.dir); held {
			sync.atomic_store(&s.done, true)
			dir_started(lock)
		}
	})
	time.sleep(200 * time.Millisecond)
	testing.expect(t, !sync.atomic_load(&second.done), "another thread started while this one was starting")
	dir_started(first)
	thread.join(waiter)
	thread.destroy(waiter)
	testing.expect(t, sync.atomic_load(&second.done), "the other thread never started")
}

@(test)
hold_no_path :: proc(t: ^testing.T) {
	_, found := dir_real("")
	testing.expect(t, !found, "an empty path is taken for a directory")
	lock, held, _ := dir_try("")
	if held == .Held {
		dir_unlock(lock)
	}
	testing.expectf(t, held == .Failed, "an empty path is held: %v", held)
	starting: bool
	{
		quieted: testlog.Quiet
		context.logger = testlog.quiet(t, &quieted, .Code_Under_Test)
		_, starting = dir_starting("")
	}
	testing.expect(t, !starting, "a node is started where the process happens to be")
}

@(test)
hold_exactly_where_the_system_takes_it :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		inner := file_in(file_in(dir, "deep"), "inner")
		testing.expect(t, os.make_directory_all(inner) == nil)
		testing.expect(t, os.symlink(inner, file_in(dir, "link")) == nil)
		lock, held, _ := dir_try(strings.concatenate({dir, "/gone/../link/../past"}, context.temp_allocator))
		testing.expectf(t, held == .Held, "not held: %v", held)
		if held == .Held {
			dir_unlock(lock)
		}
		testing.expect(t, os.exists(file_in(file_in(file_in(dir, "deep"), "past"), LOCK_FILE)), "not held where the link leads")
		testing.expect(t, !os.exists(file_in(dir, "past")) && !os.exists(file_in(dir, "gone")), "held where the link is")
	}
}

@(test)
hold_start_never_a_link :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	elsewhere := file_in(dir, "elsewhere")
	testing.expect(t, os.write_entire_file(elsewhere, nil) == nil)
	linked := link_for_test(elsewhere, file_in(dir, START_FILE))
	when ODIN_OS == .Windows {
		if !linked && os.get_env("CI", context.temp_allocator) == "" {
			return
		}
	}
	if !testing.expect(t, linked, "no link could be made") {
		return
	}
	lock: File_Lock
	starting: bool
	{
		quieted: testlog.Quiet
		context.logger = testlog.quiet(t, &quieted, .Code_Under_Test)
		lock, starting = dir_starting(dir)
	}
	if starting {
		dir_started(lock)
	}
	testing.expect(t, !starting, "a link was followed to wherever it leads")
}

@(test)
hold_read_only_lock_file :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, LOCK_FILE)
	testing.expect(t, os.write_entire_file(path, nil) == nil)
	if !testing.expect(t, read_only_for_test(path), "the lock file could not be made read-only") {
		return
	}
	lock, held, _ := dir_try(dir)
	testing.expectf(t, held == .Held, "a read-only lock file is not held: %v", held)
	if held != .Held {
		return
	}
	testing.expect(t, writable_for_test(path), "the lock file is not its owner's to write")
	_, again, _ := dir_try(dir)
	testing.expectf(t, again == .In_Use, "a lock file made read-only is held twice: %v", again)
	dir_unlock(lock)
}

@(test)
hold_lock_file_no_file :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-hold-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	path := file_in(dir, LOCK_FILE)
	testing.expect(t, os.make_directory(path) == nil)
	defer not_read_only_for_test(path)
	if !testing.expect(t, read_only_for_test(path), "the directory could not be made read-only") {
		return
	}
	lock, held, _ := dir_try(dir)
	if held == .Held {
		dir_unlock(lock)
	}
	testing.expectf(t, held == .Failed, "a directory is held as a lock file: %v", held)
	testing.expect(t, read_only_still_for_test(path), "what is no lock file was changed")
}

@(test)
a_space_that_fails_to_open_lets_go_of_its_store :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	} else {
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zsp-unopened-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		space: zsp.Key32
		space[0] = 7
		h: Host
		testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true}))
		defer host_destroy(&h)
		sp := space_open(&h, space)
		testing.expect(t, sp != nil)
		if sp == nil {
			return
		}
		body := [4]byte{1, 2, 3, 4}
		zsp.store_commit(&sp.node.store, {{row = {1 << 32, 1}, slot = 16, kind = .Value, stamp = {zsp.node_stamp(&sp.node).time, 0}, body = body[:]}})
		testing.expect(t, zsp.store_sync(&sp.node.store))
		at := strings.clone(sp.dir, context.temp_allocator)
		for x, i in h.spaces {
			if x == sp {
				ordered_remove(&h.spaces, i)
				break
			}
		}
		space_close(sp)
		segment := file_in(at, "00000000.log")
		testing.expect(t, os.chmod(segment, {.Read_User}) == nil)
		defer os.chmod(segment, {.Read_User, .Write_User})
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		{
			context.allocator = mem.tracking_allocator(&track)
			testing.expect(t, space_open(&h, space) == nil, "a space opened on a log it cannot make durable")
		}
		left := 0
		for _, entry in track.allocation_map {
			left += entry.size
		}
		testing.expectf(t, len(track.allocation_map) == 0, "a space that failed to open left %d allocations, %d bytes", len(track.allocation_map), left)
	}
}
