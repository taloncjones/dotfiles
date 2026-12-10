#!/usr/bin/env python3
"""UserPromptSubmit and PostToolUse AskUserQuestion hook: store each owner message
the director receives, word for word, through the core's capture-message verb.

Runs only in a herdr pane (HERDR_ENV=1) and never for a subagent (payload has
agent_id). The core decides whether this session holds the director lease; any
other session exits 3 and the hook prints nothing. Always exits 0 and never blocks.
"""

import json
import os
import subprocess
import sys
from pathlib import Path

CORE = Path(__file__).resolve().parent / "herdr_orch_core.py"
TIMEOUT_SECS = 5
INFO = ("[INFO] herdr memory: owner message {mid} stored; this turn, record it with "
        "note-request --message {mid}, note-decision --message {mid}, or ack-message --id {mid}")
WARNING = ("[WARNING] herdr memory: owner message may not be stored ({reason}); record any "
           "request in it by hand this turn and check memory messages --unacked")


def emit(event, text):
    print(json.dumps({"hookSpecificOutput": {"hookEventName": event, "additionalContext": text}}))


def answer_text(payload):
    """One `Q: <question> A: <answer>` line per answered question, or ""."""
    response = payload.get("tool_response")
    answers = response.get("answers") if isinstance(response, dict) else None
    if not isinstance(answers, dict):
        return ""
    lines = [f"Q: {q} A: {a}" for q, a in answers.items() if isinstance(q, str) and isinstance(a, str)]
    return "\n".join(lines)


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except (OSError, ValueError):
        return 0
    if not isinstance(payload, dict) or os.environ.get("HERDR_ENV") != "1" or "agent_id" in payload:
        return 0
    event = payload.get("hook_event_name")
    if event == "UserPromptSubmit":
        text, source = payload.get("prompt"), "chat"
    elif event == "PostToolUse" and payload.get("tool_name") == "AskUserQuestion":
        text, source = answer_text(payload), "answer"
    else:
        return 0
    session, cwd = payload.get("session_id"), payload.get("cwd")
    if not (isinstance(text, str) and text.strip() and isinstance(session, str) and session
            and isinstance(cwd, str) and cwd):
        return 0
    cmd = [sys.executable, str(CORE), "capture-message", "--repo-path", cwd, "--session", session,
           "--source", source, "--transcript", str(payload.get("transcript_path") or "")]
    try:
        result = subprocess.run(cmd, input=text, capture_output=True, text=True,
                                timeout=TIMEOUT_SECS, check=False)
    except subprocess.TimeoutExpired:
        emit(event, WARNING.format(reason="timeout"))
        return 0
    except (OSError, subprocess.SubprocessError) as exc:
        emit(event, WARNING.format(reason=type(exc).__name__))
        return 0
    if result.returncode == 3:
        return 0
    stored = result.stdout.strip()
    if result.returncode == 0 and stored.startswith("message: "):
        emit(event, INFO.format(mid=stored[len("message: "):].strip()))
        return 0
    reason = (result.stdout.strip() or result.stderr.strip() or f"exit {result.returncode}")
    emit(event, WARNING.format(reason=reason.splitlines()[0][:120]))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # noqa: BLE001 -- the hook must never block a prompt
        sys.exit(0)
