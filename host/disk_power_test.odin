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

@(private = "file")
Noted_Kind :: enum u8 {
	Write,
	Cut,
	Made,
	Removed,
	Saved,
}

@(private = "file")
Noted :: struct {
	path:    string,
	gen:     int,
	kind:    Noted_Kind,
	at:      i64,
	bytes:   []byte,
	durable: bool,
}

@(private = "file")
Power_File :: struct {
	path: string,
	gen:  int,
}

@(private = "file")
Power :: struct {
	given:    [dynamic]^Disk_Op,
	noted:    [dynamic]Noted,
	files:    map[^os.File]Power_File,
	gens:     map[string]int,
	dir:      string,
	inner:    zsp.Disk,
	asked:    map[u64]int,
	on:       bool,
	dead:     bool,
	syncs:    int,
	dirs:     int,
	failing:  bool,
	opening:  bool,
	twice:    int,
	under:    int,
	removals: int,
	saves:    int,
	t:        ^testing.T,
	seed:     u64,
}

@(private = "file", thread_local)
power: Power

@(private = "file")
power_of :: proc(f: ^os.File) -> Power_File {
	path := filepath.base(os.name(f))
	if pf, known := power.files[f]; known && pf.path == path {
		return pf
	}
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
		delete(was.path)
	}
	power.files[f] = {strings.clone(name), power.gens[name] or_else 0}
}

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

@(private = "file")
power_keep :: proc(sp: ^Space) {
	keys := zsp.keyring_save(&sp.keys)
	append(&power.noted, Noted{path = strings.clone("keys"), kind = .Saved})
	at := len(power.noted) - 1
	saved := file_disk_make(&sp.disk) && save(file_in(sp.dir, "keys"), keys)
	kept, read := read_file(file_in(sp.dir, "keys"), context.temp_allocator)
	power.noted[at].durable = saved && read && string(kept) == string(keys)
}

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

@(private = "file")
power_do :: proc(h: ^Host, i: int) {
	op := power.given[i]
	unordered_remove(&power.given, i)
	power.twice += int(op.file.closing && !power.dead)
	if power.failing && !power.dead && !power.opening && rand.int_max(12) == 0 {
		op.ok = false
		disk_done(h, op)
		return
	}
	disk_do(h, op)
	disk_done(h, op)
}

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

