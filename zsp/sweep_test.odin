#+build !js
package zsp

import "core:fmt"
import "core:testing"
import "../tests/sweep"

// Called first in each seed of a seeded sim, as `sweep_seed(t, "ZSP_POWER_FIRST", "ZSP_POWER_SEEDS", seed)`: should the
// seed fail or never end, the one command that runs it alone again is said (see tests/sweep).
@(private, deferred_out = sweep.end)
sweep_seed :: proc(t: ^testing.T, first, seeds: string, seed: u64, loc := #caller_location) -> ^sweep.Seed {
	return sweep.begin(t, "zsp", sweep_built, first, seeds, seed, loc)
}

// Every parameter of the store, as this was built: what sets its sizes, and when it rolls, checkpoints and reclaims.
@(private)
sweep_built :: proc() -> string {
	return fmt.tprintf(
		"-define:ZSP_SEGMENT=%d -define:ZSP_EXTENT=%d -define:ZSP_LOG_BLOCK=%d -define:ZSP_LOCAL_KEEP=%d -define:ZSP_QUIET_TAIL=%d -define:ZSP_GC_HOT=%d -define:ZSP_GC_DEAD=%d -define:ZSP_LOOSE=%d -define:ZSP_ALIKE=%d -define:ZSP_REDELETE_AFTER=%d",
		SEGMENT, EXTENT, LOG_BLOCK, LOCAL_KEEP, QUIET_TAIL, GC_HOT, GC_DEAD, LOOSE, ALIKE, REDELETE_AFTER,
	)
}
