#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p build
for d in /opt/homebrew/opt/lld*/bin /usr/local/opt/lld*/bin; do
	[ -d "$d" ] && PATH="$PATH:$d"
done
PYTHON=python3
RAN=$(pwd)/build/ran
command -v python3 >/dev/null || PYTHON=python
EXE=
[ "${OS:-}" = Windows_NT ] && EXE=.exe
FLAGS="-vet -strict-style -define:ODIN_NBIO_QUEUE_SIZE=256"
OPM=${OPM:-opm}
case "${1:-test}" in
odin-release | lint | pre-push) ;;
*)
	if ! command -v "$OPM" >/dev/null; then
		echo "./x needs opm, which puts what ZSP depends on in .opm/ (github.com/zeronsh/opm: see its README to install it, or say where it is in \$OPM)"
		exit 1
	fi
	"$OPM" -q sync --locked
	;;
esac
STRICT="$FLAGS -collection:pkg=.opm/pkg"
SIZED=zsp.review_little_room_whatever_quiet,zsp.review_little_room_pack_before_extent,zsp.review_little_room_small_writes_no_checkpoint,zsp.what_a_relay_holds_of_an_uploader_falls_back_after_a_long_frame
TESTING="-define:ZSP_CALL_ALIVE=1000"
SMALL="-define:ZSP_SEGMENT=262144 -define:ZSP_LOOSE=12 -define:ZSP_ALIKE=3 -define:ZSP_GC_HOT=4 -define:ZSP_GC_DEAD=1 -define:ZSP_EXTENT=131072 -define:ZSP_LOG_BLOCK=16384 -define:ZSP_LOCAL_KEEP=0"
ROLL="-define:ZSP_SEGMENT=65536"

wasm() {
	odin build relay/wasm -target:js_wasm32 -o:speed -target-features:simd128 -out:relay/src/relay.wasm -no-entry-point $STRICT \
		-extra-linker-flags:"--strip-all -z stack-size=262144 --stack-first"
}

web_wasm() {
	odin build web/wasm -target:js_wasm32 -o:size -out:web/src/node.wasm -no-entry-point $STRICT \
		-extra-linker-flags:"--strip-all -z stack-size=262144 --stack-first"
}
web_small() {
	odin build web/wasm -target:js_wasm32 -o:minimal -out:build/node-small.wasm -no-entry-point $STRICT $SMALL \
		-extra-linker-flags:"--strip-all -z stack-size=262144 --stack-first"
}
npm_deps() {
	[ -d "$1/node_modules" ] && return
	(cd "$1" && npm ci --loglevel=error --no-audit --no-fund) && return
	echo "FAIL npm ci in $1/: see npm's error above"
	rm -rf "$1/node_modules"
	return 1
}
web_deps() { npm_deps web; }
relay_deps() { npm_deps relay; }
stale() {
	[ ! -f "$1" ] || [ -n "$(find zsp find pipe web/wasm -name "*.odin" -newer "$1")" ]
}

COMPILES=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)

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

tested() {
	package=$1
	binary=$2
	shift 2
	compiling odin build "$package" -build-mode:test -out:"$binary" "$@" && "$binary"
}

end_to_end() {
	relay_deps
	$PYTHON tests/end_to_end.py "$@"
}

relay_rivet() {
	if [ -n "${ZSP_FAIL:-}" ]; then
		echo "relay-rivet: failing, as ZSP_FAIL asks"
		return 1
	fi
	(cd relay/rivet && mkdir -p build && "$OPM" -q sync --locked && "$OPM" test disk -out:build/disk-test && "$OPM" test disk $ROLL -out:build/disk-test-roll &&
		"$OPM" test relay -out:build/relay-test &&
		"$OPM" test relay -define:FRONT_MEMORY=true -define:ODIN_TEST_NAMES=zsp_rivet.front_keeps_little_memory_for_an_idle_connection -out:build/relay-memory-test &&
		"$OPM" build src -out:build/zsp-relay-rivet -debug) || return 1
	$PYTHON relay/rivet/test.py
}

joined() {
	into=$1
	shift
	for j in "$@"; do
		wait "${j%%:*}" || echo "${j#*:}" >>"$into"
	done
}

