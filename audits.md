# ZSP audit yield, by area

Kept by chat a40288b5. Outside the repo so it adds no churn, and outside scratch so it lasts.

**How the modes work:**
- **Every PR:** audit every product PR in the area. Tier 3 is always reviewed before merging.
- **1 in 3:** once an area's last 3 audits are clean, audit one PR in three at random, plus a periodic deep hunt by a pool reviewer.
- **A HIGH** puts the area back on every PR.
- **Not audited:** PRs that touch only tests, CI, docs, x or scripts.

Each audit is logged as: date, PR, the head it ran on, the reviewer, and the result. A dash means none found.

## zsp core (session, node, rpc, window)
Mode: every PR. Deep hunt by Neon 2 on 90f2546: 5 HIGH (a Presence crash and spoofing; lazy rollback keeps a revoked peer; 1,054× Want/Recon amplification and task floods; flow output growth; Watch floods and a relay-wide interest DoS), 2 MEDIUM (on_took unbounded; Error edges), LOW (Recon replies, scope truncation, fault codes, watch at cap). Assigned: cloexec (1, 4, rpc LOWs), adopt (2, 7), stalls (3), core (5, session LOWs), ac2af044 (6). Last 3: found, found, clean.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-28 | #16 | 75115dd | Neon | MEDIUM | P16R3-1 |
| 11-30 | #54 | d8096aa | Neon | — | clean |
| 11-30 | #16 | 426440f | Neon 2 | MEDIUM | a Recon overtakes the restart barrier; LOW: a resumed row ignores fill_keeps |
| 11-30 | #16 | 5b1d2fe | Neon 2 | — | clean; signed off; confirmed a pre-existing stale-Recon MEDIUM on main |
| 11-30 | #100 (post-merge) | 03b7ddc | Claude reviewer 3 | LOW | compaction is O(other queue), about 11 ms each at 1M rows, plus a fill-index rebuild; fix-forward |
| 11-30 | #115 | a760eaa | Neon | — | signed off after 5 rounds (P115-1..12) |
| 11-30 | #115 | 2c49a11 | Neon | HIGH | P115-12: call_held non-nil for SELF and GONE ends (a re-entrancy use-after-free for questions calls, a double Denied, a zombie) |
| 11-30 | #115 | e33fccb | Neon | HIGH | P115-4/5/6/8 clean; new in call_finish: P115-9 a use-after-free through a re-entrant host flow; P115-10 a Caller_Key{GONE,id} collision leaks a revoked call; P115-11 a spurious Fault(Lost) and a zombie |
| 11-30 | #115 | 52770b1 | Neon | HIGH | P115-1/2/3 fixed; new: P115-4 unclosed Cells bypass the choke point; P115-5 far_say; P115-6 session_promote; P115-7 calls_lost and Overrun; P115-8 a test leak; a minor in staged_narrows |
| 11-30 | #115 | ec53c4f | Neon | HIGH | P115-1 flush_changes and find answers bypass H3 (revoked cells reach a revoked peer); P115-2 sessions greeted while staged bypass H3; P115-3 flow_pass leaks a Fault reason past H3 and drops held Data on a supersede. The invariant, Host.adopted and the seed-1966 fix are clean |
| 11-30 | #88 | 5433fd0 | Claude reviewer | MEDIUM | a crash after the reveal loses the outbox entry (replay doesn't collect revealed rows) |
| 11-30 | #91 | bd8f441 | Claude reviewer 3 | HIGH | hibernation loses comparison names, a regression |
| 11-30 | #91 | bba4f8e | Claude reviewer 3 | — | signed off (one LOW folded in) |
| 11-30 | #104 | 0db65fd | Claude reviewer 3 | LOW | signed off, given relay twins under one key (two deployments) are handled by a same-URL tag or a SPEC sentence |
| 11-30 | #104 | 14b1ea7 | Claude reviewer 3 | MEDIUM | twins under one device key: the relay withholds one's writes from the other (a peer-wide tag); fixing; the live-text echo is a follow-up |
| 11-30 | #88 | 792dfe5 | Claude reviewer | — | signed off |

