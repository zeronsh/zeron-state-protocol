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

@(test)
take_hands_a_device_no_more_than_its_marks_allow :: proc(t: ^testing.T) {
	md: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&md)
	node: zsp.Node
	root, secret, mine: zsp.Key32
	crypto.rand_bytes(root[:])
	crypto.rand_bytes(secret[:])
	crypto.rand_bytes(mine[:])
	space := zsp.ed25519_public(root)
	k: zsp.Keyring
	zsp.keyring_init(&k, mine)
	defer zsp.keyring_destroy(&k)
	none: zsp.Roster
	draft := zsp.draft_from(&none, 1 << 40)
	zsp.draft_grant(&draft, k.device, k.signer, zsp.draft_scope(&draft), {.Read, .Write, .Call}).owner = true
	roster, signed := zsp.roster_sign(&k, root, &draft, context.temp_allocator)
	testing.expect(t, signed && zsp.node_init(&node, zsp.memory_disk(&md), space, nil, true))
	zsp.node_adopt(&node, roster)
	defer zsp.node_destroy(&node)
	node.marks_needed = true
	c: Conn
	defer closed(&c)
	d: Device
	defer delete(d.plain)
	h: zsp.Handshake
	first, started := zsp.handshake_start(&h, mine, zsp.x25519_public(secret), space)
	testing.expect(t, started && received(&c, &node, secret, first[:]))
	greeting := make([dynamic]byte, context.temp_allocator)
	testing.expect_value(t, take(&c, &greeting), zsp.HANDSHAKE_2)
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
	device_send(t, &d, &c, &node, secret, hello[:])
	_ = device_read(t, &d, &c)
	testing.expectf(t, ready(&c) && zsp.session_marks(c.session), "the device's session is ready, and marked: %v %v %v %v", c.session.greeted, c.session.accepted, c.session.ready, c.session.fault)
	body := make([]byte, 16 << 10, context.temp_allocator)
	put :: proc(c: ^Conn, body: []byte) {
		at := zsp.frame_begin(&c.session.out, .Signal)
		append(&c.session.out, ..body)
		zsp.frame_end(&c.session.out, at)
	}
	handed := 0
	for _ in 0 ..< 96 {
		put(&c, body)
		handed += device_read(t, &d, &c)
	}
	testing.expectf(t, handed <= zsp.HAND_LEAST + 64 << 10, "%d handed a device that echoed nothing, of %d", handed, 96 * len(body))
	testing.expectf(t, !zsp.session_allowed(c.session) && zsp.session_handed(c.session) <= zsp.HAND_LEAST, "%d handed and not marked", zsp.session_handed(c.session))
	for _ in 0 ..< 64 {
		device_echo(t, &d, &c, &node, secret)
		handed += device_read(t, &d, &c)
	}
	testing.expectf(t, handed >= 96 * len(body) && zsp.session_allowed(c.session), "%d of %d handed a device that echoed what it read", handed, 96 * len(body))
	testing.expectf(t, zsp.session_allowance(c.session) > zsp.HAND_LEAST, "the allowance of a device that echoed at once stayed %d", zsp.session_allowance(c.session))
	for _ in 0 ..< 2048 {
		put(&c, body)
		out := make([dynamic]byte, context.temp_allocator)
		if take(&c, &out) < 0 {
			return
		}
	}
	testing.expect(t, false, "what waits for a device that echoes nothing was never too much")
}
