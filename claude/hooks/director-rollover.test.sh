#!/bin/sh
# director-rollover.test.sh - same-process lease adoption, resume-owner,
# rollover, and the director_rollover SessionStart hook. Hermetic: temp HOME,
# temp config and coordination roots, fixture repos, a PATH stub for herdr.
set -u
cd "$(dirname "$0")/../.." || exit 1
unset WORKFLOW_PERSONAL_ACCOUNT HERDR_PERSONAL CLAUDE_PERSONAL_ONLY
unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR CODEX_HOME XDG_STATE_HOME
# Never inherit the running session's identity: a gate case that means
# "variable absent" must really lack it, even when run inside a director.
unset HERDR_ENV CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_SESSION_ID HERDR_PANE_ID HERDR_ROLLOVER_TOKEN
TMPDIR=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) || TMPDIR=""
[ -n "$TMPDIR" ] || TMPDIR=/tmp
TMPDIR=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$TMPDIR")
export TMPDIR
PASS=0
FAIL=0
REPO_ROOT=$(pwd)
export REPO_ROOT

# An armed-pane `gh`: any check that is not itself testing the unarmed gate
# prepends this to PATH so the new director_rollover armed check passes
# through to the behavior under test.
ARMED_GH_BIN="$TMPDIR/rollover-armed-gh.$$"
mkdir -p "$ARMED_GH_BIN"
printf '#!/bin/sh\n# gh_post_shim.py\nexit 0\n' > "$ARMED_GH_BIN/gh"
chmod +x "$ARMED_GH_BIN/gh"
export ARMED_GH_BIN

# check LABEL -- runs a sh snippet on stdin in a fresh fixture: a git repo
# with a fake origin (FX_REPO, FX_SLUG), temp config/coordination roots, and
# CORE pointing at the core CLI. Exit 0 pass, non-zero fail.
check() {
    label="$1"
    body=$(cat)  # read the snippet before any fixture command can touch stdin
    FX=$(mktemp -d); export FX
    FX_SOCKS="/tmp/cc-socks-9$(python3 -c 'import random; print("%09d" % random.randrange(10**9))')"
    export FX_SOCKS
    mkdir -m 700 "$FX_SOCKS"
    HERDR_COORDINATION_ROOT="$FX/coord"; export HERDR_COORDINATION_ROOT
    CLAUDE_CONFIG_DIR="$FX/config"; export CLAUDE_CONFIG_DIR
    HOME="$FX/home"; export HOME
    mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR" "$FX/bin"
    FX_REPO="$FX/repo"; export FX_REPO
    git init -q "$FX_REPO"
    git -C "$FX_REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x
    git -C "$FX_REPO" remote add origin "git@example.invalid:org/rollover-$$.git"
    FX_SLUG=$(python3 -c '
import sys
sys.path.insert(0, sys.argv[2] + "/claude/hooks")
import herdr_orch_core as c
from workflow_context import repository_context
ctx = repository_context(sys.argv[1])
print(c.repo_slug(c.context_git(ctx["root"], "remote", "get-url", "origin"), ctx["common_dir"]))
' "$FX_REPO" "$REPO_ROOT"); export FX_SLUG
    CORE="python3 $REPO_ROOT/claude/hooks/herdr_orch_core.py"; export CORE
    if printf '%s\n' "$body" | sh -e - > "$FX/out" 2>&1; then
        printf 'PASS  %s\n' "$label"; PASS=$((PASS + 1))
    else
        printf 'FAIL  %s\n' "$label" >&2; sed 's/^/      /' "$FX/out" >&2
        FAIL=$((FAIL + 1))
    fi
    rm -rf "$FX" "$FX_SOCKS"
}

check "adopt: same pid, caller is a descendant, fresh lease -> new session, fence +1" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
F2=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ --messaging-socket "$SOCK")
test "$F2" -eq $((F1 + 1))
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --fence "$F2"
if $CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"; then exit 1; fi
SH

check "adopt refused: lease pid is a live non-ancestor (forged pid and socket) -> BUSY" <<'SH'
sleep 60 & SIB=$!
SOCK=/tmp/cc-socks/$SIB.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $SIB --messaging-socket "$SOCK" >/dev/null
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $SIB --messaging-socket "$SOCK") && rc=0 || rc=$?
kill $SIB
test "$rc" = 1
test "$out" = BUSY
SH

check "adopt refused: different pid -> BUSY" <<'SH'
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock >/dev/null
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid 1 --messaging-socket /tmp/cc-socks/1.sock) && rc=0 || rc=$?
test "$rc" = 1
test "$out" = BUSY
SH

check "adopt refused: no messaging socket -> BUSY" <<'SH'
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock >/dev/null
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $$) && rc=0 || rc=$?
test "$rc" = 1
test "$out" = BUSY
SH

check "adopt refused: ps missing or failing fails closed -> BUSY, no traceback" <<'SH'
SOCK=$FX_SOCKS/$$.sock
: > "$SOCK"
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK" >/dev/null
PY=$(command -v python3); GIT=$(command -v git); SHELL_BIN=$(command -v sh)
mkdir -p "$FX/nops" "$FX/badps"
for d in nops badps; do ln -s "$PY" "$FX/$d/python3"; ln -s "$GIT" "$FX/$d/git"; ln -s "$SHELL_BIN" "$FX/$d/sh"; done
# A ps that prints the target pid but fails: a missing returncode check would adopt.
printf '#!/bin/sh\necho %s\nexit 1\n' "$$" > "$FX/badps/ps"; chmod +x "$FX/badps/ps"
# `; true` keeps sh from exec-ing python, so the direct parent is NOT $$ and
# _is_ancestor has to call ps to reach it.
for d in nops badps; do
    out=$(PATH="$FX/$d" "$FX/$d/sh" -c '"$0" "$1" claim-owner --repo-path "$2" --runtime claude --repo-slug "$3" --session 22222222-2222-4222-8222-222222222222 --host h --pid "$4" --messaging-socket "$5"; true' \
        "$FX/$d/python3" "$REPO_ROOT/claude/hooks/herdr_orch_core.py" "$FX_REPO" "$FX_SLUG" "$$" "$SOCK" 2>"$FX/err-$d")
    test "$out" = BUSY
    if grep -q Traceback "$FX/err-$d"; then exit 1; fi
done
SH

# If the nops/badps runs fail for a reason other than adoption (account
# selection needing another binary on the restricted PATH), symlink that
# binary into both directories too; never add a working ps.

check "adopt refused: codex runtime lease is never adopted" <<'SH'
python3 - <<'PY'
import os, sys, time
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_coordination as co
old = {"session_id": "a", "pid": 42, "runtime": "codex", "thread_id": "t",
       "account_id": "acct", "control_tier": "launcher", "heartbeat_ts": time.time(), "fence": 3}
tx = object.__new__(co.OwnerTransaction)
tx.account_id = "acct"
assert not tx._adoptable(old, 42, "codex", "t")
assert not tx._adoptable(dict(old, runtime="claude", thread_id=None, account_id="other"), 42, "claude", None)
assert not tx._adoptable(dict(old, runtime="claude", thread_id=None, control_tier="lead"), 42, "claude", None)
assert not tx._adoptable(dict(old, runtime="claude", thread_id=None), None, "claude", None)
assert not tx._adoptable(dict(old, runtime="claude", thread_id=None), True, "claude", None)
assert tx._adoptable(dict(old, runtime="claude", thread_id=None), 42, "claude", None)
PY
SH

check "same-session re-claim is unchanged" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
F2=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
test -n "$F2"
test "$F2" -ge "$F1"
SH

check "pid_start: process_start_id, _valid_owner, _owner_metadata, _adoptable matrix" <<'SH'
python3 - <<'PY'
import os, sys, time
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_coordination as co
me = co.process_start_id(os.getpid())
assert isinstance(me, str) and me and me == co.process_start_id(os.getpid()), me
assert co.process_start_id(1) not in (None, me)
assert co.process_start_id(99999999) is None
assert co.process_start_id(0) is None and co.process_start_id("1") is None
base = {"session_id": "a", "host": "h", "pid": 42, "fence": 3, "heartbeat_ts": time.time()}
assert co._valid_owner(base) and co._valid_owner(dict(base, pid_start="ps:x"))
for bad in (5, "", "x" * 129, None):
    assert not co._valid_owner(dict(base, pid_start=bad)), bad
    assert not co._valid_pid_start(bad), bad
assert co._owner_metadata(dict(base, pid_start="ps:x"))["pid_start"] == "ps:x"
assert "pid_start" not in co._owner_metadata(base)
assert "pid_start" not in co._observation(dict(base, pid_start="ps:x"))
old = {"session_id": "a", "pid": 42, "runtime": "claude", "thread_id": None, "account_id": "acct",
       "control_tier": "launcher", "heartbeat_ts": time.time(), "fence": 3, "pid_start": "ps:a"}
tx = object.__new__(co.OwnerTransaction)
tx.account_id = "acct"
assert tx._adoptable(old, 42, "claude", None, "ps:a")
assert not tx._adoptable(old, 42, "claude", None, "ps:b")
assert not tx._adoptable(old, 42, "claude", None, None)
legacy = {k: v for k, v in old.items() if k != "pid_start"}
assert tx._adoptable(legacy, 42, "claude", None)
assert tx._adoptable(legacy, 42, "claude", None, None)
PY
SH

check "pid_start: a fresh claim records the claimant's start identity" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK" >/dev/null
python3 - "$$" <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
import herdr_coordination as co
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    cur = dict(tx.current)
assert cur["pid"] == int(sys.argv[1]), cur
assert cur["pid_start"] == co.process_start_id(int(sys.argv[1])), cur
PY
SH

check "recycled start identity: resume-owner refuses (exit 3); claim-owner takes over (pid-recycled)" <<'SH'
SOCK=$FX_SOCKS/$$.sock
: > "$SOCK"
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
python3 - "$$" <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
import herdr_coordination as co
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
live = co.process_start_id(int(sys.argv[1]))
assert isinstance(live, str), live
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    tx.current = dict(tx.current, pid_start=live.split(":", 1)[0] + ":forged-earlier-process")
    tx._owner_write(tx.current)
PY
$CORE resume-owner --repo-path "$FX_REPO" --session 33333333-3333-4333-8333-333333333333 \
    --messaging-socket "$SOCK" > "$FX/resume" 2>&1 && rc=0 || rc=$?
test "$rc" = 3
test ! -s "$FX/resume"
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ --messaging-socket "$SOCK" 2>"$FX/err") && rc=0 || rc=$?
test "$rc" = 0
test "$out" -eq $((F1 + 1))
grep -q '^\[INFO\] lease holder gone (pid-recycled)' "$FX/err"
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
grep '"event":"takeover"' "$RD/rollover.jsonl" | grep -q '"reason":"pid-recycled"'
SH

check "liveness: an unconfirmed holder identity with its socket gone is taken over (socket-missing)" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket "$FX_SOCKS/$OLD.sock")
python3 - <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    tx.current = {k: v for k, v in tx.current.items() if k != "pid_start"}
    tx._owner_write(tx.current)
PY
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ --messaging-socket "$FX_SOCKS/$$.sock" 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 0
test "$out" -eq $((F1 + 1))
grep -q '^\[INFO\] lease holder gone (socket-missing)' "$FX/err"
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
grep '"event":"takeover"' "$RD/rollover.jsonl" | grep -q '"reason":"socket-missing"'
SH

check "liveness: a start identity under the other probe scheme is unconfirmed, not recycled (BUSY)" <<'SH'
sleep 60 & OLD=$!
: > "$FX_SOCKS/$OLD.sock"
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket "$FX_SOCKS/$OLD.sock")
python3 - "$OLD" <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
import herdr_coordination as co
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
live = co.process_start_id(int(sys.argv[1]))
assert isinstance(live, str), live
other = "linux:forged-boot:1" if live.startswith("ps:") else "ps:Thu Jan  1 00:00:00 1970"
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    tx.current = dict(tx.current, pid_start=other)
    tx._owner_write(tx.current)
PY
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ --messaging-socket "$FX_SOCKS/$$.sock" 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 1
test "$out" = BUSY
if grep -q 'lease holder gone' "$FX/err"; then exit 1; fi
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
SH

check "liveness: same-process adoption of a legacy record without its socket is not a takeover" <<'SH'
SOCK=$FX_SOCKS/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
test ! -e "$SOCK"
python3 - <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    tx.current = {k: v for k, v in tx.current.items() if k != "pid_start"}
    tx._owner_write(tx.current)
PY
F2=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ --messaging-socket "$SOCK" 2>"$FX/err")
test "$F2" -eq $((F1 + 1))
if grep -q 'lease holder gone' "$FX/err"; then exit 1; fi
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
test ! -e "$RD/rollover.jsonl"
SH

check "adopt: a legacy record without pid_start still adopts by pid and gains pid_start" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
python3 - <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    tx.current = {k: v for k, v in tx.current.items() if k != "pid_start"}
    tx._owner_write(tx.current)
PY
F2=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ --messaging-socket "$SOCK")
test "$F2" -eq $((F1 + 1))
python3 - <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    assert isinstance(tx.current.get("pid_start"), str), tx.current
PY
SH

check "resume-owner: a legacy record without pid_start still resumes and gains pid_start" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
python3 - <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    tx.current = {k: v for k, v in tx.current.items() if k != "pid_start"}
    tx._owner_write(tx.current)
PY
$CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket "$SOCK" > "$FX/info"
grep -qxF "repo_slug=$FX_SLUG session=22222222-2222-4222-8222-222222222222 fence=$((F1 + 1))" "$FX/info"
python3 - <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
c.select_payload(argparse.Namespace(repo_path=os.environ["FX_REPO"], runtime="claude",
                                    personal=False, repo_slug=os.environ["FX_SLUG"]))
