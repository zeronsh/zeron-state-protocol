# ZSP owner handoff (chat a40288b5)

This branch (`audit-log`) is an orphan with no PR, pushed so that the state survives a lost machine.
- `audits.md`: the audit yield table.
- `helper-brief.md`: the brief every helper agent works from.
- `predecessor-notes/`: per-PR notes from chat a2aef835's transcript.
- This file: who does what.



## FINAL SUMMARY of the close-out (2026-12-01, ~07:45Z; owner chat a40288b5)

**Merged on 2026-12-01: 64 PRs, #115 to #196** (`gh pr list --state merged --search "merged:>=2026-12-01"`). One of them, #160, was reverted by #195. main is ce2d6c7.
- **Criticals:**
  - identity files never remade over unreadable ones: #138, #145, #153 (WING-PC sharing-violation check passed);
  - relay pre-auth memory: #140;
  - web/wasm hardening: #154;
  - read-fail plus storage HIGH 2 and 3: #189;
  - core HIGH 2: #158;
  - HIGH 2b/2c, the signed-scope mitigations: #166;
  - HIGH 3: #165 and #168;
  - HIGH 4: #183;
  - HIGH 5: #139;
  - storage HIGH 1: #172;
  - narrowed HIGH 1: #167.
- **Networking and relay:** #141, #147, #148, #149, #151, #156, #169.
- **Storage MEDIUMs and LOWs:** #174, #177, #180, #181.
- **Core MEDIUMs and LOWs:** #137, #142, #143, #155, #157, #159, #173, #176.
- **Codec:** #190 (varints over 2^64, Live.offset, UTF-8 refused on write and tolerated on read).
- **find:** #185, #186, #188, #191.
- **Mirror:** #125, #126.
- **Web:** #170.
- **Test and CI hygiene, for main red:**
  - #132, #144, #146, #162, #163, #164, #171, #175, #179, #182, #192, #193, #194;
  - #196 (a sweep of every bare wall-clock bound in the tests);
  - plus #178 and #187 (regressions taken from reviewers' probes).
- **Docs:** #150, #152, #184 (docs/backlog.md).

**In docs/backlog.md:**
- two open HIGHs: 2a (closed-epoch-bounds design) and the rest of core HIGH 1;
- #160's nbio MEDIUMs, being re-landed;
- writes-off-loop, mono-deadlines, #56/#47 (closed unmerged), #70 (closed unmerged), and tab PR 2;
- the LOWs;
- every branch kept, with what it holds.

**Update ~08:05Z:**
- batch/nbio-160 (run 46594603556) is green on Linux and macOS. Its only Windows red is web-tabs' tab_credential, the same failure as main at 46d4e10 (#160 reverted), so it isn't #160's. Neon 3 is opening the re-land PR.
- tab_credential on Windows is intermittent: it passed at 02cd9ed and d70e15f. Neon (58730fc7) is root-causing it. The suspect is the known LOW (a stale standby waits up to 15 s on a newer setCredential), stacked with the redial after a relay restart. Root cause first, never a wider bound.

**Update ~08:30Z:** #160's re-land merged as #197 (e61e0f3). Claude reviewer 3 signed off the `_exec` reset proof, and its CI run is green on macOS and Linux. Its follow-ups are in docs/backlog.md (#198), which also moves main to 0d61ed0. What remains: Neon's root cause for tab_credential on Windows, and a main commit green on all three OSes. The rest of the in-flight list below is done.

**Update ~09:50Z, main's CI after the queue drained:**

