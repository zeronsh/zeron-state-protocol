# Asynchronous roster adoption

Status: design, revised after review (Neon's HOLD: B1-B4 and the gaps it named), not built. Written for whoever
implements it; line numbers are at main 8f269e2.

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
Linux), once in a store's life. It is not part of this design: moving it to the thread races `file_disk_make`'s
`dir_hold` (see **Not in this design**).


## What node_take does now

`node_take(n, r, passed)`, zsp/node.odin:195-295:

1. `roster_unwrap` (roster.odin:934) into `n.keys`: keys learnt, `keyring_clear` if no longer a member.
2. `n.roster = r`; `roster_sweep` plans what to forget; `keyring_forget` the keys the sweep no longer needs; `n.clock`
   moved past the end of every right and key that has ended (213-224).
3. If `passed` (a peer's roster, signed elsewhere): sent on at once to every other greeted, accepted peer that is
   behind (232-239), before it is kept here. This is #54's latency fix: a chain of nodes each saving before passing
   it on took over 10 s on slow Windows disks.
4. `host.keep(keyring_save(keys))`, then `host.roster(roster.bytes)` (243-248), each a `save()` on the loop.
5. `n.serial` (or `n.sweep.serial` while a lazy sweep runs) = the roster's serial; then the checkpoint at once
   unless `n.serial == n.serial_kept` or the store is lazy (249-255).
6. Every greeted, accepted session: `send_roster`; not-ready ones authorized if their promised serial is reached;
   ready ones `session_authorize`, `authors_renew`, `session_recompare`; then `interests_afresh`, `node_balance`,
   `rpc_roster_changed`, `reach_tell`, and the woken sessions' input (256-293).

Callers: `on_roster` from a peer (`passed`, session.odin:743), and `node_adopt` from an Open session (a local
client's change, session.odin:727), embedders (web/wasm `adopt_kept`, node.odin:389; bench mains), and
`node_resume` at start.

## The invariant

> **A signed roster may be forwarded before it is durable here, provided this device acts on nothing that depends on
> it until it is durable.**

"Acts on" means: commits or sends anything judged by the roster's members, grants or relays; seals, opens or hands
out anything under its keys; tells anyone, peer or local client, that this device holds it, except by the forward
itself. Everything below either keeps that or follows from it.

## The design: stage, keep, then switch

The node does not adopt a roster in memory until it is durable. A roster taken is **staged**: parsed, checked, its
keys unwrapped into a staged keyring, and its saves asked of the host. `n.roster` and `n.keys` stay the last kept ones,
so every path that reads them, and there are dozens (see **What reads the roster or keys**), reads only what is
durable. When the host says the saves are durable, the node **switches**: it does steps 2, 5 and 6 as today, with the
checkpoint begun (`store_checkpoint_start`) and not waited for.

### Staging

`node_take` becomes two halves.

- **`node_take` (stage)** does:
  - step 1 into `n.staged.keys`, a keyring unwrapped from the newest keys this node has: the staged ones if a stage
    is under way, else `n.keys`. `n.keys` is not touched.
  - step 3, the forward of a passed roster, unchanged: sent as it was received, and setting each forwarded session's
    `peer_serial` to the staged serial (as `send_roster` does), which holds that session (see **Holds**).
  - the saves asked: `host.save(token, roster_bytes, keys_bytes)` (see **The host**).

  `n.staged` holds the roster, its keyring and the token, and `node_take` returns at once.
- **`node_saved(n, token, ok)` (switch)** is called by the host at a settle, as `store_disk_synced` is.
  - If `ok`, and the token is the staged one's: `n.keys.before = n.keys.scopes` (the kept keys, which the sweep
    reopens cells under), `n.keys.scopes = n.staged.keys.scopes`, and `n.keys.root` is the staged one. Then steps 2, 5
    and 6, the clock move among them, with `store_checkpoint_start` for the checkpoint. Then the held sessions are
    woken (see **Waking**).
  - If not ok: `n.failed`, as a failed save is today. Nothing that depends on the staged roster went out (see
    **Failure**).
- **A newer roster while one is staged supersedes it.** If R2 is staged and R3 comes, R3 is unwrapped onto a clone
  of R2's staged keys, so that what R2 taught is not unlearnt because R3 garbles it (roster.odin:963). It is
  forwarded if passed, its saves are asked after R2's on the same queue, and R2's staged state is let go of. R2's
  saves are let finish: R3's come after them, and `roster_keep` never keeps an older roster over a newer. Only R3 is
  switched to. At its switch, `before` is still the kept R1 keys, since what is held here was sealed under R1's keys
  or earlier, never under R2's. Keys only R2 gave are lost with R2, as when R3 does not follow from it (node.odin:322).
- **"Newer" is against the newest this node has.** That is `max(n.roster.serial, n.staged.serial)`: in
  `node_adopt` (node.odin:175), in `on_roster`'s test (session.odin:737), in the forward's test, and as the roster
  `roster_parse` is given as `held` (the charter need not be proven twice). The same roster coming back, as a relay
  echoing it, or zspd's `announce` asking again (zspd/main.odin:470), is not staged twice. "The same" is judged by
  its bytes, `string(bytes) == string(n.staged.bytes)`, not by its serial: `roster_claims` reads the serial without
  checking a signature. A forged roster, or a fork, with the staged serial is not the staged one. It is parsed and
  checked as any is, and refused as not newer, without stalling the session or keeping `send_roster` from it as
  though its peer held the staged one. But it still sets the
  bringing session's `peer_serial` (on_roster sets it now only within `serial > n.roster.serial`, 737-742), and a
  local client that brought it waits like the first.

### Holds

What the stage holds, until the switch:

- **H1. A peer session whose peer has the staged roster takes nothing in.** That is any `.Peer` or `.Calls` session
  with `n.staged` set and `max(s.peer_serial, s.promised) > n.roster.serial`, ready or not. What it sends next may be
  sealed under keys this node has only staged, or count on rights only the staged roster grants. `session_held(s)`
  says so, and every way input is taken checks it rather than `s.ready`, which is left as it is:
  - `session_input` (session.odin:403): checked before each frame, in the loop, not once at entry. The frame that
    brought the roster is taken, and what follows it in the same read is held, since it may depend on it.
  - `lanes_take` (session.odin:462; lane.odin:273), `session_lane_input` (lane.odin:169, which takes frames where
    they lie at 186 when the session is ready) and `lane_take` (lane.odin:217).
  - `lane_heard_done` (lane.odin:309), which takes what is left on a lane the other end has ended as cut short
    unless `!s.ready || s.busy`: held, it waits too (`|| session_held(s)`). Else a held session's one-shot call,
    buffered with its Fin, is dropped as cut short, and the call lost.
  - `session_datagram` (session.odin:2538): a live frame that came by the lossy way is taken only when
    `s.ready && !session_held(s)`. Else a peer over UDP could have live text taken while its stream is held. A
    datagram held is dropped, as any live frame may be.

  A held frame **stalls**, as a frame a lazy store has not yet fetched does (lazy.odin:237): it stays in `s.input`,
  or the lane's input, and is taken at the switch. It is never refused. session.odin:540, which refuses a not-ready
  session's other frames as `.Denied`, is reached only once the frame is no longer held. Without this, a peer C on
  R2 that greets this node while R2 is staged is ready at its end (this node's hello says R1, which C is past), sends
  its frames after R2, and would be refused here.

  Held input is capped as a stall is, at MAX_STALLED for the session's own stream and MAX_LANE_HELD across its lanes,
  and the session fails as `.Failed` past that. The cap is a backstop: the host stops feeding a held session. (Took
  frames count bytes as they come, session.odin:409, so zsp's own send window does not bound it.)
  - **A stream.** `stream_readable` (host/stream.odin:159) leaves its `0 ..< 16` receive loop as soon as the session
    is held, and its receive is not armed again until the session is woken, so TCP's window holds the peer.
  - **A link.** Today there is no way to stop reading a `pipe.Link`: `link_input` (pipe/udp.odin:1222-1232) always
    credits the peer's window (`stream_consumed`) and hands the bytes on (`on_stream`), and one UDP socket serves
    every link (host/links.odin:402), so the socket cannot be left unread. PR 2 adds `pipe.link_hold(l, held)`.
    While held, `stream_deliver` keeps what comes by `stream_hold` without `stream_consumed`: coalesced into one
    piece per stream, `in_limit` and `in_max` frozen, so the peer's window is not given back and it stops.
    Acknowledgements and pings go on, so the link stays alive. `link_hold(l, false)` delivers what was kept and
    credits it.
- **H2. A local client that brought the staged roster is told nothing until the switch.** That is an `.Open` session
  with `s.wait_serial > n.roster.serial`, where `wait_serial` is set to the serial of a roster the client brought
  that is newer than the kept one and was staged, or is the staged one again, byte for byte. Both its input and its output are
  held. Holding the input alone is not enough (B1):
  - zspd's `speak` (zspd/main.odin:498) sends Hello and the Roster in one message, and returns on the first Roster
    frame it is answered with.
  - `on_hello` → `session_settle_membership` → `session_authorize` → `send_scopes` (session.odin:703) queues one
    before `on_roster` runs.
  - `announce` (468) then reads `roster` and `roster.old` from disk (`taken`, 480) to say whether the change was made.

  Today that works only because `node_take` blocks within the same read. So for an H2 session, `session_output` and
  `session_queued` say nothing at all, not even what was queued before, until the switch. Its Scopes answer then
  follows what it was queued behind, as today. A roster the node rejects at once (unsound, older, or not sound
  against the kept one) sets no `wait_serial`, and is answered at once, as today.
- **H3. Nothing new is said to a session whose rights the staged roster narrows.** A peer's grants under the staged
  roster are fewer than under the kept one, or, for a local client, this device's are. What it is sent is held at a
  mark: what was queued when the hold began, an absolute count, as `session_produced` counts. The mark is taken
  after the forward, so that R2 itself, sent to that peer by the forward, goes. Then:
  - `session_output` and `session_queued` (session.odin:495, 507) both give nothing past the mark, and
    `session_output` does not run `pump` for it. Its lanes' output is held.
  - Nothing that could carry what the peer may no longer have is put past the mark meanwhile, for at the switch it
    would go to a peer still connected but no longer allowed it. `pump` does not run. `send_live` is skipped: it sends
    through `s.datagram` (session.odin:2531), which bypasses `s.out` altogether. A call's output in a scope the
    staged roster narrows for it is kept off `s.out`, as calls said before the session was ready are kept in
    `calls_held` (rpc.odin:557), and goes at the switch only if the switched roster still allows it
    (`rpc_roster_changed` ends it if not).
  - What is put past the mark is only what carries no scope's content: Roster frames, Signal frames passed on by a
    relay (sealed end to end), Presence, Error.

  Without it:
  - a forwarder would go on serving a peer it already knows is revoked, for as long as its save takes;
  - a local change revoking a peer would, at its originator, serve that peer until it is kept.

  Neither happens today, where the take is in one tick. Withholding depends on nothing being durable: it only
  delays.
- **Nothing else.** Every other output reads `n.roster` and `n.keys`, which are the kept ones.

**What it costs.** With a forward, every greeted peer of that space has the staged roster (it was just sent to the
others), so all of the space's peer input waits for the save: tens of ms on macOS, a few on Linux and Windows. Its
local clients go on, as do other spaces, and the loop is free throughout, which is what this design is for. A local
change holds only the client that made it, and H3's sessions. The forward still goes at once, so a chain of nodes
passes a roster at network speed (#54), each switching at its own save.

### Waking

At the switch, before steps 2-6 are done for them, every held session is noted by id. After step 6, each not busy
and not closing is given `session_input(s, nil)` and `lanes_take`. That covers ready and not-ready sessions alike: a
not-ready one whose `promised` is now reached is authorized in step 6, as today. Its output is let go: H2's whole, and
H3's past its mark. The host is told to arm its reads again (`host.woken`, or the host's settle seeing
`session_held` false). The ids are taken because taking one session's input may say anything, a roster included, as
today's `woken` (node.odin:256-293).

`on_roster`'s tail, which judges the session that brought the roster (session.odin:745-751: `node_member`, then
`send_roster`, then `session_authorize` for a not-ready session), is skipped while the roster it brought is staged.
That judgement belongs to the roster it brought, and is done at the switch, in step 6. Run under the kept roster, a
fresh device (kept serial 0) would refuse its relay as `.Denied` (it is not yet a member), and a not-ready peer would
be judged by R1 (B2(2)).

### What reads the roster or keys, and why each is safe staged

From an inventory of zsp/, find/, host/, web/ and relay/ (file:line at 8f269e2):

| what goes out | where | reads | staged |
|---|---|---|---|
| Hello: the serial held | `send_hello` session.odin:602 | `n.roster.serial` | the kept serial: a peer is told only of what is durable |
| Roster frame | `send_roster` 685 | `n.roster.bytes`, `.serial` | the kept roster; the staged one only as a passed forward |
| Scopes, list keys, to clients | `send_scopes` 703 | `n.keys.scopes`, `list_key` | kept keys; H2 holds the client that brought the change |
| admission, denial, `ready` | `session_authorize` 757, `session_settle_membership` 661, `session_fail` 380, on_roster's tail 745-751 | members, grants | judged by the kept roster; the tail is skipped while staged and done at the switch |
| data served | `emit_cell`, `on_recon`, `on_want`, `on_watch`, `roots_send`, `outbox_send`, `node_fetches` 2743 | `session_rights`, keyring, `cell_open` | by the kept rights and keys; H3 for those narrowed |
| authors, presence | `authors_tell`, `authors_renew`, `reach_tell` rpc.odin | members, subjects | kept |
| cells sealed here | `cell_seal` keys.odin:148 via `on_cells`, `node_write` node.odin:620, `text_tidy`, `sweep_step` | latest epoch key, author index, signer | sealed under kept keys only: nothing goes out under a key that could be lost |
| live text, typing | `on_live` (`live_seal`), `typing_give` | keyring, author index | kept |
| interests, balance | `interest_send`, `interests_afresh`, `node_balance` session.odin:3085 | rights, serial | kept |
| calls | `on_call`, `node_call` rpc.odin:300, `rpc_roster_changed` | rights, subjects | kept; ended at the switch; call frames on a held session are held input |
| signals | `on_signal` session.odin:2980; the member test at 3016 | members | from a device only the staged roster admits: dropped, as today from a non-member; it signals again |
| questions | find/live.odin:323, column.odin:106/144, hot.odin:169/195, index.odin:1445 | rights, keys, members | kept |
| the find index's roster serial | find/index.odin:162, 197, 1336, 1341, 1350 | `n.roster.serial` | the kept serial: rebuilt at the switch |
| acks | `pump` | `n.synced` | unchanged: gated on syncs |
| the clock past ended rights | node.odin:213-224 | `n.roster` scopes, grants | moved at the switch, with the roster |
| hibernation | `session_save` hibernate.odin:8 | the session's state | refuses while the node has a stage or the session is held (it would wake with neither) |
| relay dials | `dialers_refresh` host/stream.odin, called from the roster save (host.odin:190) | `n.roster.relays` | at the switch |
| UDP admission | `admitted`, `peers_admitted` host/links.odin, refreshed at 940 when `n.roster.serial` changes | members | the kept roster: a new device's links once switched |
| web/wasm | `node.host.keep`/`.roster` web/wasm/node.odin:297-317; `adopt_kept` 389; the admin path 1267 | `kept_roster` set within the call | a synchronous host: `save` is `.Kept` or `.Failed` within `node_take`, which switches at once, so `adopt_kept` still says whether it was kept |
| relay/wasm | `node.host.roster` relay/wasm/relay.odin:117; `save_roster` relay/src/index.js:130 | none | synchronous; `save_roster` must say whether it kept: on `Full` it sets `#broken` and returns nothing today, so the node goes on as if kept. It returns false, and `save` says `.Failed` |

Staging makes every path read the kept roster. The holds keep the node from being asked things only the staged
roster could answer (H1, H2), and from saying more to whoever it no longer allows (H3).

### Why forwarding early keeps the invariant, path by path

A peer C that received R2 by this node's forward (or from anyone) may act on R2 at once. Nothing C sends can make
this node, B, commit or send anything under R2 or its keys before B's switch:

- **On C's own session, stream or lanes.** Forwarding R2 to C sets `s_C.peer_serial` to R2's serial, so H1 holds
  C's session before B reads anything C sent after receiving it. If C had R2 first and sent it to B, B set
  `peer_serial` as it took R2, before reading the next frame. Any frame C sends that depends on R2 comes after R2 in
  C's stream to B, or after C learnt that B has R2, which only B's forward could tell it. Either way it reaches a
  held session.
- **Through a call.** A call frame is input on the caller's session, or on a `.Calls` session, which H1 covers, as
  it does the call's lanes, a one-shot call ended with its Fin among them (`lane_heard_done`).
- **Through a datagram.** Live text that comes by the lossy way (`session_datagram`) is dropped while the session
  is held. Calls B makes meanwhile are judged by the kept roster (`node_call`).
- **Through a relay.** B forwards R2 to every greeted peer that is behind, relays among them, so every greeted peer
  session of the space is held while R2 is staged. A relay that echoes R2 back is not newer than the staged one, so
  it is not staged twice, and the relay's session is held anyway. What a relay carries from a device only R2 admits
  is dropped by the member test: signals (session.odin:3016), relayed links (`on_signal`'s `.Link`, the same test),
  and direct UDP admission (links.odin, by the kept roster). Sealed cells under R2's keys come only on held sessions.
- **A session greeting meanwhile.** Its hello promised R2 or later. It is not ready (`promised > n.roster.serial`),
  is not authorized until the switch, and its frames stall under H1 rather than being refused.
- **Local clients and the host.** These do not come from C, and are judged and sealed by the kept roster and keys
  (`on_cells`, `node_write`, `text_tidy`, sweeps).

So until its switch, B says nothing of R2 but the forward, and holds nothing under R2.

**A forwarder that crashes staged.** B forwarded R2 and crashed before its saves were durable. The network may then
hold a roster that nobody holds durably except its originator, and whoever else kept it since. This is safe:

- **R2 is signed** by an admin or owner, so anyone may pass it, and anyone may check it.
- **Its originator kept it before passing it on.** The originator is the first node it reached, from its embedder or
  a local client: `node_adopt` with `passed = false` (session.odin:727, node.odin:174). That node sends a roster to
  peers only at the switch, so only once it is kept. zspd's admin commands keep it themselves when no node runs
  (`roster_keep`, zspd/main.odin:440). web/wasm and relay/wasm save synchronously. And the signer is told the change
  was made only once it was kept: H2, then `taken`. So R2 can always be fetched again from its originator.
- **B acted on nothing of R2.** By the invariant, no cell was sealed under R2's keys at B, no list key was given, no
  device was admitted, and no peer was told B holds R2 other than by the forward. So nothing anyone holds depends on
  B having had R2.
- **Nobody holds keys they could not get again.** Every key R2 gives a member is wrapped in R2 for that member
  (roster_unwrap), and its history under the current key. Whoever holds an R2 key unwrapped it from R2, which they
  hold, and which its originator keeps. B sent nothing under R2's keys from which they could have been learnt.
- **B restarts from R1** (or from R2, if its saves landed). Its peers on R2 promise R2 in their hello. B is not ready
  with them until it has R2 again, and each sends it at once (`session_settle_membership`). It stages, keeps and
  switches as before.

If review finds a path by which a frame from a peer that has the forwarded roster makes this node act on it before its
switch, early forwarding is dropped, not patched around.

### Lazy stores, remote stores, already-kept serials

- **Lazy and remote stores** (relays with object storage, `store_lazy`, lazy.odin:43) have no keys (`node_init`
  forbids it: node.odin:113) and no checkpoint at once today. They save only the roster. Staging applies the same:
  the roster save is asked, and the switch comes at `node_saved`. `n.sweep.serial` and the lazy sweep start at the
  switch, as `n.serial` does now.
- **`node_retry`** (lazy.odin:303) gives stalled sessions their input again. It passes over held ones, which do not
  count as waiting: they are woken by the switch, not retried, which would otherwise be a busy loop for the host.
- **Already-kept serials.** `node_resume` runs before `node.host` is set (host.odin:157-163; web/wasm 290;
  relay/wasm 114), so there is no `save`, and it switches synchronously, as now.
- **Hosts that save synchronously** (web/wasm's OPFS, relay/wasm, tests, bench mains): `host.save` returns `.Kept`
  or `.Failed`, and `node_take` switches, or fails, before it returns, as today. No hold is ever seen.

### Failure

- **A save that fails** (`node_saved(..., ok = false)`, or `.Failed` at once): `n.failed`, and the host reports it
  and stops, as now. Nothing that depends on the staged roster went out, but a passed forward did. That is the peer's
  roster, kept where it came from, and safe by the argument above. The keys learnt are lost, as they are today if
  their save fails, and are learnt again from the roster.
- **Order of the saves: the roster first, then the keys** (today it is the keys first, host.odin:166-190). The keys
  saved are a function of the keys kept before and the roster: `roster_unwrap` reads the secret, the roster and the
  keys it had, nothing else. So a crash between the two saves leaves the new roster beside the old keys, and the next
  start unwraps the new roster onto the old keys (`node_resume` after `keyring_load`), which gives exactly the keys
  the lost save held. The other order does not: new keys beside the old roster lose keys whenever the new roster
  cleared them (this device revoked: an empty keyring saved), or when the old roster garbles what only the keys file
  held. On the thread they are two saves on one queue, and a failure of either fails the queue and the disk:
  - keys after a failed roster save are not saved. Kept beside the old roster, they would be the case above.
  - a roster after failed keys cannot happen in this order. #92's rule (a roster after keys not kept is not kept,
    host.odin:176-179; web/wasm 305-310) becomes the queue's: nothing after a failed save is saved, in every host,
    synchronous or not, as each turns round in PR 1. Its test, a_roster_after_keys_not_kept_is_not_kept, becomes keys
    after a roster not kept are not kept.
- **A crash, of the process or of power, while staged.** The roster and keys may or may not be on disk, either or
  both (roster first). If neither is, the next start resumes from the kept ones, no peer was told of the staged
  roster by this node except by a forward, and nothing was sent under its keys: whoever has it passes it again. If
  the roster is, the next start resumes from it (`node_resume`), with the keys as above. The checkpoint's serial is
  then behind, which resume already handles: the sweep is redone.
- **The checkpoint after the switch** is begun and not waited for, and fails the store if it fails, as any does.
  Nothing new depends on it being durable: acks wait for log syncs, and the trees' serial is caught up at the next
  start if lost. If one is in flight when the switch asks, `store_checkpoint_start` does nothing
  (store.odin:1016-1018), and the serial would wait for whatever next wants a checkpoint. So the switch marks one
  wanted, and `flight_advance`, as the flight lands (`point_done`, store.odin:1098), begins another if
  `store_wants_checkpoint` says so.

### The host

- **`Host` gains `save`**: `save: proc(data: rawptr, token: u64, roster, keys: []byte) -> Save`, with
  `Save :: enum {Kept, Asked, Failed}`, replacing `keep` and `roster`. A synchronous host is a `save` that keeps
  both, roster first, and says `.Kept` or `.Failed`.
- **host/: the saves go to the disk thread** on the space's saves queue, in order, as saves-thread built (bf802a9:
  `disk_save_ask`, a `Disk_File` with `saves`, `disk_do` running `save` / `roster_keep`, the answers by token, a
  failed save failing the queue and the disk). Its store syncs need not wait for the saves any more. saves-thread
  made them wait so that acks could not pass them; with staging, nothing counts on the staged roster before its
  switch. At the settle, `disk_collect` hands each answer to `node_saved`, then `dialers_refresh`.
- **Each save is tagged with its disk's owner** (`File_Disk.id`), as the store's syncs are, so that
  `disk_owner_drain` (disk_queue.odin:446) waits for it, and `disk_owner_failed` covers it.
- **A relay lets go of a space nobody is in** (host.odin:508-521). A space with a stage, or with saves asked and not
  answered, is busy, and is not let go of until they are answered. Else `node_saved` would reach a freed Space (B4).
  `node_destroy` frees `n.staged`, its roster and keyring, whenever it is called, as on a failed space's close.
- **The host stops reading a held session** (see H1) and reads it again once woken.

## Not in this design

- **`dir_make` on the thread.** The once-per-store directory made by the first save that needs it would race
  `file_disk_make`'s `dir_hold` (the directory lock taken on the loop as the store is first written). If it is ever
  done, one owner makes and holds the directory, the thread, and the store's first log or page sync waits for it. It
  is its own change, after this one, if at all.

## How it is built: small PRs, each standing alone

1. **zsp: staging and the holds, with every host still synchronous.** `Host.save`, with each existing host's
   `keep` and `roster` behind it (roster first), saying `.Kept` or `.Failed`. `n.staged`, `node_saved`, H1-H3,
   waking, the skipped tail, serials against the newest, superseding, hibernation, `node_retry`, `node_destroy`, and
   the checkpoint asked again. Behaviour is unchanged, since a synchronous `save` switches before `node_take`
   returns. The structure is in place, and zsp's tests drive the asynchronous path with a test host that answers
   later.
2. **host: the saves on the disk thread, answered through `node_saved`**, roster first. Reads of held sessions
   stopped and armed again: `stream_readable` leaving its loop, and `pipe.link_hold`. The relay's eviction counting stages and saves as busy. Saves tagged by owner.
   relay/wasm's `save_roster` saying whether it kept.

## Test plan

1. **zsp unit tests**, with a test host whose saves are asked, then answered by the test. A test for each hold, each
   failing without it:
   - A roster taken from a peer is forwarded at once and not adopted: `n.roster.serial` unchanged, and no session
     sent anything new until `node_saved` (Roster, Scopes, admission, Watch, sealed cell). After it, exactly what
     today's `node_take` sends.
   - H1: a ready session whose peer has the staged roster takes nothing until the switch, on its stream or its
     lanes. Its frames stall and are taken after, none refused. A not-ready session greeting meanwhile with R2
     promised stalls rather than being refused `.Denied`. A session whose peer is behind goes on (with no forward:
     a local change). Past the cap, the session fails `.Failed`.
   - H2: a local client that sends Hello and a Roster in one read, as zspd's `speak` does, gets no frame at all,
     the hello's Scopes included, until the switch. The same roster sent again while staged waits too. A rejected
     one is answered at once.
   - H1's edges: a held ready session's one-shot call, buffered with its Fin, is taken at the switch, not dropped as
     cut short; a live datagram on a held session is not taken; a roster with the staged serial but other bytes
     (forged, or a fork) does not stall the session or count as its peer holding the staged one.
   - H3: a peer the staged roster revokes is sent nothing produced after the stage began, and is sent what was
     queued before it, the forwarded roster included. `session_queued` holds as `session_output` does. No live text
     goes to it by datagram. A call in a narrowed scope says nothing to it, and nothing of it reaches it after the
     switch.
   - The tail: a fresh device (kept serial 0) that stages its first roster from its relay does not refuse the
     relay.
   - Superseding: R2 then R3 staged, only R3 switched to, and cells sealed under R1 reopened by the sweep at the
     switch.
   - A save failure fails the node, and nothing staged went out but the forward.
   - Hibernation refuses while staged; `node_retry` does not report a held session as waiting; `node_destroy`
     while staged frees all of it (memory tracking); the checkpoint asked at a switch during a flight is made after.
2. **The host power sim** (host/disk_power_test.odin). `power_cuts_leave_what_was_told_of_rosters_and_keys`, on
   branch adopt-power-told, is written ahead of this design:
   - **The test.** A device that owns a space, with an in-memory peer node and a local client. Random roster changes
     (new scopes, rotations by revoking and admitting a third device), made by the embedder or by the client.
     Sealed writes, pumping, syncs and disk ops given at random. Then, often right after a change and what was said
     of it, a crash or a power cut.
   - **What it checks**, in what the device starts again from: the peer holds no roster serial beyond the one
     kept; every cell the peer was given opens under the keys kept; every list key the client was given is kept.
     "The keys kept" are what a start makes of them, not the raw file. They are `keyring_load` of the keys file,
     then `node_init` and `node_resume` of `roster.old` and `roster` onto that keyring, as `space_open` does (the
     test does exactly this, host/disk_power_test.odin). So with the roster saved first, a cut between the two saves
     is judged by the keys the start unwraps from the new roster onto the old keys.
   - **Today it passes**, the saves being synchronous. Run with the node's saves made later and nothing else
     changed, as saves-thread did, it fails on each of the three checks, each alone. With the saves on the thread
     (PR 2), the saves are disk ops like the syncs, and the cut falls anywhere among them: before either save,
     between the roster and the keys, or after both.
3. **The zsp sim** (`./x sim`): the sim's host given asynchronous saves answered at random later settles, and
   crashes between ask and answer. Its invariants (convergence, rights) must hold, plus, for the originating device:
   - every roster a device made and was told was taken is held by it after its restart;
   - no device holds a key that is not in a roster some device durably holds.

   A forwarder's restart may leave it behind the network, which then passes the roster to it again.
4. **End-to-end** (tests/end_to_end.py): test_permissions, test_roster_kept_beside_a_running_node,
   test_busy_node_takes_change, test_peer_keeps_no_older_roster, test_change_waits_for_the_space,
   test_appointed_keep_their_rights; and zspd's `announce` reading `roster` after the answer, which H2 keeps true.
5. **Stalls**, before and after, on Linux, macOS (home-laptop, F_FULLFSYNC) and Windows (WING-PC), timed by
   ZSP_TICKS rather than by hand:
   - the per-change stall on all three;
   - macOS's burst of 20 admits, where today the loop is held ~75% of the second; the target is the loop free almost
     all of it;
   - a real multi-space relay: one relay, N spaces whose rosters change at once, its worst tick and time held,
     replacing the computed estimate above.

   `node_take` should fall to the in-memory work, and the worst tick in a burst with it.
