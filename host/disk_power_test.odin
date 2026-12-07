package host

import "core:crypto"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "../tests/sweep"
import "../tests/testlog"
import "../zsp"

// Power lost at any point of what a host asked of its files, with real files and the host's own File_Disk: the host's
// thread is a test's here (Disk_Queue.hook), which makes each fsync it was given whenever it likes, of whichever file,
// and notes what each made durable, as it notes each write the loop makes (Disk_Queue.noted), and each file it makes,
// opens to write or removes (Disk_Queue.named). Power going leaves, of each file, the writes and cuts an fsync of it
// made since made durable, and of the rest whatever the disk got to, each perhaps torn or not made; and of each name,
// the files made and removed by it as far as the last a sync of its directory made durable, and of those after it as
// many as the disk got to, in order. A store opened on that has every commit the store counted as synced, and reads
// back each as it was written.
//
// A sync is taken to make durable only what it does where it is as strong as SPEC asks (SYNCED): made by file_durable,
// dir_durable or dir_removed_durable, as their hook tells (durable_hook), on macOS by F_FULLFSYNC. One made otherwise,
// as by os.sync, or by a plain fsync on macOS, keeps nothing here, as it keeps nothing through a loss of power there.
// A name is kept by a sync of its directory made after it was made or removed; on Windows, a file made by its own
// flush too (see dir_durable). And whenever the store counts a sync as done, every segment removed before it was asked
// is kept removed: a sync of the directory made before the removal, or none, fails the test there and then.
//
// And the process killed outright, as it may be at any point too, without power going: what it wrote is there, durable
// or not, and a host opens on it and goes on, until power goes later. What it replays from a log it did not make
// durable, it must, before it counts on it.

@(private = "file")
Noted_Kind :: enum u8 {
	Write,
	Cut, // cut short there
	Made, // the file made, by its name
	Removed,
	Saved, // a save of the store's keys asked (Node_Host.keep), durable once found made
}

@(private = "file")
Noted :: struct {
	path:    string,
	gen:     int, // which of the files that had the name: one more for each made
	kind:    Noted_Kind,
	at:      i64,
	bytes:   []byte,
	durable: bool,
}

// What a file the loop opened is: its name, and which of the files that had it.
@(private = "file")
Power_File :: struct {
	path: string,
	gen:  int,
}

@(private = "file")
Power :: struct {
	given:    [dynamic]^Disk_Op, // fsyncs given the test's thread, not yet made
	noted:    [dynamic]Noted, // in the order made
	files:    map[^os.File]Power_File, // what the loop opened to write is of
	gens:     map[string]int, // the last made of each name
	dir:      string, // owned: the store's directory's name, which is the same in every life, though where it is is not
	inner:    zsp.Disk, // the store's own, under what the test sees of it (power_wrap)
	asked:    map[u64]int, // by token, how much was noted as that sync was asked
	on:       bool, // a test on this thread is looking, at what durable_hook tells
	dead:     bool, // of a host killed: what it does as it is let go of is nobody's
	syncs:    int, // made, as strong as they should be
	dirs:     int, // of the store's directory, of them
	failing:  bool, // a write or fsync fails now and then: not as a space opens (power_open)
	opening:  bool, // a space is being opened
	twice:    int, // made of a file let go of meanwhile, and so closed only after
	under:    int, // writes given while an fsync of their file was, and not yet made
	removals: int, // segments removed, found kept removed as a sync the store counted on was done
	saves:    int, // keys saved, found kept as a sync the store counted on was done
	t:        ^testing.T,
	seed:     u64,
}

@(private = "file", thread_local)
power: Power // each test's own, as tests run beside each other

@(private = "file")
power_of :: proc(f: ^os.File) -> Power_File {
	path := filepath.base(os.name(f))
	if pf, known := power.files[f]; known && pf.path == path {
		return pf
	}
	// Opened where the host was not told, as by a disk opened before it is the host's: perhaps at the address of one
	// closed since, which it was told of.
	return {path, power.gens[path] or_else 0}
}

@(private = "file")
power_note :: proc(h: ^Host, f: ^os.File, at: i64, bytes: []byte, truncated: bool) {
	if !power.dead {
		pf := power_of(f)
		append(&power.noted, Noted{strings.clone(pf.path), pf.gen, .Cut if truncated else .Write, at, slice.clone(bytes), false})
	}
}

@(private = "file")
power_named :: proc(h: ^Host, f: ^os.File, path: string, made: bool) {
	if power.dead {
		return
	}
	name := filepath.base(path)
	if f == nil {
		append(&power.noted, Noted{path = strings.clone(name), gen = power.gens[name] or_else 0, kind = .Removed})
		return
	}
	if made {
		if name not_in power.gens {
			power.gens[strings.clone(name)] = 0
		}
		power.gens[name] += 1
		append(&power.noted, Noted{path = strings.clone(name), gen = power.gens[name], kind = .Made})
	}
	if was, known := power.files[f]; known {
		delete(was.path) // a file closed, whose handle's address this one has now
	}
	power.files[f] = {strings.clone(name), power.gens[name] or_else 0}
}

// What a sync made, as the hook tells of it: on whatever thread, but only this test's thread's are this test's.
@(private)
power_seen :: proc(s: Durable_Sync) {
	if !power.on || power.dead || s.how != SYNCED {
		return
	}
	if s.file != nil {
		pf := power_of(s.file)
		for &w in power.noted {
			if w.path == pf.path && w.gen == pf.gen && (w.kind == .Write || w.kind == .Cut || (ODIN_OS == .Windows && w.kind == .Made)) {
				w.durable = true
			}
		}
		power.syncs += 1
	} else if s.dir != "" && filepath.base(s.dir) == power.dir {
		for &w in power.noted {
			if w.kind == .Made || w.kind == .Removed {
				w.durable = true
			}
		}
		power.syncs += 1
		power.dirs += 1
	}
}

// The store counts on a sync begun when as much was noted as `upto`, or made now: every segment removed before it was
// asked is kept removed. Not of a host killed, whose syncs as it is let go of never happened.
@(private = "file")
power_check :: proc(upto: int) {
	if power.dead {
		return
	}
	for w in power.noted[:upto] {
		#partial switch w.kind {
		case .Removed:
			if !w.durable {
				testing.expectf(power.t, false, "seed %d: %s, removed before a sync the store counts on was asked, may come back", power.seed, w.path)
				return
			}
			power.removals += 1
		case .Saved:
			if !w.durable {
				testing.expectf(power.t, false, "seed %d: keys saved before a sync the store counts on was asked, not yet kept", power.seed)
				return
			}
			power.saves += 1
		}
	}
}

// The store's keys saved, as the host saves keys a node learns (Host.save, after the roster): the space's own keyring, as
// the node keeps it, sealed under a nonce drawn anew each time, so that each save differs and each sync the store counts
// on is seen to come after what was saved before it was asked (power_check). A keyring, and not bytes of no meaning: a
// space opens only on keys that are sound, and refuses whatever else it finds (space_open). Kept as the call returns, as
// save keeps them, if they are there then: written, synced, renamed and their name synced.
@(private = "file")
power_keep :: proc(sp: ^Space) {
	keys := zsp.keyring_save(&sp.keys)
	append(&power.noted, Noted{path = strings.clone("keys"), kind = .Saved})
	at := len(power.noted) - 1
	saved := file_disk_make(&sp.disk) && save(file_in(sp.dir, "keys"), keys)
	kept, read := read_file(file_in(sp.dir, "keys"), context.temp_allocator)
	power.noted[at].durable = saved && read && string(kept) == string(keys)
}

// What the store asks of its disk, seen: as each sync is asked, and each made at once is had.
@(private = "file")
power_wrap :: proc(sp: ^Space) {
	if sp == nil {
		return
	}
	delete(power.dir)
	power.dir = strings.clone(filepath.base(sp.dir))
	st := &sp.node.store
	power.inner = st.disk
	st.disk.log_sync_start = proc(data: rawptr, token: u64) -> bool {
		power.asked[token] = len(power.noted)
		return power.inner.log_sync_start(data, token)
	}
	st.disk.page_sync_start = proc(data: rawptr, token: u64) -> bool {
		power.asked[token] = len(power.noted)
		return power.inner.page_sync_start(data, token)
	}
	st.disk.log_sync = proc(data: rawptr) -> bool {
		upto := len(power.noted)
		ok := power.inner.log_sync(data)
		if ok {
			power_check(upto)
		}
		return ok
	}
	st.disk.page_sync = proc(data: rawptr) -> bool {
		upto := len(power.noted)
		ok := power.inner.page_sync(data)
		if ok {
			power_check(upto)
		}
		return ok
	}
}

// Hands the stores what the disk said, as disk_collect does: each sync said done seen first.
@(private = "file")
power_collect :: proc(h: ^Host) {
	disk_advance(h)
	for a in h.disk.answers {
		if upto, asked := power.asked[a.token]; asked {
			if a.ok {
				power_check(upto)
			}
			delete_key(&power.asked, a.token)
		}
	}
	disk_collect(h)
}

@(private = "file")
power_give :: proc(h: ^Host, op: ^Disk_Op) {
	if !op.sync {
		for o in power.given {
			if o.sync && o.file == op.file {
				power.under += 1
				break
			}
		}
	}
	append(&power.given, op)
}

// Makes the fsync given, as the thread would, now.
@(private = "file")
power_do :: proc(h: ^Host, i: int) {
	op := power.given[i]
	unordered_remove(&power.given, i)
	power.twice += int(op.file.closing && !power.dead) // let go of before its fsync was made
	if power.failing && !power.dead && !power.opening && rand.int_max(12) == 0 {
		op.ok = false // as a disk that could not, which made nothing durable
		disk_done(h, op)
		return
	}
	disk_do(h, op) // which says what it made durable, if anything, as it is made (power_seen)
	disk_done(h, op)
}

// A space opened, and nothing it writes or syncs as it opens failed: what it writes then, as a checkpoint it makes as it
// opens, was the loop's to write before the thread wrote the log, and no failure was ever drawn of it. A space whose disk
// fails as it opens does not open, which is not what is looked at here (see a_write_the_thread_could_not_make_fails_the_store).
@(private = "file")
power_open :: proc(h: ^Host, space: zsp.Key32) -> ^Space {
	power.opening = true
	defer power.opening = false
	return space_open(h, space)
}

@(private = "file")
power_hooks :: proc(h: ^Host) {
	h.disk.hook = power_give
	h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
		// What is waited for, if anything is, and nothing else: so that whatever else was asked may still be undone.
		for op, i in power.given {
			if op.file == for_ {
				power_do(h, i)
				return
			}
		}
		if len(power.given) > 0 {
			power_do(h, rand.int_max(len(power.given)))
		}
	}
	h.disk.noted = power_note
	h.disk.named = power_named
	durable_look()
	power.on = true
}

// Where the log of a store left in a directory is found to end, as it is replayed: on a copy of its own, opened by
// nothing else, before a store opened on it writes anything. 0 if it does not open. What it syncs is no sync of the
// store's: power_seen is told nothing of it.
@(private = "file")
power_replays :: proc(dir, probe: string) -> (end: u64) {
	os.remove_all(probe)
	defer os.remove_all(probe)
	power_kill(dir, probe)
	was := power.dead
	power.dead = true
	defer power.dead = was
	d: File_Disk
	if !file_disk_open(&d, probe) {
		return 0
	}
	s: zsp.Store
	defer zsp.store_close(&s)
	if zsp.store_open(&s, file_disk(&d)) {
		end = zsp.store_tail(&s)
	}
	return
}

