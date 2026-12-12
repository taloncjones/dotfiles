#!/usr/bin/env python3
"""Tool allowlist for a `ceo` session (contract: herdr-orchestration references/ceo.md).

PreToolUse (or a payload with no event) decides on the tool call alone, so
inherited allow rules, the permission mode and owner approvals cannot admit
another tool. A tracker (Jira, Confluence, Slack) write needs an owner-approved
draft in the pr_post_guard store. PostToolUse AskUserQuestion approves or skips
that draft; UserPromptSubmit keeps the pid-to-session map current.
Exit 0 admits the call; exit 2 refuses it (fail closed on any bad payload).
"""
import argparse
import hashlib
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

SLUG = r"[a-z0-9][a-z0-9-]*"
TASK = r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}"
ASK = r"[0-9a-f]{12}"
PATH_CHARS = r"[A-Za-z0-9._/-]+"
READ_TOOLS = frozenset({"Read", "Glob", "Grep", "ToolSearch"})
SKILLS = frozenset({"reconcile", "weekly"})
TRACKER_WORDS = ("atlassian", "jira", "confluence", "slack")
READ_PREFIXES = ("get", "search", "list", "fetch", "lookup", "read", "find")
READ_NAMES = frozenset({"atlassianuserinfo", "authenticate", "complete_authentication"})
RELAY_MAX = 500


def pr_post_guard():
    import pr_post_guard as module
    return module


def tracker_tool(name):
    """-> (server, tool) for an mcp__ tool name, else None."""
    parts = name.split("__", 2)
    if len(parts) == 3 and parts[0] == "mcp" and parts[1] and parts[2]:
        return parts[1], parts[2]
    return None


def is_tracker_server(server) -> bool:
    return any(word in server.lower() for word in TRACKER_WORDS)


def is_read_tool(tool) -> bool:
    lowered = tool.lower()
    if lowered.startswith("slack_"):
        lowered = lowered[len("slack_"):]
    return lowered in READ_NAMES or lowered.startswith(READ_PREFIXES)


def full_digest(name, tool_input) -> str:
    blob = json.dumps({"tool": name, "input": tool_input}, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode("utf-8")).hexdigest()


def draft_digest(name, tool_input) -> str:
    return full_digest(name, tool_input)[:8]


def spend_matching(ppg, directory, sid, digest, shown, full) -> bool:
    """Spend the approved draft only when its stored text and full hash match this call.

    The 8-hex label can collide, so the label alone never proves the owner saw this call.
    """
    record = ppg.read_json(ppg.draft_path(directory, sid, digest, "approved"))
    if not isinstance(record, dict) or record.get("text") != shown or record.get("argv") != [full]:
        return False
    return ppg.spend_draft(directory, sid, digest)


def shown_text(name, tool_input) -> str:
    lines = [f"tool: {name}"]
    if isinstance(tool_input, dict):
        for key in sorted(tool_input):
            value = tool_input[key]
            if not isinstance(value, str):
                value = json.dumps(value, sort_keys=True, separators=(",", ":"))
            lines.append(f"{key}: {value}")
    return "\n".join(lines)


def tracker_write(payload, name, tool_input):
    """R2 post gate: -> None to admit, else the refusal message."""
    ppg = pr_post_guard()
    sid = payload.get("session_id")
    if not isinstance(sid, str) or not ppg.SID_RE.fullmatch(sid):
        return f"[X] ceo guard: {name} needs a session id for its post draft; call refused"
    directory = ppg.gate_dir()
    full = full_digest(name, tool_input)
    digest = full[:8]
    text = shown_text(name, tool_input)
    if ppg.draft_path(directory, sid, digest, "approved").exists():
        if spend_matching(ppg, directory, sid, digest, text, full):
            return None
        return (f"[X] ceo guard: draft {digest} was approved for a different call or already used; "
                "it stays unspent. Ask the owner about this call as a new draft")
    if len(text) > ppg.SHOWN_LIMIT:
        return (f"[X] ceo guard: the text of {name} is over {ppg.SHOWN_LIMIT} characters, "
                "so the owner cannot approve it here; print the draft for the owner to post")
    ppg.register_draft(directory, sid, digest, [full], text, time.time())
    lines = [f"[X] ceo guard: {name} posts to a tracker and needs the owner's go first.",
             f"draft {digest}", text]
    if ppg.draft_path(directory, sid, digest, "spent").exists():
        lines.append(f"[WARNING] draft {digest} already ran once; read the target first: a duplicate is possible")
    lines.append(
        "Ask the owner with AskUserQuestion: put the text above in the question body, "
        f"one option `Post <what> (draft {digest})` and one option `Skip (skip draft {digest})`. "
        "Then retry the identical call.")
    return "\n".join(lines)


def bind_session(payload, command=""):
    """Point this Claude process's pid map at the payload session; -> refusal or None."""
    ppg = pr_post_guard()
    verb = "ceo-scope" if " ceo-scope " in command else "ceo-relay"
    sid = payload.get("session_id")
    if not isinstance(sid, str) or not ppg.SID_RE.fullmatch(sid):
        return f"[X] ceo guard: {verb} needs a session id; call refused"
    try:
        directory = ppg.gate_dir()
        ppg.write_atomic(directory / f"pid-{os.getppid()}.sid", sid)
    except OSError:
        return f"[X] ceo guard: could not bind the session for {verb}; call refused"
    return None


def safe_path(path, folder) -> bool:
    if not folder or not re.fullmatch(re.escape(folder) + "/" + PATH_CHARS, path):
        return False
    return ".." not in path.split("/")


