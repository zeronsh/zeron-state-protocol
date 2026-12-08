#!/bin/sh
# Everything there is to do here: ./x [check|test|selftest|selftest crash|build|wasm|web|sim|crash|bench [find|edits|mirror|web|partial|streams|log|timers|stalls|aead|calls]|nat|slow|odin-release]
set -eu
cd "$(dirname "$0")"
mkdir -p build
for d in /opt/homebrew/opt/lld*/bin /usr/local/opt/lld*/bin; do # Homebrew keeps wasm-ld to itself
	[ -d "$d" ] && PATH="$PATH:$d"
done
PYTHON=python3
RAN=$(pwd)/build/ran
command -v python3 >/dev/null || PYTHON=python
EXE=
[ "${OS:-}" = Windows_NT ] && EXE=.exe
# An event loop's ring of 256 rather than 2048: the kernel finds the smaller run of memory it wants even when it is
# fragmented, as on busy machines where a big one at times could not be had; what does not fit waits its turn.
FLAGS="-vet -strict-style -define:ODIN_NBIO_QUEUE_SIZE=256"
# What ZSP depends on (odin.toml): nbio, the event loop, from github.com/zeronsh/odinlibs, imported as
# `pkg:github.com/zeronsh/odinlibs/nbio`. opm puts each at the commit odin.lock pins, its contents checked against the
# hash there, in .opm/pkg, which each build here is given as the `pkg` collection; or at a checkout of your own, should
# you `opm link odinlibs <dir>`. odin-release, which only reads odin.toml, needs none.
OPM=${OPM:-opm}
case "${1:-test}" in
odin-release) ;;
*)
	if ! command -v "$OPM" >/dev/null; then
		echo "./x needs opm, which puts what ZSP depends on in .opm/ (github.com/zeronsh/opm: see its README to install it, or say where it is in \$OPM)"
		exit 1
	fi
	"$OPM" -q sync --locked
	;;
esac
STRICT="$FLAGS -collection:pkg=.opm/pkg"
SIZED=zsp.review_little_room_whatever_quiet,zsp.review_little_room_pack_before_extent,zsp.review_little_room_small_writes_no_checkpoint # run at full size too
TESTING="-define:ZSP_CALL_ALIVE=1000" # what the end-to-end tests wait on, made short
SMALL="-define:ZSP_SEGMENT=262144 -define:ZSP_LOOSE=12 -define:ZSP_ALIKE=3 -define:ZSP_GC_HOT=4 -define:ZSP_GC_DEAD=1 -define:ZSP_EXTENT=131072 -define:ZSP_LOG_BLOCK=16384 -define:ZSP_LOCAL_KEEP=0" # so that tests roll and reclaim segments
ROLL="-define:ZSP_SEGMENT=65536" # smaller still, and all else as it follows from that

# The relay for speed, with WebAssembly's 128-bit vectors, which Workers have: what it does is mostly ChaCha20-Poly1305.
wasm() {
	odin build relay/wasm -target:js_wasm32 -o:speed -target-features:simd128 -out:relay/src/relay.wasm -no-entry-point $STRICT \
		-extra-linker-flags:"--strip-all -z stack-size=262144 --stack-first"
}

# A device's node for browsers and Node, and one with small segments, so that test/store.ts rolls and drops them often.
web_wasm() {
	odin build web/wasm -target:js_wasm32 -o:size -out:web/src/node.wasm -no-entry-point $STRICT \
		-extra-linker-flags:"--strip-all -z stack-size=262144 --stack-first"
}
web_small() {
	odin build web/wasm -target:js_wasm32 -o:minimal -out:build/node-small.wasm -no-entry-point $STRICT $SMALL \
		-extra-linker-flags:"--strip-all -z stack-size=262144 --stack-first"
}
# What package.json's lock pins, in node_modules: once, kept until removed. npm's errors said, not its chatter (--silent
# said none, so that a failed install ended ./x test with no word of why); and an install that failed removes what it
# left, which would be taken for one done the next time.
npm_deps() {
	[ -d "$1/node_modules" ] && return
	(cd "$1" && npm ci --loglevel=error --no-audit --no-fund) && return
	echo "FAIL npm ci in $1/: see npm's error above"
	rm -rf "$1/node_modules"
	return 1
}
web_deps() { npm_deps web; }
relay_deps() { npm_deps relay; }
stale() { # whether a file is older than any Odin it is built from
	[ ! -f "$1" ] || [ -n "$(find zsp find pipe web/wasm -name "*.odin" -newer "$1")" ]
}

# As many Odin compiles at once as there are cores, and no more: each already compiles on every core, and wants up to a
# gigabyte or so while it does. All of ./x test's at once, some twenty, came to 14 GB on 4 cores, of the 16 GB of
# GitHub's Linux runner, which was at times lost for want of the rest; one at a time for each core, 4.6 GB.
COMPILES=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)

# Runs what follows holding one of COMPILES places to compile in, waiting for one to be free: each a directory under
# build/compiling, which mkdir makes, or fails to as another holds it, at once and on every platform.
compiling() {
	while :; do
		slot=0
		while [ $slot -lt "$COMPILES" ]; do
			if mkdir build/compiling/$slot 2>/dev/null; then
				ended=0
				"$@" || ended=$?
				rmdir build/compiling/$slot
				return $ended
			fi
			slot=$((slot + 1))
		done
		sleep 0.2
	done
}

# A package's Odin tests, built holding a place to compile in, then run once the compiler is gone: `odin test` keeps
# its compiler, and all it took, waiting for as long as the tests run, which on a runner is minutes.
tested() { # <package> <binary> <flag...>
	package=$1
	binary=$2
	shift 2
	compiling odin build "$package" -build-mode:test -out:"$binary" "$@" && "$binary"
}

end_to_end() {
	relay_deps
	$PYTHON tests/end_to_end.py "$@"
}