with c.owner_transaction(c.repo_dir(os.environ["FX_SLUG"])) as tx:
    assert isinstance(tx.current.get("pid_start"), str), tx.current
PY
SH

check "resume-owner: adopts after /clear and prints INFO with the new fence" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
$CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket "$SOCK" > "$FX/info"
grep -q '^\[INFO\] herdr director rollover: lease re-established in place\.$' "$FX/info"
grep -qxF "repo_slug=$FX_SLUG session=22222222-2222-4222-8222-222222222222 fence=$((F1 + 1))" "$FX/info"
grep -q '^watch: none found' "$FX/info"
grep -q '^Next: load the herdr-orchestration skill' "$FX/info"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --fence $((F1 + 1))
SH

check "resume-owner: reports a live watch that descends from the socket pid, ignores another slug" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK" >/dev/null
python3 -c 'import time; time.sleep(60)' herdr_orch_core.py watch --repo-slug "${FX_SLUG}x" & OTHER=$!
sleep 1
$CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket "$SOCK" > "$FX/info1"
python3 -c 'import time; time.sleep(60)' herdr_orch_core.py watch --repo-slug "$FX_SLUG" --since-epoch 1 & W=$!
sleep 1
$CORE resume-owner --repo-path "$FX_REPO" --session 33333333-3333-4333-8333-333333333333 \
    --messaging-socket "$SOCK" > "$FX/info2" && rc=0 || rc=$?
kill $OTHER $W
grep -q '^watch: none found' "$FX/info1"
test "$rc" = 0
grep -q "^watch: live (pids $W); do not arm another" "$FX/info2"
grep -q 'watch-pids --repo-slug' "$FX/info2"
SH

check "resume-owner lists every live watch; watch-pids matches and ignores another slug" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK" >/dev/null
python3 -c 'import time; time.sleep(60)' herdr_orch_core.py watch --repo-slug "$FX_SLUG" & W1=$!
python3 -c 'import time; time.sleep(60)' herdr_orch_core.py watch --repo-slug "$FX_SLUG" & W2=$!
python3 -c 'import time; time.sleep(60)' herdr_orch_core.py watch --repo-slug "${FX_SLUG}x" & OTHER=$!
# Same slug but outside this process tree: the subshell exits, so the watch is
# reparented away from $$ and must not be listed.
( python3 -c 'import time; time.sleep(60)' herdr_orch_core.py watch --repo-slug "$FX_SLUG" & echo $! > "$FX/orphan.pid" )
sleep 1
$CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket "$SOCK" > "$FX/info"
$CORE watch-pids --repo-slug "$FX_SLUG" --messaging-socket "$SOCK" > "$FX/pids"
$CORE watch-pids --repo-slug "${FX_SLUG}y" --messaging-socket "$SOCK" > "$FX/none"
kill $W1 $W2 $OTHER "$(cat "$FX/orphan.pid")"
LO=$W1; HI=$W2; if [ "$W2" -lt "$W1" ]; then LO=$W2; HI=$W1; fi
grep -q "^watch: live (pids $LO,$HI); do not arm another" "$FX/info"
test "$(cat "$FX/pids" | tr '\n' ' ')" = "$LO $HI "
test ! -s "$FX/none"
# the watch-pids scan itself (a descendant naming --repo-slug) is never listed
# a shell wrapper carrying the watch text (as a Monitor's zsh -c does) is not a watch
sh -c 'sleep 30; : herdr_orch_core.py watch --repo-slug '"$FX_SLUG" & WRAP=$!
sleep 1
$CORE watch-pids --repo-slug "$FX_SLUG" --messaging-socket "$SOCK" > "$FX/pids2"
kill $WRAP
if grep -qx "$WRAP" "$FX/pids2"; then exit 1; fi
test "$(wc -l < "$FX/pids" | tr -d ' ')" = 2
SH

check "resume-owner: exit 3, silent, no write when another pid holds the lease" <<'SH'
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid 1 --messaging-socket /tmp/cc-socks/1.sock)
out=$($CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket /tmp/cc-socks/$$.sock) && rc=0 || rc=$?
test "$rc" = 3
test -z "$out"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
SH

check "resume-owner: exit 3 and silent with no lease, and claims nothing" <<'SH'
out=$($CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket /tmp/cc-socks/$$.sock) && rc=0 || rc=$?
test "$rc" = 3
test -z "$out"
if $CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --fence 1; then exit 1; fi
SH

check "resume-owner: exit 3 on an invalid socket or a non-repo path" <<'SH'
out=$($CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket /nope/1.sock) && rc=0 || rc=$?
test "$rc" = 3
test -z "$out"
mkdir -p "$FX/plain"
out=$($CORE resume-owner --repo-path "$FX/plain" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket /tmp/cc-socks/$$.sock 2>/dev/null) && rc=0 || rc=$?
test "$rc" = 3
test -z "$out"
SH

check "resume: a stale lease under the same pid and account is re-claimed" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
# stale_secs=0 makes the existing lease stale without editing any record; the
# python process's parent is this shell ($$), so ancestry holds.
python3 - "$FX_REPO" "$FX_SLUG" "$F1" "$$" <<'PY'
import argparse, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
repo, slug, f1, pid = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
c.select_payload(argparse.Namespace(repo_path=repo, repo_slug=slug, runtime="claude", personal=False))
sel = c._PAYLOAD_SELECTION.get()
fence = c.claim_owner(c.repo_dir(slug), "22222222-2222-4222-8222-222222222222", "h", pid,
                      stale_secs=0, messaging_socket="/tmp/cc-socks/%d.sock" % pid,
                      context=sel["context"], expected_slug=slug, runtime="claude",
                      scope=sel["scope"], require_pid=pid)
assert fence == f1 + 1, fence
PY
SH

check "resume eligibility: pid, ancestry, account, runtime, thread, tier all required" <<'SH'
python3 - <<'PY'
import os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
cur = {"pid": 42, "account_id": "a", "runtime": "claude", "thread_id": None,
       "control_tier": "launcher", "session_id": "s", "fence": 3, "heartbeat_ts": 0}
ok = c._resume_eligible
assert ok(cur, 42, 42, "a")
assert not ok(None, 42, 42, "a")
assert not ok(cur, 43, 43, "a")
assert not ok(cur, 42, None, "a")                       # ancestry not proven
assert not ok(dict(cur, account_id="b"), 42, 42, "a")   # stale lease from another account
assert not ok(dict(cur, runtime="codex"), 42, 42, "a")
assert not ok(dict(cur, thread_id="t"), 42, 42, "a")
assert not ok(dict(cur, control_tier="lead"), 42, 42, "a")
PY
SH

check "resume-owner: exit 3, silent, no write when the lease pid is not an ancestor" <<'SH'
sleep 60 & SIB=$!
SOCK=/tmp/cc-socks/$SIB.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $SIB --messaging-socket "$SOCK")
out=$($CORE resume-owner --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket "$SOCK") && rc=0 || rc=$?
kill $SIB
test "$rc" = 3
test -z "$out"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
SH

# Fixture: write a rollover-pending marker.
# Args: path token pane from_session from_fence ttl_secs.
WRITE_MARKER="$TMPDIR/rollover-write-marker.$$.py"
cat > "$WRITE_MARKER" <<'PY'
import json, sys, time
path, token, pane, sess, fence, ttl = sys.argv[1:7]
now = time.time()
json.dump({"v": 1, "token": token, "pane": pane, "from_session": sess,
           "from_fence": int(fence), "from_pane": "w9:p1", "carry": "",
           "created_ts": now, "expires_ts": now + float(ttl)}, open(path, "w"))
PY
export WRITE_MARKER
T=0123456789abcdef0123456789abcdef; export T

check "handover: new pane adopts through the marker" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
test -d "$RD"
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
F2=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock)
kill $OLD
test "$F2" -eq $((F1 + 1))
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --fence "$F2"
test ! -e "$RD/rollover-pending.json"
python3 - "$RD" "$$" "$T" "$F1" <<'PY'
import hashlib, json, sys
rd, pid, token, f1 = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
owner = json.load(open(rd + "/owner.json"))
assert owner["pid"] == pid and owner["messaging_socket"] == f"/tmp/cc-socks/{pid}.sock", owner
assert owner["session_id"] == "22222222-2222-4222-8222-222222222222", owner
raw = open(rd + "/rollover.jsonl").read()
assert token not in raw
lines = [json.loads(l) for l in raw.splitlines()]
assert len(lines) == 1, lines
a = lines[0]
assert a["v"] == 2 and a["event"] == "adopted", a
assert a["handover"] == hashlib.sha256(token.encode()).hexdigest()[:16], a
assert (a["from_session"], a["from_fence"]) == ("11111111-1111-4111-8111-111111111111", f1), a
assert (a["session"], a["fence"], a["pane"]) == ("22222222-2222-4222-8222-222222222222", f1 + 1, "w9:p2"), a
PY
SH

check "handover declines: wrong token (other hex, then non-hex) -> BUSY" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
for BAD in ffffffffffffffffffffffffffffffff 'é-not-hex'; do
    out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN="$BAD" $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
        --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
        --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
    test "$rc" = 1; test "$out" = BUSY
    ! grep -q Traceback "$FX/err"
done
kill $OLD
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test -e "$RD/rollover-pending.json"
test ! -e "$RD/rollover.jsonl"
SH

check "handover declines: wrong pane -> BUSY" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
out=$(HERDR_PANE_ID=w9:p3 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 1; test "$out" = BUSY
! grep -q Traceback "$FX/err"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test -e "$RD/rollover-pending.json"
test ! -e "$RD/rollover.jsonl"
SH

check "handover declines: expired marker -> BUSY" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" -1
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 1; test "$out" = BUSY
! grep -q Traceback "$FX/err"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test -e "$RD/rollover-pending.json"
test ! -e "$RD/rollover.jsonl"
SH

check "handover declines: marker from_fence differs from the lease -> BUSY" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$((F1 + 1))" 60
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 1; test "$out" = BUSY
! grep -q Traceback "$FX/err"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test -e "$RD/rollover-pending.json"
test ! -e "$RD/rollover.jsonl"
SH

check "handover declines: marker from_session differs from the lease -> BUSY" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 33333333-3333-4333-8333-333333333333 "$F1" 60
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 1; test "$out" = BUSY
! grep -q Traceback "$FX/err"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test -e "$RD/rollover-pending.json"
test ! -e "$RD/rollover.jsonl"
SH

check "handover declines: no marker -> BUSY" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 1; test "$out" = BUSY
! grep -q Traceback "$FX/err"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test ! -e "$RD/rollover.jsonl"
SH

check "handover declines: malformed marker (not JSON, bad token, bool fence) -> BUSY" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
for BODY in 'not json' \
    '{"v":1,"token":"XYZ","pane":"w9:p2","from_session":"11111111-1111-4111-8111-111111111111","from_fence":1,"from_pane":"w9:p1","carry":"","created_ts":1,"expires_ts":9999999999}' \
    "{\"v\":1,\"token\":\"$T\",\"pane\":\"w9:p2\",\"from_session\":\"11111111-1111-4111-8111-111111111111\",\"from_fence\":true,\"from_pane\":\"w9:p1\",\"carry\":\"\",\"created_ts\":1,\"expires_ts\":9999999999}"; do
    printf '%s' "$BODY" > "$RD/rollover-pending.json"
    out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
        --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
        --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
    test "$rc" = 1; test "$out" = BUSY
    ! grep -q Traceback "$FX/err"
done
kill $OLD
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test -e "$RD/rollover-pending.json"
test ! -e "$RD/rollover.jsonl"
SH

check "handover declines: consumed marker cannot adopt twice" <<'SH'
sleep 60 & OLD=$!
sleep 60 & NEW=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
F2=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $NEW \
    --messaging-socket /tmp/cc-socks/$NEW.sock)
test "$F2" -eq $((F1 + 1))
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 33333333-3333-4333-8333-333333333333 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
kill $OLD $NEW
test "$rc" = 1; test "$out" = BUSY
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --fence "$F2"
test "$(grep -c '"event":"adopted"' "$RD/rollover.jsonl")" = 1
SH

check "claim-owner without the variables is unchanged (BUSY)" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock 2>"$FX/err") && rc=0 || rc=$?
kill $OLD
test "$rc" = 1; test "$out" = BUSY
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
test -e "$RD/rollover-pending.json"
test ! -e "$RD/rollover.jsonl"
SH

check "liveness: a live handover marker reserves a dead holder's lease for its successor" <<'SH'
DEAD=$(python3 -c 'import subprocess; p = subprocess.Popen(["true"]); p.wait(); print(p.pid)')
: > "$FX_SOCKS/$DEAD.sock"
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid "$DEAD" --messaging-socket "$FX_SOCKS/$DEAD.sock")
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
out=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 33333333-3333-4333-8333-333333333333 --host h --pid $$ \
    --messaging-socket "$FX_SOCKS/$$.sock" 2>"$FX/err") && rc=0 || rc=$?
test "$rc" = 1; test "$out" = BUSY
if grep -q 'lease holder gone' "$FX/err"; then exit 1; fi
test ! -e "$RD/rollover.jsonl"
F2=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket "$FX_SOCKS/$$.sock" 2>"$FX/err")
test "$F2" -eq $((F1 + 1))
if grep -q 'lease holder gone' "$FX/err"; then exit 1; fi
test "$(grep -c '"event":"adopted"' "$RD/rollover.jsonl")" = 1
test "$(grep -c '"event":"takeover"' "$RD/rollover.jsonl")" = 0
SH

check "token set, no marker: same-process adoption still adopts" <<'SH'
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
F2=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock)
test "$F2" -eq $((F1 + 1))
test -z "$(find "$FX" -name rollover.jsonl)"
SH

check "token set, no marker: stale lease is taken over" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
F2=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock --stale-secs 0)
kill $OLD
test "$F2" -eq $((F1 + 1))
SH

