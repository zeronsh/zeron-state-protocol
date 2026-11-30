#+build !linux
#+build !darwin
#+build !windows
package host

// Where no address is told of (pipe.v6_choose: the system says nothing of any), nothing need tell of their changes.
@(private)
V6_Watch :: struct {}

@(private)
v6_watch_open :: proc(_: ^Host) {}

@(private)
v6_watch_close :: proc(_: ^Host) {}
