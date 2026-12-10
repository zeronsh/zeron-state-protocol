#+build !js
package relay_conn

import "core:crypto"
import "core:log"
import "core:testing"
import "core:time"
import "../../zsp"

@(private)
Device :: struct {
	channel: zsp.Channel,
	plain:   [dynamic]byte,
	given:   int,
}

@(private)
device_send :: proc(t: ^testing.T, d: ^Device, c: ^Conn, node: ^zsp.Node, secret: zsp.Key32, plain: []byte) {
	sealed := make([dynamic]byte, context.temp_allocator)
	zsp.channel_seal(&d.channel, &sealed, plain)
	testing.expect(t, received(c, node, secret, sealed[:]))
}

@(private)
device_read :: proc(t: ^testing.T, d: ^Device, c: ^Conn) -> (handed: int) {
	out := make([dynamic]byte, context.temp_allocator)
	for {
		n := take(c, &out)
		testing.expect(t, n >= 0, "the session was let go of")
		if n <= 0 {
			return
		}
		plain, ok := zsp.channel_open(&d.channel, out[:n])
		testing.expect(t, ok)
		append(&d.plain, ..plain)
		handed += n
	}
}

@(private)
device_echo :: proc(t: ^testing.T, d: ^Device, c: ^Conn, node: ^zsp.Node, secret: zsp.Key32) {
	r := zsp.Reader{buf = d.plain[:]}
	r.pos = d.given
	echo := make([dynamic]byte, context.temp_allocator)
	for r.pos < len(r.buf) {
		start := r.pos
		size := zsp.read_varint(&r)
		if r.bad || r.pos + int(size) > len(r.buf) {
			r.pos = start
			break
		}
		frame := r.buf[r.pos:][:size]
		r.pos += int(size)
		if zsp.Message(frame[0]) == .Mark {
			at := zsp.frame_begin(&echo, .Mark)
			append(&echo, ..frame[1:])
			zsp.frame_end(&echo, at)
		}
	}
	d.given = r.pos
	if len(echo) > 0 {
		device_send(t, d, c, node, secret, echo[:])
	}
}

@(private)
Opened :: struct {
	md:     zsp.Memory_Disk,
	node:   zsp.Node,
	k:      zsp.Keyring,
	secret: zsp.Key32,
	c:      Conn,
	d:      Device,
}

@(private)
opened_start :: proc(t: ^testing.T, o: ^Opened) {
	crypto.rand_bytes(o.secret[:])
	mine: zsp.Key32
	crypto.rand_bytes(mine[:])
	zsp.keyring_init(&o.k, mine)
	space := opened_node(t, &o.md, &o.node, &o.k, {mine})
	opened_join(t, &o.node, o.secret, space, mine, &o.c, &o.d)
}

@(private)
opened_node :: proc(t: ^testing.T, md: ^zsp.Memory_Disk, node: ^zsp.Node, k: ^zsp.Keyring, devices: []zsp.Key32) -> zsp.Key32 {
	root: zsp.Key32
	crypto.rand_bytes(root[:])
	space := zsp.ed25519_public(root)
	none: zsp.Roster
	draft := zsp.draft_from(&none, 1 << 40)
	for mine in devices {
		x: zsp.Keyring
		zsp.keyring_init(&x, mine)
		zsp.draft_grant(&draft, x.device, x.signer, zsp.draft_scope(&draft), {.Read, .Write, .Call}).owner = true
		zsp.keyring_destroy(&x)
	}
	roster, signed := zsp.roster_sign(k, root, &draft, context.temp_allocator)
	testing.expect(t, signed && zsp.node_init(node, zsp.memory_disk(md), space, nil, true))
	zsp.node_adopt(node, roster)
	node.marks_needed = true
	return space
}

@(private)
opened_join :: proc(t: ^testing.T, node: ^zsp.Node, secret: zsp.Key32, space: zsp.Key32, mine: zsp.Key32, c: ^Conn, d: ^Device) {
	space := space
	h: zsp.Handshake
	first, started := zsp.handshake_start(&h, mine, zsp.x25519_public(secret), space)
	testing.expect(t, started && received(c, node, secret, first[:]))
	greeting := make([dynamic]byte, context.temp_allocator)
	testing.expect_value(t, take(c, &greeting), zsp.HANDSHAKE_2)
	ok: bool
	d.channel, ok = zsp.handshake_finish(&h, greeting[:], zsp.x25519_public(secret))
	testing.expect(t, ok)
	hello := make([dynamic]byte, context.temp_allocator)
	at := zsp.frame_begin(&hello, .Hello)
	zsp.write_u8(&hello, zsp.VERSION)
	zsp.write_u8(&hello, 16 | 64)
	append(&hello, ..space[:])
	zsp.write_varint(&hello, 0)
	zsp.write_bytes(&hello, nil)
	zsp.frame_end(&hello, at)
	device_send(t, d, c, node, secret, hello[:])
	_ = device_read(t, d, c)
}

@(private)
opened_end :: proc(o: ^Opened) {
	closed(&o.c)
	delete(o.d.plain)
	zsp.node_destroy(&o.node)
	zsp.keyring_destroy(&o.k)
	zsp.memory_disk_destroy(&o.md)
}