// The files of the log and the pages as power lost would leave them, the rest as they are, in a directory of their own.
@(private = "file")
power_image :: proc(dir, into: string) {
	os.make_directory_all(into)
	noted := make(map[string]bool, context.temp_allocator)
	for w in power.noted {
		if w.kind != .Saved { // a save's file is kept by the save, as it is: its name and all
			noted[w.path] = true
		}
	}
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for f in files {
		if f.type != .Directory && f.name not_in noted {
			data, _ := os.read_entire_file(f.fullpath, context.temp_allocator)
			_ = os.write_entire_file(file_in(into, f.name), data)
		}
	}
	paths, _ := slice.map_keys(noted, context.temp_allocator)
	slice.sort(paths) // in an order of their own, as each draws
	for path in paths {
		// What the name came to: the files made and removed by it, as far as the last made durable, and of those after
		// as many as the disk got to, in order, a name being made only where none is. With none, the file there before
		// any was noted, if any was.
		events := make([dynamic]Noted, context.temp_allocator)
		for w in power.noted {
			if w.path == path && (w.kind == .Made || w.kind == .Removed) {
				append(&events, w)
			}
		}
		kept := 0
		for e, i in events {
			if e.durable {
				kept = i + 1
			}
		}
		happened := kept + rand.int_max(len(events) - kept + 1)
		gen := 0
		switch {
		case happened > 0 && events[happened - 1].kind == .Removed:
			continue
		case happened > 0:
			gen = events[happened - 1].gen
		case len(events) > 0 && events[0].kind == .Made:
			continue // not yet made
		}
		image: [dynamic]byte
		defer delete(image)
		for w in power.noted {
			if w.path != path || w.gen != gen || (w.kind != .Write && w.kind != .Cut) {
				continue
			}
			if w.kind == .Cut {
				if w.durable || rand.int_max(2) == 0 {
					resize(&image, min(len(image), int(w.at)))
				}
				continue
			}
			n := len(w.bytes)
			if !w.durable {
				switch rand.int_max(3) {
				case 0:
					n = 0
				case 1:
					n = rand.int_max(n + 1)
				}
			}
			if int(w.at) + n > len(image) {
				resize(&image, int(w.at) + n)
			}
			copy(image[w.at:], w.bytes[:n])
		}
		_ = os.write_entire_file(file_in(into, path), image[:])
	}
}

// The process killed: every file as it is, in the system's keeping, in a directory of its own, and what was noted of
// them noted of their copies, which have their names. What was not yet made of the fsyncs given never will be.
@(private = "file")
power_kill :: proc(dir, into: string) {
	os.make_directory_all(into)
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for f in files {
		if f.type != .Directory {
			data, _ := os.read_entire_file(f.fullpath, context.temp_allocator)
			_ = os.write_entire_file(file_in(into, f.name), data)
		}
	}
}

@(private = "file")
power_reset :: proc() {
	for w in power.noted {
		delete(w.path)
		delete(w.bytes)
	}
	delete(power.noted)
	delete(power.given)
	for _, pf in power.files {
		delete(pf.path)
	}
	delete(power.files)
	for name in power.gens {
		delete(name)
	}
	delete(power.gens)
	delete(power.asked)
	delete(power.dir)
	power = {}
}

@(private = "file")
power_body :: proc(stamp: u64, size: int) -> []byte {
	b := make([]byte, size, context.temp_allocator)
	for &x, i in b {
		x = byte(stamp * 31 + u64(i) * 7)
	}
	return b
}

// Lets go of a host killed: what it does as it is let go of, closing its spaces, is not noted, as it never happened.
@(private = "file")
power_bury :: proc(h: ^Host) {
	power.dead = true
	for len(power.given) > 0 {
		power_do(h, 0)
	}
	host_destroy(h)
	power.dead = false
	clear(&power.given)
}

// As many runs as small segments let it be quick at; with full-sized ones, fewer, for it notes every byte written: but
// enough that a store fails among them, which 16 were not once no fsync was asked of a segment as it was let go of.
when zsp.SEGMENT <= 1 << 20 {
	@(private = "file")
	POWER_RUNS :: 300
} else {
	@(private = "file")
	POWER_RUNS :: 24
}

@(test)
power_cuts_lose_nothing_the_host_counted_on :: proc(t: ^testing.T) {
	SEEDS :: #config(ZSP_HOST_POWER_SEEDS, POWER_RUNS)
	c := power_runs(t, #config(ZSP_HOST_POWER_FIRST, 0), SEEDS)
	if t.error_count == 0 && SEEDS > 1 { // one seed, run again on its own, need not cover everything
		testing.expectf(t, c.kills > 0 && c.rolled > 0 && c.twice > 0 && c.syncs > 0 && c.dirs > 0 && c.removals > 0 && c.saves > 0 && c.live_reads > 0 && c.failures > 0 && c.closes > 0 && c.under > 0 && c.ahead > 0 && c.zeros > 0, "killed %d times, %d with a segment gone on from not yet durable; fsyncs of a file let go of meanwhile %d, %d made, %d of them of the store's directory; %d segments removed found kept removed as a sync was counted on; %d keys saved found kept so; %d values read back live; %d stores failed; %d spaces closed and opened again; %d writes given under an fsync of their file; %d stores opened beside a segment made ahead with nothing in it; %d powered off once the log went on to segment 1, nothing yet synced", c.kills, c.rolled, c.twice, c.syncs, c.dirs, c.removals, c.saves, c.live_reads, c.failures, c.closes, c.under, c.ahead, c.zeros)
	}
}

// A seed runs as it always has, whatever directories are there besides: as when this runs in another process at once,
// as tests may, whose directories, had the seed's own generator named them, would have been named the same, so that one
// or the other had to draw again, and go on otherwise from there. A seed's course is then its own: one that failed fails
// again, and what a run covers it covers however many run beside it.
@(test)
a_power_run_is_its_seeds_alone :: proc(t: ^testing.T) {
	RUNS :: 2
	alone := power_runs(t, 0, RUNS, false)
	base, _ := os.temp_directory(context.temp_allocator)
	made: [RUNS]string
	for seed in 0 ..< u64(RUNS) {
		// What the seed's generator would name first, made already.
		state := rand.create(seed + 9100)
		context.random_generator = rand.default_random_generator(&state)
		made[seed], _ = os.make_directory_temp(base, "zsp-power-*", context.allocator)
	}
	defer for m in made {
		os.remove_all(m)
		delete(m)
	}
	beside := power_runs(t, 0, RUNS, false)
	testing.expectf(t, beside == alone, "seeds ran otherwise beside directories their generator would have named: %v, not %v", beside, alone)
}

@(private = "file")
Power_Counts :: struct {
	kills, rolled, twice, syncs, dirs, removals, saves, live_reads, failures, closes, under, ahead, zeros: int,
}

// Now and then, a segment with nothing in it beyond the last there, as one made ahead and left by some life before:
// which is no part of the log either, and which the log may go on in once it gets there.
@(private = "file")
power_extra :: proc(dir: string) {
	if rand.int_max(4) != 0 {
		return
	}
	last := u64(0)
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for f in files {
		if number, ok := segment_number(f.name); ok {
			last = max(last, number)
		}
	}
	d := File_Disk{dir = dir}
	_ = os.write_entire_file(segment_path(&d, last + 1 + u64(rand.int_max(3))), []byte{})
}

// Whether a store's directory holds a segment with nothing in it, as one made ahead of the log, and left so: which the
// store opened on it takes for none.
@(private = "file")
power_ahead :: proc(dir: string) -> bool {
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for f in files {
		if _, ok := segment_number(f.name); ok && f.size == 0 {
			return true
		}
	}
	return false
}

// Runs the seeds from first on, and says what they came to. A seed that fails is said as the one command that reruns it
// alone: by ZSP_HOST_POWER_FIRST where the seeds are those defined, by the test's name where they are its own.
@(private = "file")
power_runs :: proc(t: ^testing.T, first, runs: u64, defined := true, loc := #caller_location) -> Power_Counts {
	kills, twice, syncs, dirs, removals, saves, rolled, live_reads, failures, closes, under, ahead, zeros := 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
	// What the host says of a disk failing, as here it is made to, is meant: only what the test says is passed on.
	q: testlog.Quiet
	defer testlog.destroy(&q)
	// Kept, a seed's, so that a failure it explains is said with it.
	context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true)
	for seed in first ..< first + runs {
		testlog.forget(&q)
		sweep_seed(t, defined ? "ZSP_HOST_POWER_FIRST" : "", defined ? "ZSP_HOST_POWER_SEEDS" : "", seed, loc)
		// What a seed read back, as each segment and file it reads whole, let go of with it: else the run holds every
		// seed's, some 2.5 MB each, and the thousands the sweep runs come to more than the machine has.
		testing.expectf(t, sweep.temp_held() < 1 << 20, "seed %d begins with %d bytes still held of those before it", seed, sweep.temp_held())
		defer free_all(context.temp_allocator)
		// Named by the test's generator, not the seed's: see a_power_run_is_its_seeds_alone.
		base, _ := os.temp_directory(context.temp_allocator)
		root, err := os.make_directory_temp(base, "zsp-power-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(root)
		defer os.remove_all(root)
		state := rand.create(seed + 9100)
		context.random_generator = rand.default_random_generator(&state)
		_ = rand.uint64() // the draw naming it took when the seed's generator named it, so that each seed runs as it did
		space: zsp.Key32
		crypto.rand_bytes(space[:])
		h := new(Host)
		defer free(h)
		dir := file_in(root, "a")
		power_hooks(h)
		power.t, power.seed = t, seed
		testing.expect(t, host_init(h, {dir = dir, full = true, no_local = true}))
		power_hooks(h)
		sp := power_open(h, space)
		power_wrap(sp)
		space_dir := strings.clone(sp.dir)
		defer delete(space_dir)
		size := max(zsp.SEGMENT / 128, 64)
		ROWS :: 400
		stamp := u64(1)
		Wrote :: struct {
			stamp, end: u64,
		}
		wrote: map[u64][dynamic]Wrote
		defer {
			for _, w in wrote {
				delete(w)
			}
			delete(wrote)
		}
		// What any start before counted as synced, and so must be there whatever comes after.
		kept: map[u64]u64
		defer delete(kept)
		lives := 1 + rand.int_max(3)
		failing := rand.int_max(3) == 0 // and the disk fails an fsync now and then
		power.failing = failing
		// The thread slow, half the time, as on a disk whose fsyncs take long: so that what was asked of it is still
		// to be done while the store goes on, syncs what it must at once, rolls, closes and is cut short.
		slow := rand.int_max(2) == 0
		quick := false
		// Now and then, the log gone on from segment 0 to segment 1 before anything was synced, and power lost then and
		// there, with what was asked of the thread done as far as it got: segment 0, and its name, are kept as
		// the log goes on from it (log_write, segment_zero_kept), or else what segment 1 holds may be left without it,
		// which the store takes for damage, and does not open on. Not otherwise reached here, the log having been synced
		// long before power goes. Of the seed alone, not drawn, so that every other seed runs as it did.
		if seed % 8 == 3 {
			st := &sp.node.store
			lives, quick, power.failing = 1, true, false
			past := u64(rand.int_max(4) * size + 1) // how far into segment 1
			for i := 0; i < 4000 && zsp.store_tail(st) < zsp.SEGMENT + past; i += 1 {
				n := u64(rand.int_max(ROWS)) + 1
				c := zsp.Cell{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = power_body(stamp, size)}
				if zsp.store_commit(st, {c}) == 1 {
					if n not_in wrote {
						wrote[n] = {}
					}
					append(&wrote[n], Wrote{stamp, zsp.store_tail(st)})
				}
				stamp += 1
				zsp.store_flush(st)
			}
			// What was asked of the thread meanwhile, done as far as it got: segment 1 made, perhaps, and written to.
			for len(power.given) > 0 && rand.int_max(16) != 0 {
				power_do(h, rand.int_max(len(power.given)))
				disk_advance(h)
			}
			zeros += int(zsp.store_tail(st) > zsp.SEGMENT && st.synced == 0)
		}
		count :: proc(wrote: ^map[u64][dynamic]Wrote, kept: ^map[u64]u64, synced: u64) {
			for n, w in wrote {
				for x in w {
					if x.end <= synced {
						kept[n] = max(kept[n] or_else 0, x.stamp)
					}
				}
			}
		}
		life_loop: for life in 0 ..< lives {
			st := &sp.node.store
			steps := 0 if quick else 150 + rand.int_max(900)
			quick = false
			steps_loop: for step in 0 ..< steps {
				switch r := rand.int_max(100); {
				case r < 1:
					power_keep(sp)
				case r < 45:
					n := u64(rand.int_max(ROWS)) + 1
					c := zsp.Cell{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = power_body(stamp, size)}
					if zsp.store_commit(st, {c}) == 1 {
						if n not_in wrote {
							wrote[n] = {}
						}
						append(&wrote[n], Wrote{stamp, zsp.store_tail(st)})
					}
					stamp += 1
				case r < 55:
					zsp.store_flush(st)
				case r < 61:
					zsp.store_sync_start(st)
				case r < 63:
					// A sync asked, and the log going on from the segment it is of before anything more is written there;
					// then one that must be had at once.
					// Half the time, the log brought to just short of a segment's end first: so that it goes on from that
					// segment before anything more is written there, as from one being made durable.
					near := rand.int_max(2) == 0
					for i := 0; near && i < 400 && zsp.SEGMENT - zsp.store_tail(st) % zsp.SEGMENT > u64(2 * size + 256); i += 1 {
						n := u64(rand.int_max(ROWS)) + 1
						c := zsp.Cell{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = power_body(stamp, size)}
						if zsp.store_commit(st, {c}) == 1 {
							if n not_in wrote {
								wrote[n] = {}
							}
							append(&wrote[n], Wrote{stamp, zsp.store_tail(st)})
						}
						stamp += 1
						zsp.store_flush(st)
					}
					zsp.store_sync_start(st)
					for i := 0; i < 400 && len(sp.disk.rolled) == 0 && sp.disk.number == zsp.store_tail(st) / zsp.SEGMENT; i += 1 {
						n := u64(rand.int_max(ROWS)) + 1
						c := zsp.Cell{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = power_body(stamp, size)}
						if zsp.store_commit(st, {c}) == 1 {
							if n not_in wrote {
								wrote[n] = {}
							}
							append(&wrote[n], Wrote{stamp, zsp.store_tail(st)})
						}
						stamp += 1
					}
					zsp.store_flush(st)
					zsp.store_sync(st)
					if rand.int_max(4) == 0 {
						break steps_loop
					}
				case r < 70:
					zsp.store_checkpoint_start(st)
				case r < 73:
					// One that must be had at once, the last perhaps under way: as node_level, retaining or a roster asks;
					// and power lost, or the process killed, the moment it says so, as it may be.
					if rand.int_max(2) == 0 {
						zsp.store_sync(st)
					} else {
						zsp.store_checkpoint(st)
					}
					if rand.int_max(8) == 0 {
						break steps_loop // and so the life ends, killed or power lost
					}
				case r < 74:
					// The space let go of and opened again where it is, as a relay does one nobody is in: nothing of the
					// disk it let go of may be left to do once it has, for its directory is free for another.
					owner := sp.disk.id
					count(&wrote, &kept, st.synced) // what it counted on before it was let go of
					for x, i in h.spaces {
						if x == sp {
							ordered_remove(&h.spaces, i)
							break
						}
					}
					space_close(sp)
					closes += 1
					for x in h.disk.files {
						testing.expectf(t, x.owner != owner, "seed %d: a file of a disk closed is still the host's thread's", seed)
					}
					// What it was handed and never made durable may never have been written, as the host's thread writes
					// it, by a write that failed, which failed the sync it was let go of with: its commits stand as far as
					// the log is found to end again, as after a kill, and those past were never counted on.
					replayed := power_replays(space_dir, file_in(root, "probe"))
					for _, &w in wrote {
						#reverse for x, i in w {
							if x.end > replayed {
								ordered_remove(&w, i)
							}
						}
					}
					sp = power_open(h, space)
					power_wrap(sp)
					testing.expectf(t, sp != nil, "seed %d: the space opens again where it was; the host said:\n%s", seed, testlog.kept(&q) if sp == nil else "")
					if sp == nil {
						break life_loop
					}
					st = &sp.node.store
				case r < 92:
					if len(power.given) > 0 && (!slow || rand.int_max(8) == 0) {
						power_do(h, rand.int_max(len(power.given)))
					}
				case r < 96:
					// What the store reads back, now, of what it wrote.
					n := u64(rand.int_max(ROWS)) + 1
					scan := zsp.row_scan(st, {1 << 32, n}, 16, 16)
					for c in zsp.row_next(st, &scan) {
						if string(c.body) != string(power_body(c.stamp.time, size)) {
							testing.expectf(t, false, "seed %d: row %d's value of %d reads back otherwise, live", seed, n, c.stamp.time)
						}
						live_reads += 1
					}
				case:
					power_collect(h)
				}
				if step % 5 == 0 {
					power_collect(h)
					file_disk_settle(&sp.disk)
				}
				if st.failed {
					failures += 1
					// Nothing more is counted on: what it counted on before must be there. And a space whose storage
					// failed is let go of as any is, half the time here: nothing of its disk left to do once it has.
					count(&wrote, &kept, st.synced)
					if rand.int_max(2) == 0 {
						owner := sp.disk.id
						for x, i in h.spaces {
							if x == sp {
								ordered_remove(&h.spaces, i)
								break
							}
						}
						space_close(sp)
						closes += 1
						for x in h.disk.files {
							testing.expectf(t, x.owner != owner, "seed %d: a file of a failed disk closed is still the host's thread's", seed)
						}
						sp = nil
					}
					break life_loop
				}
			}
			if life == lives - 1 {
				break
			}
			// Killed, here and now, and started again on what it left: half the time just after the log has gone on from a
			// segment it has not yet made durable, which it may have to replay from.
			if rand.int_max(2) == 0 {
				for i := 0; i < 4000 && len(sp.disk.rolled) == 0; i += 1 {
					n := u64(rand.int_max(ROWS)) + 1
					c := zsp.Cell{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = power_body(stamp, size)}
					if zsp.store_commit(st, {c}) == 1 {
						if n not_in wrote {
							wrote[n] = {}
						}
						append(&wrote[n], Wrote{stamp, zsp.store_tail(st)}) // to be counted on once a later start syncs it
					}
					stamp += 1
					zsp.store_flush(st)
				}
				rolled += int(len(sp.disk.rolled) > 0)
			}
			count(&wrote, &kept, st.synced)
			kills += 1
			names := [3]string{"b", "c", "d"}
			next := file_in(root, names[life])
			power_kill(sp.dir, file_in(next, filepath.base(sp.dir)))
			for name in ([]string{"device.key"}) {
				data, _ := os.read_entire_file(file_in(dir, name), context.temp_allocator)
				_ = os.write_entire_file(file_in(next, name), data)
			}
			power_bury(h)
			ahead += int(power_ahead(file_in(next, filepath.base(space_dir))))
			power_extra(file_in(next, filepath.base(space_dir)))
			// Where it is found the log ends, as it is replayed: before anything the store opened on it writes there, as
			// it may at once (a checkpoint as it opens, and what it moves out of a segment for it).
			replayed := power_replays(file_in(next, filepath.base(space_dir)), file_in(root, "probe"))
			h^ = {}
			dir = next
			power_hooks(h)
			testing.expect(t, host_init(h, {dir = dir, full = true, no_local = true}))
			power_hooks(h)
			sp = power_open(h, space)
			power_wrap(sp)
			testing.expectf(t, sp != nil && !sp.node.failed, "seed %d: the space opens again after it was killed; the host said:\n%s", seed, testlog.kept(&q) if sp == nil || sp.node.failed else "")
			testing.expectf(t, sp == nil || zsp.store_tail(&sp.node.store) >= replayed, "seed %d: the store opened on the log found it to end at %d, before %d", seed, zsp.store_tail(&sp.node.store) if sp != nil else 0, replayed)
			if sp != nil {
				delete(space_dir)
				space_dir = strings.clone(sp.dir)
				if rand.int_max(2) == 0 {
					// What it replayed asked to be made durable, then a sync that must be had at once, at once.
					zsp.store_sync_start(&sp.node.store)
					if rand.int_max(4) != 0 {
						zsp.store_sync(&sp.node.store)
					} else {
						zsp.store_checkpoint(&sp.node.store)
					}
					quick = rand.int_max(2) == 0 // and power lost, or killed again, then and there
				}
			}
			if t.error_count > 0 || sp == nil {
				break
			}
			// What the killed one wrote and had not made durable is the new one's to count on once it has: its commits
			// stand, as far as it replayed them, at the same places in the log; those past where it found the log end
			// were lost with it, and were never counted on, though what it writes since may reach past where they ended.
			for _, &w in wrote {
				#reverse for x, i in w {
					if x.end > replayed {
						ordered_remove(&w, i)
					}
				}
			}
		}
		if sp != nil {
			count(&wrote, &kept, sp.node.store.synced)
		}
		twice += power.twice
		under += power.under
		syncs += power.syncs
		dirs += power.dirs
		removals += power.removals
		saves += power.saves
		image := file_in(root, "image")
		power_image(space_dir, image)
		ahead += int(power_ahead(image))
		power_extra(image)
		power_bury(h)
		d: File_Disk
		testing.expect(t, file_disk_open(&d, image))
		s: zsp.Store
		testing.expectf(t, zsp.store_open(&s, file_disk(&d)), "seed %d: the store opens", seed)
		for n in 1 ..= u64(ROWS) {
			want := kept[n] or_else 0
			got := u64(0)
			scan := zsp.row_scan(&s, {1 << 32, n}, 16, 16)
			for c in zsp.row_next(&s, &scan) {
				got = max(got, c.stamp.time)
				if string(c.body) != string(power_body(c.stamp.time, size)) {
					testing.expectf(t, false, "seed %d: row %d's value of %d reads back otherwise", seed, n, c.stamp.time)
				}
			}
			testing.expectf(t, got >= want, "seed %d: row %d holds %d, not %d, which was synced", seed, n, got, want)
		}
		testing.expect(t, !s.failed)
		zsp.store_close(&s)
		power_reset()
		if t.error_count > 0 {
			break
		}
	}
	return {kills, rolled, twice, syncs, dirs, removals, saves, live_reads, failures, closes, under, ahead, zeros}
}

