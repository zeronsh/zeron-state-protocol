// Reproduces core:nbio counting a timeout asked for from another thread from its loop's last tick, not from when it
// was asked for, so that it fires early (no upstream issue).
// Platform: linux, darwin, windows
// Ours: FIXED
//
// core:nbio's timeout is due its duration after the loop's now when the loop gets to it (timeout_exec, in each impl),
// the now of the loop's last tick: one asked for from another thread while the loop is busy between ticks fires early
// by as long. Ours counts it from when it was asked for, on the thread that asked.
//
// Here a loop on a thread of its own is woken, then kept busy 100 ms between ticks; 30 ms into that, the main thread
// asks it for a timeout of 200 ms. Prints one line and exits 0: "BROKEN: ..." if it fired sooner than 200 ms after it
// was asked for, or "FIXED: ..." if not. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and against ours.
package nbio_timeout_from_another_thread

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

Owner :: struct {
	loop:                   ^nbio.Event_Loop,
	ready, between, failed: bool,
	fired:                  i64, // a time.Time's
}

main :: proc() {
	o: Owner
	owner := thread.create_and_start_with_poly_data(&o, proc(o: ^Owner) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		o.loop = nbio.current_thread_event_loop()
		far := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {}) // so that a tick waits
		sync.atomic_store(&o.ready, true)
		if nbio.tick() != nil { // ended by the main thread's wake
			sync.atomic_store(&o.failed, true)
			return
		}
		sync.atomic_store(&o.between, true)
		time.sleep(100 * time.Millisecond) // busy between ticks
		for start := time.tick_now(); sync.atomic_load(&o.fired) == 0 && time.tick_since(start) < 5 * time.Second; {
			if nbio.tick() != nil {
				sync.atomic_store(&o.failed, true)
				return
			}
		}
		nbio.remove(far)
		_ = nbio.tick(0)
		nbio.release_thread_event_loop()
	})
	for !sync.atomic_load(&o.ready) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(5 * time.Millisecond)
	nbio.wake_up(o.loop)
	for !sync.atomic_load(&o.between) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(30 * time.Millisecond)
	asked := time.now()
	nbio.timeout_poly(200 * time.Millisecond, &o, proc(_: ^nbio.Operation, o: ^Owner) { sync.atomic_store(&o.fired, time.now()._nsec) }, l = o.loop)
	thread.join(owner)
	thread.destroy(owner)
	if o.failed || o.fired == 0 {
		fmt.eprintln("the loop failed, or the timeout never fired")
		os.exit(2)
	}
	took := time.diff(asked, time.Time{sync.atomic_load(&o.fired)})
	if took < 200 * time.Millisecond {
		fmt.printfln("BROKEN: a timeout of 200 ms asked for from another thread fired %v after it was asked for", took)
	} else {
		fmt.printfln("FIXED: a timeout of 200 ms asked for from another thread fired %v after it was asked for", took)
	}
}
