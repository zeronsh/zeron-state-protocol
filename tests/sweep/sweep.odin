#+build !js
package sweep

// A seed of a seeded sim, as it runs, for zsp's and host's sims alike, each through a sweep_seed of its own in a
// _test.odin file: that one says what its package was built with, and says the seed's failure itself, from a line of its
// own, which testlog.quiet passes on. Should the seed fail, or never end, what is said is the one command that runs that
// seed alone again, built with every parameter this was:
//
//     seed 273 failed; rerun alone: odin test host -o:speed -define:ODIN_TEST_NAMES=host.<sim> -define:<first>=273 ...
//
// which the nightly sweep (./x crash) finds in its logs. With ZSP_SIM_DEADLINE seconds given, as ./x crash gives them,
// a seed under way for longer is said here as one that hangs, and the process ends: a seed is a second or so, and
// nothing else could stop one that spins, as the test runner cannot. This says no test's failure, and so has nothing of
// core:testing: the process ending fails the run whole, and what it says is what ./x crash finds.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

DEADLINE :: #config(ZSP_SIM_DEADLINE, 0) // seconds; none if 0

// A seed under way, watched should DEADLINE be given.
Seed :: struct {
	seed:    u64,
	command: string, // that runs it alone, as command gives it
	file:    string, // the sim's, where it was begun
	line:    i32,
	began:   time.Tick,
}

@(private)
under_way: [dynamic]^Seed // of every test, should any be past DEADLINE
@(private)
lock: sync.Mutex
@(private)
watching: bool

// The one command that runs a seed alone again: the test of pkg named test, of seeds defined by first and seeds (none,
// for a test of seeds of its own, rerun by its name), built with every -define: in built.
command :: proc(pkg, test, first, seeds: string, seed: u64, built: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "odin test %s -o:%s", pkg, strings.to_lower(fmt.tprint(ODIN_OPTIMIZATION_MODE), context.temp_allocator))
	if ODIN_DEBUG {
		strings.write_string(&b, " -debug")
	}
	fmt.sbprintf(&b, " -define:ODIN_TEST_NAMES=%s.%s", pkg, test)
	if first != "" {
		fmt.sbprintf(&b, " -define:%s=%d -define:%s=1", first, seed, seeds)
	}
	fmt.sbprintf(&b, " %s", built)
	return strings.to_string(b)
}

// What the temporary allocator holds, as a seed begins: of the runtime's own, which a test runs with; else nothing known.
temp_held :: proc() -> uint {
	when !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
			return (^runtime.Default_Temp_Allocator)(context.temp_allocator.data).arena.total_used
		}
	}
	return 0
}

// Watches s, from now until end, should DEADLINE be given.
begin :: proc(s: ^Seed) {
	s.began = time.tick_now()
	if DEADLINE > 0 {
		sync.lock(&lock)
		if !watching {
			watching = true
			under_way.allocator = runtime.heap_allocator()
			context.allocator = runtime.heap_allocator() // nobody's test's: it watches them all
			// lint-thread: it says no test's failure, only that a seed hangs, to stderr, and ends the process.
			_ = thread.create_and_start(watch, self_cleanup = true)
		}
		append(&under_way, s)
		sync.unlock(&lock)
	}
}

// Watches s no longer.
end :: proc(s: ^Seed) {
	if DEADLINE > 0 {
		sync.lock(&lock)
		for x, i in under_way {
			if x == s {
				unordered_remove(&under_way, i)
				break
			}
		}
		sync.unlock(&lock)
	}
}

@(private)
watch :: proc() {
	for {
		time.sleep(time.Second)
		sync.lock(&lock)
		for s in under_way {
			if time.tick_since(s.began) > DEADLINE * time.Second {
				fmt.eprintfln("%s(%d) seed %d was under way for %ds (ZSP_SIM_DEADLINE), as one that hangs; rerun alone: %s", s.file, s.line, s.seed, DEADLINE, s.command)
				os.exit(1)
			}
		}
		sync.unlock(&lock)
	}
}
