# tab-load: why tab tests time out on WING-PC under load (notes in progress, diagnosis branch only)

Load: 20 `node -e "for(;;){}"` at normal priority on WING-PC's 20 logical CPUs. Fails on main and on #36 alike:
tab_away_back (4/6 main), tab_frozen_next, tab_hidden_durable, tab_discarded_draining.

## tab_frozen_next, traced (commit 425b60d, worker preamble logging locks and channel traffic, Date.now() % 1e6)
- `last` (the visible page) answers evaluate() in 2-11 ms all along: it is not starved.
- 194838 the frozen page's worker hears {away} and leaves the line; 194841 the leader's page is closed (Target.closeTarget).
- The leader's worker logs nothing after that (no {away}, no {left}, no lock let go), and the store's lock zsp:fn is
  never granted to `last` in the 10 s the test waits: the closed leader's worker or renderer keeps the Web Lock.
- `last` redials its pipe every 3 s (HEARD_WITHIN) and probes ({anyone}) at +6 s; nobody answers.
- So the hand-over waits on a closed background tab's renderer finishing its teardown, which under this load takes > 10 s.
- Chrome is launched with --disable-renderer-backgrounding, so this is not Chrome lowering a background renderer's priority.
- Linux, 2 CPUs pinned with 4 spinners (taskset): passes in 1.6 s; not reproduced.

## Next
- Trace pagehide on the closed page (07babcc), and sample the test Chrome's processes (priority, CPU, exit time) during a
  loaded run, to see what holds the lock: the worker thread, the renderer process, or the browser's teardown.

## Status when #36's review findings took precedence (paused)
- Not yet root-caused. The one loaded trace says the closed leader's Web Lock outlives its page by > 10 s while the visible
  tab is responsive; whether the worker thread, the renderer or the browser's teardown holds it is the next question.
- Plan for the next WING-PC turn (queue, then lock, one run, release): run tab_frozen_next at 07babcc under the same load,
  with pagehide traced and the test Chrome's processes sampled (pid, type, priority, CPU, exit time) every 300 ms.
- Linux cannot show it so far (taskset 2 CPUs + 4 spinners: 1.6 s, passes); Windows' scheduling of a closing renderer is
  the suspect, but that is a guess until the sample says.

## Run of e99f195 under load (4 of tab_frozen_next: 9.2 s, 7.1 s, 1.3 s, 10.6 s; unloaded 0.4 s)
- navigator.locks.query() from the visible tab, every 250 ms: after the leader's page is closed (170873), the store's lock
  zsp:fn stays held by the closed leader's worker (client 0E918E4D), with a pipe lock of its, for 8.6 s; the visible tab's
  worker waits in line all that while, and has it at 179459.
- The test Chrome's processes, sampled: one renderer (pid 14544) outlives the close by the same 8.5 s, using 63 ms of CPU
  meanwhile, and is gone between 178958 and 179358: the lock is let go of as that process exits, and not before. Its
  priority class reads Normal (Chrome runs with --disable-renderer-backgrounding).
- WING-PC is an i7-12700KF: 8 P-cores (16 threads) and 4 E-cores. Next: whether Windows throttles the dying renderer
  (EcoQoS, read by GetProcessInformation(ProcessPowerThrottling)), and its threads' priorities, sampled every 200 ms.

## a86ccab under load (5 runs: 11.0, 2.1, 10.4, 1.5, 2.3 s)
- The closed leader's worker is told {away} 1 ms after its page's pagehide, every time; and every time the store's lock
  stays its until Chrome tears the worker down: 0.24 s at best, 9.5 s at worst, under load. Nothing the worker says
  after it begins to leave reaches anyone (what it posts on a BroadcastChannel as it is terminated is lost).
- Locally (6c5b375, each line of the leader's worker after {away} said to the test's server by synchronous XHR): the
  worker gets as far as the first file flush of closeNow (1 ms), and is then terminated: browser.ts's away() posts {away}
  and terminates the worker at once, as the page is closed and its document goes. So the node is never closed by the
  worker, and the store's lock and files are let go of only as Chrome tears the worker down.
- Next (a8ff5d6, SWALLOW=1): with the leader's worker never hearing {away}, so doing no synchronous file work as it is
  killed, is the teardown under load as slow? If not, the product's own work as it is killed is what holds the store.

