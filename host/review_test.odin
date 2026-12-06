package host

import "core:encoding/hex"
import "core:crypto"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../find"
import "../pipe"
import "../tests/testlog"
import "../nbio"
import "../zsp"

// Each a reproduction from adversarial review, kept so that what it found stays found.

// A local client of a space's node, let in with these grants.
@(private)
open_local_session :: proc(t: ^testing.T, sp: ^Space, space: zsp.Key32, grants: []zsp.Grant) -> ^zsp.Session {
	grants := grants
	sp.node.host.authenticate = proc(data: rawptr, s: ^zsp.Session, _: []byte) {
		zsp.session_accept(s, (^[]zsp.Grant)(context.user_ptr)^)
	}
	context.user_ptr = &grants
	local := zsp.session_open(&sp.node, .Open, false)
	hello := make([dynamic]byte, context.temp_allocator)
	at := zsp.frame_begin(&hello, .Hello)
	append(&hello, zsp.VERSION, 0)
	space := space
	append(&hello, ..space[:])
	zsp.write_varint(&hello, 0)
	zsp.write_bytes(&hello, nil)
	zsp.frame_end(&hello, at)
	testing.expect(t, zsp.session_input(local, hello[:]))
	sp.node.host.authenticate = space_authenticate
	zsp.session_sent(local, len(zsp.session_output(local)))
	return local
}

// A local client's call, as frames.
@(private)
local_call :: proc(local: ^zsp.Session, id: u64, device: zsp.Key32, scope: zsp.Scope, method: string, first: []byte, urgency: u8 = zsp.URGENCY) -> bool {
	cf := make([dynamic]byte, context.temp_allocator)
	at := zsp.frame_begin(&cf, .Call)
	zsp.write_varint(&cf, id)
	device := device
	append(&cf, ..device[:])
	zsp.write_varint(&cf, u64(scope))
	zsp.write_bytes(&cf, transmute([]byte)method)
	zsp.write_bytes(&cf, nil)
	zsp.write_u8(&cf, urgency)
	append(&cf, ..first)
	zsp.frame_end(&cf, at)
	return zsp.session_input(local, cf[:])
}

// A knock through a relay is heard once: a newer one from the same device neither disturbs a live link nor is stood in
// the way of by it, and an old one heard again opens nothing.
@(test)
review_relayed_knocks :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	b := world_space(&w, 2)
	l1: pipe.Link
	defer pipe.link_destroy(&l1)
	testing.expect(t, pipe.link_dial(&l1, w.hosts[1].secret, w.keys[2].device, w.space, 100))
	first1_buf: [pipe.FIRST_SIZE]byte
	first1 := pipe.link_hello(&l1, first1_buf[:])
	saved1 := make([]byte, len(first1))
	defer delete(saved1)
	copy(saved1, first1)
	relayed_input(b, 0, w.keys[1].device, first1)
	testing.expect_value(t, len(b.relayed), 1)
	orig := b.relayed[0]
	// Answered, and heard from over it: a live link.
	second_buf: [pipe.SECOND_SIZE + pipe.FIRST_SIZE]byte
	testing.expect(t, pipe.link_input(&l1, pipe.link_hello(orig.link, second_buf[:]), now_us()))
	testing.expect(t, pipe.link_write(&l1, 0, transmute([]byte)string("hello")))
	out_buf: [RELAY_PACKET]byte
	packet := pipe.link_output(&l1, out_buf[:], now_us())
	testing.expect(t, packet != nil)
	relayed_input(b, 0, w.keys[1].device, packet)
	testing.expect(t, orig.proven, "the link was not heard from")
	l2: pipe.Link
	defer pipe.link_destroy(&l2)
	testing.expect(t, pipe.link_dial(&l2, w.hosts[1].secret, w.keys[2].device, w.space, 200))
	first2_buf: [pipe.FIRST_SIZE]byte
	first2 := pipe.link_hello(&l2, first2_buf[:])
	relayed_input(b, 0, w.keys[1].device, first2)
	still := false
	for r in b.relayed {
		still ||= r == orig
	}
	for len(b.relayed) > 0 {
		relayed_drop(pop(&b.relayed))
	}
	relayed_input(b, 0, w.keys[1].device, saved1)
	replayed := len(b.relayed) > 0
	testing.expectf(t, still && !replayed, "the live link stayed %v; an old knock was heard again %v", still, replayed)
}

// However many knocks come through a relay from one device, they open one link at a time, not one each.
@(test)
review_knocks_open_one_link_at_a_time :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	b := world_space(&w, 2)
	relay_id := b.node.sessions[0].id
	wire: [pipe.FIRST_SIZE]byte
	for i in 0 ..< 200 {
		client: pipe.Link
		testing.expect(t, pipe.link_dial(&client, w.hosts[1].secret, w.keys[2].device, w.space, u64(i + 1)))
		relayed_input(b, relay_id, w.keys[1].device, pipe.link_hello(&client, wire[:]))
		pipe.link_destroy(&client)
	}
	testing.expectf(t, len(b.relayed) <= 2, "%d links for one device", len(b.relayed))
}

// A peer that pings, and reads nothing, is owed one answer however often it pings: only the latest ping's, sent once all
// before it has gone. And before a session nothing longer than a handshake's message is taken, nor held while it comes.
@(test)
review_pings_owe_one_answer :: proc(t: ^testing.T) {
	s: Stream
	s.phase = .Noise
	defer {
		delete(s.in_buf)
		delete(s.pieces)
		delete(s.out)
		delete(s.pong)
	}
	wire := make([dynamic]byte, context.temp_allocator)
	payload: [pipe.CONTROL_MAX]byte
	for i in 0 ..< 1000 {
		payload[0] = byte(i)
		pipe.ws_put(&wire, .Ping, payload[:], true)
		if i % 10 == 0 {
			pipe.ws_put(&wire, .Text, transmute([]byte)string("ping"), true)
		}
	}
	testing.expect(t, stream_input(&s, wire[:]))
	testing.expectf(t, len(s.out) == 2 + pipe.CONTROL_MAX, "%d bytes owed for 1000 pings", len(s.out))
	s.sent = len(s.out) // as though the socket took it
	stream_answer(&s)
	first := 2 + pipe.CONTROL_MAX
	testing.expect_value(t, len(s.out), first + 2 + pipe.CONTROL_MAX + 2 + 4)
	if len(s.out) == first + 2 + pipe.CONTROL_MAX + 2 + 4 {
		testing.expect_value(t, s.out[first + 2], byte(999 % 256)) // the latest
		testing.expect_value(t, string(s.out[len(s.out) - 4:]), "pong")
	}

	// A message said to be a mebibyte long, before any session: refused at its head, the connection failed as too big
	// (RFC 6455 7.1.7), and nothing more of it taken.
	big: [10]byte
	big[0], big[1], big[7] = 0x82, 0x80 | 127, 0x10 // masked, as a client says it
	h: Host
	quiet: Stream
	quiet.host = &h
	quiet.phase = .Noise
	defer {
		delete(quiet.in_buf)
		delete(quiet.out)
	}
	testing.expect(t, stream_input(&quiet, big[:]))
	testing.expect(t, quiet.shut && quiet.failing != {} && h.failing == 1, "a mebibyte is waited for before any session")
	testing.expectf(t, slice.equal(quiet.out[:], []byte{0x88, 2, 0x03, 0xf1}), "failed with %v, not a Close of 1009", quiet.out[:])
}

