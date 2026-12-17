#!/usr/bin/env bash
# Plain script test for bin/test-slot (temp slot dir, 2 slots).
set -u
here=$(cd "$(dirname "$0")" && pwd)
slot="$here/test-slot"
tmp=$(mktemp -d)
export TEST_SLOT_COUNT=2
unset TEST_SLOT_HELD
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
trap 'kill $(jobs -p) 2>/dev/null' EXIT

# exit code passthrough
TEST_SLOT_DIR="$tmp/a" "$slot" -- sh -c 'exit 7'; check "exit code" "$?" 7

# TEST_SLOT_HELD=1 runs directly and creates no lock
TEST_SLOT_DIR="$tmp/b" TEST_SLOT_HELD=1 "$slot" echo hi >/dev/null; check "held rc" "$?" 0
check "held creates no slot dir" "$([ -e "$tmp/b" ] && echo yes || echo no)" no

# child sees TEST_SLOT_HELD=1
check "child env" "$(TEST_SLOT_DIR="$tmp/a" "$slot" sh -c 'echo $TEST_SLOT_HELD')" 1

# two holders take both slots; a third waits, then proceeds
export TEST_SLOT_DIR="$tmp/c"
"$slot" sleep 31 & h1=$!
"$slot" sleep 31 & h2=$!
sleep 1
"$slot" echo third >"$tmp/third.out" 2>"$tmp/third.err" & h3=$!
sleep 3
check "third waits" "$(cat "$tmp/third.out")" ""
check "waiting line" "$(grep -c 'waiting for a slot (2 busy: ' "$tmp/third.err")" 1
check "holder listed" "$(grep -c 'sleep 31' "$tmp/third.err")" 1
kill $h1
wait $h3
check "third proceeds" "$(cat "$tmp/third.out")" third
kill $h2

# SIGKILL of a holder frees its slot
export TEST_SLOT_DIR="$tmp/d"
"$slot" sleep 32 & k1=$!
"$slot" sleep 32 & k2=$!
sleep 1
kill -9 $k1 $k2
sleep 1
"$slot" echo freed >"$tmp/freed.out" 2>"$tmp/freed.err"
check "freed slot runs" "$(cat "$tmp/freed.out")" freed
check "no wait after kill" "$(grep -c waiting "$tmp/freed.err")" 0

# unwritable slot dir: warn and run the command anyway, exit code passes through
mkdir "$tmp/ro" && chmod 500 "$tmp/ro"
TEST_SLOT_DIR="$tmp/ro/slots" "$slot" -- sh -c 'exit 5' 2>"$tmp/ro.err"; check "unwritable rc" "$?" 5
check "unwritable warns" "$(grep -c 'running without a slot' "$tmp/ro.err")" 1
chmod 700 "$tmp/ro"

# worker cap: default 2, a caller's value is kept
check "worker cap default" "$(TEST_SLOT_DIR="$tmp/w" env -u PYTEST_XDIST_AUTO_NUM_WORKERS "$slot" sh -c 'echo $PYTEST_XDIST_AUTO_NUM_WORKERS')" 2
check "worker cap kept" "$(TEST_SLOT_DIR="$tmp/w" PYTEST_XDIST_AUTO_NUM_WORKERS=7 "$slot" sh -c 'echo $PYTEST_XDIST_AUTO_NUM_WORKERS')" 7
check "vitest min default" "$(TEST_SLOT_DIR="$tmp/w" env -u VITEST_MIN_THREADS -u VITEST_MIN_FORKS "$slot" sh -c 'echo $VITEST_MIN_THREADS$VITEST_MIN_FORKS')" 11
check "vitest min kept" "$(TEST_SLOT_DIR="$tmp/w" VITEST_MIN_THREADS=3 VITEST_MIN_FORKS=4 "$slot" sh -c 'echo $VITEST_MIN_THREADS$VITEST_MIN_FORKS')" 34

exit $fail