// A file is closed only once nothing asked of it is left, however many fsyncs of it were asked, and whoever let go of it
// meanwhile; one that failed fails each after it, though the store no longer waited for it.
@(test)
a_file_outlives_what_is_asked_of_it :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-queue-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	h: Host
	h.disk.hook = power_give
	defer power_reset()
	f, ferr := os.open(file_in(dir, "x"), {.Read, .Write, .Create}, os.Permissions{.Read_User, .Write_User})
	testing.expect(t, ferr == nil)
	disk_sync_ask(&h, 1, 0, {}, f)
	disk_sync_ask(&h, 2, 0, {}, f)
	id := disk_release(&h, f)
	testing.expect(t, id != 0 && disk_known(&h, id))
	testing.expect_value(t, len(power.given), 1) // one at a time
	first := power.given[0]
	clear(&power.given)
	first.ok = false // as an fsync that failed, whose store no longer waits
	disk_done(&h, first)
	disk_advance(&h)
	testing.expect(t, len(h.disk.files) == 1 && len(power.given) == 1, "still open, the second given")
	second := power.given[0]
	clear(&power.given)
	testing.expect(t, os.sync(second.file.file) == nil, "a file asked an fsync is open")
	second.ok = true
	disk_done(&h, second)
	disk_advance(&h)
	testing.expect_value(t, len(h.disk.files), 0) // closed, now nothing is asked of it
	// And known to be, though another file is given its handle's address, as the allocator may give it.
	_ = disk_file(&h, f)
	testing.expect(t, !disk_known(&h, id), "a file closed is not taken for whatever has its handle's address now")
	testing.expect(t, len(h.disk.answers) == 2 && !h.disk.answers[0].ok && !h.disk.answers[1].ok, "the second fails, as the first did")
	disk_end(&h)
}

// A write asked after an fsync of its file is given while the fsync is under way, and may be made before it is done, as
// the loop's write was made under an fsync the thread made: the fsync is answered once it is done, and one asked after
// the write waits for both. A write that fails under it fails it too, and every fsync of its disk's after.
@(test)
a_write_goes_on_under_an_fsync_of_its_file :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-under-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	defer power_reset()
	for failing in ([]bool{false, true}) {
		h: Host
		h.disk.hook = power_give
		f, ferr := os.open(file_in(dir, "x"), {.Read, .Write, .Create, .Trunc}, os.Permissions{.Read_User, .Write_User})
		testing.expect(t, ferr == nil)
		make_it :: proc(h: ^Host, op: ^Disk_Op, fail := false) {
			if fail {
				op.ok = false // as a disk that could not
			} else {
				disk_do(h, op)
			}
			disk_done(h, op)
			disk_advance(h)
		}
		disk_write_ask(&h, f, 1, 0, 0, transmute([]byte)string("one"))
		testing.expect_value(t, len(power.given), 1)
		make_it(&h, pop(&power.given))
		disk_sync_ask(&h, 1, 1, {}, f)
		disk_write_ask(&h, f, 1, 0, 3, transmute([]byte)string("two"))
		disk_sync_ask(&h, 2, 1, {}, f)
		testing.expect(t, len(power.given) == 2 && power.given[0].sync && !power.given[1].sync, "the write given under the fsync, the fsync after it not yet")
		under, write := power.given[0], power.given[1]
		clear(&power.given)
		make_it(&h, write, failing) // before the fsync under way is done
		testing.expect(t, len(power.given) == 0 && len(h.disk.answers) == 0, "the fsync after waits for the one under way; nothing said yet")
		make_it(&h, under)
		testing.expect_value(t, len(power.given), 1)
		make_it(&h, pop(&power.given))
		testing.expect(t, len(h.disk.answers) == 2 && h.disk.answers[0].token == 1 && h.disk.answers[1].token == 2, "both said, in turn")
		testing.expect(t, h.disk.answers[0].ok == !failing && h.disk.answers[1].ok == !failing, "and failed if the write did")
		testing.expect_value(t, disk_owner_failed(&h, 1), failing)
		got, _ := os.read_entire_file(file_in(dir, "x"), context.temp_allocator)
		testing.expect_value(t, string(got), "one" if failing else "onetwo")
		testing.expect_value(t, disk_release(&h, f), 0) // closed: nothing is left to do of it
		disk_end(&h)
	}
}