// What a store forgets of its log is forgotten by the files that held it: a segment truncated away, or dropped, while it
// is the one written to, is made again by the next write to it, and what is written then is there after a restart.
@(test)
review_disk_forgets_open_segments :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "zsp-disk-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(root)
	seg := u64(zsp.SEGMENT)
	read :: proc(dir: string, off: u64, n: int) -> (end: u64, got: string) {
		d: File_Disk
		if !file_disk_open(&d, dir) {
			return
		}
		disk := file_disk(&d)
		defer disk.close(disk.data)
		buf := make([]byte, n, context.temp_allocator)
		if disk.log_read(disk.data, off, buf) == .Read {
			got = string(buf)
		}
		end, _ = disk.log_end(disk.data)
		return
	}

	truncated, _ := filepath.join({root, "truncated"}, context.temp_allocator)
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, truncated))
		disk := file_disk(&d)
		testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("first")))
		testing.expect(t, disk.log_write(disk.data, seg, transmute([]byte)string("dropped")))
		buf: [7]byte
		testing.expect(t, disk.log_read(disk.data, seg, buf[:]) == .Read) // and read, so that both handles are its
		disk.log_truncate(disk.data, 5)
		testing.expect(t, disk.log_read(disk.data, seg, buf[:]) == .Absent, "a segment truncated away is still read")
		testing.expect(t, disk.log_write(disk.data, seg, transmute([]byte)string("kept")))
		testing.expect(t, disk.log_sync(disk.data))
		disk.close(disk.data)
	}
	end, got := read(truncated, seg, 4)
	testing.expectf(t, end == seg + 4 && got == "kept", "after a truncation: end %d, %q", end, got)

	dropped, _ := filepath.join({root, "dropped"}, context.temp_allocator)
	{
		d: File_Disk
		testing.expect(t, file_disk_open(&d, dropped))
		disk := file_disk(&d)
		testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("old")))
		testing.expect(t, disk.log_sync(disk.data))
		disk.log_drop(disk.data, 0)
		testing.expect(t, disk.log_write(disk.data, 0, transmute([]byte)string("new!")))
		testing.expect(t, disk.log_sync(disk.data))
		disk.close(disk.data)
	}
	end, got = read(dropped, 0, 4)
	testing.expectf(t, end == 4 && got == "new!", "after a drop: end %d, %q", end, got)
}

// A relay opens nothing for a stranger that has only asked for a space: not for one it does not serve, which is refused
// at once; nor for any other, until a key is proved. And a connection on which no session is ready within
// HANDSHAKE_WAIT, as anyone may leave one, is let go of.
@(test)
review_relay_opens_nothing_for_strangers :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-strangers-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}))
	defer host_destroy(&h)
	at, _ := net.bound_endpoint(h.listener)
	// What the relay says to an upgrade, if anything, before it closes.
	ask :: proc(h: ^Host, at: net.Endpoint) -> (said: string, socket: net.TCP_Socket) {
		buf := make([]byte, 512, context.temp_allocator)
		socket, _ = net.dial_tcp(at)
		net.set_blocking(socket, false)
		request := pipe.ws_request("x", strings.concatenate({"/", strings.repeat("ab", 32, context.temp_allocator)}, context.temp_allocator))
		net.send_tcp(socket, transmute([]byte)request)
		for start := time.tick_now(); time.tick_since(start) < 5 * time.Second; {
			host_settle(h)
			_ = nbio.tick(5 * time.Millisecond)
			n, rerr := net.recv_tcp(socket, buf)
			if rerr == .Would_Block {
				continue
			}
			return string(buf[:n]) if n > 0 else "closed", socket
		}
		return "", socket
	}
	h.serves = proc(_: rawptr, _: zsp.Key32) -> bool {return false}
	said, refused := ask(&h, at)
	net.close(refused)
	testing.expectf(t, said == "closed", "a space not served: %q", said)
	h.serves = nil
	said2, waiting := ask(&h, at)
	defer net.close(waiting)
	testing.expectf(t, strings.contains(said2, " 101 "), "a space served: %q", said2)
	testing.expectf(t, len(h.spaces) == 0, "%d spaces opened for a stranger that proved nothing", len(h.spaces))
	testing.expect_value(t, len(h.streams), 1)
	if len(h.streams) == 1 {
		h.streams[0].due = time.tick_now() // as though HANDSHAKE_WAIT had passed
		host_settle(&h)
		testing.expectf(t, len(h.streams) == 0 && h.handshaking == 0, "%d streams, %d handshaking, after HANDSHAKE_WAIT", len(h.streams), h.handshaking)
	}
}

// A frame RFC 6455 does not allow fails the WebSocket connection (7.1.7): a Close that says why, then the end of what is
// said, so that the Close reaches the peer, not a reset; and the socket let go of once the peer hangs up, or FAIL_WAIT
// on if it never does, so that nobody holds it by never hanging up.
@(test)
review_malformed_frame_is_failed_with_a_close :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-fail-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}))
	defer host_destroy(&h)
	at, _ := net.bound_endpoint(h.listener)
	socket, _ := net.dial_tcp(at)
	defer net.close(socket)
	net.set_blocking(socket, false)
	request := pipe.ws_request("x", strings.concatenate({"/", strings.repeat("ab", 32, context.temp_allocator)}, context.temp_allocator))
	net.send_tcp(socket, transmute([]byte)request)
	got := make([dynamic]byte, context.temp_allocator)
	buf := make([]byte, 512, context.temp_allocator)
	sent, ended := false, false
	for start := time.tick_now(); !ended && time.tick_since(start) < 5 * time.Second; {
		host_settle(&h)
		_ = nbio.tick(5 * time.Millisecond)
		n, rerr := net.recv_tcp(socket, buf)
		if rerr == .Would_Block {
			continue
		}
		if n <= 0 {
			ended = true
			break
		}
		append(&got, ..buf[:n])
		if !sent && strings.contains(string(got[:]), "\r\n\r\n") {
			testing.expectf(t, strings.contains(string(got[:]), " 101 "), "not upgraded: %q", string(got[:]))
			clear(&got)
			sent = true
			never := [6]byte{0x83, 0x80, 1, 2, 3, 4} // an opcode never negotiated, masked, empty
			net.send_tcp(socket, never[:])
		}
	}
	testing.expect(t, sent, "never upgraded")
	testing.expectf(t, len(got) == 4 && got[0] == 0x88 && got[1] == 2 && got[2] == 0x03 && got[3] == 0xea, "answered with %v, not a Close of 1002", got[:])
	testing.expect(t, ended, "the Close was not followed by the end of what is said")
	// The peer has not hung up: the stream is held for it, but only until FAIL_WAIT.
	testing.expect_value(t, len(h.streams), 1)
	testing.expect_value(t, h.failing, 1)
	if len(h.streams) == 1 {
		h.streams[0].failing = time.tick_now() // as though FAIL_WAIT had passed
		host_settle(&h)
		testing.expectf(t, len(h.streams) == 0 && h.failing == 0 && h.handshaking == 0, "%d streams, %d failing, %d handshaking, FAIL_WAIT on", len(h.streams), h.failing, h.handshaking)
	}
}

