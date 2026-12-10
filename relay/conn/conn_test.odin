#+build !js
package relay_conn

import "core:crypto"
import "core:testing"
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
	root, mine: zsp.Key32
	crypto.rand_bytes(root[:])
	crypto.rand_bytes(o.secret[:])
	crypto.rand_bytes(mine[:])
	space := zsp.ed25519_public(root)
	zsp.keyring_init(&o.k, mine)
	none: zsp.Roster
	draft := zsp.draft_from(&none, 1 << 40)
	zsp.draft_grant(&draft, o.k.device, o.k.signer, zsp.draft_scope(&draft), {.Read, .Write, .Call}).owner = true
	roster, signed := zsp.roster_sign(&o.k, root, &draft, context.temp_allocator)
	testing.expect(t, signed && zsp.node_init(&o.node, zsp.memory_disk(&o.md), space, nil, true))
	zsp.node_adopt(&o.node, roster)
	o.node.marks_needed = true
	h: zsp.Handshake
	first, started := zsp.handshake_start(&h, mine, zsp.x25519_public(o.secret), space)
	testing.expect(t, started && received(&o.c, &o.node, o.secret, first[:]))
	greeting := make([dynamic]byte, context.temp_allocator)
	testing.expect_value(t, take(&o.c, &greeting), zsp.HANDSHAKE_2)
	ok: bool
	o.d.channel, ok = zsp.handshake_finish(&h, greeting[:], zsp.x25519_public(o.secret))
	testing.expect(t, ok)
	hello := make([dynamic]byte, context.temp_allocator)
	at := zsp.frame_begin(&hello, .Hello)
	zsp.write_u8(&hello, zsp.VERSION)
	zsp.write_u8(&hello, 16 | 64)
	append(&hello, ..space[:])
	zsp.write_varint(&hello, 0)
	zsp.write_bytes(&hello, nil)
	zsp.frame_end(&hello, at)
	device_send(t, &o.d, &o.c, &o.node, o.secret, hello[:])
	_ = device_read(t, &o.d, &o.c)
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
