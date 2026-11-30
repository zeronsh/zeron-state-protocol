// Reproduces core:nbio making sockets that every process started is handed (no upstream issue).
// Platform: linux, darwin, windows
// Ours: FIXED
//
// A socket a process has is handed to every process it starts unless it is close-on-exec (on Windows, unless it is not
// inheritable): a listener so handed keeps its port bound, and a connection stays open, for as long as that process
// lives. core:nbio makes its sockets by core:net's create_socket, which sets neither but on Linux, and accepts by
// core:net's accept_tcp (kqueue) or io_uring's accept asked no flags (Linux), and on Windows by socket(), inheritable,
// AcceptEx's accept socket among them.
//
// Prints one line and exits 0: "BROKEN: ..." naming each of a listener, a connection it accepted and a UDP socket, all
// made by nbio, that a process started would be handed, or "FIXED: ..." if none would be. Anything else is the
// repro's own failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio
// and against ours.
package nbio_sockets_inherited

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:strings"
@(require) import "core:sys/posix"
@(require) import win "core:sys/windows"
import "core:time"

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
	at, _ := net.bound_endpoint(listener)
	Accepted :: struct {
		done:   bool,
		client: net.TCP_Socket,
		err:    nbio.Accept_Error,
	}
	accepted: Accepted
	nbio.accept_poly(listener, &accepted, proc(op: ^nbio.Operation, a: ^Accepted) {
		a^ = {true, op.accept.client, op.accept.err}
	})
	nbio.tick(0) // given to the system
	peer, derr := net.dial_tcp(at)
	if derr != nil {
		fmt.eprintln("dial failed:", derr)
		os.exit(2)
	}
	for start := time.tick_now(); !accepted.done && time.tick_since(start) < 5 * time.Second; {
		nbio.tick(10 * time.Millisecond)
	}
	if !accepted.done || accepted.err != nil {
		fmt.eprintln("accept failed:", accepted.done, accepted.err)
		os.exit(2)
	}
	udp, uerr := nbio.create_udp_socket(.IP4)
	if uerr != nil {
		fmt.eprintln("create_udp_socket failed:", uerr)
		os.exit(2)
	}

	Made :: struct {
		what:   string,
		socket: net.Any_Socket,
	}
	handed: [dynamic]string
	for m in ([]Made{{"the listener", listener}, {"the connection it accepted", accepted.client}, {"a UDP socket", udp}}) {
		yes, ok := inheritable(m.socket)
		if !ok {
			fmt.eprintln("could not tell whether", m.what, "is inheritable")
			os.exit(2)
		}
		if yes {
			append(&handed, m.what)
		}
	}
	net.close(peer)
	if len(handed) > 0 {
		fmt.printfln("BROKEN: a process started is handed %s, made by nbio", strings.join(handed[:], ", "))
	} else {
		fmt.println("FIXED: a process started is handed none of a listener, a connection it accepted and a UDP socket, made by nbio")
	}
}

when ODIN_OS == .Windows {
	// Whether a process started with inheritance would be handed it: HANDLE_FLAG_INHERIT.
	inheritable :: proc(s: net.Any_Socket) -> (yes: bool, ok: bool) {
		flags: win.DWORD
		if !win.GetHandleInformation(win.HANDLE(uintptr(net.any_socket_to_socket(s))), &flags) {
			return false, false
		}
		return flags & win.HANDLE_FLAG_INHERIT != 0, true
	}
} else {
	// Whether a process started by exec would be handed it: not FD_CLOEXEC.
	inheritable :: proc(s: net.Any_Socket) -> (yes: bool, ok: bool) {
		flags := posix.fcntl(posix.FD(net.any_socket_to_socket(s)), .GETFD)
		if flags == -1 {
			return false, false
		}
		return flags & posix.FD_CLOEXEC == 0, true
	}
}