# The relay as Rivet actors (relay/rivet, an opm project of its own): its disk over SQLite held to what a disk must do,
# at full size and with small segments, its front's tests, built, and run with devices against a Rivet engine, RIVET_ENDPOINT's or one
# docker starts, or skipped with neither (relay/rivet/test.py says which). The web devices it runs are web_wasm's.
relay_rivet() {
	if [ -n "${ZSP_FAIL:-}" ]; then
		echo "relay-rivet: failing, as ZSP_FAIL asks"
		return 1
	fi
	(cd relay/rivet && mkdir -p build && "$OPM" -q sync --locked && "$OPM" test disk -out:build/disk-test && "$OPM" test disk $ROLL -out:build/disk-test-roll &&
		"$OPM" test relay -out:build/relay-test && "$OPM" build src -out:build/zsp-relay-rivet -debug) || return 1
	$PYTHON relay/rivet/test.py
}

# The web client and node: on their own, against the other clients, beside zspd devices, and in a browser. Side by side,
# each saying what it has to say at its end.
# Waits for each `pid:name` given, saying in the file first given each that ended otherwise than well: as one killed
# before it could say so itself, which a bare `wait` would let pass.
joined() {
	into=$1
	shift
	for j in "$@"; do
		wait "${j%%:*}" || echo "${j#*:}" >>"$into"
	done
}

# The repro of a wake late where every core is busy, odinlibs' (its tests/upstream), built against the nbio ZSP is
# built with, which must say FIXED: as odinlibs' tests/upstream/run.sh runs it against ours, but with nbio from the
# `pkg` collection, and built here, not in .opm/, which is opm's.
wake_under_load() {
	if [ -n "${ZSP_FAIL:-}" ]; then
		echo "wake-under-load: failing, as ZSP_FAIL asks"
		return 1
	fi
	# In a folder of its own, gone once it has run, so that no lint ever finds it.
	repro=$(mktemp -d build/wake-under-load.XXXXXX)
	wake_repro "$repro"
	r=$?
	rm -rf "$repro"
	return $r
}
wake_repro() {
	sed 's|^import "core:nbio"$|import nbio "pkg:github.com/zeronsh/odinlibs/nbio"|' \
		.opm/pkg/github.com/zeronsh/odinlibs/tests/upstream/nbio_wake_late_under_load/main.odin >"$1/main.odin" || return 1
	if ! grep -q '^import nbio "pkg:github.com/zeronsh/odinlibs/nbio"$' "$1/main.odin"; then
		echo "wake-under-load: odinlibs' repro imports no core:nbio to swap for odinlibs' nbio"
		return 1
	fi
	odin build "$1" -out:"$1/repro$EXE" $STRICT || return 1
	said=$("$1/repro$EXE") || { echo "$said"; echo "wake-under-load: the repro failed"; return 1; }
	echo "$said"
	case "$said" in
	FIXED:*) ;;
	*)
		echo "wake-under-load: odinlibs' nbio no longer wakes a loop at once where every core is busy"
		return 1
		;;
	esac
}

# Runs what follows its name, saying in build/failed that it failed if it did, and goes on: so that one run says all
# that fails, and fails if anything did.
step() {
	name=$1
	shift
	ran "$name"
	"$@" || echo "$name" >>build/failed
}

# Says in build/ran that a test of that name is run: what ./x selftest holds ./x test to, each of them made to fail.
# What only builds is not in it.
ran() {
	echo "$1" >>"$RAN"
}

# The Odin tests named, and, when ./x selftest sets ZSP_FAIL, their package's that fails for it.
named() {
	echo "$1${ZSP_FAIL:+,${1%%.*}.runner_says_what_fails}"
}

# What odin.toml says of its [section], as key = "value" or key = [...]: the Odin release that is pinned there, the one
# place it is said (see docs/odin.md), and what opm builds with.
toml() {
	awk -v section="[$1]" -v key="$2" '/^\[/ { inside = ($1 == section) } inside && $1 == key { sub(/^[^=]*= */, ""); sub(/ *#.*$/, ""); gsub(/^"|"$/, ""); print; exit }' odin.toml
}

web_test() {
	cd web
	# Each said failed should it fail: web_test runs as part of `... || echo web`, where sh ignores set -e, so a test
	# that failed and was not said so would pass.
	for t in client node node_given worker "vectors ../vectors/vectors.json" streams ask utf8 store_cases mirror_edge package udp find_memory hold ws_close credential renew local; do
		set -- $t
		ran "web-$1"
		node "test/$1.ts" ${2:+"$2"} || echo "web-$1" >>../build/failed
	done
	pids=
	for t in text mirror_model mirror_interop store end_to_end browsers; do
		args=
		[ $t = store ] && args=../build/node-small.wasm
		ran "web-$t"
		(node test/$t.ts $args >../build/web-$t.log 2>&1 || echo web-$t >>../build/failed) &
		pids="$pids $!:web-$t"
	done
	joined ../build/failed $pids
	for t in text mirror_model mirror_interop store end_to_end browsers; do
		cat ../build/web-$t.log
	done
}