@(private = "file")
power_image :: proc(dir, into: string) {
	os.make_directory_all(into)
	noted := make(map[string]bool, context.temp_allocator)
	for w in power.noted {
		if w.kind != .Saved {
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
	slice.sort(paths)
	for path in paths {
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
			continue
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
	if t.error_count == 0 && SEEDS > 1 {
		testing.expectf(t, c.kills > 0 && c.rolled > 0 && c.twice > 0 && c.syncs > 0 && c.dirs > 0 && c.removals > 0 && c.saves > 0 && c.live_reads > 0 && c.failures > 0 && c.closes > 0 && c.under > 0 && c.ahead > 0 && c.zeros > 0, "killed %d times, %d with a segment gone on from not yet durable; fsyncs of a file let go of meanwhile %d, %d made, %d of them of the store's directory; %d segments removed found kept removed as a sync was counted on; %d keys saved found kept so; %d values read back live; %d stores failed; %d spaces closed and opened again; %d writes given under an fsync of their file; %d stores opened beside a segment made ahead with nothing in it; %d powered off once the log went on to segment 1, nothing yet synced", c.kills, c.rolled, c.twice, c.syncs, c.dirs, c.removals, c.saves, c.live_reads, c.failures, c.closes, c.under, c.ahead, c.zeros)
	}
}

@(test)
a_power_run_is_its_seeds_alone :: proc(t: ^testing.T) {
	RUNS :: 2
	alone := power_runs(t, 0, RUNS, false)
	base, _ := os.temp_directory(context.temp_allocator)
	made: [RUNS]string
	for seed in 0 ..< u64(RUNS) {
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

@(private = "file")
power_live :: proc(h: ^Host, sp: ^Space, n: u64, size: int) -> (read: int, refused: bool) {
	st := &sp.node.store
	scan := zsp.row_scan(st, {1 << 32, n}, 16, 16)
	for c in zsp.row_next(st, &scan) {
		if c.body == nil && st.failed && disk_owner_failed(h, sp.disk.id) {
			return read, true
		}
		if string(c.body) != string(power_body(c.stamp.time, size)) {
			testing.expectf(power.t, false, "seed %d: row %d's value of %d reads back otherwise, live", power.seed, n, c.stamp.time)
		}
		read += 1
	}
	return read, false
}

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

@(private = "file")
power_runs :: proc(t: ^testing.T, first, runs: u64, defined := true, loc := #caller_location) -> Power_Counts {
	kills, twice, syncs, dirs, removals, saves, rolled, live_reads, failures, closes, under, ahead, zeros := 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
	q: testlog.Quiet
	defer testlog.destroy(&q)
	context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true)
	for seed in first ..< first + runs {
		testlog.forget(&q)
		sweep_seed(t, defined ? "ZSP_HOST_POWER_FIRST" : "", defined ? "ZSP_HOST_POWER_SEEDS" : "", seed, loc)
		testing.expectf(t, sweep.temp_held() < 1 << 20, "seed %d begins with %d bytes still held of those before it", seed, sweep.temp_held())
		defer free_all(context.temp_allocator)
		base, _ := os.temp_directory(context.temp_allocator)
		root, err := os.make_directory_temp(base, "zsp-power-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(root)
		defer os.remove_all(root)
		state := rand.create(seed + 9100)
		context.random_generator = rand.default_random_generator(&state)
		_ = rand.uint64()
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
		kept: map[u64]u64
		defer delete(kept)
		lives := 1 + rand.int_max(3)
		failing := rand.int_max(3) == 0
		power.failing = failing
		slow := rand.int_max(2) == 0
		quick := false
		if seed % 8 == 3 {
			st := &sp.node.store
			lives, quick, power.failing = 1, true, false
			past := u64(rand.int_max(4) * size + 1)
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
					if rand.int_max(2) == 0 {
						zsp.store_sync(st)
					} else {
						zsp.store_checkpoint(st)
					}
					if rand.int_max(8) == 0 {
						break steps_loop
					}
				case r < 74:
					owner := sp.disk.id
					count(&wrote, &kept, st.synced)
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
					read, _ := power_live(h, sp, u64(rand.int_max(ROWS)) + 1, size)
					live_reads += read
				case:
					power_collect(h)
				}
				if step % 5 == 0 {
					power_collect(h)
					file_disk_settle(&sp.disk)
				}
				if st.failed {
					failures += 1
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
			if rand.int_max(2) == 0 {
				for i := 0; i < 4000 && len(sp.disk.rolled) == 0; i += 1 {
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
					zsp.store_sync_start(&sp.node.store)
					if rand.int_max(4) != 0 {
						zsp.store_sync(&sp.node.store)
					} else {
						zsp.store_checkpoint(&sp.node.store)
					}
					quick = rand.int_max(2) == 0
				}
			}
			if t.error_count > 0 || sp == nil {
				break
			}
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
	testing.expect_value(t, len(power.given), 1)
	first := power.given[0]
	clear(&power.given)
	first.ok = false
	disk_done(&h, first)
	disk_advance(&h)
	testing.expect(t, len(h.disk.files) == 1 && len(power.given) == 1, "still open, the second given")
	second := power.given[0]
	clear(&power.given)
	testing.expect(t, os.sync(second.file.file) == nil, "a file asked an fsync is open")
	second.ok = true
	disk_done(&h, second)
	disk_advance(&h)
	testing.expect_value(t, len(h.disk.files), 0)
	_ = disk_file(&h, f)
	testing.expect(t, !disk_known(&h, id), "a file closed is not taken for whatever has its handle's address now")
	testing.expect(t, len(h.disk.answers) == 2 && !h.disk.answers[0].ok && !h.disk.answers[1].ok, "the second fails, as the first did")
	disk_end(&h)
}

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
				op.ok = false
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
		make_it(&h, write, failing)
		testing.expect(t, len(power.given) == 0 && len(h.disk.answers) == 0, "the fsync after waits for the one under way; nothing said yet")
		make_it(&h, under)
		testing.expect_value(t, len(power.given), 1)
		make_it(&h, pop(&power.given))
		testing.expect(t, len(h.disk.answers) == 2 && h.disk.answers[0].token == 1 && h.disk.answers[1].token == 2, "both said, in turn")
		testing.expect(t, h.disk.answers[0].ok == !failing && h.disk.answers[1].ok == !failing, "and failed if the write did")
		testing.expect_value(t, disk_owner_failed(&h, 1), failing)
		got, _ := os.read_entire_file(file_in(dir, "x"), context.temp_allocator)
		testing.expect_value(t, string(got), "one" if failing else "onetwo")
		testing.expect_value(t, disk_release(&h, f), 0)
		disk_end(&h)
	}
}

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
				gone_first ||= !os.exists(os.name(op.file.file))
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
	testing.expect(t, zsp.store_sync_start(st) && len(power.given) > 0)
	first := segment_path(&sp.disk, 0)
	st.disk.log_drop(st.disk.data, 0)
	testing.expect(t, !gone_first, "made before the segment went")
	testing.expect(t, !os.exists(first) && len(sp.disk.unremoved) == 0)
	when ODIN_OS != .Windows {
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

@(test)
a_removal_put_off_is_kept_once_made :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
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
			testing.expect(t, synced(&h, st, at_once))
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
		testing.expect(t, disk.log_write(disk.data, 0, full))
		testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, full))
		testing.expect_value(t, len(d.rolled), 0)
		testing.expect(t, disk.log_sync_start(disk.data, 7))
		for i := len(power.given) - 1; i >= 0; i -= 1 {
			if power.given[i].make {
				power_do(&h, i)
			}
		}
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
			op.ok = false
			disk_done(&h, op)
			disk_advance(&h)
		}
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

@(private = "file", thread_local)
coming_waits: int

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
		Made,
		By_The_Loop,
		Never,
		Again,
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
		file_disk_ahead(&d, base)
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
		for op in power.given {
			testing.expectf(t, op.make, "%v: given before its segment is made: a write %v, an fsync %v, of the directory %v", how, !op.sync, op.sync && op.file.dir == "", op.file.dir != "")
		}
		if how == .Never {
			testing.expect(t, os.make_directory(segment_path(&d, 0)) == nil)
		}
		for op, i in power.given {
			if op.make {
				if how == .Made {
					power_do(&h, i)
				} else {
					unordered_remove(&power.given, i)
					op.ok = false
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

@(private = "file", thread_local)
coming_unmade: bool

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
		Log_Sync_Unmade,
		Read,
		Ahead,
		Roll,
		Drop,
	}
	for then in Then {
		at := file_in(dir, fmt.tprint(then))
		testing.expect(t, os.make_directory(at) == nil)
		h: Host
		h.disk.hook = power_give
		h.disk.waiting = proc(h: ^Host, for_: ^Disk_File) {
			coming_waits += 1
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
				op.ok = false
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
		want := "first"
		closed := false
		token := u64(0)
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
			testing.expect(t, os.make_directory(path) == nil)
			testing.expect(t, !disk.log_sync(disk.data), "a sync had at once of a segment never made")
			testing.expect(t, !disk.log_write(disk.data, 5, transmute([]byte)string("next")), "a write after one that could not be made")
			testing.expect(t, !disk.log_sync(disk.data), "a sync after one that failed")
		case .Read:
			into: [10]byte
			testing.expectf(t, disk.log_read(disk.data, 0, into[:5]) == .Read && string(into[:5]) == "first", "%v: what was written is read back: %q", then, string(into[:5]))
			testing.expect_value(t, disk.log_read(disk.data, 0, into[:]), zsp.Log_Read.Absent)
			testing.expect_value(t, disk.log_read(disk.data, 100, into[:]), zsp.Log_Read.Absent)
			testing.expect_value(t, coming_waits, 0)
		case .Ahead:
			file_disk_ahead(&d, 5)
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
	testing.expect(t, file_disk_open(&d, dir))
	d.host = &h
	disk := file_disk(&d)
	full := make([]byte, zsp.SEGMENT)
	defer delete(full)
	full[0] = 0x42
	testing.expect(t, disk.log_write(disk.data, 0, full))
	testing.expect(t, disk.log_write(disk.data, zsp.SEGMENT, full[:100]))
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
	testing.expect(t, os.remove(file_in(dir, "00000000.log")) == nil)
	d2: File_Disk
	testing.expect(t, file_disk_open(&d2, dir))
	s: zsp.Store
	testing.expect(t, !zsp.store_open(&s, file_disk(&d2)), "store opened with empty tree, non-empty segment 1, and no segment 0")
	zsp.store_close(&s)
	testing.expect(t, os.write_entire_file(file_in(dir, "00000001.log"), []byte{}) == nil)
	d3: File_Disk
	testing.expect(t, file_disk_open(&d3, dir))
	s3: zsp.Store
	testing.expect(t, zsp.store_open(&s3, file_disk(&d3)), "store refused with empty tree, segment 1 made ahead with nothing in it, and no segment 0")
	testing.expect_value(t, zsp.store_tail(&s3), 0)
	zsp.store_close(&s3)
}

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

	testing.expect(t, disk.log_replayed(disk.data, 4 * zsp.SEGMENT))
	replayed := make([dynamic]u64, context.temp_allocator)
	for r in d.rolled {
		append(&replayed, r.number)
	}
	testing.expectf(t, len(replayed) == 1 + len(in_order) && replayed[0] == 4 && slice.equal(replayed[1:], in_order), "segments replayed from 4 on, asked to be made durable in the order %v", replayed[:])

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

@(test)
a_replayed_segment_that_cannot_be_had_fails_the_open :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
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
			zsp.store_close(&s)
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
		zsp.store_close(&s)
		disk_end(&h)
	}
}

@(test)
keys_after_a_roster_not_kept_are_not_kept :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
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
		_ = zsp.read_u64(&f)
		for f.pos < len(f.buf) && !f.bad {
			scope := zsp.Scope(zsp.read_varint(&f))
			flags := zsp.read_u8(&f)
			key: zsp.Key32
			copy(key[:], zsp.read_take(&f, 32))
			if flags & zsp.FLOORED != 0 {
				_ = zsp.read_u64(&f)
			}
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
	seedkey: zsp.Key32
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
	peer.now = sp.node.now
	defer zsp.node_destroy(&peer)
	testing.expect(t, zsp.node_adopt(&peer, first))
	ours := zsp.session_open(&sp.node, .Peer, false, peer_keys.device)
	theirs := zsp.session_open(&peer, .Peer, true, sp.keys.device)
	local := open_local_session(t, sp, space, {{0, {.Read, .Write}, 0, nil}})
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
			told_pump(ours, theirs)
			told_list_keys(local, &list_keys)
			c.at_once += 1
			break
		}
		if sp.node.failed {
			break
		}
	}
	told_pump(ours, theirs)
	told_list_keys(local, &list_keys)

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

	c.rosters += int(peer.roster.serial > first_serial)
	testing.expectf(t, peer.roster.serial <= n.roster.serial, "seed %d: a peer was told of roster %x, and what is kept is %x", seed, peer.roster.serial, n.roster.serial)
	for id in rows {
		scan := zsp.row_scan(&peer.store, id)
		for cell in zsp.row_next(&peer.store, &scan) {
			cell := cell
			cell.body = slice.clone(cell.body, context.temp_allocator)
			c.cells += 1
			testing.expectf(t, zsp.cell_open(&again, &n.roster, &cell), "seed %d: a peer was given a cell of scope %d sealed under keys not kept", seed, zsp.row_scope(id))
		}
	}
	for scope, keys in list_keys {
		k := zsp.keyring_scope(&again, scope)
		for key in keys {
			c.list_keys += 1
			testing.expectf(t, k != nil && k.list_key == key, "seed %d: a local client was given scope %d's list key, which is not kept", seed, scope)
		}
	}
}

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
	SIZE :: 30_000

	power_commit(st, 1, SIZE)
	power_commit(st, 2, SIZE)
	testing.expect(t, zsp.store_sync_start(st))
	power_drain(h)
	acknowledged := zsp.store_tail(st)
	testing.expect(t, st.synced == acknowledged && acknowledged > 0, "1 and 2 acknowledged")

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

	killed := file_in(root, "killed")
	power_kill(sp.dir, killed)
	held, opened := power_held(t, killed, 1, 7, SIZE)
	testing.expect(t, opened, "the store opens after it was killed")
	if opened {
		testing.expectf(t, held[0] && held[1] && held[2], "what was acknowledged, and what was written, is kept through a kill: %v", held[:])
		testing.expectf(t, !held[3] && !held[4] && !held[5] && !held[6], "what was never written is not there: %v", held[:])
	}
	cut := file_in(root, "cut")
	power_image(sp.dir, cut)
	held, opened = power_held(t, cut, 1, 7, SIZE)
	testing.expect(t, opened, "the store opens after power was lost")
	if opened {
		testing.expectf(t, held[0] && held[1] && !held[3] && !held[4] && !held[5] && !held[6], "what was acknowledged is kept through a loss of power, and nothing never written is there: %v", held[:])
	}
	power_bury(h)
}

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

@(test)
a_write_the_thread_could_not_make_fails_the_store :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-unwritten-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	defer power_reset()
	q: testlog.Quiet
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
	for i := len(power.given) - 1; i >= 0; i -= 1 {
		if power.given[i].make {
			power_do(h, i)
		}
	}
	power_collect(h)
	first: ^Disk_Op
	for op in power.given {
		if !op.make {
			testing.expect(t, first == nil && !op.sync, "one write given, and nothing else of the log")
			first = op
		}
	}
	testing.expect(t, first != nil)
	power_commit(st, 2, 100)
	testing.expect(t, zsp.store_sync_start(st))
	for op, i in power.given {
		if op == first {
			ordered_remove(&power.given, i)
			break
		}
	}
	first.ok = false
	disk_done(h, first)
	power_collect(h)
	power_drain(h)
	size, serr := os.file_size(sp.disk.active)
	testing.expectf(t, serr == nil && size == 0, "nothing written after the write that failed: %d bytes there", size)
	testing.expect(t, st.failed && st.synced == 0, "the store failed, and acknowledged nothing")
	testing.expect(t, !zsp.store_flush(st), "and writes nothing more")
	power_bury(h)
}

