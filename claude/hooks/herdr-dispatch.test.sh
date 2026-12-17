#!/usr/bin/env bash
set -uo pipefail
# herdr pane identity must not leak in from a herdr-hosted run
unset HERDR_ENV HERDR_WORKSPACE_ID HERDR_PANE_ID HERDR_TAB_ID HERDR_ACCOUNT_ID

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
export PYTHONPATH="$ROOT/claude/hooks${PYTHONPATH:+:$PYTHONPATH}"
export UV_CACHE_DIR="${TMPDIR:-/tmp}/dotfiles-herdr-dispatch-uv-cache"
if command -v uv >/dev/null 2>&1; then
  PYTHON=(uv run --offline --no-project python)
else
  PYTHON=(python3)
fi

"${PYTHON[@]}" - <<'PY'
import contextlib
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

import agent_runtime
import herdr_dispatch
import herdr_dispatch_cli
import herdr_orch_core as core

# Test-process globals; production keeps 0.5 s.
herdr_dispatch.SHELL_READY_POLL_SECS = 0
herdr_dispatch.SETTLE_POLL_SECS = 0
# Unique per run, so no test scans for a real pane's marker or another run's.
herdr_dispatch.PANE_MARKER_ENV = "DOTFILES_TEST_PANE_" + uuid.uuid4().hex
# Fake herdr is a python3 script; its start can outlast a 5-15 s call timeout under load.
os.environ["DOTFILES_HERDR_TIMEOUT_FLOOR_SECS"] = "60"


PASS = 0
FAIL = 0


def check(name, test):
    global PASS, FAIL
    # DOTFILES_TEST_ONLY=<regex> runs only the matching cases.
    if not re.search(os.environ.get("DOTFILES_TEST_ONLY", ""), name):
        return
    try:
        test()
    except Exception as exc:
        FAIL += 1
        print(f"FAIL  {name}: {exc}")
    else:
        PASS += 1
        print(f"PASS  {name}")


def init_repo(path):
    path.mkdir(parents=True)
    subprocess.run(["git", "init", "-q", str(path)], check=True)
    subprocess.run(
        ["git", "-C", str(path), "commit", "--allow-empty", "-qm", "test: init"],
        check=True,
        env={
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
        },
    )


def codex_route():
    return agent_runtime.resolve_route(
        "codex",
        "implementation",
        capabilities={
            "models": {
                "gpt-5.6-terra": {
                    "status": "available",
                    "efforts": ["low", "medium", "high", "xhigh"],
                }
            }
        },
    )


def ship_route():
    return agent_runtime.resolve_route(
        "claude",
        "reviewer",
        capabilities={"models": {"opus": {"status": "available", "efforts": ["high"]}}},
    )


def claude_route():
    return agent_runtime.resolve_route(
        "claude",
        "implementation",
        capabilities={
            "models": {
                "sonnet": {
                    "status": "available",
                    "efforts": ["medium", "high"],
                }
            }
        },
    )


def fake_herdr(path):
    body = r'''#!/usr/bin/env python3
import json
import os
import re
import shlex
import sys
from pathlib import Path

args = sys.argv[1:]
log = Path(os.environ["FAKE_HERDR_LOG"])
with log.open("a") as stream:
    stream.write(json.dumps(args) + "\n")
mode = os.environ.get("FAKE_HERDR_MODE", "ok")
# Modes where `agent prompt --wait` reports a timeout; the following
# `agent get` is then the adapter's reconciliation poll.
timeout_modes = (
    "prompt-timeout",
    "prompt-timeout-idle",
    "prompt-timeout-poll-fails",
    "prompt-timeout-blocked",
    "prompt-timeout-done",
    "prompt-refused-blocked",
)
pane = os.environ["FAKE_PANE"]
workspace = os.environ["FAKE_WORKSPACE"]
cwd = os.environ["FAKE_CWD"]
if args[:2] == ["pane", "get"]:
    if mode == "malformed-pane":
        print("not json")
        raise SystemExit(0)
    if mode == "wrong-pane":
        cwd = os.environ["FAKE_WRONG_CWD"]
    print(json.dumps({"id": "fake", "result": {"type": "pane_info", "pane": {
        "pane_id": pane, "workspace_id": workspace, "cwd": cwd,
        "terminal_id": "t1", "tab_id": "tab1", "focused": False,
        "agent_status": "idle", "revision": 1}}}))
elif args[:2] == ["pane", "process-info"]:
    # Herdr state that changes while settle reads this pane's processes.
    if mode == "process-info-root-vanishes":
        ppath = Path(os.environ["FAKE_PANES"])
        ppath.write_text(json.dumps([p for p in json.loads(ppath.read_text())
                                     if p["pane_id"] != "w1:p1"]))
    elif mode in ("process-info-occupant-appears", "process-info-malformed-appears"):
        target = args[args.index("--pane") + 1]
        newcomer = ({"name": "newcomer", "pane_id": target, "workspace_id": "w1",
                     "agent_status": "working"}
                    if mode == "process-info-occupant-appears" else {"name": "ghost"})
        apath = Path(os.environ["FAKE_AGENTS"])
        apath.write_text(json.dumps(json.loads(apath.read_text()) + [newcomer]))
    if mode == "process-info-empty-foreground":
        # herdr's real shape when process enumeration fails: a valid
        # shell_pid but no foreground entries.
        foreground = []
    elif mode == "process-info-foreground-busy":
        # A pid other than the pane's shell -- a user's vim or test run.
        foreground = [{"pid": 202, "name": "vim", "cwd": cwd}]
    elif mode == "process-info-claude-then-shell":
        cpath = Path(os.environ["FAKE_PROCESS_INFO_COUNT"])
        seen = int(cpath.read_text()) if cpath.exists() else 0
        cpath.write_text(str(seen + 1))
        foreground = ([{"pid": 202, "name": "2.1.321", "argv0": "claude",
                        "cmdline": "claude --model opus", "cwd": cwd}] if seen < 1
                      else [{"pid": 101, "name": "zsh", "cwd": cwd}])
    elif mode == "process-info-runtime-after-start":
        started = any(json.loads(line)[:2] == ["agent", "start"]
                      for line in log.read_text().splitlines())
        foreground = ([{"pid": 202, "name": "2.1.321", "argv0": "claude",
                        "cmdline": "claude --model opus", "cwd": cwd}] if started
                      else [{"pid": 101, "name": "zsh", "cwd": cwd}])
    elif mode == "shell-starting":
        # A fresh split pane: the first two reads show a not-yet-ready shell.
        cpath = Path(os.environ["FAKE_PROCESS_INFO_COUNT"])
        seen = int(cpath.read_text()) if cpath.exists() else 0
        cpath.write_text(str(seen + 1))
        foreground = ([{"pid": 303, "name": "zsh", "cwd": cwd}] if seen < 2
                      else [{"pid": 101, "name": "zsh", "cwd": cwd}])
    else:
        foreground = [{"pid": 101, "name": "zsh", "cwd": cwd}]
    print(json.dumps({"id": "fake", "result": {
        "type": "pane_process_info", "process_info": {
        "pane_id": pane, "shell_pid": 101,
        "foreground_processes": foreground}}}))
elif args[:2] == ["pane", "read"]:
    if mode == "omz-prompt-shell":
        print("[oh-my-zsh] Would you like to update? [Y/n] ")
        raise SystemExit(0)
    if mode == "omz-prompt-read-fails":
        raise SystemExit(1)
    if mode == "exit-background-prose":
        print("A background task is currently running in this project.")
        raise SystemExit(0)
    if mode in ("exit-menu", "exit-blocked", "exit-transport-fail", "exit-malformed-reply",
                "exit-occupant-changed", "exit-malformed-success", "exit-coded-reply-no-id",
                "exit-timeout-menu", "exit-not-running-sticky", "exit-not-found-sticky"):
        if mode == "exit-occupant-changed":
            # The row's agent exits and a replacement occupies the pane
            # during this read -- simulates the race the pre-read snapshot
            # cannot see.
            apath = Path(os.environ["FAKE_AGENTS"])
            agents = json.loads(apath.read_text())
            for a in agents:
                if a["pane_id"] == args[2]:
                    a["name"] = "replacement-agent"
            apath.write_text(json.dumps(agents))
        print("Background tasks are still running\n1. Exit anyway\n2. Cancel")
        raise SystemExit(0)
    count = Path(os.environ["FAKE_READ_COUNT"])
    current = int(count.read_text()) if count.exists() else 0
    count.write_text(str(current + 1))
    initial_review = (
        "Hooks need review\n"
        "1 hook is new or changed.\n"
        "Hooks can run outside the sandbox after you trust\n"
        "1. Review hooks\n"
        "2. Trust all and continue\n"
        "3. Continue without trusting (hooks won't run)\n"
        "Press enter to confirm or esc to go back"
    )
    if mode == "hook-review-required":
        print("shell prompt" if current == 0 else initial_review)
    elif mode == "stale-hook-review":
        print(initial_review if current == 0 else f"{initial_review}\nCodex ready")
    else:
        print("shell prompt" if current == 0 else "shell prompt\nCodex ready")
elif args[:2] == ["pane", "run"]:
    command = args[3]
    Path(os.environ["FAKE_COMMAND_ECHO"]).write_text(command + "\n")
    if mode == "source-fails" and command.startswith(". "):
        print(json.dumps({"id": "cli:pane:run",
                          "error": {"code": "pane_gone", "message": "pane closed"}}))
        raise SystemExit(1)
    values = {}
    lines = []
    parts = command.split("; ")
    if command.startswith(". "):
        script = Path(shlex.split(command)[1])
        text = script.read_text()
        Path(os.environ["FAKE_PREP_COPY"]).write_text(text)
        parts = text.splitlines()
    for part in parts:
        words = shlex.split(part)
        if words[0] == "unset":
            if words[1] != "-f":
                values[words[1]] = "__UNSET__"
        elif words[0] == "export":
            key, value = words[1].split("=", 1)
            values[key] = value
        elif words[0] == "printf":
            if words[1] == "%s%s\\n":
                lines.append(words[2] + words[3])
                continue
            match = re.fullmatch(r"(HERDR_ACCOUNT_[0-9a-f]+):([A-Z_]+)=%s\\n", words[1])
            if match is None:
                raise SystemExit("invalid account probe")
            key = match.group(2)
            if key == "RUNTIME_BINARY":
                value = str(Path(os.environ["FAKE_RUNTIME_DIR"]).resolve() / os.environ.get("FAKE_RUNTIME", "codex"))
                if mode == "wrong-runtime-binary":
                    value = "/wrong/codex"
            elif key == "GH":
                value = values.get("PATH", "").split(":", 1)[0] + "/gh"
                if mode == "unarmed-gh":
                    value = "/opt/homebrew/bin/gh"
            else:
                value = "wrong" if mode == "wrong-shell-env" else values[key]
            lines.append(f"{match.group(1)}:{key}={value}")
    Path(os.environ["FAKE_ENV_OUTPUT"]).write_text("\n".join(lines) + "\n")
    # Native protocol 20 pane run acknowledges success with empty stdout.
elif args[:2] == ["pane", "wait-output"]:
    count_file = Path(os.environ["FAKE_WAIT_COUNT"])
    waits = int(count_file.read_text()) if count_file.exists() else 0
    count_file.write_text(str(waits + 1))
    if mode in ("dead-shell", "omz-prompt-shell", "omz-prompt-read-fails") or (mode == "slow-shell" and waits < 2):
        print(json.dumps({"id": "cli:pane:wait-output",
                          "error": {"code": "timeout", "message": "no match"}}))
        raise SystemExit(1)
    text = Path(os.environ["FAKE_ENV_OUTPUT"]).read_text()
    match_text = args[args.index("--match") + 1]
    if mode == "shell-echo-before-output":
        command_echo = Path(os.environ["FAKE_COMMAND_ECHO"]).read_text()
        if match_text in command_echo:
            text = command_echo
    matched_line = next(
        (line for line in text.splitlines() if match_text in line), ""
    )
    print(json.dumps({"id": "fake", "result": {"type": "output_matched",
        "pane_id": pane, "revision": 2, "matched_line": matched_line,
        "read": {"pane_id": pane, "workspace_id": workspace, "tab_id": "tab1",
        "source": "recent_unwrapped", "format": "plain", "text": text,
        "revision": 2, "truncated": False}}}))
elif args[:2] == ["agent", "start"]:
    task = json.loads(Path(os.environ["FAKE_TASK_FILE"]).read_text())
    latest = task["workers"][-1]
    Path(os.environ["FAKE_ATTEMPT_SEEN"]).write_text(
        "yes" if latest["status"] == "starting" else "no"
    )
    if mode == "start-fail":
        print(json.dumps({"error": "agent_not_ready"}), file=sys.stderr)
        raise SystemExit(1)
    runtime = args[args.index("--kind") + 1]
    native = [runtime, *args[args.index("--") + 1:]]
    print(json.dumps({"id": "fake", "result": {"type": "agent_started", "argv": native, "agent": {
        "name": os.environ["FAKE_AGENT"], "pane_id": pane, "agent": runtime,
        "agent_status": "idle", "interactive_ready": True, "launch_pending": False,
        "terminal_id": "t1", "workspace_id": workspace, "tab_id": "tab1",
        "focused": False, "revision": 2}}}))
elif args[:2] == ["agent", "get"] and os.environ.get("FAKE_AGENT_GET_FROM_LIST") == "1":
    apath = Path(os.environ["FAKE_AGENTS"])
    agents = json.loads(apath.read_text())
    if mode == "exit-slow" and Path(os.environ["FAKE_EXIT_SEEN"]).exists():
        cpath = Path(os.environ["FAKE_POST_EXIT_GETS"])
        gets = (int(cpath.read_text()) if cpath.exists() else 0) + 1
        cpath.write_text(str(gets))
        if gets >= 3:
            agents = [a for a in agents if a["name"] != args[2]]
            apath.write_text(json.dumps(agents))
    if mode == "exit-agent-reappears":
        # The /exit reply removes the row's agent; it reappears on the 4th
        # read: entry read, menu check, the first _await_gone poll (gone),
        # then the post-exit re-check this mode exercises.
        cpath = Path(os.environ["FAKE_AGENT_LIST_COUNT"])
        gets = (int(cpath.read_text()) if cpath.exists() else 0) + 1
        cpath.write_text(str(gets))
        removed_path = Path(os.environ["FAKE_REMOVED_AGENT"])
        if gets >= 4 and removed_path.exists():
            removed = json.loads(removed_path.read_text())
            if not any(a["name"] == removed["name"] for a in agents):
                agents = agents + [removed]
                apath.write_text(json.dumps(agents))
    gone = json.loads(os.environ.get("FAKE_AGENT_GET_GONE", "[]"))
    entry = next((a for a in agents if isinstance(a, dict) and a.get("name") == args[2]), None)
    if args[2] in gone or entry is None:
        print(json.dumps({"id": "cli:agent:get",
                          "error": {"code": "agent_not_found",
                                    "message": f"agent target {args[2]} not found"}}),
              file=sys.stderr)
        raise SystemExit(1)
    print(json.dumps({"id": "fake", "result": {"type": "agent_info", "agent": entry}}))
elif args[:2] == ["agent", "get"]:
    observed_pane = "w9:p9" if mode == "stale-agent" else pane
    busy = mode == "agent-busy"
    # The reconciliation re-poll is the SECOND agent get in a launch: the first
    # is the pre-prompt readiness probe, which must keep answering idle. The
    # prompt branch drops a marker, so this branch can tell them apart.
    reconciling = (
        mode in timeout_modes and Path(os.environ["FAKE_PROMPT_SEEN"]).exists()
    )
    if reconciling and mode == "prompt-timeout-poll-fails":
        print(json.dumps({"error": "server_not_running"}), file=sys.stderr)
        raise SystemExit(1)
    if reconciling:
        status = {
            "prompt-timeout-idle": "idle",
            "prompt-timeout-blocked": "blocked",
            "prompt-timeout-done": "done",
            # A refused submission whose agent then starts an unrelated turn:
            # only the error code proves nothing was delivered.
            "prompt-refused-blocked": "working",
        }.get(mode, "working")
        print(json.dumps({"id": "fake", "result": {"type": "agent_info", "agent": {
            "name": os.environ["FAKE_AGENT"], "pane_id": pane,
            "agent": os.environ.get("FAKE_RUNTIME", "codex"),
            "agent_status": status, "interactive_ready": status == "idle",
            "launch_pending": False,
            "terminal_id": "t1", "workspace_id": workspace, "tab_id": "tab1",
            "focused": False, "revision": 4}}}))
        raise SystemExit(0)
    if mode == "agent-done":
        print(json.dumps({"id": "fake", "result": {"type": "agent_info", "agent": {
            "name": os.environ["FAKE_AGENT"], "pane_id": pane,
            "agent": os.environ.get("FAKE_RUNTIME", "codex"),
            "agent_status": "done", "interactive_ready": True,
            "launch_pending": False, "terminal_id": "t1", "workspace_id": workspace,
            "tab_id": "tab1", "focused": False, "revision": 5}}}))
        raise SystemExit(0)
    print(json.dumps({"id": "fake", "result": {"type": "agent_info", "agent": {
        "name": os.environ["FAKE_AGENT"], "pane_id": observed_pane,
        "agent": os.environ.get("FAKE_RUNTIME", "codex"),
        "agent_status": "working" if busy else "idle",
        "interactive_ready": not busy, "launch_pending": busy,
        "terminal_id": "t1", "workspace_id": workspace, "tab_id": "tab1",
        "focused": False, "revision": 2}}}))
elif args[:2] == ["agent", "prompt"]:
    if len(args) > 3 and args[3] == "/exit":
        if mode == "exit-blocked":
            # herdr refuses to deliver /exit because the agent already has an
            # unrelated prompt open; nothing was written, so the agent stays.
            print(json.dumps({"id": "fake", "error": {"code": "agent_blocked"}}))
            raise SystemExit(0)
        if mode == "exit-transport-fail":
            # A transport-level failure (herdr crashed/never ran): no JSON
            # envelope at all, just a nonzero exit. /exit delivery is
            # unconfirmed, unlike agent_prompt_stalled below.
            print("herdr crashed", file=sys.stderr)
            raise SystemExit(1)
        if mode == "exit-malformed-reply":
            # herdr exits 0 but the reply is not a recognized structured
            # error (no "id", no "error.code", or plain garbage) -- delivery
            # is just as unconfirmed as a transport failure.
            print("not json")
            raise SystemExit(0)
        if mode == "exit-coded-reply-no-id":
            # A recognized code (timeout) but no "id" -- structurally
            # incomplete, unlike every genuine reply this fixture generates.
            # result_object must not surface a code from a body this bare.
            print(json.dumps({"error": {"code": "timeout"}}))
            raise SystemExit(0)
        if mode == "exit-malformed-success":
            # herdr exits 0 with a well-formed envelope, but the result is
            # not the agent_prompted shape that proves /exit was actually
            # delivered -- structurally valid JSON, not proof of delivery.
            print(json.dumps({"id": "fake", "result": {}}))
            raise SystemExit(0)
        if mode == "exit-timeout-menu":
            # An id-bearing timeout envelope at exit 0, delivered while the
            # pane shows the real exit menu -- the realistic route to it.
            print(json.dumps({"id": "fake", "error": {"code": "timeout"}}))
            raise SystemExit(0)
        if mode == "exit-stalled-exit1":
            # Live herdr writes this shape to stderr at a nonzero exit, not
            # only the exit-0 envelope every other mode here simulates.
            apath = Path(os.environ["FAKE_AGENTS"])
            apath.write_text(json.dumps([a for a in json.loads(apath.read_text())
                                         if a["name"] != args[2]]))
            print(json.dumps({"id": "cli:agent:prompt",
                              "error": {"code": "agent_prompt_stalled"}}),
                  file=sys.stderr)
            raise SystemExit(1)
        if mode in ("exit-not-running", "exit-not-found",
                    "exit-not-running-sticky", "exit-not-found-sticky"):
            # herdr's structured error on stderr at exit 1. not_running: the
            # agent left the pane during --wait; not_found: it was gone at
            # call time. The sticky variants leave the agent listed.
            apath = Path(os.environ["FAKE_AGENTS"])
            if not mode.endswith("-sticky"):
                apath.write_text(json.dumps([a for a in json.loads(apath.read_text())
                                             if a["name"] != args[2]]))
            code = "agent_not_found" if "not-found" in mode else "agent_not_running"
            print(json.dumps({"id": "cli:agent:prompt",
                              "error": {"code": code, "message": code}}),
                  file=sys.stderr)
            raise SystemExit(1)
        if mode == "exit-slow":
            Path(os.environ["FAKE_EXIT_SEEN"]).write_text("yes")
        if mode not in ("exit-menu", "exit-sticky", "exit-occupant-changed",
                        "exit-background-prose", "exit-slow"):
            apath = Path(os.environ["FAKE_AGENTS"])
            agents = json.loads(apath.read_text())
            if mode == "exit-agent-reappears":
                removed = next(a for a in agents if a["name"] == args[2])
                Path(os.environ["FAKE_REMOVED_AGENT"]).write_text(json.dumps(removed))
            apath.write_text(json.dumps([a for a in agents if a["name"] != args[2]]))
        print(json.dumps({"id": "fake", "error": {"code": "agent_prompt_stalled"}}))
        raise SystemExit(0)
    if mode in timeout_modes:
        # herdr reports a --wait timeout as an error envelope at exit 0.
        Path(os.environ["FAKE_PROMPT_SEEN"]).write_text("yes")
        code = ("agent_blocked" if mode == "prompt-refused-blocked" else "timeout")
        print(json.dumps({"id": "fake", "error": {"code": code,
            "message": "timed out waiting for agent state"}}))
        raise SystemExit(0)
    if mode == "prompt-reject":
        print(json.dumps({"error": "not_idle"}), file=sys.stderr)
        raise SystemExit(1)
    if mode == "prompt-blocked-exit1":
        # herdr refuses a submission at a nonzero exit with an id-bearing
        # envelope on stderr, not only the exit-0 error shape.
        print(json.dumps({"id": "cli:agent:prompt", "error": {"code": "agent_blocked"}}),
              file=sys.stderr)
        raise SystemExit(1)
    if mode == "prompt-nonprompted":
        print(json.dumps({"id": "fake", "result": {"type": "agent_info"}}))
        raise SystemExit(0)
    print(json.dumps({"id": "fake", "result": {"type": "agent_prompted", "agent": {
        "name": os.environ["FAKE_AGENT"], "pane_id": pane,
        "agent": os.environ.get("FAKE_RUNTIME", "codex"),
        "agent_status": "working", "interactive_ready": True, "launch_pending": False,
        "terminal_id": "t1", "workspace_id": workspace, "tab_id": "tab1",
        "focused": False, "revision": 3}}}))
elif args[:2] == ["pane", "report-metadata"]:
    if mode == "metadata-fail":
        print(json.dumps({"error": "presentation_unsupported"}), file=sys.stderr)
        raise SystemExit(1)
    # herdr 0.9.1's own rule and reply, recorded by a live probe 2026-09-29.
    if "--ttl-ms" in args and int(args[args.index("--ttl-ms") + 1]) > 86400000:
        print('{"error":{"code":"invalid_metadata_ttl",'
              '"message":"metadata ttl_ms must be 86400000 or less"},"id":"cli:request"}',
              file=sys.stderr)
        raise SystemExit(1)
    # Mutation success is established by the exit status; no result body is required.
elif args[:2] == ["agent", "list"]:
    if mode == "agent-list-fail":
        print('{"error":{"code":"internal","message":"agent list failed"},"id":"cli:agent:list"}',
              file=sys.stderr)
        raise SystemExit(1)
    agents = json.loads(Path(os.environ["FAKE_AGENTS"]).read_text())
    # Reported only by `agent list`, so other handlers never parse them.
    agents = agents + json.loads(os.environ.get("FAKE_AGENT_LIST_EXTRA", "[]"))
    print(json.dumps({"id": "fake", "result": {"type": "agent_list", "agents": agents}}))
elif args[:2] == ["pane", "list"]:
    ws = args[args.index("--workspace") + 1]
    closed_path = Path(os.environ["FAKE_PANES"] + ".closed")
    if closed_path.exists() and ws in json.loads(closed_path.read_text()):
        # Live herdr 0.9.1 reply for a closed or unknown workspace (probe 2026-10-09).
        print(json.dumps({"error": {"code": "workspace_not_found",
                                    "message": f"workspace {ws} not found"},
                          "id": "cli:pane:list"}), file=sys.stderr)
        raise SystemExit(1)
    panes = [p for p in json.loads(Path(os.environ["FAKE_PANES"]).read_text())
             if p["workspace_id"] == ws]
    print(json.dumps({"id": "fake", "result": {"type": "pane_list", "panes": panes}}))
elif args[:2] == ["pane", "close"]:
    if mode == "pane-close-fail-second":
        count_path = Path(os.environ["FAKE_HERDR_LOG"] + ".close-count")
        closes = int(count_path.read_text()) if count_path.exists() else 0
        count_path.write_text(str(closes + 1))
        if closes == 1:
            print(json.dumps({"id": "cli:pane:close",
                              "error": {"code": "server_unavailable", "message": "fake"}}),
                  file=sys.stderr)
            raise SystemExit(1)
    path = Path(os.environ["FAKE_PANES"])
    path.write_text(json.dumps([p for p in json.loads(path.read_text())
                                if p["pane_id"] != args[2]]))
    apath = Path(os.environ["FAKE_AGENTS"])
    apath.write_text(json.dumps([a for a in json.loads(apath.read_text())
                                 if a["pane_id"] != args[2]]))
    print(json.dumps({"id": "fake", "result": {"type": "ok"}}))
elif args[:2] == ["agent", "send-keys"]:
    target = args[2]
    apath = Path(os.environ["FAKE_AGENTS"])
    agents = json.loads(apath.read_text())
    if not any(a["name"] == target for a in agents):
        # Live herdr 0.9.1 writes this to stderr at exit 1, not the exit-0
        # envelope shape (verified against the installed CLI).
        print(json.dumps({"id": "cli:agent:send-keys",
                          "error": {"code": "agent_not_found",
                                    "message": f"agent target {target} not found"}}),
              file=sys.stderr)
        raise SystemExit(1)
    if mode in ("exit-menu", "exit-timeout-menu") and args[3:] == ["1", "enter"]:
        apath.write_text(json.dumps([a for a in agents if a["name"] != target]))
elif args[:2] == ["workspace", "close"]:
    ws = args[2]
    closed_path = Path(os.environ["FAKE_PANES"] + ".closed")
    closed = json.loads(closed_path.read_text()) if closed_path.exists() else []
    closed_path.write_text(json.dumps(closed + [ws]))
    # Live herdr forgets the workspace too, so a later `workspace get` misses it.
    wpath = Path(os.environ["FAKE_WORKSPACES"])
    spaces = (json.loads(wpath.read_text()) if wpath.exists() else
              [{"workspace_id": workspace, "label": "td-a",
                "worktree": {"checkout_path": cwd}}])
    wpath.write_text(json.dumps([w for w in spaces if w["workspace_id"] != ws]))
    ppath = Path(os.environ["FAKE_PANES"])
    ppath.write_text(json.dumps([p for p in json.loads(ppath.read_text())
                                 if p["workspace_id"] != ws]))
    apath = Path(os.environ["FAKE_AGENTS"])
    apath.write_text(json.dumps([a for a in json.loads(apath.read_text())
                                 if a.get("workspace_id") != ws]))
    if mode == "workspace-close-lost-reply":
        # The close lands, then the reply is lost.
        print(json.dumps({"id": "cli:workspace:close",
                          "error": {"code": "server_unavailable", "message": "fake"}}),
              file=sys.stderr)
        raise SystemExit(1)
    print(json.dumps({"id": "fake", "result": {"type": "ok"}}))
elif args[:2] == ["worktree", "open"]:
    # Undocumented reply shape: the adapter never reads it, only lists workspaces after.
    if mode != "open-adds-nothing":
        new_ws = os.environ.get("FAKE_OPEN_WS", "w7")
        wpath = Path(os.environ["FAKE_WORKSPACES"])
        spaces = json.loads(wpath.read_text()) if wpath.exists() else []
        wpath.write_text(json.dumps(spaces + [{
            "workspace_id": new_ws, "label": "reopened",
            "worktree": {"checkout_path": args[args.index("--path") + 1]}}]))
        ppath = Path(os.environ["FAKE_PANES"])
        panes = json.loads(ppath.read_text()) if ppath.exists() else []
        ppath.write_text(json.dumps(panes + [
            {"pane_id": f"{new_ws}:p1", "workspace_id": new_ws}]))
    print(json.dumps({"id": "fake", "result": {"type": "worktree_opened"}}))
elif args[:1] == ["workspace"] and args[1:2] in (["get"], ["list"], ["rename"]):
    wpath = Path(os.environ["FAKE_WORKSPACES"])
    spaces = (json.loads(wpath.read_text()) if wpath.exists() else
              [{"workspace_id": workspace, "label": "td-a",
                "worktree": {"checkout_path": cwd}}])
    verb = args[1]
    if verb == "list":
        if mode == "list-fail":
            print(json.dumps({"id": "cli:workspace:list",
                              "error": {"code": "server_unavailable", "message": "fake"}}),
                  file=sys.stderr)
            raise SystemExit(1)
        print(json.dumps({"id": "cli:workspace:list",
                          "result": {"type": "workspace_list", "workspaces": spaces}}))
        raise SystemExit(0)
    match = [w for w in spaces if w["workspace_id"] == args[2]]
    if verb == "rename" and mode == "rename-hang":
        import time
        time.sleep(float(os.environ.get("FAKE_HANG_SECS", "3")))
    if verb == "get" and mode == "workspace-get-fail":
        print(json.dumps({"id": "cli:workspace:get",
                          "error": {"code": "server_unavailable", "message": "fake"}}),
              file=sys.stderr)
        raise SystemExit(1)
    if not match or (verb == "rename" and mode == "rename-fail"):
        code = "rename_refused" if match else "workspace_not_found"
        print(json.dumps({"id": f"cli:workspace:{verb}",
                          "error": {"code": code, "message": "fake"}}), file=sys.stderr)
        raise SystemExit(1)
    if verb == "rename":
        # Live herdr joins every trailing word into the label.
        match[0]["label"] = " ".join(args[3:])
        wpath.write_text(json.dumps(spaces))
    print(json.dumps({"id": f"cli:workspace:{verb}",
                      "result": {"type": "workspace_info", "workspace": match[0]}}))
else:
    print(json.dumps({"error": "unexpected", "args": args}), file=sys.stderr)
    raise SystemExit(2)
'''
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class Fixture:
    def __init__(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.old_env = dict(os.environ)
        self.home = self.root / "home"
        self.repo = self.home / "Git" / "personal" / "project"
        init_repo(self.repo)
        os.environ.update(
            {
                "HOME": str(self.home),
                "HERDR_ENV": "1",
                "HERDR_COORDINATION_ROOT": str(self.root / "coordination"),
            }
        )
        os.environ.pop("CLAUDE_CONFIG_DIR", None)
        context = core.repository_context(self.repo)
        self.slug = core.repo_slug("", context["common_dir"])
        self.rd = self.home / ".claude" / "herdr-orch" / self.slug
        (self.rd / "tasks").mkdir(parents=True)
        self.task_file = self.rd / "tasks" / "td-a.json"
        self.task_file.write_text(
            json.dumps(
                {
                    "v": 1,
                    "task_id": "td-a",
                    "repo_slug": self.slug,
                    "branch": context["branch"],
                    "worktree": str(self.repo.resolve()),
                    "base_sha": context["head"],
                    "status": "in-progress",
                    "workers": [],
                }
            )
        )
        fence = core.claim_owner(
            self.rd,
            "S",
            "host",
            1,
            context=context,
            expected_slug=self.slug,
        )
        assert fence == 1, fence
        self.bin = self.root / "herdr"
        fake_herdr(self.bin)
        self.runtime_dir = self.root / "runtime bin"
        self.runtime_dir.mkdir()
        for runtime in ("claude", "codex"):
            executable = self.runtime_dir / runtime
            executable.write_text("#!/bin/sh\nexit 0\n")
            executable.chmod(0o700)
        self.log = self.root / "calls.jsonl"
        self.env = {
            **os.environ,
            "PATH": str(self.runtime_dir) + os.pathsep + os.environ.get("PATH", os.defpath),
            "FAKE_RUNTIME_DIR": str(self.runtime_dir),
            "FAKE_HERDR_LOG": str(self.log),
            "FAKE_HERDR_MODE": "ok",
            "FAKE_PANE": "w1:p1",
            "FAKE_WORKSPACE": "w1",
            # This fixture simulates a session in pane w1:p1, workspace w1
            # (see FAKE_PANE/FAKE_WORKSPACE above); a native emit-done/
            # emit-review call this fixture drives must present that same
            # pane, or the provenance guard refuses it as a foreign pane.
            "HERDR_PANE_ID": "w1:p1",
            "HERDR_WORKSPACE_ID": "w1",
            "FAKE_CWD": str(self.repo.resolve()),
            "FAKE_WRONG_CWD": str(self.root / "other"),
            "FAKE_READ_COUNT": str(self.root / "read-count"),
            "FAKE_ATTEMPT_SEEN": str(self.root / "attempt-seen"),
            "FAKE_PROMPT_SEEN": str(self.root / "prompt-seen"),
            "FAKE_TASK_FILE": str(self.task_file),
            "FAKE_AGENT": "impl-td-a",
            "FAKE_ENV_OUTPUT": str(self.root / "env-output"),
            "FAKE_COMMAND_ECHO": str(self.root / "command-echo"),
            "FAKE_PREP_COPY": str(self.root / "prep-copy"),
            "FAKE_WAIT_COUNT": str(self.root / "wait-count"),
            "FAKE_AGENTS": str(self.root / "agents.json"),
            "FAKE_PANES": str(self.root / "panes.json"),
            "FAKE_REMOVED_AGENT": str(self.root / "removed-agent.json"),
            "FAKE_AGENT_LIST_COUNT": str(self.root / "agent-list-count"),
            "FAKE_PROCESS_INFO_COUNT": str(self.root / "process-info-count"),
            "FAKE_EXIT_SEEN": str(self.root / "exit-seen"),
            "FAKE_POST_EXIT_GETS": str(self.root / "post-exit-gets"),
            "FAKE_WORKSPACES": str(self.root / "workspaces.json"),
        }

    def close(self):
        os.environ.clear()
        os.environ.update(self.old_env)
        self.temp.cleanup()

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def launch(self, sandbox="workspace-write", route=None, **kwargs):
        return herdr_dispatch.launch(
            repo_slug=self.slug,
            task_id="td-a",
            session="S",
            fence=1,
            workspace_id="w1",
            pane_id="w1:p1",
            phase="implement",
            agent="impl-td-a",
            route=route or codex_route(),
            cwd=self.repo,
            sandbox=sandbox,
            prompt="brief $HOME; `literal`",
            herdr_cli=str(self.bin),
            env=self.env,
            start_timeout_ms=4000,
            prompt_timeout_ms=1000,
            **kwargs,
        )

    def reprompt(self, launch_id, prompt="incorporate the review findings",
                 fence=1, prompt_timeout_ms=1000, **kwargs):
        return herdr_dispatch.reprompt(
            repo_slug=self.slug,
            task_id="td-a",
            session="S",
            fence=fence,
            workspace_id="w1",
            launch_id=launch_id,
            phase="implement",
            cwd=self.repo,
            prompt=prompt,
            runtime="codex",
            herdr_cli=str(self.bin),
            env=self.env,
            prompt_timeout_ms=prompt_timeout_ms,
            **kwargs,
        )

    def settle_state(self, workers, status, agents, panes, review=None):
        task = json.loads(self.task_file.read_text())
        task.update(status=status, workers=workers)
        self.task_file.write_text(json.dumps(task))
        if review is not None:
            (self.rd / "tasks" / "td-a.review.json").write_text(json.dumps(review))
        self.env["FAKE_AGENT_GET_FROM_LIST"] = "1"
        Path(self.env["FAKE_AGENTS"]).write_text(json.dumps(agents))
        Path(self.env["FAKE_PANES"]).write_text(json.dumps(panes))

    def settle(self, launch_id):
        return herdr_dispatch.settle(
            repo_slug=self.slug, task_id="td-a", session="S", fence=1,
            workspace_id="w1", launch_id=launch_id, cwd=self.repo,
            herdr_cli=str(self.bin), env=self.env)

    def sweep(self):
        return herdr_dispatch.sweep(
            repo_slug=self.slug, task_id="td-a", session="S", fence=1,
            workspace_id="w1", cwd=self.repo, herdr_cli=str(self.bin), env=self.env)

    def worker_records(self):
        return json.loads(self.task_file.read_text())["workers"]

    def prompt_calls(self):
        return [c for c in self.calls() if c[:2] == ["agent", "prompt"]]


def bound_task_record(fixture, context, **extra):
    return {
        "v": 1,
        "task_id": "td-a",
        "repo_slug": fixture.slug,
        "branch": context["branch"],
        "worktree": str(fixture.lead_ws.resolve()),
        "base_sha": context["head"],
        "status": "in-progress",
        "workers": [],
        **extra,
    }


class LeadFixture(Fixture):
    """A claimed dispatch binding whose lead launches into its linked worktree.

    The gate record and capability marker are seeded the way the core suite's
    lead checks seed them inline; the binding, lead lease, and bound task
    record are produced by the real core CLI.
    """

    def __init__(self, **task_extra):
        super().__init__()
        self.lead_ws = self.root / "lead-ws"
        subprocess.run(
            ["git", "-C", str(self.repo), "worktree", "add", "-q", str(self.lead_ws)],
            check=True,
        )
        self.lead_context = core.repository_context(self.lead_ws)
        scope = core.account_scope(self.repo, "claude")
        core.write_json_atomic(self.rd / "task-lead-gate.json", {
            "schema_version": 1, "repo_slug": self.slug, "repo_id": None,
            "account_id": scope["account_id"], "enabled": True,
        })
        marker = self.home / ".claude" / "skills" / "herdr-orchestration" / "SKILL.md"
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text(
            '<!-- herdr-capabilities: {"marker_version":1,"capability":1} -->\n'
        )
        self.binding = self.core(
            "issue-binding", "--session", "S", "--fence", "1", "--task-id", "td-a",
            "--workspace-root", str(self.lead_ws), "--expected-session", "LS",
            repo_path=self.repo,
        ).strip()
        self.lead_fence = int(self.core(
            "claim-owner", "--session", "LS", "--host", "host", "--pid", "2",
            "--control-tier", "lead", "--workspace-root", str(self.lead_ws),
            "--binding", self.binding, repo_path=self.repo,
        ).strip())
        self.bound_task_file = self.rd / "leads" / self.binding / "tasks" / "td-a.json"
        self.write_bound_task(bound_task_record(self, self.lead_context, **task_extra))
        self.env.update({
            "FAKE_CWD": str(self.lead_ws.resolve()),
            "FAKE_TASK_FILE": str(self.bound_task_file),
        })

    def core(self, verb, *args, repo_path):
        process = subprocess.run(
            [sys.executable, str(Path(core.__file__).resolve()), verb,
             "--repo-slug", self.slug, "--repo-path", str(repo_path), *args],
            capture_output=True, text=True, env=self.env, check=False,
        )
        assert process.returncode == 0, (verb, process.stderr)
        return process.stdout

    def write_bound_task(self, record):
        self.core(
            "write-task", "--session", "LS", "--fence", str(self.lead_fence),
            "--binding", self.binding, "--task-id", "td-a",
            "--json", json.dumps(record), repo_path=self.lead_ws,
        )

    def bound_workers(self):
        return json.loads(self.bound_task_file.read_text())["workers"]

    def launch(self, sandbox="workspace-write", route=None, **kwargs):
        # Every identity field is overridable: later tests re-dispatch to a
        # second pane, launch a review agent, or probe a foreign task id.
        options = {
            "session": "LS",
            "fence": self.lead_fence,
            "cwd": self.lead_ws,
            "binding": self.binding,
            "task_id": "td-a",
            "workspace_id": "w1",
            "pane_id": "w1:p1",
            "phase": "implement",
            "agent": "impl-td-a",
            **kwargs,
        }
        return herdr_dispatch.launch(
            repo_slug=self.slug,
            route=route or codex_route(),
            sandbox=sandbox,
            prompt="brief $HOME; `literal`",
            herdr_cli=str(self.bin),
            env=self.env,
            start_timeout_ms=4000,
            prompt_timeout_ms=1000,
            **options,
        )


def test_bound_launch_reserves_before_native_start_and_writes_no_launcher_row():
    fixture = LeadFixture()
    try:
        result = fixture.launch()
        assert result["status"] == "launched", result
        assert (fixture.root / "attempt-seen").read_text() == "yes"
        assert json.loads(fixture.task_file.read_text())["workers"] == []
        rows = fixture.bound_workers()
        assert len(rows) == 1, rows
        row = rows[-1]
        assert row["status"] == "launched", row
        assert result["launch_id"] == row["launch_id"], (result, row)
        for key in core.ATTEMPT_FIELDS:
            assert row.get(key), (key, row)
        assert row["source_head_sha"] == fixture.lead_context["head"], row
        assert row["pane_id"] == "w1:p1" and row["workspace_id"] == "w1", row
        assert row["role"] == "implementation" and row["agent"] == "impl-td-a", row
        assert row["model"] == "gpt-5.6-terra" and row["effort"] == "medium", row
        for key in ("runtime_binary", "started_ns", "capture_before_sha256",
                    "capture_after_sha256", "account_id", "personal",
                    "prompt_state", "prompt_wait"):
            assert key in row, (key, row)
        assert row["prompt_wait"] == "accepted", row
        for key in ("task_id", "repo_slug", "worktree", "branch"):
            assert key not in row, (key, row)
        assert result["completion_candidate"] is False, result
        assert result["completion_authoritative"] is False, result
    finally:
        fixture.close()


def test_bound_cross_scope_fences_refuse_before_start():
    fixture = LeadFixture()
    try:
        # A launcher fence carrying --binding: the core's lead_check refuses.
        try:
            fixture.launch(session="S", fence=1)
        except herdr_dispatch.DispatchError as exc:
            assert "bound record write refused: reserve-dispatch" in str(exc), exc
            assert "lead fence" in str(exc), exc
        else:
            raise AssertionError("launcher fence with --binding was accepted")
        assert fixture.bound_workers() == []
        assert json.loads(fixture.task_file.read_text())["workers"] == []
        assert not any(call[:2] == ["agent", "start"] for call in fixture.calls())
        # A lead fence without --binding: owner_transaction validates against
        # the launcher's owner.json and refuses in-process.
        fixture.task_file.write_text(json.dumps(bound_task_record(fixture, fixture.lead_context)))
        try:
            fixture.launch(binding=None, cwd=fixture.lead_ws)
        except herdr_dispatch.DispatchError as exc:
            assert "missing owner fence" in str(exc), exc
        else:
            raise AssertionError("lead fence without --binding was accepted")
        assert fixture.bound_workers() == []
        assert json.loads(fixture.task_file.read_text())["workers"] == []
        assert not any(call[:2] == ["agent", "start"] for call in fixture.calls())
    finally:
        fixture.close()


def test_bound_start_failure_keeps_pane_outstanding_until_redispatch():
    fixture = LeadFixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "start-fail"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "agent_not_ready" in str(exc), exc
        else:
            raise AssertionError("failed native start was accepted")
        rows = fixture.bound_workers()
        assert len(rows) == 1 and rows[-1]["status"] == "launch_failed", rows
        assert core.outstanding_descendants(fixture.rd, fixture.binding) == ["w1:p1"]
        assert not (fixture.rd / "leads" / fixture.binding / "tasks" / "td-a.done.json").exists()
        # A re-dispatch appends a successor row; the failed pane stops gating.
        fixture.env["FAKE_HERDR_MODE"] = "ok"
        fixture.env["FAKE_PANE"] = "w1:p2"
        for name in ("read-count", "attempt-seen"):
            (fixture.root / name).unlink(missing_ok=True)
        result = fixture.launch(pane_id="w1:p2")
        assert result["status"] == "launched", result
        rows = fixture.bound_workers()
        assert [row["pane_id"] for row in rows] == ["w1:p1", "w1:p2"], rows
        assert rows[0]["status"] == "launch_failed" and rows[1]["status"] == "launched", rows
        assert core.outstanding_descendants(fixture.rd, fixture.binding) == ["w1:p2"]
    finally:
        fixture.close()


def test_launch_records_attempt_before_native_start():
    fixture = Fixture()
    try:
        result = fixture.launch()
        calls = fixture.calls()
        start = next(call for call in calls if call[:2] == ["agent", "start"])
        assert start == [
            "agent",
            "start",
            "impl-td-a",
            "--kind",
            "codex",
            "--pane",
            "w1:p1",
            "--timeout",
            "4000",
            "--",
            "-m",
            "gpt-5.6-terra",
            "-c",
            'model_reasoning_effort="medium"',
            "-c",
            'plugins."atlassian@claude-plugins-official".enabled=false',
            "-c",
            f'shell_environment_policy.set.BASH_ENV="{agent_runtime.GH_SHIM_ANCHOR}"',
            "-C",
            str(fixture.repo),
            "--sandbox",
            "workspace-write",
            "--add-dir",
            str(fixture.rd.resolve()),
            "--add-dir",
            str((fixture.root / "coordination").resolve()),
        ], start
        assert (fixture.root / "attempt-seen").read_text() == "yes"
        task = json.loads(fixture.task_file.read_text())
        attempt = task["workers"][-1]
        assert attempt["status"] == "launched", attempt
        for key in (
            "launch_id",
            "phase",
            "runtime",
            "workspace_id",
            "pane_id",
            "source_head_sha",
        ):
            assert attempt.get(key), (key, attempt)
        assert result["launch_id"] == attempt["launch_id"], result
        assert result["completion_authoritative"] is False, result
        assert result["strict_ready"] is False, result
        assert result["observed_model"] is None, result
        assert result["observed_effort"] is None, result
    finally:
        fixture.close()


def test_runtime_binding_precedes_start_and_records_selected_entry():
    fixture = Fixture()
    try:
        result = fixture.launch()
        expected = str(fixture.runtime_dir.resolve() / "codex")
        task = json.loads(fixture.task_file.read_text())
        assert task["workers"][-1]["runtime_binary"] == expected, task
        script = (fixture.root / "prep-copy").read_text()
        assert "command -v" in script and str(fixture.runtime_dir) in script, script
    finally:
        fixture.close()


def test_missing_or_mismatched_binary_refuses_before_start():
    for mode in ("missing", "wrong-runtime-binary"):
        fixture = Fixture()
        try:
            if mode == "missing":
                fixture.env["PATH"] = str(fixture.root / "missing")
            else:
                fixture.env["FAKE_HERDR_MODE"] = mode
            try:
                fixture.launch()
            except herdr_dispatch.DispatchError as exc:
                assert "runtime" in str(exc), exc
            else:
                raise AssertionError("unverified executable accepted")
            rows = json.loads(fixture.task_file.read_text())["workers"]
            if mode == "missing":
                assert rows == [], rows
            else:
                assert [r["status"] for r in rows] == ["launch_failed"], rows
                assert rows[0]["launch_failed_cause"].startswith(
                    "pane-prep: environment-mismatch: "), rows
            assert not any(call[:2] == ["agent", "start"] for call in fixture.calls())
        finally:
            fixture.close()


def test_runtime_binding_arms_gh_shim_after_runtime_path():
    fixture = Fixture()
    try:
        fixture.launch()
        shim = agent_runtime.GH_SHIM_DIR
        parts = (fixture.root / "prep-copy").read_text().splitlines()
        runtime_path = next(i for i, part in enumerate(parts) if part.startswith("export PATH="))
        assert parts[runtime_path + 1] == f'export PATH={shlex.quote(str(shim))}:"$PATH"', parts
        assert parts[runtime_path + 2] == f'export BASH_ENV="${{BASH_ENV:-{shim}/path.sh}}"', parts
        assert any("GH=%s" in part and "command -v gh" in part for part in parts), parts
    finally:
        fixture.close()


def test_unarmed_gh_refuses_before_start_and_records_the_failed_prep():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "unarmed-gh"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "runtime executable" in str(exc), exc
        else:
            raise AssertionError("a pane whose gh is not the shim was accepted")
        rows = json.loads(fixture.task_file.read_text())["workers"]
        assert [r["status"] for r in rows] == ["launch_failed"], rows
        assert rows[0]["launch_failed_cause"].startswith(
            "pane-prep: environment-mismatch: "), rows
        assert not any(call[:2] == ["agent", "start"] for call in fixture.calls())
    finally:
        fixture.close()


def test_pane_prep_waits_out_a_slow_shell():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "slow-shell"
        result = fixture.launch()
        assert result["status"] == "launched", result
        waits = [c for c in fixture.calls() if c[:2] == ["pane", "wait-output"]]
        assert len(waits) == 4, waits  # 2 timeouts + readiness + prep marker
        runs = [c for c in fixture.calls() if c[:2] == ["pane", "run"]]
        assert runs[0][3].startswith("printf "), runs[0]
        assert runs[1][3].startswith(". "), runs[1]
    finally:
        fixture.close()


def test_pane_prep_dead_shell_records_launch_failed_with_cause():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "dead-shell"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc) == "pane-prep: shell-not-ready", exc
        else:
            raise AssertionError("a shell that never answers must fail the launch")
        rows = fixture.worker_records()
        assert len(rows) == 1, rows
        assert rows[0]["status"] == "launch_failed", rows
        assert rows[0]["launch_failed_cause"].startswith("pane-prep: shell-not-ready"), rows
        assert rows[0]["capture_before_sha256"] is None, rows
        assert [c for c in fixture.calls() if c[:2] == ["agent", "start"]] == []
        runs = [c for c in fixture.calls() if c[:2] == ["pane", "run"]]
        assert len(runs) == 1, runs  # the prep script is never sourced
    finally:
        fixture.close()


def _launch_fails_with_cause(mode, cause):
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = mode
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc) == cause, exc
        else:
            raise AssertionError("a shell that never answers must fail the launch")
        rows = fixture.worker_records()
        assert len(rows) == 1, rows
        assert rows[0]["status"] == "launch_failed", rows
        assert rows[0]["launch_failed_cause"] == cause, rows
    finally:
        fixture.close()


def test_pane_prep_names_an_omz_update_prompt_as_the_shell_not_ready_cause():
    _launch_fails_with_cause("omz-prompt-shell", "pane-prep: shell-not-ready: omz-update-prompt")


def test_pane_prep_keeps_the_plain_shell_not_ready_cause_when_the_pane_read_fails():
    _launch_fails_with_cause("omz-prompt-read-fails", "pane-prep: shell-not-ready")


def test_pane_run_lines_stay_under_max_canon_and_script_is_removed():
    fixture = Fixture()
    try:
        fixture.launch()
        runs = [c for c in fixture.calls() if c[:2] == ["pane", "run"]]
        assert runs, "prep must run"
        for call in runs:
            assert len(call[3].encode()) < 1024, (len(call[3].encode()), call[3][:80])
        prep_dir = fixture.rd / "prep"
        assert not prep_dir.exists() or list(prep_dir.iterdir()) == [], list(prep_dir.iterdir())
        assert "HERDR_READY_" in (fixture.root / "prep-copy").read_text()
    finally:
        fixture.close()


def test_pane_prep_script_write_failure_records_launch_failed():
    fixture = Fixture()
    try:
        (fixture.rd / "prep").write_text("a file where the prep dir belongs")
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc).startswith("pane-prep: script-write: "), exc
        else:
            raise AssertionError("an unwritable prep dir must fail the launch")
        rows = fixture.worker_records()
        assert [r["status"] for r in rows] == ["launch_failed"], rows
        assert rows[0]["launch_failed_cause"].startswith("pane-prep: script-write: "), rows
        assert [c for c in fixture.calls() if c[:2] == ["agent", "start"]] == []
    finally:
        fixture.close()


def test_pane_prep_source_line_failure_records_launch_failed():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "source-fails"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc).startswith("pane-prep: script-source: "), exc
        else:
            raise AssertionError("a failed source line must fail the launch")
        rows = fixture.worker_records()
        assert [r["status"] for r in rows] == ["launch_failed"], rows
        assert rows[0]["launch_failed_cause"].startswith("pane-prep: script-source: "), rows
        prep_dir = fixture.rd / "prep"
        assert not prep_dir.exists() or list(prep_dir.iterdir()) == [], list(prep_dir.iterdir())
        assert [c for c in fixture.calls() if c[:2] == ["agent", "start"]] == []
    finally:
        fixture.close()


def test_pane_changed_during_prep_records_launch_failed():
    fixture = Fixture()
    original = herdr_dispatch._validate_pane
    seen = []

    def validate(*args):
        seen.append(args)
        if len(seen) > 1:
            raise herdr_dispatch.DispatchError("pane cwd changed")
        return original(*args)

    try:
        herdr_dispatch._validate_pane = validate
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc) == "pane-prep: pane-validate: pane cwd changed", exc
        else:
            raise AssertionError("a pane that changed during prep must fail the launch")
        rows = fixture.worker_records()
        assert [r["status"] for r in rows] == ["launch_failed"], rows
        assert rows[0]["launch_failed_cause"] == "pane-prep: pane-validate: pane cwd changed", rows
        assert len(seen) == 2, seen  # launch's own check, then prep's final check
    finally:
        herdr_dispatch._validate_pane = original
        fixture.close()


def test_pane_prep_cleanup_failure_never_masks_the_prep_failure():
    fixture = Fixture()
    original_unlink = Path.unlink

    def unlink(self, *args, **kwargs):
        if self.parent.name == "prep" and self.suffix == ".sh":
            raise PermissionError("prep dir denies unlink")
        return original_unlink(self, *args, **kwargs)

    try:
        fixture.env["FAKE_HERDR_MODE"] = "source-fails"
        Path.unlink = unlink
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc).startswith("pane-prep: script-source: "), exc
        else:
            raise AssertionError("a failed source line must fail the launch")
        rows = fixture.worker_records()
        assert [r["status"] for r in rows] == ["launch_failed"], rows
        assert rows[0]["launch_failed_cause"].startswith("pane-prep: script-source: "), rows
    finally:
        Path.unlink = original_unlink
        fixture.close()


def settle_row(phase, lid, pane, head):
    return {"phase": phase, "workspace_id": "w1", "runtime": "claude", "launch_id": lid,
            "pane_id": pane, "source_head_sha": head, "agent": lid, "status": "launched"}


def pane(pane_id, agent=None, status="unknown", launch_id=None):
    tokens = {"launch_id": launch_id} if launch_id else None
    return {"pane_id": pane_id, "workspace_id": "w1", "agent": agent,
            "agent_status": status, "tokens": tokens}


def live_review_state(fx, review_record=None, agents="listed", retired=None):
    head = core.repository_context(fx.repo)["head"]
    impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
    fx.settle_state([impl, rev], "in-progress", [], [])
    fx.env.pop("FAKE_AGENT_GET_FROM_LIST")
    if agents == "listed":
        Path(fx.env["FAKE_AGENTS"]).write_text(json.dumps(
            [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}]))
    if review_record is not None:
        (fx.rd / "tasks" / "td-a.review.json").write_text(review_record)
    if retired is not None:
        task = json.loads(fx.task_file.read_text())
        task["retired_review_launch_ids"] = retired
        fx.task_file.write_text(json.dumps(task))
    return fx.task_file.read_bytes()


def launch_phase(fx, phase, agent):
    return herdr_dispatch.launch(
        repo_slug=fx.slug, task_id="td-a", session="S", fence=1, workspace_id="w1",
        pane_id="w1:p1", phase=phase, agent=agent, route=codex_route(), cwd=fx.repo,
        sandbox="workspace-write", prompt="brief", herdr_cli=str(fx.bin), env=fx.env,
        start_timeout_ms=4000, prompt_timeout_ms=1000)


def agent_list_calls(fx):
    return [c for c in fx.calls() if c[:2] == ["agent", "list"]]


def test_launch_refuses_implement_while_the_latest_review_is_live_without_a_verdict():
    fx = Fixture()
    try:
        before = live_review_state(fx)
        try:
            fx.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "review R " in str(exc) and "still live with no verdict" in str(exc), exc
            assert "retired_review_launch_ids" in str(exc), exc
        else:
            raise AssertionError("implement launch superseded a live review")
        assert fx.task_file.read_bytes() == before
        assert [c[:2] for c in fx.calls()] == [["agent", "list"]], fx.calls()
    finally:
        fx.close()


def test_launch_refuses_every_superseding_phase_while_the_latest_review_is_live_without_a_verdict():
    for phase in ("plan", "think", "read", "mechanical"):
        fx = Fixture()
        try:
            before = live_review_state(fx)
            expect_dispatch_error(lambda: launch_phase(fx, phase, "impl-td-a"), "still live with no verdict")
            assert fx.task_file.read_bytes() == before
            assert [c[:2] for c in fx.calls()] == [["agent", "list"]], (phase, fx.calls())
        finally:
            fx.close()


def test_launch_proceeds_for_implement_once_the_latest_review_has_a_verdict():
    fx = Fixture()
    try:
        live_review_state(fx, review_record=json.dumps(
            {"launch_id": "R", "outcome": "changes-requested"}))
        assert fx.launch()["status"] == "launched"
        assert agent_list_calls(fx) == [], fx.calls()
    finally:
        fx.close()


def test_launch_proceeds_for_implement_when_the_live_review_launch_is_retired():
    fx = Fixture()
    try:
        live_review_state(fx, retired=["R"])
        assert fx.launch()["status"] == "launched"
    finally:
        fx.close()


def test_launch_proceeds_for_implement_when_the_reviewer_agent_is_gone():
    fx = Fixture()
    try:
        live_review_state(fx, agents="gone")
        assert fx.launch()["status"] == "launched"
    finally:
        fx.close()


def test_launch_refuses_implement_when_herdr_agent_liveness_is_unreadable():
    fx = Fixture()
    try:
        before = live_review_state(fx)
        fx.env["FAKE_HERDR_MODE"] = "agent-list-fail"
        try:
            fx.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "review R " in str(exc) and "cannot read herdr agent liveness" in str(exc), exc
        else:
            raise AssertionError("launch proceeded with unreadable liveness")
        assert fx.task_file.read_bytes() == before
    finally:
        fx.close()


def test_launch_refuses_implement_when_the_agent_list_has_a_malformed_member():
    fx = Fixture()
    try:
        before = live_review_state(fx, agents="gone")
        fx.env["FAKE_AGENT_LIST_EXTRA"] = '[{"name": "x"}]'
        expect_dispatch_error(lambda: fx.launch(), "cannot read herdr agent liveness")
        assert fx.task_file.read_bytes() == before
    finally:
        fx.close()


def test_launch_refuses_implement_when_the_review_record_is_unreadable():
    fx = Fixture()
    try:
        before = live_review_state(fx, review_record="{not json")
        try:
            fx.launch()
        except herdr_dispatch.DispatchError as exc:
            msg = str(exc)
            for text in ("cannot read the review record for review R (settlement record "
                         "is unreadable: td-a.review.json)",
                         "a implement launch would supersede it",
                         "append R to retired_review_launch_ids with write-task",
                         f"remove {fx.rd.resolve() / 'tasks' / 'td-a.review.json'} only if the "
                         "record is still unreadable"):
                assert text in msg, (text, msg)
        else:
            raise AssertionError("launch proceeded with an unreadable review record")
        assert fx.task_file.read_bytes() == before
        assert agent_list_calls(fx) == [], fx.calls()
    finally:
        fx.close()


def test_launch_proceeds_for_a_retired_review_whose_review_record_is_unreadable():
    fx = Fixture()
    try:
        live_review_state(fx, review_record="{not json", retired=["R"])
        assert fx.launch()["status"] == "launched"
    finally:
        fx.close()


def test_launch_proceeds_for_implement_when_a_later_row_already_superseded_the_review():
    fx = Fixture()
    try:
        live_review_state(fx)
        head = core.repository_context(fx.repo)["head"]
        task = json.loads(fx.task_file.read_text())
        task["workers"].append(settle_row("implement", "I2", "w1:p3", head))
        fx.task_file.write_text(json.dumps(task))
        assert fx.launch()["status"] == "launched"
        assert agent_list_calls(fx) == [], fx.calls()
    finally:
        fx.close()


def test_launch_proceeds_for_a_review_relaunch_while_the_prior_review_is_live():
    fx = Fixture()
    try:
        live_review_state(fx)
        fx.env["FAKE_AGENT"] = "rev-td-a"
        assert launch_phase(fx, "review", "rev-td-a")["status"] == "launched"
        assert agent_list_calls(fx) == [], fx.calls()
    finally:
        fx.close()


def bound_live_review(fx):
    head = fx.lead_context["head"]
    review = dict(settle_row("review", "R", "w1:p2", head), review_base_sha=head)
    fx.write_bound_task(bound_task_record(
        fx, fx.lead_context,
        workers=[settle_row("implement", "I", "w1:p1", head), review]))
    Path(fx.env["FAKE_AGENTS"]).write_text(json.dumps(
        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}]))
    return fx.bound_task_file.read_bytes()


def test_bound_launch_refuses_implement_while_the_lead_review_is_live_without_a_verdict():
    fx = LeadFixture()
    try:
        before = bound_live_review(fx)
        try:
            fx.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "still live with no verdict" in str(exc), exc
            assert "/exit" in str(exc), exc
            assert "retired_review_launch_ids" not in str(exc), exc
        else:
            raise AssertionError("bound implement launch superseded a live review")
        assert fx.bound_task_file.read_bytes() == before
    finally:
        fx.close()


def test_bound_launch_names_record_removal_when_the_lead_review_record_is_unreadable():
    fx = LeadFixture()
    try:
        before = bound_live_review(fx)
        record = fx.bound_task_file.with_name("td-a.review.json")
        record.write_text("{not json")
        try:
            fx.launch()
        except herdr_dispatch.DispatchError as exc:
            msg = str(exc)
            for text in ("cannot read the review record for review R (settlement record "
                         "is unreadable: td-a.review.json)",
                         "herdr agent prompt R /exit",
                         f"remove {record.resolve()} only if the record is still unreadable"):
                assert text in msg, (text, msg)
            assert "retired_review_launch_ids" not in msg, msg
        else:
            raise AssertionError("bound launch proceeded with an unreadable review record")
        assert fx.bound_task_file.read_bytes() == before
        assert agent_list_calls(fx) == [], fx.calls()
    finally:
        fx.close()


def test_bound_launch_names_list_repair_when_herdr_agent_liveness_is_unreadable():
    fx = LeadFixture()
    try:
        before = bound_live_review(fx)
        fx.env["FAKE_AGENT_LIST_EXTRA"] = '[{"name": "x"}]'
        try:
            fx.launch()
        except herdr_dispatch.DispatchError as exc:
            for text in ("cannot read herdr agent liveness", "well-formed", "does not clear"):
                assert text in str(exc), (text, exc)
            assert "retired_review_launch_ids" not in str(exc), exc
        else:
            raise AssertionError("bound launch proceeded with a malformed agent list")
        assert fx.bound_task_file.read_bytes() == before
    finally:
        fx.close()


def test_settle_exits_an_idle_reviewer_with_a_verdict_and_closes_its_pane():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert result["status"] == "settled" and result["reason"] == "verdict-recorded", result
        assert fx.worker_records()[1]["exit_requested"] == "verdict-recorded", fx.worker_records()
        assert result["agent"] == "exited" and result["pane"] == "closed", result
        assert ["pane", "close", "w1:p2"] in fx.calls()
        exits = [c for c in fx.calls() if c[:2] == ["agent", "prompt"] and c[3] == "/exit"]
        assert exits and "--until" not in exits[0], exits
    finally:
        fx.close()


def test_settle_exits_an_idle_implementer_whose_attempt_paused():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        fx.settle_state([impl], "in-progress",
                        [{"name": "I", "pane_id": "w1:p1", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2")])
        done = {k: impl[k] for k in core.ATTEMPT_FIELDS}
        done.update(task_id="td-a", outcome="paused", ts=core.now_iso(),
                    head_sha=head, base_sha=head, agent="I")
        (fx.rd / "tasks" / "td-a.done.json").write_text(json.dumps(done))
        result = fx.settle("I")
        assert result["reason"] == "attempt-stopped" and result["status"] == "settled", result
        assert result["agent"] == "exited" and result["pane"].startswith("kept"), result
        assert fx.worker_records()[0]["exit_requested"] == "attempt-stopped", fx.worker_records()
    finally:
        fx.close()


def _settle_pair_state(fx, head):
    impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
    fx.settle_state([impl, rev], "changes-requested",
                    [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                    [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                    review={k: rev[k] for k in core.ATTEMPT_FIELDS})


def test_settle_closes_a_pane_whose_named_agent_is_gone_while_the_list_and_pane_still_show_claude():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        _settle_pair_state(fx, head)
        fx.env["FAKE_AGENT_GET_GONE"] = json.dumps(["R"])
        fx.env["FAKE_HERDR_MODE"] = "process-info-claude-then-shell"
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "absent", result
        assert result["pane"] == "closed", result
        assert not [c for c in fx.calls() if c[:3] == ["agent", "prompt", "R"]], fx.calls()
        assert ["pane", "close", "w1:p2"] in fx.calls(), fx.calls()
    finally:
        fx.close()


def test_settle_waits_for_a_slowly_exiting_agent_and_closes_its_pane():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        _settle_pair_state(fx, head)
        fx.env["FAKE_HERDR_MODE"] = "exit-slow"
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "exited", result
        assert result["pane"] == "closed", result
    finally:
        fx.close()


def test_sweep_waits_for_a_slowly_exiting_agent_and_closes_its_pane():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        _settle_pair_state(fx, head)
        fx.env["FAKE_HERDR_MODE"] = "exit-slow"
        rows = {r["launch_id"]: r for r in fx.sweep()["rows"]}
        assert rows["R"]["status"] == "settled" and rows["R"]["agent"] == "exited", rows
        assert rows["R"]["pane"] == "closed", rows
        assert rows["I"]["status"] == "not-settled", rows
    finally:
        fx.close()


def test_settle_exits_an_idle_ship_worker_once_its_report_exists():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = dict(settle_row("implement", "S", "w1:p3", head), started_ns=time.time_ns() - 10**9)
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": "S", "pane_id": "w1:p3", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", None),
                         pane("w1:p3", "claude", "idle", "S")])
        (fx.rd / "tasks" / "td-a.ship.md").write_text("ship report\n")
        result = fx.settle("S")
        assert result["status"] == "settled" and result["reason"] == "ship-report", result
        assert result["agent"] == "exited" and result["pane"] == "closed", result
        assert ["pane", "close", "w1:p3"] in fx.calls()
        assert ["pane", "close", "w1:p1"] not in fx.calls()
    finally:
        fx.close()


def test_settle_leaves_a_ship_worker_without_a_report():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = dict(settle_row("implement", "S", "w1:p3", head), started_ns=time.time_ns())
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": "S", "pane_id": "w1:p3", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p3", "claude", "idle", "S")])
        assert fx.settle("S")["status"] == "not-settled"
        # A report from an earlier ship run predates this row and does not count.
        report = fx.rd / "tasks" / "td-a.ship.md"
        report.write_text("old report\n")
        os.utime(report, ns=(ship["started_ns"] - 10**9, ship["started_ns"] - 10**9))
        assert fx.settle("S")["status"] == "not-settled"
        assert not any(c[:2] == ["pane", "close"] for c in fx.calls()), fx.calls()
    finally:
        fx.close()


def test_settle_exits_an_idle_ship_agent_once_its_handoff_is_recorded():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": ship["agent"], "pane_id": "w1:p3", "workspace_id": "w1",
                          "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", None),
                         pane("w1:p3", "claude", "idle", ship["launch_id"])])
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "APPROVE"}))
        result = fx.settle(ship["launch_id"])
        assert result["status"] == "settled" and result["reason"] == "handoff-recorded", result
        assert result["agent"] == "exited" and result["pane"] == "closed", result
        assert fx.worker_records()[2]["exit_requested"] == "handoff-recorded", fx.worker_records()
        assert ["pane", "close", "w1:p3"] in fx.calls()
        assert ["pane", "close", "w1:p1"] not in fx.calls()
    finally:
        fx.close()


def test_settle_leaves_a_ship_agent_without_a_handoff():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": ship["agent"], "pane_id": "w1:p3", "workspace_id": "w1",
                          "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", None),
                         pane("w1:p3", "claude", "idle", ship["launch_id"])])
        before = fx.task_file.read_text()
        result = fx.settle(ship["launch_id"])
        assert result["status"] == "not-settled" and result["reason"] is None, result
        assert fx.task_file.read_text() == before
        assert not [c for c in fx.calls() if c[:2] in (["agent", "prompt"], ["pane", "close"])], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_handoff_it_read_even_if_the_file_is_then_deleted():
    fx = Fixture()
    original = core.ship_handoff_launches
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": ship["agent"], "pane_id": "w1:p3", "workspace_id": "w1",
                          "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", None),
                         pane("w1:p3", "claude", "idle", ship["launch_id"])])
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "APPROVE"}))

        def read_then_delete(rd, task_id, task):
            found = original(rd, task_id, task)
            (launch_dir / "ship.json").unlink()
            return found

        core.ship_handoff_launches = read_then_delete
        result = fx.settle(ship["launch_id"])
        assert not (launch_dir / "ship.json").exists()
        assert result["status"] == "settled" and result["reason"] == "handoff-recorded", result
        assert fx.worker_records()[2]["exit_requested"] == "handoff-recorded", fx.worker_records()
    finally:
        core.ship_handoff_launches = original
        fx.close()


def test_sweep_settles_review_and_ship_rows():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"},
                         {"name": ship["agent"], "pane_id": "w1:p3", "workspace_id": "w1",
                          "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R"),
                         pane("w1:p3", "claude", "idle", ship["launch_id"])],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "APPROVE"}))
        result = fx.sweep()
        rows = [(r["launch_id"], r["reason"], r.get("pane")) for r in result["rows"]]
        # Sweep reports every row; the implementer under review is untouched.
        assert rows == [("I", None, None), ("R", "verdict-recorded", "closed"),
                        (ship["launch_id"], "handoff-recorded", "closed")], result
        assert ["pane", "close", "w1:p1"] not in fx.calls()
    finally:
        fx.close()


def test_sweep_keeps_a_ship_pane_a_repair_row_also_used():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        repair = settle_row("implement", "I2", "w1:p3", head)
        fx.settle_state([impl, ship, repair], "changes-requested", [],
                        [pane("w1:p1"), pane("w1:p2"), pane("w1:p3")])
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "CHANGES"}))
        result = fx.sweep()
        by_lid = {r["launch_id"]: r for r in result["rows"]}
        assert by_lid[ship["launch_id"]]["reason"] == "handoff-recorded", result
        assert by_lid[ship["launch_id"]]["pane"] == "kept-shared", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_sweep_settles_every_row_and_keeps_the_root():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p2", head)
        latest, rev = settle_row("implement", "I3", "w1:p1", head), settle_row("review", "R", "w1:p3", head)
        fx.settle_state([impl, repair, latest, rev], "changes-requested", [],
                        [pane("w1:p1", launch_id="I3"), pane("w1:p2", launch_id="I2"),
                         pane("w1:p3", launch_id="R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.sweep()
        rows = [(r["launch_id"], r["status"], r.get("pane")) for r in result["rows"]]
        assert rows == [("I", "settled", "kept-shared"), ("I2", "settled", "closed"),
                        ("I3", "not-settled", None), ("R", "settled", "closed")], result
        closes = [c for c in fx.calls() if c[:2] == ["pane", "close"]]
        assert closes == [["pane", "close", "w1:p2"], ["pane", "close", "w1:p3"]], closes
    finally:
        fx.close()


def test_sweep_rerun_finishes_after_a_failed_pane_close():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p2", head)
        latest, rev = settle_row("implement", "I3", "w1:p1", head), settle_row("review", "R", "w1:p3", head)
        fx.settle_state([impl, repair, latest, rev], "changes-requested", [],
                        [pane("w1:p1", launch_id="I3"), pane("w1:p2", launch_id="I2"),
                         pane("w1:p3", launch_id="R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "pane-close-fail-second"
        try:
            fx.sweep()
        except herdr_dispatch.DispatchError:
            pass
        else:
            raise AssertionError("sweep should raise when a pane close fails")
        left = [p["pane_id"] for p in json.loads(Path(fx.env["FAKE_PANES"]).read_text())]
        assert left == ["w1:p1", "w1:p3"], left
        fx.env["FAKE_HERDR_MODE"] = "ok"
        result = fx.sweep()
        by_lid = {r["launch_id"]: r for r in result["rows"]}
        assert by_lid["I2"]["pane"] == "absent" and by_lid["R"]["pane"] == "closed", result
        left = [p["pane_id"] for p in json.loads(Path(fx.env["FAKE_PANES"]).read_text())]
        assert left == ["w1:p1"], left
    finally:
        fx.close()


def test_sweep_closes_a_terminal_task_last_round_panes():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p4", head)
        rev = settle_row("review", "R", "w1:p2", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        # I2 is the latest implement row: only the terminal fact releases its pane.
        fx.settle_state([impl, rev, ship, repair], "merged", [],
                        [pane("w1:p1", launch_id="I"), pane("w1:p2", launch_id="R"),
                         pane("w1:p3", launch_id=ship["launch_id"]), pane("w1:p4", launch_id="I2")])
        result = fx.sweep()
        rows = [(r["launch_id"], r["reason"], r.get("pane")) for r in result["rows"]]
        assert rows == [("I", "task-terminal", "kept-shared"), ("R", "task-terminal", "closed"),
                        (ship["launch_id"], "task-terminal", "closed"),
                        ("I2", "task-terminal", "closed")], result
        assert ["pane", "close", "w1:p1"] not in fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_process_info_reports_no_foreground_processes():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "process-info-empty-foreground"
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "exited", result
        assert result["pane"] == "kept-occupied", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_a_non_shell_process_is_foregrounded():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        # The row's agent is absent; only foreground process identity can
        # tell a live user process (vim, a test run) from an idle shell.
        fx.settle_state([impl, rev], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "process-info-foreground-busy"
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "absent", result
        assert result["pane"] == "kept-occupied", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_two_pane_workspace_when_the_agent_stays_live_after_exit():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-blocked"
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # With two panes, _pane_verdict alone would say "close"; only the
        # still-live guard keeps this pane open.
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-occupied", result
        assert result["status"] == "exit-incomplete", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_poll_stops_at_its_wall_clock_budget():
    saved = herdr_dispatch.SETTLE_WAIT_SECS
    calls = []

    def slow_never():
        calls.append(1)
        time.sleep(0.1)
        return False

    try:
        herdr_dispatch.SETTLE_WAIT_SECS = 0.2
        start = time.monotonic()
        assert herdr_dispatch._poll(slow_never) is False
        elapsed = time.monotonic() - start
        assert len(calls) < herdr_dispatch.SETTLE_POLLS, len(calls)
        assert elapsed < 1.0, elapsed
        herdr_dispatch.SETTLE_WAIT_SECS = 60
        calls.clear()
        assert herdr_dispatch._poll(lambda: calls.append(1) or len(calls) == 3) is True
        assert len(calls) == 3, calls
        calls.clear()
        assert herdr_dispatch._poll(lambda: calls.append(1) and False) is False
        assert len(calls) == herdr_dispatch.SETTLE_POLLS, calls
    finally:
        herdr_dispatch.SETTLE_WAIT_SECS = saved


def test_settle_keeps_a_pane_when_the_agent_reappears_after_exit_reports_exited():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-agent-reappears"
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # _await_gone saw the agent gone; the post-exit re-check sees it back
        # and keeps the pane before any pane-idle wait.
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-occupied", result
        assert result["status"] == "exit-incomplete", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "process-info"]], fx.calls()
    finally:
        fx.close()


def test_settle_closes_a_pane_when_exit_reports_agent_not_running():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-not-running"
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "exited", result
        assert result["pane"] == "closed", result
        assert [c for c in fx.calls() if c[:2] == ["pane", "close"]] == [["pane", "close", "w1:p2"]], fx.calls()
    finally:
        fx.close()


def test_settle_closes_a_pane_when_exit_reports_agent_not_found():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-not-found"
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "exited", result
        assert result["pane"] == "closed", result
        assert [c for c in fx.calls() if c[:2] == ["pane", "close"]] == [["pane", "close", "w1:p2"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_agent_not_running_but_the_agent_stays_listed():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-not-running-sticky"
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # The fresh agent list outranks the error code, and the exit menu on
        # the pane is never answered after a gone-code.
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-occupied", result
        assert result["status"] == "exit-incomplete", result
        assert not [c for c in fx.calls() if c[:2] in (["pane", "close"], ["agent", "send-keys"])], fx.calls()
    finally:
        fx.close()


def test_settle_never_sends_keys_when_agent_not_found_but_the_agent_stays_listed():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-not-found-sticky"
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # agent_not_found delivered nothing: no pane read, no keys.
        assert result["agent"] == "still-live" and result["status"] == "exit-incomplete", result
        assert not [c for c in fx.calls() if c[:2] in (["pane", "read"], ["agent", "send-keys"], ["pane", "close"])], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_the_last_pane_on_a_duplicated_pane_entry():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        # The root pane is gone and herdr lists the row's pane twice: two
        # entries, one distinct pane.
        fx.settle_state([impl, rev], "changes-requested", [],
                        [pane("w1:p2", "claude", "idle", "R"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "absent", result
        assert result["pane"] == "kept-last-pane", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_after_workspace_close_reports_absent():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p1", head)
        fx.settle_state([ship], "reviewed", [], [])
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "APPROVE"}))
        Path(fx.env["FAKE_PANES"] + ".closed").write_text(json.dumps(["w1"]))
        result = fx.settle(ship["launch_id"])
        assert result["status"] == "settled" and result["reason"] == "handoff-recorded", result
        assert result["agent"] == "absent" and result["pane"] == "absent", result
        assert not [c for c in fx.calls() if c[:2] in (["pane", "close"], ["workspace", "close"])], fx.calls()
    finally:
        fx.close()


def test_settle_closes_a_gate_only_root_pane():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        first = settle_row("ship", "ship-td-a-000000000001", "w1:p1", head)
        second = settle_row("ship", "ship-td-a-000000000002", "w1:p2", head)
        fx.settle_state([first, second], "reviewed", [], [pane("w1:p1"), pane("w1:p2")])
        for row in (first, second):
            launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{row['launch_id']}"
            launch_dir.mkdir(parents=True)
            (launch_dir / "ship.json").write_text(
                json.dumps({"launch_id": row["launch_id"], "verdict": "CHANGES"}))
        result = fx.settle(first["launch_id"])
        # The later ship row supersedes the first, which still releases its pane.
        assert result["status"] == "settled" and result["reason"] == "superseded", result
        assert result["pane"] == "closed", result
        assert ["pane", "close", "w1:p1"] in fx.calls(), fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["workspace", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_closes_a_gate_only_workspace_with_workspace_close():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p1", head)
        fx.settle_state([ship], "reviewed", [], [pane("w1:p1")])
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "APPROVE"}))
        result = fx.settle(ship["launch_id"])
        assert result["status"] == "settled" and result["reason"] == "handoff-recorded", result
        assert result["agent"] == "absent" and result["pane"] == "workspace-closed", result
        assert ["workspace", "close", "w1"] in fx.calls(), fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        # Live herdr cannot relabel a closed workspace; the label result is
        # best-effort and never fails settle (`_task_label_result`).
        assert result["label"]["status"] != "applied", result
        again = fx.settle(ship["launch_id"])
        assert again["status"] == "settled" and again["pane"] == "absent", again
    finally:
        fx.close()


def test_settle_keeps_a_gate_only_workspace_with_a_foreign_checkout():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p1", head)
        fx.settle_state([ship], "reviewed", [], [pane("w1:p1")])
        Path(fx.env["FAKE_WORKSPACES"]).write_text(json.dumps(
            [{"workspace_id": "w1", "label": "td-a",
              "worktree": {"checkout_path": "/elsewhere"}}]))
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "APPROVE"}))
        result = fx.settle(ship["launch_id"])
        assert result["status"] == "settled", result
        assert result["pane"] == "kept-workspace-unverified", result
        assert not [c for c in fx.calls() if c[:2] in (["pane", "close"], ["workspace", "close"])], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_the_agent_list_has_a_null_member():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-not-running"
        fx.env["FAKE_AGENT_LIST_EXTRA"] = json.dumps([None])
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # The row's agent is gone by name; a member settle cannot place keeps the pane.
        assert result["agent"] == "exited", result
        assert result["pane"] == "kept-occupied", result
        assert result["status"] == "settled", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_an_agent_member_lacks_a_pane_id():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-not-running"
        fx.env["FAKE_AGENT_LIST_EXTRA"] = json.dumps([{"name": "ghost"}])
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert result["agent"] == "exited", result
        assert result["pane"] == "kept-occupied", result
        assert result["status"] == "settled", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_closes_a_pane_beside_an_unnamed_agent_in_another_workspace():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-not-running"
        # Live herdr lists hand-started agents with no name; that is normal.
        fx.env["FAKE_AGENT_LIST_EXTRA"] = json.dumps(
            [{"pane_id": "w9:p1", "workspace_id": "w9", "agent_status": "idle"}])
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "exited", result
        assert result["pane"] == "closed", result
        assert [c for c in fx.calls() if c[:2] == ["pane", "close"]] == [["pane", "close", "w1:p2"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_the_root_pane_vanishes_before_close():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        # The root pane closes during the process read; w1:p2 is now the last.
        fx.env["FAKE_HERDR_MODE"] = "process-info-root-vanishes"
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "absent", result
        assert result["pane"] == "kept-changed", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_an_occupant_appears_before_close():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "process-info-occupant-appears"
        result = fx.settle("R")
        assert result["status"] == "settled" and result["agent"] == "absent", result
        assert result["pane"] == "kept-occupied", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_pane_when_a_malformed_agent_member_appears_before_close():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "process-info-malformed-appears"
        result = fx.settle("R")
        # The agent was already absent, so the row settles; the malformed
        # member seen at the last read keeps the pane.
        assert result["agent"] == "absent", result
        assert result["pane"] == "kept-occupied", result
        assert result["status"] == "settled", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_closes_a_superseded_repair_pane_whose_agent_is_gone():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p3", head)
        latest = settle_row("implement", "I3", "w1:p1", head)
        fx.settle_state([impl, repair, latest], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I3"), pane("w1:p3", launch_id="I2")])
        result = fx.settle("I2")
        assert result["reason"] == "superseded" and result["agent"] == "absent", result
        assert result["pane"] == "closed", result
        assert [c for c in fx.calls() if c[:2] == ["pane", "close"]] == [["pane", "close", "w1:p3"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_non_root_pane_settled_only_by_review_approval():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        # An exit already requested on review approval: "the agent may exit" only.
        repair = dict(settle_row("implement", "I2", "w1:p3", head), exit_requested="review-approved")
        fx.settle_state([impl, repair], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p3", launch_id="I2")])
        result = fx.settle("I2")
        assert result["reason"] == "exit-requested" and result["pane"] == "kept-shared", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_review_approved_pane_after_its_agent_exits():
    fx = Fixture()
    original = core.is_reviewed
    core.is_reviewed = lambda *a, **k: True
    try:
        head = core.repository_context(fx.repo)["head"]
        plan = settle_row("plan", "P", "w1:p1", head)
        impl, rev = settle_row("implement", "I2", "w1:p3", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([plan, impl, rev], "reviewed",
                        [{"name": "I2", "pane_id": "w1:p3", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1"), pane("w1:p2", launch_id="R"), pane("w1:p3", "claude", "idle", "I2")])
        result = fx.settle("I2")
        # The row's reason flips to exit-requested inside this call; the pane must not follow.
        assert result["reason"] == "review-approved" and result["agent"] == "exited", result
        assert result["pane"] == "kept-shared", result
        assert fx.worker_records()[1]["exit_requested"] == "review-approved", fx.worker_records()
        again = fx.settle("I2")
        assert again["agent"] == "absent" and again["pane"] == "kept-shared", again
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        core.is_reviewed = original
        fx.close()


def test_settle_closes_a_review_approved_pane_once_superseded():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        repair = dict(settle_row("implement", "I2", "w1:p3", head), exit_requested="review-approved")
        latest = settle_row("implement", "I3", "w1:p1", head)
        fx.settle_state([impl, repair, latest], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I3"), pane("w1:p3", launch_id="I2")])
        result = fx.settle("I2")
        assert result["pane"] == "closed", result
        assert [c for c in fx.calls() if c[:2] == ["pane", "close"]] == [["pane", "close", "w1:p3"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_the_root_pane_of_a_superseded_implement_row():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p3", head)
        latest = settle_row("implement", "I3", "w1:p1", head)
        fx.settle_state([impl, repair, latest], "changes-requested", [],
                        [pane("w1:p1", launch_id="I3"), pane("w1:p3", launch_id="I2")])
        result = fx.settle("I")
        assert result["reason"] == "superseded" and result["pane"] == "kept-shared", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_the_reopened_root_pane_of_a_superseded_repair_row():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p3", head)
        latest = settle_row("implement", "I3", "w1:p5", head)
        fx.settle_state([impl, repair, latest], "changes-requested", [],
                        [pane("w1:p3", launch_id="I2"), pane("w1:p5", launch_id="I3")])
        task = stored_task(fx)
        task["workspace_root_pane"] = "w1:p3"
        fx.task_file.write_text(json.dumps(task))
        result = fx.settle("I2")
        assert result["reason"] == "superseded" and result["pane"] == "kept-shared", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_superseded_repair_pane_with_a_busy_foreground():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p3", head)
        latest = settle_row("implement", "I3", "w1:p1", head)
        fx.settle_state([impl, repair, latest], "changes-requested", [],
                        [pane("w1:p1", launch_id="I3"), pane("w1:p3", launch_id="I2")])
        fx.env["FAKE_HERDR_MODE"] = "process-info-foreground-busy"
        result = fx.settle("I2")
        assert result["agent"] == "absent" and result["pane"] == "kept-occupied", result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_settle_keeps_a_superseded_repair_pane_a_later_row_claims():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, repair = settle_row("implement", "I", "w1:p1", head), settle_row("implement", "I2", "w1:p3", head)
        # The next repair reserved the same pane before its agent started.
        latest = settle_row("implement", "I3", "w1:p3", head)
        fx.settle_state([impl, repair, latest], "changes-requested", [],
                        [pane("w1:p1", launch_id="I"), pane("w1:p3", launch_id="I3")])
        result = fx.settle("I2")
        assert result["reason"] == "superseded" and result["pane"].startswith("kept"), result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        fx.close()


def test_background_exit_menu_regex_rejects_prose_without_the_numbered_option():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-background-prose"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # Prose mentioning a background task, with no "1. Exit anyway"
        # option, must never be mistaken for the exit menu.
        assert not [c for c in fx.calls() if c[:2] == ["agent", "send-keys"]], fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert result["agent"] == "still-live", result
        assert result["status"] == "exit-incomplete", result
    finally:
        fx.close()


def test_settle_refuses_a_busy_agent_without_mutation():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "working"}],
                        [pane("w1:p1"), pane("w1:p2", "claude", "working")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert result["status"] == "busy", result
        mutating = [c for c in fx.calls() if c[:2] in (["agent", "prompt"], ["pane", "close"], ["agent", "send-keys"], ["pane", "send-keys"])]
        assert mutating == [], mutating
    finally:
        fx.close()


def test_settle_exits_a_plan_agent_and_keeps_its_pane():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        # A retry after an interrupted exit: exit_requested alone authorizes it.
        plan = dict(settle_row("plan", "P", "w1:p1", head), exit_requested="plan-confirmed")
        fx.settle_state([plan], "in-progress",
                        [{"name": "P", "pane_id": "w1:p1", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "P"), pane("w1:p2")])
        result = fx.settle("P")
        assert result["reason"] == "exit-requested" and result["agent"] == "exited", result
        assert result["pane"].startswith("kept"), result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]]
    finally:
        fx.close()


def test_settle_leaves_an_unsettled_implementer_untouched_and_answers_the_exit_menu():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "review-dispatched",
                        [{"name": "I", "pane_id": "w1:p1", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle"), pane("w1:p2", "claude", "working")])
        assert fx.settle("I")["status"] == "not-settled"
        assert [c for c in fx.calls() if c[:2] in (["agent", "list"], ["agent", "prompt"])] == []
        fx.env["FAKE_HERDR_MODE"] = "exit-menu"
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        assert ["agent", "send-keys", "R", "1", "enter"] in fx.calls(), fx.calls()
        assert result["agent"] == "exited" and result["pane"] == "closed", result
    finally:
        fx.close()


def test_settle_never_sends_keys_when_exit_is_blocked_by_an_unrelated_prompt():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-blocked"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # The pane text matches the exit-menu prose, but herdr never wrote
        # /exit (agent_blocked), so no raw keystroke may be sent.
        assert not [c for c in fx.calls() if c[:2] == ["agent", "send-keys"]], fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-last-pane", result
        assert result["status"] == "exit-incomplete", result
    finally:
        fx.close()


def test_settle_never_sends_keys_when_exit_delivery_fails_at_the_transport():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-transport-fail"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # A nonzero herdr exit (no JSON envelope at all) leaves /exit
        # delivery unconfirmed, same as agent_blocked but without a
        # structured error code; the raw-key fallback must not fire either.
        assert not [c for c in fx.calls() if c[:2] == ["agent", "send-keys"]], fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-last-pane", result
        assert result["status"] == "exit-incomplete", result
    finally:
        fx.close()


def test_settle_never_sends_keys_on_a_malformed_exit_reply():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-malformed-reply"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # herdr exits 0 with an unparseable reply (no "id", no "error.code"):
        # not a transport failure and not agent_blocked, but still no proof
        # /exit was delivered, so it stays on the still-live side.
        assert not [c for c in fx.calls() if c[:2] == ["agent", "send-keys"]], fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-last-pane", result
        assert result["status"] == "exit-incomplete", result
    finally:
        fx.close()


def test_settle_targets_send_keys_by_agent_name_never_a_replacement_occupant():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-occupant-changed"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # R exits and a replacement occupies w1:p2 during the pane read.
        # send-keys targets "R" by name, so a differently named replacement
        # never receives it; same-name reuse is excluded by serialization.
        assert ["agent", "send-keys", "R", "1", "enter"] in fx.calls(), fx.calls()
        assert not any(c[:2] == ["agent", "send-keys"] and c[2] != "R" for c in fx.calls()), fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert result["agent"] == "exited", result
        assert result["pane"] == "kept-last-pane", result
        assert result["status"] == "settled", result
    finally:
        fx.close()


def test_settle_never_sends_keys_on_an_exit_reply_missing_its_id():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-coded-reply-no-id"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # herdr exits 0 with {"error": {"code": "timeout"}} and no "id" --
        # every genuine fixture reply carries "id", so a coded reply missing
        # it is not proof herdr processed the request.
        assert not [c for c in fx.calls() if c[:2] == ["agent", "send-keys"]], fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-last-pane", result
        assert result["status"] == "exit-incomplete", result
    finally:
        fx.close()


def test_settle_never_sends_keys_on_a_malformed_exit_success():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-malformed-success"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # herdr exits 0 with {"id": "fake", "result": {}} -- well-formed
        # JSON, but not the agent_prompted envelope that proves /exit was
        # delivered; this must not authorize the raw-key fallback either.
        assert not [c for c in fx.calls() if c[:2] == ["agent", "send-keys"]], fx.calls()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        assert result["agent"] == "still-live", result
        assert result["pane"] == "kept-last-pane", result
        assert result["status"] == "exit-incomplete", result
    finally:
        fx.close()


def test_settle_treats_a_stalled_reply_at_a_nonzero_exit_as_delivered():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-stalled-exit1"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # Live herdr reports some /exit errors as an id-bearing envelope on
        # stderr at a nonzero exit, not only the exit-0 shape; that must
        # still count as delivered, not fall back to still-live.
        assert result["agent"] == "exited", result
        assert result["status"] == "settled", result
    finally:
        fx.close()


def test_settle_sends_keys_immediately_after_the_exit_menu_read():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-menu"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        calls = fx.calls()
        read_index = calls.index(["pane", "read", "w1:p2", "--source", "detection", "--lines", "20"])
        send_index = calls.index(["agent", "send-keys", "R", "1", "enter"])
        # No occupancy snapshot sits between the read and the send -- the
        # agent-targeted call leaves no window for one to close.
        assert send_index == read_index + 1, calls
        assert result["agent"] == "exited" and result["pane"] == "kept-last-pane", result
    finally:
        fx.close()


def test_settle_sends_keys_on_an_id_bearing_timeout_reply_with_the_menu_showing():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        rev = settle_row("review", "R", "w1:p2", head)
        fx.env["FAKE_HERDR_MODE"] = "exit-timeout-menu"
        fx.settle_state([rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        result = fx.settle("R")
        # timeout is the realistic route to the menu: /exit likely times out
        # while Claude Code is showing it, so this code must stay delivered.
        assert ["agent", "send-keys", "R", "1", "enter"] in fx.calls(), fx.calls()
        assert result["agent"] == "exited" and result["pane"] == "kept-last-pane", result
    finally:
        fx.close()


def test_settle_refuses_an_unproven_occupant():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        idle_r = [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}]
        # the pane's launch token names another attempt
        fx.settle_state([impl, rev], "changes-requested", idle_r,
                        [pane("w1:p1"), pane("w1:p2", "claude", "idle", "R-other")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        assert fx.settle("R")["status"] == "occupant-unverified"
        # a later row names the same pane (a successor reserved, maybe not started)
        later = settle_row("review", "R2", "w1:p2", head)
        fx.settle_state([impl, rev, later], "review-dispatched", idle_r,
                        [pane("w1:p1"), pane("w1:p2", "claude", "idle", "R")])
        assert fx.settle("R")["status"] == "occupant-unverified"
        mutating = [c for c in fx.calls() if c[:2] in (["agent", "prompt"], ["pane", "close"], ["agent", "send-keys"], ["pane", "send-keys"])]
        assert mutating == [], mutating
        assert all("exit_requested" not in w for w in fx.worker_records()), fx.worker_records()
    finally:
        fx.close()


def test_launch_records_the_runtime_process_identity():
    fx = Fixture()
    try:
        fx.env["FAKE_RUNTIME"] = "claude"
        fx.env["FAKE_HERDR_MODE"] = "process-info-runtime-after-start"
        original = herdr_dispatch._process_started_ns
        herdr_dispatch._process_started_ns = lambda pid, cmdline: 12345 if (pid, cmdline) == (202, "claude --model opus") else None
        try:
            result = fx.launch(route=claude_route())
        finally:
            herdr_dispatch._process_started_ns = original
        row = [w for w in fx.worker_records() if w["launch_id"] == result["launch_id"]][0]
        assert row["status"] == "launched", row
        assert row["runtime_pid"] == 202 and row["runtime_started_ns"] == 12345, row
    finally:
        fx.close()
    # no runtime entry in the foreground: the launch still succeeds with no identity
    fx = Fixture()
    try:
        fx.env["FAKE_RUNTIME"] = "claude"
        result = fx.launch(route=claude_route())
        row = [w for w in fx.worker_records() if w["launch_id"] == result["launch_id"]][0]
        assert row["status"] == "launched", row
        assert row.get("runtime_pid") is None and row.get("runtime_started_ns") is None, row
    finally:
        fx.close()


def test_settle_exits_an_idle_reviewer_whose_launch_token_expired():
    fx = Fixture()
    original = herdr_dispatch._process_started_ns
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        started = 1_800_000_000 * 10**9
        rev.update(runtime_pid=202, runtime_started_ns=started)
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "process-info-claude-then-shell"
        herdr_dispatch._process_started_ns = lambda pid, cmdline: started + 10**9
        result = fx.settle("R")
        assert result["status"] == "settled" and result["reason"] == "verdict-recorded", result
        assert result["agent"] == "exited" and result["pane"] == "closed", result
        assert ["pane", "close", "w1:p2"] in fx.calls(), fx.calls()
        assert len([c for c in fx.calls() if c[:3] == ["agent", "prompt", "R"]]) == 1, fx.calls()
        assert not [c for c in fx.calls() if "send-keys" in c], fx.calls()
        assert [w for w in fx.worker_records() if w["launch_id"] == "R"][0]["exit_requested"] == "verdict-recorded"
    finally:
        herdr_dispatch._process_started_ns = original
        fx.close()


def test_settle_refuses_an_absent_token_without_launch_proof():
    fx = Fixture()
    original = herdr_dispatch._process_started_ns
    try:
        head = core.repository_context(fx.repo)["head"]
        started = 1_800_000_000 * 10**9
        idle_r = [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}]
        panes = [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle")]
        herdr_dispatch._process_started_ns = lambda pid, cmdline: started + 10**9
        fx.env["FAKE_HERDR_MODE"] = "process-info-claude-then-shell"

        def case(rev, extra_rows=(), start_at=None, mode=None):
            impl = settle_row("implement", "I", "w1:p1", head)
            fx.settle_state([impl, rev, *extra_rows], "changes-requested", idle_r, panes,
                            review={k: rev[k] for k in core.ATTEMPT_FIELDS})
            Path(fx.env["FAKE_PROCESS_INFO_COUNT"]).unlink(missing_ok=True)
            fx.env["FAKE_HERDR_MODE"] = mode or "process-info-claude-then-shell"
            herdr_dispatch._process_started_ns = lambda pid, cmdline: start_at or started + 10**9
            assert fx.settle("R")["status"] == "occupant-unverified"

        def row(**fields):
            r = settle_row("review", "R", "w1:p2", head)
            r.update(runtime_pid=202, runtime_started_ns=started)
            r.update(fields)
            return r

        case(row(status="launch_failed"))
        case(row(), extra_rows=[settle_row("review", "R2", "w1:p2", head)])
        case(row(runtime_pid=999))
        case(row(), start_at=started + 60 * 10**9)
        case(row(runtime_pid=None, runtime_started_ns=None))
        case(row(), mode="ok")
        mutating = [c for c in fx.calls() if c[:2] in (["agent", "prompt"], ["pane", "close"], ["agent", "send-keys"], ["pane", "send-keys"])]
        assert mutating == [], mutating
        assert all("exit_requested" not in w for w in fx.worker_records()), fx.worker_records()
    finally:
        herdr_dispatch._process_started_ns = original
        fx.close()


def test_reprompt_refuses_a_row_whose_exit_was_requested():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        task = json.loads(fx.task_file.read_text())
        task["workers"][-1]["exit_requested"] = "review-approved"
        fx.task_file.write_text(json.dumps(task))
        prompts_before = len(fx.prompt_calls())
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "exit was requested" in str(exc), exc
        else:
            raise AssertionError("an exit-requested launch must not be reprompted")
        assert len(fx.prompt_calls()) == prompts_before, "nothing delivered"
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target.get("reprompts", []) == [], target
    finally:
        fx.close()


def test_sweep_closes_a_dead_reviewer_shell_and_never_the_last_pane():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        dead = dict(settle_row("review", "R1", "w1:p2", head), status="launch_failed")
        fx.settle_state([impl, dead], "completed", [], [pane("w1:p1", "claude", "idle"), pane("w1:p2")])
        result = fx.sweep()
        assert result["status"] == "swept", result
        assert ["pane", "close", "w1:p2"] in fx.calls(), fx.calls()
        fx.settle_state([dead], "completed", [], [pane("w1:p2")])
        result = fx.sweep()
        assert result["rows"][0]["pane"] == "kept-last-pane", result
    finally:
        fx.close()


def test_sweep_keeps_a_pane_a_repair_row_also_used():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        old = dict(settle_row("review", "R1", "w1:p3", head), status="launch_failed")
        repair = settle_row("implement", "I2", "w1:p3", head)
        # R2 is settled (failed launch), so only the foreign live agent X keeps its pane.
        other = dict(settle_row("review", "R2", "w1:p2", head), status="launch_failed")
        fx.settle_state([impl, old, repair, other], "review-dispatched",
                        [{"name": "X", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1"), pane("w1:p2", "claude", "idle"), pane("w1:p3")])
        result = fx.sweep()
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
        by_lid = {r["launch_id"]: r for r in result["rows"]}
        assert by_lid["R1"]["pane"] == "kept-shared", result
        assert by_lid["R2"]["pane"] == "kept-occupied", result
        assert not [c for c in fx.calls() if c[:2] == ["agent", "prompt"]], "X is not R2's agent"
    finally:
        fx.close()


def test_settle_and_sweep_cli_subcommands_reach_the_functions():
    fx = Fixture()
    try:
        env = {k: v for k, v in fx.env.items() if k != "HERDR_ENV"}
        for verb, extra in (("settle", ["--launch-id", "L"]), ("sweep", [])):
            proc = subprocess.run(
                [sys.executable, herdr_dispatch.__file__, verb, "--repo-slug", fx.slug,
                 "--task-id", "td-a", "--session", "S", "--fence", "1",
                 "--workspace-id", "w1", "--cwd", str(fx.repo), *extra],
                capture_output=True, text=True, env=env)
            assert proc.returncode == 2, (verb, proc.returncode, proc.stderr)
            out = json.loads(proc.stdout)
            assert out == {"status": "error",
                           "error": f"{verb} requires a Herdr-managed environment"}, out
    finally:
        fx.close()


def test_runtime_resolution_preserves_filesystem_parent_semantics():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "actual/nested").mkdir(parents=True)
        (root / "actual/bin").mkdir()
        (root / "bin").mkdir()
        (root / "link").symlink_to(root / "actual/nested", target_is_directory=True)
        versioned = root / "actual/bin/versioned executable"
        versioned.write_text("#!/bin/sh\nprintf 'EXPECTED\\n'\n")
        versioned.chmod(0o700)
        for runtime in ("claude", "codex"):
            (root / "actual/bin" / runtime).symlink_to(versioned)
            wrong = root / "bin" / runtime
            wrong.write_text("#!/bin/sh\nprintf 'WRONG\\n'\n")
            wrong.chmod(0o700)
            original_cwd = Path.cwd()
            try:
                os.chdir(root)
                for search in (str(root / "link/../bin"), "link/../bin"):
                    selected = herdr_dispatch._runtime_binary(runtime, {"PATH": search})
                    assert selected == str((root / "actual/bin").resolve() / runtime), selected
                    assert subprocess.check_output([selected], text=True).strip() == "EXPECTED"
            finally:
                os.chdir(original_cwd)


def test_runtime_binding_bypasses_aliases_functions_and_stale_hashes():
    for shell in ("bash", "zsh"):
        shell_binary = shutil.which(shell)
        if shell_binary is None:
            print(f"SKIP  {shell} runtime binding probe: shell unavailable")
            continue
        for runtime in ("claude", "codex"):
            fixture = Fixture()
            original_run = herdr_dispatch._run_herdr
            original_validate = herdr_dispatch._validate_pane
            try:
                selected = fixture.runtime_dir / runtime
                versioned = fixture.runtime_dir / "versioned executable"
                versioned.write_text('#!/bin/sh\nprintf "BINARY_ACCOUNT=%s\\n" "${CLAUDE_CONFIG_DIR-unset}"\n')
                versioned.chmod(0o700)
                selected.unlink()
                selected.symlink_to(versioned)
                output = ""

                def run(_cli, argv, **kwargs):
                    nonlocal output
                    if argv[:2] == ["pane", "run"]:
                        if not argv[3].startswith(". "):
                            return ""  # the shell-readiness line
                        body = Path(shlex.split(argv[3])[1]).read_text()
                        setup = (
                            f'{runtime}() {{ export CLAUDE_CONFIG_DIR=wrong; printf "WRAPPER\\n"; }}\n'
                            f"alias {runtime}='false'\n"
                            + (f"hash -p /bin/false {runtime}\n" if shell == "bash" else f"hash {runtime}=/bin/false\n")
                        )
                        process = subprocess.run(
                            [shell_binary, "-f", "-c", setup + body + f"\n{runtime}\n"],
                            env=fixture.env, text=True, capture_output=True, check=True,
                        )
                        output = process.stdout
                        return ""
                    marker = argv[argv.index("--match") + 1]
                    return {"type": "output_matched", "pane_id": "w1:p1", "matched_line": marker,
                            "read": {"text": output}}

                herdr_dispatch._run_herdr = run
                herdr_dispatch._validate_pane = lambda *args: None
                herdr_dispatch._bind_pane_environment(
                    "fake", "w1:p1", "w1", fixture.repo,
                    {"launch_env": {"CLAUDE_CONFIG_DIR": None}, "account_id": "personal"},
                    fixture.env, prep_dir=fixture.rd / "prep",
                    runtime_binary=str(selected), runtime=runtime,
                )
                assert "BINARY_ACCOUNT=unset" in output and "WRAPPER" not in output, output
            finally:
                herdr_dispatch._run_herdr = original_run
                herdr_dispatch._validate_pane = original_validate
                fixture.close()


def test_op_env_prep_only_for_configured_claude_pane():
    fake_op = (
        "#!/bin/sh\n"
        '[ "$1" = run ] || exit 1\n'
        'while [ "$1" != -- ]; do shift; done\n'
        "shift\n"
        'GH_TOKEN=resolved-gh exec "$@"\n'
    )
    for shell in ("bash", "zsh"):
        shell_binary = shutil.which(shell)
        if shell_binary is None:
            print(f"SKIP  {shell} op-env prep probe: shell unavailable")
            continue
        for configured, runtime in ((True, "claude"), (False, "claude"), (True, "codex")):
            fixture = Fixture()
            original_run = herdr_dispatch._run_herdr
            original_validate = herdr_dispatch._validate_pane
            try:
                op = fixture.runtime_dir / "op"
                op.write_text(fake_op)
                op.chmod(0o700)
                selected = fixture.runtime_dir / runtime
                selected.write_text('#!/bin/sh\nprintf "AGENT_GH=%s\\n" "${GH_TOKEN-unset}"\n')
                selected.chmod(0o700)
                if configured:
                    (fixture.repo / "op.env").write_text("OP_SERVICE_ACCOUNT_TOKEN=sa-fixture-value\n")
                    (fixture.repo / "op.env").chmod(0o600)
                    (fixture.repo / "project.env").write_text("GH_TOKEN=op://V/gh/token\n")
                output = ""
                waits = []

                def run(_cli, argv, **kwargs):
                    nonlocal output
                    if argv[:2] == ["pane", "run"]:
                        if not argv[3].startswith(". "):
                            return ""  # the shell-readiness line
                        body = Path(shlex.split(argv[3])[1]).read_text()
                        process = subprocess.run(
                            [shell_binary, "-f", "-c", body + f"\n{runtime}\n"],
                            env=fixture.env, text=True, capture_output=True, check=True,
                        )
                        output = process.stdout
                        return ""
                    marker = argv[argv.index("--match") + 1]
                    waits.append(argv[argv.index("--timeout") + 1])
                    return {"type": "output_matched", "pane_id": "w1:p1", "matched_line": marker,
                            "read": {"text": output}}

                herdr_dispatch._run_herdr = run
                herdr_dispatch._validate_pane = lambda *args: None
                herdr_dispatch._bind_pane_environment(
                    "fake", "w1:p1", "w1", fixture.repo,
                    {"launch_env": {"CLAUDE_CONFIG_DIR": None}, "account_id": "personal"},
                    fixture.env, prep_dir=fixture.rd / "prep",
                    runtime_binary=str(selected), runtime=runtime,
                )
                wanted = configured and runtime == "claude"
                case = (shell, configured, runtime)
                assert ("AGENT_GH=resolved-gh" in output) is wanted, (case, output)
                assert ("AGENT_GH=unset" in output) is not wanted, (case, output)
                assert waits[-1] == ("50000" if wanted else "10000"), (case, waits)
                assert "sa-fixture-value" not in output, (case, output)
            finally:
                herdr_dispatch._run_herdr = original_run
                herdr_dispatch._validate_pane = original_validate
                fixture.close()


def test_prompt_is_literal_argv_and_wait_is_only_a_hint():
    fixture = Fixture()
    try:
        result = fixture.launch()
        prompt = next(call for call in fixture.calls() if call[:2] == ["agent", "prompt"])
        assert prompt[:3] == ["agent", "prompt", "impl-td-a"], prompt
        assert prompt[3].startswith("brief $HOME; `literal`\n\n"), prompt
        assert "Lifecycle attempt context:" in prompt[3], prompt
        assert "--runtime codex" in prompt[3], prompt
        assert "Keep the source tree read-only" not in prompt[3], prompt
        assert "approval is rejected" not in prompt[3], prompt
        # --until bounds the wait to ACCEPTANCE. Without it herdr's default
        # predicate is idle|done|blocked -- the first turn FINISHING -- so a
        # normally-long first turn times out and the attempt is misrecorded
        # launch_failed while the worker is live.
        assert prompt[4:] == [
            "--wait", "--until", "working", "--until", "blocked",
            "--timeout", "1000",
        ], prompt
        assert result["prompt_state"] == "working", result
        assert result["completion_authoritative"] is False, result
        assert not (fixture.rd / "tasks" / "td-a.done.json").exists()
    finally:
        fixture.close()


def test_claude_prompt_receives_reserved_attempt_context_without_approval_wording():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.launch(route=claude_route())
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        prompt = next(
            call for call in fixture.calls() if call[:2] == ["agent", "prompt"]
        )[3]
        assert "Lifecycle attempt context:" in prompt, prompt
        for value in (
            attempt["launch_id"],
            attempt["source_head_sha"],
            attempt["pane_id"],
            attempt["workspace_id"],
            "--runtime claude",
            "--phase implement",
        ):
            assert value in prompt, (value, prompt)
        assert "Keep the source tree read-only" not in prompt, prompt
        assert "approval is rejected" not in prompt, prompt
    finally:
        fixture.close()


def start_argv(fixture):
    start = next(call for call in fixture.calls() if call[:2] == ["agent", "start"])
    return start[start.index("--") + 1 :]


def test_claude_writable_launch_adds_resolved_todos_target():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        target = Path(fixture.temp.name) / "main-todos"
        target.mkdir()
        (fixture.repo / ".todos").symlink_to(target)
        fixture.launch(route=claude_route())
        argv = start_argv(fixture)
        assert argv.count("--add-dir") == 1, argv
        assert argv[argv.index("--add-dir") + 1] == str(target.resolve()), argv
        assert argv.index("--add-dir") < argv.index("--permission-mode"), argv
    finally:
        fixture.close()


def test_claude_launch_skips_todos_add_dir_when_read_only_or_absent():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        target = Path(fixture.temp.name) / "main-todos"
        target.mkdir()
        (fixture.repo / ".todos").symlink_to(target)
        fixture.launch(sandbox="read-only", route=claude_route())
        assert "--add-dir" not in start_argv(fixture)
    finally:
        fixture.close()

    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.launch(route=claude_route())
        assert "--add-dir" not in start_argv(fixture)
    finally:
        fixture.close()

    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        (fixture.repo / ".todos").mkdir()
        fixture.launch(route=claude_route())
        assert "--add-dir" not in start_argv(fixture)
    finally:
        fixture.close()

    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        (fixture.repo / ".todos").symlink_to(Path(fixture.temp.name) / "never-created")
        fixture.launch(route=claude_route())
        assert "--add-dir" not in start_argv(fixture)
    finally:
        fixture.close()


def launch_from_worktree(fixture, todos_link, route):
    """Launch a Claude worker from a linked worktree whose .todos is todos_link."""
    main_todos = Path(fixture.temp.name) / "main-todos"
    main_todos.mkdir()
    (fixture.repo / ".todos").symlink_to(main_todos)
    worktree = Path(fixture.temp.name) / "wt"
    subprocess.run(
        ["git", "-C", str(fixture.repo), "worktree", "add", "-q", "-b", "wt-branch", str(worktree)],
        check=True,
    )
    (worktree / ".todos").symlink_to(todos_link)
    fixture.env["FAKE_CWD"] = str(worktree.resolve())
    context = core.repository_context(worktree)
    task = json.loads(fixture.task_file.read_text())
    task.update(worktree=str(worktree.resolve()), branch=context["branch"], base_sha=context["head"])
    fixture.task_file.write_text(json.dumps(task))
    herdr_dispatch.launch(
        repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
        workspace_id="w1", pane_id="w1:p1", phase="implement", agent="impl-td-a",
        route=route, cwd=worktree, sandbox="workspace-write", prompt="brief",
        herdr_cli=str(fixture.bin), env=fixture.env,
        start_timeout_ms=4000, prompt_timeout_ms=1000,
    )
    return main_todos


def test_claude_launch_skips_todos_link_outside_main_todos():
    for relative in (False, True):
        fixture = Fixture()
        try:
            fixture.env["FAKE_RUNTIME"] = "claude"
            other = Path(fixture.temp.name) / "other-dir"
            other.mkdir()
            link = os.path.relpath(other, Path(fixture.temp.name) / "wt") if relative else other
            launch_from_worktree(fixture, link, claude_route())
            assert "--add-dir" not in start_argv(fixture), start_argv(fixture)
        finally:
            fixture.close()


def test_claude_launch_appends_main_todos_to_route_add_dirs():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        extra = Path(fixture.temp.name) / "extra"
        extra.mkdir()
        main_todos = Path(fixture.temp.name) / "main-todos"
        route = {**claude_route(), "add_dirs": [str(extra)]}
        launch_from_worktree(fixture, main_todos, route)
        argv = start_argv(fixture)
        dirs = [argv[i + 1] for i, a in enumerate(argv) if a == "--add-dir"]
        assert dirs == [str(extra.resolve()), str(main_todos.resolve())], argv
    finally:
        fixture.close()


def test_claude_reviewer_pane_launch_passes_strict_mcp_config():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        route = agent_runtime.resolve_route(
            "claude",
            "development_reviewer",
            capabilities={
                "models": {
                    "sonnet": {
                        "status": "available",
                        "efforts": ["medium", "high"],
                    }
                }
            },
        )
        fixture.launch(sandbox="read-only", route=route)
        start = next(
            call for call in fixture.calls() if call[:2] == ["agent", "start"]
        )
        settings = json.dumps({"permissions": {"deny": [
            f"Edit(/{fixture.repo}/**)", f"Write(/{fixture.repo}/**)"]}})
        assert start[start.index("--") + 1 :] == [
            "--model",
            "sonnet",
            "--effort",
            "high",
            "--permission-mode",
            "auto",
            "--settings",
            settings,
            "--strict-mcp-config",
            "--plugin-dir",
            str(agent_runtime.USAGE_PLUGIN_DIR),
        ], start
    finally:
        fixture.close()


def test_read_only_codex_launch_does_not_claim_lifecycle_writes():
    fixture = Fixture()
    try:
        result = fixture.launch(sandbox="read-only")
        start = next(
            call for call in fixture.calls() if call[:2] == ["agent", "start"]
        )
        assert "--add-dir" not in start, start
        assert start[-4:] == [
            '-c',
            'approvals_reviewer="auto_review"',
            '-a',
            'on-request',
        ], start
        prompt = next(
            call for call in fixture.calls() if call[:2] == ["agent", "prompt"]
        )
        assert "Lifecycle publication authorization:" in prompt[3], prompt
        assert str((fixture.rd / "tasks" / "td-a.done.json").resolve()) in prompt[3]
        assert "approval is rejected, report blocked" in prompt[3], prompt
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        for value in (
            attempt["launch_id"], attempt["source_head_sha"], attempt["pane_id"],
            attempt["workspace_id"], str(fixture.repo.resolve()), fixture.slug,
            "--repo-path", "--runtime codex", "--phase implement",
        ):
            assert value in prompt[3], (value, prompt)
        assert result["completion_authoritative"] is False, result
        assert result["strict_ready"] is False, result
    finally:
        fixture.close()


def test_ship_launch_names_the_agent_its_launch_id_and_points_at_ship_json():
    fixture = Fixture()
    original_uuid4 = herdr_dispatch.uuid.uuid4
    try:
        herdr_dispatch.uuid.uuid4 = lambda: herdr_dispatch.uuid.UUID(int=0)
        launch_id = "ship-td-a-000000000000"
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.env["FAKE_AGENT"] = launch_id
        result = herdr_dispatch.launch(
            repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
            workspace_id="w1", pane_id="w1:p1", phase="ship", agent="ship-td-a",
            route=ship_route(), cwd=fixture.repo, sandbox="read-only",
            prompt="run the gate", herdr_cli=str(fixture.bin), env=fixture.env,
            start_timeout_ms=4000, prompt_timeout_ms=1000,
        )
        row = fixture.worker_records()[-1]
        assert result["launch_id"] == launch_id, result
        assert row["phase"] == "ship" and row["status"] == "launched", row
        assert row["agent"] == row["launch_id"] == launch_id, row
        start = next(c for c in fixture.calls() if c[:2] == ["agent", "start"])
        assert start[2] == launch_id, start
        prompt = next(c for c in fixture.calls() if c[:2] == ["agent", "prompt"])[3]
        ship_json = (fixture.rd / "artifacts" / "td-a" / f"ship-{launch_id}" / "ship.json").resolve()
        assert str(ship_json) in prompt, prompt
        assert f"launch_id={launch_id} phase=ship" in prompt, prompt
        for absent in ("emit-done", "emit-review", "herdr_orch_core.py"):
            assert absent not in prompt, (absent, prompt)
    finally:
        herdr_dispatch.uuid.uuid4 = original_uuid4
        fixture.close()


def test_ship_launch_refuses_a_pane_a_non_ship_row_used():
    fixture = Fixture()
    try:
        head = core.repository_context(fixture.repo)["head"]
        task = json.loads(fixture.task_file.read_text())
        task.update(status="reviewed",
                    workers=[settle_row("implement", "impl-td-a-000000000001", "w1:p1", head)])
        fixture.task_file.write_text(json.dumps(task))
        before = fixture.task_file.read_text()
        fixture.env["FAKE_RUNTIME"] = "claude"
        try:
            herdr_dispatch.launch(
                repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
                workspace_id="w1", pane_id="w1:p1", phase="ship", agent="ship-td-a",
                route=ship_route(), cwd=fixture.repo, sandbox="read-only",
                prompt="run the gate", herdr_cli=str(fixture.bin), env=fixture.env,
                start_timeout_ms=4000, prompt_timeout_ms=1000,
            )
        except herdr_dispatch.DispatchError as exc:
            assert str(exc) == "a ship launch needs its own pane: split one in the task workspace", exc
        else:
            raise AssertionError("a ship launch into an implement pane was accepted")
        assert fixture.task_file.read_text() == before
        assert fixture.calls() == [], fixture.calls()
    finally:
        fixture.close()


def test_ship_launch_accepts_a_pane_only_ship_rows_used():
    fixture = Fixture()
    original_uuid4 = herdr_dispatch.uuid.uuid4
    try:
        head = core.repository_context(fixture.repo)["head"]
        prior = settle_row("ship", "ship-td-a-000000000009", "w1:p1", head)
        task = json.loads(fixture.task_file.read_text())
        task.update(status="reviewed", workers=[prior])
        fixture.task_file.write_text(json.dumps(task))
        herdr_dispatch.uuid.uuid4 = lambda: herdr_dispatch.uuid.UUID(int=0)
        launch_id = "ship-td-a-000000000000"
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.env["FAKE_AGENT"] = launch_id
        result = herdr_dispatch.launch(
            repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
            workspace_id="w1", pane_id="w1:p1", phase="ship", agent="ship-td-a",
            route=ship_route(), cwd=fixture.repo, sandbox="read-only",
            prompt="run the gate", herdr_cli=str(fixture.bin), env=fixture.env,
            start_timeout_ms=4000, prompt_timeout_ms=1000,
        )
        rows = fixture.worker_records()
        assert result["launch_id"] == launch_id, result
        assert [r["launch_id"] for r in rows] == [prior["launch_id"], launch_id], rows
    finally:
        herdr_dispatch.uuid.uuid4 = original_uuid4
        fixture.close()


def test_ship_launch_fits_a_long_task_id_in_the_agent_name_limit():
    fixture = Fixture()
    original_uuid4 = herdr_dispatch.uuid.uuid4
    try:
        herdr_dispatch.uuid.uuid4 = lambda: herdr_dispatch.uuid.UUID(int=0)
        long_agent = "ship-2026-09-29-tell-every-sessi"
        launch_id = f"{long_agent}-000000000000"
        agent_name = herdr_dispatch.ship_agent_name(launch_id)
        assert len(agent_name) <= 32 and agent_name.endswith("000000000000"), agent_name
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.env["FAKE_AGENT"] = agent_name
        result = herdr_dispatch.launch(
            repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
            workspace_id="w1", pane_id="w1:p1", phase="ship", agent=long_agent,
            route=ship_route(), cwd=fixture.repo, sandbox="read-only",
            prompt="run the gate", herdr_cli=str(fixture.bin), env=fixture.env,
            start_timeout_ms=4000, prompt_timeout_ms=1000,
        )
        row = fixture.worker_records()[-1]
        assert result["launch_id"] == launch_id, result
        assert row["launch_id"] == launch_id and row["agent"] == agent_name, row
        start = next(c for c in fixture.calls() if c[:2] == ["agent", "start"])
        assert start[2] == agent_name and len(start[2]) <= 32, start
        get = next(c for c in fixture.calls() if c[:2] == ["agent", "get"])
        assert get[2] == agent_name, get
    finally:
        herdr_dispatch.uuid.uuid4 = original_uuid4
        fixture.close()


def test_ship_launch_id_parses_back_to_the_brief_agent():
    for brief_agent in ("ship-td-a", "ship-2026-09-29-tell-every-sessi"):
        fixture = Fixture()
        try:
            launch_id_agent = herdr_dispatch.ship_agent_name(f"{brief_agent}-000000000000")
            fixture.env["FAKE_RUNTIME"] = "claude"
            fixture.env["FAKE_AGENT"] = launch_id_agent
            original_uuid4 = herdr_dispatch.uuid.uuid4
            herdr_dispatch.uuid.uuid4 = lambda: herdr_dispatch.uuid.UUID(int=0)
            try:
                herdr_dispatch.launch(
                    repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
                    workspace_id="w1", pane_id="w1:p1", phase="ship", agent=brief_agent,
                    route=ship_route(), cwd=fixture.repo, sandbox="read-only",
                    prompt="run the gate", herdr_cli=str(fixture.bin), env=fixture.env,
                    start_timeout_ms=4000, prompt_timeout_ms=1000,
                )
            finally:
                herdr_dispatch.uuid.uuid4 = original_uuid4
            row = fixture.worker_records()[-1]
            assert core.launch_brief_agent(row["launch_id"]) == brief_agent, row
        finally:
            fixture.close()


def test_ship_launch_refuses_a_writable_sandbox_a_codex_runtime_or_an_odd_agent():
    fixture = Fixture()
    try:
        route_message = "a ship launch requires the claude runtime and the read-only sandbox"
        cases = (
            ("workspace-write", ship_route(), "ship-td-a", route_message),
            ("read-only", codex_route(), "ship-td-a", route_message),
            ("read-only", ship_route(), "ship/td-a", "a ship agent name must be a plain id"),
        )
        for sandbox, route, agent, message in cases:
            try:
                herdr_dispatch.launch(
                    repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
                    workspace_id="w1", pane_id="w1:p1", phase="ship", agent=agent,
                    route=route, cwd=fixture.repo, sandbox=sandbox,
                    prompt="run the gate", herdr_cli=str(fixture.bin), env=fixture.env,
                    start_timeout_ms=4000, prompt_timeout_ms=1000,
                )
            except herdr_dispatch.DispatchError as exc:
                assert str(exc) == message, (sandbox, agent, exc)
            else:
                raise AssertionError(f"ship launch accepted: {sandbox} {agent}")
        assert fixture.worker_records() == [], fixture.worker_records()
        assert fixture.calls() == [], fixture.calls()
    finally:
        fixture.close()


def test_unknown_phase_is_refused_with_the_supported_list():
    fixture = Fixture()
    try:
        prompt_file = fixture.root / "prompt.md"
        prompt_file.write_text("brief\n")
        process = subprocess.run(
            [sys.executable, str(Path(herdr_dispatch.__file__).resolve()), "launch",
             "--repo-slug", fixture.slug, "--task-id", "td-a", "--session", "S",
             "--workspace-id", "w1", "--pane-id", "w1:p1", "--phase", "deploy",
             "--agent", "x-td-a", "--route-json", json.dumps(ship_route()),
             "--cwd", str(fixture.repo), "--sandbox", "read-only",
             "--prompt-file", str(prompt_file), "--fence", "1"],
            capture_output=True, text=True, check=False, env=fixture.env,
        )
        assert process.returncode == 2, process
        assert json.loads(process.stdout) == {
            "status": "error",
            "error": "unsupported phase: deploy (expected one of: plan, implement, "
                     "review, think, read, mechanical, ship)",
        }, process.stdout
        assert fixture.worker_records() == [], fixture.worker_records()
        assert fixture.calls() == [], fixture.calls()
    finally:
        fixture.close()


def test_reprompt_refuses_a_ship_launch():
    fixture = Fixture()
    try:
        before = fixture.task_file.read_text()
        try:
            herdr_dispatch.reprompt(
                repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
                workspace_id="w1", launch_id="ship-td-a-000000000000", phase="ship",
                cwd=fixture.repo, prompt="continue", runtime="claude",
                herdr_cli=str(fixture.bin), env=fixture.env, prompt_timeout_ms=1000,
            )
        except herdr_dispatch.DispatchError as exc:
            assert str(exc) == "a ship launch is never reprompted; dispatch a fresh ship launch", exc
        else:
            raise AssertionError("a ship reprompt was accepted")
        assert fixture.task_file.read_text() == before
        assert fixture.calls() == [], fixture.calls()
    finally:
        fixture.close()


def test_bound_prompt_carries_binding_emitter_and_review_fields():
    fixture = LeadFixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.launch(route=claude_route())
        prompt = fixture.prompt_calls()[0][3]
        row = fixture.bound_workers()[-1]
        assert "Lifecycle attempt context:" in prompt, prompt
        assert f"--binding {fixture.binding}" in prompt, prompt
        assert "--phase implement" in prompt and "--base-sha" in prompt, prompt
        assert "--reviewed-base-sha" not in prompt and "--reviewer-session" not in prompt, prompt
        assert f"leads/{fixture.binding}/tasks/td-a.done.json" in prompt, prompt
        assert row["launch_id"] in prompt and row["source_head_sha"] in prompt, prompt
    finally:
        fixture.close()
    head = None
    fixture = LeadFixture()
    try:
        head = fixture.lead_context["head"]
        fixture.write_bound_task(
            bound_task_record(fixture, fixture.lead_context, review_head_sha=head)
        )
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.env["FAKE_AGENT"] = "rev-td-a"
        fixture.launch(route=claude_route(), phase="review", agent="rev-td-a")
        prompt = fixture.prompt_calls()[0][3]
        assert "emit-review" in prompt and f"--binding {fixture.binding}" in prompt, prompt
        assert f"--reviewed-base-sha {head}" in prompt, prompt
        assert "--reviewer-session <your own session id>" in prompt, prompt
        assert f"leads/{fixture.binding}/tasks/td-a.review.json" in prompt, prompt
    finally:
        fixture.close()


def test_bound_review_prompt_names_the_row_pinned_base():
    old, new = "a" * 40, "b" * 40
    fixture = LeadFixture()
    try:
        head = fixture.lead_context["head"]
        fixture.write_bound_task(
            bound_task_record(fixture, fixture.lead_context, review_head_sha=head)
        )
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.env["FAKE_AGENT"] = "rev-td-a"
        fixture.launch(route=claude_route(), phase="review", agent="rev-td-a")
        task = json.loads(fixture.bound_task_file.read_text())
        row = task["workers"][-1]
        assert row["review_base_sha"] == head, row
        task["base_sha"] = new
        task["workers"][-1] = {**row, "review_base_sha": old}
        prompt = herdr_dispatch._lifecycle_prompt(
            "brief", {**row, "task_id": "td-a", "worktree": task["worktree"], "repo_slug": task["repo_slug"]}, task, fixture.rd / "leads" / fixture.binding, False,
            approval_mediated=False, binding=fixture.binding,
        )
        assert f"--reviewed-base-sha {old}" in prompt, prompt
        assert new not in prompt, prompt
    finally:
        fixture.close()


def test_wrong_worktree_rejects_before_attempt_or_start():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "wrong-pane"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "worktree" in str(exc), exc
        else:
            raise AssertionError("wrong pane worktree was accepted")
        task = json.loads(fixture.task_file.read_text())
        assert task["workers"] == [], task
        assert not any(call[:2] == ["agent", "start"] for call in fixture.calls())
    finally:
        fixture.close()


def test_invalid_task_base_sha_rejects_before_attempt_or_start():
    fixture = Fixture()
    try:
        task = json.loads(fixture.task_file.read_text())
        fixture.task_file.write_text(json.dumps({**task, "base_sha": "not-a-sha"}))
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "worktree and branch" in str(exc), exc
        else:
            raise AssertionError("task with invalid base SHA was launched")
        assert fixture.calls() == [], fixture.calls()
        assert json.loads(fixture.task_file.read_text())["workers"] == []
    finally:
        fixture.close()


def test_task_designated_linked_worktree_rejects_other_checkout():
    fixture = Fixture()
    try:
        linked = fixture.root / "linked"
        subprocess.run(
            ["git", "-C", str(fixture.repo), "worktree", "add", "-q", "-b", "linked", str(linked)],
            check=True,
        )
        task = json.loads(fixture.task_file.read_text())
        fixture.task_file.write_text(
            json.dumps({**task, "worktree": str(linked), "branch": "linked"})
        )
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "designated worktree" in str(exc), exc
        else:
            raise AssertionError("mismatched task worktree launched")
        assert not any(call[:2] == ["agent", "start"] for call in fixture.calls())
    finally:
        fixture.close()


def test_explicit_todo_binding_must_be_ready_online_before_dispatch():
    fixture = Fixture()
    try:
        task = json.loads(fixture.task_file.read_text())
        todo_id = "2026-09-07-runtime-policy"
        fixture.task_file.write_text(json.dumps({**task, "todo_id": todo_id}))
        todos = fixture.root / "todos.sh"
        todos.write_text(
            "#!/bin/sh\n"
            "printf '%s\\n' \"$*\" > \"$TODO_LOG\"\n"
            "printf '%s\\n' '{\"ready\":false,\"task_id\":\"2026-09-07-runtime-policy\",\"dependencies\":[]}'\n"
            "exit 3\n",
        )
        todos.chmod(todos.stat().st_mode | stat.S_IXUSR)
        fixture.env["TODO_LOG"] = str(fixture.root / "todo-call")
        try:
            fixture.launch(todos_cli=todos)
        except herdr_dispatch.DispatchError as exc:
            assert "TODO dependencies are not ready" in str(exc), exc
        else:
            raise AssertionError("blocked TODO dependency launched")
        assert (fixture.root / "todo-call").read_text().strip() == (
            f"ready {todo_id} --online"
        )
        assert fixture.calls() == [], fixture.calls()
        todos.write_text(
            "#!/bin/sh\nprintf '%s\\n' "
            "'{\"ready\":true,\"task_id\":\"2026-09-07-runtime-policy\","
            "\"dependencies\":[\"bad\"]}'\n"
        )
        todos.chmod(todos.stat().st_mode | stat.S_IXUSR)
        try:
            fixture.launch(todos_cli=todos)
        except herdr_dispatch.DispatchError as exc:
            assert "result is invalid" in str(exc), exc
        else:
            raise AssertionError("malformed TODO readiness dispatched")
    finally:
        fixture.close()


def test_stale_agent_readiness_marks_launch_failed():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "stale-agent"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "current attempt" in str(exc), exc
        else:
            raise AssertionError("stale agent data was accepted")
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launch_failed", attempt
        assert not (fixture.rd / "tasks" / "td-a.done.json").exists()
    finally:
        fixture.close()


def test_fresh_codex_hook_review_modal_blocks_before_prompt():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "hook-review-required"
        result = fixture.launch()
        assert result["status"] == "blocked", result
        assert result["reason"] == "codex-hook-review-required", result
        assert result["completion_candidate"] is False, result
        assert result["completion_authoritative"] is False, result
        assert result["strict_ready"] is False, result
        assert not any(
            call[:2] == ["agent", "prompt"] for call in fixture.calls()
        ), fixture.calls()
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "blocked", attempt
        assert attempt["blocked_reason"] == "codex-hook-review-required", attempt
    finally:
        fixture.close()


def test_stale_hook_review_text_does_not_block_fresh_ready_boundary():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "stale-hook-review"
        result = fixture.launch()
        assert result["status"] == "launched", result
        assert any(
            call[:2] == ["agent", "prompt"] for call in fixture.calls()
        ), fixture.calls()
    finally:
        fixture.close()


def test_current_codex_hook_review_variants_are_narrowly_recognized():
    before = "shell prompt"
    overview = (
        "Hooks\n"
        "Lifecycle hooks from config and enabled plugins.\n"
        "1 hook needs review before it can run.\n"
        "Press t to trust all; enter to review hooks; esc to"
    )
    selected = (
        "Stop hooks\n"
        "1 hook needs review before it can run.\n"
        "Trust     New hook - review required\n"
        "Press t to trust; esc to go back"
    )
    unrelated = (
        "Hooks need review\n"
        "Review hooks\n"
        "Press enter to confirm or esc to go back"
    )
    assert herdr_dispatch._fresh_codex_hook_review_required(before, overview)
    assert herdr_dispatch._fresh_codex_hook_review_required(before, selected)
    assert not herdr_dispatch._fresh_codex_hook_review_required(before, unrelated)


def test_start_failure_never_emits_completion():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "start-fail"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "agent_not_ready" in str(exc), exc
        else:
            raise AssertionError("failed native start was accepted")
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launch_failed", attempt
        assert not (fixture.rd / "tasks" / "td-a.done.json").exists()
    finally:
        fixture.close()


def test_malformed_herdr_json_fails_before_attempt():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "malformed-pane"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "malformed JSON" in str(exc), exc
        else:
            raise AssertionError("malformed pane JSON was accepted")
        assert json.loads(fixture.task_file.read_text())["workers"] == []
    finally:
        fixture.close()


def test_prompt_wait_timeout_reconciles_to_launched_when_agent_is_live():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-timeout"
        result = fixture.launch()
        assert result["status"] == "launched", result
        assert result["prompt_state"] == "working", result
        assert result["prompt_wait"] == "late-ready", result
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launched", attempt
        assert attempt["prompt_state"] == "working", attempt
        assert attempt["prompt_wait"] == "late-ready", attempt
        # The timeout is recorded, not swallowed: a re-poll ran after the prompt.
        gets = [c for c in fixture.calls() if c[:2] == ["agent", "get"]]
        assert len(gets) == 2, gets
    finally:
        fixture.close()


def test_prompt_wait_timeout_on_a_dead_agent_still_records_launch_failed():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-timeout-idle"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            # The PROMPT's error surfaces, never the re-poll's. result_object
            # flattens every error envelope to this one message, so the herdr
            # error code itself is not recoverable here.
            assert str(exc) == "Herdr agent prompt did not report success: timeout", exc
        else:
            raise AssertionError("an idle agent after a prompt timeout was accepted")
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launch_failed", attempt
        assert "prompt_wait" not in attempt, attempt
        assert not (fixture.rd / "tasks" / "td-a.done.json").exists()
        # Proves the re-poll actually ran and returned idle, rather than the
        # case passing because no reconciliation happened at all.
        gets = [c for c in fixture.calls() if c[:2] == ["agent", "get"]]
        assert len(gets) == 2, gets
    finally:
        fixture.close()


def test_blocked_agent_after_a_prompt_failure_is_never_called_launched():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-timeout-blocked"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc) == "Herdr agent prompt did not report success: timeout", exc
        else:
            raise AssertionError("a blocked agent must not rescue the attempt")
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        # herdr refuses a submission to an already-blocked agent with
        # agent_blocked BEFORE writing any input, and `agent get` cannot tell
        # that refusal from a brief that landed and then hit a permission
        # prompt. Calling it launched would strand a phantom worker.
        assert attempt["status"] == "launch_failed", attempt
        assert "prompt_wait" not in attempt, attempt
        # Proves the re-poll ran and REJECTED blocked, rather than the case
        # passing because no reconciliation was attempted at all.
        gets = [c for c in fixture.calls() if c[:2] == ["agent", "get"]]
        assert len(gets) == 2, gets
    finally:
        fixture.close()


def test_agent_blocked_refusal_is_never_reconciled_even_if_agent_goes_working():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-refused-blocked"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc).endswith(": agent_blocked"), exc
        else:
            raise AssertionError("a refused submission was reconciled")
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launch_failed", attempt
        # The agent reports `working` here. Only herdr's error code proves the
        # submission was refused before any input was written, so the re-poll
        # must be skipped entirely rather than trusting the observed state.
        gets = [c for c in fixture.calls() if c[:2] == ["agent", "get"]]
        assert len(gets) == 1, gets
    finally:
        fixture.close()


def test_agent_blocked_at_a_nonzero_exit_is_never_reconciled():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-blocked-exit1"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc).endswith(": agent_blocked"), exc
        else:
            raise AssertionError("a refused submission was reconciled")
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launch_failed", attempt
        # Live herdr reports this refusal on stderr at a nonzero exit, not
        # only the exit-0 error shape; the re-poll must still be skipped.
        gets = [c for c in fixture.calls() if c[:2] == ["agent", "get"]]
        assert len(gets) == 1, gets
    finally:
        fixture.close()


def test_done_agent_after_a_prompt_failure_reconciles_to_launched():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-timeout-done"
        result = fixture.launch()
        # Readiness proved the agent idle, so a completed turn can only be the
        # one this prompt started: the brief landed and finished inside the
        # wait window.
        assert result["status"] == "launched", result
        assert result["prompt_state"] == "done", result
        assert result["prompt_wait"] == "late-ready", result
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launched", attempt
        assert attempt["prompt_state"] == "done", attempt
    finally:
        fixture.close()


def test_late_ready_records_why_the_wait_failed():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-timeout"
        result = fixture.launch()
        assert result["prompt_wait"] == "late-ready", result
        cause = result["prompt_wait_cause"]
        # herdr's own error code is carried through; without it every envelope
        # failure flattens to one message and the field records nothing useful.
        assert cause == "Herdr agent prompt did not report success: timeout", cause
        assert cause.endswith("timeout"), cause
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["prompt_wait_cause"] == cause, attempt
    finally:
        fixture.close()


def test_failed_repoll_surfaces_the_prompt_error_not_the_polls():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "prompt-timeout-poll-fails"
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            # The re-poll is diagnostic. Its own failure is swallowed so the
            # record explains why the PROMPT failed, not why the probe did:
            # a server_not_running here would misdirect whoever reads it.
            assert str(exc) == "Herdr agent prompt did not report success: timeout", exc
            assert "server_not_running" not in str(exc), exc
        else:
            raise AssertionError("a failed re-poll must not rescue the attempt")
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launch_failed", attempt
    finally:
        fixture.close()


def test_clean_prompt_wait_records_accepted():
    fixture = Fixture()
    try:
        result = fixture.launch()
        assert result["prompt_wait"] == "accepted", result
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["prompt_wait"] == "accepted", attempt
        gets = [c for c in fixture.calls() if c[:2] == ["agent", "get"]]
        assert len(gets) == 1, gets
    finally:
        fixture.close()


def test_presentation_failure_is_reported_after_successful_launch():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "metadata-fail"
        result = fixture.launch()
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["status"] == "launched", attempt
        assert result["presentation"]["status"] == "unsupported", result
        assert "presentation_unsupported" in result["presentation"]["reason"], result
    finally:
        fixture.close()


def test_launch_waits_for_a_fresh_panes_shell_before_validating():
    fx = Fixture()
    try:
        fx.env["FAKE_HERDR_MODE"] = "shell-starting"
        result = fx.launch()
        assert result["status"] == "launched", result
        calls = fx.calls()
        first_run = next(i for i, c in enumerate(calls) if c[:2] == ["pane", "run"])
        reads = [c for c in calls[:first_run] if c[:2] == ["pane", "process-info"]]
        assert len(reads) == 3, calls
    finally:
        fx.close()


def test_launch_refuses_a_pane_that_never_reaches_its_shell_after_the_bounded_wait():
    fx = Fixture()
    try:
        fx.env["FAKE_HERDR_MODE"] = "process-info-foreground-busy"
        try:
            fx.launch()
        except herdr_dispatch.DispatchError as exc:
            assert str(exc) == herdr_dispatch_cli.NOT_AT_SHELL, exc
        else:
            raise AssertionError("launch accepted a pane that is never at its shell")
        calls = fx.calls()
        reads = [c for c in calls if c[:2] == ["pane", "process-info"]]
        assert len(reads) == herdr_dispatch.SHELL_READY_POLLS, calls
        assert not [c for c in calls if c[:2] == ["pane", "run"]], calls
        assert fx.worker_records() == [], fx.worker_records()
    finally:
        fx.close()


def test_launch_requires_managed_herdr_environment():
    fixture = Fixture()
    try:
        fixture.env.pop("HERDR_ENV")
        try:
            fixture.launch()
        except herdr_dispatch.DispatchError as exc:
            assert "Herdr-managed" in str(exc), exc
        else:
            raise AssertionError("unmanaged launch was accepted")
        assert fixture.calls() == [], fixture.calls()
        assert json.loads(fixture.task_file.read_text())["workers"] == []
    finally:
        fixture.close()


def test_native_start_timeout_range_fails_before_mutation():
    fixture = Fixture()
    try:
        for timeout in (3000, 300001):
            try:
                herdr_dispatch.launch(
                    repo_slug=fixture.slug, task_id="td-a", session="S", fence=1,
                    workspace_id="w1", pane_id="w1:p1", phase="implement",
                    agent="impl-td-a", route=codex_route(), cwd=fixture.repo,
                    sandbox="workspace-write", prompt="brief", herdr_cli=str(fixture.bin),
                    env=fixture.env, start_timeout_ms=timeout, prompt_timeout_ms=1000,
                )
            except herdr_dispatch.DispatchError as exc:
                assert "start_timeout_ms" in str(exc), exc
            else:
                raise AssertionError(f"invalid native start timeout accepted: {timeout}")
        assert fixture.calls() == [], fixture.calls()
    finally:
        fixture.close()


def test_target_shell_account_environment_is_applied_and_verified():
    fixture = Fixture()
    try:
        herdr_dispatch._bind_pane_environment(
            str(fixture.bin),
            "w1:p1",
            "w1",
            fixture.repo,
            {
                "launch_env": {"CLAUDE_CONFIG_DIR": None},
                "account_id": "account-123",
            },
            fixture.env,
            prep_dir=fixture.rd / "prep",
        )
        run = next(call for call in fixture.calls() if call[:2] == ["pane", "run"])
        script = (fixture.root / "prep-copy").read_text()
        assert run[2] == "w1:p1" and "unset CLAUDE_CONFIG_DIR" in script, (run, script)
        codex_home = fixture.root / "Codex Home"
        herdr_dispatch._bind_pane_environment(
            str(fixture.bin), "w1:p1", "w1", fixture.repo,
            {
                "launch_env": {
                    "CODEX_HOME": str(codex_home),
                    "CLAUDE_CONFIG_DIR": None,
                    "CLAUDE_PERSONAL_ONLY": None,
                    "WORKFLOW_PERSONAL_ACCOUNT": "1",
                },
                "account_id": "account-123",
            },
            fixture.env,
            prep_dir=fixture.rd / "prep",
            personal=True,
        )
        script = (fixture.root / "prep-copy").read_text()
        assert f"export CODEX_HOME={shlex.quote(str(codex_home))}" in script, script
        assert "unset CLAUDE_CONFIG_DIR" in script, script
        assert "unset CLAUDE_PERSONAL_ONLY" in script, script
        assert "export WORKFLOW_PERSONAL_ACCOUNT=1" in script, script
        assert "export HERDR_PERSONAL=1" in script, script
        assert "export HERDR_ACCOUNT_ID=account-123" in script, script
        fixture.env["FAKE_HERDR_MODE"] = "wrong-shell-env"
        try:
            herdr_dispatch._bind_pane_environment(
                str(fixture.bin),
                "w1:p1",
                "w1",
                fixture.repo,
                {
                    "launch_env": {"CLAUDE_CONFIG_DIR": None},
                    "account_id": "account-123",
                },
                fixture.env,
                prep_dir=fixture.rd / "prep",
            )
        except herdr_dispatch.DispatchError as exc:
            assert "account environment" in str(exc), exc
        else:
            raise AssertionError("unverified target shell environment accepted")
    finally:
        fixture.close()


def test_target_shell_environment_wait_ignores_command_echo():
    fixture = Fixture()
    try:
        fixture.env["FAKE_HERDR_MODE"] = "shell-echo-before-output"
        herdr_dispatch._bind_pane_environment(
            str(fixture.bin),
            "w1:p1",
            "w1",
            fixture.repo,
            {
                "launch_env": {"CODEX_HOME": str(fixture.root / "selected")},
                "account_id": "account-123",
            },
            fixture.env,
            prep_dir=fixture.rd / "prep",
            personal=True,
        )
        wait = next(
            call for call in fixture.calls()
            if call[:2] == ["pane", "wait-output"]
            and call[call.index("--match") + 1].startswith("HERDR_READY_")
        )
        marker = wait[wait.index("--match") + 1]
        command_echo = (fixture.root / "command-echo").read_text()
        assert marker.startswith("HERDR_READY_"), marker
        assert marker not in command_echo, command_echo
        assert "HERDR_SHELL_" not in command_echo, command_echo
        assert wait[-2:] == ["--source", "recent-unwrapped"], wait
    finally:
        fixture.close()


def test_launch_persists_explicit_account_selection_metadata():
    fixture = Fixture()
    try:
        fixture.launch()
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["personal"] is False, attempt
        assert attempt["account_id"], attempt
        script = (fixture.root / "prep-copy").read_text()
        assert "export HERDR_PERSONAL=0" in script, script
        assert f"export HERDR_ACCOUNT_ID={attempt['account_id']}" in script, script
    finally:
        fixture.close()


def test_metadata_update_carries_sequence_and_launch_token():
    attempt = {
        "launch_id": "launch-123",
        "phase": "review",
        "role": "reviewer",
        "agent": "review-td-a",
        "pane_id": "w1:p1",
        "task_id": "td-a",
    }
    argv = herdr_dispatch.metadata_argv(attempt, "working", 1234)
    assert argv == [
        "herdr",
        "pane",
        "report-metadata",
        "w1:p1",
        "--source",
        "agent-runtime",
        "--title",
        "review td-a",
        "--display-agent",
        "reviewer",
        "--state-label",
        "working=working",
        "--token",
        "launch_id=launch-123",
        "--seq",
        "1234",
        "--ttl-ms",
        "86400000",
    ], argv
    assert int(argv[argv.index("--ttl-ms") + 1]) <= 86400000, argv


def test_inspect_rejects_stale_result_and_accepts_current_attempt():
    fixture = Fixture()
    try:
        result = fixture.launch()
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        done_path = fixture.rd / "tasks" / "td-a.done.json"
        done = {
            **attempt,
            "launch_id": "old-launch",
            "task_id": "td-a",
            "outcome": "completed",
            "head_sha": core.repository_context(fixture.repo)["head"],
            "base_sha": core.repository_context(fixture.repo)["head"],
        }
        done_path.write_text(json.dumps(done))
        inspected = herdr_dispatch.inspect(
            fixture.slug, "td-a", "implement", "w1", cwd=fixture.repo
        )
        assert inspected["result_matches_attempt"] is False, inspected
        done_path.write_text(json.dumps({**done, "launch_id": result["launch_id"]}))
        inspected = herdr_dispatch.inspect(
            fixture.slug, "td-a", "implement", "w1", cwd=fixture.repo
        )
        assert inspected["result_matches_attempt"] is True, inspected
        assert inspected["completion_candidate"] is True, inspected
        assert inspected["completion_authoritative"] is False, inspected
        bad = json.loads(done_path.read_text())
        done_path.write_text(
            json.dumps({**bad, "task_id": "td-wrong", "head_sha": "not-live"})
        )
        inspected = herdr_dispatch.inspect(
            fixture.slug, "td-a", "implement", "w1", cwd=fixture.repo
        )
        assert inspected["completion_authoritative"] is False, inspected
        task = json.loads(fixture.task_file.read_text())
        review_attempt = {**task["workers"][-1], "phase": "review"}
        fixture.task_file.write_text(
            json.dumps({**task, "workers": [*task["workers"], review_attempt]})
        )
        review_path = fixture.rd / "tasks" / "td-a.review.json"
        review_path.write_text(
            json.dumps(
                {**review_attempt, "task_id": "td-a", "outcome": "approved", "blocking_count": 1}
            )
        )
        inspected = herdr_dispatch.inspect(
            fixture.slug, "td-a", "review", "w1", cwd=fixture.repo
        )
        assert inspected["completion_candidate"] is True, inspected
        assert inspected["completion_authoritative"] is False, inspected
    finally:
        fixture.close()


def test_inspect_rejects_traversal_and_symlinked_payload_parent():
    fixture = Fixture()
    try:
        for slug in ("../../foreign", fixture.slug):
            if slug == fixture.slug:
                foreign = fixture.root / "foreign"
                foreign.mkdir()
                (foreign / "td-a.json").write_text(fixture.task_file.read_text())
                tasks = fixture.rd / "tasks"
                original = fixture.rd / "tasks-real"
                tasks.rename(original)
                tasks.symlink_to(foreign, target_is_directory=True)
            try:
                herdr_dispatch.inspect(
                    slug, "td-a", "implement", "w1", cwd=fixture.repo, runtime="codex"
                )
            except herdr_dispatch.DispatchError:
                pass
            else:
                raise AssertionError(f"unsafe inspect succeeded for {slug}")
    finally:
        fixture.close()


def test_unvalidated_wake_uses_bounded_watch_fallback_only():
    result = herdr_dispatch.wake(
        "00000000-0000-4000-8000-000000000001",
        event="stopped",
        repo_slug="local-deadbeef",
        workspace_id="w1",
        queue_validated=False,
    )
    assert result == {
        "status": "unsupported",
        "reason": "native-queue-not-smoke-validated",
        "fallback": "bounded-watch",
    }, result


def test_dispatch_entrypoint_preserves_machine_readable_cli_contract():
    process = subprocess.run(
        [
            sys.executable,
            herdr_dispatch.__file__,
            "wake",
            "--thread-id",
            "00000000-0000-4000-8000-000000000001",
            "--event",
            "stopped",
            "--repo-slug",
            "local-deadbeef",
            "--workspace-id",
            "w1",
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    assert process.returncode == 3, process
    assert json.loads(process.stdout) == {
        "fallback": "bounded-watch",
        "reason": "native-queue-not-smoke-validated",
        "status": "unsupported",
    }, process.stdout
    for command in ("launch", "inspect"):
        help_text = subprocess.run(
            [sys.executable, str(Path(herdr_dispatch.__file__).resolve()), command, "--help"],
            capture_output=True, text=True, check=True,
        ).stdout
        assert "--binding" in help_text, (command, help_text)
    # reprompt gained --binding (bound reprompt); the old rejection check is
    # superseded by the help assertion above.
    help_text = subprocess.run(
        [sys.executable, str(Path(herdr_dispatch.__file__).resolve()), "reprompt", "--help"],
        capture_output=True, text=True, check=True,
    ).stdout
    assert "--binding" in help_text, help_text


def test_reprompt_cli_subcommand_reaches_the_function():
    # Proves the reprompt subparser + main() wiring reaches herdr_dispatch.reprompt
    # (the only sanctioned entrypoint). HERDR_ENV is unset so reprompt refuses
    # deterministically without needing a live herdr.
    fx = Fixture()
    try:
        prompt_file = fx.root / "reprompt-prompt.txt"
        prompt_file.write_text("incorporate the review findings")
        child_env = {k: v for k, v in fx.env.items() if k != "HERDR_ENV"}
        process = subprocess.run(
            [sys.executable, herdr_dispatch.__file__, "reprompt",
             "--repo-slug", fx.slug, "--task-id", "td-a", "--session", "S",
             "--workspace-id", "w1", "--launch-id", "impl-td-a-abc",
             "--phase", "implement", "--cwd", str(fx.repo), "--fence", "1",
             "--prompt-file", str(prompt_file), "--runtime", "codex"],
            check=False, capture_output=True, text=True, env=child_env,
        )
        assert process.returncode == 2, (process.returncode, process.stdout, process.stderr)
        assert json.loads(process.stdout) == {
            "status": "error",
            "error": "reprompt requires a Herdr-managed environment",
        }, process.stdout
    finally:
        fx.close()


def test_attempt_record_carries_difficulty_provenance():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        route = agent_runtime.resolve_route(
            "claude",
            "implementation",
            config={"difficulty": {"level": "hard", "proposed": "routine", "confirmed": True}},
            capabilities={
                "models": {"sonnet": {"status": "available", "efforts": ["high", "xhigh"]}}
            },
        )
        assert route["ready"] is True, route
        fixture.launch(route=route)
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["difficulty"] == "hard", attempt
        assert attempt["difficulty_proposed"] == "routine", attempt
        assert attempt["difficulty_confirmed"] is True, attempt
    finally:
        fixture.close()


def test_attempt_record_carries_absent_difficulty_shape():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        fixture.launch(route=claude_route())
        attempt = json.loads(fixture.task_file.read_text())["workers"][-1]
        assert attempt["difficulty"] is None, attempt
        assert attempt["difficulty_proposed"] is None, attempt
        assert attempt["difficulty_confirmed"] is None, attempt
    finally:
        fixture.close()


def test_tampered_unconfirmed_difficulty_route_rejects_launch():
    fixture = Fixture()
    try:
        fixture.env["FAKE_RUNTIME"] = "claude"
        route = agent_runtime.resolve_route(
            "claude",
            "implementation",
            config={"difficulty": {"level": "hard", "proposed": "routine", "confirmed": True}},
            capabilities={
                "models": {"sonnet": {"status": "available", "efforts": ["high", "xhigh"]}}
            },
        )
        assert route["ready"] is True, route
        route["difficulty_confirmed"] = False
        try:
            fixture.launch(route=route)
        except herdr_dispatch.DispatchError as exc:
            assert "confirmed" in str(exc), exc
        else:
            raise AssertionError("unconfirmed difficulty route was accepted")
        assert fixture.calls() == [], fixture.calls()
        assert json.loads(fixture.task_file.read_text())["workers"] == []
    finally:
        fixture.close()


def test_reprompt_targets_named_launch_and_records_in_place():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        before = len(fx.worker_records())
        result = fx.reprompt(lid)
        assert result["status"] == "reprompted", result
        # Same acceptance bound as the launch path; dispatch-mechanism.md
        # already claims this fence covers "delivering acceptance".
        delivery = [c for c in fx.calls() if c[:2] == ["agent", "prompt"]][-1]
        assert delivery[4:] == [
            "--wait", "--until", "working", "--until", "blocked",
            "--timeout", "1000",
        ], delivery
        assert result["reprompt_seq"] == 0, result
        assert result["observation"] == "session-identity-not-exposed-by-herdr", result
        workers = fx.worker_records()
        assert len(workers) == before, workers
        target = [w for w in workers if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "delivered", target
        inspected = herdr_dispatch.inspect(
            fx.slug, "td-a", "implement", "w1", cwd=fx.repo, runtime="codex")
        assert inspected["current_attempt"]["launch_id"] == lid, inspected
        # A later attempt for the same phase makes the older launch_id non-current
        # (workers[-1] is NOT the selector; the named launch_id is).
        task = json.loads(fx.task_file.read_text())
        task["workers"].append({
            "launch_id": "impl-td-a-newer", "phase": "implement",
            "runtime": "codex", "workspace_id": "w1", "pane_id": "w1:p1",
            "agent": "impl-td-a", "status": "launched"})
        fx.task_file.write_text(json.dumps(task))
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "current attempt" in str(exc), exc
        else:
            raise AssertionError("a superseded launch_id must be refused")
    finally:
        fx.close()


def test_reprompt_rejects_wrong_task_context():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        task = json.loads(fx.task_file.read_text())
        task["branch"] = "totally-different-branch"
        fx.task_file.write_text(json.dumps(task))
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "worktree and branch" in str(exc), exc
        else:
            raise AssertionError("wrong task context must be refused")
        assert len(fx.prompt_calls()) == prompts_before, "no delivery on refusal"
    finally:
        fx.close()


def test_reprompt_requires_live_idle_agent():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        fx.env["FAKE_HERDR_MODE"] = "agent-busy"
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "current attempt" in str(exc), exc
        else:
            raise AssertionError("a busy agent must be refused")
        assert len(fx.prompt_calls()) == prompts_before, "no delivery to a busy agent"
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "failed", target
    finally:
        fx.close()


def test_reprompt_accepts_a_done_interactive_ready_agent():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        fx.env["FAKE_HERDR_MODE"] = "agent-done"
        result = fx.reprompt(lid)
        assert result["status"] == "reprompted", result
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "delivered", target
    finally:
        fx.close()


def test_launch_refuses_a_done_readiness_reply():
    record = {"type": "agent_info", "agent": {
        "name": "impl-td-a", "agent": "codex", "pane_id": "w1:p1",
        "agent_status": "done", "interactive_ready": True, "launch_pending": False}}
    try:
        herdr_dispatch._validate_agent(record, "impl-td-a", "codex", "w1:p1")
    except herdr_dispatch.DispatchError as exc:
        assert "current attempt" in str(exc), exc
    else:
        raise AssertionError("launch readiness must stay strict idle")


def test_validate_agent_states_keyword_widens_only_on_request():
    record = {"type": "agent_info", "agent": {
        "name": "a", "agent": "claude", "pane_id": "w1:p2",
        "agent_status": "done", "interactive_ready": True, "launch_pending": False}}
    herdr_dispatch._validate_agent(record, "a", "claude", "w1:p2",
                                   states=herdr_dispatch.AGENT_STATES)
    assert herdr_dispatch.AGENT_STATES is core.IDLE_AGENT_STATES
    working = {**record, "agent": {**record["agent"], "agent_status": "working"}}
    try:
        herdr_dispatch._validate_agent(working, "a", "claude", "w1:p2",
                                       states=herdr_dispatch.AGENT_STATES)
    except herdr_dispatch.DispatchError:
        pass
    else:
        raise AssertionError("a working agent is never ready")


def test_reprompt_refuses_on_lost_fence_before_delivery():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        try:
            fx.reprompt(lid, fence=999)
        except herdr_dispatch.DispatchError:
            pass
        else:
            raise AssertionError("a wrong fence must be refused")
        assert len(fx.prompt_calls()) == prompts_before, "no delivery without the fence"
    finally:
        fx.close()


def test_reprompt_supersession_before_delivery_refuses_without_delivery():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        original = herdr_dispatch._validate_agent

        def superseding(*args, **kwargs):
            task = json.loads(fx.task_file.read_text())
            task["workers"].append({
                "launch_id": "impl-td-a-newer", "phase": "implement",
                "runtime": "codex", "workspace_id": "w1", "pane_id": "w1:p1",
                "agent": "impl-td-a", "status": "launched"})
            fx.task_file.write_text(json.dumps(task))
            return original(*args, **kwargs)

        herdr_dispatch._validate_agent = superseding
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "current attempt" in str(exc), exc
        else:
            raise AssertionError("supersession before delivery must refuse")
        finally:
            herdr_dispatch._validate_agent = original
        assert len(fx.prompt_calls()) == prompts_before, "no delivery on supersession"
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "failed", target
    finally:
        fx.close()


def test_reprompt_spawn_failure_is_retry_safe_failed():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        import types
        original = herdr_dispatch.subprocess

        def boom(*args, **kwargs):
            raise FileNotFoundError("no such delivery binary")

        herdr_dispatch.subprocess = types.SimpleNamespace(
            run=boom, TimeoutExpired=original.TimeoutExpired,
            SubprocessError=original.SubprocessError)
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "rejected before acceptance" in str(exc), exc
        else:
            raise AssertionError("a spawn failure must raise")
        finally:
            herdr_dispatch.subprocess = original
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "failed", target
    finally:
        fx.close()


def test_reprompt_nonzero_exit_is_uncertain_not_failed():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        fx.env["FAKE_HERDR_MODE"] = "prompt-reject"
        result = fx.reprompt(lid)
        assert result["status"] == "uncertain", result
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "uncertain", target
        assert target["reprompts"][0]["status"] != "failed", target
        assert len(fx.prompt_calls()) == prompts_before + 1, "exactly one delivery, no resend"
    finally:
        fx.close()


def test_reprompt_nonprompted_result_is_uncertain():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        fx.env["FAKE_HERDR_MODE"] = "prompt-nonprompted"
        result = fx.reprompt(lid)
        assert result["status"] == "uncertain", result
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "uncertain", target
    finally:
        fx.close()


def test_reprompt_uncertain_timeout_marks_uncertain_no_resend():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        import types
        original = herdr_dispatch.subprocess

        def slow(*args, **kwargs):
            raise original.TimeoutExpired(cmd="agent prompt", timeout=1)

        herdr_dispatch.subprocess = types.SimpleNamespace(
            run=slow, TimeoutExpired=original.TimeoutExpired,
            SubprocessError=original.SubprocessError)
        try:
            result = fx.reprompt(lid)
        finally:
            herdr_dispatch.subprocess = original
        assert result["status"] == "uncertain", result
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "uncertain", target
        assert len(fx.prompt_calls()) == prompts_before, "delivery raised before reaching herdr"
    finally:
        fx.close()


def test_reprompt_delivered_but_persistence_fails_returns_unrecorded():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        original = herdr_dispatch._set_reprompt_status
        state = {"calls": 0}

        def failing(*args, **kwargs):
            state["calls"] += 1
            raise OSError("disk full while recording")

        herdr_dispatch._set_reprompt_status = failing
        try:
            result = fx.reprompt(lid)
        finally:
            herdr_dispatch._set_reprompt_status = original
        assert result["status"] == "delivered-unrecorded", result
        assert len(fx.prompt_calls()) == prompts_before + 1, "delivered once, no resend"
    finally:
        fx.close()


def test_reprompt_post_spawn_oserror_is_uncertain_not_failed():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        import types
        original = herdr_dispatch.subprocess

        def comm_error(*args, **kwargs):
            raise OSError("communication failed after the child started")

        herdr_dispatch.subprocess = types.SimpleNamespace(
            run=comm_error, TimeoutExpired=original.TimeoutExpired,
            SubprocessError=original.SubprocessError)
        try:
            result = fx.reprompt(lid)
        finally:
            herdr_dispatch.subprocess = original
        assert result["status"] == "uncertain", result
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "uncertain", target
        assert target["reprompts"][0]["status"] != "failed", target
    finally:
        fx.close()


def test_reprompt_undecodable_output_is_uncertain():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        import types
        original = herdr_dispatch.subprocess

        def bad_bytes(*args, **kwargs):
            return types.SimpleNamespace(
                returncode=0, stdout=b"\xff\xfe\xff", stderr=b"")

        herdr_dispatch.subprocess = types.SimpleNamespace(
            run=bad_bytes, TimeoutExpired=original.TimeoutExpired,
            SubprocessError=original.SubprocessError)
        try:
            result = fx.reprompt(lid)
        finally:
            herdr_dispatch.subprocess = original
        assert result["status"] == "uncertain", result
    finally:
        fx.close()


def test_reprompt_refuses_to_stack_on_unresolved_prior():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        import types
        original = herdr_dispatch.subprocess

        def slow(*args, **kwargs):
            raise original.TimeoutExpired(cmd="agent prompt", timeout=1)

        herdr_dispatch.subprocess = types.SimpleNamespace(
            run=slow, TimeoutExpired=original.TimeoutExpired,
            SubprocessError=original.SubprocessError)
        try:
            first = fx.reprompt(lid)
        finally:
            herdr_dispatch.subprocess = original
        assert first["status"] == "uncertain", first
        prompts_before = len(fx.prompt_calls())
        # A retry would deliver cleanly now, but the unresolved prior turn must
        # block it so the same incorporation is never double-delivered.
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "unresolved" in str(exc), exc
        else:
            raise AssertionError("stacking on an unresolved reprompt must refuse")
        assert len(fx.prompt_calls()) == prompts_before, "no delivery while unresolved"
    finally:
        fx.close()


def test_reprompt_unparseable_reply_valueerror_is_uncertain():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        original = herdr_dispatch.result_object

        def bad_parse(*args, **kwargs):
            raise ValueError("Exceeds the limit for integer string conversion")

        herdr_dispatch.result_object = bad_parse
        try:
            result = fx.reprompt(lid)
        finally:
            herdr_dispatch.result_object = original
        assert result["status"] == "uncertain", result
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "uncertain", target
    finally:
        fx.close()


def test_reprompt_readiness_decode_error_marks_failed_and_refuses():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        original = herdr_dispatch._run_herdr

        def bad_readiness(cli, argv, **kwargs):
            if argv[:2] == ["agent", "get"]:
                raise ValueError("invalid utf-8 in agent readiness output")
            return original(cli, argv, **kwargs)

        herdr_dispatch._run_herdr = bad_readiness
        try:
            fx.reprompt(lid)
        except herdr_dispatch.DispatchError as exc:
            assert "confirm the live agent" in str(exc), exc
        else:
            raise AssertionError("a readiness decode failure must refuse")
        finally:
            herdr_dispatch._run_herdr = original
        assert len(fx.prompt_calls()) == prompts_before, "no delivery on readiness failure"
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "failed", target
    finally:
        fx.close()


def test_reprompt_delivered_unrecorded_repersists_and_allows_next_pass():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        original_set = herdr_dispatch._set_reprompt_status
        calls = {"n": 0}

        def fail_once(*args, **kwargs):
            calls["n"] += 1
            if calls["n"] == 1:
                raise OSError("transient storage error")
            return original_set(*args, **kwargs)

        herdr_dispatch._set_reprompt_status = fail_once
        try:
            result = fx.reprompt(lid)
        finally:
            herdr_dispatch._set_reprompt_status = original_set
        assert result["status"] == "delivered-unrecorded", result
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert target["reprompts"][0]["status"] == "delivered-unrecorded", target
        # A delivered-unrecorded entry must not block a later distinct pass.
        second = fx.reprompt(lid)
        assert second["status"] == "reprompted", second
        assert second["reprompt_seq"] == 1, second
    finally:
        fx.close()


def test_reprompt_rejects_unbounded_timeout_before_recording_intent():
    fx = Fixture()
    try:
        lid = fx.launch()["launch_id"]
        prompts_before = len(fx.prompt_calls())
        try:
            fx.reprompt(lid, prompt_timeout_ms=2**31)
        except herdr_dispatch.DispatchError as exc:
            assert "between 1 and 300000" in str(exc), exc
        else:
            raise AssertionError("an unbounded timeout must be refused")
        assert len(fx.prompt_calls()) == prompts_before, "no delivery on bad timeout"
        target = [w for w in fx.worker_records() if w["launch_id"] == lid][0]
        assert "reprompts" not in target or target["reprompts"] == [], target
    finally:
        fx.close()


def test_result_object_normalizes_parse_failures_to_dispatch_error():
    import herdr_dispatch_cli as cli

    original = cli.json.loads
    for exc in (RecursionError("too deep"), ValueError("integer too large")):
        def raising(*args, _exc=exc, **kwargs):
            raise _exc

        cli.json.loads = raising
        try:
            cli.result_object('{"id": "x"}', "op")
        except herdr_dispatch.DispatchError as caught:
            assert "malformed JSON" in str(caught), caught
        except Exception as leaked:  # noqa: BLE001
            cli.json.loads = original
            raise AssertionError(f"parse failure leaked as {type(leaked).__name__}")
        else:
            cli.json.loads = original
            raise AssertionError("a parse failure must become DispatchError")
        finally:
            cli.json.loads = original


def test_reprompt_cli_rejects_non_utf8_prompt_file():
    fx = Fixture()
    try:
        bad = fx.root / "bad-prompt.bin"
        bad.write_bytes(b"\xff\xfe\x00 not utf-8")
        process = subprocess.run(
            [sys.executable, herdr_dispatch.__file__, "reprompt",
             "--repo-slug", fx.slug, "--task-id", "td-a", "--session", "S",
             "--workspace-id", "w1", "--launch-id", "impl-td-a-abc",
             "--phase", "implement", "--cwd", str(fx.repo), "--fence", "1",
             "--prompt-file", str(bad), "--runtime", "codex"],
            check=False, capture_output=True, text=True, env=fx.env,
        )
        assert process.returncode == 2, (process.returncode, process.stdout, process.stderr)
        payload = json.loads(process.stdout)
        assert payload["status"] == "error", payload
    finally:
        fx.close()


def test_bound_prechecks_refuse_before_any_herdr_call():
    def refused(fixture, message, **kwargs):
        try:
            fixture.launch(**kwargs)
        except herdr_dispatch.DispatchError as exc:
            assert message in str(exc), (message, exc)
        else:
            raise AssertionError(f"accepted: {message}")
        assert fixture.calls() == [], fixture.calls()
        assert fixture.bound_workers() == []

    fixture = LeadFixture()
    try:
        refused(fixture, "invalid binding id", binding="ldb-not-hex")
        refused(fixture, "unknown or corrupt dispatch binding",
                binding="ldb-" + "0" * 32)
        refused(fixture, "binding does not name this task",
                binding=fixture.binding, task_id="td-b")
        refused(fixture, "a binding-scoped launch supports only", phase="think")
        refused(fixture, "review_head_sha equal to HEAD", phase="review",
                agent="rev-td-a")
        fixture.write_bound_task(bound_task_record(
            fixture, fixture.lead_context, review_head_sha="f" * 40))
        refused(fixture, "review_head_sha equal to HEAD", phase="review",
                agent="rev-td-a")
        # workspace_root mismatch: the binding names the lead worktree, the
        # launch targets the primary checkout. Refused before any record read.
        refused(fixture, "binding workspace does not match", cwd=fixture.repo)
    finally:
        fixture.close()
    fixture = LeadFixture()
    try:
        fixture.core("set-binding-status", "--session", "S", "--fence", "1",
                     "--binding", fixture.binding, "--status", "revoked",
                     repo_path=fixture.repo)
        refused(fixture, "binding is not claimed")
    finally:
        fixture.close()


def test_inspect_binding_reads_lead_subtree():
    fixture = LeadFixture()
    try:
        result = fixture.launch()
        row = fixture.bound_workers()[-1]
        bound = herdr_dispatch.inspect(
            fixture.slug, "td-a", "implement", "w1", cwd=fixture.lead_ws,
            runtime="codex", binding=fixture.binding,
        )
        assert bound["current_attempt"]["launch_id"] == result["launch_id"], bound
        assert bound["completion_candidate"] is False, bound
        # The launcher-scope inspect must pass _validate_task_context against
        # the lead worktree, so point the launcher record there first; its
        # workers list stays empty because the bound launch never wrote to it.
        fixture.task_file.write_text(
            json.dumps(bound_task_record(fixture, fixture.lead_context))
        )
        launcher = herdr_dispatch.inspect(
            fixture.slug, "td-a", "implement", "w1", cwd=fixture.lead_ws, runtime="codex",
        )
        assert launcher["current_attempt"] is None, launcher
        fixture.core(
            "emit-done", "--binding", fixture.binding, "--task-id", "td-a",
            "--workspace", "w1", "--agent", "impl-td-a", "--phase", "implement",
            "--outcome", "completed", "--head-sha", fixture.lead_context["head"],
            "--base-sha", fixture.lead_context["head"], "--runtime", "codex",
            "--launch-id", row["launch_id"], "--pane-id", "w1:p1",
            "--source-head-sha", row["source_head_sha"], repo_path=fixture.lead_ws,
        )
        bound = herdr_dispatch.inspect(
            fixture.slug, "td-a", "implement", "w1", cwd=fixture.lead_ws,
            runtime="codex", binding=fixture.binding,
        )
        assert bound["result_matches_attempt"] is True, bound
        assert bound["completion_candidate"] is True, bound
        try:
            herdr_dispatch.inspect(
                fixture.slug, "td-a", "implement", "w1", cwd=fixture.lead_ws,
                runtime="codex", binding="ldb-" + "0" * 32,
            )
        except herdr_dispatch.DispatchError as exc:
            assert "unknown or corrupt dispatch binding" in str(exc), exc
        else:
            raise AssertionError("inspect accepted an unknown binding")
    finally:
        fixture.close()


RECORDED_TTL_ERROR = (
    '{"error":{"code":"invalid_metadata_ttl",'
    '"message":"metadata ttl_ms must be 86400000 or less"},"id":"cli:request"}'
)


def ws_entry(workspace_id, label, checkout):
    return {"workspace_id": workspace_id, "label": label,
            "worktree": {"checkout_path": str(checkout)}}


def write_workspaces(fx, entries):
    Path(fx.env["FAKE_WORKSPACES"]).write_text(json.dumps(entries))


def workspace_labels(fx):
    return {w["workspace_id"]: w["label"]
            for w in json.loads(Path(fx.env["FAKE_WORKSPACES"]).read_text())}


def test_fake_herdr_enforces_recorded_ttl_rule():
    fx = Fixture()
    try:
        attempt = {"launch_id": "launch-123", "phase": "review", "role": "reviewer",
                   "agent": "review-td-a", "pane_id": "w1:p1", "task_id": "td-a"}
        argv = herdr_dispatch.metadata_argv(attempt, "working", 1234)
        ok = subprocess.run([str(fx.bin), *argv[1:]], env=fx.env,
                            capture_output=True, text=True, check=False)
        assert ok.returncode == 0, ok.stderr
        over = list(argv[1:])
        over[over.index("--ttl-ms") + 1] = "86400001"
        bad = subprocess.run([str(fx.bin), *over], env=fx.env,
                             capture_output=True, text=True, check=False)
        assert bad.returncode == 1, bad
        assert bad.stderr.strip() == RECORDED_TTL_ERROR, bad.stderr
    finally:
        fx.close()


def test_launch_presentation_passes_recorded_ttl_rule():
    fx = Fixture()
    try:
        result = fx.launch()
        assert result["presentation"] == {"status": "applied", "reason": None}, result
    finally:
        fx.close()


SHA_A = "a" * 40


def label_row(phase, status="launched", ws="w1"):
    return {"phase": phase, "status": status, "workspace_id": ws}


STATE_TOKEN_ROWS = (
    # (name, record fields, ship handoff, token)
    ("in-progress-no-rows", {"status": "in-progress"}, None, "plan"),
    ("in-progress-record-phase", {"status": "in-progress", "phase": "implement"}, None, "impl"),
    ("in-progress-plan", {"status": "in-progress", "workers": [label_row("plan")]}, None, "plan"),
    ("in-progress-impl", {"status": "in-progress",
                          "workers": [label_row("plan"), label_row("implement")]}, None, "impl"),
    ("in-progress-mech", {"status": "in-progress", "workers": [label_row("mechanical")]}, None, "impl"),
    ("in-progress-review", {"status": "in-progress", "workers": [label_row("review")]}, None, "review"),
    ("in-progress-ship", {"status": "in-progress", "workers": [label_row("ship")]}, None, "co-review"),
    ("in-progress-failed-impl", {"status": "in-progress",
                                 "workers": [label_row("plan"),
                                             label_row("implement", "launch_failed")]}, None, "plan"),
    ("in-progress-think-skipped", {"status": "in-progress",
                                   "workers": [label_row("implement"), label_row("think")]}, None, "impl"),
    ("blocked", {"status": "blocked"}, None, "blocked"),
    ("completed", {"status": "completed"}, None, "review-due"),
    ("review-dispatched", {"status": "review-dispatched"}, None, "review"),
    ("changes-requested", {"status": "changes-requested"}, None, "repair"),
    ("reviewed-no-pr", {"status": "reviewed"}, None, "open-pr?"),
    ("reviewed-pr-no-handoff", {"status": "reviewed", "pr_number": 7}, None, "co-review"),
    ("reviewed-pr-alias", {"status": "reviewed", "pr": 7}, None, "co-review"),
    ("reviewed-approve", {"status": "reviewed", "pr_number": 7, "review_head_sha": SHA_A},
     {"verdict": "APPROVE", "head_sha": SHA_A}, "merge?"),
    ("reviewed-approve-old-head", {"status": "reviewed", "pr_number": 7, "review_head_sha": SHA_A},
     {"verdict": "APPROVE", "head_sha": "b" * 40}, "gate?"),
    ("reviewed-incomplete", {"status": "reviewed", "pr_number": 7, "review_head_sha": SHA_A},
     {"verdict": "INCOMPLETE", "head_sha": SHA_A}, "gate?"),
    ("reviewed-null-head", {"status": "reviewed", "pr_number": 7, "review_head_sha": None},
     {"verdict": "APPROVE"}, "gate?"),
    ("pr-open-pending-merge", {"status": "pr-open-pending-merge"}, None, "merge?"),
    ("merged", {"status": "merged"}, None, "merged"),
    ("abandoned", {"status": "abandoned"}, None, "abandoned"),
    ("failed", {"status": "failed"}, None, "failed"),
    ("paused", {"status": "paused"}, None, "paused"),
    ("unknown", {"status": "something-very-long-status"}, None, "something-ve"),
)


def test_state_token_covers_every_status_row():
    for name, fields, handoff, token in STATE_TOKEN_ROWS:
        got = core.task_state_token({"task_id": "td-a", **fields}, handoff)
        assert got == token, (name, got, token)


LABEL_RENDER_ROWS = (
    # (record fields, expected label)
    ({"task_id": "td-a", "status": "in-progress",
      "title": "Label herdr workspaces with task state, not just the task id"}, "Label herdr workspaces"),
    ({"task_id": "td-a", "status": "completed",
      "title": "BESS-3473: HIL smoke tiers (#2567)"}, "HIL smoke tiers ( )"),
    ({"task_id": "2026-09-28-label-herdr-workspaces-with-task-state-not-just-the-id",
      "status": "in-progress"}, "label herdr workspaces"),
    ({"task_id": "BESS-2989", "status": "reviewed", "pr_number": 12}, "co-review"),
    ({"task_id": "td-a", "status": "review-dispatched", "title": "PROJ-1 #4"}, "review"),
    ({"task_id": "td-a", "status": "in-progress",
      "title": "Supercalifragilisticexpialidocious words"}, "Supercalifragilisticexpia"),
    ({"task_id": "td-a", "status": "pr-open-pending-merge",
      "title": "Fix dropped messages on the device bus"}, "? Fix dropped messages on"),
    ({"task_id": "td-a", "status": "something-very-long-status", "title": "Fix bus"},
     "Fix bus"),
    ({"task_id": "td-a", "status": "merged", "title": "Tab\tand\nnewline title"},
     "Tab and newline title"),
)


def test_label_rendering_pins_titles_and_bound():
    for fields, expected in LABEL_RENDER_ROWS:
        got = core.task_label(fields)
        assert got == expected, (fields, got, expected)
    long_title = "Word " * 20
    for name, fields, handoff, token in STATE_TOKEN_ROWS:
        got = core.task_label({"task_id": "PROJ-9", "title": long_title, **fields}, handoff)
        assert len(got) <= core.LABEL_MAX and got.startswith("? ") == token.endswith("?"), (name, got)
        assert "PROJ" not in got and "#" not in got, (name, got)


def test_label_marks_only_owner_waits():
    title = "Name herdr workspaces by their task, not their state"
    impl = {"task_id": "td-a", "status": "in-progress", "title": title,
            "workers": [label_row("implement")]}
    assert core.task_label(impl) == "Name herdr workspaces by", core.task_label(impl)
    reviewed = {"task_id": "td-a", "status": "reviewed", "title": title,
                "pr_number": 7, "review_head_sha": "S"}
    approve = {"verdict": "APPROVE", "head_sha": "S"}
    assert core.task_label(reviewed, approve) == "? Name herdr workspaces"
    short = {"task_id": "td-a", "title": "Fix bus"}
    for fields, handoff in (
        ({"status": "pr-open-pending-merge"}, None),
        ({"status": "reviewed"}, None),
        ({"status": "reviewed", "pr_number": 7, "review_head_sha": "S"},
         {"verdict": "REQUEST_CHANGES", "head_sha": "S"}),
        ({"status": "reviewed", "pr_number": 7, "review_head_sha": "S"},
         {"verdict": "APPROVE", "head_sha": "OLD"}),
    ):
        assert core.task_label({**short, **fields}, handoff) == "? Fix bus", fields
    assert core.task_label({**short, "status": "reviewed", "pr_number": 7}) == "Fix bus"
    assert core.task_label({"task_id": "BESS-2989", "status": "reviewed", "pr_number": 12}) == "co-review"
    assert core.task_label({"task_id": "BESS-1", "status": "reviewed"}) == "open-pr?"


def test_label_target_fallback():
    assert core.label_target({"workspace_id": "w9", "workers": [label_row("plan")]}) == "w9"
    rows = [label_row("plan", ws="w2"), label_row("review", ws="w3"),
            label_row("implement", "launch_failed", ws="w4")]
    assert core.label_target({"workers": rows}) == "w2"
    assert core.label_target({"workspace_id": "bad id", "workers": rows}) == "w2"
    assert core.label_target({"workers": [label_row("ship", ws="w5")]}) is None
    assert core.label_target({}) is None


def label_task(fx, **fields):
    return {"task_id": "td-a", "status": "reviewed", "worktree": str(fx.repo.resolve()),
            "workspace_id": "w1", **fields}


def test_apply_label_applies_once_then_unchanged():
    fx = Fixture()
    try:
        task = label_task(fx)
        first = core.apply_workspace_label(task, "? td a", herdr_cli=str(fx.bin), env=fx.env)
        assert first == {"status": "applied", "label": "? td a",
                         "workspace_id": "w1", "reason": None}, first
        second = core.apply_workspace_label(task, "? td a", herdr_cli=str(fx.bin), env=fx.env)
        assert second["status"] == "unchanged", second
        renames = [c for c in fx.calls() if c[:2] == ["workspace", "rename"]]
        assert renames == [["workspace", "rename", "w1", "? td a"]], renames
        assert workspace_labels(fx) == {"w1": "? td a"}
    finally:
        fx.close()


def test_apply_label_refuses_checkout_mismatch():
    fx = Fixture()
    try:
        write_workspaces(fx, [ws_entry("w1", "td-a", fx.root / "elsewhere"),
                              {"workspace_id": "w2", "label": "td-b"}])
        mismatch = core.apply_workspace_label(label_task(fx), "x", herdr_cli=str(fx.bin), env=fx.env)
        assert mismatch["status"] == "unsupported", mismatch
        assert mismatch["reason"] == "workspace-mismatch", mismatch
        no_tree = core.apply_workspace_label(label_task(fx, workspace_id="w2"), "x",
                                             herdr_cli=str(fx.bin), env=fx.env)
        assert no_tree["reason"] == "workspace-mismatch", no_tree
        assert not [c for c in fx.calls() if c[:2] == ["workspace", "rename"]], fx.calls()
        gone = core.apply_workspace_label(label_task(fx, worktree=None), "x",
                                          herdr_cli=str(fx.bin), env=fx.env)
        assert gone["reason"] == "no-worktree", gone
        none = core.apply_workspace_label({"task_id": "td-a", "worktree": "/x"}, "x",
                                          herdr_cli=str(fx.bin), env=fx.env)
        assert none["reason"] == "no-workspace", none
    finally:
        fx.close()


def test_apply_label_failures_never_raise():
    fx = Fixture()
    try:
        fx.env["FAKE_HERDR_MODE"] = "rename-fail"
        refused = core.apply_workspace_label(label_task(fx), "x", herdr_cli=str(fx.bin), env=fx.env)
        assert refused["status"] == "unsupported", refused
        assert "rename_refused" in refused["reason"], refused
        fx.env.pop("DOTFILES_HERDR_TIMEOUT_FLOOR_SECS", None)  # the hang exercises the real timeout
        fx.env["FAKE_HERDR_MODE"] = "rename-hang"
        hung = core.apply_workspace_label(label_task(fx), "x", herdr_cli=str(fx.bin),
                                          env=fx.env, timeout_secs=1)
        assert hung == {"status": "unsupported", "label": "x", "workspace_id": "w1",
                        "reason": "herdr-unavailable"}, hung
        missing = core.apply_workspace_label(label_task(fx), "x",
                                             herdr_cli=str(fx.root / "no-such-herdr"), env=fx.env)
        assert missing["reason"] == "herdr-unavailable", missing
        bad_reply = core.apply_workspace_label(label_task(fx), "x", herdr_cli="/bin/echo",
                                               env=fx.env)
        assert bad_reply["status"] == "unsupported", bad_reply
        assert bad_reply["reason"] not in (None, "herdr-unavailable"), bad_reply
    finally:
        fx.close()


def core_cli(fx, *argv, herdr_on_path=False):
    env = dict(fx.env)
    if herdr_on_path:
        env["PATH"] = str(fx.root) + os.pathsep + env["PATH"]
    return subprocess.run(
        [sys.executable, str(Path(core.__file__).resolve()), *argv],
        capture_output=True, text=True, env=env, check=False)


def put_task(fx, task_id, **fields):
    record = {"v": 1, "task_id": task_id, "repo_slug": fx.slug,
              "worktree": str(fx.repo.resolve()), "status": "in-progress",
              "workers": [], **fields}
    (fx.rd / "tasks" / f"{task_id}.json").write_text(json.dumps(record))


def present_argv(fx, *extra):
    return ("present-task", "--repo-slug", fx.slug, "--repo-path", str(fx.repo), *extra)


def test_present_task_prints_label_without_herdr():
    fx = Fixture()
    try:
        put_task(fx, "td-a", status="completed", title="HIL smoke tiers")
        out = core_cli(fx, *present_argv(fx, "--task-id", "td-a"))
        assert out.returncode == 0, out.stderr
        assert out.stdout == "HIL smoke tiers\n", out.stdout
        assert fx.calls() == [], fx.calls()
    finally:
        fx.close()


def test_present_task_apply_renames_under_fence():
    fx = Fixture()
    try:
        put_task(fx, "td-a", status="reviewed", title="Fix bus", workspace_id="w1")
        argv = present_argv(fx, "--task-id", "td-a", "--apply", "--session", "S", "--fence", "1")
        out = core_cli(fx, *argv, herdr_on_path=True)
        assert out.returncode == 0, out.stderr
        assert out.stdout == "? Fix bus\n", out.stdout
        again = core_cli(fx, *argv, herdr_on_path=True)
        assert again.returncode == 0, again.stderr
        renames = [c for c in fx.calls() if c[:2] == ["workspace", "rename"]]
        assert renames == [["workspace", "rename", "w1", "? Fix bus"]], renames
        write_workspaces(fx, [ws_entry("w1", "td-a", fx.root / "elsewhere")])
        refused = core_cli(fx, *argv, herdr_on_path=True)
        assert refused.returncode == 1, refused
        assert "workspace-mismatch" in refused.stderr, refused.stderr
        assert len([c for c in fx.calls() if c[:2] == ["workspace", "rename"]]) == 1
    finally:
        fx.close()


def test_present_task_apply_refuses_stale_fence():
    fx = Fixture()
    try:
        put_task(fx, "td-a", workspace_id="w1")
        out = core_cli(fx, *present_argv(fx, "--task-id", "td-a", "--apply",
                                         "--session", "S", "--fence", "2"),
                       herdr_on_path=True)
        assert out.returncode != 0, out
        assert fx.calls() == [], fx.calls()
        no_fence = core_cli(fx, *present_argv(fx, "--task-id", "td-a", "--apply"),
                            herdr_on_path=True)
        assert no_fence.returncode != 0 and fx.calls() == [], no_fence
    finally:
        fx.close()


def test_present_all_exit_and_stop_rules():
    fx = Fixture()
    try:
        put_task(fx, "td-a", title="Alpha", workspace_id="w1")
        put_task(fx, "td-b", title="Beta", workspace_id="w3", worktree=None)
        put_task(fx, "td-c", title="Gamma", workspace_id="w2")
        write_workspaces(fx, [ws_entry("w1", "td-a", fx.repo.resolve()),
                              ws_entry("w2", "td-c", fx.repo.resolve()),
                              ws_entry("w3", "td-b", fx.repo.resolve())])
        argv = present_argv(fx, "--all", "--apply", "--session", "S", "--fence", "1")
        ok = core_cli(fx, *argv, herdr_on_path=True)
        assert ok.returncode == 0, ok.stderr
        rows = {r["task_id"]: r for r in map(json.loads, ok.stdout.splitlines())}
        assert rows["td-b"]["reason"] == "no-worktree", rows
        assert rows["td-a"]["status"] == "applied", rows
        assert rows["td-c"]["status"] == "applied", rows
        fx.env["FAKE_HERDR_MODE"] = "rename-fail"
        write_workspaces(fx, [ws_entry("w1", "x", fx.repo.resolve()),
                              ws_entry("w2", "y", fx.repo.resolve()),
                              ws_entry("w3", "z", fx.repo.resolve())])
        before = len(fx.calls())
        refused = core_cli(fx, *argv, herdr_on_path=True)
        assert refused.returncode == 0, refused.stderr
        tried = [c for c in fx.calls()[before:] if c[:2] == ["workspace", "rename"]]
        assert len(tried) == 2, tried
        fx.env.pop("DOTFILES_HERDR_TIMEOUT_FLOOR_SECS", None)  # the hang exercises the real timeout
        fx.env["FAKE_HERDR_MODE"] = "rename-hang"
        fx.env["FAKE_HANG_SECS"] = "3"
        results, stopped = core.present_all(fx.rd, apply=True, herdr_cli=str(fx.bin),
                                            env=fx.env, timeout_secs=1)
        assert stopped is True, results
        assert [r["reason"] for r in results] == ["herdr-unavailable"] * 3, results
        fx.env["FAKE_HERDR_MODE"] = "list-fail"
        listed = core_cli(fx, *argv, herdr_on_path=True)
        assert listed.returncode != 0, listed
        fx.env["FAKE_HERDR_MODE"] = "rename-hang"
        fx.env["FAKE_HANG_SECS"] = "12"
        hung = core_cli(fx, *argv, herdr_on_path=True)
        assert hung.returncode != 0, hung
        assert len(hung.stdout.splitlines()) == 3, hung.stdout
    finally:
        fx.close()


ARCHIVE_ARGS = ("archive-task", "--repo-slug", None, "--session", "S", "--fence", "1",
                "--task-id", "td-m")


def archive_fixture(fx, spaces=("w1",), status="merged"):
    gone = fx.root / "gone-tree"
    put_task(fx, "td-m", status=status, worktree=str(gone),
             workers=[{"workspace_id": w} for w in spaces])
    write_workspaces(fx, [ws_entry(w, "td-m", gone) for w in spaces])
    Path(fx.env["FAKE_PANES"]).write_text(json.dumps(
        [{"pane_id": f"{w}:p1", "workspace_id": w} for w in spaces]))
    Path(fx.env["FAKE_AGENTS"]).write_text("[]")
    return gone


def run_archive(fx, *extra):
    argv = [fx.slug if a is None else a for a in ARCHIVE_ARGS]
    return core_cli(fx, *argv, *extra, herdr_on_path=True)


def close_calls(fx):
    return [c for c in fx.calls() if c[:2] == ["workspace", "close"]]


def live_record(fx):
    return (fx.rd / "tasks" / "td-m.json").exists()


def test_archive_task_closes_an_emptied_merged_workspace_then_archives():
    fx = Fixture()
    try:
        archive_fixture(fx)
        out = run_archive(fx)
        assert out.returncode == 0, (out.stdout, out.stderr)
        assert re.fullmatch(r"archived td-m archive/\d{4}-\d{2} files=\d+\n", out.stdout), out.stdout
        assert close_calls(fx) == [["workspace", "close", "w1"]], fx.calls()
        assert list((fx.rd / "archive").glob("*/tasks/td-m.json")) and not live_record(fx)
    finally:
        fx.close()


def test_archive_task_refuses_worktree_present_and_closes_nothing():
    fx = Fixture()
    try:
        archive_fixture(fx)
        put_task(fx, "td-m", status="merged", worktree=str(fx.repo),
                 workers=[{"workspace_id": "w1"}])
        out = run_archive(fx)
        assert out.returncode == 1 and out.stdout == "refused td-m reason=worktree-present\n", out
        assert not close_calls(fx), fx.calls()
    finally:
        fx.close()


def test_archive_task_keeps_a_workspace_with_a_live_agent_and_names_it():
    fx = Fixture()
    try:
        archive_fixture(fx)
        want = "refused td-m reason=workspace-listed workspace=w1 kept=live-agent\n"
        for row in ({"name": "a", "pane_id": "w1:p1", "workspace_id": "w1"}, {"name": "ghost"}):
            Path(fx.env["FAKE_AGENTS"]).write_text(json.dumps([row]))
            out = run_archive(fx)
            assert out.returncode == 1 and out.stdout == want, out
            assert not close_calls(fx), fx.calls()
            assert live_record(fx)
    finally:
        fx.close()


def test_archive_task_keeps_a_workspace_whose_pane_runs_a_non_shell_process():
    fx = Fixture()
    try:
        archive_fixture(fx)
        for mode in ("process-info-foreground-busy", "process-info-empty-foreground"):
            fx.env["FAKE_HERDR_MODE"] = mode
            out = run_archive(fx)
            assert out.returncode == 1, out
            assert out.stdout == "refused td-m reason=workspace-listed workspace=w1 kept=busy-pane\n", out
            assert not close_calls(fx), fx.calls()
    finally:
        fx.close()


def test_archive_task_keeps_a_workspace_on_another_worktree():
    fx = Fixture()
    try:
        archive_fixture(fx)
        want = "refused td-m reason=workspace-listed workspace=w1 kept=other-worktree\n"
        write_workspaces(fx, [ws_entry("w1", "td-m", fx.root / "elsewhere")])
        out = run_archive(fx)
        assert out.returncode == 1 and out.stdout == want, out
        archive_fixture(fx)
        fx.env["FAKE_HERDR_MODE"] = "workspace-get-fail"
        out = run_archive(fx)
        assert out.returncode == 1 and out.stdout == want, out
        assert not close_calls(fx), fx.calls()
        assert live_record(fx)
    finally:
        fx.close()


def test_archive_task_closes_nothing_for_an_abandoned_or_failed_task():
    fx = Fixture()
    try:
        for status in ("abandoned", "failed"):
            archive_fixture(fx, status=status)
            out = run_archive(fx)
            assert out.returncode == 1 and out.stdout == "refused td-m reason=workspace-listed\n", out
            assert not close_calls(fx), fx.calls()
    finally:
        fx.close()


def test_archive_task_closes_nothing_on_a_stale_fence():
    fx = Fixture()
    try:
        archive_fixture(fx)
        argv = [fx.slug if a is None else a for a in ARCHIVE_ARGS]
        argv[argv.index("--fence") + 1] = "2"
        out = core_cli(fx, *argv, herdr_on_path=True)
        assert out.returncode != 0, out
        assert all(c[:2] in (["agent", "list"], ["workspace", "list"]) for c in fx.calls()), fx.calls()
    finally:
        fx.close()


def test_archive_task_reports_a_lost_close_reply_then_archives_on_rerun():
    fx = Fixture()
    try:
        archive_fixture(fx)
        fx.env["FAKE_HERDR_MODE"] = "workspace-close-lost-reply"
        out = run_archive(fx)
        assert out.returncode == 1, out
        assert out.stdout == "refused td-m reason=workspace-listed workspace=w1 kept=close-failed\n", out
        assert live_record(fx)
        fx.env["FAKE_HERDR_MODE"] = "ok"
        out = run_archive(fx)
        assert out.returncode == 0 and out.stdout.startswith("archived td-m archive/"), out
        assert len(close_calls(fx)) == 1, fx.calls()
    finally:
        fx.close()


def test_archive_task_closes_what_it_can_names_the_kept_workspace_then_finishes_on_rerun():
    fx = Fixture()
    try:
        archive_fixture(fx, spaces=("w1", "w2"))
        agents = Path(fx.env["FAKE_AGENTS"])
        agents.write_text(json.dumps([{"name": "a", "pane_id": "w2:p1", "workspace_id": "w2"}]))
        out = run_archive(fx)
        assert out.returncode == 1, out
        assert out.stdout == "refused td-m reason=workspace-listed workspace=w2 kept=live-agent\n", out
        assert close_calls(fx) == [["workspace", "close", "w1"]], fx.calls()
        assert live_record(fx)
        agents.write_text("[]")
        out = run_archive(fx)
        assert out.returncode == 0 and out.stdout.startswith("archived td-m archive/"), out
        assert close_calls(fx) == [["workspace", "close", "w1"], ["workspace", "close", "w2"]], fx.calls()
    finally:
        fx.close()


def test_present_all_orders_terminal_first():
    fx = Fixture()
    try:
        fx.task_file.unlink()
        put_task(fx, "td-new", title="New work", workspace_id="w1")
        put_task(fx, "td-old", status="abandoned", title="Old work", workspace_id="w1")
        argv = present_argv(fx, "--all", "--apply", "--session", "S", "--fence", "1")
        for _ in range(2):
            out = core_cli(fx, *argv, herdr_on_path=True)
            assert out.returncode == 0, out.stderr
            rows = [json.loads(line) for line in out.stdout.splitlines()]
            assert [r["task_id"] for r in rows] == ["td-old", "td-new"], rows
            assert (rows[0]["status"], rows[0]["reason"]) == ("skipped", "superseded"), rows
            assert workspace_labels(fx) == {"w1": "New work"}, workspace_labels(fx)
        assert rows[1]["status"] == "unchanged", rows
        renames = [c for c in fx.calls() if c[:2] == ["workspace", "rename"]]
        assert renames == [["workspace", "rename", "w1", "New work"]], renames
    finally:
        fx.close()


def write_task_argv(fx, record, *extra):
    return ("write-task", "--repo-slug", fx.slug, "--repo-path", str(fx.repo),
            "--session", "S", "--fence", "1", "--task-id", record["task_id"],
            "--json", json.dumps(record), *extra)


def fixture_record(fx, **fields):
    return {**json.loads(fx.task_file.read_text()), **fields}


def test_write_task_present_relabels():
    fx = Fixture()
    try:
        record = fixture_record(fx, status="reviewed", title="Fix bus", workspace_id="w1")
        out = core_cli(fx, *write_task_argv(fx, record, "--present"), herdr_on_path=True)
        assert out.returncode == 0, out.stderr
        assert workspace_labels(fx) == {"w1": "? Fix bus"}, workspace_labels(fx)
        record["pr_number"] = 5
        out = core_cli(fx, *write_task_argv(fx, record, "--present"), herdr_on_path=True)
        assert out.returncode == 0, out.stderr
        assert workspace_labels(fx) == {"w1": "Fix bus"}, workspace_labels(fx)
    finally:
        fx.close()


def test_write_task_without_present_no_herdr():
    fx = Fixture()
    try:
        record = fixture_record(fx, status="reviewed", workspace_id="w1")
        out = core_cli(fx, *write_task_argv(fx, record), herdr_on_path=True)
        assert out.returncode == 0, out.stderr
        assert fx.calls() == [], fx.calls()
    finally:
        fx.close()


def test_write_task_present_failure_keeps_write():
    fx = Fixture()
    try:
        fx.env["FAKE_HERDR_MODE"] = "rename-fail"
        record = fixture_record(fx, status="blocked", workspace_id="w1")
        out = core_cli(fx, *write_task_argv(fx, record, "--present"), herdr_on_path=True)
        assert out.returncode == 0, out.stderr
        assert "present: " in out.stderr, out.stderr
        assert json.loads(fx.task_file.read_text())["status"] == "blocked"
    finally:
        fx.close()


def test_write_task_present_refuses_binding():
    fx = Fixture()
    try:
        before = fx.task_file.read_text()
        record = fixture_record(fx, status="blocked")
        out = core_cli(fx, *write_task_argv(fx, record, "--present", "--binding", "b1"),
                       herdr_on_path=True)
        assert out.returncode == 2, out
        assert "--present" in out.stderr, out.stderr
        assert fx.task_file.read_text() == before
        assert fx.calls() == [], fx.calls()
    finally:
        fx.close()


def test_launch_relabels_task_workspace():
    fx = Fixture()
    try:
        result = fx.launch()
        assert result["label"]["status"] == "applied", result
        assert ["workspace", "rename", "w1", "td a"] in fx.calls(), fx.calls()
        assert workspace_labels(fx) == {"w1": "td a"}
    finally:
        fx.close()


def test_launch_label_failure_keeps_launch():
    fx = Fixture()
    try:
        fx.env["FAKE_HERDR_MODE"] = "rename-fail"
        result = fx.launch()
        assert result["status"] == "launched", result
        assert result["label"]["status"] == "unsupported", result
        assert fx.worker_records()[-1]["status"] == "launched", fx.worker_records()
    finally:
        fx.close()


def test_launch_label_stale_fence_keeps_launch():
    fx = Fixture()
    original = core.owner_transaction

    def refusing(rd, *args, **kwargs):
        rows = json.loads(fx.task_file.read_text()).get("workers", [])
        if rows and rows[-1].get("status") == "launched":
            raise ValueError("stale owner fence")
        return original(rd, *args, **kwargs)

    try:
        core.owner_transaction = refusing
        result = fx.launch()
        assert result["status"] == "launched", result
        assert result["label"]["status"] == "unsupported", result
        assert "stale owner fence" in result["label"]["reason"], result
        assert fx.worker_records()[-1]["status"] == "launched", fx.worker_records()
        assert not [c for c in fx.calls() if c[:2] == ["workspace", "rename"]]
    finally:
        core.owner_transaction = original
        fx.close()


def test_bound_launch_skips_label():
    fx = LeadFixture()
    try:
        result = fx.launch()
        assert result["label"] == {"status": "skipped", "label": None,
                                   "workspace_id": None, "reason": "lead-scope"}, result
        assert not [c for c in fx.calls() if c[:1] == ["workspace"]], fx.calls()
    finally:
        fx.close()


def test_ship_settle_relabels_merge_ready():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": ship["agent"], "pane_id": "w1:p3", "workspace_id": "w1",
                          "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", None),
                         pane("w1:p3", "claude", "idle", ship["launch_id"])])
        task = json.loads(fx.task_file.read_text())
        task.update(pr_number=9, review_head_sha=head, ship_launch_id=ship["launch_id"],
                    title="Fix bus")
        fx.task_file.write_text(json.dumps(task))
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(json.dumps(
            {"launch_id": ship["launch_id"], "verdict": "APPROVE", "head_sha": head}))
        result = fx.settle(ship["launch_id"])
        assert result["status"] == "settled", result
        assert result["label"]["status"] == "applied", result
        assert workspace_labels(fx) == {"w1": "? Fix bus"}, workspace_labels(fx)
    finally:
        fx.close()


def test_settle_label_failure_keeps_result():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "rename-fail"
        result = fx.settle("R")
        assert result["status"] == "settled" and result["reason"] == "verdict-recorded", result
        assert result["label"]["status"] == "unsupported", result
    finally:
        fx.close()


def reviewed_state(fx):
    """An approved, digest-correct review at HEAD, awaiting acceptance."""
    head = core.repository_context(fx.repo)["head"]
    impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
    findings = fx.rd / "artifacts" / "td-a" / "review-R" / "findings.md"
    findings.parent.mkdir(parents=True)
    findings.write_text("Verdict: approved\nBlocking: 0\nAdvisories: tidy names\n\n"
                        "## Lessons\n\n- LESSON: [td-a review] keep fixtures small\n")
    review = {**{k: rev[k] for k in core.ATTEMPT_FIELDS}, "task_id": "td-a", "outcome": "approved",
              "blocking_count": 0, "reviewed_head_sha": head, "findings_ref": str(findings),
              "findings_sha256": hashlib.sha256(findings.read_bytes()).hexdigest()}
    fx.settle_state([impl, rev], "review-dispatched", [], [], review=review)
    task = json.loads(fx.task_file.read_text())
    task["review_head_sha"] = head
    fx.task_file.write_text(json.dumps(task))
    return head


def accept(fx):
    # The fake herdr lives at fx.root/herdr; write-task --present finds it on PATH,
    # as core_cli(..., herdr_on_path=True) does, never a real herdr.
    env = {**fx.env, "PATH": str(fx.root) + os.pathsep + fx.env["PATH"]}
    return herdr_dispatch.accept_review(
        repo_slug=fx.slug, repo_path=str(fx.repo), runtime="claude", task_id="td-a",
        session="S", fence=1, herdr_cli=str(fx.bin), env=env)


def test_accept_review_records_reviewed_and_settles_both_rows():
    fx = Fixture()
    settled = []
    original = herdr_dispatch.settle
    herdr_dispatch.settle = lambda **kw: settled.append(kw["launch_id"]) or {"status": "settled"}
    try:
        head = reviewed_state(fx)
        out = accept(fx)
        task = json.loads(fx.task_file.read_text())
        assert task["status"] == "reviewed", task
        assert task["note"] == f"review-change approved at {head[:7]} (0 blocking; advisories: tidy names)", task
        assert settled == ["I", "R"], settled
        assert out["status"] == "reviewed" and out["head"] == head and out["dirty"] == "no", out
        assert out["lessons"] == {"source": "findings R", "appended": 1,
                                  "lines": ["LESSON: [td-a review] keep fixtures small"]}, out
        ledger = (fx.rd / "tasks" / "td-a.lessons.md").read_text()
        assert "LESSON: [td-a review] keep fixtures small" in ledger, ledger
        assert out["settle"] == [{"launch_id": "I", "status": "settled"},
                                 {"launch_id": "R", "status": "settled"}], out
    finally:
        herdr_dispatch.settle = original
        fx.close()


def test_accept_review_refuses_unconfirmed_evidence_and_writes_nothing():
    fx = Fixture()
    try:
        reviewed_state(fx)
        review_file = fx.rd / "tasks" / "td-a.review.json"
        review = json.loads(review_file.read_text())
        review_file.write_text(json.dumps({**review, "blocking_count": 1}))
        before = fx.task_file.read_text()
        try:
            accept(fx)
        except herdr_dispatch.DispatchError as exc:
            assert "confirm-review refused" in str(exc), exc
        else:
            raise AssertionError("an unconfirmed review must refuse")
        assert fx.task_file.read_text() == before
        assert not (fx.rd / "tasks" / "td-a.lessons.md").exists()
    finally:
        fx.close()


def test_accept_review_replays_lessons_and_settle_on_a_reviewed_task():
    fx = Fixture()
    settled = []
    original = herdr_dispatch.settle
    herdr_dispatch.settle = lambda **kw: settled.append(kw["launch_id"]) or {"status": "settled"}
    try:
        reviewed_state(fx)
        accept(fx)
        task_bytes = fx.task_file.read_text()
        ledger = (fx.rd / "tasks" / "td-a.lessons.md").read_text()
        settled.clear()
        out = accept(fx)
        assert fx.task_file.read_text() == task_bytes, "replay must not rewrite the record"
        assert (fx.rd / "tasks" / "td-a.lessons.md").read_text() == ledger
        assert out["lessons"]["appended"] == 0 and out["lessons"]["lines"], out
        assert settled == ["I", "R"], settled
    finally:
        herdr_dispatch.settle = original
        fx.close()


CONTRACT = {"v": 1, "task_id": "td-a", "commands": [{"name": "t", "run": "true"}]}


def plan_ready(fx):
    """A completed plan attempt at HEAD: frozen spec, done record, ignored contract."""
    git = ["git", "-C", str(fx.repo)]
    (fx.repo / ".gitignore").write_text("/claude/contracts/\n")
    subprocess.run([*git, "add", ".gitignore"], check=True)
    subprocess.run([*git, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                    "commit", "-qm", "test: ignore contracts"], check=True)
    head = core.repository_context(fx.repo)["head"]
    (fx.repo / "claude" / "contracts").mkdir(parents=True)
    (fx.repo / "claude" / "contracts" / "td-a-contract.json").write_text(json.dumps(CONTRACT))
    spec = fx.rd / "artifacts" / "td-a" / "plan-P" / "spec.md"
    spec.parent.mkdir(parents=True)
    spec.write_text("spec\n")
    ref = {"kind": "spec", "path": str(spec), "sha256": hashlib.sha256(b"spec\n").hexdigest()}
    row = settle_row("plan", "P", "w1:p1", head)
    task = json.loads(fx.task_file.read_text())
    task.update(workers=[row], base_sha=head, base_ref="origin/main", title="Advance fixture",
                workspace_id="w1")
    fx.task_file.write_text(json.dumps(task))
    done = {**{k: row[k] for k in core.ATTEMPT_FIELDS}, "task_id": "td-a", "outcome": "completed",
            "head_sha": head, "base_sha": head, "plan_artifacts": [ref]}
    (fx.rd / "tasks" / "td-a.done.json").write_text(json.dumps(done))
    focus = fx.root / "focus.md"
    focus.write_text("ADVANCE-FOCUS\n")
    return head, ref, focus


def run_advance(fx, focus=None):
    env = {**fx.env, "PATH": str(fx.root) + os.pathsep + fx.env["PATH"]}
    return herdr_dispatch.advance(
        repo_slug=fx.slug, repo_path=str(fx.repo), runtime="claude", task_id="td-a",
        session="S", fence=1, focus_file=None if focus is None else str(focus),
        herdr_cli=str(fx.bin), env=env)


def test_advance_pins_the_contract_and_launches_implement_in_the_plan_pane():
    fx = Fixture()
    calls = []
    originals = herdr_dispatch.settle, herdr_dispatch.launch
    herdr_dispatch.settle = lambda **kw: calls.append(("settle", kw["launch_id"])) or {"status": "settled"}
    herdr_dispatch.launch = lambda **kw: calls.append(("launch", kw)) or {"status": "launched", "launch_id": "L9"}
    try:
        head, ref, focus = plan_ready(fx)
        out = run_advance(fx, focus)
        pin = hashlib.sha256((fx.repo / "claude/contracts/td-a-contract.json").read_bytes()).hexdigest()
        task = json.loads(fx.task_file.read_text())
        assert task["plan_artifacts"] == [ref] and task["contract_sha256"] == pin, task
        assert task["contract_path"] == "claude/contracts/td-a-contract.json", task
        assert task["note"] == "plan confirmed; implement launch pending", task
        assert calls[0] == ("settle", "P"), calls
        kw = calls[1][1]
        assert (kw["phase"], kw["pane_id"], kw["workspace_id"], kw["sandbox"]) == \
            ("implement", "w1:p1", "w1", "workspace-write"), kw
        assert kw["agent"] == out["agent"] and "ADVANCE-FOCUS" in kw["prompt"], kw
        assert kw["route"]["ready"] is True, kw["route"]
        assert out["status"] == "advanced" and out["launch_id"] == "L9" and out["contract_sha256"] == pin, out
        assert out["lessons"]["source"] == "pane w1:p1 (plan)" and out["lessons"]["lines"] == [], out
        ledger = (fx.rd / "tasks" / "td-a.lessons.md").read_text()
        assert "- note: no LESSON line found (pane w1:p1 (plan))" in ledger, ledger
    finally:
        herdr_dispatch.settle, herdr_dispatch.launch = originals
        fx.close()


def test_advance_refuses_a_dirty_worktree_and_writes_nothing():
    fx = Fixture()
    try:
        _head, _ref, focus = plan_ready(fx)
        (fx.repo / "stray.txt").write_text("x\n")
        before = fx.task_file.read_text()
        try:
            run_advance(fx, focus)
        except herdr_dispatch.DispatchError as exc:
            assert "worktree is dirty" in str(exc), exc
        else:
            raise AssertionError("a dirty worktree must refuse")
        assert fx.task_file.read_text() == before
        assert not (fx.rd / "tasks" / "td-a.lessons.md").exists()
    finally:
        fx.close()


def test_advance_refuses_a_contract_that_differs_from_the_pin():
    fx = Fixture()
    try:
        _head, _ref, focus = plan_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task.update(contract_path="claude/contracts/td-a-contract.json", contract_sha256="0" * 64)
        fx.task_file.write_text(json.dumps(task))
        before = fx.task_file.read_text()
        try:
            run_advance(fx, focus)
        except herdr_dispatch.DispatchError as exc:
            assert "verify-contract refused" in str(exc), exc
        else:
            raise AssertionError("a pin mismatch must refuse")
        assert fx.task_file.read_text() == before
    finally:
        fx.close()


def test_advance_refuses_a_plan_attempt_followed_by_an_implement_row():
    fx = Fixture()
    try:
        head, _ref, focus = plan_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task["workers"].append({**settle_row("implement", "I", "w1:p1", head), "status": "launch_failed"})
        fx.task_file.write_text(json.dumps(task))
        before = fx.task_file.read_text()
        try:
            run_advance(fx, focus)
        except herdr_dispatch.DispatchError as exc:
            assert "confirm-plan refused" in str(exc) and "relaunch by hand" in str(exc), exc
        else:
            raise AssertionError("a plan attempt with a later implement row must refuse")
        assert fx.task_file.read_text() == before
    finally:
        fx.close()


def test_advance_stops_at_render_brief_with_the_record_written():
    fx = Fixture()
    calls = []
    originals = herdr_dispatch.settle, herdr_dispatch.launch
    herdr_dispatch.settle = lambda **kw: calls.append("settle") or {"status": "settled"}
    herdr_dispatch.launch = lambda **kw: calls.append("launch") or {"status": "launched"}
    try:
        plan_ready(fx)
        out = run_advance(fx)  # no focus file and no todo body: render-brief refuses
        assert out["status"] == "incomplete" and out["step"] == "render-brief", out
        assert "todo body or --focus-file" in out["detail"], out
        assert calls == [], calls
        task = json.loads(fx.task_file.read_text())
        assert task["contract_sha256"] and task["note"] == "plan confirmed; implement launch pending", task
        assert (fx.rd / "tasks" / "td-a.lessons.md").exists()
    finally:
        herdr_dispatch.settle, herdr_dispatch.launch = originals
        fx.close()


def test_advance_reports_a_failed_record_write_as_incomplete():
    fx = Fixture()
    original = herdr_dispatch._core_run

    def failing(verb, *args, **kw):
        if verb == "write-task":
            return subprocess.CompletedProcess([verb], 2, "", "[X] simulated refusal\n")
        return original(verb, *args, **kw)

    herdr_dispatch._core_run = failing
    try:
        _head, _ref, focus = plan_ready(fx)
        before = fx.task_file.read_text()
        out = run_advance(fx, focus)
        assert out["status"] == "incomplete" and out["step"] == "write-task", out
        assert "simulated refusal" in out["detail"], out
        assert fx.task_file.read_text() == before, "the refused write left the record alone"
        assert (fx.rd / "tasks" / "td-a.lessons.md").exists(), "the harvest ran before the write"
    finally:
        herdr_dispatch._core_run = original
        fx.close()


GATE_FNS = ("sweep", "settle", "launch", "_gate_split", "_row_agent", "_core_step")


def review_ready(fx):
    """A completed implement attempt one commit ahead of the task base, plus a focus file."""
    base = core.repository_context(fx.repo)["head"]
    git = ["git", "-C", str(fx.repo)]
    (fx.repo / "feature.txt").write_text("feature\n")
    subprocess.run([*git, "add", "feature.txt"], check=True)
    subprocess.run([*git, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                    "commit", "-qm", "feat: add feature"], check=True)
    head = core.repository_context(fx.repo)["head"]
    task = json.loads(fx.task_file.read_text())
    task.update(workers=[settle_row("implement", "I", "w1:p1", head)], base_sha=base,
                base_ref="origin/main", title="Gate fixture", workspace_id="w1",
                status="completed")
    fx.task_file.write_text(json.dumps(task))
    focus = fx.root / "focus.md"
    focus.write_text("GATE-FOCUS\n")
    return head, focus


def run_gate(fx, phase, focus, **kw):
    env = {**fx.env, "PATH": str(fx.root) + os.pathsep + fx.env["PATH"]}
    return herdr_dispatch.dispatch_gate(
        repo_slug=fx.slug, repo_path=str(fx.repo), runtime="claude", task_id="td-a",
        session="S", fence=1, phase=phase, focus_file=str(focus),
        herdr_cli=str(fx.bin), env=env, **kw)


def review_launch(fx, launch_id, calls=None, entry=None):
    """A launch double that appends the launched review row the real launch writes."""
    def double(**kw):
        if calls is not None:
            calls.append(entry if entry is not None else ("launch", kw))
        task = json.loads(fx.task_file.read_text())
        task["workers"].append({"phase": "review", "launch_id": launch_id, "runtime": "claude",
                                "workspace_id": kw["workspace_id"], "pane_id": kw["pane_id"],
                                "source_head_sha": core.repository_context(Path(kw["cwd"]))["head"],
                                "status": "launched"})
        fx.task_file.write_text(json.dumps(task))
        return {"status": "launched", "launch_id": launch_id}
    return double


def test_dispatch_gate_review_launches_read_only_and_records_the_pin():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: calls.append(("sweep", kw["workspace_id"])) or {"status": "swept", "rows": []}
    herdr_dispatch._gate_split = lambda cli, pane, wt, env: calls.append(("split", pane)) or "w1:p9"
    herdr_dispatch.launch = review_launch(fx, "rev-L1", calls)
    try:
        head, focus = review_ready(fx)
        out = run_gate(fx, "review", focus)
        assert [c[0] for c in calls] == ["sweep", "split", "launch"], calls
        assert calls[0] == ("sweep", "w1") and calls[1] == ("split", "w1:p1"), calls
        kw = calls[2][1]
        assert (kw["phase"], kw["pane_id"], kw["workspace_id"], kw["sandbox"]) == \
            ("review", "w1:p9", "w1", "read-only"), kw
        assert "GATE-FOCUS" in kw["prompt"] and kw["route"]["ready"] is True, kw
        task = json.loads(fx.task_file.read_text())
        assert task["status"] == "review-dispatched" and task["review_head_sha"] == head, task
        index = json.loads((fx.rd / "workspaces" / "w1.json").read_text())
        assert index == {"repo_slug": fx.slug, "role": "review", "task_id": "td-a"}, index
        assert out["status"] == "dispatched" and out["launch_id"] == "rev-L1", out
        assert out["pane_id"] == "w1:p9" and out["head_sha"] == head, out
        assert any("review-deadlines" in line for line in out["follow_up"]), out
        assert not any(line.startswith("jira:") for line in out["follow_up"]), out
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_refuses_a_dirty_worktree_before_any_herdr_call():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: calls.append("sweep") or {"status": "swept", "rows": []}
    try:
        head, focus = review_ready(fx)
        (fx.repo / "feature.txt").write_text("dirty\n")
        try:
            run_gate(fx, "review", focus)
            raise AssertionError("dirty worktree dispatched")
        except herdr_dispatch.DispatchError as exc:
            assert "dirty" in str(exc), exc
        assert calls == [] and fx.calls() == [], (calls, fx.calls())
        assert json.loads(fx.task_file.read_text())["status"] == "completed"
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_refuses_a_head_not_ahead_of_base():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    try:
        head, focus = review_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task["base_sha"] = head
        fx.task_file.write_text(json.dumps(task))
        try:
            run_gate(fx, "review", focus)
            raise AssertionError("HEAD equal to base dispatched")
        except herdr_dispatch.DispatchError as exc:
            assert "ahead" in str(exc), exc
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_refuses_a_stale_pin_before_launching():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.launch = lambda **kw: calls.append("launch") or {"status": "launched", "launch_id": "rev-L1"}
    try:
        head, focus = review_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task["review_head_sha"] = "0" * 40
        fx.task_file.write_text(json.dumps(task))
        try:
            run_gate(fx, "review", focus)
            raise AssertionError("a stale review pin dispatched")
        except herdr_dispatch.DispatchError as exc:
            assert "review_head_sha" in str(exc), exc
        assert calls == [] and fx.calls() == [], (calls, fx.calls())
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_refuses_when_should_dispatch_review_refuses():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    try:
        head, focus = review_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task["review_head_sha"] = head
        fx.task_file.write_text(json.dumps(task))
        try:
            run_gate(fx, "review", focus)
            raise AssertionError("a pinned head dispatched again")
        except herdr_dispatch.DispatchError as exc:
            assert "should-dispatch-review refused" in str(exc), exc
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_refuses_a_route_that_is_not_ready():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    resolve = herdr_dispatch.agent_runtime.resolve_route
    herdr_dispatch.agent_runtime.resolve_route = lambda *a, **k: {"ready": False}
    herdr_dispatch.sweep = lambda **kw: calls.append("sweep") or {"status": "swept", "rows": []}
    try:
        head, focus = review_ready(fx)
        try:
            run_gate(fx, "review", focus)
            raise AssertionError("an unready route dispatched")
        except herdr_dispatch.DispatchError as exc:
            assert "route is not ready" in str(exc), exc
        assert calls == [] and fx.calls() == [], (calls, fx.calls())
        assert json.loads(fx.task_file.read_text())["status"] == "completed"
    finally:
        herdr_dispatch.agent_runtime.resolve_route = resolve
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_stops_at_sweep_while_a_reviewer_is_live():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: {"status": "swept", "rows": [
        {"launch_id": "R0", "status": "not-settled", "reason": None}]}
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    try:
        head, focus = review_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task["workers"].append(settle_row("review", "R0", "w1:p2", head))
        fx.task_file.write_text(json.dumps(task))
        out = run_gate(fx, "review", focus)
        assert out["status"] == "incomplete" and out["step"] == "sweep" and "R0" in out["detail"], out
        assert calls == [], calls
        assert json.loads(fx.task_file.read_text())["status"] == "completed"
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_launch_failure_writes_nothing_and_a_rerun_dispatches():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: {"status": "swept", "rows": []}
    herdr_dispatch._gate_split = lambda *a: "w1:p9"

    def failing(**kw):
        raise herdr_dispatch.DispatchError("agent_not_ready")
    herdr_dispatch.launch = failing
    try:
        head, focus = review_ready(fx)
        before = fx.task_file.read_text()
        out = run_gate(fx, "review", focus)
        assert out["status"] == "incomplete" and out["step"] == "launch", out
        assert out["pane_id"] == "w1:p9", out
        assert fx.task_file.read_text() == before
        assert not (fx.rd / "workspaces" / "w1.json").exists()
        herdr_dispatch.launch = review_launch(fx, "rev-L2")
        again = run_gate(fx, "review", focus)
        assert again["status"] == "dispatched" and again["launch_id"] == "rev-L2", again
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_names_the_jira_writeback_for_a_jira_task():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: {"status": "swept", "rows": []}
    herdr_dispatch._gate_split = lambda *a: "w1:p9"
    herdr_dispatch.launch = review_launch(fx, "rev-L3")
    try:
        head, focus = review_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task["kind"] = "jira"
        fx.task_file.write_text(json.dumps(task))
        out = run_gate(fx, "review", focus)
        assert "jira: transition to In Review (SKILL.md section 10)" in out["follow_up"], out
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


SHIP_OLD = "ship-td-a-" + "a" * 12


def ship_ready(fx, pinned=None, recorded=False):
    """A reviewed task at HEAD; optionally a pinned ship row, with or without its ship.json."""
    head, focus = review_ready(fx)
    task = json.loads(fx.task_file.read_text())
    task.update(status="reviewed", review_head_sha=head)
    if pinned:
        row = settle_row("ship", pinned, "w1:p3", head)
        row["agent"] = herdr_dispatch.ship_agent_name(pinned)
        task["workers"].append(row)
        task["ship_launch_id"] = pinned
        if recorded:
            launch_dir = core.ship_launch_dir(fx.rd, "td-a", pinned)
            launch_dir.mkdir(parents=True)
            (launch_dir / "ship.json").write_text(json.dumps(
                {"launch_id": pinned, "verdict": recorded if isinstance(recorded, str) else None,
                 "written_at": "2000-01-01T00:00:00+00:00"}))
    fx.task_file.write_text(json.dumps(task))
    return head, focus


def ship_render(original, fx, renders, fail=None):
    """A _core_step whose render-brief records its args and returns a canned ship
    brief (the real one needs pr_number, a GitHub origin and git ls-remote)."""
    brief = fx.root / "ship.brief.md"
    brief.write_text("SHIP-BRIEF\n")

    def step(verb, *args, ctx, stdin=None):
        if verb != "render-brief":
            return original(verb, *args, ctx=ctx, stdin=stdin)
        renders.append(list(args))
        if fail:
            return False, fail
        return True, json.dumps({"agent": "ship-td-a", "brief_path": str(brief)})
    return step


def test_dispatch_gate_ship_first_launch_pins_ship_launch_id():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    herdr_dispatch.launch = lambda **kw: calls.append(("launch", kw)) or {"status": "launched", "launch_id": "ship-td-a-bbbbbbbbbbbb"}
    herdr_dispatch.settle = lambda **kw: calls.append("settle") or {"status": "settled"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = ship_ready(fx)
        out = run_gate(fx, "ship", focus)
        assert renders[0][renders[0].index("--phase") + 1] == "ship" and "--tier" not in renders[0], renders
        kw = calls[1][1]
        assert (kw["phase"], kw["sandbox"], kw["route"]["runtime"]) == ("ship", "read-only", "claude"), kw
        assert "settle" not in calls, calls
        task = json.loads(fx.task_file.read_text())
        assert task["ship_launch_id"] == "ship-td-a-bbbbbbbbbbbb" and "ship_relaunch_head" not in task, task
        assert out["status"] == "dispatched" and out["settle"] == [], out
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_stopped_run_writes_the_budget_before_launch():
    fx = Fixture()
    seen = {}
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("gone", None)
    herdr_dispatch._gate_split = lambda *a: "w1:p9"

    def launching(**kw):
        seen["task"] = json.loads(fx.task_file.read_text())
        return {"status": "launched", "launch_id": "ship-td-a-cccccccccccc"}
    herdr_dispatch.launch = launching
    herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled", "reason": "superseded"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        out = run_gate(fx, "ship", focus)
        assert seen["task"]["ship_relaunch_head"] == head, seen["task"]
        assert renders[0][renders[0].index("--tier") + 1] == "full", renders
        assert out["settle"] == [{"launch_id": SHIP_OLD, "status": "settled", "reason": "superseded"}], out
        assert json.loads(fx.task_file.read_text())["ship_launch_id"] == "ship-td-a-cccccccccccc"
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_stopped_run_with_the_budget_spent_refuses():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("gone", None)
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        task = json.loads(fx.task_file.read_text())
        task["ship_relaunch_head"] = head
        fx.task_file.write_text(json.dumps(task))
        try:
            run_gate(fx, "ship", focus)
            raise AssertionError("a spent budget relaunched")
        except herdr_dispatch.DispatchError as exc:
            assert "relaunch budget spent" in str(exc), exc
        assert calls == [], calls
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_stopped_run_refuses_a_delta_tier():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("gone", None)
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        try:
            run_gate(fx, "ship", focus, tier="delta", prior_handoff=str(fx.root / "ship.json"))
            raise AssertionError("a stopped run relaunched at tier delta")
        except herdr_dispatch.DispatchError as exc:
            assert "full gate" in str(exc), exc
        assert "ship_relaunch_head" not in json.loads(fx.task_file.read_text())
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_after_a_recorded_handoff_spends_no_budget():
    fx = Fixture()
    settled = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("present", {"agent_status": "idle"})
    herdr_dispatch._gate_split = lambda *a: "w1:p9"
    herdr_dispatch.launch = lambda **kw: {"status": "launched", "launch_id": "ship-td-a-dddddddddddd"}
    herdr_dispatch.settle = lambda **kw: settled.append(kw["launch_id"]) or {"launch_id": kw["launch_id"], "status": "settled", "reason": "superseded"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD, recorded=True)
        out = run_gate(fx, "ship", focus)
        task = json.loads(fx.task_file.read_text())
        assert "ship_relaunch_head" not in task and task["ship_launch_id"] == "ship-td-a-dddddddddddd", task
        assert settled == [SHIP_OLD] and out["settle"][0]["reason"] == "superseded", out
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_forces_full_after_a_non_approve_handoff():
    for verdict, expected in (("CHANGES", "full"), ("INCOMPLETE", "full"), ("APPROVE", None)):
        fx = Fixture()
        originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
        herdr_dispatch._row_agent = lambda cli, row, env: ("present", {"agent_status": "idle"})
        herdr_dispatch._gate_split = lambda *a: "w1:p9"
        herdr_dispatch.launch = lambda **kw: {"status": "launched", "launch_id": "ship-td-a-eeeeeeeeeeee"}
        herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled"}
        renders = []
        herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
        try:
            head, focus = ship_ready(fx, pinned=SHIP_OLD, recorded=verdict)
            run_gate(fx, "ship", focus)
            args = renders[0]
            got = args[args.index("--tier") + 1] if "--tier" in args else None
            assert got == expected, (verdict, args)
        finally:
            for name, fn in originals.items():
                setattr(herdr_dispatch, name, fn)
            fx.close()


def test_dispatch_gate_ship_reads_only_the_pinned_handoff():
    other = "ship-td-a-ffffffffffff"
    for label, pinned_verdict, expected in (
            ("unpinned newer CHANGES row is ignored", "APPROVE", None),
            ("pinned handoff without a verdict", True, "full")):
        fx = Fixture()
        originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
        herdr_dispatch._row_agent = lambda cli, row, env: ("present", {"agent_status": "idle"})
        herdr_dispatch._gate_split = lambda *a: "w1:p9"
        herdr_dispatch.launch = lambda **kw: {"status": "launched", "launch_id": "ship-td-a-eeeeeeeeeeee"}
        herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled"}
        renders = []
        herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
        try:
            head, focus = ship_ready(fx, pinned=SHIP_OLD, recorded=pinned_verdict)
            task = json.loads(fx.task_file.read_text())
            row = settle_row("ship", other, "w1:p4", head)
            row["agent"] = herdr_dispatch.ship_agent_name(other)
            task["workers"].append(row)
            fx.task_file.write_text(json.dumps(task))
            launch_dir = core.ship_launch_dir(fx.rd, "td-a", other)
            launch_dir.mkdir(parents=True)
            (launch_dir / "ship.json").write_text(json.dumps(
                {"launch_id": other, "verdict": "CHANGES", "written_at": "2099-01-01T00:00:00+00:00"}))
            run_gate(fx, "ship", focus)
            args = renders[0]
            got = args[args.index("--tier") + 1] if "--tier" in args else None
            assert got == expected, (label, args)
        finally:
            for name, fn in originals.items():
                setattr(herdr_dispatch, name, fn)
            fx.close()


def test_dispatch_gate_ship_reads_the_pinned_handoff_once():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    real_read = core.read_ship_handoff
    reads = []

    def vanishing(launch_dir, launch):
        reads.append(launch)
        return real_read(launch_dir, launch) if len(reads) == 1 else None
    herdr_dispatch._row_agent = lambda cli, row, env: ("present", {"agent_status": "idle"})
    herdr_dispatch._gate_split = lambda *a: "w1:p9"
    herdr_dispatch.launch = lambda **kw: {"status": "launched", "launch_id": "ship-td-a-eeeeeeeeeeee"}
    herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD, recorded="CHANGES")
        core.read_ship_handoff = vanishing
        run_gate(fx, "ship", focus)
        args = renders[0]
        got = args[args.index("--tier") + 1] if "--tier" in args else None
        assert got == "full", args
        assert len(reads) == 1, reads
    finally:
        core.read_ship_handoff = real_read
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_refuses_a_task_that_is_not_reviewed():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    try:
        head, focus = review_ready(fx)
        try:
            run_gate(fx, "ship", focus)
            raise AssertionError("a completed task shipped")
        except herdr_dispatch.DispatchError as exc:
            assert "reviewed" in str(exc), exc
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


LIGHT_FLOW = {"v": 1, "full_paths": ["guard.py"], "full_suite": "true"}


def light_ready(fx, full_paths=None):
    """A completed task one commit ahead of an origin/main that holds the dev-flow file."""
    git = ["git", "-C", str(fx.repo)]
    flow = dict(LIGHT_FLOW, full_paths=full_paths or LIGHT_FLOW["full_paths"])
    path = fx.repo / ".claude" / "herdr-dev-flow.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(flow))
    subprocess.run([*git, "add", "-f", ".claude/herdr-dev-flow.json"], check=True)
    subprocess.run([*git, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                    "commit", "-qm", "flow"], check=True)
    subprocess.run([*git, "update-ref", "refs/remotes/origin/main", "HEAD"], check=True)
    return review_ready(fx)


def accept_light(fx):
    env = {**fx.env, "PATH": str(fx.root) + os.pathsep + fx.env["PATH"]}
    return herdr_dispatch.accept_light(
        repo_slug=fx.slug, repo_path=str(fx.repo), runtime="claude", task_id="td-a",
        session="S", fence=1, herdr_cli=str(fx.bin), env=env)


def test_accept_light_records_the_task_and_settles_the_implementer_promoted_exits_3():
    fx = Fixture()
    settled = []
    original = herdr_dispatch.settle
    herdr_dispatch.settle = lambda **kw: settled.append(kw["launch_id"]) or {"status": "settled"}
    try:
        head, _focus = light_ready(fx)
        out = accept_light(fx)
        task = json.loads(fx.task_file.read_text())
        assert task["status"] == "reviewed" and task["review_head_sha"] == head, task
        assert task["light_accept"]["head"] == head, task
        assert out["status"] == "light-accepted" and out["head"] == head and out["dirty"] == "no", out
        assert settled == ["I"] and out["settle"] == [{"launch_id": "I", "status": "settled"}], (settled, out)
        again = accept_light(fx)
        assert again["status"] == "light-accepted" and settled == ["I", "I"], (again, settled)
        assert json.loads(fx.task_file.read_text()) == task, "a replay writes nothing"
    finally:
        herdr_dispatch.settle = original
        fx.close()
    fx = Fixture()
    settled.clear()
    herdr_dispatch.settle = lambda **kw: settled.append(kw["launch_id"]) or {"status": "settled"}
    try:
        light_ready(fx, full_paths=["feature.txt"])
        before = fx.task_file.read_text()
        out = accept_light(fx)
        assert out["status"] == "promoted" and out["reasons"], out
        assert "feature.txt" in out["reasons"][0] and settled == [], (out, settled)
        assert fx.task_file.read_text() == before
        assert herdr_dispatch_cli.main(["accept-light", "--repo-slug", fx.slug, "--repo-path",
                                        str(fx.repo), "--task-id", "td-a", "--session", "S",
                                        "--fence", "1"]) in (2, 3)
    finally:
        herdr_dispatch.settle = original
        fx.close()


def test_dispatch_gate_ship_refuses_a_light_task_whose_acceptance_no_longer_holds():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    herdr_dispatch.launch = lambda **kw: calls.append(("launch", kw)) or {"status": "launched", "launch_id": "ship-td-a-dddddddddddd"}
    herdr_dispatch.settle = lambda **kw: {"status": "settled"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = light_ready(fx)
        base = json.loads(fx.task_file.read_text())["base_sha"]
        task = json.loads(fx.task_file.read_text())
        mark = {"head": head, "merge_base": base, "dev_flow_sha256": "0" * 64, "ts": "t"}
        task.update(status="reviewed", review_head_sha=head, light_accept=mark)
        for label, edit in (("full designation", {"dev_tier": "full"}),
                            ("stale marker head", {"light_accept": dict(mark, head="f" * 40)})):
            fx.task_file.write_text(json.dumps({**task, **edit}))
            try:
                run_gate(fx, "ship", focus)
                raise AssertionError(f"{label} shipped")
            except herdr_dispatch.DispatchError as exc:
                assert "light acceptance does not hold" in str(exc), (label, exc)
            assert calls == [] and renders == [], (label, calls, renders)
        fx.task_file.write_text(json.dumps(task))
        out = run_gate(fx, "ship", focus)
        assert out["status"] == "dispatched" and "launch" in [c[0] for c in calls if isinstance(c, tuple)], out
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_refuses_a_working_pinned_agent():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("present", {"agent_status": "working"})
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        try:
            run_gate(fx, "ship", focus)
            raise AssertionError("a live ship gate was replaced")
        except herdr_dispatch.DispatchError as exc:
            assert "may still be running" in str(exc), exc
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_refuses_when_herdr_cannot_say_the_pinned_agent_state():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("unknown", None)
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        try:
            run_gate(fx, "ship", focus)
            raise AssertionError("an unknown ship agent state dispatched")
        except herdr_dispatch.DispatchError as exc:
            assert "may still be running" in str(exc), exc
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_render_failure_leaves_the_budget_unspent():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("gone", None)
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, [],
                                            fail="ship needs pr_number on the task record")
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        out = run_gate(fx, "ship", focus)
        assert out["status"] == "incomplete" and out["step"] == "render-brief", out
        assert "ship_relaunch_head" not in json.loads(fx.task_file.read_text())
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_passes_the_owner_override_to_the_ship_brief_and_refuses_it_for_review():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._gate_split = lambda *a: "w1:p9"
    herdr_dispatch.launch = lambda **kw: {"status": "launched", "launch_id": "ship-td-a-dddddddddddd"}
    herdr_dispatch.settle = lambda **kw: {"status": "settled"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = ship_ready(fx)
        run_gate(fx, "ship", focus, owner_override="5940b9805e78")
        args = renders[0]
        assert args[args.index("--owner-override") + 1] == "5940b9805e78", args
        try:
            run_gate(fx, "review", focus, owner_override="5940b9805e78")
            raise AssertionError("review gate took an owner override")
        except herdr_dispatch.DispatchError as exc:
            assert "--owner-override" in str(exc), exc
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def deadline_stop(fx):
    """A review_ready task whose review hit its deadline at HEAD: changes-requested, launch retired."""
    head, focus = review_ready(fx)
    task = json.loads(fx.task_file.read_text())
    task["workers"].append(settle_row("review", "R0", "w1:p2", head))
    task.update(status="changes-requested", review_head_sha=head,
                retired_review_launch_ids=["R0"])
    fx.task_file.write_text(json.dumps(task))
    return head, focus


def gate_fakes(fx, launch_id="rev-L9"):
    herdr_dispatch._gate_split = lambda *a: "w1:p9"
    review = review_launch(fx, launch_id)
    herdr_dispatch.launch = lambda **kw: review(**kw) if kw["phase"] == "review" else {
        "status": "launched", "launch_id": launch_id}


def expect_refusal(fx, phase, focus, text, **kw):
    try:
        run_gate(fx, phase, focus, **kw)
    except herdr_dispatch.DispatchError as exc:
        assert text in str(exc), exc
        return str(exc)
    raise AssertionError("the dispatch was not refused")


def test_dispatch_gate_review_infra_rerun_resets_a_deadline_stop_in_one_write():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    writes = []
    real_step = originals["_core_step"]

    def step(verb, *args, ctx, stdin=None):
        if verb == "write-task":
            writes.append(json.loads(args[args.index("--json") + 1]))
        return real_step(verb, *args, ctx=ctx, stdin=stdin)

    def sweeping(**kw):
        task = json.loads(fx.task_file.read_text())
        for row in task["workers"]:
            if row["launch_id"] == "R0":
                row.update(status="settled", exit_requested=True)
        fx.task_file.write_text(json.dumps(task))
        return {"status": "swept", "rows": [{"launch_id": "R0", "status": "settled"}]}
    herdr_dispatch.sweep = sweeping
    herdr_dispatch._core_step = step
    gate_fakes(fx)
    try:
        head, focus = deadline_stop(fx)
        out = run_gate(fx, "review", focus, infra_rerun=True)
        assert out["status"] == "dispatched", out
        assert out["infra_rerun"] == {"phase": "review", "head": head, "count": 1}, out
        counted = writes[0]
        assert (counted["status"], counted["review_head_sha"]) == ("completed", None), counted
        assert counted["infra_reruns"] == {"review": {"head": head, "count": 1}}, counted
        row = next(w for w in counted["workers"] if w["launch_id"] == "R0")
        assert row["status"] == "settled" and row["exit_requested"] is True, row
        task = json.loads(fx.task_file.read_text())
        assert task["status"] == "review-dispatched" and task["review_head_sha"] == head, task
        assert task["retired_review_launch_ids"] == ["R0"], task
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_third_infra_rerun_refuses_before_any_herdr_call():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: calls.append("sweep") or {"status": "swept", "rows": []}
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    herdr_dispatch._row_agent = lambda *a: calls.append("agent") or ("gone", None)
    try:
        head, focus = deadline_stop(fx)
        task = json.loads(fx.task_file.read_text())
        task["infra_reruns"] = {"review": {"head": head, "count": 2}}
        fx.task_file.write_text(json.dumps(task))
        before = fx.task_file.read_text()
        message = expect_refusal(fx, "review", focus, "infrastructure re-run budget spent",
                                 infra_rerun=True)
        assert "--owner-approved" in message, message
        assert calls == [] and fx.task_file.read_text() == before, calls
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_third_infra_rerun_refuses_and_writes_nothing():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("present", {"agent_status": "idle"})
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD, recorded="INCOMPLETE")
        task = json.loads(fx.task_file.read_text())
        task["infra_reruns"] = {"ship": {"head": head, "count": 2}}
        fx.task_file.write_text(json.dumps(task))
        before = fx.task_file.read_text()
        message = expect_refusal(fx, "ship", focus, "infrastructure re-run budget spent",
                                 infra_rerun=True)
        assert "--owner-approved" in message, message
        assert calls == [] and fx.task_file.read_text() == before, calls
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_a_spent_budget_refuses_an_unflagged_dispatch_until_owner_approved():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: {"status": "swept", "rows": []}
    gate_fakes(fx)
    try:
        head, focus = review_ready(fx)
        task = json.loads(fx.task_file.read_text())
        task["infra_reruns"] = {"review": {"head": head, "count": 2}}
        fx.task_file.write_text(json.dumps(task))
        expect_refusal(fx, "review", focus, "infrastructure re-run budget spent")
        out = run_gate(fx, "review", focus, owner_approved=True)
        assert out["status"] == "dispatched" and "infra_rerun" not in out, out
        task = json.loads(fx.task_file.read_text())
        assert task["infra_reruns"] == {"review": {"head": head, "count": 2}}, task
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_a_new_head_or_the_other_phase_starts_a_fresh_re_run_budget():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: {"status": "swept", "rows": []}
    gate_fakes(fx)
    try:
        head, focus = deadline_stop(fx)
        task = json.loads(fx.task_file.read_text())
        task["infra_reruns"] = {"review": {"head": "0" * 40, "count": 2},
                                "ship": {"head": head, "count": 2}}
        fx.task_file.write_text(json.dumps(task))
        out = run_gate(fx, "review", focus, infra_rerun=True)
        assert out["infra_rerun"] == {"phase": "review", "head": head, "count": 1}, out
        task = json.loads(fx.task_file.read_text())
        assert task["infra_reruns"]["ship"] == {"head": head, "count": 2}, task
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_infra_rerun_relaunches_a_pinned_incomplete_gate_at_tier_full():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("present", {"agent_status": "idle"})
    gate_fakes(fx, "ship-td-a-aaaaaaaaaaaa")
    herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD, recorded="INCOMPLETE")
        out = run_gate(fx, "ship", focus, infra_rerun=True)
        assert renders[0][renders[0].index("--tier") + 1] == "full", renders
        assert out["status"] == "dispatched", out
        assert out["infra_rerun"] == {"phase": "ship", "head": head, "count": 1}, out
        task = json.loads(fx.task_file.read_text())
        assert task["ship_launch_id"] == "ship-td-a-aaaaaaaaaaaa", task
        assert "ship_relaunch_head" not in task, task
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_a_live_unpinned_ship_row_refuses_a_relaunch():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    orphan = "ship-td-a-" + "9" * 12

    def agent(cli, row, env):
        if row["launch_id"] == orphan:
            return "present", {"agent_status": "working"}
        return "present", {"agent_status": "idle"}
    herdr_dispatch._row_agent = agent
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD, recorded="INCOMPLETE")
        task = json.loads(fx.task_file.read_text())
        row = settle_row("ship", orphan, "w1:p4", head)
        task["workers"].append(row)
        task["infra_reruns"] = {"ship": {"head": head, "count": 2}}
        fx.task_file.write_text(json.dumps(task))
        before = fx.task_file.read_text()
        for flags in ({}, {"infra_rerun": True}, {"owner_approved": True}):
            message = expect_refusal(fx, "ship", focus, "a ship agent may still be running",
                                     **flags)
            assert "budget" not in message, message
        assert calls == [] and fx.task_file.read_text() == before, calls
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_a_stopped_run_relaunch_writes_both_fields_in_one_write():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    writes = []
    real_step = originals["_core_step"]
    herdr_dispatch._row_agent = lambda cli, row, env: ("gone", None)
    gate_fakes(fx, "ship-td-a-bbbbbbbbbbbb")
    herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled"}
    render = ship_render(real_step, fx, [])

    def step(verb, *args, ctx, stdin=None):
        if verb == "write-task":
            writes.append(json.loads(args[args.index("--json") + 1]))
        return render(verb, *args, ctx=ctx, stdin=stdin)
    herdr_dispatch._core_step = step
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        out = run_gate(fx, "ship", focus, infra_rerun=True)
        assert out["status"] == "dispatched", out
        counted = writes[0]
        assert counted["ship_relaunch_head"] == head, counted
        assert counted["infra_reruns"] == {"ship": {"head": head, "count": 1}}, counted
        assert "ship_launch_id" in counted and counted["ship_launch_id"] == SHIP_OLD, counted
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_review_infra_rerun_refuses_a_task_that_is_not_a_deadline_stop():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: calls.append("sweep") or {"status": "swept", "rows": []}
    herdr_dispatch._gate_split = lambda *a: calls.append("split") or "w1:p9"
    try:
        head, focus = deadline_stop(fx)
        cases = {
            "latest review launch not retired": {"retired_review_launch_ids": []},
            "moved head": {"review_head_sha": "1" * 40},
            "not changes-requested": {"status": "completed"},
        }
        base = json.loads(fx.task_file.read_text())
        for label, change in cases.items():
            fx.task_file.write_text(json.dumps({**base, **change}))
            before = fx.task_file.read_text()
            expect_refusal(fx, "review", focus, "stopped at its deadline", infra_rerun=True)
            assert calls == [] and fx.task_file.read_text() == before, label
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_ship_owner_approved_relaunches_a_stopped_run_past_a_spent_budget():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._row_agent = lambda cli, row, env: ("gone", None)
    gate_fakes(fx, "ship-td-a-cccccccccccc")
    herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled"}
    renders = []
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, renders)
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        task = json.loads(fx.task_file.read_text())
        task["ship_relaunch_head"] = head
        task["infra_reruns"] = {"ship": {"head": head, "count": 2}}
        fx.task_file.write_text(json.dumps(task))
        expect_refusal(fx, "ship", focus, "infrastructure re-run budget spent")
        out = run_gate(fx, "ship", focus, owner_approved=True)
        assert out["status"] == "dispatched" and "infra_rerun" not in out, out
        assert renders[0][renders[0].index("--tier") + 1] == "full", renders
        task = json.loads(fx.task_file.read_text())
        assert task["ship_relaunch_head"] == head and task["ship_launch_id"] == "ship-td-a-cccccccccccc", task
        assert task["infra_reruns"] == {"ship": {"head": head, "count": 2}}, task
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_dispatch_gate_cli_reaches_the_function():
    fx = Fixture()
    try:
        env = {k: v for k, v in fx.env.items() if k != "HERDR_ENV"}
        proc = subprocess.run(
            [sys.executable, herdr_dispatch.__file__, "dispatch-gate", "--repo-slug", fx.slug,
             "--repo-path", str(fx.repo), "--task-id", "td-a", "--session", "S", "--fence", "1",
             "--phase", "review", "--focus-file", str(fx.root / "focus.md")],
            capture_output=True, text=True, env=env)
        assert proc.returncode == 2, (proc.returncode, proc.stderr)
        assert json.loads(proc.stdout) == {
            "status": "error", "error": "dispatch-gate requires a Herdr-managed environment"}, proc.stdout
    finally:
        fx.close()


def bound_reprompt(fixture, launch_id, prompt="incorporate the review findings", **kwargs):
    options = {
        "session": "LS", "fence": fixture.lead_fence, "cwd": fixture.lead_ws,
        "binding": fixture.binding, "task_id": "td-a", "workspace_id": "w1",
        "phase": "implement", **kwargs,
    }
    return herdr_dispatch.reprompt(
        repo_slug=fixture.slug, launch_id=launch_id, prompt=prompt, runtime="codex",
        herdr_cli=str(fixture.bin), env=fixture.env, prompt_timeout_ms=1000, **options,
    )


def bound_entries(fixture):
    return fixture.bound_workers()[-1].get("reprompts")


def bound_emit_done(fixture, row):
    fixture.core(
        "emit-done", "--binding", fixture.binding, "--task-id", "td-a",
        "--workspace", "w1", "--agent", "impl-td-a", "--phase", "implement",
        "--outcome", "completed", "--head-sha", fixture.lead_context["head"],
        "--base-sha", fixture.lead_context["head"], "--runtime", "codex",
        "--launch-id", row["launch_id"], "--pane-id", "w1:p1",
        "--source-head-sha", row["source_head_sha"], repo_path=fixture.lead_ws,
    )


def bound_core_reprompt(fixture, verb, row, *args, fence=None):
    fixture.core(
        verb, "--session", "LS", "--fence", str(fence or fixture.lead_fence),
        "--binding", fixture.binding, "--task-id", "td-a",
        "--launch-id", row["launch_id"], "--phase", "implement",
        "--workspace-id", "w1", "--pane-id", "w1:p1",
        "--source-head-sha", row["source_head_sha"], "--runtime", "codex",
        *args, repo_path=fixture.lead_ws,
    )


def patch_attr(obj, name, value):
    original = getattr(obj, name)
    setattr(obj, name, value)
    return lambda: setattr(obj, name, original)


def test_bound_reprompt_reaches_a_lead_launched_worker_and_records_in_lead_subtree():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        prompts_before = len(fixture.prompt_calls())
        result = bound_reprompt(fixture, lid)
        assert result["status"] == "reprompted", result
        assert result["launch_id"] == lid and result["reprompt_seq"] == 0, result
        assert len(fixture.prompt_calls()) == prompts_before + 1, fixture.calls()
        entries = bound_entries(fixture)
        assert len(entries) == 1 and entries[0]["status"] == "delivered", entries
        assert len(entries[0]["reservation_id"]) == 32, entries
        assert json.loads(fixture.task_file.read_text())["workers"] == []
    finally:
        fixture.close()


def test_bound_reprompt_refuses_unbound_and_cross_scope_callers_with_the_binding_reason():
    def refused(fixture, lid, message, **kwargs):
        before = len(fixture.prompt_calls())
        try:
            bound_reprompt(fixture, lid, **kwargs)
        except herdr_dispatch.DispatchError as exc:
            assert message in str(exc), (message, exc)
        else:
            raise AssertionError(f"accepted: {message}")
        assert bound_entries(fixture) is None, bound_entries(fixture)
        assert len(fixture.prompt_calls()) == before, fixture.calls()

    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        refused(fixture, lid, "missing owner fence", binding=None)
        try:
            bound_reprompt(fixture, lid, session="S", fence=1)
        except herdr_dispatch.DispatchError as exc:
            assert "bound record write refused: reserve-reprompt" in str(exc), exc
            assert "lead fence" in str(exc), exc
        else:
            raise AssertionError("launcher fence with --binding was accepted")
        assert bound_entries(fixture) is None
        refused(fixture, lid, "invalid binding id", binding="ldb-not-hex")
        refused(fixture, lid, "unknown or corrupt dispatch binding",
                binding="ldb-" + "0" * 32)
        refused(fixture, lid, "binding does not name this task", task_id="td-b")
        refused(fixture, lid, "binding workspace does not match", cwd=fixture.repo)
        path = fixture.rd / "bindings" / f"{fixture.binding}.json"
        original = path.read_text()
        path.write_text("{ not json")
        try:
            refused(fixture, lid, "unknown or corrupt dispatch binding")
        finally:
            path.write_text(original)
        fixture.core("set-binding-status", "--session", "S", "--fence", "1",
                     "--binding", fixture.binding, "--status", "revoked",
                     repo_path=fixture.repo)
        refused(fixture, lid, "binding is not claimed")
    finally:
        fixture.close()


def test_bound_reprompt_refuses_a_non_final_bound_row():
    fixture = LeadFixture()
    try:
        first = fixture.launch()["launch_id"]
        fixture.env["FAKE_PANE"] = "w1:p2"
        for name in ("read-count", "attempt-seen"):
            (fixture.root / name).unlink(missing_ok=True)
        fixture.launch(pane_id="w1:p2")
        before = len(fixture.prompt_calls())
        try:
            bound_reprompt(fixture, first)
        except herdr_dispatch.DispatchError as exc:
            assert "final bound attempt" in str(exc), exc
        else:
            raise AssertionError("a superseded bound row was reprompted")
        assert len(fixture.prompt_calls()) == before
        assert all("reprompts" not in row for row in fixture.bound_workers())
    finally:
        fixture.close()


def test_bound_reprompt_keeps_a_settled_pane_outstanding_until_a_newer_settlement():
    fixture = LeadFixture()
    try:
        row = None
        lid = fixture.launch()["launch_id"]
        row = fixture.bound_workers()[-1]
        bound_emit_done(fixture, row)
        assert core.outstanding_descendants(fixture.rd, fixture.binding) == []
        bound_reprompt(fixture, lid)
        assert core.outstanding_descendants(fixture.rd, fixture.binding) == ["w1:p1"]
        time.sleep(1.1)
        bound_emit_done(fixture, row)
        assert core.outstanding_descendants(fixture.rd, fixture.binding) == []
    finally:
        fixture.close()


def test_bound_reprompt_refuses_to_stack_on_an_unresolved_entry():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        restore = patch_attr(herdr_dispatch, "_deliver_reprompt",
                             lambda *a, **k: ("uncertain", None))
        try:
            first = bound_reprompt(fixture, lid)
        finally:
            restore()
        assert first["status"] == "uncertain", first
        assert bound_entries(fixture)[0]["status"] == "uncertain", bound_entries(fixture)
        before = len(fixture.prompt_calls())
        try:
            bound_reprompt(fixture, lid)
        except herdr_dispatch.DispatchError as exc:
            assert "unresolved" in str(exc), exc
        else:
            raise AssertionError("stacked on an unresolved entry")
        assert len(fixture.prompt_calls()) == before
        assert len(bound_entries(fixture)) == 1
    finally:
        fixture.close()


def test_bound_reprompt_readiness_failure_writes_no_entry():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        before = len(fixture.prompt_calls())
        fixture.env["FAKE_HERDR_MODE"] = "agent-busy"
        try:
            bound_reprompt(fixture, lid)
        except herdr_dispatch.DispatchError:
            pass
        else:
            raise AssertionError("a busy agent was reprompted")
        assert bound_entries(fixture) is None
        assert len(fixture.prompt_calls()) == before
    finally:
        fixture.close()


def test_bound_reprompt_provable_rejection_marks_the_entry_failed():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]

        def reject(*args, **kwargs):
            raise herdr_dispatch._RejectedDelivery("reprompt delivery could not start")

        restore = patch_attr(herdr_dispatch, "_deliver_reprompt", reject)
        try:
            bound_reprompt(fixture, lid)
        except herdr_dispatch.DispatchError as exc:
            assert "rejected before acceptance" in str(exc), exc
        else:
            raise AssertionError("a rejected delivery was reported as sent")
        finally:
            restore()
        assert [e["status"] for e in bound_entries(fixture)] == ["failed"]
        second = bound_reprompt(fixture, lid)
        assert second["status"] == "reprompted" and second["reprompt_seq"] == 1, second
        assert [e["status"] for e in bound_entries(fixture)] == ["failed", "delivered"]
    finally:
        fixture.close()


def test_bound_reprompt_reports_delivered_unrecorded_when_the_outcome_write_is_refused():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        bound_emit_done(fixture, fixture.bound_workers()[-1])
        assert core.outstanding_descendants(fixture.rd, fixture.binding) == []

        def revoke_then_deliver(*args, **kwargs):
            fixture.core("set-binding-status", "--session", "S", "--fence", "1",
                         "--binding", fixture.binding, "--status", "revoked",
                         repo_path=fixture.repo)
            return ("delivered", "working")

        restore = patch_attr(herdr_dispatch, "_deliver_reprompt", revoke_then_deliver)
        try:
            result = bound_reprompt(fixture, lid)
        finally:
            restore()
        assert result["status"] == "delivered-unrecorded", result
        assert [e["status"] for e in bound_entries(fixture)] == ["starting"]
        assert core.outstanding_descendants(fixture.rd, fixture.binding) == ["w1:p1"]
    finally:
        fixture.close()


def test_bound_reprompt_marks_a_committed_reservation_failed_when_its_acknowledgment_is_lost():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        before = len(fixture.prompt_calls())
        original = herdr_dispatch._BoundRecords._core

        def lose_ack(self, verb, *args):
            original(self, verb, *args)
            if verb == "reserve-reprompt":
                raise herdr_dispatch.DispatchError("bound record write failed: lost ack")

        restore = patch_attr(herdr_dispatch._BoundRecords, "_core", lose_ack)
        try:
            bound_reprompt(fixture, lid)
        except herdr_dispatch.DispatchError as exc:
            assert "lost ack" in str(exc), exc
        else:
            raise AssertionError("a lost reservation acknowledgment was accepted")
        finally:
            restore()
        assert [e["status"] for e in bound_entries(fixture)] == ["failed"]
        assert len(fixture.prompt_calls()) == before
    finally:
        fixture.close()


def test_bound_reprompt_reports_reprompted_when_a_committed_delivered_outcome_loses_its_acknowledgment():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        original = herdr_dispatch._BoundRecords._core

        def lose_ack(self, verb, *args):
            original(self, verb, *args)
            if verb == "enrich-reprompt" and "delivered" in args:
                raise herdr_dispatch.DispatchError("bound record write failed: lost ack")

        restore = patch_attr(herdr_dispatch._BoundRecords, "_core", lose_ack)
        try:
            result = bound_reprompt(fixture, lid)
        finally:
            restore()
        entry = bound_entries(fixture)[0]
        assert entry["status"] == "delivered", entry
        assert result["status"] == "reprompted", result
        assert result["prompt_state"] == entry["prompt_state"], (result, entry)
    finally:
        fixture.close()


def test_bound_reprompt_refuses_a_reservation_whose_readiness_probe_went_stale():
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        row = fixture.bound_workers()[-1]
        original = herdr_dispatch._run_herdr
        competitor = "c" * 32

        def probe_then_compete(cli, argv, **kwargs):
            result = original(cli, argv, **kwargs)
            if argv[:2] == ["agent", "get"]:
                bound_core_reprompt(
                    fixture, "reserve-reprompt", row, "--prompt-sha256", "a" * 64,
                    "--expected-seq", "0", "--reservation-id", competitor)
                bound_core_reprompt(
                    fixture, "enrich-reprompt", row, "--reservation-id", competitor,
                    "--status", "delivered")
            return result

        before = len(fixture.prompt_calls())
        restore = patch_attr(herdr_dispatch, "_run_herdr", probe_then_compete)
        try:
            bound_reprompt(fixture, lid)
        except herdr_dispatch.DispatchError as exc:
            assert "probe again" in str(exc), exc
        else:
            raise AssertionError("a stale probe was used")
        finally:
            restore()
        entries = bound_entries(fixture)
        assert len(entries) == 1 and entries[0]["reservation_id"] == competitor, entries
        assert entries[0]["status"] == "delivered", entries
        assert len(fixture.prompt_calls()) == before
        snapshot = json.dumps(entries, sort_keys=True)
        assert json.dumps(bound_entries(fixture), sort_keys=True) == snapshot
    finally:
        fixture.close()
    # A competitor still starting when this call reads the row is refused at
    # the snapshot, so no reservation from this call ever exists.
    fixture = LeadFixture()
    try:
        lid = fixture.launch()["launch_id"]
        row = fixture.bound_workers()[-1]
        bound_core_reprompt(
            fixture, "reserve-reprompt", row, "--prompt-sha256", "a" * 64,
            "--expected-seq", "0", "--reservation-id", "d" * 32)
        before = len(fixture.prompt_calls())
        try:
            bound_reprompt(fixture, lid)
        except herdr_dispatch.DispatchError as exc:
            assert "unresolved" in str(exc), exc
        else:
            raise AssertionError("reserved over a starting competitor")
        bound_core_reprompt(
            fixture, "enrich-reprompt", row, "--reservation-id", "d" * 32,
            "--status", "delivered")
        entries = bound_entries(fixture)
        assert [e["reservation_id"] for e in entries] == ["d" * 32], entries
        assert len(fixture.prompt_calls()) == before
    finally:
        fixture.close()


def idle_fixture(fx, **fields):
    """A reviewed task parked at its reviewed head, workspace w1 holding one idle shell pane."""
    head = core.repository_context(fx.repo)["head"]
    task = json.loads(fx.task_file.read_text())
    task.update(status="reviewed", review_head_sha=head, ship_parked_head=head,
                workspace_id="w1", **fields)
    fx.task_file.write_text(json.dumps(task))
    write_workspaces(fx, [ws_entry("w1", "td-a", fx.repo.resolve())])
    Path(fx.env["FAKE_PANES"]).write_text(json.dumps([pane("w1:p1")]))
    Path(fx.env["FAKE_AGENTS"]).write_text("[]")
    return head


def stored_task(fx):
    return json.loads(fx.task_file.read_text())


def close_idle(fx, workspace_id="w1"):
    return herdr_dispatch.close_idle(
        repo_slug=fx.slug, task_id="td-a", session="S", fence=1, workspace_id=workspace_id,
        cwd=fx.repo, herdr_cli=str(fx.bin), env=fx.env)


def reopen(fx):
    return herdr_dispatch.reopen(
        repo_slug=fx.slug, task_id="td-a", session="S", fence=1, cwd=fx.repo,
        herdr_cli=str(fx.bin), env=fx.env)


def expect_dispatch_error(call, text):
    try:
        call()
    except herdr_dispatch.DispatchError as exc:
        assert text in str(exc), exc
        return
    raise AssertionError(f"expected a DispatchError naming {text!r}")


def open_calls(fx):
    return [c for c in fx.calls() if c[:2] == ["worktree", "open"]]


def closed_idle_fixture(fx):
    """idle_fixture after close-idle: the record carries the marker and herdr lists no workspace."""
    idle_fixture(fx, workspace_closed={"workspace_id": "w1", "ts": "2026-10-22T00:00:00Z"})
    write_workspaces(fx, [])
    Path(fx.env["FAKE_PANES"]).write_text("[]")


def test_close_idle_closes_a_parked_reviewed_workspace_and_records_it():
    fx = Fixture()
    try:
        idle_fixture(fx)
        before = stored_task(fx)
        out = close_idle(fx)
        assert out == {"status": "closed", "workspace_id": "w1"}, out
        assert close_calls(fx) == [["workspace", "close", "w1"]], fx.calls()
        task = stored_task(fx)
        marker = task.pop("workspace_closed")
        assert marker["workspace_id"] == "w1" and re.fullmatch(
            r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", marker["ts"]), marker
        assert task == before, "close-idle keeps worktree, branch, workspace_id and every other field"
    finally:
        fx.close()


def test_close_idle_keeps_a_workspace_with_a_live_agent():
    fx = Fixture()
    try:
        idle_fixture(fx)
        Path(fx.env["FAKE_AGENTS"]).write_text(json.dumps(
            [{"name": "a", "pane_id": "w1:p1", "workspace_id": "w1"}]))
        before = fx.task_file.read_text()
        out = close_idle(fx)
        assert out == {"status": "kept", "kept": "live-agent", "workspace_id": "w1"}, out
        assert not close_calls(fx), fx.calls()
        assert fx.task_file.read_text() == before
    finally:
        fx.close()


def test_close_idle_keeps_a_workspace_with_a_malformed_pane_row():
    for bad in ({"workspace_id": "w1", "agent": None}, {"pane_id": "w1:p1", "agent": None}):
        fx = Fixture()
        try:
            idle_fixture(fx)
            Path(fx.env["FAKE_PANES"]).write_text(json.dumps([bad]))
            before = fx.task_file.read_text()
            out = close_idle(fx)
            assert out["status"] == "kept", (bad, out)
            assert not close_calls(fx), (bad, fx.calls())
            assert fx.task_file.read_text() == before
        finally:
            fx.close()


def test_close_idle_keeps_a_workspace_whose_agent_the_pane_list_misses():
    fx = Fixture()
    try:
        idle_fixture(fx)
        Path(fx.env["FAKE_PANES"]).write_text("[]")
        Path(fx.env["FAKE_AGENTS"]).write_text(json.dumps(
            [{"name": "a", "pane_id": "w1:p1", "workspace_id": "w1"}]))
        out = close_idle(fx)
        assert out == {"status": "kept", "kept": "live-agent", "workspace_id": "w1"}, out
        assert not close_calls(fx), fx.calls()
    finally:
        fx.close()


def test_close_idle_refuses_a_task_that_is_not_parked():
    fx = Fixture()
    try:
        idle_fixture(fx)
        before = fx.task_file.read_text()
        for change in ({"ship_parked_head": None}, {"ship_parked_head": "0" * 40},
                       {"status": "completed"}, {"workspace_id": "w2"}):
            task = json.loads(before)
            task.update(change)
            fx.task_file.write_text(json.dumps(task))
            expect_dispatch_error(lambda: close_idle(fx), "close-idle")
            assert not close_calls(fx), (change, fx.calls())
        fx.task_file.write_text(before)
        expect_dispatch_error(lambda: close_idle(fx, workspace_id="w2"), "close-idle")
        gone = json.loads(before)
        gone["worktree"] = str(fx.root / "gone")
        fx.task_file.write_text(json.dumps(gone))
        expect_dispatch_error(lambda: close_idle(fx), "close-idle")
        assert not close_calls(fx), fx.calls()
    finally:
        fx.close()


def test_close_idle_reports_already_closed_for_a_recorded_closed_workspace():
    fx = Fixture()
    try:
        closed_idle_fixture(fx)
        before = fx.task_file.read_text()
        out = close_idle(fx)
        assert out == {"status": "already-closed", "workspace_id": "w1"}, out
        assert not close_calls(fx), fx.calls()
        assert fx.task_file.read_text() == before
    finally:
        fx.close()


def test_close_idle_closes_a_workspace_holding_an_orphan_idle_gate_pane():
    fx = Fixture()
    try:
        idle_fixture(fx)
        Path(fx.env["FAKE_PANES"]).write_text(json.dumps([pane("w1:p1"), pane("w1:p2")]))
        out = close_idle(fx)
        assert out == {"status": "closed", "workspace_id": "w1"}, out
        assert close_calls(fx) == [["workspace", "close", "w1"]], fx.calls()
        assert stored_task(fx)["workspace_closed"]["workspace_id"] == "w1"
    finally:
        fx.close()


def test_review_gate_retry_after_reopen_sees_the_live_reviewer_in_the_reopened_workspace():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    live = {"launch_id": "R1", "status": "working"}
    herdr_dispatch.sweep = lambda **kw: calls.append(("sweep", kw["workspace_id"])) or {
        "status": "swept", "rows": [live] if kw["workspace_id"] == "w7" else []}
    herdr_dispatch._gate_split = lambda cli, pane, wt, env: calls.append(("split", pane)) or "w7:p2"
    herdr_dispatch.launch = lambda **kw: calls.append(("launch", kw)) or {"status": "launched", "launch_id": "R2"}
    try:
        head, focus = review_ready(fx)
        task = stored_task(fx)
        task["workers"].append({"phase": "review", "launch_id": "R1", "workspace_id": "w7",
                                "pane_id": "w7:p2", "status": "launched"})
        fx.task_file.write_text(json.dumps(task))
        idle_fixture_workspaces = [("sweep", "w1"), ("sweep", "w7")]
        write_workspaces(fx, [])
        out = run_gate(fx, "review", focus)
        assert out["status"] == "incomplete" and out["step"] == "sweep", out
        assert calls == idle_fixture_workspaces, calls
        assert not open_calls(fx), fx.calls()
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_close_idle_keeps_a_workspace_whose_pane_list_is_empty():
    fx = Fixture()
    try:
        idle_fixture(fx)
        Path(fx.env["FAKE_PANES"]).write_text("[]")
        before = fx.task_file.read_text()
        out = close_idle(fx)
        assert out == {"status": "kept", "kept": "malformed-pane", "workspace_id": "w1"}, out
        assert not close_calls(fx), fx.calls()
        assert fx.task_file.read_text() == before
    finally:
        fx.close()


def test_close_idle_keeps_a_workspace_whose_only_pane_rows_belong_elsewhere():
    fx = Fixture()
    try:
        idle_fixture(fx)
        other = {**pane("w2:p1"), "workspace_id": "w2"}
        Path(fx.env["FAKE_PANES"]).write_text(json.dumps([other]))
        out = close_idle(fx)
        assert out == {"status": "kept", "kept": "malformed-pane", "workspace_id": "w1"}, out
        assert not close_calls(fx), fx.calls()
    finally:
        fx.close()


def test_close_idle_keeps_a_workspace_with_an_agent_row_missing_its_workspace_id():
    fx = Fixture()
    try:
        idle_fixture(fx)
        Path(fx.env["FAKE_PANES"]).write_text("[]")
        Path(fx.env["FAKE_AGENTS"]).write_text(json.dumps([{"name": "a", "pane_id": "w1:p1"}]))
        out = close_idle(fx)
        assert out["status"] == "kept", out
        assert not close_calls(fx), fx.calls()
    finally:
        fx.close()


def test_reopen_reports_open_for_a_listed_task_workspace():
    fx = Fixture()
    try:
        idle_fixture(fx, workspace_closed={"workspace_id": "w1", "ts": "2026-10-22T00:00:00Z"})
        out = reopen(fx)
        assert out == {"status": "open", "workspace_id": "w1", "pane_id": None}, out
        assert "workspace_closed" not in stored_task(fx), "a stale marker is dropped"
        assert not open_calls(fx), fx.calls()
        idle_fixture(fx, workspace_root_pane="w1:p1")
        out = reopen(fx)
        assert out == {"status": "open", "workspace_id": "w1", "pane_id": "w1:p1"}, out
        assert not open_calls(fx), fx.calls()
    finally:
        fx.close()


def test_reopen_opens_the_task_worktree_and_refreshes_workspace_id():
    fx = Fixture()
    try:
        closed_idle_fixture(fx)
        before = stored_task(fx)
        out = reopen(fx)
        assert out == {"status": "reopened", "workspace_id": "w7", "pane_id": "w7:p1"}, out
        primary = core.repository_context(fx.repo)["primary_root"]
        assert open_calls(fx) == [["worktree", "open", "--cwd", primary,
                                   "--path", before["worktree"], "--no-focus"]], fx.calls()
        task = stored_task(fx)
        assert task["workspace_id"] == "w7" and task["workspace_root_pane"] == "w7:p1", task
        assert "workspace_closed" not in task, task
        for key in ("worktree", "branch", "status", "review_head_sha", "ship_parked_head"):
            assert task[key] == before[key], key
        index = json.loads((fx.rd / "workspaces" / "w7.json").read_text())
        assert index == {"task_id": "td-a", "repo_slug": fx.slug, "role": "impl"}, index
        again = reopen(fx)
        assert again == {"status": "open", "workspace_id": "w7", "pane_id": "w7:p1"}, again
        assert len(open_calls(fx)) == 1, fx.calls()
    finally:
        fx.close()


def test_reopen_adopts_a_listed_workspace_on_the_task_worktree_without_opening():
    fx = Fixture()
    try:
        closed_idle_fixture(fx)
        write_workspaces(fx, [ws_entry("w9", "td-a", fx.repo.resolve())])
        Path(fx.env["FAKE_PANES"]).write_text(json.dumps(
            [{"pane_id": "w9:p1", "workspace_id": "w9"}]))
        out = reopen(fx)
        assert out == {"status": "reopened", "workspace_id": "w9", "pane_id": "w9:p1"}, out
        assert not open_calls(fx), fx.calls()
        task = stored_task(fx)
        assert task["workspace_id"] == "w9" and task["workspace_root_pane"] == "w9:p1", task
        closed_idle_fixture(fx)
        write_workspaces(fx, [ws_entry("wa", "td-a", fx.repo.resolve()),
                              ws_entry("wb", "td-a", fx.repo.resolve())])
        expect_dispatch_error(lambda: reopen(fx), "ambiguous-workspace")
        assert not open_calls(fx), fx.calls()
    finally:
        fx.close()


def test_reopen_refuses_a_workspace_whose_index_names_another_task():
    fx = Fixture()
    try:
        closed_idle_fixture(fx)
        write_workspaces(fx, [ws_entry("w9", "td-a", fx.repo.resolve())])
        Path(fx.env["FAKE_PANES"]).write_text(json.dumps(
            [{"pane_id": "w9:p1", "workspace_id": "w9"}]))
        (fx.rd / "workspaces").mkdir(exist_ok=True)
        index_path = fx.rd / "workspaces" / "w9.json"
        index_path.write_text(json.dumps(
            {"task_id": "other", "repo_slug": fx.slug, "role": "impl"}))
        before_task, before_index = fx.task_file.read_text(), index_path.read_text()
        expect_dispatch_error(lambda: reopen(fx), "index-conflict")
        assert fx.task_file.read_text() == before_task
        assert index_path.read_text() == before_index
    finally:
        fx.close()


def test_reopen_refuses_a_missing_worktree():
    fx = Fixture()
    try:
        closed_idle_fixture(fx)
        task = stored_task(fx)
        task["worktree"] = str(fx.root / "gone")
        fx.task_file.write_text(json.dumps(task))
        before = fx.task_file.read_text()
        expect_dispatch_error(lambda: reopen(fx), "worktree-missing")
        assert not open_calls(fx), fx.calls()
        assert fx.task_file.read_text() == before
    finally:
        fx.close()


def test_reopen_refuses_a_recorded_root_pane_that_is_gone():
    fx = Fixture()
    try:
        idle_fixture(fx, workspace_root_pane="w1:p1")
        Path(fx.env["FAKE_PANES"]).write_text(json.dumps([pane("w1:p2")]))
        before = fx.task_file.read_text()
        expect_dispatch_error(lambda: reopen(fx), "root-pane-gone")
        assert not open_calls(fx), fx.calls()
        assert fx.task_file.read_text() == before
    finally:
        fx.close()


def test_launch_refuses_a_closed_task_workspace():
    fx = Fixture()
    try:
        closed_idle_fixture(fx)
        expect_dispatch_error(lambda: fx.launch(), "reopen")
        assert fx.calls() == [], fx.calls()
    finally:
        fx.close()


def test_repair_launch_after_reopen_uses_the_reopened_workspace():
    fx = Fixture()
    try:
        closed_idle_fixture(fx)
        out = reopen(fx)
        fx.env.update(FAKE_PANE=out["pane_id"], FAKE_WORKSPACE=out["workspace_id"])
        launched = herdr_dispatch.launch(
            repo_slug=fx.slug, task_id="td-a", session="S", fence=1,
            workspace_id=out["workspace_id"], pane_id=out["pane_id"], phase="implement",
            agent="impl-td-a", route=codex_route(), cwd=fx.repo, sandbox="workspace-write",
            prompt="repair brief", herdr_cli=str(fx.bin), env=fx.env,
            start_timeout_ms=4000, prompt_timeout_ms=1000)
        assert launched["status"] == "launched", launched
        task = stored_task(fx)
        row = task["workers"][-1]
        assert (row["workspace_id"], row["pane_id"]) == ("w7", "w7:p1"), row
        assert task["workspace_id"] == "w7" and "workspace_closed" not in task, task
    finally:
        fx.close()


def test_review_gate_reopens_a_closed_task_workspace_before_splitting():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch.sweep = lambda **kw: calls.append(("sweep", kw["workspace_id"])) or {"status": "swept", "rows": []}
    herdr_dispatch._gate_split = lambda cli, pane, wt, env: calls.append(("split", pane)) or "w7:p2"
    herdr_dispatch.launch = review_launch(fx, "rev-L1", calls)
    try:
        head, focus = review_ready(fx)
        write_workspaces(fx, [])
        out = run_gate(fx, "review", focus)
        assert out["status"] == "dispatched" and out["pane_id"] == "w7:p2", out
        assert [c[0] for c in calls] == ["sweep", "split", "launch"], calls
        assert calls[1] == ("split", "w7:p1"), calls
        kw = calls[2][1]
        assert (kw["workspace_id"], kw["pane_id"], kw["phase"]) == ("w7", "w7:p2", "review"), kw
        assert len(open_calls(fx)) == 1, fx.calls()
        task = stored_task(fx)
        assert task["workspace_id"] == "w7" and task["workspace_root_pane"] == "w7:p1", task
        assert task["status"] == "review-dispatched", task
        index = json.loads((fx.rd / "workspaces" / "w7.json").read_text())
        assert index == {"repo_slug": fx.slug, "role": "review", "task_id": "td-a"}, index
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_ship_gate_reopens_a_closed_task_workspace_before_splitting():
    fx = Fixture()
    calls = []
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    herdr_dispatch._gate_split = lambda cli, pane, wt, env: calls.append(("split", pane)) or "w7:p2"
    herdr_dispatch.launch = lambda **kw: calls.append(("launch", kw)) or {"status": "launched", "launch_id": "ship-td-a-bbbbbbbbbbbb"}
    herdr_dispatch._core_step = ship_render(originals["_core_step"], fx, [])
    try:
        head, focus = ship_ready(fx)
        write_workspaces(fx, [])
        out = run_gate(fx, "ship", focus)
        assert out["status"] == "dispatched" and out["pane_id"] == "w7:p2", out
        assert calls[0] == ("split", "w7:p1"), calls
        kw = calls[1][1]
        assert (kw["workspace_id"], kw["pane_id"], kw["phase"]) == ("w7", "w7:p2", "ship"), kw
        assert len(open_calls(fx)) == 1, fx.calls()
        task = stored_task(fx)
        assert task["workspace_id"] == "w7" and task["ship_launch_id"] == "ship-td-a-bbbbbbbbbbbb", task
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_ship_gate_relaunch_keeps_the_reopened_workspace_id():
    fx = Fixture()
    originals = {n: getattr(herdr_dispatch, n) for n in GATE_FNS}
    writes = []
    real_step = originals["_core_step"]
    herdr_dispatch._row_agent = lambda cli, row, env: ("gone", None)
    gate_fakes(fx, "ship-td-a-bbbbbbbbbbbb")
    herdr_dispatch.settle = lambda **kw: {"launch_id": kw["launch_id"], "status": "settled"}
    render = ship_render(real_step, fx, [])

    def step(verb, *args, ctx, stdin=None):
        if verb == "write-task":
            writes.append(json.loads(args[args.index("--json") + 1]))
        return render(verb, *args, ctx=ctx, stdin=stdin)
    herdr_dispatch._core_step = step
    try:
        head, focus = ship_ready(fx, pinned=SHIP_OLD)
        write_workspaces(fx, [])
        out = run_gate(fx, "ship", focus)
        assert out["status"] == "dispatched", out
        counted = writes[0]
        assert counted["ship_relaunch_head"] == head, counted
        assert counted["workspace_id"] == "w7", "the stopped-run write carries the reopened workspace"
        assert stored_task(fx)["workspace_id"] == "w7"
    finally:
        for name, fn in originals.items():
            setattr(herdr_dispatch, name, fn)
        fx.close()


def test_timeout_floor_lets_slow_herdr_call_finish():
    fx = Fixture()
    try:
        write_workspaces(fx, [ws_entry("w1", "x", fx.repo.resolve())])
        fx.env["FAKE_HERDR_MODE"] = "rename-hang"
        fx.env["FAKE_HANG_SECS"] = "1"
        herdr_dispatch_cli.run_herdr(str(fx.bin), ["workspace", "rename", "w1", "x"],
                                     env=fx.env, timeout_secs=0.2)
        assert ["workspace", "rename", "w1", "x"] in fx.calls(), fx.calls()
    finally:
        fx.close()


def test_timeout_floor_still_fails_a_hang_past_it():
    fx = Fixture()
    try:
        write_workspaces(fx, [ws_entry("w1", "x", fx.repo.resolve())])
        fx.env["DOTFILES_HERDR_TIMEOUT_FLOOR_SECS"] = "1"
        fx.env["FAKE_HERDR_MODE"] = "rename-hang"
        fx.env["FAKE_HANG_SECS"] = "30"
        try:
            herdr_dispatch_cli.run_herdr(str(fx.bin), ["workspace", "rename", "w1", "x"],
                                         env=fx.env, timeout_secs=0.2)
        except herdr_dispatch.DispatchError as exc:
            assert str(exc).startswith("Herdr command failed"), exc
            assert isinstance(exc.__cause__, subprocess.TimeoutExpired), exc.__cause__
        else:
            raise AssertionError("a hang past the floor did not fail")
    finally:
        fx.close()


def test_invalid_timeout_floor_keeps_given_timeout():
    fx = Fixture()
    try:
        write_workspaces(fx, [ws_entry("w1", "x", fx.repo.resolve())])
        fx.env["DOTFILES_HERDR_TIMEOUT_FLOOR_SECS"] = "soon"
        fx.env["FAKE_HERDR_MODE"] = "rename-hang"
        fx.env["FAKE_HANG_SECS"] = "30"
        try:
            herdr_dispatch_cli.run_herdr(str(fx.bin), ["workspace", "rename", "w1", "x"],
                                         env=fx.env, timeout_secs=0.5)
        except herdr_dispatch.DispatchError as exc:
            assert str(exc).startswith("Herdr command failed"), exc
            assert isinstance(exc.__cause__, subprocess.TimeoutExpired), exc.__cause__
        else:
            raise AssertionError("an invalid floor did not keep the given timeout")
    finally:
        fx.close()



LATE_CORE = str(Path(core.__file__).resolve())
DONE_NAME = "td-a.done.json"
WORK_HEAD = "c" * 40  # a worker head one commit past the base, as a completion carries

def row(phase, lid, head, pane="w1:p1"):
    return {"phase": phase, "workspace_id": "w1", "runtime": "claude", "launch_id": lid,
            "pane_id": pane, "source_head_sha": head, "agent": lid, "status": "launched"}

def set_workers(fx, workers, status="in-progress"):
    task = json.loads(fx.task_file.read_text())
    task.update(status=status, workers=workers)
    fx.task_file.write_text(json.dumps(task))

def record(r, head, outcome="completed"):
    rec = {k: r[k] for k in core.ATTEMPT_FIELDS}
    rec.update(v=1, task_id="td-a", agent=r["agent"], outcome=outcome, head_sha=WORK_HEAD, base_sha=head, ts=core.now_iso())
    return rec

def emit(fx, r, head, outcome="completed"):
    p = subprocess.run([sys.executable, LATE_CORE, "emit-done", "--repo-slug", fx.slug, "--repo-path", str(fx.repo),
        "--runtime", "claude", "--task-id", "td-a", "--workspace", "w1", "--agent", r["agent"], "--phase", r["phase"],
        "--outcome", outcome, "--head-sha", WORK_HEAD, "--base-sha", head, "--launch-id", r["launch_id"],
        "--pane-id", r["pane_id"], "--source-head-sha", r["source_head_sha"]], capture_output=True, text=True, env=fx.env)
    assert p.returncode == 0, ("emit-done refused", p.stderr)

@contextlib.contextmanager
def before_reserve(action):
    """Run action after launch's task read and before its reserve: inside _await_pane_shell."""
    orig = herdr_dispatch._await_pane_shell
    def hook(*a, **k):
        action()
        return orig(*a, **k)
    herdr_dispatch._await_pane_shell = hook
    try:
        yield
    finally:
        herdr_dispatch._await_pane_shell = orig

def refused(fx, call, record_phase, launch_id, outcome, phase):
    """The launch raises exactly the late-done refusal naming fx's done record."""
    try:
        call()
    except herdr_dispatch.DispatchError as exc:
        msg = str(exc)
    else:
        raise AssertionError("launch proceeded over a late done record")
    head = f"{record_phase} launch {launch_id} recorded outcome {outcome} in "
    tail = (" after this launch read the task; a " + phase + " launch would supersede that record"
            " and the check-in would never act on it. Run the check-in again and launch only if"
            " it still asks for one")
    assert msg.startswith(head) and msg.endswith(tail), ("refusal text", msg)
    path = Path(msg[len(head):len(msg) - len(tail)])
    assert path.resolve() == (fx.rd / "tasks" / DONE_NAME).resolve(), ("refusal path", path)
    return msg

def completion_confirmed(fx, head):
    p = subprocess.run([sys.executable, LATE_CORE, "confirm-completion", "--repo-slug", fx.slug, "--repo-path", str(fx.repo),
        "--task-id", "td-a", "--workspace", "w1", "--head-sha", WORK_HEAD], capture_output=True, text=True, env=fx.env)
    return p.returncode == 0

def starts(fx):
    return [c for c in fx.calls() if c[:2] == ["agent", "start"]]

def done_on_disk(fx):
    return json.loads((fx.rd / "tasks" / DONE_NAME).read_text())


def test_launch_refuses_plan_relaunch_over_late_done_record():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        old = row("plan", "P-old", head)
        set_workers(fx, [old])
        with before_reserve(lambda: emit(fx, old, head)):
            refused(fx, lambda: launch_phase(fx, "plan", "impl-td-a"), "plan", "P-old", "completed", "plan")
        task = json.loads(fx.task_file.read_text())
        assert task["workers"] == [old], task["workers"]
        assert starts(fx) == [], fx.calls()
        done = done_on_disk(fx)
        assert done["launch_id"] == "P-old" and core.plan_record_matches(task, done, WORK_HEAD, "w1"), done
        emit(fx, old, head)  # the old worker's re-emit is still accepted
    finally:
        fx.close()
    # A late paused record also refuses: it is not completion-eligible, and the
    # guard keeps it matching so the check-in can report the pause.
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        old = row("plan", "P-old", head)
        set_workers(fx, [old])
        with before_reserve(lambda: emit(fx, old, head, outcome="paused")):
            refused(fx, lambda: launch_phase(fx, "plan", "impl-td-a"), "plan", "P-old", "paused", "plan")
        task = json.loads(fx.task_file.read_text())
        done = done_on_disk(fx)
        assert task["workers"] == [old] and core.attempt_matches(task, done, "plan", "w1"), done
        assert not core.plan_record_matches(task, done, WORK_HEAD, "w1"), "a paused record must stay ineligible"
    finally:
        fx.close()


def test_launch_refuses_repair_relaunch_over_late_done_record():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev, repair = row("implement", "I", head), row("review", "R", head, "w1:p2"), row("implement", "I2", head)
        set_workers(fx, [impl, rev, repair], "changes-requested")
        (fx.rd / "tasks" / DONE_NAME).write_text(json.dumps(record(impl, head)))
        (fx.rd / "tasks" / "td-a.review.json").write_text(json.dumps({**{k: rev[k] for k in core.ATTEMPT_FIELDS}, "outcome": "changes-requested"}))
        with before_reserve(lambda: emit(fx, repair, head)):
            refused(fx, fx.launch, "implement", "I2", "completed", "implement")
        task = json.loads(fx.task_file.read_text())
        assert [w["launch_id"] for w in task["workers"]] == ["I", "R", "I2"], task["workers"]
        assert starts(fx) == [], fx.calls()
        assert completion_confirmed(fx, head), "the check-in does not confirm the late repair completion"
    finally:
        fx.close()


def test_launch_refuses_late_done_at_read_or_under_lock():
    # (a) the emit lands while launch reads the task: the snapshot must predate the task read.
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        old = row("implement", "I-old", head)
        set_workers(fx, [old])
        orig_read, fired = herdr_dispatch._read_task, []
        def read_task(*a, **k):
            if not fired:
                fired.append(True)
                emit(fx, old, head)
            return orig_read(*a, **k)
        herdr_dispatch._read_task = read_task
        try:
            refused(fx, fx.launch, "implement", "I-old", "completed", "implement")
        finally:
            herdr_dispatch._read_task = orig_read
        assert [w["launch_id"] for w in json.loads(fx.task_file.read_text())["workers"]] == ["I-old"]
        assert starts(fx) == [], fx.calls()
        assert completion_confirmed(fx, head), "the check-in does not confirm the late completion"
    finally:
        fx.close()
    # (b) the record appears only once the reserve holds the owner lock.
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        old = row("implement", "I-old", head)
        set_workers(fx, [old])
        armed, orig_tx = [], core.owner_transaction
        @contextlib.contextmanager
        def tx(*a, **k):
            with orig_tx(*a, **k) as t:
                if armed and armed.pop():
                    # The emit lands just before the reserve takes the lock: write
                    # it as emit-done would, from inside the held lock.
                    (fx.rd / "tasks" / DONE_NAME).write_text(json.dumps(record(old, head)))
                yield t
        core.owner_transaction = tx
        try:
            with before_reserve(lambda: armed.append(True)):
                refused(fx, fx.launch, "implement", "I-old", "completed", "implement")
        finally:
            core.owner_transaction = orig_tx
        assert [w["launch_id"] for w in json.loads(fx.task_file.read_text())["workers"]] == ["I-old"]
        assert starts(fx) == [], fx.calls()
    finally:
        fx.close()


def test_launch_proceeds_over_prior_or_superseded_done_record():
    cases = []
    # (a) no done record
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        set_workers(fx, [row("plan", "P-old", head)])
        assert launch_phase(fx, "plan", "impl-td-a")["status"] == "launched"
        cases.append("no-record")
    finally:
        fx.close()
    # (b) the current attempt's paused record was on disk before launch read the task
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        old = row("plan", "P-old", head)
        set_workers(fx, [old])
        emit(fx, old, head, outcome="paused")
        assert launch_phase(fx, "plan", "impl-td-a")["status"] == "launched"
        cases.append("prior-paused")
    finally:
        fx.close()
    # (c) the first repair launch: the implement record and the review verdict predate the read
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = row("implement", "I", head), row("review", "R", head, "w1:p2")
        set_workers(fx, [impl, rev], "changes-requested")
        (fx.rd / "tasks" / DONE_NAME).write_text(json.dumps(record(impl, head)))
        (fx.rd / "tasks" / "td-a.review.json").write_text(json.dumps({**{k: rev[k] for k in core.ATTEMPT_FIELDS}, "outcome": "changes-requested"}))
        assert fx.launch()["status"] == "launched"
        cases.append("first-repair")
    finally:
        fx.close()
    # (d) a record for an older, already superseded launch lands in the window
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        p1, p2 = row("plan", "P1", head), row("plan", "P2", head)
        set_workers(fx, [p1, p2])
        with before_reserve(lambda: (fx.rd / "tasks" / DONE_NAME).write_text(json.dumps(record(p1, head)))):
            assert launch_phase(fx, "plan", "impl-td-a")["status"] == "launched"
        cases.append("superseded-launch")
    finally:
        fx.close()
    # (e) a review launch after a late implement record: review trails implement, nothing is superseded
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = row("implement", "I", head)
        set_workers(fx, [impl])
        with before_reserve(lambda: emit(fx, impl, head)):
            assert launch_phase(fx, "review", "impl-td-a")["status"] == "launched"
        task = json.loads(fx.task_file.read_text())
        assert core.attempt_matches(task, done_on_disk(fx), "implement", "w1")
        cases.append("review-trails")
    finally:
        fx.close()
    # (f, g) an unreadable record and a non-object record land in the window
    for label, raw in (("unreadable", "{not json"), ("non-object", "[1, 2]")):
        fx = Fixture()
        try:
            head = core.repository_context(fx.repo)["head"]
            set_workers(fx, [row("plan", "P-old", head)])
            with before_reserve(lambda: (fx.rd / "tasks" / DONE_NAME).write_text(raw)):
                assert launch_phase(fx, "plan", "impl-td-a")["status"] == "launched", label
            cases.append(label)
        finally:
            fx.close()
    # (h, i, j) read failures: a directory at the record path appears in the window
    # (the locked re-read fails), a directory is there before launch (both reads
    # fail), and an unreadable-mode file appears in the window.
    def make_dir(fx):
        (fx.rd / "tasks" / DONE_NAME).mkdir()
    def make_mode0(fx):
        path = fx.rd / "tasks" / DONE_NAME
        path.write_text(json.dumps(record(row("plan", "P-old", core.repository_context(fx.repo)["head"]), core.repository_context(fx.repo)["head"])))
        path.chmod(0)
    for label, before, during in (("dir-in-window", None, make_dir), ("dir-before-read", make_dir, None),
                                  ("mode0-in-window", None, make_mode0)):
        fx = Fixture()
        try:
            head = core.repository_context(fx.repo)["head"]
            set_workers(fx, [row("plan", "P-old", head)])
            if before:
                before(fx)
            with before_reserve(lambda: during and during(fx)):
                assert launch_phase(fx, "plan", "impl-td-a")["status"] == "launched", label
            cases.append(label)
        finally:
            path = fx.rd / "tasks" / DONE_NAME
            if path.is_file():
                path.chmod(0o600)
            fx.close()
    assert cases == ["no-record", "prior-paused", "first-repair", "superseded-launch", "review-trails",
                     "unreadable", "non-object", "dir-in-window", "dir-before-read", "mode0-in-window"], cases


def test_failed_pane_prep_reserves_no_row_over_late_done():
    fx = Fixture()
    try:
        head = core.repository_context(fx.repo)["head"]
        old = row("implement", "I-old", head)
        set_workers(fx, [old])
        fx.env["FAKE_HERDR_MODE"] = "omz-prompt-shell"
        with before_reserve(lambda: emit(fx, old, head)):
            refused(fx, fx.launch, "implement", "I-old", "completed", "implement")
        assert [w["launch_id"] for w in json.loads(fx.task_file.read_text())["workers"]] == ["I-old"]
    finally:
        fx.close()



OUT_ADOPTED = {"handover": "h1", "from_pane": "w9:p1", "from_pid": 4242, "from_pid_start": "ps:S"}


def out_agent(status="idle", pane="w9:p1"):
    return {"type": "agent_info", "agent": {"pane_id": pane, "agent_status": status}}


def out_proc(*pids, shell=99):
    fg = [{"pid": pid, "argv0": "claude" if pid != shell else "zsh"} for pid in pids]
    return {"type": "process_info", "process_info": {"shell_pid": shell, "foreground_processes": fg}}


class OutScript:
    """Scripted _run_herdr: replies per (verb, noun); the last reply repeats; an
    Exception reply is raised as a DispatchError. Records every call."""

    def __init__(self, table):
        self.table, self.calls = table, []

    def __call__(self, herdr_cli, argv, env=None, timeout_secs=10, json_result=True):
        self.calls.append(list(argv))
        replies = self.table[tuple(argv[:2])]
        reply = replies.pop(0) if len(replies) > 1 else replies[0]
        if isinstance(reply, str) and reply.startswith("!"):
            raise herdr_dispatch.DispatchError(f"Herdr {argv[0]} {argv[1]} did not report success: {reply[1:]}")
        return reply

    def verbs(self):
        return [tuple(c[:2]) for c in self.calls]


@contextlib.contextmanager
def out_patched(script, authority=None, start="ps:S"):
    saved = (herdr_dispatch._run_herdr, core.outgoing_authority, core.coordination.process_start_id,
             herdr_dispatch._await_pane_idle)
    herdr_dispatch._run_herdr = script
    if authority is not None:
        def core_authority(rd, session, fence, act=None, authority=authority):
            verdict, info = authority(rd, session, fence)
            if verdict == "ok" and act is not None:
                info = dict(info, acted=act(info))
            return verdict, info
        core.outgoing_authority = core_authority
    core.coordination.process_start_id = lambda pid: start
    try:
        yield
    finally:
        (herdr_dispatch._run_herdr, core.outgoing_authority,
         core.coordination.process_start_id, herdr_dispatch._await_pane_idle) = saved


def out_ok(lease_pid=7):
    return lambda rd, session, fence: ("ok", {"adopted": OUT_ADOPTED, "outgoing": [], "lease_pid": lease_pid})


def test_row_agent_a_pane_addressed_row_matches_by_pane_id_without_a_herdr_name():
    row = {"agent": "w9:p1", "pane_id": "w9:p1"}
    with out_patched(OutScript({("agent", "get"): [out_agent()]})):
        found, record = herdr_dispatch._row_agent("herdr", row, {})
    assert found == "present" and record["pane_id"] == "w9:p1", (found, record)
    with out_patched(OutScript({("agent", "get"): [out_agent(pane="w9:p7")]})):
        assert herdr_dispatch._row_agent("herdr", row, {})[0] == "gone"
    named = {"agent": "R", "pane_id": "w9:p1"}
    with out_patched(OutScript({("agent", "get"): [out_agent()]})):
        assert herdr_dispatch._row_agent("herdr", named, {})[0] == "unknown"


def test_outgoing_state_ready_only_for_an_idle_claude_with_the_recorded_pid_and_start():
    table = {("agent", "get"): [out_agent("idle")], ("pane", "process-info"): [out_proc(4242)]}
    with out_patched(OutScript(table)):
        state = herdr_dispatch.outgoing_state("herdr", "w9:p1", OUT_ADOPTED, 7, "w9:p2", {})
    assert state == "ready", state
    table = {("agent", "get"): [out_agent("done")], ("pane", "process-info"): [out_proc(4242)]}
    with out_patched(OutScript(table)):
        assert herdr_dispatch.outgoing_state("herdr", "w9:p1", OUT_ADOPTED, 7, "w9:p2", {}) == "ready"


def test_outgoing_state_refuses_the_own_pane_a_lease_holder_pid_a_pid_mismatch_and_a_start_mismatch():
    script = OutScript({})
    with out_patched(script):
        assert herdr_dispatch.outgoing_state("herdr", "w9:p2", OUT_ADOPTED, 7, "w9:p2", {}) == "lease-holder"
    assert script.calls == [], script.calls
    base = {("agent", "get"): [out_agent("idle")]}
    for procs, start, want in (
        ([7, 4242], "ps:S", "lease-holder"),
        ([5555], "ps:S", "not-outgoing"),
        ([4242], "ps:OTHER", "not-outgoing"),
    ):
        with out_patched(OutScript({**base, ("pane", "process-info"): [out_proc(*procs)]}), start=start):
            got = herdr_dispatch.outgoing_state("herdr", "w9:p1", OUT_ADOPTED, 7, "w9:p2", {})
        assert got == want, (procs, start, got)
    nulls = dict(OUT_ADOPTED, from_pid_start=None)
    with out_patched(OutScript({**base, ("pane", "process-info"): [out_proc(4242)]})):
        assert herdr_dispatch.outgoing_state("herdr", "w9:p1", nulls, 7, "w9:p2", {}) == "not-outgoing"


def test_outgoing_state_reports_gone_no_agent_unknown_inspection_and_a_working_agent():
    cases = (
        ({("agent", "get"): ["!agent_not_found"], ("pane", "get"): ["!pane_not_found"]}, "gone"),
        ({("agent", "get"): ["!agent_not_found"], ("pane", "get"): [{"type": "pane_info"}]}, "no-agent"),
        ({("agent", "get"): ["!agent_not_found"], ("pane", "get"): ["!internal"]}, "error"),
        ({("agent", "get"): ["!internal"]}, "error"),
        ({("agent", "get"): [out_agent("working")]}, "working"),
        ({("agent", "get"): [out_agent("blocked")]}, "blocked"),
        ({("agent", "get"): [out_agent("weird")]}, "unknown"),
        ({("agent", "get"): [out_agent("idle")], ("pane", "process-info"): [{"type": "process_info"}]}, "error"),
    )
    for table, want in cases:
        with out_patched(OutScript(table)):
            got = herdr_dispatch.outgoing_state("herdr", "w9:p1", OUT_ADOPTED, 7, "w9:p2", {})
        assert got == want, (table, got)


def test_close_shell_pane_busy_gone_and_changed_keep_the_pane_only_a_fresh_idle_shell_closes():
    shell = out_proc(99)
    gone = "!agent_not_found"
    def run(table, authority):
        script = OutScript(table)
        with out_patched(script, authority=authority):
            return herdr_dispatch.close_shell_pane("herdr", "w9:p1", "rd", "S", 1, {}), script
    ok = out_ok()
    got, script = run({("agent", "get"): [out_agent()]}, ok)
    assert got == "busy" and ("pane", "close") not in script.verbs(), got
    got, script = run({("agent", "get"): [gone], ("pane", "get"): ["!pane_not_found"]}, ok)
    assert got == "gone" and ("pane", "close") not in script.verbs(), got
    got, script = run({("agent", "get"): [gone], ("pane", "get"): [{"type": "pane_info"}],
                       ("pane", "process-info"): [out_proc(99, 4242)]}, ok)
    assert got == "busy" and ("pane", "close") not in script.verbs(), got
    got, script = run({("agent", "get"): [gone, out_agent()], ("pane", "get"): [{"type": "pane_info"}],
                       ("pane", "process-info"): [shell]}, ok)
    assert got == "changed" and ("pane", "close") not in script.verbs(), got
    got, script = run({("agent", "get"): [gone], ("pane", "get"): [{"type": "pane_info"}],
                       ("pane", "process-info"): [shell], ("pane", "close"): [{"type": "ok"}]}, ok)
    assert got == "closed" and script.calls[-1] == ["pane", "close", "w9:p1"], (got, script.calls)


def test_outgoing_helpers_a_herdr_error_returns_error_and_never_raises():
    boom = {("agent", "get"): ["!internal"], ("pane", "get"): ["!internal"],
            ("pane", "process-info"): ["!internal"], ("pane", "close"): ["!internal"]}
    with out_patched(OutScript(boom), authority=out_ok()):
        assert herdr_dispatch.outgoing_identity("herdr", "w9:p1", OUT_ADOPTED, 7, {}) == "error"
        assert herdr_dispatch.outgoing_state("herdr", "w9:p1", OUT_ADOPTED, 7, "w9:p2", {}) == "error"
        assert herdr_dispatch.close_shell_pane("herdr", "w9:p1", "rd", "S", 1, {}) == "busy"
    shell_gone = {("agent", "get"): ["!agent_not_found"], ("pane", "get"): ["!internal"]}
    with out_patched(OutScript(shell_gone), authority=out_ok()):
        assert herdr_dispatch.close_shell_pane("herdr", "w9:p1", "rd", "S", 1, {}) == "error"
    with out_patched(OutScript({("pane", "process-info"): [{"type": "process_info", "process_info": 5}]})):
        assert herdr_dispatch.outgoing_identity("herdr", "w9:p1", OUT_ADOPTED, 7, {}) == "error"


def idle_exit_table(menu):
    return {("agent", "get"): [out_agent("idle")], ("pane", "process-info"): [out_proc(4242)],
            ("agent", "prompt"): [{"type": "agent_prompted"}],
            ("pane", "read"): [menu], ("agent", "send-keys"): [{"type": "ok"}]}


def test_close_outgoing_no_menu_keys_after_the_lease_or_the_process_identity_changes():
    menu = "Background tasks are still running\n1. Exit anyway\n2. Stay"
    appended = []
    saved = core.append_rollover_event
    core.append_rollover_event = lambda rd, **f: appended.append(f)
    try:
        for flip in ("lease", "identity"):
            calls = {"n": 0}
            def authority(rd, session, fence, flip=flip):
                calls["n"] += 1
                if flip == "lease" and calls["n"] >= 3:
                    return "stale", None
                info = {"adopted": OUT_ADOPTED, "lease_pid": 7,
                        "outgoing": [{"result": "exiting", "attempt": appended[-1].get("attempt")}] if appended else []}
                return "ok", info
            table = idle_exit_table(menu)
            # No menu before /exit (a surviving menu is dismissed there); it shows after.
            table[("pane", "read")] = ["prompt ready", menu]
            if flip == "identity":
                # The first two process-info calls prove the process (state, pre-/exit); the pre-keys gate sees it gone.
                table[("pane", "process-info")] = [out_proc(4242), out_proc(4242), out_proc(5555)]
            appended.clear()
            script = OutScript(table)
            with out_patched(script, authority=authority):
                line = herdr_dispatch.close_outgoing("rd", "S", 1, "w9:p2", "herdr", {})
            assert ("agent", "send-keys") not in script.verbs(), (flip, script.calls)
            assert ("pane", "close") not in script.verbs(), (flip, script.calls)
            assert line == ("owner: stale-fence" if flip == "lease"
                            else "outgoing: pane w9:p1 left open (exit-incomplete)"), (flip, line)
    finally:
        core.append_rollover_event = saved


def test_close_outgoing_no_pane_close_after_the_lease_changes_during_the_idle_wait():
    appended = []
    saved = core.append_rollover_event
    core.append_rollover_event = lambda rd, **f: appended.append(f)
    gone = "!agent_not_found"
    table = {("agent", "get"): [out_agent("idle"), out_agent("idle"), gone],
             ("pane", "process-info"): [out_proc(4242), out_proc(4242), out_proc(99)],
             ("agent", "prompt"): [{"type": "agent_prompted"}], ("pane", "get"): [{"type": "pane_info"}],
             ("pane", "read"): ["prompt ready"], ("pane", "close"): [{"type": "ok"}]}
    state = {"idle_waited": False}
    def authority(rd, session, fence):
        if state["idle_waited"]:
            return "stale", None
        outgoing = [{"result": "exiting", "attempt": appended[-1]["attempt"]}] if appended else []
        return "ok", {"adopted": OUT_ADOPTED, "lease_pid": 7, "outgoing": outgoing}
    script = OutScript(table)
    try:
        with out_patched(script, authority=authority):
            real_await = herdr_dispatch._await_pane_idle
            def await_idle(*a, **k):
                result = real_await(*a, **k)
                state["idle_waited"] = True
                return result
            herdr_dispatch._await_pane_idle = await_idle
            line = herdr_dispatch.close_outgoing("rd", "S", 1, "w9:p2", "herdr", {})
    finally:
        core.append_rollover_event = saved
    assert line == "owner: stale-fence", line
    assert ("pane", "close") not in script.verbs(), script.calls
    assert [f["result"] for f in appended] == ["exiting"], appended


def test_close_outgoing_no_exit_when_the_pane_process_changes_during_the_exiting_append():
    appended = []
    saved = core.append_rollover_event
    table = {("agent", "get"): [out_agent("idle")], ("pane", "process-info"): [out_proc(4242)],
             ("agent", "prompt"): [{"type": "agent_prompted"}]}
    script = OutScript(table)
    def append(rd, **fields):
        appended.append(fields)
        # A new occupant takes the pane while the exiting record is written.
        table[("pane", "process-info")] = [out_proc(5555)]
    def authority(rd, session, fence):
        outgoing = [{"result": "exiting", "attempt": appended[-1]["attempt"]}] if appended else []
        return "ok", {"adopted": OUT_ADOPTED, "lease_pid": 7, "outgoing": outgoing}
    core.append_rollover_event = append
    try:
        with out_patched(script, authority=authority):
            line = herdr_dispatch.close_outgoing("rd", "S", 1, "w9:p2", "herdr", {})
    finally:
        core.append_rollover_event = saved
    assert ("agent", "prompt") not in script.verbs(), script.calls
    assert ("pane", "close") not in script.verbs(), script.calls
    assert line == "outgoing: pane w9:p1 left open (not-outgoing)", line


def test_close_shell_pane_stops_on_a_stale_fence_before_any_close():
    shell = out_proc(99)
    gone = "!agent_not_found"
    table = {("agent", "get"): [gone], ("pane", "get"): [{"type": "pane_info"}],
             ("pane", "process-info"): [shell], ("pane", "close"): [{"type": "ok"}]}
    script = OutScript(table)
    def authority(rd, session, fence):
        # The lease moved while earlier probes ran.
        if script.verbs().count(("agent", "get")) >= 1:
            return "stale", None
        return "ok", {"adopted": OUT_ADOPTED, "lease_pid": 7, "outgoing": []}
    with out_patched(script, authority=authority):
        got = herdr_dispatch.close_shell_pane("herdr", "w9:p1", "rd", "S", 1, {})
    assert got == "stale", got
    assert ("pane", "close") not in script.verbs(), script.calls


def test_close_shell_pane_reprobes_after_authority_waits_on_the_owner_lock():
    shell = out_proc(99)
    table = {("agent", "get"): ["!agent_not_found"], ("pane", "get"): [{"type": "pane_info"}],
             ("pane", "process-info"): [shell], ("pane", "close"): [{"type": "ok"}]}
    script = OutScript(table)
    def authority(rd, session, fence):
        # A replacement agent starts in the pane while the owner lock is awaited.
        table[("agent", "get")] = [out_agent("working")]
        return "ok", {"adopted": OUT_ADOPTED, "lease_pid": 7, "outgoing": []}
    with out_patched(script, authority=authority):
        got = herdr_dispatch.close_shell_pane("herdr", "w9:p1", "rd", "S", 1, {})
    assert got == "changed", got
    assert ("pane", "close") not in script.verbs(), script.calls


def _run_background_menu_close(read_replies):
    """Run close_outgoing with scripted pane reads; -> (line, script, appended)."""
    appended = []
    saved = core.append_rollover_event
    core.append_rollover_event = lambda rd, **f: appended.append(f)
    table = {("agent", "get"): [out_agent("idle")], ("pane", "process-info"): [out_proc(4242)],
             ("agent", "prompt"): [{"type": "agent_prompted"}], ("pane", "read"): read_replies,
             ("agent", "send-keys"): [{"type": "ok"}], ("pane", "close"): [{"type": "ok"}]}
    script = OutScript(table)
    def authority(rd, session, fence):
        outgoing = [dict(r, attempt=r.get("attempt")) for r in appended if r.get("result") == "exiting"]
        return "ok", {"adopted": OUT_ADOPTED, "lease_pid": 7, "outgoing": outgoing}
    try:
        with out_patched(script, authority=authority):
            line = herdr_dispatch.close_outgoing("rd", "S", 1, "w9:p2", "herdr", {})
    finally:
        core.append_rollover_event = saved
    return line, script, appended


def test_close_outgoing_a_background_work_exit_menu_keeps_the_pane_open_sends_esc_and_never_exit_anyway():
    menu = "Background tasks are still running\n1. Exit anyway\n2. Stay"
    line, script, appended = _run_background_menu_close(["prompt ready", menu])
    assert line == "outgoing: pane w9:p1 left open (background-work)", line
    assert ["agent", "send-keys", "w9:p1", "esc"] in script.calls, script.calls
    assert ["agent", "send-keys", "w9:p1", "1", "enter"] not in script.calls, script.calls
    assert ("pane", "close") not in script.verbs(), script.calls
    assert appended[-1]["result"] == "background-work", appended


def test_close_outgoing_a_surviving_background_work_menu_is_dismissed_before_any_exit():
    menu = "Background tasks are still running\n1. Exit anyway\n2. Stay"
    line, script, appended = _run_background_menu_close([menu])
    assert line == "outgoing: pane w9:p1 left open (background-work)", line
    assert ("agent", "prompt") not in script.verbs(), script.calls
    assert ["agent", "send-keys", "w9:p1", "esc"] in script.calls, script.calls
    assert not any(c[:2] == ["agent", "send-keys"] and ("1" in c[3:] or "enter" in c[3:])
                   for c in script.calls), script.calls
    assert ("pane", "close") not in script.verbs(), script.calls


def test_close_outgoing_no_exit_when_work_starts_during_the_owner_lock_wait():
    appended = []
    saved = core.append_rollover_event
    core.append_rollover_event = lambda rd, **f: appended.append(f)
    table = {("agent", "get"): [out_agent("idle")], ("pane", "process-info"): [out_proc(4242)],
             ("agent", "prompt"): [{"type": "agent_prompted"}]}
    script = OutScript(table)
    calls = {"n": 0}
    def authority(rd, session, fence):
        calls["n"] += 1
        # A human gives the outgoing agent work while the lock is awaited.
        if len(appended) == 1:
            table[("agent", "get")] = [out_agent("working")]
        outgoing = [{"result": "exiting", "attempt": appended[-1]["attempt"]}] if appended else []
        return "ok", {"adopted": OUT_ADOPTED, "lease_pid": 7, "outgoing": outgoing}
    try:
        with out_patched(script, authority=authority):
            line = herdr_dispatch.close_outgoing("rd", "S", 1, "w9:p2", "herdr", {})
    finally:
        core.append_rollover_event = saved
    assert ("agent", "prompt") not in script.verbs(), script.calls
    assert ("pane", "close") not in script.verbs(), script.calls
    assert line == "outgoing: pane w9:p1 left open (working)", line



# --- leftovers: stop a pane's leftover processes ---------------------------
# Spawned with sys.executable so macOS exposes their environment; stdio is
# detached because an inherited pipe would block the middle process's read.
# The intermediate leads its own session and exits, so the orphan keeps a
# session id whose leader is gone, as a closed pane's leftover does.
LEFTOVER_DETACH = """
import os, sys
r, w = os.pipe()
if os.fork() == 0:
    n = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(n, fd)
    os.write(w, str(os.getpid()).encode())
    os.close(w)
    exec(sys.argv[1])
    os._exit(0)
os.close(w)
print(os.read(r, 32).decode(), flush=True)
os._exit(0)
"""
LEFTOVER_HOLD = "import time; time.sleep(120)"
LEFTOVER_STOPPED = ("import os, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                    "os.kill(os.getpid(), signal.SIGSTOP); time.sleep(120)")


def leftover_spawn(code, pane_id):
    mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, code],
                         env={**os.environ, herdr_dispatch.PANE_MARKER_ENV: pane_id},
                         capture_output=True, text=True, timeout=10, start_new_session=True,
                         stdin=subprocess.DEVNULL)
    return int(mid.stdout.strip())


def leftover_alive(pid):
    out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.split()
    return bool(out) and not out[0].startswith("Z")


def leftover_wait(pid, alive, secs=5):
    end = time.time() + secs
    while time.time() < end and leftover_alive(pid) != alive:
        time.sleep(0.05)
    return leftover_alive(pid) == alive


REAL_SESSION_OF = os.getsid


def leftover_kill_marked(spawned):
    herdr_dispatch._session_of = REAL_SESSION_OF
    scan = subprocess.run(["ps", "-A", "-ww", "-E", "-o", "pid=,command="],
                          capture_output=True, text=True).stdout
    marked = [int(line.split()[0]) for line in scan.splitlines()
              if f" {herdr_dispatch.PANE_MARKER_ENV}=" in line]
    for pid in set(spawned) | set(marked):
        for sig in (signal.SIGCONT, signal.SIGKILL):
            try:
                os.kill(pid, sig)
            except OSError:
                pass


def test_leftovers_a_detached_stopped_grandchild_that_ignores_sigterm_is_killed_and_unrelated_survive():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    try:
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_STOPPED],
                             env={**os.environ, marker: "w91:p2"}, capture_output=True, text=True,
                             timeout=10, start_new_session=True, stdin=subprocess.DEVNULL)
        orphan = int(mid.stdout.strip())
        spawned.append(orphan)
        survivors = []
        for pane_id, extra in (("w91:p3", {}), (None, {}), ("w91:p20", {}),
                               ("w91:p3", {"NOTE": f"x {marker}=w91:p2 y"})):
            env = {k: v for k, v in os.environ.items() if k != marker}
            env.update(extra)
            if pane_id:
                env[marker] = pane_id
            proc = subprocess.Popen([sys.executable, "-c", LEFTOVER_HOLD], env=env,
                                    start_new_session=True, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            survivors.append(proc.pid)
            spawned.append(proc.pid)
        assert leftover_wait(orphan, True)
        result = herdr_dispatch.stop_pane_leftovers("w91:p2")
        assert leftover_wait(orphan, False), result
        assert [s["pid"] for s in result["stopped"]] == [orphan], result
        assert result["stopped"][0]["command"], result
        assert "still_running" not in result and "leftover_scan" not in result, result
        assert all(leftover_alive(pid) for pid in survivors), result
    finally:
        leftover_kill_marked(spawned)


def test_leftovers_a_dead_leader_session_orphan_is_stopped_when_a_kept_root_is_in_another_session():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    try:
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_STOPPED],
                             env={**os.environ, marker: "w92:p2"}, capture_output=True, text=True,
                             timeout=10, start_new_session=True, stdin=subprocess.DEVNULL)
        orphan = int(mid.stdout.strip())
        spawned.append(orphan)
        shell = subprocess.Popen([sys.executable, "-c", LEFTOVER_HOLD], start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL)
        spawned.append(shell.pid)
        assert leftover_wait(orphan, True)
        assert os.getsid(orphan) != os.getsid(shell.pid)
        result = herdr_dispatch.stop_pane_leftovers("w92:p2", keep_root=shell.pid)
        assert leftover_wait(orphan, False), result
        assert [s["pid"] for s in result["stopped"]] == [orphan], result
        assert "skipped" not in result, result
        assert leftover_alive(shell.pid), result
    finally:
        leftover_kill_marked(spawned)


def test_leftovers_a_kept_root_and_its_descendants_survive_while_marked_processes_outside_it_stop():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    env = {**os.environ, marker: "w93:p2"}
    try:
        stray = subprocess.Popen([sys.executable, "-c", LEFTOVER_HOLD], env=env,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        root = subprocess.Popen(
            [sys.executable, "-c",
             "import subprocess, sys, time; subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(120)']); time.sleep(120)"],
            env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        spawned += [stray.pid, root.pid]
        end = time.time() + 5
        while time.time() < end and subprocess.run(["pgrep", "-P", str(root.pid)], capture_output=True).returncode:
            time.sleep(0.05)
        kids = subprocess.run(["pgrep", "-P", str(root.pid)], capture_output=True, text=True).stdout.split()
        assert kids, "the kept root started no child"
        spawned += [int(k) for k in kids]
        result = herdr_dispatch.stop_pane_leftovers("w93:p2", keep_root=root.pid)
        assert leftover_wait(stray.pid, False), result
        assert [s["pid"] for s in result["stopped"]] == [stray.pid], result
        assert leftover_alive(root.pid) and all(leftover_alive(int(k)) for k in kids), result
    finally:
        leftover_kill_marked(spawned)


def test_leftovers_the_callers_own_pane_a_herdr_process_and_another_panes_process_are_never_signalled():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    tmp = tempfile.mkdtemp(prefix="leftovers-guards.")
    saved = os.environ.get(marker)
    try:
        fake = Path(tmp) / "herdr"
        fake.symlink_to(sys.executable)
        child_pid_file = Path(tmp) / "child.pid"
        code = ("import os, subprocess, sys, time; env = dict(os.environ); env[%r] = 'w94:p5'; "
                "c = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(120)'], env=env); "
                "open(%r, 'w').write(str(c.pid)); time.sleep(120)" % (marker, str(child_pid_file)))
        host = subprocess.Popen([str(fake), "-c", code], env={**os.environ, marker: "w94:p2"},
                                start_new_session=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        spawned.append(host.pid)
        end = time.time() + 5
        while time.time() < end and not (child_pid_file.exists() and child_pid_file.read_text()):
            time.sleep(0.05)
        other = int(child_pid_file.read_text())
        spawned.append(other)
        result = herdr_dispatch.stop_pane_leftovers("w94:p2")
        assert leftover_alive(host.pid), ("a herdr process was signalled", result)
        assert leftover_alive(other), ("another pane's process was signalled", result)
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_STOPPED],
                             env={**os.environ, marker: "w94:p4"}, capture_output=True, text=True,
                             timeout=10, start_new_session=True, stdin=subprocess.DEVNULL)
        own = int(mid.stdout.strip())
        spawned.append(own)
        os.environ[marker] = "w94:p4"
        result = herdr_dispatch.stop_pane_leftovers("w94:p4")
        assert result == {"leftover_scan": "own-pane"}, result
        assert leftover_alive(own), result
    finally:
        if saved is None:
            os.environ.pop(marker, None)
        else:
            os.environ[marker] = saved
        leftover_kill_marked(spawned)
        shutil.rmtree(tmp, ignore_errors=True)


def test_leftovers_an_unmarked_child_that_ignores_sigterm_is_killed_after_its_marked_parent_dies():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    tmp = tempfile.mkdtemp(prefix="leftovers-child.")
    try:
        child_pid_file = Path(tmp) / "child.pid"
        body = ("c = subprocess.Popen([sys.executable, '-c', 'import os, signal, time; "
                "signal.signal(signal.SIGTERM, signal.SIG_IGN); open(\"%s\", \"w\").write(str(os.getpid())); "
                "time.sleep(120)'], env={'PATH': os.environ['PATH']}); time.sleep(120)" % str(child_pid_file))
        body = "import subprocess, sys, time\n" + body
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, body],
                             env={**os.environ, marker: "w95:p2"}, capture_output=True, text=True,
                             timeout=10, start_new_session=True, stdin=subprocess.DEVNULL)
        parent = int(mid.stdout.strip())
        spawned.append(parent)
        end = time.time() + 5
        while time.time() < end and not (child_pid_file.exists() and child_pid_file.read_text()):
            time.sleep(0.05)
        child = int(child_pid_file.read_text())
        spawned.append(child)
        result = herdr_dispatch.stop_pane_leftovers("w95:p2")
        assert leftover_wait(parent, False) and leftover_wait(child, False), result
        assert sorted(s["pid"] for s in result["stopped"]) == sorted([parent, child]), result
    finally:
        leftover_kill_marked(spawned)
        shutil.rmtree(tmp, ignore_errors=True)


def test_leftovers_settle_that_closes_a_pane_stops_its_orphan_and_reports_pid_and_command():
    fx = Fixture()
    spawned = []
    try:
        head = core.repository_context(fx.repo)["head"]
        _settle_pair_state(fx, head)
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_STOPPED],
                             env={**os.environ, herdr_dispatch.PANE_MARKER_ENV: "w1:p2"},
                             capture_output=True, text=True, timeout=10, start_new_session=True,
                             stdin=subprocess.DEVNULL)
        orphan = int(mid.stdout.strip())
        spawned.append(orphan)
        time.sleep(2.5)  # settle only roots processes that started before it began
        real_session = herdr_dispatch._session_of
        herdr_dispatch._session_of = lambda pid: real_session(orphan if pid == 101 else pid)
        result = fx.settle("R")
        assert result["status"] == "settled" and result["pane"] == "closed", result
        assert leftover_wait(orphan, False), result
        assert [s["pid"] for s in result["stopped"]] == [orphan], result
        assert result["stopped"][0]["command"], result
    finally:
        herdr_dispatch._session_of = REAL_SESSION_OF
        leftover_kill_marked(spawned)
        fx.close()


def test_leftovers_settle_that_keeps_an_idle_agent_free_pane_stops_its_orphan_and_leaves_the_pane_open():
    fx = Fixture()
    spawned = []
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        fx.settle_state([impl], "in-progress",
                        [{"name": "I", "pane_id": "w1:p1", "workspace_id": "w1", "agent_status": "idle"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2")])
        done = {k: impl[k] for k in core.ATTEMPT_FIELDS}
        done.update(task_id="td-a", outcome="paused", ts=core.now_iso(),
                    head_sha=head, base_sha=head, agent="I")
        (fx.rd / "tasks" / "td-a.done.json").write_text(json.dumps(done))
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_STOPPED],
                             env={**os.environ, herdr_dispatch.PANE_MARKER_ENV: "w1:p1"},
                             capture_output=True, text=True, timeout=10, start_new_session=True,
                             stdin=subprocess.DEVNULL)
        orphan = int(mid.stdout.strip())
        spawned.append(orphan)
        time.sleep(2.5)
        real_session = herdr_dispatch._session_of
        herdr_dispatch._session_of = lambda pid: real_session(orphan if pid == 101 else pid)
        result = fx.settle("I")
        assert result["agent"] == "exited" and result["pane"].startswith("kept"), result
        assert leftover_wait(orphan, False), result
        assert [s["pid"] for s in result["stopped"]] == [orphan], result
        assert not [c for c in fx.calls() if c[:2] == ["pane", "close"]], fx.calls()
    finally:
        herdr_dispatch._session_of = REAL_SESSION_OF
        leftover_kill_marked(spawned)
        fx.close()


def test_leftovers_sweep_reports_stopped_processes_on_each_row():
    fx = Fixture()
    spawned = []
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        ship = settle_row("ship", "ship-td-a-000000000001", "w1:p3", head)
        # The ship row's pane is absent from the pane list.
        fx.settle_state([impl, rev, ship], "reviewed",
                        [{"name": "R", "pane_id": "w1:p2", "workspace_id": "w1", "agent_status": "done"}],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "done", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        launch_dir = fx.rd / "artifacts" / "td-a" / f"ship-{ship['launch_id']}"
        launch_dir.mkdir(parents=True)
        (launch_dir / "ship.json").write_text(
            json.dumps({"launch_id": ship["launch_id"], "verdict": "APPROVE"}))
        orphans = {}
        for pane_id in ("w1:p2", "w1:p3"):
            mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_STOPPED],
                                 env={**os.environ, herdr_dispatch.PANE_MARKER_ENV: pane_id},
                                 capture_output=True, text=True, timeout=10, start_new_session=True,
                                 stdin=subprocess.DEVNULL)
            orphans[pane_id] = int(mid.stdout.strip())
            spawned.append(orphans[pane_id])
        time.sleep(2.5)
        real_session = herdr_dispatch._session_of
        herdr_dispatch._session_of = lambda pid: real_session(orphans["w1:p2"] if pid == 101 else pid)
        rows = {r["launch_id"]: r for r in fx.sweep()["rows"]}
        assert rows["R"]["pane"] == "closed" and rows[ship["launch_id"]]["pane"] == "absent", rows
        assert [s["pid"] for s in rows["R"]["stopped"]] == [orphans["w1:p2"]], rows
        assert [s["pid"] for s in rows[ship["launch_id"]]["stopped"]] == [orphans["w1:p3"]], rows
        assert all(leftover_wait(pid, False) for pid in orphans.values()), rows
        assert "stopped" not in rows["I"], rows
    finally:
        herdr_dispatch._session_of = REAL_SESSION_OF
        leftover_kill_marked(spawned)
        fx.close()


def test_leftovers_settle_keeps_the_orphan_of_a_kept_occupied_pane():
    fx = Fixture()
    spawned = []
    try:
        head = core.repository_context(fx.repo)["head"]
        impl, rev = settle_row("implement", "I", "w1:p1", head), settle_row("review", "R", "w1:p2", head)
        fx.settle_state([impl, rev], "changes-requested", [],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2", "claude", "idle", "R")],
                        review={k: rev[k] for k in core.ATTEMPT_FIELDS})
        fx.env["FAKE_HERDR_MODE"] = "process-info-foreground-busy"
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_HOLD],
                             env={**os.environ, herdr_dispatch.PANE_MARKER_ENV: "w1:p2"},
                             capture_output=True, text=True, timeout=10, start_new_session=True,
                             stdin=subprocess.DEVNULL)
        orphan = int(mid.stdout.strip())
        spawned.append(orphan)
        time.sleep(2.5)
        result = fx.settle("R")
        assert result["pane"] == "kept-occupied", result
        assert leftover_alive(orphan), result
        assert not {"stopped", "still_running", "leftover_scan"} & set(result), result
    finally:
        leftover_kill_marked(spawned)
        fx.close()


def test_leftovers_a_failed_process_table_read_reports_leftover_scan_failed_and_settle_still_settles():
    fx = Fixture()
    real = herdr_dispatch._process_table
    try:
        head = core.repository_context(fx.repo)["head"]
        _settle_pair_state(fx, head)
        def broken():
            raise OSError("ps unavailable")
        herdr_dispatch._process_table = broken
        result = fx.settle("R")
        assert result["status"] == "settled" and result["pane"] == "closed", result
        assert result["leftover_scan"] == "failed", result
        assert "stopped" not in result, result
    finally:
        herdr_dispatch._process_table = real
        fx.close()


def test_leftovers_a_refused_signal_reports_the_target_under_still_running():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    real_kill = os.kill
    try:
        proc = leftover_spawn(LEFTOVER_HOLD, "w101:p2")
        spawned.append(proc)
        assert leftover_wait(proc, True)
        def refuse(pid, sig):
            if pid == proc:
                raise PermissionError(1, "Operation not permitted")
            real_kill(pid, sig)
        os.kill = refuse
        result = herdr_dispatch.stop_pane_leftovers("w101:p2")
        os.kill = real_kill
        assert [s["pid"] for s in result["still_running"]] == [proc], result
        assert "stopped" not in result, result
        assert leftover_alive(proc), result
    finally:
        os.kill = real_kill
        leftover_kill_marked(spawned)


def test_leftovers_a_failed_escalation_read_after_the_marked_parent_died_reports_the_unmarked_child_under_still_running():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    tmp = tempfile.mkdtemp(prefix="leftovers-escalation.")
    real = herdr_dispatch._process_table
    try:
        child_pid_file = Path(tmp) / "child.pid"
        body = ("import subprocess, sys, time\n"
                "c = subprocess.Popen([sys.executable, '-c', 'import os, signal, time; "
                "signal.signal(signal.SIGTERM, signal.SIG_IGN); open(\"%s\", \"w\").write(str(os.getpid())); "
                "time.sleep(120)'], env={'PATH': os.environ['PATH']}); time.sleep(120)" % str(child_pid_file))
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, body],
                             env={**os.environ, marker: "w102:p2"}, capture_output=True, text=True,
                             timeout=10, start_new_session=True, stdin=subprocess.DEVNULL)
        parent = int(mid.stdout.strip())
        spawned.append(parent)
        end = time.time() + 5
        while time.time() < end and not (child_pid_file.exists() and child_pid_file.read_text()):
            time.sleep(0.05)
        child = int(child_pid_file.read_text())
        spawned.append(child)
        reads = []
        def first_read_only():
            reads.append(1)
            if len(reads) > 1:
                raise OSError("ps unavailable")
            return real()
        herdr_dispatch._process_table = first_read_only
        result = herdr_dispatch.stop_pane_leftovers("w102:p2")
        herdr_dispatch._process_table = real
        assert result["leftover_scan"] == "failed", result
        assert child in [s["pid"] for s in result["still_running"]], result
        assert leftover_alive(child), result
    finally:
        herdr_dispatch._process_table = real
        leftover_kill_marked(spawned)
        shutil.rmtree(tmp, ignore_errors=True)


def test_leftovers_a_marked_process_started_after_the_cutoff_is_never_selected():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    try:
        orphans = []
        for pause in (2.5, 0):
            mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_STOPPED],
                                 env={**os.environ, marker: "w103:p2"}, capture_output=True, text=True,
                                 timeout=10, start_new_session=True, stdin=subprocess.DEVNULL)
            orphans.append(int(mid.stdout.strip()))
            spawned.append(orphans[-1])
            if pause:
                time.sleep(pause)
                cutoff = time.time()
                time.sleep(0.2)
        old, new = orphans
        result = herdr_dispatch.stop_pane_leftovers("w103:p2", started_before=cutoff)
        assert leftover_wait(old, False), result
        assert leftover_alive(new), result
        assert [s["pid"] for s in result["stopped"]] == [old], result
    finally:
        leftover_kill_marked(spawned)


def test_leftovers_settle_leaves_a_kept_panes_orphan_alone_when_the_rows_agent_was_already_gone():
    fx = Fixture()
    spawned = []
    try:
        head = core.repository_context(fx.repo)["head"]
        impl = settle_row("implement", "I", "w1:p1", head)
        fx.settle_state([impl], "in-progress", [],
                        [pane("w1:p1", "claude", "idle", "I"), pane("w1:p2")])
        done = {k: impl[k] for k in core.ATTEMPT_FIELDS}
        done.update(task_id="td-a", outcome="paused", ts=core.now_iso(),
                    head_sha=head, base_sha=head, agent="I")
        (fx.rd / "tasks" / "td-a.done.json").write_text(json.dumps(done))
        mid = subprocess.run([sys.executable, "-c", LEFTOVER_DETACH, LEFTOVER_HOLD],
                             env={**os.environ, herdr_dispatch.PANE_MARKER_ENV: "w1:p1"},
                             capture_output=True, text=True, timeout=10, start_new_session=True,
                             stdin=subprocess.DEVNULL)
        orphan = int(mid.stdout.strip())
        spawned.append(orphan)
        time.sleep(2.5)
        result = fx.settle("I")
        assert result["agent"] == "absent" and result["pane"].startswith("kept"), result
        assert leftover_alive(orphan), result
        assert not {"stopped", "still_running", "leftover_scan"} & set(result), result
    finally:
        leftover_kill_marked(spawned)
        fx.close()


def test_leftovers_a_process_with_an_unreadable_environment_is_skipped_never_killed():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    tmp = tempfile.mkdtemp(prefix="leftovers-unreadable.")
    real = herdr_dispatch._process_environ
    try:
        child_pid_file = Path(tmp) / "child.pid"
        # The marked parent starts a child that belongs to another pane.
        body = ("import os, subprocess, sys, time\n"
                "env = dict(os.environ); env[%r] = 'w105:p5'\n"
                "c = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(120)'], env=env)\n"
                "open(%r, 'w').write(str(c.pid)); time.sleep(120)" % (marker, str(child_pid_file)))
        parent = leftover_spawn(body, "w105:p2")
        blind_root = leftover_spawn(LEFTOVER_HOLD, "w105:p2")
        spawned += [parent, blind_root]
        end = time.time() + 5
        while time.time() < end and not (child_pid_file.exists() and child_pid_file.read_text()):
            time.sleep(0.05)
        child = int(child_pid_file.read_text())
        spawned.append(child)
        # macOS returns an empty environment for many native binaries.
        herdr_dispatch._process_environ = lambda pid: [] if pid == child else (
            None if pid == blind_root else real(pid))
        result = herdr_dispatch.stop_pane_leftovers("w105:p2")
        herdr_dispatch._process_environ = real
        assert leftover_wait(parent, False), result
        assert leftover_alive(child) and leftover_alive(blind_root), result
        assert [s["pid"] for s in result["stopped"]] == [parent], result
        assert [s["pid"] for s in result["skipped"]] == [child], result
        assert result["skipped"][0]["reason"] == "unreadable-environment", result
    finally:
        herdr_dispatch._process_environ = real
        leftover_kill_marked(spawned)
        shutil.rmtree(tmp, ignore_errors=True)


def test_leftovers_a_pid_whose_start_time_changed_since_selection_is_not_signalled():
    spawned = []
    real = herdr_dispatch._start_time
    try:
        orphan = leftover_spawn(LEFTOVER_HOLD, "w106:p2")
        spawned.append(orphan)
        assert leftover_wait(orphan, True)
        # A reused pid reads as a different process by the time of the signal.
        herdr_dispatch._start_time = lambda pid: 1.0
        result = herdr_dispatch.stop_pane_leftovers("w106:p2")
        herdr_dispatch._start_time = real
        assert leftover_alive(orphan), result
        assert "stopped" not in result, result
        assert [(s["pid"], s["reason"]) for s in result["skipped"]] == [(orphan, "identity-changed")], result
    finally:
        herdr_dispatch._start_time = real
        leftover_kill_marked(spawned)


def test_leftovers_a_sigterm_survivor_that_re_execs_still_gets_sigkill_and_is_reported_truthfully():
    spawned = []
    reexec = ("import os, signal, sys, time\n"
              "def again(signum, frame):\n"
              "    os.execv(sys.executable, [sys.executable, '-c', 'import signal, time; "
              "signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(120)'])\n"
              "signal.signal(signal.SIGTERM, again)\n"
              "time.sleep(120)")
    try:
        orphan = leftover_spawn(reexec, "w107:p2")
        spawned.append(orphan)
        assert leftover_wait(orphan, True)
        result = herdr_dispatch.stop_pane_leftovers("w107:p2")
        assert leftover_wait(orphan, False), ("the survivor was left running", result)
        assert [s["pid"] for s in result["stopped"]] == [orphan], result
        assert "still_running" not in result, result
    finally:
        leftover_kill_marked(spawned)


def test_leftovers_a_process_detached_from_the_pane_session_is_skipped_never_killed():
    marker, spawned = herdr_dispatch.PANE_MARKER_ENV, []
    try:
        orphan = leftover_spawn(LEFTOVER_HOLD, "w108:p2")
        # setsid-style helper: leads its own session, which is still alive.
        daemon = subprocess.Popen([sys.executable, "-c", LEFTOVER_HOLD],
                                  env={**os.environ, marker: "w108:p2"}, start_new_session=True,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL)
        spawned += [orphan, daemon.pid]
        assert leftover_wait(orphan, True)
        result = herdr_dispatch.stop_pane_leftovers("w108:p2")
        assert leftover_wait(orphan, False), result
        assert leftover_alive(daemon.pid), result
        assert [s["pid"] for s in result["stopped"]] == [orphan], result
        assert [(s["pid"], s["reason"]) for s in result["skipped"]] == [(daemon.pid, "detached-session")], result
    finally:
        leftover_kill_marked(spawned)


for name, test in (
    ("reprompt targets the named launch and records in place", test_reprompt_targets_named_launch_and_records_in_place),
    ("reprompt rejects a wrong task context", test_reprompt_rejects_wrong_task_context),
    ("reprompt requires a live idle agent", test_reprompt_requires_live_idle_agent),
    ("reprompt accepts a done agent that is interactive-ready", test_reprompt_accepts_a_done_interactive_ready_agent),
    ("launch still refuses a done readiness reply", test_launch_refuses_a_done_readiness_reply),
    ("validate_agent widens states only when asked", test_validate_agent_states_keyword_widens_only_on_request),
    ("reprompt refuses on a lost fence before delivery", test_reprompt_refuses_on_lost_fence_before_delivery),
    ("reprompt refuses supersession before delivery", test_reprompt_supersession_before_delivery_refuses_without_delivery),
    ("reprompt spawn failure is retry-safe failed", test_reprompt_spawn_failure_is_retry_safe_failed),
    ("reprompt nonzero exit is uncertain not failed", test_reprompt_nonzero_exit_is_uncertain_not_failed),
    ("reprompt non-prompted result is uncertain", test_reprompt_nonprompted_result_is_uncertain),
    ("reprompt timeout marks uncertain without resend", test_reprompt_uncertain_timeout_marks_uncertain_no_resend),
    ("reprompt delivered but persistence fails returns unrecorded", test_reprompt_delivered_but_persistence_fails_returns_unrecorded),
    ("reprompt post-spawn OSError is uncertain not failed", test_reprompt_post_spawn_oserror_is_uncertain_not_failed),
    ("reprompt undecodable output is uncertain", test_reprompt_undecodable_output_is_uncertain),
    ("reprompt refuses to stack on an unresolved prior", test_reprompt_refuses_to_stack_on_unresolved_prior),
    ("reprompt unparseable reply is uncertain", test_reprompt_unparseable_reply_valueerror_is_uncertain),
    ("reprompt readiness decode error marks failed and refuses", test_reprompt_readiness_decode_error_marks_failed_and_refuses),
    ("reprompt delivered-unrecorded repersists and allows next pass", test_reprompt_delivered_unrecorded_repersists_and_allows_next_pass),
    ("reprompt rejects an unbounded timeout before recording intent", test_reprompt_rejects_unbounded_timeout_before_recording_intent),
    ("result_object normalizes parse failures to DispatchError", test_result_object_normalizes_parse_failures_to_dispatch_error),
    ("reprompt CLI rejects a non-utf8 prompt file", test_reprompt_cli_rejects_non_utf8_prompt_file),
    ("reprompt CLI subcommand reaches the function", test_reprompt_cli_subcommand_reaches_the_function),
    ("launch waits for a fresh pane's shell before validating", test_launch_waits_for_a_fresh_panes_shell_before_validating),
    ("launch refuses a pane that never reaches its shell after the bounded wait", test_launch_refuses_a_pane_that_never_reaches_its_shell_after_the_bounded_wait),
    ("pane prep waits out a slow shell before sourcing the prep", test_pane_prep_waits_out_a_slow_shell),
    ("pane prep that never sees a prompt records launch_failed with its cause", test_pane_prep_dead_shell_records_launch_failed_with_cause),
    ("pane prep names an oh-my-zsh update prompt as the shell-not-ready cause", test_pane_prep_names_an_omz_update_prompt_as_the_shell_not_ready_cause),
    ("pane prep keeps the plain shell-not-ready cause when the pane read fails", test_pane_prep_keeps_the_plain_shell_not_ready_cause_when_the_pane_read_fails),
    ("pane run lines stay under MAX_CANON and the prep script is removed", test_pane_run_lines_stay_under_max_canon_and_script_is_removed),
    ("pane prep script write failure records launch_failed", test_pane_prep_script_write_failure_records_launch_failed),
    ("pane prep source line failure records launch_failed", test_pane_prep_source_line_failure_records_launch_failed),
    ("pane changed during prep records launch_failed", test_pane_changed_during_prep_records_launch_failed),
    ("pane prep cleanup failure never masks the prep failure", test_pane_prep_cleanup_failure_never_masks_the_prep_failure),
    ("settle exits an idle reviewer with a recorded verdict and closes its pane", test_settle_exits_an_idle_reviewer_with_a_verdict_and_closes_its_pane),
    ("settle exits an idle implementer whose attempt paused", test_settle_exits_an_idle_implementer_whose_attempt_paused),
    ("settle closes a pane whose named agent is gone while the list and pane still show claude", test_settle_closes_a_pane_whose_named_agent_is_gone_while_the_list_and_pane_still_show_claude),
    ("settle waits for a slowly exiting agent and closes its pane", test_settle_waits_for_a_slowly_exiting_agent_and_closes_its_pane),
    ("sweep waits for a slowly exiting agent and closes its pane", test_sweep_waits_for_a_slowly_exiting_agent_and_closes_its_pane),
    ("settle exits an idle ship worker once its report exists", test_settle_exits_an_idle_ship_worker_once_its_report_exists),
    ("settle leaves a ship worker without a report", test_settle_leaves_a_ship_worker_without_a_report),
    ("settle exits an idle ship agent once its handoff is recorded", test_settle_exits_an_idle_ship_agent_once_its_handoff_is_recorded),
    ("settle leaves a ship agent without a handoff", test_settle_leaves_a_ship_agent_without_a_handoff),
    ("settle keeps a handoff it read even if the file is then deleted", test_settle_keeps_a_handoff_it_read_even_if_the_file_is_then_deleted),
    ("sweep settles review and ship rows", test_sweep_settles_review_and_ship_rows),
    ("sweep keeps a ship pane a repair row also used", test_sweep_keeps_a_ship_pane_a_repair_row_also_used),
    ("sweep settles every row and keeps the root", test_sweep_settles_every_row_and_keeps_the_root),
    ("sweep rerun finishes after a failed pane close", test_sweep_rerun_finishes_after_a_failed_pane_close),
    ("sweep closes a terminal task's last-round panes", test_sweep_closes_a_terminal_task_last_round_panes),
    ("settle keeps a pane when process-info reports no foreground processes", test_settle_keeps_a_pane_when_process_info_reports_no_foreground_processes),
    ("settle keeps a pane when a non-shell process is foregrounded", test_settle_keeps_a_pane_when_a_non_shell_process_is_foregrounded),
    ("settle keeps a two-pane workspace when the agent stays live after exit", test_settle_keeps_a_two_pane_workspace_when_the_agent_stays_live_after_exit),
    ("settle poll stops at its wall-clock budget", test_settle_poll_stops_at_its_wall_clock_budget),
    ("settle keeps a pane when the agent reappears after exit reports exited", test_settle_keeps_a_pane_when_the_agent_reappears_after_exit_reports_exited),
    ("settle closes a pane when exit reports agent_not_running", test_settle_closes_a_pane_when_exit_reports_agent_not_running),
    ("settle closes a pane when exit reports agent_not_found", test_settle_closes_a_pane_when_exit_reports_agent_not_found),
    ("settle keeps a pane when agent_not_running but the agent stays listed", test_settle_keeps_a_pane_when_agent_not_running_but_the_agent_stays_listed),
    ("settle never sends keys when agent_not_found but the agent stays listed", test_settle_never_sends_keys_when_agent_not_found_but_the_agent_stays_listed),
    ("settle keeps the last pane on a duplicated pane entry", test_settle_keeps_the_last_pane_on_a_duplicated_pane_entry),
    ("settle after workspace close reports absent", test_settle_after_workspace_close_reports_absent),
    ("settle closes a gate-only root pane", test_settle_closes_a_gate_only_root_pane),
    ("settle closes a gate-only workspace with workspace close", test_settle_closes_a_gate_only_workspace_with_workspace_close),
    ("settle keeps a gate-only workspace with a foreign checkout", test_settle_keeps_a_gate_only_workspace_with_a_foreign_checkout),
    ("settle keeps a pane when the agent list has a null member", test_settle_keeps_a_pane_when_the_agent_list_has_a_null_member),
    ("settle keeps a pane when an agent member lacks a pane id", test_settle_keeps_a_pane_when_an_agent_member_lacks_a_pane_id),
    ("settle closes a pane beside an unnamed agent in another workspace", test_settle_closes_a_pane_beside_an_unnamed_agent_in_another_workspace),
    ("settle keeps a pane when the root pane vanishes before close", test_settle_keeps_a_pane_when_the_root_pane_vanishes_before_close),
    ("settle keeps a pane when an occupant appears before close", test_settle_keeps_a_pane_when_an_occupant_appears_before_close),
    ("settle keeps a pane when a malformed agent member appears before close", test_settle_keeps_a_pane_when_a_malformed_agent_member_appears_before_close),
    ("settle closes a superseded repair pane whose agent is gone", test_settle_closes_a_superseded_repair_pane_whose_agent_is_gone),
    ("settle keeps a non-root pane settled only by review approval", test_settle_keeps_a_non_root_pane_settled_only_by_review_approval),
    ("settle keeps a review-approved pane after its agent exits", test_settle_keeps_a_review_approved_pane_after_its_agent_exits),
    ("settle closes a review-approved pane once superseded", test_settle_closes_a_review_approved_pane_once_superseded),
    ("settle keeps the root pane of a superseded implement row", test_settle_keeps_the_root_pane_of_a_superseded_implement_row),
    ("settle keeps the reopened root pane of a superseded repair row", test_settle_keeps_the_reopened_root_pane_of_a_superseded_repair_row),
    ("settle keeps a superseded repair pane with a busy foreground", test_settle_keeps_a_superseded_repair_pane_with_a_busy_foreground),
    ("settle keeps a superseded repair pane a later row claims", test_settle_keeps_a_superseded_repair_pane_a_later_row_claims),
    ("background exit menu regex rejects prose without the numbered option", test_background_exit_menu_regex_rejects_prose_without_the_numbered_option),
    ("settle refuses a busy agent without any mutation", test_settle_refuses_a_busy_agent_without_mutation),
    ("settle exits a plan agent and keeps its pane", test_settle_exits_a_plan_agent_and_keeps_its_pane),
    ("settle refuses an occupant it cannot prove is this attempt", test_settle_refuses_an_unproven_occupant),
    ("launch records the runtime process identity", test_launch_records_the_runtime_process_identity),
    ("settle exits an idle reviewer whose launch token expired", test_settle_exits_an_idle_reviewer_whose_launch_token_expired),
    ("settle refuses an absent token without launch proof", test_settle_refuses_an_absent_token_without_launch_proof),
    ("reprompt refuses a launch whose exit was requested", test_reprompt_refuses_a_row_whose_exit_was_requested),
    ("settle leaves an unsettled implementer untouched and answers the exit menu", test_settle_leaves_an_unsettled_implementer_untouched_and_answers_the_exit_menu),
    ("settle never sends keys when exit is blocked by an unrelated prompt", test_settle_never_sends_keys_when_exit_is_blocked_by_an_unrelated_prompt),
    ("settle never sends keys when exit delivery fails at the transport", test_settle_never_sends_keys_when_exit_delivery_fails_at_the_transport),
    ("settle never sends keys on a malformed exit reply", test_settle_never_sends_keys_on_a_malformed_exit_reply),
    ("settle targets send-keys by agent name, never a replacement occupant",
     test_settle_targets_send_keys_by_agent_name_never_a_replacement_occupant),
    ("settle never sends keys on an exit reply missing its id",
     test_settle_never_sends_keys_on_an_exit_reply_missing_its_id),
    ("settle never sends keys on a malformed exit success",
     test_settle_never_sends_keys_on_a_malformed_exit_success),
    ("settle treats a stalled reply at a nonzero exit as delivered",
     test_settle_treats_a_stalled_reply_at_a_nonzero_exit_as_delivered),
    ("settle sends keys immediately after the exit menu read",
     test_settle_sends_keys_immediately_after_the_exit_menu_read),
    ("settle sends keys on an id-bearing timeout reply with the menu showing",
     test_settle_sends_keys_on_an_id_bearing_timeout_reply_with_the_menu_showing),
    ("sweep closes a dead reviewer shell and never the last pane", test_sweep_closes_a_dead_reviewer_shell_and_never_the_last_pane),
    ("sweep keeps a pane a repair row also used", test_sweep_keeps_a_pane_a_repair_row_also_used),
    ("settle and sweep CLI subcommands reach the functions", test_settle_and_sweep_cli_subcommands_reach_the_functions),
    ("runtime resolution respects symlink parent traversal", test_runtime_resolution_preserves_filesystem_parent_semantics),
    ("runtime binding records selected executable before start", test_runtime_binding_precedes_start_and_records_selected_entry),
    ("missing or mismatched runtime blocks before launch", test_missing_or_mismatched_binary_refuses_before_start),
    ("runtime binding arms the gh shim after the runtime PATH", test_runtime_binding_arms_gh_shim_after_runtime_path),
    ("a pane whose gh is not the shim blocks before launch", test_unarmed_gh_refuses_before_start_and_records_the_failed_prep),
    ("real shells bypass stale runtime wrappers and hashes", test_runtime_binding_bypasses_aliases_functions_and_stale_hashes),
    ("personal pane launch disables the Atlassian plugin", test_launch_records_attempt_before_native_start),
    ("Claude writable launch adds the resolved todos target", test_claude_writable_launch_adds_resolved_todos_target),
    ("Claude launch skips the todos add-dir when read-only or absent", test_claude_launch_skips_todos_add_dir_when_read_only_or_absent),
    ("Claude launch skips a todos link outside the main todos", test_claude_launch_skips_todos_link_outside_main_todos),
    ("Claude launch appends main todos to route add_dirs", test_claude_launch_appends_main_todos_to_route_add_dirs),
    ("Claude reviewer pane launch passes strict MCP config", test_claude_reviewer_pane_launch_passes_strict_mcp_config),
    ("prompt content stays argv-literal and wait is a hint", test_prompt_is_literal_argv_and_wait_is_only_a_hint),
    ("Claude prompt receives its reserved attempt context", test_claude_prompt_receives_reserved_attempt_context_without_approval_wording),
    ("read-only Codex launch does not claim lifecycle writes", test_read_only_codex_launch_does_not_claim_lifecycle_writes),
    ("a ship launch names its agent after its launch id and points at ship.json", test_ship_launch_names_the_agent_its_launch_id_and_points_at_ship_json),
    ("ship launch refuses a pane a non-ship row used", test_ship_launch_refuses_a_pane_a_non_ship_row_used),
    ("ship launch accepts a pane only ship rows used", test_ship_launch_accepts_a_pane_only_ship_rows_used),
    ("a ship launch fits a long task id in the agent name limit", test_ship_launch_fits_a_long_task_id_in_the_agent_name_limit),
    ("ship launch id parses back to the brief agent", test_ship_launch_id_parses_back_to_the_brief_agent),
    ("a ship launch refuses a writable sandbox, a Codex runtime or an odd agent", test_ship_launch_refuses_a_writable_sandbox_a_codex_runtime_or_an_odd_agent),
    ("an unknown phase is refused with the supported list", test_unknown_phase_is_refused_with_the_supported_list),
    ("reprompt refuses a ship launch", test_reprompt_refuses_a_ship_launch),
    ("bound prompt carries the binding emitter and review fields", test_bound_prompt_carries_binding_emitter_and_review_fields),
    ("test_bound_review_prompt_names_the_row_pinned_base", test_bound_review_prompt_names_the_row_pinned_base),
    ("wrong pane worktree rejects before mutation", test_wrong_worktree_rejects_before_attempt_or_start),
    ("invalid task base SHA rejects before mutation", test_invalid_task_base_sha_rejects_before_attempt_or_start),
    ("task designated linked worktree rejects other checkout", test_task_designated_linked_worktree_rejects_other_checkout),
    ("explicit TODO binding must be ready online before dispatch", test_explicit_todo_binding_must_be_ready_online_before_dispatch),
    ("stale agent readiness cannot confirm current attempt", test_stale_agent_readiness_marks_launch_failed),
    ("fresh Codex hook review modal blocks before prompt", test_fresh_codex_hook_review_modal_blocks_before_prompt),
    ("stale hook review text does not block a fresh ready boundary", test_stale_hook_review_text_does_not_block_fresh_ready_boundary),
    ("current Codex hook review variants are narrowly recognized", test_current_codex_hook_review_variants_are_narrowly_recognized),
    ("failed native start never emits completion", test_start_failure_never_emits_completion),
    ("malformed Herdr JSON rejects before mutation", test_malformed_herdr_json_fails_before_attempt),
    ("prompt-wait timeout reconciles to launched when the agent is live", test_prompt_wait_timeout_reconciles_to_launched_when_agent_is_live),
    ("prompt-wait timeout on a dead agent still records launch_failed", test_prompt_wait_timeout_on_a_dead_agent_still_records_launch_failed),
    ("a blocked agent after a prompt failure is never called launched", test_blocked_agent_after_a_prompt_failure_is_never_called_launched),
    ("an agent_blocked refusal is never reconciled", test_agent_blocked_refusal_is_never_reconciled_even_if_agent_goes_working),
    ("agent_blocked at a nonzero exit is never reconciled", test_agent_blocked_at_a_nonzero_exit_is_never_reconciled),
    ("a done agent after a prompt failure reconciles to launched", test_done_agent_after_a_prompt_failure_reconciles_to_launched),
    ("late-ready records why the wait failed", test_late_ready_records_why_the_wait_failed),
    ("a failed re-poll surfaces the prompt error, not the poll's", test_failed_repoll_surfaces_the_prompt_error_not_the_polls),
    ("a clean prompt wait records prompt_wait accepted", test_clean_prompt_wait_records_accepted),
    ("presentation failure is reported after launch", test_presentation_failure_is_reported_after_successful_launch),
    ("launch requires a managed Herdr environment", test_launch_requires_managed_herdr_environment),
    ("native start timeout range fails before mutation", test_native_start_timeout_range_fails_before_mutation),
    ("target shell account environment is applied and verified", test_target_shell_account_environment_is_applied_and_verified),
    ("op-env prep runs only for a configured claude pane", test_op_env_prep_only_for_configured_claude_pane),
    ("target shell environment wait ignores command echo", test_target_shell_environment_wait_ignores_command_echo),
    ("launch pins explicit account selection metadata", test_launch_persists_explicit_account_selection_metadata),
    ("delayed metadata updates carry sequence and launch token", test_metadata_update_carries_sequence_and_launch_token),
    ("inspect matches only the latest strict attempt", test_inspect_rejects_stale_result_and_accepts_current_attempt),
    ("inspect rejects traversal and symlinked payload parent", test_inspect_rejects_traversal_and_symlinked_payload_parent),
    ("unvalidated native wake falls back to bounded watch", test_unvalidated_wake_uses_bounded_watch_fallback_only),
    ("dispatch entrypoint preserves its JSON CLI contract", test_dispatch_entrypoint_preserves_machine_readable_cli_contract),
    ("attempt record carries difficulty provenance", test_attempt_record_carries_difficulty_provenance),
    ("attempt record carries absent difficulty shape", test_attempt_record_carries_absent_difficulty_shape),
    ("tampered unconfirmed difficulty route rejects launch", test_tampered_unconfirmed_difficulty_route_rejects_launch),
    ("bound launch reserves before native start and writes no launcher row", test_bound_launch_reserves_before_native_start_and_writes_no_launcher_row),
    ("bound cross-scope fences refuse before start", test_bound_cross_scope_fences_refuse_before_start),
    ("bound start failure keeps the pane outstanding until re-dispatch", test_bound_start_failure_keeps_pane_outstanding_until_redispatch),
    ("bound prechecks refuse before any herdr call", test_bound_prechecks_refuse_before_any_herdr_call),
    ("inspect --binding reads the lead subtree", test_inspect_binding_reads_lead_subtree),
    ("fake herdr enforces the recorded ttl rule", test_fake_herdr_enforces_recorded_ttl_rule),
    ("launch presentation passes the recorded ttl rule", test_launch_presentation_passes_recorded_ttl_rule),
    ("state token covers every status row", test_state_token_covers_every_status_row),
    ("label rendering pins titles and the 25 char bound", test_label_rendering_pins_titles_and_bound),
    ("workspace label marks only owner waits", test_label_marks_only_owner_waits),
    ("label target falls back to the launched plan or implement row", test_label_target_fallback),
    ("workspace label applies once then reports unchanged", test_apply_label_applies_once_then_unchanged),
    ("workspace label refuses a checkout-path mismatch", test_apply_label_refuses_checkout_mismatch),
    ("workspace label failures never raise", test_apply_label_failures_never_raise),
    ("herdr timeout floor lets a slow herdr call finish", test_timeout_floor_lets_slow_herdr_call_finish),
    ("herdr call that hangs past the timeout floor still fails", test_timeout_floor_still_fails_a_hang_past_it),
    ("invalid herdr timeout floor keeps the given timeout", test_invalid_timeout_floor_keeps_given_timeout),
    ("present-task prints a label without herdr", test_present_task_prints_label_without_herdr),
    ("present-task --apply renames under the fence", test_present_task_apply_renames_under_fence),
    ("present-task --apply refuses a stale fence before herdr", test_present_task_apply_refuses_stale_fence),
    ("present-task --all exit and stop rules", test_present_all_exit_and_stop_rules),
    ("present-task --all labels live tasks after terminal ones", test_present_all_orders_terminal_first),
    ("write-task --present relabels from the written record", test_write_task_present_relabels),
    ("write-task without --present makes no herdr call", test_write_task_without_present_no_herdr),
    ("write-task --present failure keeps exit 0 and the record", test_write_task_present_failure_keeps_write),
    ("write-task --present refuses --binding", test_write_task_present_refuses_binding),
    ("launch relabels the task workspace", test_launch_relabels_task_workspace),
    ("launch label rename failure keeps the launch", test_launch_label_failure_keeps_launch),
    ("launch label stale fence keeps the launch", test_launch_label_stale_fence_keeps_launch),
    ("bound launch skips the label", test_bound_launch_skips_label),
    ("ship settle relabels merge-ready", test_ship_settle_relabels_merge_ready),
    ("settle label failure keeps the settle result", test_settle_label_failure_keeps_result),
    ("accept-review records reviewed and settles both rows", test_accept_review_records_reviewed_and_settles_both_rows),
    ("accept-review refuses unconfirmed evidence and writes nothing", test_accept_review_refuses_unconfirmed_evidence_and_writes_nothing),
    ("accept-review replays lessons and settle on a reviewed task", test_accept_review_replays_lessons_and_settle_on_a_reviewed_task),
    ("advance pins the contract and launches implement in the plan pane", test_advance_pins_the_contract_and_launches_implement_in_the_plan_pane),
    ("advance refuses a dirty worktree and writes nothing", test_advance_refuses_a_dirty_worktree_and_writes_nothing),
    ("advance refuses a contract that differs from the pin", test_advance_refuses_a_contract_that_differs_from_the_pin),
    ("advance refuses a plan attempt followed by an implement row", test_advance_refuses_a_plan_attempt_followed_by_an_implement_row),
    ("advance stops at render-brief with the record written", test_advance_stops_at_render_brief_with_the_record_written),
    ("advance reports a failed record write as incomplete", test_advance_reports_a_failed_record_write_as_incomplete),
    ("dispatch-gate review launches read-only and records the pin", test_dispatch_gate_review_launches_read_only_and_records_the_pin),
    ("dispatch-gate review refuses a dirty worktree before any herdr call", test_dispatch_gate_review_refuses_a_dirty_worktree_before_any_herdr_call),
    ("dispatch-gate review refuses a head not ahead of base", test_dispatch_gate_review_refuses_a_head_not_ahead_of_base),
    ("dispatch-gate review refuses a stale pin before launching", test_dispatch_gate_review_refuses_a_stale_pin_before_launching),
    ("dispatch-gate review refuses when should-dispatch-review refuses", test_dispatch_gate_review_refuses_when_should_dispatch_review_refuses),
    ("dispatch-gate review refuses a route that is not ready", test_dispatch_gate_review_refuses_a_route_that_is_not_ready),
    ("dispatch-gate review stops at sweep while a reviewer is live", test_dispatch_gate_review_stops_at_sweep_while_a_reviewer_is_live),
    ("dispatch-gate review: a launch failure writes nothing and a re-run dispatches", test_dispatch_gate_review_launch_failure_writes_nothing_and_a_rerun_dispatches),
    ("dispatch-gate review names the Jira writeback for a Jira task", test_dispatch_gate_review_names_the_jira_writeback_for_a_jira_task),
    ("dispatch-gate ship: a first launch pins ship_launch_id", test_dispatch_gate_ship_first_launch_pins_ship_launch_id),
    ("dispatch-gate ship: a stopped run writes ship_relaunch_head before the launch", test_dispatch_gate_ship_stopped_run_writes_the_budget_before_launch),
    ("dispatch-gate ship: a non-APPROVE handoff forces tier full", test_dispatch_gate_ship_forces_full_after_a_non_approve_handoff),
    ("dispatch-gate ship: only the pinned handoff counts", test_dispatch_gate_ship_reads_only_the_pinned_handoff),
    ("dispatch-gate ship: the pinned handoff is read once", test_dispatch_gate_ship_reads_the_pinned_handoff_once),
    ("dispatch-gate ship: a spent relaunch budget refuses", test_dispatch_gate_ship_stopped_run_with_the_budget_spent_refuses),
    ("dispatch-gate ship: a stopped run refuses a delta tier", test_dispatch_gate_ship_stopped_run_refuses_a_delta_tier),
    ("dispatch-gate ship: a recorded handoff spends no budget", test_dispatch_gate_ship_after_a_recorded_handoff_spends_no_budget),
    ("dispatch-gate ship refuses a task that is not reviewed", test_dispatch_gate_ship_refuses_a_task_that_is_not_reviewed),
    ("accept-light records the task and settles the implementer; promoted exits 3", test_accept_light_records_the_task_and_settles_the_implementer_promoted_exits_3),
    ("dispatch-gate ship refuses a light task whose acceptance no longer holds", test_dispatch_gate_ship_refuses_a_light_task_whose_acceptance_no_longer_holds),
    ("dispatch-gate ship refuses a working pinned agent", test_dispatch_gate_ship_refuses_a_working_pinned_agent),
    ("dispatch-gate ship refuses an unknown pinned agent state", test_dispatch_gate_ship_refuses_when_herdr_cannot_say_the_pinned_agent_state),
    ("dispatch-gate ship: a render failure leaves ship_relaunch_head unchanged", test_dispatch_gate_ship_render_failure_leaves_the_budget_unspent),
    ("dispatch-gate passes the owner override to the ship brief and refuses it for review", test_dispatch_gate_passes_the_owner_override_to_the_ship_brief_and_refuses_it_for_review),
    ("dispatch-gate CLI reaches the function", test_dispatch_gate_cli_reaches_the_function),
    ("dispatch-gate review: --infra-rerun resets a deadline stop and records the budget in one write", test_dispatch_gate_review_infra_rerun_resets_a_deadline_stop_in_one_write),
    ("dispatch-gate review: a third infrastructure re-run at one head refuses and names --owner-approved", test_dispatch_gate_review_third_infra_rerun_refuses_before_any_herdr_call),
    ("dispatch-gate ship: a third infrastructure re-run at one head refuses and names --owner-approved", test_dispatch_gate_ship_third_infra_rerun_refuses_and_writes_nothing),
    ("dispatch-gate: a spent budget refuses an unflagged dispatch until --owner-approved", test_dispatch_gate_a_spent_budget_refuses_an_unflagged_dispatch_until_owner_approved),
    ("dispatch-gate: a new head or the other phase starts a fresh re-run budget", test_dispatch_gate_a_new_head_or_the_other_phase_starts_a_fresh_re_run_budget),
    ("dispatch-gate ship: --infra-rerun relaunches a pinned INCOMPLETE gate at tier full", test_dispatch_gate_ship_infra_rerun_relaunches_a_pinned_incomplete_gate_at_tier_full),
    ("dispatch-gate ship: a live unpinned ship row refuses a relaunch", test_dispatch_gate_ship_a_live_unpinned_ship_row_refuses_a_relaunch),
    ("dispatch-gate ship: a stopped-run relaunch writes ship_relaunch_head and infra_reruns in one write", test_dispatch_gate_ship_a_stopped_run_relaunch_writes_both_fields_in_one_write),
    ("dispatch-gate review: --infra-rerun refuses a task that is not a deadline stop", test_dispatch_gate_review_infra_rerun_refuses_a_task_that_is_not_a_deadline_stop),
    ("dispatch-gate ship: --owner-approved relaunches a stopped run past a spent relaunch budget", test_dispatch_gate_ship_owner_approved_relaunches_a_stopped_run_past_a_spent_budget),
    ("archive-task closes an emptied merged workspace, then archives", test_archive_task_closes_an_emptied_merged_workspace_then_archives),
    ("archive-task refuses worktree-present and closes nothing", test_archive_task_refuses_worktree_present_and_closes_nothing),
    ("archive-task keeps a workspace with a live agent and names it", test_archive_task_keeps_a_workspace_with_a_live_agent_and_names_it),
    ("archive-task keeps a workspace whose pane runs a non-shell process", test_archive_task_keeps_a_workspace_whose_pane_runs_a_non_shell_process),
    ("archive-task keeps a workspace on another worktree", test_archive_task_keeps_a_workspace_on_another_worktree),
    ("archive-task closes nothing for an abandoned or failed task", test_archive_task_closes_nothing_for_an_abandoned_or_failed_task),
    ("archive-task closes nothing on a stale fence", test_archive_task_closes_nothing_on_a_stale_fence),
    ("archive-task reports a lost close reply, then archives on rerun", test_archive_task_reports_a_lost_close_reply_then_archives_on_rerun),
    ("archive-task closes what it can, names the kept workspace, then finishes on rerun", test_archive_task_closes_what_it_can_names_the_kept_workspace_then_finishes_on_rerun),
    ("bound reprompt reaches a lead-launched worker and records in the lead subtree", test_bound_reprompt_reaches_a_lead_launched_worker_and_records_in_lead_subtree),
    ("bound reprompt refuses unbound and cross-scope callers with the binding reason", test_bound_reprompt_refuses_unbound_and_cross_scope_callers_with_the_binding_reason),
    ("bound reprompt refuses a non-final bound row", test_bound_reprompt_refuses_a_non_final_bound_row),
    ("bound reprompt keeps a settled pane outstanding until a newer settlement", test_bound_reprompt_keeps_a_settled_pane_outstanding_until_a_newer_settlement),
    ("bound reprompt refuses to stack on an unresolved entry", test_bound_reprompt_refuses_to_stack_on_an_unresolved_entry),
    ("bound reprompt readiness failure writes no entry", test_bound_reprompt_readiness_failure_writes_no_entry),
    ("bound reprompt provable rejection marks the entry failed", test_bound_reprompt_provable_rejection_marks_the_entry_failed),
    ("bound reprompt reports delivered-unrecorded when the outcome write is refused", test_bound_reprompt_reports_delivered_unrecorded_when_the_outcome_write_is_refused),
    ("bound reprompt marks a committed reservation failed when its acknowledgment is lost", test_bound_reprompt_marks_a_committed_reservation_failed_when_its_acknowledgment_is_lost),
    ("bound reprompt reports reprompted when a committed delivered outcome loses its acknowledgment", test_bound_reprompt_reports_reprompted_when_a_committed_delivered_outcome_loses_its_acknowledgment),
    ("bound reprompt refuses a reservation whose readiness probe went stale", test_bound_reprompt_refuses_a_reservation_whose_readiness_probe_went_stale),
    ("close-idle closes a parked reviewed workspace and records it", test_close_idle_closes_a_parked_reviewed_workspace_and_records_it),
    ("close-idle keeps a workspace with a live agent", test_close_idle_keeps_a_workspace_with_a_live_agent),
    ("close-idle keeps a workspace with a malformed pane row", test_close_idle_keeps_a_workspace_with_a_malformed_pane_row),
    ("close-idle keeps a workspace whose agent the pane list misses", test_close_idle_keeps_a_workspace_whose_agent_the_pane_list_misses),
    ("close-idle refuses a task that is not parked", test_close_idle_refuses_a_task_that_is_not_parked),
    ("close-idle reports already-closed for a recorded closed workspace", test_close_idle_reports_already_closed_for_a_recorded_closed_workspace),
    ("reopen reports open for a listed task workspace", test_reopen_reports_open_for_a_listed_task_workspace),
    ("reopen opens the task worktree and refreshes workspace_id", test_reopen_opens_the_task_worktree_and_refreshes_workspace_id),
    ("reopen adopts a listed workspace on the task worktree without opening", test_reopen_adopts_a_listed_workspace_on_the_task_worktree_without_opening),
    ("reopen refuses a workspace whose index names another task", test_reopen_refuses_a_workspace_whose_index_names_another_task),
    ("reopen refuses a missing worktree", test_reopen_refuses_a_missing_worktree),
    ("launch refuses a closed task workspace", test_launch_refuses_a_closed_task_workspace),
    ("repair launch after reopen uses the reopened workspace", test_repair_launch_after_reopen_uses_the_reopened_workspace),
    ("review gate reopens a closed task workspace before splitting", test_review_gate_reopens_a_closed_task_workspace_before_splitting),
    ("ship gate reopens a closed task workspace before splitting", test_ship_gate_reopens_a_closed_task_workspace_before_splitting),
    ("ship gate relaunch keeps the reopened workspace_id", test_ship_gate_relaunch_keeps_the_reopened_workspace_id),
    ("reopen refuses a recorded root pane that is gone", test_reopen_refuses_a_recorded_root_pane_that_is_gone),
    ("close-idle closes a workspace holding an orphan idle gate pane", test_close_idle_closes_a_workspace_holding_an_orphan_idle_gate_pane),
    ("review gate retry after reopen sees the live reviewer in the reopened workspace", test_review_gate_retry_after_reopen_sees_the_live_reviewer_in_the_reopened_workspace),
    ("close-idle keeps a workspace whose pane list is empty", test_close_idle_keeps_a_workspace_whose_pane_list_is_empty),
    ("close-idle keeps a workspace whose only pane rows belong elsewhere", test_close_idle_keeps_a_workspace_whose_only_pane_rows_belong_elsewhere),
    ("close-idle keeps a workspace with an agent row missing its workspace id", test_close_idle_keeps_a_workspace_with_an_agent_row_missing_its_workspace_id),
    ("launch refuses implement while the latest review is live without a verdict", test_launch_refuses_implement_while_the_latest_review_is_live_without_a_verdict),
    ("launch refuses every superseding phase while the latest review is live without a verdict", test_launch_refuses_every_superseding_phase_while_the_latest_review_is_live_without_a_verdict),
    ("launch proceeds for implement once the latest review has a verdict", test_launch_proceeds_for_implement_once_the_latest_review_has_a_verdict),
    ("launch proceeds for implement when the live review launch is retired", test_launch_proceeds_for_implement_when_the_live_review_launch_is_retired),
    ("launch proceeds for implement when the reviewer agent is gone", test_launch_proceeds_for_implement_when_the_reviewer_agent_is_gone),
    ("launch refuses implement when herdr agent liveness is unreadable", test_launch_refuses_implement_when_herdr_agent_liveness_is_unreadable),
    ("launch refuses implement when the agent list has a malformed member", test_launch_refuses_implement_when_the_agent_list_has_a_malformed_member),
    ("launch refuses implement when the review record is unreadable", test_launch_refuses_implement_when_the_review_record_is_unreadable),
    ("launch proceeds for a retired review whose review record is unreadable", test_launch_proceeds_for_a_retired_review_whose_review_record_is_unreadable),
    ("launch proceeds for implement when a later row already superseded the review", test_launch_proceeds_for_implement_when_a_later_row_already_superseded_the_review),
    ("launch proceeds for a review relaunch while the prior review is live", test_launch_proceeds_for_a_review_relaunch_while_the_prior_review_is_live),
    ("bound launch refuses implement while the lead review is live without a verdict", test_bound_launch_refuses_implement_while_the_lead_review_is_live_without_a_verdict),
    ("bound launch names record removal when the lead review record is unreadable", test_bound_launch_names_record_removal_when_the_lead_review_record_is_unreadable),
    ("bound launch names list repair when herdr agent liveness is unreadable", test_bound_launch_names_list_repair_when_herdr_agent_liveness_is_unreadable),
    ("launch refuses a plan relaunch when the old launch's completed or paused done record lands before the reserve",
     test_launch_refuses_plan_relaunch_over_late_done_record),
    ("launch refuses a repair relaunch when the dead repair's done record lands before the reserve",
     test_launch_refuses_repair_relaunch_over_late_done_record),
    ("launch refuses a relaunch whose late done record lands at the task read or under the reserve's owner lock",
     test_launch_refuses_late_done_at_read_or_under_lock),
    ("launch proceeds when the done record predates its read, cannot be read or parsed, names a superseded launch, or a review trails it",
     test_launch_proceeds_over_prior_or_superseded_done_record),
    ("a failed pane prep reserves no row over a late done record",
     test_failed_pane_prep_reserves_no_row_over_late_done),
    ("row agent: a pane-addressed row matches by pane id without a herdr name",
     test_row_agent_a_pane_addressed_row_matches_by_pane_id_without_a_herdr_name),
    ("outgoing state: ready only for an idle claude with the recorded pid and start",
     test_outgoing_state_ready_only_for_an_idle_claude_with_the_recorded_pid_and_start),
    ("outgoing state: refuses the own pane, a lease-holder pid, a pid mismatch and a start mismatch",
     test_outgoing_state_refuses_the_own_pane_a_lease_holder_pid_a_pid_mismatch_and_a_start_mismatch),
    ("outgoing state: reports gone, no-agent, unknown inspection and a working agent",
     test_outgoing_state_reports_gone_no_agent_unknown_inspection_and_a_working_agent),
    ("close shell pane: busy, gone and changed keep the pane; only a fresh idle shell closes",
     test_close_shell_pane_busy_gone_and_changed_keep_the_pane_only_a_fresh_idle_shell_closes),
    ("outgoing helpers: a herdr error returns error and never raises",
     test_outgoing_helpers_a_herdr_error_returns_error_and_never_raises),
    ("close outgoing: no menu keys after the lease or the process identity changes",
     test_close_outgoing_no_menu_keys_after_the_lease_or_the_process_identity_changes),
    ("close outgoing: no pane close after the lease changes during the idle wait",
     test_close_outgoing_no_pane_close_after_the_lease_changes_during_the_idle_wait),
    ("close outgoing: a background-work exit menu keeps the pane open, sends esc and never exit anyway",
     test_close_outgoing_a_background_work_exit_menu_keeps_the_pane_open_sends_esc_and_never_exit_anyway),
    ("close outgoing: a surviving background-work menu is dismissed before any /exit",
     test_close_outgoing_a_surviving_background_work_menu_is_dismissed_before_any_exit),
    ("close-outgoing sends no /exit when work starts during the owner lock wait",
     test_close_outgoing_no_exit_when_work_starts_during_the_owner_lock_wait),
    ("close-outgoing sends no /exit when the pane process changes during the exiting append",
     test_close_outgoing_no_exit_when_the_pane_process_changes_during_the_exiting_append),
    ("close_shell_pane reprobes after authority waits on the owner lock",
     test_close_shell_pane_reprobes_after_authority_waits_on_the_owner_lock),
    ("close_shell_pane stops on a stale fence before any close",
     test_close_shell_pane_stops_on_a_stale_fence_before_any_close),
    ("leftovers: a detached stopped grandchild that ignores SIGTERM is killed; other-pane, prefix-pane, unmarked and quoted-marker processes survive",
     test_leftovers_a_detached_stopped_grandchild_that_ignores_sigterm_is_killed_and_unrelated_survive),
    ("leftovers: a kept root and its descendants survive while marked processes outside it stop",
     test_leftovers_a_kept_root_and_its_descendants_survive_while_marked_processes_outside_it_stop),
    ("leftovers: the caller's own pane, a herdr process and another pane's process under it are never signalled",
     test_leftovers_the_callers_own_pane_a_herdr_process_and_another_panes_process_are_never_signalled),
    ("leftovers: an unmarked child that ignores SIGTERM is killed after its marked parent dies",
     test_leftovers_an_unmarked_child_that_ignores_sigterm_is_killed_after_its_marked_parent_dies),
    ("leftovers: settle that closes a pane stops its orphan and reports pid and command",
     test_leftovers_settle_that_closes_a_pane_stops_its_orphan_and_reports_pid_and_command),
    ("leftovers: settle that keeps an idle agent-free pane stops its orphan and leaves the pane open",
     test_leftovers_settle_that_keeps_an_idle_agent_free_pane_stops_its_orphan_and_leaves_the_pane_open),
    ("leftovers: sweep reports stopped processes on each row",
     test_leftovers_sweep_reports_stopped_processes_on_each_row),
    ("leftovers: settle keeps the orphan of a kept-occupied pane",
     test_leftovers_settle_keeps_the_orphan_of_a_kept_occupied_pane),
    ("leftovers: a failed process table read reports leftover_scan failed and settle still settles",
     test_leftovers_a_failed_process_table_read_reports_leftover_scan_failed_and_settle_still_settles),
    ("leftovers: a refused signal reports the target under still_running",
     test_leftovers_a_refused_signal_reports_the_target_under_still_running),
    ("leftovers: a failed escalation read after the marked parent died reports the unmarked child under still_running",
     test_leftovers_a_failed_escalation_read_after_the_marked_parent_died_reports_the_unmarked_child_under_still_running),
    ("leftovers: a marked process started after the cutoff is never selected",
     test_leftovers_a_marked_process_started_after_the_cutoff_is_never_selected),
    ("leftovers: settle leaves a kept pane's orphan alone when the row's agent was already gone",
     test_leftovers_settle_leaves_a_kept_panes_orphan_alone_when_the_rows_agent_was_already_gone),
    ("leftovers: a process with an unreadable environment is skipped, never killed",
     test_leftovers_a_process_with_an_unreadable_environment_is_skipped_never_killed),
    ("leftovers: a pid whose start time changed since selection is not signalled",
     test_leftovers_a_pid_whose_start_time_changed_since_selection_is_not_signalled),
    ("leftovers: a SIGTERM survivor that re-execs still gets SIGKILL and is reported truthfully",
     test_leftovers_a_sigterm_survivor_that_re_execs_still_gets_sigkill_and_is_reported_truthfully),
    ("leftovers: a process detached from the pane session is skipped, never killed",
     test_leftovers_a_process_detached_from_the_pane_session_is_skipped_never_killed),
    ("leftovers: a dead-leader session orphan is stopped when a kept root is in another session",
     test_leftovers_a_dead_leader_session_orphan_is_stopped_when_a_kept_root_is_in_another_session),
):
    check(name, test)

print(f"\n{PASS} passed, {FAIL} failed")
raise SystemExit(FAIL != 0)
PY
