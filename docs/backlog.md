# Backlog

Work found and set aside, with what is known of it. Each item says where it stands.

## The pipes test failed on Windows CI, its loop kept from a core (found and done 2026-12-08, windows-pipes-turn)

Done. Main's run 47975841084 (687f87b6, #241, which changed only a test) failed `pipes_say_all_a_turn_gives` on Windows:
the row showed in 311.2 ms, against 50. Nothing waited. Probed on windows-latest beside the suite
(batch/pipes-turn-diag-1 to -5, 200 rows a run), 58 of 1,000 rows were 50 to 388 ms late, 4 to 9% a run. In each, the
loop asked no wait of its two turns and waited for no thread of the disk's, and each tick returned in microseconds. The
time fell inside a settle that otherwise takes 10 to 200 µs. In 22 of those rows a raised thread looked at the loop's
thread about every 1.2 ms: each of 1,453 looks found it Ready and preempted (WrPreempted). In the other 36, no look
found it asleep. On Linux, starved (16 busy processes on 8 cores, the test under SCHED_IDLE), 9 of 300 rows were 65 ms
to 1.97 s late: none slept, and all but some 0.3 ms of each was spent waiting for a core (schedstat). On Linux and macOS
CI no row was late (1,000 and 200 rows). The test now discounts the time the loop's thread waited for a core. On Linux
the system counts it (/proc schedstat), and the rest must be under 50 ms. On Windows and macOS a raised thread looks at
the loop's thread while the row is awaited. A late row passes only if a look found the thread awake and none found it
asleep. The call's 500 ms bound is held the same way. tests/asleep holds what tests ask the system of a thread, moved
from host/thread_asleep_*_test.odin so that client/live can ask it too. Its Windows query now has a buffer of words. One
of bytes was refused as misaligned (0x80000002) in 1 of 420 looks of one probe; 17 looks of the earlier probes went
unanswered, their cause not recorded. loop_loses_no_wake_said_as_it_goes_to_sleep fails on such a look, should it ask
then; the pipes test takes it as no look. The test still fails if a first write waits for segment 0's making (#237's
`ahead_wait` path, the making held for 0.9 or 20 seconds). It also fails if a write between turns wakes nothing (its
flush put off to a 100 ms timer). Both fail by schedstat and by looks alone, on an idle machine and a starved one.

## Tests that bound a turn, a wake or a delivery under 500 ms with a fixed figure (found 2026-12-08)

Not done. Each can fail as the pipes test did, on a runner that keeps a thread from its core for 66 to 339 ms. The
remedy is the pipes test's (tests/asleep), or a hook as in disk_writes_test.odin.

- client/live/turns_test.odin, `waiting_within_a_turn_turns_nothing` (a fetch within a turn gives up within 100 ms),
  `host_let_go_of_first` and `host_stopped_waits_not` (flushed gives up within 100 ms), `two_hosts_one_thread` (the
  longest of many fetches within a turn under 100 ms; the most exposed of these).