## store and disk (store, lazy, tree, disk, log, fsync, OPFS store)
Mode: every PR. **HIGH found 2026-11-30 (Claude reviewer 3, during the browser hunt): a failed log read at open is taken as the end; acknowledged writes lost (166 or 1790 of 12715 cells in repros), native and OPFS. Fix: read-fail (hold helper), Tier 3.** Earlier deep hunt by Claude reviewer 3 on 114b244: clean (crash 1×400 small, 5000×300 full, kill_loop, OPFS store worlds; read-through of ack ordering, corruption, recovery, growth).

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | #62 | cc7f216 | Claude reviewer | MEDIUM | a forked child's unlock frees the parent's lock |
| 11-30 | #62 | 9f5fac7 | Claude reviewer | — | clean; signed off |
| 11-30 | #49 | 759d666 | Claude reviewer | — | clean; signed off |
| 11-30 | #58 | 3889244 | Claude reviewer 2 | — | clean; signed off |
| 11-30 | #81 | 2070ba1 | Claude reviewer | MEDIUM | a damaged record before a synced marker still rewrites the segment |
| 11-30 | #81 | 282c02b | Claude reviewer | — | clean; signed off |
| 11-30 | #40 | 28f5cd3 | Neon | LOW | log_truncate discards errors; Windows dir_make accepts a file; fix-forward |

