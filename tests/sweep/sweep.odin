#+build !js
package sweep

// A seed of a seeded sim, as it runs, for zsp's and host's sims alike (each through a sweep_seed of its own, which says
// what it was built with): should the seed fail, or never end, what is said is the one command that runs that seed
// alone again, built with every parameter this was:
//
//     seed 273 failed; rerun alone: odin test host -o:speed -define:ODIN_TEST_NAMES=host.<sim> -define:<first>=273 ...
//
// which the nightly sweep (./x crash) finds in its logs. A seed that crashes, or fails outright, is said once the test
// is over, as `stopped short`. With ZSP_SIM_DEADLINE seconds given, as ./x crash gives them, a seed under way for longer
// is said as one that hangs, and the process ends: a seed is a second or so, and nothing else here could stop one that
// spins, as the test runner cannot.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

DEADLINE :: #config(ZSP_SIM_DEADLINE, 0) // seconds; none if 0

Seed :: struct {
	t:      ^testing.T,
	pkg:    string,
	built:  proc() -> string, // the -define:s it was built with, as its package has them
	first:  string, // what its seeds are defined by; none for a test of one seed of its own, rerun by its name
	seeds:  string,
	seed:   u64,
	errors: int, // the test's, as the seed began
	ended:  bool,
	began:  time.Tick,
	loc:    runtime.Source_Code_Location, // the sim's, whose name the test's is
}

@(private)
under_way: [dynamic]^Seed // of every test, should any be past DEADLINE
@(private)
lock: sync.Mutex
@(private)
watching: bool

begin :: proc(t: ^testing.T, pkg: string, built: proc() -> string, first, seeds: string, seed: u64, loc: runtime.Source_Code_Location) -> ^Seed {
	s := new(Seed, runtime.heap_allocator())
	s^ = {t = t, pkg = pkg, built = built, first = first, seeds = seeds, seed = seed, errors = t.error_count, began = time.tick_now(), loc = loc}
	// Once the test is over, however it ended: on the runner's own thread, should it have crashed.
	testing.cleanup(t, proc(p: rawptr) {
		s := (^Seed)(p)
		if !s.ended {
			log.errorf("seed %d stopped short, crashed or failed outright; rerun alone: %s", s.seed, command(s), location = s.loc)
			forget(s)
		}
		free(s, runtime.heap_allocator())
	}, s)
	if DEADLINE > 0 {
		sync.lock(&lock)
		if !watching {
			watching = true
			under_way.allocator = runtime.heap_allocator()
			context.allocator = runtime.heap_allocator() // nobody's test's: it watches them all
			_ = thread.create_and_start(watch, self_cleanup = true)
		}
		append(&under_way, s)
		sync.unlock(&lock)
	}
	return s
}

end :: proc(s: ^Seed) {
	s.ended = true
	forget(s)
	if s.t.error_count > s.errors {
		log.errorf("seed %d failed; rerun alone: %s", s.seed, command(s), location = s.loc)
	}
}

@(private)
forget :: proc(s: ^Seed) {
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
				fmt.eprintfln("%s(%d:%d) seed %d was under way for %ds (ZSP_SIM_DEADLINE), as one that hangs; rerun alone: %s", s.loc.file_path, s.loc.line, s.loc.column, s.seed, DEADLINE, command(s))
				os.exit(1)
			}
		}
		sync.unlock(&lock)
	}
}

@(private)
command :: proc(s: ^Seed) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "odin test %s -o:%s", s.pkg, strings.to_lower(fmt.tprint(ODIN_OPTIMIZATION_MODE), context.temp_allocator))
	if ODIN_DEBUG {
		strings.write_string(&b, " -debug")
	}
	fmt.sbprintf(&b, " -define:ODIN_TEST_NAMES=%s.%s", s.pkg, s.loc.procedure)
	if s.first != "" {
		fmt.sbprintf(&b, " -define:%s=%d -define:%s=1", s.first, s.seed, s.seeds)
	}
	fmt.sbprintf(&b, " %s", s.built())
	return strings.to_string(b)
}