@(test)
take_hands_a_device_no_more_than_its_marks_allow :: proc(t: ^testing.T) {
	o: Opened
	opened_start(t, &o)
	defer opened_end(&o)
	c, d, node, secret := &o.c, &o.d, &o.node, o.secret
	testing.expectf(t, ready(c) && zsp.session_marks(c.session), "the device's session is ready, and marked: %v %v %v %v", c.session.greeted, c.session.accepted, c.session.ready, c.session.fault)
	body := make([]byte, 16 << 10, context.temp_allocator)
	put :: proc(c: ^Conn, body: []byte) {
		at := zsp.frame_begin(&c.session.out, .Signal)
		append(&c.session.out, ..body)
		zsp.frame_end(&c.session.out, at)
	}
	handed := 0
	for _ in 0 ..< 96 {
		put(c, body)
		handed += device_read(t, d, c)
	}
	testing.expectf(t, handed <= zsp.HAND_LEAST + 64 << 10, "%d handed a device that echoed nothing, of %d", handed, 96 * len(body))
	testing.expectf(t, !zsp.session_allowed(c.session) && zsp.session_handed(c.session) <= zsp.HAND_LEAST, "%d handed and not marked", zsp.session_handed(c.session))
	for _ in 0 ..< 64 {
		device_echo(t, d, c, node, secret)
		handed += device_read(t, d, c)
	}
	testing.expectf(t, handed >= 96 * len(body) && zsp.session_allowed(c.session), "%d of %d handed a device that echoed what it read", handed, 96 * len(body))
	testing.expectf(t, zsp.session_allowance(c.session) > zsp.HAND_LEAST, "the allowance of a device that echoed at once stayed %d", zsp.session_allowance(c.session))
	for _ in 0 ..< 2048 {
		put(c, body)
		out := make([dynamic]byte, context.temp_allocator)
		if take(c, &out) < 0 {
			return
		}
	}
	testing.expect(t, false, "what waits for a device that echoes nothing was never too much")
}

@(test)
received_turns_away_a_device_whose_frame_begun_passes_the_budget :: proc(t: ^testing.T) {
	o: Opened
	opened_start(t, &o)
	defer opened_end(&o)
	o.node.hand_budget = 256 << 10
	testing.expect(t, ready(&o.c) && zsp.session_marks(o.c.session))
	begun := make([dynamic]byte, context.temp_allocator)
	zsp.write_varint(&begun, 3 << 20)
	append(&begun, u8(zsp.Message.Signal))
	piece := make([]byte, 60 << 10, context.temp_allocator)
	sent, most := 0, 0
	for sent < 3 << 20 {
		sealed := make([dynamic]byte, context.temp_allocator)
		zsp.channel_seal(&o.d.channel, &sealed, begun[:] if sent == 0 else piece)
		sent += len(begun) if sent == 0 else len(piece)
		if !received(&o.c, &o.node, o.secret, sealed[:]) {
			break
		}
		most = max(most, cap(o.c.session.input))
	}
	testing.expectf(t, sent < 3 << 20 && most <= o.node.hand_budget + zsp.HAND_LEAST + zsp.WAITING_LEAST + 2 * len(piece), "a device was let send %d of a frame begun, the relay holding %d, against a budget of %d", sent, most, o.node.hand_budget)
}

@(private)
take_pass :: proc(t: ^testing.T, sessions: int) -> (per_session: time.Duration) {
	md: zsp.Memory_Disk
	node: zsp.Node
	k: zsp.Keyring
	secret: zsp.Key32
	crypto.rand_bytes(secret[:])
	mine := make([]zsp.Key32, sessions)
	defer delete(mine)
	for &x in mine {
		crypto.rand_bytes(x[:])
	}
	zsp.keyring_init(&k, mine[0])
	space := opened_node(t, &md, &node, &k, mine)
	conns := make([]Conn, sessions)
	devices := make([]Device, sessions)
	defer {
		for &c in conns {
			closed(&c)
		}
		for d in devices {
			delete(d.plain)
		}
		delete(conns)
		delete(devices)
		zsp.node_destroy(&node)
		zsp.keyring_destroy(&k)
		zsp.memory_disk_destroy(&md)
	}
	for i in 0 ..< sessions {
		opened_join(t, &node, secret, space, mine[i], &conns[i], &devices[i])
		free_all(context.temp_allocator)
	}
	out := make([dynamic]byte)
	defer delete(out)
	best := max(time.Duration)
	for _ in 0 ..< 40 {
		start := time.tick_now()
		for &c in conns {
			_ = take(&c, &out)
		}
		best = min(best, time.tick_since(start))
	}
	return best / time.Duration(sessions)
}

@(test)
a_pass_over_every_device_costs_each_session_alike_however_many_there_are :: proc(t: ^testing.T) {
	few := take_pass(t, 32)
	many := take_pass(t, 256)
	log.infof("a take pass: %v a session of 32, %v a session of 256", few, many)
	testing.expectf(t, many <= 3 * few + 200 * time.Nanosecond, "a take pass cost %v a session of 256, but %v a session of 32", many, few)
}
