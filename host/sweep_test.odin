package host

import "core:fmt"
import "core:testing"
import "../tests/sweep"
import "../zsp"

// Called first in each seed of a seeded sim, as zsp's sweep_seed is: should the seed fail or never end, the one command
// that runs it alone again is said (see tests/sweep).
@(private, deferred_out = sweep.end)
sweep_seed :: proc(t: ^testing.T, first, seeds: string, seed: u64, loc := #caller_location) -> ^sweep.Seed {
	return sweep.begin(t, "host", sweep_built, first, seeds, seed, loc)
}

// Every parameter of the store, as this was built, and of the host's loop.
@(private = "file")
sweep_built :: proc() -> string {
	return fmt.tprintf(
		"-define:ZSP_SEGMENT=%d -define:ZSP_EXTENT=%d -define:ZSP_LOG_BLOCK=%d -define:ZSP_LOCAL_KEEP=%d -define:ZSP_QUIET_TAIL=%d -define:ZSP_GC_HOT=%d -define:ZSP_GC_DEAD=%d -define:ZSP_LOOSE=%d -define:ZSP_ALIKE=%d -define:ZSP_REDELETE_AFTER=%d -define:ODIN_NBIO_QUEUE_SIZE=%d",
		zsp.SEGMENT, zsp.EXTENT, zsp.LOG_BLOCK, zsp.LOCAL_KEEP, zsp.QUIET_TAIL, zsp.GC_HOT, zsp.GC_DEAD,
		#config(ZSP_LOOSE, 128), #config(ZSP_ALIKE, 16), // zsp/tidy.odin's, which it keeps to itself
		zsp.REDELETE_AFTER, #config(ODIN_NBIO_QUEUE_SIZE, 2048),
	)
}
