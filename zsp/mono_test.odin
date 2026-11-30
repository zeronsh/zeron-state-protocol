#+build !js
package zsp

import "core:testing"

// What is waited for is timed by Node.mono, which only goes forward, not by Node.now, the machine's clock, which may be
// set an hour on or back at any moment: live text typed is let go of TYPING_MS after it was last typed in, however the
// clock is set meanwhile.
@(test)
review_typing_kept_by_a_clock_that_only_goes_forward :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 0, relays = 0, ring = 64)
	defer sim_destroy(&s)
	a := s.nodes[0]
	n := &a.node
	ui := sim_client(&s, a)
	defer session_close(ui)
	typed :: proc(n: ^Node, ui: ^Session, row: u64) {
		l := Live{row = {1 << 32 | row, 0}, slot = DATA, piece = 7, offset = 0, body = transmute([]byte)string("typed")}
		typing_keep(n, ui, &l, true)
	}
	n.now, n.mono = 1_700_000_000_000, 5_000
	typed(n, ui, 1)
	// The clock set an hour on, a second later: what was typed is kept, its ten seconds not up.
	n.now, n.mono = n.now + 3_600_000, n.mono + 1_000
	typed(n, ui, 2)
	testing.expectf(t, len(n.typing) == 2, "the clock set an hour on, what was typed a second before was let go of: %d kept", len(n.typing))
	// Set two hours back, eleven seconds on: both are let go of, their ten seconds up.
	n.now, n.mono = n.now - 7_200_000, n.mono + 10_000
	typed(n, ui, 3)
	testing.expectf(t, len(n.typing) == 1, "the clock set two hours back, what was typed eleven seconds before was kept: %d kept", len(n.typing))
}

// What lists' ages are written down after, RETAIN_SAVE on, is so whatever the clock is set to; and a node that starts
// again, whose clock that only goes forward starts again from wherever, waits for nothing it timed before.
@(test)
review_retain_save_by_a_clock_that_only_goes_forward :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 64)
	defer sim_destroy(&s)
	p := s.nodes[1]
	n := &p.node
	n.now, n.mono = 1_700_000_000_000, 50_000
	node_keep(n, {age = 3_600_000})
	testing.expect(t, retaining(n), "a partial replica keeping an hour does not retain")
	used_now(n, {1 << 32 | 5, 5})
	testing.expect(t, n.retain.unsaved == 50_000, "a list used was not said to be unsaved")
	// Set an hour back, six seconds on: the ages are written down, rather than an hour on.
	n.now, n.mono = n.now - 3_600_000, n.mono + 6_000
	testing.expectf(t, node_retain_due(n) <= n.mono, "the clock set an hour back, saving ages is due at %d, not by %d", node_retain_due(n), n.mono)
	_ = node_retain(n)
	testing.expect(t, n.retain.unsaved == 0, "the clock set an hour back, the ages were not written down six seconds on")
	// Set an hour on, a second on: nothing is due that was not, for an hour of the machine's clock is no time waited.
	used_now(n, {1 << 32 | 6, 6})
	n.now, n.mono = n.now + 3_600_000 * 2, n.mono + 1_000
	_ = node_retain(n)
	testing.expect(t, n.retain.unsaved != 0, "the clock set an hour on, the ages were written down a second after they changed")
}

// A node started again, as a relay's object woken or a tab's worker begun anew, whose clock that only goes forward starts
// again from wherever (as performance.now() starts from none in a new isolate): it holds no deadline timed before, so
// nothing it waits for is put off by the clock being behind what it was, nor brought on by its being ahead.
@(test)
review_a_node_started_again_waits_by_its_own_clock :: proc(t: ^testing.T) {
	s: Sim
	sim_init(t, &s, full = 1, partial = 1, relays = 0, ring = 64)
	defer sim_destroy(&s)
	p := s.nodes[1]
	n := &p.node
	n.mono = 1_000_000_000
	node_keep(n, {age = 3_600_000})
	used_now(n, {1 << 32 | 5, 5})
	ui := sim_client(&s, p)
	l := Live{row = {1 << 32 | 1, 0}, slot = DATA, piece = 7, offset = 0, body = transmute([]byte)string("typed")}
	typing_keep(n, ui, &l, true)
	testing.expectf(t, len(n.typing) == 1 && n.retain.unsaved != 0, "before starting again, %d typed, ages unsaved since %d", len(n.typing), n.retain.unsaved)
	sim_restart(&s, p, false)
	n = &p.node
	n.mono = 10 // started again, from near none
	node_keep(n, {age = 3_600_000})
	testing.expectf(t, len(n.typing) == 0 && n.retain.unsaved == 0, "started again, it holds %d typed and ages unsaved since %d", len(n.typing), n.retain.unsaved)
	used_now(n, {1 << 32 | 6, 6})
	testing.expect(t, n.retain.unsaved == 10, "started again, a list used was not said to be unsaved by its own clock")
	n.mono += RETAIN_SAVE
	_ = node_retain(n)
	testing.expect(t, n.retain.unsaved == 0, "started again, the ages were not written down RETAIN_SAVE on by its own clock")
}
