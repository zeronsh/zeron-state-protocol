// Reproduces core:nbio's kqueue loop handing back an operation it freed, when a timeout removed by the callback of
// another due with it fires as well (no upstream issue).
// Platform: darwin
// Ours: FIXED
// Crash: BROKEN
//
// A removal sets the operation's timer again, to fire at once (_remove, impl_posix.odin:422), and kqueue, which may
// have had it fire as first set without saying so yet, then says so twice: core:nbio puts the operation back in the
// pool at the first, and the second hands the loop one freed or reused (assert(op.type != .None), :251). Ours keeps a
// removed operation, its timer and all, until it is retired, and ignores what kqueue says of it after.
//
// Here timeouts of up to 3 ms are made, and each one's callback removes another still pending at random and makes two
// more, 400 in all, 5 times over. Prints one line and exits 0: "BROKEN: ..." if a removed timeout fired or one fired
// twice, "FIXED: ..." if each fired once or, removed, never; crashing, as the assertion does, is BROKEN too. Anything
// else is the repro's own failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock
// core:nbio and against ours.
package nbio_removed_timer_fires_twice

import "core:fmt"
import "core:math/rand"
import "core:nbio"
import "core:os"
import "core:time"

N :: 400

Slot :: struct {
	op:      ^nbio.Operation,
	removed: bool,
	times:   int,
}

State :: struct {
	slots:   [N]Slot,
	made:    int,
	pending: int,
}

make_one :: proc(s: ^State) {
	if s.made == N {
		return
	}
	i := s.made
	s.made += 1
	s.pending += 1
	d := time.Duration(rand.int_max(3000)) * time.Microsecond
	s.slots[i].op = nbio.timeout_poly2(d, s, i, proc(_: ^nbio.Operation, s: ^State, i: int) {
		slot := &s.slots[i]
		slot.times += 1
		s.pending -= 1
		j := rand.int_max(s.made)
		if other := &s.slots[j]; j != i && !other.removed && other.times == 0 {
			nbio.remove(other.op)
			other.removed = true
			s.pending -= 1
		}
		make_one(s)
		make_one(s)
	})
}

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	for round in 0 ..< 5 {
		s := new(State)
		for _ in 0 ..< 8 {
			make_one(s)
		}
		for start := time.tick_now(); s.pending > 0 && time.tick_since(start) < 10 * time.Second; {
			if err := nbio.tick(); err != nil {
				fmt.eprintln("tick failed:", err)
				os.exit(2)
			}
		}
		if s.pending > 0 {
			fmt.eprintln(s.pending, "timeouts never fired")
			os.exit(2)
		}
		// Let anything still to come of the removed ones come.
		for _ in 0 ..< 5 {
			nbio.tick(5 * time.Millisecond)
		}
		for slot, i in s.slots[:s.made] {
			if slot.removed && slot.times > 0 || !slot.removed && slot.times != 1 {
				fmt.printfln("BROKEN: in round %d, timeout %d, removed %v, fired %d times", round, i, slot.removed, slot.times)
				os.exit(0)
			}
		}
		free(s)
	}
	fmt.printfln("FIXED: of %d timeouts made 5 times over, each fired once or, removed, never", N)
}
