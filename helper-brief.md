# Common brief for every helper agent (ZSP takeover 2)

You work for chat a40288b5 (me, "the owner"), which took over the Zeron State Protocol PRs of chat a2aef835. That chat's cloud
machine died at 2026-11-29 21:48 UTC and lost everything it had not pushed. **So push early and often**: push every commit that
builds to your branch on origin as soon as it builds and passes its package's tests, even mid-task. A lost machine
must lose nothing.

Repo: zeronsh/zeron-state-protocol. Main checkout: /home/user/zeron-state-protocol, which belongs to the owner, so don't work in it.
**Work in your own git worktree** under /home/user/wt/<your-name> (`git -C /home/user/zeron-state-protocol worktree add ...`).
Main moves as PRs merge (a4249ac at the start; d8096aa since #54 merged). Always rebase onto the CURRENT origin/main (`git fetch` first) before reporting.

## The user's mandate
Maximum correctness and security, and ZSP as fast as physically possible with the lowest CPU and RAM physically possible.
Event-driven everywhere, with no polling where an event can be had. No shortcuts. A reported caveat is unfinished work, so finish it.

## Rules
- **Branches:** never push to main. Force-push your PR's branch after a rebase (`git push --force-with-lease`). Rebase onto
  origin/main before you report ready.
- **Merge bar:** one full CI run on the exact head commit, green on Linux, macOS and Windows (the `test` workflow's pull_request
  run: since #70, a PR's branch gets no push run; main and `batch/**` still do), plus a clean adversarial review by Neon. The owner routes reviews; don't message Neon yourself unless
  told to.
- **Flakes are bugs.** Root-cause them. Never lengthen a timeout or a wait to make a test pass. `gh run rerun` and workflow
  dispatch are forbidden. Never push just to re-trigger CI.
- **Every fix gets a test that fails without it.** Show that it does, by reverting the fix locally and running the test.
- **Measure:** no regression in CPU, memory or latency. Where your change could affect them, measure before and after
  (`./x bench ...`) and report the numbers.
- **Commits:** the repo's message style is one sentence in plain words, as in `git log`. End every commit message with
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. PR bodies end with
  `🤖 Generated with [Claude Code](https://claude.com/claude-code)`. Never put anyone's email or personal details in commits,
  PRs, or requests to outside services. Don't post on GitHub except in our own repo's PRs, and never upstream (the user forbade
  more Odin issues).
- **Machines:** home-laptop (macOS, device aea3abfd-8efa-47a9-af9f-57a0cd266774) and WING-PC (Windows, e28bb443-c6d1-4fef-a45f-4f5375991443)
  may be used for testing through the Zeron `run_command` tool (load it with ToolSearch `select:mcp__zeron__run_command`).
  Use a temp folder named after you (e.g. /tmp/zsp-<name>-XXXX, or %TEMP%\zsp-<name>-XXXX), and remove it when done. Never touch
  others' folders there, such as /tmp/zsp-window-XKdQND or /tmp/cloexec3-vqCS4l.
- **This box has 8 cores, 15 GB RAM and ~120 GB disk, shared by many agents.** Run every heavy command through `slot`:
  `slot ./x test`, `slot ./x selftest`, `slot ./x sim 1000`, `slot ./x bench ...`, and any loop of repeated runs. It holds one of 3
  machine-wide slots. A single `odin test <pkg>` or `./x check` doesn't need it. Delete large build outputs you no longer need.

## Toolchain (installed)
odin (dev-2026-11, as CI uses), lune, luau, lld, wasm-ld, node 24 and google-chrome are all on PATH. Commands: `./x check`,
`./x test`, `./x selftest`, `./x sim N`, `./x nat`, `./x bench <what>` and `./x crash`. Read `x` for the rest.
`odin test <pkg> $STRICT $SMALL -define:ODIN_TEST_NAMES=pkg.test_name` runs one test; see how `x` builds them.

- **Node on Windows: a known Node bug, not ours.** Node 24.11.1 on WING-PC can die at exit with `Assertion failed: !(handle->flags & UV_HANDLE_CLOSING), file src\win\async.c, line 76`. It did once, in web-end_to_end, during #33's run on 2026-11-30.
  - It is nodejs/node#56645: Node calls `uv_async_send` after `uv_close`, typically on `process.exit` while fetch (undici) sockets are still open.
  - Bisected to Node's V8 update (nodejs/node#54077). Node 20 and 22 are unaffected; it is reported on 23.x, 24.4 to 24.10 and 25.0.
  - It was fixed by nodejs/node#61999, shipped in Node 24.20.0 and 26.7.0 (in no 22.x). CI uses 24.22.3, and web/package.json needs >=24.15.
  - **On WING-PC and home-laptop, use Node 24.22.3 (what CI uses), never an older 24.x.** 24.11.1 is below package.json's minimum and has this bug.
  - If that assertion appears on 24.20 or later, it's a new finding: report it.

## Context
- The predecessor's whole chat is in /tmp/claude-1000/-home-user-zeron-state-protocol/41ae656f-7b33-4736-9515-fc65d55265a6/scratchpad/chat.txt
  (594 messages, ~880 KB; messages are delimited by `===== #N role time`). **Grep it for your PR number and topic** and read every
  message about it: it holds the review findings, the decisions, and what was tried. Notes on it, by PR, are being written to
  notes_00-03.md, notes_04-07.md and notes_08-10.md in the same folder, and may be there by the time you look.
- PR bodies (`gh pr view N`) are detailed. Read yours whole.
- Neon is the adversarial reviewer. Its findings are named like P56-1 or P16R3-1.
- Chat ac2af044 owns zsp's send window and live text (#19, #41, #51, #52, #59, #61: zsp/window.odin, zsp/sim_test.odin, live
  text). Note that `window_open` now sets s.window.shut when it returns false, so it isn't a pure check. If you must change its
  files, tell the owner first.

## Reporting
Your final reply goes to the owner. Make it complete and exact:
- the branch and head SHA, and that it's pushed;
- what changed and why;
- each fix's test, and proof that it fails without the fix;
- local results (check/test/selftest/sim);
- CI status on the exact head: wait for both runs to finish, using `gh run list --branch <b>` and `gh run watch`;
- measurements;
- anything not finished, stated as unfinished.
If CI fails, root-cause it before reporting. Don't stop at "pushed, CI running" unless told to.

## Lessons from the last owner's agents
- **Never use `git stash`.** All worktrees share one stash list, and one agent's pop once took another agent's stash.
- Keep your own scratch files (PR description drafts, logs) in your own subfolder of the scratchpad, `scratchpad/<your-name>/`.
  Two agents once overwrote each other's PR descriptions.
- Before pushing, check that your local runs actually passed. Never chain a push onto a test command.

## GitHub API rate limit (from the coordinator, binding)
The token's 5,000 calls an hour are shared by every agent, and polling CI used them all up once.
- Never poll a PR's CI more often than once every 5 minutes.
- Prefer a single `gh pr checks <n> --watch --interval 300` (run it in the background), or a single check when you expect the run to
  be done (a full run takes 25–40 min). Don't loop over `gh run list` / `gh run view`.
- Don't fetch logs or jobs for green runs. Fetch a failed job's log ONCE, and save it locally under your scratch folder.
- Only the agent that owns a PR watches its CI. Never watch another agent's PR.

## New process (approved by the user, 2026-11-30): binding from now on
- **No new PRs.** We cap open PRs at about 8 and are well over. Finish yours and get it merge-ready. Keep further work on a pushed
  branch, without opening a PR, until the owner says there's room.
- **The owner merges**, in hourly batches: a chain of ready PRs rebased onto main, CI on the tip, then a fast-forward. "Ready" means
  green CI on the exact head plus a reviewer's sign-off. Tell the owner when yours is ready; don't wait for it to merge.
- **Run the platform suites on the user's machines before pushing a change of substance**, so that CI is rarely red: `./x test` on
  home-laptop (macOS) and on WING-PC (Windows), each in your own temp folder, deleted after. Only ONE full suite at a time per machine,
  through its lock:
  - macOS: in one `run_command`, `mkdir /tmp/zsp-suite.lock 2>/dev/null && echo <name> > /tmp/zsp-suite.lock/owner && echo GOT || cat /tmp/zsp-suite.lock/owner`.
    If you got it, run the suite with background:true, as
    `trap 'rm -rf /tmp/zsp-suite.lock' EXIT; cd <your folder> && ./x test > suite.log 2>&1; echo rc=$?`,
    and read it with command_output. If you didn't get it, try again in ≥5 min.
  - Windows (PowerShell): `New-Item -ItemType Directory "$env:TEMP\zsp-suite.lock" -ErrorAction Stop` takes it, and fails if it's
    held. Write your name into an `owner` file inside it. Release it with `Remove-Item -Recurse "$env:TEMP\zsp-suite.lock"` in a
    finally block after the suite, in the same background command. `x` runs under Git Bash there, as CI does.
  - A lock older than 2 h whose owner is no longer working on it is stale. Say so to the owner rather than removing it yourself.
  - For a small change that the platform runs already cover, the local suite before a push is optional. Use judgement: CI and the
    reviewers are the gate.
- **Fold** tiny related fixes into an existing PR of yours rather than opening another.

## SUPERSEDES the batch rules above: the tiered merge model (user's choice, 2026-11-30)
- **The owner merges a PR with `gh pr merge --rebase` as soon as it's READY.** There's no waiting for CI, no batches, and no rebasing
  of other PRs. CI still runs and still matters: if main goes red, fixing it is top priority.
- **READY means:** the tests for what the PR touches pass locally. Platform-specific code (Windows or macOS paths, nbio backends,
  files_*, interfaces_*) ALSO needs those tests run on WING-PC or home-laptop, behind the suite lock. Tell the owner the moment yours is
  ready, with the head SHA, what you ran, and where.
- **Tier 3 needs one pool reviewer's sign-off on the commit BEFORE merge.** A mistake there is silent and permanent. Tier 3 is any
  change to:
  - the wire format: message encoding, frame layouts, the SPEC wire sections;
  - crypto, keys, rosters or rights: keys.odin, roster.odin, aead, noise, cell signing and checking;
  - on-disk format or durability ordering: store, lazy, tree, disk, log, the fsync and checkpoint paths, the OPFS/web store, and nbio
    file I/O.
  Everything else merges at once, tests included, and gets a post-merge audit. Findings become fix-forward PRs.
- **Keep PRs small,** typically a few hundred lines. Split a big one into a stack of small ones where the pieces stand alone.
- **New PRs are allowed again** under these rules, but keep them small and finish what you have first.
- **This box is overloaded** (load 18 on 8 cores, and slot waits of 45+ min). "Tests for what it touches" means the packages and suites
  your change touches, e.g. `odin test pipe`, `odin test host -define:ODIN_TEST_NAMES=...`, one web test file, or the end-to-end tests
  you changed. It does NOT mean a full `./x test` + selftest + sim for every push. Run a full suite only when the change is broad.
  The sim stays required for zsp session or store logic. Kill queued `slot` jobs you no longer need.
- **State that matters is pushed, never left only on this machine.** That means your progress notes, reports, the reasoning behind
  a design, and measurements: put them in your PR body, or commit them to your branch. A local scratch file is a working copy only.
  The owner's own state is on the orphan branch `audit-log` (HANDOFF.md, audits.md, helper-brief.md).
- **home-laptop needs the FULL suite before pushes (from the coordinator).** It has no lune on PATH, and the browser tests don't find
  its Chrome by default. For each run, put lune 0.11.1 (lune-0.11.1-macos-aarch64.zip, the same URL as CI) into YOUR temp folder and
  on PATH. There is NO Chrome in /Applications there (checked). So download Chrome for Testing into your temp folder, e.g.
  `npx -y @puppeteer/browsers install chrome@stable --path <tmp>/cft`, and set `CHROME=<path to its Google Chrome for Testing binary>`,
  which web/test/chrome.ts honours. Then the whole of ./x test runs there. Remove all of it
  with your temp folder afterwards. Say in your report exactly which suites ran.
- **Never write a shell heredoc unquoted when its text has backticks or $:** use <<'EOF'. The owner's unquoted one once ran ./x test by
  accident.
- **Never kill by a broad pattern** (`pkill -f "build/.*-test"`, `killall odin`, and so on): other agents' runs match it too. One agent's pkill
  did kill others' test runs once. Kill only the PIDs you started, or match on your own worktree's path.
- **A gh 401 ("bad credentials") is transient:** the token rotates. Wait a few minutes and try once again; don't loop.
- **The suite locks are first come, first served.** Before trying a machine's lock, JOIN ITS QUEUE once:
  - macOS: `mkdir -p /tmp/zsp-suite.queue && touch /tmp/zsp-suite.queue/$(date +%s)-<name>`.
  - Windows: `New-Item -Force -ItemType Directory "$env:TEMP\zsp-suite.queue"`, then a file named `<unix seconds>-<name>` in it.
  Only take the lock when your file sorts FIRST (oldest) in the queue. Delete your queue file when you take the lock. Remove stale
  entries only if they're yours. Don't hold a lock across several runs: take it per run, and release it in between.
- **Holding a machine's lock means the machine is reserved: nothing else runs there, not even a single package's tests.** Measurements
  (e.g. chat ac2af044's loaded-macOS window runs on home-laptop) take the lock for their whole duration.


## Priority slot (close-out, 2026-12-01)
`SLOT_PRIO=1 slot CMD` may also take a reserved slot "p". Use it ONLY when the owner says so, for a CRITICAL or HIGH fix's test run. Everything else uses plain `slot`.


## home-laptop offline (2026-12-01)
home-laptop is offline. Don't queue for it or wait on it. macOS coverage comes from main's CI macOS job; a macOS-specific change waits for that job on main.
