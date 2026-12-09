#+build !windows
package host

import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "../zsp"

@(private = "file")
interruptions: int
@(private = "file")
asking: bool

@(test)
files_lock_waits_through_signals :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-eintr-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	secret, root: zsp.Key32
	secret[0], root[0] = 3, 4
	keys: zsp.Keyring
	zsp.keyring_init(&keys, secret)
	defer zsp.keyring_destroy(&keys)
	space := zsp.ed25519_public(root)
	none: zsp.Roster
	d := zsp.draft_from(&none, 1 << 16)
	zsp.draft_grant(&d, keys.device, keys.signer, zsp.draft_scope(&d), {.Write}).owner = true
	roster, signed := zsp.roster_sign(&keys, root, &d, context.temp_allocator)
	testing.expect(t, signed)

	INTERRUPTED :: 3
	Holder :: struct {
		lock:     cstring,
		ready:    sync.Sema,
		ok:       bool,
		released: bool,
		asked:    bool,
	}
	holder := Holder{lock = strings.clone_to_cstring(file_in(dir, "roster.lock"), context.temp_allocator)}
	holding := thread.create_and_start_with_poly_data(&holder, proc(h: ^Holder) {
		fd := posix.open(h.lock, {.RDWR, .CREAT, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
		h.ok = fd >= 0 && flock(fd, LOCK_EX) == 0
		sync.sema_post(&h.ready)
		for since := time.tick_now(); h.ok && sync.atomic_load(&interruptions) < INTERRUPTED && !sync.atomic_load(&h.asked) && time.tick_since(since) < time.Minute; {
			time.sleep(5 * time.Millisecond)
		}
		sync.atomic_store(&h.released, true)
		if fd >= 0 {
			posix.close(fd)
		}
	})
	sync.sema_wait(&holder.ready)
	testing.expect(t, holder.ok, "the other could not take the lock")

	sa: posix.sigaction_t
	sa.sa_handler = proc "c" (_: posix.Signal) {
		if sync.atomic_load(&asking) {
			sync.atomic_add(&interruptions, 1)
		}
	}
	posix.sigemptyset(&sa.sa_mask)
	was: posix.sigaction_t
	testing.expect(t, posix.sigaction(.SIGUSR2, &sa, &was) == .OK)
	defer posix.sigaction(.SIGUSR2, &was, nil)
	Interrupter :: struct {
		target: posix.pthread_t,
		done:   bool,
	}
	it := Interrupter{target = posix.pthread_self()}
	interrupter := thread.create_and_start_with_poly_data(&it, proc(it: ^Interrupter) {
		for !sync.atomic_load(&it.done) {
			time.sleep(20 * time.Millisecond)
			if !sync.atomic_load(&it.done) {
				posix.pthread_kill(it.target, .SIGUSR2)
			}
		}
	})
	sync.atomic_store(&interruptions, 0)
	sync.atomic_store(&asking, true)
	start := time.tick_now()
	this, ok := roster_keep(dir, space, roster)
	waited := time.tick_since(start)
	sync.atomic_store(&asking, false)
	released := sync.atomic_load(&holder.released)
	sync.atomic_store(&holder.asked, true)
	sync.atomic_store(&it.done, true)
	thread.join(interrupter)
	thread.destroy(interrupter)
	thread.join(holding)
	thread.destroy(holding)
	testing.expectf(t, released, "kept the roster while the other held its lock (in %v)", waited)
	testing.expectf(t, sync.atomic_load(&interruptions) >= INTERRUPTED, "interrupted %d times while it waited (%v), not %d", interruptions, waited, INTERRUPTED)
	testing.expectf(t, this && ok, "an interrupted wait for the lock, taken for a failure to keep the roster (this %v, ok %v)", this, ok)
}
