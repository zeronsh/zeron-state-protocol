# Tab leadership that follows visibility

Status: design, not built; for review before any code. Written for whoever implements it; line numbers are at main
6347d27. Evidence and raw figures: branch `tab-load-trace`, `web/test/TAB-LOAD-NOTES.md`.

## Why

**A visible tab can be stalled for ten seconds at a time behind a hidden leader its machine starves.** On WING-PC with
every core busy (20 spinning processes, Normal priority), in real Chrome as anyone runs it, the hidden leader's worker,
which should beat every 100 ms, went 5.5 to 7.9 s at a time without running at all; and the visible tab, the one the
user is typing in, waited 6.6 and 9.8 s for one write's acknowledgement, 6.8 and 10.6 s for one character to show live,
and over 1.2 s for a window, nothing of it lost, all of it queued until the hidden worker next ran. With the leader
visible, under the same load, its worker never went more than 117 ms between beats, and the same tab's p95 was 1.7 to
5.6 ms throughout. (Figures below.)

A browser device's store is run by one worker: whichever tab's dedicated worker holds the store's Web Lock
(`zsp:<store>`, `web/src/worker.ts:274` `contend`) opens the store's files with OPFS sync access handles and runs the
node; every other tab's worker carries its tab's pipes and asks to it over BroadcastChannel. Which tab that is, is an
accident of order: the first to ask. It is most often a tab the user has since left, and so hidden.

