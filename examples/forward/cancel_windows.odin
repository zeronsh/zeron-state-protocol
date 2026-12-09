package main

import "core:net"
import win "core:sys/windows"

socket_cancel :: proc(socket: net.TCP_Socket) {
	win.CancelIoEx(win.HANDLE(uintptr(socket)), nil)
}