# That ./x crash, as the nightly sweep runs it, fails, saying each seed that fails as the one command that runs it
# alone, and one that hangs: seed 5 of each sim, and of the kill loop, made to fail, and the host's sixth to hang. Part
# of ./x selftest, and on its own as ./x selftest crash, as CI runs it on macOS and Windows, where the sweep runs too.
crash_selftest() {
	hang=host.power_cuts_lose_nothing_the_host_counted_on
	if ZSP_SWEEP_FAIL=5 ZSP_SWEEP_HANG=$hang:6 ZSP_SIM_DEADLINE=10 ./x crash 5 1 $SMALL >build/selftest-crash.log 2>&1; then
		echo "FAIL ./x crash passed with seed 5 of each sim made to fail: see build/selftest-crash.log"
		exit 1
	fi
	missed=
	for sim in zsp.power_cuts_lose_nothing_acknowledged:ZSP_POWER_FIRST zsp.remote_store_matches_quick:ZSP_REMOTE_FIRST \
		zsp.slow_store_matches_quick:ZSP_SLOW_FIRST zsp.store_survives_damage:ZSP_DAMAGE_FIRST zsp.store_survives_crashes:ZSP_CRASHES_FIRST \
		zsp.network_converges:ZSP_FIRST_SEED zsp.network_converges_through_slow_relays:ZSP_FIRST_SEED \
		zsp.network_converges_through_remote_relays:ZSP_FIRST_SEED $hang:ZSP_HOST_POWER_FIRST; do
		grep -q "^odin test ${sim%%.*} .* -define:ODIN_TEST_NAMES=${sim%:*} -define:${sim#*:}=5 -define:[A-Z_]*=1 -define:ZSP_SEGMENT=262144 " build/reruns ||
			missed="$missed ${sim%:*}"
	done
	grep -q "^odin test host .* -define:ODIN_TEST_NAMES=$hang -define:ZSP_HOST_POWER_FIRST=6 -define:ZSP_HOST_POWER_SEEDS=1 " build/reruns ||
		missed="$missed $hang(hung)"
	grep -q "^odin build zspd .* && ZSPD_SMALL=build/zspd-crash$EXE ZSP_SEED=5 $PYTHON tests/kill_loop.py$" build/reruns ||
		missed="$missed kill_loop"
	if [ -n "$missed" ]; then
		echo "FAIL ./x crash did not say, as the one command that reruns it alone, the seed made to fail or hang of:$missed"
		echo "--- build/reruns"
		cat build/reruns 2>/dev/null || true
		echo "--- the end of build/selftest-crash.log"
		tail -n 80 build/selftest-crash.log
		exit 1
	fi
	echo "ok   ./x crash fails, saying each seed that fails or hangs as the one command that reruns it alone"
}

case "${1:-test}" in
check) # every platform, no code generated
	# Each failure said, and the whole failed by any: sh ignores set -e in all of an `a && b` but its last.
	failed=
	said() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; failed=1; fi; }
	for t in linux_amd64 linux_arm64 darwin_arm64 windows_amd64 freebsd_amd64; do
		r=0; odin check zspd -target:$t $STRICT && odin check examples/forward -target:$t $STRICT && odin check tests/odin_client -target:$t $STRICT || r=1; said $r $t
	done
	r=0; odin check tests/vanish -target:windows_amd64 $STRICT || r=1; said $r "tests/vanish, Windows only"
	# What the runtime's map_entry breaks, and core:os's open with .Trunc on Windows, used nowhere, no test's logger set
	# but through tests/testlog, and nothing made that a process started is handed: tests/odin_lint.py says what it holds
	# each .odin file to.
	r=0; $PYTHON tests/odin_lint.py || r=1; said $r "none of what odin-lang/Odin#8642 and #8646 break, no test's logger set but through testlog, and nothing a child is handed"
	r=0; odin check relay/wasm -target:js_wasm32 -no-entry-point $STRICT || r=1; said $r js_wasm32
	r=0; odin check web/wasm -target:js_wasm32 -no-entry-point $STRICT || r=1; said $r "js_wasm32 web"
	# The relay as Rivet actors, an opm project of its own, where rivet runs: POSIX systems.
	r=0; (cd relay/rivet && "$OPM" -q sync --locked) || r=1
	for t in linux_amd64 linux_arm64 darwin_arm64; do
		[ $r = 1 ] || (cd relay/rivet && "$OPM" check src -target:$t) || r=1
	done
	said $r "relay/rivet, as Rivet actors"
	r=0; luau-analyze luau/zsp/init.luau examples/luau/workspace.luau || r=1; said $r luau
	r=0; web_deps && (cd web && npx tsc -p .) || r=1; said $r typescript
	# What opm builds with being what this does: odin.toml's flags this $FLAGS, word for word (opm adds the collections).
	flags=$(toml build flags | sed 's/^\[//; s/\]$//; s/", *"/ /g; s/^"//; s/"$//')
	r=0; [ "$flags" = "$FLAGS" ] || { echo "odin.toml's [build] flags are $flags, ./x's \$FLAGS $FLAGS"; r=1; }; said $r "odin.toml's flags are ./x's"
	[ -z "$failed" ]
	;;
