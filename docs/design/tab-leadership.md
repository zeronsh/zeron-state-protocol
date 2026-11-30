# Tab leadership that follows visibility

Status: design, revised after review (Neon's holds at 85f95e0: B1-B3, G1-G3; and at 06b0138: B4, B5 and two minor points), not built; for review before any code. Written for whoever implements it; line numbers are at main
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
4. **Bounded.** Every hand-over ends, the store held by someone or free, within the bound stated under **The bound (invariant 4)**; and nothing waits
   on a tab that is gone longer than the browser holds that tab's lock.

## The design

### What each worker knows

- **Its tab's visibility.** `browser.ts` gives it in `{open}` (`visible`, as `document.visibilityState` is then), and tells
  its worker `{visible: boolean}` on every `visibilitychange`, before anything else it does then (`unseen`,
  browser.ts:246, which seals editors as the tab is hidden, stays). A worker keeps `visibleSince` and `hiddenSince`.
- **The holder's visibility.** The holder says it with everything it says of itself: `{leader}` and `{here}` gain
  `visible: boolean`, and it says `{seen: visible, from: epoch}` as its tab's visibility changes, only while it runs the
  node (`device !== undefined`): a holder stuck opening the store says nothing of itself (`here`, worker.ts:666), and a tab
  switched meanwhile must not make it seem there, and put off its being given up on. A follower keeps `holderVisible` with
  the holder (`heldBy`, worker.ts:708): set from `{leader}`, from any `{here}` of its holder, fresh or not, and from
  `{seen}`; each counts as hearing from the holder (`holderHeard`), `{seen}` only when it is from the leadership known to
  run the node (`said === leading`). What a gone leadership says late is ignored, as now.
- **Whether the holder is one.** On a `{left}` from its holder a follower sets `holder = undefined` as well as `leading`,
  besides adding it to `ended` (worker.ts:760-767 now keeps `holder` as the ended leadership): "knows a holder" below
  means `holder !== undefined && !ended.has(holder)`.

Every worker is in line for the store's lock from the time it is opened (`open` calls `contend`, worker.ts:219), and
`ask` (:457) and `connect` (:843) call `contend` again should it not be: so "in line" is the normal state of a follower,
and stepping aside (below) has to hold `contend` off for its whole length, or the next ask or pipe dialled, which every
client of a hidden tab does within 100 ms of its pipe breaking (client.ts:1017-1023), would put it back in line.

### Wanting

A worker **wants** the store when its tab has been visible for `SETTLE` (1 s), it does not hold the store, it knows a
holder (one not ended), and that holder's last word of its visibility is that it is hidden. Nothing is asked of the holder's liveness:
a leader idle for longer than a silence is heard from by nobody (`listen` runs only while something waits on it,
worker.ts:579), and one starved is exactly the one to want from. A worker that wants:

1. is in line for the lock (`contend`, should it not be), and
2. says `{want: true, by: me, of: holder}` on the store's channel, at once, and again once a silence while it still wants.

It stops wanting as its tab is hidden, as it comes to hold the store, or as its holder says it is visible.

### Stepping aside

A hidden worker hearing a `{want}` from another, of the holder it knows (a `{want}` of a leadership already in `ended`
is ignored: it is stale, or replayed), **steps aside**: it gives up its place in line
(`line.abort()`), and holds `contend` off, so that the first in line as the holder lets go is the visible one; the Web
Lock's queue is first come, first served, and nothing else orders it. What it is asked meanwhile is kept, as asks are
kept now while no node runs (`shout`, worker.ts:551), and its pipes wait. Stepping aside is **bounded**: the worker gets in
line again on the first of

- a `{holding}` or `{leader}` from a leadership other than the one wanted of (`e !== askedOf && !ended.has(e)`; epochs
  are UUIDs, unordered, so "after" means "other than, and not ended");
- its own tab becoming visible;
- `HEARD_WITHIN` since the last `{want}` it heard, should none renew it (the wanter closed before taking the lock, its
  `{want}` crossed the holder's `{seen: true}` so that the holder never yields, or a `{want}` came from a script while
  every tab is hidden);
- a grace of one second after a `{left}` from the holder with no `{holding}` from anyone since; the yielding worker arms
  this grace itself as it says `{left}`, which it does not hear.

As the grace ends with no `{holding}`, every `{want}` of the leadership that left is **expired**: the wanter did not take
the lock it was first in line for, so it is gone, hidden or closed. Nothing waits on that `{want}` any more: not a
worker stepping aside, nor a worker granted the lock (below), however recently it was said. A `{want}` of a leadership
that has not ended is renewed by each new one; a `{want}` of an ended one is never renewed. So no store is left with
nobody in line for longer than `HEARD_WITHIN` after the last `{want}` of a live holder, nor one second after a holder
left with nobody taking the lock; and a script saying `{want}` every 2 s with every tab hidden keeps hidden workers out
of line only while there is a holder running the node, and costs one hand-over each `TENURE`, as before.

A worker granted the lock while it is stepping aside, or whose `line.abort()` came after the lock was granted, returns
from the lock's callback at once (it checks `giveUp.signal.aborted`, which worker.ts:283 does not now), opening nothing.
And a hidden worker granted the lock first hears what is already on its way to it (the callback waits one task before
anything else, so that a `{want}` queued behind the grant is heard), and, should an unexpired `{want}` from another
have come within a silence, returns at once too, and steps aside: a worker that never ran the node owes no `TENURE`.

**`contending`** is cleared when the lock request's promise settles (`request.catch(() => {}).finally(...)`), not inside
the callback: so a request given up in line, which rejects with AbortError and never runs the callback, clears it too,
as does a callback that returns at once, and a yield, whose callback returns only after `node.close()`. It is never
cleared while a request is outstanding, so there are never two. A `contend()` asked for while a request is settling
(given up, or let go of) is recorded, and made as it settles, unless the request ended in the store failing, when, as
now, the next try waits for what the tab asks or dials next (worker.ts:270-273), so that a failing store is not spun on.

### Yielding

The holder **yields** when all of these hold:

- its tab has been hidden for `HIDDEN_FOR` (1 s);
- it has run the node for `TENURE` (5 s) at least;
- a `{want}` of it came within the last silence;
- it runs the node (not mid-way through opening the store), its storage has not failed, it is not leaving, and it is not
  draining (`drained` is unset: `drainAway`, worker.ts:414, has the worker go once its pipes are flushed, and a yield
  then would close the node under what is still being had).

A `{want}` heard before the first two hold arms a timer for `max(hiddenSince + HIDDEN_FOR, ranSince + TENURE)`, which
yields then if the rest still hold; it is cleared as the tab is shown or the hold ends.

`yield` is its own procedure, not `leave()`: the worker stays, as a follower, its tab's timers and everything of its
tab's kept.

1. **Stop taking.** From now, asks said to this leadership are not done; what was taken is answered first (answers go
   out before `{left}`, FIFO from one sender), and what was not is the next's, by #36's rule.
2. **Say it left, and believe it.** `{left, from: epoch}` on the channel; and, as BroadcastChannel does not echo a
   message to its sender, the worker does to itself what a follower does on hearing it: `ended.add(epoch)`,
   `holder = leading = undefined`, so that what its own tab asks from now is kept for the next leadership, never said
   to its own dead one (which would answer nothing, and have it said to be `Uncertain`, though it was never sent).
3. **Close.** Every pipe it served is closed and its own tab's direct pipes with them (`Node.closeNow` closes every
   wire): each client keeps what it has not had acknowledged, and dials again, now carried to the next holder.
   `Node.closeNow()` makes durable what the node holds and closes every file; `opening?.close()`; `letGo()`.
