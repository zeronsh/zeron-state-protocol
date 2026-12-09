#+build !js
package find

import "base:runtime"
import "core:mem/virtual"

@(private)
Arena :: virtual.Arena

@(private)
arena_reserve :: proc(a: ^Arena, size: uint) -> bool {
	return virtual.arena_init_static(a, size, 1 << 16) == nil
}

@(private)
arena_allocator :: proc(a: ^Arena) -> runtime.Allocator {
	return virtual.arena_allocator(a)
}

@(private)
arena_destroy :: proc(a: ^Arena) {
	virtual.arena_destroy(a)
}

@(private)
arena_used :: proc(a: ^Arena) -> bool {
	return a.curr_block != nil
}