Browsers run a hidden tab's renderer, worker and all, below a visible one's: on Windows a hidden or closing tab's
renderer has been seen at base priority 4 (IDLE_PRIORITY_CLASS), so that with every core busy at any higher priority it
runs only when Windows boosts a thread that has waited about 4 s; macOS runs hidden tabs at the least priority there is
(the comment at `web/test/chrome.ts`'s launch). The visible tab, the one the user is working in, then waits on it for
every write's acknowledgement, every piece of live text and every window.

### Measured: a visible tab, its leader hidden or visible

WING-PC (i7-12700KF, Windows), real Chrome with windows and none of the test harness's background flags
(`--disable-background-timer-throttling`, `--disable-renderer-backgrounding`, `--disable-backgrounding-occluded-windows`
off). A visible tab writes one row at a time (time to its acknowledgement), types one character at a time (time until
another client of the same tab shows it live), and opens windows (50 rows of 200, each by a client of its own, time
until it shows them); its device's leader either a hidden tab of the same window, or visible in a window of its own
beside it. `tabs.ts measure_leader`, MEASURE=1, on `tab-load-trace` (9ecd421, c345b71). p50 / p95 / max, ms:

| machine idle | leader hidden | leader visible |
|---|---|---|
| write acknowledged, run 1 (60) | 1.6 / 22.8 / 220.4 | 1.1 / 3.6 / 4.6 |
| write acknowledged, run 2 (60) | 7.2 / 31.0 / 143.2 | 1.1 / 1.8 / 5.2 |
| live text shown, run 1 (60) | 4.8 / 5.9 / 72.1 | 4.7 / 5.5 / 8.3 |
| live text shown, run 2 (60) | 5.0 / 114.9 / 260.1 | 4.9 / 5.4 / 5.5 |
| window shown, run 1 (30) | 4.8 / 8.6 / 17.3 | 4.8 / 5.3 / 5.4 |
| window shown, run 2 (30) | 4.8 / 5.7 / 13.2 | 4.9 / 5.6 / 5.6 |

Idle, a hidden leader makes the visible tab's p95 6 to 21 times worse.

Loaded: all 20 logical CPUs busy (20 spinning processes at Normal priority), each phase given 15 s, what did not finish
in it counted as never done (so a p95 or max of "never"), a write not acknowledged in its 15 s waited 15 s more for;
and the leader's device worker beating every 100 ms by its own clock on a channel the visible tab hears (779b85b). Two
runs:

| all cores busy | leader hidden, run 3 | leader hidden, run 4 | leader visible, run 3 | leader visible, run 4 |
|---|---|---|---|---|
| writes acknowledged in 15 s (of 60) | 7 | 23 | 60 | 60 |
| write acknowledged, p50 / p95 / max | 19.8 / never / never | 1.7 / 6646.7 / never | 1.0 / 5.6 / 8.8 | 0.9 / 1.7 / 5.1 |
| the write left waiting: acknowledged after | 13817 ms | 5638 ms | | |
| characters shown in 15 s (of 60) | 12 | 6 | 60 | 60 |
| one character waited, unshown, for | 6836.9 ms | 10600.2 ms | | |
| live text p50 / p95 | 5.5 / never | 6.0 / never | 4.7 / 5.6 | 4.8 / 5.4 |
| windows shown in 15 s (of 30) | 13 | 5 | 30 | 30 |
| a window waited, unshown, for | | 1191.2 ms | | |
| leader's longest gap between 100 ms beats | 7944 ms | 6832 ms | 117 ms | 116 ms |
| leader's gaps over 1 s, writes / text / windows | 2 / 3 / 1 | 2 / 3 / 2 | 0 / 0 / 0 | 0 / 0 / 0 |

So the hidden leader's worker does not run at all for seconds at a time, and every ask of the visible tab waits for it:
queued, never lost (the writes left waiting were acknowledged, 5.6 and 13.8 s after they were made). The target of this
design: the loaded visible tab's figures with the leader hidden made what they are with it visible.

### Measured: what a tab's going costs the next

Also WING-PC, loaded, `tabs.ts tab_frozen_next`, traced (TAB-LOAD-NOTES.md): when the leader's tab is **closed**, its
renderer drops to base priority 4 within 50 to 170 ms and lives on 5 to 9.5 s before it exits; the store's Web Lock and
its files are the closed tab's worker's until then, and the next tab has the lock 100 to 230 ms after that process
exits, never before. Nothing the page or the worker does buys the worker time: Chrome stops a closing tab's worker
forcibly within about a millisecond of `pagehide` (on main, and with `browser.ts` waiting for the worker to say it had
let go, alike, the worker closed 1 of the 14 files it had open). When the leader's tab is **frozen**, on the other hand,
`browser.ts`'s tell-then-terminate (`stop`, browser.ts:208) has Chrome run the worker's `{away}` to the end first: every
file closed by the worker itself, `{left}` heard, and the next tab writing 110 ms later (Linux, headless; `tab-load`
d22f4c4, `tab_closed_lets_go` with HOW=frozen).

So leadership is best where the user is looking, and a hand-over must never rely on the tab that is going.

## The invariant

1. **One writer.** At no time do two workers hold open write handles to the store's files; a worker opens the store's
   files only while it holds the store's Web Lock, and lets go of the lock only once every file of the store it opened, or
   was opening, is closed (as now: `hold`, worker.ts:307, returns after `node.close()`).
2. **Nothing acknowledged is lost.** A write is acknowledged only once durable (as now). A hand-over makes durable what
   the node holds before its files are closed (`Node.closeNow`), and loses only what was never acknowledged, which every
   client keeps and sends again to the next (as now on any pipe broken).
3. **At most once.** Asks keep #36's contract: each said to one leadership, done once by it; what a leadership that
   lets go says it never took is done by the next; what it took is answered before it says it left (FIFO from one sender).
4. **Bounded.** Every hand-over ends, the store held by someone or free, within a bound stated below; and nothing waits
   on a tab that is gone longer than the browser holds that tab's lock.

## The design

### What each worker knows

- **Its tab's visibility.** `browser.ts` tells its worker `{visible: boolean}` as it starts it and on every
  `visibilitychange`, before anything else it does then (`unseen`, browser.ts:246, which seals editors as the tab is
  hidden, stays). A worker's `visibleSince` is when it last became visible.
- **The holder's visibility.** The holder says it with everything it says of itself: `{leader}`, `{here}` gain
  `visible: boolean`, and it says `{seen: visible, from: epoch}` as its tab's visibility changes. Followers keep it with
  the holder (`heldBy`, worker.ts:708): what a gone leadership says late is ignored as now.

### Wanting

A worker **wants** the store when its tab has been visible for `SETTLE` (1 s), it does not hold the store, it has a
holder it has heard from within a silence, and that holder has said it is hidden. It then:

1. gets in line for the store's lock if it is not (`contend`), and
2. says `{want: true, by: me}` on the store's channel, once, and again at most once a silence while it still wants.

It stops wanting as its tab is hidden, as it comes to hold the store, or as the holder says it is visible.

A hidden worker **gives up its place in line** (`line.abort()`, as `leave` does) as it hears a `{want}` from a worker
other than itself, and gets in line again only once it hears a `{leader}` from a leadership after the one that was
asked to yield, or once its own tab is visible. So the first in line, as the holder lets go, is a visible worker; the Web
Lock's queue is first come, first served, and nothing else orders it.

### Yielding

The holder **yields** when all of these hold:

- its tab has been hidden for `HIDDEN_FOR` (1 s);
- it has held the store for `TENURE` (5 s) at least, counted from when it began running the node;
- it heard a `{want}` within the last silence (`HEARD_WITHIN`, 3 s);
- it is not mid-way through opening the store, nor its storage failed (then it gives the store up as now).

Yielding is `leave()` (worker.ts:364) without going: the worker stays, as a follower.

1. Stop taking: asks heard from now are not done (they were said to this leadership; #36's rule makes them the next's).
2. Answer what was taken; then say `{left, from: epoch}` (as `leave` does now): followers settle and re-send, never
   `Uncertain` for what was not taken.
3. Break every pipe it served and its own tab's; each client keeps what it has not had acknowledged, and dials again.
4. `Node.closeNow()`: what the node holds made durable, every file closed (`stopNow`); `opening?.close()`; `letGo()`.
5. The lock is let go of as `hold` returns, after `node.close()`, as now: so after every file is closed (invariant 1).
6. The worker is then a follower like any other: it does not get in line again while a visible worker wants (above).

The worker that gets the lock opens the store as any holder does now, with `take`'s wait for a file the browser still
holds (volume-opfs.ts:38, `HELD_WITHIN` 2 s), says `{holding}` and then `{leader, visible}`, and answers what was kept
for it.

### On visibilitychange, pagehide and freeze

- **Hidden**, leader: nothing at once; it yields once the rules above say so. A tab hidden and shown again within
  `HIDDEN_FOR` costs nothing.
- **Visible**, follower: it wants after `SETTLE`. A tab merely glanced at (`< SETTLE`) costs nothing.
- **pagehide / freeze**: as now (`away`, browser.ts:213): seal and send what editors typed, tell the worker `{away}` and
  terminate it, which for a freeze lets it run its `{away}` to the end first, the store let go of in about 110 ms. A
  **close** cannot be helped: the closing tab's worker is stopped forcibly within about a millisecond, and its lock and
  files are let go of only as the browser tears the tab down, seconds under load (Why). This design does not make a
  close quicker, and makes it likelier that the tab closed is the leader: see **The visible leader is the one closed**
  under failure modes, the cost this design takes on.
- **pageshow / resume**: as now (`back`, browser.ts:236): a new worker, a follower until it wants.

### When no tab is visible

Nothing moves: no worker wants, and the holder keeps the store, as now. A window minimised, the machine locked, or
every tab of the origin in the back: the store stays where it is, run as fast as the browser lets a hidden tab run.
Leadership moves again only once a tab is visible for `SETTLE`.

### Two or more visible

A worker wants only from a hidden holder: no hand-over between visible tabs (two windows side by side).

### Hysteresis

Three rules keep switching tabs from thrashing the store between workers:

- `SETTLE` (1 s): a tab only glanced at never wants.
- `HIDDEN_FOR` (1 s): a leader hidden and shown again soon never yields.
- `TENURE` (5 s): at most one hand-over in any 5 s, however a script or the user switches.

A same-origin script can say `{want}` at will (as it can say anything on the channel, or open the device itself): the
most it can cost is one hand-over each `TENURE`.

The three figures are first values, to be set from the measured cost of a hand-over (below): `TENURE` at least 20
times a hand-over's cost, so that hand-overs take under 5 % of the store's time whatever the switching.

## Cost of a hand-over

What a hand-over does, and what it is expected to cost (to be measured in PR 1 and stated here before PR 2 merges):

- **Latency**, from the holder deciding to yield to the next answering its first ask: closeNow on the holder (making
  durable what it holds: 6 to 25 ms for a store of up to 20,000 rows, docs/web.md) + the lock passing (one browser hop)
  + opening the store on the next: every file reopened by OPFS sync access handle (14 in a small store: keys, roster,
  tree, journal, find, segments), the tree's header read and the log replayed from the checkpoint, the node started +
  every client's pipe dialled again and its windows asked for again. The freeze measurement above (110 ms to the next
  tab's write, the store being small) bounds the close-and-open part; the bench in PR 1 measures it by store size.
- **Files reopened**: every one, each a `createSyncAccessHandle`, retried by `take` should the browser still hold it.
- **The node's own sessions**: a hand-over restarts the node, so every relay session and direct link is dialled again,
  and catch-up with peers starts from what the store holds. With `TENURE` that is at most once each 5 s; in use, once each
  time the user comes back to the origin after leaving it.
- **What clients see**: pipes break and are dialled again, as on a tab put away now: `status` false then true; nothing
  acknowledged is lost, unacknowledged writes and unsealed typing are sent again.

## Failure modes

- **The visible leader is the one closed.** With leadership following the user, the leader is now the tab most likely to
  be closed. A close cannot be helped (Why): the next tab waits for the browser to tear the closed tab down, tens of
  milliseconds idle, seconds under load, told the store is locked meanwhile after `HEARD_WITHIN` silences (as any tab
  waiting on a holder that answers nothing is now). This is the cost this design trades for every write, text and window
  of the visible tab being served by a visible worker. Measured both ways before PR 2 merges: how often a close lands on
  the leader, and its cost, against what the hidden leader costs every visible tab now.
- **The yielding holder is killed mid-yield** (its tab closed, or frozen and discarded): as a close or a freeze now. The
  lock and files are let go of by the browser; nothing acknowledged is lost (only durable writes are acknowledged); what
  it took and did not answer is `Uncertain`, as now.
- **The wanting tab goes before it has the store** (hidden, closed): it has the lock in its turn all the same, or its
  place is given up as it closes; once it holds the store hidden, it yields again only to another visible tab that wants,
  under `TENURE`. Never two hand-overs within `TENURE`.
- **A hidden worker ahead in line does not hear `{want}`** (its renderer starved): it may have the lock first, as a
  hidden holder, and yields after `TENURE`: the cost is one more hand-over, bounded.
- **Files still held by the browser** after the old holder closed them (Chromium has been seen to hold them a while):
  `take` waits up to `HELD_WITHIN` for each, as now; past that the store is said to be locked, and tried again as its
  clients dial.
- **Storage fails mid-yield**: the node fails as now (`fail`), every tab is told, and the next to hold tries again.
- **Flapping visibility** (a tab dragged between windows, a laptop lid): bounded by the three rules.
- **Two windows of one origin in two browsers profiles**: separate origins' storage; nothing shared.

## What does not work, and why

- **A SharedWorker running the node for all tabs.** OPFS sync access handles exist only in dedicated workers, and the
  store needs them for synchronous I/O. Hand-over between dedicated workers is the only route.
- **Stealing the lock** (`navigator.locks.request(..., {steal: true})`) from a hidden holder: the holder's files stay open
  until it closes them, so the stealer cannot open them, and a holder still writing as its lock is stolen breaks
  invariant 1. Yielding is the holder's own act.
- **The leader letting go of the store itself as its tab closes** (tried: `tab-load-trace`, "Option 1 tried"): Chrome
  stops a closing tab's worker within about a millisecond of `pagehide`; and waiting for the worker instead of
  terminating it lets a frozen tab's worker be frozen half-way, holding the store, which is worse than now.

## How it is built: small PRs, each standing alone

1. **Visibility known, and a hand-over measured.** `{visible}` from tab to worker; `visible` in `{leader}`, `{here}`,
   `{seen}`; nothing acts on it yet. A bench of a hand-over's latency and files by store size (a holder made to yield
   by hand, in real Chrome). The bound tests of what a close and a freeze cost (below, "Bounds the browser sets"), and
   the harness's Chrome profile clean-up retried on Windows. No behaviour change.
2. **Want and yield.** The rules above, with `SETTLE`, `HIDDEN_FOR` and `TENURE` set from PR 1's figures; hidden workers
   giving up their place in line. Tier 3.
3. **Docs**: docs/web.md's account of which tab runs the device, and the measured before and after.

## Test plan

- **Node harness (`web/test/worker.ts`)**, on a clock wholly the test's (`virtually`):
  - a hidden holder yields to a visible follower that wants, after `HIDDEN_FOR` and `TENURE`, and not before;
  - no worker opens a file of the store while another has one open (the fake OPFS refuses a second handle; the test
    also asserts no two workers ever hold handles at once, sampled at every step);
  - every acknowledged write is read back after any number of hand-overs (the wide fuzz extended with visibility
    changes as one more way holders go);
  - #36's at-most-once checks hold across hand-overs (the wide fuzz's outcome rules);
  - switching visibility every 100 ms for a minute makes at most one hand-over each `TENURE`;
  - no tab visible: no hand-over, whatever is wanted;
  - a `{want}` from a script that is no worker: at most one hand-over each `TENURE`.
- **Real Chrome (`web/test/tabs.ts`)**, headless with backgrounding on (the `held` Chrome), tabs brought to the front by
  CDP: the visible tab runs the node within `SETTLE + HIDDEN_FOR + hand-over` of becoming visible; writes and live text
  across a hand-over, none lost; a visible leader closed, the next tab served once the browser lets go (the bound test).
- **WING-PC, loaded** (`measure_leader`): the visible tab's p95 for writes, live text and windows within 2 times the
  visible-leader case, and nothing over 1 s, where now nothing finishes.

### Bounds the browser sets (written with PR 1, as `tab-load`'s tests)

- A leader's tab **closed**: the next tab is told the store is locked, never hung, never anything lost, until the
  browser lets go of the closed tab's lock; and has the store, and writes, once it has (seen by `navigator.locks.query()`
  from the next tab). No fixed time: the browser's teardown is the bound.
- A leader's tab **frozen**: its worker lets go itself; the next tab writes within one silence (`HEARD_WITHIN`) of the
  freeze; measured 110 ms on Linux.
