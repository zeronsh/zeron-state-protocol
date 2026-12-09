#+build darwin, freebsd, openbsd, netbsd
package host

import "core:net"
import "pkg:github.com/zeronsh/odinlibs/nbio"

@(private)
port_share :: proc(socket: net.UDP_Socket) {
	nbio.set_socket_option(socket, .Reuse_Port, true)
}
