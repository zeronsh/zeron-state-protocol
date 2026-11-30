# core:nbio, carried here for now

**Temporary.** This is Odin's `core:nbio` as the `dev-2026-11` release has it (tag commit `e28f5d1ff420`, the release
CI installs), with the changes below and nothing else. Every change is marked `ZSP:` in the source.

Drop the copy, and import `core:nbio` again, once an Odin release fixes all four of:

- [odin-lang/Odin#8642](https://github.com/odin-lang/Odin/issues/8642): the runtime's `__dynamic_map_entry` can give
  back another key's slot, which on macOS and the BSDs loses kqueue operations;
- [odin-lang/Odin#8644](https://github.com/odin-lang/Odin/issues/8644): on Windows, a read or write of a connection its
  peer reset never completes;
- [odin-lang/Odin#8645](https://github.com/odin-lang/Odin/issues/8645): on Windows, a dial whose bind fails closes its
  socket twice, the second time whatever socket was given that handle meanwhile;
- [odin-lang/Odin#8647](https://github.com/odin-lang/Odin/issues/8647): on Windows, a wait of under a millisecond is
  truncated to none, and the loop spins through it;

and has the rest below, or they are kept as fixes of ours.

It is under Odin's license, in `LICENSE` beside it.

## Why

`map_entry` (`base:runtime`, `__dynamic_map_entry`) can give back the slot of another key. When inserting a key meets a
tombstone in a map with no empty slot, the insertion shifts entries back round the table, and can move the key it has
just placed after it has taken that key's slot as the one to give back. What the caller writes through it lands on
another key, and the new key is left with a zero value. The release has it, as Odin's master does at the time of writing.

On macOS and the BSDs, `core:nbio` keeps what it has given kqueue in such a map, adding each with `map_entry` and writing
the operation through it. A busy event loop's map is small, and churned by every operation, so it reaches that state:
the loop then lost an operation and failed `assert(del != nil)` when kqueue said it was ready, and a node died. The
forwarder (examples/forward) died so in CI on macOS. `host/nbio_test.odin`, `loop_churn_loses_no_operation`, fails
within a second with the release's `core:nbio`, and passes with this copy.

## What differs from the release

Each has a test in `host/nbio_test.odin` (or where it says) that fails without it, where the platform it is on runs it.

All platforms:
- `Timeout._from`, `exec`, `timeout_from`, each `timeout_exec`: a timeout's duration counts from when it was asked for,
  on the thread that asked, if that is not its loop's, and else from its loop's now when it is first executed; once,
  as one executed again keeps it. The release counted from the loop's now when it got to it, that of its last tick: a
  timeout asked for from another thread while the loop was busy between ticks fired early by as long (31 ms of a 200
  ms one, in `host/timers_test.odin`'s `loop_times_a_timeout_asked_for_from_another_thread_from_then`), and on Linux one
  held for want of room in the ring counted again each time it was tried. `impl_others.odin` set no `expires` at all,
  and its timeouts were due at once.
- `nbio.odin`, `Operation.system_error`: the system's own code for the failure an operation ended with, taken where it
  failed. The error an operation gives keeps only a category, and the system's last error, read in the callback, may be
  another's by then: on Windows, what the loop's wait said (often 258, a timeout). In the padding after `detached`, so
  an operation is no larger.
- `impl_posix.odin`, `impl_linux.odin`: what a removed operation took hold of, all the same, is let go of: a socket
  accepted or connected, or a file opened, which nobody would otherwise ever close.
- `impl.odin`, `_release_thread_event_loop`: the platform's `_destroy` is called before the operations' pool is let go
  of, not after, so that what it takes from the system of them may still be read (on Windows, what its port still
  holds).

io_uring (Linux), `impl_linux.odin`:
- `__tick`, `drain_unqueued`, `enqueue`: what is held for want of room in the ring is given to the kernel before the
  loop waits, all of it, the ring handed over as often as that takes, as the kernel bounds by the ring only what is
  handed at once, not what it has under way; and that the ring was full is said once a time, not of each operation
  each time it was tried again. The release gave it a ring's worth a tick, each once something completed: timeouts made
  beside a ring's worth of others far off fired when those did (`loop_holds_no_timeout_for_want_of_room_in_the_ring`,
  after the 100 ms its test ticks by), and 2000 timeouts said the ring was full 6867 times.

io_uring (Linux), `impl_linux.odin`:
- `_remove`: an operation removed before its entry was submitted is never submitted: the entry is made a no-op in place
  (`UNMADE_MASK` in its user data), which completes as a removal that took. The kernel takes an entry's file by its
  number when the entry is submitted, at the next tick; whoever removes an operation may close its handle at once, and
  the release gave the kernel the entry all the same, by then of whatever had the number: a write landed in another file,
  a send went to another connection, a receive took what another connection was sent (`host/nbio_reuse_posix_test.odin`).
  One the kernel was given already holds its own file, whatever is closed, and is cancelled as before.
- `_remove`: every kind of operation is made a no-op so, a close and a timeout among them (the switch is exhaustive): a
  close removed before it was submitted closed whatever had the number by then.
- `remove_callback`: a cancel the kernel finds nothing to cancel for (`-ENOENT`) is not asked again: the operation is
  done already, its completion to come, and taken then as a removal that took. The release asked again, every tick, for
  ever, for one the kernel was never to hear of again.
- `_flush_unqueued`, `__tick`: an operation removed while it waited for room in the ring ends as one cancelled, through
  `handle_completed`, so that what it holds is let go of (a socket made to dial, a path to open, a receive's or send's
  buffers, a sending's pipe and copies); the release put it back in the pool as it was. One done outside the kernel lets
  go of a receive's or send's buffers too, and, removed, of what `let_go` lets go of.
- `sendfile_exec`, `sendfile_callback`, `_remove`: a file's sending acts only by its own copies of the socket and the file
  (`F_DUPFD_CLOEXEC`, made as it begins, closed as it ends). The kernel looks up a splice's handle when the splice is
  done, which for splice B is after A, and the sending goes on after a stat or a poll, ticks later: by the number its
  owner gave, which the owner may have closed by then, removing the sending, and so of whatever had the number. A sending
  removed while it waits on its stat or its poll is ended at once, as cancelled; the release went on with it once the
  stat or poll was done, and one whose socket never took more never ended. And the end of its pipe it reads from is
  closed as it ends, which the release left open once for every file sent. A sending removed stops at its next step,
  sending nothing more and telling nothing more of its progress; the release went on to the end of the file, calling back
  after each part. Its splice from the file is kept, idle, between parts (`_Splice.idle`), and, idle, is let go of
  directly as the sending ends, rather than removed, which asked the kernel for ever to cancel what it had nothing of; nor
  is it put back in the pool when the pipe is full, the sending still holding it, as the release did. All a sending holds
  is let go of by one procedure, however it ends (`sendfile_let_go`). Its two linked entries are taken together or not at
  all: with room in the ring for both, and the link timeout's reserved after, or else the sending waits for room alone,
  its splice idle still. The release took the splice's entry where there was room for it alone, the sending going to
  wait, and on its next try took the splice's again, the first still under way, whose end freed the splice, and closed
  its end of the pipe, under the second; and a sending removed while it waited left its splice, waiting as nothing, to be
  cancelled for ever. It is the one operation of more than one entry, but for a link timeout, whose room is kept.

kqueue, `__tick` (`_Event_Loop.results`): room for an event for every change given, and then for events: kqueue says of
a change that fails (the deletion of a timer that has fired, say) by an event, where there is room, and otherwise fails
the whole call, giving it none of the changes. The release's room for 128 failed every call once more than 128 of a
call's 256 changes failed, as when as many operations were removed at once, and the loop was stuck for good
(`loop_ends_more_removed_at_once_than_one_call_takes`).

kqueue, `timeout_and_delete`, `cleanup`: an operation whose event's deletion is queued goes back to the pool only once
kqueue has been given the deletion (`.Deleted`, as `_Event_Loop.retired` does for a timer's): held back behind a full
queue, kqueue could say the event came, naming an operation freed or reused.

kqueue (macOS, the BSDs), `impl_posix.odin`:
- `add_pending` and `timeout_and_delete`: looked up, then assigned, rather than `map_entry` (#8642).
- `__tick`: changes held back for want of room in a kqueue call are moved over only while there is room. The release
  took one before finding there was none and dropped it: kqueue never heard of it, and the operation never completed.
- `handle_completed`: a removed operation does nothing more. The release went on with it in the tick it was ready:
  reading into a buffer its owner may have let go of, accepting or connecting what nobody would be handed.
- `cleanup`: an operation with a timer kqueue may still fire goes back to the pool only once the timer's deletion has
  been given to kqueue (`_Event_Loop.retired`), and what kqueue says of it meanwhile is ignored. The release put it back
  at once, and a timer firing before a deletion held back in the overflow handed the loop an operation freed or reused.
- `timeout_exec`, `link_timeout`, `__tick`, `TIMER_PRECISE`, `IDENT_TICK` (macOS): timers are critical (`NOTE_CRITICAL`), and
  a tick's wait for a time is such a timer's (set with the changes of the kevent call that waits, deleted by the next
  tick that does not wait for a time) rather than kevent's own timeout. The release left both to macOS's timer
  coalescing, which fired them about a tenth of their time late on an idle M5 (a 20 ms one 2 ms late, a lone message
  acknowledged after 6 to 12 ms instead of `ACK_DELAY`'s 5), and 8 to 15 ms late on CI's runners; now 0.02 ms, and 5.3.
  Nothing of the system's is changed, and a loop with nothing due is still woken by nothing. Tests:
  `host/timers_test.odin`; `./x bench timers` measures it.
- `handle_results`: a removed operation whose timer fires keeps it, for `cleanup` to delete and to retire it, and what
  kqueue says of a retired operation later in the same results is ignored too. A removal sets the operation's timer
  again, to fire at once (`_remove`), and kqueue, which may have had it fire as first set without saying so yet, then
  says so twice. The release put the operation back in the pool at the first, and the second handed the loop one freed
  or reused: removing a timeout from the callback of another due with it failed `op.type != .None`, 9 of 10 runs of
  `host/timers_test.odin`'s `loop_timeouts_removed_and_made_as_others_fire` on macOS.

Windows, `impl_windows.odin`:
- `accept_exec`, `dial_exec`, `recv_exec`, `send_exec`, `sendfile_exec`, `read_exec`, `write_exec`: an overlapped call
  that fails is left to complete later only if the system says `ERROR_IO_PENDING` (#8644). A call that fails as it is
  made leaves `over.Internal` at `STATUS_PENDING` all the same, and no completion ever comes for it (measured, with the
  port tied as nbio ties it: `WSARecv` and `WSASend` on a reset connection, `ReadFile` of a file opened only to write,
  `WriteFile` of one opened only to read). The release took it for one under way, and waited for ever.
- `dial_exec`: a socket whose bind failed is closed once, by `dial_callback` (#8645).
- `accept_callback`, `dial_callback`: `SO_UPDATE_ACCEPT_CONTEXT` and `SO_UPDATE_CONNECT_CONTEXT` are checked, and their
  failure is the operation's; and no socket is closed that was never made (the release closed handle 0, which said
  nothing but left the last error at 10038).
- `link_timeout`: an operation keeps the timeout it has. A send or receive of `all` that went only part of the way is
  executed again, and the release linked it a second timeout, which took the first's place and left it to fire at an
  operation done with by then.
- `__tick`, `compute_timeout`: the wait given the completion port is rounded up to a whole millisecond, and kept short
  of `INFINITE` (#8647). The release truncated it: a wait of under a millisecond, as is left of most once the system
  wakes a little early, was none, and the loop spun until it was over; one of more than some 49 days wrapped round.
- `check_timeouts`: the first timeout due is taken out of the tree before it is completed. The release walked the tree
  with an iterator holding the next node, which a callback removing that timeout freed under it.
- `_Event_Loop.iocp`, `_Event_Loop.afd`, `_init`, `_destroy`, `__tick`: each event loop has a completion port, and a
  handle on the socket driver for polls, of its own. The release had every loop of the process share one of each
  (`g`), and whichever loop waited took what came. What a loop let go of had left under way (as a host, which removes
  what it has under way, closes its sockets and lets go of its loop at once) came to another, which read the operation
  from the pool let go of with the first loop, and died, or found the memory another's operation by then and completed
  that one with what it was not; and each completion of any loop woke every other, so that one asked to wait went
  round instead. A full `odin test host` on a 20-thread Windows machine, its tests on as many threads, crashed in three
  to six each run. No upstream issue yet. Tests: `host/loops_test.odin`.
- `_Event_Loop.under`, `_Event_Loop.routing`, `_destroy`, `route_completed`: what the system has under way of a loop's
  is kept (`_Operation.under`), and a loop let go of removes all of it and waits out each completion, by its own port or
  handed on by another loop, and any thread still handing it one; only then are its port and driver handle closed and
  its operations' memory let go of. The release (and a port of each loop's alone) left it under way, and the system
  wrote, later, into the OVERLAPPED and the buffers of what had been let go of. A handle is the loop's it was made on,
  or tied to: one loop's operation on another's handle completes by that other's port, which hands it on, and so is
  to be done with before that other loop is let go of. Tests: `host/loops_test.odin`.
- `_Event_Loop.timer`, `timer_init`, `wait_for`, `timer_set`, `timer_fired`, `__tick`: a wait for a time is timed by a
  high-resolution waitable timer of the loop's own (`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`, Windows 10 1803 and
  later), whose firing a wait completion packet (`NtAssociateWaitCompletionPacket`) puts on the loop's port, and the
  port waits for as long as it takes. The timer is set only while a wait has a time, set again only when that time
  moves by more than 50 µs, and cancelled when nothing is due: a loop with nothing due is woken by nothing, and nothing
  of the process's clock is changed (no `timeBeginPeriod`). Where the system has no such timer, or `timer_fallback` is
  set on the thread (for tests), the wait is the port's, as before. The release waited by the port's own timeout, in
  whole milliseconds, which ends on the system's clock interrupt, every 15.6 ms: a timeout of 5 ms fired some 11 ms
  late, a lone message was acknowledged after 15.7 ms instead of `ACK_DELAY`'s 5, and so on for every timer of ZSP's.
  Tests: `host/timers_test.odin`, `host/timers_windows_test.odin`; `./x bench timers` measures it.
- `__tick`: the timeouts due once the loop has waited are fired in the tick that waited, as on Linux and macOS. The
  release fired them at the start of the next tick, which then waited again for whatever came next, so that a caller
  ticking until a timeout fired waited for something else besides. Test: `host/timers_test.odin`
  (`loop_fires_a_timeout_in_the_tick_that_waits_for_it`).
- `_create_socket`, `_open_sync`, `_associate_handle`, `_associate_socket`: what cannot be tied to the loop's port is
  closed, and refused with an error (`Association_Error.No_Event_Loop`, new, where the thread has no loop). The release
  asserted it always could be: with no loop on the thread it was tied to the shared port, or, with no loop left in the
  process, to none, and the assertion failed; and a socket of a layered service provider that cannot skip the port on
  success failed it too. Test: `host/loops_windows_test.odin`.

## Not here, but of the same release

- `core:net`'s `set_option` sets every integer option, and `bool` and `b8` ones, to the low bytes of a pointer: its type
  switch lists several types in one case, where the value stays an `any` (core/net/socket_windows.odin:305–351,
  socket_posix.odin:294–329, socket_linux.odin:368–402). TCP_NODELAY asked off stayed on, and the host's 1 MiB UDP receive
  buffer was whatever those bytes said. No upstream issue. `socket_option.odin`, ours, sets each option with the C type
  the system wants, and reads it back (`set_socket_option`, `socket_option`); every option here is set through it, and
  `./x check` fails on `net.set_option` (`tests/odin_lint.py`). Test: `host/socket_option_test.odin`. Repro:
  `tests/upstream/core_net_set_option`.

- `core:net`'s `enumerate_interfaces` on macOS, OpenBSD and NetBSD gathers interfaces with `map_entry`, writing through
  it: `host/interfaces_bsd.odin` walks `getifaddrs` itself there, as `host/interfaces_linux.odin` does.
- `core:net`'s `set_option(.Linger)` on macOS and the BSDs gives the system a `timeval` rather than a `linger`. Nothing
  here sets `.Linger`.

## To check the copy

```sh
diff -r "$(odin root)/core/nbio" third_party/nbio
```

shows only the changes above, the lines atop `doc.odin` that say this is a copy, `README.md` and `LICENSE`, with the
release installed.

`./x check` fails on any use, anywhere here, of what #8642 breaks, or of what of core uses it (`tests/odin_lint.py`
says what), `core:nbio` among them; and on core:os's open with `.Trunc` but not `.Create` in a file built for Windows,
which always fails there ([odin-lang/Odin#8646](https://github.com/odin-lang/Odin/issues/8646); this copy's own open,
by `NtCreateFile`, truncates so as asked). `./x selftest` shows that it finds each, however written.

## Whether upstream has fixed them

`.github/workflows/upstream.yml` runs a repro of each issue (`tests/upstream`) each night, with the release and with the
newest nightly: #8642 on Linux and macOS, #8644, #8645, #8646 and #8647 on Windows. That they are still broken is no failure; one
fixed upstream is said in the run's summary, as **FIXED UPSTREAM**. Once a release has #8642, #8644, #8645 and #8647, the
copy can go; once one has #8646, host/files_test.odin may open with `.Trunc` again.
