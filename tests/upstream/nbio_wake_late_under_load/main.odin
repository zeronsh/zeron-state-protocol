// Reproduces core:nbio waking a loop late, on Windows, where every core is busy (no upstream issue).
// Platform: windows
// Ours: FIXED
//
// At 709b1cf, `_wake_up` (impl_windows.odin:824) wakes a sleeping loop by an APC queued to its thread. A thread so
// woken, as one woken by a packet posted to its completion port, is given no priority boost: where every core is busy
// with threads of its own priority, it waits until one of them is done with its quantum, which on Windows Server is
// long. On GitHub's windows-2025 runners, under the test suite's own load, an idle host's stop ended its turn 50 to
// 83 ms late. A thread woken by an event being set is boosted, and runs at once.
//
// Here twice as many threads as the machine has cores spin, at the loop's priority, while another thread wakes the loop
// 60 times, each time once it has gone to wait on a read that never ends. Prints one line and exits 0: "BROKEN: ..." if
// the median wake took 5 ms or more, or "FIXED: ..." if it took less. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and ours.
package nbio_wake_late_under_load

import "base:intrinsics"
import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

WAKES :: 60

Shared :: struct {
	loop:     ^nbio.Event_Loop,
	waiting:  bool, // the loop's thread is about to tick
	sent:     i64,  // when the last wake was sent
	stop:     bool,
}

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	socket, err := nbio.create_udp_socket(.IP4)
	if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
		fmt.eprintln("no socket to read from:", err)
		os.exit(2)
	}
	buf: [16]byte
	nbio.recv_poly(socket, {buf[:]}, &buf, proc(_: ^nbio.Operation, _: ^[16]byte) {})

	s := Shared{loop = nbio.current_thread_event_loop()}
	spinners: [dynamic]^thread.Thread
	for _ in 0 ..< 2 * max(os.get_processor_core_count(), 1) {
		append(&spinners, thread.create_and_start_with_poly_data(&s, proc(s: ^Shared) {
			x: u64
			for !sync.atomic_load(&s.stop) {
				for _ in 0 ..< 10_000 {x = x * 6364136223846793005 + 1}
			}
			_ = x
		}))
	}
	waker := thread.create_and_start_with_poly_data(&s, proc(s: ^Shared) {
		for i in 0 ..< WAKES {
			// Spun for, not slept for: a waker that sleeps once it has woken the loop gives up its core, and the loop's
			// thread, boosted or not, is mostly put on it at once, so that what is measured is where the scheduler puts
			// it rather than whether it is boosted. Spinning, the waker keeps its core until the loop has run, and the
			// loop, unboosted, waits for a spinner's quantum to end. It cannot hang: the loop ticks at most 2 s at a time,
			// and says it is waiting again each time.
			for !sync.atomic_load(&s.waiting) {
				intrinsics.cpu_relax()
			}
			time.sleep(time.Duration(2 + i % 4) * time.Millisecond) // the loop asleep by now
			sync.atomic_store(&s.waiting, false)
			sync.atomic_store(&s.sent, time.tick_now()._nsec)
			nbio.wake_up(s.loop)
		}
	})

	took: [WAKES]time.Duration
	for i in 0 ..< WAKES {
		sync.atomic_store(&s.sent, 0)
		sync.atomic_store(&s.waiting, true)
		for {
			if err := nbio.tick(2 * time.Second); err != nil {
				fmt.eprintln("tick failed:", err)
				os.exit(2)
			}
			if sent := sync.atomic_load(&s.sent); sent != 0 {
				took[i] = time.tick_diff(time.Tick{sent}, time.tick_now())
				break
			}
		}
	}
	sync.atomic_store(&s.stop, true)
	thread.join(waker)
	for t in spinners {
		thread.join(t)
	}

	slice.sort(took[:])
	median, worst := took[WAKES / 2], took[WAKES - 1]
	if median >= 5 * time.Millisecond {
		fmt.printfln("BROKEN: with %d threads spinning, a wake reached the loop in %v at the median, %v at worst", len(spinners), median, worst)
	} else {
		fmt.printfln("FIXED: with %d threads spinning, a wake reached the loop in %v at the median, %v at worst", len(spinners), median, worst)
	}
}
