#+private file
package nbio

import "base:intrinsics"

import "core:container/avl"
import "core:container/pool"
import "core:container/queue"
import "core:mem"
import "core:net"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import win "core:sys/windows"

@(private="package")
_FULLY_SUPPORTED :: true

// Poll is driven by AFD, the socket driver underneath winsock.
// `WSAEventSelect` is edge triggered (`FD_WRITE` is only recorded again after a
// send fails with WOULDBLOCK) and neither `select` nor `WSAPoll` reports send
// buffer space, so neither can give the level triggered readiness `poll` promises.
// AFD also completes on the IOCP, which makes a poll an ordinary overlapped operation.
IOCTL_AFD_POLL :: 0x00012024
SIO_BASE_HANDLE :: win.DWORD(0x48000022)

AFD_POLL_RECEIVE           :: 0x0001
AFD_POLL_RECEIVE_EXPEDITED :: 0x0002
AFD_POLL_SEND              :: 0x0004
AFD_POLL_DISCONNECT        :: 0x0008
AFD_POLL_ABORT             :: 0x0010
AFD_POLL_LOCAL_CLOSE       :: 0x0020
AFD_POLL_ACCEPT            :: 0x0080
AFD_POLL_CONNECT_FAIL      :: 0x0100

AFD_Poll_Handle_Info :: struct {
	handle: win.HANDLE,
	events: win.ULONG,
	status: win.NTSTATUS,
}

AFD_Poll_Info :: struct {
	timeout:           i64,
	number_of_handles: win.ULONG,
	exclusive:         win.ULONG,
	handles:           [1]AFD_Poll_Handle_Info,
}

afd_device_name := [?]u16{'\\','D','e','v','i','c','e','\\','A','f','d','\\','E','n','d','p','o','i','n','t'}

@(private="package")
_Event_Loop :: struct {
	// ZSP: the loop's own completion port, and its own handle on the socket driver for polls, which completes there.
	// Upstream every loop of the process shared one of each (`g`), and whichever loop was waiting took what came: what
	// a loop let go of had left under way came to another, which read it from memory let go of with the loop and died;
	// and every completion of any loop woke every other, so that one asked to wait did not.
	iocp:          win.HANDLE,
	afd:           win.HANDLE,
	// ZSP: what the system has under way of this loop's, each to complete by a port: what _destroy takes back and
	// waits out, so that the system writes into none of it (its OVERLAPPED, its buffers) once it is let go of.
	under:         ^Operation,
	// ZSP: how many threads are handing this loop a completion (route_completed) now, which _destroy waits out too.
	routing:       int,
	// ZSP: kept for good, by a release that gave up waiting (release_stuck): what is handed here after is dropped.
	abandoned:     bool,
	// ZSP: what a wait for a time is timed by: a high-resolution waitable timer, set only while a wait has a time, whose
	// firing a wait completion packet puts on the port (its entry's `lpOverlapped` is `&l.timer`). The port's own
	// timeout, in whole milliseconds, ends on the system's clock interrupt, every 15.6 ms unless some process has asked
	// for more of every one (timeBeginPeriod): a 5 ms wait was one of 15.6. Nil where the system has none (before
	// Windows 10 1803), and the port's timeout then.
	timer:         win.HANDLE,
	timer_packet:  win.HANDLE,
	timer_waiting: bool,      // the packet is tied to the timer and the port, and not yet taken from the port
	timer_due:     time.Tick, // when the timer is set to fire, {} if it is not set
	// ZSP: what a wake from another thread sets (_wake_up): an event, whose being set a wait completion packet puts on
	// the port, as the timer's firing (its entry's `lpOverlapped` is `&l.wake`). Upstream woke the loop by an APC
	// queued to its thread. A thread so woken, as one woken by a packet posted to its port, is given no boost, and
	// where every core is busy waits for one to come free: on Windows Server, whose quanta are long, a median 40 ms on
	// GitHub's runners, and over 100 ms. One woken by an event being set is boosted and runs at once, and so, it was
	// measured, is one waiting on the port for the event's packet: 9 µs at the median, and 45 at most, with every
	// core busy. The event keeps a wake until the packet is tied to it, which then goes on the port at once.
	wake:          win.HANDLE,
	wake_packet:   win.HANDLE,
	wake_waiting:  bool, // the packet is tied to the event and the port, and not yet taken from the port
	// ZSP: whether the loop is woken as upstream woke it, by an APC queued to its thread, whose waits are alertable:
	// where the event or its packet could not be made (wake_init), or the packet could not be tied to them (wake_arm),
	// from then on; or `wake_fallback` asked for it. Slower where every core is busy, but never lost.
	wake_by_apc:   bool,
	timeouts:      avl.Tree(^Operation),
	thread:        win.HANDLE, // what an APC is queued to
	completed:     queue.Queue(^Operation),
	completed_oob: Multi_Producer_Single_Consumer,
	state: enum {
		Working,
		Waking,
		Sleeping,
	},
	// ZSP: a wake not yet had by a tick (see _wake_up): set by every wake, whether or not the loop sleeps, and taken by
	// the tick that next waits, which then does not, or by the tick it ends.
	woken:         bool,
}

@(private="package")
_Handle :: distinct uintptr

@(private="package")
_CWD :: ~_Handle(99)

@(private="package")
MAX_RW :: mem.Gigabyte

@(private="package")
_Operation :: struct {
	over:    win.OVERLAPPED,
	timeout: ^Operation,
	// ZSP: its place among what the system has under way of its loop's (_Event_Loop.under), while it has.
	under:   struct {
		prev, next: ^Operation,
		held:       bool,
	},
}

@(private="package")
_Accept :: struct {
	// Space that gets the local and remote address written into it.
	addrs: [(size_of(win.sockaddr_in6)+16)*2]byte,
}

@(private="package")
_Close :: struct {}

@(private="package")
_Dial :: struct {
	addr: win.SOCKADDR_STORAGE_LH,
}

@(private="package")
_Read :: struct {}

@(private="package")
_Write :: struct {}

@(private="package")
_Send :: struct {
	bufs: Bufs,
}

@(private="package")
_Recv :: struct {
	source:     win.SOCKADDR_STORAGE_LH,
	source_len: win.INT,
	flags:      win.DWORD,
	bufs:       Bufs,
}

@(private="package")
_Timeout :: struct {
	expires: time.Time,
	target:  ^Operation,
}

@(private="package")
_Poll :: struct {
	info: AFD_Poll_Info,
}

@(private="package")
_Send_File :: struct {}

@(private="package")
_Remove :: struct {}

@(private="package")
_Link_Timeout :: struct {}

@(private="package")
_Splice :: struct {}

@(private="package")
_Open :: struct {}

@(private="package")
_Stat :: struct {}

@(private="package")
_init :: proc(l: ^Event_Loop, alloc: mem.Allocator) -> (err: General_Error) {
	l.allocator = alloc

	l.completed.data.allocator = l.allocator

	avl.init(&l.timeouts, timeouts_cmp, alloc)

	mpsc_init(&l.completed_oob, QUEUE_SIZE, l.allocator)
	defer if err != nil { mpsc_destroy(&l.completed_oob, l.allocator) }

	dup_ok := win.DuplicateHandle(
		win.GetCurrentProcess(), win.GetCurrentThread(),
		win.GetCurrentProcess(), &l.thread,
		0, false, win.DUPLICATE_SAME_ACCESS,
	)
	ensure(dup_ok == true)
	defer if err != nil { win.CloseHandle(l.thread) }

	// ZSP: a completion port and a handle on the socket driver of the loop's own (see _Event_Loop.iocp).
	win.ensure_winsock_initialized()

	// One thread, the loop's, waits on it.
	l.iocp = win.CreateIoCompletionPort(win.INVALID_HANDLE_VALUE, nil, 0, 1)
	if l.iocp == nil {
		err = General_Error(win.GetLastError())
		return
	}
	defer if err != nil { win.CloseHandle(l.iocp); l.iocp = nil }

	// ZSP: none where the system cannot give one: woken by APCs then, as upstream was (see _Event_Loop.wake_by_apc).
	if wake_fallback || !wake_init(l) {
		l.wake_by_apc = true
	}
	defer if err != nil { wake_destroy(l) }

	// A handle on the socket driver, used to poll sockets for readiness.
	iosb: win.IO_STATUS_BLOCK
	status := win.NtCreateFile(
		&l.afd,
		win.SYNCHRONIZE,
		&{
			Length = size_of(win.OBJECT_ATTRIBUTES),
			ObjectName = &{
				Length        = u16(len(afd_device_name)*2),
				MaximumLength = u16(len(afd_device_name)*2),
				Buffer        = raw_data(afd_device_name[:]),
			},
		},
		&iosb,
		nil,
		0,
		win.FILE_SHARE_READ|win.FILE_SHARE_WRITE,
		win.FILE_OPEN,
		0,
		nil,
		0,
	)
	if syserr := win.System_Error(win.RtlNtStatusToDosError(status)); syserr != .SUCCESS {
		l.afd = nil
		err = General_Error(syserr)
		return
	}
	if win.CreateIoCompletionPort(l.afd, l.iocp, 0, 0) != l.iocp {
		err = General_Error(win.GetLastError())
		win.CloseHandle(l.afd)
		l.afd = nil
		return
	}

	timer_init(l)
	return
}

// ZSP: the loop's timer (see _Event_Loop.timer), or none where the system cannot give one, or `timer_fallback` asks
// for none.
timer_init :: proc(l: ^Event_Loop) {
	if timer_fallback {
		return
	}
	l.timer = win.CreateWaitableTimerExW(nil, nil, win.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, win.TIMER_ALL_ACCESS)
	if l.timer == nil {
		return // ERROR_INVALID_PARAMETER before Windows 10 1803
	}
	if NtCreateWaitCompletionPacket(&l.timer_packet, win.GENERIC_ALL, nil) != 0 {
		win.CloseHandle(l.timer)
		l.timer, l.timer_packet = nil, nil
	}
}

timer_destroy :: proc(l: ^Event_Loop) {
	if l.timer == nil {
		return
	}
	// The packet's wait undone, and the packet taken from the port if it is there: nothing of the timer's is left.
	NtCancelWaitCompletionPacket(l.timer_packet, true)
	win.CloseHandle(l.timer_packet)
	win.CloseHandle(l.timer)
	l.timer, l.timer_packet = nil, nil
}

// ZSP: the loop's wake (see _Event_Loop.wake), or none, as the system could not make its event or its packet.
wake_init :: proc(l: ^Event_Loop) -> bool {
	l.wake = win.CreateEventW(nil, false, false, nil)
	if l.wake == nil {
		return false
	}
	if NtCreateWaitCompletionPacket(&l.wake_packet, win.GENERIC_ALL, nil) != 0 {
		win.CloseHandle(l.wake)
		l.wake, l.wake_packet = nil, nil
		return false
	}
	return true
}

wake_destroy :: proc(l: ^Event_Loop) {
	if l.wake == nil {
		return
	}
	// The packet's wait undone, and the packet taken from the port if it is there, as the timer's.
	NtCancelWaitCompletionPacket(l.wake_packet, true)
	win.CloseHandle(l.wake_packet)
	win.CloseHandle(l.wake)
	l.wake, l.wake_packet = nil, nil
}