wake_under_load() {
	if [ -n "${ZSP_FAIL:-}" ]; then
		echo "wake-under-load: failing, as ZSP_FAIL asks"
		return 1
	fi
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

step() {
	name=$1
	shift
	ran "$name"
	"$@" || echo "$name" >>build/failed
}

ran() {
	echo "$1" >>"$RAN"
}

named() {
	echo "$1${ZSP_FAIL:+,${1%%.*}.runner_says_what_fails}"
}

toml() {
	awk -v section="[$1]" -v key="$2" '/^\[/ { inside = ($1 == section) } inside && $1 == key { sub(/^[^=]*= */, ""); sub(/ *#.*$/, ""); gsub(/^"|"$/, ""); print; exit }' odin.toml
}

web_test() {
	cd web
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
check)
	failed=
	said() { if [ "$1" = 0 ]; then echo "ok   $2"; else echo "FAIL $2"; failed=1; fi; }
	for t in linux_amd64 linux_arm64 darwin_arm64 windows_amd64 freebsd_amd64; do
		r=0; odin check zspd -target:$t $STRICT && odin check examples/forward -target:$t $STRICT && odin check tests/odin_client -target:$t $STRICT || r=1; said $r $t
	done
	r=0; odin check tests/vanish -target:windows_amd64 $STRICT || r=1; said $r "tests/vanish, Windows only"
	r=0; $PYTHON tests/odin_lint.py || r=1; said $r "none of what odin-lang/Odin#8642 and #8646 break, no test's logger set but through testlog, and nothing a child is handed"
	r=0; $PYTHON tools/lint.py || r=1; said $r "no comments and no prose but README.md, SPEC.md and LICENSE (./x lint)"
	r=0; odin check relay/wasm -target:js_wasm32 -no-entry-point $STRICT || r=1; said $r js_wasm32
	r=0; odin check web/wasm -target:js_wasm32 -no-entry-point $STRICT || r=1; said $r "js_wasm32 web"
	for t in wasi_wasm64p32 js_wasm32; do
		r=0; odin check client -target:$t -no-entry-point $STRICT || r=1; said $r "client, over an embedder's pipe, $t"
	done
	r=0; (cd relay/rivet && "$OPM" -q sync --locked) || r=1
	for t in linux_amd64 linux_arm64 darwin_arm64; do
		[ $r = 1 ] || (cd relay/rivet && "$OPM" check src -target:$t) || r=1
	done
	said $r "relay/rivet, as Rivet actors"
	r=0; luau-analyze luau/zsp/init.luau examples/luau/workspace.luau || r=1; said $r luau
	r=0; web_deps && (cd web && npx tsc -p .) || r=1; said $r typescript
	flags=$(toml build flags | sed 's/^\[//; s/\]$//; s/", *"/ /g; s/^"//; s/"$//')
	r=0; [ "$flags" = "$FLAGS" ] || { echo "odin.toml's [build] flags are $flags, ./x's \$FLAGS $FLAGS"; r=1; }; said $r "odin.toml's flags are ./x's"
	[ -z "$failed" ]
	;;
test)
	rm -f build/failed build/ran build/ran-whole
	rm -rf build/compiling
	mkdir build/compiling
	ZSP_TMP=$(mktemp -d /tmp/zsp-t.XXXXXX)
	trap 'rm -rf "$ZSP_TMP"' EXIT
	TMPDIR=$ZSP_TMP
	TMP=$ZSP_TMP
	TEMP=$ZSP_TMP
	if [ -n "$EXE" ] && command -v cygpath >/dev/null; then
		TMP=$(cygpath -w "$ZSP_TMP")
		TEMP=$TMP
	fi
	export TMPDIR TMP TEMP
	pids=
	for p in zsp pipe find host zspd; do
		(tested $p build/$p-test$EXE $STRICT $SMALL -define:ZSP_FIND_ASK=2 -define:ZSP_FIND_WALK=4 -define:ZSP_FIND_DEAD=8 -define:ZSP_FIND_TOUCHED=3 -define:ZSP_FIND_RUN=64 -define:ZSP_FIND_HOT=0 >build/$p.log 2>&1 || echo $p >>build/failed; cat build/$p.log) &
		pids="$pids $!:$p"
		ran $p
	done
	if [ -z "$EXE" ]; then
		(tested host/forked build/forked-test $STRICT >build/forked.log 2>&1 || echo forked >>build/failed; cat build/forked.log) &
		pids="$pids $!:forked"
		ran forked
		(tested host/exhausted build/exhausted-test $STRICT $SMALL >build/exhausted.log 2>&1 || echo exhausted >>build/failed; cat build/exhausted.log) &
		pids="$pids $!:exhausted"
		ran exhausted
	fi
	(tested client/live build/client-live-test$EXE $STRICT >build/client-live.log 2>&1 || echo client-live >>build/failed; cat build/client-live.log) &
	pids="$pids $!:client-live"
	ran client-live
	(tested client build/client-test$EXE $STRICT >build/client.log 2>&1 || echo client >>build/failed; cat build/client.log) &
	pids="$pids $!:client"
	ran client
	(tested relay/conn build/relay-conn-test$EXE $STRICT >build/relay-conn.log 2>&1 || echo relay-conn >>build/failed; cat build/relay-conn.log) &
	pids="$pids $!:relay-conn"
	ran relay-conn
	(tested tests/testlog build/testlog-test$EXE $STRICT >build/testlog.log 2>&1 || echo testlog >>build/failed; cat build/testlog.log) &
	pids="$pids $!:testlog"
	ran testlog
	(tested tests/asleep build/asleep-test$EXE $STRICT >build/asleep.log 2>&1 || echo asleep >>build/failed; cat build/asleep.log) &
	pids="$pids $!:asleep"
	ran asleep
	(tested host/inherit build/host-inherit-test$EXE $STRICT >build/host-inherit.log 2>&1 || echo host-inherit >>build/failed; cat build/host-inherit.log) &
	pids="$pids $!:host-inherit"
	ran host-inherit
	(tested host build/host-ticks-test$EXE $STRICT -define:ZSP_TICKS=true -define:ODIN_TEST_NAMES=$(named host.ticks_keep_what_callbacks_did) >build/host-ticks.log 2>&1 || echo host-ticks >>build/failed; cat build/host-ticks.log) &
	pids="$pids $!:host-ticks"
	ran host-ticks
	(tested zsp build/zsp-sized-test$EXE $STRICT -define:ODIN_TEST_NAMES=$(named $SIZED) >build/zsp-sized.log 2>&1 || echo zsp-sized >>build/failed; cat build/zsp-sized.log) &
	pids="$pids $!:zsp-sized"
	ran zsp-sized
	for p in host zsp; do
		sim=host.power_cuts_lose_nothing_the_host_counted_on
		[ $p = zsp ] && sim=zsp.power_cuts_lose_nothing_acknowledged
		(tested $p build/$p-roll-test$EXE $STRICT $ROLL -define:ODIN_TEST_NAMES=$(named $sim) >build/$p-roll.log 2>&1 || echo $p-roll >>build/failed; cat build/$p-roll.log) &
		pids="$pids $!:$p-roll"
		ran $p-roll
	done
	(compiling odin build zspd -out:build/zspd$EXE -debug $STRICT $TESTING || echo build-zspd >>build/failed) &
	pids="$pids $!:build-zspd"
	(compiling odin build zspd -out:build/zspd-small$EXE -debug $STRICT $TESTING $SMALL || echo build-zspd >>build/failed) &
	pids="$pids $!:build-zspd"
	(compiling odin build zspd -out:build/zspd-rekey$EXE -debug $STRICT $TESTING -define:ZSP_TLS_UPDATE_AT=0 || echo build-zspd >>build/failed) &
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
	web_deps || echo build-npm-web >>build/failed
	relay_deps || echo build-npm-relay >>build/failed
	[ -f relay/src/relay.wasm ] && [ -z "$(find zsp relay/wasm relay/conn -name "*.odin" -newer relay/src/relay.wasm)" ] || compiling wasm || echo build-wasm >>build/failed
	joined build/failed $pids
	if grep -q '^build-' build/failed 2>/dev/null; then
		echo "failed:" $(cat build/failed)
		exit 1
	fi
	(web_test >build/web.log 2>&1 || echo web >>build/failed) &
	web=$!
	step vectors-made eval 'build/vectors$EXE >build/vectors.json'
	step vectors cmp build/vectors.json vectors/vectors.json
	step vectors-js node tests/vectors.mjs vectors/vectors.json
	step vectors-luau lune run luau/tests/vectors.luau vectors/vectors.json
	step vectors-python $PYTHON -B tests/vectors.py vectors/vectors.json
	step python-client $PYTHON -B tests/python_client.py
	step luau-client lune run luau/tests/client.luau
	step luau-arriving lune run luau/tests/arriving_test.luau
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
	step relay_token node tests/relay_token.mjs
	step tls_client node tests/tls_client.mjs
	step aead node bench/aead_wasm/run.mjs simd check
	step apps $PYTHON examples/apps/test.py
	step forward $PYTHON examples/forward/test.py
	if [ -n "${OPM:-}" ] || command -v opm >/dev/null; then
		step opm $PYTHON examples/opm/test.py
	else
		echo "skip opm: no opm on PATH, nor \$OPM (github.com/zeronsh/opm)"
	fi
	case "$(uname)" in
	Linux | Darwin) step relay-rivet relay_rivet ;;
	esac
	step organization $PYTHON examples/organization.py
	step kill_loop $PYTHON tests/kill_loop.py
	step end_to_end end_to_end
	if [ "$(uname)" = Linux ]; then
		odin build zspd -out:build/zspd-asan -debug -sanitize:address $STRICT $TESTING || echo build-zspd-asan >>build/failed
		step zsp-asan tested zsp build/zsp-asan-test -debug -sanitize:address $STRICT $SMALL -define:ODIN_TEST_NAMES=$(named zsp.review_a_woken_session_let_go_of_meanwhile_is_passed_over)
		step end_to_end-asan env ZSPD=build/zspd-asan $PYTHON tests/end_to_end.py test_calls test_direct_links test_sync_through_relay test_call_outlasts_a_pause ${ZSP_FAIL:+test_runner_says_what_fails}
	fi
	joined build/failed $web:web
	cat build/web.log
	if [ "${OS:-}" = Windows_NT ]; then
		step wake-under-load wake_under_load
	fi
	ran web-tabs
	(cd web && node test/tabs.ts) || echo web-tabs >>build/failed
	held=$(sed 's|.*[/\\]||' build/chrome-left.txt 2>/dev/null || true)
	left=$(ls -A "$ZSP_TMP" | grep -vx node-compile-cache | grep -vxF "${held:-node-compile-cache}" || true)
	ran temp-left
	[ -z "${ZSP_FAIL:-}" ] || left="${left:+$left }(and failing, as ZSP_FAIL asks)"
	if [ -n "$left" ]; then
		echo "left in the temporary folder by the tests:" $left
		echo temp-left >>build/failed
	fi
	: >build/ran-whole
	if [ -f build/failed ]; then
		echo "failed:" $(cat build/failed)
		exit 1
	fi
	;;
