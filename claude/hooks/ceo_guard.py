#!/usr/bin/env python3
"""PreToolUse allowlist for a `ceo` session: Read, Glob, Grep and the two CEO verbs in Bash.

Decides on the tool call alone, so inherited allow rules, the permission mode
and owner approvals cannot admit another command. Reads stdin only.
Every other tool name, known or future, is refused.
Exit 0 admits the call; exit 2 refuses it (fail closed on any bad payload).
"""
import argparse
import json
import re
import sys

SLUG = r"[a-z0-9][a-z0-9-]*"
READ_TOOLS = frozenset({"Read", "Glob", "Grep"})


def allowed_forms(core) -> list:
    base = "python3 " + core
    return [base + " fleet-status", base + " fleet-status --json",
            base + " ceo-notice --all-live", base + " ceo-notice --repo-slug <slug>"]


def command_allowed(command, core) -> bool:
    base = re.escape("python3 " + core)
    pattern = base + r" (fleet-status|fleet-status --json|ceo-notice --all-live|ceo-notice --repo-slug " + SLUG + ")"
    return isinstance(command, str) and re.fullmatch(pattern, command) is not None


def decide(raw, core):
    """-> None to admit, else the refusal message."""
    try:
        payload = json.loads(raw)
    except ValueError:
        return "[X] ceo guard: payload is not JSON"
    name = payload.get("tool_name") if isinstance(payload, dict) else None
    if not isinstance(name, str) or not name:
        return "[X] ceo guard: payload has no tool_name"
    if name in READ_TOOLS:
        return None
    if name == "Bash":
        tool_input = payload.get("tool_input")
        command = tool_input.get("command") if isinstance(tool_input, dict) else None
        if not command_allowed(command, core):
            return "[X] ceo guard: Bash may run only one of:\n  " + "\n  ".join(allowed_forms(core))
        return None
    return f"[X] ceo guard: the {name} tool is not allowed in a ceo session; print a draft for the owner instead"


def main(argv=None) -> int:
    try:
        ap = argparse.ArgumentParser()
        ap.add_argument("--core", required=True)
        ns = ap.parse_args(argv)
        message = decide(sys.stdin.buffer.read().decode("utf-8"), ns.core)
    except BaseException as exc:  # noqa: BLE001 -- any failure refuses the call
        sys.stderr.write(f"[X] ceo guard: {type(exc).__name__}; call refused\n")
        return 2
    if message:
        sys.stderr.write(message + "\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
