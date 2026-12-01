#+build !js
package zsp

import "base:runtime"
import "core:math/rand"
import "core:testing"

// What one with Call may have a node pass on to another, against what the other is made to take. Neon 2's hunt, HIGH 4:
// an End again was passed on, with up to 1 KiB of anything with it; a credit of nothing, and a message of nothing, were
// passed on; a Call of 256 KiB cancelled at once added 256 KiB to what waited for the client that served it, again and
// again, with nothing to say how much waited; and one session could begin every one of MAX_CALLS.

@(private = "file")
one_node :: proc(t: ^testing.T, s: ^Sim) -> (a: ^Sim_Node, ca, cb: Caller) {
	sim_init(t, s, full = 2, partial = 0, relays = 0, ring = 64)
	a = s.nodes[0]
	sim_settle(s)
	ca, cb = Caller{s = sim_client(s, a)}, Caller{s = sim_client(s, a)}
	testing.expect(t, caller_serve(&cb, 1, "echo"))
	settle(s, &ca, &cb)
	return
}

// An End again, an End with more, a credit of nothing, and a message of nothing: none is passed on.
@(test)
nothing_is_passed_on_that_says_nothing :: proc(t: ^testing.T) {
	state := seeded(401)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	defer sim_destroy(&s)
	a, ca, cb := one_node(t, &s)
	defer caller_destroy(&ca)
	defer caller_destroy(&cb)
	caller_call(&ca, 1, a.keys.device, 1, "echo", "hi")
	settle(&s, &ca, &cb)
	if !testing.expect_value(t, len(cb.calls), 1) {
		return
	}
	caller_flow(&ca, 1, CALLER, .Data, "")
	caller_flow(&ca, 1, CALLER, .Credit, "\x00")
	caller_flow(&ca, 1, CALLER, .End, "anything at all")
	settle(&s, &ca, &cb)
	testing.expectf(t, len(cb.data) == 0, "a message of nothing was passed on: %q", string(cb.data[:]))
	testing.expectf(t, cb.credits == 0, "a credit of nothing was passed on %d times", cb.credits)
	testing.expectf(t, cb.ends == 0, "an End with more was passed on")
	caller_flow(&ca, 1, CALLER, .End, "")
	caller_flow(&ca, 1, CALLER, .End, "")
	caller_flow(&ca, 1, CALLER, .Credit, "\x01")
	settle(&s, &ca, &cb)
	testing.expectf(t, cb.ends == 1, "an End again was passed on: %d told", cb.ends)
	testing.expectf(t, cb.credits == 1, "a credit of one was passed on %d times, not once", cb.credits)
	// Crediting up to the 16*CALL_WINDOW cap passes once; crediting further once capped says nothing and is dropped.
	cap_credit := make([dynamic]byte, context.temp_allocator)
	write_varint(&cap_credit, 16 * CALL_WINDOW)
	caller_flow(&ca, 1, CALLER, .Credit, string(cap_credit[:]))
	caller_flow(&ca, 1, CALLER, .Credit, "\x01")
	settle(&s, &ca, &cb)
	testing.expectf(t, cb.credits == 2, "a credit past the cap was passed on: %d credits told", cb.credits)
	testing.expect(t, !ca.s.closing && !cb.s.closing)
	session_close(ca.s)
	session_close(cb.s)
}

// A Call of all a call may say at once, cancelled at once, again and again by a client that need wait for nothing, to
// one that is not reading: what waits for it stops at CALL_BACKLOG, and the rest are Busy. (16 MiB waited.)
@(test)
calls_cancelled_add_nothing_without_bound :: proc(t: ^testing.T) {
	state := seeded(402)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	defer sim_destroy(&s)
	a, ca, cb := one_node(t, &s)
	defer caller_destroy(&ca)
	defer caller_destroy(&cb)
	body := make([]byte, CALL_WINDOW, context.temp_allocator)
	for i in 0 ..< 64 {
		caller_call(&ca, u64(i + 1), a.keys.device, 1, "echo", string(body))
		caller_flow(&ca, u64(i + 1), CALLER, .Cancel, "")
		caller_read(&ca) // the caller reads; who serves it does not
	}
	waiting := len(session_output(cb.s))
	testing.expectf(t, waiting <= CALL_BACKLOG + 4096, "%d bytes wait for a client that does not read, beyond %d", waiting, CALL_BACKLOG)
	busy := 0
	for f in ca.faults {
		busy += int(f == .Busy)
	}
	testing.expectf(t, busy >= 64 - CALL_BACKLOG / CALL_WINDOW, "%d of 64 were Busy", busy)
	session_close(ca.s)
	session_close(cb.s)
}

