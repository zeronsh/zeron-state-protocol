#+build !js
package host

import "base:runtime"
import "core:crypto"
import "core:net"
import "core:testing"
import "../pipe"
import "../zsp"

@(private = "file")
Wipe_Watch :: struct {
	backing: runtime.Allocator,
	held:    map[rawptr]int,
	kept:    [dynamic]string,
	what:    string,
}

@(private = "file")
wipe_watch :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	w := (^Wipe_Watch)(data)
	if mode == .Free && old != nil {
		if kind, ok := w.held[old]; ok {
			delete_key(&w.held, old)
			bytes := ([^]byte)(old)
			from, n := 0, size_of(zsp.Handshake)
			if kind == size_of(Stream) {
				from, n = int(offset_of(Stream, channel)), size_of(zsp.Channel)
			}
			for b in bytes[from:][:n] {
				if b != 0 {
					append(&w.kept, w.what)
					break
				}
			}
		}
	}
	out, err := w.backing.procedure(w.backing.data, mode, size, alignment, old, old_size, loc)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && err == nil && (size == size_of(zsp.Handshake) || size == size_of(Stream)) {
		w.held[raw_data(out)] = size
	}
	return out, err
}

@(test)
stream_handshake_and_channel_wiped_when_let_go :: proc(t: ^testing.T) {
	watch := Wipe_Watch{backing = context.allocator}
	watch.held = make(map[rawptr]int, allocator = context.allocator)
	watch.kept = make([dynamic]string, context.temp_allocator)
	defer delete(watch.held)
	h: Host
	crypto.rand_bytes(h.secret[:])
	theirs: zsp.Key32
	crypto.rand_bytes(theirs[:])
	space: zsp.Key32
	space[0] = 3
	sp: Space
	sp.host = &h
	m: zsp.Memory_Disk
	defer zsp.memory_disk_destroy(&m)
	testing.expect(t, zsp.node_init(&sp.node, zsp.memory_disk(&m), space, nil, true))
	defer zsp.node_destroy(&sp.node)
	d: Dialer
	d.space, d.key = &sp, zsp.x25519_public(theirs)

	{
		watch.what = "opened"
		context.allocator = runtime.Allocator{wipe_watch, &watch}
		s: Stream
		s.host, s.dialer, s.space, s.phase = &h, &d, &sp, .Noise
		s.handshake = new(zsp.Handshake)
		first, ok := zsp.handshake_start(s.handshake, h.secret, d.key, space)
		testing.expect(t, ok)
		second, _, answered := zsp.handshake_answer(theirs, space, first[:])
		testing.expect(t, answered)
		wire := make([dynamic]byte, context.temp_allocator)
		pipe.ws_put(&wire, .Binary, second[:], false)
		testing.expect(t, stream_input(&s, wire[:]) && s.handshake == nil && s.session != nil, "the handshake not finished")
		if s.session != nil {
			zsp.session_close(s.session)
		}
		delete(s.in_buf)
		delete(s.pieces)
		delete(s.out)
		delete(s.pong)
	}
	{
		watch.what = "refused"
		context.allocator = runtime.Allocator{wipe_watch, &watch}
		s: Stream
		s.host, s.dialer, s.space, s.phase = &h, &d, &sp, .Noise
		s.handshake = new(zsp.Handshake)
		_, ok := zsp.handshake_start(s.handshake, h.secret, d.key, space)
		testing.expect(t, ok)
		stream_fail(&s, pipe.WS_PROTOCOL_ERROR)
		testing.expect(t, s.handshake == nil, "the handshake kept, failing")
		delete(s.out)
	}
	{
		watch.what = "closed"
		context.allocator = runtime.Allocator{wipe_watch, &watch}
		s := new(Stream)
		s.host, s.dialer, s.space, s.phase = &h, &d, &sp, .Noise
		socket, err := net.create_socket(.IP4, .TCP)
		testing.expect(t, err == nil)
		s.socket = socket.(net.TCP_Socket)
		s.handshake = new(zsp.Handshake)
		_, ok := zsp.handshake_start(s.handshake, h.secret, d.key, space)
		testing.expect(t, ok)
		crypto.rand_bytes(s.channel.send[:])
		crypto.rand_bytes(s.channel.recv[:])
		stream_close(s)
	}
	testing.expectf(t, len(watch.kept) == 0, "a handshake or channel freed with its keys in it: %v", watch.kept[:])
	testing.expectf(t, len(watch.held) == 0, "%d handshakes or streams not freed", len(watch.held))
}
