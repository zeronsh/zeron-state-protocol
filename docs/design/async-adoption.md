# Asynchronous roster adoption

Status: design, not built. Written for whoever implements it; line numbers are at main b7561f2.

## Why

Every roster change stalls a node's loop for as long as its disk takes to keep the roster: `node_take`
(zsp/node.odin:195) saves the keys and the roster through `Node_Host.keep` and `.roster`, each of them `save()`
(write, fsync, rename, directory sync; and for the roster `roster.old` the same first), and then makes a checkpoint at
once (`store_checkpoint`, three page and log syncs). All of it is on the loop, so nothing else a node does (acks,
packets, other spaces on a relay) happens meanwhile. Moving only the saves onto #37's disk thread was tried and
measured (branch saves-thread, bf802a9, since removed): the callback left the loop, but the checkpoint right after it
waited for the saves instead, and `node_take` took as long as before.

### Measured stall per roster change

`bench/rosters.py` (on this branch), against a zspd built with `-define:ZSP_BENCH=true -define:ZSP_TICKS=true` and a
one-off timer around `node_take` that prints `TAKE n= total_ms= max_ms=` to stderr (not committed; the implementation
should time it in ticks.odin instead): `zspd run` with a client writing 4 KiB rows at 1 MiB/s throughout, the time spent in
`node_take` measured around the call, and the loop's ticks (ZSP_TICKS). "single" is 20 `zspd scope` changes 200 ms
apart; "admit" is 20 devices admitted back to back by `zspd admit`; "revoke" is those 20 then revoked back to back.
Each change is its own command, so each is one `node_take`, one tick.

| platform | case | node_take mean | node_take worst | worst loop tick | ticks over 10 / 20 ms |
|---|---|---|---|---|---|
| Linux (cloud box, ext4, heavily loaded) | single | 5.3 ms | 16.5 ms | 17.0 ms | 1 / 0 |
| Linux | admit burst of 20 (0.31 s) | 12.4 ms | 64.5 ms | 64.7 ms | 9 / 3 |
| Linux | revoke burst of 20 (0.15 s) | 5.6 ms (42 takes) | 38.6 ms | 38.8 ms | 2 / 2 |
| macOS (home-laptop: M5 Max, APFS, F_FULLFSYNC), 2 runs | single | 35.2, 34.8 ms | 43.0, 37.1 ms | 43.2, 37.3 ms | 21 / 21, 21 / 21 |
| macOS | admit burst of 20 (1.0 s) | 34.2, 33.3 ms | 37.6, 36.7 ms | 37.8, 36.9 ms | 22 / 22 |
| macOS | revoke burst of 20 (0.94-0.97 s) | 34.4, 34.4 ms (42 takes) | 45.2, 47.5 ms | 45.3, 47.6 ms | 42 / 42 |
| Windows (WING-PC, NTFS; killed, so no ticks) | single | 5.0 ms | 5.8 ms | | |
| Windows | admit burst of 20 (0.75 s) | 5.3 ms | 10.0 ms | | |
| Windows | revoke burst of 20 (0.66 s) | 4.8 ms (42 takes) | 6.3 ms | | |

On macOS every roster change is a stall of 33-48 ms, about ten F_FULLFSYNCs at 3.5 ms each (the keys, `roster.old`
and the roster, each file and directory; then the checkpoint's syncs), whatever else the node is doing: the spread is
small because the drive's flush is the cost. Linux's numbers are lower and noisier, on a shared, loaded box. Windows'
are the lowest: its saves flush the file before and after the rename but sync no directory, and FlushFileBuffers on
WING-PC's drive is fast. (Windows' ticks are not said: the bench cannot stop a node politely there.)

No single change reaches 100 ms. Bursts do not chain within one tick either: each admin command waits for the node's
answer before the next, so a burst is back-to-back stalls, the loop free between them only for as long as a command
takes to connect again. But they nearly chain: on macOS an admit burst of 20 held the loop for 731-753 ms of the 1.0 s
it took, about three quarters of the time, and a revoke burst the same. On a relay that
serves many spaces the stalls add up across spaces instead: each space's roster change is its own `node_take`, on the
one loop, so N spaces whose rosters change at once (as an organisation re-keys, or a relay restarts and its peers pass
it the rosters it missed) stall it for about N times the per-change worst, serially. This is computed from the per-change numbers, not measured
on a relay: at the Linux worst of 64 ms, two spaces at once pass 100 ms; at macOS's 33-48 ms, three.

