package asleep

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
says_whether_a_thread_waits :: proc(t: ^testing.T) {
	when !ASKS {
		return
	}
	Other :: struct {
		thread:      Thread_Of,
		ready, go:   sync.Sema,
		spin, done:  bool,
	}
	o: Other
	other := thread.create_and_start_with_poly_data(&o, proc(o: ^Other) {
		o.thread = this_thread()
		sync.sema_post(&o.ready)
		sync.sema_wait(&o.go)
		sync.atomic_store(&o.spin, true)
		for !sync.atomic_load(&o.done) {}
	}, init_context = context)
	sync.sema_wait(&o.ready)
	asleep, said: bool
	for start := time.tick_now(); !asleep && time.tick_since(start) < 5 * time.Second; {
		asleep, said = thread_asleep(o.thread)
		if !said {
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, said && asleep, "a thread waiting for a semaphore: said %v, asleep %v", said, asleep)
	sync.sema_post(&o.go)
	for !sync.atomic_load(&o.spin) {}
	for _ in 0 ..< 100 {
		asleep, said = thread_asleep(o.thread)
		if !said || asleep {
			break
		}
	}
	sync.atomic_store(&o.done, true)
	thread.join(other)
	thread.destroy(other)
	testing.expectf(t, said && !asleep, "a thread spinning: said %v, asleep %v", said, asleep)
}