// A stream that fails lets go at once of all it held but the socket, kept only for its Close to go (Neon 3 on #111): what
// it was putting together, its TLS, which would go on deciphering what it is no longer to read, its handshake; and it
// half-shuts only where it has a Close of its own to say, not where its last words were being said already.
@(test)
review_failing_holds_nothing :: proc(t: ^testing.T) {
	h: Host
	// 128 pieces of 64 KiB of a message, and one more that makes it too big.
	s: Stream
	s.host, s.phase = &h, .Open
	piece := make([]byte, 64 << 10, context.temp_allocator)
	wire := make([dynamic]byte, context.temp_allocator)
	pipe.ws_put(&wire, .Binary, piece, true)
	wire[0] &= 0x7f // not the last
	for _ in 0 ..< 127 {
		at := len(wire)
		pipe.ws_put(&wire, .Continue, piece, true)
		wire[at] &= 0x7f
	}
	testing.expect(t, stream_input(&s, wire[:]))
	testing.expectf(t, len(s.pieces) == 8 << 20, "%d bytes of the message held", len(s.pieces))
	clear(&wire)
	pipe.ws_put(&wire, .Continue, piece, true)
	testing.expect(t, stream_input(&s, wire[:]))
	testing.expectf(t, s.shut && s.failing != {} && h.failing == 1, "not failed: shut %v, failing %v", s.shut, h.failing)
	testing.expectf(t, cap(s.pieces) == 0 && !s.fragmented, "%d bytes kept of what it was putting together, failing", cap(s.pieces))
	testing.expectf(t, len(s.out) == 4 && s.out[2] == 0x03 && s.out[3] == 0xf1, "not a Close of 1009: %v", s.out[:])
	delete(s.in_buf)
	delete(s.pieces)
	delete(s.out)

	// One over TLS, in its handshake still.
	k: Host
	sealed: Stream
	sealed.host, sealed.phase = &k, .Noise
	sealed.tls = new(pipe.Tls)
	sealed.handshake = new(zsp.Handshake)
	stream_fail(&sealed, pipe.WS_PROTOCOL_ERROR)
	testing.expect(t, sealed.tls == nil && sealed.handshake == nil, "its TLS or its handshake kept, failing")
	free(sealed.tls)
	free(sealed.handshake)
	delete(sealed.out)

	// One whose last words are being said already: nothing more is said, it waits for no hanging up with no Close of its
	// own, and it is let go of once they have gone, or FAIL_WAIT on (see review_closing_then_failed_bounded).
	g: Host
	last: Stream
	last.host, last.phase, last.closing = &g, .Open, true
	never := [6]byte{0x83, 0x80, 1, 2, 3, 4}
	testing.expect(t, stream_input(&last, never[:]))
	testing.expectf(t, last.shut && !last.linger && len(last.out) == 0, "a Close said again, or the peer waited for with no Close of its own: %d bytes said", len(last.out))
	testing.expect(t, last.failing != {} && g.failing == 1, "not let go of FAIL_WAIT on")
	delete(last.in_buf)
}

// And its session ends at once, not FAIL_WAIT on: the peers it was in a space with are told it has gone, and a relay lets
// go of a space nobody else is in.
@(test)
review_failing_ends_its_session :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-fail-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}))
	defer host_destroy(&h)
	at, _ := net.bound_endpoint(h.listener)
	socket, _ := net.dial_tcp(at)
	defer net.close(socket)
	net.set_blocking(socket, false)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	request := pipe.ws_request("x", strings.concatenate({"/", string(hex.encode(space[:], context.temp_allocator))}, context.temp_allocator))
	net.send_tcp(socket, transmute([]byte)request)
	// Its handshake's first message, as a device's: the relay opens the space, and a session in it.
	mine: zsp.Key32
	crypto.rand_bytes(mine[:])
	hs: zsp.Handshake
	first, started := zsp.handshake_start(&hs, mine, zsp.x25519_public(h.secret), space)
	testing.expect(t, started)
	hello := make([dynamic]byte, context.temp_allocator)
	pipe.ws_put(&hello, .Binary, first[:], true)
	net.send_tcp(socket, hello[:])
	buf := make([]byte, 4096, context.temp_allocator)
	pump :: proc(h: ^Host, socket: net.TCP_Socket, buf: []byte, until: proc(h: ^Host) -> bool) -> bool {
		for start := time.tick_now(); time.tick_since(start) < 5 * time.Second; {
			host_settle(h)
			_ = nbio.tick(5 * time.Millisecond)
			_, _ = net.recv_tcp(socket, buf)
			if until(h) {
				return true
			}
		}
		return false
	}
	opened := pump(&h, socket, buf, proc(h: ^Host) -> bool {return len(h.spaces) == 1 && len(h.streams) == 1 && h.streams[0].session != nil})
	testing.expect(t, opened, "the relay opened no session for the handshake")
	if !opened {
		return
	}
	never := [6]byte{0x83, 0x80, 1, 2, 3, 4} // an opcode never negotiated
	net.send_tcp(socket, never[:])
	failed := pump(&h, socket, buf, proc(h: ^Host) -> bool {return len(h.streams) == 1 && h.streams[0].failing != {}})
	testing.expect(t, failed, "the stream was not failed")
	if failed {
		host_settle(&h)
		testing.expectf(t, h.streams[0].session == nil && h.streams[0].space == nil, "its session kept, failing")
		testing.expectf(t, len(h.spaces) == 0, "%d spaces kept for a session that has failed", len(h.spaces))
		// The peer hangs up: heard at once, not FAIL_WAIT on, though nothing it says is read.
		net.shutdown(socket, .Send)
		control := control_start()
		start := time.tick_now()
		gone := pump(&h, socket, buf, proc(h: ^Host) -> bool {return len(h.streams) == 0})
		took := time.tick_since(start)
		saw := control_stop(control)
		testing.expectf(t, gone && took < saw.worst + saw.queued + FAIL_WAIT / 2, "the peer's hanging up not heard: %v after, where a thread sleeping meanwhile woke %v late at worst", took, saw.worst)
	}
}