@(test)
a_value_whose_write_failed_reads_back_as_the_store_failing :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-unread-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(root)
	defer os.remove_all(root)
	defer power_reset()
	q: testlog.Quiet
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
	size := max(zsp.SEGMENT / 128, 64)
	first: ^Disk_Op
	last := u64(0)
	for first == nil && last < 10_000 {
		last += 1
		power_commit(st, last, size)
		testing.expect(t, zsp.store_flush(st))
		for op in power.given {
			if !op.make && !op.sync && op.segment * zsp.SEGMENT + u64(op.at) + u64(len(op.bytes)) <= st.buf_base {
				first = op
			}
		}
	}
	testing.expect(t, first != nil, "a write handed to the host and not yet made, of what the store holds no more")
	if first == nil {
		power_bury(h)
		return
	}
	for n in 1 ..= last {
		read, refused := power_live(h, sp, n, size)
		testing.expectf(t, read == 1 && !refused && !st.failed, "value %d, handed to the host and written or not, reads back as it was", n)
	}
	for op, i in power.given {
		if op == first {
			ordered_remove(&power.given, i)
			break
		}
	}
	first.ok = false
	disk_done(h, first)
	power_collect(h)
	testing.expect(t, !st.failed && disk_owner_failed(h, sp.disk.id), "the host failed the write, and the store is not yet told")
	refusals := 0
	for n in 1 ..= last {
		read, refused := power_live(h, sp, n, size)
		testing.expectf(t, read + int(refused) == 1, "value %d reads back once, or as the store failing", n)
		refusals += int(refused)
	}
	testing.expect(t, refusals > 0 && st.failed, "a value whose write failed reads back as nothing, the store failing, never as another")
	power_bury(h)
}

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
			power_do(h, 0)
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
			power_do(h, 0)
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