// ZSP: the wake's packet tied to its event and the port, as the loop goes to wait, if it is not already: from then on
// a wake puts it on the port, and one sent already, as the loop worked, puts it there at once. Where the system will
// not tie it, the loop is woken by APCs from then on (see _Event_Loop.wake_by_apc), its waits being alertable; and
// `woken` says whether a wake set the event before it could know that, which then is not to be waited for.
wake_arm :: proc(l: ^Event_Loop) -> (woken: bool) {
	if l.wake_waiting || l.wake_by_apc { // only this thread changes either
		return false
	}
	signaled: win.BOOLEAN
	if win.NtAssociateWaitCompletionPacket(l.wake_packet, l.iocp, l.wake, nil, &l.wake, 0, 0, &signaled) != 0 {
		// Stored, sequentially consistent, before the event is looked at, as _wake_up sets the event before it looks
		// at this: either the wake queues an APC, or the event is found set here (see _wake_up).
		sync.atomic_store_explicit(&l.wake_by_apc, true, .Seq_Cst)
		return win.WaitForSingleObject(l.wake, 0) == win.WAIT_OBJECT_0
	}
	l.wake_waiting = true
	return false
}

// ZSP: whether a completion taken from the port is the wake's packet, which is then to be tied again.
wake_fired :: #force_inline proc(l: ^Event_Loop, event: win.OVERLAPPED_ENTRY) -> bool {
	if event.lpOverlapped != (^win.OVERLAPPED)(&l.wake) {
		return false
	}
	l.wake_waiting = false
	return true
}

@(private="package")
_wakes_by_apc :: proc() -> bool {
	l := _current_thread_event_loop()
	return l != nil && sync.atomic_load(&l.wake_by_apc)
}

@(private="package")
_waits_timed_finely :: proc() -> bool {
	l := _current_thread_event_loop()
	return l != nil && l.timer != nil
}

// ZSP: whether a completion taken from the port is the timer's firing, which is then done with.
timer_fired :: #force_inline proc(l: ^Event_Loop, event: win.OVERLAPPED_ENTRY) -> bool {
	if event.lpOverlapped != (^win.OVERLAPPED)(&l.timer) {
		return false
	}
	l.timer_waiting = false
	l.timer_due = {}
	return true
}

// ZSP: what to give the port to wait, in milliseconds, for a wait of `d` (negative for as long as it takes): where the
// loop has a timer, the timer is set for `d` and the port waits for as long as it takes, for the timer's firing too;
// where it has none, or it cannot be set, the port waits for `d` rounded up to whole milliseconds. A wait for as long
// as it takes leaves no timer set, and so the loop is woken by nothing but what it waits for.
wait_for :: proc(l: ^Event_Loop, d: time.Duration) -> win.DWORD {
	switch {
	case d < 0:
		timer_cancel(l)
		return win.INFINITE
	case d == 0:
		return 0
	case l.timer != nil && timer_set(l, d):
		return win.INFINITE
	}
	return wait_ms(d)
}

// Within this of when it is set to fire, the timer is not set again: each tick of a host for the same deadline asks
// for it again, a few microseconds later.
TIMER_SLACK :: 50 * time.Microsecond

// ZSP: the timer stopped, and its packet's wait undone, and the packet taken off the port if the timer fired while the
// loop did not wait: nothing of it is left to end a wait. Neither stopping the timer nor setting it again takes off the
// port a packet already on it, which ended the next wait at once, for nothing (Neon 3's audit of #68): one for a time
// the loop no longer waited for, as it woke sooner for something else.
timer_cancel :: proc(l: ^Event_Loop) {
	if l.timer_due != {} {
		CancelWaitableTimer(l.timer)
		l.timer_due = {}
	}
	if l.timer_waiting {
		NtCancelWaitCompletionPacket(l.timer_packet, true)
		l.timer_waiting = false
	}
}

timer_set :: proc(l: ^Event_Loop, d: time.Duration) -> bool {
	now := time.tick_now()
	due := time.tick_add(now, d)
	if l.timer_due == {} || time.tick_diff(now, l.timer_due) <= 0 || abs(time.tick_diff(l.timer_due, due)) > TIMER_SLACK {
		timer_cancel(l) // what the timer was set for is not waited for: nothing of it is to end this wait
		// Relative, so that the system's clock being set does not move it; in 100 ns, rounded up. Divided first:
		// upstream's -((d + 99) / 100) wrapped round, for a d near the most there is, to a time past, at once.
		ticks := i64(d) / 100 + (1 if i64(d) % 100 != 0 else 0)
		at := win.LARGE_INTEGER(-ticks)
		if !win.SetWaitableTimerEx(l.timer, &at, 0, nil, nil, nil, 0) {
			l.timer_due = {}
			return false
		}
		l.timer_due = due
	}
	if !l.timer_waiting {
		signaled: win.BOOLEAN
		if win.NtAssociateWaitCompletionPacket(l.timer_packet, l.iocp, l.timer, nil, &l.timer, 0, 0, &signaled) != 0 {
			CancelWaitableTimer(l.timer)
			l.timer_due = {}
			return false
		}
		l.timer_waiting = true
	}
	return true
}

// ZSP: a wait in whole milliseconds, rounded up, and short of INFINITE (odin-lang/Odin#8647). Upstream truncated it: a
// wait of under a millisecond, as is left of any once the system wakes a little early, was no wait, and the loop spun
// until it was over; and one of more than some 49 days wrapped round to a short one.
wait_ms :: proc(d: time.Duration) -> win.DWORD {
	if d <= 0 {
		return 0
	}
	ms := d / time.Millisecond
	if d % time.Millisecond != 0 {
		ms += 1
	}
	return win.DWORD(min(ms, time.Duration(win.INFINITE - 1)))
}

@(default_calling_convention = "system")
foreign kernel32 {
	CancelWaitableTimer :: proc(hTimer: win.HANDLE) -> win.BOOL ---
}

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system")
foreign ntdll {
	NtCreateWaitCompletionPacket :: proc(WaitCompletionPacketHandle: ^win.HANDLE, DesiredAccess: win.ACCESS_MASK, ObjectAttributes: win.POBJECT_ATTRIBUTES) -> win.NTSTATUS ---
	NtCancelWaitCompletionPacket :: proc(WaitCompletionPacketHandle: win.HANDLE, RemoveSignaledPacket: win.BOOLEAN) -> win.NTSTATUS ---
}

foreign import ntdll "system:ntdll.lib"

@(private="package")
_destroy :: proc(l: ^Event_Loop) -> (kept: bool) {
	// ZSP: called while what the loop's operations are made of is still had (see _release_thread_event_loop).
	// Everything of this loop's that the system has under way is removed (as those it was given are), and waited out:
	// until its completion is taken, the system may still write into its OVERLAPPED, and into what it reads into,
	// which are let go of with the loop. Upstream left them under way, and its completion, or a removal's, came later,
	// to another loop by the port they shared, which read it from the memory let go of and died, or, with that port
	// gone, the system wrote into whatever had the memory by then. What was done already is let go of as removed.
	// Neither calls back: as on Linux and macOS, nothing of a loop let go of is called back.
	for op := l.under; op != nil; op = op._impl.under.next {
		_remove(op) // nothing if removed already: its cancel was asked for then
	}
	for queue.len(l.completed) > 0 {
		op := queue.pop_front(&l.completed)
		_remove(op)
		handle_completed(op)
	}
	// ZSP: not for ever. What this loop has under way on a handle tied to another loop's port is handed here only by
	// that loop, as it ticks: one let go of first, or that does not tick, never hands it. Waited for, then, while
	// what is under way goes on being taken, and RELEASE_WAIT after the last was; then kept, as the system may still
	// write into it, and said, loudly, rather than this release hanging for ever (doc.odin: a handle is its loop's).
	waiting_since := time.tick_now()
	for l.under != nil {
		sync.atomic_store_explicit(&l.state, .Sleeping, .Release)
		took := false
		// One of this loop's on a handle tied to another's port is handed here by that loop, which wakes this one.
		for {
			op := (^Operation)(mpsc_dequeue(&l.completed_oob))
			if op == nil { break }
			handle_taken(op)
			took = true
		}
		if l.under == nil {
			break
		}
		left := max((release_wait.? or_else RELEASE_WAIT) - time.tick_since(waiting_since), 0)
		woken := wake_arm(l) // ZSP: so that a wake ends the wait (see _Event_Loop.wake); else it ends in `left`
		events: [64]win.OVERLAPPED_ENTRY
		removed: win.ULONG
		interrupted := woken
		if !win.GetQueuedCompletionStatusEx(l.iocp, &events[0], len(events), &removed, 0 if took || woken else wait_ms(left), true) {
			winerr := win.GetLastError()
			ensure(winerr == win.WAIT_IO_COMPLETION || winerr == win.WAIT_TIMEOUT, "the completion port failed while its loop was let go of")
			interrupted = winerr == win.WAIT_IO_COMPLETION // by a wake, before the port was looked at
			removed = 0
		}
		sync.atomic_store_explicit(&l.state, .Working, .Relaxed)
		for event in events[:removed] {
			if timer_fired(l, event) || wake_fired(l, event) {
				continue
			}
			op := container_of(container_of(event.lpOverlapped, _Operation, "over"), Operation, "_impl")
			if op.l == l {
				handle_taken(op)
				took = true
			} else {
				route_completed(op)
			}
		}
		// ZSP: given up on only once the port has been looked at and found to have nothing more: not when what it gave
		// filled `events`, other loops' all, with more behind them, maybe this one's; nor when a wake ended the look
		// before it was made; nor while another loop has handed something here meanwhile. Until then it is looked at
		// again, without waiting (Neon 2's audit of #82: 64 of another loop's ahead of this one's own, or a wake as
		// it looked, and the loop was kept for good with its own completion on the port).
		if took {
			waiting_since = time.tick_now()
		} else if left == 0 && !interrupted && int(removed) < len(events) && mpsc_count(&l.completed_oob) == 0 {
			// Nothing taken by the port, waited for not at all, nor handed here: RELEASE_WAIT since the last.
			release_stuck(l)
			sync.atomic_store_explicit(&l.abandoned, true, .Release)
			return true
		}
	}
	sync.atomic_store_explicit(&l.state, .Working, .Relaxed)
	// A thread that handed this loop the last of its own may still be waking it, which reads this loop's state and
	// wake event (ZSP: upstream's, its thread): some instructions, after which nothing is handed here, as nothing of
	// this loop's is under way.
	for sync.atomic_load_explicit(&l.routing, .Acquire) > 0 {
		win.SwitchToThread()
	}

	// What came of a handle tied to this loop, for an operation of another's, is that other's, as in __tick: what the
	// port has of those now is handed on. One of those that completes once the port is closed reaches no loop: a
	// handle is the loop's it was made on, or tied to, and is to be done with before that loop is let go of.
	timer_destroy(l)
	wake_destroy(l)
	if l.afd != nil {
		win.CloseHandle(l.afd)
	}
	for {
		events: [64]win.OVERLAPPED_ENTRY
		removed: win.ULONG
		if !win.GetQueuedCompletionStatusEx(l.iocp, &events[0], len(events), &removed, 0, false) || removed == 0 {
			break
		}
		for event in events[:removed] {
			if timer_fired(l, event) || wake_fired(l, event) {
				continue
			}
			op := container_of(container_of(event.lpOverlapped, _Operation, "over"), Operation, "_impl")
			assert(op.l != l)
			route_completed(op)
		}
	}
	win.CloseHandle(l.iocp)

	avl.destroy(&l.timeouts)
	queue.destroy(&l.completed)
	mpsc_destroy(&l.completed_oob, l.allocator)
	win.CloseHandle(l.thread)
	return false
}