// A system with no descriptor to give a connection fails an accept at once, again and again: accepting waits then, until a
// stream closes or ACCEPT_PAUSE is up, rather than spin at full CPU and fill the log (Claude reviewer 3: 593 of 600 CPU
// ticks, and 20 MB of log, in 6 s under ulimit -n 128).
@(test)
review_accept_waits_for_room :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-accept-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}))
	defer host_destroy(&h)
	nbio.remove(h.accepting) // the accept under way, as though it had failed thus
	h.accepting = nil
	op: nbio.Operation
	op.accept.socket = h.listener
	op.accept.err = .Insufficient_Resources
	stream_accepted(&op, &h)
	testing.expect(t, h.accepting == nil && h.accept_paused && h.accept_said, "accepted again at once, with no room")
	accept_resume(&h, time.tick_now())
	testing.expect(t, h.accepting == nil, "accepted again before ACCEPT_PAUSE")
	due, set := host_deadline(&h)
	testing.expect(t, set && time.tick_diff(due, h.accept_resume) >= 0, "the loop would sleep past ACCEPT_PAUSE")
	accept_resume(&h, time.tick_add(time.tick_now(), ACCEPT_PAUSE))
	testing.expect(t, h.accepting != nil && !h.accept_paused, "not accepting again ACCEPT_PAUSE on")
}

// A host let go of while its accepting waits for room closes its listener all the same: host_destroy closed it only
// with an accept under way, and so left the port listened at, and the socket open, for good.
@(test)
review_listener_closed_while_accepting_waits :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-accept-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	if !testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}})) {
		return
	}
	at, _ := net.bound_endpoint(h.listener)
	nbio.remove(h.accepting) // the accept under way, as though it had failed for want of room
	h.accepting = nil
	op: nbio.Operation
	op.accept.socket = h.listener
	op.accept.err = .Insufficient_Resources
	stream_accepted(&op, &h)
	testing.expect(t, h.accepting == nil && h.accept_paused, "accepting does not wait for room")
	host_destroy(&h)
	// Nothing listens there now: a dial is refused. Left open, the system would take it into the listener's backlog.
	peer, derr := net.dial_tcp(at)
	if derr == nil {
		net.close(peer)
	}
	testing.expectf(t, derr != nil, "a host let go of while its accepting waited still listens at %v", at)
}

// Connections from one address, as every client behind a proxy has, are all let in while there is room for them; once
// there is not, the oldest of an address that holds more than its share is let go of for the newest, which is answered.
// (From many addresses, and in all: test_flood_leaves_room; and 200 at once from one: test_proxied_clients_all_let_in.)
@(test)
review_handshaking_bounded :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-bounded-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}))
	defer host_destroy(&h)
	at, _ := net.bound_endpoint(h.listener)
	sockets := make([dynamic]net.TCP_Socket, context.temp_allocator)
	defer for x in sockets {
		net.close(x)
	}
	// Each connection waited for only until the host has taken it, a stream of its own made for it: not a fixed number of
	// the loop's turns, which on CI's busy Windows, where a wait of 2 ms is one of 15.6, outlasted HANDSHAKE_WAIT and let
	// the first streams go for that ("14 streams from one address, with room for 26").
	open :: proc(at: net.Endpoint, sockets: ^[dynamic]net.TCP_Socket, h: ^Host, n: int) {
		for _ in 0 ..< n {
			had := make(map[^Stream]bool, context.temp_allocator)
			for x in h.streams {
				had[x] = true
			}
			x, _ := net.dial_tcp(at)
			append(sockets, x)
			for start := time.tick_now(); time.tick_since(start) < 5 * time.Second; {
				host_settle(h)
				_ = nbio.tick(time.Millisecond)
				taken := false
				for y in h.streams {
					taken ||= !(y in had)
				}
				if taken {
					break
				}
			}
		}
	}
	// Room for all, though more than HANDSHAKING_FROM_ONE: none let go of.
	open(at, &sockets, &h, HANDSHAKING_FROM_ONE + 10)
	testing.expectf(t, len(h.streams) == HANDSHAKING_FROM_ONE + 10, "%d streams of %d from one address, with room for all", len(h.streams), HANDSHAKING_FROM_ONE + 10)
	// No room: the oldest of its own let go of for each that comes.
	handshaking_most = HANDSHAKING_FROM_ONE + 10
	defer handshaking_most = HANDSHAKING_MOST
	open(at, &sockets, &h, 10)
	testing.expectf(t, len(h.streams) == HANDSHAKING_FROM_ONE + 10, "%d streams from one address, with room for %d", len(h.streams), HANDSHAKING_FROM_ONE + 10)
	// And the newest of them is answered.
	x, _ := net.dial_tcp(at)
	append(&sockets, x)
	net.set_blocking(x, false)
	request := pipe.ws_request("x", strings.concatenate({"/", strings.repeat("ab", 32, context.temp_allocator)}, context.temp_allocator))
	net.send_tcp(x, transmute([]byte)request)
	buf: [512]byte
	answered := false
	for start := time.tick_now(); !answered && time.tick_since(start) < 5 * time.Second; {
		host_settle(&h)
		_ = nbio.tick(5 * time.Millisecond)
		n, _ := net.recv_tcp(x, buf[:])
		answered = n > 0 && strings.contains(string(buf[:n]), " 101 ")
	}
	testing.expect(t, answered, "the newest, flooded, was not answered")
}

// What a relay says in its status line is logged as words of its, not lines or terminal sequences of its own (Claude
// reviewer 3: a line's end and an escape sequence in it forged log lines).
@(test)
review_relay_words_logged_as_words :: proc(t: ^testing.T) {
	said := printable("HTTP/1.1 500 Nope\n12:00:00.000 admitted by the relay at ws://evil\x1b[2K\\")
	testing.expect_value(t, said, "HTTP/1.1 500 Nope\\x0a12:00:00.000 admitted by the relay at ws://evil\\x1b[2K\\x5c")
	long := printable(strings.repeat("a", 1000, context.temp_allocator))
	testing.expect_value(t, len(long), 203)
}