4. **Let go.** `hold` returns after `node.close()`, and the lock is let go of as the lock's callback returns: after every
   file is closed (invariant 1). `contending` is cleared as the request's promise settles (above), never before
   `node.close()` has resolved, so that no new request for the lock is made while this one is still held.
5. **Step aside.** The worker is now a hidden follower that has heard a `{want}`: it steps aside, as above, and arms the
   one-second grace for its own `{left}`.
6. **Unlike `leave()`**: the tab's timers (`timers`, worker.ts:373-374: editors' seals, a client's linger and its
   dialling again) are not cleared, `leaving` is not set, and nothing is said to the tab but what any follower says.

The worker that gets the lock opens the store as any holder does now, with `take`'s wait for a file the browser still
holds (volume-opfs.ts:38, `HELD_WITHIN` 2 s), says `{holding}` and then `{leader, visible}`, and answers what was kept
for it.

### On visibilitychange, pagehide and freeze

- **Hidden**, leader: nothing at once; it yields once the rules above say so. A tab hidden and shown again within
  `HIDDEN_FOR` costs nothing.
- **Visible**, follower: it wants after `SETTLE`, and stops stepping aside at once. A tab merely glanced at (`< SETTLE`)
  costs nothing.
- **pagehide / freeze**: as now (`away`, browser.ts:213): seal and send what editors typed, tell the worker `{away}` and
  terminate it, which for a freeze lets it run its `{away}` to the end first, the store let go of in about 110 ms. A
  **close** cannot be helped: the closing tab's worker is stopped forcibly within about a millisecond, and its lock and
  files are let go of only as the browser tears the tab down, seconds under load (Why). This design does not make a
  close quicker, and makes it likelier that the tab closed is the leader: see **The visible leader is the one closed**
  under failure modes, the cost this design takes on.