check "handover_adoptable matrix: session/fence, new session, runtime, thread, account, tier" <<'SH'
python3 - <<'PY'
import os, sys, time
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_coordination as co
old = {"session_id": "a", "pid": 42, "runtime": "claude", "thread_id": None,
       "account_id": "acct", "control_tier": "launcher", "heartbeat_ts": time.time(), "fence": 3}
tx = object.__new__(co.OwnerTransaction)
tx.account_id = "acct"
assert tx.handover_adoptable(old, ("a", 3), "b", "claude", None)
assert not tx.handover_adoptable(old, None, "b", "claude", None)
assert not tx.handover_adoptable(None, ("a", 3), "b", "claude", None)
assert not tx.handover_adoptable(old, ("a", 4), "b", "claude", None)
assert not tx.handover_adoptable(old, ("z", 3), "b", "claude", None)
assert not tx.handover_adoptable(old, ("a", 3), "a", "claude", None)
assert not tx.handover_adoptable(old, ("a", 3), "b", "codex", "t")
assert not tx.handover_adoptable(dict(old, runtime="codex", thread_id="t"), ("a", 3), "b", "claude", None)
assert not tx.handover_adoptable(old, ("a", 3), "b", "claude", "t")
assert not tx.handover_adoptable(dict(old, account_id="other"), ("a", 3), "b", "claude", None)
assert not tx.handover_adoptable(dict(old, control_tier="lead"), ("a", 3), "b", "claude", None)
PY
SH

# Scripted herdr for the handover checks; logs every call to $FX/herdr.log.
# pane split: $FX/fail.split makes it fail; saves the --env token to
#   $FX/token; runs $FX/on-split if present; replies pane w9:p2.
# pane run: $FX/fail.run makes it fail; runs $FX/on-run if present, then
#   $FX/fail.run.after makes it fail.
# anything else: ok.
HANDOVER_STUB="$TMPDIR/rollover-handover-stub.$$"
cat > "$HANDOVER_STUB" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$FX/herdr.log"
case "$1 $2" in
  "pane split")
    [ -e "$FX/fail.split" ] && { echo boom >&2; exit 7; }
    for a in "$@"; do case "$a" in HERDR_ROLLOVER_TOKEN=*) printf '%s' "${a#HERDR_ROLLOVER_TOKEN=}" > "$FX/token" ;; esac; done
    [ -e "$FX/on-split" ] && sh "$FX/on-split" >> "$FX/hook.log" 2>&1
    printf '{"id":"x","result":{"pane":{"pane_id":"w9:p2"}}}\n' ;;
  "pane run")
    [ -e "$FX/fail.run" ] && { echo boom >&2; exit 7; }
    [ -e "$FX/on-run" ] && sh "$FX/on-run" >> "$FX/hook.log" 2>&1
    [ -e "$FX/fail.run.after" ] && { echo boom >&2; exit 7; }
    printf '{"id":"x","result":{"type":"ok"}}\n' ;;
  *) printf '{"id":"x","result":{"type":"ok"}}\n' ;;
esac
STUB
chmod +x "$HANDOVER_STUB"
export HANDOVER_STUB

check "rollover: stale fence sends nothing" <<'SH'
cat > "$FX/bin/herdr" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$FX/herdr.log"
printf '{"id":"x","result":{"type":"ok"}}\n'
STUB
chmod +x "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
out=$(PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence $((F + 5))) && rc=0 || rc=$?
test "$rc" = 1
test "$out" = "owner: stale-fence"
test ! -e "$FX/herdr.log"
SH