def heredoc_body(command, prefix_pattern, delimiter):
    """-> (prefix match, body lines) for `<prefix> <<'DELIM'` plus lines plus DELIM, else None."""
    head, sep, rest = command.partition("\n")
    match = re.fullmatch(prefix_pattern + re.escape(f" <<'{delimiter}'"), head)
    if not match or not sep:
        return None
    lines = rest.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    if not lines or lines[-1] != delimiter:
        return None
    body = lines[:-1]
    if not body or delimiter in body or any("\x00" in line for line in body):
        return None
    return match, body


def bash_form(command, core, folder):
    """-> the matched form number (1-8) or None."""
    if not isinstance(command, str):
        return None
    base = "python3 " + core
    root = os.path.dirname(os.path.dirname(core))
    if re.fullmatch(re.escape(base) + r" (fleet-status|fleet-status --json)", command):
        return 1
    if re.fullmatch(re.escape(base) + r" (ceo-notice --all-live|ceo-notice --repo-slug " + SLUG + ")", command):
        return 2
    relay = heredoc_body(
        command, re.escape(base) + r" ceo-relay --repo-slug " + SLUG + "(?: --task " + TASK + "| --ask " + ASK + ")?",
        "CEO_RELAY")
    if relay:
        body = relay[1]
        text = body[0].strip() if len(body) == 1 else ""
        if text and len(text) <= RELAY_MAX and "\r" not in body[0] and text != "CEO_RELAY":
            return 3
        return None
    if re.fullmatch(re.escape(base) + r" ceo-scope --repo-slug " + SLUG + r" --(out|in)", command):
        return 8
    if not folder:
        return None
    handoff = "python3 " + root + "/skills/handoff/scripts/handoff.py"
    repo = r" --repo " + re.escape(folder) + r" --runtime claude"
    if re.fullmatch(re.escape(handoff) + " list" + repo, command):
        return 4
    if re.fullmatch(re.escape(handoff) + " load" + repo + " --task " + TASK, command):
        return 5
    if heredoc_body(command, re.escape(handoff) + " save" + repo + " --task " + TASK + " --brief-file -", "CEO_BRIEF"):
        return 6
    prefix = "bash " + root + "/skills/lib/work-state.sh --repo "
    if command.startswith(prefix) and safe_path(command[len(prefix):], folder):
        return 7
    return None


def allowed_forms(core) -> list:
    base = "python3 " + core
    return [base + " fleet-status [--json]", base + " ceo-notice (--all-live | --repo-slug <slug>)",
            base + " ceo-relay --repo-slug <slug> [--task <id> | --ask <id>] <<'CEO_RELAY' (one line)",
            base + " ceo-scope --repo-slug <slug> (--out | --in)",
            "handoff.py list|load|save --repo <folder> --runtime claude (save: --brief-file - <<'CEO_BRIEF')",
            "bash <root>/skills/lib/work-state.sh --repo <folder>/<path>"]


def decide(raw, core, folder=None):
    """-> None to admit, else the refusal message."""
    try:
        payload = json.loads(raw)
    except ValueError:
        return "[X] ceo guard: payload is not JSON"
    name = payload.get("tool_name") if isinstance(payload, dict) else None
    if not isinstance(name, str) or not name:
        return "[X] ceo guard: payload has no tool_name"
    tool_input = payload.get("tool_input")
    if name in READ_TOOLS:
        return None
    if name == "AskUserQuestion":
        problem = pr_post_guard().handle_ask(payload, pr_post_guard().gate_dir())
        return f"[X] ceo guard: {problem}" if problem else None
    if name == "Skill":
        skill = tool_input.get("skill") if isinstance(tool_input, dict) else None
        if skill in SKILLS:
            return None
        return "[X] ceo guard: only the reconcile and weekly skills are allowed in a ceo session"
    if name == "Bash":
        command = tool_input.get("command") if isinstance(tool_input, dict) else None
        form = bash_form(command, core, folder)
        if form is None:
            return "[X] ceo guard: Bash may run only one of:\n  " + "\n  ".join(allowed_forms(core))
        return bind_session(payload, command) if form in (3, 8) else None
    mcp = tracker_tool(name)
    if mcp and is_tracker_server(mcp[0]):
        if is_read_tool(mcp[1]):
            return None
        return tracker_write(payload, name, tool_input if isinstance(tool_input, dict) else {})
    return f"[X] ceo guard: the {name} tool is not allowed in a ceo session; print a draft for the owner instead"


def post_event(payload) -> None:
    """PostToolUse, UserPromptSubmit: keep drafts and the pid map current."""
    ppg = pr_post_guard()
    event = payload.get("hook_event_name")
    if event == "UserPromptSubmit":
        ppg.handle_prompt(payload, ppg.gate_dir(), time.time())
    elif event == "PostToolUse":
        context = ppg.handle_answer(payload, ppg.gate_dir())
        if context:
            print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": context}}))


def main(argv=None) -> int:
    try:
        ap = argparse.ArgumentParser()
        ap.add_argument("--core", required=True)
        ap.add_argument("--folder")
        ns = ap.parse_args(argv)
        raw = sys.stdin.buffer.read().decode("utf-8")
        payload = json.loads(raw)
        event = payload.get("hook_event_name") if isinstance(payload, dict) else None
        if event in ("PostToolUse", "UserPromptSubmit"):
            post_event(payload)
            return 0
        if event not in (None, "PreToolUse"):
            return 0
        message = decide(raw, ns.core, ns.folder)
    except BaseException as exc:  # noqa: BLE001 -- any failure refuses the call
        sys.stderr.write(f"[X] ceo guard: {type(exc).__name__}; call refused\n")
        return 2
    if message:
        sys.stderr.write(message + "\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