- **pageshow / resume**: as now (`back`, browser.ts:236): a new worker, a follower until it wants.

### When no tab is visible

No worker wants, and the holder keeps the store, as now: a window minimised, the machine locked, or every tab of the
origin in the back, the store stays where it is, run as fast as the browser lets a hidden tab run. A `{want}` said then
(by a script; no worker says one) costs at most one hand-over each `TENURE`, and has hidden workers step aside for
`HEARD_WITHIN` at most.

### Two or more visible

A worker wants only from a holder that says it is hidden: no hand-over between visible tabs (two windows side by side).

### Hysteresis

Three rules keep switching tabs from thrashing the store between workers:

- `SETTLE` (1 s): a tab only glanced at never wants.
- `HIDDEN_FOR` (1 s): a leader hidden and shown again soon never yields.
- `TENURE` (5 s): no worker that ran the node yields within 5 s of beginning to, however a script or the user switches.

A same-origin script can say `{want}` at will (as it can say anything on the channel, or open the device itself): the
most it can cost is one hand-over each `TENURE`.

The three figures are first values, to be set from the measured cost of a hand-over (below): `TENURE` at least 20
times a hand-over's cost, so that hand-overs take under 5 % of the store's time whatever the switching.

### The bound (invariant 4)

From a visible tab's wanting to its worker running the node:

- **Usually one hand-over:** the holder's yield (closeNow and closing files: tens of ms) + the lock passing + the next
  opening the store (to be measured by store size in PR 1), after `HIDDEN_FOR` and `TENURE` have passed on the holder.
- **K hidden workers in line that did not step aside** (starved, so that they never ran to hear the `{want}`): the lock
  is granted to each in turn, by the browser, whether it runs or not; each, as it runs, finds itself hidden with a `{want}`
  heard within a silence and the visible worker in line, and returns from the lock's callback at once without opening
  the store (a worker granted the lock while a visible one wants defers to it: no `TENURE` for one that never ran the
  node). So the bound is the holder's yield, plus, for each of the K, as long as the OS keeps it from running (seconds
  each under load, as measured), plus one opening of the store. K is at most the number of hidden tabs of the origin.
