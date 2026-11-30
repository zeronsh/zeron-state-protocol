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