// The same over a remote peer session (call_out), both on the session's own stream and on per-call lanes.
@(test)
remote_calls_cancelled_add_nothing_without_bound :: proc(t: ^testing.T) {
	for with_lanes in ([]bool{false, true}) {
		state := seeded(408 + u64(int(with_lanes)))
		context.random_generator = rand.default_random_generator(&state)
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
		s.lanes = with_lanes
		defer sim_destroy(&s)
		a, b := s.nodes[0], s.nodes[1]
		sim_link(&s, 0, 1)
		sim_settle(&s)
		to_b := s.links[0].a
		ca := Caller{s = sim_client(&s, a)}
		defer caller_destroy(&ca)
		settle(&s, &ca)
		body := make([]byte, CALL_WINDOW, context.temp_allocator)
		for i in 0 ..< 64 {
			caller_call(&ca, u64(i + 1), b.keys.device, 1, "echo", string(body))
			caller_flow(&ca, u64(i + 1), CALLER, .Cancel, "")
			caller_read(&ca) // caller reads; peer link to b is not drained
		}
		waiting := len(session_output(to_b))
		for l in session_lanes(to_b) {
			waiting += len(session_lane_output(to_b, l))
		}
		testing.expectf(t, waiting <= CALL_BACKLOG + 4096, "lanes=%v: %d bytes wait on peer session, beyond %d", with_lanes, waiting, CALL_BACKLOG)
		busy := 0
		for f in ca.faults {
			busy += int(f == .Busy)
		}
		testing.expectf(t, busy >= 64 - CALL_BACKLOG / CALL_WINDOW, "lanes=%v: %d of 64 were Busy", with_lanes, busy)
		session_close(ca.s)
	}
}

// One session begins no more than MAX_SESSION_CALLS at once, and another may call still. (One could begin all of
// MAX_CALLS, and then none could.)
@(test)
a_session_begins_so_many_calls :: proc(t: ^testing.T) {
	state := seeded(403)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	defer sim_destroy(&s)
	a, ca, cb := one_node(t, &s)
	defer caller_destroy(&ca)
	defer caller_destroy(&cb)
	cc := Caller{s = sim_client(&s, a)}
	defer caller_destroy(&cc)
	for i in 0 ..= MAX_SESSION_CALLS {
		caller_call(&ca, u64(i + 1), a.keys.device, 1, "echo", "hi")
	}
	caller_call(&cc, 1, a.keys.device, 1, "echo", "hi")
	settle(&s, &ca, &cb, &cc)
	testing.expectf(t, len(ca.faults) == 1 && ca.faults[0] == .Busy, "one session began more than %d: %v", MAX_SESSION_CALLS, ca.faults[:])
	testing.expectf(t, len(cc.faults) == 0, "another could call no more: %v", cc.faults[:])
	testing.expect_value(t, len(cb.calls), MAX_SESSION_CALLS + 1)
	session_close(ca.s)
	session_close(cb.s)
	session_close(cc.s)
}