check "rollover: outside a herdr pane exits 2 and sends nothing" <<'SH'
cat > "$FX/bin/herdr" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$FX/herdr.log"
printf '{"id":"x","result":{"type":"ok"}}\n'
STUB
chmod +x "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
(unset HERDR_PANE_ID; PATH="$FX/bin:$PATH" $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" 2>/dev/null) && rc=0 || rc=$?
test "$rc" = 2
test ! -e "$FX/herdr.log"
SH

check "rollover: hands over to a new pane on ack, kills its watch, never types into a pane" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
sleep 60 & NEW=$!
python3 -c 'import time; time.sleep(60)' herdr_orch_core.py watch --repo-slug "$FX_SLUG" --since-epoch 1 & W=$!
cat > "$FX/on-run" <<EOF
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=\$(cat "$FX/token") $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$NEW.sock
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --carry "hold merges" \
    --ack-secs 20 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
wait $W && wrc=0 || wrc=$?
kill $NEW
test "$rc" = 0
test "$wrc" = 143
grep -qxF "rollover: handed over to pane w9:p2 (session 22222222-2222-4222-8222-222222222222, fence $((F + 1)))" "$FX/o"
grep -qxF "watch: stopped (pids $W)" "$FX/o"
grep -qxF 'Close this pane now, as your last tool call: herdr pane close w9:p1' "$FX/o"
grep -q '^\[INFO\] herdr director rollover: lease handed over' "$FX/hook.log"
grep -qxF 'carried: hold merges' "$FX/hook.log"
REAL_REPO=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$FX_REPO")
grep -q "^pane split w9:p1 --direction right --cwd $REAL_REPO --env HERDR_ROLLOVER_TOKEN=" "$FX/herdr.log"
grep -qxF "pane run w9:p2 director 'resume director'" "$FX/herdr.log"
! grep -q 'send-text\|send-keys\|pane close' "$FX/herdr.log"
TOKEN=$(cat "$FX/token")
! grep -q "$TOKEN" "$FX/o"
LOG=$(find "$FX" -name rollover.jsonl)
! grep -q "$TOKEN" "$LOG"
grep -q '"event":"adopted"' "$LOG"
grep -q '"event":"handed-over"' "$LOG"
test -z "$(find "$FX" -name rollover-pending.json)"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --fence $((F + 1))
SH

check "rollover: no ack within the bound keeps the lease, removes the marker, closes the new pane" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 1 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
grep -qxF "rollover: no ack from pane w9:p2 within 1 s; this session keeps the lease (fence $F)" "$FX/o"
test "$(tail -n 1 "$FX/herdr.log")" = "pane close w9:p2"
test -z "$(find "$FX" -name rollover-pending.json)"
grep -q '"event":"handover-failed".*"reason":"no-ack"' "$(find "$FX" -name rollover.jsonl)"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F"
SH

check "rollover: an ack whose adoption never landed keeps the lease and closes the pane" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
cat > "$FX/on-run" <<EOF
python3 -c '
import hashlib, json, sys
tok = open(sys.argv[1]).read()
line = {"v": 2, "ts": "x", "event": "adopted", "handover": hashlib.sha256(tok.encode()).hexdigest()[:16],
        "from_session": "11111111-1111-4111-8111-111111111111", "from_fence": int(sys.argv[3]),
        "session": "22222222-2222-4222-8222-222222222222", "fence": int(sys.argv[3]) + 1, "pane": "w9:p2"}
open(sys.argv[2], "a").write(json.dumps(line) + "\n")
' "$FX/token" "$RD/rollover.jsonl" "$F"
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 5 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
grep -q 'this session keeps the lease' "$FX/o"
test "$(tail -n 1 "$FX/herdr.log")" = "pane close w9:p2"
grep -q '"reason":"adoption-incomplete"' "$RD/rollover.jsonl"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F"
SH

check "rollover: split failure writes no marker and keeps the lease" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"; : > "$FX/fail.split"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
grep -qxF 'rollover: pane split failed; this session keeps the lease' "$FX/o"
test -z "$(find "$FX" -name rollover-pending.json)"
! grep -q 'pane close' "$FX/herdr.log"
grep -q '"reason":"split-failed"' "$(find "$FX" -name rollover.jsonl)"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F"
SH

check "rollover: pane run failure removes the marker and closes the new pane" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"; : > "$FX/fail.run"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
grep -qxF 'rollover: could not start director in pane w9:p2; this session keeps the lease' "$FX/o"
test "$(tail -n 1 "$FX/herdr.log")" = "pane close w9:p2"
test -z "$(find "$FX" -name rollover-pending.json)"
grep -q '"reason":"run-failed"' "$(find "$FX" -name rollover.jsonl)"
SH

check "rollover: pane run fails after the new pane adopted -> handed over, pane left open" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"; : > "$FX/fail.run.after"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
sleep 60 & NEW=$!
cat > "$FX/on-run" <<EOF
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=\$(cat "$FX/token") $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$NEW.sock
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 20 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
kill $NEW
test "$rc" = 0
grep -qxF "rollover: handed over to pane w9:p2 (session 22222222-2222-4222-8222-222222222222, fence $((F + 1)))" "$FX/o"
! grep -q 'keeps the lease' "$FX/o"
! grep -q 'pane close' "$FX/herdr.log"
test -z "$(find "$FX" -name rollover-pending.json)"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 22222222-2222-4222-8222-222222222222 --fence $((F + 1))
SH

check "rollover: fence lost between split and marker closes the new pane, writes no marker" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
cat > "$FX/on-split" <<EOF
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 33333333-3333-4333-8333-333333333333 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
grep -qxF 'owner: stale-fence' "$FX/o"
test "$(tail -n 1 "$FX/herdr.log")" = "pane close w9:p2"
! grep -q '^pane run' "$FX/herdr.log"
test -z "$(find "$FX" -name rollover-pending.json)"
SH

check "rollover: lease moved without an ack -> lease-moved, pane left open" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
cat > "$FX/on-run" <<EOF
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 33333333-3333-4333-8333-333333333333 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 1 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
grep -qxF 'rollover: lease moved without a handover ack; run the section-1 preflight' "$FX/o"
! grep -q 'keeps the lease' "$FX/o"
! grep -q 'pane close' "$FX/herdr.log"
test -z "$(find "$FX" -name rollover-pending.json)"
grep -q '"reason":"lease-moved"' "$(find "$FX" -name rollover.jsonl)"
SH

check "rollover: an unexpired own marker refuses with no herdr call" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p5 11111111-1111-4111-8111-111111111111 "$F" 60
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
grep -qxF 'rollover: rollover in progress for pane w9:p5' "$FX/o"
test ! -e "$FX/herdr.log"
test -e "$RD/rollover-pending.json"
SH

check "rollover: an expired own marker closes its pane, is removed, and the rollover proceeds" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p5 11111111-1111-4111-8111-111111111111 "$F" -1
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --ack-secs 1 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
test "$(head -n 1 "$FX/herdr.log")" = "pane close w9:p5"
grep -q '^pane split w9:p1 ' "$FX/herdr.log"
grep -q '"reason":"expired".*"to_pane":"w9:p5"' "$RD/rollover.jsonl"
grep -q '"reason":"no-ack"' "$RD/rollover.jsonl"
SH

check "rollover: a stale fence after a completed handover reports handed over" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE claim-owner --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session 22222222-2222-4222-8222-222222222222 --host h --pid $$ \
    --messaging-socket /tmp/cc-socks/$$.sock >/dev/null
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$OLD.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1" > "$FX/o" && rc=0 || rc=$?
kill $OLD
test "$rc" = 0
grep -qxF "rollover: handed over to pane w9:p2 (session 22222222-2222-4222-8222-222222222222, fence $((F1 + 1)))" "$FX/o"
grep -qxF 'watch: none found' "$FX/o"
grep -qxF 'Close this pane now, as your last tool call: herdr pane close w9:p1' "$FX/o"
test ! -e "$FX/herdr.log"
SH

check "rollover: a retry after /clear closes the superseded marker's pane and proceeds" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p5 11111111-1111-4111-8111-111111111111 "$F" 60
F2=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 33333333-3333-4333-8333-333333333333 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 33333333-3333-4333-8333-333333333333 --fence "$F2" --ack-secs 1 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
test "$rc" = 1
test "$(head -n 1 "$FX/herdr.log")" = "pane close w9:p5"
grep -q '^pane split w9:p1 ' "$FX/herdr.log"
grep -q '"reason":"superseded".*"to_pane":"w9:p5"' "$RD/rollover.jsonl"
grep -qxF "rollover: no ack from pane w9:p2 within 1 s; this session keeps the lease (fence $F2)" "$FX/o"
SH

check "rollover: a stale fence with an ack whose adoption never landed reports stale-fence" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
printf '{"v":2,"ts":"x","event":"adopted","handover":"0000000000000000","from_session":"11111111-1111-4111-8111-111111111111","from_fence":%s,"session":"22222222-2222-4222-8222-222222222222","fence":%s,"pane":"w9:p2"}\n' "$F" "$((F + 1))" >> "$RD/rollover.jsonl"
F2=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
test "$F2" -gt "$F"
out=$(PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F") && rc=0 || rc=$?
test "$rc" = 1
test "$out" = "owner: stale-fence"
test ! -e "$FX/herdr.log"
SH

check "rollover: --carry over the limit exits 2 before any herdr call" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
BIG=$(python3 -c 'print("x" * 4001)')
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" --carry "$BIG" 2>/dev/null && rc=0 || rc=$?
test "$rc" = 2
test ! -e "$FX/herdr.log"
SH

check "rollover prompt is named in the away-mode clear rule" <<'SH'
python3 - <<'PY'
import os, sys
root = os.environ["REPO_ROOT"]
sys.path.insert(0, root + "/claude/hooks")
import herdr_orch_core as c
doc = open(root + "/claude/skills/herdr-orchestration/references/away-mode.md").read()
assert c.ROLLOVER_PROMPT in c.rollover_launch("work")
assert f"`{c.ROLLOVER_PROMPT}`" in doc, "away-mode.md must name the rollover prompt as a non-owner turn"
PY
SH

check "rollover_launch: personal scope adds --personal" <<'SH'
python3 - <<'PY'
import os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
assert c.rollover_launch("personal") == "director --personal 'resume director'"
assert c.rollover_launch("work") == "director 'resume director'"
PY
SH

check "rollover_launch: adds quoted --model and --effort after the account flag" <<'SH'
python3 - <<'PY'
import os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
r = c.rollover_launch
assert r("work", "claude-opus-5-5", "high") == "director --model claude-opus-5-5 --effort high 'resume director'"
assert r("personal", "fable[1m]", "max") == "director --personal --model 'fable[1m]' --effort max 'resume director'"
assert r("work", "opus", None) == "director --model opus 'resume director'"
assert r("work", None, "low") == "director --effort low 'resume director'"
assert r("work") == "director 'resume director'"
PY
SH

check "recorded_launch_profile: returns valid recorded values and refuses unsafe or foreign ones" <<'SH'
python3 - <<'PY'
import json, os, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
sid = "11111111-1111-4111-8111-111111111111"
d = c.context_dir()
d.mkdir(parents=True, exist_ok=True)
def put(rec):
    (d / f"{sid}.json").write_text(json.dumps(rec))
base = {"v": 1, "session_id": sid, "used_pct": 10, "ts": 1}
put({**base, "model": "claude-opus-5-5", "effort": "high"})
assert c.recorded_launch_profile(sid) == ("claude-opus-5-5", "high")
put({**base, "model": "claude-fable-5-1[1m]", "effort": "xhigh"})
assert c.recorded_launch_profile(sid) == ("claude-fable-5-1[1m]", "xhigh")
put({**base, "model": "opus; rm -rf /", "effort": "turbo"})
assert c.recorded_launch_profile(sid) == (None, None)
put({**base, "model": "gpt-5", "effort": 3})
assert c.recorded_launch_profile(sid) == (None, None)
put({**base, "session_id": "other", "model": "opus", "effort": "low"})
assert c.recorded_launch_profile(sid) == (None, None)
put({**base, "model": "opus"})
assert c.recorded_launch_profile(sid) == ("opus", None)
(d / f"{sid}.json").write_text("x" * 5000)
assert c.recorded_launch_profile(sid) == (None, None)
(d / f"{sid}.json").unlink()
(d / f"{sid}.json.99.tmp").write_text(json.dumps({**base, "model": "haiku", "effort": "low"}))
assert c.recorded_launch_profile(sid) == (None, None)
assert c.recorded_launch_profile("../x") == (None, None)
PY
SH

check "rollover: types the recorded model and effort into the new pane" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
mkdir -p "$CLAUDE_CONFIG_DIR/herdr-orch/context"
printf '{"v":1,"session_id":"11111111-1111-4111-8111-111111111111","used_pct":50,"ts":1,"model":"claude-opus-5-5","effort":"high"}\n' \
    > "$CLAUDE_CONFIG_DIR/herdr-orch/context/11111111-1111-4111-8111-111111111111.json"
sleep 60 & NEW=$!
cat > "$FX/on-run" <<EOF
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=\$(cat "$FX/token") $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$NEW.sock
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" \
    --ack-secs 20 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
kill $NEW
test "$rc" = 0
grep -qxF "pane run w9:p2 director --model claude-opus-5-5 --effort high 'resume director'" "$FX/herdr.log"
! grep -q 'WARNING. rollover: no recorded' "$FX/o"
SH

check "rollover: with no recorded model or effort, launches as before and warns" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
sleep 60 & NEW=$!
cat > "$FX/on-run" <<EOF
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=\$(cat "$FX/token") $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$NEW.sock
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" \
    --ack-secs 20 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
kill $NEW
test "$rc" = 0
grep -qxF "pane run w9:p2 director 'resume director'" "$FX/herdr.log"
grep -qxF '[WARNING] rollover: no recorded model for this session; the new director starts on the account default model' "$FX/o"
grep -qxF '[WARNING] rollover: no recorded effort for this session; the new director starts on the account default effort' "$FX/o"
SH

check "rollover: an unsafe recorded model is dropped with the model warning" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
mkdir -p "$CLAUDE_CONFIG_DIR/herdr-orch/context"
printf '{"v":1,"session_id":"11111111-1111-4111-8111-111111111111","used_pct":50,"ts":1,"model":"opus;touch x","effort":"high"}\n' \
    > "$CLAUDE_CONFIG_DIR/herdr-orch/context/11111111-1111-4111-8111-111111111111.json"
sleep 60 & NEW=$!
cat > "$FX/on-run" <<EOF
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=\$(cat "$FX/token") $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$NEW.sock
EOF
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F" \
    --ack-secs 20 --poll-secs 0.1 > "$FX/o" && rc=0 || rc=$?
kill $NEW
test "$rc" = 0
grep -qxF "pane run w9:p2 director --effort high 'resume director'" "$FX/herdr.log"
grep -qxF '[WARNING] rollover: no recorded model for this session; the new director starts on the account default model' "$FX/o"
! grep -q 'no recorded effort' "$FX/o"
SH

check "statusline: records the host model and effort beside the context fill" <<'SH'
node - <<'JS'
const fs = require("fs"), path = require("path");
const sl = require(process.env.REPO_ROOT + "/claude/statusline.js");
const dir = process.env.FX + "/cfg2";
const sid = "11111111-1111-4111-8111-111111111111";
const env = { HERDR_ENV: "1", CLAUDE_CONFIG_DIR: dir };
const read = () => JSON.parse(fs.readFileSync(path.join(dir, "herdr-orch/context", sid + ".json"), "utf8"));
const cw = (size) => ({ remaining_percentage: 60, context_window_size: size });
sl.recordContext({ session_id: sid, model: { id: "claude-opus-5-5" }, effort: { level: "high" }, context_window: cw(200000) }, env, 1);
let r = read();
if (r.model !== "claude-opus-5-5" || r.effort !== "high" || r.v !== 1 || r.used_pct === undefined) throw new Error(JSON.stringify(r));
sl.recordContext({ session_id: sid, model: { id: "claude-fable-5-1" }, effort: { level: "max" }, context_window: cw(1000000) }, env, 1);
if (read().model !== "claude-fable-5-1[1m]") throw new Error("1m suffix missing: " + read().model);
sl.recordContext({ session_id: sid, model: { id: "claude-fable-5-1[1m]" }, context_window: cw(1000000) }, env, 1);
r = read();
if (r.model !== "claude-fable-5-1[1m]" || "effort" in r) throw new Error(JSON.stringify(r));
sl.recordContext({ session_id: sid, model: { id: "x".repeat(65) }, effort: { level: "y".repeat(17) }, context_window: cw(200000) }, env, 1);
r = read();
if ("model" in r || "effort" in r) throw new Error(JSON.stringify(r));
JS
SH

# The host-sleep note cases run the hook copy against a fake core whose exit
# code (FAKE_RC) and decisions output (FAKE_DEC) the case sets.
HOOK_FAKE_CORE='import os, sys
if sys.argv[1] == "decisions":
    if os.environ.get("FAKE_DEC"):
        print("[INFO] herdr decisions: fake")
    sys.exit(0 if os.environ.get("FAKE_DEC") else 3)
if sys.argv[1] == "memory":
    sys.exit(3)
rc = int(os.environ["FAKE_RC"])
if rc == 0:
    print("[INFO] herdr director rollover: fake")
if rc == 1:
    print("[WARNING] herdr director rollover: fake BUSY")
sys.exit(rc)'
export HOOK_FAKE_CORE

check "hook: host-sleep note follows the lease block on clear and compact, before decisions" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
mkdir -p "$FX/h"
cp "$REPO_ROOT/claude/hooks/director_rollover.py" "$FX/h/"
printf '%s\n' "$HOOK_FAKE_CORE" > "$FX/h/herdr_orch_core.py"
p() { printf '{"hook_event_name":"SessionStart","source":"%s","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$1" "$FX_REPO"; }
h() { HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/1.sock python3 "$FX/h/director_rollover.py"; }
ctx() { python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])'; }
for src in clear compact; do
    p $src | FAKE_RC=0 FAKE_DEC=1 h | ctx > "$FX/c.$src"
    a=$(grep -n 'herdr director rollover: fake' "$FX/c.$src" | cut -d: -f1)
    b=$(grep -n '^\[INFO\] host sleep:' "$FX/c.$src" | cut -d: -f1)
    c=$(grep -n 'herdr decisions: fake' "$FX/c.$src" | cut -d: -f1)
    test "$a" -lt "$b"
    test "$b" -lt "$c"
    grep -q 'kern.waketime' "$FX/c.$src"
    grep -q 'started_ns' "$FX/c.$src"
    grep -q 'section 6a step 0' "$FX/c.$src"
done
SH

check "hook: host-sleep note follows adopt-rollover exit 0 on a token startup" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
mkdir -p "$FX/h"
cp "$REPO_ROOT/claude/hooks/director_rollover.py" "$FX/h/"
printf '%s\n' "$HOOK_FAKE_CORE" > "$FX/h/herdr_orch_core.py"
p() { printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO"; }
ctx() { python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])'; }
p | HERDR_ROLLOVER_TOKEN=tok FAKE_RC=0 HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/1.sock \
    python3 "$FX/h/director_rollover.py" | ctx > "$FX/c"
grep -q '^\[INFO\] host sleep:' "$FX/c"
SH

check "hook: no host-sleep note without a lease exit 0" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
mkdir -p "$FX/h"
cp "$REPO_ROOT/claude/hooks/director_rollover.py" "$FX/h/"
printf '%s\n' "$HOOK_FAKE_CORE" > "$FX/h/herdr_orch_core.py"
p() { printf '{"hook_event_name":"SessionStart","source":"%s","agent_type":"%s","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$1" "$2" "$FX_REPO"; }
h() { HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/1.sock python3 "$FX/h/director_rollover.py"; }
ctx() { python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])'; }
absent() { if grep -q 'host sleep' "$1"; then echo "unexpected note in $1"; exit 1; fi; }
p clear director | FAKE_RC=1 FAKE_DEC=1 h | ctx > "$FX/busy"
grep -q 'fake BUSY' "$FX/busy"
grep -q 'herdr decisions: fake' "$FX/busy"
absent "$FX/busy"
p clear director | FAKE_RC=2 h | ctx > "$FX/err"
grep -q 'lease NOT re-established' "$FX/err"
absent "$FX/err"
test -z "$(p clear director | FAKE_RC=3 h)"
p startup director | HERDR_ROLLOVER_TOKEN=tok FAKE_RC=1 h | ctx > "$FX/rb"
grep -q 'fake BUSY' "$FX/rb"
absent "$FX/rb"
for src in startup resume; do
    p $src director | FAKE_RC=0 FAKE_DEC=1 h | ctx > "$FX/n.$src"
    grep -q 'herdr decisions: fake' "$FX/n.$src"
    absent "$FX/n.$src"
done
test -z "$(p compact worker | FAKE_RC=0 h)"
SH

check "hook: silent on every gate failure" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
H="python3 $REPO_ROOT/claude/hooks/director_rollover.py"
SID=22222222-2222-4222-8222-222222222222
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
p() { printf '{"hook_event_name":"SessionStart","source":"%s","agent_type":"%s","session_id":"%s","cwd":"%s"}' "$1" "$2" "$3" "$FX_REPO"; }
test -z "$(p startup director $SID | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(p clear director $SID | CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(p clear worker $SID | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(p clear director not-a-uuid | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(p clear director $SID | HERDR_ENV=1 $H)"
test -z "$(printf 'not json' | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(p clear director $SID | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/1.sock $H)"
test -z "$(printf '{"hook_event_name":"Stop","source":"clear","agent_type":"director","session_id":"%s","cwd":"%s"}' $SID "$FX_REPO" | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(printf '{"hook_event_name":"SessionStart","source":"clear","agent_type":"director","session_id":"%s"}' $SID | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(p resume director $SID | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
# no gate case above may have re-claimed the fixture lease
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
SH

check "hook: clear in the owning director wraps the INFO block and re-claims" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
printf '{"hook_event_name":"SessionStart","source":"clear","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET="$SOCK" python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h" && rc=0 || rc=$?
test "$rc" = 0
python3 -c '
import json, re, sys
d = json.load(open(sys.argv[1]))["hookSpecificOutput"]
assert d["hookEventName"] == "SessionStart"
assert d["additionalContext"].startswith("[INFO] herdr director rollover"), d
assert re.search(r"fence=%d$" % (int(sys.argv[2]) + 1), d["additionalContext"], re.M), d
' "$FX/h" "$F1"
! grep -q 'auto-resume:' "$FX/h"
SH

check "hook: silent when the lease pid is not an ancestor" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
sleep 60 & SIB=$!
SOCK=/tmp/cc-socks/$SIB.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $SIB --messaging-socket "$SOCK" >/dev/null
printf '{"hook_event_name":"SessionStart","source":"compact","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET="$SOCK" python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h" && rc=0 || rc=$?
kill $SIB
test "$rc" = 0
test ! -s "$FX/h"
SH

check "hook: a failing claim wraps the WARNING block and still exits 0" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
SOCK=/tmp/cc-socks/$$.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK" >/dev/null
: > "$FX/not-a-dir"
printf '{"hook_event_name":"SessionStart","source":"clear","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | HERDR_COORDINATION_ROOT="$FX/not-a-dir" HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET="$SOCK" \
    python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h" && rc=0 || rc=$?
test "$rc" = 0
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))["hookSpecificOutput"]["additionalContext"]
assert d.startswith("[WARNING] herdr director rollover: lease NOT re-established ("), d
' "$FX/h"
SH

check "hook: unarmed pane (plain gh on PATH) warns before any lease gate -- case unarmed" <<'SH'
mkdir -p "$FX/plaingh"
printf '#!/bin/sh\nexit 0\n' > "$FX/plaingh/gh"
chmod +x "$FX/plaingh/gh"
SOCK=/tmp/cc-socks/$$.sock
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK")
printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | PATH="$FX/plaingh:$PATH" HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET="$SOCK" \
    python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h" && rc=0 || rc=$?
