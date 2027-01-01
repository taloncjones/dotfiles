#!/bin/sh
# orch-edit-guard.test.sh -- hermetic payload tests for orch_edit_guard.py.
#
# Every fixture lives under mktemp: a throwaway CLAUDE_CONFIG_DIR with owner
# records, throwaway git repos with a fixed origin URL (so the repo slug is
# computable), a scratchpad and TMPDIR outside the repos (each also holding
# a checkout, which must still be guarded). No live Claude session, no real
# state root. The suite never performs a write the hook allows.
set -u
PYTHONDONTWRITEBYTECODE=1
export PYTHONDONTWRITEBYTECODE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# An account selector makes account_scope ignore CLAUDE_CONFIG_DIR and resolve
# account_root to a real account dir -- whose `skills` is a symlink into this
# checkout. A fixture that then writes its capability marker under
# account_root TRUNCATES the tracked SKILL.md. This machine exports selectors
# from the shell, so the suite must not inherit them: hermetic means hermetic
# against the caller's environment too, not only against real state.
#
# The WHOLE table. A previous pass unset the first two and left
# CLAUDE_PERSONAL_ONLY, which OUTRANKS CLAUDE_CONFIG_DIR and is the selector
# this repo's CLAUDE.md tells the user to export -- with it set this suite ran
# 179/58, and the red cases reported rc=0 where a deny was asserted, so a real
# fail-open regression would have been invisible in that noise.
unset WORKFLOW_PERSONAL_ACCOUNT HERDR_PERSONAL CLAUDE_PERSONAL_ONLY
unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR CODEX_HOME XDG_STATE_HOME

REPO_ROOT=$(pwd)
HOOK=${ORCH_EDIT_GUARD_HOOK:-claude/hooks/orch_edit_guard.py}
CORE=claude/hooks/herdr_orch_core.py
PASS=0
FAIL=0
SID_A=11111111-1111-1111-1111-111111111111   # owns SLUG_A (fence 4) and aaa-first (fence 9)
SID_B=22222222-2222-2222-2222-222222222222   # owns SLUG_2 only
SID_C=33333333-3333-3333-3333-333333333333   # owns nothing: a worker or plain session

# safe_mktemp_dir TEMPLATE: like `mktemp -d TEMPLATE`, but aborts instead of
# returning an unusable path. `cd "" && pwd -P` succeeds in sh and silently
# resolves to the CALLER's cwd, so a bare, unchecked `mktemp -d` failure
# would flow FIX straight into `cd "$FIX" && pwd -P` and then into the EXIT
# trap's `rm -rf "$FIX"` -- deleting whatever directory the suite was
# invoked from (normally the repo checkout) instead of a throwaway (B5).
safe_mktemp_dir() {
    dir=$(mktemp -d "$1") || { printf 'mktemp failed\n' >&2; return 1; }
    [ -n "$dir" ] && [ -d "$dir" ] || { printf 'mktemp returned no directory\n' >&2; return 1; }
    dir=$(cd "$dir" && pwd -P) || { printf 'realpath of the mktemp dir failed\n' >&2; return 1; }
    [ -n "$dir" ] && [ -d "$dir" ] || { printf 'mktemp realpath is empty\n' >&2; return 1; }
    printf '%s\n' "$dir"
}
FIX=$(safe_mktemp_dir /tmp/orch-edit-guard.XXXXXX) || exit 1
H="$FIX/home"; CFG="$FIX/cfg"; S="$FIX/scratch"; T="$FIX/tmpdir"; N="$FIX/plain"
mkdir -p "$H" "$S" "$T" "$N"
trap 'chmod -R u+w "$FIX" 2>/dev/null; rm -rf "$FIX"' EXIT

# Shared fixture-write helper for the python blocks below. It exists because
# the marker these blocks seed lives at account_root/skills/..., and
# account_root is RESOLVED, not fixed: under a personal selector it is
# $HOME/.claude, whose `skills` is a symlink into this checkout. Writing there
# truncates the tracked SKILL.md. The suite unsets those selectors above, but
# a check that only holds while an env var stays unset is not a check, so the
# write itself refuses anything outside the fixture root.
export FIXTURE_ROOT="$FIX"
cat > "$FIX/fixture_marker.py" <<'HELPER'
import os


def contained(path, extra_root=None):
    """Absolute realpath of `path`, or raise if it is not disposable.

    Disposable means under FIXTURE_ROOT, or under `extra_root` when an
    isolated block passes the tempfile.mkdtemp() root it built for itself.

    It deliberately does NOT trust tempfile.gettempdir(). An earlier version
    did, and that was the bug: co-review snapshots and Claude Code worktrees
    live under /private/tmp, so whitelisting the temp root accepted a real
    tracked SKILL.md inside a real checkout -- and a verification seat then
    destroyed one through this helper. Containment has to be an argument the
    caller states, not an ambient property of where temp files happen to go.

    The .git check is the belt: no disposable fixture has a git checkout at or
    above it, and every path we must never write does.
    """
    roots = [os.path.realpath(os.environ["FIXTURE_ROOT"])]
    if extra_root:
        roots.append(os.path.realpath(extra_root))
    real = os.path.realpath(path)
    if not any(real == r or real.startswith(r + os.sep) for r in roots):
        raise AssertionError(
            "fixture write escapes every declared root: %s -> %s (roots %s)"
            % (path, real, ", ".join(roots))
        )
    probe = real
    while True:
        parent = os.path.dirname(probe)
        if os.path.exists(os.path.join(probe, ".git")):
            raise AssertionError(
                "fixture write lands inside a git checkout: %s (checkout %s)" % (real, probe)
            )
        if parent == probe:
            return real
        probe = parent


def seed_marker(scope, capability, extra_root=None):
    """Publish a capability marker under the scope's account root, or refuse.

    Refusing is the point: if account_root ever resolves outside the declared
    roots the suite must fail loudly here, not quietly overwrite a tracked
    file.

    Published by create-and-rename, for the same reason
    herdr_legacy_fixture._publish_marker is: a plain truncating open writes
    THROUGH a hardlink, because a hardlink is an inode alias rather than a
    path component and neither realpath nor O_NOFOLLOW can see one. An earlier
    version of this helper -- written to guard exactly that class -- used
    `open(target, "w")` and so carried the bug it existed to prevent.
    """
    skilld = contained(
        os.path.join(scope["account_root"], "skills", "herdr-orchestration"), extra_root)
    os.makedirs(skilld, exist_ok=True)
    contained(os.path.join(skilld, "SKILL.md"), extra_root)
    # Every operation below goes through a RETAINED directory descriptor, not
    # by path. contained() returns a realpath, but create and rename would
    # each re-traverse it, so a parent swapped in between redirects the write
    # -- O_NOFOLLOW covers only the temp leaf. Pinning the directory closes
    # that window, and it is what the production sibling already does via
    # open_state_parent's dir_fd.
    dirfd = os.open(skilld, os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0))
    try:
        tmp = "SKILL.md.tmp.%d" % os.getpid()
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0),
                     0o600, dir_fd=dirfd)
        try:
            with os.fdopen(fd, "w") as stream:
                stream.write(
                    '<!-- herdr-capabilities: {"marker_version":1,"capability":%d} -->\n'
                    % capability
                )
            os.rename(tmp, "SKILL.md", src_dir_fd=dirfd, dst_dir_fd=dirfd)
        except BaseException:
            try:
                os.unlink(tmp, dir_fd=dirfd)
            except OSError:
                pass
            raise
    finally:
        os.close(dirfd)
    return os.path.join(skilld, "SKILL.md")


HELPER

# B5 regression: recursively run this same suite, with a stubbed `mktemp`
# that always fails, from inside a disposable canary directory. Buggy code
# resolves FIX to that canary cwd (the `cd "" && pwd -P` shape above) and
# its EXIT trap then rm -rf's the canary; fixed code aborts before the trap
# is ever installed, leaving the canary and its sentinel file untouched.
b5_dir="$FIX/b5"; mkdir -p "$b5_dir/bin" "$b5_dir/canary"
printf '#!/bin/sh\nexit 1\n' > "$b5_dir/bin/mktemp"
chmod +x "$b5_dir/bin/mktemp"
: > "$b5_dir/canary/sentinel"
( cd "$b5_dir/canary" && PATH="$b5_dir/bin:$PATH" sh "$REPO_ROOT/claude/hooks/orch-edit-guard.test.sh" \
    >"$b5_dir/out" 2>"$b5_dir/err" )
b5_rc=$?
if [ "$b5_rc" != 0 ] && [ -f "$b5_dir/canary/sentinel" ]; then
    printf 'PASS  B5 a failed mktemp aborts before the EXIT trap can rm -rf the caller'"'"'s cwd\n'
    PASS=$((PASS + 1))
else
    printf 'FAIL  B5 a failed mktemp aborts before the EXIT trap can rm -rf the caller'"'"'s cwd (rc=%s sentinel=%s)\n' \
        "$b5_rc" "$([ -f "$b5_dir/canary/sentinel" ] && echo present || echo GONE)" >&2
    FAIL=$((FAIL + 1))
fi

# mkrepo DIR REMOTE: one-commit repo with ordinary and shell-metacharacter
# names, an ignored/ dir, and an untracked .todos/pending/ dir.
mkrepo() {
    git -c init.defaultBranch=main init -q "$1"
    mkdir -p "$1/dir" "$1/ignored" "$1/.todos/pending"
    printf 'tracked\n' > "$1/tracked.txt"
    printf 'brackets\n' > "$1/[id].txt"
    printf 'dollar\n' > "$1/\$name.txt"
    printf 'two\n' > "$1/f2"
    printf 'inner\n' > "$1/dir/inner.txt"
    printf 'ignored/\n' > "$1/.gitignore"
    printf 'x\n' > "$1/ignored/x"
    git -C "$1" add tracked.txt '[id].txt' '$name.txt' f2 dir/inner.txt .gitignore
    git -C "$1" -c user.name=t -c user.email=t@x commit -q -m base
    git -C "$1" remote add origin "$2"
}
R="$FIX/repo"; R2="$FIX/repo2"
mkrepo "$R" "git@example.com:org/repo.git"
mkrepo "$R2" "git@example.com:org/other.git"
mkrepo "$S/clone" "git@example.com:org/sclone.git"
mkrepo "$T/clone" "git@example.com:org/tclone.git"
ln -s "$R/tracked.txt" "$FIX/link_to_tracked"
: > "$S/note.txt"
: > "$T/note.txt"
slug_of() { python3 -c 'import sys; sys.path.insert(0, "claude/hooks"); import herdr_orch_core as c; print(c.repo_slug(sys.argv[1]))' "$1"; }
SLUG_A=$(slug_of "git@example.com:org/repo.git")
SLUG_2=$(slug_of "git@example.com:org/other.git")

# state fixture: SID_A owns SLUG_A (fence 4) AND a slug that sorts before
# it (aaa-first, fence 9) so refusals must name the target's slug, not the
# sorted-first one; SID_B owns SLUG_2; a corrupt owner file under a slug
# that sorts last; the scratch/tmp clones have no owner at all.
RD_A="$CFG/herdr-orch/$SLUG_A"; RD_2="$CFG/herdr-orch/$SLUG_2"
export HERDR_COORDINATION_ROOT="$FIX/coordination"
mkdir -p "$CFG/herdr-orch/zz-corrupt"
FENCE_A=
for _ in 1 2 3 4; do
    FENCE_A=$(env HOME="$H" CLAUDE_CONFIG_DIR="$CFG" HERDR_COORDINATION_ROOT="$HERDR_COORDINATION_ROOT" \
        python3 "$CORE" claim-owner --repo-slug "$SLUG_A" --repo-path "$R" --runtime claude \
        --session "$SID_A" --host h --pid 1 --stale-secs 0)
done
[ "$FENCE_A" = 4 ] || exit 1
env HOME="$H" CLAUDE_CONFIG_DIR="$CFG" HERDR_COORDINATION_ROOT="$HERDR_COORDINATION_ROOT" \
    python3 "$CORE" claim-owner --repo-slug "$SLUG_2" --repo-path "$R2" --runtime claude \
    --session "$SID_B" --host h --pid 1 --stale-secs 0 >/dev/null