test)
	# Side by side, since none needs another; each says what it has to say at its end. Whatever fails is said in
	# build/failed and the rest goes on, so that one run says all that fails; and the run fails if anything did.
	rm -f build/failed build/ran build/ran-whole
	rm -rf build/compiling # any place a run that was stopped left held
	mkdir build/compiling
	# All the tests make in the system's temporary folder, made in one of the run's own, which is to be empty once they
	# are done, passed or failed: what any leaves there is said, and fails the run (temp-left). Under /tmp, not a long
	# TMPDIR as macOS's, for Chrome keeps a socket there whose path may be no longer than 104 bytes.
	ZSP_TMP=$(mktemp -d /tmp/zsp-t.XXXXXX)
	trap 'rm -rf "$ZSP_TMP"' EXIT
	TMPDIR=$ZSP_TMP
	TMP=$ZSP_TMP
	TEMP=$ZSP_TMP
	if [ -n "$EXE" ] && command -v cygpath >/dev/null; then # as Windows' own programs name it
		TMP=$(cygpath -w "$ZSP_TMP")
		TEMP=$TMP
	fi
	export TMPDIR TMP TEMP
	pids=
	for p in zsp pipe find host zspd; do
		# Host tests each run whole hosts, each with an event loop of its own, side by side on every platform: on Windows
		# too, where each loop has a completion port of its own (odinlibs' nbio/PATCHES.md, host/loops_test.odin). nbio's
		# own tests are odinlibs', and run there.
		(tested $p build/$p-test$EXE $STRICT $SMALL -define:ZSP_FIND_ASK=2 -define:ZSP_FIND_WALK=4 -define:ZSP_FIND_DEAD=8 -define:ZSP_FIND_TOUCHED=3 -define:ZSP_FIND_RUN=64 -define:ZSP_FIND_HOT=0 >build/$p.log 2>&1 || echo $p >>build/failed; cat build/$p.log) &
		pids="$pids $!:$p"
		ran $p
	done
	# And what a process forked from one holding a store does to it, in a binary of its own: its child shares every file
	# the tests beside it have open. There is no fork on Windows.
	if [ -z "$EXE" ]; then
		(tested host/forked build/forked-test $STRICT >build/forked.log 2>&1 || echo forked >>build/failed; cat build/forked.log) &
		pids="$pids $!:forked"
		ran forked
		# And a space opened while every descriptor the process may have is taken, which would fail any test beside it.
		(tested host/exhausted build/exhausted-test $STRICT $SMALL >build/exhausted.log 2>&1 || echo exhausted >>build/failed; cat build/exhausted.log) &
		pids="$pids $!:exhausted"
		ran exhausted
	fi
	# And quiet's, through which alone a test quiets what is said (tests/testlog): that it loses none of its failures.
	# The Odin client, in process: the behaviour every client passes, rights, and the local space (client/live).
	(tested client/live build/client-live-test$EXE $STRICT >build/client-live.log 2>&1 || echo client-live >>build/failed; cat build/client-live.log) &
	pids="$pids $!:client-live"
	ran client-live
	(tested tests/testlog build/testlog-test$EXE $STRICT >build/testlog.log 2>&1 || echo testlog >>build/failed; cat build/testlog.log) &
	pids="$pids $!:testlog"
	ran testlog
	# And what the timing tests ask the system of a thread (tests/asleep): whether it is asleep, and how long it waited for a core.
	(tested tests/asleep build/asleep-test$EXE $STRICT >build/asleep.log 2>&1 || echo asleep >>build/failed; cat build/asleep.log) &
	pids="$pids $!:asleep"
	ran asleep
	# What a process a node's embedder starts is handed: alone, for it starts one, which shares every descriptor of the
	# process it was forked from until it execs, the stores of the host's tests beside it among them.
	(tested host/inherit build/host-inherit-test$EXE $STRICT >build/host-inherit.log 2>&1 || echo host-inherit >>build/failed; cat build/host-inherit.log) &
	pids="$pids $!:host-inherit"
	ran host-inherit
	# And what the loop's own timing keeps of each tick, built in only with ZSP_TICKS, as the benches build it.
	(tested host build/host-ticks-test$EXE $STRICT -define:ZSP_TICKS=true -define:ODIN_TEST_NAMES=$(named host.ticks_keep_what_callbacks_did) >build/host-ticks.log 2>&1 || echo host-ticks >>build/failed; cat build/host-ticks.log) &
	pids="$pids $!:host-ticks"
	ran host-ticks
	# And what shows only at the sizes a relay runs with, where CHECKPOINT_TAIL is larger than an extent.
	(tested zsp build/zsp-sized-test$EXE $STRICT -define:ODIN_TEST_NAMES=$(named $SIZED) >build/zsp-sized.log 2>&1 || echo zsp-sized >>build/failed; cat build/zsp-sized.log) &
	pids="$pids $!:zsp-sized"
	ran zsp-sized
	# And the power-cut sims at segments a quarter the size, rolling four times as often: one size alone once hid a window
	# in which a host lost what it had counted on. More sizes, and seeds, each night: ./x crash.
	for p in host zsp; do
		sim=host.power_cuts_lose_nothing_the_host_counted_on
		[ $p = zsp ] && sim=zsp.power_cuts_lose_nothing_acknowledged
		(tested $p build/$p-roll-test$EXE $STRICT $ROLL -define:ODIN_TEST_NAMES=$(named $sim) >build/$p-roll.log 2>&1 || echo $p-roll >>build/failed; cat build/$p-roll.log) &
		pids="$pids $!:$p-roll"
		ran $p-roll
	done
	(compiling odin build zspd -out:build/zspd$EXE -debug $STRICT $TESTING || echo build-zspd >>build/failed) &
	pids="$pids $!:build-zspd"
	# And one whose segments are small, so that tests/kill_loop.py meets rolls and checkpoints many times a second.
	(compiling odin build zspd -out:build/zspd-small$EXE -debug $STRICT $TESTING $SMALL || echo build-zspd >>build/failed) &
	pids="$pids $!:build-zspd"
	(compiling odin build vectors -out:build/vectors$EXE $STRICT || echo build-vectors >>build/failed) &
	pids="$pids $!:build-vectors"
	(compiling odin build examples/apps -out:build/apps$EXE -debug $STRICT || echo build-examples >>build/failed) &
	pids="$pids $!:build-examples"
	(compiling odin build examples/forward -out:build/forward$EXE -debug $STRICT || echo build-examples >>build/failed) &
	pids="$pids $!:build-examples"
	(compiling odin build tests/odin_client -out:build/odin-client$EXE -debug $STRICT || echo build-odin-client >>build/failed) &
	pids="$pids $!:build-odin-client"
	(! stale web/src/node.wasm || compiling web_wasm || echo build-web >>build/failed) &
	pids="$pids $!:build-web"
	(! stale build/node-small.wasm || compiling web_small || echo build-web >>build/failed) &
	pids="$pids $!:build-web"
	# Said as a build that failed, which nothing more can run without, once the builds beside it are done: not ended at
	# once, as set -e would, which takes the temporary folder from under them.
	web_deps || echo build-npm-web >>build/failed
	relay_deps || echo build-npm-relay >>build/failed # before anything that runs the Durable Object, the web tests among them
	[ -f relay/src/relay.wasm ] && [ -z "$(find zsp relay/wasm relay/conn -name "*.odin" -newer relay/src/relay.wasm)" ] || compiling wasm || echo build-wasm >>build/failed
	joined build/failed $pids
	# Each build said as one, never as a test of the same name, which must not stop the rest.
	if grep -q '^build-' build/failed 2>/dev/null; then # nothing more can run without them
		echo "failed:" $(cat build/failed)
		exit 1
	fi
	(web_test >build/web.log 2>&1 || echo web >>build/failed) &
	web=$!
	# Not piped: sh says only how the last of a pipe ended.
	step vectors-made eval 'build/vectors$EXE >build/vectors.json'
	step vectors cmp build/vectors.json vectors/vectors.json
	step vectors-js node tests/vectors.mjs vectors/vectors.json
	step vectors-luau lune run luau/tests/vectors.luau vectors/vectors.json
	step vectors-python $PYTHON -B tests/vectors.py vectors/vectors.json
	step luau-client lune run luau/tests/client.luau
	step luau-arriving lune run luau/tests/arriving_test.luau
	# Structured state held to a model, with its shortcuts and without: side by side, as each is a minute or so.
	lune run luau/tests/mirror_model.luau 300 & quick=$!
	lune run luau/tests/mirror_model.luau 300 plain & long=$!
	ran mirror_model
	ran mirror_model-plain
	joined build/failed $quick:mirror_model $long:mirror_model-plain
	step relay-example node examples/relay/test.mjs
	step relay_storage node tests/relay_storage.mjs
	step relay_settle node tests/relay_settle.mjs
	step relay_checkpoints node tests/relay_checkpoints.mjs
	step relay_keep node tests/relay_keep.mjs
	step aead node bench/aead_wasm/run.mjs simd check # zsp's ChaCha20-Poly1305 held to core's in WebAssembly, as the relay runs it
	step apps $PYTHON examples/apps/test.py
	step forward $PYTHON examples/forward/test.py
	# ZSP as another Odin project has it, through opm, by path and by git: where there is opm to have it with, as CI's
	# opm job has (.github/workflows/test.yml).
	if [ -n "${OPM:-}" ] || command -v opm >/dev/null; then
		step opm $PYTHON examples/opm/test.py
	else
		echo "skip opm: no opm on PATH, nor \$OPM (github.com/zeronsh/opm)"
	fi
	# Linux alone: the engine's image is Linux's, and rivet POSIX's.
	if [ "$(uname)" = Linux ]; then
		step relay-rivet relay_rivet
	fi
	step organization $PYTHON examples/organization.py
	step kill_loop $PYTHON tests/kill_loop.py
	step end_to_end end_to_end
	if [ "$(uname)" = Linux ]; then
		# Calls and links again, under AddressSanitizer: what glibc forgives, it does not.
		odin build zspd -out:build/zspd-asan -debug -sanitize:address $STRICT $TESTING || echo build-zspd-asan >>build/failed
		# And what reads what it let go of, which only a sanitizer sees: see the test.
		step zsp-asan tested zsp build/zsp-asan-test -debug -sanitize:address $STRICT $SMALL -define:ODIN_TEST_NAMES=$(named zsp.review_a_woken_session_let_go_of_meanwhile_is_passed_over)
		step end_to_end-asan env ZSPD=build/zspd-asan $PYTHON tests/end_to_end.py test_calls test_direct_links test_sync_through_relay test_call_outlasts_a_pause ${ZSP_FAIL:+test_runner_says_what_fails}
	fi
	joined build/failed $web:web # one killed says nothing of itself
	cat build/web.log
	# On Windows, that a loop woken from another thread where every core is busy runs at once, as one woken by an event
	# does, and not once a quantum ends, as one woken by an APC, upstream's way, does: odinlibs' repro, against the nbio
	# odin.lock pins, as odinlibs' CI has it. The suite's timing tests cannot tell: their threads run above the machine's other
	# work (raise_for_timing). Alone, for it busies every core, with twice as many threads as there are.
	if [ "${OS:-}" = Windows_NT ]; then
		step wake-under-load wake_under_load
	fi
	# Tabs as browsers treat them, last and alone: they hold back a Chrome's tabs, restart relays and fill pages, and beside
	# anything that times what it sees would make it late.
	ran web-tabs
	(cd web && node test/tabs.ts) || echo web-tabs >>build/failed
	# Node's own cache of what it compiled is no test's, and is let go of with the rest; as are Chrome's profiles held still
	# as their Chrome closed, which web/test/chrome.ts says it left (build/chrome-left.txt), for they are not forgotten.
	held=$(sed 's|.*[/\\]||' build/chrome-left.txt 2>/dev/null || true)
	left=$(ls -A "$ZSP_TMP" | grep -vx node-compile-cache | grep -vxF "${held:-node-compile-cache}" || true)
	ran temp-left
	[ -z "${ZSP_FAIL:-}" ] || left="${left:+$left }(and failing, as ZSP_FAIL asks)"
	if [ -n "$left" ]; then
		echo "left in the temporary folder by the tests:" $left
		echo temp-left >>build/failed
	fi
	: >build/ran-whole # all it was to run, it did
	if [ -f build/failed ]; then
		echo "failed:" $(cat build/failed)
		exit 1
	fi
	;;
