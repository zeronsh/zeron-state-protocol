#+build !js
package sweep

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

DEADLINE :: #config(ZSP_SIM_DEADLINE, 0)

Seed :: struct {
	seed:    u64,
	command: string,
	file:    string,
	line:    i32,
	began:   time.Tick,
}

@(private)
under_way: [dynamic]^Seed
@(private)
lock: sync.Mutex
@(private)
watching: bool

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

temp_held :: proc() -> uint {
	when !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
			return (^runtime.Default_Temp_Allocator)(context.temp_allocator.data).arena.total_used
		}
	}
	return 0
}

begin :: proc(s: ^Seed) {
	s.began = time.tick_now()
	if DEADLINE > 0 {
		sync.lock(&lock)
		if !watching {
			watching = true
			under_way.allocator = runtime.heap_allocator()
			context.allocator = runtime.heap_allocator()
			_ = thread.create_and_start(watch, self_cleanup = true)
		}
		append(&under_way, s)
		sync.unlock(&lock)
	}
}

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
