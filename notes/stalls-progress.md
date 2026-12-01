# stalls progress (rewritten 2026-12-01 after the box rebooted and /tmp was wiped)

Close-out mode, owner's directive: the only item is HIGH 3 plus Neon 2's #123 audit (MEDIUM: clear queued/fill_stale/restart_at as each
queue empties; LOW: fill_index rebuilds only the queue looked at). One PR, Tier 2, Neon 2 reviews before merge.
(f) and the #76/#77 A/B are dropped for tonight. #76 did NOT measure better (clamped 3.99% vs 2.38%, forced 0.09% vs 0.03%).

## HIGH 3: branch want-bounds, worktree /home/user/wt/stalls-h3
- on_want: rows deduped per Want; past TASKS_HELD a row is sent whole (push_row); runs skipped when a Row task will send it
- want_row: lists only while pending out + listing <= OUT_HIGH, else count 0 (SPEC allows); counting stops at WANT_HELD+1
- on_recon: an owner_sent Recon is checked against asked_of (roots, data interests to a full peer); unasked: empty reply; parts past
  it said level; a watcher reply is bounded by the watch's hi; put off the rest when tasks_pending > TASKS_HELD; w.compare = 0
  once an empty reply settles it
- on_cells stale and pump reoffer: push_row
- session_input: tasks_pending > TASKS_MAX (8 * MAX_INTERESTS) fails the session (.Failed), a backstop
- Main's 63bc433 (replies by name) already stops the empty-Recon flood (a); the compare clear is defensive.
- Revert check: worktree /home/user/wt/stalls-h3-rv (session.odin at the base + shim_test.odin).

## (f) writes-off-loop: 9758a86 pushed, no PR. The benches and ASan logs from before the reboot were lost.

## 2026-12-01: PR #168 opened (want-bounds, 966e3b6 on 210be4f). Three commits: HIGH 3; the #123 MEDIUM and LOW; outbox_send push_row.
All 9 new tests fail with the fixes reverted, and the pair reverts tell the shared ones apart. The zsp part of ./x test (342 tests),
the sized tests, the roll sim and sim 1000 are green. Awaiting Neon 2's review (Tier 2).