- **The OS sets the rest**: a starved holder yields only once it runs; a hand-over to a visible worker is then as quick
  as that worker is.

`measure_leader` in PR 2 measures only once leadership has settled (it waits for the writer's tab to run the node
before the first sample), and reports the hand-over itself separately.

## Cost of a hand-over

What a hand-over does, and what it costs.

**Measured** (`tabs.ts measure_handover`, MEASURE=1): the leader's tab frozen, whose worker, told to go, makes durable
what it holds, closes every file and lets go of the lock, as a yield will; the next tab's worker has the lock, opens the
store and runs the node; then a write is made in the next tab and acknowledged. p50 / max, ms, times from the freeze.

First runs (PR 1, three of each, the write made at once as the leader froze):

| store | Linux, loaded box: lock / written | WING-PC idle: lock / written | WING-PC all cores busy: lock / written |
|---|---|---|---|
| empty | 32 / 36, 123 / 129 | 28 / 31, 116 / 121 | 36 / 38, 356 / 392 |
| 2,000 rows | 31 / 36, 117 / 128 | 26 / 36, 117 / 120 | 40 / 54, 345 / 442 |
| 20,000 rows | 53 / 88, 349 / 355 | 23 / 23, 112 / 113 | 45 / 53, 362 / 486 |

The 349 ms at 20,000 rows on Linux was the cloud box's load, not the store's size: on WING-PC idle a hand-over costs the
same at every size, and loaded the same again, only more.

**By phase** (branch `handover-phases`, 246ba64, diagnosis only: each step of the next worker's taking the store marked
by its own clock; five of each, the write made once the store is let go of; p50, ms from the freeze):

| WING-PC | lock had | module | store open (16-17 files) | node started | leading | written |
|---|---|---|---|---|---|---|
| idle, 2,000 rows | 8 | 15 | 42 | 49 | 50 | 116 |
| idle, 20,000 rows | 21 | 27 | 58 | 65 | 66 | 111 |
| idle, 100,000 rows | 28 | 34 | 63 | 71 | 72 | 111 |
| loaded, 2,000 rows | 14 | 112 | 160 | 170 | 171 | 390 |
| loaded, 20,000 rows | 24 | 95 | 162 | 173 | 174 | 389 |
| loaded, 100,000 rows | 30 | 82 | 127 | 138 | 139 | 348 |