// A stream that is closing is let go of once its last words have gone, or FAIL_WAIT on, however it came to close and
// whether or not the peer reads them; its session ends at once (Neon 3's sweep, HIGH 3: a ready stream whose peer
// stopped reading, then said Close, lived on for good, its descriptor, all queued for it and its session with it).
@(test)
review_closing_stream_bounded :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-closing-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir, relay = true, full = true, listen = net.Endpoint{net.IP4_Loopback, 0}}))
	defer host_destroy(&h)
	at, _ := net.bound_endpoint(h.listener)
	socket, _ := net.dial_tcp(at)
	defer net.close(socket)
	net.set_blocking(socket, false)
	space: zsp.Key32
	crypto.rand_bytes(space[:])
	request := pipe.ws_request("x", strings.concatenate({"/", string(hex.encode(space[:], context.temp_allocator))}, context.temp_allocator))
	net.send_tcp(socket, transmute([]byte)request)
	mine: zsp.Key32
	crypto.rand_bytes(mine[:])
	hs: zsp.Handshake
	first, started := zsp.handshake_start(&hs, mine, zsp.x25519_public(h.secret), space)
	testing.expect(t, started)
	hello := make([dynamic]byte, context.temp_allocator)
	pipe.ws_put(&hello, .Binary, first[:], true)
	net.send_tcp(socket, hello[:])
	for start := time.tick_now(); time.tick_since(start) < 5 * time.Second; {
		host_settle(&h)
		_ = nbio.tick(5 * time.Millisecond)
		if len(h.streams) == 1 && h.streams[0].session != nil {
			break
		}
	}
	if !testing.expect(t, len(h.streams) == 1 && h.streams[0].session != nil, "no session for the handshake") {
		return
	}
	// The peer reads nothing more, and what is queued for it is more than the system takes: 16 MiB at a time until some is
	// held back, which on Windows, whose loopback took all of 16 MiB at once, is more.
	s := h.streams[0]
	big := make([]byte, 16 << 20, context.temp_allocator)
	for tries := 0; tries < 8 && len(h.streams) == 1 && s.send_op == nil; tries += 1 {
		stream_raw(s, big)
		for _ in 0 ..< 20 {
			host_settle(&h)
			_ = nbio.tick(2 * time.Millisecond)
		}
	}
	testing.expect(t, len(h.streams) == 1 && s.send_op != nil, "what was queued all went, so nothing is held back")
	// Then it says Close.
	close := make([dynamic]byte, context.temp_allocator)
	pipe.ws_put(&close, .Close, []byte{0x03, 0xe8}, true)
	net.send_tcp(socket, close[:])
	control := control_start()
	start := time.tick_now()
	for len(h.streams) > 0 && time.tick_since(start) < FAIL_WAIT + 10 * time.Second {
		host_settle(&h)
		_ = nbio.tick(5 * time.Millisecond)
	}
	took := time.tick_since(start)
	saw := control_stop(control)
	testing.expectf(t, len(h.streams) == 0 && took < FAIL_WAIT + saw.worst + saw.queued + 500 * time.Millisecond, "a closing stream whose peer reads nothing still held %v after its Close, where a thread sleeping meanwhile woke %v late at worst", took, saw.worst)
	testing.expect_value(t, h.failing, 0)
	testing.expectf(t, len(h.spaces) == 0, "%d spaces kept for it", len(h.spaces))
}

// One failed though it was closing already, its last words not yet gone, is bounded as any; and a dialler says nothing
// after a Close, a Ping least of all (RFC 6455 5.5.1).
@(test)
review_closing_then_failed_bounded :: proc(t: ^testing.T) {
	h: Host
	s: Stream
	s.host, s.phase, s.closing = &h, .Open, true
	stream_fail(&s, pipe.WS_PROTOCOL_ERROR)
	testing.expectf(t, s.failing != {} || s.dead, "failed while closing, and never let go of: failing %v, dead %v", s.failing, s.dead)
	delete(s.out)

	d: Dialer
	d.state, d.admitted = .Up, true
	quiet: Stream
	quiet.host, quiet.dialer, quiet.closing = &h, &d, true
	d.stream = &quiet
	append(&h.dialers, &d)
	defer delete(h.dialers)
	dialers_run(&h, time.tick_add(time.tick_now(), PING_IDLE + time.Second))
	testing.expectf(t, len(quiet.out) == 0, "%d bytes said after a Close", len(quiet.out))
	delete(quiet.out)
}

// Keys a node could not keep are storage failed: it keeps no roster that needs them, writes no checkpoint, and its host
// stops before anything more is said. A roster it could not keep is the same.
@(test)
review_unkept_keys_stop_the_host :: proc(t: ^testing.T) {
	for what in ([]string{"keys", "roster"}) {
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zsp-unkept-*", context.temp_allocator)
		testing.expect(t, err == nil)
		defer os.remove_all(dir)
		h: Host
		testing.expect(t, host_init(&h, {dir = dir, full = true}))
		defer host_destroy(&h)
		root: zsp.Key32
		root[0] = 7
		ours: zsp.Keyring
		zsp.keyring_init(&ours, h.secret)
		defer zsp.keyring_destroy(&ours)
		none: zsp.Roster
		d := zsp.draft_from(&none, now_ms() << 16)
		home := zsp.draft_scope(&d)
		zsp.draft_grant(&d, ours.device, ours.signer, home, {.Read, .Write, .Call}).owner = true
		first, signed := zsp.roster_sign(&ours, root, &d, context.temp_allocator)
		testing.expect(t, signed)
		space := zsp.ed25519_public(root)
		sdir, _ := filepath.join({dir, string(hex.encode(space[:], context.temp_allocator))}, context.temp_allocator)
		os.make_directory_all(sdir)
		testing.expect(t, save(file_in(sdir, "roster"), first))
		s := space_open(&h, space)
		testing.expect(t, s != nil)
		if s == nil {
			return
		}
		// Where it is to be kept, a directory, which no file is renamed onto: as a full disk, a save that fails.
		os.remove(file_in(sdir, what))
		testing.expect(t, os.make_directory(file_in(sdir, what)) == nil)
		more := zsp.draft_from(&s.node.roster, (now_ms() + 1) << 16)
		zsp.draft_scope(&more)
		second, again := zsp.roster_sign(&s.keys, root, &more, context.temp_allocator)
		testing.expect(t, again)
		checkpoint := s.node.serial_kept
		{
			quieted: testlog.Quiet
			context.logger = testlog.quiet(t, &quieted, .Code_Under_Test) // what the host says of it is meant
			_ = zsp.node_adopt(&s.node, second)
			host_settle(&h)
		}
		testing.expectf(t, s.node.failed, "%s not kept, and the node goes on", what)
		testing.expectf(t, s.node.serial_kept == checkpoint, "%s not kept, and a checkpoint says the roster was taken", what)
		kept, _ := os.read_entire_file(file_in(sdir, "roster"), context.temp_allocator)
		if what == "keys" {
			// Kept before them: the next start makes them again of it and of the keys kept before.
			testing.expect(t, string(kept) == string(second), "the roster, kept before the keys, was not kept")
		}
		was, _ := zsp.roster_claims(first, space)
		testing.expectf(t, s.node.roster.serial == was, "%s not kept, and the node goes by the roster it took", what)
		testing.expectf(t, h.stopping, "%s not kept, and the host goes on", what)
	}
}

