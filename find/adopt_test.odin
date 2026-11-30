#+build !js
package find

import "core:math/rand"
import "core:testing"
import "../zsp"

@(private = "file", thread_local)
asked_token: u64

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