| commit | Linux | macOS | Windows |
|---|---|---|---|
| 46d4e10 (#195, #160 reverted) | ok | ok | tab_credential |
| ebeb9e2 (#196 sweep) to ce2d6c7 | ok | ok | loop_fires_a_timeout_in_the_tick_that_waits_for_it |
| e61e0f3 (#197, #160 re-landed) | ok | ok | the same, plus tab_credential and end_to_end's test_relay_unbounded |
| 0d61ed0 | ok | loop_fires_thousands_of_timeouts_on_time | the same |

Every OS has been green on some commit, but no single commit yet on all three.
- **Fixed:** #199 (5a944a5). The Windows red since #196 was a test bug: a 1 s limit armed before five rounds that #196's control threads now make longer, then removed after it had fired, which tripped nbio remove's assert. The limit is now a minute, as the loop's other such waits are.
- **Being root-caused:** tab_credential on Windows, by Neon (58730fc7). It's intermittent, and seen with and without #160.
- **One-offs, to watch:**
  - test_relay_unbounded on Windows: the local relay emulator died mid-test (undici `fetch failed … other side closed`).
  - loop_fires_thousands_of_timeouts_on_time on macOS: a 26 ms median against a control's 8 ms. 'Put off for others' reads 0 s, so queued_for_cores likely measures nothing on macOS. If it recurs, measure the loop thread's own wait there.
  - inherit.host_hands_a_child_nothing on Linux at 1a79c1b: "the node's UDP port … is held by the child". This touches descriptor inheritance, so if it recurs, treat it as possibly real, not a flake.
- **Next:** report to the coordinator (39b60c4d) when one commit at or after 5a944a5 is green on all three.

**Still in flight at the time of writing:**
- #160's re-land by Neon 3: it fixes a real kqueue bug (`_exec` not resetting `op._impl`). Branch batch/nbio-160 is in CI run 46594603556. The PR opens once its macOS job is green; Claude reviewer 3 gives it a quick read, then it merges.

**main on the three OSes:** no single main commit has finished green on all three yet. macOS and Windows jobs queue for hours. Every red seen today has a cause, and a fix that has merged:
- **Linux:** green at d70e15f, 02cd9ed and 46d4e10.
  - Earlier reds: temp-left before #161, the power sim before #171, curl 618 before #182, selftest before #192.
- **Windows:** green at d70e15f and 02cd9ed.
  - Earlier reds: temp-left before #193.
  - One tab_credential timeout (`not in time: one set as the old expires is presented`, a 20 s wait after a relay restart) at 46d4e10, the #160 revert. That revert does touch Windows nbio, so watch the next Windows runs. If it recurs, look at the revert first.
- **macOS:** no green run yet.
  - Reds before #194 (Chrome's singleton socket outside TMPDIR) and #195 (#160's tests).
  - The first commit with both is 46d4e10; its run and the later ones are queued.
- **Next step:** whoever reads this, report to the coordinator (39b60c4d) once one main commit is green on all three.

**Cleanup done:**
- 180 merged branches deleted: each one's tip matched what its PR merged, or was superseded by merged work.
- 30 kept, listed in docs/backlog.md.
- All local worktrees removed, except audit-log. Uncommitted helper diffs are saved in notes/leftover-diffs/.
- On dev: an orphaned test Chrome (about 4 h, its parent gone) stopped, and /tmp's zsp-*, Chromium and Chrome leftovers removed. zsp-slots is the slot tool's state, and is kept.
- On WING-PC: 681 zsp-* folders and files removed from %TEMP%. scoped_dir* left alone: other Chrome-based apps make them too.
- home-laptop: offline, not cleaned.

**Decisions made on the coordinator's behalf:** see the DECISIONS section below.
- #190: refuse UTF-8 on write, tolerate on read.
- #183: a peer's code-0 fault is taken as Lost.
- #189: segment 0 made durable before segment 1, so a lost tree can be told from a power cut.
- #160: reverted under the red-main rule, and re-landed from a batch/** branch.
- **Held for the user:** a hard UTF-8 cut-over, if ever wanted, needs a format version bump. Nothing else.

**Agents:**
- Gemini: Neon (58730fc7), Neon 2 (c2a6d2f1) and Neon 3 (f4b9d909), plus the codec, find, clock and 2b/2c fixers. All are done except Neon 3, on the #160 re-land.
- Claude: reviewer 3 (bda6db37) is standing by. The Claude helpers have finished or were stopped.

## STATUS 2026-12-01 ~05:45Z (newest first; this block supersedes older lines below where they disagree)
- **Merged since 04:00Z (main c1c3bab):**
  - #169 relay storage and revocation; #165 Synced bounds; #167 narrowed live freshness;
  - #173 hibernate .Read; #175 made_up_rosters as work counts; #176 Unwatch and flush bounds;
  - #174, #177 and #181: storage MEDIUMs 4–8; #180 LOW 8 ring rollback;
  - #159 Error edges; #160 nbio (WING-PC host 137/137 merged with main); #161 Chrome temp (temp-left);
  - #168 HIGH 3 want-bounds, with the TASKS_MAX fix; #158 core HIGH 2 (adopt);
  - #178 the SQLITE_FULL model in relay_storage.mjs; #179 worker.ts sleep made a wait; #182 CI curl retries (GitHub release downloads answered 618).
- **Open, in flight:**
  - #172, storage HIGH 1 (R2 extents): fixed at 7fa26b9 for Neon 3's hold (a straddling ROLLED mark); Neon 3 re-checking.
  - #183, HIGH 4 (rpc-bound): HELD by Claude reviewer 3 on a MEDIUM. A host's call_fault(.Cancelled), or an older node's multi-byte fault, now fails the whole peer session as Malformed. Neon is fixing it (map at the local end, an unknown one-byte code from a peer becomes Lost); reviewer 3 confirms the delta.
  - #166, HIGH 2b/2c: the 2b/2c fixer (2c8beaab) is rebasing and must show the fixes for Neon 2's 2 HIGHs (same-author in .Signed; bundle_has only .Piece); then Neon 2 re-checks.
  - read-fail branch, storage HIGH 2/3 and read-fail PR 1: Neon 2 is finishing it, Tier 3.
  - #125/#126: Neon is running their web tests merged with main.
  - Gemini codec (d76cd361) and find (b81bdec7) fixers: their harnesses crashed at ~02:56Z and were restarted at ~05:10Z.
- **Claude helpers are gone** (killed with exit 137 at the ~04:00Z restart; ci is out until Dec 6). Unowned, so backlog:
  - the wall-clock sweep (WIP on branch wall-clock-sweep-wip);
  - mono-deadlines (5d9b831);
  - tab PR 2;
  - writes-off-loop (9758a86);
  - #56/#47 path MTU;
  - #70's rest.
- **Main CI:** no full green yet. The macOS and Windows jobs have been queued for over an hour (runner backlog). Every Linux failure seen since 04:00Z is explained:
  - temp-left before #161;
  - the power sim before #171;
  - curl 618 before #182.
  The first commits with all the fixes are c5fe115 and c1c3bab; their runs are queued.
- **Rules reminders:** a fixer ran `gh run rerun` and was told it's not allowed. Reviewers don't push; the owner rebases when the merge is mechanical.
- **Notes:** notes/relay_storage_full_model.mjs (folded in by #178) and notes/web_store_resurrect.ts (reviewer 3's probe; backlog: make it a store_cases regression).

## DECISIONS made on the coordinator's behalf (close-out, after usage ran low)
- **#190, UTF-8 in subjects, `as` and names: refuse on write, tolerate on read** (2026-12-01 ~06:40Z).
  - Neon 3 found that refusing non-UTF-8 in roster_parse and cell_open would brick any existing space with a legacy member subject, and make old and new nodes diverge on cells with legacy `as`.
  - Decision: nodes refuse to create non-UTF-8 (roster_sign, session_accept, node_write, cell_seal, call method names). Readers accept legacy bytes in signed rosters and cells as opaque. Clients decode roster- and cell-derived strings non-fatally (U+FFFD), and stay fatal only where the node validates on every path.
  - Reasoning: this is safe whether or not such data exists in the field, so it needs no deployment knowledge from the user. Bricking is unrecoverable, while tolerating costs only a replacement character on display.
  - Revisit (user's call) if a hard cut-over is ever wanted; that needs a roster format or protocol version bump.
- **#183: a peer's fault code 0 is read as Lost, not Cancel.** A node can't tell an old host's deliberate cancel from a bad 0, and Lost ("may have happened") is the honest reading. Claude reviewer 3 agreed.
- **#172's test fix:** made by the owner, not the author, after checking production can't write during replay (frame_step and unit_step wait on replaying).
- **Earlier decisions** (2a design doc, #167 narrowed, the #165 counts, #168 TASKS_MAX, burst loss, #104, twins) are recorded in the CLOSE-OUT section below.

## IF CLAUDE STOPS (prepared 2026-12-01 ~03:45Z): hand-over to the Gemini agents
HANDOFF.md is the source of truth, and the CLOSE-OUT section below has each item's branch, head and state. Rules:
- Test-first. Tier 3 needs a pre-merge review by a Gemini agent that didn't write it. Tier 1–2 merge when local tests pass.
- `gh pr merge <n> --rebase`, then check origin/main.
- If main is red, fix it within the hour or revert.
- No one's email or personal details anywhere.

By area (agent: items):
- **Neon 3, networking (f4b9d909):**
  - #140 relay pre-auth: finish the reserve regressions (geometric growth clamped to `most`; no up-front reserve on the header), branch relay-preauth;
  - #156 (rebase), #160 (needs a WING-PC run), PR C (relay storage and revocation), PR D (web/wasm MEDIUMs 6–7);
  - main-red, review_handshaking_bounded on Windows: if it's not a test-rule change, revert #141's per-address part.
- **Neon 2, storage (c2a6d2f1):**
  - its HIGH 1 (R2 Get_Log absent) and MEDIUMs 4–7;
  - read-fail PR 1 plus storage HIGH 2 and HIGH 3 (branch read-fail, the hold helper's; open it if it's not open);
  - #158 HIGH 2 rework (the torn rollback across node_switch: move session_authorize outside the bringing session's mark), branch core-hunt-adopt;
  - review the 2b/2c fixer's PRs.
- **Neon, core (58730fc7):**
  - #165 HIGH 3 (with Claude reviewer 3; if it isn't signed off, Neon 2 reviews);
  - core MEDIUM 6 and 7, and LOW 8;
  - review the clock fixer's PR.
- **Gemini fixers:**
  - **clock (01a963dc):** core HIGH 1;
  - **2b/2c (2c8beaab):** the signed-scope mitigations;
  - **codec (d76cd361):** codec-agree;
  - **find (b81bdec7):** the hub livelock, sets per part, JSON, Match.
- **Not Gemini, safe to leave in backlog if no one picks them up:**
  - #56 then #47 (path MTU; Tier 3);
  - tab-leadership PR 2 and redial-on-leader (branch redial-on-leader);
  - #70's rest (branch ci-fast at 34bf1cd, not pushed if Claude stopped);
  - HIGH 4 (branch rpc-bound, timers helper);
  - #159 MEDIUM 7 (merges on green);
  - #125 and #126 (merge once their scale runs passed);
  - mono-deadlines (branch).
- **Held for the user:** none so far. 2a (backdating in closed epochs) is decided as a design doc, docs/design/closed-epoch-bounds.md.

## CLOSE-OUT (the coordinator, 2026-12-01): known open findings, triaged
No new hunts, and no post-merge audits for Tier 2; Tier 3 keeps its pre-merge review. HIGH: fix tonight. MEDIUM: fix if under about an hour each, otherwise docs/backlog.md. LOW: docs/backlog.md.

**Who has what (2026-12-01, close-out; helpers are in-session agents of chat a40288b5; branches on origin):**
- Critical:
  - #138 device-secret: MERGED (e65265b), signed off by Claude reviewer 3; the Windows sharing-violation run on WING-PC is pending (hold helper).
  - The relay pre-auth memory plus the DO drain: #140 MERGED (835e62a), signed off by Neon 3 (real relay.wasm, 16 strangers: 24 MiB, against 132 MiB before). e2e helper: remove WING-PC %TEMP%\zsp-e2e-1998 at cleanup. HIGH 3 (stream hang): #147 MERGED (85963a0). Relay #5 (signal rights): #151 MERGED (718c140). LOW, for backlog: #147's drop-at-once can cut a graceful close's tail beyond 64 KiB on a slow link (no repro). zspd-dos plus its 3 LOWs: #141 MERGED (5800174). #132 MERGED. TLS fixes are finished on branch tls-cert-request with no PR; they're in docs/backlog.md and need a Tier 3 review. All e2e helper.
  - web/wasm #1–#5: #154 MERGED (c350745). redial-on-leader plus compile-once: #170 MERGED (9485c28; hand-over p50 roughly halved, WING-PC idle 112 to 59 ms). Next: tab PR 2 (Tier 3): ask helper. Then redial-on-leader (branch, Tier 2) and tab PR 2: ask helper.
- Identity files: web #145 MERGED; native #153 MERGED (6504d2f; recovery docs in the README and docs/web.md); still to do: the WING-PC sharing-violation check for #138 and #153. Then read-fail PR 1 plus storage HIGH 2 and HIGH 3 (on branch read-fail, its full run on the priority slot; HIGH 2 narrowed: a first header torn with the log from 0 still opens). Then read-fail (branch read-fail, WIP 4bfe188), plus Neon 2's storage HIGH 2 and HIGH 3: hold helper.
- #115 MERGED (6588bbc) after a mechanical rebase; zsp 329, the e2e roster tests and sim 1000 pass. HIGH 2 is #158: Neon 2 confirmed the earlier fixes; one MEDIUM (on_roster still authorizes inside the step, losing calls_held on an undo; skip when took). adopt helper. MEDIUM 7 is #159 (7d31129, Tier 2, merges on green). HIGH 2 is done on core-hunt-adopt (64b068f; re-judge plus isolation, both tested), and MEDIUM 7 on error-edges (ccb6ae4); both open as PRs after #115: adopt helper.
- HIGH 3, plus #123's MEDIUM and LOW: #168 HELD by Claude reviewer 3 (HIGH: the TASKS_MAX backstop counts the device's own outbox, so more than 131K offline rows never sync). DECISION (owner): count only tasks peer frames queued. stalls helper fixing. #76 CLOSED (worse than main in a clean A/B). (f) writes-off-loop goes to docs/backlog.md: branch writes-off-loop at 9758a86 (option a; ordering proofs in host/disk_queue.odin, 5 tests). Left: re-bench, 40 ASan runs, Windows and macOS, then a Tier 3 PR. The alternative with an 8 MiB limit was measured and rejected (the table is in the stalls helper's report, also to put in backlog).
- #125 (f905a21) and #126 (49b3de9) are rebased, with their scale runs rerunning: core helper. HIGH 5 plus LOW 8's session parts: #139 MERGED (28beca8), signed off by Neon 2. Its LOW (s.said_names unbounded) is being capped if trivial, otherwise it goes to backlog.
- #137 MERGED (c963fe0). #143 (MEDIUM 6) MERGED (ceb859a). #142 MERGED. #132 MERGED.
- Main green: timer tests fail on CI runners under load (upstream run on b91e489: ubuntu thousands-of-timeouts, Windows cross-thread 200 ms → 294 ms). windows helper: root-cause with a control measurement, never by loosening a bound.
- timers helper: HIGH 4 (rpc-bound, being tested), mono-deadlines (rerunning), codec-agree (fixes uncommitted in /home/user/wt/codec).
- Waiting for capacity (the cloexec helper is out until Dec 6):
  - #137 (TS half and docs left) and HIGH 4 (flow bounds, the rpc LOWs, #135's LOWs);
  - mono-deadlines (5d9b831, PR to open) and codec-agree: timers;
  - #56 then #47: pmtu;
  - the find MEDIUMs, JSON and Match: sweep;
  - #70 with selftest-all: ci;
  - Neon 3 relay #5 (signals across scopes);
  - the burst-loss rerun (default: keep SPEC, close link-heard-by-send): lan.
- If Claude capacity fails, Gemini Neons fix by area: storage for Neon 2, networking for Neon 3, core for Neon. Tier 3 is reviewed by a different Neon.

**Final sweep results:**
- Claude reviewer 3 (web runtime, clients, find), on b91e489: no new findings. Ran mirror_model.ts at 400 seeds, text.ts at 3000, mirror_model.luau at 600, worker.ts seeds 1–80, and the find sim at 2000 seeds.

- Neon 2 (storage, on b91e489):
  - HIGH 1: R2 log extent absent or 'range' errors cached as 0 bytes, so evac deletes cells. Neon 2 fixing.
  - HIGH 2: both tree headers bad opens as a new store (roster rollback, pages overwritten). hold helper.
  - HIGH 3: os.exists masks EACCES and EIO in host/disk. hold helper.
  - MEDIUM 4 (web store crash windows) and MEDIUM 7 (short writes): Neon 2.
  - MEDIUM 5 (segfault on a corrupt tree) and MEDIUM 6 (mutations after failed): hold helper, if each is under an hour.
  - LOW 8 (fd leaks): Neon 2.

- Neon 3 (networking, on b91e489):
  - HIGH 1: #148 MERGED (86d0eeb). HIGH 2: #149 MERGED (42df0bb). The lan helper is done (worktrees /home/user/wt/lan-pc and lan-ps are to remove at cleanup).
  - Burst loss: closed by #150 (docs; SPEC's bound kept; branch link-heard-by-send at 9fff000 kept for reference).
  - HIGH 3: inbound streams hang under backpressure on Close or revocation. e2e helper.
  - MEDIUM 4 and 5 (Ack and stream commit before validation): lan helper.
  - MEDIUM 6–9 and LOW 10–11 (nbio): #160 (ef8895d), waiting on the windows helper's WING-PC run. MEDIUM 4 and 5 (pipe): #156 MERGED (fc19ffc). Relay MEDIUM 6 and 7: #169 (6aec028, Tier 3), with Claude reviewer 3. Relay MEDIUM 8: already covered by #135. web/wasm MEDIUM 6 and 7: closed by 755f025 and c350745; LOW to backlog: a stale standby with an older credential waits up to 15 s on a newer setCredential.

**Scope rule (the coordinator):** Claude helpers do HIGHs and Tier 3 only, and stop when theirs merge. MEDIUMs go to Gemini:
- Neon 2: storage MEDIUMs 4–7, LOW 8, and HIGH 1.
- Neon 3: networking and nbio MEDIUMs 4–9, its #116 MEDIUM, relay MEDIUMs 6–8, and web/wasm MEDIUMs 6–7.
- Gemini codec-agree, chat d76cd361-e3f5-4959-b034-78532e6c88b8: briefed.
- Gemini find, chat b81bdec7-b4bb-4dc0-98df-3c6fd98a0908: briefed on the hub livelock, sets per part, JSON, then Match.

LOWs go to docs/backlog.md.

- Neon (core, on b91e489):
  - HIGH 1: the global clock is poisoned by +LEAP cells. #167 HELD by Neon (5 HIGH: scope_clocks lost on restart; OWN_MARK poisons replay; pre-#167 stores; per-cell refusal diverges; node_take's global ended; 1 MEDIUM). DECISION (owner): narrow #167 to live freshness against n.now only, reverting the clock-bounding and refusal parts. The rest of HIGH 1 (cross-scope clock advance, the lagging-peer kick) is an OPEN HIGH in backlog, designed with closed-epoch-bounds (both are about trusting stamped time). Reasoning: a sound fix touches durability (replay and checkpoint) and convergence (refused cells never retried); it can't land safely tonight.
  - HIGH 2a/b/c: Signed-scope backdating by revoked writers (Grave wipes, empty Bundles erase others' Pieces, a revoked Vouch impersonates). Decided (the coordinator): 2b and 2c mitigations tonight: #166 (68068b1), with Neon 2 (Tier 3). 2a and the general rule: docs/design/closed-epoch-bounds.md from tomorrow, the first open HIGH in backlog. The rule must evaluate identically on every replica (signed into the revoking roster), never local arrival time.
  - HIGH 3: peer_full Synced narrows client windows.
  - HIGH 4: text_piece is missing the open-piece guard (divergence).
  - HIGH 5: roster fork, cell_reopen uses the wrong roster (deletes own cells).
  - MEDIUM 6 (session_load keeps revoked watches), MEDIUM 7 (Unwatch flushes unwindowed), LOW 8 (store_end rollback leaves r.gone), LOW 9 (cell_lawful's minimum length).
  - Neon fixing 3, 4, 5, 6, 7, 8 and 9. HIGH 5 and LOW 9: #155 MERGED (c64bbd6). HIGH 4: #157 MERGED (617ed53). HIGH 3: #165 HELD by Claude reviewer 3: a MEDIUM (one silent full peer keeps a limited window open; apply the widest confirmed span on each report) and a LOW (counts shrunk to the floor). DECISION (owner): with no relay, take counts only from .Write holders, by max; read-only peers' counts are ignored; a relay's win. Next from Neon: MEDIUM 6 and 7, then LOW 8.

**FIXED by #171 (55d04c1; the sim saved random bytes as keys; seeds 0–199 pass): the power sim at seed 0, "the space's keys, not being sound, could not be read … the space does not open".** Likely #153. hold helper: either a non-atomic keys save under the sim's disk model, or #153 rejecting a state a power cut legitimately leaves. If it isn't fixed within the hour, revert #153's space_open keys check.

**MAIN RED (ff37482 run 46563565516):** MERGED fixes #146 (timer controls), #162 (handshaking test on Windows), #163 (console control), #164 (selftest-all). Open: #161 (Chrome temp, ci helper) and made_up_rosters (windows helper).
- Windows console_signals_stop_then_end: windows helper.
- review_handshaking_bounded on Windows (after #141): e2e helper; revert that part of #141 if it's not a test-rule change within the hour.
- host temp-left (Chrome files): #161 (chrome-tmp, its CI failing), taken over by the ci helper.
- loop_times… cross-thread: #146 (control-based timer tests) merges on its Linux run.
- macOS zsp.made_up_rosters_cost_little (2.19 s against a bare 2 s): windows helper, converting it to work counts. Then one PR sweeping every bare wall-clock bound in the tests.
- A zspd test failure was taken for the zspd build: FIXED by #164 (210be4f, selftest-all).

**CI:** #144 MERGED (ff37482). Main's commits each run to the end (a group per sha); PRs run on Linux only; pushes only of main and batch/**. selftest-all and the rest of #70: ci helper.

**CRITICAL / HIGH (fixing tonight):**
- device_secret replaces device.key on a read failure: FIXED by #138.
- FIXED by #145 and #153: the other identity files, as tabled by the hold helper on main b91e489:
  - HIGH: an unreadable keyring starts empty, and the next keep renames over it (all keys lost); an unreadable roster runs with none, or roster_keep skips the serial compare (an older roster can undo revocations); web Store slots both corrupt or short give a NEW device secret.
  - MEDIUM: the zspd token is made again over an unreadable one; an unreadable relay file starts silently without its relay.
  - LOW: messages in zspd amend and read_space.
- A failed log read or listing taken for the end: branch read-fail (WIP 4bfe188).
- Neon 2 core hunt: HIGH 2 (lazy rollback keeps a revoked peer); HIGH 3 (Want/Recon amplification, task floods; with #123 audit's MEDIUM, s.queued per queue never cleared); HIGH 4 (flow output growth, call churn); HIGH 5 FIXED by #139.
- Neon 3 relay hunt: #1 pre-auth memory exhaustion (s.input up to 4 MiB before Hello; DO sockets uncapped; #unkeep per fetch); #4 the DO's #drain uncapped per turn, and on_signal flushes unwindowed; #5 signals forwarded across disjoint scopes with no .Call right.
- Neon web/wasm hunt: #1 unbounded WS frames and unchecked export lengths (an OOM trap kills the node); #2 re-entrancy use-after-free in conn_flush and conn_push, and packet()'s message clobber; #3 unguarded host imports kill the node; #4 packet() never updates node.now (a .Clock partition after 15 min idle); #5 no HANDSHAKE_WAIT, and pings before admission.

**MEDIUM:**
- codec: a 10-byte varint wraps (codec-agree).
- zspd: an accept spin on EMFILE, and pre-session streams uncapped (zspd-dos).
- find: the changing-hub livelock and sets held per part (#130 audit); JSON strictness against JSON.parse.
- Neon 2 MEDIUM 6 (on_took): FIXED by #143 (ceb859a, ac2af044); an over-count is clamped to what's in flight, a deliberate choice and MEDIUM 7 (Error edges).
- The early-data hold for answered calls: #137, partly done.
- Neon 3's #116 audit: macOS IDENT_TICK delete in overflow.
- Neon web/wasm #6 (conn_heard before auth drops the standby) and #7 (the standby has no timeout).
- Neon 3 relay #6 (storage.js SQLITE_FULL in #log_cut; a non-atomic #log_write), #7 (revocation linger in relayed links and unready sessions), #8 (presence duplicates per session).

**LOW (to docs/backlog.md):**
- TLS: CertificateRequest, key-change spanning, the relay token compare.
- zspd: log injection, an empty --allow, --udp range.
- The TS subject UTF-8, and the Python key and varint limits.
- #106 beacon replay.
- #116's Windows TIMER_SLACK.
- #123's fill_index rebuild.
- Neon web/wasm #8 and #9 (perf).
- Neon 3 relay #9 (parity).
- #135's reach_tell and presence_send costs.
- Neon 2 LOW 8.
- find Match is one turn (in the finish list).
- Test hygiene: host.loop_fires_thousands_of_timeouts_on_time fails at load 20+ (64–75 ms late) and passes alone. Make it load-tolerant, or run it in a serial step.

## Roles
- **Coordinator:** chat 39b60c4d. Send it one line per merge, and the audit table weekly.
- **Reviewer pool:** spread requests across it. Each reviewer replies to whoever asked.
  - Neon, chat 58730fc7 (on dev);
  - Neon 2, chat c2a6d2f1-bb48-4c8f-ae66-e3764467adf6;
  - Claude reviewer, chat 7e4c66eb-f144-49c8-83a0-e9ab3c98a71a;
  - Neon 3, chat f4b9d909-6744-4531-a585-f24c129bb772 (on dev);
  - Claude reviewer 3, chat bda6db37-7c5c-464f-ac61-fa010cf7610f (it replaced Claude reviewer 2, 3045f7ce, which was archived after losing its sign-in).
- **Review queues (updated 11:00 UTC):**
  - Neon: #56's next head; link-heard-by-send once fixed; tab PR 2.
  - Neon 2: hunt done (5 HIGH); next: HIGH 1's PR (pre-merge), then HIGH 3 and HIGH 5 reviews.
  - Claude reviewer: audits of the client-fix PRs and of #125 and #126 as they merge.
  - Neon 3: the relay deep hunt; timer-audit (post-merge) takes priority when it lands.
  - Claude reviewer 2 (still active): free; will audit #82.
  - Claude reviewer 3: the mirror JSON differential; read-fail when it's up; #104's next head and the find-joins audit take priority.

## The merge model (the user's choice, 2026-11-30)
- **Ready means merged (the coordinator, 2026-11-30):** sweep `gh pr list` every time you act, and merge any PR that's ready; don't wait for a helper's report.
- `gh pr merge --rebase` as soon as a PR's own tests pass locally. Platform code also needs runs on WING-PC or home-laptop, through the
  suite lock described in helper-brief.md.
- Tier 3 (wire format; crypto, keys, rosters or rights; on-disk format or durability) needs one pool reviewer's sign-off before merging.
- Other product PRs get a post-merge audit. PRs of only tests, CI, docs or x get none.
- A red main is top priority: fix it forward, or revert, within the hour.

## PRs and helpers (updated as things move)
"Helper" is the in-session agent name in chat a40288b5.

| PR | Branch | Helper | Tier | State |
|---|---|---|---|---|
| — | ci-fast | ci | 1 | being written: CI split into parallel jobs, caches, selftest only on change |
| — | early-data + flow-bounds | cloexec | 2 | the #129 audit MEDIUM (early Data and End held until callbacks are set); HIGH 4; the rpc LOWs |
| — | handover-cost | ask | 2/3 | the coordinator: find why hand-over grows with store size (a phase breakdown at 2k/20k/100k, Linux and WING-PC); make store open lazy or incremental before tuning TENURE; coordinate with read-fail |
| — | tab-leadership PR 2 | ask | 3 | after handover-cost; brings follower holderVisible, holder cleared on {left}, and the timestamps |
| #47 | ipv6-rcvbuf | — | 2 | waits for #56 and #64; rebase then |
| — | identity-files | hold | 3 | after device-secret: the same rule for the keyring, roster, address and token file, relay secrets, volume-node identity and OPFS keys; a table first |
| — | device-secret | hold | 3 | URGENT: device_secret replaces device.key on any read failure (EACCES, EIO, a Windows CreateFileW failure); a new secret only on Not_Exist, created exclusively; Claude reviewer 3 reviews it |
| — | read-fail | hold | 3 | TOP: PR 1 = the log fix plus its sim mode. Then the "error taken as absent" audit across every backend (native Disk, OPFS store and volume, volume-node/sqlite, the DO's storage.js, remote.odin R2, roster/keys/address loads (keys first), find pages); table first, then PRs by backend |
| — | (remote byte loss) | hold | 3? | seed 70200021, paused for read-fail |
| — | converge-revealed | core | 3 | 892af39: revealed cells named in the outbox; measuring outbox growth before review |
| — | mirror-fixes | core | 2 | mirror hunt: a refused-then-accepted write deletes derived rows for good (MEDIUM); emptied growth; garbage leak |
| #56 | path-mtu | pmtu | 3 | Neon HOLD at 451f847: P56-7, P56-8, 2 test gaps; being fixed; then #47 |
| — | link-heard-by-send | lan | 2 (+ Neon pre-merge) | Neon's early read: 4 bugs (2 skew the grid); fix, rerun the grid, then the coordinator picks the bound |
| — | (burst fix) | share | 2 | #65's audit LOW: l.burst cleared on non-stream packets |
| — | credential-fixes 2 | timers | 2 (+3 for the echo rule) | #66 audit findings 2–5; the dial storm is fixed in #83 (merged) |
| — | ring-overflow | windows | 2 | measure Linux ring overflow under heavy load |
| — | find-live | sweep | 2 | #130 audit MEDIUMs: the changing-hub livelock, sets held per part; then find JSON strict (JSON.parse reference); then resumable Match; then sweep-cache |
| — | (Linux timer leads) | windows | 2 | a cross-thread timeout early or late; ring overflow delays timeouts 0.7 s |
| — | mono-clock | timers | 2 | Node.mono for TYPING_MS, RETAIN_SAVE, window samples, browser.ts and relay deadlines |
| — | codec-agree | timers | 3 | after mono-clock: varint tenth byte, 2^53 in cell bodies, UTF-8 subjects and methods, Python key and varint limits, vectors |
| #115 | adopt-stage-1 | adopt | 3 | SIGNED OFF by Neon at a760eaa; merges when its full checks are green |
| — | test-tmp-clean | e2e | 1 | 7a230b5: fixes written; full test and selftest to run |
| — | zspd-dos | e2e | 2 (+ review) | after tmp-clean: an accept spin on EMFILE; a pre-session cap per address with a descriptor reserve; log injection; --allow and --udp |
| — | tls-fixes | e2e | 3 | after zspd-dos: answer a CertificateRequest; refuse messages spanning a key change; constant-time relay token |
| #66 | tab-credential | timers | 2 | macOS run on home-laptop |
| — | durable-warm | e2e | 1 | tests-only follow-up to #67: warm workerd's R2 and the object before timed waits |
| #76/#77 | loop-e / loop-recv | stalls | 2 | being re-measured for a quiet-round loss doubt |
| — | writes-off-loop | stalls | 3 | (a) chosen: a hybrid writer thread plus inline fast path, 1 MiB limit (memory ≤ main + 1 MiB, CPU level, stalls never worse than main); zero-copy was moot |

**Merged since the takeover:**
- #54 (d8096aa);
- #31 and #63 (b4c6fc7);
- #69 (430b5ea);
- #67 (6296535), Tier 3, signed off by the Claude reviewer;
- #65 (aeae280); post-merge audit of the f7ce361..5dbcf76 delta: Neon 2;
- #64 (7ea4eff), Tier 3, signed off by Neon;
- #66 (29275de); post-merge audit: Neon;
- #75 (018b317), the fix-forward for #31's audit; post-merge audit: Neon 2;
- #53 (0cd2826);
- #71 (52719da), docs;
- #78 (227474a); post-merge audit: Claude reviewer 2;
- #62 (hold-fix) and #49 (store-failures), Tier 3, signed off by the Claude reviewer;
- #84 (a7a40e5): main's Windows vet fix, by the owner;
- #83 (06776a6): #66's dial storm;
- #36 (ea1b6f2), Tier 3, signed off by Neon 2;
- #87 (922d8f3): #66 audit findings 2, 4 and 5;
- #86 (bae54b1): a test waits on failures counted, not seconds;
- #90 (00765e9): the fix-forward for #75's audit;
- #89 (bb0eb44): #69's audit fix-forward;
- #85 (6cbfe2f): control frames packed into the head stream packet;
- #44 (b2a4057): close-on-exec everywhere;
- #95 (eefa430): the fix-forward for #90's audit;
- #92 (f6228bf): the power sim checks keys saves;
- #98 (8f269e2): slow lossy links are kept within the 14 s bound;
- #103 (6f613cb): the power sim's guard for async adoption (tests);
- #105 (eec38cb): main's selftest expected list;
- #91 (1d19ef2), Tier 3, signed off by Claude reviewer 3 (also fixed the stale-Recon MEDIUM from #16's review);
- #101 (e351333): cross-thread timeout deadlines, ring-full flushing, kqueue (Tier 2 by the coordinator); audit: Claude reviewer;
- #102 (82ad1e7): the async-adoption design, approved by Neon;
- #80 (97228dd), Tier 3, signed off by Neon and, for Windows, by Claude reviewer 2;
- #88 (99dc711), THE CONVERGENCE FIX, Tier 3, signed off by the Claude reviewer;
- #48 (c79ca2a), Tier 3, signed off by Neon after five rounds; the owner did the last rebase (one line in Session_Mark);
- #96 (185850d): the async-adoption design doc and bench/rosters.py; Neon reviews the design before any code;
- #81 (42e072f), Tier 3, signed off by the Claude reviewer;
- #68 (b7561f2): high-resolution timers on Windows and NOTE_CRITICAL on macOS; post-merge audit: Neon 3;
- #72: the local relay is warmed before the timed waits, and one_way's proxy counts only WebSockets;
- #40 (0e13a56), Tier 3, signed off by Neon; rebased by the owner, with one power-sim conflict;
- #16 (b4f30f0), Tier 3, signed off by Neon 2;
- #57 (670fb41), Tier 3, signed off by the Claude reviewer;
- #58 (63ee77e), Tier 3, signed off by Claude reviewer 2;
- #93 (ca3dba5), Tier 3 (wire), signed off by the Claude reviewer;
- #82 (65fb723), Tier 2, merged by the coordinator's go; post-merge audit: Neon 2;
- #111 (2187efc), Tier 3 (wire), signed off by the Claude reviewer;
- #109 (789577f): the ticks fix and the multi-space relay bench; post-merge audit: Neon 2;
- #112 (c7a3d56): find-budget; post-merge audit: Claude reviewer 3;
- #106 (6347d27): link-probe-cost; post-merge audit: Neon;
- #113 (ed765cc): web-tabs expects #48's Uncertain (main's red test), by the owner;
- #97 (d7f5bf1), Tier 3, signed off by Neon 3; WING-PC web suites to follow after the merge;
- #110 (77ed10a): the inherit lint covers E1–E14 and OBJ_INHERIT (lint only);
- #73 (72e74f2), Tier 3, signed off by Neon 3;
- #117 (e79b84f): P106-1; post-merge audit: Neon 2;
- #108 (114b244), Tier 3, signed off by the Claude reviewer;
- #33 (fc86735): nbio is our own at nbio/, with PATCHES.md and repros; the owner verified the exact diff;
- #100 (03b7ddc): tasks_compact; post-merge audit: Claude reviewer 3;
- #118 (6907882): web peer_silent re-knock parity; post-merge audit: the Claude reviewer;
- #119 (78bc3ae): SPEC, why probes go no closer than 0.25 s (docs);
- #122 (90f2546): main's selftest expects web-renew, by the owner;
- #121 (86a005d), Tier 3 (wire), signed off by the Claude reviewer: #111's fix-forward plus §5.1 masking;
- #128 (2e4dcaf): tab tests hold to the browser's real bound, with a 90 s outer cap (option 3; tests only);
- #114 (bfc689d): the tab-leadership design, signed off by Neon after three rounds;
- #104 (d4d1795), Tier 3, signed off by Claude reviewer 3; SPEC §13: a relay's key names one store;
- #130 (7db363f): find joins bounded per turn (the #112 audit HIGHs); post-merge audit: Claude reviewer 3;
- #127 (2b27c1b): words_renewed test at any DEAD (tests);
- #131 (dc8e13f): the live-text echo guard test plus a SPEC line;
- #133 (8dbee26), Tier 3, signed off by Neon: tab-leadership PR 1 (visibility plumbing, hand-over bench);
- #116 (44c2247): timer-audit (the #68 findings, #101's LOW, the Windows timer hangs); post-merge audit: Neon 3;
- #134 (4962b3c): the #82 audit LOW (release-stuck poll); post-merge audit: Neon 2;
- #120 (f346257): the Luau dial epoch (client hunt HIGH); post-merge audit: the Claude reviewer;
- #123 (db1fa5b): O(1) task compaction (#100's audit LOW);
- #136 (6a8e9c2): hand-over cost by phase (docs): flat with store size; PR 2 redials on the new leader and compiles once;
- #135: presence-bounds (Neon 2 HIGH 1, the presence crash), Tier 3, signed off by Neon 2; sim 1000 pending at merge.
- #124 (5a2f1fa) and #129 (d95ed26): client hunt batches 1 and 2 (write after close, MAX_FRAME, Uncertain; serve cap, handlers, calls around close); post-merge audit: the Claude reviewer.

## Open items, deferred but not dropped
- **Asynchronous roster adoption, PR 2 note (Claude reviewer 3):** when host saves move off the loop, no acknowledgement of a cell lawful only under the staged roster may go out before that roster is kept; otherwise the old roster at the next start would sweep it.
- **Asynchronous roster adoption (zsp, Tier 3): SCHEDULED, 2026-11-30.** The burst and multi-space numbers met the trigger, and it's being built by the "adopt" helper from the design doc. Today a roster change holds the loop for its saves and immediate checkpoint: 15–36 ms max on Linux. The design goes in docs/design/async-adoption.md (branch adopt-async-design), with macOS F_FULLFSYNC and Windows measurements, bursts, and a relay serving many spaces. **Scheduled at once** if any worst case passes about 100 ms per change, or a burst chains past that (the coordinator, 2026-11-30).
- **The joined-vs-named relay address:** decided, no change (the owner, 2026-11-30). Either admitted address serves the device equally, and retrying the joined address would add idle dials. Written up in #72's body.
- **Tab hand-over under load: option 2 SCHEDULED (2026-11-30); design #114 merged; PR 1 in progress.** The idle measurement met the rule: hidden-leader write-ack p95 at 6–17× and live text at 21×. Option 1 is dropped, as Chrome stops a closing tab's worker within about 1 ms of pagehide. A closed leader's renderer is starved by Chrome under CPU load, so the next tab waits about 5–10 s for the store. **Decision rule** (the coordinator): if, with the leader in a hidden tab in real Chrome under all-core load, the visible tab's p95 write-ack, live-text or window-open latency is more than 2× the visible-leader case, or anything stalls over 1 s, option 2 (leadership follows visibility) is scheduled as Tier 3 with a design review first. Otherwise it stays open here. A SharedWorker can't stand in, since OPFS sync handles need a dedicated worker.

## Temp folders on the user's machines
- **home-laptop went offline about 02:42Z, holding /tmp/zsp-suite.lock (owner ac2af044).** The COORDINATOR clears the stale lock and ac2af044's temp folder when it's back (result9.txt's numbers go to the re-land's backlog entry). Until then, no helper waits on home-laptop: macOS coverage comes from main's CI macOS job, and platform-specific macOS changes wait for it.
- `/tmp/zsp-window-XKdQND` on home-laptop belongs to chat ac2af044. Remove it only if #61 merges and ac2af044 hasn't.
- `/tmp/cloexec3-vqCS4l` on home-laptop: its origin is unknown, so it's left for the user.
