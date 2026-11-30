#+build !js
package zsp

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"
import "core:time"
import "../tests/sweep"

// Called first in each seed of a seeded sim, as `sweep_seed(t, "ZSP_POWER_FIRST", "ZSP_POWER_SEEDS", seed)`: should the
// seed fail or never end, the one command that runs it alone again is said (see tests/sweep), from here, a line
// testlog.quiet passes on.
@(private, deferred_out = sweep_end)
sweep_seed :: proc(t: ^testing.T, first, seeds: string, seed: u64, loc := #caller_location) -> ^Sweep_Seed {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // nothing of a seed's own is left to pile up over thousands
	// The heap's, not the test's: the seed's command outlives what the test checks it let go of, should it stop short.
	h := runtime.heap_allocator()
	s := new(Sweep_Seed, h)
	s^ = {t = t, errors = t.error_count, seed = {seed = seed, file = loc.file_path, line = loc.line}}
	s.seed.command = sweep.command("zsp", loc.procedure, first, seeds, seed, sweep_built(), h)
	// Once the test is over, however it ended: on the runner's own thread, should it have crashed.
	testing.cleanup(t, proc(p: rawptr) {
		s := (^Sweep_Seed)(p)
		if !s.ended {
			log.errorf("seed %d stopped short, crashed or failed outright; rerun alone: %s", s.seed.seed, s.seed.command)
			sweep_forget(s)
		}
		free(s, runtime.heap_allocator())
	}, s)
	sweep.begin(&s.seed)
	// As ./x selftest asks, that ./x crash says a seed that hangs.
	for os.get_env("ZSP_SWEEP_HANG", context.temp_allocator) == fmt.tprintf("%s.%s:%d", "zsp", loc.procedure, seed) {
		time.sleep(10 * time.Millisecond)
	}
	return s
}

@(private = "file")
Sweep_Seed :: struct {
	t:      ^testing.T,
	errors: int, // the test's, as the seed began
	ended:  bool,
	seed:   sweep.Seed,
}

@(private = "file")
sweep_end :: proc(s: ^Sweep_Seed) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	s.ended = true
	// As ./x selftest asks, that ./x crash says each seed that fails, and only those.
	testing.expectf(s.t, os.get_env("ZSP_SWEEP_FAIL", context.temp_allocator) != fmt.tprint(s.seed.seed), "seed %d failing, as ZSP_SWEEP_FAIL asks", s.seed.seed)
	if s.t.error_count > s.errors {
		log.errorf("seed %d failed; rerun alone: %s", s.seed.seed, s.seed.command)
	}
	sweep_forget(s)
}

// Watched no longer, and its command let go of: all that is kept of a seed that ended, until its test does, is s.
@(private = "file")
sweep_forget :: proc(s: ^Sweep_Seed) {
	sweep.end(&s.seed)
	delete(s.seed.command, runtime.heap_allocator())
	s.seed.command = ""
}

// Every parameter of the store, as this was built: what sets its sizes, and when it rolls, checkpoints and reclaims.
@(private)
sweep_built :: proc() -> string {
	return fmt.tprintf(
		"-define:ZSP_SEGMENT=%d -define:ZSP_EXTENT=%d -define:ZSP_LOG_BLOCK=%d -define:ZSP_LOCAL_KEEP=%d -define:ZSP_QUIET_TAIL=%d -define:ZSP_GC_HOT=%d -define:ZSP_GC_DEAD=%d -define:ZSP_LOOSE=%d -define:ZSP_ALIKE=%d -define:ZSP_REDELETE_AFTER=%d -define:ZSP_CHECKPOINT_DIRTY=%d",
		SEGMENT, EXTENT, LOG_BLOCK, LOCAL_KEEP, QUIET_TAIL, GC_HOT, GC_DEAD, LOOSE, ALIKE, REDELETE_AFTER, CHECKPOINT_DIRTY,
	)
}
