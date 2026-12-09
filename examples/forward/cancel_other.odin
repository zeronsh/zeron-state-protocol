#+build !windows
package main

import "core:net"

socket_cancel :: proc(socket: net.TCP_Socket) {}