- host/timers_test.odin: `loop_with_nothing_under_way_waits` (a wake, a timeout asked from another thread and a queued
  callback, each within 50 ms); `loop_keeps_a_wake_sent_before_it_sleeps` (a tick woken before it began returns within
  50 ms); `host_with_nothing_under_way_sleeps` (an idle host's turn ends within 50 ms of a stop from another thread).
- host/timers_windows_test.odin, `loop_woken_by_apcs_loses_no_wake`: a round unseen for 100 ms counts as a lost wake.
  Its threads are raised, but it does not ask whether the loop was asleep, as
  `loop_loses_no_wake_said_as_it_goes_to_sleep` now does.
- relay/rivet/relay/front_test.odin, `front_accept_waits_out_failures_and_ends_when_cancelled`: cancelling and awaiting
  the acceptor within 100 ms.
- host/nbio_test.odin, `loop_keeps_an_operation_kqueue_may_still_name` and
  `loop_counts_every_change_it_gives_kqueue`: what is sent right after `tick(0)` must be read before the read's own
  300 ms timeout.
- zspd/speak_posix_test.odin, `speak_waits_through_signals`: a signal sent every 20 ms must land within the node's
  300 ms answer.
- relay/rivet/test.py, `test_front_behind_a_proxy`: `time.sleep(0.3)`, then counts on the relay having read two
  connections' headers.

## A failed `odin test` leaves the compiler's temporary folder on Windows (found 2026-12-06)

Upstream's; no longer met by `./x test` (#231). A failed `odin test` on Windows leaves the compiler's `odin-<pid>-<n>`
in the temporary folder. On a nonzero exit from the test binary, the compiler exits through `ExitProcess` (`gb_exit`,
src/main.cpp), which skips the `atexit` that removes the folder (src/linker.cpp, 709b1cf). `./x test` now builds each
package's tests with `odin build -build-mode:test` and runs them once the compiler is gone, so its compiler exits well
whatever the tests do, and a failure is no longer followed by `temp-left`. `./x crash` and `./x sim` still run sims
through `odin test`, in folders of their own that nothing checks. See odinlibs' nbio/PATCHES.md, "Elsewhere in Odin".

## A log segment was made on the loop (found and done 2026-12-06, branch disk-thread-appends)

Done. Each segment file was created on the loop (`os.open` with `.Create` in `log_write`), at a store's first write and
at every roll. On Windows, with every core busy (another session's 40-thread load on WING-PC), that one call took 50 to
690 ms, on main as on the branch: `pipes_say_all_a_turn_gives` failed 6 of 312 runs on main and 5 of 312 on the branch,
every failure in the turn that made segment 0. Now the writer makes the segment the log goes on in next, before it is
needed (`segment_ahead`, host/disk.odin). A segment with nothing in it is no part of the log: it reads as none there, and
is not where the log ends. So it may be made, and its name kept, before what comes before it is durable. Nothing is
written to segment 1 before segment 0 and its name are durable. A segment's name is synced only by a directory sync
asked after it was made. `segments_with_nothing_in_them_are_no_part_of_the_log`, `roll_from_zero_to_one_keeps_zero_first`
and the power sweep (stores opened beside such segments, made ahead or left by a crash) cover it.

## A store's first write waited on the loop for segment 0's making (found and done 2026-12-07, branch windows-lost-wake)

Done. Seen as a "lost wake" on Windows CI (run 47865955119, `pipes_say_all_a_turn_gives`: the row showed in 109.6 ms,
against 50). Nothing in nbio's wake was lost: on Windows neither tick of that turn waits. The writer makes segment 0 as
the store opens, but `log_write` still waited for it (`ahead_wait`), on the loop, at the store's first write. Probed on
windows-latest under the suite's load, a segment's making took up to 709.6 ms from when it was asked (12 of 300 took 200
ms or more), longer than the test's head start. With the making slowed to 900 ms on Linux, the test failed on main (388.8
ms) and passed with the fix. Now the log goes on in a segment still being made (`File_Disk.coming`): what is written to it
and the syncs asked of it are queued behind its making, on the writer, and read back from the queue meanwhile; a
directory sync waits until it is made (`Disk_Op.after`). Should the writer fail to make it, the loop makes it as it sees
that; should that fail too, all asked of it fails, and the store with it. Segment 1 is still waited for, as segment 0 is
made durable before it. `a_write_waits_not_for_its_segment_s_making` fails without it, and
`what_needs_a_segment_still_being_made_has_it_first` covers what needs such a segment's file (a close, cut, drop, roll,
read, each sync, a store opened again), failing without each of its guards. Past DISK_UNSYNCED or DISK_QUEUED the loop
still waits for the making, as for any writes too many (`disk_held_back`). The power sweep did not guard the segment-1
exception; one seed in eight now cuts power just after the log goes on to segment 1, nothing synced, and catches its
removal by seed 3.

