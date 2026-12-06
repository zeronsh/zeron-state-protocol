package host

import "core:net"
import "core:testing"
import "pkg:github.com/zeronsh/odinlibs/nbio"

// nbio's listener, the host's, keeps its port to itself, as core:net's does: SO_REUSEADDR alone on Linux and macOS, so
// that a port its last owner died holding is had again at once; SO_EXCLUSIVEADDRUSE alone on Windows, where SO_REUSEADDR
// would let another bind the port while it is held, and the two are not to be had together. So a second listener on its
// port is refused, nbio's or core:net's; and on Windows so is any socket that asks SO_REUSEADDR itself.
@(test)
host_listener_keeps_its_port :: proc(t: ^testing.T) {
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	first, err := nbio.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expectf(t, err == nil, "could not listen: %v", err) {
		return
	}
	defer net.close(first)
	at, _ := net.bound_endpoint(first)

	reuse, _, _ := nbio.socket_option(first, .Reuse_Address)
	exclusive, eerr, _ := nbio.socket_option(first, .Exclusive_Address)
	when ODIN_OS == .Windows {
		testing.expectf(t, reuse == false && exclusive == true && eerr == .None, "on Windows, SO_REUSEADDR %v and SO_EXCLUSIVEADDRUSE %v (%v)", reuse, exclusive, eerr)
	} else {
		testing.expectf(t, reuse == true && eerr == .Unsupported, "SO_REUSEADDR %v, and SO_EXCLUSIVEADDRUSE %v (%v)", reuse, exclusive, eerr)
	}

	if second, serr := nbio.listen_tcp(at); serr == nil {
		testing.expectf(t, false, "a second of nbio's listened on %d, which the first holds", at.port)
		net.close(second)
	} else {
		testing.expectf(t, serr == net.Bind_Error.Address_In_Use, "a second of nbio's on its port: %v, not Address_In_Use", serr)
	}
	if second, serr := net.listen_tcp(at); serr == nil {
		testing.expectf(t, false, "one of core:net's listened on %d, which the first holds", at.port)
		net.close(second)
	} else {
		testing.expectf(t, serr == net.Bind_Error.Address_In_Use, "one of core:net's on its port: %v, not Address_In_Use", serr)
	}
	when ODIN_OS == .Windows {
		// Asking SO_REUSEADDR itself, which against a port held but not exclusively would have it bound: refused, as
		// WSAEACCES, which core:net says is an invalid argument, or as in use.
		if s, cerr := net.create_socket(.IP4, .TCP); testing.expect(t, cerr == nil) {
			nbio.set_socket_option(s, .Reuse_Address, true)
			berr := net.bind(s, at)
			testing.expectf(t, berr == .Invalid_Argument || berr == .Address_In_Use, "one asking SO_REUSEADDR bound %d, which the first holds exclusively: %v", at.port, berr)
			net.close(s)
		}
	}
}