test "$rc" = 0
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))["hookSpecificOutput"]["additionalContext"]
assert d.startswith("[WARNING]"), d
assert "unarmed" in d, d
' "$FX/h"
# no lease gate ran: the fixture claim is untouched
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
SH

check "hook: armed pane (gh shim on PATH) skips the unarmed warning -- case unarmed" <<'SH'
SOCK=/tmp/cc-socks/$$.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK" >/dev/null
out=$(printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | PATH="$ARMED_GH_BIN:$PATH" HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET="$SOCK" \
    python3 "$REPO_ROOT/claude/hooks/director_rollover.py")
test -z "$out"
SH

check "hook: pr_post_guard import failure exits 0 silently -- case unarmed" <<'SH'
mkdir -p "$FX/noguard"
cp "$REPO_ROOT/claude/hooks/director_rollover.py" "$FX/noguard/"
out=$(printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | HERDR_ENV=1 python3 "$FX/noguard/director_rollover.py")
test -z "$out"
SH

check "adopt-rollover: exit 0 prints the handover INFO block with carried notes" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
python3 - "$RD/rollover-pending.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["carry"] = "ask the human about PR 12\n\nhold merges"
json.dump(m, open(p, "w"))
PY
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$$.sock > "$FX/info" && rc=0 || rc=$?
kill $OLD
test "$rc" = 0
grep -qxF '[INFO] herdr director rollover: lease handed over from session 11111111-1111-4111-8111-111111111111 (pane w9:p1).' "$FX/info"
grep -qxF "repo_slug=$FX_SLUG session=22222222-2222-4222-8222-222222222222 fence=$((F1 + 1))" "$FX/info"
test "$(grep -c '^carried: ' "$FX/info")" = 2
grep -qxF 'carried: ask the human about PR 12' "$FX/info"
grep -qxF 'carried: hold merges' "$FX/info"
grep -q '^watch: none found' "$FX/info"
grep -q '^Next: load the herdr-orchestration skill' "$FX/info"
SH

check "adopt-rollover: exit 3 silent without the variables, without a marker, for another pane's marker, or for an expired marker" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
out=$($CORE adopt-rollover --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 \
    --messaging-socket /tmp/cc-socks/$$.sock) && rc=0 || rc=$?
test "$rc" = 3; test -z "$out"
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$$.sock) && rc=0 || rc=$?
test "$rc" = 3; test -z "$out"
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p5 11111111-1111-4111-8111-111111111111 "$F1" 60
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$$.sock) && rc=0 || rc=$?
test "$rc" = 3; test -z "$out"
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" -1
out=$(HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$$.sock) && rc=0 || rc=$?
kill $OLD
test "$rc" = 3; test -z "$out"
test -e "$RD/rollover-pending.json"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
SH

check "adopt-rollover: exit 1 WARNING when this pane's marker refuses the token" <<'SH'
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=ffffffffffffffffffffffffffffffff $CORE adopt-rollover --repo-path "$FX_REPO" \
    --session 22222222-2222-4222-8222-222222222222 --messaging-socket /tmp/cc-socks/$$.sock > "$FX/info" && rc=0 || rc=$?
kill $OLD
test "$rc" = 1
head -n 1 "$FX/info" | grep -qxF '[WARNING] herdr director rollover: lease NOT re-established (BUSY).'
SH

check "hook: startup in a handed-over pane adopts and emits the INFO block" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | HERDR_ENV=1 HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h" && rc=0 || rc=$?
kill $OLD
test "$rc" = 0
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))["hookSpecificOutput"]["additionalContext"]
assert d.startswith("[INFO] herdr director rollover: lease handed over from session 11111111-1111-4111-8111-111111111111 (pane w9:p1)."), d
assert ("fence=%d" % (int(sys.argv[2]) + 1)) in d, d
' "$FX/h" "$F1"
test ! -e "$RD/rollover-pending.json"
SH

check "hook: startup handover is silent for a non-director and without HERDR_ENV" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 11111111-1111-4111-8111-111111111111 "$F1" 60
p() { printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"%s","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$1" "$FX_REPO"; }
test -z "$(p worker | HERDR_ENV=1 HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock python3 "$REPO_ROOT/claude/hooks/director_rollover.py")"
test -z "$(p director | HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock python3 "$REPO_ROOT/claude/hooks/director_rollover.py")"
kill $OLD
test -e "$RD/rollover-pending.json"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --fence "$F1"
SH

check "statusline: records host context fill for a herdr session only; record matches the meter" <<'SH'
node - <<'JS'
const fs = require("fs"), path = require("path");
const sl = require(process.env.REPO_ROOT + "/claude/statusline.js");
const dir = process.env.FX + "/cfg";
const sid = "11111111-1111-4111-8111-111111111111";
const data = { session_id: sid, context_window: { remaining_percentage: 60 } };
// No token counts: the bar shows the host figure (100 - 60).
if (sl.usedPercent(data.context_window) !== 40) throw new Error("used " + sl.usedPercent(data.context_window));
if (!sl.buildContextMeter(data.context_window).includes(" 40%")) throw new Error("meter changed");
sl.recordContext(data, { HERDR_ENV: "1", CLAUDE_CONFIG_DIR: dir }, 1700000000123);
const rec = JSON.parse(fs.readFileSync(path.join(dir, "herdr-orch/context", sid + ".json"), "utf8"));
if (rec.v !== 1 || rec.session_id !== sid || rec.used_pct !== 40 || rec.ts !== 1700000000)
  throw new Error(JSON.stringify(rec));
sl.recordContext(data, { CLAUDE_CONFIG_DIR: dir + "-off" }, 1);
if (fs.existsSync(dir + "-off")) throw new Error("wrote without HERDR_ENV");
sl.recordContext({ ...data, session_id: "../escape" }, { HERDR_ENV: "1", CLAUDE_CONFIG_DIR: dir }, 1);
if (fs.readdirSync(path.join(dir, "herdr-orch/context")).length !== 1) throw new Error("bad id written");
JS
SH

check "statusline: bar reaches 100% only at the auto-compaction point" <<'SH'
node - <<'JS'
const sl = require(process.env.REPO_ROOT + "/claude/statusline.js");
const cw = (tokens, used) => ({ total_input_tokens: tokens, used_percentage: used, remaining_percentage: 100 - used, context_window_size: 1000000 });
const exact = (tokens, window) => cw(tokens, (tokens * 100) / window);
const cases = [
  ["350k trigger", exact(317000, 350000), 100, 100],
  ["350k past trigger", exact(345000, 350000), 100, 100],
  ["350k trigger, rounded payload", cw(317000, 91), 100, 100],
  ["350k half", exact(158500, 350000), 49, 51],
  ["350k half, rounded payload", cw(158500, 45), 49, 51],
  ["350k 98%", exact(310660, 350000), 97, 99],
  ["350k 99.5% stays below 100", exact(315500, 350000), 99, 99],
  ["800k trigger", exact(767000, 800000), 100, 100],
  ["800k half", exact(383500, 800000), 49, 51],
  ["450k trigger", exact(417000, 450000), 100, 100],
  ["450k 90%", exact(375300, 450000), 89, 91],
];
for (const [label, c, lo, hi] of cases) {
  const got = sl.usedPercent(c);
  if (got < lo || got > hi) throw new Error(label + ": got " + got + ", want " + lo + ".." + hi);
}
JS
SH

check "statusline: auto-compact window env var does not shift the bar" <<'SH'
for v in 350000 1000000; do
CLAUDE_CODE_AUTO_COMPACT_WINDOW=$v node - <<'JS'
const sl = require(process.env.REPO_ROOT + "/claude/statusline.js");
const got = sl.usedPercent({ total_input_tokens: 158500, used_percentage: (158500 * 100) / 350000 });
if (got < 49 || got > 51) throw new Error("env " + process.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW + ": got " + got);
JS
done
SH

check "hook: executable, python3 shebang, registered on startup|resume|clear|compact" <<'SH'
test -x "$REPO_ROOT/claude/hooks/director_rollover.py"
head -n 1 "$REPO_ROOT/claude/hooks/director_rollover.py" | grep -qxF '#!/usr/bin/env python3'
python3 - <<'PY'
import json, os
t = json.load(open(os.environ["REPO_ROOT"] + "/claude/settings.json.tmpl"))
hits = [e for e in t["hooks"]["SessionStart"]
        if any(h.get("command") == "~/.claude/hooks/director_rollover.py" for h in e["hooks"])]
assert len(hits) == 1 and hits[0]["matcher"] == "startup|resume|clear|compact", hits
PY
SH

# Decisions log: shared fixture lines for the checks below are inlined per
# check on purpose (each reads top to bottom).

check "decisions: note-decision appends one line and decisions prints it" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
out=$($CORE note-decision --source owner $A --task some-task --text "  fix N1 only  ")
printf '%s\n' "$out" | grep -Eqx 'decision: [0-9a-f]{12}'
LOG="$FX/dlog"; $CORE memory export-decisions --repo-path "$FX_REPO" > "$LOG"
test -n "$LOG"
python3 - "$LOG" <<'PY'
import json, sys
rec = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert set(rec) == {"v", "ts", "id", "event", "task", "source", "batch", "text", "session", "fence"}, rec
assert rec["event"] == "decision" and rec["task"] == "some-task" and rec["source"] == "owner", rec
assert rec["batch"] is None and rec["text"] == "fix N1 only", rec
PY
$CORE note-decision --source owner $A --repo-wide --text "ship serially" >/dev/null
b=$($CORE decisions --repo-path "$FX_REPO")
printf '%s\n' "$b" | head -n 1 | grep -q '^\[INFO\] herdr decisions:'
printf '%s\n' "$b" | grep -Eq -- '^- [0-9]{4}-[0-9]{2}-[0-9]{2} some-task: fix N1 only \[[0-9a-f]{12}\]$'
printf '%s\n' "$b" | grep -Eq -- '^- [0-9]{4}-[0-9]{2}-[0-9]{2} repo: ship serially \[[0-9a-f]{12}\]$'
SH

check "decisions: note-decision requires --source and stores owner or director" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
if $CORE note-decision $A --repo-wide --text "no source" >/dev/null 2>"$FX/err"; then exit 1; fi
grep -q -- '--source' "$FX/err"
if $CORE note-decision $A --source bogus --repo-wide --text bogus >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision $A --source carry --repo-wide --text carry >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision $A --source "" --repo-wide --text empty >/dev/null 2>&1; then exit 1; fi
test -z "$($CORE memory export-decisions --repo-path "$FX_REPO")"
$CORE note-decision $A --source owner --repo-wide --text "owner says" >/dev/null
$CORE note-decision $A --source director --task t1 --text "director says" >/dev/null
LOG="$FX/dlog"; $CORE memory export-decisions --repo-path "$FX_REPO" > "$LOG"
python3 - "$LOG" <<'PY'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1])]
assert [r["source"] for r in recs] == ["owner", "director"], recs
for r in recs:
    assert set(r) == {"v", "ts", "id", "event", "task", "source", "batch", "text", "session", "fence"}, r
PY
SH

check "decisions: a director note prints as a director note and --owner-only drops it" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
did=$($CORE note-decision $A --source director --repo-wide --text "auto: re-pin note" | sed 's/^decision: //')
test -z "$($CORE decisions --repo-path "$FX_REPO" --owner-only)"
$CORE decisions --repo-path "$FX_REPO" --owner-only --all; test $? -eq 0
oid=$($CORE note-decision $A --source owner --repo-wide --text "owner scope" | sed 's/^decision: //')
b=$($CORE decisions --repo-path "$FX_REPO")
printf '%s\n' "$b" | head -n 1 | grep -q 'director notes'
printf '%s\n' "$b" | grep -Eq -- "^- [0-9]{4}-[0-9]{2}-[0-9]{2} repo \(director note\): auto: re-pin note \[$did\]$"
printf '%s\n' "$b" | grep -Eq -- "^- [0-9]{4}-[0-9]{2}-[0-9]{2} repo: owner scope \[$oid\]$"
for flags in "" "--all"; do
    o=$($CORE decisions --repo-path "$FX_REPO" --owner-only $flags)
    printf '%s\n' "$o" | grep -q "$oid"
    if printf '%s\n' "$o" | grep -q "$did"; then exit 1; fi
done
SH

check "decisions: --owner-only keeps owner notes and answered asks and drops carry notes" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
$CORE note-decision $A --source owner --repo-wide --text "plain owner note" >/dev/null
$CORE away $A --on >/dev/null
aid=$($CORE queue-ask $A --repo-wide --question "Ship it?" | awk '{print $2}')
$CORE answer-ask $A --id "$aid" --text "answered yes" >/dev/null
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 - "$RD/decisions.jsonl" <<'PY'
import json, sys
with open(sys.argv[1], "a") as f:
    base = {"v": 1, "ts": "2026-10-01T00:00:00Z", "session": "x", "fence": 1}
    f.write(json.dumps({**base, "id": "aaaaaaaaaaaa", "event": "decision", "task": None,
                        "source": "owner", "batch": None, "text": "legacy owner note"}) + "\n")
    f.write(json.dumps({**base, "id": "bbbbbbbbbbbb", "event": "carry-batch", "batch": "B1"}) + "\n")
    f.write(json.dumps({**base, "id": "cccccccccccc", "event": "decision", "task": None,
                        "source": "carry", "batch": "B1", "text": "carried thing"}) + "\n")
PY
$CORE note-decision $A --source owner --repo-wide --text "triggers import" >/dev/null
for flags in "" "--no-carry"; do
    o=$($CORE decisions --repo-path "$FX_REPO" --owner-only $flags)
    printf '%s\n' "$o" | grep -q 'plain owner note'
    printf '%s\n' "$o" | grep -q 'answered yes'
    printf '%s\n' "$o" | grep -q 'legacy owner note'
    if printf '%s\n' "$o" | grep -q 'carried thing'; then exit 1; fi