// A segment dropped is removed only once nothing asked of it is left to do: else an fsync of it would be of nothing,
// and on Windows the removal fails while the thread holds it. One whose removal fails is removed at a later settle,
// rather than left for good with nothing to say it is there.
@(test)
a_segment_is_dropped_after_what_is_asked_of_it :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-drop-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	defer power_reset()
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, full = true, no_local = true}))
	@(thread_local) gone_first: bool
	h.disk.hook = power_give
	h.disk.waiting = proc(h: ^Host, _: ^Disk_File) {
		for len(power.given) > 0 {
			op := power.given[0]
			if op.file.file != nil {
				gone_first ||= !os.exists(os.name(op.file.file)) // the system's own name for it, whatever it was opened by
			}
			unordered_remove(&power.given, 0)
			disk_do(h, op)
			disk_done(h, op)
		}
	}
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := space_open(&h, space)
	st := &sp.node.store
	body := make([]byte, 4000)
	defer delete(body)
	for i := u64(0); zsp.store_tail(st) < zsp.SEGMENT + 4096; i += 1 {
		zsp.store_commit(st, {{row = {1, 100 + i}, slot = 16, kind = .Value, stamp = {1000 + i, 1}, body = body}})
		zsp.store_flush(st)
	}
	testing.expect(t, zsp.store_sync_start(st) && len(power.given) > 0) // segment 0's fsync, given and not yet made
	first := segment_path(&sp.disk, 0)
	st.disk.log_drop(st.disk.data, 0)
	testing.expect(t, !gone_first, "made before the segment went")
	testing.expect(t, !os.exists(first) && len(sp.disk.unremoved) == 0)
	when ODIN_OS != .Windows {
		// A removal that fails, here by a directory that may not be changed, is made again later.
		second := segment_path(&sp.disk, 1)
		os.chmod(sp.dir, {.Read_User, .Execute_User})
		st.disk.log_drop(st.disk.data, 1)
		testing.expect(t, os.exists(second) && len(sp.disk.unremoved) == 1)
		os.chmod(sp.dir, {.Read_User, .Write_User, .Execute_User})
		file_disk_settle(&sp.disk)
		testing.expect(t, !os.exists(second) && len(sp.disk.unremoved) == 0)
	}
	h.disk.waiting(&h, nil)
	testing.expect(t, !gone_first, "no fsync is made of a segment gone")
	disk_collect(&h)
	host_destroy(&h)
}

// A segment whose removal was put off, as one is that cannot be removed yet, is kept removed by a sync of its directory
// made once it is removed, at a settle: not by one made before, when it was dropped, which keeps it there; whether that
// sync is the host's thread's or one made at once.
@(test)
a_removal_put_off_is_kept_once_made :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return // a directory that may not be changed is not had so there; nor are its removals put off but by others
	} else {
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zsp-put-off-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		defer power_reset()
		h: Host
		testing.expect(t, host_init(&h, {dir = dir, full = true, no_local = true}))
		power_hooks(&h)
		power.t = t
		h.disk.waiting = proc(h: ^Host, _: ^Disk_File) {
			for len(power.given) > 0 {
				power_do(h, 0)
			}
		}
		space: zsp.Key32
		crypto.rand_bytes(space[:])
		sp := space_open(&h, space)
		power_wrap(sp)
		st := &sp.node.store
		body := make([]byte, 4000)
		defer delete(body)
		stamp := u64(1000)
		write :: proc(st: ^zsp.Store, stamp: ^u64, body: []byte) {
			zsp.store_commit(st, {{row = {1, stamp^}, slot = 16, kind = .Value, stamp = {stamp^, 1}, body = body}})
			stamp^ += 1
			zsp.store_flush(st)
		}
		for zsp.store_tail(st) < 2 * zsp.SEGMENT + 4096 {
			write(st, &stamp, body)
		}
		synced :: proc(h: ^Host, st: ^zsp.Store, at_once: bool) -> bool {
			if at_once {
				return zsp.store_sync(st)
			}
			// The log's writes, then its fsync, each given the thread once the one before it is done.
			ok := zsp.store_sync_start(st)
			for ok && zsp.store_unsynced(st) && len(power.given) > 0 {
				h.disk.waiting(h, nil)
				power_collect(h)
			}
			return ok && !zsp.store_unsynced(st)
		}
		testing.expect(t, synced(&h, st, false))
		for at_once in ([]bool{false, true}) {
			segment := u64(0 if !at_once else 1)
			path := segment_path(&sp.disk, segment)
			os.chmod(sp.dir, {.Read_User, .Execute_User})
			st.disk.log_drop(st.disk.data, segment)
			os.chmod(sp.dir, {.Read_User, .Write_User, .Execute_User})
			testing.expect(t, os.exists(path) && len(sp.disk.unremoved) == 1, "the removal is put off")
			write(st, &stamp, body)
			testing.expect(t, synced(&h, st, at_once)) // with it not yet removed
			file_disk_settle(&sp.disk)
			testing.expect(t, !os.exists(path) && len(sp.disk.unremoved) == 0, "and made at a settle")
			removals := power.removals
			write(st, &stamp, body)
			testing.expect(t, synced(&h, st, at_once))
			testing.expectf(t, power.removals > removals, "the removal, %s, kept removed by the sync after it, made at once: %v", path, at_once)
		}
		host_destroy(&h)
	}
}

// A sync made at once is had only once every fsync asked of the log before it is done: of a segment let go of as the
// log went on from it, however it was (P37R2-1c: one with nothing written since its fsync was asked), and of segments
// replayed (1a). And one of them that failed fails it, however long ago, whatever became of the file (1b).
@(test)
a_sync_made_at_once_waits_for_every_segment :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-sync-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	defer power_reset()
	for failing in ([]bool{false, true}) {
		h: Host
		h.disk.hook = power_give
		h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
			for op, i in power.given {
				if op.file == for_ {
					power_do(h, i)
					return
				}
			}
			if len(power.given) > 0 {
				power_do(h, 0)
			}
		}
		d: File_Disk
		testing.expect(t, file_disk_open(&d, file_in(dir, "a" if !failing else "b")))
		d.host = &h
		disk := file_disk(&d)
		full := make([]byte, zsp.SEGMENT)
		defer delete(full)
		testing.expect(t, disk.log_write(disk.data, 0, full)) // segment 0, to its very end
		testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, full)) // 0 -> 1 makes segment 0 durable first
		testing.expect_value(t, len(d.rolled), 0)
		testing.expect(t, disk.log_sync_start(disk.data, 7)) // segment 1's fsync asked, not yet made, and its directory's
		// Segment 2, being made ahead of the log, made.
		for i := len(power.given) - 1; i >= 0; i -= 1 {
			if power.given[i].make {
				power_do(&h, i)
			}
		}
		// Segment 1's write made, which its fsync waits for, as the thread makes it first.
		for op, i in power.given {
			if !op.sync {
				power_do(&h, i)
				break
			}
		}
		disk_advance(&h)
		testing.expect_value(t, len(power.given), 2)
		if failing {
			at := 0 if power.given[0].file.file != nil else 1
			op := power.given[at]
			unordered_remove(&power.given, at)
			op.ok = false // the disk could not, and nobody waits for the answer any more
			disk_done(&h, op)
			disk_advance(&h)
		}
		// 1 -> 2, with nothing more in 1; or nothing more written once an fsync of the log failed, which no sync after it
		// will ever count on.
		testing.expect(t, disk.log_write(disk.data, 2 * zsp.SEGMENT, full[:100]) == !failing)
		ok := disk.log_sync(disk.data)
		testing.expectf(t, ok == !failing, "a sync made at once says %v, one of the log's having failed: %v", ok, failing)
		for op in power.given {
			testing.expectf(t, op.file.file == nil || filepath.base(os.name(op.file.file)) != "00000001.log", "a sync made at once is had with segment 1's fsync still to be made")
		}
		disk.close(disk.data)
		for len(power.given) > 0 {
			power_do(&h, 0)
		}
		disk_end(&h)
	}
}

// How often the loop waited for the host's thread, in a_write_waits_not_for_its_segment_s_making.
@(private = "file", thread_local)
coming_waits: int

// A store's first write, made as soon as it is opened, while the host's thread is still making the segment it goes in
// (made ahead as the store opened: segment_ahead): the loop does not wait for the making, which on Windows, under the
// suite's load, was seen to take 710 ms, and once longer than a store in client/live's pipes_say_all_a_turn_gives was
// open before its first write, whose row then showed 109.6 ms late. What is written is read back meanwhile, as though it
// were written; a sync begun meanwhile is of it once it is made, and its name, the directory's sync being given only
// then; and it is written, after its making, by the same thread. Made by the loop where the thread could not make it,
// as it was when it was needed; and where neither could, all asked of it fails, and the store's disk with it.
@(test)
a_write_waits_not_for_its_segment_s_making :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-coming-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	defer power_reset()
	How :: enum {
		Made, // by the host's thread
		By_The_Loop, // the thread could not: the loop made it
		Never, // nor could the loop: something else is in the way
		Again, // opened ahead, there already, holding what was written before the store was opened again
	}
	for how in How {
		at := file_in(dir, fmt.tprint(how))
		testing.expect(t, os.make_directory(at) == nil)
		before := "old!!" if how == .Again else ""
		if how == .Again {
			there := File_Disk{dir = at}
			testing.expect(t, os.write_entire_file(segment_path(&there, 0), transmute([]byte)before) == nil)
		}
		base := u64(len(before))
		h: Host
		h.disk.hook = power_give
		h.disk.waiting = proc(h: ^Host, _: ^Disk_File) {
			coming_waits += 1
			if len(power.given) > 0 {
				power_do(h, 0)
			}
		}
		coming_waits = 0
		d: File_Disk
		testing.expect(t, file_disk_open(&d, at))
		d.host = &h
		file_disk_ahead(&d, base) // as a store just opened: segment 0 made ahead, or opened, by the thread
		testing.expectf(t, len(power.given) == 1 && power.given[0].make, "%v: segment 0 is not being made ahead", how)
		disk := file_disk(&d)
		testing.expect(t, disk.log_write(disk.data, base, transmute([]byte)string("first")))
		testing.expectf(t, coming_waits == 0, "%v: the store's first write waited %d times for its segment's making", how, coming_waits)
		whole := strings.concatenate({before, "first"}, context.temp_allocator)
		read := make([]byte, len(whole), context.temp_allocator)
		testing.expectf(t, disk.log_read(disk.data, 0, read) == .Read && string(read) == whole, "%v: what was written is not read back before its segment is made: %q", how, string(read))
		end, known := disk.log_end(disk.data)
		testing.expectf(t, known && end == u64(len(whole)), "%v: the log ends at %d", how, end)
		testing.expect(t, disk.log_sync_start(disk.data, 7))
		testing.expect_value(t, coming_waits, 0)
		// Nothing given but the making: neither the write, nor the fsync, nor the directory's sync, which is to keep the
		// name of a file not yet made.
		for op in power.given {
			testing.expectf(t, op.make, "%v: given before its segment is made: a write %v, an fsync %v, of the directory %v", how, !op.sync, op.sync && op.file.dir == "", op.file.dir != "")
		}
		// The making done, or failed; and where it is never made, something else in its way by now.
		if how == .Never {
			testing.expect(t, os.make_directory(segment_path(&d, 0)) == nil)
		}
		for op, i in power.given {
			if op.make {
				if how == .Made {
					power_do(&h, i)
				} else {
					unordered_remove(&power.given, i)
					op.ok = false // as the thread could not make it
					disk_done(&h, op)
				}
				break
			}
		}
		disk_advance(&h)
		for len(power.given) > 0 {
			power_do(&h, 0)
			disk_advance(&h)
		}
		answered, ok := false, false
		for a in h.disk.answers {
			if a.token == 7 {
				answered, ok = true, a.ok
			}
		}
		testing.expectf(t, answered && ok == (how != .Never), "%v: the sync was answered %v, ok %v", how, answered, ok)
		if how == .Never {
			testing.expect(t, !disk.log_write(disk.data, base + 5, transmute([]byte)string("next")), "a write after one that could not be made")
		} else {
			testing.expect(t, d.active != nil, "the segment made is not the one written to")
			kept, rerr := os.read_entire_file(segment_path(&d, 0), context.temp_allocator)
			testing.expectf(t, rerr == nil && string(kept) == whole, "%v: segment 0 holds %q", how, string(kept))
			testing.expect(t, disk.log_write(disk.data, base + 5, transmute([]byte)string("next")))
			testing.expect(t, disk.log_sync(disk.data))
			kept, rerr = os.read_entire_file(segment_path(&d, 0), context.temp_allocator)
			testing.expectf(t, rerr == nil && string(kept) == strings.concatenate({whole, "next"}, context.temp_allocator), "%v: segment 0 holds %q", how, string(kept))
		}
		clear(&h.disk.answers)
		disk.close(disk.data)
		for len(power.given) > 0 {
			power_do(&h, 0)
		}
		disk_end(&h)
	}
}