## find
Mode: every PR. Deep hunt by Claude reviewer 3, 2026-11-30, finished: 3 HIGH (1 fixed by #112, 2 joins with the sweep helper) and 1 LOW; rights, lifecycle, on-disk index and correctness found clean.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | #130 (post-merge) | 7db363f | Claude reviewer 3 | MEDIUM | HIGHs fixed; new: a hub row that keeps changing livelocks a question (a job restarts for ever); every part's set held until its parent (64 MiB at 100k rows). The overshoot is accepted |
| 11-30 | #112 (post-merge) | 6347d27 | Claude reviewer 3 | HIGH | new: nested joins over a costly leaf take 32 s in one call at depth 3; pre-existing: index-only nested joins through And are exponential (12.8 s at depth 3); LOW: Match linear in the lexicon, in one turn. Fix-forward: find-joins |
| 11-30 | (deep hunt) | 185850d | Claude reviewer 3 | HIGH | an Or of Has over a long column freezes finder_run for 17 s to 12 min, sendable by any reader; fix: find-budget |

## host and pipe (links, udp, stun, candidates, interfaces)
Mode: every PR, after HIGHs.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-28 | #56 | 5c27a98 | Neon | MEDIUM | P56-1 forged or stale probe ACK; P56-2; P56-3 (analysis) |
| 11-30 | #64 | edd90a6 | Neon | HIGH | P64-1 stale v6_may leaks EUI-64; P64-2 dual-homed leak; P64-3; P64-4 |
| 11-30 | #65 | 66d16ae | Neon | HIGH | P65-1 hostile starvation; P65-2 tail-drop phase lock; P65-3 |
| 11-30 | #63 | 0cdba44 | Neon | — | clean (tests and clients); found the link-death bound, fixed by #69 |
| 11-30 | #64 | 153a4e2 | Neon | HIGH | P64-5 bind6 race leak (web); P64-6; P64-7 |
| 11-30 | #65 | f7ce361 | Neon | LOW | micro-Frame.Limit truncation; a test gap |
| 11-30 | #64 | 9114d0a | Neon | — | clean; signed off |
| 11-30 | #63 (post-merge) | fefc386 | Claude reviewer 3 | — | clean |
| 11-30 | #98 (post-merge) | aad8da0 | Claude reviewer 2 | LOW | 2–6× packets per exchange on lossless paths of 600 ms RTT or more; fix-forward. Also flagged: peer_heard address migration, to check |
| 11-30 | #89 (post-merge) | 2709440 | Claude reviewer 2 | MEDIUM | slow, lossy, live paths given up on far more often (17 of 120 runs, against 2 at #69); fix-forward |
| 11-30 | #80 | ae18349 | Neon + Claude reviewer 2 | LOW | Windows dir_durable("") lacks the "." mapping; folding in |
| 11-30 | #69 (post-merge) | 28b3173 | Claude reviewer + Claude reviewer 2 | MEDIUM | the !any reset: an idle slow-path link never goes quiet (F1); a path that slows keeps a stale srtt and probes every 8–130 ms (F2); LOW: withheld acks extend a dead link. Fix-forward: link-dead-fixes |
| 11-30 | #95 (post-merge) | a63a2c8 | Claude reviewer 3 | — | clean; the #90 repros now settle |
| 11-30 | #85 (post-merge) | 4c1158c | Claude reviewer 3 | — | clean; grids reproduced |
| 11-30 | #65 (post-merge) | 5dbcf76 | Neon 2 | LOW | l.burst cleared on non-stream packets; fix-forward |
| 11-30 | #56 | 54db335 | Neon | HIGH | P56-4 mid-path blackhole never narrows; P56-5 stale nonce replay; P56-6 |
| 11-30 | #118 (post-merge) | 6907882 | Claude reviewer | — | clean: exact parity with host; no redirect, no storm. Note: a replayed beacon aims about 25 hellos at a named address while a link is silent (zspd too) |
| 11-30 | #108 | 0816789 | Claude reviewer | — | clean; signed off. Old gap noted: wasm has no peer_silent re-knock |
| 11-30 | #108 | 9b5a8da | Claude reviewer | HIGH | `told` from a rewritten knock opens the link proven at a third party, uncapped; also stale told across handshakes |
| 11-30 | #117 (post-merge) | e79b84f | Neon 2 | — | clean (the LINK_GIVE_UP ±1 edge tested) |
| 11-30 | link-heard-by-send (WIP early read) | 7042865 | Neon | HIGH | last_sent anchor breaks the 14 s bound under trickle traffic; base+first fires a full RTT early; owed stuck across idle; ring stamps and the held-ack bound |
| 11-30 | #106 (post-merge) | 6347d27 | Neon | LOW | P106-1: a delayed confirm on .Waiting is taken as srtt with no bound (60 s+ leaves 7 probes, not 16); fix-forward. Also: 6 s cost could drop to 2 with adaptive spacing (experiment) |
| 11-30 | #56 | 451f847 | Neon | HIGH | P56-7 intermediate-size acks defeat BIG_LOST (never narrows on 1420 paths); P56-8 silent narrowing in bulk closes proven links on slow or stalled paths; 2 test gaps |

## nbio
Mode: every PR.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | #79 (post-merge) | 155fd11 | Neon 3 | — | clean |
| 11-30 | #44 (post-merge) | b2a4057 | Claude reviewer 3 | LOW | the inherit lint misses 14 ways to make an inheritable fd (none in shipped code); fix-forward after #33 |
| 11-30 | #101 (post-merge) | c11a1be | Claude reviewer | — | clean; a pre-existing LOW (a re-armed detached timeout fires at once) goes into the #68 fix-forward |
| 11-30 | #68 (post-merge) | f226db8 | Neon 3 | MEDIUM | Windows: a stale IOCP wait packet (0 ms wake, timer armed while idle); macOS: IDENT_TICK left armed while idle; an i64 overflow |
| 11-30 | #109 (post-merge) | 789577f | Neon 2 | — | clean: zero cost with timing off (no symbols, no calls); no stall with it on |
| 11-30 | #134 (post-merge) | 4962b3c | Neon 2 | — | clean: 25/25 on WING-PC plus 6 adversarial cases; revert check fails both tests |
| 11-30 | #82 (post-merge) | 65fb723 | Neon 2 | LOW | HIGH and MEDIUM fixed (WING-PC, plus 3 adversarial tests); LOW: _destroy's one non-waiting poll falsely declares stuck past a 64-entry batch or an APC; fix-forward |
| 11-30 | #82 | 403f6c5 | Neon 2 | HIGH | a zeroed TLS loop after a stuck release: spin, UAF, or corruption of a new loop; MEDIUM: false stuck |
| 11-30 | #57 | 9e3d96e | Claude reviewer | LOW | a handle used across loops hangs a release silently; fix-forward |
| 11-30 | #73 | 73111ae | Neon 3 | HIGH | sendfile with 1 SQ slot left double-enqueues splice_op (UAF); an unqueued removal leaks the pipe |
| 11-30 | #73 | cf7aa63 | Neon 3 | — | clean; signed off (5 HIGHs closed, revert-checked) |
| 11-30 | #73 | 2875e00 | Neon 3 | HIGH | sendfile removal leaks and spins; removal ignored mid-sendfile; unsubmitted close not voided; unqueued removals leak |

## wire codec (cross-implementation)
Mode: every PR.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | (differential) | d95ed26 | Claude reviewer 3 | MEDIUM | zsp wraps a 10-byte varint (2^64 reads as 0), so a text cell renders differently than in TS and Luau; LOW: TS decodes subjects and methods lossily; Python takes keys over 40 bytes; a nit: Python's varint length |
| 11-30 | (differential: JSON values) | 8dbee26 | Claude reviewer 3 | MEDIUM | find's json_walk is tolerant (duplicate keys, missing commas, trailing garbage, 01, +1), so find matches rows clients read differently. Fix: JSON.parse as the reference (sweep) |

## crypto and TLS (pipe/tls, Noise, AEAD)
Mode: every PR (Tier 3).

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | (deep hunt) | 90f2546 | Claude reviewer 3 | LOW | no security findings; LOW: a CertificateRequest is unanswered (optional-mTLS servers unreachable); a nit: handshake messages may span a key change; hardening: relay token compare not constant-time |

## web runtime (node.ts, worker, browser, timers) and TS client
Mode: every PR. Deep hunt by Claude reviewer 3 on 90f2546 (leadership excluded): finished; 1 HIGH (a failed log read taken as the end, logged under store); otherwise clean. #64's web half had HIGHs (P64-5, P64-6), counted under host and pipe.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | #133 | d50efcd | Neon | — | signed off (the PR 1 and PR 2 split accepted; a JSDoc nit) |
| 11-30 | #114 (design) | 50e8ed6 | Neon | — | signed off |
| 11-30 | #114 (design) | 06b0138 | Neon | HIGH | B1–B3 and G1–G3 fixed; new: B4 contending stuck on an aborted request; B5 the grace defeated by the {want} deferral, with repeated wants able to strand hidden tabs; 2 minors |
| 11-30 | #114 (design) | 85f95e0 | Neon | HIGH | B1 step-aside can leave the store with no leader (StoreLocked); B2 the want gate breaks after 3 s idle; B3 yield breaks Invariant 3, plus 4 worker traps; G1–G3 (bound unstated, client cost, doc errors). Invariants 1 and 2 hold |
| 11-30 | #36 | ba7cd6a | Neon 2 | HIGH | #govern reports done as plain Error after a background store failure; a follower ask hangs when its probe is evicted; a zombie Wire on redial in closed(); a stale hereLater across epochs; the fuzz hides hangs and fails falsely |
| 11-30 | #49 | b6a10c9 | Claude reviewer | LOW | queued jobs write after failure (folded in) |
| 11-30 | #48 | 8f31187 | Neon | HIGH | P48-1 refused writes leave phantoms in windows; P48-2 seq; P48-3 rights advertised |
| 11-30 | #48 | 45d7d5d | Neon | HIGH | P48-8 interleaved re-asks; P48-9 acked stamps turn unplace into prune |
| 11-30 | #48 | 44f85bd | Neon | — | signed off |
| 11-30 | #48 | e9b4361 | Neon | HIGH | P48-4 a re-ask never re-sends shown rows; P48-5 a refused seal stays; P48-6 Uncertain overwritten; P48-7 a re-fetch prunes an acked write |
| 11-30 | #128 (post-merge) | 2e4dcaf | Claude reviewer 3 | — | clean: the bound is still release + 5 s; the 90 s cap masks nothing of ours; cleanup is scoped to this checkout |
| 11-30 | #90 (post-merge) | a4e8a00 | Claude reviewer 3 | MEDIUM | Luau flushed() wedges when the pipe's close throws after the last ack; LOW: receive-path hang-ups unguarded. Fixed in #95 |
| 11-30 | #87 (post-merge) | cf2b2b7 | Claude reviewer 2 | — | clean; notes to the make-before-break follow-up |
| 11-30 | #83 (post-merge) | b65a100 | Neon 2 | LOW | wall-clock dialer deadlines after a clock step; a test gap |
| 11-30 | #97 | c39e506 | Neon 3 | HIGH | a standby's peek runs before frame validation (a signed cast causes OOB or a WASM trap, and false admission); an auto-pong kills the standby; backoff not pulled forward |
| 11-30 | #97 | 1b837a0 | Neon 3 | MEDIUM | dialer_answered's ready check still drops the standby for a returning device (cached roster); LOW: a MAX_ROSTER Roster plus a trailing Presence is Malformed on a standby |
| 11-30 | #97 | 4e26d18 | Neon 3 | — | clean; signed off |
| 11-30 | #66 (post-merge) | 688a82a | Neon 3 | HIGH | dial storm on an unchanged credential (a regression); two sessions to one relay during pong_wait break relayed calls and stall windows; duplicate uploads and echo; a missing kick; twin dialers. Fix-forward: credential-fixes |
| 11-30 | #31 (post-merge) | 40b721c | Neon 2 | MEDIUM | close() throwing with writes pending leaves a zombie that respawns the timer worker; LOW: timer order inverted across start-up and fallback; LOW: constructor share leak; LOW: dist/ race in the harness; the footprint is 5.1 MB, not 1. Fix-forward: own-timers-fixes |

## TS client
Mode: every PR. No audits since the takeover.

## Luau client and mirror
Mode: every PR.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | (deep hunt, round 1) | 114b244 | Claude reviewer | HIGH | Luau: a yielding connect races redials and close (orphan pipes, a swallowed Ack, a leaked live pipe); both clients: a write after close is silently accepted (MEDIUM); unbounded frame length, and Luau quadratic buffering (LOW–MEDIUM); a sent write given up on isn't called Uncertain (LOW). TS model test: 4,500 runs clean |
| 11-30 | (deep hunt, round 2a: calls and Flow) | fc86735 | Claude reviewer | HIGH | a 257th serve() wedges the client (a re-serve loop); a throwing handler leaves its caller waiting for ever (MEDIUM); a yielding Luau handler freezes the client (MEDIUM); calls around close(), double End, parity (LOW). Editors clean |
| 11-30 | #124 + #129 (post-merge) | d95ed26 | Claude reviewer | MEDIUM | all original findings fixed; new: a handler that yields or awaits before setting on_data and on_end silently loses early Data and End, which are credited (both clients) |
| 11-30 | (deep hunt, round 2b: mirror) | fc86735 | Claude reviewer | MEDIUM | a refused write, then an accepted one, makes the next write delete derived rows for good (divergence); emptied grows without bound (LOW); a throwing write leaks a garbage marker (LOW). 9,600 model seeds otherwise clean |

## relay and zspd
Mode: every PR. Deep hunt of the relay by Neon 3 started 2026-11-30 on 78bc3ae.

| Date | PR | Head | Reviewer | Highest | Findings |
|---|---|---|---|---|---|
| 11-30 | (deep hunt: zspd server) | d4d1795 | Claude reviewer 3 | MEDIUM | a failing accept spins at full CPU and floods the log; unbounded pre-session streams lock a relay shut (and chain into the read-fail HIGH); LOW: log injection from a status line; an empty --allow serves every space; --udp out of range. No crash-on-input; no traversal |
| 11-30 | #121 | 5c856e0 | Claude reviewer | — | clean; signed off (RSS during FAIL_WAIT 405 → 5 MiB; cap of 256 verified; ASan clean) |
| 11-30 | #111 (post-merge, 2nd look) | 2187efc | Neon 3 | HIGH | stream_fail holds about 16 MiB of pieces and a live session or dialer for FAIL_WAIT (no cap on failing; a relay black hole); MEDIUM: TLS decrypts while shut; MEDIUM: close_notify goes deaf, and a half-shut with no Close; LOW: ws_fault ordering. Fix-forward: ws-fail-fixes |
| 11-30 | #78 (post-merge) | a0b7db8 | Claude reviewer 3 | LOW | zspd echoes reserved or invalid close codes; fix-forward ws-close-codes |
| 11-30 | #67 | a8464d4 | Claude reviewer | LOW | test environment only: local workerd's one-time SQLite and R2 creation stalls; follow-up durable-warm |
| 11-30 | #93 | ef35ba8 | Claude reviewer | — | clean; signed off. A pre-existing note: a Close reason that isn't valid UTF-8 should get 1007; into the e2e fix-forward |
| 11-30 | #111 | 30e5096 | Claude reviewer | — | clean; signed off (hostile peers bounded at about 2.1 s). Notes: §5.1 masking not enforced (pre-existing); 1009 given before other faults; fix-forward ws-mask |

## Pending
- #36 pre-merge review (Tier 3): Neon 2.
- #63 audit of the fefc386 delta, and #69 post-merge audit: Claude reviewer.