selftest)
	if [ "${2:-}" = crash ]; then
		crash_selftest
		exit 0
	fi
	$PYTHON tests/odin_lint.py --selftest
	$PYTHON tools/lint.py --selftest
	if ZSP_FAIL=1 ./x test >build/selftest.log 2>&1; then
		echo "FAIL ./x test passed with a failure put in each kind of test: see build/selftest.log"
		exit 1
	fi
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
crash)
	first=${2:?"./x crash <first> <seeds> [-define:...]"}
	n=${3:?"./x crash <first> <seeds> [-define:...]"}
	shift 3
	sizes="$*"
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
	deadline=${ZSP_SIM_DEADLINE:-300}
	rm -f build/failed build/reruns build/crash-*.log
	run() {
		name=$1
		shift
		"$@" >>build/crash-$name.log 2>&1 || { echo "$*" >>build/failed; return 1; }
	}
	defined() {
		v=$(echo " $sizes " | sed -n "s/.* -define:$1=\([0-9]*\) .*/\1/p")
		echo "${v:-$2}"
	}
	sims=zsp.power_cuts_lose_nothing_acknowledged,zsp.store_survives_damage,zsp.store_survives_crashes,zsp.network_converges,zsp.network_converges_through_slow_relays,zsp.network_converges_through_remote_relays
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
	grep -h 'rerun alone: ' build/crash-zsp.log build/crash-host.log build/crash-kill.log | sed 's/.*rerun alone: //' | awk '!seen[$0]++' >build/reruns || true
	for name in zsp host; do
		whole=$(grep "^odin test $name " build/failed 2>/dev/null || true)
		[ -n "$whole" ] || continue
		tests=$(sed -n "s/^ - \($name\.[A-Za-z0-9_]*\).*/\1/p" build/crash-$name.log | sort -u)
		[ -n "$tests" ] || echo "$whole" >>build/reruns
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
	want=$(odin report 2>/dev/null | sed -n 's/.*LLVM \([0-9]*\).*/\1/p')
	lto=
	case "$(clang --version 2>/dev/null)" in
	*"clang version $want."*)
		case "$(ld.lld --version 2>/dev/null)" in
		*"LLD $want."*) lto=-lto:thin ;;
		esac
		;;
	esac
	odin build zspd -out:build/zspd$EXE -o:speed $lto $STRICT
	;;