// Whether the making the loop waits for fails, in what_needs_a_segment_still_being_made_has_it_first.
@(private = "file", thread_local)
coming_unmade: bool

// What is asked of a disk while the segment its log goes on in is still being made (File_Disk.coming), each of what the
// store asks: what needs the file itself waits for its making, and has it, and what does not, does not wait. Closed, the
// disk lets go of it once what was asked of it is done, and asks no segment made ahead of it; cut, it is cut once it is
// made; a sync of the pages keeps its name, the directory's sync being given only once it is made, or made only once it
// is, had at once; a sync of the log had at once keeps it, or, where neither the thread nor the loop could make it, says so, as every write after does; read, what is
// not yet written there is not there, never failed; opened again as a store is (file_disk_ahead), the next made ahead
// is the one after it; and gone on from to the next, still being made too, the roll waits for it, and the next is
// written as it is made; and dropped, it is let go of once it is made, and removed.
@(test)
what_needs_a_segment_still_being_made_has_it_first :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-coming-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	defer power_reset()
	Then :: enum {
		Close,
		Truncate,
		Page_Sync_Start,
		Page_Sync,
		Log_Sync,
		Log_Sync_Unmade, // neither the thread nor the loop could make it
		Read,
		Ahead,
		Roll, // from segment 2, still being made, to 3
		Drop, // the segment itself, as a caller of the Disk might
	}
	for then in Then {
		at := file_in(dir, fmt.tprint(then))
		testing.expect(t, os.make_directory(at) == nil)
		h: Host
		h.disk.hook = power_give
		h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
			coming_waits += 1
			// What is waited for, if anything is; else anything but a making, so that a segment made ahead is still
			// being made when the log gets there, whatever more than may be held was waited for meanwhile.
			at := -1
			for op, i in power.given {
				if (for_ != nil && op.file == for_) || (for_ == nil && !op.make) {
					at = i
					break
				}
			}
			if at < 0 && len(power.given) > 0 {
				at = 0
			}
			if at < 0 {
				return
			}
			if op := power.given[at]; op.make && coming_unmade {
				ordered_remove(&power.given, at)
				op.ok = false // as the thread could not make it
				disk_done(h, op)
				return
			}
			power_do(h, at)
		}
		coming_waits, coming_unmade = 0, then == .Log_Sync_Unmade
		d: File_Disk
		testing.expect(t, file_disk_open(&d, at))
		d.host = &h
		first := u64(2) if then == .Roll else 0
		file_disk_ahead(&d, first * zsp.SEGMENT)
		disk := file_disk(&d)
		testing.expect(t, disk.log_write(disk.data, first * zsp.SEGMENT, transmute([]byte)string("first")))
		testing.expectf(t, d.coming && coming_waits == 0, "%v: the first write waited %d times for its segment's making", then, coming_waits)
		path, next := segment_path(&d, first), segment_path(&d, first + 1)
		want := "first" // what its segment holds once all is done
		closed := false
		token := u64(0) // of a sync begun, to be answered ok
		switch then {
		case .Close:
			disk.close(disk.data)
			closed = true
			testing.expectf(t, coming_waits > 0, "%v: closed without waiting for its segment's making", then)
		case .Truncate:
			disk.log_truncate(disk.data, 2)
			testing.expectf(t, !d.coming && d.active != nil && d.number == 0, "%v: cut, and the log not in segment 0, made", then)
			testing.expect(t, disk.log_write(disk.data, 2, transmute([]byte)string("XY")))
			testing.expect(t, disk.log_sync(disk.data))
			want = "fiXY"
		case .Page_Sync_Start:
			token = 8
			testing.expect(t, disk.page_sync_start(disk.data, token))
			testing.expect_value(t, coming_waits, 0)
			// All but the making done, as the thread may: and still no sync of the directory, which is to keep the name of a
			// file not yet made, given.
			for {
				i := -1
				for op, j in power.given {
					if !op.make {
						i = j
					}
				}
				if i < 0 {
					break
				}
				power_do(&h, i)
				disk_advance(&h)
			}
			for op in power.given {
				testing.expectf(t, op.make, "%v: given before its segment is made: of the directory %v", then, op.file.dir != "")
			}
			testing.expectf(t, len(power.given) == 1 && d.coming, "%v: its making done before it was given", then)
			power_do(&h, 0)
			disk_advance(&h)
			dir_given := false
			for op in power.given {
				dir_given ||= op.sync && op.file.dir != ""
			}
			testing.expectf(t, dir_given, "%v: the directory's sync not given once its segment is made", then)
		case .Page_Sync:
			testing.expect(t, disk.page_sync(disk.data))
			testing.expectf(t, os.exists(path) && !d.named, "%v: the directory synced at once to keep a segment's name, the segment not yet made", then)
		case .Log_Sync:
			testing.expect(t, disk.log_sync(disk.data))
			testing.expectf(t, !d.coming && d.active != nil, "%v: synced at once, and the segment not had", then)
			kept, rerr := os.read_entire_file(path, context.temp_allocator)
			testing.expectf(t, rerr == nil && string(kept) == want, "%v: once synced at once, segment 0 holds %q", then, string(kept))
		case .Log_Sync_Unmade:
			testing.expect(t, os.make_directory(path) == nil) // in the loop's way, as it makes it once the thread could not
			testing.expect(t, !disk.log_sync(disk.data), "a sync had at once of a segment never made")
			testing.expect(t, !disk.log_write(disk.data, 5, transmute([]byte)string("next")), "a write after one that could not be made")
			testing.expect(t, !disk.log_sync(disk.data), "a sync after one that failed")
		case .Read:
			into: [10]byte
			testing.expectf(t, disk.log_read(disk.data, 0, into[:5]) == .Read && string(into[:5]) == "first", "%v: what was written is read back: %q", then, string(into[:5]))
			testing.expect_value(t, disk.log_read(disk.data, 0, into[:]), zsp.Log_Read.Absent) // past what was written
			testing.expect_value(t, disk.log_read(disk.data, 100, into[:]), zsp.Log_Read.Absent)
			testing.expect_value(t, coming_waits, 0)
		case .Ahead:
			file_disk_ahead(&d, 5) // as the host does as a store opens: here with its log in a segment still being made
			power_do(&h, 0)
			disk_advance(&h)
			testing.expectf(t, !d.coming && d.ahead.state == .Making && d.ahead.number == 1, "%v: made ahead once the log's segment is made: segment %d, %v", then, d.ahead.number, d.ahead.state)
		case .Roll:
			testing.expect(t, disk.log_write(disk.data, (first + 1) * zsp.SEGMENT, transmute([]byte)string("x")))
			testing.expectf(t, coming_waits > 0 && d.coming && d.number == first + 1 && len(d.rolled) == 1, "%v: gone on to segment 3, still being made, from 2 once it was made", then)
			token = 9
			testing.expect(t, disk.log_sync_start(disk.data, token))
		case .Drop:
			disk.log_drop(disk.data, 0)
			testing.expectf(t, !d.coming && d.active == nil && d.ahead.state == .None, "%v: dropped, and still the log's, or one made ahead of it", then)
			want = ""
		}
		for len(power.given) > 0 {
			power_do(&h, 0)
			disk_advance(&h)
		}
		if token != 0 {
			answered, ok := false, false
			for a in h.disk.answers {
				if a.token == token {
					answered, ok = true, a.ok
				}
			}
			testing.expectf(t, answered && ok, "%v: the sync was answered %v, ok %v", then, answered, ok)
		}
		if then == .Drop {
			testing.expectf(t, !os.exists(path) && !os.exists(next), "%v: segment 0 there once dropped, or 1 made ahead", then)
		} else if then != .Log_Sync_Unmade {
			kept, rerr := os.read_entire_file(path, context.temp_allocator)
			testing.expectf(t, rerr == nil && string(kept) == want, "%v: segment %d holds %d bytes, not %d", then, first, len(kept), len(want))
		}
		if then == .Roll {
			kept, rerr := os.read_entire_file(next, context.temp_allocator)
			testing.expectf(t, rerr == nil && string(kept) == "x", "%v: segment 3 holds %q", then, string(kept))
		}
		if then == .Close {
			testing.expectf(t, !os.exists(next), "%v: segment 1 made ahead of a disk closed", then)
		}
		clear(&h.disk.answers)
		if !closed {
			disk.close(disk.data)
		}
		for len(power.given) > 0 {
			power_do(&h, 0)
		}
		disk_end(&h)
	}
}

// Rolling from segment 0 to segment 1 makes segment 0 and its directory entry durable before anything is written to
// 00000001.log, which may be there already, made ahead by the host's thread with nothing in it: so a power cut before the
// first checkpoint can never leave what segment 1 holds without segment 0. Conversely, a store on disk with an empty
// tree, non-empty 00000001.log, and no 00000000.log can only be damage and refuses to open; and one with 00000001.log
// empty, as made ahead, and no 00000000.log has nothing in it, and opens.
@(test)
roll_from_zero_to_one_keeps_zero_first :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-roll01-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	defer power_reset()
	power.on = true
	power.dir = strings.clone(filepath.base(dir))
	durable_look()
	h: Host
	h.disk.hook = power_give
	h.disk.noted = power_note
	h.disk.named = power_named
	h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) { // segment 0's write, which its fsync at the roll waits for
		for op, i in power.given {
			if op.file == for_ {
				power_do(h, i)
				return
			}
		}
		if len(power.given) > 0 {
			power_do(h, 0) // what that waits for
		}
	}
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir))
	d.host = &h
	disk := file_disk(&d)
	full := make([]byte, zsp.SEGMENT)
	defer delete(full)
	full[0] = 0x42
	testing.expect(t, disk.log_write(disk.data, 0, full))
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, full[:100]))
	// Every noted write and creation of 00000000.log already durable, and nothing yet written to 00000001.log: its write
	// is given the thread, not made. 00000001.log itself was made ahead, as the log went on in segment 0.
	seg0_made, seg0_write, seg1_made := false, false, false
	for w in power.noted {
		switch w.path {
		case "00000000.log":
			if w.kind == .Made {
				seg0_made = true
				testing.expect(t, w.durable, "00000000.log directory entry not durable before 00000001.log was written to")
			}
			if w.kind == .Write {
				seg0_write = true
				testing.expect(t, w.durable, "00000000.log write not durable before 00000001.log was written to")
			}
		case "00000001.log":
			seg1_made ||= w.kind == .Made
			testing.expect(t, w.kind != .Write, "00000001.log written to before 00000000.log was durable")
		}
	}
	testing.expect(t, seg0_made && seg0_write, "00000000.log was not noted made and written")
	testing.expect(t, seg1_made, "00000001.log was not made ahead")
	disk.close(disk.data)
	disk_end(&h)
	// Removing 00000000.log leaves an empty tree + non-empty 00000001.log: damage, never a new store.
	testing.expect(t, os.remove(file_in(dir, "00000000.log")) == nil)
	d2: File_Disk
	testing.expect(t, file_disk_open(&d2, dir))
	s: zsp.Store
	testing.expect(t, !zsp.store_open(&s, file_disk(&d2)), "store opened with empty tree, non-empty segment 1, and no segment 0")
	zsp.store_close(&s)
	// And 00000001.log with nothing in it, as made ahead, beside no 00000000.log: a store with nothing in it.
	testing.expect(t, os.write_entire_file(file_in(dir, "00000001.log"), []byte{}) == nil)
	d3: File_Disk
	testing.expect(t, file_disk_open(&d3, dir))
	s3: zsp.Store
	testing.expect(t, zsp.store_open(&s3, file_disk(&d3)), "store refused with empty tree, segment 1 made ahead with nothing in it, and no segment 0")
	testing.expect_value(t, zsp.store_tail(&s3), 0)
	zsp.store_close(&s3)
}

