package host

import "base:runtime"
import "core:testing"
import "core:time"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// What the kernel's wait woke the loop for is done in callbacks, before the loop says it woke (ticks_woke): what they
// asked of the disk, and a roster taken among it, is that tick's, and is kept with it, not cleared as it wakes. Built
// with -define:ZSP_TICKS=true, as ./x test builds this alone; otherwise there is nothing to count.
@(test)
ticks_keep_what_callbacks_did :: proc(t: ^testing.T) {
	when !TICKS {
		return
	}
	context.allocator = runtime.heap_allocator()
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	ticks = {}
	defer ticks = {}
	ticks_woke()
	ticks_end()
	// A callback that takes a roster and keeps it, for longer than a long tick: as a roster frame read off a socket does.
	fired := false
	nbio.timeout_poly(time.Millisecond, &fired, proc(_: ^nbio.Operation, fired: ^bool) {
		since := ticks_now()
		ticks_roster()
		for time.tick_since(since) < TICK_LONG + time.Millisecond {
		}
		ticks_disk(.Roster_Save, since)
		fired^ = true
	})
	for i := 0; !fired && i < 1000; i += 1 {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	testing.expect(t, fired)
	ticks_woke()
	ticks_mark(.Sync)
	ticks_end()
	testing.expect_value(t, ticks.rosters, 1)
	testing.expectf(t, ticks.worst_n > 0 && ticks.worst[0].roster, "the long tick in which a roster was taken is not said to have taken one")
	testing.expectf(t, ticks.worst_n > 0 && ticks.worst[0].disk[.Roster_Save] >= TICK_LONG, "the long tick's roster save, %v, is not its own", ticks.worst[0].disk[.Roster_Save] if ticks.worst_n > 0 else 0)
	testing.expectf(t, ticks.roster_most >= TICK_LONG, "the roster's tick took %v", ticks.roster_most)
}