## The stall test failed on Windows CI, its loop waiting for nothing (found and done 2026-12-08, windows-flush-stall)

Done. Main's run 47940116519 (6a14c94d, #237) failed `the_loop_turns_while_the_log_is_flushed` on Windows: 5 turns while
the log's flush was held for 300 ms, the longest 116 ms, against 100. Nothing waited for the flush. Probed on Linux,
each turn of the window is a settle, commit and read of 10 to 50 µs, and a 1 ms wait for the network; no wait for the
disk's threads, and the log's file is never written, read or flushed by the loop. Starved of its core (16 busy
processes, the test under SCHED_IDLE), the test failed as on CI, 28 of 30 runs ("3 turns, the longest 109 ms"), every
slow turn's time in that 1 ms wait, woken late. GitHub's Windows runner starves a thread so among the suite: find's
budget test, with no wait or read at all, had a slowest turn of 66 to 339 ms in each of 27 Windows runs read (145 ms in
the same job). #237 changed nothing in the window: the segment is had (`coming` false) before the flush begins, and the
log does not roll. The real Windows suspect, an append or read waiting behind FlushFileBuffers of the same file, cannot
be met here either: the hook holds the flush after the real one returned. The test now holds the flush until the loop
has turned 20 times, however long that takes, and sees any wait for it as it begins (the loop writing, reading or
flushing the file itself, or waiting for the disk's threads), failing at once; a hang guard of 10 s fails it if
something no hook sees holds the loop. It fails, at once, with the loop writing the log itself, reading through the
writer's handle, or draining the file before each write.

## TLS client (pipe/tls.odin), from Claude reviewer 3's TLS hunt: no security findings

Done on branch `tls-cert-request` (03c56e3, rebased onto main of 2026-11-30, `./x test` passing there), not yet
reviewed or merged. It changes wire behaviour, so it needs a pre-merge review.

- **LOW, interop:** a server that sends a CertificateRequest cannot be reached. RFC 8446 4.4.2: the client answers
  with a Certificate, empty if it has none, before its Finished. nginx `ssl_verify_client optional`, or an edge with
  optional mutual TLS, aborts with ERR_SSL_UNEXPECTED_MESSAGE. The branch answers with an empty certificate_list in the
  request's context. `tests/tls_client.mjs` dials Node's TLS server with `requestCert` through zspd, and fails without it.
- **Nit, conformance (RFC 8446 5.1):** handshake messages may not span a key change. The branch refuses what comes
  after a ServerHello, or after the server's Finished, in the same record.
  `pipe.tls_nothing_after_the_keys_change_in_their_record` fails without it.
- **Hardening:** `relay/src/worker.js` compared ACCESS_TOKEN with `===`. The branch compares bytes in constant time
  (`crypto.subtle.timingSafeEqual` on Workers, a loop with no early exit elsewhere), and compares a token of another
  length with the secret itself. `tests/relay_token.mjs` pins it.

## Giving a link up by when the peer last had something, not when it was last heard (branch `link-heard-by-send`)

Closed, on the coordinator's rule: SPEC §14's bound stays as it is, 14 s after the peer was last heard. The branch
(9fff000, WIP, no PR) is kept for its tests and harness.

- **The question:** whether a link should be given up within 14 s of the last packet the peer could have had (i), rather
  than 14 s after it was last heard, as SPEC says (ii). Main closes up to about 18 s after the peer's last possible
  receipt at a 9 s round trip.
- **What is known:**
  - (i) doubles the cost of a lossless exchange at 6 and 9 s round trips (about 50 and 74 packets a write, against
    main's 23 and 35). On a slow path it must probe while anything is in flight, since what was sent in the 14 s less
    a round trip after each packet is all that can answer in time.
  - Given up, of 300 runs a cell, with outages averaging 1 s (before Neon's four fixes, so the counts are not final),
    against main:
    - (i) fewer at 3 and 6 s round trips;
    - (i) far more at 9 s (195, 276 and 300 at 5, 10 and 20% loss, against 77, 115 and 209);
    - every variant the same as main at 600 ms.
  - (ii), once Neon's fixes made it give up by word that hears the peer alone, costs what main does and has main's
    bound. It did not finish a rerun of the grid to show it clearly better on give-ups no probing could have avoided.
- **Kept on the branch:**
  - `pipe/heard_test.odin`, five tests: the bound from the peer's last receipt, trickle traffic, a steady stream that
    asks nothing, and an idle after a lost datagram;
  - `pipe/burst_experiment_test.odin`, three loss models (independent loss, packet bursts, outages in time) with each
    give-up judged against a window SPEC allows, run a cell at a time by EXP_RTT and EXP_LOSS.

## Keeping the send window open for a peer that says what it took in lumps (branch `window-reland`)

Parked at close-out: the code is done and its tests pass, but the loaded-macOS measurement against main could not be
run, because home-laptop went offline mid-run. Branch `window-reland` (76ed34e, on main of 2026-12-01), no PR. It is
Tier 2: merge once the measurement shows no regression, and a pool reviewer audits it after.

- **The problem:** the send window from #19 falls to its 64 KiB floor, and stays there, against a peer that says what it
  took in lumps, as a busy machine's does. On loaded macOS (#54's recipe, 24 test_mirror at once under
  `taskpolicy -b`), test_mirror failed on main. #61 fixed this, BBR-style, with lumps held and doubling.
- **#61's history:** merged as d34ecfd, then reverted (1b30d39, #99). Neon's audit found urgent answers 4–48× slower
  than main for CPU-bound peers (P61R3-2, P61R3-3), and a browser's Took per 60 KiB message taken for a busy peer
  (P61R3-1). On loaded macOS, #61 brought every run to the end in each of 3 rounds, with median 5,976 / 6,212 /
  6,267 ms against main's 7,179 / 7,384 / 7,040.
- **The rework on the branch:** growth is judged by what is delivered, reckoned 2 s at a time.
  - **Growth:** a lump all the window let come doubles it, up to 4× what was held, until a later period shows a
    quarter more delivered. Otherwise it goes back, and the pipe counts as full.
  - **Once full:** it probes for less (hold no lump; kept unless half as much is delivered) and for more (double;
    kept only for a quarter more), each backing off from 10 s to 80 s as it brings nothing.
  - **Rate falls:** half as much delivered, two periods in a row, cuts what is held by as much.
  - **Cap:** what is held is never more than a period delivers.
- **What is known (sims):**
  - **The P61R3 tests:** Neon's three harnesses are pinned as tests that fail on d34ecfd and pass here.
    `window_grows_for_a_browser_that_says_each_message` takes 852 rounds (d34ecfd 1,838, main 11,236).
    `window_lets_go_of_a_lump_once_a_peer_is_busy` answers in 19–37 rounds (main 19–33, d34ecfd 353 to never).
    `window_doubles_not_for_a_peer_that_takes_in_all_at_once` matches main at 1 MB/s, 500 KB/s and 200 KB/s.
  - **CPU-bound and prompt peers:** hurried waits match main, averaged over 24 asks.
  - **Lumpy sleepers:** far faster than main. Prompt-then-lumpy seeds take 939–1,175 rounds (main ~12,000); a
    peer slowed to the 64 KiB floor takes 4,252 (main 7,090); the way four times faster takes 4,035 (main: never).
    These are a little slower than #61 was.
  - **Locally:** zsp (314), `./x check` and `./x sim 300` pass. `./x test` fails only the load-sensitive host timer
    tests, which pass alone.
- **Left to do:**
  - re-run #54's loaded-macOS recipe, main against the branch (3 rounds × 24 runs; the patched measure_mirror.py
    drops its now-unneeded temp-dir patch);
  - repeat `./x bench partial` on good and poor networks;
  - then open the PR.

## Refusal reason from `node_call_method` (from #183 review)

Not started. `node_call_method` returns `0` on any refusal, so a caller whose burst hits `CALL_BACKLOG` cannot tell
`.Busy` from `.Denied` or `.Unreachable`. Returning `(u64, Call_Fault)` (and propagating it from `host_call`) would let
callers distinguish transient backpressure from permanent refusal.
## Open HIGHs, set aside at the close-out of 2026-12-01 because a sound fix can't land in a night

- **Backdating in a signed scope by a writer since revoked (core hunt HIGH 2a).** A member whose Write ended can stamp
  new cells with times before its revocation, and every replica takes them. 2b (an empty Bundle erasing others'
  Pieces) and 2c (a revoked Vouch impersonating another subject) were mitigated by #166. The general rule is to come
  in `docs/design/closed-epoch-bounds.md`, and it must be one every replica evaluates identically: a bound signed into
  the revoking roster, never a replica's own arrival time.
- **A node's clock moved by cells stamped ahead (the rest of core hunt HIGH 1).** A cell stamped up to LEAP ahead
  advances the node's one clock for every scope, and a peer that lags is kicked over it. #167 fixed only what this did
  to live text, which is now judged against the node's own wall clock. A sound fix touches replay and checkpoints
  (what a clock was) and convergence (a cell refused is never asked for again), so it is designed together with
  closed-epoch-bounds: both are about how far stamped time is trusted. #167's first head, with per-scope clocks and
  per-cell refusal, was held by Neon on 5 HIGHs, and its review is the place to start.

## Work done on branches, not yet merged (their authors' sessions ended at the close-out)

- **Writes off the loop, stalls (f)** (branch `writes-off-loop`, 9758a86): the log written by the disk's threads, at
  most 1 MiB of writes held, with ordering proofs in host/disk_queue.odin and 5 tests. Left: a re-bench, 40 ASan runs,
  Windows and macOS runs, then a Tier 3 PR. The alternative, an 8 MiB bound, was measured and rejected.
- **Monotonic deadlines** (branch `mono-deadlines`, 5d9b831; a later rebase with a fix to find's tests on `mono-deadlines-wip`): everything a node waits for timed by a clock that only
  goes forward (live text kept, list ages, retention, the send window's round trips, a relay's handshake and storage
  waits, a tab's worker-kept timers). Needs a rebase and a full run.
- **nbio, after #160's re-land (#197):**
  - Assert at impl_posix `_exec`'s entry that the op is in no kernel or list (no `.For_Kernel` or `.Retired`, no
    `next` or `prev`), with the next nbio change that has a macOS run.
  - LOW, older than #197 (Claude reviewer 3): when `l.pending` is full and changes spill to `l.overflow` across several
    kevent calls in one tick, a detached op executed again before its old event's or timer's Delete is given can be
    handed that old event (timing out or completing the new run early). Pooled ops avoid it by `.Retired` and
    `given_at`; detached ones don't. Only tests detach ops today. Fix if wanted: hold a detached op's exec until
    `queued(l)` has passed its `given_at`, as for retired ones.
- **Path MTU, then IPv6 receive buffers:** #56 (branch `path-mtu`) and #47 (branch `ipv6-rcvbuf`), both Tier 3, closed
  at the close-out unmerged; each needs a rebase and a review.
- **CI per suite:** #70 (branch `ci-fast`), closed at the close-out unmerged: each suite of ./x test as a job of its
  own, selftest only when what it holds may have changed, the toolchain kept between runs.
- **Tab leadership, PR 2** (Tier 3): not started.
- **Roster saves on the disk thread:** not started, and the macOS numbers from before the roster-change work were
  never taken.

## Set aside from the nightly-sweep wrap-up of 2026-12-04 (#200–#203)

The sweep had been red since 11-30. Its four failing families are fixed: #200 (lazy store failed on its own undone step;
crash (edge) did not compile), #201 and #202 (test oracles), #203 (a failed store could drop a segment still in use).
These were seen along the way and not chased, on the user's call to stop hunting:

- **Kill loop lost an acknowledged write once.** `ZSP_SEED=13900004 python3 tests/kill_loop.py`, nightly of 12-04 (Linux,
  roll): `round 2: row 282 holds None`. Not reproduced in 8 local runs. zspd's store is not lazy, so #200 does not
  explain it. Durability if real; needs a soak of a few hundred seeds, and a look at whether `c.list` can answer
  before the window has every row (a test race) before suspecting the store. **Resolved 2026-12-06 (branch
  disk-thread-appends): the oracle's, not the store's.** A put (PLACE and slot 16) not acknowledged and lost to the kill
  left no row, but the test kept its id, wrote slot 16 of it the next round (acknowledged and durable, but never listed,
  as a row with no PLACE is not), and then asked for it: `row N holds None`. Nothing acknowledged was lost. The oracle
  now forgets a row whose put was lost. A kill on main may lose what the loop had not yet written; with the log written
  on a thread of its own it loses more of what was not acknowledged, and so this came often: with the writer slowed
  60 ms, 4 of 6 seeds failed before, and 8 of 8 passed after.
- **Remote pack space not given back.** `remote_store_matches_quick` roll seed 9400015: `267 pages stored for 55 that
  live`; edge seed 13900487: `247 for 52` (Neon 2). Both fail the same on main before #201.
- **zsp at its default sizes** (CI and the sweep run SMALL and the grid's sizes, never the defaults):
  `remote_store_matches_quick` seed 0 wants more than 10 checkpoints in 16 crashes and gets 10 (fails on 5a944a5 too);
  `review_writing_waits_for_object_storage`: network never settles (fails on 5a944a5 too);
  `review_evacuated_stays_gone_on_waking` loops on `round < 10_000` (remote_review_test.odin:243), and keeps looping,
  for the loop does not break (main not yet checked).
- **A crash job that does not build reads as failing seeds.** crash (edge) failed three nights because zsp's tests did
  not compile (14efc628 to #200), and looked like any other red. `./x crash` should say "did not build" apart.
- **Latent, no callers:** `step_consume` (lazy.odin:301) updates `n.current.missed` and not `n.store.step_missed`;
  `store_end(..., true)` does not assert `!step_doubtful(s)`. Remove it, or add the assert (Neon 2, #200 review).

## LOWs and follow-ups
- **`loop_holds_no_timeout_for_want_of_room_in_the_ring` fails on macOS under heavy load** (5 of 130 runs at 54–150 load
  workers on home-laptop, 2026-12-05): 5.6–11.4 ms late against a sleeper's 0.4–1.6 ms median. The loop loses no time
  making its timeouts, so it is not what #211 fixed; likely the loop descheduled after it wakes, which macOS does not
  report. Not yet seen in CI.
- **netbsd_amd64 does not build:** `host/hold_bsd.odin(10:17): 'libc' declared but not used`.
- **The `map_entry` guard of `./x check` may go** (`tests/odin_lint.py`, its fixtures and `./x selftest`'s count):
  odin-lang/Odin#8642 is fixed in dev-2026-12, now pinned. It is kept, as it costs nothing; taking it out is a pull
  request of its own (docs/odin.md).
- **`tab_frozen_lets_go` (web/test/tabs.ts) races its worker** (seen once in the #206 runs, then 10/10): it reads the
  open-file counts as soon as the worker says "left", but the worker says it before it closes its files. Have it say
  "left" after, or have the test wait for the counts to fall.
- **Fixed (PR #238): `tab_credential` (web/test/tabs.ts) failed on Windows CI
  only** (6823e76, 46d4e10, e61e0f3, run 47927087507). The test's own hole, not the client's: "the device has
  one,two,three,four; the owner one,two,four". Each rotation stops the owner and the relay and starts both again. Node's
  kill() is SIGTERM on Linux and macOS, on which zspd stops as it should, and TerminateProcess on Windows, on which it
  may lose what it took last and had yet to write (SPEC §8): the owner had shown "three" and lost it. The relay, a full
  replica, had acknowledged "three", so the device had let go of it for good; but the relay was started again on new
  storage (Miniflare's, in memory), and had none of it to give back. Seen on windows-latest: the old test failed 3 times
  in 120 runs, each with that same message; with the fix it failed 0 times in 120 runs, `tab_credential_kept` run with
  it each time. Now each relay the test starts again keeps the storage it had (PERSIST), as a real one's host would. The
  owner is killed as Windows kills it, on every OS. `tab_credential_kept` writes while the owner is down and brings the
  owner back only after the relay is started again: without the kept storage it fails every time, with CI's message.
  The same change is in `tab_credential_unseen`, `_later` and `_clock`, which restart their relays the same way.
  fix/tab-credential had already mended one hole on the way, a dial made before a change and refused before its
  handshake waiting out its backoff.

- **Web:**
  - a standby tab holding an older credential waits up to 15 s on a newer setCredential;
  - perf: web/wasm hunt #8 and #9;
- **Streams:** #147's drop-at-once can cut the tail of a graceful close past 64 KiB on a slow link (no repro).
- **zspd:** log injection; an empty --allow; the --udp range.
- **Sessions:** s.said_names is unbounded (#139's LOW).
- **Costs:** #135's reach_tell and presence_send; #123's fill_index rebuild.
- **Signed scopes, after #166 (Neon 3's review notes):**
  - text_piece returns .Same when a piece's stamp is already known, so a valid bundle from another author naming the
    same stamp (possible before #166 too, with two incomparable bundles) is kept by live text_apply in arrival order,
    while a rebuild by row_scan, visiting .Bundle before .Piece, shadows the piece. It's bounded by the writer's grant
    and is not a post-revocation bypass, but it belongs with 2a's design.
  - node_init's roster hint for replay: a crash between saving a non-extending roster and the next checkpoint, a
    roster file restored to an older one, or an embedder passing no roster, all replay a .Signed scope as unsigned,
    which applies kills across authors there until node_resume sweeps it.
  - SPEC §4 says a refused row is named in Ack "so the relay does not re-offer it"; on_ack only stops this session
    sending it again.
- **Others:** #106 beacon replay; #116's Windows TIMER_SLACK; relay hunt #9 (parity); find's Match in one turn
  (367 ms at about 100k words), unless the find fixer's PR lands.

## From the Odin client's review (#215)

- **A Host reused after `host_destroy`:** `host_destroy` leaves the struct's fields as they were, so `host_init` on the
  same struct crashes unless the caller zeroes it first (`h^ = {}`). This predates #215. Fix: zero the struct at the end
  of `host_destroy`, with a test that inits, destroys and inits again.
- **`host_destroy` and the thread's turning flag:** `host_turn` sets a thread-local flag that keeps any host on the
  thread from being turned inside it. `host_destroy` sets `h.turning` but not the flag, so a callback run during one
  host's destroy could still turn another host on the same thread. Not reproduced. It needs two hosts on one thread,
  and a callback that waits while one of them is destroyed.
- **No repro for the compiler crash:** a ternary with an untyped `nil` arm crashed at `src/types.cpp(4491)
  is_type_typed(t)`, as nbio/PATCHES.md records. The expression was not kept, and a dozen variants didn't crash.

## From the Windows busy-file investigation (2026-12-06)

- **Fixed on branch `save-followups`, not yet merged: on Windows, a file could be missing for a moment while one save
  of it was under way.** A reader looking it up by name sometimes found nothing (`read_file_said` and `file_there` said
  `.Absent`), for up to half a second. One writer is enough, and the roster lock confined nothing: only saves take it. A
  governance call reads the running node's roster and keys without it (`host/govern.odin`: a false `Roster_Unreadable`,
  or keys taken for none and then `Not_Member`), and `roster_taken` reads `roster` and `roster.old` (a false "not
  taken").
  - The cause is NTFS's: a rename that replaces a file takes the name from it first, and gives it to the file renamed
    only as the call returns, and where the disk is busy the call takes 10 to 125 ms. `tests/vanish` shows it with
    Windows calls alone: on WING-PC every stretch of "not found" fell inside one rename call of the one writer and
    ended as it returned, with the old sharing and the new, whether the reader opened the file or only read its
    attributes.
  - Now a name not found is certainly absent only where one look at its directory finds neither the file nor a staging
    file of it that a save holds; otherwise it is looked for again, for at most `FILE_BUSY_WAIT` (`not_found`,
    `host/files_windows.odin`). A staging file keeps its name until the file renamed has the one it replaces.
  - `host.files_saved_one_at_a_time_are_never_absent`, one saver and one reader, run for 90 s
    (`-define:ZSP_VANISH_SECONDS=90`), 16 processes at once on WING-PC: without the fix 8 runs of 12 found the file absent, 2 to
    290 times each; with it none of 32, 16 with the old sharing and 16 with the new, some 240,000 reads each.
    `files_being_put_in_place_are_waited_for` and `files_none_of_are_absent_at_once` pin the rest.
  - Seen first in about 1 in 100 to 1 in 300 runs of `review_keeping_and_reading_at_once` with the busy test beside it.
- **The upstream workflow's `release` job is really Odin master.** `laytan/setup-odin` prints "Invalid access token,
  falling back to git based install" and clones `--branch master` for `release: latest`. The job's version reads
  `dev-2026-12:<hash>`, with a hash that changes from run to run. This is why the busy test failed there: it was meeting
  odin-lang/Odin#8596, in which `os.open` on Windows also shares delete access. That change came after dev-2026-12.
  Either give the action a token, or name the job for what it tests.

## From the review of #219 (a tick that has called back doesn't wait)

- **Done:** an idle embedded host never slept on macOS or Windows. See odinlibs' nbio/PATCHES.md, *A tick with nothing
  under way, not waiting*.
- **Linux still waits after calling back when io_uring answers ENOMEM.** `_flush_submissions` calls
  `_flush_completions(l, true)`, then submits again with the caller's full timeout. This is the bug #219 fixed, on a
  rare path.
- **Windows:** a tick that doesn't wait leaves the high-resolution timer set (no `timer_cancel`), so it can end a later
  wait early for nothing. It never loses a wake.
- **An operation removed before the tick counts as called back,** so that tick doesn't wait. This costs one extra tick,
  and only spins if a caller does it every turn.

## Branches kept, with work not in main (as of the close-out)

- `e2e-flakes` (a8464d4): a relay's roster checkpointed on object storage once quiet, not as it takes it. Never merged.
- `loop-d`, `loop-e`, `loop-followups`, `loop-recv`: the stalls helper's loop work (a peer read no more while its
  session holds a turn's worth; what one tick may send shared among links and streams; a long tick's UDP share said).
  Superseded in part by what merged; to be compared against main before any of it is taken up.
- `ask-uncertain-on-seal`: an earlier form of the Uncertain answer for a worker that threw (#113 merged the rest).
- `hold-test-windows`: core:mem kept in the host's tests on Windows.
- `node-pin`: CI's Node pinned to 24.22.3 exactly.
- `ring-overflow`: a measurement of what a burst of readiness from many sockets costs a loop.
- `sweep-cache`: the nightly sweep's tools set up as ci-fast's workflow would.
- `pmtu-wip`: path-mtu's head carried to the test machines (see #56).
- Diagnostics, never to merge: `diag/win-typed`, `e2e-windows`, `e2e-windows-fixed`, `handover-phases`,
  `tab-load-trace`.