// What ends the handshake may come in one read with the first of the session, as a relay that speaks at once sends it:
// the frames after it are a session's, as long as a session's may be.
@(test)
review_session_follows_the_handshake_at_once :: proc(t: ^testing.T) {
	h: Host
	h.secret[0] = 1
	theirs: zsp.Key32
	theirs[0] = 2
	sp: Space
	sp.host = &h
	m: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&m)
	space: zsp.Key32
	space[0] = 3
	testing.expect(t, zsp.node_init(&sp.node, zsp.memory_disk(&m), space, nil, true))
	defer zsp.node_destroy(&sp.node)
	d: Dialer
	d.space, d.key = &sp, zsp.x25519_public(theirs)
	s: Stream
	s.host, s.dialer, s.space, s.phase = &h, &d, &sp, .Noise
	s.handshake = new(zsp.Handshake)
	first, ok := zsp.handshake_start(s.handshake, h.secret, d.key, space)
	testing.expect(t, ok)
	second, channel, answered := zsp.handshake_answer(theirs, space, first[:])
	testing.expect(t, answered)
	// The start of a session's frame longer than any handshake's message, which the session holds until the rest comes.
	plain: [300]byte
	plain[0], plain[1] = 0xe8, 0x07 // a frame of 1000 bytes
	sealed := make([dynamic]byte, context.temp_allocator)
	zsp.channel_seal(&channel, &sealed, plain[:])
	wire := make([dynamic]byte, context.temp_allocator)
	pipe.ws_put(&wire, .Binary, second[:], false)
	pipe.ws_put(&wire, .Binary, sealed[:], false)
	took := stream_input(&s, wire[:])
	testing.expect(t, took && s.session != nil && len(s.session.input) == len(plain), "the session's first frame, come with the handshake's last, was refused")
	if s.session != nil {
		zsp.session_close(s.session)
	}
	free(s.handshake)
	delete(s.in_buf)
	delete(s.pieces)
	delete(s.out)
	delete(s.pong)
}

// Saving what answers questions syncs the store as any sync does: a checkpoint due is made then, not passed over until
// something else is written.
@(test)
review_index_saved_by_a_whole_sync :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-found-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	h: Host
	testing.expect(t, host_init(&h, {dir = dir}))
	defer host_destroy(&h)
	root: zsp.Key32
	root[0] = 9
	s := space_open(&h, zsp.ed25519_public(root))
	testing.expect(t, s != nil)
	if s == nil {
		return
	}
	none: zsp.Roster
	d := zsp.draft_from(&none, now_ms() << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, s.keys.device, s.keys.signer, home, {.Read, .Write, .Call}).owner = true
	roster, signed := zsp.roster_sign(&s.keys, root, &d, context.temp_allocator)
	testing.expect(t, signed && zsp.node_adopt(&s.node, roster))
	f := space_finder(s)
	for i := 0; i < 1000 && !find.finder_run(f); i += 1 {} // until it has caught up
	body: [512]byte
	cell := zsp.Cell{row = zsp.Id{1, 100}, slot = 1, kind = .Value, stamp = zsp.Stamp{1000, 1}, body = body[:]}
	testing.expect_value(t, zsp.store_commit(&s.node.store, []zsp.Cell{cell}, 0, own = false), 1)
	s.node.store.serial += 1 // a checkpoint is due
	f.x.tailing, f.x.unsaved = true, max(f.x.unsaved, 1)
	found_save(s)
	testing.expect(t, !zsp.store_unsynced(&s.node.store))
	testing.expect(t, !zsp.store_wants_checkpoint(&s.node.store), "the index saved, and the checkpoint due passed over")
}

// What is kept is kept whoever else is reading it, or keeping it too, and read whoever is replacing it: on Windows, where
// a file another has open cannot be replaced, nor one being replaced opened, as on any system. Two writers, a reader of
// this host's own, and another process's reader, all at once, as zspd's admin commands, tests and scanners read what a
// node keeps, and a command may keep a roster beside it.
@(test)
review_keeping_and_reading_at_once :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-kept-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	defer os.remove_all(dir)
	Shared :: struct {
		path:    string,
		done:    bool, // atomic
		torn:    int, // atomic: a read that was not one whole version
		missing: int, // atomic: a read that found nothing
		refused: int, // atomic: saves of the other writer that failed
	}
	sh := Shared{path = strings.clone(file_in(dir, "roster"))} // which outlasts the temporary memory let go of below
	defer delete(sh.path)
	version :: proc(i: int) -> []byte {
		b := make([]byte, 4096 + i, context.temp_allocator)
		for &x in b {
			x = byte(i)
		}
		return b
	}
	testing.expect(t, save(sh.path, version(0)))
	// Each thread with a context of its own, as core:thread gives one not given any: temporary memory of its own, and a
	// logger that says nothing, which nothing here says anything to.
	ours := thread.create_and_start_with_poly_data(&sh, proc(sh: ^Shared) {
		for !sync.atomic_load(&sh.done) {
			data, ok := read_file(sh.path, context.temp_allocator)
			if !ok {
				sync.atomic_add(&sh.missing, 1)
			} else if len(data) < 4096 || data[0] != byte(len(data) - 4096) || data[len(data) - 1] != data[0] {
				sync.atomic_add(&sh.torn, 1)
			}
			free_all(context.temp_allocator)
		}
	})
	// As another process reads, or a scanner: opened as the system opens a file by default, not letting it be deleted
	// (see held_for_test), held a moment, and let be a moment. One that let it be no longer than it takes to open it
	// again would keep any replacement out on Windows, which nothing could wait for the moment between without spinning.
	theirs := thread.create_and_start_with_poly_data(&sh, proc(sh: ^Shared) {
		for !sync.atomic_load(&sh.done) {
			if held, ok := held_for_test(sh.path); ok {
				time.sleep(time.Millisecond)
				opening_close_for_test(held)
			}
			time.sleep(time.Millisecond)
		}
	})
	other := thread.create_and_start_with_poly_data(&sh, proc(sh: ^Shared) {
		for i := 0; !sync.atomic_load(&sh.done); i += 1 {
			b := make([]byte, 4096 + 201 + i % 50, context.temp_allocator)
			for &x in b {
				x = byte(len(b) - 4096)
			}
			if !save(sh.path, b) {
				sync.atomic_add(&sh.refused, 1)
			}
			free_all(context.temp_allocator)
		}
	})
	failed := 0
	for i in 1 ..= 200 {
		if !save(sh.path, version(i)) {
			failed += 1
		}
		free_all(context.temp_allocator)
	}
	sync.atomic_store(&sh.done, true)
	thread.join(ours)
	thread.join(theirs)
	thread.join(other)
	thread.destroy(ours)
	thread.destroy(theirs)
	thread.destroy(other)
	testing.expectf(t, failed == 0 && sh.refused == 0, "%d of 200 saves failed while others read, and %d of the other writer's", failed, sh.refused)
	testing.expectf(t, sh.missing == 0 && sh.torn == 0, "reads while it was replaced: %d found nothing, %d torn", sh.missing, sh.torn)
}