## a8ff5d6 under load, the leader's worker hearing {away} (odd) or never (even, SWALLOW=1)
- Hand-over (the leader's page closed to the next tab's worker having the store's lock): 6492, 6, 4641, 4918, 6798,
  6067, 6079, 0 ms. Swallowing {away}, so that the dying worker does nothing at all, does not make it quick: what holds the
  store is Chrome tearing the closed tab down, not anything the worker does as it goes.
- Bimodal, nothing or 4.6-6.8 s: as if the dying tab's renderer ran only when Windows boosts a thread that has been ready
  and not run for about 4 s (the balance set manager), i.e. as if it ran below the spinners' priority. Next: spinners at
  BelowNormal, and the test Chrome's threads' priorities sampled.

## Root cause (a8ff5d6 under load, spinners at BelowNormal and at Normal, the test Chrome's renderers' threads sampled)
- Spinners at BelowNormal, so below every Normal thread of Chrome's: hand-over 7906, 4772, 8, 4824 ms. At Normal: 5479,
  (failed, > 10 s), 5484, 5692 ms. So it is not that Chrome's Normal threads lose a fair share to the spinners.
- In every slow run, one renderer of the test Chrome has every thread drop to base priority 4 (IDLE_PRIORITY_CLASS) within
  50-170 ms of the leader's page being closed, lives on 5-5.5 s, and exits; and the next tab's worker has the store's lock
  within 100-230 ms of that exit, and never before:
    run 1: closed 373693; renderer 26036 at base 4 from 373860, gone after 378949; lock had 379172.
    run 3: closed 438999; renderer 33296 at base 4 from 439073, gone after 444335; lock had 444483.
    run 4: closed 462550; renderer 12340 at base 4 from 462594, gone after 468142; lock had 468242.
- So: Chrome drops the renderer of a tab being closed to idle priority (whatever --disable-renderer-backgrounding says);
  with every core busy at any higher priority, that process runs only as Windows boosts a thread starved for about 4 s,
  and it takes one or two of those to exit; the store's Web Lock (and its files) are the closed tab's worker's until then.
  The worker never lets go of them itself: browser.ts posts {away} and terminates it at once, so it is cut off a
  millisecond in (after its first flush, seen locally by synchronous XHR), and with SWALLOW=1, doing nothing at all, the
  hand-over is as slow. Unloaded, the same exit takes tens of milliseconds, which is why nothing shows without load.
- It is the product's hand-over, not the test: the next tab cannot have the store until a closed tab's process exits.

## Option 1 tried (the worker told to go lets go of the store itself, browser.ts waiting for it to say so, LEAVING 1 s)
Linux Chrome, a new test tab_closed_lets_go (the leader's worker's files counted by the files() preamble, the next tab
listening on the store's channel for {left}), on main and with option 1:
- Leader's tab closed: on main AND with option 1, its worker closes 1 of the 14 files it opened before it is gone; {left},
  said before it closes them, is heard. So as the tab closes, Chrome tears the document down right after pagehide and
  stops its worker forcibly, within about a millisecond, whether or not browser.ts waits for it: nothing the page or the
  worker does can buy the worker the time to let go of the store. After a close, the store is let go of only as the browser
  tears the closed tab down: the bound is the browser's.
- Leader's tab frozen: on main, every file closed by the worker itself, {left} heard, the next tab writing 110 ms on: an
  explicit terminate() runs the {away} already sent to completion first, as browser.ts's comments say Chrome does. With
  option 1, no terminate(), the worker is frozen with its tab part way through leaving, the store held, and the next tab
  is never answered (the page's LEAVING timer cannot fire in a frozen page). Option 1 is worse there.
- So option 1 is not a fix: main's way (tell, then terminate at once) is already the quickest a browser allows for a tab
  put away, and nothing shortens it for a tab closed. Option 3 (tests stating the browser's real bound) is what is left,
  with option 2 decided by the measurement of a hidden leader.

## The backgrounded-leader measurement (WING-PC, real Chrome with windows, no background flags; 9ecd421)
A visible tab writing (one row each, ack latency), typing (one character each, shown live by another client of the same
tab) and opening windows (50 of 200 rows, a client of its own each), its device's leader either a hidden tab of the same
window, or visible, in a window of its own beside it.
- Idle, run 1: write ack p50/p95/max 1.6/22.8/220.4 ms hidden against 1.1/3.6/4.6 visible; live text 4.8/5.9/72.1 against
  4.7/5.5/8.3; window open 4.8/8.6/17.3 against 4.8/5.3/5.4.
- Idle, run 2: write ack 7.2/31.0/143.2 hidden against 1.1/1.8/5.2 visible; live text 5.0/114.9/260.1 against 4.9/5.4/5.5;
  window open 4.8/5.7/13.2 against 4.9/5.6/5.6.
- Under load (20 spinners, Normal): neither run finished in the harness's three minutes (60 writes, 60 characters and 30
  windows, each config); which phase stalled was not recorded. c345b71 says each figure as it is had, within a 20 s
  budget per phase, the visible leader first, unfinished samples counted: the next WING-PC turn runs it.

## The loaded measurement (779b85b, two runs, then %TEMP%\zsp-tabload-1l1ces deleted)
Leader hidden: writes acknowledged in 15 s 7 and 23 of 60, one waited 9840 / 6647 ms (acknowledged 13.8 / 5.6 s after it
was made: queued, not lost); characters shown 12 and 6 of 60, one waited 6837 / 10600 ms; windows 13 and 5 of 30, one
waited 1191 ms; the hidden leader's device worker, beating every 100 ms, went 7944 / 6832 ms without a beat, 1 to 3
gaps over 1 s in each phase. Leader visible, same load: everything done, write ack p95 5.6 / 1.7 ms, live text p95 5.6 /
5.4, windows p95 5.2 / 5.2, longest gap between beats 117 / 116 ms. In docs/design/tab-leadership.md (PR #114).