// A scope is a u32: one said beyond it, in a Serve or a Call, is Malformed, not the scope it comes to cut short.
@(test)
a_scope_beyond_a_u32_is_malformed :: proc(t: ^testing.T) {
	state := seeded(404)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	defer sim_destroy(&s)
	a, ca, cb := one_node(t, &s)
	defer caller_destroy(&ca)
	defer caller_destroy(&cb)
	serve := make([dynamic]byte, context.temp_allocator)
	at := frame_begin(&serve, .Serve)
	write_varint(&serve, 1 << 32 | 1)
	write_u8(&serve, 1)
	write_bytes(&serve, transmute([]byte)string("other"))
	frame_end(&serve, at)
	testing.expect(t, !session_input(cb.s, serve[:]) && cb.s.fault == .Malformed, "a Serve in scope 2^32 + 1 was taken")
	device := a.keys.device
	call := make([dynamic]byte, context.temp_allocator)
	at = frame_begin(&call, .Call)
	write_varint(&call, 1)
	append(&call, ..device[:])
	write_varint(&call, 1 << 32 | 1)
	write_bytes(&call, transmute([]byte)string("echo"))
	write_bytes(&call, nil)
	write_u8(&call, URGENCY)
	frame_end(&call, at)
	testing.expect(t, !session_input(ca.s, call[:]) && ca.s.fault == .Malformed, "a Call in scope 2^32 + 1 was taken")
}

// A fault that is not one byte (empty or multi-byte) is the sender's session's fault, and nothing is passed on.
// A one-byte fault whose code is not in 1..max(Call_Fault) is normalised to Lost without failing the session.
@(test)
a_fault_is_one_code_there_is :: proc(t: ^testing.T) {
	state := seeded(405)
	context.random_generator = rand.default_random_generator(&state)
	for bad in ([]string{"", "\x05x"}) {
		s: Sim
		a, ca, cb := one_node(t, &s)
		caller_call(&ca, 1, a.keys.device, 1, "echo", "hi")
		settle(&s, &ca, &cb)
		testing.expect_value(t, len(cb.calls), 1)
		caller_flow(&ca, 1, CALLER, .Fault, bad)
		testing.expectf(t, ca.s.fault == .Malformed, "a fault of %q was taken", bad)
		caller_read(&cb)
		testing.expectf(t, len(cb.faults) == 0, "a fault of %q was passed on", bad)
		if !cb.s.closing {
			session_close(cb.s)
		}
		if !ca.s.closing {
			session_close(ca.s)
		}
		caller_destroy(&ca)
		caller_destroy(&cb)
		sim_destroy(&s)
	}
	for unknown in ([]string{"\x00", "\x07", "\xff"}) {
		s: Sim
		a, ca, cb := one_node(t, &s)
		caller_call(&ca, 1, a.keys.device, 1, "echo", "hi")
		settle(&s, &ca, &cb)
		testing.expect_value(t, len(cb.calls), 1)
		caller_flow(&ca, 1, CALLER, .Fault, unknown)
		settle(&s, &ca, &cb)
		testing.expectf(t, !ca.s.closing && !cb.s.closing, "unknown one-byte fault %q closed the session (%v)", unknown, ca.s.fault)
		testing.expectf(t, len(cb.faults) == 1 && cb.faults[0] == .Lost, "unknown one-byte fault %q was passed as %v, not Lost", unknown, cb.faults)
		session_close(cb.s)
		session_close(ca.s)
		caller_destroy(&ca)
		caller_destroy(&cb)
		sim_destroy(&s)
	}
}

@(private = "file", thread_local)
probe_call: u64
@(private = "file", thread_local)
probe_heard_kind: Flow
@(private = "file", thread_local)
probe_heard_fault: Call_Fault

