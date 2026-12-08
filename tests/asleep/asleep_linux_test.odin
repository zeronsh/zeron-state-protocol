#+build linux
package asleep

import "core:sync"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import "core:time"

// What a test takes from how long something took, where the system counts it: a thread kept from its one core by
// another, both of them spinning on it for 200 ms, waited for it about half that, and the system says so.
@(test)
says_how_long_a_thread_waited_for_a_core :: proc(t: ^testing.T) {
	mask, was: [16]u64 // up to 1024 cores
	if _, err := linux.sched_getaffinity(0, size_of(was), &was); !testing.expect(t, err == nil) {
		return
	}
	one := -1
	for i in 0 ..< len(was) * 64 {
		if was[i / 64] & (1 << uint(i % 64)) != 0 {
			one = i
			break
		}
	}
	mask[one / 64] = 1 << uint(one % 64)
	_, err := linux.sched_setaffinity(0, size_of(mask), &mask)
	testing.expect(t, err == nil)
	defer linux.sched_setaffinity(0, size_of(was), &was)
	Other :: struct {
		mask:        [16]u64,
		ready, done: bool,
	}
	o := Other{mask = mask}
	other := thread.create_and_start_with_poly_data(&o, proc(o: ^Other) {
		linux.sched_setaffinity(0, size_of(o.mask), &o.mask)
		sync.atomic_store(&o.ready, true)
		for !sync.atomic_load(&o.done) {}
	}, init_context = context)
	for !sync.atomic_load(&o.ready) {
		thread.yield()
	}
	before, said := waited_for_a_core()
	testing.expect(t, said, "the system did not say how long this thread waited for a core")
	for start := time.tick_now(); time.tick_since(start) < 200 * time.Millisecond; {}
	after, _ := waited_for_a_core()
	sync.atomic_store(&o.done, true)
	thread.join(other)
	thread.destroy(other)
	testing.expectf(t, after - before >= 50 * time.Millisecond, "spinning for 200 ms beside another thread on one core, this one waited %v for it", after - before)
}