selftest) # that ./x test says every test that fails: with one made to fail in each, it fails, naming each
	if [ "${2:-}" = crash ]; then
		crash_selftest
		exit 0
	fi
	# And that ./x check's lint finds each use of what odin-lang/Odin#8642 and #8646 break, each test's logger set but
	# through tests/testlog, and each descriptor or handle made that a process started is handed, however written.
	$PYTHON tests/odin_lint.py --selftest
	if ZSP_FAIL=1 ./x test >build/selftest.log 2>&1; then
		echo "FAIL ./x test passed with a failure put in each kind of test: see build/selftest.log"
		exit 1
	fi
	# Exactly those: each test it ran, as it said in build/ran, and nothing it did not run. Each puts in a failure of its
	# own for ZSP_FAIL, so that one that fails unsaid, or says it failed only by its name, is seen; mirror_model runs
	# beside the rest, so that what waits for such a job is held to it too.
	if [ ! -f build/ran-whole ]; then
		echo "FAIL ./x test stopped before it had run all it would: see build/selftest.log"
		tail -n 80 build/selftest.log
		exit 1
	fi
	ran=$(LC_ALL=C sort -u build/ran 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
	said=$(LC_ALL=C sort -u build/failed | tr '\n' ' ' | sed 's/ $//')
	if [ -z "$ran" ] || [ "$said" != "$ran" ]; then
		echo "FAIL ./x test said '$said' failed, not each it ran: '$ran'"
		for name in $ran; do
			case " $said " in
			*" $name "*) ;;
			*) echo "     $name ran and did not fail: put in it a failure for ZSP_FAIL, as the rest have" ;;
			esac
		done
		# What failed that it did not run, as it said it: else a failure here could not be told from anywhere else. One
		# with no log of its own said it in build/selftest.log, which is then shown whole.
		whole=
		for name in $said; do
			case " $ran " in
			*" $name "*) ;;
			*)
				if [ -f "build/$name.log" ]; then
					echo "--- build/$name.log"
					tail -n 120 "build/$name.log"
				else
					whole=1
				fi
				;;
			esac
		done
		if [ -n "$whole" ]; then
			echo "--- build/selftest.log"
			cat build/selftest.log
		else
			echo "--- the end of build/selftest.log"
			tail -n 80 build/selftest.log
		fi
		exit 1
	fi
	# And testlog's, each a test quieted as much as it can be, failing: each said to have failed, as what it said, and no
	# other. Quieted, they fail all the same.
	quieted="quieted_below_errors_still_fails quieted_code_under_test_still_fails quieted_in_a_thread_still_fails"
	for name in $quieted; do
		if ! grep -q "^ - testlog\.$name[[:space:]].*failing, as ZSP_FAIL asks" build/testlog.log; then
			echo "FAIL testlog.$name, quieted, did not fail the run as it should: see build/testlog.log"
			cat build/testlog.log
			exit 1
		fi
	done
	if [ "$(grep -c '^ - testlog\.' build/testlog.log)" != 3 ]; then
		echo "FAIL testlog's tests failed otherwise than its quieted ones, as ZSP_FAIL asks: see build/testlog.log"
		cat build/testlog.log
		exit 1
	fi
	echo "ok   ./x test says each of the $(echo $ran | wc -w | tr -d ' ') tests it ran failed, as each was made to, and nothing else, a test's quieted through testlog among them"
	crash_selftest
	;;