// A roster drawn up from one kept here is kept only if that is still what is kept: one another command kept meanwhile,
// later or not, is never replaced by it, which would lose that command's change.
@(test)
review_roster_kept_after_what_it_follows :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-follows-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	secret, root: zsp.Key32
	secret[0], root[0] = 1, 2
	keys: zsp.Keyring
	zsp.keyring_init(&keys, secret)
	defer zsp.keyring_destroy(&keys)
	space := zsp.ed25519_public(root)
	none: zsp.Roster
	d := zsp.draft_from(&none, 1 << 16)
	home := zsp.draft_scope(&d)
	zsp.draft_grant(&d, keys.device, keys.signer, home, {.Write}).owner = true
	first, ok := zsp.roster_sign(&keys, root, &d, context.temp_allocator)
	testing.expect(t, ok)
	was, _ := zsp.roster_parse(first, space)
	defer zsp.roster_destroy(&was)
	// Two changes drawn up from it at once; the first is kept.
	ours, theirs := zsp.draft_from(&was, 2 << 16), zsp.draft_from(&was, 3 << 16)
	// Of two drawn up from one roster, which is later is chance: here it is the other.
	ours.random = proc(into: []byte) {for &b in into {b = 0x00}}
	theirs.random = proc(into: []byte) {for &b in into {b = 0xff}}
	zsp.draft_scope(&ours)
	zsp.draft_scope(&theirs, {.Signed})
	mine, ok1 := zsp.roster_sign(&keys, root, &ours, context.temp_allocator)
	later, ok2 := zsp.roster_sign(&keys, root, &theirs, context.temp_allocator)
	testing.expect(t, ok1 && ok2)
	a, _ := zsp.roster_claims(mine, space)
	b, _ := zsp.roster_claims(later, space)
	testing.expect(t, b > a, "the other change is not the later") // so that only what it was drawn up from keeps it out
	testing.expect(t, save(file_in(dir, "roster"), first))
	this, kept := roster_keep(dir, space, mine, first)
	testing.expect(t, this && kept)
	this, kept = roster_keep(dir, space, later, first)
	testing.expectf(t, !this && kept, "a roster kept in place of one kept meanwhile (this %v, ok %v)", this, kept)
	now, _ := read_file(file_in(dir, "roster"), context.temp_allocator)
	testing.expect(t, string(now) == string(mine), "the change kept meanwhile was lost")
}

// On Windows, a replacement waits for whoever else has the file open as long as FILE_BUSY_WAIT, by the clock, and no
// longer: however much longer the system's tick makes each short sleep within it, as the host's loop waits meanwhile.
@(test)
review_busy_file_waited_for_as_long_as_said :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		base, _ := os.temp_directory(context.temp_allocator)
		dir, err := os.make_directory_temp(base, "zsp-busy-*", context.allocator)
		testing.expect(t, err == nil)
		defer delete(dir)
		defer os.remove_all(dir)
		path := strings.clone(file_in(dir, "roster"))
		defer delete(path)
		testing.expect(t, save(path, transmute([]byte)string("first")))
		held, hok := held_for_test(path) // as another process opens it, letting nobody delete it
		testing.expect(t, hok)
		// A wait of 200 ms, as the clock says: 200 tries of a millisecond each, as a wait counted in the sleeps asked for
		// took it to be, would take three seconds or more, the system's tick making each sleep 15.6 ms. A machine slow
		// for a while makes the wait no shorter; and what it adds, as a thread sleeping beside it is kept as long, is not
		// counted against the second allowed.
		file_busy_wait = 200 * time.Millisecond
		defer file_busy_wait = 0
		control := control_start()
		start := time.tick_now()
		saved := save(path, transmute([]byte)string("second"))
		took := time.tick_since(start)
		saw := control_stop(control)
		opening_close_for_test(held)
		testing.expectf(t, !saved && took >= file_busy_wait && took < saw.worst + time.Second, "saved %v after %v, waiting as long as %v, where a thread sleeping meanwhile woke %v late at worst", saved, took, file_busy_wait, saw.worst)
	}
}

// One stream with much to say, to one that takes it as fast as it is said, is given a turn's worth at a time, and the
// loop goes on at once: it does not keep every other stream waiting, nor what comes in, for as long as the socket takes
// what it is given.
@(test)
stream_takes_turns :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	a := world_space(&w, 1)
	body := make([]byte, 16000)
	defer delete(body)
	for i in 0 ..< 400 {
		place: [24]byte
		zsp.put_u64(place[:], 1 << 32 | 5)
		zsp.put_u64(place[8:], 5)
		zsp.put_u64(place[16:], u64(i))
		id := zsp.node_id(&a.node, 1)
		_ = zsp.node_write(&a.node, {{id, zsp.PLACE, .Place, zsp.node_stamp(&a.node), place[:]}, {id, zsp.DATA, .Value, zsp.node_stamp(&a.node), body}})
		free_all(context.temp_allocator)
	}
	// Once the relay has it all, it has all of it to say again to A, as when it brings A level afresh.
	testing.expect(t, world_run(&w, proc(w: ^World, _: rawptr) -> bool {
		return zsp.store_range(&world_space(w, 0).node.store, zsp.scope_lo(1), zsp.scope_hi(1)).count >= 400
	}))
	h := &w.hosts[0]
	to_a: ^Stream
	for s in h.streams {
		if s.session != nil && s.session.ready && s.session.peer == w.keys[1].device {
			to_a = s
		}
	}
	testing.expect(t, to_a != nil)
	if to_a == nil {
		return
	}
	append(&to_a.session.tasks, zsp.Task{kind = .Fill, lo = zsp.scope_lo(1), hi = zsp.scope_hi(1)})
	to_a.session.peer_took = false // nor held to a window, as with a peer that says nothing of what it took
	// Given one turn, with nobody reading the other end meanwhile.
	before := to_a.session.taken
	h.more = false
	stream_flush(to_a)
	given := int(to_a.session.taken - before)
	testing.expectf(t, given <= FLUSH_TURN + MAX_PLAIN, "one turn gave a stream %d bytes", given)
	testing.expect(t, given > 0)
	testing.expect(t, h.more, "a stream with more to say was not given another turn at once")
}

// A relay named two ways, both at hand, is reached one way: through two, all that came in by one would go back by the
// other.
@(test)
one_way_to_a_relay :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	testing.expect(t, world_ready(&w, direct = false))
	// A names the relay again, otherwise: the same relay at another name.
	other, _ := strings.replace(w.urls[0], "127.0.0.1", "localhost", 1, context.temp_allocator)
	dial(&w.hosts[1], world_space(&w, 1), w.keys[0].device, other)
	up :: proc(w: ^World) -> int {
		n := 0
		for d in w.hosts[1].dialers {
			n += 1 if d.key == w.keys[0].device && d.state == .Up && d.admitted else 0
		}
		return n
	}
	world_run(&w, proc(w: ^World, _: rawptr) -> bool {return false}, within = 3 * time.Second)
	testing.expect_value(t, up(&w), 1)
	// The other waits on it, and sets the loop no time to look again, which would be at once, again and again.
	for d in w.hosts[1].dialers {
		if d.key == w.keys[0].device && d.state == .Waiting {
			_, ok := dialer_deadline(d)
			testing.expect(t, !ok, "a way waiting on its twin had the loop look again at once")
		}
	}
}

