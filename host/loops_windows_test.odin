#+build windows
package host

import "core:net"
import "core:os"
import "core:testing"
import "core:thread"
import win "core:sys/windows"
import "../third_party/nbio"

// Without an event loop on the thread, a socket or a file made for one, or one tied to one, is refused, as it is said
// to be: on Windows each is tied to its loop's port, and there is none to tie it to. (Elsewhere none is a loop's until
// an operation is made on it, and each is made all the same.) core:nbio (dev-2026-11) asserted that it could be tied:
// with no loop anywhere in the process the assertion failed, and the program died; with a loop on another thread, it
// was tied to the port they all shared, and its completions went to whichever loop waited.
@(test)
loopless_thread_is_refused_not_failed :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "zsp-nbio-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "file"}, context.temp_allocator)
	Loopless :: struct {
		path:       string,
		had_loop:   bool,
		udp, tcp:   nbio.Create_Socket_Error,
		associated: nbio.Association_Error,
		opened:     nbio.FS_Error,
	}
	l := Loopless{path = path}
	// A thread of its own, which has never had a loop.
	other := thread.create_and_start_with_poly_data(&l, proc(l: ^Loopless) {
		l.had_loop = nbio.current_thread_event_loop() != nil
		udp, uerr := nbio.create_udp_socket(.IP4)
		l.udp = uerr
		if uerr == nil {
			net.close(udp)
		}
		tcp, terr := nbio.create_tcp_socket(.IP4)
		l.tcp = terr
		if terr == nil {
			net.close(tcp)
		}
		if s, err := net.make_unbound_udp_socket(.IP4); err == nil {
			l.associated = nbio.associate_socket(s)
			net.close(s)
		}
		h, oerr := nbio.open_sync(l.path, mode = {.Write, .Create})
		l.opened = oerr
		if oerr == nil {
			win.CloseHandle(win.HANDLE(uintptr(h))) // not nbio's close, an operation of a loop
		}
	})
	thread.join(other)
	thread.destroy(other)
	testing.expect(t, !l.had_loop)
	testing.expectf(t, l.udp != nil && l.tcp != nil, "sockets made with no loop to tie them to: %v, %v", l.udp, l.tcp)
	testing.expectf(t, l.associated == .No_Event_Loop, "a socket tied to no loop: %v", l.associated)
	testing.expectf(t, l.opened != nil, "a file opened with no loop to tie it to: %v", l.opened)
}
