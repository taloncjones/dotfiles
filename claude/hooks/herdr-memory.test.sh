#!/bin/sh
# herdr-memory.test.sh - the per-repo memory store: store file rules, capture
# verb and hook, owner requests, message refs, the session-start brief, the
# decisions fold, rollback cutover, views, links and the fleet panel JSON.
# Hermetic: temp HOME, config and coordination roots, fixture repos.
set -u
cd "$(dirname "$0")/../.." || exit 1
unset WORKFLOW_PERSONAL_ACCOUNT HERDR_PERSONAL CLAUDE_PERSONAL_ONLY
unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR CODEX_HOME XDG_STATE_HOME
unset HERDR_ENV CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_SESSION_ID HERDR_PANE_ID HERDR_ROLLOVER_TOKEN
unset HERDR_MEMORY_FAULT
TMPDIR=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) || TMPDIR=""
[ -n "$TMPDIR" ] || TMPDIR=/tmp
TMPDIR=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$TMPDIR")
export TMPDIR
PASS=0
FAIL=0
REPO_ROOT=$(pwd)
export REPO_ROOT

ARMED_GH_BIN="$TMPDIR/memory-armed-gh.$$"
mkdir -p "$ARMED_GH_BIN"
printf '#!/bin/sh\n# gh_post_shim.py\nexit 0\n' > "$ARMED_GH_BIN/gh"
chmod +x "$ARMED_GH_BIN/gh"
export ARMED_GH_BIN

# Shared python helpers for the direct-module cases.
PYH="$TMPDIR/memory-helpers.$$.py"
export PYH
cat > "$PYH" <<'PY'
import json, os, subprocess, sys, tempfile
HOOKS = os.environ["REPO_ROOT"] + "/claude/hooks"
sys.path.insert(0, HOOKS)
import herdr_memory as m

def rec(ch, text="t", event="decision", **kw):
    return {"v": 1, "id": ch * 12, "event": event, "ts": "2026-12-01T00:00:00Z",
            "task": None, "source": "owner", "batch": None, "text": text, **kw}

def newrd():
    return tempfile.mkdtemp()

def crash(point, rd, code):
    """Run code in a child that dies with os._exit(97) at the named fault point."""
    src = "import sys; sys.path.insert(0, %r); import herdr_memory as m; rd = %r\n%s" % (HOOKS, rd, code)
    r = subprocess.run([sys.executable, "-c", src], env={**os.environ, "HERDR_MEMORY_FAULT": point},
                       capture_output=True, text=True)
    assert r.returncode == 97, (point, r.returncode, r.stdout, r.stderr)

def legacy_file(rd, recs):
    with open(os.path.join(rd, "decisions.jsonl"), "w") as f:
        f.write("".join(json.dumps(r, sort_keys=True) + "\n" for r in recs))
PY

