#+build !js
package find

import "core:math/rand"
import "core:testing"
import "../zsp"

@(private = "file", thread_local)
asked_token: u64

// All that has been made for a session to say, sent or not.
@(private = "file")
produced :: proc(s: ^zsp.Session) -> u64 {
	return s.taken + u64(len(s.out) - s.sent)
}

// A local client whose device a roster taken would let read less, while that roster is kept, is answered nothing: what
// an answer would show of what it is to read no more would be made for it, and would end it once the roster is kept
// rather than go. Once kept, it goes on, answered as the roster allows.
@(test)
answers_wait_while_a_narrowing_roster_is_kept :: proc(t: ^testing.T) {
	state := rand.create(79)
	context.random_generator = rand.default_random_generator(&state)
	w, p: World
	world_make(t, &w, &p)
	defer world_destroy(&w)
	defer world_destroy(&p)
	f: Finder
	pages: Memory_Disk
	finder_open(&f, &p.node, memory_disk(&pages), p.secret)
	f.settled = true
	c := client_open(&p, &f)
	defer {
		zsp.session_close(c.session)
		finder_close(&f)
		client_free(&c)
		memory_disk_destroy(&pages)
	}
	for _ in 0 ..< 40 {
		world_write(t, &p)
	}
	client_ask(t, &c, 1, {1, 0, 0, 0, 0, 50, 0})
	for _ in 0 ..< 4 {
		finder_run(&f, 1 << 16)
		client_hear(t, &c)
	}
	told, answered := c.answers[1]
	testing.expect(t, answered && len(told.ids) > 0, "the question was not answered")
	// The owner takes scope 1 from the partial replica's device; the replica's host keeps it later.
	d := zsp.draft_from(&p.node.roster, max(p.node.clock, p.node.now << 16) + 1 << 16)
	zsp.draft_revoke(&d, p.keys.device, 1)
	r2, signed := zsp.roster_sign(&w.keys, w.root, &d, context.temp_allocator)
	testing.expect(t, signed)
	p.node.host.save = proc(_: rawptr, token: u64, _, _: []byte) -> zsp.Save {
		asked_token = token
		return .Asked
	}
	testing.expect(t, zsp.node_adopt(&p.node, r2) && p.node.staged != nil && c.session.narrowed)
	for _ in 0 ..< 40 {
		world_write(t, &p)
	}
	for _ in 0 ..< 4 {
		finder_run(&f, 1 << 16)
		client_hear(t, &c)
	}
	zsp.node_saved(&p.node, asked_token, true)
	testing.expectf(t, c.session.fault == .None && !c.session.closing, "a client asked about what its device may no longer read was ended as the roster was kept: %v", c.session.fault)
}

// An answer from afar, as a partial replica has a full one answer what it does not hold, is said to a local client only
// once it may be told: while a roster taken would let its device read less, the answer waits, still due, and is said
// once the roster is kept. Said meanwhile, it would be made for the client past what it may be told, and the client
// ended for it at the switch.
@(test)
far_answers_wait_while_a_narrowing_roster_is_kept :: proc(t: ^testing.T) {
	state := rand.create(80)
	context.random_generator = rand.default_random_generator(&state)
	w, p: World
	world_make(t, &w, &p)
	defer world_destroy(&w)
	defer world_destroy(&p)
	g: Finder
	pages: Memory_Disk
	finder_open(&g, &p.node, memory_disk(&pages), p.secret)
	c := client_open(&p, &g)
	defer {
		zsp.session_close(c.session)
		finder_close(&g)
		client_free(&c)
		memory_disk_destroy(&pages)
	}
	for _ in 0 ..< 20 {
		world_write(t, &p)
	}
	client_ask(t, &c, 1, {1, 0, 0, 0, 0, 50, 0})
	for _ in 0 ..< 4 {
		finder_run(&g, 1 << 16)
		client_hear(t, &c)
	}
	testing.expect_value(t, len(g.live), 1)
	if len(g.live) != 1 {
		return
	}
	// The owner takes from the device scope 2, not the one asked about, in a roster its host keeps later.
	d := zsp.draft_from(&p.node.roster, max(p.node.clock, p.node.now << 16) + 1 << 16)
	zsp.draft_revoke(&d, p.keys.device, 2)
	r2, signed := zsp.roster_sign(&w.keys, w.root, &d, context.temp_allocator)
	testing.expect(t, signed)
	p.node.host.save = proc(_: rawptr, token: u64, _, _: []byte) -> zsp.Save {
		asked_token = token
		return .Asked
	}
	testing.expect(t, zsp.node_adopt(&p.node, r2) && c.session.narrowed)
	// An answer from afar has come, whole, and is due: nothing in it, which is all it takes to say one.
	l := g.live[0]
	answer := make([dynamic]byte)
	append(&answer, 0)
	zsp.write_varint(&answer, 0)
	zsp.write_varint(&answer, 0)
	zsp.write_varint(&answer, 0)
	delete(l.far.answer)
	l.far.answer = answer[:]
	l.far.due = true
	made := produced(c.session)
	far_run(l)
	testing.expect(t, produced(c.session) == made, "an answer from afar was made for a client while a roster letting its device read less was kept")
	testing.expect(t, l.far.due, "an answer from afar not said was not kept due")
	zsp.node_saved(&p.node, asked_token, true)
	testing.expectf(t, c.session.fault == .None && !c.session.closing, "the client was ended as the roster was kept: %v", c.session.fault)
	far_run(l)
	testing.expect(t, !l.far.due && produced(c.session) > made, "the answer from afar was not said once the roster was kept")
}
