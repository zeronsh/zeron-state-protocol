#!/bin/sh
# One of the repros here, of what upstream Odin gets wrong outside core:nbio that we work round (core:net, core:os:
# odinlibs' nbio/PATCHES.md, "Elsewhere in Odin"), built and run, and what it says judged against what is expected of
# the toolchain it is built with:
#
#   tests/upstream/run.sh <repro> pinned|latest
#
# Each repro prints "BROKEN: ..." or "FIXED: ...", or, if its head says "Crash: BROKEN", may crash for BROKEN; anything
# else is the repro's own failure. Its head says the platforms it means something on ("Platform:").
#
# pinned: with the release CI builds with ($ODIN, or the odin on PATH), against stock Odin. The control: it must say
# BROKEN, or it shows nothing any more, and it fails.
# latest: with the newest nightly ($ODIN), against stock. Information only, never a failure: FIXED is said plainly, as
# fixed upstream and what we may simplify; a repro that no longer builds or runs there is a warning.
#
# The repros of core:nbio's, and our nbio against them, are odinlibs' (its tests/upstream), as nbio is. A repro here may
# use nbio for what it reads back (core_net_set_option does), as ./x builds it: from .opm/pkg, which `opm sync` makes.
#
# What each said goes in the run's summary when there is one ($GITHUB_STEP_SUMMARY). Run by
# .github/workflows/upstream.yml, never by ./x test.
set -u
name=$1
mode=$2
ODIN=${ODIN:-odin}
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$(dirname "$here")")
src="$here/$name/main.odin"
[ -f "$src" ] || { echo "no repro $name"; exit 1; }
version=$("$ODIN" version 2>&1 | head -n 1 | sed 's/.* version //') # as dev-2026-12:709b1cf
EXE=
[ "${OS:-}" = Windows_NT ] && EXE=.exe
# Built in build/, inside the tree.
mkdir -p "$root/build"
dir=$(mktemp -d "$root/build/upstream-XXXXXX")
trap 'rm -rf "$dir"' EXIT
# What it reproduces: its first sentence, which may go on to the lines after the first, up to its marks.
what=$(awk 'NR == 1 || (/^\/\/ / && !/^\/\/ (Platform|Ours|Crash):/ && go) { sub(/^\/\/ (Reproduces )?/, ""); printf "%s%s", (NR > 1 ? " " : ""), $0; go = 1; next } { exit }' "$src" | sed 's/\.$//')
crash_is_broken=
grep -q '^// Crash: BROKEN' "$src" && crash_is_broken=1

say() { # to the log, and to the summary if there is one
	echo "$1"
	[ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$1" >>"$GITHUB_STEP_SUMMARY"
	return 0
}
fail() {
	say "- **FAILED** $name, $mode ($version): $1"
	echo "::error::$name, $mode ($version): $1"
	exit 1
}
inform() { # latest: never a failure
	say "- $name, $mode ($version): $1"
	echo "::warning::$name, $mode ($version): $1"
	exit 0
}

mkdir -p "$dir/$name"
cp "$src" "$dir/$name/main.odin"
if ! "$ODIN" build "$dir/$name" -out:"$dir/repro$EXE" -vet -strict-style -define:ODIN_NBIO_QUEUE_SIZE=256 -collection:pkg="$root/.opm/pkg" >"$dir/build.log" 2>&1; then
	cat "$dir/build.log"
	[ "$mode" = latest ] && inform "the repro does not build"
	fail "the repro does not build"
fi
"$dir/repro$EXE" >"$dir/out.log" 2>&1
code=$?
cat "$dir/out.log"
line=$(grep -E '^(BROKEN|FIXED): ' "$dir/out.log" | head -n 1)
verdict=${line%%:*}
if [ -z "$line" ] && [ "$code" != 0 ] && [ -n "$crash_is_broken" ]; then
	verdict=BROKEN
	line="BROKEN: it crashed, exit $code"
elif [ -z "$line" ] || [ "$code" != 0 ]; then
	verdict=
fi
detail=${line#*: }

case "$mode:$verdict" in
pinned:BROKEN) say "- $name ($what), stock, pinned ($version): still broken, as expected. $detail" ;;
pinned:FIXED) fail "the repro no longer shows it on the release it was made against. $detail" ;;
latest:BROKEN) say "- $name ($what), stock, latest ($version): still broken upstream. $detail" ;;
latest:FIXED)
	simplify="the part of odinlibs' nbio/PATCHES.md for it, and what we do round it, may be simplified once a release with it is pinned"
	say "- **FIXED UPSTREAM** in $version: $name ($what). $detail; $simplify."
	echo "::notice::FIXED UPSTREAM in $version: $name"
	;;
latest:*) inform "the repro exited $code, saying neither BROKEN nor FIXED" ;;
*) fail "the repro exited $code, saying neither BROKEN nor FIXED" ;;
esac
