package host

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"
import "core:time"
import "../tests/sweep"
import "../zsp"

@(private, deferred_out = sweep_end)
sweep_seed :: proc(t: ^testing.T, first, seeds: string, seed: u64, loc := #caller_location) -> ^Sweep_Seed {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	h := runtime.heap_allocator()
	s := new(Sweep_Seed, h)
	s^ = {t = t, errors = t.error_count, seed = {seed = seed, file = loc.file_path, line = loc.line}}
	s.seed.command = sweep.command("host", loc.procedure, first, seeds, seed, sweep_built(), h)
	testing.cleanup(t, proc(p: rawptr) {
		s := (^Sweep_Seed)(p)
		if !s.ended {
			log.errorf("seed %d stopped short, crashed or failed outright; rerun alone: %s", s.seed.seed, s.seed.command)
			sweep_forget(s)
		}
		free(s, runtime.heap_allocator())
	}, s)
	sweep.begin(&s.seed)
	for os.get_env("ZSP_SWEEP_HANG", context.temp_allocator) == fmt.tprintf("%s.%s:%d", "host", loc.procedure, seed) {
		time.sleep(10 * time.Millisecond)
	}
	return s
}

@(private = "file")
Sweep_Seed :: struct {
	t:      ^testing.T,
	errors: int,
	ended:  bool,
	seed:   sweep.Seed,
}

@(private = "file")
sweep_end :: proc(s: ^Sweep_Seed) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	s.ended = true
	testing.expectf(s.t, os.get_env("ZSP_SWEEP_FAIL", context.temp_allocator) != fmt.tprint(s.seed.seed), "seed %d failing, as ZSP_SWEEP_FAIL asks", s.seed.seed)
	if s.t.error_count > s.errors {
		log.errorf("seed %d failed; rerun alone: %s", s.seed.seed, s.seed.command)
	}
	sweep_forget(s)
}

@(private = "file")
sweep_forget :: proc(s: ^Sweep_Seed) {
	sweep.end(&s.seed)
	delete(s.seed.command, runtime.heap_allocator())
	s.seed.command = ""
}

@(private = "file")
sweep_built :: proc() -> string {
	return fmt.tprintf(
		"-define:ZSP_SEGMENT=%d -define:ZSP_EXTENT=%d -define:ZSP_LOG_BLOCK=%d -define:ZSP_LOCAL_KEEP=%d -define:ZSP_QUIET_TAIL=%d -define:ZSP_GC_HOT=%d -define:ZSP_GC_DEAD=%d -define:ZSP_LOOSE=%d -define:ZSP_ALIKE=%d -define:ZSP_REDELETE_AFTER=%d -define:ZSP_CHECKPOINT_DIRTY=%d -define:ZSP_BOUND=%d -define:ODIN_NBIO_QUEUE_SIZE=%d",
		zsp.SEGMENT, zsp.EXTENT, zsp.LOG_BLOCK, zsp.LOCAL_KEEP, zsp.QUIET_TAIL, zsp.GC_HOT, zsp.GC_DEAD,
		#config(ZSP_LOOSE, 128), #config(ZSP_ALIKE, 16),
		zsp.REDELETE_AFTER, zsp.CHECKPOINT_DIRTY, zsp.MAX_BOUND, #config(ODIN_NBIO_QUEUE_SIZE, 2048),
	)
}