// A local host ending a call through node_flow with Cancelled maps to Cancel, and any other invalid fault payload
// is clamped to Lost: neither ever fails the peer session between the two devices.
@(test)
probe_local_fault_code_fails_peer_session :: proc(t: ^testing.T) {
	Case :: struct {
		payload:    string,
		want_kind:  Flow,
		want_fault: Call_Fault,
	}
	cases := []Case{
		{"\x00", .Cancel, .Cancelled},
		{"\x06", .Fault, .Busy},
		{"", .Fault, .Lost},
		{"\x07", .Fault, .Lost},
		{"\x01extra", .Fault, .Lost},
	}
	for tc in cases {
		s: Sim
		sim_init(t, &s, full = 2, partial = 0, relays = 0, ring = 64)
		defer sim_destroy(&s)
		a, b := s.nodes[0], s.nodes[1]
		sim_link(&s, 0, 1)
		sim_settle(&s)
		probe_call = 0
		probe_heard_kind = .Data
		probe_heard_fault = .Cancelled
		a.node.host.flow = proc(_: rawptr, _: u64, kind: Flow, payload: []byte) {
			probe_heard_kind = kind
			if kind == .Fault && len(payload) == 1 {
				probe_heard_fault = Call_Fault(payload[0])
			}
		}
		b.node.host.method = proc(_: rawptr, call: u64, _: Caller_Info, _: Scope, _: string, _: []byte) -> Maybe(Call_Fault) {
			probe_call = call
			return nil
		}
		call := node_call_method(&a.node, b.keys.device, 1, "x", nil)
		testing.expect(t, call != 0)
		sim_settle(&s)
		node_flow(&b.node, probe_call, .Fault, transmute([]byte)tc.payload)
		l := s.links[0]
		for _ in 0 ..< 10 {
			_ = sim_pass(&s, l.a, l.b)
			_ = sim_pass(&s, l.b, l.a)
		}
		testing.expectf(t, l.a.fault == .None && l.b.fault == .None, "a fault %q from a host ended the session (%v / %v)", tc.payload, l.a.fault, l.b.fault)
		testing.expectf(t, probe_heard_kind == tc.want_kind, "a fault %q from a host arrived as %v, not %v", tc.payload, probe_heard_kind, tc.want_kind)
		if tc.want_kind == .Fault {
			testing.expectf(t, probe_heard_fault == tc.want_fault, "a fault %q from a host arrived as %v, not %v", tc.payload, probe_heard_fault, tc.want_fault)
		}
	}
}

// Whom a node tells its clients are within reach, and whom it tells its peers, as a relay, are made out once, and what
// was made out to do so is let go of then: not kept until the temporary allocator is next freed, as much for every
// client or peer told, each time anyone comes or goes.
@(test)
presence_keeps_nothing_after :: proc(t: ^testing.T) {
	state := seeded(406)
	context.random_generator = rand.default_random_generator(&state)
	if context.temp_allocator.procedure != runtime.default_temp_allocator_proc {
		return
	}
	arena := &(^runtime.Default_Temp_Allocator)(context.temp_allocator.data).arena
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, relay := s.nodes[0], s.nodes[2]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	clients: [8]Caller
	for &c in clients {
		c = Caller{s = sim_client(&s, a)}
	}
	defer for &c in clients {
		caller_destroy(&c)
	}
	sim_settle(&s)
	used := arena.total_used
	reach_tell(&a.node)
	testing.expectf(t, arena.total_used == used, "reach_tell kept %d bytes of what it made out", int(arena.total_used) - int(used))
	used = arena.total_used
	presence_send(&relay.node)
	testing.expectf(t, arena.total_used == used, "presence_send kept %d bytes of what it made out", int(arena.total_used) - int(used))
	for &c in clients {
		session_close(c.s)
	}
}

// A device the roster has let go of since a relay said it was there is no longer told a client as within reach.
@(test)
reach_is_of_members_not_let_go_of :: proc(t: ^testing.T) {
	state := seeded(407)
	context.random_generator = rand.default_random_generator(&state)
	s: Sim
	sim_init(t, &s, full = 2, partial = 0, relays = 1, ring = 64)
	defer sim_destroy(&s)
	a, b := s.nodes[0], s.nodes[1]
	sim_link(&s, 0, 2)
	sim_link(&s, 1, 2)
	sim_settle(&s)
	client := Caller{s = sim_client(&s, a)}
	defer caller_destroy(&client)
	sim_settle(&s)
	caller_read(&client)
	if !testing.expectf(t, client.reach == 2, "the client was told of %d devices, not itself and b", client.reach) {
		return
	}
	a.node.now = sim_now(&s, a)
	d := draft_from(&a.node.roster, max(a.node.clock, a.node.now << 16))
	d.random = sim_random
	draft_revoke(&d, b.keys.device)
	bytes, ok := roster_sign(&a.keys, s.root, &d)
	defer delete(bytes)
	testing.expect(t, ok && node_adopt(&a.node, bytes))
	caller_read(&client)
	testing.expectf(t, client.reach == 1, "the client was told of %d devices, b let go of among them", client.reach)
	session_close(client.s)
}
