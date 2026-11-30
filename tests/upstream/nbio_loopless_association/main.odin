// Reproduces core:nbio on Windows asserting that a socket made where there is no event loop can be tied to one (no
// upstream issue).
// Platform: windows
// Ours: FIXED
// Crash: BROKEN
//
// core:nbio ties every socket it makes to the completion port shared by all of a process's loops, and asserts that it
// could (impl_windows.odin:714). On a thread with no loop, in a process with none, there is no port: the assertion
// fails, and the process dies. Ours refuses it with an error (Association_Error.No_Event_Loop, as a Create_Socket_Error).
//
// Prints one line and exits 0: "FIXED: ..." if the socket was refused with an error; "BROKEN: ..." if it was made.
// Crashing, as the assertion does, is BROKEN too. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh,
// against stock core:nbio and against ours.
package nbio_loopless_association

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:thread"

Made :: struct {
	had_loop: bool,
	err:      nbio.Create_Socket_Error,
}

main :: proc() {
	m: Made
	// A thread of its own, in a process that has no loop on any thread.
	t := thread.create_and_start_with_poly_data(&m, proc(m: ^Made) {
		m.had_loop = nbio.current_thread_event_loop() != nil
		s, err := nbio.create_udp_socket(.IP4)
		m.err = err
		if err == nil {
			net.close(s)
		}
	})
	thread.join(t)
	thread.destroy(t)
	if m.err != nil {
		fmt.printfln("FIXED: a socket made on a thread with no loop was refused: %v", m.err)
	} else {
		fmt.println("BROKEN: a socket made on a thread with no loop was tied to none")
	}
}
