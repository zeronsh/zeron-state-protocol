package host

import "core:sync"

// The one hook every test that looks at the syncs made sets, and from then on never unsets: so that no test undoes
// another's, nor a test's end stops another looking, as a lock held by a test that panicked would keep it from it. Each
// takes what is its own of what it is told.
@(private)
durable_look :: proc() {
	sync.atomic_store(&durable_hook, durable_seen)
}

@(private = "file")
durable_seen :: proc(s: Durable_Sync) {
	durable_ring_see(s) // durable_posix_test.odin, durable_windows_test.odin
	power_seen(s) // disk_power_test.odin
	stall_seen(s) // disk_writes_test.odin
}