crash) # every sim that kills, cuts power or fails a disk, over many seeds, at the sizes given: ./x crash <first> <seeds> [-define:...]
	# Each sim runs its share of <seeds>, as much as one of its seeds costs, from <first> on; and tests/kill_loop.py once
	# for each 500, on a zspd built at those sizes. Each seed that fails says the one command that runs it alone, built as
	# this was: ./x crash ends by saying each, and puts them in build/reruns; and the whole of a run that failed but named
	# no seed, as a check over all its seeds, or a build, may.
	first=${2:?"./x crash <first> <seeds> [-define:...]"}
	n=${3:?"./x crash <first> <seeds> [-define:...]"}
	shift 3
	sizes="$*"
	# Each a parameter the sims are built with and say in their reruns: Odin only warns of a -define: nothing uses, and
	# a set of sizes misspelt would run, unseen, as the sizes it meant to leave.
	for d in $sizes; do
		name=${d%%=*}
		case "$name" in
		-define:ZSP_SEGMENT | -define:ZSP_EXTENT | -define:ZSP_LOG_BLOCK | -define:ZSP_LOCAL_KEEP | -define:ZSP_QUIET_TAIL | \
			-define:ZSP_GC_HOT | -define:ZSP_GC_DEAD | -define:ZSP_LOOSE | -define:ZSP_ALIKE | -define:ZSP_REDELETE_AFTER | \
			-define:ZSP_CHECKPOINT_DIRTY) ;;
		*) name= ;;
		esac
		case "${d#*=}" in
		"" | *[!0-9]*) name= ;;
		esac
		if [ -z "$name" ]; then
			echo "FAIL ./x crash takes only the sizes its reruns say, each -define:ZSP_<name>=<number>, not $d"
			exit 1
		fi
	done
	deadline=${ZSP_SIM_DEADLINE:-300} # seconds a seed may take, past which it is said as one that hangs: most take one
	rm -f build/failed build/reruns build/crash-*.log
	run() { # in build/crash-<name>.log; the command, whole, in build/failed should it fail
		name=$1
		shift
		"$@" >>build/crash-$name.log 2>&1 || { echo "$*" >>build/failed; return 1; }
	}
	defined() { # what the sizes define $1 as, or $2
		v=$(echo " $sizes " | sed -n "s/.* -define:$1=\([0-9]*\) .*/\1/p")
		echo "${v:-$2}"
	}
	sims=zsp.power_cuts_lose_nothing_acknowledged,zsp.store_survives_damage,zsp.store_survives_crashes,zsp.network_converges,zsp.network_converges_through_slow_relays,zsp.network_converges_through_remote_relays
	# Two hold, over their seeds, that segments were evacuated and packs emptied and copied on, which they write too
	# little to see but with small segments and, of packs, small thresholds: as ./x test has them.
	if [ "$(defined ZSP_SEGMENT 16777216)" -le 262144 ]; then
		sims=$sims,zsp.slow_store_matches_quick
		if [ "$(defined ZSP_GC_HOT 64)" -le 4 ] && [ "$(defined ZSP_GC_DEAD 64)" -le 1 ]; then
			sims=$sims,zsp.remote_store_matches_quick
		else
			echo "left out: zsp.remote_store_matches_quick, which holds that packs are copied on, as only ZSP_GC_HOT <= 4 and ZSP_GC_DEAD <= 1 let it see"
		fi
	else
		echo "left out: zsp.slow_store_matches_quick and zsp.remote_store_matches_quick, which hold that segments are evacuated, as only ZSP_SEGMENT <= 262144 lets them see"
	fi
	(run zsp odin test zsp -o:speed -out:build/crash-zsp$EXE $STRICT $sizes -define:ODIN_TEST_FANCY=false -define:ZSP_SIM_DEADLINE=$deadline -define:ODIN_TEST_NAMES=$sims \
		-define:ZSP_POWER_FIRST=$first -define:ZSP_POWER_SEEDS=$((n * 4)) -define:ZSP_REMOTE_FIRST=$first -define:ZSP_REMOTE_SEEDS=$n \
		-define:ZSP_SLOW_FIRST=$first -define:ZSP_SLOW_SEEDS=$n -define:ZSP_DAMAGE_FIRST=$first -define:ZSP_DAMAGE_SEEDS=$((n * 8)) \
		-define:ZSP_CRASHES_FIRST=$first -define:ZSP_CRASHES_SEEDS=$((n * 2)) -define:ZSP_FIRST_SEED=$first -define:ZSP_SEEDS=$n || true) &
	pids="$!:crash-zsp"
	(run host odin test host -o:speed -out:build/crash-host$EXE $STRICT $sizes -define:ODIN_TEST_FANCY=false -define:ZSP_SIM_DEADLINE=$deadline \
		-define:ODIN_TEST_NAMES=host.power_cuts_lose_nothing_the_host_counted_on -define:ZSP_HOST_POWER_FIRST=$first -define:ZSP_HOST_POWER_SEEDS=$((n * 4)) || true) &
	pids="$pids $!:crash-host"
	# The kill loops one at a time, as each times what it sees; what one does follows from its seed only as its timing lets.
	(
		zspd="odin build zspd -out:build/zspd-crash$EXE -debug $STRICT $TESTING $sizes"
		run kill $zspd || exit 0
		i=0
		while [ $i -lt $(((n + 499) / 500)) ]; do
			seed=$((first + i))
			echo "--- ZSP_SEED=$seed" >>build/crash-kill.log
			ZSPD_SMALL=build/zspd-crash$EXE ZSP_SEED=$seed $PYTHON tests/kill_loop.py >>build/crash-kill.log 2>&1 ||
				echo "kill loop ZSP_SEED=$seed failed; rerun alone: $zspd && ZSPD_SMALL=build/zspd-crash$EXE ZSP_SEED=$seed $PYTHON tests/kill_loop.py" >>build/crash-kill.log
			i=$((i + 1))
		done
	) &
	pids="$pids $!:crash-kill"
	joined build/failed $pids
	for name in zsp host kill; do
		echo "--- build/crash-$name.log"
		sed '/^\[INFO /d' build/crash-$name.log
	done
	# Each seed that failed once, though a test says its failures as they come and again at its end; then each run that
	# failed and named none.
	grep -h 'rerun alone: ' build/crash-zsp.log build/crash-host.log build/crash-kill.log | sed 's/.*rerun alone: //' | awk '!seen[$0]++' >build/reruns || true
	for name in zsp host; do
		whole=$(grep "^odin test $name " build/failed 2>/dev/null || true)
		[ -n "$whole" ] || continue
		tests=$(sed -n "s/^ - \($name\.[A-Za-z0-9_]*\).*/\1/p" build/crash-$name.log | sort -u)
		[ -n "$tests" ] || echo "$whole" >>build/reruns # failed to build, or crashed whole
		for test in $tests; do
			grep -q "ODIN_TEST_NAMES=$test " build/reruns ||
				echo "$whole" | sed "s/ODIN_TEST_NAMES=[^ ]*/ODIN_TEST_NAMES=$test/" >>build/reruns
		done
	done
	grep -v '^odin test ' build/failed >>build/reruns 2>/dev/null || true
	if [ -s build/reruns ]; then
		echo "failed, each alone:"
		cat build/reruns
		exit 1
	fi
	echo "ok   every seed from $first, of $n, at ${sizes:-full size}"
	;;