mkdir -p "$RD_A/tasks" "$RD_2"
printf 'not json' > "$CFG/herdr-orch/zz-corrupt/owner.json"
AUDIT="$RD_A/tasks/orch-edits.jsonl"
# A copy of the hooks dir for the production-invocation bytecode check, so
# the suite never touches the checkout's own claude/hooks/.
mkdir -p "$FIX/hooks" "$FIX/skills/lib"
cp claude/hooks/*.py "$FIX/hooks/"
cp claude/skills/lib/workflow_context.py "$FIX/skills/lib/"

# payload TOOL SID ARG CWD [EVENT] -> PreToolUse JSON. ARG is file_path for
# Edit/Write and command for Bash.
payload() {
    P_TOOL="$1" P_SID="$2" P_ARG="$3" P_CWD="$4" P_EVENT="${5:-PreToolUse}" P_SCRATCH="$S" python3 - <<'PY'
import json, os
e = os.environ
if e["P_TOOL"] == "Bash":
    ti = {"command": e["P_ARG"]}
else:
    ti = {"file_path": e["P_ARG"], "content": "x"}
print(json.dumps({"session_id": e["P_SID"], "cwd": e["P_CWD"], "hook_event_name": e["P_EVENT"],
                  "tool_name": e["P_TOOL"], "tool_use_id": "toolu_" + os.urandom(4).hex(),
                  "scratchpad_dir": e["P_SCRATCH"], "permission_mode": "auto", "tool_input": ti}))
PY
}

# run PAYLOAD [NAME=VALUE ...]: hermetic env; later assignments override.
# Pass HERDR_ENV= (empty) to simulate a non-herdr session.
run() {
    payload="$1"
    shift
    if printf '%s' "$payload" | env HOME="$H" TMPDIR="$T" CLAUDE_CONFIG_DIR="$CFG" HERDR_ENV=1 \
            PYTHONDONTWRITEBYTECODE=1 "$@" "$HOOK" >"$FIX/out" 2>"$FIX/err"; then
        return 0
    else
        return $?
    fi
}

# expect LABEL allow|deny RC
expect() {
    label="$1"; want="$2"; rc="$3"
    ok=0
    if [ "$want" = allow ] && [ "$rc" = 0 ] && [ ! -s "$FIX/out" ] && [ ! -s "$FIX/err" ]; then
        ok=1
    elif [ "$want" = deny ] && [ "$rc" = 2 ] && head -n 1 "$FIX/err" | grep -q '^Blocked: orch-edit-guard' \
            && [ "$(wc -l <"$FIX/err" | tr -d ' ')" = 3 ]; then
        ok=1
    fi
    if [ "$ok" = 1 ]; then
        printf 'PASS  %s\n' "$label"; PASS=$((PASS + 1))
    else
        printf 'FAIL  %s (rc=%s out=%s err=%s)\n' "$label" "$rc" "$(head -c 200 "$FIX/out")" "$(head -n 2 "$FIX/err" | tr '\n' '|')" >&2
        FAIL=$((FAIL + 1))
    fi
}

# hook_case LABEL allow|deny TOOL ARG CWD SID [NAME=VALUE ...]
hook_case() {
    label="$1"; want="$2"; tool="$3"; arg="$4"; cwd="$5"; sid="$6"
    shift 6
    if run "$(payload "$tool" "$sid" "$arg" "$cwd")" "$@"; then rc=0; else rc=$?; fi
    expect "$label" "$want" "$rc"
}

# audit_count EVENT -> number of lines with that event in the SLUG_A log
audit_count() { if [ -f "$AUDIT" ]; then grep -c "\"event\":\"$1\"" "$AUDIT"; else echo 0; fi; }

# tree_hash DIR -> content hash of every file under DIR (read-only checks)
tree_hash() {
    python3 - "$1" <<'PY'
import hashlib, os, sys
for dp, dn, fn in os.walk(sys.argv[1]):
    for f in sorted(fn):
        p = os.path.join(dp, f)
        print(os.path.relpath(p, sys.argv[1]), hashlib.sha256(open(p, "rb").read()).hexdigest())
PY
}

# --- AC1: never denies a session that is not the owner -----------------
before=$(tree_hash "$CFG")
hook_case "AC1 no HERDR_ENV: Edit tracked passes" allow Edit "$R/tracked.txt" "$R" "$SID_A" HERDR_ENV=
hook_case "AC1 unowned session: Edit tracked passes" allow Edit "$R/tracked.txt" "$R" "$SID_C"
hook_case "AC1 unowned session: Write tracked passes" allow Write "$R/tracked.txt" "$R" "$SID_C"
hook_case "AC1 unowned session: Bash redirect passes" allow Bash "echo x > $R/tracked.txt" "$R" "$SID_C"
hook_case "AC1 malformed session id passes" allow Edit "$R/tracked.txt" "$R" "not-a-uuid"
hook_case "AC1 empty state root passes" allow Edit "$R/tracked.txt" "$R" "$SID_A" CLAUDE_CONFIG_DIR="$FIX/nocfg"
after=$(tree_hash "$CFG")
if [ -n "$before" ] && [ "$before" = "$after" ]; then
    printf 'PASS  AC1 non-owner leaves the config dir byte-identical\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC1 non-owner leaves the config dir byte-identical\n' >&2; FAIL=$((FAIL + 1))
fi
# Production invocation against the copied hooks dir: bytecode suppression
# unset, no caches present, and none may appear.
if printf '%s' "$(payload Edit "$SID_C" "$R/tracked.txt" "$R")" | env -u PYTHONDONTWRITEBYTECODE HOME="$H" TMPDIR="$T" CLAUDE_CONFIG_DIR="$CFG" HERDR_ENV=1 python3 "$FIX/hooks/orch_edit_guard.py" >/dev/null 2>&1 \
        && [ ! -d "$FIX/hooks/__pycache__" ]; then
    printf 'PASS  AC1 production invocation writes no bytecode next to the hook\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC1 production invocation writes no bytecode next to the hook\n' >&2; FAIL=$((FAIL + 1))
fi

# Import cost: outside herdr the hook loads none of its siblings, and inside
# herdr a call with no write target never loads the orchestrator core.
import_trace() {
    printf '%s' "$(payload Bash "$SID_A" "$1" "$R")" | env HOME="$H" TMPDIR="$T" CLAUDE_CONFIG_DIR="$CFG" HERDR_ENV="$2" \
        python3 -X importtime "$HOOK" 2>"$FIX/imports" >/dev/null
}
if import_trace "echo x > $R/tracked.txt" "" && ! grep -q 'herdr_\|rm_guard\|workflow_context' "$FIX/imports"; then
    printf 'PASS  AC1 no HERDR_ENV: exits before importing any sibling module\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC1 no HERDR_ENV: exits before importing any sibling module\n' >&2; FAIL=$((FAIL + 1))
fi
# importtime omits a module loaded through importlib, so look for what the core imports.
if import_trace "git status" 1 && grep -q 'rm_guard' "$FIX/imports" && ! grep -q 'agent_runtime\|herdr_coordination' "$FIX/imports"; then
    printf 'PASS  AC1 owner read-only command never loads the orchestrator core\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC1 owner read-only command never loads the orchestrator core\n' >&2; FAIL=$((FAIL + 1))
fi

cp -R "$FIX/hooks" "$FIX/hooks-broken"
printf '<<<<<<< conflict\n' > "$FIX/hooks-broken/herdr_orch_core.py"
rc=0
printf '%s' "$(payload Edit "$SID_A" "$R/tracked.txt" "$R")" | env HOME="$H" TMPDIR="$T" CLAUDE_CONFIG_DIR="$CFG" HERDR_ENV=1 \
    python3 "$FIX/hooks-broken/orch_edit_guard.py" 2>"$FIX/broken.err" >/dev/null || rc=$?
if [ "$rc" = 1 ] && grep -q 'orch_edit_guard: cannot load .*herdr_orch_core.py' "$FIX/broken.err"; then
    printf 'PASS  AC1 a core that cannot be imported is reported, not hidden\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC1 a core that cannot be imported is reported, not hidden (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi

# --- AC2: owner denied on guarded Edit/Write targets --------------------
hook_case "AC2 Edit tracked denied" deny Edit "$R/tracked.txt" "$R" "$SID_A"
printf '{"session_id":"%s","host":"h","pid":1,"heartbeat_ts":0,"fence":99}' "$SID_C" > "$RD_A/owner.json"
hook_case "AC2 stale account payload mirror does not grant ownership" allow Edit "$R/tracked.txt" "$R" "$SID_C"
hook_case "AC2 shared current owner still denies after a stale payload mirror" deny Edit "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC2 Write tracked denied" deny Write "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC2 Edit nested tracked denied" deny Edit "$R/dir/inner.txt" "$R" "$SID_A"
hook_case "AC2 Write new untracked file denied" deny Write "$R/new.txt" "$R" "$SID_A"
hook_case "AC2 Write new file in new subdir denied" deny Write "$R/newdir/deep/new.txt" "$R" "$SID_A"
hook_case "AC2 relative file_path resolves against cwd" deny Edit "tracked.txt" "$R" "$SID_A"
hook_case "AC2 direct Edit keeps literal brackets in file_path" deny Edit "[id].txt" "$R" "$SID_A"
hook_case "AC2 direct Write keeps literal dollar signs in file_path" deny Write '$name.txt' "$R" "$SID_A"
hook_case "AC2 symlink parked outside the repo still reaches the tracked file" deny Edit "$FIX/link_to_tracked" "$N" "$SID_A"
hook_case "AC2 checkout under the scratchpad is still a checkout" deny Edit "$S/clone/tracked.txt" "$S" "$SID_A"
hook_case "AC2 checkout under TMPDIR is still a checkout" deny Edit "$T/clone/tracked.txt" "$T" "$SID_A"
hook_case "AC2 deny for a repo the session owns names its slug and fence" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if grep -q -- "--repo-slug $SLUG_A --session $SID_A --fence $FENCE_A " "$FIX/err"; then
    printf 'PASS  AC2 refusal names the target repo slug and fence, not the sorted-first owned slug\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC2 refusal names the target repo slug and fence, not the sorted-first owned slug\n' >&2; FAIL=$((FAIL + 1))
fi
if grep -q -- "--repo-path $R --runtime claude" "$FIX/err"; then
    printf 'PASS  AC2 refusal binds allow-edit to the target repo and runtime\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC2 refusal binds allow-edit to the target repo and runtime\n' >&2; FAIL=$((FAIL + 1))
fi
# Short os.write must not count as a record (audit_append, spec 6.5 3a).
if HOOK="$HOOK" CFG="$CFG" RD_A="$RD_A" python3 - <<'PY'
import importlib.util, os, sys
sys.dont_write_bytecode = True
os.environ["CLAUDE_CONFIG_DIR"] = os.environ["CFG"]
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
real = os.write
os.write = lambda fd, data: real(fd, data[:2])
try:
    assert g.audit_append(os.environ["RD_A"], {"v": 1, "event": "x"}) is False
finally:
    os.write = real
assert g.audit_append(os.environ["RD_A"], {"v": 1, "event": "x"}) is True
PY
then
    printf 'PASS  AC2 audit_append treats a short write as failure\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC2 audit_append treats a short write as failure\n' >&2; FAIL=$((FAIL + 1))
fi

# --- AC3: exempt and unguarded targets ----------------------------------
hook_case "AC3 gitignored path passes" allow Write "$R/ignored/x" "$R" "$SID_A"
hook_case "AC3 new file under an ignored dir passes" allow Write "$R/ignored/new" "$R" "$SID_A"
hook_case "AC3 .todos component passes" allow Write "$R/.todos/pending/2026-09-08-x.md" "$R" "$SID_A"
hook_case "AC3 STATE_ROOT path passes" allow Write "$RD_A/tasks/PROJ-1.brief.md" "$R" "$SID_A"
hook_case "AC3 inside .git passes" allow Write "$R/.git/info/exclude" "$R" "$SID_A"
hook_case "AC3 scratchpad file outside any repo passes" allow Write "$S/note.txt" "$R" "$SID_A"
hook_case "AC3 TMPDIR file outside any repo passes" allow Write "$T/note.txt" "$R" "$SID_A"
hook_case "AC3 plain directory outside any repo passes" allow Write "$N/note.txt" "$R" "$SID_A"
hook_case "AC3 home-relative path outside any repo passes" allow Write "~/note.txt" "$R" "$SID_A"

# --- AC4: Bash write shapes ---------------------------------------------
TR="$R/tracked.txt"
hook_case "AC4 redirect > tracked denied" deny Bash "echo x > $TR" "$R" "$SID_A"
hook_case "AC4 append >> tracked denied" deny Bash "printf x >> $TR" "$R" "$SID_A"
hook_case "AC4 clobber >| tracked denied" deny Bash "echo x >| $TR" "$R" "$SID_A"
hook_case "AC4 fd redirect 2> tracked denied" deny Bash "echo x 2> $TR" "$R" "$SID_A"
hook_case "AC4 &> tracked denied" deny Bash "echo x &> $TR" "$R" "$SID_A"
hook_case "AC4 >& tracked denied (B2)" deny Bash "echo x >& $TR" "$R" "$SID_A"
hook_case "AC4 glued >&tracked denied (B2)" deny Bash "echo x >&$TR" "$R" "$SID_A"
hook_case "AC4 >>& tracked denied (B2)" deny Bash "echo x >>& $TR" "$R" "$SID_A"
hook_case "AC4 glued >tracked denied" deny Bash "echo x >$TR" "$R" "$SID_A"
hook_case "AC4 heredoc into tracked denied" deny Bash "cat <<'EOF' > $TR
body > quoted
EOF" "$R" "$SID_A"
hook_case "AC4 sed -i tracked denied" deny Bash "sed -i s/a/b/ $TR" "$R" "$SID_A"
hook_case "AC4 BSD sed -i '' tracked denied" deny Bash "sed -i '' s/a/b/ $TR" "$R" "$SID_A"
hook_case "AC4 perl -pi -e tracked denied" deny Bash "perl -pi -e s/a/b/ $TR" "$R" "$SID_A"
hook_case "AC4 tee tracked denied" deny Bash "echo x | tee $TR" "$R" "$SID_A"
hook_case "AC4 tee -a tracked denied" deny Bash "echo x | tee -a $TR" "$R" "$SID_A"
hook_case "AC4 cp onto tracked denied" deny Bash "cp $S/note.txt $TR" "$R" "$SID_A"
hook_case "AC4 cp into repo dir denied (new untracked file)" deny Bash "cp $S/note.txt $R/dir" "$R" "$SID_A"
hook_case "AC4 mv onto tracked denied" deny Bash "mv $S/note.txt $TR" "$R" "$SID_A"
hook_case "AC4 mv tracked out of the repo denied (source)" deny Bash "mv $TR $S/saved.txt" "$R" "$SID_A"
hook_case "AC4 rm of tracked denied (B4)" deny Bash "rm $TR" "$R" "$SID_A"
hook_case "AC4 rm -rf of a tracked dir denied (B4)" deny Bash "rm -rf $R/dir" "$R" "$SID_A"
hook_case "AC4 rm of tracked after a do keyword denied" deny Bash "for f in x; do rm $TR; done" "$R" "$SID_A"
hook_case "AC4 sed -i tracked after a then keyword denied" deny Bash "if true; then sed -i s/a/b/ $TR; fi" "$R" "$SID_A"
hook_case "AC4 rmdir of a tracked dir denied (B4)" deny Bash "rmdir $R/dir" "$R" "$SID_A"
hook_case "AC4 sh -c redirect denied" deny Bash "sh -c 'echo x > $TR'" "$R" "$SID_A"
hook_case "AC4 bash -ec redirect denied (combined flag cluster, B1)" deny Bash "bash -ec 'echo x > $TR'" "$R" "$SID_A"
hook_case "AC4 bash -lc redirect denied (combined flag cluster, B1)" deny Bash "bash -lc 'echo x > $TR'" "$R" "$SID_A"
hook_case "AC4 zsh -lc redirect denied (combined flag cluster, B1)" deny Bash "zsh -lc 'echo x > $TR'" "$R" "$SID_A"
hook_case "AC4 cd then relative redirect denied" deny Bash "cd $R/dir && echo x > inner.txt" "$N" "$SID_A"
hook_case "AC4 subshell cd does not persist past its ) (B3)" deny Bash "(cd $S) ; echo x > tracked.txt" "$R" "$SID_A"
hook_case "AC4 failed cd leaves the shell in place (B3)" deny Bash "cd $FIX/no-such-dir ; echo x > tracked.txt" "$R" "$SID_A"
mkdir -p "$S/existing"
hook_case "AC4 false && cd leaves the shell in place" deny Bash "false && cd $S/existing; echo x > tracked.txt" "$R" "$SID_A"
hook_case "AC4 pipeline cd does not leave its subshell" deny Bash "cd $S/existing | cat; echo x > tracked.txt" "$R" "$SID_A"
hook_case "AC4 cd -- with an operand denied (B3)" deny Bash "cd -- $R/dir && echo x > inner.txt" "$N" "$SID_A"
hook_case "AC4 cd -P with an operand denied (B3)" deny Bash "cd -P $R/dir && echo x > inner.txt" "$N" "$SID_A"
hook_case "AC4 env prefix then tee denied" deny Bash "env FOO=1 tee $TR" "$R" "$SID_A"
hook_case "AC4 redirect after a scratch heredoc denied" deny Bash "cat <<'EOF' > $S/n.txt
body
EOF
echo x > $TR" "$R" "$SID_A"
hook_case "AC4 cp dest not masked by a trailing redirect" deny Bash "cp $S/note.txt $TR > $S/log" "$R" "$SID_A"
: > "$S/in"
hook_case "AC4 cp dest not masked by a trailing input redirect" deny Bash "cp $S/note.txt $TR < $S/in" "$R" "$SID_A"
hook_case "AC4 cp dest not masked by a descriptor input dup" deny Bash "cp $S/note.txt $TR <&0" "$R" "$SID_A"
hook_case "AC4 filename ending in a digit before > keeps its digit (sed -i f2)" deny Bash "sed -i s/a/b/ $R/f2> $S/log" "$R" "$SID_A"
hook_case "AC4 1>tracked denied" deny Bash "echo x 1>$TR" "$R" "$SID_A"
hook_case "AC4 cp dest not masked by a numbered heredoc (0<<EOF)" deny Bash "cp $S/note.txt $TR 0<<EOF
body
EOF" "$S" "$SID_A"
hook_case "AC4 mv of the whole checkout denied (work tree root is guarded)" deny Bash "mv $R $S/moved" "$S" "$SID_A"
hook_case "AC4 git status passes" allow Bash "git status" "$R" "$SID_A"
hook_case "AC4 plain echo passes" allow Bash "echo x" "$R" "$SID_A"
hook_case "AC4 sed without -i passes" allow Bash "sed s/a/b/ $TR" "$R" "$SID_A"
hook_case "AC4 input redirect passes" allow Bash "cat < $TR" "$R" "$SID_A"
hook_case "AC4 /dev/null passes" allow Bash "echo x > /dev/null" "$R" "$SID_A"
hook_case "AC4 >&2 dup passes" allow Bash "echo x >&2" "$R" "$SID_A"
hook_case "AC4 2>&1 dup passes" allow Bash "cmd 2>&1" "$R" "$SID_A"
hook_case "AC4 quoted > is data" allow Bash "echo \">\" $TR" "$R" "$SID_A"
hook_case "AC4 quoted << is data" allow Bash "echo \"<<EOF\" > $S/n.txt" "$R" "$SID_A"
hook_case "AC4 redirect to the scratchpad passes" allow Bash "echo x > $S/n.txt" "$R" "$SID_A"
hook_case "AC4 redirect to .todos passes" allow Bash "echo x > .todos/n" "$R" "$SID_A"
hook_case "AC4 unexpanded variable target passes" allow Bash "echo x > \"\$F\"" "$R" "$SID_A"
hook_case "AC4 redirect into an ignored dir passes" allow Bash "echo x > $R/ignored/n" "$R" "$SID_A"
hook_case "AC4 cp tracked out to the scratchpad passes" allow Bash "cp $TR $S/copy.txt" "$R" "$SID_A"
hook_case "AC4 heredoc body with > and a tracked redirect line passes" allow Bash "cat <<'EOF' > $S/n.txt
> quoted
echo x > $TR
EOF" "$R" "$SID_A"
hook_case "AC4 comment after # is not a redirect" allow Bash "echo x # > $TR" "$R" "$SID_A"
hook_case "AC4 read-write <> is not a write target (spec 6.4)" allow Bash "cmd <> $TR" "$R" "$SID_A"
hook_case "AC4 here-string then scratch redirect passes" allow Bash "cmd <<< word > $S/o" "$R" "$SID_A"
hook_case "AC4 input from tracked, output to scratch passes" allow Bash "cat < $TR > $S/o" "$R" "$SID_A"
hook_case "AC4 3>&1 dup passes" allow Bash "cmd 3>&1" "$R" "$SID_A"
many=$(i=1; while [ "$i" -le 24 ]; do printf 'echo x > %s/f%s; ' "$S" "$i"; i=$((i + 1)); done; printf 'echo x > %s' "$TR")
# More than TARGET_CAP distinct canonical targets is an overflow the guard
# cannot fully scan. Nothing is silently dropped: a privileged session fails
# CLOSED (a tracked target could hide past the cap), a plain worker is allowed.
hook_case "AC4 25 distinct targets: a launcher fails closed (overflow)" deny Bash "$many" "$R" "$SID_A"
hook_case "AC4 25 distinct targets: a plain worker is allowed (overflow)" allow Bash "$many" "$R" "$SID_C"
# Alias spellings of one destination collapse to ONE canonical target, so they
# cannot consume the cap and hide a later tracked redirect (co-review r5).
aliases=$(i=1; while [ "$i" -le 20 ]; do d=/dev; j=1; while [ "$j" -le "$i" ]; do d="$d/."; j=$((j + 1)); done; printf 'echo x > %s/null; ' "$d"; i=$((i + 1)); done; printf 'echo x > %s' "$TR")
hook_case "AC4 20 alias spellings of /dev/null do not hide a tracked redirect" deny Bash "$aliases" "$R" "$SID_A"
# One relative redirect after many successful `cd`s expands across the retained
# cwd candidates; the resulting >20 distinct targets is an overflow, so a
# launcher fails closed rather than having the real target dropped (co-review r4).
i=1; while [ "$i" -le 41 ]; do mkdir -p "$S/cdd$i"; i=$((i + 1)); done
cdchain=$(i=1; while [ "$i" -le 41 ]; do printf 'cd %s/cdd%s && ' "$S" "$i"; i=$((i + 1)); done; printf 'echo x > tracked.txt')
hook_case "AC4 one redirect after 41 cd's is not un-guarded by the cap (fails closed)" deny Bash "$cdchain" "$R" "$SID_A"

# --- AC4 cycle-3 regressions (co-review c3 B-1) -------------------------
hook_case "AC4 arithmetic << before a write is not a heredoc, paren form (B-1)" deny Bash "n=\$((1 << 8))
echo x > $TR" "$R" "$SID_A"
hook_case "AC4 arithmetic << before a write is not a heredoc, bracket form (B-1)" deny Bash "n=\$[1 << 8]
echo x > $TR" "$R" "$SID_A"

# --- AC4 cycle-3 regressions (co-review c3 B-2) -------------------------
hook_case "AC4 pushd then relative redirect denied (B-2)" deny Bash "pushd $R/dir && echo x > inner.txt" "$N" "$SID_A"
hook_case "AC4 popd cwd change of unknown direction denied (B-2)" deny Bash "pushd $R && popd && echo x > tracked.txt" "$N" "$SID_A"

# --- H1/H2: launcher-fence escapes closed (spec A2) ----------------------
# H1a: a `..` tail under .todos must not keep the .todos exemption -- its
# true destination is the tracked file, which stays guarded.
hook_case "H1 .todos/../ escape to a tracked file denied" deny Bash "echo x > $R/.todos/pending/../../tracked.txt" "$R" "$SID_A"
# H1b: a symlink inside .todos pointing at the repo root, then a relative
# write, resolves out of .todos to a tracked file -> guarded.
ln -s "$R" "$R/.todos/pending/rootlink"
hook_case "H1 symlink inside .todos escaping to a tracked file denied" deny Edit "$R/.todos/pending/rootlink/tracked.txt" "$R" "$SID_A"
# H1c (the decisive A1 case): a symlink INSIDE .todos, followed by `..`, whose
# true destination is a tracked file. A normpath-first resolver collapses
# `link/..` lexically and keeps the .todos exemption (wrong allow); realpath
# from the raw token resolves the symlink first and escapes .todos.
mkdir -p "$R/sub"; printf 'child\n' > "$R/sub/tracked-sub.txt"
git -C "$R" add sub/tracked-sub.txt
git -C "$R" -c user.name=t -c user.email=t@x commit -q -m sub
ln -s "$R/sub" "$R/.todos/pending/sublink"
hook_case "H1 symlink-then-.. inside .todos escaping to a tracked file denied" deny Edit "$R/.todos/pending/sublink/../sub/tracked-sub.txt" "$R" "$SID_A"
# H1d/H1e: the extraction-site probes (sed -i existence filter, cd -P) must not
# use lexical resolution either -- a symlink-then-.. operand whose lexical
# spelling is nonexistent must still be guarded via its real target. sublink ->
# $R/sub, so sublink/../sub/tracked-sub.txt realpaths to $R/sub/tracked-sub.txt.
hook_case "H1 sed -i through a symlink-then-.. is guarded (real target exists)" deny Bash "sed -i s/a/b/ $R/.todos/pending/sublink/../sub/tracked-sub.txt" "$R" "$SID_A"
# cd -P physically resolves the symlink; a relative write then lands on the
# real tracked file, not the exempt lexical .todos path.
hook_case "H1 cd -P through a symlink-then-.. is guarded" deny Bash "cd -P $R/.todos/pending/sublink/.. && echo x > sub/tracked-sub.txt" "$N" "$SID_A"
# A failed `cd -P` (its physical target does not exist) leaves the shell in the
# ORIGINAL cwd, so that cwd must stay a guard candidate. Here the lexical target
# ($S, outside any repo) is a real dir but the physical target is nonexistent
# (dangling symlink), and the shell stays in the repo cwd $R; the write to
# tracked.txt is guarded only from $R (co-review r2 finding #1).
ln -s "$FIX/nonexistent-physical-xyz" "$R/dl"
hook_case "H1 failed cd -P keeps the original repo cwd guarded" deny Bash "cd -P $R/dl/../../scratch && echo x > tracked.txt" "$R" "$SID_A"
# A `cd` through a non-directory intermediate component fails (both the lexical
# and physical spellings collapse to $S, but the shell cannot traverse the file
# $S/note.txt), leaving the shell in the repo cwd $R (co-review r3).
hook_case "H1 cd through a non-dir intermediate keeps the repo cwd guarded" deny Bash "cd -P $S/note.txt/.. ; echo x > tracked.txt" "$R" "$SID_A"
# A pipeline-ending `cd` runs in a subshell; the parent shell keeps its cwd, so
# the following write is still guarded from the repo cwd (co-review r3).
hook_case "H1 pipeline-ending cd does not move the parent cwd" deny Bash "true | cd $S/existing ; echo x > tracked.txt" "$R" "$SID_A"
# A genuine .todos write is still exempt.
hook_case "H1 genuine .todos write still passes" allow Write "$R/.todos/pending/2026-09-12-real.md" "$R" "$SID_A"
# H2: a NUL byte in a target must not crash classify() into the top-level
# fail-open handler and un-guard a real tracked target in the same command.
H2_R="$R" H2_SID="$SID_A" python3 - > "$FIX/h2.json" <<'PY'
import json, os
e = os.environ
cmd = "tee " + e["H2_R"] + "/tracked.txt " + e["H2_R"] + "/a\x00b.txt"
print(json.dumps({"session_id": e["H2_SID"], "cwd": e["H2_R"], "hook_event_name": "PreToolUse",
                  "tool_name": "Bash", "tool_use_id": "toolu_h2",
                  "tool_input": {"command": cmd}}))
PY
if run "$(cat "$FIX/h2.json")"; then rc=0; else rc=$?; fi
expect "H2 NUL target does not fail open; the real tracked target still denies" deny "$rc"
# H3 (co-review r7): every parser on the privileged decision path is total.
# A sentinel-shaped lookalike token with thousands of digits used to be
# int()-converted (ValueError -> fail open); it is now just an unknown token.
digits=$(python3 -c 'print("1" * 5000)')
hook_case "H3 5000-digit sentinel lookalike does not fail open; tracked redirect denies" deny Bash "echo __ORCH_REDIR_${digits}__; echo x > $TR" "$R" "$SID_A"
# A non-UTF-8 pathspec makes git echo raw bytes; a strict decode raised
# UnicodeDecodeError past every caller. surrogateescape keeps the other
# (tracked) target guarded.
H3_R="$R" H3_SID="$SID_A" python3 - > "$FIX/h3.json" <<'PY'
import json, os
e = os.environ
cmd = "tee " + e["H3_R"] + "/tracked.txt " + e["H3_R"] + "/bad\udcff"
print(json.dumps({"session_id": e["H3_SID"], "cwd": e["H3_R"], "hook_event_name": "PreToolUse",
                  "tool_name": "Bash", "tool_use_id": "toolu_h3",
                  "tool_input": {"command": cmd}}))
PY
if run "$(cat "$FIX/h3.json")"; then rc=0; else rc=$?; fi
expect "H3 non-UTF-8 sibling target does not fail open; tracked target denies" deny "$rc"
# canonical_target must swallow a RecursionError from an older recursive
# realpath (long symlink chain) and skip only that target.
if HOOK="$HOOK" python3 - <<'PY'
import importlib.util, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
real = os.path.realpath
def boom(p): raise RecursionError("maximum recursion depth exceeded")
os.path.realpath = boom
try:
    assert g.canonical_target("/x/y", "/", "/home") is None
finally:
    os.path.realpath = real
assert g.canonical_target("/tmp", "/", "/home") is not None
PY
then printf 'PASS  H3 canonical_target swallows RecursionError and skips only that target\n'; PASS=$((PASS + 1))
else printf 'FAIL  H3 canonical_target swallows RecursionError and skips only that target\n' >&2; FAIL=$((FAIL + 1)); fi

# --- G: git work-tree writes are writes ---------------------------------
hook_case "G git commit in the repo denied" deny Bash "git commit -m x" "$R" "$SID_A"
hook_case "G git -C repo merge denied" deny Bash "git -C $R merge main" "$N" "$SID_A"
hook_case "G cd then git cherry-pick denied" deny Bash "cd $R && git cherry-pick abc123" "$N" "$SID_A"
hook_case "G --work-tree reset --hard denied" deny Bash "git --work-tree=$R --git-dir=$R/.git reset --hard" "$N" "$SID_A"
hook_case "G git push allowed" allow Bash "git push origin main" "$R" "$SID_A"
hook_case "G git worktree remove allowed" allow Bash "git worktree remove $S/wt" "$R" "$SID_A"
hook_case "G git stash list allowed" allow Bash "git stash list" "$R" "$SID_A"
hook_case "G git log allowed" allow Bash "git log --oneline -3" "$R" "$SID_A"
hook_case "G git -C repo pull --ff-only denied" deny Bash "git -C $R pull --ff-only" "$N" "$SID_A"
hook_case "G owner python3 core sync-main allowed" allow Bash "python3 $HOME/.claude/hooks/herdr_orch_core.py sync-main --repo-slug s --repo-path $R --branch main" "$R" "$SID_A"
hook_case "G git commit outside any work tree allowed" allow Bash "git commit -m x" "$N" "$SID_A"
hook_case "G git -C variable target denied (fail closed)" deny Bash 'git -C "$W" commit -m x' "$N" "$SID_A"
hook_case "G git commit from .todos cwd denied" deny Bash "git commit -m x" "$R/.todos" "$SID_A"
hook_case "G git -C .todos reset --hard denied" deny Bash "git -C $R/.todos reset --hard" "$N" "$SID_A"
hook_case "G git reset --hard from gitignored cwd denied" deny Bash "git reset --hard" "$R/ignored" "$SID_A"
hook_case "G git -C gitignored dir commit denied" deny Bash "git -C $R/ignored commit -m x" "$N" "$SID_A"
hook_case "G cd .todos then git commit denied" deny Bash "cd $R/.todos && git commit -m x" "$N" "$SID_A"
hook_case "G plain session git commit allowed" allow Bash "git commit -m x" "$R" "$SID_C"

# --- M: every SKILL.md writer verb, in the repo and under -C -------------
hook_case "M git -C repo commit denied" deny Bash "git -C $R commit -m x" "$N" "$SID_A"
hook_case "M git merge in the repo denied" deny Bash "git merge main" "$R" "$SID_A"
hook_case "M git cherry-pick in the repo denied" deny Bash "git cherry-pick abc123" "$R" "$SID_A"
hook_case "M git -C repo cherry-pick denied" deny Bash "git -C $R cherry-pick abc123" "$N" "$SID_A"
hook_case "M git reset in the repo denied" deny Bash "git reset --hard" "$R" "$SID_A"
hook_case "M git -C repo reset denied" deny Bash "git -C $R reset --hard" "$N" "$SID_A"
hook_case "M git rebase in the repo denied" deny Bash "git rebase main" "$R" "$SID_A"
hook_case "M git -C repo rebase denied" deny Bash "git -C $R rebase main" "$N" "$SID_A"
hook_case "M git revert in the repo denied" deny Bash "git revert HEAD" "$R" "$SID_A"
hook_case "M git -C repo revert denied" deny Bash "git -C $R revert HEAD" "$N" "$SID_A"
hook_case "M git am in the repo denied" deny Bash "git am x.patch" "$R" "$SID_A"
hook_case "M git -C repo am denied" deny Bash "git -C $R am x.patch" "$N" "$SID_A"
hook_case "M git stash in the repo denied" deny Bash "git stash" "$R" "$SID_A"
hook_case "M git -C repo stash denied" deny Bash "git -C $R stash" "$N" "$SID_A"
hook_case "M git checkout -- path in the repo denied" deny Bash "git checkout -- tracked.txt" "$R" "$SID_A"
hook_case "M git -C repo checkout -- path denied" deny Bash "git -C $R checkout -- tracked.txt" "$N" "$SID_A"
hook_case "M git restore in the repo denied" deny Bash "git restore tracked.txt" "$R" "$SID_A"
hook_case "M git -C repo restore denied" deny Bash "git -C $R restore tracked.txt" "$N" "$SID_A"

# --- U/A: unresolved git targets fail closed ------------------------------
hook_case "U incident: assigned variable -C merge denied" deny Bash 'W='"$R"'; git -C $W rev-parse HEAD; git -C $W merge --no-ff -m "eol: Merge A into B" main' "$N" "$SID_A"
U2_CMD='R='"$R"'
m() {
    wt=$R/$1
    git -C $wt merge --no-ff -m "$3" $2 2>&1 | tail -5
}
m . main "msg"'
hook_case "U incident: shell function -C merge denied" deny Bash "$U2_CMD" "$N" "$SID_A"
hook_case "U cd to a variable then git merge denied" deny Bash 'W='"$R"'; cd $W && git merge main' "$N" "$SID_A"
hook_case "U -C command substitution commit denied" deny Bash 'git -C "$(git rev-parse --show-toplevel)" commit -m x' "$N" "$SID_A"
hook_case "U --work-tree variable reset denied" deny Bash 'git --work-tree=$X --git-dir=$X/.git reset --hard' "$N" "$SID_A"
hook_case "U -C glob commit denied" deny Bash "git -C $FIX/rep* commit -m x" "$N" "$SID_A"
hook_case "U sh -c variable -C merge denied" deny Bash "sh -c 'git -C \$W merge main'" "$N" "$SID_A"
hook_case "U unquoted substitution -C merge denied" deny Bash 'git -C $(git rev-parse --show-toplevel) merge main' "$N" "$SID_A"
hook_case "U assigned substitution then -C merge denied" deny Bash 'W=$(git rev-parse --show-toplevel); git -C $W merge main' "$N" "$SID_A"
hook_case "U newline-separated substitution -C merge denied" deny Bash 'W=$(git rev-parse --show-toplevel)
git -C $W merge main' "$N" "$SID_A"
hook_case "U attached -C variable merge denied" deny Bash 'git -C"$W" merge main' "$N" "$SID_A"
hook_case "U unquoted substitution --work-tree reset denied" deny Bash 'git --work-tree=$(pwd) --git-dir=$(pwd)/.git reset --hard' "$N" "$SID_A"
hook_case "A unquoted substitution -C status allowed" allow Bash 'git -C $(git rev-parse --show-toplevel) status' "$N" "$SID_A"
hook_case "A unquoted substitution -C log allowed" allow Bash 'git -C $(pwd) log -1' "$N" "$SID_A"
hook_case "A git -C variable status allowed" allow Bash 'git -C $W status' "$N" "$SID_A"
hook_case "A git -C variable merge --abort denied (not a plain writer)" deny Bash 'git -C $W merge --abort' "$N" "$SID_A"
hook_case "A git merge --abort in the repo allowed" allow Bash "git merge --abort" "$R" "$SID_A"
hook_case "A git -C repo merge --abort allowed" allow Bash "git -C $R merge --abort" "$N" "$SID_A"
hook_case "A plain session variable -C merge allowed" allow Bash 'git -C $W merge main' "$N" "$SID_C"
hook_case "A cd to a variable inside a closed subshell does not carry" allow Bash '(cd $W && git status); git merge main' "$N" "$SID_A"

# --- AC5/AC6: marker and budget ----------------------------------------
# marker DIR SID FENCE DELTA_SECS MAX [MARKER_ID]: a fixture marker.
marker() {
    M_DIR="$1" M_SID="$2" M_FENCE="$3" M_DELTA="$4" M_MAX="$5" M_ID="${6:-0123456789abcdef}" python3 - <<'PY'
import json, os, time
e = os.environ
rec = {"v": 1, "marker_id": e["M_ID"], "session_id": e["M_SID"], "fence": int(e["M_FENCE"]),
       "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "minutes": 5,
       "max_edits": int(e["M_MAX"]), "expires_epoch": time.time() + float(e["M_DELTA"]),
       "expires": "2026-09-08T00:00:00Z", "note": "test"}
open(os.path.join(e["M_DIR"], "orch-edit-allow.json"), "w").write(json.dumps(rec))
PY
}
reset_log() { rm -rf "$RD_A/tasks"; mkdir -p "$RD_A/tasks"; : > "$AUDIT"; }
second_line_has() {   # LABEL SUBSTRING: second stderr line of the last run
    if sed -n 2p "$FIX/err" | grep -qF -- "$2"; then
        printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf 'FAIL  %s: %s\n' "$1" "$(sed -n 2p "$FIX/err")" >&2; FAIL=$((FAIL + 1))
    fi
}

U1_CMD='W='"$R"'; git -C $W rev-parse HEAD; git -C $W merge --no-ff -m "eol: Merge A into B" main'
reset_log
if run "$(payload Bash "$SID_A" "$U1_CMD" "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-denied)" = 1 ] \
        && [ "$(wc -l <"$AUDIT" | tr -d ' ')" = 1 ] \
        && grep -qF '"why":"unresolved"' "$AUDIT" && grep -qF '"reason":"unresolved"' "$AUDIT" \
        && grep -qF '"repo":""' "$AUDIT" && grep -qF '"path":"$W"' "$AUDIT" \
        && grep -qF "\"session_id\":\"$SID_A\"" "$AUDIT" && grep -qF '"tool_use_id":"toolu_' "$AUDIT"; then
    printf 'PASS  U unresolved denial is logged once with why unresolved\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U unresolved denial is logged once with why unresolved (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi

reset_log
if run "$(payload Bash "$SID_A" 'git -C $(git rev-parse --show-toplevel) merge main' "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-denied)" = 1 ] \
        && [ "$(wc -l <"$AUDIT" | tr -d ' ')" = 1 ] && grep -qF '"why":"unresolved"' "$AUDIT"; then
    printf 'PASS  U unquoted substitution -C denial is logged once\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U unquoted substitution -C denial is logged once (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi
reset_log
if run "$(payload Bash "$SID_A" 'W=$(pwd); git -C $W merge main' "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-denied)" = 1 ] \
        && [ "$(wc -l <"$AUDIT" | tr -d ' ')" = 1 ] && grep -qF '"why":"unresolved"' "$AUDIT"; then
    printf 'PASS  U assigned substitution -C denial is logged once\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U assigned substitution -C denial is logged once (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi
reset_log
if run "$(payload Bash "$SID_A" 'W=$(pwd)
git -C $W merge main' "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-denied)" = 1 ] \
        && [ "$(wc -l <"$AUDIT" | tr -d ' ')" = 1 ] && grep -qF '"why":"unresolved"' "$AUDIT"; then
    printf 'PASS  U newline-separated substitution -C denial is logged once\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U newline-separated substitution -C denial is logged once (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi
reset_log
if run "$(payload Bash "$SID_A" 'git -C"$W" merge main' "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-denied)" = 1 ] \
        && [ "$(wc -l <"$AUDIT" | tr -d ' ')" = 1 ] && grep -qF '"why":"unresolved"' "$AUDIT"; then
    printf 'PASS  U attached -C variable denial is logged once\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U attached -C variable denial is logged once (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi
reset_log
if run "$(payload Bash "$SID_A" 'git --work-tree=$(pwd) reset --hard' "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-denied)" = 1 ] \
        && [ "$(wc -l <"$AUDIT" | tr -d ' ')" = 1 ] && grep -qF '"why":"unresolved"' "$AUDIT"; then
    printf 'PASS  U unquoted substitution --work-tree denial is logged once\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U unquoted substitution --work-tree denial is logged once (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi

# audit_deny LABEL CMD CWD: the hook denies CMD and writes exactly one denied record.
audit_deny() {
    reset_log
    if run "$(payload Bash "$SID_A" "$2" "$3")"; then rc=0; else rc=$?; fi
    if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-denied)" = 1 ] \
            && [ "$(wc -l <"$AUDIT" | tr -d ' ')" = 1 ]; then
        printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf 'FAIL  %s (rc=%s)\n' "$1" "$rc" >&2; FAIL=$((FAIL + 1))
    fi
}
audit_deny "U substitution after cd to the repo: merge denied" "cd $R && out=\$(git merge main 2>&1)" "$N"
audit_deny "U substitution after cd to the repo: reset denied" "cd $R && result=\$(git reset --hard HEAD)" "$N"
audit_deny "U substitution after cd to the repo: redirect denied" "cd $R && x=\$(echo hi > tracked.txt)" "$N"
audit_deny "U substitution after cd to a variable: merge denied" 'cd $W && out=$(git merge main)' "$N"
audit_deny "U backtick after cd to the repo: reset denied" "cd $R && out=\`git reset --hard\`" "$N"
audit_deny "U backtick with arguments as -C target denied" "git -C \`printf %s $R\` reset --hard" "$N"
audit_deny "U backtick command as -C target denied" 'git -C `git rev-parse --show-toplevel` merge main' "$N"
audit_deny "U env -u wrapper hides variable -C reset" 'env -u X git -C "$W" reset --hard' "$N"
audit_deny "U command -p wrapper hides variable -C reset" 'command -p git -C "$W" reset --hard' "$N"
audit_deny "U env -u wrapper hides literal -C reset" "env -u HERDR_ENV git -C $R reset --hard" "$N"
audit_deny "U command -p wrapper hides literal -C reset" "command -p git -C $R reset --hard" "$N"
audit_deny "U env -C wrapper dir hides relative merge" "env -C \$W git merge main" "$N"
audit_deny "U quoted capture variable -C reset denied" 'out="$(git -C "$W" reset --hard)"' "$N"
audit_deny "U quoted capture literal -C reset denied" "out=\"\$(git -C $R reset --hard)\"" "$N"
audit_deny "U quoted backtick capture literal -C reset denied" "out=\"\`git -C $R reset --hard\`\"" "$N"
hook_case "A git -C variable clean -nd denied (no dry-run exemption)" deny Bash 'git -C "$W" clean -nd' "$N" "$SID_A"
hook_case "A git -C variable clean --dry-run denied (no dry-run exemption)" deny Bash 'git -C "$W" clean --dry-run -d' "$N" "$SID_A"
hook_case "A git -C variable clean -fd denied" deny Bash 'git -C "$W" clean -fd' "$N" "$SID_A"
hook_case "A env -u wrapper git -C literal status allowed" allow Bash "env -u HERDR_ENV git -C $R status" "$N" "$SID_A"
hook_case "A director substitution without a writer allowed" allow Bash "cd $R && out=\$(git log -1 --format=%H)" "$N" "$SID_A"
hook_case "A director push of a sha to a branch allowed" allow Bash "git -C $R push origin abc123:refs/heads/br" "$N" "$SID_A"
hook_case "A director gh and core verbs allowed" allow Bash "gh pr view 1 --json state; python3 $HOME/.claude/hooks/herdr_orch_core.py status" "$N" "$SID_A"
hook_case "A plain session wrapper variable -C reset allowed" allow Bash 'env -u X git -C "$W" reset --hard' "$N" "$SID_C"

# --- allowlist: only a plain literal `git [-C path] writer args` passes ----
hook_case "AL B1 clean -fd -en (exclude n) denied" deny Bash 'git -C "$W" clean -fd -en' "$N" "$SID_A"
hook_case "AL B1 clean -fdxenode_modules denied" deny Bash 'git -C "$W" clean -fdxenode_modules' "$N" "$SID_A"
hook_case "AL B1 apply --apply --check denied" deny Bash 'git -C "$W" apply --apply --check p.patch' "$N" "$SID_A"
hook_case "AL B1 apply --check --apply denied" deny Bash 'git -C "$W" apply --check --apply p.patch' "$N" "$SID_A"
hook_case "AL B1 clean --dry-run --no-dry-run denied" deny Bash 'git -C "$W" clean -d --dry-run --no-dry-run -f' "$N" "$SID_A"
hook_case "AL B1 apply --stat denied" deny Bash 'git -C "$W" apply --stat p.patch' "$N" "$SID_A"
audit_deny "AL A1 env -iu bundled option hides writer" 'env -iu FOO git -C "$W" commit -m x' "$N"
audit_deny "AL A1 sudo -nu bundled option hides writer" "sudo -nu root git -C $R commit -m x" "$N"
audit_deny "AL A1 sudo --user long option hides writer" "sudo --user root git -C $R commit -m x" "$N"
audit_deny "AL A1 env -S attached string hides writer" "env -S'git -C $R commit -m x'" "$N"
audit_deny "AL A1 env --split-string hides writer" "env --split-string='git -C $R commit -m x'" "$N"
audit_deny "AL A1 xargs long option hides writer" "xargs --max-args 1 git -C $R commit" "$N"
audit_deny "AL A1 timeout hides literal writer" "timeout 5 git -C $R commit -m x" "$N"
audit_deny "AL A1 stdbuf hides literal writer" "stdbuf -o0 git -C $R commit -m x" "$N"
audit_deny "AL A1 time hides literal writer" "time git -C $R commit -m x" "$N"
audit_deny "AL A1 nohup hides literal writer" "nohup git -C $R commit -m x" "$N"
audit_deny "AL A1 exec hides literal writer" "exec git -C $R commit -m x" "$N"
audit_deny "AL A1 builtin hides literal writer" "builtin git -C $R commit -m x" "$N"
audit_deny "AL A1 bash -c hides literal writer" "bash -c 'git -C $R commit -m x'" "$N"
audit_deny "AL A1 eval hides literal writer" "eval 'git -C $R commit -m x'" "$N"
audit_deny "AL A1 xargs hides literal writer" "echo x | xargs git -C $R commit -m" "$N"
audit_deny "AL A1 find -exec hides literal writer" "find . -exec git -C $R commit -m x {} +" "$N"
audit_deny "AL A2 env -C moves sed -i" "env -C $R sed -i.bak s/a/b/ tracked.txt" "$N"
audit_deny "AL A2 env -iC moves tee" "env -iC $R tee tracked.txt" "$N"
audit_deny "AL A2 env -C moves git commit" "env -C $R git commit -m x" "$N"
audit_deny "AL A3 variable option word before verb" 'git $OPTS commit -m x' "$N"
audit_deny "AL A3 variable verb word" "git -C $R \$VERB -m x" "$N"
audit_deny "AL A3 variable git command word" "\$GIT -C $R commit -m x" "$N"
audit_deny "AL A3 variable command with default" "\${GIT:-git} -C $R commit -m x" "$N"
audit_deny "AL A3 assigned command word" "g=git; \$g -C $R commit -m x" "$N"
audit_deny "AL A3 substitution option word" 'git $(echo -C) $W commit -m x' "$N"
audit_deny "AL A3 variable verb alone" 'git $VERB' "$N"
audit_deny "AL A4 unquoted heredoc substitution" 'cat <<EOF
$(git -C $W commit -m x)
EOF' "$N"
audit_deny "AL A4 heredoc around a literal writer" "cat <<EOF
git -C $R commit -m x
EOF" "$N"
audit_deny "AL function definition around a literal writer" "f() { git -C $R commit -m x; }; f" "$N"
audit_deny "AL function keyword around a literal writer" "function f { git -C $R commit -m x; }; f" "$N"
audit_deny "AL seam line continuation after variable -C hides merge" "git -C \"\$W\" \\
  merge --no-ff -m x main" "$N"
audit_deny "AL seam line continuation before -C hides commit" "git \\
  -C $R commit -m x" "$N"
audit_deny "AL seam line continuation before verb hides reset" "git -C $R \\
  reset --hard" "$N"
audit_deny "AL seam line continuation inside a word hides verb" "git -C $R com\\
mit -m x" "$N"
audit_deny "AL seam GIT_WORK_TREE prefix with a variable" 'GIT_DIR=$W/.git GIT_WORK_TREE=$W git reset --hard' "$N"
audit_deny "AL seam GIT_WORK_TREE export with a variable" 'export GIT_DIR=$W/.git GIT_WORK_TREE=$W; git reset --hard' "$N"
audit_deny "AL seam GIT_WORK_TREE literal prefix targets the repo" "GIT_DIR=$R/.git GIT_WORK_TREE=$R git reset --hard" "$N"
audit_deny "AL seam GIT_WORK_TREE declare -x with a variable" 'declare -x GIT_WORK_TREE=$W; git commit -m x' "$N"
audit_deny "AL seam GIT_DIR prefix with a variable and -C literal" "GIT_DIR=\$W/.git git -C $R commit -m x" "$N"
audit_deny "AL seam GIT_WORK_TREE inside sh -c after an export" "export GIT_WORK_TREE=$R; sh -c 'git reset --hard'" "$N"
audit_deny "AL seam --config-env value hides the verb" "git --config-env user.name=HOME -C $R commit -m x" "$N"
audit_deny "AL seam --attr-source value hides the verb" "git --attr-source HEAD -C $R commit -m x" "$N"
audit_deny "AL seam -c alias hides the verb" "git -c alias.c=commit -C $R c -m x" "$N"
audit_deny "AL seam -c alias with a writer verb" "git -c alias.reset=commit -C $R reset -m x" "$N"
audit_deny "AL seam unknown global option --exec-path=" "git --exec-path=/x -C $R commit -m x" "$N"
audit_deny "AL seam find -exec sh -c hides writer" "find . -name x -exec sh -c 'git -C $R commit -m x' {} \\;" "$N"
audit_deny "AL seam find -execdir with a variable git hides writer" 'find . -execdir $G commit -m x {} \;' "$N"
audit_deny "AL seam find -ok hides writer" "find . -ok git -C $R commit -m x {} \\;" "$N"
audit_deny "AL seam parallel quoted command hides writer" "parallel 'git -C $R commit -m x' ::: a" "$N"
audit_deny "AL seam su -c hides writer" "su -c 'git -C $R commit -m x'" "$N"
audit_deny "AL seam flock -c hides writer" "flock /tmp/l -c 'git -C $R commit -m x'" "$N"
audit_deny "AL seam ssh quoted command hides writer" "ssh host 'git -C $R commit -m x'" "$N"
audit_deny "AL seam quoted command with a leading path git" "script -c '/usr/bin/git -C $R reset --hard' /dev/null" "$N"
audit_deny "AL seam quoted multi-line command hides writer" "tmux send-keys 'cd x
git commit -m y'" "$N"
hook_case "AL seam line continuation read-only status allowed" allow Bash "git -C $R \\
  status" "$N" "$SID_A"
hook_case "AL seam GIT_DIR prefix read-only status allowed" allow Bash 'GIT_DIR=$W/.git git status' "$N" "$SID_A"
hook_case "AL seam known bare option read-only allowed" allow Bash 'git --no-pager -C "$W" log -1' "$N" "$SID_A"
hook_case "AL seam unknown option read-only allowed" allow Bash 'git --exec-path status' "$N" "$SID_A"
hook_case "AL seam ssh without a git command allowed" allow Bash "ssh host 'ls -la'" "$N" "$SID_A"
hook_case "AL seam find -exec without git allowed" allow Bash "find . -name x -exec grep -l commit {} \\;" "$N" "$SID_A"
hook_case "AL seam gh body not starting with git allowed" allow Bash 'gh pr create --title "fix git commit" --body "see git merge notes"' "$N" "$SID_A"
audit_deny "AL seam --super-prefix value hides the verb" "git --super-prefix x/ -C $R commit -m x" "$N"
audit_deny "AL seam GIT_WORK_TREE with --git-dir flag and a variable" 'GIT_WORK_TREE=$W git --git-dir=/x/.git reset --hard' "$N"
audit_deny "AL seam line continuation after an export hides reset" "export GIT_WORK_TREE=\$W; git \\
  reset --hard" "$N"
audit_deny "AL seam at runner quoted command hides writer" "at now <<< 'git -C $R commit -m x'" "$N"
audit_deny "AL seam escaped backslash before newline still splits the commands" "git -C $R status \\\\
git -C $R commit -m x" "$N"
audit_deny "AL B1 echo comment ending in a backslash hides the next line" "echo hi # note \\
git -C $R commit -m x" "$N"
audit_deny "AL B1 comment-only first line ending in a backslash" "# note \\
git -C $R commit -m x" "$N"
audit_deny "AL B1 git status comment ending in a backslash" "git -C $R status # see \\
git -C $R commit -m x" "$N"
audit_deny "AL B1 cd comment ending in a backslash then reset" "cd $R # go \\
git reset --hard" "$N"
audit_deny "AL B1 semicolon comment ending in a backslash" "true; # c \\
git -C $R commit -m x" "$N"
audit_deny "AL B1 comment inside a subshell ending in a backslash" "( echo hi # c \\
git -C $R commit -m x )" "$N"
audit_deny "AL B1 comment inside a substitution ending in a backslash" "x=\$(echo hi # c \\
git -C $R commit -m x)" "$N"
audit_deny "AL B1 comment before a variable target ending in a backslash" "echo hi # c \\
git -C \"\$W\" commit -m x" "$N"
audit_deny "AL B1 comment ending in an odd backslash run" "echo hi # c \\\\\\
git -C $R commit -m x" "$N"
audit_deny "AL B1 comment ending in an even backslash run" "echo hi # c \\\\
git -C $R commit -m x" "$N"
audit_deny "AL H1 mid-word hash in echo before semicolon merge" "echo PR#12; git -C $R merge main" "$N"
audit_deny "AL H1 mid-word hash in echo before && merge" "echo PR#12 && git -C $R merge main" "$N"
audit_deny "AL H1 url fragment before && merge" "git -C $R fetch https://h/r#frag && git -C $R merge main" "$N"
audit_deny "AL H1 mid-word hash in ls before cd and merge" "ls a#b; cd $R && git merge main" "$N"
hook_case "AL H1 real comment still hides the later merge" allow Bash "echo x #c; git -C $R merge main" "$N" "$SID_A"
audit_deny "AL A1 flock -c time prefix hides writer" "flock /tmp/l -c 'time git commit -m x'" "$N"
audit_deny "AL A1 flock -c brace form hides writer" "flock /tmp/l -c '{ git commit -m x; }'" "$N"
audit_deny "AL A1 su -c GIT_WORK_TREE assignment hides writer" "su -c 'GIT_WORK_TREE=$R git reset --hard'" "$N"
audit_deny "AL A1 ssh while loop hides writer" "ssh host 'while true; do git commit; done'" "$N"
hook_case "AL A2 alias option with a read-only verb allowed" allow Bash 'git -c alias.foo=bar -C "$W" status' "$N" "$SID_A"
audit_deny "AL literal writer with a variable argument" "git -C $R commit -m \"\$MSG\"" "$N"
hook_case "AL variable-target status allowed" allow Bash 'git -C "$W" status' "$N" "$SID_A"
hook_case "AL variable-target log allowed" allow Bash 'git -C "$W" log -1' "$N" "$SID_A"
hook_case "AL variable-target diff allowed" allow Bash 'git -C "$W" diff --stat' "$N" "$SID_A"
hook_case "AL variable-target rev-parse allowed" allow Bash 'git -C "$W" rev-parse HEAD' "$N" "$SID_A"
hook_case "AL variable-target show allowed" allow Bash 'git -C "$W" show HEAD' "$N" "$SID_A"
hook_case "AL variable-target fetch allowed" allow Bash 'git -C "$W" fetch origin' "$N" "$SID_A"
hook_case "AL wrapped read-only git allowed" allow Bash 'timeout 5 git -C "$W" status' "$N" "$SID_A"
hook_case "AL gh title naming a git verb allowed" allow Bash 'gh pr create --title "fix git commit hook"' "$N" "$SID_A"
hook_case "AL plain session heredoc writer allowed" allow Bash 'cat <<EOF
$(git -C $W commit -m x)
EOF' "$N" "$SID_C"
reset_log; marker "$RD_A" "$SID_A" "$FENCE_A" 300 10
hook_case "AL plain literal -C writer under a marker allowed" allow Bash "git -C $R commit -m x" "$N" "$SID_A"
hook_case "AL variable-target writer still denied under a marker" deny Bash 'git -C "$W" commit -m x' "$N" "$SID_A"
hook_case "AL wrapped literal writer still denied under a marker" deny Bash "env -u X git -C $R commit -m x" "$N" "$SID_A"
rm -f "$RD_A/orch-edit-allow.json"; reset_log

reset_log; marker "$RD_A" "$SID_A" "$FENCE_A" 300 10
if run "$(payload Bash "$SID_A" "$U1_CMD" "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(audit_count orch-edit-claim)" = 0 ]; then
    printf 'PASS  U marker does not allow an unresolved target and claims nothing\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U marker does not allow an unresolved target and claims nothing (rc=%s claims=%s)\n' "$rc" "$(audit_count orch-edit-claim)" >&2; FAIL=$((FAIL + 1))
fi
rm -f "$RD_A/orch-edit-allow.json"; reset_log

if run "$(payload Bash "$SID_A" "git -C $R merge --abort" "$N")"; then rc=0; else rc=$?; fi
if [ "$rc" = 0 ] && [ ! -s "$FIX/err" ] && [ "$(audit_count orch-edit-allowed)" = 1 ] \
        && [ "$(audit_count orch-edit-claim)" = 0 ] \
        && grep -qF '"reason":"merge-abort"' "$AUDIT" && grep -qF "\"cwd\":\"$N\"" "$AUDIT"; then
    printf 'PASS  A director merge --abort is logged as allowed\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  A director merge --abort is logged as allowed (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi
reset_log

reset_log; marker "$RD_A" "$SID_A" "$FENCE_A" 300 10
if run "$(payload Bash "$SID_A" "git commit -m x" "$R")"; then rc=0; else rc=$?; fi
if [ "$rc" = 0 ] && [ ! -s "$FIX/err" ] && [ "$(audit_count orch-edit-claim)" = 1 ] \
        && [ "$(audit_count orch-edit-allowed)" = 1 ]; then
    printf 'PASS  G git commit under a marker allowed and spends one write\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  G git commit under a marker allowed and spends one write (rc=%s claims=%s)\n' "$rc" "$(audit_count orch-edit-claim)" >&2; FAIL=$((FAIL + 1))
fi
rm -f "$RD_A/orch-edit-allow.json"; reset_log

# Quoted literal text does not expand; unquoted and double-quoted $ still do.
reset_log; marker "$RD_A" "$SID_A" "$FENCE_A" 300 10
hook_case "Q commit message with a question mark allowed" allow Bash "git -C $R commit -m \"Why does this fail?\"" "$N" "$SID_A"
hook_case "Q commit message with brackets allowed" allow Bash "git -C $R commit -m \"[WARNING] fix\"" "$N" "$SID_A"
hook_case "Q commit message with a quoted star allowed" allow Bash "git -C $R commit -m \"wip *\"" "$N" "$SID_A"
hook_case "Q restore of a single-quoted bracket file allowed" allow Bash "git -C $R restore -- '[id].txt'" "$N" "$SID_A"
hook_case "Q restore of a single-quoted dollar file allowed" allow Bash "git -C $R restore -- '\$name.txt'" "$N" "$SID_A"
hook_case "Q single-quoted dollar in a commit message allowed" allow Bash "git -C $R commit -m 'fix: preserve \$HOME'" "$N" "$SID_A"
hook_case "Q commit message with a call-shaped word allowed" allow Bash "git -C $R commit -m \"fix: function call()\"" "$N" "$SID_A"
hook_case "Q double-quoted variable in a message still denied" deny Bash "git -C $R commit -m \"fix \$HOME\"" "$N" "$SID_A"
hook_case "Q double-quoted substitution in a message still denied" deny Bash "git -C $R commit -m \"\$(date)\"" "$N" "$SID_A"
hook_case "Q unquoted glob operand still denied" deny Bash "git -C $R restore -- *.txt" "$N" "$SID_A"
hook_case "Q escaped dollar variable in a message allowed" allow Bash "git -C $R commit -m \"bump \\\$VERSION handling\"" "$N" "$SID_A"
hook_case "Q escaped dollar digit in a message allowed" allow Bash "git -C $R commit -m \"price is \\\$5\"" "$N" "$SID_A"
hook_case "Q escaped backticks in a message allowed" allow Bash "git -C $R commit -m \"use \\\`git log\\\` here\"" "$N" "$SID_A"
hook_case "Q escaped quote before a variable still denied" deny Bash "git -C $R commit -m \"a\\\"\$X\"" "$N" "$SID_A"
hook_case "Q escaped backslash before a variable still denied" deny Bash "git -C $R commit -m \"a\\\\\$X\"" "$N" "$SID_A"
hook_case "Q dollar digit in a message still denied" deny Bash "git -C $R commit -m \"price \$5\"" "$N" "$SID_A"
rm -f "$RD_A/orch-edit-allow.json"; reset_log

# Quoted or commented text is not a function definition, heredoc or here-string.
hook_case "S log --grep with call-shaped text allowed" allow Bash "git -C $R log --grep='merge()'" "$N" "$SID_A"
hook_case "S log -S with conflict markers allowed" allow Bash "git -C $R log -S'<<<<<<<' -- merge.py" "$N" "$SID_A"
hook_case "S status with a commented call-shaped word allowed" allow Bash "git -C $R status # commit f()" "$N" "$SID_A"
hook_case "S unquoted function definition still denied" deny Bash "f() { git -C $R commit -m x; }; f" "$N" "$SID_A"

# A heredoc inside a double-quoted $(...) whose end the scanner cannot find fails closed.
reset_log
B1_CMD="OUT=\"\$(bash <<'EOF'
echo don't
git -C $R commit -m x
EOF
)\""
hook_case "S heredoc in quoted substitution with an apostrophe denied" deny Bash "$B1_CMD" "$N" "$SID_A"
if [ "$(audit_count orch-edit-denied)" = 1 ]; then
    printf 'PASS  S heredoc in quoted substitution is audited once\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  S heredoc in quoted substitution is audited once (n=%s)\n' "$(audit_count orch-edit-denied)" >&2; FAIL=$((FAIL + 1))
fi
B1_CMD="cd $R && bash <<'EOF'
echo don't
git commit -m x
EOF"
hook_case "S cd then heredoc with an apostrophe denied" deny Bash "$B1_CMD" "$N" "$SID_A"
B1_CMD="OUT=\"\$(bash <<'EOF'
# note (x
git -C $R commit -m x
EOF
)\""
hook_case "S heredoc in quoted substitution with an open paren denied" deny Bash "$B1_CMD" "$N" "$SID_A"
reset_log

# A subshell closed by `)` glued to the next operator ends there.
hook_case "P glued close paren then reset denied" deny Bash "(git status --short); git reset --hard HEAD" "$R" "$SID_A"
hook_case "P close paren newline then reset denied" deny Bash "(git status --short)
git reset --hard HEAD" "$R" "$SID_A"
hook_case "P subshell cd then glued close paren merge denied" deny Bash "(cd $R && git status); git -C $R merge main" "$N" "$SID_A"

reset_log; marker "$RD_A" "$SID_A" "$FENCE_A" 300 10
hook_case "AC5 valid marker allows Edit tracked" allow Edit "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC5 valid marker allows Write new file" allow Write "$R/new.txt" "$R" "$SID_A"
hook_case "AC5 valid marker allows Bash redirect" allow Bash "echo x > $TR" "$R" "$SID_A"
hook_case "AC5 valid marker allows sed -i" allow Bash "sed -i s/a/b/ $TR" "$R" "$SID_A"
if [ "$(audit_count orch-edit-claim)" = 4 ] && [ "$(audit_count orch-edit-allowed)" = 4 ] && AUDIT="$AUDIT" python3 - <<'PY'
import json, os
recs = [json.loads(l) for l in open(os.environ["AUDIT"]) if l.strip()]
claims = [r for r in recs if r["event"] == "orch-edit-claim"]
allows = [r for r in recs if r["event"] == "orch-edit-allowed"]
assert all(r["marker_id"] == "0123456789abcdef" for r in claims + allows)
assert all(len(r["claim_id"]) == 8 for r in claims) and len({r["claim_id"] for r in claims}) == 4
assert all(r["reason"] in ("tracked", "untracked") and r["marker_expires"] for r in allows)
PY
then
    printf 'PASS  AC5 one claim and one allowed line per guarded target\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC5 one claim and one allowed line per guarded target (claims=%s allowed=%s)\n' "$(audit_count orch-edit-claim)" "$(audit_count orch-edit-allowed)" >&2; FAIL=$((FAIL + 1))
fi
hook_case "AC5 marker does not allow an edit in a repo another session owns" deny Edit "$R2/tracked.txt" "$R2" "$SID_A"
second_line_has "AC5 scope refusal names the target slug" "does not orchestrate $SLUG_2"
if ! grep -q 'allow-edit' "$FIX/err"; then
    printf 'PASS  AC5 scope refusal gives no allow-edit line\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC5 scope refusal gives no allow-edit line\n' >&2; FAIL=$((FAIL + 1))
fi
hook_case "AC5 marker does not allow an edit in an unowned repo (scratch clone)" deny Edit "$S/clone/tracked.txt" "$S" "$SID_A"
reset_log; marker "$RD_A" "$SID_A" 4 -1 10
hook_case "AC5 expired marker denies" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if grep -q '"why":"expired"' "$AUDIT"; then printf 'PASS  AC5 expired marker audited as expired\n'; PASS=$((PASS + 1)); else printf 'FAIL  AC5 expired marker audited as expired\n' >&2; FAIL=$((FAIL + 1)); fi
reset_log; marker "$RD_A" "$SID_B" 4 300 10
hook_case "AC5 marker for another session denies" deny Edit "$R/tracked.txt" "$R" "$SID_A"
reset_log; marker "$RD_A" "$SID_A" 3 300 10
hook_case "AC5 marker with a stale fence denies" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if grep -q '"why":"fence"' "$AUDIT"; then printf 'PASS  AC5 stale-fence marker audited as fence\n'; PASS=$((PASS + 1)); else printf 'FAIL  AC5 stale-fence marker audited as fence\n' >&2; FAIL=$((FAIL + 1)); fi
reset_log; marker "$RD_A" "$SID_A" 4 300 10 "not-hex"
hook_case "AC5 marker without a valid marker_id denies" deny Edit "$R/tracked.txt" "$R" "$SID_A"
reset_log; printf 'not json' > "$RD_A/orch-edit-allow.json"
hook_case "AC5 marker that is not JSON denies" deny Edit "$R/tracked.txt" "$R" "$SID_A"
reset_log; M_DIR="$RD_A" M_SID="$SID_A" python3 -c 'import json,os; e=os.environ; open(os.path.join(e["M_DIR"],"orch-edit-allow.json"),"w").write(json.dumps({"v":1,"marker_id":"0123456789abcdef","session_id":e["M_SID"],"fence":4,"ts":"x","minutes":5,"max_edits":3,"expires_epoch":10**400,"expires":"x","note":""}))'
hook_case "AC5 marker with an overflowing expires_epoch denies (no fail-open)" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if grep -q '"why":"expired"' "$AUDIT"; then printf 'PASS  AC5 overflowing expiry audited as expired\n'; PASS=$((PASS + 1)); else printf 'FAIL  AC5 overflowing expiry audited as expired\n' >&2; FAIL=$((FAIL + 1)); fi
reset_log; rm -f "$RD_A/orch-edit-allow.json"; marker "$FIX" "$SID_A" 4 300 10; ln -s "$FIX/orch-edit-allow.json" "$RD_A/orch-edit-allow.json"
hook_case "AC5 symlinked marker denies" deny Edit "$R/tracked.txt" "$R" "$SID_A"
rm -f "$RD_A/orch-edit-allow.json" "$FIX/orch-edit-allow.json"
reset_log; mkdir -p "$RD_2/tasks"; marker "$RD_2" "$SID_A" 1 300 10
hook_case "AC5 marker under a slug the session does not own denies" deny Edit "$R/tracked.txt" "$R" "$SID_A"
rm -f "$RD_2/orch-edit-allow.json"

reset_log; marker "$RD_A" "$SID_A" 4 300 2 "aaaaaaaaaaaaaaaa"
hook_case "AC6 budget 2: first write allowed" allow Edit "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC6 budget 2: second write allowed" allow Edit "$R/dir/inner.txt" "$R" "$SID_A"
hook_case "AC6 budget 2: third write denied with the budget variant" deny Edit "$R/tracked.txt" "$R" "$SID_A"
second_line_has "AC6 budget refusal names the marker and counts" "marker aaaaaaaaaaaaaaaa for $SLUG_A is exhausted (3 of 2 claims)"
if [ "$(audit_count orch-edit-claim)" = 3 ] && [ "$(audit_count orch-edit-denied)" = 1 ]; then
    printf 'PASS  AC6 the denied third attempt still left a claim\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC6 the denied third attempt still left a claim\n' >&2; FAIL=$((FAIL + 1))
fi
reset_log; marker "$RD_A" "$SID_A" 4 300 2 "bbbbbbbbbbbbbbbb"
hook_case "AC6 three guarded targets under budget 2 denied outright" deny Bash "tee $TR $R/dir/inner.txt $R/new.txt" "$R" "$SID_A"
reset_log; marker "$RD_A" "$SID_A" 4 300 1 "cccccccccccccccc"
hook_case "AC6 budget 1: first allowed" allow Edit "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC6 budget 1: second denied" deny Edit "$R/tracked.txt" "$R" "$SID_A"
marker "$RD_A" "$SID_A" 4 300 1 "dddddddddddddddd"
hook_case "AC6 re-minted marker starts a fresh budget" allow Edit "$R/tracked.txt" "$R" "$SID_A"
# A corrupt or deeply nested line in the audit log must be skipped, never
# crash the budget reader open past the marker limit (co-review r7): with
# such a line present, budget 2 still allows two writes and denies the third.
reset_log; marker "$RD_A" "$SID_A" 4 300 2 "0000000000000003"
python3 -c 'import sys; open(sys.argv[1], "a").write("[" * 100000 + "]" * 100000 + "\n")' "$AUDIT"
hook_case "AC6 nested audit line: first write allowed" allow Edit "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC6 nested audit line: second write allowed" allow Edit "$R/dir/inner.txt" "$R" "$SID_A"
hook_case "AC6 nested audit line: third write denied (limit still enforced)" deny Edit "$R/tracked.txt" "$R" "$SID_A"
reset_log; marker "$RD_A" "$SID_A" 4 300 2 "eeeeeeeeeeeeeeee"
i=0
while [ "$i" -lt 5 ]; do
    ( payload Edit "$SID_A" "$R/tracked.txt" "$R" | env HOME="$H" TMPDIR="$T" CLAUDE_CONFIG_DIR="$CFG" HERDR_ENV=1 "$HOOK" >/dev/null 2>"$FIX/par.$i.err"; echo $? > "$FIX/par.$i.rc" ) &
    i=$((i + 1))
done
wait
allowed=0; denied=0; i=0
while [ "$i" -lt 5 ]; do
    case "$(cat "$FIX/par.$i.rc")" in
        0) [ ! -s "$FIX/par.$i.err" ] && allowed=$((allowed + 1)) ;;
        2) head -n 1 "$FIX/par.$i.err" | grep -q '^Blocked: orch-edit-guard' && denied=$((denied + 1)) ;;
    esac
    i=$((i + 1))
done
if [ "$allowed" = 2 ] && [ "$denied" = 3 ] && [ "$(audit_count orch-edit-claim)" = 5 ]; then
    printf 'PASS  AC6 five concurrent attempts against budget 2: exactly two exit 0, three exit 2, five claims\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC6 five concurrent attempts against budget 2 (allowed=%s denied=%s claims=%s)\n' "$allowed" "$denied" "$(audit_count orch-edit-claim)" >&2; FAIL=$((FAIL + 1))
fi
reset_log; marker "$RD_A" "$SID_A" 4 300 10; rm -rf "$RD_A/tasks"
hook_case "AC6 marker with no tasks dir cannot reserve: denied" deny Edit "$R/tracked.txt" "$R" "$SID_A"
second_line_has "AC6 unwritable log wording" "Cannot reserve budget"
reset_log; marker "$RD_A" "$SID_A" 4 300 10; rm -f "$AUDIT"; ln -s "$FIX/victim2" "$AUDIT"
hook_case "AC6 marker with a symlinked log cannot reserve: denied" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if [ ! -e "$FIX/victim2" ]; then printf 'PASS  AC6 symlinked log not written through\n'; PASS=$((PASS + 1)); else printf 'FAIL  AC6 symlinked log not written through\n' >&2; FAIL=$((FAIL + 1)); fi
# A claim of this invocation that does not survive on re-read (a concurrent
# partial line spliced into ours) is an incomplete reservation: deny.
reset_log; marker "$RD_A" "$SID_A" 4 300 5 "0000000000000002"
if HOOK="$HOOK" CFG="$CFG" RD_A="$RD_A" SID_A="$SID_A" python3 - <<'PY'
import importlib.util, json, os, sys
sys.dont_write_bytecode = True
os.environ["CLAUDE_CONFIG_DIR"] = os.environ["CFG"]
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
marker = json.load(open(os.path.join(os.environ["RD_A"], "orch-edit-allow.json")))
real = g.audit_append
calls = []
def flaky(rd, rec):
    calls.append(rec)
    return True if len(calls) == 2 else real(rd, rec)   # second claim silently lost
g.audit_append = flaky
assert g.claim_budget(os.environ["RD_A"], marker, os.environ["SID_A"], "toolu_t", ["/a", "/b"]) is None
g.audit_append = real
assert g.claim_budget(os.environ["RD_A"], marker, os.environ["SID_A"], "toolu_t", ["/a", "/b"]) == 3
PY
then
    printf 'PASS  AC6 a lost claim line makes the reservation incomplete (deny)\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC6 a lost claim line makes the reservation incomplete (deny)\n' >&2; FAIL=$((FAIL + 1))
fi
reset_log; marker "$RD_A" "$SID_A" 4 300 10; rm -f "$AUDIT"; mkfifo "$AUDIT"
( payload Edit "$SID_A" "$R/tracked.txt" "$R" | env HOME="$H" TMPDIR="$T" CLAUDE_CONFIG_DIR="$CFG" HERDR_ENV=1 "$HOOK" >"$FIX/mfifo.out" 2>"$FIX/mfifo.err"; echo $? > "$FIX/mfifo.rc" ) &
fifo_pid=$!
i=0
while kill -0 "$fifo_pid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$fifo_pid" 2>/dev/null; then
    kill "$fifo_pid" 2>/dev/null; printf 'FAIL  AC6 valid marker with a FIFO log denies without blocking\n' >&2; FAIL=$((FAIL + 1))
elif [ "$(cat "$FIX/mfifo.rc")" = 2 ] && sed -n 2p "$FIX/mfifo.err" | grep -q 'Cannot reserve budget'; then
    printf 'PASS  AC6 valid marker with a FIFO log denies without blocking\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC6 valid marker with a FIFO log denies without blocking (rc=%s)\n' "$(cat "$FIX/mfifo.rc")" >&2; FAIL=$((FAIL + 1))
fi
wait "$fifo_pid" 2>/dev/null
rm -f "$AUDIT"

# Marker-enabled coverage of the AC2/AC4 deny shapes (spec AC5): two
# fresh markers of budget 10, every shape below must now exit 0.
reset_log; marker "$RD_A" "$SID_A" 4 300 10 "ffffffffffffffff"
hook_case "AC5m Write tracked allowed" allow Write "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC5m Edit nested tracked allowed" allow Edit "$R/dir/inner.txt" "$R" "$SID_A"
hook_case "AC5m Write new file in new subdir allowed" allow Write "$R/newdir/deep/new.txt" "$R" "$SID_A"
hook_case "AC5m relative file_path allowed" allow Edit "tracked.txt" "$R" "$SID_A"
hook_case "AC5m symlink to tracked allowed" allow Edit "$FIX/link_to_tracked" "$N" "$SID_A"
hook_case "AC5m append >> allowed" allow Bash "printf x >> $TR" "$R" "$SID_A"
hook_case "AC5m 2> allowed" allow Bash "echo x 2> $TR" "$R" "$SID_A"
hook_case "AC5m heredoc into tracked allowed" allow Bash "cat <<'EOF' > $TR
body
EOF" "$R" "$SID_A"
hook_case "AC5m perl -pi allowed" allow Bash "perl -pi -e s/a/b/ $TR" "$R" "$SID_A"
hook_case "AC5m tee -a allowed" allow Bash "echo x | tee -a $TR" "$R" "$SID_A"
if [ "$(audit_count orch-edit-allowed)" = 10 ]; then printf 'PASS  AC5m ten allows under the first marker\n'; PASS=$((PASS + 1)); else printf 'FAIL  AC5m ten allows under the first marker (%s)\n' "$(audit_count orch-edit-allowed)" >&2; FAIL=$((FAIL + 1)); fi
marker "$RD_A" "$SID_A" 4 300 10 "0000000000000001"
hook_case "AC5m cp onto tracked allowed" allow Bash "cp $S/note.txt $TR" "$R" "$SID_A"
hook_case "AC5m cp into repo dir allowed" allow Bash "cp $S/note.txt $R/dir" "$R" "$SID_A"
hook_case "AC5m mv onto tracked allowed" allow Bash "mv $S/note.txt $TR" "$R" "$SID_A"
hook_case "AC5m mv tracked out allowed (the source is the guarded target)" allow Bash "mv $TR $S/saved.txt" "$R" "$SID_A"
hook_case "AC5m sh -c redirect allowed" allow Bash "sh -c 'echo x > $TR'" "$R" "$SID_A"
hook_case "AC5m cd then relative redirect allowed" allow Bash "cd $R/dir && echo x > inner.txt" "$N" "$SID_A"
hook_case "AC5m env prefix tee allowed" allow Bash "env FOO=1 tee $TR" "$R" "$SID_A"
hook_case "AC5m cp with input redirect allowed" allow Bash "cp $S/note.txt $TR < $S/in" "$R" "$SID_A"
hook_case "AC5m sed -i f2> allowed" allow Bash "sed -i s/a/b/ $R/f2> $S/log" "$R" "$SID_A"
reset_log; rm -f "$RD_A/orch-edit-allow.json"

# --- AC7 link: the real allow-edit CLI mints a marker the hook honours ---
reset_log
CLAIM=$FENCE_A
if env HOME="$H" CLAUDE_CONFIG_DIR="$CFG" HERDR_COORDINATION_ROOT="$HERDR_COORDINATION_ROOT" python3 "$CORE" allow-edit --repo-slug "$SLUG_A" --repo-path "$R" --runtime claude --session "$SID_A" --fence "$CLAIM" --minutes 5 --max-edits 1 --note approved > "$FIX/ae.out" 2>"$FIX/ae.err" \
        && grep -q '^expires .* marker [0-9a-f]\{16\}$' "$FIX/ae.out"; then
    printf 'PASS  AC7 allow-edit under the live fence prints expires and marker\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC7 allow-edit under the live fence prints expires and marker\n' >&2; FAIL=$((FAIL + 1))
fi
hook_case "AC7 hook honours the CLI-minted marker" allow Edit "$R/tracked.txt" "$R" "$SID_A"
hook_case "AC7 CLI-minted budget 1 is then exhausted" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if env HOME="$H" CLAUDE_CONFIG_DIR="$CFG" HERDR_COORDINATION_ROOT="$HERDR_COORDINATION_ROOT" python3 "$CORE" allow-edit --repo-slug "$SLUG_A" --repo-path "$R" --runtime claude --session "$SID_A" --fence "$((CLAIM + 1))" --minutes 5 >/dev/null 2>&1; then
    printf 'FAIL  AC7 stale fence cannot mint\n' >&2; FAIL=$((FAIL + 1))
else
    printf 'PASS  AC7 stale fence cannot mint\n'; PASS=$((PASS + 1))
fi
rm -f "$RD_A/orch-edit-allow.json"

# --- AC8 (no-marker part) and AC9: audit and malformed input ------------
: > "$AUDIT"
hook_case "AC8 denied write appends one orch-edit-denied line" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if [ "$(audit_count orch-edit-denied)" = 1 ] && AUDIT="$AUDIT" R="$R" python3 - <<'PY'
import json, os, sys
rec = json.loads(open(os.environ["AUDIT"]).readline())
top = os.path.realpath(os.environ["R"])
assert rec["v"] == 1 and rec["event"] == "orch-edit-denied" and rec["why"] == "no-marker"
assert rec["tool_name"] == "Edit" and rec["reason"] == "tracked" and rec["repo"] == top
assert rec["path"] == os.path.join(top, "tracked.txt") and rec["tool_use_id"].startswith("toolu_")
PY
then
    printf 'PASS  AC8 denied line has the documented fields\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC8 denied line has the documented fields\n' >&2; FAIL=$((FAIL + 1))
fi
rm -rf "$RD_A/tasks"
hook_case "AC8 missing tasks dir: deny unchanged" deny Edit "$R/tracked.txt" "$R" "$SID_A"
mkdir -p "$RD_A/tasks"; ln -s "$FIX/victim" "$AUDIT"
hook_case "AC8 symlinked audit: deny unchanged" deny Edit "$R/tracked.txt" "$R" "$SID_A"
if [ ! -e "$FIX/victim" ]; then
    printf 'PASS  AC8 symlinked audit is not written through\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  AC8 symlinked audit is not written through\n' >&2; FAIL=$((FAIL + 1))
fi
rm -f "$AUDIT"; mkfifo "$AUDIT"
payload Edit "$SID_A" "$R/tracked.txt" "$R" | env HOME="$H" TMPDIR="$T" CLAUDE_CONFIG_DIR="$CFG" HERDR_ENV=1 "$HOOK" >"$FIX/fifo.out" 2>"$FIX/fifo.err" &
fifo_pid=$!
i=0
while kill -0 "$fifo_pid" 2>/dev/null && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$fifo_pid" 2>/dev/null; then
    kill "$fifo_pid" 2>/dev/null; printf 'FAIL  AC8 FIFO audit does not block the deny\n' >&2; FAIL=$((FAIL + 1))
else
    wait "$fifo_pid"; rc=$?
    if [ "$rc" = 2 ] && head -n 1 "$FIX/fifo.err" | grep -q '^Blocked: orch-edit-guard'; then
        printf 'PASS  AC8 FIFO audit does not block the deny\n'; PASS=$((PASS + 1))
    else
        printf 'FAIL  AC8 FIFO audit does not block the deny (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
    fi
fi
rm -f "$AUDIT"; : > "$AUDIT"
hook_case "AC9 unknown tool passes" allow Read "$R/tracked.txt" "$R" "$SID_A"
if run "$(payload Edit "$SID_A" "$R/tracked.txt" "$R" PostToolUse)"; then rc=0; else rc=$?; fi
expect "AC9 non-PreToolUse event passes" allow "$rc"
if run 'not json'; then rc=0; else rc=$?; fi
expect "AC9 malformed JSON passes" allow "$rc"
if run "{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Edit\",\"session_id\":\"$SID_A\",\"cwd\":\"$R\"}"; then rc=0; else rc=$?; fi
expect "AC9 missing tool_input passes" allow "$rc"
if run "{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Edit\",\"session_id\":\"$SID_A\",\"cwd\":\"$R\",\"tool_input\":{\"file_path\":7}}"; then rc=0; else rc=$?; fi
expect "AC9 non-string file_path passes" allow "$rc"
hook_case "AC9 corrupt sibling owner file does not un-guard the valid owner" deny Edit "$R/tracked.txt" "$R" "$SID_A"
# A git that hangs: the budget bounds the hook, and the target is not guarded.
mkdir -p "$FIX/slowbin"; printf '#!/bin/sh\nsleep 30\n' > "$FIX/slowbin/git"; chmod +x "$FIX/slowbin/git"
start=$(date +%s)
# A hung git makes account-scope derivation raise. For a FENCED session that
# is an unresolvable scope, which fails closed (spec R9; co-review r9); a
# plain worker is still allowed. Either way the budget bounds the hook.
hook_case "AC9 hanging git: a fenced launcher fails closed (scope unresolvable)" deny Edit "$R/tracked.txt" "$R" "$SID_A" PATH="$FIX/slowbin:$PATH"
elapsed=$(( $(date +%s) - start ))
hook_case "AC9 hanging git: a plain worker is allowed" allow Edit "$R/tracked.txt" "$R" "66666666-6666-6666-6666-666666666666" PATH="$FIX/slowbin:$PATH"
if [ "$elapsed" -le 12 ]; then
    printf 'PASS  AC9 hanging git returns within the budget (%ss)\n' "$elapsed"; PASS=$((PASS + 1))
else
    printf 'FAIL  AC9 hanging git returns within the budget (%ss)\n' "$elapsed" >&2; FAIL=$((FAIL + 1))
fi

# --- Lead authority resolution (spec 4.5) -------------------------------
# Fully isolated: its own CLAUDE_CONFIG_DIR and HERDR_COORDINATION_ROOT under a
# throwaway dir, so the destructive fail-closed cases below (rmtree of the
# payload slug and root) cannot corrupt the suite's shared fixtures (a prior
# revision let this test's rmtree mask a later launcher assertion).
if HOOK="$HOOK" SLUG_A="$SLUG_A" R="$R" SID_L="$SID_C" python3 - <<'PY'
import importlib.util, json, os, sys, hashlib, shutil, tempfile
sys.dont_write_bytecode = True
sys.path.insert(0, "claude/hooks")
sys.path.insert(0, os.environ["FIXTURE_ROOT"])
from fixture_marker import seed_marker
iso = tempfile.mkdtemp()
os.environ["CLAUDE_CONFIG_DIR"] = os.path.join(iso, "cfg")
os.environ["HERDR_COORDINATION_ROOT"] = os.path.join(iso, "coord")
# HOME too. The hook subprocesses elsewhere in this suite run under HOME="$H",
# but these inline blocks did not, so selected_scope resolved against the
# caller's REAL home -- the transmission path by which a leaked selector
# reached ~/.claude and its symlink into the checkout.
os.environ["HOME"] = os.path.join(iso, "home")
os.makedirs(os.environ["HOME"], exist_ok=True)
import herdr_orch_core as core
import herdr_coordination as coordination
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
slug = os.environ["SLUG_A"]; ws = os.path.realpath(os.environ["R"]); sid = os.environ["SID_L"]
scope = g.selected_scope(os.environ["R"], "claude")
coord = str(coordination.coordination_root())
payload_root = os.path.join(str(core.account_payload_root(scope)), "herdr-orch")
key = hashlib.sha256(ws.encode()).hexdigest()[:16]
bid = "ldb-" + "1" * 32
slugd = os.path.join(coord, slug); os.makedirs(slugd, exist_ok=True)
lease = {"schema_version": 1, "session_id": sid, "host": "h", "pid": 5, "fence": 1,
         "heartbeat_ts": 9e18, "runtime": "claude", "thread_id": None,
         "account_id": scope["account_id"], "control_tier": "lead",
         "workspace_root": ws, "binding_id": bid}
open(os.path.join(slugd, "lead-%s.json" % key), "w").write(json.dumps(lease))
rd = os.path.join(payload_root, slug)
os.makedirs(os.path.join(rd, "bindings"), exist_ok=True)
binding = {"schema_version": 1, "binding_id": bid, "tier": "lead",
           "parent": {"tier": "launcher", "task_id": "PROJ-1", "session_id": "L1"},
           "task_id": "td-x", "repo_id": None, "repo_slug": slug, "workspace_root": ws,
           "account_id": scope["account_id"], "account_kind": scope["kind"],
           "runtime": "claude", "expected_session_id": sid, "created_fence": 1,
           "status": "claimed", "created_ts": "t", "updated_ts": "t"}
open(os.path.join(rd, "bindings", bid + ".json"), "w").write(json.dumps(binding))
gate_rec = {"schema_version": 1, "repo_slug": slug, "repo_id": None,
            "account_id": scope["account_id"], "enabled": True}
open(os.path.join(rd, "task-lead-gate.json"), "w").write(json.dumps(gate_rec))
# A capable procedure marker, because the guard now runs the full admission.
seed_marker(scope, 1, iso)
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [ws], ("live", is_lead, roots)
binding["status"] = "revoked"; open(os.path.join(rd, "bindings", bid + ".json"), "w").write(json.dumps(binding))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("revoked", is_lead, roots)
os.remove(os.path.join(rd, "bindings", bid + ".json"))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("binding-file-gone", is_lead, roots)
shutil.rmtree(rd)
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("payload-slug-gone", is_lead, roots)
shutil.rmtree(payload_root, ignore_errors=True)
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("payload-root-gone", is_lead, roots)
os.makedirs(os.path.join(rd, "bindings"), exist_ok=True)
open(os.path.join(rd, "task-lead-gate.json"), "w").write(json.dumps(gate_rec))
binding["status"] = "claimed"; binding["runtime"] = "codex"
open(os.path.join(rd, "bindings", bid + ".json"), "w").write(json.dumps(binding))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("runtime-mismatch", is_lead, roots)
# A malformed UNRELATED lease (oversized heartbeat_ts) alongside a valid lease
# must not crash the guard open: iter_lead_leases skips it (finding #2).
os.makedirs(os.path.join(rd, "bindings"), exist_ok=True)
binding["runtime"] = "claude"
open(os.path.join(rd, "bindings", bid + ".json"), "w").write(json.dumps(binding))
bad = dict(lease, heartbeat_ts=10 ** 400, workspace_root="/tmp/other-ws",
          binding_id="ldb-" + "2" * 32)
open(os.path.join(slugd, "lead-%s.json" % ("9" * 16)), "w").write(json.dumps(bad))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [ws], ("malformed-sibling", is_lead, roots)
# A binding whose read raises an exotic exception (deeply nested JSON ->
# RecursionError, not OSError/ValueError) must not escape into the guard's
# top-level fail-open handler: the lead stays classified, the root withheld
# (co-review r2 finding #2).
os.remove(os.path.join(slugd, "lead-%s.json" % ("9" * 16)))
open(os.path.join(rd, "bindings", bid + ".json"), "w").write("[" * 100000 + "]" * 100000)
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("recursion-binding", is_lead, roots)
shutil.rmtree(iso, ignore_errors=True)
PY
then
    printf 'PASS  LA lead_authority resolves a live binding and fails closed on revoke/missing/mismatch/malformed-sibling/recursion\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  LA lead_authority resolves a live binding and fails closed on revoke/missing/mismatch/malformed-sibling/recursion\n' >&2; FAIL=$((FAIL + 1))
fi

# --- Lease deletion must not widen a lead to an ordinary worker ---------
if HOOK="$HOOK" SLUG_A="$SLUG_A" R="$R" SID_L="$SID_C" python3 - <<'PY'
import importlib.util, json, os, sys, hashlib, shutil, tempfile
sys.dont_write_bytecode = True
sys.path.insert(0, "claude/hooks")
sys.path.insert(0, os.environ["FIXTURE_ROOT"])
from fixture_marker import seed_marker
iso = tempfile.mkdtemp()
os.environ["CLAUDE_CONFIG_DIR"] = os.path.join(iso, "cfg")
os.environ["HERDR_COORDINATION_ROOT"] = os.path.join(iso, "coord")
os.environ["HOME"] = os.path.join(iso, "home")
os.makedirs(os.environ["HOME"], exist_ok=True)
import herdr_orch_core as core
import herdr_coordination as coordination
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
slug = os.environ["SLUG_A"]; ws = os.path.realpath(os.environ["R"]); sid = os.environ["SID_L"]
scope = g.selected_scope(os.environ["R"], "claude")
coord = str(coordination.coordination_root())
payload_root = os.path.join(str(core.account_payload_root(scope)), "herdr-orch")
key = hashlib.sha256(ws.encode()).hexdigest()[:16]
bid = "ldb-" + "1" * 32
slugd = os.path.join(coord, slug); os.makedirs(slugd, exist_ok=True)
lease = {"schema_version": 1, "session_id": sid, "host": "h", "pid": 5, "fence": 1,
         "heartbeat_ts": 9e18, "runtime": "claude", "thread_id": None,
         "account_id": scope["account_id"], "control_tier": "lead",
         "workspace_root": ws, "binding_id": bid}
lease_path = os.path.join(slugd, "lead-%s.json" % key)
open(lease_path, "w").write(json.dumps(lease))
rd = os.path.join(payload_root, slug)
os.makedirs(os.path.join(rd, "bindings"), exist_ok=True)
binding = {"schema_version": 1, "binding_id": bid, "tier": "lead",
           "parent": {"tier": "launcher", "task_id": "PROJ-1", "session_id": "L1"},
           "task_id": "td-x", "repo_id": None, "repo_slug": slug, "workspace_root": ws,
           "account_id": scope["account_id"], "account_kind": scope["kind"],
           "runtime": "claude", "expected_session_id": sid, "created_fence": 1,
           "status": "claimed", "created_ts": "t", "updated_ts": "t"}
bpath = os.path.join(rd, "bindings", bid + ".json")
open(bpath, "w").write(json.dumps(binding))
open(os.path.join(rd, "task-lead-gate.json"), "w").write(json.dumps(
    {"schema_version": 1, "repo_slug": slug, "repo_id": None,
     "account_id": scope["account_id"], "enabled": True}))
seed_marker(scope, 1, iso)
occupied = {"generation": 1, "binding_id": bid, "last_fence": 1}
# Minimal shape for the READER under test. A real writer also stores
# repo_id/payload_scopes, which OwnerTransaction.__init__ requires; do not
# copy this fixture into a write-path test.
registry = {slug: {"lead_ws": {key: occupied}}}
reg_path = os.path.join(coord, "bindings.json")
open(reg_path, "w").write(json.dumps(registry))

# Live lease: the roots path answers, unchanged.
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [ws], ("live", is_lead, roots)

# Lease DELETED. Before this change is_lead went False -- allow everything.
os.remove(lease_path)
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("lease-deleted", is_lead, roots)

# A completed release clears the occupancy. A stale claimed binding must
# NOT keep the session classified (R2).
released = {"generation": 1, "binding_id": None, "last_fence": 1,
            "releases": {"1": bid}}
open(reg_path, "w").write(json.dumps({slug: {"lead_ws": {key: released}}}))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is False and roots == [], ("released", is_lead, roots)

# Occupancy naming a DIFFERENT session must not deny this one (R3).
open(reg_path, "w").write(json.dumps(registry))
open(bpath, "w").write(json.dumps(dict(binding, expected_session_id="someone-else")))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is False, ("other-session", is_lead)

# Same for an account or runtime mismatch.
open(bpath, "w").write(json.dumps(dict(binding, account_id="other-account")))
is_lead, _r = g.lead_authority(sid, "claude", scope)
assert is_lead is False, ("account-mismatch", is_lead)
open(bpath, "w").write(json.dumps(dict(binding, runtime="codex")))
is_lead, _r = g.lead_authority(sid, "claude", scope)
assert is_lead is False, ("runtime-mismatch", is_lead)

# A terminal binding does not corroborate (a named residual).
open(bpath, "w").write(json.dumps(dict(binding, status="completed")))
is_lead, _r = g.lead_authority(sid, "claude", scope)
assert is_lead is False, ("terminal", is_lead)

# A binding that cannot be read must not crash the guard open.
open(bpath, "w").write("{not json")
is_lead, _r = g.lead_authority(sid, "claude", scope)
assert is_lead is False, ("corrupt-binding", is_lead)

# Deleting the binding too is the documented residual: allowed.
os.remove(bpath)
is_lead, _r = g.lead_authority(sid, "claude", scope)
assert is_lead is False, ("binding-gone", is_lead)

# Occupancy for a slug whose payload directory is gone entirely: no
# corroboration and no raise (spec test 18).
shutil.rmtree(rd, ignore_errors=True)
is_lead, _r = g.lead_authority(sid, "claude", scope)
assert is_lead is False, ("payload-dir-gone", is_lead)
os.makedirs(os.path.join(rd, "bindings"), exist_ok=True)

# Cost: with no occupancy at all, read_binding is never called.
open(reg_path, "w").write(json.dumps({slug: {"lead_ws": {}}}))
import herdr_bindings
calls = []
real = herdr_bindings.read_binding
herdr_bindings.read_binding = lambda *a, **k: calls.append(a) or real(*a, **k)
try:
    g.lead_authority(sid, "claude", scope)
finally:
    herdr_bindings.read_binding = real
assert calls == [], ("zero-binding-reads", calls)
shutil.rmtree(iso, ignore_errors=True)
PY
then
    printf 'PASS  LD lease deletion keeps a lead classified; release, mismatch, and terminal bindings do not\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  LD lease deletion keeps a lead classified; release, mismatch, and terminal bindings do not\n' >&2; FAIL=$((FAIL + 1))
fi

# --- Crash and scope-failure paths fail closed on a deleted lease -------
# SID_W is the suite's genuine never-leased session (see PA below and its use
# at LD-S). It is defined here, ahead of its shared definition further down,
# because this block runs before that point in the script; the later
# definition assigns the identical literal and is a no-op reassignment.
SID_W=55555555-5555-5555-5555-555555555555
if HOOK="$HOOK" SLUG_A="$SLUG_A" R="$R" SID_L="$SID_W" python3 - <<'PY'
import importlib.util, json, os, sys, hashlib, shutil, tempfile
sys.dont_write_bytecode = True
sys.path.insert(0, "claude/hooks")
# No FIXTURE_ROOT/seed_marker here: corroborated_lead never calls
# lead_admissible, so this block needs neither a gate record nor a marker.
iso = tempfile.mkdtemp()
home = os.path.join(iso, "home"); os.makedirs(home, exist_ok=True)
os.environ["HOME"] = home
os.environ["CLAUDE_CONFIG_DIR"] = os.path.join(home, ".claude")
os.environ["HERDR_COORDINATION_ROOT"] = os.path.join(iso, "coord")
import herdr_orch_core as core
import herdr_coordination as coordination
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
slug = os.environ["SLUG_A"]; ws = os.path.realpath(os.environ["R"]); sid = os.environ["SID_L"]
scope = g.selected_scope(os.environ["R"], "claude")
coord = str(coordination.coordination_root())
payload_root = os.path.join(str(core.account_payload_root(scope)), "herdr-orch")
key = hashlib.sha256(ws.encode()).hexdigest()[:16]
bid = "ldb-" + "1" * 32
os.makedirs(os.path.join(coord, slug), exist_ok=True)
rd = os.path.join(payload_root, slug)
os.makedirs(os.path.join(rd, "bindings"), exist_ok=True)
binding = {"schema_version": 1, "binding_id": bid, "tier": "lead",
           "parent": {"tier": "launcher", "task_id": "PROJ-1", "session_id": "L1"},
           "task_id": "td-x", "repo_id": None, "repo_slug": slug, "workspace_root": ws,
           "account_id": scope["account_id"], "account_kind": scope["kind"],
           "runtime": "claude", "expected_session_id": sid, "created_fence": 1,
           "status": "claimed", "created_ts": "t", "updated_ts": "t"}
open(os.path.join(rd, "bindings", bid + ".json"), "w").write(json.dumps(binding))

# No occupancy anywhere: an unprivileged session stays unprivileged.
assert g.privileged_anywhere(sid, "claude") is False, "clean-negative"

# Occupancy present, NO lease file at all -- the deleted-lease shape. The
# crash and scope-failure paths must now report privileged.
open(os.path.join(coord, "bindings.json"), "w").write(json.dumps(
    {slug: {"lead_ws": {key: {"generation": 1, "binding_id": bid,
                              "last_fence": 1}}}}))
assert g.privileged_anywhere(sid, "claude") is True, "corroborated"

# A different session is not implicated by that occupancy.
assert g.privileged_anywhere("sess-unrelated-0000", "claude") is False, "other-session"

# env_payload_roots covers the work default even with no config vars set.
# Compare through payload_path: on macOS tempfile.mkdtemp() returns
# /var/folders/..., and payload_path rewrites a leading /var to /private/var,
# so a raw os.path.join would never match and the failure would look like a
# bug in env_payload_roots rather than in this assertion.
os.environ.pop("CLAUDE_CONFIG_DIR", None)
os.environ.pop("CLAUDE_WORK_CONFIG_DIR", None)
roots = [str(p) for p in g.env_payload_roots()]
want = str(coordination.payload_path(os.path.join(home, ".claude")) / "herdr-orch")
want_work = str(
    coordination.payload_path(os.path.join(home, ".claude-work")) / "herdr-orch")
assert want in roots, (want, roots)
assert want_work in roots, (want_work, roots)
assert len(roots) == len(set(roots)), ("deduplicated", roots)

# A symlinked HOME must yield BOTH spellings. account_payload_root builds
# its real root from Path.home().resolve() (herdr_orch_core.py), but
# coordination.payload_path does not resolve symlinks -- so on a machine
# whose HOME is reached through a symlink, env_payload_roots must cover
# the resolved spelling too or it under-matches the root the rest of the
# system actually uses.
real_home = os.path.join(iso, "real-home"); os.makedirs(real_home, exist_ok=True)
link_home = os.path.join(iso, "link-home")
os.symlink(real_home, link_home)
os.environ["HOME"] = link_home
resolved_want = str(
    coordination.payload_path(os.path.join(real_home, ".claude")) / "herdr-orch")
symlinked_roots = [str(p) for p in g.env_payload_roots()]
assert resolved_want in symlinked_roots, ("resolved-home", resolved_want, symlinked_roots)
os.environ["HOME"] = home

# crash_verdict routes through it: an unidentifiable payload stays allow,
# and the corroborated session is refused. HERDR_ENV must be set FIRST --
# crash_verdict short-circuits to 0 when it is unset, so the bad-sid case
# would otherwise pass without ever reaching the SESSION_ID_RE branch it
# is meant to exercise.
os.environ["HERDR_ENV"] = "1"
# refuse_crash writes three lines to stderr; keep them out of suite output.
import contextlib, io
err = io.StringIO()
with contextlib.redirect_stderr(err):
    bad = g.crash_verdict({"session_id": "not a valid id"}, "claude")
    fenced = g.crash_verdict({"session_id": sid}, "claude")
assert bad == 0, ("bad-sid", bad)
assert fenced == 2, ("crash-fails-closed", fenced)
shutil.rmtree(iso, ignore_errors=True)
PY
then
    printf 'PASS  PA privileged_anywhere corroborates a deleted lease from the registry\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  PA privileged_anywhere corroborates a deleted lease from the registry\n' >&2; FAIL=$((FAIL + 1))
fi

# --- Lead containment: guard acceptance (spec 7) ------------------------
# lead_setup SID WS: write a live lead lease (coordination) + a matching
# claimed binding (payload root) for SID at realpath(WS), under SLUG_A. The
# lease key is sha256(realpath(WS))[:16]; the binding id is derived from the
# same key so set_binding_status_fixture can find it again.
lead_setup() {
    LS_SID="$1" LS_WS="$2" LS_SLUG="$SLUG_A" LS_COORD="$HERDR_COORDINATION_ROOT" \
    LS_CFG="$CFG" LS_REPO="$R" python3 - <<'PY'
import hashlib, json, os, sys
sys.path.insert(0, "claude/hooks")
sys.path.insert(0, os.environ["FIXTURE_ROOT"])
from fixture_marker import seed_marker
os.environ["CLAUDE_CONFIG_DIR"] = os.environ["LS_CFG"]
import orch_edit_guard as g
e = os.environ
ws = os.path.realpath(e["LS_WS"]); slug = e["LS_SLUG"]; sid = e["LS_SID"]
scope = g.selected_scope(e["LS_REPO"], "claude")
key = hashlib.sha256(ws.encode()).hexdigest()[:16]
bid = "ldb-" + key + "0" * (32 - len(key))
slugd = os.path.join(e["LS_COORD"], slug); os.makedirs(slugd, exist_ok=True)
open(os.path.join(slugd, "lead-%s.json" % key), "w").write(json.dumps({
    "schema_version": 1, "session_id": sid, "host": "h", "pid": 7, "fence": 1,
    "heartbeat_ts": 9e18, "runtime": "claude", "thread_id": None,
    "account_id": scope["account_id"], "control_tier": "lead",
    "workspace_root": ws, "binding_id": bid}))
rd = os.path.join(e["LS_CFG"], "herdr-orch", slug, "bindings"); os.makedirs(rd, exist_ok=True)
open(os.path.join(rd, bid + ".json"), "w").write(json.dumps({
    "schema_version": 1, "binding_id": bid, "tier": "lead",
    "parent": {"tier": "launcher", "task_id": "PROJ-1", "session_id": "L1"},
    "task_id": "td-x", "repo_id": None, "repo_slug": slug, "workspace_root": ws,
    "account_id": scope["account_id"], "account_kind": scope["kind"],
    "runtime": "claude", "expected_session_id": sid, "created_fence": 1,
    "status": "claimed", "created_ts": "t", "updated_ts": "t"}))
rdroot = os.path.join(e["LS_CFG"], "herdr-orch", slug)
os.makedirs(rdroot, exist_ok=True)
open(os.path.join(rdroot, "task-lead-gate.json"), "w").write(json.dumps({
    "schema_version": 1, "repo_slug": slug, "repo_id": None,
    "account_id": scope["account_id"], "enabled": True}))
# The guard makes the SAME admission decision core makes at claim time, so an
# authorized lead needs a capable procedure marker here too, not just an
# enabled gate record. Without it the guard withholds every root -- which is
# the correct refusal, and would make these authorized-lead cases vacuous.
seed_marker(scope, 1)
PY
}
set_binding_status_fixture() {
    SB_WS="$2" SB_STATUS="$3" SB_SLUG="$SLUG_A" SB_CFG="$CFG" python3 - <<'PY'
import hashlib, json, os
e = os.environ
ws = os.path.realpath(e["SB_WS"]); key = hashlib.sha256(ws.encode()).hexdigest()[:16]
bid = "ldb-" + key + "0" * (32 - len(key))
p = os.path.join(e["SB_CFG"], "herdr-orch", e["SB_SLUG"], "bindings", bid + ".json")
rec = json.load(open(p)); rec["status"] = e["SB_STATUS"]; json.dump(rec, open(p, "w"))
PY
}
# occupancy_setup WS: record a live lead occupancy in the coordination
# registry for realpath(WS) under SLUG_A, using the same binding id
# lead_setup derives. Merges into any existing registry.
occupancy_setup() {
    OS_WS="$1" OS_SLUG="$SLUG_A" OS_COORD="$HERDR_COORDINATION_ROOT" python3 - <<'PY'
import hashlib, json, os
e = os.environ
ws = os.path.realpath(e["OS_WS"])
key = hashlib.sha256(ws.encode()).hexdigest()[:16]
bid = "ldb-" + key + "0" * (32 - len(key))
os.makedirs(e["OS_COORD"], exist_ok=True)
path = os.path.join(e["OS_COORD"], "bindings.json")
try:
    reg = json.load(open(path))
except Exception:
    reg = {}
reg.setdefault(e["OS_SLUG"], {}).setdefault("lead_ws", {})[key] = {
    "generation": 1, "binding_id": bid, "last_fence": 1}
json.dump(reg, open(path, "w"))
PY
}
# lease_remove WS: delete the lead lease for realpath(WS) under SLUG_A,
# leaving the registry occupancy and the binding record intact.
lease_remove() {
    LR_WS="$1" LR_SLUG="$SLUG_A" LR_COORD="$HERDR_COORDINATION_ROOT" python3 - <<'PY'
import hashlib, os
e = os.environ
ws = os.path.realpath(e["LR_WS"])
key = hashlib.sha256(ws.encode()).hexdigest()[:16]
path = os.path.join(e["LR_COORD"], e["LR_SLUG"], "lead-%s.json" % key)
# Assert it was there. The suite runs under `set -u` but not `set -e`, so a
# silently-failing helper would leave the lease LIVE and let the test below
# pass while proving nothing.
assert os.path.exists(path), path
os.remove(path)
PY
}
# Real worktrees so workspace_root is a real dir and nested cases use real git.
LWS="$FIX/leadws"; LWS2="$FIX/leadws2"
git -C "$R" worktree add -q -b leadbr "$LWS" >/dev/null 2>&1
git -C "$R" worktree add -q -b leadbr2 "$LWS2" >/dev/null 2>&1
: > "$LWS/wsfile.txt"; : > "$LWS2/wsfile.txt"; mkdir -p "$LWS/nested"

lead_setup "$SID_C" "$LWS"
hook_case "LG lead edit inside its workspace allowed" allow Write "$LWS/wsfile.txt" "$LWS" "$SID_C"
hook_case "LG lead edit of the main checkout denied" deny Edit "$R/tracked.txt" "$R" "$SID_C"
hook_case "G lead git commit inside its workspace allowed" allow Bash "git commit -m x" "$LWS" "$SID_C"
hook_case "G lead git -C main checkout commit denied" deny Bash "git -C $R commit -m x" "$LWS" "$SID_C"
U10_BEFORE=$(audit_count orch-edit-denied)
if run "$(payload Bash "$SID_C" 'git -C $W commit -m x' "$LWS")"; then rc=0; else rc=$?; fi
if [ "$rc" = 2 ] && [ "$(wc -l <"$FIX/err" | tr -d ' ')" = 3 ] \
        && head -n 1 "$FIX/err" | grep -q '^Blocked: orch-edit-guard' \
        && [ "$(audit_count orch-edit-denied)" = "$U10_BEFORE" ]; then
    printf 'PASS  U lead variable -C commit denied and not audited\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  U lead variable -C commit denied and not audited (rc=%s)\n' "$rc" >&2; FAIL=$((FAIL + 1))
fi
hook_case "AC-G lead inside workspace: new nested file allowed" allow Write "$LWS/sub/deep/new.txt" "$LWS" "$SID_C"
hook_case "AC-G lead inside workspace: nested dir allowed" allow Write "$LWS/nested/x.txt" "$LWS" "$SID_C"
hook_case "AC-G lead outside: sibling workspace denied" deny Write "$LWS2/wsfile.txt" "$LWS2" "$SID_C"
hook_case "AC-G lead outside: unrelated repo denied" deny Edit "$R2/tracked.txt" "$R2" "$SID_C"
ln -s "$R/tracked.txt" "$LWS/escape"
hook_case "AC-G lead symlink escaping the workspace denied" deny Edit "$LWS/escape" "$LWS" "$SID_C"
hook_case "AC-G lead ../ escape to the main checkout denied" deny Bash "echo x > $LWS/../repo/tracked.txt" "$LWS" "$SID_C"
hook_case "AC-G lead multi-target one-outside denied" deny Bash "tee $LWS/wsfile.txt $R/tracked.txt" "$LWS" "$SID_C"
hook_case "AC-G lead multi-target all-inside allowed" allow Bash "tee $LWS/wsfile.txt $LWS/wsfile2.txt" "$LWS" "$SID_C"
mkdir -p "$LWS/deep"; ln -s "$LWS/deep" "$LWS/escwslink"
hook_case "AC-G lead cp into a symlink-then-.. escaping the workspace denied" deny Bash "cp $LWS/wsfile.txt $LWS/escwslink/../../repo/tracked.txt" "$LWS" "$SID_C"
# launcher (SID_A owns SLUG_A) is denied on its own repo (existing behavior).
hook_case "AC-G launcher denied on its own repo" deny Edit "$R/tracked.txt" "$R" "$SID_A"
# A launcher of a DIFFERENT repo (SID_B owns SLUG_2) editing $R is a cross-scope
# DENY, not a worker allow -- it is still an orchestrator, just off its scope.
hook_case "AC-G launcher of another repo denied off-scope" deny Edit "$R/tracked.txt" "$R" "$SID_B"
# A session that owns nothing and holds no lead lease is a plain worker: allow.
SID_W=55555555-5555-5555-5555-555555555555
hook_case "AC-G plain worker (owns nothing, no lease) allowed" allow Edit "$R/tracked.txt" "$R" "$SID_W"
# A path with an embedded newline must not add stderr lines: refuse_lead (and
# refuse) sanitize the interpolated path so the exactly-three-line refusal
# contract holds for a legal newline-bearing filename (finding #4).
if HOOK="$HOOK" python3 - <<'PY'
import contextlib, importlib.util, io, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
err = io.StringIO()
with contextlib.redirect_stderr(err):
    rc = g.refuse_lead(("/repo/a\nb/tracked.txt", "/repo", "tracked"), ["/ws/a\nb"])
lines = err.getvalue().splitlines()
assert rc == 2, rc
assert len(lines) == 3, (len(lines), lines)
assert lines[0].startswith("Blocked: orch-edit-guard"), lines[0]
PY
then printf 'PASS  AC-G refuse_lead keeps three lines with a newline in the path\n'; PASS=$((PASS + 1))
else printf 'FAIL  AC-G refuse_lead keeps three lines with a newline in the path\n' >&2; FAIL=$((FAIL + 1)); fi
# refuse()'s budget-unwritable branch must also sanitize the audit path: a
# config dir with a newline must not add a fourth stderr line (co-review r2 #3).
if HOOK="$HOOK" python3 - <<'PY'
import contextlib, importlib.util, io, os, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
err = io.StringIO()
with contextlib.redirect_stderr(err):
    rc = g.refuse("budget", "slug-x", 1, "sid", ("/repo/f", "/repo", "tracked"),
                  {"unwritable": True, "owned": "slug-x"}, "claude", "/cfg/a\nb/x")
lines = err.getvalue().splitlines()
assert rc == 2 and len(lines) == 3, (rc, len(lines), lines)
assert lines[0].startswith("Blocked: orch-edit-guard"), lines[0]
PY
then printf 'PASS  AC-G refuse budget-unwritable keeps three lines with a newline in the audit path\n'; PASS=$((PASS + 1))
else printf 'FAIL  AC-G refuse budget-unwritable keeps three lines with a newline in the audit path\n' >&2; FAIL=$((FAIL + 1)); fi

# LM: an allow-edit marker for the slug does not widen a lead outside its
# workspace (leads never consult the marker path).
lead_setup "$SID_C" "$LWS"
marker "$RD_A" "$SID_C" 4 300 10 "aaaaaaaaaaaaaa01"
hook_case "LM marker under the slug does not widen a lead outside its workspace" deny Edit "$R/tracked.txt" "$R" "$SID_C"
rm -f "$RD_A/orch-edit-allow.json"
# LT: a completed binding ends lead edit authority even inside the workspace.
lead_setup "$SID_C" "$LWS"; set_binding_status_fixture "$SID_C" "$LWS" completed
hook_case "LT completed binding ends lead edit authority inside the workspace" deny Write "$LWS/wsfile.txt" "$LWS" "$SID_C"
# LX: with the lease removed AND no registry occupancy recorded for this
# workspace, the session reverts to a plain worker (allow). This is not a
# standing "no lease means plain worker" invariant -- that is exactly the
# hole this branch closed (see LD-E below). It holds here only because
# occupancy_setup has not been called yet at this point in the suite; once a
# registry occupancy exists, a deleted lease still keeps the session
# classified as a lead and denies the write.
lead_setup "$SID_C" "$LWS"
rm -f "$HERDR_COORDINATION_ROOT/$SLUG_A"/lead-*.json
hook_case "LX no lead lease AND no registry occupancy reverts to plain-worker allow" allow Write "$LWS/wsfile.txt" "$LWS" "$SID_C"

# Legacy no-tier owner record still blanket-fences (real guard path, not a
# dict-default assertion): drop control_tier from SID_A's live coordination
# owner.json, drive a real deny, then restore it for later cases.
COWN="$HERDR_COORDINATION_ROOT/$SLUG_A/owner.json"
cp "$COWN" "$FIX/owner.bak"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d.pop("control_tier",None); json.dump(d,open(p,"w"))' "$COWN"
hook_case "AC-G legacy no-tier owner record still blanket-fences (deny)" deny Edit "$R/tracked.txt" "$R" "$SID_A"
cp "$FIX/owner.bak" "$COWN"

# A deeply nested (RecursionError, not ValueError) owner.json under an
# UNRELATED slug must not crash the guard open before lead discovery runs:
# owned_slugs() reads every owner record first, on both the normal and the
# overflow path (co-review r6). The lead must still be contained.
mkdir -p "$CFG/herdr-orch/zz-nested" "$HERDR_COORDINATION_ROOT/zz-nested"
python3 -c 'import sys; open(sys.argv[1], "w").write("[" * 100000 + "]" * 100000)' "$HERDR_COORDINATION_ROOT/zz-nested/owner.json"
lead_setup "$SID_C" "$LWS"
hook_case "AC-G nested sibling owner.json does not un-fence a lead (normal path)" deny Edit "$R/tracked.txt" "$R" "$SID_C"
hook_case "AC-G nested sibling owner.json does not un-fence a lead (overflow path)" deny Bash "$many" "$LWS" "$SID_C"
rm -rf "$CFG/herdr-orch/zz-nested" "$HERDR_COORDINATION_ROOT/zz-nested"

# A non-UTF-8 origin URL survives surrogateescape git decoding but cannot be
# strict-encoded by repo_slug(); slug derivation must yield None (fail closed
# on both paths) instead of raising into the fail-open handler (co-review r8).
mkrepo "$FIX/badorigin" "git@example.com:org/placeholder.git"
git -C "$FIX/badorigin" remote set-url origin "$(printf 'git@example.com:org/x\377y.git')"
hook_case "AC-G non-UTF-8 origin: a launcher's write is denied, not failed open" deny Edit "$FIX/badorigin/tracked.txt" "$FIX/badorigin" "$SID_A"
lead_setup "$SID_C" "$LWS"
hook_case "AC-G non-UTF-8 origin: a lead's outside write is denied, not failed open" deny Edit "$FIX/badorigin/tracked.txt" "$FIX/badorigin" "$SID_C"

# Structural fail-closed (spec R9 at the chokepoint): if the guard itself
# raises while checking a write, an identified launcher or lead is DENIED and
# only a session with no privileged identity keeps the fail-open default --
# so no single raising reader/parser can un-fence a fenced session.
lead_setup "$SID_C" "$LWS"
if HOOK="$HOOK" CFG="$CFG" H="$H" R="$R" SID_A="$SID_A" SID_C="$SID_C" python3 - <<'PY'
import contextlib, importlib.util, io, json, os, sys
sys.dont_write_bytecode = True
os.environ["CLAUDE_CONFIG_DIR"] = os.environ["CFG"]
os.environ["HERDR_ENV"] = "1"
os.environ["HOME"] = os.environ["H"]
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
def boom(*a, **k): raise RuntimeError("injected guard failure")
g.classify = boom
R = os.environ["R"]
def run(sid):
    payload = {"session_id": sid, "cwd": R, "hook_event_name": "PreToolUse",
               "tool_name": "Edit", "tool_use_id": "toolu_crash",
               "tool_input": {"file_path": R + "/tracked.txt", "content": "x"}}
    err = io.StringIO()
    sys.stdin = io.StringIO(json.dumps(payload))
    with contextlib.redirect_stderr(err):
        rc = g.main()
    return rc, err.getvalue().splitlines()
rc, lines = run(os.environ["SID_A"])
assert rc == 2 and len(lines) == 3 and lines[0].startswith("Blocked: orch-edit-guard"), ("launcher", rc, lines)
rc, lines = run(os.environ["SID_C"])
assert rc == 2 and len(lines) == 3, ("lead", rc, lines)
rc, lines = run("55555555-5555-5555-5555-555555555555")
assert rc == 0 and lines == [], ("worker", rc, lines)
PY
then printf 'PASS  AC-G guard crash fails closed for launcher and lead, open for a worker\n'; PASS=$((PASS + 1))
else printf 'FAIL  AC-G guard crash fails closed for launcher and lead, open for a worker\n' >&2; FAIL=$((FAIL + 1)); fi

# Identity must be derivable WITHOUT the account scope (co-review r9): scope
# derivation reads `git branch --show-current` strictly and can raise on a
# legal non-UTF-8 branch. A scope failure must not read as "not privileged".
# Also: a failing stderr must not turn a decided deny into an allow.
lead_setup "$SID_C" "$LWS"
if HOOK="$HOOK" CFG="$CFG" H="$H" R="$R" SID_A="$SID_A" SID_C="$SID_C" python3 - <<'PY'
import contextlib, importlib.util, io, json, os, sys
sys.dont_write_bytecode = True
os.environ["CLAUDE_CONFIG_DIR"] = os.environ["CFG"]
os.environ["HERDR_ENV"] = "1"
os.environ["HOME"] = os.environ["H"]
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
R = os.environ["R"]
def payload(sid):
    return json.dumps({"session_id": sid, "cwd": R, "hook_event_name": "PreToolUse",
                       "tool_name": "Edit", "tool_use_id": "toolu_scope",
                       "tool_input": {"file_path": R + "/tracked.txt", "content": "x"}})
def run(sid, stderr=None):
    err = stderr if stderr is not None else io.StringIO()
    sys.stdin = io.StringIO(payload(sid))
    with contextlib.redirect_stderr(err):
        return g.main()
# 1) scope derivation raises -> launcher/lead deny, worker allow
real_scope = g.selected_scope
def bad_scope(*a, **k): raise ValueError("non-UTF-8 branch")
g.selected_scope = bad_scope
assert run(os.environ["SID_A"]) == 2, "launcher: scope failure must deny"
assert run(os.environ["SID_C"]) == 2, "lead: scope failure must deny"
assert run("55555555-5555-5555-5555-555555555555") == 0, "worker: scope failure allows"
g.selected_scope = real_scope
# 2) a crash plus a failing stderr still yields 2 for a launcher
def boom(*a, **k): raise RuntimeError("injected")
g.classify = boom
class BadErr(io.StringIO):
    def write(self, s): raise OSError("stderr closed")
    def flush(self): raise OSError("stderr closed")
assert run(os.environ["SID_A"], BadErr()) == 2, "launcher: stderr failure must not allow"
PY
then printf 'PASS  AC-G scope failure and stderr failure both keep a fenced session denied\n'; PASS=$((PASS + 1))
else printf 'FAIL  AC-G scope failure and stderr failure both keep a fenced session denied\n' >&2; FAIL=$((FAIL + 1)); fi
# Live form of the same scope failure: a non-UTF-8 branch in the lead's own
# worktree. A write outside the workspace must still deny.
git -C "$LWS" checkout -q -b "$(printf 'br\377x')" 2>/dev/null || true
hook_case "AC-G non-UTF-8 branch in the lead's worktree: outside write still denied" deny Edit "$R/tracked.txt" "$LWS" "$SID_C"
# A work-tree root containing a newline must still be classified (lossless
# toplevel parse); a launcher's and a lead's writes there are denied, not
# silently un-guarded (co-review r9, pre-existing logic escape).
NLR="$FIX/nl
repo"
mkrepo "$NLR" "git@example.com:org/nl.git"
hook_case "AC-G newline in repo root: a launcher's write is denied, not un-guarded" deny Edit "$NLR/tracked.txt" "$NLR" "$SID_A"
hook_case "AC-G newline in repo root: a lead's outside write is denied, not un-guarded" deny Edit "$NLR/tracked.txt" "$NLR" "$SID_C"

# Scope-free identity must survive a listing error in an UNRELATED slug that
# sorts first (co-review r10): the scan continues to the later slug that
# names the session, so a scope failure still fails closed for both roles.
mkdir -p "$HERDR_COORDINATION_ROOT/aaa-first"
lead_setup "$SID_C" "$LWS"
if HOOK="$HOOK" CFG="$CFG" H="$H" R="$R" SID_A="$SID_A" SID_C="$SID_C" python3 - <<'PY'
import contextlib, importlib.util, io, json, os, sys
sys.dont_write_bytecode = True
os.environ["CLAUDE_CONFIG_DIR"] = os.environ["CFG"]
os.environ["HERDR_ENV"] = "1"
os.environ["HOME"] = os.environ["H"]
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
real_iter = g.core.coordination.iter_lead_leases
def flaky(slug):
    if slug == "aaa-first":
        raise OSError("listing failed")
    return real_iter(slug)
g.core.coordination.iter_lead_leases = flaky
def bad_scope(*a, **k): raise ValueError("scope unavailable")
g.selected_scope = bad_scope
R = os.environ["R"]
def run(sid):
    sys.stdin = io.StringIO(json.dumps({"session_id": sid, "cwd": R, "hook_event_name": "PreToolUse",
        "tool_name": "Edit", "tool_use_id": "toolu_sib",
        "tool_input": {"file_path": R + "/tracked.txt", "content": "x"}}))
    with contextlib.redirect_stderr(io.StringIO()):
        return g.main()
assert run(os.environ["SID_A"]) == 2, "launcher must still be found past a failing sibling slug"
assert run(os.environ["SID_C"]) == 2, "lead must still be found past a failing sibling slug"
PY
then printf 'PASS  AC-G identity scan survives a listing error in an unrelated first slug\n'; PASS=$((PASS + 1))
else printf 'FAIL  AC-G identity scan survives a listing error in an unrelated first slug\n' >&2; FAIL=$((FAIL + 1)); fi
rm -rf "$HERDR_COORDINATION_ROOT/aaa-first"
# A legal filename beginning with `:(` must be classified literally, not read
# as pathspec magic that leaves it un-guarded (co-review r10).
hook_case "AC-G ':(glob)' filename is guarded literally (launcher denied)" deny Write "$R/:(glob)probe.txt" "$R" "$SID_A"
hook_case "AC-G ':(glob)' filename is guarded literally (lead outside denied)" deny Write "$R/:(glob)probe.txt" "$R" "$SID_C"
# A carriage return inside a work-tree root must survive git output decoding
# (no universal-newline translation) so the root still matches (co-review r10).
CRR="$FIX/cr$(printf '\r')repo"
mkrepo "$CRR" "git@example.com:org/cr.git"
hook_case "AC-G carriage return in repo root: a launcher's write is denied, not un-guarded" deny Edit "$CRR/tracked.txt" "$CRR" "$SID_A"

# A lead whose LEASE was deleted, with occupancy and binding intact, must
# still be refused. Before this change is_lead went False and the write was
# allowed outright.
SID_LD=77777777-7777-7777-7777-777777777777
lead_setup "$SID_LD" "$LWS"
occupancy_setup "$LWS"
lease_remove "$LWS"
hook_case "LD-E deleted lease still refuses a guarded write" deny Edit "$R/tracked.txt" "$R" "$SID_LD"

# LD-S depends on the registry occupancy the occupancy_setup call above (in
# LD-E) wrote for SLUG_A/LWS; it creates none of its own. Confirmed by
# mutation: no-op'ing that call fails both LD-E and LD-S. Do not reorder this
# block ahead of LD-E without carrying an equivalent occupancy_setup.
# Spec test 20: the selected_scope failure handler. Scope derivation raises,
# an occupancy names the session, and decide() must return 2 rather than
# falling through to the plain-worker allow.
if HOOK="$HOOK" R="$R" SID_LD="$SID_LD" SID_W="$SID_W" CFG="$CFG" H="$H" \
   HERDR_COORDINATION_ROOT="$HERDR_COORDINATION_ROOT" python3 - <<'PY'
import contextlib, importlib.util, io, os, sys
sys.dont_write_bytecode = True
# HOME like every sibling block: without it env_payload_roots() probes the
# developer's real ~/.claude and the suite stops being hermetic.
os.environ["HOME"] = os.environ["H"]
os.environ["CLAUDE_CONFIG_DIR"] = os.environ["CFG"]
os.environ["HERDR_ENV"] = "1"
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
def boom(*_a, **_k):
    raise OSError("scope derivation failed")
g.selected_scope = boom
payload = {"hook_event_name": "PreToolUse", "tool_name": "Edit",
           "session_id": os.environ["SID_LD"], "cwd": os.environ["R"],
           "tool_input": {"file_path": os.path.join(os.environ["R"], "tracked.txt")}}
# refuse_crash prints its three-line refusal; keep it out of the suite output.
err = io.StringIO()
with contextlib.redirect_stderr(err):
    denied = g.decide(payload)
    # SID_W is the suite's genuine never-leased session. Do NOT use SID_C:
    # every lead_setup call in this file makes SID_C a lead, so this
    # assertion would depend on block ordering rather than on the code.
    payload["session_id"] = os.environ["SID_W"]
    allowed = g.decide(payload)
assert denied == 2, ("scope-failure must fail closed for a lead", denied)
assert allowed == 0, ("scope-failure still allows a plain worker", allowed)
PY
then
    printf 'PASS  LD-S scope-derivation failure fails closed for a lease-deleted lead\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  LD-S scope-derivation failure fails closed for a lease-deleted lead\n' >&2; FAIL=$((FAIL + 1))
fi

# A sibling occupancy whose binding read raises a non-ValueError OSError
# (EACCES, not corrupt JSON) must not abort corroboration before a LATER,
# valid occupancy is reached: corroborated_lead's read_binding catch is
# `except Exception`, not `except ValueError`, precisely because
# open_state_parent lets a non-FileNotFoundError OSError (ELOOP/ENOTDIR/
# EACCES) through uncaught. A narrower catch here would let that OSError
# escape lead_authority (uncaught at its own corroborated_lead call site)
# into decide()'s crash path, which answers "not privileged" for exactly
# the lead this whole change exists to keep classified.
SID_LB=88888888-8888-8888-8888-888888888888
if HOOK="$HOOK" R="$R" SID_LB="$SID_LB" python3 - <<'PY'
import importlib.util, json, os, sys, tempfile, shutil
sys.dont_write_bytecode = True
sys.path.insert(0, "claude/hooks")
# chmod 0o000 is not a barrier for root (or CAP_DAC_OVERRIDE): under root this
# fault injection would pass vacuously, never exercising the except-clause
# breadth it exists to pin. Make that explicit instead of silently vacuous.
if hasattr(os, "geteuid") and os.geteuid() == 0:
    print("SKIP  LB fault injection: chmod 0o000 does not block root reads")
    sys.exit(0)
iso = tempfile.mkdtemp()
os.environ["CLAUDE_CONFIG_DIR"] = os.path.join(iso, "cfg")
os.environ["HERDR_COORDINATION_ROOT"] = os.path.join(iso, "coord")
os.environ["HOME"] = os.path.join(iso, "home")
os.makedirs(os.environ["HOME"], exist_ok=True)
os.makedirs(os.environ["HERDR_COORDINATION_ROOT"], exist_ok=True)
import herdr_orch_core as core
import herdr_coordination as coordination
spec = importlib.util.spec_from_file_location("g", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
sid = os.environ["SID_LB"]
scope = g.selected_scope(os.environ["R"], "claude")
coord = str(coordination.coordination_root())
payload_root = os.path.join(str(core.account_payload_root(scope)), "herdr-orch")
# Registry insertion order drives occupancies.items() order: the poisoned
# slug sorts and inserts first, so a broad except is required to reach the
# good slug inserted after it.
slug_bad, slug_good = "aaa-poison", "zzz-good"
bid_bad, bid_good = "ldb-" + "3" * 32, "ldb-" + "4" * 32
registry = {
    slug_bad: {"lead_ws": {"a" * 16: {
        "generation": 1, "binding_id": bid_bad, "last_fence": 1}}},
    slug_good: {"lead_ws": {"b" * 16: {
        "generation": 1, "binding_id": bid_good, "last_fence": 1}}},
}
open(os.path.join(coord, "bindings.json"), "w").write(json.dumps(registry))
# Poisoned slug: a bindings dir that exists but cannot be opened at all.
rd_bad = os.path.join(payload_root, slug_bad, "bindings")
os.makedirs(rd_bad, exist_ok=True)
# Good slug: a normal, valid, live binding naming this session.
rd_good = os.path.join(payload_root, slug_good, "bindings")
os.makedirs(rd_good, exist_ok=True)
binding = {"schema_version": 1, "binding_id": bid_good, "tier": "lead",
           "parent": {"tier": "launcher", "task_id": "td-x", "session_id": "L1"},
           "task_id": "td-x", "repo_id": None, "repo_slug": slug_good,
           "workspace_root": os.path.realpath(os.environ["R"]),
           "account_id": scope["account_id"], "account_kind": scope["kind"],
           "runtime": "claude", "expected_session_id": sid, "created_fence": 1,
           "status": "claimed", "created_ts": "t", "updated_ts": "t"}
open(os.path.join(rd_good, bid_good + ".json"), "w").write(json.dumps(binding))
os.chmod(rd_bad, 0o000)
try:
    is_lead, roots = g.lead_authority(sid, "claude", scope)
finally:
    os.chmod(rd_bad, 0o700)
assert is_lead is True and roots == [], ("poisoned-sibling", is_lead, roots)
shutil.rmtree(iso, ignore_errors=True)
PY
then
    printf 'PASS  LB a sibling binding read raising OSError does not stop corroboration by a later valid one\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  LB a sibling binding read raising OSError does not stop corroboration by a later valid one\n' >&2; FAIL=$((FAIL + 1))
fi

# --- static: shebang, executable, compiles, registration -----------------
if [ -x "$HOOK" ] && head -n 1 "$HOOK" | grep -qx '#!/usr/bin/env python3' \
        && PYTHONPYCACHEPREFIX="$FIX/pyc" python3 -m py_compile "$HOOK"; then
    printf 'PASS  static: hook is executable, python3 shebang, compiles\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  static: hook is executable, python3 shebang, compiles\n' >&2; FAIL=$((FAIL + 1))
fi
if grep -q '^sys.dont_write_bytecode = True' "$HOOK" \
        && [ "$(grep -n '^sys.dont_write_bytecode = True' "$HOOK" | cut -d: -f1)" -lt "$(grep -n '^import rm_guard' "$HOOK" | cut -d: -f1)" ] \
        && grep -q '^core = LazyModule("herdr_orch_core")' "$HOOK"; then
    printf 'PASS  static: bytecode suppression precedes the sibling imports\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  static: bytecode suppression precedes the sibling imports\n' >&2; FAIL=$((FAIL + 1))
fi
if [ -z "${ORCH_EDIT_GUARD_HOOK:-}" ]; then
    if python3 - <<'PY'
import json, sys
pre = json.load(open("claude/settings.json.tmpl"))["hooks"]["PreToolUse"]
def cmds(matcher):
    return [h["command"] for e in pre if e.get("matcher") == matcher for h in e["hooks"]]
ok = cmds("Bash")[-3:] == ["~/.claude/hooks/orch_edit_guard.py", "~/.claude/hooks/planning_artifact_guard.py", "~/.claude/hooks/signer_guard.py"] \
    and cmds("Edit|Write") == ["~/.claude/hooks/protect_claude_md.py", "~/.claude/hooks/orch_edit_guard.py"] \
    and sum(c == "~/.claude/hooks/orch_edit_guard.py" for m in ("Bash", "Edit|Write") for c in cmds(m)) == 2
sys.exit(0 if ok else 1)
PY
    then
        printf 'PASS  static: template registers the guard last in Edit|Write and before the planning guard in Bash\n'; PASS=$((PASS + 1))
    else
        printf 'FAIL  static: template registers the guard last in Edit|Write and before the planning guard in Bash\n' >&2; FAIL=$((FAIL + 1))
    fi
    if grep -qx 'sh claude/hooks/orch-edit-guard.test.sh' bin/dotfiles-tests; then
        printf 'PASS  static: suite is registered in bin/dotfiles-tests\n'; PASS=$((PASS + 1))
    else
        printf 'FAIL  static: suite is registered in bin/dotfiles-tests\n' >&2; FAIL=$((FAIL + 1))
    fi
    if awk '/^## Safety/{f=1; next} f && /^- /{print; exit}' claude/skills/herdr-orchestration/SKILL.md | grep -q 'An orchestrator session dispatches; it does not edit' \
            && grep -q 'allow-edit --repo-slug <slug> --repo-path <repo> --runtime <claude|codex> --session <id> --fence <fence> --minutes 5 --max-edits 3' claude/skills/herdr-orchestration/SKILL.md \
            && grep -q 'CLAUDE_CODE_SESSION_ID' claude/skills/herdr-orchestration/SKILL.md; then
        printf 'PASS  docs: SKILL.md Safety first bullet, allow-edit line, session-id sentence\n'; PASS=$((PASS + 1))
    else
        printf 'FAIL  docs: SKILL.md Safety first bullet, allow-edit line, session-id sentence\n' >&2; FAIL=$((FAIL + 1))
    fi
    if grep -q 'orch-edit-allow.json' claude/skills/herdr-orchestration/references/state-layout.md \
            && grep -q 'tasks/orch-edits.jsonl' claude/skills/herdr-orchestration/references/state-layout.md \
            && grep -q 'orch_edit_guard.py' .claude/skills/dotfiles-architecture-contract/references/install-layout.md; then
        printf 'PASS  docs: state-layout, install-layout bullet\n'; PASS=$((PASS + 1))
    else
        printf 'FAIL  docs: state-layout, install-layout bullet\n' >&2; FAIL=$((FAIL + 1))
    fi
fi

# --- Activation gate: authority enforcement (task 7) --------------------
# Isolated CLAUDE_CONFIG_DIR/HERDR_COORDINATION_ROOT so neither case can
# touch the suite's shared $CFG fixtures (same isolation as the LA block).
#
# Case A -- gate absent: a valid lead lease and a valid binding naming this
# session, and NO task-lead-gate.json in the payload root. lead_authority
# must still report is_lead True with roots withheld, and decide() (the
# :1431 caller) must REFUSE the lead's own in-workspace write rather than
# allow it -- an allow there would mean the session was silently reclassified
# as an ordinary worker, which is the exact inversion this task forbids.
#
# Case B -- guard under-level: same fixtures plus an ENABLED gate record,
# with herdr_caps.GUARD_CAPABILITY monkeypatched to 0 in the loaded module.
# Same expected outcome: is_lead True, roots withheld, write refused.
if HOOK="$HOOK" SLUG_A="$SLUG_A" R="$R" SID_L="$SID_C" python3 - <<'PY'
import importlib.util, json, os, sys, hashlib, shutil, tempfile
sys.dont_write_bytecode = True
sys.path.insert(0, "claude/hooks")
sys.path.insert(0, os.environ["FIXTURE_ROOT"])
from fixture_marker import seed_marker
iso = tempfile.mkdtemp()
os.environ["CLAUDE_CONFIG_DIR"] = os.path.join(iso, "cfg")
os.environ["HERDR_COORDINATION_ROOT"] = os.path.join(iso, "coord")
os.environ["HERDR_ENV"] = "1"
# HOME too -- see the LA block's note; these inline blocks previously resolved
# selected_scope against the caller's real home.
os.environ["HOME"] = os.path.join(iso, "home")
os.makedirs(os.environ["HOME"], exist_ok=True)
import herdr_orch_core as core
import herdr_coordination as coordination
import herdr_capabilities as hc
spec = importlib.util.spec_from_file_location("g_gate", os.environ["HOOK"])
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
slug = os.environ["SLUG_A"]; ws = os.path.realpath(os.environ["R"]); sid = os.environ["SID_L"]
scope = g.selected_scope(os.environ["R"], "claude")
coord = str(coordination.coordination_root())
payload_root = os.path.join(str(core.account_payload_root(scope)), "herdr-orch")
key = hashlib.sha256(ws.encode()).hexdigest()[:16]
bid = "ldb-" + "3" * 32
slugd = os.path.join(coord, slug); os.makedirs(slugd, exist_ok=True)
lease = {"schema_version": 1, "session_id": sid, "host": "h", "pid": 5, "fence": 1,
         "heartbeat_ts": 9e18, "runtime": "claude", "thread_id": None,
         "account_id": scope["account_id"], "control_tier": "lead",
         "workspace_root": ws, "binding_id": bid}
open(os.path.join(slugd, "lead-%s.json" % key), "w").write(json.dumps(lease))
rd = os.path.join(payload_root, slug)
os.makedirs(os.path.join(rd, "bindings"), exist_ok=True)
binding = {"schema_version": 1, "binding_id": bid, "tier": "lead",
           "parent": {"tier": "launcher", "task_id": "PROJ-1", "session_id": "L1"},
           "task_id": "td-x", "repo_id": None, "repo_slug": slug, "workspace_root": ws,
           "account_id": scope["account_id"], "account_kind": scope["kind"],
           "runtime": "claude", "expected_session_id": sid, "created_fence": 1,
           "status": "claimed", "created_ts": "t", "updated_ts": "t"}
open(os.path.join(rd, "bindings", bid + ".json"), "w").write(json.dumps(binding))
gate_write_payload = {"session_id": sid, "cwd": ws, "hook_event_name": "PreToolUse",
    "tool_name": "Write", "tool_use_id": "toolu_gatecase",
    "scratchpad_dir": os.path.join(iso, "scratch"), "permission_mode": "auto",
    "tool_input": {"file_path": os.path.join(ws, "wsfile.txt"), "content": "x"}}

# Case A: no task-lead-gate.json exists anywhere under rd.
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("case-a-authority", is_lead, roots)
rc = g.decide(gate_write_payload, "claude")
assert rc == 2, ("case-a-decide-not-plain-worker", rc)

# Case B: gate present and enabled, with a capable procedure marker -- roots
# granted -- then GUARD_CAPABILITY monkeypatched below REQUIRED_CAPABILITY --
# roots withheld again.
gate_rec = {"schema_version": 1, "repo_slug": slug, "repo_id": None,
            "account_id": scope["account_id"], "enabled": True}
open(os.path.join(rd, "task-lead-gate.json"), "w").write(json.dumps(gate_rec))
seed_marker(scope, 1, iso)
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [ws], ("case-b-gate-enabled-precondition", is_lead, roots)
orig_guard_cap = hc.GUARD_CAPABILITY
hc.GUARD_CAPABILITY = 0
try:
    is_lead, roots = g.lead_authority(sid, "claude", scope)
    assert is_lead is True and roots == [], ("case-b-authority", is_lead, roots)
    rc = g.decide(gate_write_payload, "claude")
    assert rc == 2, ("case-b-decide-not-plain-worker", rc)
finally:
    hc.GUARD_CAPABILITY = orig_guard_cap

# Case C: gate enabled and guard at level, but the installed PROCEDURE is
# under-level. The guard must withhold on its own, not only at admission --
# this is the lock that used to exist at claim time only.
seed_marker(scope, 0, iso)
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("case-c-authority", is_lead, roots)
rc = g.decide(gate_write_payload, "claude")
assert rc == 2, ("case-c-decide-not-plain-worker", rc)

# Case D: a CONCRETE repo_id in the gate record while the binding's copy stays
# null. Every other case here uses repo_id: None on both, under which a record
# makes no identity claim -- so passing the live repo_id and passing the
# binding's null copy are indistinguishable and the fix is unpinned. With a
# concrete record the two diverge: the live value corroborates and admits, the
# binding's null cannot corroborate and gate_enabled refuses fail-closed.
# Reverting orch_edit_guard to rec.get("repo_id") turns case-d-live red.
seed_marker(scope, 1, iso)
live_repo_id = core.repository_context(ws)["repo_id"]
assert live_repo_id, "fixture workspace has no canonical repo_id"
assert binding["repo_id"] is None, binding["repo_id"]
open(os.path.join(rd, "task-lead-gate.json"), "w").write(json.dumps(
    dict(gate_rec, repo_id=live_repo_id)))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [ws], ("case-d-live", is_lead, roots)

open(os.path.join(rd, "task-lead-gate.json"), "w").write(json.dumps(
    dict(gate_rec, repo_id=live_repo_id[::-1])))
is_lead, roots = g.lead_authority(sid, "claude", scope)
assert is_lead is True and roots == [], ("case-d-mismatch", is_lead, roots)
rc = g.decide(gate_write_payload, "claude")
assert rc == 2, ("case-d-decide-not-plain-worker", rc)
shutil.rmtree(iso, ignore_errors=True)
PY
then
    printf 'PASS  GATE cases A (absent) B (guard under-level) C (procedure under-level) D (concrete repo_id) withhold roots, keep is_lead True, refuse the write\n'; PASS=$((PASS + 1))
else
    printf 'FAIL  GATE cases A (absent) B (guard under-level) C (procedure under-level) D (concrete repo_id) withhold roots, keep is_lead True, refuse the write\n' >&2; FAIL=$((FAIL + 1))
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