- **Nothing grows with the store.** Opening it (every file by OPFS sync access handle, 16 or 17, `Store.open`) takes 27 to
  31 ms idle at 2,000, 20,000 and 100,000 rows; starting the node (the tree's header, the log from the checkpoint) 7 to 8
  ms. Linux, its box loaded by others, said the same, noisier.
- **Compiling the node again** (`loadModule`, worker.ts, done each time a worker holds the store): 5 to 6 ms idle, but 50
  to 96 ms loaded, the largest step a new leader takes itself.
- **The client's dialling again** is most of the rest: a client whose pipe broke dials again 100 ms later, and 200 ms after
  that should the first find no node yet (client.ts:1017-1023). Idle, the next leads at 50 to 72 ms and the write waits for
  the dial at 100 ms (written 111 to 116, whatever the store). Loaded, it leads at 139 to 174 ms, after the first dial, and
  the write waits for the second (348 to 390). Dialling at once instead (tried: `well ? 0 : ...`) is worse idle (231 ms):
  it dials before there is a node, and then waits 200 ms.

**Settled: the hand-over is made cheaper, and `TENURE` stays 5 s.** In PR 2, a client whose pipe broke as the store
changed hands dials again as the next leader says it leads (a worker hears `{leader}` and tells its tab's clients to dial
now), rather than on its timer; and a worker compiles the node once, keeping it for every time it holds the store. Both
change neither what is on disk nor the order anything is made durable. From the table, the write would then be
acknowledged at about the leading time plus a dial: some 55 to 80 ms idle, and 90 to 120 ms loaded once the second
compile is gone, so that 5 s is 40 to 90 times a hand-over, past the 20 asked for, idle and loaded. Raising `TENURE`
instead would double the longest a quick switch back may wait on a hidden leader (5 to 10 s), the stall this design is
for; so it is not done. PR 2 measures both changes, and states them here.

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
- **What every client of every tab sees**, as on a tab put away now (`Client.#lost`, client.ts:1001-1023):
  - its pipe breaks: `status` false, then true once it has dialled again, 100 ms after a pipe that was well, 200 ms after
    one that never came up, and so on;
  - **every call it made and every handler it serves fault "lost"**: an RPC in flight across a hand-over fails, and the
    application must call again;
  - every window is marked unsettled and every answer `stale` until asked again of the next node; asks are asked again;
  - nothing acknowledged is lost; unacknowledged writes and unsealed typing are sent again.

**Weighed.** The stall removed is of every write, text and window of the visible tab, for as long as the hidden leader
is starved: up to 10 s at a time under load, and p95 6 to 21 times worse idle (Why). The cost added is, once per
hand-over (at most each `TENURE`, in use once each time the user comes back to the origin): ~200 ms of reconnecting,
windows and answers stale until re-asked, and every RPC in flight failed "lost". The second is the one a user could
notice: an app mid-call as the user switches back sees one call fail, where now it waits seconds for every call.

**Calls across a hand-over** could be kept alive as writes are: a client would need to re-issue a call the node never
answered, which is safe only for calls an app declares safe to repeat, and a served handler would need the next node to
route the reply back; both are changes to the client and the node's call protocol, not to which tab leads. Out of scope
here, and recorded as an open item (an RPC failed "lost" on a hand-over is the same as one failed now on a tab put away).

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
- **The wanter closes, or is hidden, before it takes the lock**: its place in line goes with it, or it has the lock in
  its turn and, hidden, keeps it until another visible tab wants (no `TENURE` breach: it is a new tenure). Hidden workers
  that stepped aside for it get in line again within `HEARD_WITHIN` (no `{want}` renews), or on the next `{holding}`.
- **`{want}` crosses the holder's `{seen: true}`**: the holder, visible, ignores it; the wanter stops wanting as it hears
  `{seen: true}`; those who stepped aside get in line again within `HEARD_WITHIN`.
- **A hidden worker ahead in line does not hear `{want}`** (its renderer starved): granted the lock, it defers at once as
  it runs (see The bound): the cost is how long the OS keeps it from running.
- **Files still held by the browser** after the old holder closed them (Chromium has been seen to hold them a while):
  `take` waits up to `HELD_WITHIN` for each, as now; past that the store is said to be locked, and tried again as its
  clients dial.
- **Storage fails as the yielding holder makes durable what it holds**: `Node.closeNow` sets `#stopped` before stopping
  (node.ts), so `fail()` is not fired: the other tabs are not told the store failed, and the next holder opens what is
  durable. Nothing acknowledged is lost (acknowledged means durable already); what the failed flush held, unacknowledged,
  is sent again by its clients. Safe; the failure is said in the yielding worker's log only.
- **Flapping visibility** (a tab dragged between windows, a laptop lid): bounded by the three rules.
- **Two windows of one origin in two browser profiles**: separate origins' storage; nothing shared.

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
   by hand, in real Chrome). No behaviour change. (The tests of the bounds the browser sets on a close and a freeze, and
   the harness's Chrome profile clean-up, went in first, on their own: #128.)
2. **Want and yield.** The rules above, with `SETTLE`, `HIDDEN_FOR` and `TENURE` set from PR 1's figures; hidden workers
   giving up their place in line. Tier 3.
3. **Docs**: docs/web.md's account of which tab runs the device, and the measured before and after.

## Test plan

- **Node harness (`web/test/worker.ts`)**, on a clock wholly the test's (`virtually`):
  - a hidden holder yields to a visible follower that wants, after `HIDDEN_FOR` and `TENURE`, and not before; a `{want}`
    heard early yields at `max(hiddenSince + HIDDEN_FOR, ranSince + TENURE)`;
  - the holder idle for longer than a silence before the tab switch (nothing heard from it): the visible tab still wants,
    and has the store;
  - the wanter closed mid-hand-over; a `{want}` crossing the holder's `{seen: true}`; a `{want}` from a script with every
    tab hidden: in each, every hidden worker back in line within `HEARD_WITHIN`, and the store held by someone, never
    left with nobody in line;
  - the yielding tab's own non-AGAIN ask, made as it yields: said to the next leadership, done once, never `Uncertain`;
  - the yielding tab's timers (an editor's seal, a client's dialling again) kept across its yield;
  - `drainAway` and a yield at once: no yield, the drain done;
  - `line.abort()` after the lock was granted: the callback returns at once, opening nothing;
  - a request given up while still in line: `contending` cleared, and the worker back in line as stepping aside ends;
    a `contend()` asked for while a request settles, made as it settles; one asked for as the store has failed, made only
    on the next ask;
  - the wanter closed right after the holder yielded: the `{want}` expired as the grace ends, the next hidden worker
    granted the lock keeping it, the store held within one second of the `{left}` (not `HEARD_WITHIN`);
  - a script saying `{want}` every 2 s with every tab hidden, for a minute: a holder running the node all along but for
    one second after each yield, at most one hand-over each `TENURE`;
  - the yielding worker's own grace: alone with no other worker, it has the store again one second after it yields;
  - a stale `{want}` of an ended leadership, replayed: nobody steps aside;
  - a holder stuck opening the store with its tab switched: no `{seen}` said, and it is given up on in the usual three
    silences;
  - a visible follower whose holder said `{left}`: it stops wanting it at once;
  - a worker granted the lock while a visible one wants, hidden: defers at once;
  - no worker opens a file of the store while another has one open (the fake OPFS refuses a second handle; the test
    also asserts no two workers ever hold handles at once, sampled at every step);
  - every acknowledged write is read back after any number of hand-overs (the wide fuzz extended with visibility
    changes as one more way holders go);
  - #36's at-most-once checks hold across hand-overs (the wide fuzz's outcome rules);
  - switching visibility every 100 ms for a minute makes at most one hand-over each `TENURE`;
  - no tab visible: no hand-over, whatever is wanted but by a script, and that one at most each `TENURE`.
- **Real Chrome (`web/test/tabs.ts`)**, headless with backgrounding on (the `held` Chrome), tabs brought to the front by
  CDP: the visible tab runs the node within `SETTLE + max(HIDDEN_FOR, what is left of TENURE)` + a hand-over of becoming
  visible, unloaded (OS starvation is no part of a headless CI run's bound; WING-PC's loaded run measures it); writes and
  live text across a hand-over, none lost; a call in flight across a hand-over faults "lost", once; a visible leader
  closed, the next tab served once the browser lets go (the bound test).
- **WING-PC, loaded** (`measure_leader`, from when leadership has settled): the visible tab's p95 for writes, live text
  and windows within 2 times the visible-leader case, and nothing over 1 s, where now one write waits up to 10 s; and the
  hand-over's own latency, loaded, reported separately.

### Bounds the browser sets (#128, tests only, before any of this)

- A leader's tab **closed**: the next tab is told the store is locked, never hung, never anything lost, until the
  browser lets go of the closed tab's lock; and has the store, and writes, once it has (seen by `navigator.locks.query()`
  from the next tab). No fixed time: the browser's teardown is the bound.
- A leader's tab **frozen**: its worker lets go itself; the next tab writes within one silence (`HEARD_WITHIN`) of the
  freeze; measured 110 ms on Linux.
