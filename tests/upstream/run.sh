#!/bin/sh
set -u
name=$1
mode=$2
ODIN=${ODIN:-odin}
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$(dirname "$here")")
src="$here/$name/main.odin"
[ -f "$src" ] || { echo "no repro $name"; exit 1; }
version=$("$ODIN" version 2>&1 | head -n 1 | sed 's/.* version //')
EXE=
[ "${OS:-}" = Windows_NT ] && EXE=.exe
mkdir -p "$root/build"
dir=$(mktemp -d "$root/build/upstream-XXXXXX")
trap 'rm -rf "$dir"' EXIT
what=$(sed -n 's/^REPRODUCES :: "\(.*\)"$/\1/p' "$src" | sed 's/\.$//')
crash_is_broken=
grep -q '^CRASH_IS_BROKEN :: true$' "$src" && crash_is_broken=1

say() {
	echo "$1"
	[ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$1" >>"$GITHUB_STEP_SUMMARY"
	return 0
}
fail() {
	say "- **FAILED** $name, $mode ($version): $1"
	echo "::error::$name, $mode ($version): $1"
	exit 1
}
inform() {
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
