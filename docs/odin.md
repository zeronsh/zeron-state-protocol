# Odin: the toolchain, and what of it we keep as our own

## The toolchain is pinned

Everything here builds with one Odin release, the one `odin.toml`'s `[toolchain]` pins (`./x odin-release` says it).
That line is the only place it is said: opm installs it, checked against the sha256 `odin.lock` has of it, for `opm
build` and for CI (`.github/actions/opm`, which puts it on PATH). Moving it is that line and `odin.lock`, which `opm
sync` rewrites with the release's commit and checksums.
It is moved deliberately, by a pull request that does nothing else, and only once everything passes on the new
release: `./x check`, `./x test` and `./x selftest` on all three platforms, as CI runs them, and the benches no worse
(`./x bench streams`).

Each night, `.github/workflows/upstream.yml` builds and runs `./x check` and `./x test` with the newest release and the
newest nightly, beside the pinned release as the control. It fails loudly on any breakage, so that what a move would
meet is known before it is made.

When the pin moves, go through odinlibs' [nbio/PATCHES.md](https://github.com/zeronsh/odinlibs/blob/main/nbio/PATCHES.md),
*Elsewhere in Odin*, for what the new release fixes:
- The `./x check` guard for `map_entry` and the pointers of `map_insert` and `map_upsert` (`tests/odin_lint.py`) was
  for odin-lang/Odin#8642, which odin-lang/Odin@b1acc19 fixes, in dev-2026-12. `tests/upstream/odin_8642` said FIXED
  against that release, and was retired with the move to it. The guard is kept for now, and may go in a pull request
  of its own (docs/backlog.md). Our nbio's lookup-then-assign may stay either way.
- The `.Trunc` guard and `host/files_test.odin`'s open-then-truncate stay until a release fixes odin-lang/Odin#8646.
- `host/interfaces_bsd.odin` may give way to core:net's `enumerate_interfaces`, which dev-2026-12 fixes with b1acc19.
  It need not.

## Our event loop is ours, in odinlibs

nbio, ZSP's event loop, was taken from `core:nbio` at the release above and kept here, in `nbio/`. It is now
[odinlibs](https://github.com/zeronsh/odinlibs)' `nbio`, the one ZSP depends on (`odin.toml`, imported as
`pkg:github.com/zeronsh/odinlibs/nbio`): so that a program that links ZSP and odinlibs' `async` (as Zeron does) has one
nbio, and one event loop to a thread, where two copies would each have their own. Every change of ours to it, and every
fix of ZSP's since, is in its `nbio/PATCHES.md`; its `nbio/UPSTREAM.md` says how upstream's changes are brought in, by
hand, never wholesale. Its tests, and a repro of each PATCHES.md entry (its `tests/upstream`, against stock with the
pinned release and the newest nightly, and against ours, each night), run in odinlibs' CI, on Linux, macOS and Windows;
and on Windows its CI runs `nbio_wake_late_under_load` against ours after the tests, as nothing else sees a wake gone
back to waiting for a core.

ZSP still holds nbio to its own guards: `./x check`'s lint (`tests/odin_lint.py`) holds every package imported from a
dependency, as opm installs it in `.opm/pkg`, to what it holds ZSP's own code to (and fails if one is not installed);
`host/`'s tests run whole hosts on it, many loops side by side, on every platform; and on Windows `./x test` runs
odinlibs' `nbio_wake_late_under_load` against the nbio `odin.lock` pins, last and alone (wake-under-load).

What ZSP builds with is the commit `odin.lock` pins, its contents checked against the hash there; `opm sync --locked`
installs it, and `./x` runs it first. A change to nbio is made in odinlibs, released there, and taken here by moving the
dependency in `odin.toml` (`opm update odinlibs`, or a new `version`), in a pull request whose `./x test` passes on all
three platforms. To work on both at once, `opm link odinlibs ../odinlibs` builds ZSP against a checkout of your own
(`.opm/links.toml`, never committed), and `opm unlink odinlibs` goes back to the lock's.

`tests/upstream` here keeps the repros of what is broken outside `core:nbio` that ZSP works round (core:net's
`set_option`, core:os's `.Trunc` on Windows), which the nightly job runs against stock Odin with the pinned release (the
control: still BROKEN, or the repro shows nothing any more, and the run fails) and with the newest nightly (information
only: "FIXED UPSTREAM" says what we may simplify when the pin next moves).

Anything else found wrong upstream goes into odinlibs' PATCHES.md as fixed there, with upstream status "no issue".
Nothing is posted upstream.