build)
	# Whole-program optimisation, in parallel where the linker speaks the compiler's own LLVM.
	want=$(odin report 2>/dev/null | sed -n 's/.*LLVM \([0-9]*\).*/\1/p')
	case "$(clang --version 2>/dev/null) $(ld.lld --version 2>/dev/null)" in
	*"clang version $want."*"LLD $want."*) lto=-lto:thin ;;
	*) lto= ;;
	esac
	odin build zspd -out:build/zspd$EXE -o:speed $lto $STRICT
	;;
wasm) wasm && web_wasm ;;
web) # what a browser loads, built into web/dist: ./x web
	web_wasm && web_deps && node web/build.ts
	;;
sim) # as many worlds as you have patience for: ./x sim 10000 [first]
	odin test zsp -o:speed -out:build/sim$EXE $SMALL -define:ZSP_SEEDS=${2:-5000} -define:ZSP_FIRST_SEED=${3:-1000} \
		-define:ZSP_TEXT_SEEDS=${2:-5000} -define:ZSP_FUZZ=$((${2:-5000} / 10))
	odin test find -o:speed -out:build/find-sim$EXE $SMALL -define:ZSP_FIND_SEEDS=${2:-5000} -define:ZSP_FIND_FIRST=${3:-1000} \
		-define:ZSP_FIND_ASK=2 -define:ZSP_FIND_WALK=4 -define:ZSP_FIND_DEAD=8 -define:ZSP_FIND_TOUCHED=3 -define:ZSP_FIND_RUN=64 -define:ZSP_FIND_HOT=0
	;;
