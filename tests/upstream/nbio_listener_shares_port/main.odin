// Reproduces core:nbio's listener on Windows letting another socket bind its port while it listens (no upstream issue).
// Platform: windows
// Ours: FIXED
//
// core:nbio's listen_tcp sets SO_REUSEADDR on every platform. On Windows that is not what it is on POSIX (a port in
// TIME_WAIT had again): it lets any other socket that sets it too bind the same port while the listener holds it, and
// take connections meant for it. core:net's own listen_tcp sets SO_EXCLUSIVEADDRUSE there instead, and the two are not
// to be had together.
//
// Prints one line and exits 0: "BROKEN: ..." if a second socket asking SO_REUSEADDR bound the port nbio's listener
// holds, or "FIXED: ..." if it was refused. Anything else is the repro's own failure. Run by
// .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and against ours.
package nbio_listener_shares_port

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import win "core:sys/windows"

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	listener, lerr := nbio.listen_tcp({net.IP4_Loopback, 0})
	if lerr != nil {
		fmt.eprintln("listen failed:", lerr)
		os.exit(2)
	}
	defer net.close(listener)
	at, _ := net.bound_endpoint(listener)

	s, serr := net.create_socket(.IP4, .TCP)
	if serr != nil {
		fmt.eprintln("create_socket failed:", serr)
		os.exit(2)
	}
	defer net.close(s)
	yes: win.BOOL = true
	if win.setsockopt(win.SOCKET(net.any_socket_to_socket(s)), win.SOL_SOCKET, win.SO_REUSEADDR, &yes, size_of(yes)) != 0 {
		fmt.eprintln("setsockopt(SO_REUSEADDR) failed:", win.WSAGetLastError())
		os.exit(2)
	}
	if berr := net.bind(s, at); berr == nil {
		fmt.printfln("BROKEN: a second socket, asking SO_REUSEADDR, bound port %d while nbio's listener held it", at.port)
	} else {
		fmt.printfln("FIXED: a second socket, asking SO_REUSEADDR, was refused port %d, which nbio's listener holds (%v, %d)", at.port, berr, win.WSAGetLastError())
	}
}