done
$CORE decisions --repo-path "$FX_REPO" | grep -Eq -- '^- [0-9-]{10} carried: carried thing \[cccccccccccc\]$'
SH

check "decisions: --owner-only header and omit line match the owner-only filter" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
T=$(python3 -c 'print("x" * 390)')
$CORE note-decision $A --source director --repo-wide --text "a director note" >/dev/null
i=0
while [ $i -lt 30 ]; do $CORE note-decision --source owner $A --repo-wide --text "n$i $T" >/dev/null; i=$((i + 1)); done
b=$($CORE decisions --repo-path "$FX_REPO" --owner-only)
h=$(printf '%s\n' "$b" | head -n 1)
if printf '%s\n' "$h" | grep -Eqi 'director|carried'; then exit 1; fi
printf '%s\n' "$b" | tail -n 1 | grep -Eq 'decisions --repo-path .+ --owner-only --all\)$'
b=$($CORE decisions --repo-path "$FX_REPO")
printf '%s\n' "$b" | tail -n 1 | grep -Eq 'decisions --repo-path [^ ]+ --all\)$'
SH

check "decisions: stale fence refuses note-decision and retire-decision, nothing appended" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1"
id=$($CORE note-decision --source owner $A --fence "$F" --repo-wide --text keep)
id=${id#decision: }
n=$($CORE memory export-decisions --repo-path "$FX_REPO" | wc -l | tr -d ' ')
if $CORE note-decision --source owner $A --fence $((F + 7)) --repo-wide --text stale >/dev/null 2>&1; then exit 1; fi
if $CORE retire-decision $A --fence $((F + 7)) --id "$id" >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision --source owner $A --session 33333333-3333-4333-8333-333333333333 --fence "$F" --repo-wide --text x >/dev/null 2>&1; then exit 1; fi
test "$($CORE memory export-decisions --repo-path "$FX_REPO" | wc -l | tr -d ' ')" -eq "$n"
SH

check "decisions: note-decision input validation refuses bad text, scope flags and task id" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
if $CORE note-decision --source owner $A --repo-wide --text "   " >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision --source owner $A --repo-wide --text "$(python3 -c 'print("x" * 501)')" >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision --source owner $A --repo-wide --text "$(printf 'a\nb')" >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision --source owner $A --repo-wide --text "$(printf 'a\rb')" >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision --source owner $A --repo-wide --task t1 --text y >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision --source owner $A --text y >/dev/null 2>&1; then exit 1; fi
if $CORE note-decision --source owner $A --task ../x --text y >/dev/null 2>&1; then exit 1; fi
test -z "$($CORE memory export-decisions --repo-path "$FX_REPO")"
$CORE note-decision --source owner $A --repo-wide --text "$(python3 -c 'print("x" * 500)')" >/dev/null
$CORE note-decision --source owner $A --task never-recorded --text ok >/dev/null
test "$($CORE memory export-decisions --repo-path "$FX_REPO" | wc -l | tr -d ' ')" -eq 2
SH

check "queue: set-queue writes the ordered todos and an empty call clears them" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
mkdir -p "$FX_REPO/.todos/pending"
printf -- '---\ntitle: one\n---\n' > "$FX_REPO/.todos/pending/2026-10-21-one.md"
printf -- '---\ntitle: two\n---\n' > "$FX_REPO/.todos/pending/2026-10-21-two.md"
out=$($CORE set-queue $A --todo 2026-10-21-two --todo 2026-10-21-one)
test "$out" = "queue: 2 todos"
Q=$(find "$FX" -name queue.json -type f)
test -n "$Q"
python3 - "$Q" <<'PY'
import json, sys
rec = json.load(open(sys.argv[1]))
assert set(rec) == {"v", "todos", "ts", "session", "fence"}, rec
assert rec["v"] == 1 and rec["todos"] == ["2026-10-21-two", "2026-10-21-one"], rec
PY
test "$($CORE set-queue $A)" = "queue: 0 todos"
python3 - "$Q" <<'PY'
import json, sys
assert json.load(open(sys.argv[1]))["todos"] == []
PY
SH

check "queue: set-queue refuses a stale fence, a duplicate, a non-pending todo and an eleventh todo" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1"
mkdir -p "$FX_REPO/.todos/pending"
for i in 1 2 3 4 5 6 7 8 9 10 11; do
    printf -- '---\ntitle: t\n---\n' > "$FX_REPO/.todos/pending/todo-$i.md"
done
$CORE set-queue $A --fence "$F" --todo todo-1 >/dev/null
Q=$(find "$FX" -name queue.json -type f)
cp "$Q" "$FX/before.json"
if $CORE set-queue $A --fence $((F + 7)) --todo todo-2 >/dev/null 2>&1; then exit 1; fi
cmp "$Q" "$FX/before.json"
if $CORE set-queue $A --session 33333333-3333-4333-8333-333333333333 --fence "$F" --todo todo-2 >/dev/null 2>&1; then exit 1; fi
cmp "$Q" "$FX/before.json"
if $CORE set-queue $A --fence "$F" --todo todo-2 --todo todo-2 >/dev/null 2>&1; then exit 1; fi
cmp "$Q" "$FX/before.json"
if $CORE set-queue $A --fence "$F" --todo ../x >/dev/null 2>&1; then exit 1; fi
cmp "$Q" "$FX/before.json"
if $CORE set-queue $A --fence "$F" --todo no-such-todo >/dev/null 2>&1; then exit 1; fi
cmp "$Q" "$FX/before.json"
eleven=""
for i in 1 2 3 4 5 6 7 8 9 10 11; do eleven="$eleven --todo todo-$i"; done
if $CORE set-queue $A --fence "$F" $eleven >/dev/null 2>&1; then exit 1; fi
cmp "$Q" "$FX/before.json"
SH

check "decisions: retire-decision hides the entry, repeats are no-ops, unknown id refused" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
id=$($CORE note-decision --source owner $A --repo-wide --text "retry in 10 minutes")
id=${id#decision: }
$CORE decisions --repo-path "$FX_REPO" | grep -q 'retry in 10 minutes'
test "$($CORE retire-decision $A --id "$id")" = "retired: $id"
test -z "$($CORE decisions --repo-path "$FX_REPO")"
n=$($CORE memory export-decisions --repo-path "$FX_REPO" | wc -l | tr -d ' ')
test "$($CORE retire-decision $A --id "$id")" = "decision: $id already retired"
if $CORE retire-decision $A --id 000000000000 >/dev/null 2>&1; then exit 1; fi
test "$($CORE memory export-decisions --repo-path "$FX_REPO" | wc -l | tr -d ' ')" -eq "$n"
SH

check "decisions: terminal and archived task entries drop, unknown-task and repo-wide stay" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
printf 'not json\n[1]\n{"v":2,"event":"decision","text":"other version","ts":"2026-10-07T00:00:00Z"}\n' >> "$RD/decisions.jsonl"
for t in t-open t-failed t-abandoned t-merged t-archived t-unknown; do
    $CORE note-decision --source owner $A --task $t --text "note for $t" >/dev/null
done
$CORE note-decision --source owner $A --repo-wide --text "note for repo" >/dev/null
mkdir -p "$RD/tasks" "$RD/archive/2026-09/tasks"
printf '{"status":"implementing"}' > "$RD/tasks/t-open.json"
printf '{"status":"failed"}' > "$RD/tasks/t-failed.json"
printf '{"status":"abandoned"}' > "$RD/tasks/t-abandoned.json"
printf '{"status":"merged"}' > "$RD/tasks/t-merged.json"
printf '{"status":"merged"}' > "$RD/archive/2026-09/tasks/t-archived.json"
b=$($CORE decisions --repo-path "$FX_REPO")
for t in t-open t-unknown repo; do printf '%s\n' "$b" | grep -q "note for $t "; done
for t in t-failed t-abandoned t-merged t-archived; do ! printf '%s\n' "$b" | grep -q "note for $t "; done
! printf '%s\n' "$b" | grep -q 'other version'
SH

check "decisions: rollover carry lands in the log, latest batch only, --no-carry hides it" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
roll() {
    PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
        $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session $S1 --fence "$F" \
        --carry "$1" --ack-secs 1 --poll-secs 0.1 >/dev/null || true
}
roll "$(printf 'first note\nsecond note')"
LOG="$FX/dlog"; $CORE memory export-decisions --repo-path "$FX_REPO" > "$LOG"
python3 - "$LOG" <<'PY'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1])]
assert [r["event"] for r in recs] == ["carry-batch", "decision", "decision"], recs
assert recs[1]["batch"] == recs[2]["batch"] == recs[0]["batch"], recs
assert recs[1]["source"] == "carry" and recs[1]["task"] is None, recs
PY
b=$($CORE decisions --repo-path "$FX_REPO")
printf '%s\n' "$b" | grep -Eq -- 'carried: first note \['
printf '%s\n' "$b" | grep -Eq -- 'carried: second note \['
test -z "$($CORE decisions --repo-path "$FX_REPO" --no-carry)"
roll "later note"
b=$($CORE decisions --repo-path "$FX_REPO")
! printf '%s\n' "$b" | grep -q 'first note'
printf '%s\n' "$b" | grep -qF 'carried: later note ['
roll ""
test -z "$($CORE decisions --repo-path "$FX_REPO")"
long=$(python3 -c 'print("".join(chr(97 + i % 26) for i in range(1200)))')
roll "$long"
$CORE memory export-decisions --repo-path "$FX_REPO" > "$LOG"
python3 - "$LOG" "$long" <<'PY'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1])]
batch = [r for r in recs if r["event"] == "carry-batch"][-1]["batch"]
chunks = [r["text"] for r in recs if r["event"] == "decision" and r["batch"] == batch]
assert len(chunks) == 3, chunks
assert chunks[1].startswith("(cont.) ") and chunks[2].startswith("(cont.) "), chunks
assert chunks[0] + chunks[1][8:] + chunks[2][8:] == sys.argv[2]
PY
SH

check "decisions: block capped at 3000 chars with omission line, --all prints every entry" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
T=$(python3 -c 'print("x" * 390)')
i=0
while [ $i -lt 30 ]; do $CORE note-decision --source owner $A --repo-wide --text "n$i $T" >/dev/null; i=$((i + 1)); done
b=$($CORE decisions --repo-path "$FX_REPO")
test "$(printf '%s' "$b" | wc -c)" -le 3000
printf '%s\n' "$b" | tail -n 1 | grep -Eq '^\([0-9]+ older omitted; full list: python3 ~/\.claude/hooks/herdr_orch_core\.py decisions --repo-path .+ --all\)$'
printf '%s\n' "$b" | grep -q ' repo: n29 '
! printf '%s\n' "$b" | grep -q ' repo: n0 '
test "$($CORE decisions --repo-path "$FX_REPO" --all | grep -c ' repo: n[0-9]* ')" -eq 30
SH

check "hook: decisions block injected on startup, resume, clear and compact" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
H="python3 $REPO_ROOT/claude/hooks/director_rollover.py"
SOCK=/tmp/cc-socks/$$.sock
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$ --messaging-socket "$SOCK")
p() { printf '{"hook_event_name":"SessionStart","source":"%s","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$1" "$FX_REPO"; }
test -z "$(p startup | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
test -z "$(p resume | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H)"
$CORE note-decision --source owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --fence "$F" --repo-wide --text "serial shipping" >/dev/null
ctx() { python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])'; }
for src in startup resume; do
    p $src | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H | ctx > "$FX/c.$src"
    head -n 1 "$FX/c.$src" | grep -q '^\[INFO\] herdr decisions:'
    grep -q 'repo: serial shipping \[' "$FX/c.$src"
done
p clear | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H | ctx > "$FX/c.clear"
head -n 1 "$FX/c.clear" | grep -q '^\[INFO\] herdr director rollover'
grep -q '^\[INFO\] herdr decisions:' "$FX/c.clear"
grep -q 'repo: serial shipping \[' "$FX/c.clear"
p compact | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET=$SOCK $H | ctx > "$FX/c.compact"
grep -q 'repo: serial shipping \[' "$FX/c.compact"
SH

check "hook: compact re-establishes the lease (session, fence via check-fence) and injects decisions" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
SOCK=/tmp/cc-socks/$$.sock
S1=11111111-1111-4111-8111-111111111111
S2=22222222-2222-4222-8222-222222222222
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$ --messaging-socket "$SOCK")
$CORE note-decision --source owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --fence "$F" --repo-wide --text "compact keeps decisions" >/dev/null
printf '{"hook_event_name":"SessionStart","source":"compact","agent_type":"director","session_id":"%s","cwd":"%s"}' "$S2" "$FX_REPO" \
  | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET="$SOCK" python3 "$REPO_ROOT/claude/hooks/director_rollover.py" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])' > "$FX/c.compact2"
grep -q 'lease re-established in place' "$FX/c.compact2"
grep -qxF "repo_slug=$FX_SLUG session=$S2 fence=$((F + 1))" "$FX/c.compact2"
grep -q '^\[INFO\] herdr decisions:' "$FX/c.compact2"
grep -q 'repo: compact keeps decisions \[' "$FX/c.compact2"
$CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session $S2 --fence "$((F + 1))"
if $CORE check-fence --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session $S1 --fence "$F"; then exit 1; fi
SH

check "hook: decisions after adopt-rollover omit carry already printed as carried lines" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
cp "$HANDOVER_STUB" "$FX/bin/herdr"
sleep 60 & OLD=$!
S1=11111111-1111-4111-8111-111111111111
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
$CORE note-decision --source owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --fence "$F1" --repo-wide --text "owner standing rule" >/dev/null
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
# The rollover verb writes the carry entries and the marker; the marker is then
# rewritten for the token this check holds.
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$OLD.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session $S1 --fence "$F1" \
    --carry "carry note one" --ack-secs 1 --poll-secs 0.1 >/dev/null || true
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 $S1 "$F1" 60
python3 - "$RD/rollover-pending.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["carry"] = "carry note one"
json.dump(m, open(p, "w"))
PY
printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | HERDR_ENV=1 HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h"
kill $OLD
python3 - "$FX/h" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))["hookSpecificOutput"]["additionalContext"]
assert c.startswith("[INFO] herdr director rollover: lease handed over"), c
assert c.count("carry note one") == 1, c
assert "carried: carry note one" in c, c
assert "[INFO] herdr decisions:" in c and "repo: owner standing rule [" in c, c
PY
SH