// What the host asks of a store's segments one after another, making durable each the log was replayed from and
// removing each past a cut, it asks in the log's order, whatever order the system lists them in (segments_listed):
// tmpfs lists the newest first, ext4 by a hash of the name, which differs between two of them. In the system's order a
// seed of the power sim ran one way on one machine and another way on the next: the crash sweep's seed 9109717 at the
// roll sizes failed on the runner, its disk failing the fsync of one replayed segment, and passed here, where the
// failure fell on another.
@(test)
segments_are_asked_of_in_the_logs_order :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-listed-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(dir)
	defer os.remove_all(dir)
	defer power_reset()
	// Made out of order, and many, so that no system here lists them in order by chance but one that sorts them; and
	// two whose names' order is not their numbers', ffffffff.log after 100000000.log, for a system that lists by name.
	made := File_Disk{dir = dir}
	for n in ([]u64{9, 3, 14, 0, 0x1_0000_0000, 7, 12, 1, 5, 15, 0xffff_ffff, 10, 2, 8, 13, 4, 11, 6}) {
		testing.expect(t, os.write_entire_file(segment_path(&made, n), []byte{1}) == nil)
	}
	h: Host
	h.disk.hook = power_give
	h.disk.named = power_named
	h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
		if len(power.given) > 0 {
			power_do(h, 0)
		}
	}
	d: File_Disk
	testing.expect(t, file_disk_open(&d, dir))
	d.host = &h
	disk := file_disk(&d)
	in_order := []u64{5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 0xffff_ffff, 0x1_0000_0000}

	// Replayed from segment 4 on: each from there made durable by the next sync, in turn.
	testing.expect(t, disk.log_replayed(disk.data, 4 * zsp.SEGMENT))
	replayed := make([dynamic]u64, context.temp_allocator)
	for r in d.rolled {
		append(&replayed, r.number)
	}
	testing.expectf(t, len(replayed) == 1 + len(in_order) && replayed[0] == 4 && slice.equal(replayed[1:], in_order), "segments replayed from 4 on, asked to be made durable in the order %v", replayed[:])

	// Cut in segment 4: each past it removed, in turn.
	disk.log_truncate(disk.data, 4 * zsp.SEGMENT + 1)
	removed := make([dynamic]u64, context.temp_allocator)
	for w in power.noted {
		if number, ok := segment_number(w.path); ok && w.kind == .Removed {
			append(&removed, number)
		}
	}
	testing.expectf(t, slice.equal(removed[:], in_order), "segments past a cut removed in the order %v", removed[:])
	disk.close(disk.data)
	disk_end(&h)
}

// A segment is only ever named as the host names it, so only such a name is taken for one: not another that reads as the
// same number, as of a file put in the store's directory by hand, which the store would sync and count to its log's
// end, and never remove, as it removes a segment by the name it gives it.
@(test)
segments_are_only_what_the_host_names_so :: proc(t: ^testing.T) {
	Named :: struct {
		name:   string,
		number: u64,
	}
	for n in ([]Named{{"00000000.log", 0}, {"0000000a.log", 10}, {"ffffffff.log", 0xffff_ffff}, {"100000000.log", 0x1_0000_0000}, {"ffffffffffffffff.log", max(u64)}}) {
		got, ok := segment_number(n.name)
		testing.expectf(t, ok && got == n.number, "%s read as segment %x (%v)", n.name, got, ok)
	}
	for name in ([]string{"5.log", "+0000005.log", "0000_005.log", "0000000A.log", "000000005.log", "00000000000000005.log", "0000000000000000.log", "1ffffffffffffffff.log", "00000005.log.tmp", "00000005.LOG", ".log", "zzzzzzzz.log"}) {
		got, ok := segment_number(name)
		testing.expectf(t, !ok, "%s read as segment %x", name, got)
	}
}

// Segments with nothing in them past where the log ends, as the host's thread makes the next ahead of the log, and as a
// crash may leave one or more, are no part of the log: a store opens on them where its log ends, and goes on through
// them as through segments it made itself, and opens again on all it wrote.
@(test)
segments_with_nothing_in_them_are_no_part_of_the_log :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-ahead-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	body := make([]byte, 64 << 10)
	defer delete(body)
	stamp := u64(1)
	write :: proc(s: ^zsp.Store, stamp: ^u64, body: []byte) {
		body[0] = byte(stamp^)
		zsp.store_commit(s, {{row = {1 << 32, stamp^}, slot = 16, kind = .Value, stamp = {stamp^, 0}, body = body}})
		stamp^ += 1
	}
	tail: u64
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		s: zsp.Store
		testing.expect(t, zsp.store_open(&s, file_disk(&d)))
		for zsp.store_tail(&s) < zsp.SEGMENT / 2 {
			write(&s, &stamp, body)
		}
		testing.expect(t, zsp.store_sync(&s))
		tail = zsp.store_tail(&s)
		zsp.store_close(&s)
	}
	// The next segment, made ahead, and one further on, left by a life before.
	for n in ([]u64{1, 3}) {
		named := File_Disk{dir = dir}
		testing.expect(t, os.write_entire_file(segment_path(&named, n), []byte{}) == nil)
	}
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		s: zsp.Store
		testing.expect(t, zsp.store_open(&s, file_disk(&d)))
		testing.expect_value(t, zsp.store_tail(&s), tail)
		for zsp.store_tail(&s) < 3 * zsp.SEGMENT + zsp.SEGMENT / 2 {
			write(&s, &stamp, body)
		}
		testing.expect(t, zsp.store_sync(&s))
		tail = zsp.store_tail(&s)
		zsp.store_close(&s)
	}
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		s: zsp.Store
		testing.expect(t, zsp.store_open(&s, file_disk(&d)))
		testing.expect_value(t, zsp.store_tail(&s), tail)
		for n in 1 ..< stamp {
			got := false
			scan := zsp.row_scan(&s, {1 << 32, n}, 16, 16)
			for c in zsp.row_next(&s, &scan) {
				got = c.stamp.time == n && len(c.body) == len(body) && c.body[0] == byte(n)
			}
			testing.expectf(t, got, "row %d, written through the segments made ahead, read back", n)
		}
		testing.expect(t, !s.failed)
		zsp.store_close(&s)
	}
}

// A store whose log it replays cannot all be had to be made durable does not open: what it replayed of a segment it
// could not open would be counted on without ever being made durable (P37R2-4).
@(test)
a_replayed_segment_that_cannot_be_had_fails_the_open :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return // a file read-only to its owner is not the same there
	} else {
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zsp-replay-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		{
			d: File_Disk
			testing.expect(t, file_disk_open(&d, dir))
			s: zsp.Store
			testing.expect(t, zsp.store_open(&s, file_disk(&d)))
			body := [4]byte{1, 2, 3, 4}
			zsp.store_commit(&s, {{row = {1 << 32, 1}, slot = 16, kind = .Value, stamp = {1, 0}, body = body[:]}})
			testing.expect(t, zsp.store_sync(&s))
			zsp.store_close(&s) // its log past its checkpoint, to be replayed
		}
		segment := file_in(dir, "00000000.log")
		testing.expect(t, os.chmod(segment, {.Read_User}) == nil)
		defer os.chmod(segment, {.Read_User, .Write_User})
		h: Host
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dir))
		d.host = &h
		s: zsp.Store
		testing.expect(t, !zsp.store_open(&s, file_disk(&d)), "the store opens on a log it cannot make durable")
		zsp.store_close(&s) // and its disk
		disk_end(&h)
	}
}

// What a host was asked to keep is kept in order, the roster and then the keys, and nothing after what could not be:
// keys kept beside a roster that was not would be held to at the next start without it. Keys that could not be kept,
// after a roster that was, lose nothing: the next start makes them again of the roster and the keys kept before. Either
// way, the host says it failed, and the node stops.
@(test)
keys_after_a_roster_not_kept_are_not_kept :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	// What the host says of what it could not keep, as here it is made not to, is meant.
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	secret, root: zsp.Key32
	secret[0], root[0] = 3, 4
	keys: zsp.Keyring
	zsp.keyring_init(&keys, secret)
	defer zsp.keyring_destroy(&keys)
	space := zsp.ed25519_public(root)
	none: zsp.Roster
	draft := zsp.draft_from(&none, 1 << 16)
	zsp.draft_grant(&draft, keys.device, keys.signer, zsp.draft_scope(&draft), {.Write}).owner = true
	roster, signed := zsp.roster_sign(&keys, root, &draft, context.temp_allocator)
	testing.expect(t, signed)
	for what in ([]string{"roster", "keys"}) {
		dir, err := os.make_directory_temp(base, "zsp-unkept-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		h: Host
		testing.expect(t, host_init(&h, {dir = dir, full = true, no_local = true}))
		defer host_destroy(&h)
		sp := space_open(&h, space)
		testing.expect(t, sp != nil)
		testing.expect(t, file_disk_make(&sp.disk))
		// A directory, with something in it, where it is to be: so that nothing can be renamed into place.
		path := file_in(sp.dir, what)
		testing.expect(t, os.make_directory(path) == nil)
		body := [1]byte{1}
		testing.expect(t, os.write_entire_file(file_in(path, "in"), body[:]) == nil)
		testing.expectf(t, sp.node.host.save(sp, 1, roster, transmute([]byte)string("keys")) == .Failed, "%s not kept, and the host says all was", what)
		if what == "roster" {
			testing.expect(t, !os.exists(file_in(sp.dir, "keys")), "keys kept after a roster that was not")
		} else {
			kept, _ := os.read_entire_file(file_in(sp.dir, "roster"), context.temp_allocator)
			testing.expect(t, string(kept) == string(roster), "the roster, before the keys that were not kept, was not kept")
		}
	}
}

// A crash, or power lost, at any point, and above all just after the node has said something that counts on a roster or
// on keys it took: what it told a peer or a local client of them is in what it starts again from. A peer told of a
// roster this device made, which it does not then keep, would hold a roster the space's own owner does not; a cell
// sealed, or a list key given, under keys not kept, would be had by others and never again by this device. The node's
// peer is another node, in memory, through whose eyes what was said is seen: the roster it holds, and the cells, each
// of which the keys started again from must open; and its local client's list keys, each of which they must hold.
@(test)
power_cuts_leave_what_was_told_of_rosters_and_keys :: proc(t: ^testing.T) {
	SEEDS :: #config(ZSP_HOST_TOLD_SEEDS, 40)
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true)
	c: Told_Counts
	for seed in #config(ZSP_HOST_TOLD_FIRST, 0) ..< u64(#config(ZSP_HOST_TOLD_FIRST, 0)) + SEEDS {
		testlog.forget(&q)
		sweep_seed(t, "ZSP_HOST_TOLD_FIRST", "ZSP_HOST_TOLD_SEEDS", seed)
		defer free_all(context.temp_allocator)
		told_run(t, seed, &c)
		if t.error_count > 0 {
			break
		}
	}
	if t.error_count == 0 && SEEDS > 1 {
		testing.expectf(t, c.changes > 0 && c.at_once > 0 && c.rosters > 0 && c.cells > 0 && c.list_keys > 0 && c.cuts > 0 && c.kills > 0, "%d rosters made, %d of them followed by a crash at once; at the crash, peers held %d rosters made here, %d cells and %d list keys", c.changes, c.at_once, c.rosters, c.cells, c.list_keys)
	}
}

@(private = "file")
Told_Counts :: struct {
	changes, at_once, rosters, cells, list_keys, cuts, kills: int,
}

// What a local client was told of keys: each scope's list key, as each Roster frame to it says (send_scopes).
@(private = "file")
told_list_keys :: proc(local: ^zsp.Session, into: ^map[zsp.Scope][dynamic]zsp.Key32) {
	out := zsp.session_output(local)
	r := zsp.Reader{buf = out}
	for r.pos < len(r.buf) && !r.bad {
		size := int(zsp.read_varint(&r))
		frame := zsp.read_take(&r, size)
		if r.bad || len(frame) == 0 || zsp.Message(frame[0]) != .Roster {
			continue
		}
		f := zsp.Reader{buf = frame[1:]}
		_ = zsp.read_u64(&f) // the clock
		for f.pos < len(f.buf) && !f.bad {
			scope := zsp.Scope(zsp.read_varint(&f))
			_ = zsp.read_u8(&f)
			key: zsp.Key32
			copy(key[:], zsp.read_take(&f, 32))
			if !f.bad {
				if scope not_in into {
					into[scope] = make([dynamic]zsp.Key32, context.temp_allocator)
				}
				append(&into[scope], key)
			}
		}
	}
	zsp.session_sent(local, len(out))
}