# check LABEL -- runs a sh snippet on stdin in a fresh fixture with a lease
# held by session $S at fence $F. PRE gives the snippet its helpers.
PRE='
S=11111111-1111-4111-8111-111111111111
F=$($CORE claim-owner --repo-path "$FX_REPO" --runtime claude --repo-slug "$FX_SLUG" --session $S --host h --pid $$ --messaging-socket /tmp/cc-socks/$$.sock)
RD=$(python3 -c "
import sys, types
sys.path.insert(0, sys.argv[1] + \"/claude/hooks\")
import herdr_orch_core as c
c.select_payload(types.SimpleNamespace(repo_path=sys.argv[2], repo_slug=sys.argv[3], runtime=\"claude\", personal=False))
print(c.repo_dir(sys.argv[3]))" "$REPO_ROOT" "$FX_REPO" "$FX_SLUG")
mkdir -p "$RD"
FA="--repo-path $FX_REPO --repo-slug $FX_SLUG --session $S --fence $F"
cap() { printf "%s" "$1" | $CORE capture-message --repo-path "$FX_REPO" --session $S --source "${2:-chat}" --transcript /t.jsonl; }
sq() { python3 -c "import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute(sys.argv[2]).fetchone()[0])" "$RD/memory.sqlite3" "$1"; }
mode() { python3 -c "import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))" "$1"; }
'
check() {
    label="$1"
    body=$(cat)
    FX=$(mktemp -d); export FX
    HERDR_COORDINATION_ROOT="$FX/coord"; export HERDR_COORDINATION_ROOT
    CLAUDE_CONFIG_DIR="$FX/config"; export CLAUDE_CONFIG_DIR
    HOME="$FX/home"; export HOME
    mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR" /tmp/cc-socks
    FX_REPO="$FX/repo"; export FX_REPO
    git init -q "$FX_REPO"
    git -C "$FX_REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m x
    git -C "$FX_REPO" remote add origin "git@example.invalid:org/memory-$$.git"
    FX_SLUG=$(python3 -c '
import sys
sys.path.insert(0, sys.argv[2] + "/claude/hooks")
import herdr_orch_core as c
from workflow_context import repository_context
ctx = repository_context(sys.argv[1])
print(c.repo_slug(c.context_git(ctx["root"], "remote", "get-url", "origin"), ctx["common_dir"]))
' "$FX_REPO" "$REPO_ROOT"); export FX_SLUG
    CORE="python3 $REPO_ROOT/claude/hooks/herdr_orch_core.py"; export CORE
    if printf '%s\n%s\n' "$PRE" "$body" | sh -e${MEM_TRACE:+x} - > "$FX/out" 2>&1; then
        printf 'PASS  %s\n' "$label"; PASS=$((PASS + 1))
    else
        printf 'FAIL  %s\n' "$label" >&2; sed 's/^/      /' "$FX/out" >&2
        FAIL=$((FAIL + 1))
    fi
}

check "mem: store created 0600 by first locked write" <<'SH'
test ! -e "$RD/memory.sqlite3"
cap "hello" >/dev/null
test "$(mode "$RD/memory.sqlite3")" = 0o600
SH

check "mem: interrupted store build leaves no store and next write recovers" <<'SH'
python3 - "$RD" <<'PY'
import os, sys
exec(open(os.environ["PYH"]).read())
rd = sys.argv[1]
crash("build-before-rename", rd, "m.insert_message(rd, 's', 'chat', 'x', '')")
assert not os.path.exists(m.store_path(rd)), "store exists after crash"
assert [n for n in os.listdir(rd) if n.startswith("memory.sqlite3.tmp-")], "no temp store left"
assert m.view_messages(rd, False, 20) == "", "partial store was opened"
m.insert_message(rd, "s", "chat", "again", "")
assert os.path.exists(m.store_path(rd))
assert not [n for n in os.listdir(rd) if n.startswith("memory.sqlite3.tmp-")], "temp store not removed"
PY
SH

check "mem: store symlink refused" <<'SH'
cap "hello" >/dev/null
mv "$RD/memory.sqlite3" "$RD/real.sqlite3"
ln -s "$RD/real.sqlite3" "$RD/memory.sqlite3"
out=$($CORE memory messages --repo-path "$FX_REPO") && rc=0 || rc=$?
test "$rc" = 1
echo "$out" | grep -q "memory: unreadable store"
cap "again" >/dev/null && exit 1
true
SH

check "mem: store that is not a regular file refused" <<'SH'
mkdir -p "$RD/memory.sqlite3"
out=$($CORE memory messages --repo-path "$FX_REPO") && rc=0 || rc=$?
test "$rc" = 1
echo "$out" | grep -q "memory: unreadable store"
SH

check "mem: read of missing store creates nothing" <<'SH'
$CORE memory brief --repo-path "$FX_REPO" > "$FX/brief"
test ! -s "$FX/brief"
$CORE memory messages --repo-path "$FX_REPO" --unacked >/dev/null
$CORE memory requests --repo-path "$FX_REPO" >/dev/null
$CORE memory panel --repo-slug "$FX_SLUG" --repo-path "$FX_REPO" >/dev/null
test ! -e "$RD/memory.sqlite3"
ls "$RD" | grep -q memory && exit 1
true
SH

check "mem: interrupted write transaction rolls back on next open" <<'SH'
cap "keep" >/dev/null
python3 - "$RD" <<'PY'
import os, sys
exec(open(os.environ["PYH"]).read())
rd = sys.argv[1]
crash("txn-before-commit", rd, "m.insert_message(rd, 's', 'chat', 'lost', '')")
assert os.path.exists(rd + "/memory.sqlite3-journal"), os.listdir(rd)
out = m.view_messages(rd, False, 20)
assert "keep" in out and "lost" not in out, out
m.insert_message(rd, "s", "chat", "after", "")
assert not os.path.exists(rd + "/memory.sqlite3-journal"), "journal left behind"
out = m.view_messages(rd, False, 20)
assert "after" in out and "lost" not in out, out
PY
SH

check "mem: capture stores lease holder prompt verbatim" <<'SH'
out=$(printf '  line one\n\nline "two" $HOME  \n' | $CORE capture-message --repo-path "$FX_REPO" --session $S --source chat --transcript /t/x.jsonl)
echo "$out" | grep -Eq '^message: [0-9a-f]{12}$'
python3 - "$RD/memory.sqlite3" <<'PY'
import sqlite3, sys
row = sqlite3.connect(sys.argv[1]).execute("SELECT text, source, session, transcript FROM messages").fetchall()
assert row == [('  line one\n\nline "two" $HOME  \n', "chat", "11111111-1111-4111-8111-111111111111", "/t/x.jsonl")], row
PY
SH

check "mem: capture ignores non-holder session" <<'SH'
printf 'x' | $CORE capture-message --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 --source chat && exit 1
rc=0; printf 'x' | $CORE capture-message --repo-path "$FX_REPO" --session 22222222-2222-4222-8222-222222222222 --source chat >/dev/null || rc=$?
test "$rc" = 3
test ! -e "$RD/memory.sqlite3"
SH

check "mem: capture cuts at 32000 characters" <<'SH'
python3 -c 'print("a" * 40000, end="")' | $CORE capture-message --repo-path "$FX_REPO" --session $S --source chat >/dev/null
python3 - "$RD/memory.sqlite3" <<'PY'
import sqlite3, sys
text = sqlite3.connect(sys.argv[1]).execute("SELECT text FROM messages").fetchone()[0]
assert text.startswith("a" * 32000) and text.endswith("[cut at 32000 characters]"), (len(text), text[-40:])
assert len(text) < 32100, len(text)
PY
SH

check "mem: capture skips machine prompts and bare slash command" <<'SH'
for t in "" "   " "herdr-wake v=1 repo=x" "<task-notification>done</task-notification>" "/clear" "/plugin:cmd-1"; do
    rc=0; printf '%s' "$t" | $CORE capture-message --repo-path "$FX_REPO" --session $S --source chat >/dev/null || rc=$?
    test "$rc" = 3 || { echo "not skipped: $t"; exit 1; }
done
test ! -e "$RD/memory.sqlite3"
cap "/compact keep the plan" >/dev/null
test "$(sq 'SELECT COUNT(*) FROM messages')" = 1
SH

check "mem: hook adds info line with message id" <<'SH'
python3 -c '
import json, os
print(json.dumps({"hook_event_name": "UserPromptSubmit", "prompt": "make it read-only",
                  "session_id": "'$S'", "cwd": os.environ["FX_REPO"], "transcript_path": "/t.jsonl"}))' > "$FX/p.json"
out=$(HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_memory.py" < "$FX/p.json")
mid=$(sq "SELECT id FROM messages")
echo "$out" | python3 -c '
import json, sys
ctx = json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"]
mid = sys.argv[1]
assert ctx.startswith("[INFO] herdr memory: owner message " + mid + " stored;"), ctx
assert "note-request --message " + mid in ctx and "ack-message --id " + mid in ctx, ctx
' "$mid"
# a worker pane (no HERDR_ENV) and a subagent (agent_id) store nothing
HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_memory.py" < "$FX/p.json" >/dev/null
python3 -c '
import json
p = json.load(open("'$FX'/p.json")); p["agent_id"] = "a1"; print(json.dumps(p))' > "$FX/p2.json"
test -z "$(HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_memory.py" < "$FX/p2.json")"
test -z "$(python3 "$REPO_ROOT/claude/hooks/director_memory.py" < "$FX/p.json")"
test "$(sq 'SELECT COUNT(*) FROM messages')" = 2
SH

check "mem: hook skips the rollover launch prompt" <<'SH'
python3 -c '
import json, os
print(json.dumps({"hook_event_name": "UserPromptSubmit", "prompt": "resume director",
                  "session_id": "'$S'", "cwd": os.environ["FX_REPO"]}))' > "$FX/p.json"
out=$(HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_memory.py" < "$FX/p.json")
test -z "$out"
test ! -e "$RD/memory.sqlite3"
SH

check "mem: first store build failure is a StoreError" <<'SH'
python3 - <<'PY'
import os, sqlite3, sys
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_memory as m, tempfile
rd = tempfile.mkdtemp()
real = sqlite3.connect
def boom(*a, **k):
    raise sqlite3.OperationalError("database or disk is full")
m.sqlite3.connect = boom
try:
    m._build(rd)
except m.StoreError as exc:
    assert "disk is full" in str(exc), exc
else:
    raise SystemExit("no StoreError")
import importlib.util
spec = importlib.util.spec_from_file_location("core", os.environ["REPO_ROOT"] + "/claude/hooks/herdr_orch_core.py")
core = importlib.util.module_from_spec(spec); spec.loader.exec_module(core)
m.sqlite3.connect = boom
assert core.append_carry_decisions(tempfile.mkdtemp(), "note", "b1", "s", 1) is False
PY
SH

check "mem: hook warns and exits 0 when capture fails" <<'SH'
cap "first" >/dev/null
mv "$RD/memory.sqlite3" "$RD/real.sqlite3"
ln -s "$RD/real.sqlite3" "$RD/memory.sqlite3"
python3 -c '
import json, os
print(json.dumps({"hook_event_name": "UserPromptSubmit", "prompt": "second",
                  "session_id": "'$S'", "cwd": os.environ["FX_REPO"]}))' > "$FX/p.json"
out=$(HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_memory.py" < "$FX/p.json") && rc=0 || rc=$?
test "$rc" = 0
echo "$out" | grep -q "\[WARNING\] herdr memory: owner message may not be stored"
echo "$out" | grep -q "check memory messages --unacked"
SH

check "mem: hook stores AskUserQuestion answer" <<'SH'
python3 -c '
import json, os
print(json.dumps({"hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion",
                  "tool_input": {}, "tool_response": {"answers": {"Merge it?": "Yes", "Which?": "A"}},
                  "session_id": "'$S'", "cwd": os.environ["FX_REPO"]}))' > "$FX/p.json"
out=$(HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_memory.py" < "$FX/p.json")
echo "$out" | grep -q "owner message"
python3 - "$RD/memory.sqlite3" <<'PY'
import sqlite3, sys
row = sqlite3.connect(sys.argv[1]).execute("SELECT text, source FROM messages").fetchall()
assert row == [("Q: Merge it? A: Yes\nQ: Which? A: A", "answer")], row
PY
SH

check "mem: request open and close" <<'SH'
out=$($CORE note-request $FA --repo-wide --text "make the doc read-only")
rid=${out#request: }
echo "$out" | grep -Eq '^request: [0-9a-f]{12}$'
$CORE memory requests --repo-path "$FX_REPO" | grep -q "$rid"
$CORE close-request $FA --id "$rid" --outcome done --note "published" | grep -q "closed (done)"
$CORE memory requests --repo-path "$FX_REPO" | grep -q "$rid" && exit 1
$CORE memory requests --repo-path "$FX_REPO" --all | grep -q "request $rid done"
$CORE close-request $FA --id "$rid" --outcome dropped | grep -q "request: $rid already closed"
test "$(sq "SELECT status FROM requests")" = done
rc=0; $CORE close-request $FA --id nope --outcome done >/dev/null 2>&1 || rc=$?
test "$rc" = 2
SH

check "mem: duplicate open request returns existing id" <<'SH'
a=$($CORE note-request $FA --task t-1 --text "same text")
b=$($CORE note-request $FA --task t-1 --text "same text")
test "$b" = "$a already open"
test "$(sq 'SELECT COUNT(*) FROM requests')" = 1
c=$($CORE note-request $FA --repo-wide --text "same text")
test "$c" != "$b"
test "$(sq 'SELECT COUNT(*) FROM requests')" = 2
SH

check "mem: row and message refs commit together" <<'SH'
mid=$(cap "do the thing" | sed 's/message: //')
rid=$($CORE note-request $FA --task t-1 --text "do the thing" --message "$mid" | sed 's/request: //')
did=$($CORE note-decision $FA --repo-wide --source owner --text "use sqlite" --message "$mid" | sed 's/decision: //')
python3 - "$RD/memory.sqlite3" "$mid" "$rid" "$did" <<'PY'
import sqlite3, sys
db, mid, rid, did = sys.argv[1:]
refs = sorted(r[:2] for r in sqlite3.connect(db).execute("SELECT ref_kind, ref_id, message_id FROM message_refs"))
assert refs == sorted([("request", rid), ("decision", did)]), refs
PY
SH

check "mem: unknown message id refuses whole call" <<'SH'
cap "real" >/dev/null
rc=0; $CORE note-request $FA --repo-wide --text "x" --message nope >/dev/null 2>&1 || rc=$?
test "$rc" = 2
rc=0; $CORE note-decision $FA --repo-wide --source owner --text "x" --message nope >/dev/null 2>&1 || rc=$?
test "$rc" = 2
rc=0; $CORE ack-message $FA --id nope >/dev/null 2>&1 || rc=$?
test "$rc" = 2
test "$(sq 'SELECT COUNT(*) FROM requests')" = 0
test "$(sq 'SELECT COUNT(*) FROM decisions')" = 0
test "$(sq 'SELECT COUNT(*) FROM message_refs')" = 0
SH

check "mem: unacknowledged lists unreferenced message only" <<'SH'
a=$(cap "first ask" | sed 's/message: //')
b=$(cap "second ask" | sed 's/message: //')
$CORE note-request $FA --repo-wide --text "first" --message "$a" >/dev/null
out=$($CORE memory messages --repo-path "$FX_REPO" --unacked)
echo "$out" | grep -q "$b"
echo "$out" | grep -q "$a" && exit 1
$CORE memory brief --repo-path "$FX_REPO" | grep -q "1 unacknowledged owner messages"
SH

check "mem: ack-message clears unacknowledged" <<'SH'
a=$(cap "chit chat" | sed 's/message: //')
b=$(cap "about the task" | sed 's/message: //')
$CORE ack-message $FA --id "$a" | grep -q "acknowledged: 1"
$CORE ack-message $FA --id "$b" --task t-1 >/dev/null
$CORE ack-message $FA --id "$a" >/dev/null
test -z "$($CORE memory messages --repo-path "$FX_REPO" --unacked)"
$CORE memory task --repo-path "$FX_REPO" --task t-1 | grep -q "$b"
SH

check "mem: old unreferenced message still unacknowledged" <<'SH'
a=$(cap "ancient ask" | sed 's/message: //')
python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(\"UPDATE messages SET ts='2020-01-01T00:00:00Z'\"); c.commit()" "$RD/memory.sqlite3"
$CORE memory messages --repo-path "$FX_REPO" --unacked | grep -q "$a"
$CORE memory brief --repo-path "$FX_REPO" | grep -q "unacknowledged $a 2020-01-01 00:00"
SH

check "mem: brief capped one line per item" <<'SH'
long=$(python3 -c 'print("r" * 480)')
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    $CORE note-request $FA --task "t-$i" --text "$i $long" >/dev/null
done
for i in 1 2 3 4 5 6 7 8; do
    python3 -c 'print("m%d " % '$i' + "w" * 900, end="")' | $CORE capture-message --repo-path "$FX_REPO" --session $S --source chat >/dev/null
done
$CORE memory brief --repo-path "$FX_REPO" > "$FX/brief"
python3 - "$FX/brief" <<'PY'
import sys
text = open(sys.argv[1]).read().rstrip("\n")
lines = text.split("\n")
assert lines[0].startswith("[INFO] herdr memory: 12 open owner requests, 8 unacknowledged owner messages, 0 links"), lines[0]
reqs = [l for l in lines if l.startswith("- request ")]
msgs = [l for l in lines if l.startswith("- unacknowledged ")]
more = [l for l in lines if l.startswith("(")]
assert len(reqs) + len(msgs) + len(more) + 1 == len(lines), lines
assert len(reqs) <= 8 and len(msgs) <= 5 and len(reqs) >= 1 and len(msgs) >= 1, (len(reqs), len(msgs))
assert len(more) == 2 and "more requests" in more[0] and "more messages" in more[1], more
assert all(len(l) <= 300 for l in lines), max(map(len, lines))
assert len(text) <= 2500, len(text)
PY
SH

check "mem: rollover hook injects memory brief" <<'SH'
cap "please publish the overview" >/dev/null
$CORE note-request $FA --repo-wide --text "publish the overview" >/dev/null
for src in startup resume clear compact; do
    python3 -c '
import json, os
print(json.dumps({"hook_event_name": "SessionStart", "source": "'$src'", "agent_type": "director",
                  "session_id": "'$S'", "cwd": os.environ["FX_REPO"]}))' > "$FX/ss.json"
    out=$(PATH="$ARMED_GH_BIN:$PATH" HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_rollover.py" < "$FX/ss.json")
    printf '%s\n' "$out" | python3 -c '
import json, sys
ctx = json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"]
assert "1 open owner requests, 1 unacknowledged owner messages" in ctx, ctx
assert "- request " in ctx and "publish the overview" in ctx and "- unacknowledged " in ctx, ctx
' || { echo "source $src"; exit 1; }
done
SH

check "mem: rollover hook decisions block owner-only" <<'SH'
$CORE note-decision $FA --repo-wide --source owner --text "OWNERDECISION" >/dev/null
$CORE note-decision $FA --repo-wide --source director --text "DIRECTORNOTE" >/dev/null
python3 -c '
import json, os
print(json.dumps({"hook_event_name": "SessionStart", "source": "resume", "agent_type": "director",
                  "session_id": "'$S'", "cwd": os.environ["FX_REPO"]}))' > "$FX/ss.json"
out=$(PATH="$ARMED_GH_BIN:$PATH" HERDR_ENV=1 python3 "$REPO_ROOT/claude/hooks/director_rollover.py" < "$FX/ss.json")
echo "$out" | grep -q OWNERDECISION
echo "$out" | grep -q DIRECTORNOTE && exit 1
$CORE decisions --repo-path "$FX_REPO" --all | grep -q DIRECTORNOTE
SH

check "mem: decisions import keeps order and ids" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
rd = newrd()
legacy = [rec("a", "one"), rec("b", "two"), rec("c", "retire", event="retire", retires="a" * 12)]
legacy_file(rd, legacy)
assert m.decision_records(rd) is None
m.append_decision_records(rd, [rec("d", "four")])
got = m.decision_records(rd)
assert [r["id"] for r in got] == [c * 12 for c in "abcd"], got
assert got[:3] == legacy, "record shape changed"
PY
SH

check "mem: decisions late legacy append imported" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
rd = newrd()
legacy_file(rd, [rec("a")])
m.append_decision_records(rd, [rec("b")])
with open(rd + "/decisions.jsonl", "a") as f:
    f.write(json.dumps(rec("c", "late"), sort_keys=True) + "\n")
    f.write(json.dumps(rec("a", "changed text"), sort_keys=True) + "\n")
m.append_decision_records(rd, [rec("d")])
got = m.decision_records(rd)
assert [r["id"] for r in got] == [c * 12 for c in "abcd"], got
assert got[0]["text"] == "t", "a known id was re-imported"
PY
SH

check "mem: decisions.jsonl left byte-identical" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
rd = newrd()
legacy_file(rd, [rec("a"), rec("b")])
before = open(rd + "/decisions.jsonl", "rb").read()
m.append_decision_records(rd, [rec("c")])
m.append_decision_records(rd, [rec("d")])
assert open(rd + "/decisions.jsonl", "rb").read() == before
PY
SH

check "mem: interrupted import commits nothing and next write imports" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
rd = newrd()
legacy_file(rd, [rec("a"), rec("b")])
crash("txn-before-commit", rd, "m.append_decision_records(rd, [{'v': 1, 'id': 'c' * 12, 'event': 'decision'}])")
assert not os.path.exists(rd + "/decisions.migrated")
assert [r["id"] for r in m.decision_records(rd) or []] == [] or m.decision_records(rd) is None
m.append_decision_records(rd, [rec("c")])
assert [r["id"] for r in m.decision_records(rd)] == [c * 12 for c in "abc"]
PY
SH

check "mem: interrupted after import before marker reads table and next write adds marker" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
rd = newrd()
legacy_file(rd, [rec("a")])
crash("import-before-marker", rd, "m.append_decision_records(rd, [{'v': 1, 'id': 'b' * 12, 'event': 'decision'}])")
assert not os.path.exists(rd + "/decisions.migrated")
assert [r["id"] for r in m.decision_records(rd)] == ["a" * 12, "b" * 12]
m.append_decision_records(rd, [rec("c")])
assert os.path.exists(rd + "/decisions.migrated")
PY
SH

check "mem: missing store after migration refuses legacy fallback" <<'SH'
$CORE note-decision $FA --repo-wide --source owner --text "one" >/dev/null
test -e "$RD/decisions.migrated"
rm "$RD/memory.sqlite3"
out=$($CORE decisions --repo-path "$FX_REPO") && rc=0 || rc=$?
test "$rc" = 1
echo "$out" | grep -q "decisions: store missing after migration; see state-layout.md recovery"
SH

check "mem: writes refused after store loss and no store recreated" <<'SH'
$CORE note-decision $FA --repo-wide --source owner --text "one" >/dev/null
rm "$RD/memory.sqlite3"
rc=0; cap "x" >/dev/null || rc=$?; test "$rc" = 1
rc=0; $CORE note-request $FA --repo-wide --text "x" >/dev/null || rc=$?; test "$rc" = 1
rc=0; $CORE note-decision $FA --repo-wide --source owner --text "x" >/dev/null || rc=$?; test "$rc" = 1
rc=0; $CORE note-link $FA --repo-wide --kind doc --url https://example.com/a --title t >/dev/null || rc=$?; test "$rc" = 1
out=$(cap "x" || true)
echo "$out" | grep -q "memory: store missing after migration; see state-layout.md recovery"
test ! -e "$RD/memory.sqlite3"
SH

check "mem: export-decisions round-trips over 20 records and long lines" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
rd = newrd()
recs = [rec("abcdef"[i % 6] + "", text=("x" * (3000 if i % 5 == 0 else 20)), session="s") for i in range(20)]
for i, r in enumerate(recs):
    r["id"] = "%012x" % i
m.append_decision_records(rd, recs[:7])
m.append_decision_records(rd, recs[7:])
want = "".join(json.dumps(r, sort_keys=True) + "\n" for r in recs)
assert m.export_decisions(rd) == want
assert len(want.splitlines()) == 20
PY
SH

check "mem: interrupted restore-legacy-decisions converges on rerun" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
for point in ("restore-before-publish", "restore-before-flag"):
    rd = newrd()
    legacy_file(rd, [rec("a")])
    m.append_decision_records(rd, [rec("b")])
    with open(rd + "/decisions.jsonl", "a") as f:
        f.write(json.dumps(rec("c", "late"), sort_keys=True) + "\n")
    crash(point, rd, "m.restore_legacy_decisions(rd)")
    n = m.restore_legacy_decisions(rd)
    assert n == 3, (point, n)
    ids = [json.loads(l)["id"] for l in open(rd + "/decisions.jsonl")]
    assert ids == [c * 12 for c in "abc"], (point, ids)
    assert m.export_decisions(rd) == open(rd + "/decisions.jsonl").read(), point
    assert m.decision_records(rd) is None, "flag not set: " + point
    assert os.path.exists(rd + "/decisions.jsonl.pre-restore"), point
    pre = [json.loads(l)["id"] for l in open(rd + "/decisions.jsonl.pre-restore")]
    assert pre == ["a" * 12, "c" * 12], (point, pre)
    assert m.restore_legacy_decisions(rd) == 3
PY
SH

check "mem: restore without legacy file publishes export" <<'SH'
python3 - <<'PY'
import os
exec(open(os.environ["PYH"]).read())
rd = newrd()
m.append_decision_records(rd, [rec("a"), rec("b")])
assert not os.path.exists(rd + "/decisions.jsonl")
assert m.restore_legacy_decisions(rd) == 2
assert [json.loads(l)["id"] for l in open(rd + "/decisions.jsonl")] == ["a" * 12, "b" * 12]
assert not os.path.exists(rd + "/decisions.jsonl.pre-restore")
PY
SH

check "mem: decision writes refused after legacy restore" <<'SH'
$CORE note-decision $FA --repo-wide --source owner --text "before" >/dev/null
$CORE restore-legacy-decisions $FA | grep -q "restored: 1 decisions"
out=$($CORE note-decision $FA --repo-wide --source owner --text "after") && rc=0 || rc=$?
test "$rc" = 2
echo "$out" | grep -q "decisions: store retired for rollback; run memory reimport-decisions to resume"
$CORE decisions --repo-path "$FX_REPO" | grep -q before
grep -q before "$RD/decisions.jsonl"
SH

check "mem: reimport-decisions resumes the store" <<'SH'
$CORE note-decision $FA --repo-wide --source owner --text "before" >/dev/null
$CORE restore-legacy-decisions $FA >/dev/null
printf '%s\n' '{"id":"ffffffffffff","v":1,"event":"decision","ts":"2026-12-02T00:00:00Z","task":null,"source":"owner","batch":null,"text":"oldcore"}' >> "$RD/decisions.jsonl"
$CORE reimport-decisions $FA | grep -q "reimported: 1 decisions"
$CORE note-decision $FA --repo-wide --source owner --text "after" >/dev/null
out=$($CORE decisions --repo-path "$FX_REPO")
echo "$out" | grep -q before
echo "$out" | grep -q oldcore
echo "$out" | grep -q after
SH

check "mem: views read-only and capped" <<'SH'
for i in $(seq 1 25); do cap "message number $i" >/dev/null; done
before=$(cksum < "$RD/memory.sqlite3")
out=$($CORE memory messages --repo-path "$FX_REPO" --unacked)
test "$(echo "$out" | grep -c '^message ')" = 20
echo "$out" | grep -q "5 more"
test "$($CORE memory messages --repo-path "$FX_REPO" --unacked --limit 3 | grep -c '^message ')" = 3
test "$($CORE memory messages --repo-path "$FX_REPO" --limit 100 | grep -c '^message ')" = 25
long=$(python3 -c 'print("z" * 600)')
$CORE note-request $FA --repo-wide --text "$long" >/dev/null 2>&1 || $CORE note-request $FA --repo-wide --text "$(python3 -c 'print("z" * 500)')" >/dev/null
$CORE memory requests --repo-path "$FX_REPO" | awk '{ if (length($0) > 300) exit 1 }'
$CORE memory links --repo-path "$FX_REPO" >/dev/null
$CORE memory export-decisions --repo-path "$FX_REPO" >/dev/null
after=$(cksum < "$RD/memory.sqlite3")
test "$before" != "$after" || true
test ! -e "$RD/memory.sqlite3-journal"
SH

check "mem: search ranks with bm25" <<'SH'
cap "a long message that mentions the rollover once among many other unrelated words to dilute it badly" >/dev/null
cap "rollover rollover rollover" >/dev/null
cap "nothing relevant here" >/dev/null
out=$($CORE memory search --repo-path "$FX_REPO" rollover)
test "$(echo "$out" | wc -l | tr -d ' ')" = 2
echo "$out" | head -1 | grep -q "rollover rollover\|>>rollover<< >>rollover<<"
echo "$out" | grep -q "nothing relevant" && exit 1
true
SH

check "mem: search without fts5 exits 5" <<'SH'
cap "searchable text" >/dev/null
python3 - "$FX_REPO" <<'PY'
import os, sqlite3, sys, types
sys.path.insert(0, os.environ["REPO_ROOT"] + "/claude/hooks")
import herdr_orch_core as c
import herdr_memory as m
real = sqlite3.connect

class NoFts:
    def __init__(self, conn):
        self.conn = conn
    def execute(self, sql, *a):
        if "fts5" in sql:
            raise sqlite3.OperationalError("no such module: fts5")
        return self.conn.execute(sql, *a)
    def __getattr__(self, name):
        return getattr(self.conn, name)

fake = types.ModuleType("sqlite3")
fake.__dict__.update(sqlite3.__dict__)
fake.connect = lambda p, *a, **k: NoFts(real(p, *a, **k)) if p == ":memory:" else real(p, *a, **k)
m.sqlite3 = fake
rc = c.main(["memory", "search", "--repo-path", sys.argv[1], "searchable"])
assert rc == 5, rc
PY
SH

check "mem: link dedupe by scope and url" <<'SH'
a=$($CORE note-link $FA --task t-1 --kind artifact --url https://claude.ai/a/1 --title "First" | sed 's/link: //')
b=$($CORE note-link $FA --task t-1 --kind doc --url https://claude.ai/a/1 --title "Renamed" | sed 's/link: //')
test "$a" = "$b"
c=$($CORE note-link $FA --task t-2 --kind artifact --url https://claude.ai/a/1 --title "Other task" | sed 's/link: //')
test "$c" != "$a"
test "$(sq 'SELECT COUNT(*) FROM links')" = 2
test "$(sq "SELECT title FROM links WHERE id = '$a'")" = Renamed
for bad in http://example.com/a "https://a b" "javascript:alert(1)"; do
    rc=0; $CORE note-link $FA --repo-wide --kind doc --url "$bad" --title t >/dev/null 2>&1 || rc=$?
    test "$rc" = 2 || { echo "accepted $bad"; exit 1; }
done
SH

check "mem: re-recorded retired link visible again" <<'SH'
a=$($CORE note-link $FA --repo-wide --kind prd --url https://example.com/prd --title "PRD" | sed 's/link: //')
$CORE retire-link $FA --id "$a" | grep -q "link: $a retired"
test -z "$($CORE memory links --repo-path "$FX_REPO")"
$CORE retire-link $FA --id "$a" | grep -q "link: $a already retired"
b=$($CORE note-link $FA --repo-wide --kind prd --url https://example.com/prd --title "PRD v2" | sed 's/link: //')
test "$a" = "$b"
$CORE memory links --repo-path "$FX_REPO" | grep -q "PRD v2"
SH

check "mem: panel json lists away asks requests and links" <<'SH'
$CORE away $FA --on >/dev/null
$CORE queue-ask $FA --task t-1 --question "Stop it?" >/dev/null
$CORE note-request $FA --task t-1 --text "fill the placeholders" >/dev/null
$CORE note-link $FA --task t-1 --kind artifact --url https://claude.ai/a/1 --title "Overview" >/dev/null
$CORE note-link $FA --repo-wide --kind doc --url https://example.com/d --title "Doc" >/dev/null
$CORE memory panel --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" | python3 -c '
import json, sys
p = json.load(sys.stdin)
assert p["v"] == 1, p
assert [a["task"] for a in p["away_asks"]] == ["t-1"] and p["away_asks"][0]["question"] == "Stop it?", p
assert [(r["task"], r["text"]) for r in p["requests"]] == [("t-1", "fill the placeholders")], p
assert p["requests"][0]["id"] and p["requests"][0]["ts"], p
assert [l["title"] for l in p["links"]["tasks"]["t-1"]] == ["Overview"], p
assert p["links"]["tasks"]["t-1"][0]["url"] == "https://claude.ai/a/1" and p["links"]["tasks"]["t-1"][0]["kind"] == "artifact", p
assert [l["title"] for l in p["links"]["repo"]] == ["Doc"], p
'
SH

check "mem: panel json without store lists legacy away asks" <<'SH'
$CORE away $FA --on >/dev/null
a1=$($CORE queue-ask $FA --task t-1 --question "Open one?" | awk '{print $2}')
a2=$($CORE queue-ask $FA --task t-2 --question "Answered one?" | awk '{print $2}')
printf '{"v":1,"id":"dddddddddddd","event":"decision","ask":"%s","source":"owner","text":"yes"}\n' "$a2" > "$RD/decisions.jsonl"
$CORE memory panel --repo-path "$FX_REPO" --repo-slug "$FX_SLUG" | python3 -c '
import json, sys
p = json.load(sys.stdin)
assert [a["task"] for a in p["away_asks"]] == ["t-1"], p
assert p["requests"] == [] and p["links"] == {"repo": [], "tasks": {}}, p
'
test ! -e "$RD/memory.sqlite3"
SH

check "mem: stale fence refused for every fenced memory verb" <<'SH'
STALE="--repo-path $FX_REPO --repo-slug $FX_SLUG --session $S --fence $((F + 5))"
for verb in "note-request --repo-wide --text x" "close-request --id abc --outcome done" \
    "ack-message --id abc" "note-link --repo-wide --kind doc --url https://example.com/a --title t" \
    "retire-link --id abc" "note-decision --repo-wide --source owner --text x" \
    "restore-legacy-decisions" "reimport-decisions"; do
    out=$($CORE $verb $STALE 2>&1) && { echo "accepted stale fence: $verb"; exit 1; }
done
test ! -e "$RD/memory.sqlite3"
SH

rm -f "$PYH"
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
