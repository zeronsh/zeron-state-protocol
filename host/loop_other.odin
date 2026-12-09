#+build !linux
#+build !darwin
#+build !freebsd
#+build !openbsd
#+build !netbsd
package host

@(private)
loop_held_back :: proc() -> bool {
	return false
}