// Of two ways to one relay, both admitted at once, the one kept is let go of, as the roster drops it: the other is not
// let go of for it, which would leave none.
@(test)
twins_go_one_at_a_time :: proc(t: ^testing.T) {
	w: World
	testing.expect(t, world_init(t, &w, udp = false))
	defer world_destroy(&w)
	other, _ := strings.replace(w.urls[0], "127.0.0.1", "localhost", 1, context.temp_allocator)
	dial(&w.hosts[1], world_space(&w, 1), w.keys[0].device, other)
	h := &w.hosts[1]
	// Both dialled together: once both are taken in, and before either is said to be, the first is dropped.
	both := false
	start := time.tick_now()
	for !both && time.tick_since(start) < 10 * time.Second {
		ready := 0
		for d in h.dialers {
			ready += 1 if d.key == w.keys[0].device && d.state == .Up && d.stream.session != nil && d.stream.session.ready else 0
		}
		if ready == 2 {
			both = true
			break
		}
		for &x, i in w.hosts[:w.count] {
			if !w.dead[i] {
				host_settle(&x)
			}
		}
		_ = nbio.tick(5 * time.Millisecond)
		free_all(context.temp_allocator)
	}
	if !both {
		return // the race was not had: one was taken in, and the other never tried
	}
	first, second: ^Dialer
	for d in h.dialers {
		if d.key == w.keys[0].device {
			if first == nil {
				first = d
			} else {
				second = d
			}
		}
	}
	// One whose session is ending, though its stream has yet to see to it, is no way to keep either.
	ending := first.stream.session
	first.admitted = true
	zsp.session_refuse(ending)
	dialers_run(h, time.tick_now())
	testing.expect(t, !second.stream.dead, "a way to the relay was let go of for one whose session is ending")
	first.dropped = true
	dialers_run(h, time.tick_now())
	testing.expect(t, !second.stream.dead, "a way to the relay was let go of for one dropped")
}

// A tree file that opens but cannot be mapped (e.g., a directory on POSIX) must not leave d.tree open or non-nil.
@(test)
review_file_disk_make_closes_tree_on_remap_fail :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	base, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(base, "zsp-tree-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	tree_dir := file_in(dir, "tree")
	testing.expect(t, os.make_directory(tree_dir) == nil)
	d := File_Disk{
		dir     = strings.clone(dir),
		look    = true,
		number  = max(u64),
		read_no = max(u64),
	}
	defer file_disk_close(&d)
	testing.expect(t, !file_disk_make(&d), "mapping a directory as tree succeeded")
	testing.expect(t, d.tree == nil, "d.tree was left open and non-nil after file_remap failed")
	// A second call must still fail rather than taking the stale d.tree for an open tree.
	testing.expect(t, !file_disk_make(&d), "second file_disk_make succeeded with unmapped tree")
}


// On close, a space must not attempt store_checkpoint after store_sync fails, and must report a failed checkpoint.
@(test)
space_close_checks_sync_and_checkpoint_errors :: proc(t: ^testing.T) {
	Close_Disk :: struct {
		m:              zsp.Memory_Disk,
		fail_log_sync:  bool,
		fail_page_sync: bool,
		page_writes:    int,
	}
	make_disk :: proc(cd: ^Close_Disk) -> zsp.Disk {
		d := zsp.memory_disk(&cd.m)
		d.data = cd
		d.log_write = proc(data: rawptr, off: u64, bytes: []byte) -> bool {
			c := (^Close_Disk)(data)
			return zsp.memory_disk(&c.m).log_write(&c.m, off, bytes)
		}
		d.log_read = proc(data: rawptr, off: u64, into: []byte) -> zsp.Log_Read {
			c := (^Close_Disk)(data)
			return zsp.memory_disk(&c.m).log_read(&c.m, off, into)
		}
		d.log_end = proc(data: rawptr) -> (u64, bool) {
			c := (^Close_Disk)(data)
			return zsp.memory_disk(&c.m).log_end(&c.m)
		}
		d.log_drop = proc(data: rawptr, seg: u64) {
			c := (^Close_Disk)(data)
			zsp.memory_disk(&c.m).log_drop(&c.m, seg)
		}
		d.log_truncate = proc(data: rawptr, off: u64) {
			c := (^Close_Disk)(data)
			zsp.memory_disk(&c.m).log_truncate(&c.m, off)
		}
		d.log_sync = proc(data: rawptr) -> bool {
			c := (^Close_Disk)(data)
			if c.fail_log_sync {
				return false
			}
			return zsp.memory_disk(&c.m).log_sync(&c.m)
		}
		d.page = proc(data: rawptr, no: zsp.Page_No) -> ^zsp.Page {
			return (^Close_Disk)(data).m.pages[no]
		}
		d.page_write = proc(data: rawptr, no: zsp.Page_No, bytes: []byte) -> bool {
			c := (^Close_Disk)(data)
			c.page_writes += 1
			return zsp.memory_disk(&c.m).page_write(&c.m, no, bytes)
		}
		d.page_sync = proc(data: rawptr) -> bool {
			c := (^Close_Disk)(data)
			if c.fail_page_sync {
				return false
			}
			return zsp.memory_disk(&c.m).page_sync(&c.m)
		}
		return d
	}

	// 1. store_sync fails: report sync error and do NOT attempt store_checkpoint.
	{
		cd: Close_Disk
		defer zsp.memory_disk_destroy(&cd.m)
		sp := new(Space)
		testing.expect(t, zsp.node_init(&sp.node, make_disk(&cd), {}, &sp.keys, true))
		cell := zsp.Cell{{1, 1}, 16, .Value, {10, 1}, transmute([]byte)string("val")}
		testing.expect_value(t, zsp.store_commit(&sp.node.store, {cell}), 1)

		cd.fail_log_sync = true
		q: testlog.Quiet
		defer testlog.destroy(&q)
		{
			context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true)
			space_close(sp)
		}

		testing.expect(t, testlog.heard(&q, "could not sync the log"), "expected sync error to be reported")
		testing.expect(t, !testlog.heard(&q, "checkpoint"), "should not attempt checkpoint after sync failure")
		testing.expect_value(t, cd.page_writes, 0)
	}

	// 2. store_sync succeeds, store_checkpoint fails: report checkpoint error.
	{
		cd: Close_Disk
		defer zsp.memory_disk_destroy(&cd.m)
		sp := new(Space)
		testing.expect(t, zsp.node_init(&sp.node, make_disk(&cd), {}, &sp.keys, true))
		cell := zsp.Cell{{1, 1}, 16, .Value, {10, 1}, transmute([]byte)string("val")}
		testing.expect_value(t, zsp.store_commit(&sp.node.store, {cell}), 1)

		cd.fail_page_sync = true
		q: testlog.Quiet
		defer testlog.destroy(&q)
		{
			context.logger = testlog.quiet(t, &q, .Code_Under_Test, keep = true)
			space_close(sp)
		}

		testing.expect(t, !testlog.heard(&q, "could not sync the log"))
		testing.expect(t, testlog.heard(&q, "checkpoint"), "expected checkpoint error to be reported")
	}
}

