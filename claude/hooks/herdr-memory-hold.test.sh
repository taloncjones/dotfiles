#!/usr/bin/env bash
# herdr-memory-hold.test.sh - launch() waits for free memory, then refuses.
set -uo pipefail
unset HERDR_ENV HERDR_LAUNCH_MIN_FREE_PCT

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
export PYTHONPATH="$ROOT/claude/hooks${PYTHONPATH:+:$PYTHONPATH}"

python3 - <<'PY'
import herdr_dispatch as hd

ARGS = dict(
    repo_slug="r", task_id="t-1", session="s", fence=1, workspace_id="wAA",
    pane_id="wAA:p1", phase="implement", agent="a",
    route={"runtime": "claude", "ready": True, "role": "impl", "model": "m", "effort": "low"},
    cwd="/nonexistent", sandbox="workspace-write", prompt="go",
)
PASSED = "launch requires a Herdr-managed environment"
fails = []


def check(name, cond, detail=""):
    print(("[OK] " if cond else "[X] ") + name + ("" if cond else f": {detail}"))
    if not cond:
        fails.append(name)


def run_launch():
    try:
        hd.launch(**ARGS)
    except hd.DispatchError as exc:
        return str(exc)
    return ""


hd.MEMORY_WAIT_SECS = 0
hd.MEMORY_POLL_SECS = 0

hd._read_free_pct = lambda: 4
msg = run_launch()
check("below threshold refuses", msg == "memory-short: 4% free (< 10%)", msg)

hd._read_free_pct = lambda: 10
check("at threshold passes", run_launch() == PASSED)

hd._read_free_pct = lambda: 55
check("above threshold passes", run_launch() == PASSED)

hd._read_free_pct = lambda: None
check("failed read passes", run_launch() == PASSED)

readings = iter([3, 3, 40])
hd._read_free_pct = lambda: next(readings)
hd.MEMORY_WAIT_SECS = 5
check("recovery during wait launches", run_launch() == PASSED)

hd._read_free_pct = lambda: 20
import os
os.environ["HERDR_LAUNCH_MIN_FREE_PCT"] = "30"
hd.MEMORY_WAIT_SECS = 0
check("env threshold applies", run_launch() == "memory-short: 20% free (< 30%)")

# A refused gate or advance must stop before any record write (the ship
# relaunch budget lives in those writes); _repo_context is the first step after.
def reached_context(*a, **k):
    raise RuntimeError("past the hold")


hd._repo_context = reached_context
hd._read_free_pct = lambda: 4
os.environ.pop("HERDR_LAUNCH_MIN_FREE_PCT")
hd.MEMORY_WAIT_SECS = 0
for name, fn, kw in (
    ("dispatch-gate ship", hd.dispatch_gate,
     dict(phase="ship", focus_file="f", session="s", fence=1)),
    ("advance", hd.advance, dict(session="s", fence=1)),
):
    try:
        fn(repo_slug="r", repo_path="/x", runtime="claude", task_id="t-1", **kw)
        msg = ""
    except (hd.DispatchError, RuntimeError) as exc:
        msg = str(exc)
    check(name + " refuses before any write", msg == "memory-short: 4% free (< 10%)", msg)

raise SystemExit(1 if fails else 0)
PY
