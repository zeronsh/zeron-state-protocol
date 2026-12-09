#+build !js
package zsp

import "core:math/rand"
import "core:testing"

@(private = "file")
presence_frame :: proc(devices: []Key32) -> []byte {
	w := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&w, .Presence)
	for d in devices {
		d := d
		append(&w, ..d[:])
	}
	frame_end(&w, at)
	return w[:]
}

@(private = "file")
session_to :: proc(n: ^Node, device: Key32) -> ^Session {
	for s in n.sessions {
		if s.peer == device && s.role == .Peer {
			return s
		}
	}
	return nil
}

@(test)
presence_is_only_a_relays_to_say :: proc(t: ^testing.T) {
	state := seeded(301)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 1)
	sim_settle(&s)
	client := Caller{s = sim_client(&s, a)}
	defer caller_destroy(&client)
	sim_settle(&s)
	caller_read(&client)
	before := client.reach
	from_b := session_to(&a.node, b.keys.device)
	if !testing.expect(t, from_b != nil && !from_b.peer_relay) {
		return
	}
	devices := make([]Key32, 127_099, context.temp_allocator)
	for &d in devices {
		_ = rand.read(d[:])
	}
	frame := presence_frame(devices)
	testing.expect(t, len(frame) <= MAX_FRAME + 16)
	testing.expect(t, !session_input(from_b, frame), "a peer that is no relay was taken at its word on who else is there")
	testing.expectf(t, from_b.fault == .Malformed, "its session's fault was %v", from_b.fault)
	testing.expect(t, len(from_b.online) == 0, "what it said was kept")
	caller_read(&client)
	testing.expectf(t, client.reach <= before, "the client was told of %d devices, not at most %d", client.reach, before)
}

@(test)
presence_is_of_members_once :: proc(t: ^testing.T) {
	state := seeded(302)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, b, relay := s.nodes[0], s.nodes[1], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	client := Caller{s = sim_client(&s, a)}
	defer caller_destroy(&client)
	sim_settle(&s)
	to_relay := session_to(&a.node, relay.keys.device)
	if !testing.expect(t, to_relay != nil && to_relay.peer_relay) {
		return
	}
	devices := make([dynamic]Key32, context.temp_allocator)
	for i in 0 ..< 16_000 {
		d: Key32
		_ = rand.read(d[:])
		append(&devices, d)
		if i % 1000 == 0 {
			append(&devices, b.keys.device)
		}
	}
	testing.expect(t, session_input(to_relay, presence_frame(devices[:])), "a relay's word on who else is there was refused")
	testing.expectf(t, len(to_relay.online) == 1 && to_relay.online[0] == b.keys.device, "%d kept of what the relay said, not b alone", len(to_relay.online))
	caller_read(&client)
	testing.expectf(t, client.reach == 2, "the client was told of %d devices, not itself and b", client.reach)
}
