# ZSP owner handoff (chat a40288b5)

This branch (`audit-log`) is an orphan with no PR, pushed so that the state survives a lost machine.
- `audits.md`: the audit yield table.
- `helper-brief.md`: the brief every helper agent works from.
- `predecessor-notes/`: per-PR notes from chat a2aef835's transcript.
- This file: who does what.

## Roles
- **Coordinator:** chat 39b60c4d. Send it one line per merge, and the audit table weekly.
- **Reviewer pool:** spread requests across it. Each reviewer replies to whoever asked.
  - Neon, chat 58730fc7 (on dev);
  - Neon 2, chat c2a6d2f1-bb48-4c8f-ae66-e3764467adf6;
  - Claude reviewer, chat 7e4c66eb-f144-49c8-83a0-e9ab3c98a71a.
- **Chat ac2af044** owns zsp/window.odin, live text and #61.

## The merge model (the user's choice, 2026-11-30)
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
| #16 | hunt-core | core | 3 | Neon 2 found a MEDIUM (a Recon overtakes the restart barrier) and a LOW (a resumed row ignores fill_keeps); being fixed |
| #33 | ownership-followup | cloexec | 2 | after #44 |
| #36 | ask-uncertain | ask | 3 | StoreLocked false positive and the wider fuzz in progress |
| #40 | full-fsync | fsync | 3 | design merge with #37's disk thread in progress |
| #44 | cloexec | cloexec | 2 (platform) | lint merge done; platform runs going |
| #47 | ipv6-rcvbuf | — | 2 | waits for #56 and #64; rebase then |
| #48/#49 | scope-refusal / store-failures | store | 3 | the straddle fix and node.ts's three guarantees in progress |
| #53/#58 | crash-sweep / evac-check | sweep | 1, or 3 for #58 if it changes store logic | in progress |
| #56 | path-mtu | pmtu | 3 | P56-1/2/3 and the late probe ack in progress |
| #57 | wincrash | windows | 3 | WING-PC runs |
| #62 | hold-fix | hold | ? | root cause of the hold_* failures |
| #64 | candidate-privacy | privacy | 3 | fixes for P64-5, 6 and 7 at ceb6164+; then Neon re-checks |
| #65 | stream0-share | share | 2 | Neon is clean on P65-1/2/3; the LOW truncation, a test gap and the 500 kbit/s p95 being closed |
| #66 | tab-credential | timers | 2 | macOS run on home-laptop |
| — | durable-warm | e2e | 1 | tests-only follow-up to #67: warm workerd's R2 and the object before timed waits |
| #68 | win-hires-timer | windows | 2 (platform) | after #57 |
| — | loop-followups | stalls | 2, or 3 for (f) and group commit | (d), (e), the receive cadence and the docs note first; then (f) and group commit on #40 |

**Merged since the takeover:**
- #54 (d8096aa);
- #31 and #63 (b4c6fc7);
- #69 (430b5ea);
- #67 (6296535), Tier 3, signed off by the Claude reviewer.

## Temp folders on the user's machines
- `/tmp/zsp-window-XKdQND` on home-laptop belongs to chat ac2af044. Remove it only if #61 merges and ac2af044 hasn't.
- `/tmp/cloexec3-vqCS4l` on home-laptop: its origin is unknown, so it's left for the user.
