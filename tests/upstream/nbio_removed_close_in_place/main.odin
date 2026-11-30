// Reproduces core:nbio's io_uring loop closing whatever has a removed close's number by the time it is submitted (no
// upstream issue).
// Platform: linux
// Ours: FIXED
//
// An io_uring entry names its file by number, and the kernel takes the file when the entry is submitted, at the next
// tick. core:nbio's _remove of an operation not yet submitted left its entry in the ring, and the kernel did it all the
// same, of whatever had the number by then: a close removed closed another file. Ours makes such an entry a no-op in
// place (UNMADE_MASK), which completes as a removal that took.
//
// Here a pipe's write end is to be closed by nbio, the close removed at once, and another pipe's write end put at that
// number (dup2). Prints one line and exits 0: "BROKEN: ..." if that one was closed, "FIXED: ..." if it is open still.
// Anything else is the repro's own failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh,
// against stock core:nbio and against ours.
package nbio_removed_close_in_place

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:sys/posix"

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	first, second: [2]posix.FD
	if posix.pipe(&first) != .OK || posix.pipe(&second) != .OK {
		fmt.eprintln("pipe failed")
		os.exit(2)
	}
	c := nbio.close(nbio.Handle(first[1]))
	nbio.remove(c)
	if posix.dup2(second[1], first[1]) != first[1] {
		fmt.eprintln("dup2 failed")
		os.exit(2)
	}
	posix.close(second[1])
	for _ in 0 ..< 3 {
		nbio.tick(0)
	}
	said := "still open"
	if n := posix.write(first[1], raw_data(said), len(said)); n == len(said) {
		fmt.println("FIXED: the file put at a removed close's number is open still")
	} else {
		fmt.printfln("BROKEN: the file put at a removed close's number was closed (%v)", posix.errno())
	}
}
