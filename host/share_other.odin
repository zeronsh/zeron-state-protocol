#+build linux, windows
package host

import "core:net"

@(private)
port_share :: proc(socket: net.UDP_Socket) {}