// What each end of a pair of sessions has to say, given the other, until neither has more.
@(private = "file")
told_pump :: proc(a, b: ^zsp.Session) {
	for _ in 0 ..< 64 {
		moved := false
		for pair in ([2][2]^zsp.Session{{a, b}, {b, a}}) {
			out := zsp.session_output(pair[0])
			if len(out) > 0 {
				moved = true
				_ = zsp.session_input(pair[1], out)
				zsp.session_sent(pair[0], len(out))
			}
		}
		if !moved {
			break
		}
	}
}

@(private = "file")
told_run :: proc(t: ^testing.T, seed: u64, c: ^Told_Counts) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-told-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	state := rand.create(seed + 9300)
	context.random_generator = rand.default_random_generator(&state)
	seedkey: zsp.Key32 // the space's signing seed, which this device's owner holds
	crypto.rand_bytes(seedkey[:])
	space := zsp.ed25519_public(seedkey)
	h := new(Host)
	defer free(h)
	dir := file_in(root, "a")
	power_hooks(h)
	power.t, power.seed = t, seed
	power.failing = rand.int_max(4) == 0
	testing.expect(t, host_init(h, {dir = dir, full = true, no_local = true}))
	power_hooks(h)
	sp := power_open(h, space)
	power_wrap(sp)
	space_dir := strings.clone(sp.dir)
	defer delete(space_dir)

	// The peer, which reads, and a third device, revoked and admitted again so that what the first could read is
	// rotated: each rotation, like each new scope, new keys.
	peer_secret, third_secret: zsp.Key32
	crypto.rand_bytes(peer_secret[:])
	crypto.rand_bytes(third_secret[:])
	peer_keys, third: zsp.Keyring
	zsp.keyring_init(&peer_keys, peer_secret)
	zsp.keyring_init(&third, third_secret)
	defer zsp.keyring_destroy(&peer_keys)
	defer zsp.keyring_destroy(&third)
	none: zsp.Roster
	d := zsp.draft_from(&none, (sp.node.now + 1) << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, sp.keys.device, sp.keys.signer, home, {.Read, .Write}).owner = true
	zsp.draft_grant(&d, peer_keys.device, peer_keys.signer, home, {.Read, .Write})
	zsp.draft_grant(&d, third.device, third.signer, home, {.Read, .Write})
	first, signed := zsp.roster_sign(&sp.keys, seedkey, &d, context.temp_allocator)
	testing.expect(t, signed)
	testing.expect(t, zsp.node_adopt(&sp.node, first))
	first_serial := sp.node.roster.serial

	peer_disk: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&peer_disk)
	peer: zsp.Node
	testing.expect(t, zsp.node_init(&peer, zsp.memory_disk(&peer_disk), space, &peer_keys, true))
	peer.now = sp.node.now // as their clocks agree: else what is written here is from its future
	defer zsp.node_destroy(&peer)
	testing.expect(t, zsp.node_adopt(&peer, first))
	ours := zsp.session_open(&sp.node, .Peer, false, peer_keys.device)
	theirs := zsp.session_open(&peer, .Peer, true, sp.keys.device)
	local := open_local_session(t, sp, space, {{0, {.Read, .Write}, 0}})
	list_keys := make(map[zsp.Scope][dynamic]zsp.Key32, context.temp_allocator)
	rows := make([dynamic]zsp.Id, context.temp_allocator)
	told_pump(ours, theirs)
	told_list_keys(local, &list_keys)

	steps := 20 + rand.int_max(120)
	just_changed := false
	for _ in 0 ..< steps {
		just_changed = false
		switch r := rand.int_max(100); {
		case r < 12:
			// A change made here: a scope, or the third revoked from one or let in again, given the node by its embedder
			// or by a local client, as zspd's admin commands give it.
			now := max(sp.node.clock, sp.node.now << 16) + 1 << 16
			more := zsp.draft_from(&sp.node.roster, now)
			switch rand.int_max(3) {
			case 0:
				scope := zsp.draft_scope(&more)
				zsp.draft_grant(&more, peer_keys.device, peer_keys.signer, scope, {.Read, .Write})
				zsp.draft_grant(&more, third.device, third.signer, scope, {.Read, .Write})
			case 1:
				zsp.draft_revoke(&more, third.device, sp.node.roster.scopes[rand.int_max(len(sp.node.roster.scopes))].id)
			case:
				for info in sp.node.roster.scopes {
					zsp.draft_grant(&more, third.device, third.signer, info.id, {.Read, .Write})
				}
			}
			bytes, ok := zsp.roster_sign(&sp.keys, seedkey, &more, context.temp_allocator)
			if !ok {
				break
			}
			if rand.int_max(2) == 0 {
				_ = zsp.node_adopt(&sp.node, bytes)
			} else {
				frame := make([dynamic]byte, context.temp_allocator)
				at := zsp.frame_begin(&frame, .Roster)
				append(&frame, ..bytes)
				zsp.frame_end(&frame, at)
				_ = zsp.session_input(local, frame[:])
			}
			c.changes += 1
			just_changed = true
		case r < 40:
			// A cell, sealed under the latest keys of a scope.
			info := sp.node.roster.scopes[rand.int_max(len(sp.node.roster.scopes))]
			body := make([]byte, 16 + rand.int_max(64), context.temp_allocator)
			crypto.rand_bytes(body)
			id := zsp.node_id(&sp.node, info.id)
			place: [24]byte
			zsp.put_u64(place[:], u64(info.id) << 32 | 5)
			zsp.put_u64(place[8:], 5)
			if zsp.node_write(&sp.node, {{id, zsp.PLACE, .Place, zsp.node_stamp(&sp.node), place[:]}, {id, zsp.DATA, .Value, zsp.node_stamp(&sp.node), body}}) {
				append(&rows, id)
			}
		case r < 60:
			told_pump(ours, theirs)
			told_list_keys(local, &list_keys)
		case r < 64:
			zsp.store_sync_start(&sp.node.store)
		case r < 66:
			zsp.store_checkpoint_start(&sp.node.store)
		case r < 92:
			if len(power.given) > 0 {
				power_do(h, rand.int_max(len(power.given)))
			}
		case:
			power_collect(h)
			file_disk_settle(&sp.disk)
		}
		if just_changed && rand.int_max(3) == 0 {
			// What it said of it, said at once, and the crash then and there.
			told_pump(ours, theirs)
			told_list_keys(local, &list_keys)
			c.at_once += 1
			break
		}
		if sp.node.failed {
			break
		}
	}
	// Whatever was said is said, crash or not: as far as the pipes took it.
	told_pump(ours, theirs)
	told_list_keys(local, &list_keys)

	// Killed outright, or power lost: what this device starts again from, in a directory of its own.
	image := file_in(root, "image")
	if rand.int_max(2) == 0 {
		power_image(space_dir, image)
		c.cuts += 1
	} else {
		power_kill(space_dir, image)
		c.kills += 1
	}
	secret := h.secret
	power_bury(h)
	power_reset()
	again: zsp.Keyring
	zsp.keyring_init(&again, secret)
	defer zsp.keyring_destroy(&again)
	if kept, read := read_file(file_in(image, "keys"), context.temp_allocator); read {
		testing.expectf(t, zsp.keyring_load(&again, kept), "seed %d: the keys kept do not open", seed)
	}
	disk: File_Disk
	testing.expect(t, file_disk_open(&disk, image))
	roster, read := read_file(file_in(image, "roster"), context.temp_allocator)
	n: zsp.Node
	testing.expectf(t, zsp.node_init(&n, file_disk(&disk), space, &again, true, roster = roster if read else nil), "seed %d: the store opens", seed)
	defer zsp.node_destroy(&n)
	if read {
		before, _ := read_file(file_in(image, "roster.old"), context.temp_allocator)
		testing.expectf(t, zsp.node_resume(&n, before, roster), "seed %d: the roster kept is not sound", seed)
	}

	// The peer holds no roster made here that is not kept here.
	c.rosters += int(peer.roster.serial > first_serial)
	testing.expectf(t, peer.roster.serial <= n.roster.serial, "seed %d: a peer was told of roster %x, and what is kept is %x", seed, peer.roster.serial, n.roster.serial)
	// Every cell it was given opens under the keys kept.
	for id in rows {
		scan := zsp.row_scan(&peer.store, id)
		for cell in zsp.row_next(&peer.store, &scan) {
			cell := cell
			cell.body = slice.clone(cell.body, context.temp_allocator)
			c.cells += 1
			testing.expectf(t, zsp.cell_open(&again, &n.roster, &cell), "seed %d: a peer was given a cell of scope %d sealed under keys not kept", seed, zsp.row_scope(id))
		}
	}
	// Every list key the local client was given is kept.
	for scope, keys in list_keys {
		k := zsp.keyring_scope(&again, scope)
		for key in keys {
			c.list_keys += 1
			testing.expectf(t, k != nil && k.list_key == key, "seed %d: a local client was given scope %d's list key, which is not kept", seed, scope)
		}
	}
}

// What the host's thread is yet to do of the disk, all of it, in whatever order it was given: as a loop that has
// stopped writing lets it, and the stores told.
@(private = "file")
power_drain :: proc(h: ^Host) {
	for i := 0; i < 10_000 && len(power.given) > 0; i += 1 {
		power_do(h, 0)
		power_collect(h)
	}
}

@(private = "file")
power_commit :: proc(st: ^zsp.Store, n: u64, size: int) {
	zsp.store_commit(st, {{row = {1 << 32, n}, slot = 16, kind = .Value, stamp = {n, 0}, body = power_body(n, size)}})
}

// What a store opened on a directory holds of the commits power_commit made, from first to last: of each, whether it
// is there and reads back as it was written.
@(private = "file")
power_held :: proc(t: ^testing.T, dir: string, first, last: u64, size: int) -> (held: [dynamic]bool, opened: bool) {
	held = make([dynamic]bool, context.temp_allocator)
	d: File_Disk
	if !file_disk_open(&d, dir) {
		return
	}
	s: zsp.Store
	defer zsp.store_close(&s)
	if !zsp.store_open(&s, file_disk(&d)) || s.failed {
		return
	}
	for n in first ..= last {
		c, found := zsp.store_cell(&s, {1 << 32, n}, 16, .Value, {n, 0})
		append(&held, found)
		testing.expectf(t, !found || string(c.body) == string(power_body(n, size)), "commit %d reads back otherwise", n)
	}
	return held, !s.failed
}

// A crash, or power lost, while the host's thread has writes of the log still to make, one of them behind an fsync
// asked: what was acknowledged is there, and of what was not, what was written is, as far as it was written, and
// nothing after what was not, which is nowhere. Before it, the store reads back what it handed over and the thread has
// not yet written, as it is, from what it handed over: its tail buffer has moved on from it.
@(test)
a_crash_with_writes_still_queued_keeps_what_was_acknowledged :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-queued-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	defer power_reset()
	h := new(Host)
	defer free(h)
	power_hooks(h)
	power.t = t
	testing.expect(t, host_init(h, {dir = file_in(root, "a"), full = true, no_local = true}))
	power_hooks(h)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := space_open(h, space)
	power_wrap(sp)
	st := &sp.node.store
	power_drain(h)
	// Three of them, and the tail buffer moves on at the next commit (BUFFER_KEEP); and seven in one segment, of the
	// smallest tests are built with: a roll from segment 0 makes it durable at once.
	SIZE :: 30_000

	// 1 and 2 acknowledged: written, and made durable.
	power_commit(st, 1, SIZE)
	power_commit(st, 2, SIZE)
	testing.expect(t, zsp.store_sync_start(st))
	power_drain(h)
	acknowledged := zsp.store_tail(st)
	testing.expect(t, st.synced == acknowledged && acknowledged > 0, "1 and 2 acknowledged")

	// 3 written and not made durable; 4 handed to the thread, being written; 5 to 7 waiting their turn behind it, as one
	// write, and an fsync asked behind them.
	power_commit(st, 3, SIZE)
	testing.expect(t, zsp.store_flush(st) && len(power.given) == 1)
	power_do(h, 0)
	power_collect(h)
	for n in u64(4) ..= 7 {
		power_commit(st, n, SIZE)
		testing.expect(t, zsp.store_flush(st))
	}
	testing.expect(t, zsp.store_sync_start(st))
	testing.expect(t, h.disk.writes > 0 && st.synced == acknowledged, "4 to 7 yet to be written, and not acknowledged")
	for n in u64(1) ..= 7 {
		c, found := zsp.store_cell(st, {1 << 32, n}, 16, .Value, {n, 0})
		testing.expectf(t, found && string(c.body) == string(power_body(n, SIZE)), "commit %d reads back as written, live", n)
	}
	testing.expect(t, !st.failed)

	// Killed then: what was written is as it was left, and the rest is nowhere.
	killed := file_in(root, "killed")
	power_kill(sp.dir, killed)
	held, opened := power_held(t, killed, 1, 7, SIZE)
	testing.expect(t, opened, "the store opens after it was killed")
	if opened {
		testing.expectf(t, held[0] && held[1] && held[2], "what was acknowledged, and what was written, is kept through a kill: %v", held[:])
		testing.expectf(t, !held[3] && !held[4] && !held[5] && !held[6], "what was never written is not there: %v", held[:])
	}
	// Power lost then: what was acknowledged is there, and nothing after what was never written.
	cut := file_in(root, "cut")
	power_image(sp.dir, cut)
	held, opened = power_held(t, cut, 1, 7, SIZE)
	testing.expect(t, opened, "the store opens after power was lost")
	if opened {
		testing.expectf(t, held[0] && held[1] && !held[3] && !held[4] && !held[5] && !held[6], "what was acknowledged is kept through a loss of power, and nothing never written is there: %v", held[:])
	}
	power_bury(h)
}

