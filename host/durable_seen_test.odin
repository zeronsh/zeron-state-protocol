package host

import "core:sync"

@(private)
durable_look :: proc() {
	sync.atomic_store(&durable_hook, durable_seen)
}

@(private = "file")
durable_seen :: proc(s: Durable_Sync) {
	durable_ring_see(s)
	power_seen(s)
	stall_seen(s)
}
