#+build !linux
#+build !darwin
#+build !windows
package host

@(private)
V6_Watch :: struct {}

@(private)
v6_watch_open :: proc(_: ^Host) {}

@(private)
v6_watch_close :: proc(_: ^Host) {}