check "hook: decisions verb failure adds the one-line warning and keeps the lease block" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
SOCK=/tmp/cc-socks/$$.sock
$CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session 11111111-1111-4111-8111-111111111111 --host h --pid $$ --messaging-socket "$SOCK" >/dev/null
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
mkdir "$RD/decisions.jsonl"
printf '{"hook_event_name":"SessionStart","source":"clear","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$FX_REPO" \
  | HERDR_ENV=1 CLAUDE_CODE_MESSAGING_SOCKET="$SOCK" python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h" && rc=0 || rc=$?
test "$rc" = 0
python3 - "$FX/h" "$FX_REPO" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))["hookSpecificOutput"]["additionalContext"]
assert c.startswith("[INFO] herdr director rollover"), c
last = c.splitlines()[-1]
assert last.startswith("[WARNING] herdr decisions: not loaded; run python3 ~/.claude/hooks/herdr_orch_core.py decisions --repo-path "), last
PY
SH

check "decisions: director.md and the skill document the decisions log and compact instructions" <<'SH'
D="$REPO_ROOT/claude/agents/director.md"
S="$REPO_ROOT/claude/skills/herdr-orchestration/SKILL.md"
python3 - "$D" "$S" "$REPO_ROOT/claude/skills/herdr-orchestration/references/state-layout.md" <<'PY'
import sys
d, s, layout = (open(p).read() for p in sys.argv[1:4])
assert "\n# Compact instructions\n" in d, "heading"
sec = d.split("\n# Compact instructions\n", 1)[1].lower()
for w in ("lease", "fence", "open question", "in-flight", "note-decision"):
    assert w in sec, w
assert "note-decision" in d and "[INFO] herdr decisions" in d
body = s.split("### Decisions log", 1)[1].split("\n## ", 1)[0]
for w in ("note-decision", "retire-decision", "AskUserQuestion", "--repo-wide", "--all", "older omitted"):
    assert w in body, w
assert "decisions.jsonl" in layout
PY
SH

check "decisions: a malformed record is skipped and the rest of the block stays" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
id=$($CORE note-decision --source owner $A --repo-wide --text "keep me")
id=${id#decision: }
python3 - "$(find "$FX" -name memory.sqlite3 -type f)" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
for i, rec in enumerate(('{"v":1,"event":"retire","id":"r1r1r1r1r1r1","retires":["x"]}',
                         '{"v":1,"event":"decision","id":["x"],"text":"bad id","ts":"2026-10-08T00:00:00Z"}',
                         '{"v":1,"event":"retire","id":"r2r2r2r2r2r2","retires":{"k":1}}')):
    db.execute("INSERT INTO decisions (id, rec) VALUES (?, ?)", ("bad%d" % i, rec))
db.commit()
PY
b=$($CORE decisions --repo-path "$FX_REPO")
printf '%s\n' "$b" | grep -Eqx -- "- [0-9]{4}-[0-9]{2}-[0-9]{2} repo: keep me \[$id\]"
if printf '%s\n' "$b" | grep -q 'bad id'; then exit 1; fi
test "$($CORE retire-decision $A --id "$id")" = "retired: $id"
test -z "$($CORE decisions --repo-path "$FX_REPO")"
SH

check "decisions: an append after a torn line starts on a new line" <<'SH'
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
printf '%s' '{"v":1,"event":"decision","id":"ffff' > "$RD/decisions.jsonl"
id=$($CORE note-decision --source owner $A --repo-wide --text "retire me")
id=${id#decision: }
test "$($CORE retire-decision $A --id "$id")" = "retired: $id"
test "$($CORE memory export-decisions --repo-path "$FX_REPO" | wc -l | tr -d ' ')" -eq 2
! $CORE memory export-decisions --repo-path "$FX_REPO" | grep -q ffff
test -z "$($CORE decisions --repo-path "$FX_REPO")"
$CORE note-decision --source owner $A --repo-wide --text "after the tear" >/dev/null
test "$($CORE memory export-decisions --repo-path "$FX_REPO" | wc -l | tr -d ' ')" -eq 3
$CORE decisions --repo-path "$FX_REPO" | grep -q 'repo: after the tear \['
SH

check "rollover: an unwritable decisions log refuses the handover" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
$CORE note-decision --source owner $A --repo-wide --text "stays live" >/dev/null
chmod 0400 "$RD/memory.sqlite3"
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session $S1 --fence "$F" \
    --carry "carry note" --ack-secs 1 --poll-secs 0.1 > "$FX/o" 2> "$FX/e" && rc=0 || rc=$?
chmod 0600 "$RD/memory.sqlite3"
test "$rc" = 1
tail -n 1 "$FX/o" | grep -q '^rollover: carry notes not saved; this session keeps the lease$'
grep -q '^\[WARNING\] rollover: carry notes not saved to .*/memory.sqlite3 (memory: store write failed (attempt to write a readonly database))$' "$FX/e"
if grep -q '^pane run ' "$FX/herdr.log"; then exit 1; fi
grep -qx 'pane close w9:p2' "$FX/herdr.log"
test ! -e "$RD/rollover-pending.json"
python3 - "$RD/rollover.jsonl" <<'PY'
import json, sys
last = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert last["event"] == "handover-failed" and last["reason"] == "carry-unsaved", last
PY
SH

check "rollover: a directory at the decisions log path refuses the handover" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
mkdir "$RD/memory.sqlite3"
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session $S1 --fence "$F" \
    --carry "carry note" --ack-secs 1 --poll-secs 0.1 > "$FX/o" 2> "$FX/e" && rc=0 || rc=$?
chmod 0600 "$RD/memory.sqlite3" 2>/dev/null || true
test "$rc" = 1
tail -n 1 "$FX/o" | grep -q '^rollover: carry notes not saved; this session keeps the lease$'
grep -q '^\[WARNING\] rollover: carry notes not saved to .*/memory.sqlite3 (memory: unreadable store)$' "$FX/e"
if grep -q '^pane run ' "$FX/herdr.log"; then exit 1; fi
grep -qx 'pane close w9:p2' "$FX/herdr.log"
test ! -e "$RD/rollover-pending.json"
python3 - "$RD/rollover.jsonl" <<'PY'
import json, sys
last = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert last["event"] == "handover-failed" and last["reason"] == "carry-unsaved", last
PY
SH

check "rollover: an unreadable and unwritable decisions log refuses the handover" <<'SH'
cp "$HANDOVER_STUB" "$FX/bin/herdr"
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
A="--repo-path $FX_REPO --runtime claude --repo-slug $FX_SLUG --session $S1 --fence $F"
$CORE note-decision --source owner $A --repo-wide --text "stays live" >/dev/null
chmod 0000 "$RD/memory.sqlite3"
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p1 CLAUDE_CODE_MESSAGING_SOCKET=/tmp/cc-socks/$$.sock \
    $CORE rollover --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" --session $S1 --fence "$F" \
    --carry "carry note" --ack-secs 1 --poll-secs 0.1 > "$FX/o" 2> "$FX/e" && rc=0 || rc=$?
chmod 0600 "$RD/memory.sqlite3" 2>/dev/null || true
test "$rc" = 1
tail -n 1 "$FX/o" | grep -q '^rollover: carry notes not saved; this session keeps the lease$'
grep -q '^\[WARNING\] rollover: carry notes not saved to .*/memory.sqlite3 (memory: store missing after migration; see state-layout.md recovery)$' "$FX/e"
if grep -q '^pane run ' "$FX/herdr.log"; then exit 1; fi
grep -qx 'pane close w9:p2' "$FX/herdr.log"
test ! -e "$RD/rollover-pending.json"
python3 - "$RD/rollover.jsonl" <<'PY'
import json, sys
last = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert last["event"] == "handover-failed" and last["reason"] == "carry-unsaved", last
PY
SH

check "decisions: printed recovery commands quote a repo path with a space" <<'SH'
export PATH="$ARMED_GH_BIN:$PATH"
R2="$FX/sp ace/repo"
git init -q "$R2"
git -C "$R2" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x
git -C "$R2" remote add origin "$(git -C "$FX_REPO" remote get-url origin)"
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$R2" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --host h --pid $$)
T=$(python3 -c 'print("x" * 390)')
i=0
while [ $i -lt 10 ]; do
    $CORE note-decision --source owner --repo-path "$R2" --runtime claude --repo-slug "$FX_SLUG" --session $S1 --fence "$F" \
        --repo-wide --text "n$i $T" >/dev/null
    i=$((i + 1))
done
$CORE decisions --repo-path "$R2" | tail -n 1 > "$FX/last"
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
mv "$RD/memory.sqlite3" "$FX/log.bak"
mkdir "$RD/memory.sqlite3"
printf '{"hook_event_name":"SessionStart","source":"startup","agent_type":"director","session_id":"22222222-2222-4222-8222-222222222222","cwd":"%s"}' "$R2" \
  | HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_rollover.py" > "$FX/h"
python3 - "$FX/last" "$FX/h" "$R2" <<'PY'
import json, shlex, sys
line = open(sys.argv[1]).read().strip()
assert line.startswith("(") and line.endswith(")") and "older omitted; full list: " in line, line
argv = shlex.split(line[:-1].split("full list: ", 1)[1])
assert argv[argv.index("--repo-path") + 1] == sys.argv[3], argv
c = json.load(open(sys.argv[2]))["hookSpecificOutput"]["additionalContext"]
prefix = "[WARNING] herdr decisions: not loaded; run "
last = [l for l in c.splitlines() if l.startswith(prefix)][-1]
assert last.startswith(prefix), last
argv = shlex.split(last[len(prefix):])
assert argv[argv.index("--repo-path") + 1] == sys.argv[3], argv
PY
SH

check "decisions: a personal override in a work repo reads the log note-decision wrote" <<'SH'
unset CLAUDE_CONFIG_DIR
W="$HOME/Git/work/proj"
git init -q "$W"
git -C "$W" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x
git -C "$W" remote add origin "git@example.invalid:org/personal-override-$$.git"
WS=$(python3 -c '
import sys
sys.path.insert(0, sys.argv[2] + "/claude/hooks")
import herdr_orch_core as c
from workflow_context import repository_context
ctx = repository_context(sys.argv[1])
print(c.repo_slug(c.context_git(ctx["root"], "remote", "get-url", "origin"), ctx["common_dir"]))
' "$W" "$REPO_ROOT")
export WORKFLOW_PERSONAL_ACCOUNT=1
S1=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$W" --runtime claude --repo-slug "$WS" --session $S1 --host h --pid $$)
$CORE note-decision --source owner --repo-slug "$WS" --session $S1 --fence "$F" --repo-wide --text "personal note" >/dev/null
test -f "$HOME/.claude/herdr-orch/$WS/memory.sqlite3"
$CORE decisions --repo-path "$W" | grep -q 'repo: personal note \['
test -z "$(env -u WORKFLOW_PERSONAL_ACCOUNT $CORE decisions --repo-path "$W")"
SH

# Scripted herdr for the outgoing-pane backup close. Logs every call to
# $FX/herdr.log. State lives in files the check writes: agent.json (absent =
# agent_not_found), pane.present, procinfo.json, on-exit (run on /exit).
OUTGOING_STUB="$TMPDIR/rollover-outgoing-stub.$$"
cat > "$OUTGOING_STUB" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$FX/herdr.log"
notfound() { printf '{"id":"x","error":{"code":"%s"}}\n' "$1" >&2; exit 1; }
case "$1 $2" in
  "agent get")
    [ -e "$FX/agent.json" ] && cat "$FX/agent.json" || notfound agent_not_found ;;
  "pane get")
    [ -e "$FX/pane.present" ] && printf '{"id":"x","result":{"type":"pane_info"}}\n' || notfound pane_not_found ;;
  "pane process-info")
    [ -e "$FX/hide-log" ] && chmod 000 "$(cat "$FX/hide-log")"
    cat "$FX/procinfo.json" ;;
  "agent prompt")
    [ -e "$FX/on-exit" ] && sh "$FX/on-exit"
    printf '{"id":"x","result":{"type":"agent_prompted"}}\n' ;;
  "pane close")
    rm -f "$FX/pane.present"
    printf '{"id":"x","result":{"type":"ok"}}\n' ;;
  *) printf '{"id":"x","result":{"type":"ok"}}\n' ;;
esac
STUB
chmod +x "$OUTGOING_STUB"
export OUTGOING_STUB

# Sourced by each outgoing check: a real handover (S1 in pane w9:p1 hands to S2
# in pane w9:p2), a herdr stub, and writers for the stub's state.
OUTGOING_SEED="$TMPDIR/rollover-outgoing-seed.$$.sh"
cat > "$OUTGOING_SEED" <<'SEED'
cp "$OUTGOING_STUB" "$FX/bin/herdr"
S1=11111111-1111-4111-8111-111111111111; S2=22222222-2222-4222-8222-222222222222
sleep 60 & OLD=$!
F1=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session $S1 --host h --pid $OLD --messaging-socket /tmp/cc-socks/$OLD.sock)
RD=$(dirname "$(find "$FX" -path "$FX/coord" -prune -o -name owner.json -print | head -1)")
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p2 $S1 "$F1" 60
touch "$FX/pane.present"
echo '{"id":"x","result":{"type":"agent_info","agent":{"pane_id":"w9:p1","agent_status":"working"}}}' > "$FX/agent.json"
PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p2 HERDR_ROLLOVER_TOKEN=$T $CORE adopt-rollover \
    --repo-path "$FX_REPO" --session $S2 --messaging-socket /tmp/cc-socks/$$.sock > "$FX/info"