bench)
	if [ "${2:-}" = streams ]; then # what streams cost and give, over UDP and a relay: ./x bench streams [bytes]
		odin build host -build-mode:test -o:speed -out:build/bench-streams$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_BENCH_BYTES=${3:-268435456} -define:ODIN_TEST_NAMES=host.bench_streams
		build/bench-streams$EXE >build/bench-streams.log 2>&1 || { sed '/^\[INFO/d' build/bench-streams.log; exit 1; }
		sed '/^\[INFO/d' build/bench-streams.log
	elif [ "${2:-}" = calls ]; then # what a call's round trip costs, in process, over zspd's local socket and through a relay on this machine: ./x bench calls [--help]
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true
		odin build bench/calls -o:speed -out:build/bench-calls$EXE $STRICT
		case " $* " in *" --relay workerd "* | *" --relay both "* | *" --relay=workerd "* | *" --relay=both "*) relay_deps && wasm ;; esac
		shift 2
		$PYTHON bench/calls.py "$@"
	elif [ "${2:-}" = client ]; then # what the Odin client costs in process: a write to durable, and a fetch, one at a time: ./x bench client [rounds]
		odin build client/live -build-mode:test -o:speed -out:build/bench-client$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_BENCH_ROUNDS=${3:-2000} -define:ODIN_TEST_NAMES=live.bench_in_process
		build/bench-client$EXE >build/bench-client.log 2>&1 || { sed '/^\[INFO/d' build/bench-client.log; exit 1; }
		sed '/^\[INFO/d' build/bench-client.log
	elif [ "${2:-}" = log ]; then # what writing the log costs the loop, paced and flat out, on this machine's disk: ./x bench log [writes] [MB]
		odin build host -build-mode:test -o:speed -out:build/bench-log$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_BENCH_LOG_WRITES=${3:-1000} -define:ZSP_BENCH_LOG_MB=${4:-256} -define:ODIN_TEST_NAMES=host.bench_log
		build/bench-log$EXE >build/bench-log.log 2>&1 || { sed '/^\[INFO/d' build/bench-log.log; exit 1; }
		sed '/^\[INFO/d' build/bench-log.log
	elif [ "${2:-}" = timers ]; then # how late the event loop's timers fire, what it costs to wait, and how soon a lone message is acknowledged: ./x bench timers
		odin build host -build-mode:test -o:speed -out:build/bench-timers$EXE $STRICT -define:ZSP_BENCH=true -define:ODIN_TEST_NAMES=host.bench_timers
		build/bench-timers$EXE >build/bench-timers.log 2>&1 || { sed '/^\[INFO/d' build/bench-timers.log; exit 1; }
		sed '/^\[INFO/d' build/bench-timers.log
	elif [ "${2:-}" = stalls ]; then # what holds each process's loop, and what that costs a link: ./x bench stalls [--help]
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_TICKS=true
		shift 2
		$PYTHON bench/stalls.py "$@"
	elif [ "${2:-}" = rosters ]; then # how long a device's loop is held by roster changes: ./x bench rosters single|admit|revoke [n]
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_TICKS=true
		$PYTHON bench/rosters.py build/zspd-bench$EXE . ${3:-admit} ${4:-20}
	elif [ "${2:-}" = relay-rosters ]; then # how long a relay's loop is held by many spaces' roster changes at once: ./x bench relay-rosters [spaces] [rounds]
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_TICKS=true
		$PYTHON bench/relay_rosters.py build/zspd-bench$EXE . ${3:-4} ${4:-10}
	elif [ "${2:-}" = web ]; then # what a web device costs, in Node and in a browser: ./x bench web [rows]
		[ -f build/zspd$EXE ] || odin build zspd -out:build/zspd$EXE -debug $STRICT
		! stale web/src/node.wasm || web_wasm
		web_deps
		node web/build.ts
		node --expose-gc web/test/bench.ts ${3:-100000}
		node web/test/browsers.ts bench
	elif [ "${2:-}" = partial ]; then # a partial web device against a full one, in Node and Chrome, good network and poor: ./x bench partial [rows]
		odin build zspd -out:build/zspd-speed$EXE -o:speed $STRICT
		! stale web/src/node.wasm || web_wasm
		web_deps
		ZSPD=build/zspd-speed$EXE node web/test/browsers.ts partial ${3:-100000}
	elif [ "${2:-}" = mirror ]; then # what structured state costs a client: ./x bench mirror [rows], or every case measured: ./x bench mirror table [rows...]
		web_deps
		if [ "${3:-}" = table ]; then
			shift 3
			$PYTHON bench/mirror.py luau "$@" && $PYTHON bench/mirror.py ts "$@"
		else
			lune run luau/tests/mirror_bench.luau ${3:-2000}
			node --expose-gc web/test/mirror_bench.ts ${3:-2000}
		fi
	elif [ "${2:-}" = find ]; then # what it costs to ask: ./x bench find [rows]
		odin build bench/find -out:build/bench-find$EXE -o:speed $STRICT
		build/bench-find$EXE ${3:-1000000}
	elif [ "${2:-}" = aead ]; then # what sealing and opening cost, by message size: ./x bench aead, ./x bench aead wasm
		if [ "${3:-}" = wasm ]; then
			node bench/aead_wasm/run.mjs && node bench/aead_wasm/run.mjs simd
		else
			odin build bench/aead -out:build/bench-aead$EXE -o:speed $STRICT
			shift 2
			build/bench-aead$EXE "$@"
		fi
	elif [ "${2:-}" = edits ]; then # what it costs to keep up with one edit of a text: ./x bench edits
		odin build bench/edits -out:build/bench-edits$EXE -o:speed $STRICT
		build/bench-edits$EXE
	else
		odin build bench -out:build/bench$EXE -o:speed $STRICT
		build/bench$EXE build/bench-data
	fi
	;;
nat) odin build zspd -out:build/zspd -debug $STRICT && sudo tests/nat.sh && sudo env NAT_B=--random-fully EXPECT_RELAY=1 tests/nat.sh &&
	odin build host -build-mode:test -out:build/v6-made-test $STRICT -define:ODIN_TEST_NAMES=host.v6_on_a_made_network && sudo tests/v6_privacy.sh ;;
odin-release) # the Odin release pinned in odin.toml, which opm installs: none found is a failure, not the newest
	release=$(toml toolchain version)
	[ -n "$release" ] && echo "$release"
	;;
slow) wasm && odin build zspd -out:build/zspd$EXE -debug $STRICT $TESTING && end_to_end slow_hibernation ;;
*) sed -n 2p "$0" && exit 2 ;;
esac