// A host killed with commits it had not written, on a log no checkpoint was yet made of, and started again: the space,
// opening, makes its first checkpoint at once (node_init), which copies the living out of a segment mostly dead to the
// end of the log as it was found to end, where the commits lost with the kill had begun. The log reaching past them
// then, and synced past them, brings none of them back: they were never acknowledged, and the kill lost them, as SPEC
// lets it. So the power sim counts a killed host's commits by where its log is found to end before anything the store
// opened on it writes (power_replays), not by the store's tail once it has opened. (The crash sweep's seed 17601274 at
// the ci sizes, which read the tail once the space had opened, and held the store to six commits the kill had lost.)
@(test)
what_a_store_writes_as_it_opens_brings_back_nothing_a_kill_lost :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-reopened-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	defer power_reset()
	h := new(Host)
	defer free(h)
	dir := file_in(root, "a")
	power_hooks(h)
	power.t = t
	testing.expect(t, host_init(h, {dir = dir, full = true, no_local = true}))
	power_hooks(h)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := power_open(h, space)
	power_wrap(sp)
	st := &sp.node.store
	power_drain(h)
	testing.expect(t, st.generation == 0, "no checkpoint is made of a store with nothing in it")
	size := max(zsp.SEGMENT / 128, 64)
	commit :: proc(h: ^Host, st: ^zsp.Store, row, stamp: u64, size: int) {
		zsp.store_commit(st, {{row = {1 << 32, row}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = power_body(stamp, size)}})
		zsp.store_flush(st)
		power_drain(h)
	}

	// Rows 1 to 8 once, and row 9 over and over until the log goes on from segment 0, which is then mostly dead; all
	// of it acknowledged. Then rows 10 and 11, never written.
	stamp := u64(1)
	for row in u64(1) ..= 8 {
		commit(h, st, row, stamp, size)
		stamp += 1
	}
	for i := 0; i < 1000 && zsp.store_tail(st) < zsp.SEGMENT; i += 1 {
		commit(h, st, 9, stamp, size)
		stamp += 1
	}
	testing.expect(t, zsp.store_sync(st))
	acknowledged := zsp.store_tail(st)
	testing.expect(t, st.synced == acknowledged && acknowledged > zsp.SEGMENT, "segment 0 left, and all acknowledged")
	nine := stamp - 1
	zsp.store_commit(st, {{row = {1 << 32, 10}, slot = 16, kind = .Value, stamp = {stamp, 0}, body = power_body(stamp, size)}})
	zsp.store_commit(st, {{row = {1 << 32, 11}, slot = 16, kind = .Value, stamp = {stamp + 1, 0}, body = power_body(stamp + 1, size)}})
	lost := zsp.store_tail(st)
	testing.expect(t, lost > acknowledged && st.synced == acknowledged && st.generation == 0, "10 and 11 not acknowledged, and still no checkpoint")

	// Killed, and started again on what it left.
	next := file_in(root, "b")
	space_dir := file_in(next, filepath.base(sp.dir))
	power_kill(sp.dir, space_dir)
	key, _ := os.read_entire_file(file_in(dir, "device.key"), context.temp_allocator)
	_ = os.write_entire_file(file_in(next, "device.key"), key)
	power_bury(h)
	replayed := power_replays(space_dir, file_in(root, "probe"))
	testing.expect_value(t, replayed, acknowledged)
	h^ = {}
	power_hooks(h)
	testing.expect(t, host_init(h, {dir = next, full = true, no_local = true}))
	power_hooks(h)
	sp = power_open(h, space)
	power_wrap(sp)
	testing.expect(t, sp != nil && !sp.node.failed, "the space opens again after it was killed")
	if sp == nil {
		return
	}
	st = &sp.node.store
	opened := zsp.store_tail(st)
	testing.expectf(t, st.generation > 0 && opened >= lost, "a store opened on a log with no checkpoint makes one at once, and writes past where what the kill lost ended: to %d, past %d", opened, lost)
	testing.expect(t, zsp.store_sync(st) && st.synced >= lost)

	// Power lost then: synced past where 10 and 11 ended, and neither is there; all that was acknowledged is.
	cut := file_in(root, "cut")
	power_image(sp.dir, cut)
	power_bury(h)
	d: File_Disk
	testing.expect(t, file_disk_open(&d, cut))
	s: zsp.Store
	testing.expect(t, zsp.store_open(&s, file_disk(&d)) && !s.failed, "the store opens after power was lost")
	defer zsp.store_close(&s)
	for row in u64(1) ..= 11 {
		got := u64(0)
		scan := zsp.row_scan(&s, {1 << 32, row}, 16, 16)
		for c in zsp.row_next(&s, &scan) {
			got = max(got, c.stamp.time)
			testing.expectf(t, string(c.body) == string(power_body(c.stamp.time, size)), "row %d's value of %d reads back otherwise", row, c.stamp.time)
		}
		want := row if row <= 8 else nine if row == 9 else 0
		testing.expectf(t, got == want, "row %d holds %d, not %d", row, got, want)
	}
}

// A write of the log the host's thread could not make fails the store: no write asked after it is made, should the
// thread have been handed any, so that nothing follows a hole; the fsync asked after it fails, and with it everything
// it was to make durable; and the store's next write fails.
@(test)
a_write_the_thread_could_not_make_fails_the_store :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-unwritten-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	defer power_reset()
	q: testlog.Quiet // what the host says of its disk failing is meant
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test)
	h := new(Host)
	defer free(h)
	power_hooks(h)
	power.t = t
	testing.expect(t, host_init(h, {dir = file_in(root, "a"), full = true, no_local = true}))
	power_hooks(h)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := space_open(h, space)
	power_wrap(sp)
	st := &sp.node.store
	power_drain(h)
	power_commit(st, 1, 100)
	testing.expect(t, zsp.store_flush(st))
	// Segment 0 made, which the store, made by this first write, asked to be made as it wrote, the write handed over to
	// be made after it (a_write_waits_not_for_its_segment_s_making).
	for i := len(power.given) - 1; i >= 0; i -= 1 {
		if power.given[i].make {
			power_do(h, i)
		}
	}
	power_collect(h)
	// The write, given; beside it perhaps the next segment, being made before it is needed, which writes nothing.
	first: ^Disk_Op
	for op in power.given {
		if !op.make {
			testing.expect(t, first == nil && !op.sync, "one write given, and nothing else of the log")
			first = op
		}
	}
	testing.expect(t, first != nil)
	power_commit(st, 2, 100)
	testing.expect(t, zsp.store_sync_start(st)) // 2 written behind 1, then an fsync of both
	for op, i in power.given {
		if op == first {
			ordered_remove(&power.given, i)
			break
		}
	}
	first.ok = false // as a disk that could not
	disk_done(h, first)
	power_collect(h)
	power_drain(h)
	size, serr := os.file_size(sp.disk.active)
	testing.expectf(t, serr == nil && size == 0, "nothing written after the write that failed: %d bytes there", size)
	testing.expect(t, st.failed && st.synced == 0, "the store failed, and acknowledged nothing")
	testing.expect(t, !zsp.store_flush(st), "and writes nothing more")
	power_bury(h)
}

// The writes handed to the host's thread and not yet made come to DISK_QUEUED at most, but for the last: past it the
// loop waits for the thread, as it would for a disk that cannot keep up. And what was waited for is all there after.
@(test)
writes_handed_over_are_held_to_what_may_be_held :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-held-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	defer power_reset()
	h := new(Host)
	defer free(h)
	power_hooks(h)
	power.t = t
	testing.expect(t, host_init(h, {dir = file_in(root, "a"), full = true, no_local = true}))
	power_hooks(h)
	@(thread_local) waited: int
	waited = 0
	h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
		waited += 1
		for op, i in power.given {
			if op.file == for_ {
				power_do(h, i)
				return
			}
		}
		if len(power.given) > 0 {
			power_do(h, 0) // what that waits for
		}
	}
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := space_open(h, space)
	st := &sp.node.store
	power_drain(h)
	SIZE :: 4000
	most := 0
	n := u64(1)
	for ; zsp.store_tail(st) < DISK_QUEUED + 2 << 20; n += 1 {
		power_commit(st, n, SIZE)
		testing.expect(t, zsp.store_flush(st))
		most = max(most, h.disk.queued)
	}
	testing.expectf(t, waited > 0 && most <= DISK_QUEUED + 2 * SIZE, "handed over at most %d bytes, against %d, having waited %d times", most, DISK_QUEUED, waited)
	testing.expect(t, zsp.store_sync_start(st))
	power_drain(h)
	testing.expect(t, !st.failed && !zsp.store_unsynced(st))
	for m in u64(1) ..< n {
		c, found := zsp.store_cell(st, {1 << 32, m}, 16, .Value, {m, 0})
		if !found || string(c.body) != string(power_body(m, SIZE)) {
			testing.expectf(t, false, "commit %d does not read back as written", m)
			break
		}
	}
	power_bury(h)
}

// What the log's writes come to that no fsync has kept is held to DISK_UNSYNCED, where there is such a bound, though
// the store asks for no sync: from half of it the loop asks an fsync of its own, and past it waits for one. And what
// was waited for is all there after, and kept by the store's sync.
@(test)
writes_not_yet_synced_are_held_to_what_may_be :: proc(t: ^testing.T) {
	when DISK_UNSYNCED == 0 {
		return
	}
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-unsynced-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	defer power_reset()
	h := new(Host)
	defer free(h)
	power_hooks(h)
	power.t = t
	testing.expect(t, host_init(h, {dir = file_in(root, "a"), full = true, no_local = true}))
	power_hooks(h)
	@(thread_local) waited: int
	waited = 0
	h.disk.waiting = proc(h: ^Host, _: ^Disk_File) {
		waited += 1
		if len(power.given) > 0 {
			power_do(h, 0) // in the order given: the writes, then the fsync after them
		}
	}
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	sp := space_open(h, space)
	st := &sp.node.store
	power_drain(h)
	SIZE :: 4000
	most: u64
	n := u64(1)
	for ; zsp.store_tail(st) < 3 * DISK_UNSYNCED; n += 1 {
		power_commit(st, n, SIZE)
		testing.expect(t, zsp.store_flush(st))
		unsynced: u64
		for x in h.disk.files {
			unsynced += x.written - x.kept
		}
		most = max(most, unsynced)
	}
	testing.expectf(t, waited > 0 && most <= DISK_UNSYNCED + 2 * SIZE && st.synced == 0, "written and not yet kept by an fsync, at most %d bytes, against %d, having waited %d times; the store's synced %d", most, DISK_UNSYNCED, waited, st.synced)
	testing.expect(t, zsp.store_sync_start(st))
	power_drain(h)
	testing.expect(t, !st.failed && !zsp.store_unsynced(st))
	for m in u64(1) ..< n {
		c, found := zsp.store_cell(st, {1 << 32, m}, 16, .Value, {m, 0})
		if !found || string(c.body) != string(power_body(m, SIZE)) {
			testing.expectf(t, false, "commit %d does not read back as written", m)
			break
		}
	}
	power_bury(h)
}