F2=$((F1 + 1))
LOG="$RD/rollover.jsonl"
cp "$FX/herdr.log" "$FX/probe.log"; : > "$FX/herdr.log"
START=$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1] + "/claude/hooks"); import herdr_coordination as c; print(c.process_start_id(int(sys.argv[2])))' "$REPO_ROOT" "$OLD")
# The lease records no start id for the sleeper; pin the proven one on the adopted line.
python3 - "$LOG" "$START" <<'PY'
import json, sys
path, start = sys.argv[1:3]
lines = [json.loads(l) for l in open(path) if l.strip()]
for rec in lines:
    if rec.get("event") == "adopted":
        rec["from_pid_start"] = start
open(path, "w").write("".join(json.dumps(r, separators=(",", ":")) + "\n" for r in lines))
PY
agent() { echo '{"id":"x","result":{"type":"agent_info","agent":{"pane_id":"w9:p1","agent_status":"'"$1"'"}}}' > "$FX/agent.json"; }
proc_claude() { echo '{"id":"x","result":{"type":"process_info","process_info":{"shell_pid":99,"foreground_processes":[{"pid":'"$OLD"',"argv0":"claude"}]}}}' > "$FX/procinfo.json"; }
proc_shell() { echo '{"id":"x","result":{"type":"process_info","process_info":{"shell_pid":99,"foreground_processes":[{"pid":99,"argv0":"zsh"}]}}}' > "$FX/procinfo.json"; }
close_out() { PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p2 $CORE close-outgoing --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session $S2 --fence "$F2"; }
results() { python3 -c '
import json, sys
for l in open(sys.argv[1]):
    try:
        r = json.loads(l)
    except ValueError:
        continue
    if r.get("event") == "outgoing": print(r["result"])' "$LOG"; }
SEED
export OUTGOING_SEED

check "outgoing: adopted line records the outgoing pane, pid and start" <<'SH'
. "$OUTGOING_SEED"
kill $OLD
python3 - "$LOG" "$OLD" "$START" <<'PY'
import json, sys
path, old, start = sys.argv[1:4]
adopted = [json.loads(l) for l in open(path) if '"adopted"' in l][-1]
assert adopted["from_pane"] == "w9:p1", adopted
assert adopted["from_pid"] == int(old), adopted
assert adopted["from_pid_start"] == start, adopted
assert adopted["pane"] == "w9:p2", adopted
PY
SH

check "outgoing: rollover block reports a working outgoing pane as left open" <<'SH'
. "$OUTGOING_SEED"
kill $OLD
grep -qxF 'outgoing: pane w9:p1 left open (agent working); check-in offers close-outgoing once it is idle' "$FX/info"
grep -q '^\[INFO\] herdr director rollover' "$FX/info"
grep -qx 'agent get w9:p1' "$FX/probe.log"
! grep -q 'agent prompt\|send-keys\|pane close' "$FX/probe.log"
SH

check "outgoing: rollover block survives a herdr probe failure" <<'SH'
. "$OUTGOING_SEED"
kill $OLD
# A second handover with a herdr that errors on every call.
printf '#!/bin/sh\necho boom >&2\nexit 7\n' > "$FX/bin/herdr"
python3 "$WRITE_MARKER" "$RD/rollover-pending.json" "$T" w9:p3 $S2 "$F2" 60
sleep 60 & NEW=$!
python3 - "$RD" "$NEW" <<'PY'
# The lease holder must be the session named in the marker; re-point its pid at a live process.
import json, sys
path = sys.argv[1] + "/owner.json"
lease = json.load(open(path))
lease["pid"] = int(sys.argv[2])
json.dump(lease, open(path, "w"))
PY
rc=0
out=$(PATH="$FX/bin:$PATH" HERDR_PANE_ID=w9:p3 HERDR_ROLLOVER_TOKEN=$T $CORE adopt-rollover \
    --repo-path "$FX_REPO" --session 33333333-3333-4333-8333-333333333333 \
    --messaging-socket /tmp/cc-socks/$$.sock) || rc=$?
kill $NEW
test "$rc" = 0 || { echo "rc=$rc out=$out"; exit 1; }
printf '%s\n' "$out" | grep -q '^\[INFO\] herdr director rollover'
printf '%s\n' "$out" | grep -qxF 'outgoing: pane w9:p1 not checked (herdr error)'
SH

check "outgoing: close-outgoing exits an idle outgoing agent, closes its pane and reports it" <<'SH'
. "$OUTGOING_SEED"
agent idle; proc_claude
cat > "$FX/on-exit" <<EOF
rm -f "$FX/agent.json"
cat > "$FX/procinfo.json" <<'JSON'
{"id":"x","result":{"type":"process_info","process_info":{"shell_pid":99,"foreground_processes":[{"pid":99,"argv0":"zsh"}]}}}
JSON
EOF
printf '{"v":2,"event":"torn' >> "$LOG"
out=$(close_out)
kill $OLD
test "$out" = "outgoing: closed pane w9:p1 (agent idle)" || { echo "$out"; exit 1; }
test "$(results | tr '\n' ' ')" = "exiting closed "
grep -qx 'agent prompt w9:p1 /exit --wait --timeout 10000' "$FX/herdr.log"
test "$(grep -n 'agent prompt w9:p1' "$FX/herdr.log" | cut -d: -f1)" -lt "$(grep -n 'pane close w9:p1' "$FX/herdr.log" | cut -d: -f1)"
: > "$FX/herdr.log"
out2=$(close_out)
test "$out2" = "outgoing: none"
test ! -s "$FX/herdr.log"
SH

check "outgoing: close-outgoing leaves a working outgoing agent's pane open" <<'SH'
. "$OUTGOING_SEED"
agent working; proc_claude
out=$(close_out)
kill $OLD
test "$out" = "outgoing: pane w9:p1 left open (working)" || { echo "$out"; exit 1; }
! grep -q 'agent prompt\|send-keys\|pane close' "$FX/herdr.log"
test "$(results)" = "working"
SH

check "outgoing: close-outgoing refuses a stale fence, an adoption the lease does not name and a handover without a pane" <<'SH'
. "$OUTGOING_SEED"
agent idle; proc_claude
rc=0
out=$(PATH="$FX/bin:$PATH" $CORE close-outgoing --repo-path "$FX_REPO" --runtime claude \
    --repo-slug "$FX_SLUG" --session $S2 --fence 999) || rc=$?
test "$rc" = 1 && test "$out" = "owner: stale-fence"
test ! -s "$FX/herdr.log"
# An adoption naming another session, as after an unrelated claim raised the fence.
python3 - "$LOG" <<'PY'
import json, sys
lines = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
adopted = [r for r in lines if r["event"] == "adopted"][-1]
other = dict(adopted, session="33333333-3333-4333-8333-333333333333", fence=adopted["fence"] + 5,
             handover="other")
open(sys.argv[1], "a").write(json.dumps(other, separators=(",", ":")) + "\n")
PY
test "$(close_out)" = "outgoing: none"
test ! -s "$FX/herdr.log"
# The lease's own adoption (S2, its fence, its handover) loses only from_pane;
# the foreign line is dropped so the missing pane is the sole cause of the refusal.
python3 - "$LOG" "$S2" <<'PY'
import json, sys
path, s2 = sys.argv[1:3]
lines = [json.loads(l) for l in open(path) if l.strip()]
lines = [r for r in lines if r.get("handover") != "other"]
own = [r for r in lines if r.get("event") == "adopted" and r.get("session") == s2]
assert len(own) == 1 and "from_pane" in own[0], own
del own[0]["from_pane"]
open(path, "w").write("".join(json.dumps(r, separators=(",", ":")) + "\n" for r in lines))
PY
kill $OLD
test "$(close_out)" = "outgoing: none"
test ! -s "$FX/herdr.log"
SH

check "outgoing: a pending exit survives retry results and ends in a closed shell" <<'SH'
. "$OUTGOING_SEED"
HID=$(python3 -c 'import json,sys; print([json.loads(l) for l in open(sys.argv[1]) if "adopted" in l][-1]["handover"])' "$LOG")
for r in exiting exit-incomplete; do
    printf '{"v":2,"event":"outgoing","handover":"%s","pane":"w9:p1","result":"%s","attempt":"a1"}\n' "$HID" "$r" >> "$LOG"
done
agent idle; proc_claude
# The agent is back and the identity fails: it takes the gated path and never gets /exit.
python3 - "$FX/procinfo.json" <<'PY'
import json, sys
json.dump({"id": "x", "result": {"type": "process_info", "process_info": {
    "shell_pid": 99, "foreground_processes": [{"pid": 12345, "argv0": "claude"}]}}}, open(sys.argv[1], "w"))
PY
out=$(close_out)
test "$out" = "outgoing: pane w9:p1 left open (not-outgoing)" || { echo "$out"; exit 1; }
! grep -q 'agent prompt' "$FX/herdr.log"
# A fresh pending handover whose agent exited: check-in keeps offering, the next run closes the shell.
python3 - "$LOG" <<'PY'
import sys
path = sys.argv[1]
keep = [l for l in open(path) if '"not-outgoing"' not in l]
open(path, "w").writelines(keep)
PY
rm -f "$FX/agent.json"; proc_shell
echo '{"result":{"agents":[]}}' > "$FX/agents.json"; echo '{"result":{"workspaces":[]}}' > "$FX/ws.json"
PATH="$FX/bin:$PATH" $CORE checkin --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session $S2 --fence "$F2" --agents-json "$FX/agents.json" --workspaces-json "$FX/ws.json" > "$FX/ck"
grep -qxF 'rollover-outgoing pane=w9:p1 agent=exiting' "$FX/ck"
: > "$FX/herdr.log"
out=$(close_out)
kill $OLD
test "$out" = "outgoing: closed pane w9:p1 (agent idle)" || { echo "$out"; exit 1; }
grep -qx 'pane close w9:p1' "$FX/herdr.log"
! grep -q 'agent prompt' "$FX/herdr.log"
SH

check "outgoing: close-outgoing records manual after the third retryable result" <<'SH'
. "$OUTGOING_SEED"
agent working; proc_claude
test "$(close_out)" = "outgoing: pane w9:p1 left open (working)"
test "$(close_out)" = "outgoing: pane w9:p1 left open (working)"
out=$(close_out)
test "$out" = "outgoing: pane w9:p1 left open (working); close it by hand after 3 attempts" || { echo "$out"; exit 1; }
test "$(results | tr '\n' ' ')" = "working working manual "
test "$(close_out)" = "outgoing: none"
kill $OLD
SH

check "outgoing: check-in offers close-outgoing only while the outgoing agent is idle or an exit is pending" <<'SH'
. "$OUTGOING_SEED"
kill $OLD
ck() { PATH="$FX/bin:$PATH" $CORE next --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" \
    --session $S2 --fence "$F2" --agents-json "$FX/agents.json" --workspaces-json "$FX/ws.json"; }
echo '{"result":{"workspaces":[]}}' > "$FX/ws.json"
poll() { echo '{"result":{"agents":[{"workspace_id":"w9","pane_id":"w9:p1","agent_status":"'"$1"'"}]}}' > "$FX/agents.json"; }
poll idle
ck > "$FX/ck"
grep -qxF 'rollover-outgoing pane=w9:p1 agent=idle' "$FX/ck"
grep -qF "  next: run python3 " "$FX/ck"
grep -q "close-outgoing --repo-slug $FX_SLUG --session $S2 --fence $F2" "$FX/ck"
grep -qxF 'changed: yes' "$FX/ck"
poll working
ck > "$FX/ck"; ! grep -q rollover-outgoing "$FX/ck"
echo '{"result":{"agents":[]}}' > "$FX/agents.json"
ck > "$FX/ck"; ! grep -q rollover-outgoing "$FX/ck"
HID=$(python3 -c 'import json,sys; print([json.loads(l) for l in open(sys.argv[1]) if "adopted" in l][-1]["handover"])' "$LOG")
printf '{"v":2,"event":"outgoing","handover":"%s","pane":"w9:p1","result":"exiting","attempt":"a1"}\n' "$HID" >> "$LOG"
ck > "$FX/ck"; grep -qxF 'rollover-outgoing pane=w9:p1 agent=exiting' "$FX/ck"
printf '{"v":2,"event":"outgoing","handover":"%s","pane":"w9:p1","result":"closed"}\n' "$HID" >> "$LOG"
poll idle
ck > "$FX/ck"; ! grep -q rollover-outgoing "$FX/ck"
SH

check "docs: rollover references document the outgoing pane backup close" <<'SH'
R=$REPO_ROOT/claude/skills/herdr-orchestration/references
for w in close-outgoing rollover-outgoing 'outgoing:' manual; do grep -qF -- "$w" "$R/rollover.md"; done
for w in from_pane from_pid from_pid_start outgoing attempt; do grep -qF -- "$w" "$R/state-layout.md"; done
grep -qF rollover-outgoing "$REPO_ROOT/claude/skills/herdr-orchestration/SKILL.md"
SH

check "outgoing: close-outgoing sends no /exit when its exiting record cannot be read back" <<'SH'
. "$OUTGOING_SEED"
agent idle; proc_claude
# The stub makes the log unreadable once the identity probe has run, so the
# exiting line cannot be written or read back.
printf '%s' "$LOG" > "$FX/hide-log"
out=$(close_out)
chmod 600 "$LOG"
kill $OLD
test "$out" = "outgoing: pane w9:p1 left open (error)" || { echo "$out"; exit 1; }
! grep -q 'agent prompt' "$FX/herdr.log"
SH

rm -f "$WRITE_MARKER" "$HANDOVER_STUB" "$OUTGOING_STUB" "$OUTGOING_SEED"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