// ZSP: how long a loop let go of waits for what it has under way to complete (see _destroy): a removal's completes at
// once, unless its handle is tied to a loop let go of before this one.
RELEASE_WAIT :: 10 * time.Second

// ZSP: what a loop let go of still has under way once RELEASE_WAIT is over, said, as an error; and the loop's memory
// kept, its port and handles open, for good, so that nothing the system still writes is written into what has another
// use by then. Nothing of it is called back.
release_stuck :: proc(l: ^Event_Loop) {
	counts: [Operation_Type]int
	for op := l.under; op != nil; op = op._impl.under.next {
		counts[op.type] += 1
	}
	b: strings.Builder
	b.buf.allocator = context.temp_allocator
	strings.write_string(&b, "an event loop let go of still has under way, nothing of it taken for ")
	strings.write_i64(&b, i64((release_wait.? or_else RELEASE_WAIT) / time.Second))
	strings.write_string(&b, " s:")
	for n, type in counts {
		if n > 0 {
			strings.write_byte(&b, ' ')
			strings.write_int(&b, n)
			strings.write_byte(&b, ' ')
			strings.write_string(&b, OPERATION_NAMES[type])
		}
	}
	strings.write_string(&b, ". Each is on a handle tied to another loop, which has not handed it its completion: that loop was let go of first, or does not tick (a handle is the loop's it was made on, or tied to, and is done with before that loop is let go of). This loop's memory is kept, for the system to write into.")
	if context.logger.procedure != nil && .Error >= context.logger.lowest_level {
		context.logger.procedure(context.logger.data, .Error, strings.to_string(b), context.logger.options, #location())
	}
}

OPERATION_NAMES := [Operation_Type]string {
	.None          = "none",
	.Accept        = "accept",
	.Close         = "close",
	.Dial          = "dial",
	.Read          = "read",
	.Recv          = "recv",
	.Send          = "send",
	.Write         = "write",
	.Timeout       = "timeout",
	.Poll          = "poll",
	.Send_File     = "send_file",
	.Open          = "open",
	.Stat          = "stat",
	._Link_Timeout = "link_timeout",
	._Remove       = "remove",
	._Splice       = "splice",
}

// ZSP: a completion of a handle tied to this loop's port, for an operation another loop made on it, is handed to that
// loop, as upstream handed one of the port every loop shared.
// That loop, waiting for what it has under way while it is let go of, waits this out too (`routing`), so that nothing
// here touches it once it is gone.
// One for a loop kept for good (`abandoned`) is dropped: nothing takes it, and its memory is kept, as the loop is.
route_completed :: proc(op: ^Operation) {
	op_l := op.l
	if sync.atomic_load_explicit(&op_l.abandoned, .Acquire) {
		return
	}
	sync.atomic_add_explicit(&op_l.routing, 1, .Acquire)
	defer sync.atomic_sub_explicit(&op_l.routing, 1, .Release)
	for !mpsc_enqueue(&op_l.completed_oob, op) {
		if sync.atomic_load_explicit(&op_l.abandoned, .Acquire) {
			return
		}
		warn("oob queue filled up, QUEUE_SIZE may need increasing")
		_wake_up(op_l)
		win.SwitchToThread()
	}
	_wake_up(op_l)
}

// ZSP: what the system has under way of a loop's, kept so that the loop is let go of only once none is (see _destroy).
// Each is put here as the system is given it, and taken as its completion is.
under_add :: proc(op: ^Operation) {
	assert(!op._impl.under.held)
	l := op.l
	op._impl.under = {next = l.under, held = true}
	if l.under != nil {
		l.under._impl.under.prev = op
	}
	l.under = op
}

under_take :: proc(op: ^Operation) {
	assert(op._impl.under.held)
	l := op.l
	u := &op._impl.under
	if u.prev != nil {
		u.prev._impl.under.next = u.next
	} else {
		l.under = u.next
	}
	if u.next != nil {
		u.next._impl.under.prev = u.prev
	}
	u^ = {}
}

// ZSP: an operation of this loop's whose completion the system has given, by a port.
handle_taken :: proc(op: ^Operation) {
	under_take(op)
	handle_completed(op)
}

@(private="package")
__tick :: proc(l: ^Event_Loop, timeout: time.Duration) -> (err: General_Error) {
	debug("tick")

	l.now = time.now()
	// ZSP: whether this tick has called anything back before its wait, which it then does not wait (see compute_wait).
	ran: bool
	next_timeout, fired := check_timeouts(l)
	ran ||= fired

	// Prevent infinite loop when callback adds to completed by storing length.
	n := queue.len(l.completed)
	if n > 0 {
		ran = true
		for _ in 0 ..< n {
			op := queue.pop_front(&l.completed)
			handle_completed(op)
		}
	}

	for {
		op := (^Operation)(mpsc_dequeue(&l.completed_oob))
		if op == nil { break }
		ran = true
		handle_taken(op)
	}

	// ZSP: with nothing under way, the tick waits all the same, as on Linux: for the caller's time (by the timer, see
	// wait_for), or for a wake from another thread (_wake_up's, by the loop's event, or an embedder's own APC), or,
	// with NO_TIMEOUT, for that wake alone. Upstream returned at once (impl_windows.odin:198): a loop with nothing under
	// way, as an embedded host's with only local clients, never slept, and its turns spun a core. A wake sent before
	// the loop sleeps is kept (l.woken, see _wake_up), and the tick then does not wait: else one sent just before this
	// tick, as its caller looked at what it was woken for, was lost, and the tick waited for ever.
	wait := compute_wait(l, timeout, next_timeout, ran)

	if wait != 0 {
		// ZSP: sequentially consistent, as is the take of l.woken below and _wake_up's store and look: see _wake_up.
		sync.atomic_store_explicit(&l.state, .Sleeping, .Seq_Cst)

		// There could be a race condition where we go sleeping at the same time as things get queued
		// and a wakeup isn't done because the state is not .Sleeping yet.
		// So after sleeping we first check our queues.
		for {
			op := (^Operation)(mpsc_dequeue(&l.queue))
			if op == nil { break }
			_exec(op)
		}

		for {
			op := (^Operation)(mpsc_dequeue(&l.completed_oob))
			if op == nil { break }
			ran = true
			handle_taken(op)
		}

		// The drains can add timeouts, and `timeout_exec` only puts those in
		// `l.timeouts` without posting anything
		next_timeout, fired = check_timeouts(l)
		ran ||= fired
		wait = compute_wait(l, timeout, next_timeout, ran)

		// ZSP: a wake sent before .Sleeping was stored, which did not set the event: the tick does not wait (see
		// _wake_up). One sent after it sets the event, which ends the wait however soon it comes (see wake_arm).
		if sync.atomic_exchange_explicit(&l.woken, false, .Seq_Cst) {
			wait = 0
		}
	}

	if wait == 0 && pool.num_outstanding(&l.operation_pool) == 0 {
		timer_cancel(l) // ZSP: nothing to wait for: nor is the timer left set for what was
	}

	// ZSP: the wait is the port's for nothing, and the timer's, to the microsecond, for a while (see _Event_Loop.timer).
	actual_timeout := wait_for(l, wait)
	waited := actual_timeout != 0
	if waited && wake_arm(l) {
		actual_timeout = 0 // woken, as the loop gave up the wake's packet (see wake_arm)
	}

	for {
		events: [256]win.OVERLAPPED_ENTRY
		entries_removed: win.ULONG
		if !win.GetQueuedCompletionStatusEx(l.iocp, &events[0], len(events), &entries_removed, actual_timeout, true) {
			winerr := win.GetLastError()
			switch winerr {
			case win.WAIT_TIMEOUT, win.WAIT_IO_COMPLETION:
				entries_removed = 0
			case:
				err = General_Error(winerr)
				return
			}
		}

		sync.atomic_store_explicit(&l.state, .Working, .Relaxed)

		if actual_timeout > 0 {
			// We may have just waited some time, lets update the current time.
			l.now = time.now()
		}

		if entries_removed > 0 {
			debug(int(entries_removed), "operations were completed")
		}

		for event in events[:entries_removed] {
			assert(event.lpOverlapped != nil)
			if timer_fired(l, event) || wake_fired(l, event) {
				continue
			}
			op := container_of(container_of(event.lpOverlapped, _Operation, "over"), Operation, "_impl")

			if op.l == l {
				handle_taken(op)
			} else {
				route_completed(op)
			}
		}

		if entries_removed < len(events) {
			break
		}

		// `events` was filled up, get more.
		debug("GetQueuedCompletionStatusEx filled entire events buffer, getting more")
		actual_timeout = 0
	}

	// ZSP: every wake sent by now is had by this tick, which returns: its caller, looking again, finds what it was woken
	// for. One sent after this is kept for the next tick (see _wake_up).
	sync.atomic_exchange_explicit(&l.woken, false, .Seq_Cst)

	// ZSP: what the wait was for, if it was for a time: the timeouts due by now, fired in this tick, as on Linux and
	// macOS. Upstream fired them in the next, after which it waited again, for whatever came next: a caller ticking
	// until a timeout fired ticked once more, and waited for that, however long it was.
	if waited {
		check_timeouts(l)
	}

	// A wake, or another loop routing a completion to us, can leave work queued.
	// Handle it here instead of waiting for the caller to tick again.
	for {
		op := (^Operation)(mpsc_dequeue(&l.queue))
		if op == nil { break }
		_exec(op)
	}

	for {
		op := (^Operation)(mpsc_dequeue(&l.completed_oob))
		if op == nil { break }
		handle_taken(op)
	}

	return nil

	// ZSP: how long to wait, negative for as long as it takes, rather than the port's whole milliseconds at once (see
	// wait_for). Not at all once the tick has called anything back (`ran`): what a callback did, its caller learns of
	// only once the tick returns, and may have something to do at once that it did not know of when it chose how long
	// the tick may wait. Upstream fired the timeouts due, and called back what was done already, as a tick began, and
	// then waited all the same: a caller that went on as the tick returned went on only once something else came.
	compute_wait :: proc(l: ^Event_Loop, timeout: time.Duration, next_timeout: Maybe(time.Duration), ran: bool) -> time.Duration {
		if ran || queue.len(l.completed) > 0 || mpsc_count(&l.completed_oob) > 0 {
			return 0
		}
		wait := timeout if timeout >= 0 else -1
		if next, ok := next_timeout.?; ok {
			wait = max(next, 0) if wait < 0 else min(wait, max(next, 0))
		}
		return wait
	}

	check_timeouts :: proc(l: ^Event_Loop) -> (expires: Maybe(time.Duration), fired: bool) {
		curr := l.now

		if avl.len(&l.timeouts) == 0 {
			return
		}

		debug(avl.len(&l.timeouts), "timeouts", "threshold", curr)

		// ZSP: the first, each time, its node out of the tree before it is completed. Upstream walked the tree with an
		// iterator, which holds the next node while one is completed: a callback that removed that next timeout freed
		// it under the iterator, which went on from freed memory.
		for {
			node := avl.first(&l.timeouts)
			if node == nil {
				break
			}
			op := node.value
			cexpires := time.diff(curr, op.timeout._impl.expires)

			debug("expires after", cexpires)

			removed := op._impl.timeout == (^Operation)(REMOVED)
			done    := cexpires <= 0
			if !removed && !done {
				break
			}
			avl.remove_node(&l.timeouts, node)
			if removed {
				debug("timeout removed!")
			} else {
				debug("timeout done!")
				fired = true
				handle_completed(op)
			}
		}

		// Don't merge this with the previous iteration because the `handle_completed` in that one might queue
		// more timeouts which we want to detect here.
		// For example: `timeout(time.Second, proc(_: ^Operation) { timeout(time.Second, ...) })`

		first := avl.first(&l.timeouts)
		if first != nil {
			op := first.value
			cexpires := time.diff(curr, op.timeout._impl.expires)
			debug("first timeout in the future is at", op.timeout._impl.expires, "after", cexpires)
			expires = cexpires
		}
		return
	}
}

handle_completed :: proc(op: ^Operation) {
	debug("handling", op.type)

	if op._impl.timeout == (^Operation)(REMOVED) {
		debug(op.type, "was removed")

		// Set an error, and call the internal callback.
		// This way resources are cleaned up properly, for example the result socket for dial.
		// If we just do nothing it will be leaked.

		if op._impl.over.Internal == nil {
			// There is no error from the kernel, set one ourselves.
			// This needs to be an NTSTATUS code, not a win32 error number.
			STATUS_REQUEST_ABORTED :: 0xC023000C
			op._impl.over.Internal = (^win.c_ulong)(uintptr(STATUS_REQUEST_ABORTED))
		}
	}

	result := Op_Result.Done
	switch op.type {
	case .Read:
		result = read_callback(op)
	case .Recv:
		result = recv_callback(op)
		if result == .Done {
			detached := op.detached
			maybe_callback(op)
			bufs_delete(&op.recv._impl.bufs, op.recv.bufs, op.l.allocator)
			if !detached {
				pool.put(&op.l.operation_pool, op)
			}
			return
		}
	case .Write:
		result = write_callback(op)
	case .Send:
		result = send_callback(op)
		if result == .Done {
			detached := op.detached
			maybe_callback(op)
			bufs_delete(&op.send._impl.bufs, op.send.bufs, op.l.allocator)
			if !detached {
				pool.put(&op.l.operation_pool, op)
			}
			return
		}
	case .Send_File:
		result = sendfile_callback(op)
	case .Accept:
		accept_callback(op)
	case .Dial:
		dial_callback(op)
	case .Poll:
		poll_callback(op)
	case .Timeout, .Open, .Stat, .Close:
		// no-op.
	case .None, ._Link_Timeout, ._Remove, ._Splice:
		fallthrough
	case:
		unreachable()
	}

	if result == .Pending {
		assert(op._impl.timeout != (^Operation)(REMOVED))
		debug(op.type, "pending")
		under_add(op) // ZSP: executed again, the rest of it (see _Event_Loop.under)
		return
	}

	// ZSP: snapshot detached before op.cb(op) (a detached callback may re-execute or reattach op)
	// and cancel any linked timeout before op.cb(op) so a re-executed detached op keeps its new timeout.
	detached := op.detached
	maybe_callback(op)
	if !detached {
		pool.put(&op.l.operation_pool, op)
	}

	maybe_callback :: proc(op: ^Operation) {
		if op._impl.timeout == (^Operation)(REMOVED) {
			debug(op.type, "done but removed")
			// ZSP: a file opened for an open removed meanwhile is closed, as nobody is handed it to close (as
			// let_go does on Linux and macOS). Upstream left it open, and the file held so.
			if op.type == .Open && op.open.err == nil && op.open.handle != INVALID_HANDLE {
				win.CloseHandle(win.HANDLE(op.open.handle))
			}
		} else {
			debug(op.type, "done")
			if timeout := op._impl.timeout; timeout != nil {
				debug("cancelling timeout of", op.type)
				op._impl.timeout = nil
				timeout.timeout._impl.target = nil
				_remove(timeout)
			}
			op.cb(op)
		}
	}
}

@(private="package")
_exec :: proc(op: ^Operation) {
	assert(op.l == _tls_event_loop)

	result: Op_Result
	switch op.type {
	case .Accept:    result = accept_exec(op)
	case .Close:     close_exec(op); result = .Done
	case .Dial:      result = dial_exec(op)
	case .Recv:      result = recv_exec(op)
	case .Send:      result = send_exec(op)
	case .Send_File: result = sendfile_exec(op)
	case .Read:      result = read_exec(op)
	case .Write:     result = write_exec(op)
	case .Timeout:   result = timeout_exec(op)
	case .Poll:      result = poll_exec(op)
	case .Open:      open_exec(op); result = .Done
	case .Stat:      stat_exec(op); result = .Done
	case .None, ._Link_Timeout, ._Remove, ._Splice:
		unreachable()
	}

	switch result {
	case .Pending:
		// no-op, in kernel.
		debug("exec", op.type, "pending")
		// ZSP: what the system has under way, to complete by a port (a timeout is the loop's own, in `l.timeouts`).
		if op.type != .Timeout {
			under_add(op)
		}
	case .Done:
		debug("exec", op.type, "done immediately")
		_, err := queue.append(&op.l.completed, op) // Got result, handle it next tick.
		ensure(err == nil, "allocation failure")
	}
}

@(private="package")
_open_sync :: proc(l: ^Event_Loop, name: string, dir: Handle, mode: File_Flags, perm: Permissions) -> (handle: Handle, err: FS_Error) {
	if len(name) == 0 {
		err = .Invalid_Argument
		return
	}
	// ZSP: a file is opened for an event loop's port: with no loop on this thread, there is none to tie it to.
	if l == nil {
		return INVALID_HANDLE, .Invalid_Argument
	}

	dir := dir

	is_abs := filepath.is_abs(name)
	is_cwd: bool
	cwd_path: win.wstring
	if !is_abs && dir == CWD {
		is_cwd = true

		cwd_len := win.GetCurrentDirectoryW(0, nil)
		assert(cwd_len > 0)
		cwd_buf, cwd_err := make([]u16, cwd_len, l.allocator)
		if cwd_err != nil { return INVALID_HANDLE, .Allocation_Failed }
		cwd_len = win.GetCurrentDirectoryW(cwd_len, raw_data(cwd_buf))
		assert(int(cwd_len) == len(cwd_buf)-1)
		cwd_path = win.wstring(raw_data(cwd_buf))

		dir = Handle(win.CreateFileW(
			cwd_path,
			win.GENERIC_READ,
			win.FILE_SHARE_READ|win.FILE_SHARE_WRITE,
			nil,
			win.OPEN_EXISTING,
			win.FILE_FLAG_BACKUP_SEMANTICS,
			nil,
		))
		if dir == INVALID_HANDLE {
			err = FS_Error(win.GetLastError())
			return
		}
	}
	defer if is_cwd {
		delete(cwd_path, l.allocator)
		win.CloseHandle(win.HANDLE(dir))
	}

	path, was_alloc := _normalize_path(name, l.allocator)
	defer if was_alloc { delete(path, l.allocator) }

	wpath := win.utf8_to_utf16(path, l.allocator)
	defer delete(wpath, l.allocator)

	if path == "" || wpath == nil {
		return INVALID_HANDLE, .Allocation_Failed
	}

	path_len := len(wpath) * 2
	if path_len > int(max(u16)) {
		err = .Invalid_Argument
		return
	}

	access: u32
	switch mode & {.Read, .Write} {
	case {.Read}:         access = win.FILE_GENERIC_READ
	case {.Write}:        access = win.FILE_GENERIC_WRITE
	case {.Read, .Write}: access = win.FILE_GENERIC_READ | win.FILE_GENERIC_WRITE
	}

	if .Create in mode {
		access |= win.FILE_GENERIC_WRITE
	}
	if .Append in mode {
		access &~= win.FILE_GENERIC_WRITE
		access |= win.FILE_APPEND_DATA
	}
	share_mode := u32(win.FILE_SHARE_READ | win.FILE_SHARE_WRITE)

	create_mode: u32 = win.FILE_OPEN
	switch {
	case mode & {.Create, .Excl} == {.Create, .Excl}:
		create_mode = win.FILE_CREATE
	case mode & {.Create, .Trunc} == {.Create, .Trunc}:
		create_mode = win.FILE_OVERWRITE_IF
	case mode & {.Create} == {.Create}:
		create_mode = win.FILE_OPEN_IF
	case mode & {.Trunc} == {.Trunc}:
		create_mode = win.FILE_OVERWRITE
	}

	attrs: u32 = win.FILE_ATTRIBUTE_NORMAL

	if .Write_User not_in perm {
		attrs = win.FILE_ATTRIBUTE_READONLY
		if create_mode == win.FILE_OVERWRITE_IF {
			// NOTE(bill): Open has just asked to create a file in read-only mode.
			// If the file already exists, to make it akin to a *nix open call,
			// the call preserves the existing permissions.

			h: win.HANDLE
			io_status: win.IO_STATUS_BLOCK
			status := win.NtCreateFile(
				&h,
				access,
				&{
					Length = size_of(win.OBJECT_ATTRIBUTES),
					RootDirectory = is_abs ? nil : win.HANDLE(dir),
					ObjectName = &{
						Length        = u16(path_len),
						MaximumLength = u16(path_len),
						Buffer        = raw_data(wpath),
					},
				},
				&io_status,
				nil,
				win.FILE_ATTRIBUTE_NORMAL,
				share_mode,
				win.FILE_OVERWRITE,
				0,
				nil,
				0,
			)
			syserr := win.System_Error(win.RtlNtStatusToDosError(status))
			#partial switch syserr {
			case .FILE_NOT_FOUND, .BAD_NETPATH, .PATH_NOT_FOUND:
				// File does not exists, create the file
			case .SUCCESS:
				handle, err = associate_opened(h, l)
				return
			case:
				err = FS_Error(syserr)
				return
			}
		}
	}

	h: win.HANDLE
	io_status: win.IO_STATUS_BLOCK
	status := win.NtCreateFile(
		&h,
		access,
		&{
			Length = size_of(win.OBJECT_ATTRIBUTES),
			RootDirectory = is_abs ? nil : win.HANDLE(dir),
			ObjectName = &{
				Length        = u16(path_len),
				MaximumLength = u16(path_len),
				Buffer        = raw_data(wpath),
			},
		},
		&io_status,
		nil,
		attrs,
		share_mode,
		create_mode,
		0,
		nil,
		0,
	)
	syserr := win.System_Error(win.RtlNtStatusToDosError(status))
	#partial switch syserr {
	case .SUCCESS:
		handle, err = associate_opened(h, l)
		return
	case:
		err = FS_Error(syserr)
		return
	}

	@(require_results)
	_normalize_path :: proc(path: string, allocator := context.allocator) -> (fixed: string, allocated: bool) {
		// An UNC path or relative, just replace slashes.
		if strings.has_prefix(path, `\\`) || !filepath.is_abs(path) {
			return strings.replace_all(path, `/`, `\`)
		}

		path_buf, err := make([]byte, len(PREFIX)+len(path)+1, allocator)
		if err != nil { return }
		defer if !allocated { delete(path_buf, allocator) }

		PREFIX :: `\??`
		copy(path_buf, PREFIX)
		n := len(path)
		r, w := 0, len(PREFIX)
		for r < n {
			switch {
			case filepath.is_separator(path[r]):
				r += 1
			case path[r] == '.' && (r+1 == n || filepath.is_separator(path[r+1])):
			// \.\
				r += 1
			case r+1 < n && path[r] == '.' && path[r+1] == '.' && (r+2 == n || filepath.is_separator(path[r+2])):
			// Skip \..\ paths
				return path, false
			case:
				path_buf[w] = '\\'
				w += 1
				for r < n && !filepath.is_separator(path[r]) {
					path_buf[w] = path[r]
					r += 1
					w += 1
				}
			}
		}

		// Root directories require a trailing \
		if w == len(`\\?\c:`) {
			path_buf[w] = '\\'
			w += 1
		}

		allocated = true
		fixed = string(path_buf[:w])
		return
	}
}

@(private="package")
_listen :: proc(socket: TCP_Socket, backlog := 1000) -> (err: Listen_Error) {
	if res := win.listen(win.SOCKET(socket), i32(backlog)); res == win.SOCKET_ERROR {
		err = net._listen_error()
	}
	return
}

@(private="package")
_create_socket :: proc(
	l: ^Event_Loop,
	family: Address_Family,
	protocol: Socket_Protocol,
) -> (
	socket: Any_Socket,
	err: Create_Socket_Error,
) {
	// ZSP: not inheritable, as it is made, so that no process this one starts is handed it, nor holds its port, or its
	// connection, for as long as it lives (an accepted one is made here too, for AcceptEx). core:net's create_socket
	// makes one by socket(), which is inheritable; and SetHandleInformation after would race a CreateProcess in another
	// thread. Overlapped, as socket() makes one, for the completion port.
	c_family: i32 = win.AF_INET if family == .IP4 else win.AF_INET6
	c_type: i32 = win.SOCK_STREAM if protocol == .TCP else win.SOCK_DGRAM
	c_protocol: i32 = win.IPPROTO_TCP if protocol == .TCP else win.IPPROTO_UDP
	sock := win.WSASocketW(c_family, c_type, c_protocol, nil, 0, win.WSA_FLAG_OVERLAPPED | win.WSA_FLAG_NO_HANDLE_INHERIT)
	if sock == win.INVALID_SOCKET {
		return nil, net._create_socket_error()
	}
	socket = TCP_Socket(sock) if protocol == .TCP else UDP_Socket(sock)

	association_err := _associate_socket(socket, l)
	// ZSP: a socket that cannot be tied to the loop's port is closed, and that it could not be made is said. Upstream
	// asserted it could always be, as the socket was made here; but there is no port to tie it to where this thread
	// has no event loop, and the system may refuse what a socket needs of it (a layered provider's socket may not skip
	// the port on success). Neither is the program's to die of.
	if association_err != nil {
		net.close(socket)
		socket = nil
		err = .Network_Unreachable if association_err == .Network_Unreachable else .Unknown
	}
	return
}

@(private="package")
_dial_tcp_blocking :: proc(endpoint: Endpoint) -> (socket: TCP_Socket, err: net.Network_Error) {
	c_family: i32 = win.AF_INET if family_from_endpoint(endpoint) == .IP4 else win.AF_INET6
	sock := win.WSASocketW(c_family, win.SOCK_STREAM, win.IPPROTO_TCP, nil, 0, win.WSA_FLAG_NO_HANDLE_INHERIT)
	if sock == win.INVALID_SOCKET {
		return 0, net._create_socket_error()
	}
	sockaddr := endpoint_to_sockaddr(endpoint)
	if win.connect(sock, &sockaddr, size_of(sockaddr)) < 0 {
		err = net._dial_error()
		win.closesocket(sock)
		return 0, err
	}
	return TCP_Socket(sock), nil
}

@(private="package")
_remove :: proc(target: ^Operation) {
	debug("remove", target.type)

	if target._impl.timeout == (^Operation)(REMOVED) {
		return
	}

	if target._impl.timeout != nil {
		_remove(target._impl.timeout)
	}

	target._impl.timeout = (^Operation)(REMOVED)

	switch target.type {
	case .Timeout:
		if avl.remove_value(&target.l.timeouts, target) {
			debug("removed timeout directly")
			if !target.detached {
				pool.put(&target.l.operation_pool, target)
			}
		} else {
			debug("timeout is in completed queue, will be picked up there")
		}
		return

	case .Close, .Open, .Stat:
		// Synchronous ops, picked up in handler.
		return

	case .Poll:
		// The poll may have completed already, with its completion queued but not yet
		// handled, `NOT_FOUND` is expected rather than exceptional.
		if !win.CancelIoEx(target.l.afd, &target._impl.over) {
			#partial switch win.System_Error(win.GetLastError()) {
			case .NOT_FOUND:
				// nop
			case: assert(false, "unexpected CancelIoEx error")
			}
		}

	case .Accept, .Dial, .Read, .Recv, .Send, .Write, .Send_File:
		if is_pending(target._impl.over) {
			handle := operation_handle(target)
			assert(handle != win.INVALID_HANDLE)
			ok := win.CancelIoEx(handle, &target._impl.over)
			if !ok {
				err := win.System_Error(win.GetLastError())
				#partial switch err {
				case .NOT_FOUND:
					debug("Remove: Cancel", target.type, "NOT_FOUND")
				case .INVALID_HANDLE:
					debug("Remove: Cancel", target.type, "INVALID_HANDLE") // Likely closed already.
				case:
					assert(false, "unexpected CancelIoEx error")
				}
			}
		}

	case ._Remove:
		panic("can't remove a removal")

	case .None, ._Splice, ._Link_Timeout:
		fallthrough
	case:
		unreachable()
	}
}

@(private="package")
_associate_handle :: proc(handle: uintptr, l: ^Event_Loop) -> (Handle, Association_Error) {
	// ZSP: to the loop's own port (see _Event_Loop.iocp); and with no loop on this thread, to none. Upstream tied it
	// to the port every loop shared, whichever made it, or to a new one nobody waited on where no loop was left.
	if l == nil {
		return INVALID_HANDLE, .No_Event_Loop
	}
	handle_iocp := win.CreateIoCompletionPort(win.HANDLE(handle), l.iocp, 0, 0)
	if handle_iocp != l.iocp {
		return INVALID_HANDLE, .Not_Possible_To_Associate
	}

	cmode: byte
	cmode |= win.FILE_SKIP_COMPLETION_PORT_ON_SUCCESS
	cmode |= win.FILE_SKIP_SET_EVENT_ON_HANDLE
	ok := win.SetFileCompletionNotificationModes(win.HANDLE(handle), cmode)

	// ZSP: refused, said, rather than asserted. A handle that would post a completion for what is done at once would
	// have it handled twice (by a socket of a layered service provider that is not the system's own, it is refused).
	if !ok {
		return INVALID_HANDLE, .Not_Possible_To_Associate
	}

	return Handle(handle), nil
}

// ZSP: a file just opened, tied to the loop; closed, and its open failed, where it cannot be.
associate_opened :: proc(h: win.HANDLE, l: ^Event_Loop) -> (handle: Handle, err: FS_Error) {
	association_err: Association_Error
	handle, association_err = _associate_handle(uintptr(h), l)
	if association_err != nil {
		win.CloseHandle(h)
		return INVALID_HANDLE, .Invalid_Argument if association_err == .No_Event_Loop else .Unsupported
	}
	return
}

@(private="package")
_associate_socket :: proc(socket: Any_Socket, l: ^Event_Loop) -> Association_Error {
	if l == nil {
		return .No_Event_Loop // ZSP: before the socket is made non-blocking, as nothing is done with it
	}
	if err := net.set_blocking(socket, false); err != nil {
		switch err {
		case .None:                unreachable()
		case .Network_Unreachable: return .Network_Unreachable
		case .Invalid_Argument:    return .Invalid_Handle
		case .Unknown:             fallthrough
		case:                      return Association_Error(net.last_platform_error())
		}
	}

	_, err := _associate_handle(uintptr(net.any_socket_to_socket(socket)), l)
	return err
}

@(private="package")
_wake_up :: proc(l: ^Event_Loop) {
	// ZSP: kept, as Linux's eventfd and kqueue's EVFILT_USER keep a wake, whether or not the loop sleeps yet. Upstream
	// queued the APC only while the loop was .Sleeping, and dropped the wake otherwise: one sent after the loop's owner
	// looked at what it was woken for, and before __tick stored .Sleeping, was lost, and a tick with nothing under way
	// then waited for ever. Stored before the state is looked at, both sequentially consistent, as __tick stores
	// .Sleeping before it takes this: either the tick finds the wake, or this finds it sleeping and sets the event.
	// The event, not upstream's APC, so that the loop's thread is boosted and runs at once (see _Event_Loop.wake).
	sync.atomic_store_explicit(&l.woken, true, .Seq_Cst)
	_, exchanged := sync.atomic_compare_exchange_strong(&l.state, .Sleeping, .Waking)
	if !exchanged {
		return
	}
	// Where the loop has given up the event's packet, as it may have meanwhile, only an APC ends its wait. Looked at
	// after the event is set, as wake_arm looks at the event after it gives the packet up: either this finds it given
	// up, or wake_arm finds the event set.
	if !sync.atomic_load_explicit(&l.wake_by_apc, .Seq_Cst) {
		win.SetEvent(l.wake)
		if !sync.atomic_load_explicit(&l.wake_by_apc, .Seq_Cst) {
			return
		}
	}
	win.QueueUserAPC(proc "system" (Parameter: win.ULONG_PTR) {}, l.thread, 0)
}

@(private="package")
_yield :: proc() {
	win.SwitchToThread()
}

// Start file private.

QUEUE_SIZE :: 128

REMOVED :: rawptr(max(uintptr)-1)

INVALID_HANDLE :: Handle(win.INVALID_HANDLE)

Op_Result :: enum {
	Done,
	Pending,
}

operation_handle :: proc(op: ^Operation) -> win.HANDLE {
	switch op.type {
	case .Accept:          return win.HANDLE(uintptr(op.accept.socket))
	case .Close:
		switch fd in op.close.subject {
		case TCP_Socket: return win.HANDLE(uintptr(fd))
		case UDP_Socket: return win.HANDLE(uintptr(fd))
		case Handle:     return win.HANDLE(uintptr(fd))
		case:
			unreachable()
		}
	case .Dial:            return win.HANDLE(uintptr(op.dial.socket))
	case .Read:            return win.HANDLE(op.read.handle)
	case .Write:           return win.HANDLE(op.write.handle)
	case .Recv:            return win.HANDLE(uintptr(net.any_socket_to_socket(op.recv.socket)))
	case .Send:            return win.HANDLE(uintptr(net.any_socket_to_socket(op.send.socket)))
	case .Send_File:       return win.HANDLE(uintptr(net.any_socket_to_socket(op.sendfile.socket)))
	case .Poll:            return op.l.afd
	case .Stat:            return win.HANDLE(uintptr(op.stat.handle))

	case .Timeout, .Open, ._Splice, ._Link_Timeout, ._Remove, .None:
		return win.INVALID_HANDLE
	case:
		unreachable()
	}
}

close_exec :: proc(op: ^Operation) {
	assert(op.type == .Close)

	switch h in op.close.subject {
	case Handle:
		if !win.CloseHandle(win.HANDLE(h)) {
			op.close.err = FS_Error(win.GetLastError())
		}
	case TCP_Socket:
		if win.closesocket(win.SOCKET(h)) != win.NO_ERROR {
			op.close.err = FS_Error(win.WSAGetLastError())
		}
	case UDP_Socket:
		if win.closesocket(win.SOCKET(h)) != win.NO_ERROR {
			op.close.err = FS_Error(win.WSAGetLastError())
		}
	case:
		op.close.err = .Invalid_Argument
		return
	}
}

@(require_results)
accept_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Accept)
	assert(is_fresh(op._impl.over))

	family := Address_Family.IP4
	{
		ep, err := bound_endpoint(op.accept.socket)
		if err != nil {
			op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
			op.accept.err = net._accept_error()
			return .Done
		}

		if _, is_ip6 := ep.address.(IP6_Address); is_ip6 {
			family = .IP6
		}
	}

	client, err := _create_socket(op.l, family, .TCP)
	if err != nil {
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.accept.err = net._accept_error()
		return .Done
	}


	op.accept.client = client.(TCP_Socket)

	received: win.DWORD
	if !win.AcceptEx(
		win.SOCKET(op.accept.socket),
		win.SOCKET(op.accept.client),
		&op.accept._impl.addrs,
		0,
		size_of(win.sockaddr_in6) + 16,
		size_of(win.sockaddr_in6) + 16,
		&received,
		&op._impl.over,
	) {
		// ZSP: only ERROR_IO_PENDING leaves the operation to complete later. Any other failure is its result now, and
		// no completion will come for it: upstream took one that left `over.Internal` at STATUS_PENDING, as each does,
		// or set otherwise, for one under way, and waited for ever (odin-lang/Odin#8644).
		if left_pending() {
			link_timeout(op, op.accept.expires)
			return .Pending
		}
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.accept.err = net._accept_error()
	}

	return .Done
}

accept_callback :: proc(op: ^Operation) {
	assert(op.type == .Accept)

	defer if op.accept.err != nil && op.accept.client != 0 { // ZSP: no socket closed that was never made
		win.closesocket(win.SOCKET(op.accept.client))
	}

	if op.accept.err != nil {
		return
	}

	_, err := wsa_get_result(win.SOCKET(op.accept.socket), op._impl.over)
	#partial switch err {
	case .SUCCESS:
		local_addr: ^win.sockaddr
		local_addr_len: win.INT
		remote_addr: ^win.sockaddr
		remote_addr_len: win.INT
		win.GetAcceptExSockaddrs(
			&op.accept._impl.addrs,
			0,
			size_of(win.sockaddr_in6) + 16,
			size_of(win.sockaddr_in6) + 16,
			&local_addr,
			&local_addr_len,
			&remote_addr,
			&remote_addr_len,
		)

		assert(remote_addr_len <= size_of(win.SOCKADDR_STORAGE_LH))
		op.accept.client_endpoint = sockaddr_to_endpoint((^win.SOCKADDR_STORAGE_LH)(remote_addr))

		// enables getsockopt, setsockopt, getsockname, getpeername, etc.
		listener := win.SOCKET(op.accept.socket)
		// ZSP: checked; without it, the socket is one that shutdown, getpeername and the rest fail on.
		if win.setsockopt(win.SOCKET(op.accept.client), win.SOL_SOCKET, win.SO_UPDATE_ACCEPT_CONTEXT, &listener, size_of(listener)) != 0 {
			op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
			op.accept.err = net._accept_error()
		}

	case .OPERATION_ABORTED:
		// This error could also happen when the user calls close on the socket.
		if check_timed_out(op, op.accept.expires) {
			op.accept.err = Accept_Error.Timeout
			return
		}
		fallthrough

	case:
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.accept.err = net._accept_error()
	}
}

@(require_results)
dial_exec :: proc(op: ^Operation) -> (result: Op_Result) {
	assert(op.type == .Dial)
	assert(is_fresh(op._impl.over))

	if op.dial.endpoint.port == 0 {
		op.dial.err = .Port_Required
		return .Done
	}

	family := family_from_endpoint(op.dial.endpoint)
	osocket, socket_err := _create_socket(op.l, family, .TCP)
	if socket_err != nil {
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.dial.err = socket_err
		return .Done
	}

	op.dial.socket = osocket.(TCP_Socket)

	sockaddr := endpoint_to_sockaddr({IP6_Any if family == .IP6 else net.IP4_Any, 0})
	res      := win.bind(win.SOCKET(op.dial.socket), &sockaddr, size_of(sockaddr))
	if res < 0 {
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.dial.err = net._bind_error()
		// ZSP: closed by dial_callback, as every failed dial's socket is: closing it here too closed it twice, the
		// second time whatever socket had been given the same handle meanwhile (odin-lang/Odin#8645).
		return .Done
	}

	op.dial._impl.addr = endpoint_to_sockaddr(op.dial.endpoint)

	connect_ex: win.LPFN_CONNECTEX
	load_socket_fn(win.SOCKET(op.dial.socket), win.WSAID_CONNECTEX, &connect_ex)

	transferred: win.DWORD
	if !connect_ex(
		win.SOCKET(op.dial.socket),
		&op.dial._impl.addr,
		size_of(op.dial._impl.addr),
		nil,
		0,
		&transferred,
		&op._impl.over,
	) {
		// ZSP: only ERROR_IO_PENDING leaves the operation to complete later. Any other failure is its result now, and
		// no completion will come for it: upstream took one that left `over.Internal` at STATUS_PENDING, as each does,
		// or set otherwise, for one under way, and waited for ever (odin-lang/Odin#8644).
		if left_pending() {
			link_timeout(op, op.dial.expires)
			return .Pending
		}
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.dial.err = net._dial_error()
	}

	return .Done
}

dial_callback :: proc(op: ^Operation) {
	assert(op.type == .Dial)

	defer if op.dial.err != nil && op.dial.socket != 0 { // ZSP: no socket closed that was never made
		win.closesocket(win.SOCKET(op.dial.socket))
	}

	if op.dial.err != nil {
		return
	}

	_, err := wsa_get_result(win.SOCKET(op.dial.socket), op._impl.over)
	#partial switch err {
	case .SUCCESS:
		// enables getsockopt, setsockopt, getsockname, getpeername, etc.
		// ZSP: checked, as for an accepted socket.
		if win.setsockopt(win.SOCKET(op.dial.socket), win.SOL_SOCKET, win.SO_UPDATE_CONNECT_CONTEXT, nil, 0) != 0 {
			op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
			op.dial.err = net._dial_error()
		}

	case .OPERATION_ABORTED:
		op.dial.err = Dial_Error.Timeout

	case:
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.dial.err = net._dial_error()
	}
}

@(require_results)
read_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Read)
	op._impl.over = {} // Can be called multiple times.

	op._impl.over.OffsetFull = u64(op.read.offset) + u64(op.read.read)

	to_read := op.read.buf[op.read.read:]

	read: win.DWORD
	if !win.ReadFile(
		win.HANDLE(op.read.handle),
		raw_data(to_read),
		win.DWORD(min(len(to_read), MAX_RW)),
		&read,
		&op._impl.over,
	) {
		assert(read == 0)
		// ZSP: as for sockets (see left_pending): only ERROR_IO_PENDING leaves it to complete later. A read that fails
		// as it is made leaves `over.Internal` at STATUS_PENDING, and no completion comes for it (measured: a file
		// opened only to write, read); upstream took it for one under way, or for one whose completion would come.
		err := win.GetLastError()
		if win.System_Error(err) == .IO_PENDING {
			link_timeout(op, op.read.expires)
			return .Pending
		}
		if win.System_Error(err) == .HANDLE_EOF {
			// ZSP: the end of the file, met as the read is made. After bytes read before it, that is no failure: the
			// read is done with what it has, as on Linux and macOS, and read_callback is to see a read of nothing,
			// done, rather than whatever this left in `over`. Upstream failed it with error 38.
			if op.read.read == 0 {
				op.read.err = .EOF
			} else {
				op._impl.over.Internal = nil
				op._impl.over.InternalHigh = nil
			}
			return .Done
		}
		op.system_error = u16(err)
		op.read.err = FS_Error(err)
		return .Done
	}

	assert(uintptr(read) == uintptr(op._impl.over.InternalHigh))
	return .Done
}

@(require_results)
read_callback :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Read)

	if op.read.err != nil {
		return .Done
	}

	n, err := get_result(op._impl.over)
	#partial switch err {
	case .SUCCESS:
		// ZSP: a read of nothing, of a buffer with room, is one at the end of the file (read_exec makes one so of the
		// end met as a read is made): done, as below.
		if n == 0 && op.read.read < len(op.read.buf) {
			if op.read.read == 0 {
				op.read.err = .EOF
			}
			return .Done
		}
	case .OPERATION_ABORTED:
		// This error could also happen when the user calls close on the handle.
		if check_timed_out(op, op.read.expires) {
			op.read.err = .Timeout
			return .Done
		}
		fallthrough
	case .HANDLE_EOF:
		// ZSP: the end, after bytes or before any, ends the read: done with what it has. Upstream, after bytes, went on
		// to read again for the rest, at the end again, for ever.
		if op.read.read == 0 {
			op.read.err = .EOF
		}
		return .Done
	case:
		op.system_error = u16(err)
		op.read.err = FS_Error(err)
		return .Done
	}

	op.read.read += n
	if op.read.all && op.read.read < len(op.read.buf) {
		switch read_exec(op) {
		case .Done:    return read_callback(op)
		case .Pending: return .Pending
		}
	}

	return .Done
}

@(require_results)
write_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Write)
	op._impl.over = {} // Can be called multiple times.

	op._impl.over.OffsetFull = u64(op.write.offset) + u64(op.write.written)

	to_write := op.write.buf[op.write.written:]

	written: win.DWORD
	if !win.WriteFile(
		win.HANDLE(op.write.handle),
		raw_data(to_write),
		win.DWORD(min(len(to_write), MAX_RW)),
		&written,
		&op._impl.over,
	) {
		assert(written == 0)
		// ZSP: as for a read.
		err := win.GetLastError()
		if win.System_Error(err) == .IO_PENDING {
			link_timeout(op, op.write.expires)
			return .Pending
		}
		op.system_error = u16(err)
		op.write.err = FS_Error(err)
		return .Done
	}

	assert(uintptr(written) == uintptr(op._impl.over.InternalHigh))
	return .Done
}

@(require_results)
write_callback :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Write)

	if op.write.err != nil {
		return .Done
	}

	n, err := get_result(op._impl.over)
	#partial switch err {
	case .SUCCESS:
	case .OPERATION_ABORTED:
		// This error could also happen when the user calls close on the handle.
		if check_timed_out(op, op.write.expires) {
			op.write.err = .Timeout
			return .Done
		}
		fallthrough
	case:
		op.system_error = u16(err) // ZSP: see Operation.system_error
		op.write.err = FS_Error(err)
		return .Done
	}

	op.write.written += n
	if op.write.all && op.write.written < len(op.write.buf) {
		switch write_exec(op) {
		case .Done:    return write_callback(op)
		case .Pending: return .Pending
		}
	}

	return .Done
}

@(require_results)
recv_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Recv)
	op._impl.over = {} // Can be called multiple times.

	if op.recv.err != nil {
		return .Done
	}

	bufs, _  := bufs_to_process(&op.recv._impl.bufs, op.recv.bufs, op.recv.received)
	win_bufs := ([^]win.WSABUF)(intrinsics.alloca(size_of(win.WSABUF) * len(bufs), align_of(win.WSABUF)))
	for buf, i in bufs {
		assert(i64(len(buf)) < i64(max(u32)))
		win_bufs[i] = {len=u32(len(buf)), buf=raw_data(buf)}
	}

	status: win.c_int
	switch sock in op.recv.socket {
	case TCP_Socket:
		status = win.WSARecv(
			win.SOCKET(sock),
			win_bufs,
			u32(len(bufs)),
			nil,
			&op.recv._impl.flags,
			win.LPWSAOVERLAPPED(&op._impl.over),
			nil,
		)
	case UDP_Socket:
		op.recv._impl.source_len = size_of(op.recv._impl.source)
		status = win.WSARecvFrom(
			win.SOCKET(sock),
			win_bufs,
			u32(len(bufs)),
			nil,
			&op.recv._impl.flags,
			(^win.sockaddr)(&op.recv._impl.source),
			&op.recv._impl.source_len,
			win.LPWSAOVERLAPPED(&op._impl.over),
			nil,
		)
	}

	if status == win.SOCKET_ERROR {
		// ZSP: only ERROR_IO_PENDING leaves the operation to complete later. Any other failure is its result now, and
		// no completion will come for it: upstream took one that left `over.Internal` at STATUS_PENDING, as each does,
		// or set otherwise, for one under way, and waited for ever (odin-lang/Odin#8644).
		if left_pending() {
			link_timeout(op, op.recv.expires)
			return .Pending
		}
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		switch _ in op.recv.socket {
		case TCP_Socket: op.recv.err = net._tcp_recv_error()
		case UDP_Socket: op.recv.err = net._udp_recv_error()
		}
	}

	return .Done
}

@(require_results)
recv_callback :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Recv)

	if op.recv.err != nil {
		return .Done
	}

	n, err := wsa_get_result(win.SOCKET((^net.Socket)(&op.recv.socket)^), op._impl.over)
	#partial switch err {
	case .SUCCESS:
	case .OPERATION_ABORTED:
		// This error could also happen when the user calls close on the socket.
		if check_timed_out(op, op.recv.expires) {
			switch _ in op.recv.socket {
			case TCP_Socket: op.recv.err = net.TCP_Recv_Error.Timeout
			case UDP_Socket: op.recv.err = net.UDP_Recv_Error.Timeout
			}
			return .Done
		}
		fallthrough
	case:
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		switch _ in op.recv.socket {
		case TCP_Socket: op.recv.err = net._tcp_recv_error()
		case UDP_Socket: op.recv.err = net._udp_recv_error()
		}
		return .Done
	}

	op.recv.received += n

	switch sock in op.recv.socket {
	case TCP_Socket:
		if n == 0 {
			// Connection closed.
			return .Done
		}

		if op.recv.all {
			total: int
			for buf in op.recv.bufs {
				total += len(buf)
			}

			if op.recv.received < total {
				switch recv_exec(op) {
				case .Done:    return recv_callback(op)
				case .Pending: return .Pending
				}
			}
		}

	case UDP_Socket:
		assert(op.recv._impl.source_len > 0)
		op.recv.source = sockaddr_to_endpoint(&op.recv._impl.source)
	}

	return .Done
}

@(require_results)
send_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Send)
	op._impl.over = {} // Can be called multiple times.

	if op.send.err != nil {
		return .Done
	}

	bufs, _  := bufs_to_process(&op.send._impl.bufs, op.send.bufs, op.send.sent)
	win_bufs := ([^]win.WSABUF)(intrinsics.alloca(size_of(win.WSABUF) * len(bufs), align_of(win.WSABUF)))
	for buf, i in bufs {
		assert(i64(len(buf)) < i64(max(u32)))
		win_bufs[i] = {len=u32(len(buf)), buf=raw_data(buf)}
	}

	status: win.c_int
	switch sock in op.send.socket {
	case TCP_Socket:
		status = win.WSASend(
			win.SOCKET(sock),
			win_bufs,
			u32(len(bufs)),
			nil,
			0,
			win.LPWSAOVERLAPPED(&op._impl.over),
			nil,
		)
	case UDP_Socket:
		addr := endpoint_to_sockaddr(op.send.endpoint)
		status = win.WSASendTo(
			win.SOCKET(sock),
			win_bufs,
			u32(len(bufs)),
			nil,
			0,
			(^win.sockaddr)(&addr),
			size_of(addr),
			win.LPWSAOVERLAPPED(&op._impl.over),
			nil,
		)
	}

	if status == win.SOCKET_ERROR {
		// ZSP: only ERROR_IO_PENDING leaves the operation to complete later. Any other failure is its result now, and
		// no completion will come for it: upstream took one that left `over.Internal` at STATUS_PENDING, as each does,
		// or set otherwise, for one under way, and waited for ever (odin-lang/Odin#8644).
		if left_pending() {
			link_timeout(op, op.send.expires)
			return .Pending
		}
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		switch _ in op.send.socket {
		case TCP_Socket: op.send.err = net._tcp_send_error()
		case UDP_Socket: op.send.err = net._udp_send_error()
		}
	}

	return .Done
}

@(require_results)
send_callback :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Send)

	if op.send.err != nil {
		return .Done
	}

	n, err := wsa_get_result(win.SOCKET((^net.Socket)(&op.send.socket)^), op._impl.over)
	#partial switch err {
	case .SUCCESS:
	case .OPERATION_ABORTED:
		// This error could also happen when the user calls close on the socket.
		if check_timed_out(op, op.send.expires) {
			switch _ in op.send.socket {
			case TCP_Socket: op.send.err = net.TCP_Send_Error.Timeout
			case UDP_Socket: op.send.err = net.UDP_Send_Error.Timeout
			}
			return .Done
		}
		fallthrough
	case:
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		switch _ in op.send.socket {
		case TCP_Socket: op.send.err = net._tcp_send_error()
		case UDP_Socket: op.send.err = net._udp_send_error()
		}
		return .Done
	}

	op.send.sent += n

	if op.send.all {
		total: int
		for buf in op.send.bufs {
			total += len(buf)
		}

		if op.send.sent < total {
			switch send_exec(op) {
			case .Done:    return send_callback(op)
			case .Pending: return .Pending
			}
		}
	}

	return .Done
}

@(require_results)
sendfile_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Send_File)
	op._impl.over = {} // Can be called multiple times.

	if op.sendfile.nbytes == SEND_ENTIRE_FILE {
		type, size, stat_err := stat(op.sendfile.file)
		if stat_err != nil {
			op.sendfile.err = stat_err
			return .Done
		}

		op.sendfile.nbytes = int(size - i64(op.sendfile.offset))
		if type != .Regular || op.sendfile.nbytes <= 0 {
			op.sendfile.err = FS_Error.Invalid_Argument
			return .Done
		}
	}

	op._impl.over.OffsetFull = u64(op.sendfile.offset) + u64(op.sendfile.sent)

	if !win.TransmitFile(
		win.SOCKET(op.sendfile.socket),
		win.HANDLE(op.sendfile.file),
		u32(min(op.sendfile.nbytes - op.sendfile.sent, MAX_RW)),
		0,
		&op._impl.over,
		nil,
		0,
	) {
		// ZSP: as for a send (see left_pending).
		if left_pending() {
			link_timeout(op, op.sendfile.expires)
			return .Pending
		}
		op.system_error = u16(win.WSAGetLastError())
		op.sendfile.err = net._tcp_send_error()
	}

	return .Done
}

@(require_results)
sendfile_callback :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Send_File)

	if op.sendfile.err != nil {
		return .Done
	}

	n, err := wsa_get_result(win.SOCKET(op.sendfile.socket), op._impl.over)
	#partial switch err {
	case .SUCCESS:
	case .OPERATION_ABORTED:
		// This error could also happen when the user calls close on the socket.
		if check_timed_out(op, op.sendfile.expires) {
			op.sendfile.err = TCP_Send_Error.Timeout
			return .Done
		}
		fallthrough
	case:
		op.system_error = u16(win.WSAGetLastError()) // ZSP: see Operation.system_error
		op.sendfile.err = net._tcp_send_error()
		return .Done
	}

	op.sendfile.sent += n
	if op.sendfile.sent < op.sendfile.nbytes {
		// ZSP: run progress_updates before starting the next TransmitFile so calling remove(op)
		// inside op.cb ends the sendfile cleanly instead of hitting assert(timeout != REMOVED).
		if op.sendfile.progress_updates {
			op.cb(op)
			if op._impl.timeout == (^Operation)(REMOVED) {
				return .Done
			}
		}
		switch sendfile_exec(op) {
		case .Done:
			return sendfile_callback(op)
		case .Pending:
			return .Pending
		}
	}

	return .Done
}

@(require_results)
poll_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Poll)
	op._impl.over = {} // Operations are recycled, clear stale state from a previous use.

	events: win.ULONG = AFD_POLL_ABORT|AFD_POLL_DISCONNECT|AFD_POLL_LOCAL_CLOSE|AFD_POLL_CONNECT_FAIL
	switch op.poll.event {
	case .Receive: events |= AFD_POLL_RECEIVE|AFD_POLL_RECEIVE_EXPEDITED|AFD_POLL_ACCEPT
	case .Send:    events |= AFD_POLL_SEND
	case:
		op.poll.result = .Invalid_Argument
		return .Done
	}

	// AFD needs the socket underneath any layered service providers.
	base: win.SOCKET
	bytes: win.DWORD
	if win.WSAIoctl(
		win.SOCKET(net.any_socket_to_socket(op.poll.socket)),
		SIO_BASE_HANDLE,
		nil, 0,
		&base, size_of(base),
		&bytes, nil, nil,
	) != 0 {
		#partial switch win.System_Error(win.WSAGetLastError()) {
		case .WSAEINVAL, .WSAENOTSOCK: op.poll.result = .Invalid_Argument
		case:                          op.poll.result = .Error
		}
		return .Done
	}

	// A negative timeout is relative, in 100ns units.
	timeout := max(i64)
	if op.poll.expires != {} {
		diff := max(0, time.diff(op.l.now, op.poll.expires))
		timeout = -i64(diff / 100)
	}

	op.poll._impl.info = {
		timeout           = timeout,
		number_of_handles = 1,
		handles           = {{handle = win.HANDLE(uintptr(base)), events = events}},
	}

	// The OVERLAPPED doubles as the IO_STATUS_BLOCK, their first two fields line up.
	status := win.NtDeviceIoControlFile(
		op.l.afd,
		nil,
		nil,
		&op._impl.over,
		win.PIO_STATUS_BLOCK(rawptr(&op._impl.over)),
		IOCTL_AFD_POLL,
		&op.poll._impl.info,
		size_of(AFD_Poll_Info),
		&op.poll._impl.info,
		size_of(AFD_Poll_Info),
	)

	// The AFD handle is not set to skip completion on success, so a completion is
	// queued even when this finishes synchronously.
	#partial switch win.System_Error(win.RtlNtStatusToDosError(status)) {
	case .SUCCESS, .IO_PENDING:
		return .Pending
	case:
		op.poll.result = .Error
		return .Done
	}
}

poll_callback :: proc(op: ^Operation) {
	assert(op.type == .Poll)

	if op.poll.result != nil {
		return
	}

	// AFD reports a timeout by coming back with no handles.
	if op.poll._impl.info.number_of_handles == 0 {
		op.poll.result = .Timeout
		return
	}

	if _, err := get_result(op._impl.over); err != .SUCCESS {
		op.poll.result = .Error
		return
	}

	if op.poll._impl.info.handles[0].events & (AFD_POLL_ABORT|AFD_POLL_CONNECT_FAIL) != 0 {
		op.poll.result = .Error
	}
}

open_exec :: proc(op: ^Operation) {
	assert(op.type == .Open)
	// No async way of doing this.
	op.open.handle, op.open.err = _open_sync(op.l, op.open.path, op.open.dir, op.open.mode, op.open.perm)
}

stat_exec :: proc(op: ^Operation) {
	assert(op.type == .Stat)
	// No async way of doing this.
	op.stat.type, op.stat.size, op.stat.err = stat(op.stat.handle)
}

@(require_results)
timeout_exec :: proc(op: ^Operation) -> Op_Result {
	assert(op.type == .Timeout)

	if op.timeout.duration <= 0 {
		return .Done
	} else {
		op.timeout._impl.expires = time.time_add(timeout_from(op), op.timeout.duration) // ZSP: see Timeout._from
		node, inserted, alloc_err := avl.find_or_insert(&op.l.timeouts, op)
		assert(alloc_err == nil)
		assert(inserted)
		assert(node != nil)
		return .Pending
	}
}

link_timeout :: proc(op: ^Operation, expires: time.Time) {
	if expires == {} {
		return
	}
	// ZSP: one already linked stays. A send or receive of `all` that went only part of the way is executed again,
	// and linked a second, which took the first's place in `op._impl.timeout` and left it to fire at an operation
	// done with by then.
	if op._impl.timeout != nil {
		return
	}

	timeout_op := _prep(op.l, internal_timeout_callback, .Timeout)
	timeout_op.timeout._impl.expires = expires
	timeout_op.timeout._impl.target  = op
	op._impl.timeout = timeout_op

	node, inserted, alloc_err := avl.find_or_insert(&op.l.timeouts, timeout_op)
	assert(alloc_err == nil)
	assert(inserted)
	assert(node != nil)
}

internal_timeout_callback :: proc(op: ^Operation) {
	assert(op.type == .Timeout)

	target := op.timeout._impl.target
	assert(target != nil)
	assert(target._impl.timeout == op)
	target._impl.timeout = nil

	#partial switch target.type {
	case .Poll:
		target.poll.result = .Timeout
		target.cb(target)
		_remove(target)
		return
	}

	if is_pending(target._impl.over) {
		handle := operation_handle(target)
		assert(handle != win.INVALID_HANDLE)
		ok := win.CancelIoEx(handle, &target._impl.over)
		if !ok {
			err := win.System_Error(win.GetLastError())
			#partial switch err {
			case .NOT_FOUND:
				debug("Timeout: Cancel", target.type, "NOT_FOUND")
			case .INVALID_HANDLE:
				debug("Timeout: Cancel", target.type, "INVALID_HANDLE")
			case:
				assert(false, "unexpected CancelIoEx error")
			}
		}
	}
}

stat :: proc(handle: Handle) -> (type: File_Type, size: i64, err: FS_Error) {
	info: win.FILE_STANDARD_INFO
	if !win.GetFileInformationByHandleEx(win.HANDLE(handle), .FileStandardInfo, &info, size_of(info)) {
		err = FS_Error(win.GetLastError())
		return
	}

	size = i64(info.EndOfFile)

	if info.Directory {
		type = .Directory
		return
	}

	switch win.GetFileType(win.HANDLE(handle)) {
	case win.FILE_TYPE_PIPE:
		type = .Pipe_Or_Socket
		return
	case win.FILE_TYPE_CHAR:
		type = .Device
		return
	case win.FILE_TYPE_DISK:
		type = .Regular
		// Don't return, might be a symlink.
	case:
		type = .Undetermined
		return
	}


	tag_info: win.FILE_ATTRIBUTE_TAG_INFO
	if !win.GetFileInformationByHandleEx(win.HANDLE(handle), .FileAttributeTagInfo, &tag_info, size_of(tag_info)) {
		return
	}

	if (
		(tag_info.FileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT != 0) &&
		(
			(tag_info.ReparseTag == win.IO_REPARSE_TAG_SYMLINK) ||
			(tag_info.ReparseTag == win.IO_REPARSE_TAG_MOUNT_POINT)
		)
	) {
		type = .Symlink
	}

	return
}

STATUS_PENDING :: rawptr(uintptr(0x103))

is_pending :: proc(over: win.OVERLAPPED) -> bool {
	return over.Internal == STATUS_PENDING
}

is_fresh :: proc(over: win.OVERLAPPED) -> bool {
	return over.Internal == nil && over.InternalHigh == nil
}

get_result :: proc(over: win.OVERLAPPED) -> (n: int, err: win.System_Error) {
	assert(!is_pending(over))

	n = int(uintptr(over.InternalHigh))

	if over.Internal != nil {
		err = win.System_Error(win.RtlNtStatusToDosError(win.NTSTATUS(uintptr(over.Internal))))
		assert(!is_incomplete(err))
	}
	return
}

// `get_result` above translates NT status codes to errors through RtlNtStatsToDosError,
// this is context free and can cause weird mappings, thus for sockets we want to call `WSAGetOverlappedResult`
// which does context based mapping of error codes.
// See https://stackoverflow.com/questions/28925003/calling-wsagetlasterror-from-an-iocp-thread-return-incorrect-result
wsa_get_result :: proc(socket: win.SOCKET, over: win.OVERLAPPED) -> (n: int, err: win.System_Error) {
	over := over
	assert(!is_pending(over))

	if over.Internal != nil {
		flags: win.DWORD
		_n: win.DWORD
		res := win.WSAGetOverlappedResult(socket, &over, &_n, false, &flags)
		assert(!res)
		n = int(_n) // NOTE: It is possible that an amount of bytes is present when the operation was cancelled.
		err = win.System_Error(win.WSAGetLastError())
	}

	n = int(uintptr(over.InternalHigh))
	return
}

// ZSP: whether an overlapped call that returned failure was only left to complete later, as Winsock says by
// ERROR_IO_PENDING alone. One that failed as it was made leaves `over.Internal` at STATUS_PENDING all the same, and
// no completion comes for it (measured, for WSARecv and WSASend on a reset connection): so `over` says nothing of
// which it was. Its error is left where the `_error` procedures read it.
left_pending :: proc() -> bool {
	return win.System_Error(win.WSAGetLastError()) == .IO_PENDING
}

is_incomplete :: proc(err: win.System_Error) -> bool {
	#partial switch err {
	case .WSAEWOULDBLOCK, .IO_PENDING, .IO_INCOMPLETE, .WSAEALREADY: return true
	case: return false
	}
}

endpoint_to_sockaddr :: proc(ep: Endpoint) -> (sockaddr: win.SOCKADDR_STORAGE_LH) {
	switch a in ep.address {
	case IP4_Address:
		(^win.sockaddr_in)(&sockaddr)^ = win.sockaddr_in {
			sin_port   = u16be(win.USHORT(ep.port)),
			sin_addr   = transmute(win.in_addr)a,
			sin_family = u16(win.AF_INET),
		}
		return
	case IP6_Address:
		(^win.sockaddr_in6)(&sockaddr)^ = win.sockaddr_in6 {
			sin6_port   = u16be(win.USHORT(ep.port)),
			sin6_addr   = transmute(win.in6_addr)a,
			sin6_family = u16(win.AF_INET6),
		}
		return
	}
	unreachable()
}

sockaddr_to_endpoint :: proc(native_addr: ^win.SOCKADDR_STORAGE_LH) -> (ep: Endpoint) {
	switch native_addr.ss_family {
	case u16(win.AF_INET):
		addr := cast(^win.sockaddr_in)native_addr
		port := int(addr.sin_port)
		ep = Endpoint {
			address = IP4_Address(transmute([4]byte)addr.sin_addr),
			port    = port,
		}
	case u16(win.AF_INET6):
		addr := cast(^win.sockaddr_in6)native_addr
		port := int(addr.sin6_port)
		ep = Endpoint {
			address = IP6_Address(transmute([8]u16be)addr.sin6_addr),
			port    = port,
		}
	case:
		panic("native_addr is neither IP4 or IP6 address")
	}
	return
}

load_socket_fn :: proc(subject: win.SOCKET, guid: win.GUID, fn: ^$T) {
	over: win.OVERLAPPED

	guid := guid
	bytes: u32
	rc := win.WSAIoctl(
		subject,
		win.SIO_GET_EXTENSION_FUNCTION_POINTER,
		&guid,
		size_of(guid),
		fn,
		size_of(fn),
		&bytes,
		// NOTE: I don't think loading a socket fn ever blocks,
		// but I would like to hit an assert if it does, so we do pass it.
		&over,
		nil,
	)
	assert(rc != win.SOCKET_ERROR)
	assert(bytes == size_of(fn^))
}

check_timed_out :: proc(op: ^Operation, expires: time.Time) -> bool {
	return expires != {} && time.diff(op.l.now, expires) <= 0
}

timeouts_cmp :: #force_inline proc(a, b: ^Operation) -> slice.Ordering {
	switch {
	case a.timeout._impl.expires._nsec < b.timeout._impl.expires._nsec:
		return .Less
	case a.timeout._impl.expires._nsec > b.timeout._impl.expires._nsec:
		return .Greater
	case uintptr(a) < uintptr(b):
		return .Less
	case uintptr(a) > uintptr(b):
		return .Greater
	case:
		assert(a == b)
		return .Equal
	}
}