wasm) wasm && web_wasm ;;
web)
	web_wasm && web_deps && node web/build.ts
	;;
sim)
	odin test zsp -o:speed -out:build/sim$EXE $SMALL -define:ZSP_SEEDS=${2:-5000} -define:ZSP_FIRST_SEED=${3:-1000} \
		-define:ZSP_TEXT_SEEDS=${2:-5000} -define:ZSP_FUZZ=$((${2:-5000} / 10))
	odin test find -o:speed -out:build/find-sim$EXE $SMALL -define:ZSP_FIND_SEEDS=${2:-5000} -define:ZSP_FIND_FIRST=${3:-1000} \
		-define:ZSP_FIND_ASK=2 -define:ZSP_FIND_WALK=4 -define:ZSP_FIND_DEAD=8 -define:ZSP_FIND_TOUCHED=3 -define:ZSP_FIND_RUN=64 -define:ZSP_FIND_HOT=0
	;;
bench)
	if [ "${2:-}" = streams ]; then
		odin build host -build-mode:test -o:speed -out:build/bench-streams$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_BENCH_BYTES=${3:-268435456} -define:ODIN_TEST_NAMES=host.bench_streams
		build/bench-streams$EXE >build/bench-streams.log 2>&1 || { sed '/^\[INFO/d' build/bench-streams.log; exit 1; }
		sed '/^\[INFO/d' build/bench-streams.log
	elif [ "${2:-}" = calls ]; then
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true
		odin build bench/calls -o:speed -out:build/bench-calls$EXE $STRICT
		case " $* " in *" --relay workerd "* | *" --relay both "* | *" --relay=workerd "* | *" --relay=both "*) relay_deps && wasm ;; esac
		shift 2
		$PYTHON bench/calls.py "$@"
	elif [ "${2:-}" = client ]; then
		odin build client/live -build-mode:test -o:speed -out:build/bench-client$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_BENCH_ROUNDS=${3:-2000} -define:ODIN_TEST_NAMES=live.bench_in_process
		build/bench-client$EXE >build/bench-client.log 2>&1 || { sed '/^\[INFO/d' build/bench-client.log; exit 1; }
		sed '/^\[INFO/d' build/bench-client.log
	elif [ "${2:-}" = log ]; then
		odin build host -build-mode:test -o:speed -out:build/bench-log$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_BENCH_LOG_WRITES=${3:-1000} -define:ZSP_BENCH_LOG_MB=${4:-256} -define:ODIN_TEST_NAMES=host.bench_log
		build/bench-log$EXE >build/bench-log.log 2>&1 || { sed '/^\[INFO/d' build/bench-log.log; exit 1; }
		sed '/^\[INFO/d' build/bench-log.log
	elif [ "${2:-}" = timers ]; then
		odin build host -build-mode:test -o:speed -out:build/bench-timers$EXE $STRICT -define:ZSP_BENCH=true -define:ODIN_TEST_NAMES=host.bench_timers
		build/bench-timers$EXE >build/bench-timers.log 2>&1 || { sed '/^\[INFO/d' build/bench-timers.log; exit 1; }
		sed '/^\[INFO/d' build/bench-timers.log
	elif [ "${2:-}" = stalls ]; then
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_TICKS=true
		shift 2
		$PYTHON bench/stalls.py "$@"
	elif [ "${2:-}" = rosters ]; then
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_TICKS=true
		$PYTHON bench/rosters.py build/zspd-bench$EXE . ${3:-admit} ${4:-20}
	elif [ "${2:-}" = relay-rosters ]; then
		odin build zspd -o:speed -out:build/zspd-bench$EXE $STRICT -define:ZSP_BENCH=true -define:ZSP_TICKS=true
		$PYTHON bench/relay_rosters.py build/zspd-bench$EXE . ${3:-4} ${4:-10}
	elif [ "${2:-}" = web ]; then
		[ -f build/zspd$EXE ] || odin build zspd -out:build/zspd$EXE -debug $STRICT
		! stale web/src/node.wasm || web_wasm
		web_deps
		node web/build.ts
		node --expose-gc web/test/bench.ts ${3:-100000}
		node web/test/browsers.ts bench
	elif [ "${2:-}" = partial ]; then
		odin build zspd -out:build/zspd-speed$EXE -o:speed $STRICT
		! stale web/src/node.wasm || web_wasm
		web_deps
		ZSPD=build/zspd-speed$EXE node web/test/browsers.ts partial ${3:-100000}
	elif [ "${2:-}" = mirror ]; then
		web_deps
		if [ "${3:-}" = table ]; then
			shift 3
			$PYTHON bench/mirror.py luau "$@" && $PYTHON bench/mirror.py ts "$@"
		else
			lune run luau/tests/mirror_bench.luau ${3:-2000}
			node --expose-gc web/test/mirror_bench.ts ${3:-2000}
		fi
	elif [ "${2:-}" = find ]; then
		odin build bench/find -out:build/bench-find$EXE -o:speed $STRICT
		build/bench-find$EXE ${3:-1000000}
	elif [ "${2:-}" = aead ]; then
		if [ "${3:-}" = wasm ]; then
			node bench/aead_wasm/run.mjs && node bench/aead_wasm/run.mjs simd
		else
			odin build bench/aead -out:build/bench-aead$EXE -o:speed $STRICT
			shift 2
			build/bench-aead$EXE "$@"
		fi
	elif [ "${2:-}" = edits ]; then
		odin build bench/edits -out:build/bench-edits$EXE -o:speed $STRICT
		build/bench-edits$EXE
	else
		odin build bench -out:build/bench$EXE -o:speed $STRICT
		build/bench$EXE build/bench-data
	fi
	;;
nat) odin build zspd -out:build/zspd -debug $STRICT && sudo tests/nat.sh && sudo env NAT_B=--random-fully EXPECT_RELAY=1 tests/nat.sh &&
	odin build host -build-mode:test -out:build/v6-made-test $STRICT -define:ODIN_TEST_NAMES=host.v6_on_a_made_network && sudo tests/v6_privacy.sh ;;
lint)
	shift
	$PYTHON tools/lint.py "$@"
	;;
pre-push) $PYTHON tools/lint.py --pre-push ;;
odin-release)
	release=$(toml toolchain version)
	[ -n "$release" ] && echo "$release"
	;;
slow) wasm && odin build zspd -out:build/zspd$EXE -debug $STRICT $TESTING && end_to_end slow_hibernation ;;
*)
	echo "usage: ./x [check|lint [--rev <commit>] [paths]|pre-push|test|selftest|selftest crash|build|wasm|web|sim|crash|bench [find|edits|mirror|web|partial|streams|log|timers|stalls|aead|calls]|nat|slow|odin-release]"
	exit 2
	;;
esac