What async adoption removes is all of it but the in-memory work: parsing and checking the roster's signatures, the
sweep's plan, re-authorizing sessions. The saves' and checkpoint's syncs go to the disk thread.

The once-per-store `dir_make` (#40: a store's directory, made where none was, synced with its parent and every new
one above it) is on the loop too, at the first write or key save of a new space: 4.4-4.6 ms on macOS, worst 8.2-11.9 ms (20 stores, one and two levels new; 0.3-0.4 ms on
Linux), once in a store's life. It is not part of
this design, but the implementation can make it the thread's as one more save (see **The host**).

## What node_take does now

`node_take(n, r, passed)`, zsp/node.odin:195-296:

1. `roster_unwrap` (roster.odin:934) into `n.keys`: keys learnt, `keyring_clear` if no longer a member.
2. `n.roster = r`; `roster_sweep` plans what to forget; `keyring_forget` the keys the sweep no longer needs.
3. If `passed` (a peer's roster, signed elsewhere): sent on at once to every other greeted peer that is behind
   (232-239), before it is kept. Unchanged by this design: it is signed, and kept where it came from.
4. `host.keep(keyring_save(keys))`, `host.roster(roster.bytes)`: the saves (243-248).
5. `n.serial` (or `n.sweep.serial` while a lazy sweep runs) = the roster's serial; then the checkpoint at once
   unless `n.serial == n.serial_kept` or the store is lazy (255).
6. Every greeted, accepted session: `send_roster`; not-ready ones authorized if their promised serial is reached;
   ready ones `session_authorize`, `authors_renew`, `session_recompare`; then `interests_afresh`, `node_balance`,
   `rpc_roster_changed`, `reach_tell`, and the woken sessions' input (257-293).

Callers: `on_roster` from a peer (`passed`, session.odin:743), and `node_adopt` from an Open session (a local admin
change, session.odin:727), embedders (web/wasm `adopt_kept`, bench mains) and `node_resume` at start.

## The design: stage, keep, then switch

Rather than holding every path that reads `n.roster` or `n.keys` (there are dozens; see **What reads the roster**),
the node does not adopt a roster in memory until it is durable. A roster taken is **staged**: parsed, checked, its
keys unwrapped into a staged keyring, its saves asked of the host. `n.roster` and `n.keys` stay the last kept ones, so
everything the node says meanwhile, by whatever path, says only what is durable. When the host says the saves are
durable, the node **switches**: steps 2 and 5-6 above, as today, with the checkpoint begun (`store_checkpoint_start`),
not waited for.

### What node_take starts and what it holds

`node_take` becomes two halves:

- **`node_take` (stage).** Step 1 into `n.staged_keys` (a copy of the keyring: `roster_unwrap` on it), step 3 (the
  forward of a passed roster, unchanged), and the saves asked: `host.save(token, keys_bytes, roster_bytes)` (see **The
  host**). `n.staged` holds the roster, its keyring and the token. Returns at once. A roster staged while another is
  staged supersedes it: the newer is staged and saved, the older's switch is skipped (its saves are let finish: the
  newer's are after them on the same queue, and roster_keep never keeps an older one over a newer).
- **`node_saved(n, token, ok)` (switch),** called by the host at a settle, as `store_disk_synced` is. If `ok` and the
  token is the staged one's: `n.keys = staged_keys`, then steps 2, 5 and 6 as today, with `store_checkpoint_start`
  for the checkpoint. If not ok: `n.failed`, as a failed save is today; nothing of the staged roster went out.

What the stage holds, until the switch:

- **Every peer session whose peer has the staged roster** (`s.peer_serial` or `s.promised` > `n.roster.serial`):
  its input waits, as a not-ready session's does (`session_frame` taking only Hello/Roster/Error, session.odin:540).
  What that peer sends next may be sealed under keys the node has only staged, or count on rights it grants. Today a
  session that promised a later roster already waits for it (session.odin:672, 734); this extends the same wait to a
  ready session whose peer moved on, for the tens of ms a stage lasts. Lanes and calls of such a session wait too (its
  `ready` gate: lane.odin:86-108, rpc.odin:557-575). The test is per session, so peers still on the old roster go on.
- **The Open session that brought a local change** (`node_adopt` from a client, as `zspd`'s admin commands do): its
  answer, `send_scopes` (session.odin:703), waits for the switch. zspd's `announce` (zspd/main.odin:452-487) waits
  for that answer and then reads `roster` and `roster.old` from disk to say whether it was kept: it must not read
  before the save.
- **Nothing else.** Every other output reads `n.roster` and `n.keys`, which are the kept ones.

### What reads the roster or keys, and why each is safe staged

From an inventory of zsp/, find/ and host/ (file:line at bf802a9's zsp/, which main's matches):

| what goes out | where | reads | staged |
|---|---|---|---|
| Hello: the serial held | `send_hello` session.odin:602 | `n.roster.serial` | the kept serial: a peer is told only of what is durable |
| Roster frame | `send_roster` 685 | `n.roster.bytes`, `.serial` | the kept roster; the staged one only as a passed forward |
| Scopes, list keys, to clients | `send_scopes` 703 | `n.keys.scopes`, `list_key` | kept keys; new keys reach clients after the switch |
| admission, denial, `ready` | `session_authorize` 757, `session_settle_membership` 661, `session_fail` 380 | members, grants | judged by the kept roster; a newly admitted device is admitted at the switch |
| data served | `emit_cell` 2217, `on_recon` 1817, `on_want` 2068, `on_watch` 921, `roots_send` 847, `outbox_send` node.odin:862, `node_fetches` 2743 | `session_rights`, keyring, `cell_open` | by the kept rights and keys |
| authors, presence | `authors_tell` 2171, `authors_renew` 2185, `reach_tell` rpc.odin:742 | members, subjects | kept |
| cells sealed here | `cell_seal` keys.odin:148 via `on_cells` 2335, `node_write` node.odin:620, `text_tidy`, `sweep_step` node.odin:529 | latest epoch key, author index, signer | sealed under kept keys only: nothing goes out under a key that could be lost |
| live text, typing | `on_live` 2552 (`live_seal` 2627), `typing_give` 2915 | keyring, author index | kept |
| interests, balance | `interest_send` node.odin:806, `interests_afresh` 747, `node_balance` session.odin:3085 | rights, serial | kept |
| calls | `on_call` rpc.odin:125, `node_call` 300, `rpc_roster_changed` 633 | rights, subjects | kept; calls a revocation ends, ended at the switch |
| questions | find/live.odin:323, column.odin:106/144, hot.odin:169/195, index.odin:1445 | rights, keys, members | kept |
| acks | `pump` session.odin:3265 | `n.synced` | unchanged: gated on syncs; cells refused under the kept roster are refused as today |
| relay dials | `dialers_refresh` host/stream.odin:574 | `n.roster.relays` | at the switch (host's `node_saved` path) |
| UDP admission | `admitted` host/links.odin:443, `peers_admitted` 451 | members | kept roster; new devices' links once switched |

So the hold is not one per path: staging makes every path read the kept roster, and the per-session input wait keeps
the node from being asked things only the staged roster could answer.

### Lazy stores, remote stores, already-kept serials

- **Lazy and remote stores** (relays with object storage, `store_lazy`, lazy.odin:43) have no keys (`node_init`
  forbids it: node.odin:113) and no checkpoint at once today. They save only the roster. Staging applies the same:
  the roster save asked, the switch at `node_saved`. `n.sweep.serial` and the lazy sweep (lazy.odin:372) start at the
  switch, as `n.serial` does now.
- **Already-kept serials** (`n.serial == n.serial_kept`, as at `node_resume`, where the header already says the
  roster's serial): no save is needed if the roster and keys files already hold it. `node_resume` runs before
  `node.host` is set (host.odin:157-163), so there is nothing to save: it switches synchronously, as now.
- **Hosts that save synchronously** (web/wasm's OPFS store, relay/wasm, tests): `host.save` returns `.Kept`, and
  `node_take` switches at once, as today. web/wasm's `adopt_kept` (web/wasm/node.odin:393) depends on the roster
  being kept before the call returns, which a synchronous host still gives.

### Failure

- A save that fails (`node_saved(..., ok = false)`): `n.failed`, the host reports it and stops, as now. Nothing of
  the staged roster went out, but a passed forward, which is the peer's, kept where it came from. The keys learnt
  are lost, as they are today if their save fails.
- A crash (process or power) while staged: the roster and keys may or may not be on disk. If they are not, the next
  start resumes from the kept ones, and no peer was told of the staged roster by this node, nor sent anything under
  its keys: the peer that passed it passes it again. If they are, the next start resumes from them (`node_resume`),
  and the checkpoint's serial is behind, which resume already handles (the sweep is redone).
- The checkpoint after the switch, begun and not waited for, fails the store if it fails, as any checkpoint does.
  Nothing new depends on it being durable: acks wait for log syncs, and the trees' serial is caught up at the next
  start if lost.

### The host

- `Node_Host` gains `save: proc(data: rawptr, token: u64, keys, roster: []byte) -> Save` with `Save :: enum {Kept,
  Asked, Failed}`, replacing `keep` and `roster` (a host may keep those two as a synchronous `save`).
- host/: the saves go to the disk thread, on the space's saves queue, in order, as saves-thread built (bf802a9:
  `disk_save_ask`, a `Disk_File` with `saves`, `disk_do` running `save` / `roster_keep`, the answers by token, a failed
  save failing the queue and the disk). Its store syncs need not wait for the saves any more (saves-thread made them,
  so that acks could not pass them; with staging nothing counts on the staged roster before its switch). At the
  settle, `disk_collect` hands each answer to `node_saved`, then `dialers_refresh`.
- The once-per-store `dir_make` can go the same way: the store's directory made by the save that first needs it, on
  the thread, and the store's first log or page sync waiting for that save (the store's sync queue already waits on
  its saves queue in saves-thread's design). The directory lock (`dir_hold`) would then be taken by the thread too,
  before anything is written there, and its result handed back at the settle.

## Test plan

1. **zsp unit tests** (zsp/, a test host whose saves are asked and answered by the test):
   - a roster taken from a peer is forwarded at once and not adopted: `n.roster.serial` unchanged, no session sent
     anything new (Roster, Scopes, admission, Watch, sealed cell) until `node_saved`; after it, exactly what today's
     `node_take` sends;
   - a session whose peer has the staged roster reads nothing until the switch; one whose peer is behind goes on;
   - a local change from an Open session is answered only after the switch;
   - two rosters staged in turn: only the newer is switched to; a save failure fails the node and nothing staged went
     out.
2. **The host power sim** (host/disk_power_test.odin), with the saves on the thread again: a peer session (or a
   recorder standing in for one) that notes every frame the node sends. A crash, or a power cut, at any point after
   a roster is staged: in the image, every roster serial any peer was told of, and every key any sealed cell or list
   key sent used, is in the kept `roster` and `keys`. "A crash after a message that uses unsaved keys" is the case
   this catches: today it cannot happen because the save is synchronous; staged, it cannot because nothing goes out
   under staged keys.
3. **The zsp sim** (`./x sim`): the sim's host given asynchronous saves answered at random later settles, and
   crashes between ask and answer; its invariants (convergence, rights) must hold, plus: no device ever holds a
   roster or key that the device it came from does not hold after its restart.
4. **End-to-end** (tests/end_to_end.py): test_permissions, test_roster_kept_beside_a_running_node,
   test_busy_node_takes_change, test_peer_keeps_no_older_roster, test_change_waits_for_the_space,
   test_appointed_keep_their_rights; and zspd's `announce` reading `roster` after the answer.
5. **Stall bench**: the rosters bench above, before and after, on Linux, macOS and Windows; `node_take` should fall to
   the in-memory work, and the worst tick in an admit burst with it.
