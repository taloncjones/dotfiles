#!/usr/bin/env python3
"""Deterministic core for herdr-orchestration: identity/naming, path-safety,
validators, state I/O, event fold, completion/dispatch decisions, and
single-writer ownership. Imported by the hook and driven as a CLI by the skill.
Stdlib only; fails safe. The CLI is the only fenced state-mutation surface.
"""

import argparse
import calendar
import contextlib
import contextvars
import datetime
import fcntl
import fnmatch
import functools
import hashlib
import importlib.util
import json
import math
import os
import re
import secrets
import shlex
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_runtime
import herdr_bindings as bindings
import herdr_capabilities as herdr_caps
import herdr_coordination as coordination
import herdr_envelope as envelope
import herdr_memory as memory

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "skills" / "lib"))
from workflow_context import account_folders, account_scope, atomic_bytes_at, atomic_json_at, open_state_parent, repository_context
from workflow_context import git as context_git

_PAYLOAD_SELECTION = contextvars.ContextVar("herdr_payload_selection", default=None)

WORKSPACE_ID_RE = re.compile(r"[A-Za-z0-9]+\Z")
AGENT_NAME_RE = re.compile(r"[a-z][a-z0-9_-]{0,31}\Z")
REPO_SLUG_RE = re.compile(r"[a-z0-9][a-z0-9-]*\Z")
TASK_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]*\Z")

CAP_MODELS = ("fable", "opus", "sonnet", "haiku")

ROLE_DEFAULTS = {
    "plan": ("fable", "opus"),
    "impl": ("sonnet", "opus"),
    "review": ("opus", "sonnet"),
    "mech": ("haiku", "sonnet"),
    "think": ("fable", "opus"),
}

# Aliases a role's config override may name. haiku is mech-only: the cheap
# tier is human-designated per task, never a silent option for design,
# implementation, or review.
ROLE_ALIASES = {
    "plan": ("fable", "opus", "sonnet"),
    "impl": ("fable", "opus", "sonnet"),
    "review": ("fable", "opus", "sonnet"),
    "mech": CAP_MODELS,
    "think": ("fable", "opus"),
}

EFFORT_LEVELS = ("low", "medium", "high", "xhigh", "max")
THINK_EFFORTS = ("high", "xhigh", "max")
# None = inherit: no --effort flag on the launch line.
ROLE_EFFORT_DEFAULTS = {"plan": "high", "impl": None, "review": "high",
                        "mech": None, "think": "high"}

# A 429 whose message names usage/credit exhaustion is reliable "this model is
# not launchable" data (the account is out of credits); a bare 429 is an
# ambiguous transient rate limit. Matched against the probe's result/error text.
# "usage limit" deliberately matches the subscription-window rate limit
# ("Usage limit reached") too, not just spend-balance exhaustion -- both mean
# "do not wait on a human, fall back to the next model now."
_USAGE_EXHAUSTION_RE = re.compile(
    r"usage limit|usage credits|"
    r"insufficient credits?|out of credits?|credit balance",
    re.IGNORECASE,
)


def valid_capabilities(rec, session_id) -> bool:
    if not isinstance(rec, dict):
        return False
    v = rec.get("v")
    if not isinstance(v, int) or isinstance(v, bool) or v != 1:
        return False
    if rec.get("session_id") != session_id:
        return False
    avail = rec.get("available")
    if not isinstance(avail, dict) or set(avail.keys()) != set(CAP_MODELS):
        return False
    return all(isinstance(avail[k], bool) for k in CAP_MODELS)


CONTRACT_MAX_COMMANDS = 32
CONTRACT_MAX_TIMEOUT = 3600
CONTRACT_DEFAULT_TIMEOUT = 600

# The dispatch adapter's task reader (herdr_dispatch._read_json) refuses a
# larger record; every writer here measures against the same cap.
TASK_RECORD_MAX_BYTES = 2_000_000


def _nonempty_str(v) -> bool:
    return isinstance(v, str) and bool(v.strip())


FINDINGS_MAX_BYTES = 4 * 1024 * 1024
_FINDINGS_UNREADABLE = "is not a readable regular file"


def findings_bytes(value, root):
    """Content of a findings file usable as review evidence.

    Absolute, no '..', contained under root (the orchestration state root),
    opened no-follow as a regular file, bounded, not blank. Raises
    ValueError with the reason otherwise. Reads through open_state_parent
    directly rather than read_payload_bytes: the latter asserts the owner
    transaction, and a coordination fence failure must surface as itself,
    never as missing evidence."""
    if not _nonempty_str(value):
        raise ValueError("must be a non-empty string")
    if not os.path.isabs(value) or ".." in Path(value).parts:
        raise ValueError("must be an absolute path without '..'")
    if not contained(value, root):
        raise ValueError("must be under the orchestration state root")
    try:
        parent, name = open_state_parent(coordination.payload_path(value))
    except (OSError, ValueError):
        raise ValueError(_FINDINGS_UNREADABLE) from None
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0), dir_fd=parent)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError(_FINDINGS_UNREADABLE)
            content = stream.read(FINDINGS_MAX_BYTES + 1)
    except OSError:
        raise ValueError(_FINDINGS_UNREADABLE) from None
    finally:
        os.close(parent)
    if len(content) > FINDINGS_MAX_BYTES:
        raise ValueError("is too large")
    if not content.strip():
        raise ValueError("is empty")
    return content


FINDINGS_HEADER = (re.compile(r"Verdict: (approved|changes-requested)\Z"),
                   re.compile(r"Blocking: (\d+)\Z"),
                   re.compile(r"Advisories: (\S.*)\Z"))
FINDINGS_HEADER_HELP = ("findings report must open with three lines: 'Verdict: approved' or "
                        "'Verdict: changes-requested', 'Blocking: <n>', and 'Advisories: none' or "
                        "titles joined by '; ', agreeing with --outcome and --blocking-count")


def findings_summary(content):
    """The verdict header of a findings report, or None when it has none."""
    lines = [line.strip() for line in content.decode("utf-8", "replace").splitlines() if line.strip()]
    if len(lines) < 3:
        return None
    found = [rx.match(line) for rx, line in zip(FINDINGS_HEADER, lines)]
    if not all(found):
        return None
    return {"verdict": found[0].group(1), "blocking": int(found[1].group(1)),
            "advisories": found[2].group(1)}


def findings_ref_error(value, root):
    """Reason a findings reference is unusable, else None."""
    try:
        findings_bytes(value, root)
    except ValueError as exc:
        return str(exc)
    return None


def validate_contract(rec, task_id):
    """Error message for an invalid contract, None when valid. Fail closed:
    unknown keys, bool-typed ints, blank strings, dup names all reject."""
    if not isinstance(rec, dict):
        return "contract must be a JSON object"
    if set(rec.keys()) != {"v", "task_id", "commands"}:
        return "contract keys must be exactly v, task_id, commands"
    v = rec.get("v")
    if not isinstance(v, int) or isinstance(v, bool) or v != 1:
        return "v must be the integer 1"
    if rec.get("task_id") != task_id:
        return "contract task_id does not match the task"
    cmds = rec.get("commands")
    if not isinstance(cmds, list) or not cmds:
        return "commands must be a non-empty list"
    if len(cmds) > CONTRACT_MAX_COMMANDS:
        return f"commands exceeds max {CONTRACT_MAX_COMMANDS}"
    names = set()
    for cmd in cmds:
        if not isinstance(cmd, dict):
            return "each command must be an object"
        if not set(cmd.keys()) <= {"name", "run", "timeout_secs"}:
            return "command keys must be within name, run, timeout_secs"
        if not _nonempty_str(cmd.get("name")) or not _nonempty_str(cmd.get("run")):
            return "command name and run must be non-empty strings"
        if cmd["name"] in names:
            return f"duplicate command name: {cmd['name']}"
        names.add(cmd["name"])
        t = cmd.get("timeout_secs", CONTRACT_DEFAULT_TIMEOUT)
        if not isinstance(t, int) or isinstance(t, bool) or not (
            1 <= t <= CONTRACT_MAX_TIMEOUT
        ):
            return f"timeout_secs must be an int in [1, {CONTRACT_MAX_TIMEOUT}]"
    return None


def contract_sha256(path) -> str:
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def load_contract(wt, rel, expected_sha, task_id):
    """(exit code, contract record, sha256, message) for the contract file at
    wt/rel. Exit 3 is a missing file, 4 a digest mismatch with expected_sha;
    an escaping path or an invalid contract raises through _require."""
    cf = wt / rel
    # contained() resolves symlinks, so an in-tree symlink to an outside
    # file already fails containment; the explicit is_symlink() rejection
    # also covers a symlink to another file INSIDE the worktree.
    _require(
        contained(cf, wt) and not cf.is_symlink(),
        "contract path escapes the worktree or is a symlink",
    )
    if not cf.is_file():
        return 3, None, None, "contract file missing"
    # Single read: hash and parse the SAME bytes, so a concurrent
    # replacement between hash and execution cannot run unhashed commands.
    try:
        data = cf.read_bytes()
    except OSError:
        return 3, None, None, "contract file missing"
    actual_sha = hashlib.sha256(data).hexdigest()
    if expected_sha is not None and actual_sha != expected_sha:
        return 4, None, actual_sha, "contract hash mismatch (tamper or drift)"
    try:
        rec = json.loads(data)
    except ValueError:
        rec = None
    err = validate_contract(rec, task_id)
    _require(err is None, f"invalid contract: {err}")
    return 0, rec, actual_sha, ""


def load_pinned_contract(task, wt, task_id, rel=None):
    """load_contract for the contract a task record pins; exit 5 when the
    record pins none."""
    pin_path = task.get("contract_path")
    expected_sha = task.get("contract_sha256")
    if not isinstance(pin_path, str) or not isinstance(expected_sha, str):
        return 5, None, None, "no contract pinned for task"
    _require(
        rel is None or rel == pin_path,
        "--contract does not match the pinned contract_path",
    )
    return load_contract(wt, pin_path, expected_sha, task_id)


BASE_TOKEN_RE = re.compile(r"(?<![0-9A-Fa-f])[0-9A-Fa-f]{7,40}(?![0-9A-Fa-f])")
BASE_REF_RE = re.compile(r"[A-Za-z0-9._/-]+\Z")


def base_literal_command(commands, base_sha):
    """Name of the first command naming base_sha in full or by a 7+ hex prefix, else None."""
    for cmd in commands:
        for token in BASE_TOKEN_RE.findall(cmd["run"]):
            if base_sha.startswith(token.lower()):
                return cmd["name"]
    return None


def _test_slot_module():
    """Load bin/test-slot (shared slot lock logic); None when it is absent."""
    import importlib.machinery
    path = Path(__file__).resolve().parents[2] / "bin" / "test-slot"
    if not path.is_file():
        return None
    loader = importlib.machinery.SourceFileLoader("test_slot", str(path))
    spec = importlib.util.spec_from_loader("test_slot", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def run_contract_commands(commands, worktree, pass_fds=(), output=None) -> int:
    """Run the contract commands under one machine-wide test slot."""
    slot = None
    if os.environ.get("TEST_SLOT_HELD") != "1":
        try:
            slot = _test_slot_module()
        except (OSError, ImportError, SyntaxError):
            slot = None
    if slot is None:
        return _run_contract_commands(commands, worktree, pass_fds, output)
    try:
        fd = slot.acquire("verify-contract")
    except OSError as exc:
        print(f"[WARNING] test-slot: {exc}; running without a slot", file=sys.stderr)
        return _run_contract_commands(commands, worktree, pass_fds, output)
    try:
        return _run_contract_commands(commands, worktree, pass_fds, output)
    finally:
        os.close(fd)


def _run_contract_commands(commands, worktree, pass_fds=(), output=None) -> int:
    """Run each contract command via /bin/sh -c with the system grep in the
    worktree, streaming output. Own process group per command; on timeout, or
    when the call exits by an exception, the whole group is SIGKILLed
    (best-effort -- a double-forked daemon can escape). First failure stops
    the run. `pass_fds` stay open in each command; `output` (a file object)
    takes the command output and status lines instead of stdout. Returns 0
    iff every command exited 0."""
    env = {k: v for k, v in os.environ.items()
           if k != "BASH_ENV" and not k.startswith("BASH_FUNC_")}
    env["TEST_SLOT_HELD"] = "1"
    try:
        _test_slot_module().cap_workers(env)
    except (AttributeError, OSError, ImportError, SyntaxError):
        pass
    system_grep = shutil.which("grep", path="/usr/bin:/bin")
    stream = {} if output is None else {"stdout": output, "stderr": subprocess.STDOUT}
    out = sys.stdout if output is None else output
    with tempfile.TemporaryDirectory() as shim:
        if system_grep:
            os.symlink(system_grep, os.path.join(shim, "grep"))
            env["PATH"] = shim + os.pathsep + env.get("PATH", os.defpath)
        for cmd in commands:
            t = cmd.get("timeout_secs", CONTRACT_DEFAULT_TIMEOUT)
            proc = subprocess.Popen(
                ["/bin/sh", "-c", cmd["run"]], cwd=worktree,
                start_new_session=True, env=env, pass_fds=pass_fds, **stream
            )
            try:
                rc = proc.wait(timeout=t)
            except subprocess.TimeoutExpired:
                rc = "timeout"
            finally:
                if proc.poll() is None:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except OSError:
                        pass
                    proc.wait()
            if rc != 0:
                print(f"FAIL {cmd['name']} exit={rc}", file=out, flush=True)
                return 1
            print(f"ok {cmd['name']} exit=0", file=out, flush=True)
    print(f"PASS {len(commands)} commands", file=out, flush=True)
    return 0


def role_preference(role, config):
    """Ordered alias preference for a role, or None (-> exit 5) if the role is
    unknown or the config 'models' block is malformed: not a dict, a key outside
    the canonical roles, an override that is not a list, an empty override, or a
    token outside CAP_MODELS. Fail closed on any malformed override so a config
    mistake surfaces rather than silently reverting to defaults. Duplicates
    dropped, first order kept."""
    models = (config or {}).get("models")
    if models is not None:
        if not isinstance(models, dict):
            return None
        # A key outside the canonical roles (typo, or a legacy
        # orchestrator/reviewer key) makes the whole block malformed -> exit 5,
        # matching references/state-layout.md.
        if any(k not in ROLE_DEFAULTS for k in models):
            return None
        override = models.get(role)
        if override is not None:
            # An empty override is a config error, not "no model available"
            # (which would mislabel it as an availability failure, exit 4).
            if not isinstance(override, list) or not override:
                return None
            allowed = ROLE_ALIASES[role]
            seen = []
            for m in override:
                if m not in allowed:
                    return None
                if m not in seen:
                    seen.append(m)
            return tuple(seen)
    return ROLE_DEFAULTS.get(role)


def resolve_model(role, available, config):
    """(model, None) on success; (None, code) on failure.
    3 = capabilities absent/stale; 4 = zero survivors; 5 = invalid role/config."""
    prefs = role_preference(role, config)
    if prefs is None:
        return (None, 5)
    if available is None:
        return (None, 3)
    survivors = [m for m in prefs if available.get(m) is True]
    if not survivors:
        return (None, 4)
    return (survivors[0], None)


def role_effort(role, config):
    """(level_or_None, None) on success -- None means inherit; (None, 5) when
    the role is unknown or the config 'effort' block is malformed: not a
    dict, a key outside the roles, a value outside EFFORT_LEVELS (or outside
    THINK_EFFORTS / null for think), or a bool/number. Fail closed like the
    models block."""
    if role not in ROLE_EFFORT_DEFAULTS:
        return (None, 5)
    cfg = config or {}
    if "effort" not in cfg:
        return (ROLE_EFFORT_DEFAULTS[role], None)
    block = cfg["effort"]                      # an explicit null is a malformed block
    if not isinstance(block, dict) or any(k not in ROLE_EFFORT_DEFAULTS for k in block):
        return (None, 5)
    for k, v in block.items():
        if v is None:
            if k == "think":
                return (None, 5)
            continue
        allowed = THINK_EFFORTS if k == "think" else EFFORT_LEVELS
        if isinstance(v, bool) or not isinstance(v, str) or v not in allowed:
            return (None, 5)
    if role in block:
        return (block[role], None)
    return (ROLE_EFFORT_DEFAULTS[role], None)


def routing_table(available, config):
    """{role: {model, effort}} for every role from one config + one
    capabilities snapshot. (table, None), or (None, 5) on a malformed
    models/effort block, (None, 3) on an absent/stale map. A role with no
    surviving model gets model None (the caller halts that launch)."""
    for role in ROLE_DEFAULTS:
        if role_preference(role, config) is None or role_effort(role, config)[1] is not None:
            return (None, 5)
    if available is None:
        return (None, 3)
    table = {}
    for role in ROLE_DEFAULTS:
        model, _ = resolve_model(role, available, config)
        table[role] = {"model": model, "effort": role_effort(role, config)[0]}
    return (table, None)


MECH_DEFAULTS = {"max_turns": 40, "max_budget_usd": 2.0, "timeout_secs": 1800}
MECH_BOUNDS = {"max_turns": (1, 500), "max_budget_usd": (0, 50), "timeout_secs": (60, 14400)}

MECH_REASONS = ("max_turns", "max_budget", "timeout", "no_emit", "error",
                "needs_design", "blocked_on_human", "other")

SHELL_SAFE_RE = re.compile(r"[A-Za-z0-9_./+:@-]+\Z")
HEX32_RE = re.compile(r"[0-9a-f]{32}\Z")
HEX64_RE = re.compile(r"[0-9a-f]{64}\Z")
REPROMPT_OUTCOMES = ("failed", "delivered", "uncertain", "delivered-unrecorded")
SHA40_RE = re.compile(r"[0-9a-f]{40}\Z")
_CAP_SUBTYPES = {"error_max_turns": "max_turns", "error_max_budget_usd": "max_budget"}
_ERRORS_MAX, _ERROR_LEN = 5, 500


def _cap_error(key, value):
    """Error message when a cap value is out of bounds or mistyped, else None."""
    lo, hi = MECH_BOUNDS[key]
    if isinstance(value, bool):
        return f"{key} must be a number, not a boolean"
    if key == "max_budget_usd":
        if not isinstance(value, (int, float)) or not math.isfinite(value):
            return f"{key} must be a finite number"
        if not (lo < value <= hi):
            return f"{key} must be > {lo} and <= {hi}"
        return None
    if not isinstance(value, int) or not (lo <= value <= hi):
        return f"{key} must be an int in [{lo}, {hi}]"
    return None


THINK_DEFAULTS = {"max_turns": 15, "max_budget_usd": 3.0, "timeout_secs": 900,
                  "daily_budget_usd": 10.0}
DAILY_BOUNDS = (0, 200)


def _daily_error(value):
    """Error message when a daily_budget_usd value is out of bounds or
    mistyped, else None."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        return "daily_budget_usd must be a finite number"
    lo, hi = DAILY_BOUNDS
    if not (lo < value <= hi):
        return f"daily_budget_usd must be > {lo} and <= {hi}"
    return None


def tier_caps(config, tier, defaults, extra_keys, max_turns=None, max_budget_usd=None):
    """Effective caps for a headless tier: defaults <- config.<tier> <- per-launch
    overrides. (caps, None) or (None, message). Fail closed on any malformed
    value or unknown key -- never silently default."""
    block = (config or {}).get(tier)
    caps = dict(defaults)
    if block is not None:
        if not isinstance(block, dict):
            return None, f"{tier} must be a JSON object"
        unknown = set(block) - (set(defaults) | set(extra_keys))
        if unknown:
            return None, f"{tier} has unknown keys: {sorted(unknown)}"
        for k in defaults:
            if k in block:
                caps[k] = block[k]
        if "contract_commands" in block:
            err = validate_contract(
                {"v": 1, "task_id": "x", "commands": block["contract_commands"]}, "x"
            )
            if err:
                return None, f"{tier}.contract_commands: {err}"
    if max_turns is not None:
        caps["max_turns"] = max_turns
    if max_budget_usd is not None:
        caps["max_budget_usd"] = max_budget_usd
    for k in MECH_BOUNDS:
        err = _cap_error(k, caps[k])
        if err:
            return None, err
    if "daily_budget_usd" in caps:
        err = _daily_error(caps["daily_budget_usd"])
        if err:
            return None, err
        if caps["max_budget_usd"] > caps["daily_budget_usd"]:
            return None, "max_budget_usd exceeds daily_budget_usd"
    return caps, None


def mech_caps(config, max_turns=None, max_budget_usd=None):
    """Effective mech caps: defaults <- config.mech <- per-launch overrides.
    (caps, None) or (None, message). Fail closed on any malformed value or
    unknown key, matching the `models` rule -- never silently default."""
    return tier_caps(config, "mech", MECH_DEFAULTS, ("contract_commands",), max_turns, max_budget_usd)


def think_caps(config, max_turns=None, max_budget_usd=None):
    """Effective think caps: defaults <- config.think <- per-launch overrides.
    (caps, None) or (None, message). Fail closed on any malformed value or
    unknown key, matching the `mech` rule -- never silently default."""
    return tier_caps(config, "think", THINK_DEFAULTS, (), max_turns, max_budget_usd)


def mech_contract(config, task_id):
    """Contract dict generated from config.mech.contract_commands, or None
    when the template is absent. Caller validates config via mech_caps first."""
    block = (config or {}).get("mech") or {}
    cmds = block.get("contract_commands") if isinstance(block, dict) else None
    if not cmds:
        return None
    return {"v": 1, "task_id": task_id, "commands": json.loads(json.dumps(cmds))}


def _git(worktree, *args):
    """Sanitized Git output in the selected worktree, or None on failure."""
    try:
        return context_git(worktree, *args).strip()
    except (OSError, subprocess.SubprocessError):
        return None


def _usage_exhausted(result) -> bool:
    """True when the probe's result/error text names usage/credit exhaustion.
    Scans the string-ish fields a `claude -p` error can carry (`result`,
    `error`, `message`, and an `error` object's `message`)."""
    parts = []
    for key in ("result", "error", "message"):
        v = result.get(key)
        if isinstance(v, str):
            parts.append(v)
        elif isinstance(v, dict):
            m = v.get("message")
            if isinstance(m, str):
                parts.append(m)
    return bool(_USAGE_EXHAUSTION_RE.search(" ".join(parts)))


def classify_probe(result, alias):
    """Classify a `claude -p --output-format json` result for the strong model.
    available: no error and a modelUsage key names the alias.
    unavailable: a hard "not launchable" signal -- a 403 restriction, or a 429
    whose result/error text names usage/credit exhaustion (out of credits ->
    fall back deterministically, do not wait on a human).
    indeterminate: anything else, including a bare/transient 429 (rate limit),
    other statuses, no claude, network error, or an unparseable/success-without-
    the-model result -- caller must abort, not assume."""
    if not isinstance(result, dict):
        return "indeterminate"
    if result.get("is_error") is True:
        # Coerce -- the CLI may surface api_error_status as a string ("429").
        try:
            status = int(result.get("api_error_status"))
        except (TypeError, ValueError):
            status = None
        # 403 is a hard restriction (model not offered to this account).
        if status == 403:
            return "unavailable"
        # A 429 is ambiguous on its own (transient rate limit -> abort/retry),
        # but a 429 whose message names usage/credit exhaustion is reliable
        # "this model is not launchable" data -> unavailable, so the caller
        # falls back to Opus instead of waiting for a human to unblock.
        if status == 429 and _usage_exhausted(result):
            return "unavailable"
        return "indeterminate"
    if result.get("is_error") is False:
        # Shape verified live 2026-08-28: a successful probe reports the resolved
        # model as a modelUsage key like "claude-<alias>-<n>" (spike observed
        # "claude-sonnet-5"), so the alias is a substring of its key.
        mu = result.get("modelUsage")
        if isinstance(mu, dict) and any(alias in str(k) for k in mu):
            return "available"
    return "indeterminate"


_ANSI_RE = re.compile(
    r"\x1b\[[0-?]*[ -/]*[@-~]"            # CSI
    r"|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"  # OSC
    r"|\x1b[@-Z\\-_]"                     # single-char escapes
)
_BANNER_VERSION_RE = re.compile(r"^[^A-Za-z]*Claude Code v\d+\.\d+\.\d+")   # anchored: glyphs, then the banner
_BANNER_SCAN_LINES = 12                                                        # indicator lives within the banner region
_BANNER_MODEL_RE = re.compile(
    r"^(?P<model>(?:Fable|Opus|Sonnet|Haiku)\b[^\u00b7]*?)"
    r"(?: with (?P<effort>low|medium|high|xhigh|max) effort)?"
    r"(?:\s*\u00b7.*)?$"
)
_BANNER_EFFORT_LINE_RE = re.compile(r"\u25cf\s*(low|medium|high|xhigh|max)\s*\u00b7\s*/effort")
_MODEL_FAMILY = {"fable": "fable", "opus": "opus", "sonnet": "sonnet", "haiku": "haiku"}


def strip_ansi(text: str) -> str:
    return _ANSI_RE.sub("", (text or "").replace("\r", ""))


def parse_banner(text, after=None):
    """Read an unambiguous banner after an optional fresh capture marker.

    Multiple banners without a boundary are historical evidence, never launch
    confirmation. Callers must capture only new output or supply their marker.
    """
    clean = strip_ansi(text)
    if after is not None:
        if not after or clean.splitlines().count(after) != 1:
            return None
        lines = clean.splitlines()
        clean = "\n".join(lines[lines.index(after) + 1:])
    lines = clean.splitlines()
    if sum(bool(_BANNER_VERSION_RE.search(line)) for line in lines) != 1:
        return None
    for i, line in enumerate(lines):
        if not _BANNER_VERSION_RE.search(line):
            continue
        rest = [l for l in lines[i + 1:] if l.strip()]
        if not rest:
            return None
        model_line = re.sub(r"^[^A-Za-z]+", "", rest[0]).strip()
        m = _BANNER_MODEL_RE.match(model_line)
        if not m:
            return None
        effort = m.group("effort")
        if effort is None:
            for later in rest[1:_BANNER_SCAN_LINES]:
                e = _BANNER_EFFORT_LINE_RE.search(later)
                if e:
                    effort = e.group(1)
                    break
        return {"model": m.group("model").strip(), "effort": effort}
    return None


def classify_banner(parsed, alias, effort) -> str:
    """Spec 3 precedence: unreadable > downgrade > effort-mismatch > ok."""
    if not parsed:
        return "unreadable"
    if _MODEL_FAMILY[alias] not in parsed["model"].lower():
        return "downgrade"
    if effort != "inherit" and parsed.get("effort") != effort:
        return "effort-mismatch"
    return "ok"


def account_payload_root(scope) -> Path:
    """Keep configured account symlinks visible to no-follow state traversal."""
    if scope["kind"] == "personal":
        return Path.home().resolve() / ".claude"
    configured = os.environ.get("CLAUDE_CONFIG_DIR")
    if not configured and scope["kind"] == "work":
        configured = os.environ.get("CLAUDE_WORK_CONFIG_DIR") or Path.home().resolve() / ".claude-work"
    return coordination.payload_path(configured or scope["account_root"])


def state_root() -> Path:
    selected = _PAYLOAD_SELECTION.get()
    if selected is not None:
        return account_payload_root(selected["scope"]) / "herdr-orch"
    base = os.environ.get("CLAUDE_CONFIG_DIR") or str(Path.home().resolve() / ".claude")
    return coordination.payload_path(base) / "herdr-orch"


def repo_slug(remote_url, common_dir=None) -> str:
    if remote_url:
        u = remote_url.strip()
        u = re.sub(r"\.git\Z", "", u)
        u = re.sub(r"\A[a-z]+://", "", u)
        u = re.sub(r"\A[^@]+@", "", u)
        norm = re.sub(r"[^a-z0-9]+", "-", u.lower()).strip("-")
        h = hashlib.sha256(remote_url.strip().encode()).hexdigest()[:8]
        return f"{norm}-{h}"
    h = hashlib.sha256(str(Path(common_dir).resolve()).encode()).hexdigest()[:8]
    return f"local-{h}"


def workspace_provenance_ok(ws, context) -> bool:
    """True when ws is a linked worktree of the repository in context.

    The primary checkout is rejected; a directory outside this repository is
    rejected. Provenance beyond repository membership (that the LAUNCHER
    created the worktree) is carried by the binding itself: only a launcher
    fence can issue one.

    The primary-vs-linked-worktree test is git-dir identity, not path
    equality against the common dir's parent: a primary checkout using
    `--separate-git-dir` has a common dir whose parent is not the checkout
    root, so a realpath-equality check against that parent would misclassify
    it as a linked worktree. A linked worktree's git-dir always lives under
    `<common-dir>/worktrees/<name>`, distinct from the common dir itself; a
    primary checkout's git-dir equals its common dir regardless of where
    `--separate-git-dir` placed it.
    """
    try:
        common = context_git(ws, "rev-parse", "--git-common-dir")
        ws_common = (
            os.path.realpath(os.path.join(ws, common))
            if not os.path.isabs(common)
            else os.path.realpath(common)
        )
        if ws_common != os.path.realpath(context["common_dir"]):
            return False
        gitdir = context_git(ws, "rev-parse", "--git-dir")
        ws_gitdir = (
            os.path.realpath(os.path.join(ws, gitdir))
            if not os.path.isabs(gitdir)
            else os.path.realpath(gitdir)
        )
        if ws_gitdir == ws_common:
            return False
        toplevel = context_git(ws, "rev-parse", "--show-toplevel")
        return os.path.realpath(toplevel) == os.path.realpath(ws)
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def jira_task_id(key: str) -> str:
    return key.strip().upper()


def todo_task_id(stable_id: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", stable_id.strip().lower()).strip("-")
    return slug if slug.startswith("td-") else f"td-{slug}"


def agent_name(prefix: str, task_id: str, existing=()) -> str:
    t = re.sub(r"[^a-z0-9-]+", "-", task_id.lower()).strip("-")
    base = f"{prefix}-{t}"[:32]
    name = base
    n = 2
    while name in existing:
        suffix = f"-{n}"
        name = base[: 32 - len(suffix)] + suffix
        n += 1
    return name


LAUNCH_ID_RE = re.compile(r"(?P<agent>.+)-[0-9a-f]{12}\Z")


def launch_brief_agent(launch_id):
    """The brief agent a launch id was minted from (herdr_dispatch.launch), or None."""
    m = LAUNCH_ID_RE.match(launch_id) if isinstance(launch_id, str) else None
    if m and AGENT_NAME_RE.match(m.group("agent")):
        return m.group("agent")
    return None


def brief_path(rd, task_id, agent):
    """tasks/<task_id>.<agent>.brief.md under the repo state dir."""
    return Path(rd) / "tasks" / f"{task_id}.{agent}.brief.md"


BRIEF_TEMPLATE_PATH = (Path(__file__).resolve().parents[1] / "skills" / "herdr-orchestration"
                       / "references" / "brief-template.md")
BRIEF_BLOCK_RE = re.compile(r"^```brief:([a-z0-9-]+)\n(.*?)\n```$", re.M | re.S)
BRIEF_TOKEN_RE = re.compile(r"<[A-Za-z][^<>\s]{0,40}>")
# Left for the briefed agent; the adapter's attempt context supplies the first three.
BRIEF_WORKER_FIELDS = frozenset({"<launch_id>", "<pane_id>", "<launch_source_head>",
                                 "<outcome>", "<n>", "<artifact-list-json>", "<binding_id>",
                                 "<lead_fence>"})
# Only the lead brief may leave these; the unfilled-token guard exempts them for that phase alone.
BRIEF_LEAD_FIELDS = frozenset({"<binding_id>", "<lead_fence>"})
# The lead renders its own routing and ground rules in place of the worker's.
BRIEF_LEAD_BLOCKS = {"routing": "routing-lead", "ground-rules": "ground-rules-lead"}
BRIEF_OPTIONS = ("focus_file", "findings", "artifact_class", "prd_cap", "no_workflow", "tier",
                 "prior_handoff", "owner_override")
_BRIEF_WORK_BLOCKS = ("workspace", "routing", "ground-rules")
BRIEF_PHASES = {
    "plan": {"prefix": "plan", "emit": "plan", "lessons": "lessons-open-worker", "todo": True,
             "requires": ("artifact_class",), "allows": ("focus_file", "prd_cap", "no_workflow"),
             "blocks": ("intro-plan", "task", "plan-produce", *_BRIEF_WORK_BLOCKS, "close-plan")},
    "implement": {"prefix": "impl", "emit": "implement", "lessons": "lessons-open-worker", "todo": True,
                  "requires": (), "allows": ("focus_file", "no_workflow"),
                  "blocks": ("intro-work", "task", "artifacts", *_BRIEF_WORK_BLOCKS, "close-implement")},
    "lead": {"prefix": "lead", "emit": "implement", "lessons": "lessons-open-worker", "todo": True,
             "requires": (), "allows": ("focus_file", "no_workflow"),
             "blocks": ("intro-lead", "task", "artifacts", *_BRIEF_WORK_BLOCKS, "lead", "close-lead")},
    "repair": {"prefix": "repair", "emit": "implement", "lessons": "lessons-open-worker", "todo": False,
               "requires": ("focus_file", "findings"), "allows": ("no_workflow",),
               "blocks": ("intro-repair", "task", "repair-findings", "artifacts", *_BRIEF_WORK_BLOCKS,
                          "close-implement")},
    "review": {"prefix": "rev", "emit": "review", "lessons": "lessons-open-review", "todo": False,
               "requires": ("focus_file",), "allows": ("no_workflow",),
               "blocks": ("intro-review", "task", "review-task", "artifacts", *_BRIEF_WORK_BLOCKS,
                          "close-review")},
    "ship": {"prefix": "ship", "emit": "ship", "lessons": "lessons-open-ship", "todo": False,
             "requires": ("focus_file",), "allows": ("tier", "prior_handoff", "owner_override"),
             "blocks": ("intro-ship", "task", "ship")},
}


# Phases that render a mock section when the task holds `kind: mock` artifacts.
BRIEF_MOCK_PLAN_MARK = "docs/superpowers/mocks/"
BRIEF_MOCK_BLOCKS = {"implement": "mocks", "lead": "mocks", "repair": "mocks", "review": "mocks-review"}


def brief_blocks(text):
    """The template's `brief:<name>` fenced blocks, by name."""
    blocks = {}
    for name, body in BRIEF_BLOCK_RE.findall(text):
        if name in blocks:
            raise ValueError(f"duplicate brief block: {name}")
        blocks[name] = body
    return blocks


BRIEF_ROUTES = (("plan", "planner"), ("impl", "implementation"), ("review", "reviewer"),
                ("plan-review", "plan_reviewer"), ("mech", "mechanical"), ("think", "think"))


def _brief_fill(text, values):
    """One pass over `<name>` tokens; inserted values are never re-filled."""
    return BRIEF_TOKEN_RE.sub(lambda m: values.get(m.group(0)[1:-1], m.group(0)), text)


def _brief_git(worktree, *args):
    try:
        return context_git(worktree, *args)
    except (subprocess.SubprocessError, OSError) as exc:
        _require(False, f"git {' '.join(args[:2])} failed in the task worktree: {exc}")


def _record_agent_names(task, where):
    """Agent names in a task record's workers; refuses a shape the dedupe cannot read."""
    hint = "; repair it by hand, do not delete it"
    workers = task.get("workers")
    _require(workers is None or isinstance(workers, list),
             f"{where} is malformed: workers is not a list{hint}")
    agents = [w.get("agent") for w in workers or [] if isinstance(w, dict)]
    _require(all(a is None or isinstance(a, str) for a in agents),
             f"{where} is malformed: a worker agent is not a string{hint}")
    briefs = [launch_brief_agent(w.get("launch_id")) for w in workers or [] if isinstance(w, dict)]
    return set(agents) | {b for b in briefs if b}


def _bound_worker_agents(rd, task_id):
    """Agent names a task lead's bound records already hold for task_id."""
    names = set()
    for rec in payload_files(rd / "leads", "*"):
        where = f"bound record leads/{rec.name!r}/tasks/{task_id}.json"
        try:
            raw = read_payload_bytes(rec / "tasks" / f"{task_id}.json")
        except (OSError, ValueError):
            continue
        try:
            task = json.loads(raw.decode("utf-8"))
        except (ValueError, RecursionError):
            _require(False, f"{where} is not valid JSON; repair it by hand, do not delete it")
        _require(isinstance(task, dict),
                 f"{where} is not a JSON object; repair it by hand, do not delete it")
        names |= _record_agent_names(task, where)
    return names


def _brief_routing(runtime, config, skip=()):
    routes = config.get("routes", {})
    lines = []
    for label, role in BRIEF_ROUTES:
        if label in skip:
            continue
        try:
            route = agent_runtime.resolve_route(runtime, role,
                                                config={"routes": routes, "provisional": True})
        except agent_runtime.RouteError:
            route = {}
        if route.get("ready") is True:
            lines.append(f"- {label}: {route['model']} / {route.get('effort') or 'inherit'}")
        else:
            lines.append(f"- {label}: unavailable / -")
    return "\n".join(lines)


def _todo_body(repo_root, todo_id):
    """The todo's text without frontmatter, from pending/ then completed/, or None."""
    _require(valid_task_id(todo_id), "task record has an invalid todo_id")
    for state in ("pending", "completed"):
        path = Path(repo_root) / ".todos" / state / f"{todo_id}.md"
        if path.is_file():
            text = path.read_text(encoding="utf-8")
            if text.startswith("---\n"):
                end = text.find("\n---\n", 4)
                text = text[end + 5:] if end != -1 else text
            return text.strip()
    return None


GITHUB_REMOTE_RE = re.compile(r"(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)"
                              r"([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?\Z")
GITHUB_ALIAS_REMOTE_RE = re.compile(r"(?:git@([A-Za-z0-9_][A-Za-z0-9_.-]*):|ssh://git@([A-Za-z0-9_][A-Za-z0-9_.-]*)/)"
                                    r"([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?/?\Z")


def github_owner_repo(url):
    """(owner, repo) for a GitHub origin URL, or None. SSH aliases must resolve to github.com."""
    match = GITHUB_REMOTE_RE.match(url)
    if match:
        return match.group(1), match.group(2)
    alias = GITHUB_ALIAS_REMOTE_RE.match(url)
    if not alias:
        return None
    host = alias.group(1) or alias.group(2)
    resolved = _co_review_module("repo_binding").ssh_host(host, user="git", timeout=5)
    if resolved and resolved.lower() == "github.com":
        return alias.group(3), alias.group(4)
    return None


OVERRIDE_DIRECTIVES = ("herdr-ship-owner-override", "herdr-ship-override-attempt")
OVERRIDE_SEATS = ("codex", "breaker")
DELTA_CHAIN_CAP = 4


def _sha256_or_none(path):
    try:
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()
    except OSError:
        return None


def override_grant_token(pr_number):
    return f"owner-override:content-filter:#{int(pr_number)}"


def override_grant_pattern(pr_number):
    """The one accepted grant form: the decision text starts with the token, then a
    single space or the end of the text (no tab or newline). A quoting denial or a
    glued prefix does not match. Revoke a live grant with retire-decision only."""
    return re.compile(re.escape(override_grant_token(pr_number)) + r"(?: |\Z)")


def _override_grant_refusal(rd, record, decision_id):
    """Why `decision_id` is not a live owner grant for this task's PR, or None."""
    if not (isinstance(decision_id, str) and re.fullmatch(r"[0-9a-f]{12}", decision_id)):
        return "--owner-override must be a 12 character lowercase hex decision id"
    entry = next((e for e in live_decisions(rd, read_decisions(rd)) if e.get("id") == decision_id), None)
    if entry is None:
        return f"owner decision {decision_id} is not a live decision"
    if entry.get("source") != "owner" or entry.get("task") != record["task_id"]:
        return f"decision {decision_id} is not an owner decision for task {record['task_id']}"
    token = override_grant_token(record["pr_number"])
    if not override_grant_pattern(record["pr_number"]).match(str(entry.get("text"))):
        return f"owner decision {decision_id} does not carry the grant token {token}"
    return None


def _refused_seats(rd, record):
    """{seat: (attempt path, attempt sha, report path, report sha)} from the newest
    earlier ship gate on this PR that left a Codex content-filter refusal for the seat."""
    detector = _co_review_module("gate_report").content_filter_refusal
    task_id = record["task_id"]
    found = {}
    for ship_json in sorted((rd / "artifacts" / task_id).glob("ship-*/ship.json")):
        launch_dir = ship_json.parent
        try:
            ship = json.loads(ship_json.read_text(encoding="utf-8"))
            report_path = Path(ship["report_path"]).resolve()
            report_path.relative_to(launch_dir.resolve())
        except (OSError, ValueError, KeyError, TypeError):
            continue
        if not isinstance(ship, dict) or ship.get("pr_number") != int(record["pr_number"]):
            continue
        report_sha = _sha256_or_none(report_path)
        if report_sha is None or report_sha != ship.get("report_sha256"):
            continue
        try:
            seats = json.loads(report_path.read_text(encoding="utf-8"))["seats"]
        except (OSError, ValueError, KeyError, TypeError):
            continue
        written = str(ship.get("written_at") or "")
        report_abs = launch_dir / report_path.relative_to(launch_dir.resolve())
        for seat in OVERRIDE_SEATS:
            entry = seats.get(seat) if isinstance(seats, dict) else None
            if not isinstance(entry, dict) or entry.get("runtime") != "codex":
                continue
            try:
                attempt = (report_path.parent / entry["artifact"]).resolve()
                attempt.relative_to(report_path.parent.resolve())
                payload = json.loads(attempt.read_text(encoding="utf-8"))
            except (OSError, ValueError, KeyError, TypeError):
                continue
            attempt_sha = _sha256_or_none(attempt)
            if attempt_sha != entry.get("sha256") or not detector(payload):
                continue
            if seat not in found or written >= found[seat][0]:
                attempt_abs = report_abs.parent / attempt.relative_to(report_path.parent.resolve())
                found[seat] = (written, (attempt_abs, attempt_sha, report_abs, report_sha))
    return {seat: hit[1] for seat, hit in found.items()}


def _owner_override_lines(rd, record, decision_id):
    """The ship brief directive lines for an owner-approved Claude substitute; refuses through _require."""
    rd = Path(rd)
    refusal = _override_grant_refusal(rd, record, decision_id)
    _require(refusal is None, refusal)
    refused = _refused_seats(rd, record)
    _require(bool(refused), f"no earlier ship gate on PR {int(record['pr_number'])} left a "
                            "digest-bound Codex content-filter refusal")
    lines = [f"herdr-ship-owner-override: {decision_id}"]
    for seat in OVERRIDE_SEATS:
        if seat in refused:
            attempt, attempt_sha, report, report_sha = refused[seat]
            lines.append(f"herdr-ship-override-attempt: {seat} {attempt} {attempt_sha} {report} {report_sha}")
    return lines


def _delta_override_refusal(rd, record, prior_handoff):
    """Why a delta over this prior handoff must be a full gate instead, or None (R14).

    Follows delta pins up to DELTA_CHAIN_CAP reports and scans every report's seats,
    so a chain of deltas cannot inherit a withdrawn grant."""
    unreadable = f"the prior report of {prior_handoff} is unreadable or changed; run a full gate"
    too_deep = f"the delta chain behind {prior_handoff} is deeper than {DELTA_CHAIN_CAP} levels; run a full gate"
    seat_sets = []
    try:
        ship = json.loads(findings_bytes(prior_handoff, state_root()).decode("utf-8"))
        report_path = Path(ship["report_path"]).resolve()
        if _sha256_or_none(report_path) != ship["report_sha256"]:
            return unreadable
        seen = set()
        while True:
            if report_path in seen or len(seen) >= DELTA_CHAIN_CAP:
                return too_deep
            seen.add(report_path)
            report = json.loads(report_path.read_text(encoding="utf-8"))
            seat_sets.append(report["seats"])
            if report.get("class") != "delta":
                break
            pin = report["delta"]["prior_report"]
            next_path = (report_path.parent / pin["artifact"]).resolve()
            next_path.relative_to(report_path.parent)
            if _sha256_or_none(next_path) != pin["sha256"]:
                return unreadable
            report_path = next_path
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return unreadable
    for seats in seat_sets:
        for seat in seats.values() if isinstance(seats, dict) else ():
            sub = seat.get("codex_substitute") if isinstance(seat, dict) else None
            if isinstance(sub, dict) and sub.get("reason") == "content_filter":
                refusal = _override_grant_refusal(rd, record, sub.get("decision"))
                if refusal is not None:
                    return (f"the prior run used owner override {sub.get('decision')} and its grant is "
                            f"no longer live ({refusal}); run a full gate")
    return None


def _brief_ship_values(rd, record, ns, head, blocks, config):
    """PR, live base and tier values for a ship brief."""
    pr = record.get("pr_number")
    _require(str(pr).isdigit() and int(pr) > 0, "ship needs pr_number on the task record")
    _require(record.get("review_head_sha") == head, "ship needs review_head_sha equal to the worktree HEAD")
    remote = _brief_git(record["worktree"], "config", "--get", "remote.origin.url")
    owner_repo = github_owner_repo(remote)
    _require(owner_repo is not None, "ship needs a GitHub origin remote")
    base_ref = record["base_ref"]
    _require(base_ref.startswith("origin/"), "ship needs base_ref of the form origin/<branch>")
    out = _brief_git(record["worktree"], "ls-remote", "origin", f"refs/heads/{base_ref[len('origin/'):]}")
    live = out.split()[0] if out else ""
    _require(bool(SHA40_RE.fullmatch(live)), f"ls-remote found no live tip for {base_ref}")
    override_lines = ""
    if ns.owner_override is not None:
        _require(ns.tier != "delta", "--owner-override applies only to a full or auto gate, not --tier delta")
        override_lines = "\n" + "\n".join(_owner_override_lines(rd, record, ns.owner_override))
    if ns.tier == "delta":
        _require(ns.prior_handoff is not None, "--tier delta requires --prior-handoff")
        try:
            findings_bytes(ns.prior_handoff, state_root())
        except ValueError as exc:
            _require(False, f"--prior-handoff {exc}")
        stale = _delta_override_refusal(rd, record, ns.prior_handoff)
        _require(stale is None, stale)
        delta = (config.get("ship") or {}).get("delta") or {}
        tier = _brief_fill(blocks["ship-tier-delta"], {
            "prior_handoff": ns.prior_handoff, "head_sha": head,
            "delta_files": str(delta.get("max_files", 5)), "delta_lines": str(delta.get("max_lines", 150))})
    elif ns.tier == "full":
        _require(ns.prior_handoff is None, "--prior-handoff applies only to --tier delta")
        tier = blocks["ship-tier-full"]
    else:
        _require(ns.prior_handoff is None, "--prior-handoff applies only to --tier delta")
        small = {**_co_review_module("change_class").SMALL_DEFAULTS,
                 **((config.get("ship") or {}).get("small") or {})}
        error = _co_review_module("change_class").small_caps_error(small)
        _require(error is None, f"config ship.small is invalid: {error}")
        prefixes = " ".join(small["sensitive_paths"])
        tier = _brief_fill(blocks["ship-tier-auto"], {
            "small_files": str(small["max_files"]), "small_lines": str(small["max_lines"])})
        if prefixes:
            tier += f"\nherdr-ship-small-sensitive: {prefixes}"
    tier += override_lines
    task_id = record["task_id"]
    return {"pr_number": str(int(pr)), "pr_repo": f"{owner_repo[0]}/{owner_repo[1]}",
            "live_base_sha": live, "tier-lines": tier,
            "ship_launch_dir": str(rd / "artifacts" / task_id / "ship-<launch_id>") + "/",
            "ship_report": str(rd / "tasks" / f"{task_id}.ship.md")}


EARLY_PUSH_MODES = ("auto", "draft", "push", "off")


def _brief_early_push(record, ns, repo_root, blocks, config):
    """The implement brief's early-push section, or "" when the work stays local.

    Off by default outside personal repositories, and once a PR number is
    recorded: from there the ship step owns every push."""
    ship = config.get("ship")
    ship = ship if isinstance(ship, dict) else {}
    mode = ship.get("early")
    _require(mode is None or mode in EARLY_PUSH_MODES,
             f"config ship.early must be one of {', '.join(EARLY_PUSH_MODES)}")
    if record.get("pr_number") is not None or ship.get("push", True) is not True:
        return ""
    if mode is None:
        owner = merge_authority(ns.repo_slug, repo_root, ns.runtime, ns.personal)["authority"]
        mode = "auto" if owner == "director" else "off"
    branch, base = record["branch"], record["base_ref"].removeprefix("origin/")
    remote = _git(record["worktree"], "config", "--get", "remote.origin.url")
    if mode == "off" or not remote or branch == base:
        return ""
    owner_repo = github_owner_repo(remote)
    values = {"branch-arg": shlex.quote(branch), "branch-refspec": shlex.quote(f"{branch}:{branch}"),
              "base-branch": shlex.quote(base), "early-pr-step": ""}
    if mode != "push" and ship.get("pr", True) is True and owner_repo is not None:
        values["pr_repo"] = "/".join(owner_repo)
        names = ("early-pr-auto", "early-pr-draft") if mode == "auto" else ("early-pr-draft",)
        values["early-pr-step"] = "\n".join(_brief_fill(blocks[name], values) for name in names)
    return _brief_fill(blocks["early-push"], values).rstrip("\n")


def _brief_full_suite_step(worktree, base_ref, head) -> str:
    """The close step that runs the repo's full suite, from the dev-flow file at the
    merge base; empty without the file. An invalid file refuses the brief."""
    mb = _git(worktree, "merge-base", base_ref, head)
    _raw, obj = dev_flow_at(worktree, mb) if mb else (None, None)
    if _raw is None:
        return ""
    error = dev_flow_error(obj)
    _require(error is None, f"{DEV_FLOW_PATH} at the merge base is invalid: {error}")
    suite = obj.get("full_suite")
    if not suite:
        return ""
    return (f"\n   Before each commit, run `{suite}`; commit and emit `completed` only when it "
            "exits 0.")


def render_brief(rd, record, ns, repo_root):
    """(agent, brief text) for ns.phase; refuses through _require."""
    spec = BRIEF_PHASES.get(ns.phase)
    _require(spec is not None, f"unknown phase {ns.phase!r}; use one of {', '.join(BRIEF_PHASES)}")
    for opt in BRIEF_OPTIONS:
        flag = "--" + opt.replace("_", "-")
        given = getattr(ns, opt) not in (None, False)
        _require(not given or opt in spec["requires"] + spec["allows"],
                 f"{flag} does not apply to phase {ns.phase}")
        _require(given or opt not in spec["requires"], f"phase {ns.phase} requires {flag}")
    _require(ns.prd_cap is None or ns.prd_cap >= 1, "--prd-cap must be at least 1")
    for key in ("worktree", "branch", "base_ref", "base_sha", "title", "workspace_id"):
        _require(_nonempty_str(record.get(key)), f"task record lacks {key}")
    if ns.phase == "ship":
        for key in ("title", "branch", "worktree"):
            _require(not re.search(r"[\r\n]", record[key]), f"task record {key} holds a line break; a ship brief refuses it")
    blocks = brief_blocks(BRIEF_TEMPLATE_PATH.read_text(encoding="utf-8"))
    needed = (*spec["blocks"], spec["lessons"], "lessons", "opt-in-granted", "opt-in-withheld")
    if ns.phase in BRIEF_MOCK_BLOCKS:
        needed += (BRIEF_MOCK_BLOCKS[ns.phase],)
    if ns.phase == "plan":
        needed += ("mocks-plan",)
    if ns.phase == "implement":
        needed += ("early-push", "early-pr-auto", "early-pr-draft")
    if ns.phase == "ship":
        needed += ("ship-tier-full", "ship-tier-auto", "ship-tier-delta")
    missing = [name for name in needed if name not in blocks]
    _require(not missing, f"brief template lacks blocks: {', '.join(missing)}")
    worktree, task_id = record["worktree"], record["task_id"]
    head = _brief_git(worktree, "rev-parse", "HEAD")
    existing = _record_agent_names(record, "task record")
    existing |= _bound_worker_agents(rd, task_id)
    agent = agent_name(spec["prefix"], record["branch"].rsplit("/", 1)[-1], existing)
    _require(AGENT_NAME_RE.fullmatch(agent), f"agent name {agent!r} is not a valid herdr name")
    focus = Path(ns.focus_file).read_text(encoding="utf-8").strip() if ns.focus_file else ""
    if ns.phase == "ship":
        _require(not any(token in focus.lower() for token in OVERRIDE_DIRECTIVES),
                 "the focus file may not carry a herdr-ship-owner-override or "
                 "herdr-ship-override-attempt directive; pass --owner-override")
    todo = None
    if spec["todo"] and record.get("todo_id") is not None:
        todo = _todo_body(repo_root, record["todo_id"])
    if spec["todo"]:
        _require(bool(focus or todo), f"phase {ns.phase} needs the todo body or --focus-file")
    artifacts = [a for a in record.get("plan_artifacts") or [] if isinstance(a, dict)]
    mocks = [a for a in artifacts if a.get("kind") == "mock"]
    for mock in mocks:
        _require(frozen_ref_ok(mock, rd, rd / "artifacts" / task_id),
                 f"mock {mock.get('path')} is not a frozen mock under this task's artifacts "
                 "with a matching sha256; freeze it with review.py artifact --kind mock")
    artifacts = [a for a in artifacts if a.get("kind") != "mock"]
    config = read_config(rd)
    values = {
        "agent-name": agent, "task_id": task_id, "repo_slug": ns.repo_slug,
        "title": record["title"], "branch": record["branch"], "worktree_path": worktree,
        "base_ref": record["base_ref"], "base_sha": record["base_sha"], "head_sha": head,
        "phase": ns.phase, "emit_phase": spec["emit"], "workspace_id": record["workspace_id"],
        "core-command": f'python3 "{Path(__file__).resolve()}"',
        "dispatch-command": f'python3 "{Path(__file__).resolve().parent / "herdr_dispatch.py"}"',
        "hooks-dir": str(Path(__file__).resolve().parent),
        "references-dir": str(BRIEF_TEMPLATE_PATH.parent),
        "core-context": (f'--repo-path "{repo_root}" --runtime {ns.runtime}'
                         + (" --personal" if ns.personal else "")),
        "routing-lines": _brief_routing(ns.runtime, config, ("impl",) if ns.phase == "lead" else ()),
        "workflow-opt-in-line": (blocks["opt-in-withheld"] if ns.no_workflow
                                 else "" if ns.phase == "lead" else blocks["opt-in-granted"]),
        "no-workflow-flag": " --no-workflow" if ns.no_workflow else "",
        "artifact-lines": "\n".join(f"- {a.get('kind')}: {a.get('path')} (sha256 {a.get('sha256')})"
                                    for a in artifacts) or "- none recorded",
        "mock-lines": "\n".join(f"- {m.get('path')} (sha256 {m.get('sha256')})" for m in mocks),
        "contract_path": record.get("contract_path") or "none pinned",
        "account_payload": str(rd),
        "findings_path": str(rd / "artifacts" / task_id / "review-<launch_id>" / "findings.md"),
        "fast-path-line": "",
        "full-suite-step": _brief_full_suite_step(worktree, record["base_ref"], head),
        "prd-cap": str(ns.prd_cap or 2),
        "artifact-class": ns.artifact_class or "",
    }
    if ns.findings is not None:
        try:
            findings_bytes(ns.findings, state_root())
        except ValueError as exc:
            _require(False, f"--findings {exc}")
        values["findings_ref"] = ns.findings
    if ns.phase == "ship":
        values.update(_brief_ship_values(rd, record, ns, head, blocks, config))
    # The lead's done record is phase implement, and the harvester has no lead phase.
    tag_phase = spec["emit"] if ns.phase == "lead" else ns.phase
    values["lessons-step"] = _brief_fill(blocks[spec["lessons"]] + " " + blocks["lessons"],
                                         dict(values, phase=tag_phase))
    names = [BRIEF_LEAD_BLOCKS.get(n, n) if ns.phase == "lead" else n for n in spec["blocks"]]
    if mocks and ns.phase in BRIEF_MOCK_BLOCKS:
        names.insert(names.index("artifacts") + 1, BRIEF_MOCK_BLOCKS[ns.phase])
    if ns.phase == "plan" and BRIEF_MOCK_PLAN_MARK in focus:
        names.insert(names.index("plan-produce") + 1, "mocks-plan")
    if ns.phase == "implement":
        early = _brief_early_push(record, ns, repo_root, blocks, config)
        if early:
            blocks["early-push"] = early
            names.insert(names.index("ground-rules") + 1, "early-push")
    text = "\n\n".join(_brief_fill(blocks[name], values).rstrip("\n") if ns.phase == "lead"
                        else _brief_fill(blocks[name], values) for name in names)
    exempt = BRIEF_WORKER_FIELDS if ns.phase == "lead" else BRIEF_WORKER_FIELDS - BRIEF_LEAD_FIELDS
    left = set(BRIEF_TOKEN_RE.findall(text)) - exempt - {"<task-body>"}
    _require(not left, f"brief template left unfilled tokens: {', '.join(sorted(left))}")
    body = "\n\n".join(part for part in (focus, todo) if part)
    text = text.replace("<task-body>", body, 1) + "\n"
    if ns.phase == "ship":
        directive_re = re.compile(r"(?m)^(?:" + "|".join(OVERRIDE_DIRECTIVES) + "):")
        supplied = len(directive_re.findall(values["tier-lines"]))
        _require(len(directive_re.findall(text)) == supplied,
                 "the ship brief holds an override directive line that --owner-override did not supply")
    return agent, text


def branch_name(user: str, task_id: str, slug: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "-", slug.lower()).strip("-")[:32]
    return f"{user}/{task_id}/{s}"


def worktree_dirname(branch: str) -> str:
    return branch.replace("/", "+")


def valid_workspace_id(ws) -> bool:
    return isinstance(ws, str) and bool(ws) and bool(WORKSPACE_ID_RE.match(ws))


MESSAGING_SOCKET_DIRS = (
    re.compile(r"^/tmp/cc-socks(-\d+)?$"),
    re.compile(r"^/run/user/\d+/cc-socks$"),
    re.compile(r"^/data/data/com\.termux/files/usr/tmp/cc-socks(-\d+)?$"),
)
_SOCKET_BASENAME = re.compile(r"^(\d+)\.sock$")


def normalize_socket_path(path: str) -> str:
    """Lexical normalization only: collapse the macOS /private/tmp alias.
    Never resolves symlinks (a socket path is used exactly as published)."""
    if path.startswith("/private/tmp/"):
        return path[len("/private"):]
    return path


def validate_messaging_socket(path, expect_pid=None):
    """Shape-check an inbox socket path. Returns (normalized, pid, reason);
    reason == "ok" iff valid. Pure: touches no filesystem."""
    if not isinstance(path, str) or path == "":
        return None, None, "empty"
    if not path.startswith("/"):
        return None, None, "not-absolute"
    norm = normalize_socket_path(path)
    d, _, base = norm.rpartition("/")
    if not any(p.match(d) for p in MESSAGING_SOCKET_DIRS):
        return None, None, "dir-not-canonical"
    m = _SOCKET_BASENAME.match(base)
    if not m:
        return None, None, "basename-not-pid-sock"
    pid = int(m.group(1))
    if expect_pid is not None and pid != int(expect_pid):
        return None, None, "pid-mismatch"
    return norm, pid, "ok"


def valid_repo_slug(slug) -> bool:
    return bool(slug) and ".." not in slug and bool(REPO_SLUG_RE.match(slug))


def valid_task_id(tid) -> bool:
    return bool(tid) and ".." not in tid and bool(TASK_ID_RE.match(tid))


def contained(path, root) -> bool:
    try:
        rp = Path(path).resolve()
        rr = Path(root).resolve()
    except OSError:
        return False
    return rp == rr or rr in rp.parents


_HINTS = {"stopped", "blocked", "review-stopped"}
_AUTH = {
    "kickoff",
    "phase-advanced",
    "review-dispatched",
    "completed",
    "paused",
    "failed",
    "changes-requested",
    "reviewed",
    "abandoned",
    "merged",
}


def repo_dir(slug: str) -> Path:
    return state_root() / slug


def index_path(rd, ws) -> Path:
    return Path(rd) / "workspaces" / f"{ws}.json"


def events_path(rd, ws) -> Path:
    return Path(rd) / "workspaces" / f"{ws}.events.jsonl"


def now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


ALLOW_EDIT_MAX_MINUTES = 15
ALLOW_EDIT_MAX_EDITS = 10
ALLOW_EDIT_NOTE_MAX = 200
ORCH_EDITS_FILE = "orch-edits.jsonl"
ORCH_MARKER_FILE = "orch-edit-allow.json"


def _iso(epoch) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))


def allow_edit_marker(session_id, fence, minutes, max_edits, note, now=None) -> dict:
    """Build the short-lived marker read by orch_edit_guard.py."""
    now = time.time() if now is None else now
    expires = now + 60 * minutes
    return {"v": 1, "marker_id": secrets.token_hex(8), "session_id": session_id,
            "fence": int(fence), "ts": _iso(now), "minutes": int(minutes),
            "max_edits": int(max_edits), "expires_epoch": expires,
            "expires": _iso(expires), "note": (note or "")[:ALLOW_EDIT_NOTE_MAX]}


def append_orch_edit(rd, rec) -> bool:
    """Append an edit audit record through a no-follow payload parent."""
    path = Path(rd) / "tasks" / ORCH_EDITS_FILE
    try:
        create_payload_dir(path.parent)
        with coordination.payload_parent(path) as (parent, name):
            try:
                st = os.stat(name, dir_fd=parent, follow_symlinks=False)
            except FileNotFoundError:
                st = None
            if st is not None and not stat.S_ISREG(st.st_mode):
                return False
            fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NONBLOCK
                         | getattr(os, "O_NOFOLLOW", 0), 0o600, dir_fd=parent)
            try:
                data = (json.dumps(rec, separators=(",", ":")) + "\n").encode()
                return os.write(fd, data) == len(data)
            finally:
                os.close(fd)
    except (OSError, ValueError):
        return False


def write_json_atomic(path, data) -> None:
    with coordination.payload_parent(path, create=True) as (parent, name):
        atomic_json_at(parent, name, data)


def write_bytes_atomic(path, data) -> None:
    with coordination.payload_parent(path, create=True) as (parent, name):
        atomic_bytes_at(parent, name, data)


def read_payload_bytes(path):
    """Read a regular payload file without following any parent or file link."""
    with coordination.payload_parent(path) as (parent, name):
        fd = os.open(name, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0), dir_fd=parent)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError("payload must be a regular file")
            return stream.read()


def read_payload_text(path):
    return read_payload_bytes(path).decode("utf-8")


def payload_names(path):
    try:
        with coordination.payload_parent(Path(path) / ".listing") as (parent, _):
            return os.listdir(parent)
    except ValueError as exc:
        raise OSError("invalid payload directory") from exc


def payload_files(path, pattern):
    try:
        return [Path(path) / name for name in payload_names(path) if fnmatch.fnmatchcase(name, pattern)]
    except FileNotFoundError:
        return []


def task_record_files(tasks_dir):
    """Primary task records in tasks_dir, sorted. TASK_ID_RE admits no dot,
    so any dotted stem is a sidecar (.done, .review, .route, .repair2.route)."""
    return sorted(f for f in payload_files(tasks_dir, "*.json")
                  if "." not in f.name[: -len(".json")])


def create_payload_dir(path):
    with coordination.payload_parent(Path(path) / ".directory", create=True):
        pass


def artifact_blob_name(sha256):
    """Store filename for one artifact: the content digest alone. Fixed
    length, so a valid logical name (which lives only in the manifest) can
    never push the stored component past a filesystem's name limit, and
    versioned, so a re-emit that changes a name's content writes a NEW
    store file and the prior manifest's referenced bytes are never
    replaced in place -- an interruption at any point leaves the prior
    manifest fully consistent."""
    return sha256


def _read_fd_capped(fd, cap):
    """Read fd to EOF, refusing past cap bytes: a source that grows after
    its fstat size check must not bypass the memory bound mid-read."""
    chunks = []
    size = 0
    while True:
        chunk = os.read(fd, min(65536, cap + 1 - size))
        if not chunk:
            return b"".join(chunks)
        size += len(chunk)
        if size > cap:
            raise ValueError("source exceeds the size cap")
        chunks.append(chunk)


def _write_fd_all(fd, data):
    """Write ALL of data: os.write may write short, and a short write
    published as complete would store bytes disagreeing with their digest."""
    offset = 0
    while offset < len(data):
        offset += os.write(fd, data[offset:])


def append_payload(path, data):
    with coordination.payload_parent(path, create=True) as (parent, name):
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0), 0o600, dir_fd=parent)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ValueError("payload must be a regular file")
            _write_fd_all(fd, data)
        finally:
            os.close(fd)


def read_index(rd, ws):
    if not valid_workspace_id(ws):
        return None
    p = index_path(rd, ws)
    try:
        if p.is_symlink() or not contained(p, state_root()):
            return None
        data = json.loads(read_payload_text(p))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def read_config(rd):
    p = Path(rd) / "config.json"
    try:
        if p.is_symlink() or not contained(p, state_root()):
            return {}
        cfg = json.loads(read_payload_text(p))
    except (OSError, ValueError):
        return {}
    return cfg if isinstance(cfg, dict) else {}


CONTEXT_FRESH_SECS = 600
_CONTEXT_SESSION_RE = re.compile(r"[A-Za-z0-9-]{1,64}\Z")


def context_dir():
    """Where statusline.js records host-reported context fill. Same base as
    state_root() without a payload selection, which is the formula the
    statusline uses."""
    base = os.environ.get("CLAUDE_CONFIG_DIR") or str(Path.home().resolve() / ".claude")
    return coordination.payload_path(base) / "herdr-orch" / "context"


def context_record_path(session):
    return context_dir() / f"{session}.json"


def _read_context_record(session):
    """This session's parsed context record, or None when the id is invalid
    and the record is missing, oversized, malformed or foreign."""
    if not isinstance(session, str) or not _CONTEXT_SESSION_RE.fullmatch(session):
        return None
    try:
        raw = read_payload_bytes(context_record_path(session))
        rec = json.loads(raw) if len(raw) <= 4096 else None
    except (OSError, ValueError):
        return None
    if not isinstance(rec, dict) or rec.get("session_id") != session:
        return None
    return rec


def recorded_launch_profile(session):
    """(model, effort) the host last reported for this session, each None
    unless it passes the allowlist. Age is not checked."""
    rec = _read_context_record(session) or {}
    model, effort = rec.get("model"), rec.get("effort")
    if not (isinstance(model, str) and ROLLOVER_MODEL_RE.fullmatch(model)):
        model = None
    if effort not in EFFORT_LEVELS:
        effort = None
    return model, effort


def fresh_used_pct(session, now=None):
    """(used_pct, ts) from this session's fresh context record, else None.
    A stale, foreign, oversized or malformed record yields None."""
    rec = _read_context_record(session)
    if rec is None:
        return None
    used, ts = rec.get("used_pct"), rec.get("ts")
    if not isinstance(used, int) or isinstance(used, bool) or not 0 <= used <= 100:
        return None
    if not isinstance(ts, (int, float)) or isinstance(ts, bool):
        return None
    now = time.time() if now is None else now
    if not now - CONTEXT_FRESH_SECS <= ts <= now + 60:
        return None
    return used, ts


def rollover_due(rd, session, now=None):
    """(used_pct, threshold) when config.json opts in with a valid rollover_pct
    and this session's fresh context record has reached it, else None. No key
    or an invalid one means no rollover (the director auto-compacts). A stale,
    foreign, oversized or malformed record never triggers; the model never
    writes the record."""
    pct = read_config(rd).get("rollover_pct")
    if not isinstance(pct, int) or isinstance(pct, bool) or not 10 <= pct <= 95:
        return None
    fresh = fresh_used_pct(session, now)
    if fresh is None:
        return None
    return (fresh[0], pct) if fresh[0] >= pct else None


CONTEXT_PRUNE_LIMIT = 64
_CONTEXT_FILE_RE = re.compile(
    r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.json(\.[0-9]+\.tmp)?\Z")


def prune_context_records(now=None, keep=None, limit=CONTEXT_PRUNE_LIMIT) -> int:
    """Unlink context records and orphaned writer temp files older than
    CONTEXT_FRESH_SECS. A stale record is already inert for rollover_due, so
    removal changes no decision. Bounded, no-follow, never raises."""
    now = time.time() if now is None else now
    d = context_dir()
    try:
        names = sorted(payload_names(d))
    except OSError:
        return 0
    removed = 0
    for name in names:
        if removed >= limit:
            break
        m = _CONTEXT_FILE_RE.fullmatch(name)
        if not m or m.group(1) == keep:
            continue
        try:
            with coordination.payload_parent(d / name) as (parent, base):
                st = os.stat(base, dir_fd=parent, follow_symlinks=False)
                if not stat.S_ISREG(st.st_mode) or st.st_mtime >= now - CONTEXT_FRESH_SECS:
                    continue
                os.unlink(base, dir_fd=parent)
        except (OSError, ValueError):
            continue
        removed += 1
    return removed


def read_capabilities(rd, session_id):
    """Validated 'available' dict, or None if the map is absent, unreadable,
    malformed, or stamped with a different session (stale)."""
    p = Path(rd) / "capabilities.json"
    try:
        if p.is_symlink() or not contained(p, state_root()):
            return None
        cap = json.loads(read_payload_text(p))
    except (OSError, ValueError):
        return None
    if not valid_capabilities(cap, session_id):
        return None
    return cap.get("available")


def append_event(rd, ws, event, **fields) -> bool:
    if not valid_workspace_id(ws):
        return False
    p = events_path(rd, ws)
    rec = {"v": 1, "ts": now_iso(), "workspace_id": ws, "event": event}
    rec.update(fields)
    line = json.dumps(rec, separators=(",", ":")) + "\n"
    try:
        append_payload(p, line.encode())
    except (OSError, ValueError):
        return False
    return True


WAKE_EVENTS = frozenset({"stopped", "blocked", "review-stopped"})
CEO_WAKE_EVENT = "ceo-notice"   # sent only by the ceo-notice verb, never by a worker hook
WAKE_BUDGET_SECS = 2.0       # one monotonic deadline across connect + send
WAKE_CONNECT_TIMEOUT = 1.0
WAKE_HEARTBEAT_STALE_SECS = 900
WAKE_HEARTBEAT_SKEW_SECS = 300
_lstat = os.lstat      # test seams (monkeypatched by the suite)
_geteuid = os.geteuid


def wake_line(repo_slug, ws, event, ts=None, nonce=None) -> str:
    """One newline-terminated stream-json user message: the closed-vocabulary
    wake the hook pushes to the orchestrator's inbox. nonce keeps two wakes
    in one second from being byte-identical (receiver dedupes repeats)."""
    if ts is None:
        ts = int(time.time())
    if nonce is None:
        nonce = secrets.token_hex(4)
    content = (f"herdr-wake v=1 repo={repo_slug} workspace={ws} event={event} "
               f"ts={ts} nonce={nonce}")
    msg = {"type": "user", "message": {"role": "user", "content": content}}
    return json.dumps(msg, separators=(",", ":")) + "\n"


def heartbeat_reason(hb, now) -> str:
    """"ok" when an owner heartbeat is fresh, else the refusal reason
    ("stale-heartbeat" is the one post_wake proves liveness past)."""
    if isinstance(hb, bool) or not isinstance(hb, (int, float)) or not math.isfinite(hb):
        return "bad-heartbeat"
    if now - hb > WAKE_HEARTBEAT_STALE_SECS:
        return "stale-heartbeat"
    if hb - now > WAKE_HEARTBEAT_SKEW_SECS:
        return "future-heartbeat"
    return "ok"


_PID_SETTLED = "pid-settled"   # alive and confirmed, or not judgeable: stop judging


def _pid_gone_reason(pid, recorded_start, timeout=5):
    """pid-dead or pid-recycled when pid is provably not the process that
    recorded recorded_start; _PID_SETTLED when it is confirmed the same or
    cannot be judged; None when alive but identity is unconfirmed."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return "pid-dead"
    except PermissionError:
        pass
    except (OSError, OverflowError):
        return _PID_SETTLED
    if not isinstance(recorded_start, str) or timeout <= 0:
        return None
    current = coordination.process_start_id(pid, timeout=timeout)
    if isinstance(current, str):
        if recorded_start == current:
            return _PID_SETTLED
        # linux: versus ps: is a probe change, not a different process.
        if recorded_start.split(":", 1)[0] == current.split(":", 1)[0]:
            return "pid-recycled"
    return None


def post_wake(rd, ws, event, own_socket="", now=None) -> str:
    """Push one wake line to the owning orchestrator's inbox socket named in
    owner.json. Every guard returns a distinct reason and sends nothing; only
    "sent" means a line left this process. A stale heartbeat still delivers
    to a live holder. Never raises; 2s wall budget."""
    if event not in WAKE_EVENTS and event != CEO_WAKE_EVENT:
        return "bad-event"
    repo_slug = os.path.basename(str(rd))
    if not valid_repo_slug(repo_slug) or not valid_workspace_id(ws):
        return "bad-id"   # keeps the wire content inside the \S+ grammar
    deadline = time.monotonic() + WAKE_BUDGET_SECS
    try:
        owner = json.loads(read_payload_text(_owner_path(rd)))
    except (FileNotFoundError, NotADirectoryError):
        return "no-owner"
    except (OSError, ValueError):
        return "bad-owner"
    if not isinstance(owner, dict):
        return "bad-owner"
    sock_path = owner.get("messaging_socket")
    if not isinstance(sock_path, str) or not sock_path:
        return "no-socket"
    now = time.time() if now is None else now
    reason = heartbeat_reason(owner.get("heartbeat_ts"), now)
    if reason not in ("ok", "stale-heartbeat"):
        return reason
    stale = reason == "stale-heartbeat"   # an idle director is alive: prove the pid, not the age
    pid = owner.get("pid")
    if isinstance(pid, str) and pid.isdigit():
        pid = int(pid)   # legacy records written by the pre-flag CLI
    if isinstance(pid, bool) or not isinstance(pid, int):
        return "bad-pid"
    norm, _pid, reason = validate_messaging_socket(sock_path, expect_pid=pid)
    if reason != "ok":
        return "bad-path"
    if own_socket and normalize_socket_path(own_socket) == norm:
        return "own-socket"
    if stale:
        gone = _pid_gone_reason(pid, owner.get("pid_start"),
                                timeout=deadline - time.monotonic())
        if gone in ("pid-dead", "pid-recycled"):
            return gone
    try:
        st_sock = _lstat(norm)
        st_dir = _lstat(norm.rpartition("/")[0])
    except OSError:
        return "not-a-socket"
    if not stat.S_ISSOCK(st_sock.st_mode):
        return "not-a-socket"
    uid = _geteuid()
    if st_sock.st_uid != uid or st_dir.st_uid != uid:
        return "bad-owner-uid"
    if stat.S_IMODE(st_dir.st_mode) & 0o077:
        return "bad-dir-mode"
    line = wake_line(repo_slug, ws, event).encode()
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    except OSError:
        return "connect-failed"
    try:
        s.settimeout(min(WAKE_CONNECT_TIMEOUT, max(0.05, deadline - time.monotonic())))
        try:
            s.connect(norm)
        except OSError:
            return "connect-failed"
        s.settimeout(max(0.05, deadline - time.monotonic()))
        try:
            s.sendall(line)
        except OSError:
            return "send-failed"
        return "sent"
    finally:
        try:
            s.close()
        except OSError:
            pass


WAKE_RETRY_DELAYS = (0.25, 0.75)
_TRANSIENT_WAKE_REASONS = frozenset({"connect-failed", "send-failed"})
_sleep = time.sleep   # test seam


def deliver_wake(rd, ws, event, own_socket="") -> str:
    """post_wake with two bounded retries on transient failures. Never raises."""
    reason = "send-failed"
    for delay in (0.0, *WAKE_RETRY_DELAYS):
        if delay:
            _sleep(delay)
        try:
            reason = post_wake(rd, ws, event, own_socket=own_socket)
        except Exception:  # noqa: BLE001 -- a hook must never raise
            reason = "send-failed"
        if reason not in _TRANSIENT_WAKE_REASONS:
            return reason
    return reason


def wake_for_event(rd, ws, task_id, event, own_socket="", now=None):
    """Decide, deliver, then write the marker once. None when no push was due.

    The marker's `records` advance only on `sent`, so an undelivered record
    change is retried by the next call and stays visible to the backstop.
    """
    now = time.time() if now is None else now
    prior = read_wake_marker(rd, ws)
    push, advanced = wake_decision(prior, event, record_fingerprint(rd, task_id), now)
    if not push:
        return None
    reason = deliver_wake(rd, ws, event, own_socket)
    base = advanced if reason == "sent" else {**prior, "v": 2}
    write_wake_marker(rd, ws, {**base, "last_delivery": {
        "event": event, "reason": reason, "ts": int(now)}})
    append_wake_log(rd, ws, event, reason)
    return reason


_RECORD_SUFFIXES = (".done.json", ".review.json", ".ship.md")


def wake_marker_path(rd, ws) -> Path:
    return Path(rd) / "workspaces" / f"{ws}.wake.json"


def wake_log_path(rd, ws) -> Path:
    return Path(rd) / "workspaces" / f"{ws}.wake.jsonl"


def append_wake_log(rd, ws, event, reason) -> bool:
    """One diagnostic line per delivery attempt. Never raises. Nothing reads
    it for a decision; the marker's last_delivery is the delivery record."""
    if not valid_workspace_id(ws):
        return False
    rec = {"v": 1, "ts": now_iso(), "event": event, "reason": reason}
    try:
        append_payload(wake_log_path(rd, ws),
                        (json.dumps(rec, separators=(",", ":")) + "\n").encode())
    except (OSError, ValueError):
        return False
    return True


def _empty_marker() -> dict:
    return {"v": 2, "records": {}, "last_push": {}}


def read_wake_marker(rd, ws) -> dict:
    """Never raises. A missing, unreadable, malformed, or non-v2 marker reads
    as empty, which biases toward pushing -- a spurious wake costs one cheap
    check-in, a lost one stalls a task. A v1 marker was written before the
    hook delivered, so it never counts as delivery evidence."""
    if not valid_workspace_id(ws):
        return _empty_marker()
    try:
        data = json.loads(read_payload_text(wake_marker_path(rd, ws)))
    except (OSError, ValueError):
        return _empty_marker()
    if not isinstance(data, dict) or data.get("v") != 2:
        return _empty_marker()
    out = _empty_marker()
    for key in ("records", "last_push", "last_delivery"):
        value = data.get(key)
        if isinstance(value, dict):
            out[key] = value
    return out


def write_wake_marker(rd, ws, marker) -> bool:
    if not valid_workspace_id(ws):
        return False
    try:
        write_json_atomic(wake_marker_path(rd, ws), marker)
    except (OSError, ValueError):
        return False
    return True


def record_fingerprint(rd, task_id) -> dict:
    """{path: [mtime_ns, size]} for the task's own three completion sidecars.
    An absent path is OMITTED, never recorded as None -- the one-directional
    predicate in wake_decision matches watch_changed only under that shape."""
    out = {}
    if not valid_task_id(task_id):
        return out
    d = Path(rd) / "tasks"
    for suffix in _RECORD_SUFFIXES:
        p = d / f"{task_id}{suffix}"
        try:
            with coordination.payload_parent(p) as (parent, basename):
                st = os.stat(basename, dir_fd=parent, follow_symlinks=False)
            if not stat.S_ISREG(st.st_mode):
                continue
        except (OSError, ValueError):
            continue
        out[str(p)] = [st.st_mtime_ns, st.st_size]
    return out


def wake_decision(marker, event, fingerprint, now):
    """Decide whether this hint earns a wake push. Pure; clock injected.

    Every blocking notification and every completion-record change pushes.
    Returns (push, new_marker); `records` advances only on a push, and the
    caller writes the new marker only after a `sent` delivery.
    """
    if isinstance(marker, dict):
        records = marker.get("records") if isinstance(marker.get("records"), dict) else {}
        last_push = marker.get("last_push") if isinstance(marker.get("last_push"), dict) else {}
    else:
        records, last_push = {}, {}
    new = {"v": 2, "records": dict(records), "last_push": dict(last_push)}
    if event == "blocked":
        return True, new
    if event not in ("stopped", "review-stopped"):
        return False, new
    if not any(records.get(k) != v for k, v in fingerprint.items()):
        return False, new
    # Merge, not replace: a key the fingerprint no longer carries stays, so a
    # deletion never signals and a later recreate does.
    new["records"] = {**records, **fingerprint}
    new["last_push"] = {**last_push, event: now}
    return True, new


def parse_events(lines):
    out = []
    for ln in lines:
        ln = ln.strip()
        if not ln:
            continue
        try:
            rec = json.loads(ln)
        except ValueError:
            continue
        if not isinstance(rec, dict) or rec.get("v") != 1:
            continue
        out.append(rec)
    return out


def fold_status(events):
    """Latest authoritative event wins; last hint is surfaced separately."""
    authoritative = None
    last_hint = None
    for rec in events:
        ev = rec.get("event")
        if ev in _AUTH:
            authoritative = ev
        elif ev in _HINTS:
            last_hint = ev
    return {"authoritative": authoritative, "last_hint": last_hint}


USAGE_COUNTS = ("input_tokens", "output_tokens", "cache_read_input_tokens",
                "cache_creation_input_tokens", "turns")
USAGE_MAX_RUNS = 64
USAGE_MAX_COST_USD = 1_000_000
USAGE_MAX_JSON = 64 * 1024
_USAGE_RUN_RE = re.compile(r"[A-Za-z0-9_-]{8,64}\Z")
_USAGE_AGENT_RE = re.compile(r"[A-Za-z0-9_-]{1,64}\Z")


def usage_path(rd, task_id) -> Path:
    return Path(rd) / "tasks" / f"{task_id}.usage.json"


def _count_ok(v):
    return isinstance(v, int) and not isinstance(v, bool) and v >= 0


def _cost_ok(v):
    return v is None or (isinstance(v, (int, float)) and not isinstance(v, bool)
                         and 0 <= v <= USAGE_MAX_COST_USD)


def _usage_agents_ok(agents):
    if not isinstance(agents, dict) or not 1 <= len(agents) <= 256:
        return False
    for key, val in agents.items():
        if not isinstance(key, str) or not _USAGE_AGENT_RE.fullmatch(key):
            return False
        if not isinstance(val, dict) or set(val) != set(USAGE_COUNTS):
            return False
        if not all(_count_ok(val[k]) for k in USAGE_COUNTS):
            return False
    return True


def parse_usage_snapshot(raw):
    """Validated snapshot dict from the --json text; exit 2 on any violation."""
    _require(isinstance(raw, str) and len(raw.encode()) <= USAGE_MAX_JSON, "snapshot too large")
    try:
        snap = json.loads(raw)
    except ValueError:
        _require(False, "snapshot is not JSON")
    _require(isinstance(snap, dict) and set(snap) == {"v", "run", "seq", "cost_usd_estimate", "agents"},
             "snapshot keys are wrong")
    _require(snap["v"] == 1 and not isinstance(snap["v"], bool), "unsupported snapshot version")
    _require(isinstance(snap["run"], str) and bool(_USAGE_RUN_RE.fullmatch(snap["run"])), "invalid run id")
    _require(_count_ok(snap["seq"]) and snap["seq"] >= 1, "invalid seq")
    _require(_cost_ok(snap["cost_usd_estimate"]), "invalid cost estimate")
    _require(_usage_agents_ok(snap["agents"]), "invalid agents")
    return snap


def read_usage_doc(rd, task_id):
    """(doc, state): state is "missing", "ok" or "bad" (unreadable or malformed)."""
    p = usage_path(rd, task_id)
    try:
        raw = read_payload_text(p)
    except FileNotFoundError:
        return None, "missing"
    except (OSError, ValueError):
        return None, "bad"
    try:
        doc = json.loads(raw)
    except ValueError:
        return None, "bad"
    if not isinstance(doc, dict) or doc.get("v") != 1 or not isinstance(doc.get("runs"), dict):
        return None, "bad"
    for run in doc["runs"].values():
        if (not isinstance(run, dict) or not _cost_ok(run.get("cost_usd_estimate"))
                or not _usage_agents_ok(run.get("agents"))
                or not isinstance(run.get("seq"), int) or isinstance(run.get("seq"), bool)
                or not isinstance(run.get("launch_id"), str)
                or not isinstance(run.get("session_id"), str)):
            return None, "bad"
    return doc, "ok"


def usage_fold(doc):
    """Sum every run's agents; subagents are counted as distinct non-main keys."""
    fold = {k: 0 for k in USAGE_COUNTS}
    names = set()
    cost, unknown = 0.0, 0
    for run in doc["runs"].values():
        for name, counts in run["agents"].items():
            for k in USAGE_COUNTS:
                fold[k] += counts[k]
            if name != "main":
                names.add(name)
        if run.get("cost_usd_estimate") is None:
            unknown += 1
        else:
            cost += run["cost_usd_estimate"]
    fold.update(runs=len(doc["runs"]), agents=len(names),
                cost_usd_estimate=round(cost, 4), unknown_cost_runs=unknown)
    return fold


def task_usage(rd, task_id):
    """The task's usage fold, None with no sidecar, or an unreadable marker."""
    doc, state = read_usage_doc(rd, task_id)
    if state == "missing":
        return None
    return usage_fold(doc) if state == "ok" else {"error": "unreadable"}


SPEND_KEYS = ("usd", "turns", "launches", "unknown_cost_launches", "skipped_lines")


def spend_path(rd, task_id) -> Path:
    return Path(rd) / "tasks" / f"{task_id}.spend.jsonl"


def append_spend(rd, task_id, rec) -> None:
    """Append one ledger line. Raises OSError on failure (caller maps it)."""
    p = spend_path(rd, task_id)
    try:
        append_payload(p, (json.dumps(rec) + "\n").encode())
    except ValueError as exc:
        raise OSError("invalid spend payload") from exc


def valid_mech_agent(agent, task_id) -> bool:
    """agent is the canonical agent_name("mech", task_id) or one of its
    collision variants -2..-9 (same truncation rule as agent_name)."""
    base = agent_name("mech", task_id)
    if agent == base:
        return True
    for n in range(2, 10):
        suffix = f"-{n}"
        if agent == base[: 32 - len(suffix)] + suffix:
            return True
    return False


THINK_KINDS = ("triage", "decompose", "incident", "other")
THINK_ID_RE = re.compile(r"think-(triage|decompose|incident|other)-\d{14}(-2)?\Z")
THINK_REASONS = ("max_turns", "max_budget", "timeout", "no_answer", "error")


def valid_think_id(tid) -> bool:
    return isinstance(tid, str) and len(tid) <= 32 and bool(THINK_ID_RE.match(tid))


def think_kind(tid) -> str:
    return tid.split("-")[1]


def _s(mx):
    return {"type": "string", "minLength": 1, "maxLength": mx}


THINK_SCHEMA = {
    "type": "object", "additionalProperties": False,
    "properties": {
        "recommendation": _s(500),
        "rationale": _s(4000),
        "options": {"type": "array", "minItems": 2, "maxItems": 4, "items": {
            "type": "object", "additionalProperties": False,
            "properties": {"label": _s(80), "summary": _s(1000), "tradeoffs": _s(1000),
                           "risk": {"type": "string", "enum": ["low", "medium", "high"]}},
            "required": ["label", "summary", "tradeoffs", "risk"]}},
        "confidence": {"type": "string", "enum": ["low", "medium", "high"]},
        "open_questions": {"type": "array", "maxItems": 10, "items": _s(300)},
        "evidence": {"type": "array", "maxItems": 20, "items": _s(300)},
    },
    "required": ["recommendation", "rationale", "options", "confidence"],
}


def _check_schema(obj, schema, path="$"):
    """Minimal checker for the subset THINK_SCHEMA uses: object/array/string,
    properties, required, additionalProperties:false, enum, min/maxItems,
    min/maxLength. Returns the first violation as a string, else None."""
    t = schema.get("type")
    if t == "object":
        if not isinstance(obj, dict):
            return f"{path}: expected object"
        props = schema.get("properties", {})
        for k in schema.get("required", []):
            if k not in obj:
                return f"{path}: missing {k}"
        if schema.get("additionalProperties") is False:
            extra = set(obj) - set(props)
            if extra:
                return f"{path}: unexpected keys {sorted(extra)}"
        for k, sub in props.items():
            if k in obj:
                err = _check_schema(obj[k], sub, f"{path}.{k}")
                if err:
                    return err
        return None
    if t == "array":
        if not isinstance(obj, list):
            return f"{path}: expected array"
        if "minItems" in schema and len(obj) < schema["minItems"]:
            return f"{path}: fewer than {schema['minItems']} items"
        if "maxItems" in schema and len(obj) > schema["maxItems"]:
            return f"{path}: more than {schema['maxItems']} items"
        for i, item in enumerate(obj):
            err = _check_schema(item, schema["items"], f"{path}[{i}]")
            if err:
                return err
        return None
    if t == "string":
        if not isinstance(obj, str):
            return f"{path}: expected string"
        if "enum" in schema and obj not in schema["enum"]:
            return f"{path}: not one of {schema['enum']}"
        if len(obj) < schema.get("minLength", 0):
            return f"{path}: too short"
        if len(obj) > schema.get("maxLength", 10 ** 9):
            return f"{path}: too long"
        return None
    return f"{path}: unsupported schema type {t}"


def valid_think_answer(obj):
    return _check_schema(obj, THINK_SCHEMA)


THINK_ADD_DIRS = ("tasks", "think")
THINK_RETRY_FLOOR_USD = 0.25

THINK_LOST_GRACE_SECS = 120


def think_dir(rd) -> Path:
    return Path(rd) / "think"


def _parse_iso(ts):
    try:
        return datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    except (TypeError, ValueError):
        return None


def _v1(rec) -> bool:
    return isinstance(rec, dict) and rec.get("v") == 1 and not isinstance(rec.get("v"), bool)


def valid_launch_record(rec, tid) -> bool:
    """Validate thinker schema; legacy repo_slug/pid are optional, checked if set."""
    if not (_v1(rec) and rec.get("think_id") == tid and valid_think_id(tid)):
        return False
    if rec.get("kind") != think_kind(tid):
        return False
    if rec.get("task_id") is not None and not valid_task_id(rec.get("task_id")):
        return False
    if rec.get("model") not in ROLE_ALIASES["think"] or rec.get("effort") not in THINK_EFFORTS:
        return False
    caps = rec.get("caps")
    if not isinstance(caps, dict) or any(k not in caps or _cap_error(k, caps[k]) for k in MECH_BOUNDS):
        return False
    retry = tid.endswith("-2")
    if rec.get("attempt") != (2 if retry else 1) or isinstance(rec.get("attempt"), bool):
        return False
    if rec.get("parent") != (tid[:-2] if retry else None):
        return False
    if "repo_slug" in rec and not valid_repo_slug(rec["repo_slug"]):
        return False
    if "pid" in rec and (type(rec["pid"]) is not int or rec["pid"] < 1):
        return False
    return _parse_iso(rec.get("started")) is not None


def valid_answer_record(rec, tid) -> bool:
    if not (_v1(rec) and rec.get("think_id") == tid):
        return False
    status = rec.get("status")
    cost, turns = rec.get("total_cost_usd"), rec.get("num_turns")
    if not (_finite_nonneg(cost) and _finite_nonneg(turns, True)):
        return False
    if _parse_iso(rec.get("started")) is None:
        return False
    if status == "answered":
        return rec.get("reason") is None and valid_think_answer(rec.get("answer")) is None
    if status == "unanswered":
        return rec.get("reason") in THINK_REASONS and rec.get("answer") is None
    return False


def think_scan(rd, now_ts):
    """Validated launch and answer records under think/, plus live/lost lists
    computed from each launch record's own timeout (spec 4.4). Invalid files
    are skipped and counted; a malformed launch record is listed in
    `corrupt` (liveness cannot be judged -> run-think refuses); a launch
    with an invalid answer file stays live regardless of age. Never raises."""
    out = {"launches": [], "answers": {}, "live": [], "lost": [], "skipped_files": 0, "corrupt": []}
    d = think_dir(rd)
    try:
        names = sorted(payload_names(d))
    except OSError:
        return out
    launched = set()
    answer_present = set()
    for name in names:
        if name.endswith(".launch.json"):
            tid = name[: -len(".launch.json")]
            if not valid_think_id(tid):
                out["corrupt"].append(tid)          # unknown stem: liveness cannot be judged
                continue
            try:
                rec = json.loads(read_payload_text(d / name))
            except (OSError, ValueError):
                rec = None
            if valid_launch_record(rec, tid):
                out["launches"].append(rec)
                launched.add(tid)
            else:
                out["corrupt"].append(tid)          # listed, not counted as skipped
    for name in names:
        if name.endswith(".answer.json"):
            tid = name[: -len(".answer.json")]
            if not valid_think_id(tid):
                out["skipped_files"] += 1
                continue
            answer_present.add(tid)
            try:
                rec = json.loads(read_payload_text(d / name))
            except (OSError, ValueError):
                rec = None
            if tid in launched and valid_answer_record(rec, tid):
                out["answers"][tid] = rec
            else:
                out["skipped_files"] += 1
    now = _parse_iso(now_ts)
    for rec in out["launches"]:
        tid = rec["think_id"]
        if tid in out["answers"]:
            continue
        if tid in answer_present:
            out["live"].append(tid)          # invalid answer file: leave the launch live
            continue
        started = _parse_iso(rec["started"])
        to = rec["caps"]["timeout_secs"]
        if now is not None and (now - started).total_seconds() <= to + THINK_LOST_GRACE_SECS:
            out["live"].append(tid)
        else:
            out["lost"].append(tid)
    return out


def think_usd_today(scan, today_prefix) -> float:
    """Committed spend for the UTC day (spec 4.1 reservation semantics): per
    launch record started today, the answer's numeric total_cost_usd when
    one exists, else the launch's reserved caps.max_budget_usd."""
    total = 0.0
    for launch in scan["launches"]:
        if not launch["started"].startswith(today_prefix):
            continue
        ans = scan["answers"].get(launch["think_id"])
        cost = (ans or {}).get("total_cost_usd")
        total += cost if (ans is not None and cost is not None) else launch["caps"]["max_budget_usd"]
    return round(total, 4)


def publish_exclusive(path, data) -> bool:
    """Create `path` with the JSON content or do nothing. Same-directory temp,
    fsync, then os.link (fails if the target exists -- never a replace); the
    temp is always removed, so a failure leaves no partial target."""
    try:
        with coordination.payload_parent(path) as (parent, name):
            atomic_json_at(parent, name, data, exclusive=True)
        return True
    except (OSError, ValueError):
        return False


@contextlib.contextmanager
def think_lock(rd):
    """Persistent liveness/budget lock; acquire after owner, release for models."""
    with coordination.ordered_lock(think_dir(rd) / ".lock", "think"):
        yield


THINK_TOOLS = "Read,Glob,Grep"


def think_outcome(subtype, result):
    """(status, reason, answer, errors) per spec 4.6."""
    errors = result_errors(result)
    if subtype in _CAP_SUBTYPES:
        return "unanswered", _CAP_SUBTYPES[subtype], None, errors
    if subtype == "timeout":
        return "unanswered", "timeout", None, errors
    if subtype == "success":
        answer = (result or {}).get("structured_output")
        err = valid_think_answer(answer)
        if err is None:
            return "answered", None, answer, errors
        return "unanswered", "no_answer", None, [err] + errors
    return "unanswered", "error", None, errors


def run_think(rd, a, question, launch, add_dirs) -> int:
    """Spec 4.7 steps 4-6, after the handler published the launch record
    under the lock. Exit 0 answer published; 3 answer could not be
    published (the launch record stays and reads as lost)."""
    caps = launch["caps"]
    argv = ["claude", "--model", a.model, "--effort", a.effort, "--permission-mode", "dontAsk",
            "--name", a.think_id, "-p", "--output-format", "json",
            "--json-schema", json.dumps(THINK_SCHEMA, separators=(",", ":")),
            "--max-turns", str(caps["max_turns"]), "--max-budget-usd", str(caps["max_budget_usd"]),
            "--restricted", "--strict-mcp-config", "--tools", THINK_TOOLS]
    for ad in add_dirs:
        argv += ["--add-dir", ad]
    subtype, result, exit_code = run_headless(argv, a.cwd, question, caps["timeout_secs"])
    status, reason, answer, errors = think_outcome(subtype, result)
    used = models_used(result)
    downgrade = is_downgrade(used, a.model)
    if downgrade and status == "answered":
        status, reason, answer = "unanswered", "error", None

    def _num(k, integer=False):
        v = (result or {}).get(k)
        return v if _finite_nonneg(v, integer) else None

    denials = (result or {}).get("permission_denials")
    rec = {"v": 1, "think_id": a.think_id, "kind": a.kind, "task_id": a.task_id,
           "repo_slug": a.repo_slug, "model": a.model, "effort": a.effort,
           "caps": caps, "attempt": launch["attempt"], "parent": launch["parent"],
           "status": status, "reason": reason, "answer": answer,
           "subtype": subtype, "is_error": bool((result or {}).get("is_error", subtype != "success")),
           "num_turns": _num("num_turns", True), "total_cost_usd": _num("total_cost_usd"),
           "duration_ms": _num("duration_ms", True), "models_used": used, "downgrade": downgrade,
           "model_attributable": model_attributable(subtype, downgrade, errors, a.model),
           "permission_denials": len(denials) if isinstance(denials, list) else 0,
           "errors": errors, "exit_code": exit_code,
           "session_id": (result or {}).get("session_id"), "started": launch["started"], "ts": now_iso()}
    try:
        with owner_transaction(rd, a.session, a.fence), think_lock(rd):
            if not publish_exclusive(think_dir(rd) / f"{a.think_id}.answer.json", rec):
                sys.stderr.write("[X] cannot publish the answer file\n")
                return 3
    except (OSError, ValueError):
        sys.stderr.write("[X] owner changed; answer not published\n")
        return 3
    return 0


def parse_claude_result(stdout: str):
    """The single result object from `claude -p --output-format json`, or
    None. Tolerates leading noise by scanning lines from the end."""
    for candidate in [stdout] + list(reversed(stdout.splitlines())):
        try:
            obj = json.loads(candidate)
        except ValueError:
            continue
        if isinstance(obj, dict) and obj.get("type") == "result":
            return obj
    return None


def models_used(result) -> list:
    mu = (result or {}).get("modelUsage")
    return sorted(mu.keys()) if isinstance(mu, dict) else []


def is_downgrade(models: list, alias: str) -> bool:
    """True when the CLI reports models and none belong to the requested
    alias family (alias is a substring of every model id in its family)."""
    return bool(models) and not any(alias in m for m in models)


def result_errors(result) -> list:
    """The result's errors[] as a bounded list of strings (non-strings dropped,
    each clipped, at most _ERRORS_MAX) -- persisted so the orchestrator can
    judge model-attributability without the transcript."""
    errs = (result or {}).get("errors")
    if not isinstance(errs, list):
        return []
    return [e[:_ERROR_LEN] for e in errs if isinstance(e, str)][:_ERRORS_MAX]


def model_attributable(subtype, downgrade, errors, alias) -> bool:
    """Spec s4 within-role fallback trigger: a downgrade, or an execution
    error whose text names the alias or 'model'."""
    if downgrade:
        return True
    if subtype != "error_during_execution":
        return False
    text = " ".join(errors).lower()
    return alias in text or "model" in text


def own_launch_record(done, workspace, agent, launch_id, start_ts) -> bool:
    if not isinstance(done, dict):
        return False
    if done.get("workspace_id") != workspace or done.get("agent") != agent:
        return False
    if "launch_id" in done:
        return done.get("launch_id") == launch_id
    ts = done.get("ts")
    return isinstance(ts, str) and ts >= start_ts


def wrapper_outcome(subtype, head_sha, base_sha, dirty):
    """(outcome, reason) for a launch whose worker left no record."""
    if subtype in _CAP_SUBTYPES:
        return "paused", _CAP_SUBTYPES[subtype]
    if subtype == "timeout":
        return "paused", "timeout"
    if subtype == "success":
        return "paused", "no_emit"
    usable = head_sha is not None and head_sha != base_sha and not dirty
    return ("paused" if usable else "failed"), "error"


def _selected_headless_environment(cwd):
    selection = _PAYLOAD_SELECTION.get()
    if selection is None:
        return None
    actual = repository_context(cwd)
    if actual["repo_id"] != selection["context"]["repo_id"]:
        raise ValueError("headless launch repository does not match selected repository")
    scope = selection["scope"]
    actual_scope = account_scope(cwd, "claude", personal=scope["kind"] == "personal")
    if actual_scope["account_id"] != scope["account_id"]:
        raise ValueError("headless launch account does not match the actual checkout")
    child_env = dict(os.environ)
    agent_runtime._apply_launch_environment(child_env, scope)
    return child_env


def run_headless(argv, cwd, stdin_text, timeout_secs):
    """Run `claude -p` with the text on stdin in its own process group; kill
    the group on timeout. (subtype, result, exit_code) where subtype is
    'timeout', 'unparseable', or the result's subtype.

    Unlike run_bounded, the pane identity is NOT stripped here: a `-p`
    one-shot child has no further turn in which to act on a stop-hook
    nudge, so the co-review-helper risk strip_pane_identity defends against
    does not apply, and its callers (run_mech's legacy Claude worker,
    run_think) are never indexed by the stop gate regardless. A legacy
    mech worker's OWN emit-done call (per its brief) needs the inherited
    pane identity to be accepted as the designated agent."""
    if coordination.locks_held():
        raise RuntimeError("model subprocess cannot run under coordination locks")
    child_env = _selected_headless_environment(cwd)
    if child_env is None:
        child_env = dict(os.environ)
    agent_runtime.arm_gh_shim(child_env)
    subtype, result, exit_code, stdout = "unparseable", None, None, ""
    try:
        proc = subprocess.Popen(argv, cwd=cwd, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, start_new_session=True, env=child_env)
    except OSError as e:
        sys.stderr.write(f"[X] cannot launch claude: {e}\n")
        return subtype, result, exit_code
    try:
        stdout, _err = proc.communicate(stdin_text, timeout=timeout_secs)
        exit_code = proc.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        proc.wait()
        return "timeout", None, proc.returncode
    result = parse_claude_result(stdout)
    if result is not None:
        subtype = str(result.get("subtype") or "unparseable")
    return subtype, result, exit_code


def run_mech(rd, a, brief, timeout_secs) -> int:
    """Launch a headless capped worker; write start/end ledger lines and a
    guaranteed completion record. Exit 0 all writes ok; 2 nothing written;
    3 a post-start step failed (git lookup, record write, or end line)."""
    _selected_headless_environment(a.worktree)
    start_ts = now_iso()
    caps = {"max_turns": a.max_turns, "max_budget_usd": a.max_budget_usd,
            "timeout_secs": a.timeout_secs}
    base = {"v": 1, "task_id": a.task_id, "workspace_id": a.workspace,
            "agent": a.agent, "launch_id": a.launch_id}
    try:
        append_spend(rd, a.task_id, dict(base, kind="start", role="mech",
                                         model=a.model, effort=getattr(a, "effort", None),
                                         ts=start_ts, **caps))
    except OSError:
        sys.stderr.write("[X] cannot append the spend ledger\n")
        return 2
    argv = ["claude", "--model", a.model]
    if getattr(a, "effort", None):
        argv += ["--effort", a.effort]
    argv += ["--permission-mode", "auto", "--strict-mcp-config", "--name", a.agent, "-p", "--output-format", "json",
             "--max-turns", str(a.max_turns), "--max-budget-usd", str(a.max_budget_usd)]
    subtype, result, exit_code = run_headless(argv, a.worktree, brief, timeout_secs)
    used = models_used(result)
    errors = result_errors(result)
    downgrade = is_downgrade(used, a.model)
    head = _git(a.worktree, "rev-parse", "HEAD")
    porcelain = _git(a.worktree, "status", "--porcelain")
    git_ok = head is not None and porcelain is not None
    dirty = not git_ok or porcelain != ""
    done_path = rd / "tasks" / f"{a.task_id}.done.json"
    try:
        existing = json.loads(read_payload_text(done_path))
    except (OSError, ValueError):
        existing = None
    rc = 0
    written_by = "worker"
    if not own_launch_record(existing, a.workspace, a.agent, a.launch_id, start_ts):
        if not git_ok:
            # No trustworthy HEAD: never fabricate a completion record.
            sys.stderr.write("[X] git unavailable in the worktree; no completion record\n")
            written_by, rc = "none", 3
        else:
            outcome, reason = wrapper_outcome(subtype, head, a.base_sha, dirty)
            done = {"v": 1, "task_id": a.task_id, "workspace_id": a.workspace,
                    "agent": a.agent, "phase": "implement", "outcome": outcome,
                    "head_sha": head, "base_sha": a.base_sha,
                    "launch_id": a.launch_id, "reason": reason, "dirty": dirty,
                    "ts": now_iso()}
            try:
                write_json_atomic(done_path, done)
                written_by = "wrapper"
            except OSError:
                sys.stderr.write("[X] cannot write the completion record\n")
                written_by, rc = "none", 3

    def _num(k, integer=False):
        v = (result or {}).get(k)
        return v if _finite_nonneg(v, integer) else None

    end = dict(base, kind="end", subtype=subtype,
               is_error=bool((result or {}).get("is_error", subtype != "success")),
               num_turns=_num("num_turns", True), total_cost_usd=_num("total_cost_usd"),
               duration_ms=_num("duration_ms", True), models_used=used,
               downgrade=downgrade, errors=errors,
               model_attributable=model_attributable(subtype, downgrade, errors, a.model),
               record_written_by=written_by, git_ok=git_ok, exit_code=exit_code,
               session_id=(result or {}).get("session_id"), ts=now_iso())
    try:
        append_spend(rd, a.task_id, end)
    except OSError:
        sys.stderr.write("[X] cannot append the spend ledger end line\n")
        rc = 3
    return rc


def _finite_nonneg(x, integer=False) -> bool:
    """None passes (absent/unknown); bools never; ints/floats must be finite
    and >= 0; integer=True additionally requires an int."""
    if x is None:
        return True
    if isinstance(x, bool):
        return False
    if integer:
        return isinstance(x, int) and x >= 0
    return isinstance(x, (int, float)) and math.isfinite(x) and x >= 0


def valid_spend_line(rec, task_id) -> bool:
    if not isinstance(rec, dict):
        return False
    v = rec.get("v")
    if not isinstance(v, int) or isinstance(v, bool) or v != 1:
        return False
    if rec.get("kind") not in ("start", "end"):
        return False
    if rec.get("task_id") != task_id or not _nonempty_str(rec.get("launch_id")):
        return False
    if rec["kind"] == "end":
        if "num_turns" not in rec or "total_cost_usd" not in rec:
            return False
        if not _finite_nonneg(rec.get("num_turns"), integer=True):
            return False
        if not _finite_nonneg(rec.get("total_cost_usd")):
            return False
    return True


def fold_spend(lines, task_id):
    """Sum a task's ledger. Malformed/foreign lines are skipped and counted,
    never fatal -- same posture as parse_events."""
    out = {k: 0 for k in SPEND_KEYS}
    out["usd"] = 0.0
    for ln in lines:
        ln = ln.strip()
        if not ln:
            continue
        try:
            rec = json.loads(ln)
        except ValueError:
            out["skipped_lines"] += 1
            continue
        if not valid_spend_line(rec, task_id):
            out["skipped_lines"] += 1
            continue
        if rec["kind"] == "start":
            out["launches"] += 1
            continue
        cost = rec.get("total_cost_usd")
        if cost is None:
            out["unknown_cost_launches"] += 1
        else:
            out["usd"] += cost
        if rec.get("num_turns") is not None:
            out["turns"] += rec["num_turns"]
    out["usd"] = round(out["usd"], 4)
    return out


# The default watch, the backstop and the worker-status hook share one
# completion-record set (ship reports included); the default watch also covers think answers and the legacy
# mech ledger. workspaces/*.events.jsonl is deliberately absent -- watching
# it would re-admit a signal per worker turn end through the fallback.
WATCH_DIRS = {
    "tasks": tuple((s, valid_task_id) for s in _RECORD_SUFFIXES)
    + ((".spend.jsonl", valid_task_id),),
    "think": ((".answer.json", valid_think_id),),
}
BACKSTOP_DIRS = {"tasks": tuple((s, valid_task_id) for s in _RECORD_SUFFIXES)}
BACKSTOP_GRACE_SECS = 120
# Kept well under WAKE_HEARTBEAT_STALE_SECS (900) so a director idle for the
# whole backstop window still wakes in time to refresh its own heartbeat --
# otherwise its lease reads stale to takeover and fleet status while it is
# merely idle. Worker wakes do not depend on it (post_wake proves liveness).
BACKSTOP_HEARTBEAT_SECS = 600
# The keepalive backstop refreshes the lease itself on this wall-clock
# cadence: two chances inside WAKE_HEARTBEAT_STALE_SECS, so the lease stays
# fresh without waking an idle director.
BACKSTOP_REFRESH_SECS = 300
ACTIVE_STATUSES = frozenset({"in-progress", "blocked", "review-dispatched"})


def watch_scan(rd, prev, dirs=WATCH_DIRS):
    """Snapshot {path: (mtime_ns, size)} of the watched completion/hint files.

    Read-only. A missing subdir is an empty set. A subdir whose listing
    fails (OSError other than absence) is reported in `failed` and its
    entries are carried over from `prev`; a per-file stat() failure likewise
    retains the prior entry -- so transient errors and recovery can never
    signal-storm.
    """
    snap, failed = {}, set()
    for sub, suffixes in dirs.items():
        d = Path(rd) / sub
        try:
            names = sorted(payload_names(d))
        except FileNotFoundError:
            continue
        except OSError:
            failed.add(sub)
            prefix = str(d) + os.sep
            for k, v in prev.items():
                if k.startswith(prefix):
                    snap[k] = v
            continue
        for name in names:
            for suffix, valid in suffixes:
                if name.endswith(suffix) and valid(name[: -len(suffix)]):
                    key = str(d / name)
                    try:
                        with coordination.payload_parent(d / name) as (parent, basename):
                            st = os.stat(basename, dir_fd=parent, follow_symlinks=False)
                            if not stat.S_ISREG(st.st_mode):
                                raise OSError("invalid watched payload")
                    except (OSError, ValueError):
                        if key in prev:
                            snap[key] = prev[key]
                        break
                    snap[key] = (st.st_mtime_ns, st.st_size)
                    break
    return snap, failed


def watch_changed(prev, snap) -> bool:
    """True iff snap has a new or modified entry. Deletions never signal."""
    return any(prev.get(k) != v for k, v in snap.items())


def heartbeat_active(rd) -> bool:
    """True iff any validated primary tasks/<task_id>.json record has an
    active status. Sidecars and foreign filenames never count."""
    d = Path(rd) / "tasks"
    try:
        names = payload_names(d)
    except OSError:
        return False
    for name in names:
        if not name.endswith(".json") or name.endswith(
            (".done.json", ".review.json")
        ):
            continue
        if not valid_task_id(name[: -len(".json")]):
            continue
        try:
            rec = json.loads(read_payload_text(d / name))
        except (OSError, ValueError):
            continue
        if isinstance(rec, dict) and rec.get("status") in ACTIVE_STATUSES:
            return True
    return False


def watch_tick(st, changed, active, now, heartbeat_secs, debounce_secs):
    """One poll-pass decision (pure; clock injected via `now`).

    st: {"pending": bool, "suppress_until": float, "last_emit": float},
    mutated in place. Returns "signal", "heartbeat", or None. At most one
    line per pass; signal takes precedence; any emit resets the heartbeat
    timer.
    """
    if changed:
        st["pending"] = True
    if st["pending"] and now >= st["suppress_until"]:
        st["pending"] = False
        st["suppress_until"] = now + debounce_secs
        st["last_emit"] = now
        return "signal"
    if now - st["last_emit"] >= heartbeat_secs and active:
        st["last_emit"] = now
        return "heartbeat"
    return None


def _watch_loop(rd, interval, heartbeat_secs, debounce_secs, exit_on_signal,
                since_epoch):
    """Poll the watched set; print watch_tick's decisions (closed vocabulary,
    at most one line per pass). Runs until killed, unless exit_on_signal,
    which returns 0 after the first emitted line. since_epoch (optional)
    seeds the baseline: files newer than it count as already-changed."""
    prev, _failed = watch_scan(rd, {})
    st = {"pending": False, "suppress_until": 0.0,
          "last_emit": time.monotonic()}
    if since_epoch is not None:
        since_ns = int(since_epoch * 1e9)
        st["pending"] = any(m > since_ns for m, _s in prev.values())
    while True:
        time.sleep(interval)
        snap, _failed = watch_scan(rd, prev)
        changed = watch_changed(prev, snap)
        prev = snap
        now = time.monotonic()
        due = now - st["last_emit"] >= heartbeat_secs
        active = due and heartbeat_active(rd)
        line = watch_tick(st, changed, active, now, heartbeat_secs,
                          debounce_secs)
        if line:
            print(line, flush=True)
            if exit_on_signal:
                return 0


def delivered_records(rd) -> dict:
    """{file name: {(mtime_ns, size), ...}} from every v2 wake marker. Read-only.

    Keyed by file name because the hook and the watch resolve the repo
    directory differently; a v1 marker was written before sending, so it
    never counts as delivery."""
    out: dict = {}
    d = Path(rd) / "workspaces"
    try:
        names = payload_names(d)
    except OSError:
        return out
    for name in names:
        if not name.endswith(".wake.json") or not valid_workspace_id(name[: -len(".wake.json")]):
            continue
        try:
            data = json.loads(read_payload_text(d / name))
        except (OSError, ValueError):
            continue
        records = data.get("records") if isinstance(data, dict) and data.get("v") == 2 else None
        if not isinstance(records, dict):
            continue
        for path, value in records.items():
            if (isinstance(value, list) and len(value) == 2
                    and all(type(item) is int for item in value)):
                out.setdefault(Path(path).name, set()).add(tuple(value))
    return out


def record_delivered(delivered, path, value) -> bool:
    """True iff a sent push covered this (mtime_ns, size) of the record."""
    return tuple(value) in delivered.get(Path(path).name, ())


def backstop_tick(st, prev, snap, delivered, now, grace_secs) -> bool:
    """One backstop pass (pure; clock injected). st: {"pending": {path: first_seen}}.

    True once any new or changed record has stayed undelivered for grace_secs."""
    pending = st["pending"]
    for key, value in snap.items():
        if prev.get(key) != value and key not in pending:
            pending[key] = now
    for key in list(pending):
        value = snap.get(key)
        if value is None or record_delivered(delivered, key, value):
            del pending[key]
    return any(now - first >= grace_secs for first in pending.values())


def backstop_heartbeat_due(last_emit, now, heartbeat_secs, active) -> bool:
    """True iff the backstop's liveness heartbeat should fire: a task is
    active and heartbeat_secs have elapsed since the last emitted line
    (signal or heartbeat alike)."""
    return active and (now - last_emit) >= heartbeat_secs


def undelivered_blocks(rd) -> set:
    """{(marker name, last_delivery ts)} for every v2 marker whose last
    delivery was a blocked push that did not send. Read-only."""
    out = set()
    d = Path(rd) / "workspaces"
    try:
        names = payload_names(d)
    except OSError:
        return out
    for name in names:
        if not name.endswith(".wake.json") or not valid_workspace_id(name[: -len(".wake.json")]):
            continue
        try:
            data = json.loads(read_payload_text(d / name))
        except (OSError, ValueError):
            continue
        last = data.get("last_delivery") if isinstance(data, dict) and data.get("v") == 2 else None
        if not isinstance(last, dict):
            continue
        ts = last.get("ts")
        if last.get("event") == "blocked" and last.get("reason") != "sent" and type(ts) is int:
            out.add((name, ts))
    return out


def drop_ack_path(rd) -> Path:
    return Path(rd) / "drop-ack.json"


def read_drop_ack(rd):
    """The dropped-block pairs the last completed check-in read, or None when
    the file is absent or invalid in any entry."""
    try:
        data = json.loads(read_payload_text(drop_ack_path(rd)))
    except (OSError, ValueError):
        return None
    acked = data.get("acked") if isinstance(data, dict) and data.get("v") == 1 else None
    if not isinstance(acked, list):
        return None
    out = set()
    for pair in acked:
        if not (isinstance(pair, list) and len(pair) == 2
                and isinstance(pair[0], str) and type(pair[1]) is int):
            return None
        out.add((pair[0], pair[1]))
    return out


def write_drop_ack(rd, pairs) -> bool:
    """Written only by checkin, after its rows. Never raises."""
    try:
        write_json_atomic(drop_ack_path(rd),
                           {"v": 1, "acked": [list(p) for p in sorted(pairs)]})
    except (OSError, ValueError):
        return False
    return True


def seed_dropped_blocks(current, acked) -> set:
    """Pairs a check-in already read start as seen; every other pair -- the
    re-arm gap, a refresh-owner-only turn, a marker that landed mid-delivery
    -- signals. Exact match, no time comparison. No ack seeds nothing."""
    return set(current) & acked if acked is not None else set()


def blocked_drop_tick(seen, current) -> bool:
    """True iff current holds a pair not in seen. seen becomes current, so a
    pair cleared by a later sent delivery drops out. Mutates seen."""
    new = bool(current - seen)
    seen.clear()
    seen.update(current)
    return new


def backstop_pass(st, seen, prev, snap, delivered, blocks, now, grace_secs) -> bool:
    """One backstop pass (pure; clock injected). Both checks always run.
    Record-pending state is cleared only when a record itself signalled."""
    undelivered = backstop_tick(st, prev, snap, delivered, now, grace_secs)
    dropped = blocked_drop_tick(seen, blocks)
    if undelivered:
        st["pending"].clear()
    return undelivered or dropped


def _backstop_loop(rd, interval, grace_secs, exit_on_signal, since_epoch,
                    heartbeat_secs=BACKSTOP_HEARTBEAT_SECS, holder_pid=None):
    """Silent backstop: print `signal` for an undelivered completion record or
    a dropped blocked wake. With holder_pid (keepalive) it refreshes the owner
    lease every heartbeat_secs of wall clock while a task is active, and exits
    1 after an `owner: lost` or `owner: holder-gone` line. Without it (legacy:
    pre-keepalive skill text still arms this form; drop it once no director
    runs that text) it prints `heartbeat` so the next preflight refreshes."""
    prev, _failed = watch_scan(rd, {}, BACKSTOP_DIRS)
    st = {"pending": {}}
    seen = seed_dropped_blocks(undelivered_blocks(rd), read_drop_ack(rd))
    last_emit = time.monotonic()
    # Wall clock, not monotonic: a refresh is due on the first pass after a
    # laptop sleep, when the stored heartbeat may already be stale.
    last_refresh = time.time()
    if since_epoch is not None:
        since_ns = int(since_epoch * 1e9)
        start = time.monotonic()
        st["pending"] = {k: start for k, (m, _s) in prev.items() if m > since_ns}
    while True:
        time.sleep(interval)
        snap, _failed = watch_scan(rd, prev, BACKSTOP_DIRS)
        now = time.monotonic()
        if backstop_pass(st, seen, prev, snap, delivered_records(rd),
                          undelivered_blocks(rd), now, grace_secs):
            print("signal", flush=True)
            last_emit = now
            if exit_on_signal:
                return 0
        elif (holder_pid is None and now - last_emit >= heartbeat_secs
              and backstop_heartbeat_due(last_emit, now, heartbeat_secs, heartbeat_active(rd))):
            print("heartbeat", flush=True)
            last_emit = now
            if exit_on_signal:
                return 0
        # Independent of the signal branch: without --exit-on-signal a steady
        # run of signals must not starve the refresh or the liveness guard.
        wall = time.time()
        if (holder_pid is not None and wall - last_refresh >= heartbeat_secs
                and heartbeat_active(rd)):
            state = keep_lease_warm(rd, holder_pid)
            if state != "ok":
                print(f"owner: {state}", flush=True)
                return 1
            last_refresh = wall
        prev = snap


def _owner_path(rd) -> Path:
    return Path(rd) / "owner.json"


def owner_transaction(rd, session=None, fence=None, context=None, expected_slug=None, scope=None):
    """Validate account selection, then hold ownership through publication."""
    selected = _PAYLOAD_SELECTION.get()
    if selected is not None:
        context = context or selected["context"]
        scope = scope or selected["scope"]
        expected_slug = expected_slug or Path(rd).name
    account_id = None
    if context is not None:
        actual = repository_context(context["root"])
        if actual["repo_id"] != context["repo_id"]:
            raise ValueError("repository identity changed")
        selected_scope = account_scope(actual["root"], (scope or {}).get("runtime", "claude"),
                                       personal=(scope or {}).get("kind") == "personal")
        if scope is not None and any(scope.get(key) != selected_scope[key] for key in ("account_root", "account_id", "kind")):
            raise ValueError("account selection is not authorized by repository context")
        expected = account_payload_root(selected_scope) / "herdr-orch" / Path(rd).name
        if coordination.payload_path(rd) != expected:
            raise ValueError("payload root does not match the selected account")
        account_id = selected_scope["account_id"]
    elif scope is not None:
        raise ValueError("explicit account scope requires repository context")
    roots = [Path.home() / name / "herdr-orch" for name in (".claude", ".claude-work", ".codex")]
    return coordination.owner_transaction(
        rd, session=session, fence=fence,
        canonical_id=context["repo_id"] if context else None,
        expected_slug=expected_slug, legacy_roots=roots, account_id=account_id,
    )


def _is_ancestor(pid) -> bool:
    """True when pid is a strict ancestor of this process. Any ps failure
    reads as False, so same-process adoption fails closed."""
    if type(pid) is not int or pid <= 1:
        return False
    cur = os.getppid()
    for _ in range(32):
        if cur == pid:
            return True
        if cur <= 1:
            return False
        try:
            out = subprocess.run(["ps", "-o", "ppid=", "-p", str(cur)],
                                 capture_output=True, text=True, timeout=5, check=False)
            if out.returncode != 0:
                return False
            cur = int(out.stdout.strip())
        except (OSError, subprocess.SubprocessError, ValueError):
            return False
    return False


class NotLeaseHolder(ValueError):
    """resume-owner's precondition failed: this process holds no lease."""


def _resume_eligible(cur, require_pid, adopt_pid, account_id, adopt_start=None) -> bool:
    """True when the shared owner record cur is this Claude process's own
    launcher lease: same pid (proven an ancestor) and start identity when the
    record carries one, account, runtime, tier. Freshness is not required."""
    return (
        cur is not None
        and cur.get("pid") == require_pid
        and adopt_pid == require_pid
        and ("pid_start" not in cur
             or (isinstance(adopt_start, str) and cur["pid_start"] == adopt_start))
        and cur.get("account_id") == account_id
        and cur.get("runtime", "claude") == "claude"
        and cur.get("thread_id") is None
        and cur.get("control_tier", "launcher") == "launcher"
    )


def pid_namespace_id():
    """Identity of this process's PID namespace, or None where it has none
    (macOS). HERDR_ORCH_PIDNS overrides it for tests; "none" means None."""
    forced = os.environ.get("HERDR_ORCH_PIDNS")
    if forced is not None:
        return None if forced == "none" else forced
    try:
        ns = os.readlink("/proc/self/ns/pid")
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    except OSError:
        return None
    return f"{ns}@{boot}"


def _launcher_holder_gone(rd, cur, host=None):
    """Why the Claude process behind launcher lease cur is provably gone, or
    None. Only a lease whose private mirror matches cur and names a valid
    socket for its pid qualifies: without one, pid is whatever --pid was.
    A lease from another host or PID namespace is never judged: pids are
    local to both. host=None skips those checks (callers without a claimant)."""
    if (cur is None or cur.get("control_tier", "launcher") != "launcher"
            or cur.get("runtime", "claude") != "claude"):
        return None
    if host is not None and cur.get("host") is not None and cur["host"] != host:
        return None
    try:
        mirror = json.loads(read_payload_text(_owner_path(rd)))
    except (OSError, ValueError):
        return None
    if not isinstance(mirror, dict) or any(
            mirror.get(k) != cur[k] for k in ("session_id", "fence", "pid")):
        return None
    if host is not None and mirror.get("pid_ns") != pid_namespace_id():
        return None
    pid = cur["pid"]
    sock, _sock_pid, reason = validate_messaging_socket(
        mirror.get("messaging_socket"), expect_pid=pid)
    if reason != "ok":
        return None
    # A live handover marker reserves this lease for its named successor.
    marker = read_rollover_pending(rd)
    if marker is not None and marker_live(marker, cur["session_id"], cur["fence"]):
        return None
    gone = _pid_gone_reason(pid, cur.get("pid_start"))
    if gone == _PID_SETTLED:
        return None
    if gone is not None:
        return gone
    try:
        os.lstat(sock)
    except FileNotFoundError:
        return "socket-missing"
    except OSError:
        pass
    return None


def claim_owner(rd, session_id, host, pid, stale_secs=900, messaging_socket=None,
                context=None, expected_slug=None, runtime="claude", thread_id=None, scope=None,
                control_tier="launcher", workspace_root=None, binding_id=None, require_pid=None,
                handover=None):
    sock, sock_pid, reason = validate_messaging_socket(messaging_socket)
    if reason == "ok" and int(pid) != sock_pid:
        print(f"[WARNING] --pid {pid} differs from messaging socket pid {sock_pid}; using {sock_pid}", file=sys.stderr)
    elif reason not in ("ok", "empty"):
        print(f"[WARNING] messaging socket ignored ({reason}): {messaging_socket}", file=sys.stderr)
    if control_tier not in ("launcher", "lead"):
        raise ValueError("invalid owner control_tier")
    if require_pid is not None and control_tier != "launcher":
        raise ValueError("require_pid is launcher-only")
    adopt_pid = (sock_pid if control_tier == "launcher" and reason == "ok"
                 and _is_ancestor(sock_pid) else None)
    recorded_pid = sock_pid if reason == "ok" else pid
    pid_start = (coordination.process_start_id(recorded_pid)
                 if control_tier == "launcher" else None)
    adopt_start = pid_start if adopt_pid is not None else None
    if control_tier == "launcher":
        if workspace_root is not None or binding_id is not None:
            raise ValueError("workspace_root/binding are only valid for a lead claim")
    else:
        if not coordination._valid_workspace_root(workspace_root):
            raise ValueError("lead claim requires an absolute workspace_root below the filesystem root")
        if not isinstance(binding_id, str) or not bindings.BINDING_ID_RE.fullmatch(binding_id):
            raise ValueError("lead claim requires a valid binding id")
    with owner_transaction(rd, context=context, expected_slug=expected_slug, scope=scope) as tx:
        if control_tier == "lead":
            if context is None or scope is None:
                raise ValueError("a lead claim requires repository context")
            admit, admit_reason, _levels = task_lead_admission(
                Path(rd), Path(rd).name, tx.account_id,
                Path(scope["account_root"]), context["repo_id"]
            )
            if not admit:
                raise ValueError(f"task-lead dispatch is not active: {admit_reason}")
            rec = bindings.read_binding(Path(rd), binding_id)
            if rec is None:
                raise ValueError("unknown dispatch binding")
            if rec["parent"]["tier"] != "launcher":
                raise ValueError("nested lead dispatch is forbidden")
            if rec["expected_session_id"] != session_id:
                raise ValueError("binding names a different session")
            if rec["account_id"] != tx.account_id:
                raise ValueError("binding names a different account")
            if rec["runtime"] != runtime:
                raise ValueError("binding names a different runtime")
            if rec["repo_slug"] != Path(rd).name:
                raise ValueError("binding names a different repository")
            if rec["workspace_root"] != workspace_root:
                raise ValueError("binding names a different workspace")
            if rec["status"] != "issued" and not (
                rec["status"] == "claimed" and rec["expected_session_id"] == session_id
            ):
                raise ValueError("binding is not claimable")
            if rec["status"] == "claimed":
                lease = tx.lead_read(workspace_root)
                if not (
                    lease is not None
                    and coordination._valid_lead_lease(lease)
                    and lease.get("binding_id") == binding_id
                ):
                    raise ValueError(
                        "workspace lease is missing, superseded, or a "
                        "legacy/no-generation record; a new binding is required"
                    )
            if not workspace_provenance_ok(workspace_root, context):
                raise ValueError(
                    "workspace_root is not a linked worktree of this repository"
                )
            if rec["repo_id"] is not None and rec["repo_id"] != context["repo_id"]:
                raise ValueError("binding names a different repository identity")
            entry = tx.bindings.get(tx.slug, {}).get("lead_ws", {}).get(
                coordination.lead_lease_key(workspace_root)
            )
            if entry is not None and binding_id in entry.get("releases", {}).values():
                # The append-only ledger already attributes a release of this
                # binding on this workspace: re-claiming would reactivate a
                # released-but-unrevoked binding (the teardown retry then
                # completes the revocation with no new occupancy appearing).
                raise ValueError(
                    "binding was already released on this workspace; "
                    "issue a new binding"
                )
            try:
                surviving = tx.lead_read(workspace_root)
            except ValueError:
                surviving = None
            if (
                surviving is not None
                and coordination._valid_lead_lease(surviving)
                and surviving["binding_id"] != binding_id
            ):
                # A claim under a different binding would displace this
                # lease's occupant. Cross-account occupancy is never
                # inspected (the occupant's consumption record lives in ITS
                # payload scope, not the claimant's), and a lease with no
                # corroborating registry entry is unattested evidence of who
                # occupies the path: both refuse, stale or not.
                if surviving.get("account_id") != tx.account_id:
                    raise ValueError(
                        "occupant belongs to another account scope; "
                        "explicit recovery required"
                    )
                if entry is None:
                    raise ValueError(
                        "surviving lease has no corroborating registry "
                        "entry; explicit recovery required"
                    )
            if entry is not None and entry["binding_id"] not in (None, binding_id):
                # A takeover would displace the occupant; an occupant holding
                # a consumption record is mid-integration (or its completed
                # transition crashed) and displacing it strands the resumable
                # integrate-envelope. An unreadable record fails closed.
                try:
                    occupant_consumed = envelope.read_consumed(
                        Path(rd), entry["binding_id"]
                    )
                except (ValueError, OSError):
                    occupant_consumed = "unreadable"
                if occupant_consumed is not None:
                    raise ValueError(
                        "occupant has a consumption record; "
                        "resume integrate-envelope"
                    )
            fence = tx.lead_claim(session_id, host, sock_pid if reason == "ok" else pid,
                                  workspace_root, binding_id, stale_secs,
                                  runtime=runtime, thread_id=thread_id)
            if fence is not None:
                if rec["status"] == "issued":
                    write_json_atomic(bindings.binding_path(Path(rd), binding_id),
                                      dict(rec, status="claimed", updated_ts=now_iso()))
                mirror = Path(rd) / "leads" / binding_id / "owner.json"
                if not contained(mirror, state_root()):
                    raise ValueError("escapes state root")
                lease = tx.lead_read(workspace_root)
                write_json_atomic(mirror, dict(lease, messaging_socket=sock))
            return fence
        if require_pid is not None and not _resume_eligible(
            tx.current, require_pid, adopt_pid, tx.account_id, adopt_start
        ):
            raise NotLeaseHolder("no lease held by this process")
        handover_from = None
        marker = read_rollover_pending(rd) if handover is not None else None
        if (marker is not None
                and marker["pane"] == handover["pane"]
                and ROLLOVER_TOKEN_RE.fullmatch(handover["token"])
                and secrets.compare_digest(marker["token"], handover["token"])
                and time.time() < marker["expires_ts"]
                and tx.handover_adoptable(tx.current, (marker["from_session"], marker["from_fence"]),
                                          session_id, runtime, thread_id)):
            handover_from = (marker["from_session"], marker["from_fence"])
            # Ack first, lease last: a kill before the owner write leaves an
            # adopted line with the lease unchanged, which the old verb reads
            # as "kept".
            append_rollover_event(rd, event="adopted", handover=handover_id(marker["token"]),
                                  from_session=handover_from[0], from_fence=handover_from[1],
                                  session=session_id, fence=handover_from[1] + 1,
                                  pane=marker["pane"], from_pane=marker["from_pane"],
                                  from_pid=_int_or_none(tx.current.get("pid")),
                                  from_pid_start=_str_or_none(tx.current.get("pid_start")))
            clear_rollover_pending(rd, marker["token"])
        old = tx.current
        gone = None
        # A handover or a same-process adoption already proves who holds it.
        if (old is not None and handover_from is None
                and not tx._adoptable(old, adopt_pid, runtime, thread_id, adopt_start)):
            gone = _launcher_holder_gone(rd, old, host)
        takeover = gone is not None and old["session_id"] != session_id
        if takeover:
            # Logged before the lease, like adopted: a line with no matching
            # lease reads as an attempt.
            append_rollover_event(rd, event="takeover", reason=gone,
                                  from_session=old["session_id"], from_fence=old["fence"],
                                  from_pid=old["pid"], session=session_id)
        fence = tx.claim(session_id, host, sock_pid if reason == "ok" else pid, stale_secs,
                         runtime=runtime, thread_id=thread_id, adopt_pid=adopt_pid,
                         pid_start=pid_start, adopt_start=adopt_start,
                         handover_from=handover_from, holder_gone=gone is not None)
        if fence is not None:
            if takeover:
                print(f"[INFO] lease holder gone ({gone}): pid {old['pid']} "
                      f"session {old['session_id']}; claimed fence {fence}", file=sys.stderr)
            # The private mirror supports legacy wake readers. Only metadata
            # without the account-local socket is copied into the registry.
            write_json_atomic(_owner_path(rd), dict(
                tx.current, messaging_socket=sock, pid_ns=pid_namespace_id()))
        return fence


# Whole-token subcommand: "watch-pids" (this scan's own verb) must not match.
_WATCH_CMD_RE = re.compile(r"herdr_orch_core\.py\s+watch(\s|$)")


def watch_state(root_pid, slug):
    """([pids], "live") for every core watch on slug whose ancestor chain
    reaches root_pid; ([], "none") when there is none; ([], "unknown") when
    ps fails. Read-only."""
    try:
        out = subprocess.run(["ps", "-Ao", "pid=,ppid=,command="],
                             capture_output=True, text=True, timeout=5, check=False)
    except (OSError, subprocess.SubprocessError):
        return [], "unknown"
    if out.returncode != 0:
        return [], "unknown"
    parent, command = {}, {}
    for line in out.stdout.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            parent[int(parts[0])] = int(parts[1])
            command[int(parts[0])] = parts[2]
    slug_re = re.compile(r"--repo-slug\s+" + re.escape(slug) + r"(\s|$)")
    live = []
    for pid, cmd in sorted(command.items()):
        # Only the python process itself: the Monitor's zsh -c wrapper carries
        # the same text in its own command line and would double-count.
        # Lower-cased: macOS framework builds run as .../MacOS/Python.
        if not os.path.basename(cmd.split()[0]).lower().startswith("python"):
            continue
        if not _WATCH_CMD_RE.search(cmd) or not slug_re.search(cmd):
            continue
        cur = parent.get(pid)
        for _ in range(64):
            if cur is None or cur <= 1:
                break
            if cur == root_pid:
                live.append(pid)
                break
            cur = parent.get(cur)
    return live, ("live" if live else "none")


ROLLOVER_PENDING_FILE = "rollover-pending.json"
ROLLOVER_ACK_SECS = 120
ROLLOVER_POLL_SECS = 1.0
ROLLOVER_MODEL_RE = re.compile(
    r"(?:(?:%s)|claude-(?:%s)-[0-9][a-z0-9-]{0,40})(?:\[1m\])?\Z"
    % ("|".join(CAP_MODELS), "|".join(CAP_MODELS)))
ROLLOVER_TOKEN_RE = re.compile(r"[0-9a-f]{32}\Z")
ROLLOVER_CARRY_MAX = 4000


def handover_id(token):
    """The loggable id of a handover token; the token itself is never logged."""
    return hashlib.sha256(token.encode()).hexdigest()[:16]


def read_rollover_pending(rd):
    """The pending rollover marker, or None when absent or malformed."""
    try:
        rec = json.loads(read_payload_text(Path(rd) / ROLLOVER_PENDING_FILE))
    except (OSError, ValueError):
        return None
    if not isinstance(rec, dict):
        return None
    ok = (rec.get("v") == 1
          and isinstance(rec.get("token"), str) and ROLLOVER_TOKEN_RE.fullmatch(rec["token"])
          and all(isinstance(rec.get(k), str) and SHELL_SAFE_RE.fullmatch(rec[k])
                  for k in ("pane", "from_pane"))
          and isinstance(rec.get("from_session"), str) and rec["from_session"] != ""
          and type(rec.get("from_fence")) is int
          and isinstance(rec.get("carry"), str) and len(rec["carry"]) <= ROLLOVER_CARRY_MAX
          and all(type(rec.get(k)) in (int, float) for k in ("created_ts", "expires_ts")))
    return rec if ok else None


def clear_rollover_pending(rd, token):
    """Delete the marker only when it still carries token. Call under the owner lock."""
    rec = read_rollover_pending(rd)
    if rec is None or rec["token"] != token:
        return False
    try:
        with coordination.payload_parent(Path(rd) / ROLLOVER_PENDING_FILE) as (parent, name):
            os.unlink(name, dir_fd=parent)
    except FileNotFoundError:
        return False
    return True


def append_rollover_event(rd, **fields):
    rec = {"v": 2, "ts": now_iso(), **fields}
    _append_jsonl(Path(rd) / "rollover.jsonl", [rec], separators=(",", ":"))


def _int_or_none(value):
    return value if type(value) is int else None


def _str_or_none(value):
    return value if isinstance(value, str) and value else None


OUTGOING_FINAL = ("closed", "gone", "no-agent", "not-outgoing", "lease-holder", "manual")
OUTGOING_RETRYABLE = ("working", "blocked", "unknown", "exit-incomplete", "busy",
                      "changed", "error", "background-work")


def outgoing_authority(rd, session, fence, act=None):
    """May this lease holder close the predecessor pane of the last handover?

    -> ("stale", None) when the fence fails; ("error", None) when the log cannot
    be read; ("none", None) when no adoption in
    scope, the lease does not name its successor, or a final result is logged;
    else ("ok", {"adopted", "outgoing", "lease_pid"}). One owner transaction.
    With act, the verdict is computed inside that transaction and an "ok" runs
    act(info) before the lock is released; its result lands in info["acted"]."""
    try:
        with owner_transaction(rd) as tx:
            if not tx.check(session, fence):
                return "stale", None
            try:
                text = read_payload_text(Path(rd) / "rollover.jsonl")
            except FileNotFoundError:
                text = ""
            except (OSError, ValueError):
                return "error", None
            verdict, info = _outgoing_verdict(tx.current, text)
            if verdict == "ok" and act is not None:
                info["acted"] = act(info)
            return verdict, info
    except (OSError, ValueError):
        return "error", None


def _outgoing_verdict(lease, text):
    """(verdict, info) for outgoing_authority from the lease and rollover text."""
    adopted, lines = None, []
    for line in text.splitlines():
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if not isinstance(rec, dict) or rec.get("v") != 2:
            continue
        if (rec.get("event") == "adopted" and isinstance(rec.get("from_pane"), str)
                and SHELL_SAFE_RE.fullmatch(rec["from_pane"])):
            adopted = rec
        elif rec.get("event") == "outgoing":
            lines.append(rec)
    if adopted is None or not handed_to(lease, adopted):
        return "none", None
    mine = [r for r in lines if r.get("handover") == adopted.get("handover")]
    if any(r.get("result") in OUTGOING_FINAL for r in mine):
        return "none", None
    return "ok", {"adopted": adopted, "outgoing": mine, "lease_pid": lease.get("pid")}


def rollover_adopted(rd, **match):
    """The last v2 `adopted` line in rollover.jsonl whose fields equal match, or None."""
    try:
        text = read_payload_text(Path(rd) / "rollover.jsonl")
    except (OSError, ValueError):
        return None
    found = None
    for line in text.splitlines():
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if (isinstance(rec, dict) and rec.get("v") == 2 and rec.get("event") == "adopted"
                and all(rec.get(k) == v for k, v in match.items())):
            found = rec
    return found


def env_handover():
    """This pane's handover ({"pane", "token"}) from the environment, or None."""
    pane = os.environ.get("HERDR_PANE_ID", "")
    token = os.environ.get("HERDR_ROLLOVER_TOKEN", "")
    return {"pane": pane, "token": token} if pane and token else None


def rollover_warning(reason) -> str:
    return (f"[WARNING] herdr director rollover: lease NOT re-established ({reason}).\n"
            "Run the herdr-orchestration section-1 preflight; if it reports BUSY, stop\n"
            "and ask the human (takeover is a human decision).")


def rollover_info(slug, session, fence, watch, header="lease re-established in place.", carry="",
                  outgoing="") -> str:
    pids, wstate = watch
    lines = [f"[INFO] herdr director rollover: {header}",
             f"repo_slug={slug} session={session} fence={fence}"]
    lines += [f"carried: {line}" for line in carry.splitlines() if line.strip()]
    if outgoing:
        lines.append(outgoing)
    if wstate == "live":
        lines += [f"watch: live (pids {','.join(map(str, pids))}); do not arm another. Its Monitor task id",
                  "did not survive /clear; on yielding ownership, stop it from a fresh scan:",
                  f'kill $(python3 "$CORE" watch-pids --repo-slug {slug} '
                  '--messaging-socket "$CLAUDE_CODE_MESSAGING_SOCKET")']
    elif wstate == "none":
        lines.append("watch: none found; arm it per herdr-orchestration section 1 step 7")
    else:
        lines.append("watch: unknown (ps failed); arm it per herdr-orchestration section 1 step 7")
    lines += [f"Next: load the herdr-orchestration skill. Use fence {fence} and session {session}.",
              "Skip the initial-claim-only steps (workspace label, dashboard --open) and run",
              "a section-4 check-in before any dispatch."]
    return "\n".join(lines)


def check_fence(rd, session_id, fence) -> bool:
    try:
        with owner_transaction(rd) as tx:
            return tx.check(session_id, fence)
    except (OSError, ValueError):
        return False


def refresh_owner(rd, session_id, fence, messaging_socket=None) -> bool:
    sock = None
    if messaging_socket is not None:
        sock, _pid, reason = validate_messaging_socket(messaging_socket)
        if reason not in ("ok", "empty"):
            print(f"[WARNING] messaging socket ignored ({reason}): {messaging_socket}", file=sys.stderr)
    try:
        with owner_transaction(rd) as tx:
            if not tx.refresh(session_id, fence):
                return False
            try:
                old = json.loads(read_payload_text(_owner_path(rd)))
            except (OSError, ValueError):
                old = {}
            if messaging_socket is None:
                sock = old.get("messaging_socket") if isinstance(old, dict) else None
            if messaging_socket and _pid != tx.current["pid"]:
                if reason == "ok":
                    print("[WARNING] messaging socket ignored (pid-mismatch)", file=sys.stderr)
                sock = None
            pid_ns = old.get("pid_ns") if isinstance(old, dict) else None
            write_json_atomic(_owner_path(rd), dict(
                tx.current, messaging_socket=sock, pid_ns=pid_ns))
            return True
    except (OSError, ValueError):
        return False


# Wait before the second ancestry check: one ps failure (host sleep) must not
# end the backstop.
HOLDER_RECHECK_SECS = 3


def _pid_alive(pid) -> bool:
    """True when pid exists. Only a missing process or an invalid pid reads
    as gone; a permission error means the process is there."""
    if type(pid) is not int or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    return True


def keep_lease_warm(rd, holder_pid) -> str:
    """One backstop keepalive refresh of the launcher lease holder_pid holds:
    "ok", "holder-gone" (holder_pid no longer exists, or failed two ancestry
    checks HOLDER_RECHECK_SECS apart) or "lost" (no lease, another pid's
    lease, or the fenced refresh refused). Uses the lease's current session
    and fence, so a /clear re-claim by the same process stays warm."""
    if not _pid_alive(holder_pid):
        return "holder-gone"
    if not _is_ancestor(holder_pid):
        time.sleep(HOLDER_RECHECK_SECS)
        if not _pid_alive(holder_pid) or not _is_ancestor(holder_pid):
            return "holder-gone"
    # Two tries: a same-process re-claim landing between the read and the
    # fenced write fails the first; the re-read picks up its new fence.
    for _ in range(2):
        try:
            with owner_transaction(rd) as tx:
                cur = tx.current
        except (OSError, ValueError):
            return "lost"
        if (cur is None or cur.get("pid") != holder_pid
                or cur.get("control_tier", "launcher") != "launcher"):
            return "lost"
        if refresh_owner(rd, cur["session_id"], cur["fence"]):
            return "ok"
    return "lost"


ATTEMPT_FIELDS = ("launch_id", "phase", "runtime", "workspace_id", "pane_id", "source_head_sha")

# The pane-id list outstanding_descendants returns for a record it cannot
# read. Reserved: no dispatch row may carry it, or the row is indistinguishable
# from the error sentinel teardown-binding fails closed on.
UNREADABLE_SENTINEL = "<unreadable>"


def _no_dup_pairs(pairs):
    """object_pairs_hook that rejects duplicate keys in a JSON object."""
    d = {}
    for k, v in pairs:
        if k in d:
            raise ValueError("duplicate key")
        d[k] = v
    return d


REVIEW_JOURNAL_KEYS = frozenset((
    "reviewed_head_sha", "outcome", "reviewer_session_id",
    "blocking_count", "findings_ref", "review_base_sha", "ts",
))


def _valid_review_journal_entry(entry) -> bool:
    """A journal row must be exactly the recorded verdict shape; anything
    else (missing/extra keys, wrong types) is treated as unreadable so a
    corrupt row can never be silently skipped past."""
    if not isinstance(entry, dict) or set(entry) != REVIEW_JOURNAL_KEYS:
        return False
    if not (_nonempty_str(entry["reviewed_head_sha"])
            and SHA40_RE.fullmatch(entry["reviewed_head_sha"])):
        return False
    if not (_nonempty_str(entry["review_base_sha"])
            and SHA40_RE.fullmatch(entry["review_base_sha"])):
        return False
    if not _nonempty_str(entry["outcome"]):
        return False
    if not _nonempty_str(entry["reviewer_session_id"]):
        return False
    if type(entry["blocking_count"]) is not int:
        return False
    if entry["findings_ref"] is not None and not isinstance(entry["findings_ref"], str):
        return False
    return _nonempty_str(entry["ts"])


def require_not_consumed(rd, binding_id):
    """A consumption record freezes the binding's evidence: no binding-scoped
    write may land after (or during) integration, or the resume path could
    complete against evidence the gauntlet never saw."""
    try:
        consumed = envelope.read_consumed(rd, binding_id)
    except ValueError:
        consumed = True  # unreadable is as final as present
    _require(consumed is None,
             "binding envelope already integrated; writes are frozen")


# Rows that may follow a phase's latest row without superseding it. A live
# repair worker keeps its implement attempt across a review dispatched into
# the same workspace; a later plan or implement row still supersedes it. A
# ship gate keeps the review attempt it gates, so a main merge after the gate
# can still carry the approval.
TRAILING_PHASES = {"implement": frozenset({"review"}), "review": frozenset({"ship"})}


def attempt_matches(task, done, phase, workspace):
    """Native history requires the latest row of `phase`, followed only by
    native rows TRAILING_PHASES allows; wholly legacy history stays readable."""
    workers = task.get("workers", [])
    if not isinstance(workers, list):
        return False
    native = any(isinstance(w, dict) and "runtime" in w for w in workers)
    # A malformed or untyped successor cannot revive an older native attempt
    # or downgrade this task to the permissive legacy matching rules.
    if native and (not isinstance(workers[-1], dict) or "runtime" not in workers[-1]):
        return False
    positions = [i for i, w in enumerate(workers)
                 if isinstance(w, dict) and w.get("phase") == phase]
    if not positions:
        return not native
    worker = workers[positions[-1]]
    if native:
        # The selected row must itself be native: an untyped row can never
        # stand in for a native attempt's full identity.
        if "runtime" not in worker:
            return False
        allowed = TRAILING_PHASES.get(phase, frozenset())
        if not all(isinstance(w, dict) and "runtime" in w and w.get("phase") in allowed
                   for w in workers[positions[-1] + 1:]):
            return False
    if worker.get("workspace_id") != workspace:
        return False
    # Migration is additive: old attempts compare any recorded fields; native
    # attempts carry runtime and require the entire identity tuple.
    if "runtime" in worker and (worker["runtime"] not in ("claude", "codex")
            or not isinstance(worker.get("source_head_sha"), str)
            or not SHA40_RE.fullmatch(worker["source_head_sha"])):
        return False
    fields = ATTEMPT_FIELDS if "runtime" in worker else tuple(k for k in ATTEMPT_FIELDS if k in worker)
    return all(_nonempty_str(worker.get(key)) and done.get(key) == worker[key] for key in fields)


def has_native_attempt(task, phase) -> bool:
    """True when task's latest phase-matching worker is a native attempt row.

    Binding-scoped task records are all new; the legacy-permissive fallback in
    attempt_matches (no matching workers -> match) exists only to keep
    pre-native task history readable and must never apply to them.
    """
    if not isinstance(task, dict):
        return False
    workers = task.get("workers", [])
    if not isinstance(workers, list):
        return False
    matching = [w for w in workers if isinstance(w, dict) and w.get("phase") == phase]
    if not matching:
        return False
    worker = matching[-1]
    return "runtime" in worker and all(_nonempty_str(worker.get(key)) for key in ATTEMPT_FIELDS)


def latest_native_attempt(task, phase):
    """Last phase-matching worker row, only if it is a fully populated
    native attempt. Unlike attempt_matches this does not require the row
    to be the task's last row overall: an envelope grounds its implement
    attempt while a later review attempt legitimately follows it. Returns
    None (never a legacy fallback) when no such native row exists."""
    if not isinstance(task, dict) or not isinstance(task.get("workers"), list):
        return None
    matching = [w for w in task["workers"]
                if isinstance(w, dict) and w.get("phase") == phase]
    if not matching:
        return None
    worker = matching[-1]
    if "runtime" not in worker:
        return None
    if not all(_nonempty_str(worker.get(key)) for key in ATTEMPT_FIELDS):
        return None
    return worker


def has_attempt_rows(task, phase):
    """True when ANY phase-matching worker row exists, valid or not.

    latest_native_attempt answers "is there a well-formed dispatched
    attempt"; this answers "was anything ever dispatched" -- the
    null-attempt envelope paths must use this one, so a malformed row
    can never be laundered into "no attempt"."""
    if not isinstance(task, dict) or not isinstance(task.get("workers"), list):
        return False
    return any(isinstance(w, dict) and w.get("phase") == phase
               for w in task["workers"])


def _valid_task_shape(task) -> bool:
    """True when task parses to a dict whose workers is a list in which
    every element is a dict carrying a phase key. Used at the null-attempt
    gates alongside a separate file-presence flag, so a task file holding
    JSON null (parsed value None despite the file existing), a non-dict, a
    non-list workers, or any worker row missing a phase key all fail closed
    as malformed rather than being read as "nothing dispatched"."""
    if not isinstance(task, dict):
        return False
    workers = task.get("workers")
    if not isinstance(workers, list):
        return False
    return all(isinstance(w, dict) and "phase" in w for w in workers)


def _phased_worker_row(row) -> bool:
    """The unbound row rule, matching what _valid_task_shape requires."""
    return isinstance(row, dict) and "phase" in row


def _native_worker_row(row) -> bool:
    """The bound row rule: the native dispatch identity that
    outstanding_descendants requires of binding-scoped history -- a known
    phase, a runtime key, a non-empty string for every attempt field -- plus
    the identity VALUES settlement (attempt_matches) requires, so a row this
    accepts can always be settled and can never block teardown forever."""
    if not isinstance(row, dict):
        return False
    if row.get("phase") not in DESCENDANT_PHASES or "runtime" not in row:
        return False
    if not all(_nonempty_str(row.get(key)) for key in ATTEMPT_FIELDS):
        return False
    if row["runtime"] not in ("claude", "codex"):
        return False
    if not SHA40_RE.fullmatch(row["source_head_sha"]):
        return False
    if not valid_workspace_id(row["workspace_id"]):
        return False
    return row["pane_id"] != UNREADABLE_SENTINEL


def _attempt_tuple(row):
    """The native identity of a worker row, or None when it is legacy.

    outstanding_descendants gates on the FINAL row alone, so a SETTLED
    identity re-appended as that row reports a live successor's pane as
    already settled. reserve-dispatch refuses only that case; an unsettled
    repeat is a legitimate re-dispatch to a prior head."""
    if not isinstance(row, dict):
        return None
    values = tuple(row.get(key) for key in ATTEMPT_FIELDS)
    return values if all(_nonempty_str(value) for value in values) else None


PRIOR_ABSENT = object()
PRIOR_CORRUPT = object()


def read_prior_task(dest):
    """The parsed prior task record, PRIOR_ABSENT when no file exists, or
    PRIOR_CORRUPT when one exists but cannot be read or parsed.

    Read once per write-task invocation and reused for both the row rule and
    the append-only prefix check, so those two cannot observe different
    content. flock is advisory: a writer ignoring it could otherwise replace
    the record between two separate reads and slip an unvalidated row past a
    prefix check performed against the newer, shorter list."""
    try:
        return json.loads(read_payload_text(dest))
    except FileNotFoundError:
        # assert_current opens the account payload dir and the coordination
        # lock, so a MISSING one raises FileNotFoundError from here too. Left
        # unchecked that reads as "no prior record" and an intact history is
        # treated as a first write -- on the unbound path an explicit list
        # would then overwrite it. Re-assert so only a genuinely absent task
        # file reaches PRIOR_ABSENT.
        coordination.assert_transaction_current()
        return PRIOR_ABSENT
    except (OSError, ValueError, RecursionError):
        # RecursionError is a RuntimeError, not a ValueError, so deeply nested
        # JSON would otherwise escape and crash the repair path instead of
        # replacing the record. Reachable wherever the decoder recurses: the
        # pure-Python scanner always does, and CPython before 3.12 does even
        # with the C accelerator -- macOS system python3 is 3.9.
        # read_payload_text raises ValueError for a non-regular file and
        # UnicodeDecodeError for non-UTF-8 bytes, so both must be caught or an
        # unbound explicit repair -- which never read the record before -- dies
        # on a codec message instead of refusing usefully. But payload_parent
        # also asserts the owner transaction, and that failure surfaces as
        # ValueError too. Re-assert before classifying: if the transaction is
        # no longer current the error was never about this record's bytes, and
        # calling it corrupt would let an unbound repair overwrite an intact
        # record once the transaction recovered.
        coordination.assert_transaction_current()
        return PRIOR_CORRUPT


def _readable_row_count(prior):
    """Row count of a prior record's workers list, or None when the prior
    is absent, corrupt, not a dict, or has a non-list workers -- the shapes
    with no measurable dispatch history, which the unbound repair route
    (state-layout.md) must still be able to overwrite."""
    if prior is PRIOR_ABSENT or prior is PRIOR_CORRUPT or not isinstance(prior, dict):
        return None
    workers = prior.get("workers")
    return len(workers) if isinstance(workers, list) else None


def resolve_task_workers(rec, prior, bound):
    """Resolve the workers list write-task should persist for `rec`.

    `prior` is this invocation's single snapshot of the existing record, from
    read_prior_task.

    An absent workers key carries the prior list forward -- resolving to []
    only when no prior file exists -- so an omitted key can never launder a
    dispatched record into "no attempt".

    Only rows NEW in this write are checked against the row rule; rows
    inherited as the append-only prefix pass through untouched. Validating
    inherited rows would brick any record holding a row written before the
    rule existed: every payload would fail either the row rule or the
    append-only prefix check, leaving a binding that can no longer be written
    by any verb. Forward-only enforcement still holds -- a record can never
    gain a row the rule would refuse.

    Only rows NEW in this write face the row rule, which is per path because
    the readers differ: an unbound record is read by _valid_task_shape, a
    bound one additionally by outstanding_descendants, which is native-only.

    Repairing a record through an explicit list is an UNBOUND-path property,
    bounded by _readable_row_count: the list may not have fewer rows than a
    readable prior list.
    A malformed BOUND record is refused outright by the malformed-prior check
    below, so it has no repair payload; recovering one needs a fenced
    operation this verb does not provide.

    Binding-scoped dispatch history is append-only, and that check lives here
    rather than in the caller: it is what establishes which rows are inherited,
    so splitting the two would let a payload substitute a row at an inherited
    index and face no rule at all."""
    if "workers" not in rec:
        if prior is PRIOR_ABSENT:
            return []
        _require(
            prior is not PRIOR_CORRUPT and _valid_task_shape(prior),
            "bound task record is malformed; write-task cannot repair it"
            if bound else
            # One string for all four inputs that reach here -- corrupt,
            # non-dict, non-list workers, or a row missing phase. Naming the
            # rows would misadvise the first three, which have none to fix.
            "task record is unreadable or malformed; pass an explicit "
            "workers list, with a phase on every row",
        )
        return prior["workers"]
    workers = rec["workers"]
    _require(isinstance(workers, list), "task workers must be a list")
    inherited = 0
    if bound and prior is not PRIOR_ABSENT:
        _require(
            prior is not PRIOR_CORRUPT and _valid_task_shape(prior),
            "bound task record is malformed; write-task cannot repair it",
        )
        # Dispatch history is append-only so a superseded attempt can never
        # be erased to revive an older envelope (the P1 revival scenario):
        # every prior worker row must survive, in order, as a prefix of the
        # new list. Other fields (status, base_sha, review_head_sha, ...)
        # stay freely updatable -- base_sha mutation is a legitimate
        # rebase-redispatch, its abuse closed separately by the
        # approval-base binding check at emit/integrate.
        prior_workers = prior["workers"]
        _require(
            len(workers) >= len(prior_workers)
            and all(workers[i] == prior_workers[i]
                    for i in range(len(prior_workers))),
            "binding-scoped dispatch history is append-only",
        )
        inherited = len(prior_workers)
        # Persist the prior rows themselves, not the caller's copies of
        # them: `==` holds between True and 1, so an accepted prefix can
        # still differ from the record in JSON value types.
        workers = prior_workers + workers[inherited:]
    elif not bound:
        # An explicit list may rewrite launcher-scope rows (peer_name, status
        # are discovered after launch) but never drop one: an explicit [] over
        # a dispatched record would read as "nothing was ever dispatched".
        floor = _readable_row_count(prior)
        _require(floor is None or len(workers) >= floor,
                 "unbound dispatch history may not shrink; "
                 "open a fresh task id with reset-task")
    _require(
        all((_native_worker_row if bound else _phased_worker_row)(row)
            for row in workers[inherited:]),
        "new task workers must be native dispatch rows" if bound
        else "new task workers rows must be objects carrying a phase",
    )
    if bound:
        base = rec.get("base_sha")
        if base is None and isinstance(prior, dict):
            base = prior.get("base_sha")
        for row in workers[inherited:]:
            if row.get("phase") != "review":
                continue
            pin = row.get("review_base_sha")
            _require(isinstance(pin, str) and bool(SHA40_RE.fullmatch(pin))
                     and pin == base,
                     "a bound review row must pin the task base_sha as "
                     "review_base_sha")
    return workers


RETIRED_REVIEWS_KEY = "retired_review_launch_ids"
REVIEW_CARRY_KEY = "review_carry"
WORKSPACE_CLOSED_KEY = "workspace_closed"
WORKSPACE_ROOT_PANE_KEY = "workspace_root_pane"


def review_retired(task, done) -> bool:
    """A review record from a launch the task retired never carries verdict
    authority, whatever the task status. A present but malformed list
    retires every record (fail closed)."""
    if not isinstance(task, dict) or RETIRED_REVIEWS_KEY not in task:
        return False
    retired = task[RETIRED_REVIEWS_KEY]
    if not isinstance(retired, list):
        return True
    return isinstance(done, dict) and done.get("launch_id") in retired


def _latest_review_launch(workers):
    rows = [w for w in workers if isinstance(w, dict) and w.get("phase") == "review"]
    return rows[-1].get("launch_id") if rows else None


def apply_retired_reviews(rec, prior, workers):
    """Set rec's launcher retirement list (spec D2) in place.

    Append-only against the prior record; an omitted key inherits it. A
    change of a non-null review pin also retires the prior record's latest
    review launch, so a reset or re-pin can never revive an abandoned
    reviewer's verdict."""
    prior_rec = prior if isinstance(prior, dict) else {}
    if RETIRED_REVIEWS_KEY in prior_rec and not isinstance(prior_rec[RETIRED_REVIEWS_KEY], list):
        # A malformed value retires every record (review_retired). Carry it
        # verbatim, so no ordinary write can normalize it away.
        malformed = prior_rec[RETIRED_REVIEWS_KEY]
        _require(rec.get(RETIRED_REVIEWS_KEY, malformed) == malformed,
                 "retired_review_launch_ids is append-only")
        rec[RETIRED_REVIEWS_KEY] = malformed
        return
    inherited = prior_rec.get(RETIRED_REVIEWS_KEY, [])
    supplied = rec.get(RETIRED_REVIEWS_KEY, inherited)
    _require(isinstance(supplied, list) and supplied[: len(inherited)] == inherited,
             "retired_review_launch_ids is append-only")
    added = supplied[len(inherited):]
    # Only string ids: launcher validation accepts a review row whose
    # launch_id is any value, and an unhashable one must not crash a write.
    review_ids = {w["launch_id"] for w in workers
                  if isinstance(w, dict) and w.get("phase") == "review"
                  and isinstance(w.get("launch_id"), str)}
    for launch_id in added:
        _require(isinstance(launch_id, str) and bool(SHELL_SAFE_RE.fullmatch(launch_id)),
                 "retired launch ids must be shell-safe strings")
        _require(launch_id in review_ids,
                 "a retired launch id must name a review attempt")
    _require(len(set(added)) == len(added) and not any(i in added for i in inherited),
             "retired launch ids must be unique")
    retired = list(supplied)
    old_pin = prior_rec.get("review_head_sha")
    if isinstance(old_pin, str) and old_pin and rec.get("review_head_sha") != old_pin:
        prior_workers = prior_rec.get("workers")
        latest = _latest_review_launch(prior_workers if isinstance(prior_workers, list) else [])
        if isinstance(latest, str) and latest not in retired:
            retired.append(latest)
    rec.pop(RETIRED_REVIEWS_KEY, None)
    if retired:
        rec[RETIRED_REVIEWS_KEY] = retired


def apply_review_carry(rec, prior) -> None:
    """Keep review_carry single-writer (carry-review): inherited when
    omitted, refused when supplied changed, dropped when the pin changes."""
    prior_rec = prior if isinstance(prior, dict) else {}
    if rec.get("review_head_sha") != prior_rec.get("review_head_sha"):
        rec.pop(REVIEW_CARRY_KEY, None)
        return
    if REVIEW_CARRY_KEY not in rec:
        if REVIEW_CARRY_KEY in prior_rec:
            rec[REVIEW_CARRY_KEY] = prior_rec[REVIEW_CARRY_KEY]
        return
    _require(REVIEW_CARRY_KEY in prior_rec and rec[REVIEW_CARRY_KEY] == prior_rec[REVIEW_CARRY_KEY],
             "review_carry is written only by carry-review")


REVIEW_DISPATCH_KEY = "review_dispatch_launch_id"


def apply_review_dispatch(rec, prior, workers) -> None:
    """Refuse a review-dispatched claim without a fresh launched review row.

    A claim is a write that enters review-dispatched or moves the pin while in
    it. The newest row must be a launched review at the pinned head whose
    launch no earlier claim used and that is not retired. The key is
    single-writer: inherited when omitted, refused when supplied changed."""
    prior_rec = prior if isinstance(prior, dict) else {}
    if REVIEW_DISPATCH_KEY not in rec:
        if REVIEW_DISPATCH_KEY in prior_rec:
            rec[REVIEW_DISPATCH_KEY] = prior_rec[REVIEW_DISPATCH_KEY]
    else:
        _require(REVIEW_DISPATCH_KEY in prior_rec
                 and rec[REVIEW_DISPATCH_KEY] == prior_rec[REVIEW_DISPATCH_KEY],
                 "review_dispatch_launch_id is written only by write-task")
    if rec.get("status") != "review-dispatched":
        return
    if (prior_rec.get("status") == "review-dispatched"
            and prior_rec.get("review_head_sha") == rec.get("review_head_sha")):
        return
    row = workers[-1] if workers else None
    launch_id = row.get("launch_id") if isinstance(row, dict) else None
    _require(isinstance(row, dict) and row.get("phase") == "review"
             and row.get("status") == "launched"
             and isinstance(launch_id, str) and bool(launch_id),
             "review-dispatched needs the newest workers row to be a launched "
             "review attempt")
    pin = rec.get("review_head_sha")
    _require(isinstance(pin, str) and pin == row.get("source_head_sha"),
             "review_head_sha must equal the launched review's source_head_sha")
    retired = rec.get(RETIRED_REVIEWS_KEY)
    _require(launch_id != prior_rec.get(REVIEW_DISPATCH_KEY)
             and not (isinstance(retired, list) and launch_id in retired),
             "the newest review launch already backed a review-dispatched "
             "write or is retired")
    rec[REVIEW_DISPATCH_KEY] = launch_id


def workspace_closed(task) -> bool:
    """True while close-idle's marker names the record's own workspace."""
    marker = task.get(WORKSPACE_CLOSED_KEY)
    return (isinstance(marker, dict) and isinstance(task.get("workspace_id"), str)
            and marker.get("workspace_id") == task["workspace_id"])


def apply_workspace_keys(rec, prior) -> None:
    """Keep workspace_closed and workspace_root_pane single-writer (close-idle,
    reopen): inherited when omitted, refused when supplied changed. A record
    that has been reopened also pins workspace_id, so a stale full-record copy
    cannot restore the closed workspace."""
    prior_rec = prior if isinstance(prior, dict) else {}
    if rec.get("workspace_id") != prior_rec.get("workspace_id"):
        _require(WORKSPACE_ROOT_PANE_KEY not in prior_rec,
                 "workspace_id is written only by reopen after a reopen")
        rec.pop(WORKSPACE_CLOSED_KEY, None)
        prior_rec = {k: v for k, v in prior_rec.items() if k != WORKSPACE_CLOSED_KEY}
    for key in (WORKSPACE_CLOSED_KEY, WORKSPACE_ROOT_PANE_KEY):
        if key not in rec:
            if key in prior_rec:
                rec[key] = prior_rec[key]
            continue
        _require(key in prior_rec and rec[key] == prior_rec[key],
                 f"{key} is written only by close-idle and reopen")


def completion_mismatch(task, done, live_head_sha, workspace):
    """First reason `done` does not complete `task` at live_head_sha, else None."""
    if not isinstance(task, dict):
        return "no readable task record"
    if not isinstance(done, dict):
        return "no readable done record"
    if not attempt_matches(task, done, "implement", workspace):
        return "done record does not match the dispatched implement attempt"
    if done.get("outcome") != "completed":
        return f"outcome {_shown(done.get('outcome'))} != completed"
    if done.get("task_id") != task.get("task_id"):
        return f"task_id {_shown(done.get('task_id'))} != task {_shown(task.get('task_id'))}"
    # Provenance: the record must come from the workspace the orchestrator
    # dispatched for this task, not a foreign/older worker that raced the file.
    if done.get("workspace_id") != workspace:
        return f"workspace_id {_shown(done.get('workspace_id'))} != requested {_shown(workspace)}"
    if done.get("head_sha") != live_head_sha:
        return f"head_sha {_shown(done.get('head_sha'))} != live {_shown(live_head_sha)}"
    if done.get("base_sha") != task.get("base_sha"):
        return f"base_sha {_shown(done.get('base_sha'))} != task {_shown(task.get('base_sha'))}"
    if done.get("head_sha") == done.get("base_sha"):  # need a commit past base
        return f"head_sha {_shown(done.get('head_sha'))} == base_sha (no commit past base)"
    return None


def is_completed(task, done, live_head_sha, workspace) -> bool:
    return completion_mismatch(task, done, live_head_sha, workspace) is None


def plan_record_matches(task, done, head_sha, workspace) -> bool:
    """The done record is this task's completed plan attempt at head_sha."""
    return (isinstance(task, dict) and isinstance(done, dict)
            and done.get("task_id") == task.get("task_id")
            and done.get("phase") == "plan" and done.get("outcome") == "completed"
            and done.get("head_sha") == head_sha
            and done.get("base_sha") == task.get("base_sha")
            and attempt_matches(task, done, "plan", workspace))


@functools.lru_cache(maxsize=1)
def _mock_suffixes():
    return _co_review_module("review").MOCK_SUFFIXES


def frozen_ref_ok(ref, root, task_root, expected_metadata=None, repo_id=None) -> bool:
    """One frozen artifact reference: kind, containment, suffix and digest.

    A mock must also carry an image or design suffix, so the PRD cannot pass
    as one. `expected_metadata` (with `repo_id`) checks `task` and `source` when given.
    """
    if not isinstance(ref, dict):
        return False
    name, digest = ref.get("path"), ref.get("sha256")
    if not isinstance(name, str) or not isinstance(digest, str) or not re.fullmatch(r"[a-f0-9]{64}", digest):
        return False
    path = coordination.payload_path(name)
    if not Path(name).is_absolute() or ".." in Path(name).parts or (path != root and root not in path.parents):
        return False
    try:
        relative = path.relative_to(task_root)
    except ValueError:
        return False
    # The helper's launch directory may be reserved before dispatch and
    # need not equal the worker launch ID. It must be one safe component.
    if len(relative.parts) != 2 or not valid_task_id(relative.parts[0]):
        return False
    if ref.get("kind") == "mock" and path.suffix not in _mock_suffixes():
        return False
    if expected_metadata is not None:
        if "task" in ref and (not isinstance(ref["task"], dict) or any(ref["task"].get(key) != value for key, value in expected_metadata.items())):
            return False
        if "source" in ref and (not isinstance(ref["source"], dict) or ref["source"].get("repo_id") != repo_id or ref["source"].get("sha256") != digest):
            return False
    try:
        return hashlib.sha256(read_payload_bytes(path)).hexdigest() == digest
    except (OSError, ValueError):
        return False


def is_plan_completed(task, done, head_sha, workspace, payload_root) -> bool:
    """Confirm the current planning milestone using immutable private artifacts."""
    if not plan_record_matches(task, done, head_sha, workspace):
        return False
    artifacts = task.get("plan_artifacts")
    if artifacts is None:
        # A hand-built task may omit them; the correlated done record above
        # carries the same references, still hash-checked below.
        artifacts = done.get("plan_artifacts")
    if not isinstance(artifacts, list) or not artifacts or done.get("plan_artifacts") != artifacts:
        return False
    if any(not isinstance(ref, dict) for ref in artifacts):
        return False
    # One PRD (kind spec); a legacy spec+plan pair still confirms.
    kinds = [ref.get("kind") for ref in artifacts if ref.get("kind") != "mock"]
    if kinds.count("spec") != 1 or kinds.count("plan") > 1 or len(kinds) != kinds.count("spec") + kinds.count("plan"):
        return False
    root = coordination.payload_path(payload_root)
    selected = _PAYLOAD_SELECTION.get()
    account_root = account_payload_root(selected["scope"]) if selected else root
    slug = task.get("repo_slug")
    repo_id = task.get("repo_id")
    if selected:
        context = selected["context"]
        slug = repo_slug(_git(context["root"], "remote", "get-url", "origin") or "", context["common_dir"])
        repo_id = context["repo_id"]
        if task.get("repo_slug", slug) != slug or task.get("repo_id", repo_id) != repo_id:
            return False
    elif repo_id is None:
        repo_id = coordination.bound_repo_id(slug)
    if not valid_repo_slug(slug) or not valid_task_id(task.get("task_id")):
        return False
    if root != account_root and account_root not in root.parents:
        return False
    task_root = account_root / "herdr-orch" / slug / "artifacts" / task["task_id"]
    expected_metadata = {
        "task_id": task["task_id"],
        "repo_id": repo_id,
        "account_id": selected["scope"]["account_id"] if selected else coordination.account_id_for_root(account_root),
    }
    if any(not frozen_ref_ok(ref, root, task_root, expected_metadata, repo_id) for ref in artifacts):
        return False
    # The director names mock sources in the plan focus; the frozen mocks must
    # cover exactly those source paths, each once.
    mocks = [ref for ref in artifacts if ref.get("kind") == "mock"]
    sources = [(ref.get("source") or {}).get("path") for ref in mocks]
    if len(set(sources)) != len(sources) or len({ref["sha256"] for ref in mocks}) != len(mocks):
        return False
    if "expected_mocks" in task:
        expected = task["expected_mocks"]
        if not isinstance(expected, list) or any(not isinstance(item, str) or not item for item in expected):
            return False
        if sorted(sources, key=str) != sorted(expected):
            return False
    return True


def should_dispatch_review(task, head_sha) -> bool:
    if not isinstance(task, dict) or task.get("status") != "completed":
        return False
    if task.get("iterate") == "on":
        return False
    return task.get("review_head_sha") != head_sha


DEV_FLOW_PATH = ".claude/herdr-dev-flow.json"
DEV_FLOW_KEYS = frozenset({"v", "full_paths", "full_suite"})
DEV_FLOW_BAD_CHARS = re.compile(r"[\s*?\[]")


def dev_flow_error(obj):
    """None for a valid dev-flow object, else the first reason it is invalid."""
    if not isinstance(obj, dict):
        return "dev-flow file is not a JSON object"
    extra = sorted(set(obj) - DEV_FLOW_KEYS)
    if extra:
        return f"unknown key {extra[0]!r}"
    if type(obj.get("v")) is not int or obj["v"] != 1:
        return "v must be 1"
    paths = obj.get("full_paths")
    if not isinstance(paths, list) or not 1 <= len(paths) <= 200:
        return "full_paths must be a list of 1 to 200 entries"
    for entry in paths:
        if not isinstance(entry, str) or not entry or DEV_FLOW_BAD_CHARS.search(entry):
            return f"invalid full_paths entry {entry!r}"
        if entry.startswith("/") or any(seg in ("", "..") for seg in entry.removesuffix("/").split("/")):
            return f"invalid full_paths entry {entry!r}"
    if "full_suite" in obj:
        suite = obj["full_suite"]
        if not isinstance(suite, str) or not 1 <= len(suite) <= 200 or re.search(r"[\r\n]", suite):
            return "full_suite must be a one-line string of 1 to 200 characters"
    return None


def dev_flow_at(worktree, merge_base):
    """(file bytes, parsed object) of the dev-flow file at a commit, or (None, None) when absent."""
    try:
        text = context_git(worktree, "show", f"{merge_base}:{DEV_FLOW_PATH}")
    except (OSError, subprocess.SubprocessError):
        return None, None
    try:
        return text.encode("utf-8"), json.loads(text)
    except ValueError:
        return text.encode("utf-8"), text


def dev_tier(worktree, base_ref, paths=None, designated=None, base_sha=None) -> dict:
    """The development tier of a branch: `light` only when the dev-flow file at
    the merge base is valid and no changed path reaches a full-tier entry or a
    co-review blocking-class path. Every failure is `full`. Refs resolve to
    commit OIDs once, at entry. A task's recorded `base_sha` replaces the merge
    base with the director-written commit, because a worker can move the local
    `origin/<branch>` ref; it must be an ancestor of HEAD."""
    head = _git(worktree, "rev-parse", "--verify", "HEAD^{commit}")
    base = (_git(worktree, "rev-parse", "--verify", f"{base_ref}^{{commit}}")
            if isinstance(base_ref, str) and base_ref else None)
    mb = _git(worktree, "merge-base", base, head) if head and base else None
    result = {"tier": "full", "reasons": [], "head": head, "merge_base": mb}
    if base_sha is not None:
        anchored = (isinstance(base_sha, str) and SHA40_RE.fullmatch(base_sha) and head
                    and _git_ancestor(worktree, base_sha, head) == "yes")
        if not anchored:
            return full_reason(result, "task base_sha is not an ancestor of HEAD")
        mb = result["merge_base"] = base_sha

    def full(reason):
        return full_reason(result, reason)

    if designated == "full":
        return full("task designated full")
    if not mb:
        return full("merge base is unreadable")
    raw, obj = dev_flow_at(worktree, mb)
    if raw is None:
        return full(f"{DEV_FLOW_PATH} is absent at the merge base")
    error = dev_flow_error(obj)
    if error:
        return full(f"{DEV_FLOW_PATH} is invalid: {error}")
    if paths is None:
        listed = _git(worktree, "diff", "--no-renames", "--name-only", "-z", mb, head)
        if listed is None:
            return full("changed paths are unreadable")
        paths = [p for p in listed.split("\0") if p]
    if not paths:
        return full("the changed path list is empty")
    change_class = _co_review_module("change_class")
    gate, blocking = change_class.path_class, change_class.BLOCKING_CLASSES
    hits = [p for p in paths
            if any(p.startswith(e) if e.endswith("/") else p == e for e in obj["full_paths"])
            or gate(p) in blocking]
    if hits:
        shown = hits[:5] + ([f"and {len(hits) - 5} more"] if len(hits) > 5 else [])
        result["reasons"] = [f"full-tier path: {p}" if i < 5 else p for i, p in enumerate(shown)]
        return result
    result["tier"] = "light"
    return result


def full_reason(result, reason) -> dict:
    result["reasons"] = [reason]
    return result


def confirm_light_reason(task, head, worktree=None):
    """None when a light acceptance holds at `head`, else one reason."""
    mark = task.get("light_accept") if isinstance(task, dict) else None
    if not isinstance(mark, dict):
        return "no light acceptance recorded"
    if task.get("status") != "reviewed":
        return f"task status is {task.get('status')!r}, not reviewed"
    if not (head and task.get("review_head_sha") == head and mark.get("head") == head):
        return "the acceptance pin does not equal the live head"
    wt = worktree or task.get("worktree")
    live = _git(wt, "rev-parse", "HEAD") if isinstance(wt, str) and wt else None
    if live != head:
        return "the worktree head moved since the acceptance"
    tier = dev_tier(wt, task.get("base_ref"), designated=task.get("dev_tier"),
                    base_sha=task.get("base_sha"))
    if tier["tier"] != "light":
        return "tier is now full: " + "; ".join(tier["reasons"])
    return None


def apply_dev_tier(rec, prior) -> None:
    """Keep dev_tier sticky: `full` is inherited, never removed or changed, and
    never held with a light_accept marker."""
    prior_rec = prior if isinstance(prior, dict) else {}
    if "dev_tier" not in rec and "dev_tier" in prior_rec:
        rec["dev_tier"] = prior_rec["dev_tier"]
    if "dev_tier" in rec:
        _require(rec["dev_tier"] == "full", 'dev_tier may only be "full"')
    _require("dev_tier" not in prior_rec or rec.get("dev_tier") == prior_rec["dev_tier"],
             "dev_tier full is sticky; it cannot be removed or changed")
    _require(not (rec.get("dev_tier") == "full" and LIGHT_ACCEPT_KEY in rec),
             "a full designation needs the task reset to completed first")


def check_iterate(rec) -> None:
    """Validate the iterate field and its pin invariant on a task record."""
    _require(rec.get("iterate", "off") in ("on", "off"), 'iterate must be "on" or "off"')
    _require(not (rec.get("iterate") == "on" and rec.get("review_head_sha")),
             "iterate mode needs review_head_sha null: no review pin while iterating")


def apply_iterate(rec, prior) -> None:
    """Inherit iterate when omitted, validate it, and gate turning it on."""
    prior_rec = prior if isinstance(prior, dict) else {}
    if "iterate" not in rec and "iterate" in prior_rec:
        rec["iterate"] = prior_rec["iterate"]
    check_iterate(rec)
    if rec.get("iterate") == "on" and prior_rec.get("iterate") != "on":
        rows = rec.get("workers") or []
        last = rows[-1] if rows else None
        _require(last is None or (isinstance(last, dict)
                                  and last.get("phase") in ("plan", "implement")),
                 "iterate mode starts only when the newest dispatch row is plan or "
                 "implement; start the next implement attempt first")


LIGHT_ACCEPT_KEY = "light_accept"


def apply_light_accept(rec, prior) -> None:
    """Keep light_accept single-writer (accept-light), the apply_review_carry rule."""
    prior_rec = prior if isinstance(prior, dict) else {}
    if rec.get("review_head_sha") != prior_rec.get("review_head_sha"):
        rec.pop(LIGHT_ACCEPT_KEY, None)
        return
    if LIGHT_ACCEPT_KEY not in rec:
        if LIGHT_ACCEPT_KEY in prior_rec:
            rec[LIGHT_ACCEPT_KEY] = prior_rec[LIGHT_ACCEPT_KEY]
        return
    _require(LIGHT_ACCEPT_KEY in prior_rec and rec[LIGHT_ACCEPT_KEY] == prior_rec[LIGHT_ACCEPT_KEY],
             "light_accept is written only by accept-light")


REVIEW_SECS_PER_FILE = 20
REVIEW_GRACE_SECS = 600
REVIEW_DEADLINE_DEFAULTS = {"deadline_floor_secs": 900, "deadline_ceiling_secs": 3600}
REVIEW_DEADLINE_BOUNDS = (60, 14400)


def _review_deadline_config(rd):
    """(floor, ceiling) from config.json `review`; a bad value takes its default."""
    section = read_config(rd).get("review")
    section = section if isinstance(section, dict) else {}
    lo, hi = REVIEW_DEADLINE_BOUNDS
    values = {}
    for key, default in REVIEW_DEADLINE_DEFAULTS.items():
        v = section.get(key)
        ok = isinstance(v, int) and not isinstance(v, bool) and lo <= v <= hi
        values[key] = v if ok else default
    floor = values["deadline_floor_secs"]
    return floor, max(floor, values["deadline_ceiling_secs"])


def _pinned_contract_secs(task):
    """Summed timeout_secs of the task's pinned contract, or None when the
    pin, the file, its digest, or its schema cannot be established."""
    wt, rel, pin = task.get("worktree"), task.get("contract_path"), task.get("contract_sha256")
    if not all(isinstance(v, str) and v for v in (wt, rel, pin)):
        return None
    path = Path(wt) / rel
    try:
        if path.is_symlink() or not contained(path, wt) or not path.is_file():
            return None
        data = path.read_bytes()
        rec = json.loads(data)
    except (OSError, ValueError):
        return None
    if hashlib.sha256(data).hexdigest() != pin:
        return None
    if validate_contract(rec, task.get("task_id")) is not None:
        return None
    return sum(cmd.get("timeout_secs", CONTRACT_DEFAULT_TIMEOUT) for cmd in rec["commands"])


def _review_diff_files(task):
    """Files changed between the base and the dispatched review head, or None."""
    wt, base, head = task.get("worktree"), task.get("base_sha"), task.get("review_head_sha")
    if not isinstance(wt, str) or not Path(wt).is_dir():
        return None
    if not all(isinstance(s, str) and SHA40_RE.fullmatch(s) for s in (base, head)):
        return None
    out = _git(wt, "diff", "--name-only", base, head)
    if out is None:
        return None
    return len([line for line in out.splitlines() if line.strip()])


def review_deadline(rd, task, now_ns):
    """The sized bound for the task's latest native review row.

    Recomputed on every call; an input that cannot be established makes the
    deadline the ceiling, so a missing input never cuts a review short."""
    floor, ceiling = _review_deadline_config(rd)
    contract, files = _pinned_contract_secs(task), _review_diff_files(task)
    if contract is None or files is None:
        deadline = ceiling
    else:
        deadline = min(ceiling, floor + contract + REVIEW_SECS_PER_FILE * files)
    hard = deadline + REVIEW_GRACE_SECS
    row = latest_native_attempt(task, "review")
    started = row.get("started_ns") if row else None
    if isinstance(started, int) and not isinstance(started, bool):
        elapsed = now_ns - started
        if elapsed < deadline * 1_000_000_000:
            state, target = "running", deadline
        elif elapsed < hard * 1_000_000_000:
            state, target = "overdue", hard
        else:
            state, target = "expired", None
        if target is None:
            remaining = "0"
        else:
            left = started + target * 1_000_000_000 - now_ns
            remaining = str(max(0, -(-left // 1_000_000_000)))
    else:
        state, remaining = "unknown", "unknown"
    return {"launch": row.get("launch_id") if row else "unknown",
            "deadline_secs": deadline, "hard_secs": hard,
            "state": state, "remaining": remaining,
            "contract": "unknown" if contract is None else contract,
            "files": "unknown" if files is None else files}


CHECKIN_TERMINAL = frozenset({"failed", "abandoned", "merged"})
_REVIEW_STATES = frozenset({"review-dispatched", "reviewed", "changes-requested"})


# Rules that read a live herdr poll. `pending` runs without one, so it skips them.
POLL_RULES = frozenset({"unknown", "abandoned-candidate", "blocked", "unblocked",
                        "relaunch-dead-worker", "reprompt-stalled", "exit-idle-worker", "close-idle"})

# Idle time before a worker with no done record counts as stalled; keeps a
# fresh launch, reprompt or subagent wait quiet.
STALL_GRACE_SECS = 600

# Stopped-child bar. ps has no stop time, so process age stands in for it.
STOPPED_PROCESS_SECS = 300


def _runtime_rows(task):
    """The task's workers[] rows that record a runtime process and a pane."""
    rows = []
    for w in task.get("workers") or []:
        if not isinstance(w, dict):
            continue
        pid, started, pane = w.get("runtime_pid"), w.get("runtime_started_ns"), w.get("pane_id")
        if (type(pid) is int and pid > 1 and type(started) is int
                and isinstance(pane, str) and pane):
            rows.append(w)
    return rows


def stopped_processes(task, table, now):
    """[(pane, pid, started_epoch, age_secs, name)] sorted by pid: strict
    descendants in state T, at least STOPPED_PROCESS_SECS old, of each
    proven runtime process of the task. table is herdr_dispatch._process_table()."""
    import herdr_dispatch  # lazy: herdr_dispatch imports this module

    children = {}
    for pid, entry in table.items():
        children.setdefault(entry[0], []).append(pid)
    hits, walked = [], set()
    for row in _runtime_rows(task):
        root = row["runtime_pid"]
        entry = table.get(root)
        if root in walked or entry is None or entry[1].startswith("Z"):
            continue
        if abs(entry[2] * 10**9 - row["runtime_started_ns"]) > herdr_dispatch.START_SLOP_NS:
            continue
        walked.add(root)
        pane = row["pane_id"] if SHELL_SAFE_RE.match(row["pane_id"]) else "unknown"
        stack, seen = list(children.get(root, [])), {root}
        while stack:
            pid = stack.pop()
            if pid in seen:
                continue
            seen.add(pid)
            stack.extend(children.get(pid, []))
            _, stat, start, command = table[pid]
            age = int(now - start)
            if stat.startswith("T") and age >= STOPPED_PROCESS_SECS:
                words = command.split()
                name = os.path.basename(words[0]) if words else ""
                if not (name and SHELL_SAFE_RE.match(name)):
                    name = "unknown"
                hits.append((pane, pid, int(start), age, name))
    return sorted(hits, key=lambda h: h[1])


def checkin_rules(f):
    """(name, fires) pairs in precedence order; the first firing rule wins."""
    status = f.get("status")
    return (
        ("unknown", not f.get("poll_ok")
                    or (f.get("head") is None and f.get("worktree_exists"))),
        ("abandoned-candidate", f.get("live") == "absent"
                                and not f.get("worktree_exists")
                                and not f.get("completed")),
        ("blocked", f.get("live") == "blocked" and status != "blocked"),
        ("unblocked", status == "blocked" and f.get("live") != "blocked"),
        ("carry-review", f.get("review_carry_due")),
        ("stale-review-reset", (status in _REVIEW_STATES and f.get("review_stale"))
                               or f.get("review_pin_orphaned")),
        ("confirm-review", f.get("reviewed") and status != "reviewed"),
        ("changes-requested", f.get("review_correlates") and not f.get("reviewed")
                              and status != "changes-requested"),
        ("owner-feedback", f.get("owner_feedback")),
        ("accept-light", f.get("accept_light")),
        ("dispatch-review", f.get("dispatch_review")),
        # A completion at the head already under review is not new work.
        ("confirm-completion", f.get("completed") and status != "completed"
                               and not (status in _REVIEW_STATES
                                        and f.get("review_at_head"))),
        ("confirm-plan", f.get("plan_completed") and not f.get("plan_advanced")),
        ("mech-ledger", f.get("mech_unsettled")),
        # done_outcome is already gated on correlating to the CURRENT attempt
        # (Task 6), which is what stops a superseded record firing forever.
        # Section 9 has no `paused` status, so there is no status gate to add.
        ("paused", f.get("done_outcome") == "paused"),
        ("failed", f.get("done_outcome") == "failed"),
        ("relaunch-dead-worker", f.get("dead_worker")),
        ("reprompt-stalled", f.get("stalled")),
        ("exit-idle-worker", f.get("idle_settled")),
        ("ship", f.get("ship_pending")),
        ("close-idle", f.get("idle_close")),
    )


def checkin_action(f) -> str:
    """The transition the director still has to write, or "none".

    Every rule is gated on the transition NOT already being recorded. Firing
    on evidence alone would make `changed: yes` permanent: is_reviewed
    consults only the review record and review_head_sha, never task.status, so
    a task parked in `reviewed` awaiting a human merge would ask for
    confirm-review on every check-in forever.
    """
    if f.get("status") in CHECKIN_TERMINAL:
        return "none"
    for name, fires in checkin_rules(f):
        if fires:
            return name
    return "none"


def pending_action(f) -> str:
    """checkin_action for facts gathered without a herdr poll: the poll rules
    are skipped instead of reporting `unknown`."""
    if f.get("status") in CHECKIN_TERMINAL:
        return "none"
    for name, fires in checkin_rules(f):
        if fires and name not in POLL_RULES:
            return name
    return "none"


# One entry per checkin_rules name: (kind, template). A run entry's template
# is the adapter verb; ask and read templates take {head7}, {ws} and the dead_* facts.
NEXT_ACTIONS = {
    "confirm-plan": ("run", "advance"),
    "confirm-review": ("run", "accept-review"),
    "accept-light": ("run", "accept-light"),
    "exit-idle-worker": ("run", "settle"),
    "close-idle": ("run", "close-idle"),
    "reprompt-stalled": ("run", "reprompt"),
    "confirm-completion": ("read", "references/reconciliation.md (Completion correlation), then "
                                   "references/review-dispatch.md"),
    "dispatch-review": ("read", "references/review-dispatch.md: write the focus file, then "
                                "dispatch-gate --phase review"),
    "carry-review": ("read", "references/checkin-actions.md (carry-review)"),
    "stale-review-reset": ("read", "references/checkin-actions.md (stale-review-reset)"),
    "unblocked": ("read", "SKILL.md section 9 (blocked -> in-progress)"),
    "mech-ledger": ("read", "references/legacy-wrappers.md (Legacy run-mech status, "
                                   "fallback, relaunch and spend)"),
    "ship": ("read", "references/ship-step.md (Ship step): merge-ready, then "
                     "dispatch-gate --phase ship"),
    "unknown": ("read", "references/reconciliation.md (Full reconciliation)"),
    "changes-requested": ("ask", "Review at {head7} requested changes: render a repair brief "
                                 "(references/review-dispatch.md step 6), or return the task to design?"),
    "owner-feedback": ("ask", "Iterate round at {head7} is ready for the owner: send their "
                              "feedback to the worker, or record their approval "
                              "(references/iterate-mode.md (Feedback round))?"),
    "blocked": ("ask", "Worker in {ws} is blocked: read its pane and answer it, or stop it?"),
    "abandoned-candidate": ("ask", "Workspace {ws} and its worktree are gone with no completion: "
                                   "record abandoned?"),
    "paused": ("ask", "Attempt paused at {head7}: relaunch, re-brief, or stop?"),
    "failed": ("ask", "Attempt failed at {head7}: repair, relaunch, or record failed?"),
    "relaunch-dead-worker": ("ask", "Worker {agent} ({phase} launch {launch}, pane {pane}) is "
                                    "gone with no done record: relaunch the {phase} phase "
                                    "(references/checkin-actions.md), or stop?"),
}
ADAPTER_PATH = Path(__file__).resolve().parent / "herdr_dispatch.py"


def _command(script, verb, *args) -> str:
    return " ".join(shlex.quote(str(a)) for a in ("python3", script, verb, *args))


def next_line(task, facts, ctx):
    """The `next:` line under one check-in task line, or None for no action."""
    action = facts["action"]
    if action == "none":
        return None
    kind, template = NEXT_ACTIONS[action]
    if facts.get("repair_auto") and action in ("changes-requested", "ship"):
        return ("  next: read references/auto-actions.md (Repair) (auto-repair): note the findings "
                "file, render the repair brief, launch, then re-review and re-gate")
    if action == "ship" and facts.get("ship_changes"):
        head7 = (facts.get("head") or "unknown")[:7]
        return (f"  next: ask Ship gate at {head7} requested changes after two repair "
                "rounds: repair again, or return the task to design?")
    if kind != "run":
        head7 = (facts.get("head") or "unknown")[:7]
        text = template.format(head7=head7, ws=facts.get("ws"),
                               agent=facts.get("dead_agent"), phase=facts.get("dead_phase"),
                               launch=facts.get("dead_launch"), pane=facts.get("dead_pane"))
        return f"  next: {kind} {text}"
    account = ["--runtime", ctx["runtime"]] + (["--personal"] if ctx["personal"] else [])
    fenced = ["--session", ctx["session"], "--fence", str(ctx["fence"])]
    if template == "settle":
        args = ["--repo-slug", ctx["repo_slug"], "--task-id", facts["task_id"], *fenced,
                "--workspace-id", facts["idle_ws"], "--cwd", task.get("worktree") or "",
                "--launch-id", facts["idle_launch"], *account]
    elif template == "close-idle":
        args = ["--repo-slug", ctx["repo_slug"], "--task-id", facts["task_id"], *fenced,
                "--workspace-id", facts["idle_close_ws"], "--cwd", task.get("worktree") or "",
                *account]
    elif template == "reprompt":
        args = ["--repo-slug", ctx["repo_slug"], "--task-id", facts["task_id"], *fenced,
                "--workspace-id", facts["stall_ws"], "--launch-id", facts["stall_launch"],
                "--phase", facts["stall_phase"], "--cwd", task.get("worktree") or "",
                "--prompt-file", "<prompt-file>", "--runtime", facts["stall_runtime"],
                *(["--personal"] if ctx["personal"] else [])]
    else:
        args = ["--repo-slug", ctx["repo_slug"], "--repo-path", ctx["repo_path"], *account,
                *fenced, "--task-id", facts["task_id"]]
    return f"  next: run {_command(ADAPTER_PATH, template, *args)}"


def rollover_outgoing_status(rd, ns, poll):
    """(pane, status) when the check-in should offer close-outgoing, else None."""
    if poll is None:
        return None
    verdict, info = outgoing_authority(rd, ns.session, ns.fence)
    if verdict != "ok":
        return None
    pane = info["adopted"]["from_pane"]
    if any(r.get("result") == "exiting" for r in info["outgoing"]):
        return pane, "exiting"
    for agents in poll["agents"].values():
        for agent in agents:
            if agent.get("pane_id") == pane and agent.get("agent_status") in IDLE_AGENT_STATES:
                return pane, agent["agent_status"]
    return None


def checkin_report(ns, rd):
    """The check-in lines as (line, task, facts); task and facts are None on
    a non-task line. `checkin` and `next` print the same lines."""
    rows = []

    def emit(line, task=None, facts=None):
        rows.append((line, task, facts))

    poll, reason = _checkin_poll(ns)
    if poll is None:
        emit(f"poll: failed ({reason})")
    payload_root = state_root().parent
    changed = poll is None
    now_ns = time.time_ns()
    scan = {}
    for tf in task_record_files(rd / "tasks"):
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError):
            emit(f"unreadable-task {tf.name}")
            changed = True
            continue
        if not isinstance(task, dict):
            emit(f"unreadable-task {tf.name}")
            changed = True
            continue
        if not ns.all and task.get("status") in CHECKIN_TERMINAL:
            continue
        f = checkin_facts(rd, task, poll, payload_root)
        if f["action"] != "none":
            changed = True
        for name in f["unreadable"]:
            emit(f"unreadable-record {name}")
            changed = True
        for kind in f["unverifiable"]:
            emit(f"unverifiable-evidence {f['task_id']} {kind}")
            changed = True
        emit(f"{f['task_id']} status={f['status']} ws={f['ws']} live={f['live']} "
             f"head={(f['head'] or 'unknown')[:7]} ahead={f['ahead']} "
             f"dirty={f['dirty']} done={f['done']} review={f['review']} "
             f"hint={f['hint']} action={f['action']} wake={f['wake']}", task, f)
        if _runtime_rows(task):
            if "table" not in scan:
                import herdr_dispatch  # lazy: herdr_dispatch imports this module
                try:
                    scan["table"] = herdr_dispatch._process_table()
                except (OSError, subprocess.SubprocessError, ValueError):
                    scan["table"] = None
            if scan["table"] is not None:
                for pane, pid, start, age, name in stopped_processes(task, scan["table"], time.time()):
                    emit(f"stopped-process {f['task_id']} pane={pane} pid={pid} "
                         f"started={start} age={age // 60}m cmd={name}")
                    changed = True
        if task.get("status") == "review-dispatched":
            d = review_deadline(rd, task, now_ns)
            if d["state"] in ("overdue", "expired"):
                emit(f"review-overdue {f['task_id']} state={d['state']} "
                     f"launch={d['launch']} remaining={d['remaining']}")
                changed = True
    if "table" in scan and scan["table"] is None:
        emit("process-scan: failed")
        changed = True
    for line in relay_lines(rd):
        emit(line)
        changed = True
    due = rollover_due(rd, ns.session)
    if due:
        emit(f"rollover-due used_pct={due[0]} threshold={due[1]}")
        changed = True
    outgoing = rollover_outgoing_status(rd, ns, poll)
    if outgoing:
        emit(f"rollover-outgoing pane={outgoing[0]} agent={outgoing[1]}")
        changed = True
    emit(f"changed: {'yes' if changed else 'no'}")
    return rows


def _utc_stamp(value):
    """value when it is a core UTC timestamp exactly as now_iso writes it,
    else None. The round trip rejects unpadded forms strptime accepts
    (2026-9-7T...), which would break the string ordering callers rely on."""
    try:
        parsed = datetime.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except (TypeError, ValueError):
        return None
    return value if parsed.strftime("%Y-%m-%dT%H:%M:%SZ") == value else None


def pending_since(rd, task):
    """When the task began waiting: the newest of the done/review sidecar ts
    and the worker launch times, else the task's updated, else created; None
    when none parses."""
    stamps = []
    for w in task.get("workers") or []:
        ns = w.get("started_ns") if isinstance(w, dict) else None
        if type(ns) is int and ns > 0:
            try:
                stamps.append(datetime.datetime.fromtimestamp(ns // 10**9, datetime.timezone.utc)
                              .strftime("%Y-%m-%dT%H:%M:%SZ"))
            except (OverflowError, OSError, ValueError):
                continue
    for suffix in (".done.json", ".review.json"):
        try:
            rec = json.loads(read_payload_text(Path(rd) / "tasks" / f"{task['task_id']}{suffix}"))
        except (OSError, ValueError):
            continue
        if isinstance(rec, dict) and _utc_stamp(rec.get("ts")):
            stamps.append(rec["ts"])
    if stamps:
        return max(stamps)   # fixed-width UTC strings sort chronologically
    return _utc_stamp(task.get("updated")) or _utc_stamp(task.get("created"))


ABSENT = "absent"      # owner_snapshot fence: no owner.json
INVALID = "invalid"    # owner_snapshot fence: unreadable file or no int fence


def owner_snapshot(rd, now) -> tuple:
    """(lease, fence) from one read of owner.json. lease is live, stale, absent
    or unreadable by heartbeat age alone (post_wake delivers to an idle live
    holder too); fence is an int, ABSENT or INVALID."""
    try:
        owner = json.loads(read_payload_text(_owner_path(rd)))
    except (FileNotFoundError, NotADirectoryError):
        return "absent", ABSENT
    except (OSError, ValueError):
        return "unreadable", INVALID
    if not isinstance(owner, dict):
        return "unreadable", INVALID
    lease = "live" if heartbeat_reason(owner.get("heartbeat_ts"), now) == "ok" else "stale"
    fence = owner.get("fence")
    return lease, (fence if isinstance(fence, int) and not isinstance(fence, bool) else INVALID)


def owner_lease(rd, now) -> str:
    return owner_snapshot(rd, now)[0]


def pending_report(rd, now) -> dict:
    """Tasks whose poll-independent check-in action is not none, oldest
    first, plus the owner lease. Read-only: no heartbeat, lock or herdr."""
    payload_root = state_root().parent
    tasks = []
    for tf in task_record_files(Path(rd) / "tasks"):
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError):
            continue
        if not (isinstance(task, dict) and isinstance(task.get("task_id"), str)
                and valid_task_id(task["task_id"])):
            continue
        if task.get("status") in CHECKIN_TERMINAL:
            continue
        action = pending_action(checkin_facts(rd, task, None, payload_root))
        if action != "none":
            tasks.append({"task_id": task["task_id"], "status": task.get("status") or "unknown",
                          "action": action, "since": pending_since(rd, task)})
    tasks.sort(key=lambda t: (t["since"] is None, t["since"] or "", t["task_id"]))
    return {"repo_slug": Path(rd).name, "lease": owner_lease(rd, now), "tasks": tasks}


def ship_pending(task) -> bool:
    """A reviewed task the director has not parked at its reviewed head.

    Parking (`ship_parked_head`) records that the director asked the owner or
    surfaced a stop; until then every check-in reaches the section 6 ship step.
    """
    head = task.get("review_head_sha")
    return bool(task.get("status") == "reviewed" and head
                and task.get("ship_parked_head") != head)


def phase_workspace(task, phase):
    """The latest workers[] row OF THAT PHASE. attempt_matches compares the
    latest row of the requested phase, so handing every helper the single
    newest row resolves the wrong workspace for any task past its first
    phase."""
    workers = task.get("workers")
    if not isinstance(workers, list):
        return None
    rows = [w for w in workers if isinstance(w, dict) and w.get("phase") == phase]
    return rows[-1].get("workspace_id") if rows else None


def parse_poll(agents, workspaces):
    """-> {"live": {ws: state}, "known": {ws}, "worktrees": {ws: path},
    "agents": {ws: [agent]}, "agents_partial": bool}, or None when either reply
    lacks its list. A skipped agent entry sets agents_partial. A malformed poll
    is a tool failure, never an empty queue."""
    a = agents.get("result", {}).get("agents") if isinstance(agents, dict) else None
    w = workspaces.get("result", {}).get("workspaces") if isinstance(workspaces, dict) else None
    if not isinstance(a, list) or not isinstance(w, list):
        return None
    live, known, worktrees, agents = {}, set(), {}, {}
    partial = False
    for row in w:
        if not isinstance(row, dict) or not valid_workspace_id(row.get("workspace_id")):
            continue
        ws = row["workspace_id"]
        known.add(ws)
        tree = row.get("worktree")
        if isinstance(tree, dict) and isinstance(tree.get("checkout_path"), str):
            worktrees[ws] = tree["checkout_path"]
    for row in a:
        if not isinstance(row, dict) or not valid_workspace_id(row.get("workspace_id")):
            partial = True
            continue
        ws = row["workspace_id"]
        known.add(ws)
        state = row.get("agent_status")
        live[ws] = state if isinstance(state, str) else "unknown"
        agents.setdefault(ws, []).append(
            {"name": row.get("name"), "pane_id": row.get("pane_id"), "agent_status": live[ws]})
    return {"live": live, "known": known, "worktrees": worktrees, "agents": agents,
            "agents_partial": partial}


def _git_ancestor(worktree, base, head) -> str:
    """yes / no / unknown. Not routed through _git, which collapses exit 1
    (not an ancestor) and exit 128 (git failed) to the same None."""
    if not base or not head:
        return "unknown"
    try:
        proc = subprocess.run(
            ["git", "-C", str(worktree), "merge-base", "--is-ancestor", base, head],
            capture_output=True, timeout=15)
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    if proc.returncode == 0:
        return "yes" if head != base else "no"
    return "no" if proc.returncode == 1 else "unknown"


def _quiet_unsettled_row(task, row, done, events, now_ns, statuses):
    """True when the latest plan or implement row has a status in `statuses`,
    full identity, no done record, and nothing touched it for STALL_GRACE_SECS.
    Shared gate of _stalled_row and _dead_row."""
    if task.get("status") not in ("in-progress", "changes-requested"):
        return False
    if row.get("phase") not in ("plan", "implement") or row.get("status") not in statuses:
        return False
    if row.get("exit_requested") or not all(
            _nonempty_str(row.get(k))
            for k in ("agent", "pane_id", "workspace_id", "launch_id", "runtime")):
        return False
    if _attempt_settled(row, done):
        return False
    stamps = [row.get("started_ns")]
    stamps += [r.get("started_ns") for r in row.get("reprompts") or []
               if isinstance(r, dict) and r.get("status") != "failed"]
    stamps = [n for n in stamps if type(n) is int]
    secs = [n / 10**9 for n in stamps]
    for ev in events:
        parsed = _parse_iso(ev.get("ts"))
        if parsed is not None and ev.get("task_id") == task.get("task_id"):
            secs.append(parsed.timestamp())
    if secs and now_ns / 10**9 - max(secs) < STALL_GRACE_SECS:
        return False
    return True


def _row_agents(row, poll_agents):
    """Agents in the poll with the row's name and pane."""
    return [a for a in poll_agents.get(row.get("workspace_id"), [])
            if a.get("name") == row.get("agent") and a.get("pane_id") == row.get("pane_id")]


def _stalled_row(task, row, poll_agents, done, events, now_ns):
    """True when the latest plan or implement row sits idle with no done
    record, and nothing has touched it for STALL_GRACE_SECS (an API error
    stops a worker without a done record). None otherwise."""
    if not _quiet_unsettled_row(task, row, done, events, now_ns, ("launched",)):
        return None
    if not any(a.get("agent_status") in IDLE_AGENT_STATES
               for a in _row_agents(row, poll_agents)):
        return None
    return True


def _dead_row(task, row, poll, done, events, now_ns):
    """True when the latest plan or implement row's agent is gone from a
    good herdr poll, with no done record, past STALL_GRACE_SECS. A starting or
    ready row counts: an interrupted launch leaves one. A partial agent list
    counts as no poll."""
    if poll is None or poll.get("agents_partial") or _row_agents(row, poll.get("agents", {})):
        return None
    if not _quiet_unsettled_row(task, row, done, events, now_ns,
                                ("launched", "starting", "ready")):
        return None
    return True


def checkin_facts(rd, task, poll, payload_root, now_ns=None) -> dict:
    """One task's check-in line, as a dict. Read-only: no writes, no herdr,
    no verify-contract."""
    tid = task.get("task_id")
    status = task.get("status") or "unknown"
    workers = task.get("workers") if isinstance(task.get("workers"), list) else []
    latest = workers[-1] if workers and isinstance(workers[-1], dict) else {}
    ws = latest.get("workspace_id") or "none"
    worktree = task.get("worktree")
    worktree_exists = bool(worktree) and Path(worktree).is_dir()

    if poll is None:
        live = "unknown"
    elif ws in poll["live"]:
        live = poll["live"][ws]
    elif ws in poll["known"]:
        live = "idle"
    else:
        live = "absent"

    head = _git(worktree, "rev-parse", "HEAD") if worktree_exists else None
    # --no-optional-locks: never rewrite a live worker's index (context_git
    # strips GIT_* variables, so GIT_OPTIONAL_LOCKS cannot carry this).
    porcelain = (_git(worktree, "--no-optional-locks", "status", "--porcelain")
                 if worktree_exists else None)
    dirty = "unknown" if porcelain is None else ("yes" if porcelain else "no")
    ahead = _git_ancestor(worktree, task.get("base_sha"), head) if worktree_exists else "unknown"

    unreadable = []

    def _sidecar(suffix):
        name = f"{tid}{suffix}"
        try:
            rec = json.loads(read_payload_text(Path(rd) / "tasks" / name))
        except FileNotFoundError:
            return None
        except (OSError, ValueError):
            unreadable.append(name)
            return None
        if not isinstance(rec, dict):
            unreadable.append(name)
            return None
        return rec

    done, review = _sidecar(".done.json"), _sidecar(".review.json")
    poll_agents = poll.get("agents", {}) if isinstance(poll, dict) else {}
    idle_settled = False
    idle_launch = idle_ws = None
    ship_handoffs = ship_handoff_launches(rd, tid, task)
    for index, row in enumerate(workers):
        if not isinstance(row, dict) or not _nonempty_str(row.get("agent")):
            continue
        # A relaunch reuses the pane, so an older row of the same phase can
        # otherwise claim the successor row's live agent (B1).
        if any(isinstance(later, dict) and later.get("pane_id") == row.get("pane_id")
               for later in workers[index + 1:]):
            continue
        idle = any(a.get("name") == row["agent"] and a.get("pane_id") == row.get("pane_id")
                   and a.get("agent_status") in IDLE_AGENT_STATES
                   for a in poll_agents.get(row.get("workspace_id"), []))
        if idle and row_settlement(task, index, done=done, review=review, head=head,
                                   payload_root=payload_root,
                                   ship_report=ship_report_ns(rd, tid),
                                   ship_handoffs=ship_handoffs):
            idle_settled = True
            idle_launch, idle_ws = row.get("launch_id"), row.get("workspace_id")
            break
    impl_ws = phase_workspace(task, "implement")
    plan_ws = phase_workspace(task, "plan")
    rev_ws = phase_workspace(task, "review")
    completed = bool(head and impl_ws and is_completed(task, done, head, impl_ws))
    plan_completed = bool(head and plan_ws
                          and is_plan_completed(task, done, head, plan_ws, payload_root))
    reviewed = bool(head and rev_ws and is_reviewed(task, review, head, rev_ws))
    # Clearing review_head_sha (the stale-verdict reset) retires every
    # earlier verdict, as it already does for is_reviewed.
    review_correlates = bool(
        review and rev_ws and head
        and task.get("review_head_sha") == head
        and attempt_matches(task, review, "review", rev_ws)
        and review.get("reviewed_head_sha") == head
        and _findings_evidence_ok(review)
        and not review_retired(task, review))
    review_stale = bool(task.get("review_head_sha") and head
                        and task["review_head_sha"] != head)
    # An approval still valid at the current pin that HEAD has moved past:
    # carry-review decides whether a clean main merge keeps it.
    review_carry_due = bool(status == "reviewed" and review_stale and rev_ws
                            and is_reviewed(task, review, task["review_head_sha"], rev_ws))
    # A ship gate that returned CHANGES at the pin must be handled
    # before the approval is carried past it.
    if ship_changes_at_pin(rd, tid, task):
        review_carry_due = False
    review_at_head = bool(task.get("review_head_sha") and head
                          and task["review_head_sha"] == head)
    # Section 5 writes review-dispatched only once a launch is accepted, so a
    # completed task pinned at HEAD is a dispatch interrupted after its pin.
    review_pin_orphaned = status == "completed" and review_at_head
    done_phase = done.get("phase") if done else None
    mech_unsettled = bool(latest.get("role") == "mech"
                          and status not in CHECKIN_TERMINAL
                          and not _attempt_settled(latest, done))

    unverifiable = []
    if (review and rev_ws and head
            and attempt_matches(task, review, "review", rev_ws)
            and review.get("reviewed_head_sha") == head
            and not _findings_evidence_ok(review)):
        unverifiable.append("review")
    if (done and plan_ws and head and plan_record_matches(task, done, head, plan_ws)
            and not plan_completed):
        unverifiable.append("plan")
    last = read_wake_marker(rd, ws).get("last_delivery") if valid_workspace_id(ws) else None
    delivered = delivered_records(rd)
    unsent = sorted(Path(p).name[len(tid) + 1:]
                    for p, v in record_fingerprint(rd, tid).items()
                    if not record_delivered(delivered, p, v))
    if unsent:
        wake = "unsent:" + ",".join(unsent)
    elif (isinstance(last, dict) and isinstance(last.get("reason"), str)
          and isinstance(last.get("event"), str)):
        wake = f"{last['reason']}:{last['event']}"
    else:
        wake = "none"

    events = []
    for row in workers:
        if isinstance(row, dict) and valid_workspace_id(row.get("workspace_id")):
            try:
                events.extend(parse_events(
                    read_payload_text(events_path(rd, row["workspace_id"])).splitlines()))
            except (OSError, ValueError):
                continue
    hint = fold_status(events).get("last_hint") or "none"

    check_ns = time.time_ns() if now_ns is None else now_ns
    stalled = _stalled_row(task, latest, poll_agents, done, events, check_ns)
    dead = _dead_row(task, latest, poll, done, events, check_ns)

    # A parked reviewed task whose workspace holds no agent: the director
    # closes it (close-idle) and reopens it before any step that needs a pane.
    own_ws = task.get("workspace_id")
    idle_close = bool(
        poll is not None and worktree_exists and status == "reviewed"
        and task.get("review_head_sha")
        and task["review_head_sha"] == task.get("ship_parked_head")
        and valid_workspace_id(own_ws) and own_ws in poll["known"]
        and isinstance(poll["worktrees"].get(own_ws), str)
        and os.path.realpath(poll["worktrees"][own_ws]) == os.path.realpath(worktree)
        and not poll_agents.get(own_ws))

    stop = task.get("stop_recorded")
    stop_recorded = bool(done and isinstance(stop, dict)
                         and _nonempty_str(stop.get("launch_id"))
                         and _nonempty_str(stop.get("ts"))
                         and stop["launch_id"] == done.get("launch_id")
                         and stop["ts"] == done.get("ts"))

    impl_rows = [w for w in workers if isinstance(w, dict) and w.get("phase") == "implement"]
    impl_reprompts = impl_rows[-1].get("reprompts") if impl_rows else None
    owner_feedback = bool(
        task.get("iterate") == "on" and status == "completed" and completed and done
        and not _resumed_after(done, impl_reprompts if isinstance(impl_reprompts, list) else []))
    review_due = bool(head and should_dispatch_review(task, head))
    accept_light = bool(review_due and dev_tier(
        worktree, task.get("base_ref"), designated=task.get("dev_tier"),
        base_sha=task.get("base_sha"))["tier"] == "light")

    facts = {
        "task_id": tid, "status": status, "ws": ws, "live": live,
        "head": head, "ahead": ahead, "dirty": dirty,
        "done": f"{done.get('phase')}:{done.get('outcome')}" if done else "none",
        "review": (review.get("outcome") or "none") if review else "none",
        "hint": hint,
        "poll_ok": poll is not None, "worktree_exists": worktree_exists,
        "completed": completed, "plan_completed": plan_completed,
        "reviewed": reviewed, "review_correlates": review_correlates,
        "review_stale": review_stale, "review_at_head": review_at_head,
        "review_carry_due": review_carry_due,
        "review_pin_orphaned": review_pin_orphaned,
        "dispatch_review": review_due and not accept_light,
        "accept_light": accept_light,
        "owner_feedback": owner_feedback,
        "mech_unsettled": mech_unsettled,
        "plan_advanced": any(isinstance(w, dict) and w.get("phase") == "implement"
                             for w in workers),
        # Correlated to the CURRENT attempt, never the raw sidecar. Section 9
        # has no `paused` STATUS, so a status-based gate is vacuous and a
        # stale record from a superseded attempt would fire forever; nothing
        # in the core deletes done.json on relaunch.
        # A stop the director recorded (stop_recorded names this record) is handled.
        "unreadable": unreadable, "unverifiable": unverifiable, "wake": wake,
        "idle_settled": idle_settled,
        "idle_launch": idle_launch, "idle_ws": idle_ws,
        "idle_close": idle_close, "idle_close_ws": own_ws if idle_close else None,
        "stalled": stalled is not None,
        "stall_launch": stalled and latest["launch_id"], "stall_ws": stalled and latest["workspace_id"],
        "stall_phase": stalled and latest["phase"], "stall_runtime": stalled and latest["runtime"],
        "dead_worker": dead is not None,
        "dead_agent": dead and latest["agent"], "dead_phase": dead and latest["phase"],
        "dead_launch": dead and latest["launch_id"], "dead_pane": dead and latest["pane_id"],
        "ship_pending": ship_pending(task),
        # Blocking findings are repaired without asking (auto-actions.md, Repair).
        "ship_changes": bool(_pinned_ship_changes(rd, tid, task)),
        "repair_auto": bool(
            (review_correlates and not reviewed and review.get("outcome") == "changes-requested"
             and type(review.get("blocking_count")) is int and review["blocking_count"] > 0
             or _pinned_ship_changes(rd, tid, task))
            and _auto_repairs_left(task)),
        "done_outcome": (done.get("outcome")
                         if done and latest and done_phase in DESCENDANT_PHASES
                         and not stop_recorded
                         and attempt_matches(task, done, done_phase,
                                             phase_workspace(task, done_phase))
                         else None),
    }
    facts["action"] = checkin_action(facts)
    return facts


def _checkin_poll(ns):
    """-> (poll, reason). run_herdr collapses every failure kind into one
    DispatchError without preserving the return code, so the vocabulary is two
    tokens: `unavailable` for any subprocess fault, `malformed` for a reply
    whose shape is wrong."""
    def _load(path):
        with open(path, "rb") as fh:
            return json.loads(fh.read().decode())

    if bool(ns.agents_json) != bool(ns.workspaces_json):
        # A half-override would silently fall through to the real binary, and
        # herdr IS on PATH on a dev machine -- that would break the suite's
        # no-herdr guarantee without any visible failure.
        return None, "malformed"
    if ns.agents_json:
        try:
            agents, spaces = _load(ns.agents_json), _load(ns.workspaces_json)
        except (OSError, ValueError):
            return None, "malformed"
    else:
        # Lazy: herdr_dispatch imports this module, so a module-level import
        # of its CLI wrapper would close the cycle.
        import shutil
        from herdr_dispatch_cli import run_herdr
        exe = shutil.which("herdr")
        if not exe:
            return None, "unavailable"
        try:
            # run_herdr already unwraps the JSON-RPC envelope down to its
            # "result" object (herdr_dispatch_cli.result_object), but
            # parse_poll expects the raw {"result": {...}} shape -- rewrap it
            # rather than loosen parse_poll's contract, which the unit tests
            # above pin to the raw-reply shape.
            agents = {"result": run_herdr(exe, ["agent", "list"], env=dict(os.environ))}
            spaces = {"result": run_herdr(exe, ["workspace", "list"], env=dict(os.environ))}
        except Exception:  # noqa: BLE001 -- DispatchError lives in a lazily imported module
            return None, "unavailable"
    poll = parse_poll(agents, spaces)
    return (poll, "") if poll is not None else (None, "malformed")


def _findings_evidence_ok(done) -> bool:
    """True unless a native record's (`"runtime" in done`) findings evidence
    is missing, altered, or outside the state root; legacy records pass
    through untouched. Never raises: two callers wrap this in _require under
    an owner transaction, and findings_bytes raises only its own reasons (it
    does not go through payload_parent), so this cannot mask a coordination
    fence failure. Shared by is_reviewed and checkin_facts' review_correlates
    so a check-in cannot call a review "correlated" on evidence is_reviewed
    would itself refuse."""
    if not isinstance(done, dict) or "runtime" not in done:
        return True
    digest = done.get("findings_sha256")
    if not isinstance(digest, str) or not re.fullmatch(r"[a-f0-9]{64}", digest):
        return False
    try:
        evidence = findings_bytes(done.get("findings_ref"), state_root())
    except ValueError:
        return False
    return hashlib.sha256(evidence).hexdigest() == digest


def is_reviewed(task, done, head_sha, workspace) -> bool:
    """Merge-ready only when the dispatched review SHA, the reviewed SHA, and
    live HEAD all agree, the record comes from the dispatched review workspace,
    and no blocking finding was reported. Requiring the task record's dispatched
    `review_head_sha` too (not just `done.reviewed_head_sha` == HEAD) stops a
    branch advance after dispatch from slipping an unreviewed revision through;
    the `blocking_count` guard stops an `approved` verdict that still carries
    blocking findings from clearing the gate; the findings check stops a
    native verdict whose evidence is missing, altered, or outside the state
    root."""
    return review_mismatch(task, done, head_sha, workspace) is None


def review_mismatch(task, done, head_sha, workspace):
    """First reason `done` does not approve `task` at head_sha, else None."""
    if not isinstance(task, dict):
        return "no readable task record"
    if not isinstance(done, dict):
        return "no readable review record"
    if not attempt_matches(task, done, "review", workspace):
        return "review record does not match the dispatched review attempt"
    if review_retired(task, done):
        return f"review launch {_shown(done.get('launch_id'))} is retired"
    if done.get("task_id") != task.get("task_id"):
        return f"task_id {_shown(done.get('task_id'))} != task {_shown(task.get('task_id'))}"
    # Provenance: only the workspace the orchestrator dispatched for review.
    if done.get("workspace_id") != workspace:
        return f"workspace_id {_shown(done.get('workspace_id'))} != requested {_shown(workspace)}"
    if done.get("phase") != "review":
        return f"phase {_shown(done.get('phase'))} != review"
    if done.get("outcome") != "approved":
        return f"outcome {_shown(done.get('outcome'))} != approved"
    if type(done.get("blocking_count")) is not int or done["blocking_count"] != 0:
        return f"blocking_count {_shown(done.get('blocking_count'))} != 0"
    if not _findings_evidence_ok(done):
        return "findings evidence is missing or does not match findings_sha256"
    if task.get("review_head_sha") != head_sha:
        return f"review_head_sha {_shown(task.get('review_head_sha'))} != live {_shown(head_sha)}"
    if done.get("reviewed_head_sha") == head_sha:
        return None
    # A proven carry (carry-review) re-pins at a later head and names the
    # review launch and reviewed head it carried the approval from.
    carry = task.get("review_carry")
    if (isinstance(carry, dict) and carry.get("head") == head_sha
            and _nonempty_str(carry.get("reviewed_head_sha"))
            and done.get("reviewed_head_sha") == carry["reviewed_head_sha"]
            and _nonempty_str(carry.get("review_launch_id"))
            and done.get("launch_id") == carry["review_launch_id"]):
        return None
    return f"reviewed_head_sha {_shown(done.get('reviewed_head_sha'))} != live {_shown(head_sha)}"


_TERMINAL_TASK = frozenset({"merged", "abandoned", "failed"})


def ship_report_ns(rd, task_id):
    """mtime of tasks/<task_id>.ship.md, or None when it is not a regular file."""
    try:
        st = (Path(rd) / "tasks" / f"{task_id}.ship.md").lstat()
    except OSError:
        return None
    return st.st_mtime_ns if stat.S_ISREG(st.st_mode) else None


def ship_launch_dir(rd, task_id, launch):
    """artifacts/<task_id>/ship-<launch>, or None unless launch is a plain id inside it."""
    if not isinstance(launch, str) or not valid_task_id(launch):
        return None
    root = Path(rd) / "artifacts" / task_id
    launch_dir = root / f"ship-{launch}"
    return launch_dir if contained(launch_dir, root) else None


def read_ship_handoff(launch_dir, launch):
    """The ship.json object naming launch, read without following links, or None."""
    try:
        loaded = json.loads(read_payload_text(Path(launch_dir) / "ship.json"))
    except (OSError, ValueError):
        return None
    return loaded if isinstance(loaded, dict) and loaded.get("launch_id") == launch else None


def ship_handoff_launches(rd, task_id, task):
    """Launch ids of the task's ship rows whose own ship.json is recorded."""
    workers = task.get("workers") if isinstance(task.get("workers"), list) else []
    found = set()
    for row in workers:
        if not isinstance(row, dict) or row.get("phase") != "ship":
            continue
        launch = row.get("launch_id")
        launch_dir = ship_launch_dir(rd, task_id, launch)
        if launch_dir is not None and read_ship_handoff(launch_dir, launch) is not None:
            found.add(launch)
    return frozenset(found)


AUTO_REPAIR_LIMIT = 2


def _pinned_ship_changes(rd, task_id, task):
    """True when the pinned ship handoff says CHANGES at the review pin."""
    h = task_ship_handoff(rd, task_id, task)
    return bool(h and h.get("verdict") == "CHANGES"
                and h.get("head_sha") == task.get("review_head_sha")
                and _handoff_report_class(rd, task_id, task, h) == "full")


def _handoff_report_class(rd, task_id, task, handoff):
    """The class in the handoff's report.json, or None when missing or unreadable."""
    launch_dir = ship_launch_dir(rd, task_id, task.get("ship_launch_id"))
    path = handoff.get("report_path")
    try:
        if launch_dir is None or not path or not contained(path, launch_dir):
            return None
        report = json.loads(Path(path).read_text(encoding="utf-8"))
        return report.get("class") if isinstance(report, dict) else None
    except (OSError, ValueError, TypeError):
        return None


def _auto_repairs_left(task) -> bool:
    """True while the repair counter is a valid int below the limit."""
    count = task.get("auto_repairs", 0)
    return type(count) is int and count < AUTO_REPAIR_LIMIT


def apply_auto_repairs(rec, prior) -> None:
    """Count repair rounds: +1 on entering changes-requested, 0 on merged."""
    prior_rec = prior if isinstance(prior, dict) else {}
    count = prior_rec.get("auto_repairs", 0)
    count = count if type(count) is int and count >= 0 else AUTO_REPAIR_LIMIT
    if rec.get("status") == "merged":
        count = 0
    elif rec.get("status") == "changes-requested" and prior_rec.get("status") != "changes-requested":
        count += 1
    rec["auto_repairs"] = count


def ship_changes_at_pin(rd, task_id, task):
    """True when a ship gate's ship.json at the task's review pin says CHANGES."""
    pin = task.get("review_head_sha")
    if not pin:
        return False
    workers = task.get("workers") if isinstance(task.get("workers"), list) else []
    for row in workers:
        if not isinstance(row, dict) or row.get("phase") != "ship":
            continue
        launch = row.get("launch_id")
        launch_dir = ship_launch_dir(rd, task_id, launch)
        handoff = read_ship_handoff(launch_dir, launch) if launch_dir is not None else None
        if handoff and handoff.get("head_sha") == pin and handoff.get("verdict") == "CHANGES":
            return True
    return False


LABEL_MAX = 25
LABEL_HERDR_TIMEOUT_SECS = 10
LABEL_PHASE_TOKENS = {"plan": "plan", "implement": "impl", "mechanical": "impl",
                      "review": "review", "ship": "co-review"}
LABEL_STATUS_TOKENS = {
    "blocked": "blocked", "completed": "review-due", "review-dispatched": "review",
    "changes-requested": "repair", "pr-open-pending-merge": "merge?",
    "merged": "merged", "abandoned": "abandoned", "failed": "failed", "paused": "paused",
}
LABEL_TERMINAL_STATUSES = frozenset({"merged", "abandoned", "failed"})
_LABEL_IDS = re.compile(r"\b[A-Z][A-Z0-9]+-\d+\b|#\d+")
_LABEL_TRIM = " -:|,;."


def _launched_rows(task, phases):
    workers = task.get("workers") if isinstance(task.get("workers"), list) else []
    return [w for w in workers if isinstance(w, dict) and w.get("status") == "launched"
            and w.get("phase") in phases]


def _label_phase(task):
    rows = _launched_rows(task, LABEL_PHASE_TOKENS)
    if rows:
        return rows[-1]["phase"]
    phase = task.get("phase")
    return phase if phase in LABEL_PHASE_TOKENS else "plan"


def _label_pr_number(task):
    for key in ("pr_number", "pr"):
        value = task.get(key)
        if isinstance(value, int) and not isinstance(value, bool) and value > 0:
            return value
    return None


def task_state_token(task, ship_handoff=None):
    """Short human state; a trailing `?` marks an owner wait. Display only."""
    status = task.get("status")
    if status == "in-progress":
        return LABEL_PHASE_TOKENS[_label_phase(task)]
    if status == "reviewed":
        if _label_pr_number(task) is None:
            return "open-pr?"
        if not isinstance(ship_handoff, dict):
            return "co-review"
        head = task.get("review_head_sha")
        if (ship_handoff.get("verdict") == "APPROVE" and head
                and ship_handoff.get("head_sha") == head):
            return "merge?"
        return "gate?"
    return LABEL_STATUS_TOKENS.get(status, str(status)[:12])


def _label_title(task):
    title = task.get("title")
    fallback = not isinstance(title, str) or not title.strip()
    if fallback:
        title = re.sub(r"^\d{4}-\d{2}-\d{2}-", "", str(task.get("task_id") or ""))
    # Ids go before the fallback's hyphens become spaces, or a Jira id survives.
    title = _LABEL_IDS.sub(" ", title)
    if fallback:
        title = re.sub(r"[-_]+", " ", title)
    title = "".join(" " if ord(ch) < 32 or ord(ch) == 127 else ch for ch in title)
    return " ".join(title.split()).strip(_LABEL_TRIM)


def task_label(task, ship_handoff=None):
    """The readable title in at most LABEL_MAX chars, `? `-led for an owner wait."""
    token = task_state_token(task, ship_handoff)
    mark = "? " if token.endswith("?") else ""
    title = _label_title(task)
    budget = LABEL_MAX - len(mark)
    if len(title) > budget:
        cut = title.rfind(" ", 0, budget + 1)
        title = title[:cut] if 2 * cut >= budget else title[:budget]
        title = title.rstrip(_LABEL_TRIM)
    return f"{mark}{title}" if title else token[:LABEL_MAX]


def label_target(task):
    """The task's own workspace: the record's, else its last launched plan/implement row's.
    None while close-idle has the record's workspace closed."""
    ws = task.get("workspace_id")
    if workspace_closed(task):
        return None
    if isinstance(ws, str) and valid_workspace_id(ws):
        return ws
    for row in reversed(_launched_rows(task, ("plan", "implement", "mechanical"))):
        ws = row.get("workspace_id")
        if isinstance(ws, str) and valid_workspace_id(ws):
            return ws
    return None


def task_ship_handoff(rd, task_id, task):
    """The ship.json the record's ship_launch_id pins, or None."""
    launch = task.get("ship_launch_id")
    launch_dir = ship_launch_dir(rd, task_id, launch)
    return read_ship_handoff(launch_dir, launch) if launch_dir is not None else None


def apply_workspace_label(task, label, *, herdr_cli=None, env=None, workspace=None,
                          timeout_secs=None):
    """Set the task's Herdr workspace label; never raises. Display only.

    `workspace` is a `workspace list` entry the caller already fetched.
    Renames only a workspace whose checkout is the task's worktree."""
    ws = label_target(task)
    out = {"status": "unsupported", "label": label, "workspace_id": ws, "reason": None}
    try:
        worktree = task.get("worktree")
        if ws is None:
            out["reason"] = "workspace-closed" if workspace_closed(task) else "no-workspace"
            return out
        if not isinstance(worktree, str) or not worktree:
            out["reason"] = "no-worktree"
            return out
        # Lazy: herdr_dispatch imports this module (see _checkin_poll).
        import shutil
        from herdr_dispatch_cli import run_herdr
        exe = herdr_cli or shutil.which("herdr")
        if not exe:
            out["reason"] = "herdr-unavailable"
            return out
        run_env = dict(os.environ) if env is None else env
        timeout = LABEL_HERDR_TIMEOUT_SECS if timeout_secs is None else timeout_secs
        if workspace is None:
            workspace = run_herdr(exe, ["workspace", "get", ws], env=run_env,
                                  timeout_secs=timeout)["workspace"]
        tree = workspace.get("worktree")
        checkout = tree.get("checkout_path") if isinstance(tree, dict) else None
        if (not isinstance(checkout, str)
                or os.path.realpath(checkout) != os.path.realpath(worktree)):
            out["reason"] = "workspace-mismatch"
            return out
        if workspace.get("label") == label:
            out["status"] = "unchanged"
            return out
        run_herdr(exe, ["workspace", "rename", ws, label], env=run_env,
                  timeout_secs=timeout, json_result=True)
        out["status"] = "applied"
        return out
    except Exception as exc:  # noqa: BLE001 -- display only; DispatchError is lazily imported
        cause = exc.__cause__
        out["reason"] = ("herdr-unavailable"
                         if isinstance(cause, (subprocess.TimeoutExpired, OSError))
                         else (str(exc) or type(exc).__name__)[:200])
        return out


def launcher_task_ids(rd):
    """Launcher-scope task ids: terminal statuses first, each group by id."""
    tasks = Path(rd) / "tasks"
    ids = sorted(p.name[:-len(".json")] for p in tasks.glob("*.json")
                 if p.name.count(".") == 1 and valid_task_id(p.name[:-len(".json")]))

    terminal = set()
    for tid in ids:
        try:
            record = json.loads(read_payload_text(tasks / f"{tid}.json"))
        except (OSError, ValueError):
            continue
        if isinstance(record, dict) and record.get("status") in LABEL_TERMINAL_STATUSES:
            terminal.add(tid)
    # A live record sharing a workspace with a finished one must label it last.
    return [t for t in ids if t in terminal] + [t for t in ids if t not in terminal]


def _present_row(rd, task_id):
    task = json.loads(read_payload_text(Path(rd) / "tasks" / f"{task_id}.json"))
    if not isinstance(task, dict) or task.get("task_id") != task_id:
        raise ValueError("task record does not match its file")
    return task, task_label(task, task_ship_handoff(rd, task_id, task))


def present_all(rd, *, apply, herdr_cli=None, env=None, timeout_secs=None):
    """One label row per launcher task; with apply, stop at herdr-unavailable.

    When several records target one workspace, only the last in
    launcher_task_ids order (a live record after a finished one) is applied;
    the others report `superseded`. Raises the herdr error when
    `workspace list` itself fails."""
    spaces = {}
    if apply:
        import shutil
        from herdr_dispatch_cli import run_herdr
        exe = herdr_cli or shutil.which("herdr")
        if not exe:
            raise OSError("herdr is not on PATH")
        timeout = LABEL_HERDR_TIMEOUT_SECS if timeout_secs is None else timeout_secs
        listed = run_herdr(exe, ["workspace", "list"],
                           env=dict(os.environ) if env is None else env, timeout_secs=timeout)
        spaces = {w.get("workspace_id"): w for w in listed.get("workspaces", [])
                  if isinstance(w, dict)}
    rows, rendered = [], {}
    for tid in launcher_task_ids(rd):
        row = {"task_id": tid, "label": None, "status": "unsupported",
               "workspace_id": None, "reason": None}
        rows.append(row)
        try:
            task, label = _present_row(rd, tid)
        except (OSError, ValueError) as exc:
            row["reason"] = f"unreadable: {exc}"[:200]
            continue
        row.update(label=label, workspace_id=label_target(task))
        rendered[tid] = task
    # Last claimant wins, so two records never fight over one workspace.
    claimant = {row["workspace_id"]: row["task_id"] for row in rows
                if row["task_id"] in rendered and row["workspace_id"]}
    stopped = False
    for row in rows:
        if row["task_id"] not in rendered:
            continue
        ws = row["workspace_id"]
        if not apply:
            row["status"] = "rendered"
        elif stopped:
            row["reason"] = "herdr-unavailable"
        elif ws is None:
            row["reason"] = "no-workspace"
        elif claimant[ws] != row["task_id"]:
            row.update(status="skipped", reason="superseded")
        elif ws not in spaces:
            row["reason"] = "workspace-gone"
        else:
            result = apply_workspace_label(rendered[row["task_id"]], row["label"],
                                           herdr_cli=herdr_cli, env=env,
                                           workspace=spaces[ws], timeout_secs=timeout_secs)
            row.update(status=result["status"], reason=result["reason"])
            stopped = result["reason"] == "herdr-unavailable"
    return rows, stopped


ARCHIVE_WS_SIDECARS = (".events.jsonl", ".wake.json", ".wake.jsonl")
ARCHIVE_MONTH_RE = re.compile(r"\d{4}-\d{2}\Z")


def _entry_kind(path):
    """'file', 'dir', 'other', or None when absent. Never follows a link."""
    try:
        with coordination.payload_parent(path) as (parent, name):
            mode = os.stat(name, dir_fd=parent, follow_symlinks=False).st_mode
    except FileNotFoundError:
        return None
    if stat.S_ISREG(mode):
        return "file"
    return "dir" if stat.S_ISDIR(mode) else "other"


def archive_months(rd):
    """archive/<YYYY-MM> directory names, oldest first."""
    return sorted(p.name for p in payload_files(Path(rd) / "archive", "*")
                  if ARCHIVE_MONTH_RE.match(p.name))


def claimed_workspaces(rd, task_id):
    """Workspaces whose live index names the task. An archived index never
    claims: a reused workspace id belongs to its newer task."""
    rd = Path(rd)
    ids = (f.name[:-len(".json")] for f in payload_files(rd / "workspaces", "*.json"))
    return sorted(ws for ws in ids if valid_workspace_id(ws)
                  and (read_index(rd, ws) or {}).get("task_id") == task_id)


def archive_month(rd, task_id, now=None):
    """-> (month, None) or (None, "already-archived"). The month holding the
    archived primary wins; the primary moves first, so an interrupted run
    never splits a task across months."""
    held = [m for m in archive_months(rd)
            if _entry_kind(Path(rd) / "archive" / m / "tasks" / f"{task_id}.json")]
    if len(held) > 1:
        return None, "already-archived"
    return (held[0] if held else time.strftime("%Y-%m", time.gmtime(now))), None


def archive_moves(rd, task_id, claimed):
    """The task's entries still at their source, in move order: the primary
    first (it pins the month), each workspace's index after its sidecars (an
    interrupted workspace stays claimed by its live index)."""
    rd = Path(rd)
    primary = f"{task_id}.json"
    names = sorted(p.name for p in payload_files(rd / "tasks", f"{task_id}.*"))
    moves = [f"tasks/{primary}"] if primary in names else []
    if _entry_kind(rd / "artifacts" / task_id):
        moves.append(f"artifacts/{task_id}")
    moves += [f"tasks/{n}" for n in names if n != primary]
    for ws in claimed:
        moves += [f"workspaces/{ws}{s}" for s in ARCHIVE_WS_SIDECARS + (".json",)
                  if _entry_kind(rd / "workspaces" / f"{ws}{s}")]
    return moves


def _eligibility_fields_ok(task):
    """The fields the eligibility checks read have their expected types; a
    malformed one refuses the task instead of being skipped."""
    workers = task.get("workers")
    if workers is None:
        workers = []
    if not isinstance(workers, list) or not all(isinstance(w, dict) for w in workers):
        return False
    values = [task.get("worktree")]
    values += [w.get(key) for w in workers for key in ("worktree", "workspace_id")]
    return all(v is None or isinstance(v, str) for v in values)


def archive_task(rd, task_id, poll, now=None):
    """Move one finished, torn-down task into archive/<month>/ by rename.
    -> ("archived", month, count) or ("refused", reason, None). Every check
    runs before the first rename; nothing is copied, rewritten or deleted,
    and each call replans from disk so an interrupted run resumes."""
    rd = Path(rd)
    month, conflict = archive_month(rd, task_id, now)
    if conflict:
        return "refused", conflict, None
    live = rd / "tasks" / f"{task_id}.json"
    archived = rd / "archive" / month / "tasks" / f"{task_id}.json"
    live_kind, archived_kind = _entry_kind(live), _entry_kind(archived)
    if live_kind and archived_kind:
        return "refused", "already-archived", None
    if not live_kind and not archived_kind:
        return "refused", "not-found", None
    try:
        task = json.loads(read_payload_text(live if live_kind else archived))
    except (OSError, ValueError):
        task = None
    if (not isinstance(task, dict) or task.get("task_id") != task_id
            or not _eligibility_fields_ok(task)):
        return "refused", "unreadable", None
    status = task.get("status")
    if not isinstance(status, str) or status not in CHECKIN_TERMINAL:
        return "refused", "not-terminal", None
    if task.get("teardown_blocked") is not None:
        return "refused", "teardown-blocked", None
    workers = task.get("workers") or []
    trees = [task.get("worktree")] + [w.get("worktree") for w in workers]
    if any(t and os.path.lexists(t) for t in trees):
        return "refused", "worktree-present", None
    if poll is None:
        return "refused", "poll-unavailable", None
    claimed = claimed_workspaces(rd, task_id)
    spaces = set(claimed) | {w["workspace_id"] for w in workers if w.get("workspace_id")}
    if spaces & poll["known"]:
        return "refused", "workspace-listed", sorted(spaces & poll["known"])
    moves = archive_moves(rd, task_id, claimed)
    dest = rd / "archive" / month
    if any(_entry_kind(dest / rel) for rel in moves):
        return "refused", "destination-exists", None
    if any(_entry_kind(rd / rel) != ("dir" if rel == f"artifacts/{task_id}" else "file")
           for rel in moves):
        return "refused", "unexpected-type", None
    for rel in moves:
        with coordination.payload_parent(rd / rel) as (src, name), \
                coordination.payload_parent(dest / rel, create=True) as (dst, _):
            os.rename(name, name, src_dir_fd=src, dst_dir_fd=dst)
    return "archived", month, len(moves)


def archived_tasks(rd):
    """status --archived: {task_id: {"status", "archive"}} per readable record."""
    out = {}
    for month in archive_months(rd):
        for tf in task_record_files(Path(rd) / "archive" / month / "tasks"):
            try:
                rec = json.loads(read_payload_text(tf))
            except (OSError, ValueError):
                continue
            if isinstance(rec, dict):
                out[tf.name[:-len(".json")]] = {"status": rec.get("status"), "archive": month}
    return out



def _attempt_stopped(row, done, reprompts):
    """The attempt's own done record says paused or failed, and no reprompt
    that could have resumed the worker started at or after it."""
    if not isinstance(done, dict) or done.get("outcome") not in ("paused", "failed"):
        return False
    if not _attempt_settled(row, done):
        return False
    try:
        calendar.timegm(time.strptime(done.get("ts"), "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError):
        return False
    return not _resumed_after(done, reprompts)


def _resumed_after(settle, reprompts):
    """A non-failed reprompt started at or after the settlement record's
    second-granular ts, or the ts or an entry cannot be read: the worker may
    have resumed. Errs toward True, the fail-closed direction."""
    try:
        settled = calendar.timegm(time.strptime(settle.get("ts"), "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError):
        settled = None
    for entry in reprompts:
        if not isinstance(entry, dict) or entry.get("status") == "failed":
            continue
        started = entry.get("started_ns")
        if settled is None or type(started) is not int or started // 1_000_000_000 >= settled:
            return True
    return False


def row_settlement(task, index, *, done, review, head, payload_root, ship_report=None,
                   ship_handoffs=frozenset()):
    """Why workers[index]'s agent may exit, or None while it may still have
    work. Rules 0b-5 rest on facts that stay true once written; rules 7-8 read
    mutable evidence and authorize an agent exit; attempt-stopped (a plan or
    implement done record saying paused or failed) is one of the latter. Whether the pane may close
    is row_releases_pane's call: of the mutable reasons only ship-report
    releases one, because a ship.md rewrite only moves its mtime forward.
    The ship rule reads a write-once ship.json snapshot and may authorize a
    pane close: settle persists it as exit_requested (rule 0b) before /exit."""
    workers = task.get("workers") if isinstance(task.get("workers"), list) else []
    if not 0 <= index < len(workers) or not isinstance(workers[index], dict):
        return None
    row = workers[index]
    phase = row.get("phase")
    later = [w for w in workers[index + 1:] if isinstance(w, dict)]
    reprompts = row.get("reprompts") if isinstance(row.get("reprompts"), list) else []
    if any(isinstance(e, dict) and e.get("status") in ("starting", "uncertain")
           for e in reprompts):
        return None
    if row.get("exit_requested"):
        return "exit-requested"
    status = task.get("status")
    if status in _TERMINAL_TASK:
        return "task-terminal"
    if row.get("status") == "launch_failed":
        return "launch-failed"
    if any(w.get("phase") == phase for w in later):
        return "superseded"
    if phase in ("plan", "implement") and _attempt_stopped(row, done, reprompts):
        return "attempt-stopped"
    if phase == "ship":
        launch = row.get("launch_id")
        return "handoff-recorded" if isinstance(launch, str) and launch in ship_handoffs else None
    if phase == "review":
        if row.get("launch_id") in (task.get(RETIRED_REVIEWS_KEY) or []):
            return "review-retired"
        if isinstance(review, dict) and all(
                _nonempty_str(row.get(k)) and review.get(k) == row.get(k)
                for k in ATTEMPT_FIELDS):
            return "verdict-recorded"
        return None
    if phase == "plan":
        if head and is_plan_completed(task, done, head, row.get("workspace_id"), payload_root):
            return "plan-confirmed"
        return None
    # Ship and repair workers report through ship.md and never emit-done; a
    # report older than the row belongs to an earlier run.
    started = row.get("started_ns")
    if (phase == "implement" and ship_report is not None
            and type(started) is int and ship_report >= started):
        return "ship-report"
    if phase == "implement" and status == "reviewed":
        mark = task.get(LIGHT_ACCEPT_KEY)
        if isinstance(mark, dict) and head and mark.get("head") == task.get("review_head_sha") == head:
            return "light-accepted"
        reviews = [w for w in later if w.get("phase") == "review"]
        if reviews and head and is_reviewed(task, review, head, reviews[-1].get("workspace_id")):
            return "review-approved"
    return None


# Phases whose rows release their pane on any settled reason.
PANE_CLOSING_PHASES = ("review", "ship")


def row_releases_pane(task, index, reason):
    """Whether workers[index] lets settle close its pane, apart from being
    settled. A plan or implement row releases only on facts that stay true:
    a stored exit_requested of review-approved or plan-confirmed meant "the
    agent may exit", never "the pane may close"."""
    workers = task["workers"]
    row = workers[index]
    if row.get("phase") in PANE_CLOSING_PHASES:
        return True
    return ("ship-report" in (reason, row.get("exit_requested"))
            or task.get("status") in _TERMINAL_TASK
            or row.get("status") == "launch_failed"
            or any(isinstance(w, dict) and w.get("phase") == row.get("phase")
                   for w in workers[index + 1:]))


# herdr reports `done` for a finished turn in an unfocused workspace; it is as
# promptable as `idle`.
IDLE_AGENT_STATES = ("idle", "done")


DESCENDANT_PHASES = ("plan", "implement", "review")
_SETTLE_SUFFIX = {"plan": ".done.json", "implement": ".done.json",
                  "review": ".review.json"}


def _attempt_settled(att, settle):
    """The settlement record covers this exact attempt row.

    Compares the FULL ATTEMPT_FIELDS tuple directly against the selected
    row. Deliberately NOT attempt_matches: settlement must not depend on
    later rows, and attempt_matches reports a plan or review attempt as
    unmatched once any later row follows it. No legacy field-subset rule here: an identity-less row
    would settle vacuously, and binding-scoped write-task only accepts
    native rows anyway -- the caller rejects non-native rows outright."""
    if not isinstance(settle, dict):
        return False
    return all(
        _nonempty_str(att.get(key)) and settle.get(key) == att[key]
        for key in ATTEMPT_FIELDS
    )


def outstanding_descendants(rd, binding_id):
    """Pane ids of dispatched attempts not yet settled by their phase record.

    Only the FINAL worker row (workers[-1]) gates: appending a successor
    dispatch row is the lead's own durable, binding-scoped assertion that
    the prior pane's occupancy ended -- the same supersession model
    redispatch already uses -- and it is what makes the shared
    tasks/<t>.done.json (one file for plan and implement settlements)
    sound: the single settlement record only ever needs to prove the
    newest attempt. plan/implement rows settle through tasks/<t>.done.json,
    review rows through tasks/<t>.review.json. Fail closed: an unreadable
    or malformed task record, a worker row that is not a dict with a known
    phase, or any row missing the native identity tuple (binding-scoped
    dispatch history is native-only) marks the binding
    unreadable-outstanding -- teardown must never treat unreadable state
    as terminated. The sentinel is reserved at the writer by _native_worker_row."""
    base = rd / "leads" / binding_id
    panes = set()
    for tf in task_record_files(base / "tasks"):
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError, RecursionError):
            # RecursionError as in read_prior_task: nested JSON must yield the sentinel.
            return [UNREADABLE_SENTINEL]
        if not _valid_task_shape(task):
            return [UNREADABLE_SENTINEL]
        tid = tf.name[: -len(".json")]
        workers = task.get("workers") or []
        for w in workers:
            if (
                not isinstance(w, dict)
                or w.get("phase") not in DESCENDANT_PHASES
                or "runtime" not in w
                or not all(_nonempty_str(w.get(key)) for key in ATTEMPT_FIELDS)
            ):
                return [UNREADABLE_SENTINEL]
        if not workers:
            continue
        att = workers[-1]
        try:
            settle = json.loads(read_payload_text(
                base / "tasks" / f"{tid}{_SETTLE_SUFFIX[att['phase']]}"
            ))
        except FileNotFoundError:
            settle = None
        except (OSError, ValueError, RecursionError):
            return [UNREADABLE_SENTINEL]
        raw = att.get("reprompts")
        if raw is not None and not (isinstance(raw, list)
                                    and all(isinstance(e, dict) for e in raw)):
            return [UNREADABLE_SENTINEL]
        if not _attempt_settled(att, settle):
            panes.add(att["pane_id"])
        elif raw and (
            any(e.get("status") in ("starting", "uncertain") for e in raw)
            or _resumed_after(settle, raw)
        ):
            panes.add(att["pane_id"])
    return sorted(panes)


def _binding_generation(entry, binding_id):
    """The generation evidence a lead_ws entry holds for binding_id: the
    append-only release ledger's highest generation naming the binding when
    any exist, else the entry's own occupancy. None when the entry carries
    no evidence for this binding (absent, or occupied/released by others)."""
    if entry is None:
        return None
    owned = [int(g) for g, b in entry.get("releases", {}).items()
             if b == binding_id]
    if owned:
        return max(owned)
    if entry["binding_id"] == binding_id:
        return entry["generation"]
    return None


def _binding_is_fresh(rec_b, stale_secs):
    """True when the binding record's own timestamp is younger than
    stale_secs. An unparsable timestamp counts as old (fail toward
    reclamation); a future timestamp counts as fresh (operator repairs)."""
    ts = rec_b.get("updated_ts") or rec_b.get("created_ts")
    try:
        parsed = datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=datetime.timezone.utc
        )
    except (TypeError, ValueError):
        return False
    return time.time() - parsed.timestamp() <= stale_secs


def _require_record_within_reader_limit(rec) -> None:
    """Refuse a task record herdr_dispatch would reject for size, measured on
    the bytes atomic_json_at publishes: sorted keys, compact separators, and
    the one trailing newline it appends after the JSON."""
    body = json.dumps(rec, sort_keys=True, separators=(",", ":")) + "\n"
    size = len(body.encode("utf-8"))
    _require(size <= TASK_RECORD_MAX_BYTES,
             f"task record would exceed the {TASK_RECORD_MAX_BYTES}-byte "
             "dispatch reader limit")


def _parse_payload(text):
    """json.loads for a caller-supplied --json, or None when it does not
    parse. RecursionError is a RuntimeError, so a deeply nested payload must
    be caught here or it escapes as a traceback (see read_prior_task)."""
    try:
        return json.loads(text)
    except (ValueError, RecursionError):
        return None


def _shown(value) -> str:
    """Render a value on one line: control characters become backslash escapes."""
    return str(value).encode("unicode_escape").decode("ascii")


def _require(cond, msg) -> None:
    if not cond:
        sys.stderr.write(f"[X] {msg}\n")
        raise SystemExit(2)


def _close_listed_workspaces(ns, rd, listed):
    """Close a merged task's emptied workspaces under the held fence.
    -> None when no close applies, "" when all closed, else " workspace=<ws> kept=<why>"."""
    if ns.agents_json or ns.workspaces_json:
        return None
    try:
        task = json.loads(read_payload_text(rd / "tasks" / f"{ns.task_id}.json"))
    except (OSError, ValueError):
        return None
    if not isinstance(task, dict) or task.get("status") != "merged":
        return None
    import shutil
    from herdr_dispatch import close_emptied_workspace
    for workspace_id in listed:
        result = close_emptied_workspace(shutil.which("herdr"), task, workspace_id,
                                         dict(os.environ))
        if result != "closed":
            return f" workspace={workspace_id} kept={result}"
    return ""


def _bound_final_row(ns, base, rec_b):
    """-> (task record, final row) for a bound reprompt verb, after the shared
    checks: task pinned to the binding, record well formed, full identity equal
    to workers[-1]."""
    _require(valid_task_id(ns.task_id), "invalid task-id")
    _require(ns.task_id == rec_b["task_id"], "reprompt task does not match the binding")
    dest = base / "tasks" / f"{ns.task_id}.json"
    prior = read_prior_task(dest)
    _require(prior is not PRIOR_ABSENT, "no task record to reprompt against")
    _require(prior is not PRIOR_CORRUPT and _valid_task_shape(prior),
             f"bound task record is malformed; {ns.cmd} cannot repair it")
    _require(prior.get("task_id") == ns.task_id,
             "task record task_id does not match --task-id")
    workers = prior["workers"]
    _require(bool(workers), "task record has no dispatch row to reprompt")
    _require(
        _attempt_tuple(workers[-1]) == (
            ns.launch_id, ns.phase, ns.runtime, ns.workspace_id,
            ns.pane_id, ns.source_head_sha,
        ),
        "attempt identity is not the final bound attempt",
    )
    return prior, workers[-1], dest


def _bound_reprompt_verb(ns):
    """reserve-reprompt and enrich-reprompt: the only writers of a bound
    row's `reprompts`. Neither holds the lock across a delivery."""
    _require(ns.runtime is not None, f"{ns.cmd} requires --runtime")
    _require(bool(HEX32_RE.fullmatch(ns.reservation_id or "")),
             "reservation-id must be 32 lowercase hex characters")
    if ns.cmd == "reserve-reprompt":
        _require(bool(HEX64_RE.fullmatch(ns.prompt_sha256 or "")),
                 "prompt-sha256 must be 64 lowercase hex characters")
        _require(ns.expected_seq >= 0, "expected-seq must not be negative")
    else:
        _require(ns.status in REPROMPT_OUTCOMES,
                 f"status must be one of {'|'.join(REPROMPT_OUTCOMES)}")
        _require(ns.prompt_state is None or bool(SHELL_SAFE_RE.fullmatch(ns.prompt_state)),
                 "prompt-state must be shell-safe")
    with _fenced_scoped(ns) as (rd, base):
        require_not_consumed(rd, ns.binding)
        rec_b = bindings.read_binding(rd, ns.binding)
        _require(rec_b is not None, "unknown dispatch binding")
        prior, row, dest = _bound_final_row(ns, base, rec_b)
        raw = row.get("reprompts", [])
        _require(isinstance(raw, list) and all(isinstance(e, dict) for e in raw),
                 "reprompts is present but is not a list of objects")
        entries = list(raw)
        if ns.cmd == "reserve-reprompt":
            _require(row.get("status") == "launched" and not row.get("exit_requested"),
                     "the final bound attempt is not a live launched attempt")
            _require(not any(e.get("status") in ("starting", "uncertain") for e in entries),
                     "a prior reprompt on this launch is unresolved")
            _require(len(entries) == ns.expected_seq,
                     "reprompt history changed since the readiness probe; probe again")
            _require(not any(e.get("reservation_id") == ns.reservation_id for e in entries),
                     "reservation-id is already in use")
            entries.append({
                "seq": len(entries), "started_ns": time.time_ns(),
                "prompt_sha256": ns.prompt_sha256,
                "reservation_id": ns.reservation_id, "status": "starting",
            })
        else:
            index = next((i for i, e in enumerate(entries)
                          if e.get("reservation_id") == ns.reservation_id), None)
            _require(index is not None, "no reprompt entry carries that reservation-id")
            entry = entries[index]
            _require(ns.seq is None or entry.get("seq") == ns.seq,
                     "reprompt entry seq does not match --seq")
            if (entry.get("status") == ns.status
                    and entry.get("prompt_state") == ns.prompt_state):
                return 0
            _require(entry.get("status") == "starting",
                     "reprompt entry is not starting; its outcome is already recorded")
            entry = {**entry, "status": ns.status}
            if ns.prompt_state is not None:
                entry["prompt_state"] = ns.prompt_state
            entries[index] = entry
        updated = {**row, "reprompts": entries}
        workers = prior["workers"]
        written = {**prior, "workers": [*workers[:-1], updated]}
        _require_record_within_reader_limit(written)
        write_json_atomic(dest, written)
        return 0


@contextlib.contextmanager
def _fenced(ns):
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    rd = repo_dir(ns.repo_slug)
    with owner_transaction(rd, ns.session, ns.fence):
        yield rd


@contextlib.contextmanager
def _fenced_scoped(ns):
    """Yield (rd, base): rd for a launcher fence, the lead subtree for a lead
    fence named by --binding. Cross-scope combinations (launcher fence with
    --binding, lead fence without it) fail closed."""
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    rd = repo_dir(ns.repo_slug)
    if getattr(ns, "binding", None) is None:
        with owner_transaction(rd, ns.session, ns.fence):
            yield rd, rd
        return
    with owner_transaction(rd) as tx:
        rec = bindings.read_binding(rd, ns.binding)
        _require(rec is not None, "unknown dispatch binding")
        _require(rec["status"] == "claimed", "binding is not claimed")
        _require(
            tx.lead_check(
                ns.session, ns.fence, rec["workspace_root"], binding_id=ns.binding
            ),
            "stale, foreign-account, cross-generation, or missing lead fence",
        )
        base = rd / "leads" / ns.binding
        _require(contained(base, state_root()), "escapes state root")
        yield rd, base


CARRY_CHANGES_REASON = "a ship gate returned a CHANGES verdict at the pin"
CARRY_EXIT = {"carried": 0, "refused": 3, "inconclusive": 4}


def _carry_report(outcome, task_id, head, reasons, audit=None, audit_sha256=None) -> int:
    print(json.dumps({"outcome": outcome, "task_id": task_id, "head": head,
                      "reasons": reasons, "audit": audit, "audit_sha256": audit_sha256},
                     sort_keys=True))
    return CARRY_EXIT[outcome]


def _carry_lock(adir):
    """An exclusive non-blocking flock on artifacts/<task>/review-carry.lock,
    or None when another run (or a contract command it left) holds it."""
    with coordination.payload_parent(adir / "review-carry.lock", create=True) as (parent, name):
        fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_NONBLOCK
                     | getattr(os, "O_NOFOLLOW", 0), 0o600, dir_fd=parent)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    return fd


def _carry_fetch(wt, branch) -> bool:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    try:
        done = subprocess.run(["git", "-C", wt, "fetch", "--no-tags", "origin", branch],
                              env=env, capture_output=True, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return False
    return done.returncode == 0


def _carry_contract(task, wt, lock_fd):
    """(exit, sha256, output_tail) of the task's pinned contract run in wt with
    the run lock inherited by every command. Exit None means no run (the pin
    is missing or its file is gone); an integrity error raises."""
    code, rec, sha, message = load_pinned_contract(task, Path(wt), task["task_id"])
    pinned = task.get("contract_sha256") if isinstance(task.get("contract_sha256"), str) else None
    if code in (3, 5):
        return code, pinned, message
    if code != 0:
        sys.stderr.write(f"[X] {message}\n")
        raise SystemExit(2)

    def stop(signum, frame):
        raise SystemExit(128 + signum)

    previous = signal.signal(signal.SIGTERM, stop)
    try:
        with tempfile.TemporaryFile("w+") as log:
            rc = run_contract_commands(rec["commands"], wt, pass_fds=(lock_fd,), output=log)
            log.seek(0)
            tail = "".join(log.readlines()[-60:])[-8000:]
    finally:
        signal.signal(signal.SIGTERM, previous)
    return rc, sha, tail


def _carry_review(ns) -> int:
    """carry-review: keep a task review approval across clean main merges.
    Exit 0 carried, 3 refused (task reset), 4 inconclusive (nothing written)."""
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    _require(valid_task_id(ns.task_id), "invalid task-id")
    rd, tid = repo_dir(ns.repo_slug), ns.task_id
    if not check_fence(rd, ns.session, ns.fence):
        print("owner: stale-fence")
        return 1
    tf, rf = rd / "tasks" / f"{tid}.json", rd / "tasks" / f"{tid}.review.json"
    adir = rd / "artifacts" / tid
    _require(all(contained(path, state_root()) for path in (tf, rf, adir)), "escapes state root")
    lock_fd = _carry_lock(adir)
    if lock_fd is None:
        return _carry_report("inconclusive", tid, None, ["another carry-review run holds the lock"])
    try:
        task_bytes, review_bytes = read_payload_bytes(tf), read_payload_bytes(rf)
        task, review = json.loads(task_bytes), json.loads(review_bytes)
        _require(isinstance(task, dict) and isinstance(review, dict),
                 "task or review record is malformed")
        wt, pin = task.get("worktree"), task.get("review_head_sha")
        _require(isinstance(wt, str) and Path(wt).is_dir(), "task worktree is missing")
        rev_ws, base_ref = phase_workspace(task, "review"), task.get("base_ref")
        head = _git(wt, "rev-parse", "HEAD")
        _require(task.get("status") == "reviewed" and rev_ws and head and head != pin
                 and is_reviewed(task, review, pin, rev_ws)
                 and isinstance(base_ref, str) and re.fullmatch(r"origin/[A-Za-z0-9._/-]+", base_ref),
                 "task is not an approved review with a moved head and an origin/<branch> base_ref")
        if ship_changes_at_pin(rd, tid, task):
            return _carry_report("inconclusive", tid, head, [CARRY_CHANGES_REASON])
        status = ("--no-optional-locks", "status", "--porcelain")
        if _git(wt, *status) != "":
            return _carry_report("inconclusive", tid, head, ["worktree is dirty or unreadable"])
        fetched = _carry_fetch(wt, base_ref[len("origin/"):])
        try:
            proof = _co_review_module("gate_report")._load_sibling("branch_delta").carry_forward(
                Path(wt), review["reviewed_head_sha"], head, base_ref)
        except Exception as exc:  # a proof that cannot run proves nothing
            proof = {"pass": False, "reasons": [f"proof failed: {exc}"]}
        contract = {"exit": None, "contract_sha256": None, "output_tail": ""}
        reasons = list(proof["reasons"])
        if proof["pass"]:
            rc, sha, tail = _carry_contract(task, wt, lock_fd)
            contract = {"exit": rc, "contract_sha256": sha, "output_tail": tail}
            if rc != 0:
                reasons = [f"pinned contract did not pass (exit {rc}): {tail.strip()[-200:]}"]
        elif not fetched:
            return _carry_report("inconclusive", tid, head, reasons + ["fetch of origin failed"])
        outcome = "carried" if not reasons else "refused"
        audit = {"schema": 1, "task_id": tid, "outcome": outcome, "reasons": reasons,
                 "reviewed_head_sha": review["reviewed_head_sha"], "from_pin": pin,
                 "head": head, "upstream": base_ref, "fetch": "ok" if fetched else "failed",
                 "proof": proof, "contract": contract, "ts": now_iso()}
        audit_data = (json.dumps(audit, sort_keys=True, indent=2) + "\n").encode()
        audit_path = adir / "review-carry" / f"{head}.json"
        with owner_transaction(rd) as tx:
            if not tx.check(ns.session, ns.fence):
                print("owner: stale-fence")
                return 1
            unchanged = (read_payload_bytes(tf) == task_bytes and read_payload_bytes(rf) == review_bytes
                         and _git(wt, "rev-parse", "HEAD") == head and _git(wt, *status) == "")
            if not unchanged:
                return _carry_report("inconclusive", tid, head,
                                     ["head, worktree or records changed during the run"])
            # A ship gate can publish CHANGES during the fetch, proof and contract.
            if ship_changes_at_pin(rd, tid, task):
                return _carry_report("inconclusive", tid, head, [CARRY_CHANGES_REASON])
            rec = dict(task)
            if outcome == "carried":
                rec["review_head_sha"] = head
                rec[REVIEW_CARRY_KEY] = {
                    "reviewed_head_sha": review["reviewed_head_sha"], "head": head,
                    "from_pin": pin, "review_launch_id": _latest_review_launch(task["workers"]),
                    "upstream": base_ref, "upstream_sha": proof["base"],
                    "new_base": proof["new_base"], "contract_sha256": contract["contract_sha256"],
                    "contract_exit": 0, "audit": str(audit_path),
                    "audit_sha256": hashlib.sha256(audit_data).hexdigest(), "ts": audit["ts"]}
                rec["note"] = (f"review approval carried from {pin[:7]} to {head[:7]}: "
                               f"clean merge of {base_ref}, pinned contract passed")
            else:
                rec.update(status="completed", review_head_sha=None)
                rec.pop(REVIEW_CARRY_KEY, None)
                rec["note"] = f"review carry refused at {head[:7]}: {reasons[0][:200]}"
                apply_retired_reviews(rec, task, rec["workers"])
            _require_record_within_reader_limit(rec)
            write_bytes_atomic(audit_path, audit_data)
            write_json_atomic(tf, rec)
        return _carry_report(outcome, tid, head, reasons, str(audit_path),
                             hashlib.sha256(audit_data).hexdigest())
    finally:
        os.close(lock_fd)


def _accept_light(ns) -> int:
    """accept-light: record a completed light-tier task as reviewed with no task
    review. Exit 1 stale fence, 2 precondition refused, 3 tier is full."""
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    _require(valid_task_id(ns.task_id), "invalid task-id")
    rd = repo_dir(ns.repo_slug)
    tf = rd / "tasks" / f"{ns.task_id}.json"
    _require(contained(tf, state_root()), "escapes state root")
    with owner_transaction(rd) as tx:
        if not tx.check(ns.session, ns.fence):
            print("owner: stale-fence")
            return 1
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError):
            task = None
        _require(isinstance(task, dict), "no readable task record")
        wt = task.get("worktree")
        _require(isinstance(wt, str) and Path(wt).is_dir(), "task worktree is missing")
        _require(task.get("status") == "completed", "task is not completed")
        _require(task.get("iterate") != "on", "task is in iterate mode")
        _require(task.get("review_head_sha") is None, "task already has a review pin")
        head = _git(wt, "rev-parse", "HEAD")
        _require(bool(head), "cannot read the worktree HEAD")
        _require(_git(wt, "--no-optional-locks", "status", "--porcelain") == "",
                 "worktree is dirty or unreadable")
        _require(_git_ancestor(wt, task.get("base_sha"), head) == "yes", "HEAD is not ahead of base_sha")
        tier = dev_tier(wt, task.get("base_ref"), designated=task.get("dev_tier"),
                        base_sha=task.get("base_sha"))
        _require(tier["head"] == head, "HEAD moved during the tier check")
        if tier["tier"] != "light":
            print(json.dumps({"status": "promoted", "reasons": tier["reasons"]}, sort_keys=True))
            return 3
        raw, _obj = dev_flow_at(wt, tier["merge_base"])
        rec = dict(task)
        rec.update(status="reviewed", review_head_sha=head, note=(
            f"light tier accepted at {head[:7]}: no task review; co-review and CI gate the merge"))
        rec[LIGHT_ACCEPT_KEY] = {"head": head, "merge_base": tier["merge_base"],
                                 "dev_flow_sha256": hashlib.sha256(raw).hexdigest(), "ts": now_iso()}
        _require_record_within_reader_limit(rec)
        write_json_atomic(tf, rec)
    print(json.dumps({"status": "light-accepted", "task_id": ns.task_id, "head": head}, sort_keys=True))
    return 0


def _resume_owner(ns) -> int:
    """resume-owner: re-claim a lease this Claude process already holds.
    Exit 0 INFO, 1 WARNING, 3 silent (not the lease holder)."""
    sock, sock_pid, reason = validate_messaging_socket(ns.messaging_socket)
    if reason != "ok":
        return 3
    try:
        context = repository_context(ns.repo_path)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 3
    ns.repo_slug = _context_slug(context)
    ns.runtime = "claude"
    if not valid_repo_slug(ns.repo_slug):
        return 3
    select_payload(ns)
    selected = _PAYLOAD_SELECTION.get()
    try:
        fence = claim_owner(repo_dir(ns.repo_slug), ns.session, socket.gethostname(), sock_pid,
                            messaging_socket=sock, context=selected["context"],
                            expected_slug=ns.repo_slug, runtime="claude",
                            scope=selected["scope"], require_pid=sock_pid)
    except NotLeaseHolder:
        return 3
    except (OSError, ValueError) as exc:
        print(rollover_warning(f"error: {exc}"))
        return 1
    if fence is None:
        print(rollover_warning("BUSY"))
        return 1
    print(rollover_info(ns.repo_slug, ns.session, fence, watch_state(sock_pid, ns.repo_slug)))
    return 0


def _close_outgoing(ns) -> int:
    """close-outgoing: close the predecessor pane the last handover left open."""
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    import shutil
    from herdr_dispatch import close_outgoing
    rd = repo_dir(ns.repo_slug)
    line = close_outgoing(rd, ns.session, ns.fence, os.environ.get("HERDR_PANE_ID", ""),
                          shutil.which("herdr"), dict(os.environ))
    print(line)
    return 1 if line == "owner: stale-fence" else 0


def _runtime_ancestor_ok(row):
    """True when this process descends from the row's recorded runtime process
    and that process started within the dispatcher's slop of the record."""
    import herdr_dispatch  # lazy: herdr_dispatch imports this module

    pid, started = row.get("runtime_pid"), row.get("runtime_started_ns")
    if not _is_ancestor(pid):
        return False
    try:
        cmd = subprocess.run(["ps", "-ww", "-o", "command=", "-p", str(pid)], capture_output=True,
                             text=True, timeout=5, check=False).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return False
    actual = herdr_dispatch._process_started_ns(pid, cmd) if cmd else None
    return actual is not None and abs(actual - started) <= herdr_dispatch.START_SLOP_NS


def _usage_select(ns):
    """Pin the payload selection from --repo-path; returns repo dir."""
    context = repository_context(ns.repo_path)
    ns.repo_slug = _context_slug(context)
    ns.runtime = "claude"
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    select_payload(ns)
    return repo_dir(ns.repo_slug)


def _workspace_task_id(rd, workspace):
    tid = (read_index(rd, workspace) or {}).get("task_id")
    return tid if valid_task_id(tid) else None


def _record_usage(ns) -> int:
    """record-usage: upsert one run's usage snapshot into the task sidecar.
    Exit 0 fold, 2 invalid, 3 not the pane's process, 4 not attributable,
    5 sidecar unusable."""
    snap = parse_usage_snapshot(ns.json)
    _require(valid_workspace_id(ns.workspace) and bool(ns.pane_id), "invalid workspace or pane")
    if os.environ.get("HERDR_ENV") == "1" and (
            os.environ.get("HERDR_PANE_ID") != ns.pane_id
            or os.environ.get("HERDR_WORKSPACE_ID") != ns.workspace):
        sys.stderr.write("[X] not the designated agent\n")
        return 3
    rd = _usage_select(ns)
    tid = _workspace_task_id(rd, ns.workspace)
    if tid is None:
        sys.stderr.write("[X] workspace names no task\n")
        return 4
    with owner_transaction(rd):
        if _workspace_task_id(rd, ns.workspace) != tid:
            sys.stderr.write("[X] workspace task changed\n")
            return 4
        try:
            task = json.loads(read_payload_text(Path(rd) / "tasks" / f"{tid}.json"))
        except (OSError, ValueError):
            task = None
        workers = task.get("workers") if isinstance(task, dict) else None
        row = workers[-1] if isinstance(workers, list) and workers else None
        ok = (isinstance(row, dict) and "runtime" in row
              and row.get("workspace_id") == ns.workspace and row.get("pane_id") == ns.pane_id
              and isinstance(row.get("launch_id"), str)
              and all(isinstance(row.get(k), int) and not isinstance(row.get(k), bool)
                      for k in ("runtime_pid", "runtime_started_ns")))
        if not ok or not _runtime_ancestor_ok(row):
            sys.stderr.write("[X] not the current attempt's runtime\n")
            return 4
        doc, state = read_usage_doc(rd, tid)
        if state == "bad":
            sys.stderr.write("[X] usage sidecar unreadable\n")
            return 5
        if doc is None:
            doc = {"v": 1, "task_id": tid, "runs": {}}
        known = doc["runs"].get(snap["run"])
        if known is not None:
            if known.get("launch_id") != row["launch_id"] or known.get("session_id") != ns.session:
                sys.stderr.write("[X] run is bound to another attempt\n")
                return 4
            if snap["seq"] <= known.get("seq", 0):
                print(json.dumps(usage_fold(doc), sort_keys=True))
                return 0
        elif len(doc["runs"]) >= USAGE_MAX_RUNS:
            sys.stderr.write("[X] usage sidecar run limit reached\n")
            return 5
        entry = known or {"launch_id": row["launch_id"], "phase": row.get("phase"),
                          "agent": row.get("agent"), "session_id": ns.session}
        entry.update(seq=snap["seq"], ts=now_iso(), cost_usd_estimate=snap["cost_usd_estimate"],
                     agents=snap["agents"])
        doc["runs"][snap["run"]] = entry
        write_json_atomic(usage_path(rd, tid), doc)
    print(json.dumps(usage_fold(doc), sort_keys=True))
    return 0


def _usage_status(ns) -> int:
    """usage-status: read-only context fill and the task's usage fold."""
    rd = _usage_select(ns)
    fresh = fresh_used_pct(ns.session)
    tid = _workspace_task_id(rd, ns.workspace) if ns.workspace else None
    print(json.dumps({"v": 1, "used_pct": fresh[0] if fresh else None,
                      "ctx_ts": fresh[1] if fresh else None, "task_id": tid,
                      "task": task_usage(rd, tid) if tid else None}, sort_keys=True))
    return 0


def _adopt_rollover(ns) -> int:
    """adopt-rollover: take the lease a rollover handed to this pane.
    Exit 0 INFO, 1 WARNING, 3 silent (no handover names this pane)."""
    handover = env_handover()
    sock, sock_pid, reason = validate_messaging_socket(ns.messaging_socket)
    if handover is None or reason != "ok":
        return 3
    try:
        context = repository_context(ns.repo_path)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 3
    ns.repo_slug = _context_slug(context)
    ns.runtime = "claude"
    if not valid_repo_slug(ns.repo_slug):
        return 3
    select_payload(ns)
    rd = repo_dir(ns.repo_slug)
    marker = read_rollover_pending(rd)
    if (marker is None or marker["pane"] != handover["pane"]
            or time.time() >= marker["expires_ts"]):
        return 3
    selected = _PAYLOAD_SELECTION.get()
    try:
        fence = claim_owner(rd, ns.session, socket.gethostname(), sock_pid,
                            messaging_socket=sock, context=selected["context"],
                            expected_slug=ns.repo_slug, runtime="claude",
                            scope=selected["scope"], handover=handover)
    except (OSError, ValueError) as exc:
        print(rollover_warning(f"error: {exc}"))
        return 1
    if fence is None:
        print(rollover_warning("BUSY"))
        return 1
    header = (f"lease handed over from session {marker['from_session']} "
              f"(pane {marker['from_pane']}).")
    print(rollover_info(ns.repo_slug, ns.session, fence, watch_state(sock_pid, ns.repo_slug),
                        header=header, carry=marker["carry"],
                        outgoing=outgoing_probe_line(marker["from_pane"])))
    return 0


def outgoing_probe_line(pane):
    """One read-only `herdr agent get` on the outgoing pane, as the adoption block's line."""
    import shutil
    from herdr_dispatch_cli import run_herdr
    exe = shutil.which("herdr")
    prefix = f"outgoing: pane {pane}"
    if not exe:
        return f"{prefix} not checked (herdr error)"
    try:
        result = run_herdr(exe, ["agent", "get", pane], env=dict(os.environ), timeout_secs=5)
    except Exception as exc:  # noqa: BLE001 -- DispatchError lives in a lazily imported module
        if str(exc).endswith(": agent_not_found"):
            return f"{prefix} has no agent"
        return f"{prefix} not checked (herdr error)"
    record = result.get("agent") if isinstance(result, dict) else None
    status = record.get("agent_status") if isinstance(record, dict) else None
    if status in IDLE_AGENT_STATES:
        return (f"{prefix} left open (agent idle); "
                "run the close-outgoing line from the first check-in")
    if not isinstance(status, str):
        status = "unknown"
    return (f"{prefix} left open (agent {status}); "
            "check-in offers close-outgoing once it is idle")


ROLLOVER_PROMPT = memory.ROLLOVER_PROMPT  # a user-turn prompt that is not the owner (away-mode.md)


def rollover_launch(scope_kind, model=None, effort=None):
    """The shell line that starts the successor on this director's account."""
    parts = ["director"]
    if scope_kind == "personal":
        parts.append("--personal")
    if model is not None:
        parts += ["--model", shlex.quote(model)]
    if effort is not None:
        parts += ["--effort", shlex.quote(effort)]
    parts.append(f"'{ROLLOVER_PROMPT}'")
    return " ".join(parts)


def marker_live(marker, session, fence):
    """True while marker can still be adopted: unexpired and naming this lease."""
    return (time.time() < marker["expires_ts"]
            and (marker["from_session"], marker["from_fence"]) == (session, fence))


def handed_to(lease, adopted):
    """True when the lease names the successor an adopted line recorded."""
    return (lease.get("session_id") == adopted.get("session")
            and type(lease.get("fence")) is int and type(adopted.get("fence")) is int
            and lease["fence"] >= adopted["fence"])


def _handed_over(rd, ns, pane, adopted, started):
    """Report a completed handover: stop this session's watch, log, print."""
    _sock, sock_pid, reason = validate_messaging_socket(
        os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET", ""))
    if reason != "ok":
        watch_line = "watch: not scanned (no messaging socket); stop it with TaskStop"
    else:
        pids, wstate = watch_state(sock_pid, ns.repo_slug)
        for pid in pids:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        if pids:
            watch_line = f"watch: stopped (pids {','.join(map(str, pids))})"
        elif wstate == "none":
            watch_line = "watch: none found"
        else:
            watch_line = "watch: unknown (ps failed); stop it with TaskStop"
    append_rollover_event(rd, event="handed-over", handover=adopted["handover"],
                          session=ns.session, pane=pane, to_pane=adopted["pane"],
                          waited_secs=round(time.monotonic() - started, 1))
    print(f"rollover: handed over to pane {adopted['pane']} "
          f"(session {adopted['session']}, fence {adopted['fence']})")
    print(watch_line)
    print(f"Close this pane now, as your last tool call: herdr pane close {pane}")
    return 0


def _rollover(ns) -> int:
    """rollover: hand the lease to a fresh director in a new pane of this
    workspace. Exit 0 handed over; 1 not handed over (the message says who
    holds the lease)."""
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    pane = os.environ.get("HERDR_PANE_ID", "")
    _require(pane, "rollover must run inside a herdr pane (HERDR_PANE_ID is unset)")
    _require(SHELL_SAFE_RE.fullmatch(pane), "HERDR_PANE_ID is not a pane id")
    _require(ns.repo_path, "rollover requires --repo-path")
    _require(len(ns.carry) <= ROLLOVER_CARRY_MAX and "\x00" not in ns.carry,
             f"--carry must be at most {ROLLOVER_CARRY_MAX} characters without NUL")
    import shutil
    from herdr_dispatch_cli import run_herdr
    exe = shutil.which("herdr")
    _require(exe, "herdr is not on PATH")
    rd = repo_dir(ns.repo_slug)
    started = time.monotonic()
    if not refresh_owner(rd, ns.session, ns.fence):
        # An adopted line is written before the owner write, so it proves a
        # handover only when the lease names its successor.
        adopted = rollover_adopted(rd, from_session=ns.session, from_fence=ns.fence)
        with owner_transaction(rd) as tx:
            lease = dict(tx.current or {})
        if adopted is not None and handed_to(lease, adopted):
            return _handed_over(rd, ns, pane, adopted, started)
        print("owner: stale-fence")
        return 1
    env = dict(os.environ)

    def close(target):
        try:
            run_herdr(exe, ["pane", "close", target], env=env)
        except Exception:  # noqa: BLE001 -- DispatchError lives in a lazily imported module
            pass

    def failed(reason, hid, new_pane, close_pane):
        if close_pane:
            close(new_pane)
        append_rollover_event(rd, event="handover-failed", handover=hid, reason=reason,
                              session=ns.session, pane=pane, to_pane=new_pane,
                              waited_secs=round(time.monotonic() - started, 1))
        return 1

    # The fence is valid, so no adoption through any marker has landed: a
    # marker is live only while it names this lease and has not expired.
    with owner_transaction(rd):
        prior = read_rollover_pending(rd)
        live = prior is not None and marker_live(prior, ns.session, ns.fence)
        if prior is not None and not live:
            clear_rollover_pending(rd, prior["token"])
    if live:
        print(f"rollover: rollover in progress for pane {prior['pane']}")
        return 1
    if prior is not None:
        reason = "expired" if time.time() >= prior["expires_ts"] else "superseded"
        failed(reason, handover_id(prior["token"]), prior["pane"],
               close_pane=prior["pane"] != pane)

    token = secrets.token_hex(16)
    hid = handover_id(token)
    root = repository_context(ns.repo_path)["root"]
    try:
        split = run_herdr(exe, ["pane", "split", pane, "--direction", "right", "--cwd", root,
                                "--env", f"HERDR_ROLLOVER_TOKEN={token}"], env=env)
        new_pane = split["pane"]["pane_id"]
        if not isinstance(new_pane, str) or not SHELL_SAFE_RE.fullmatch(new_pane):
            raise ValueError("pane split returned no pane id")
    except Exception:  # noqa: BLE001 -- DispatchError lives in a lazily imported module
        print("rollover: pane split failed; this session keeps the lease")
        return failed("split-failed", hid, None, close_pane=False)
    with owner_transaction(rd) as tx:
        held = tx.check(ns.session, ns.fence)
        other = read_rollover_pending(rd)
        busy = other is not None and marker_live(other, ns.session, ns.fence)
        saved = True
        if held and not busy:
            saved = append_carry_decisions(rd, ns.carry, hid, ns.session, ns.fence)
        if held and not busy and saved:
            created = time.time()
            write_json_atomic(Path(rd) / ROLLOVER_PENDING_FILE, {
                "v": 1, "token": token, "pane": new_pane, "from_session": ns.session,
                "from_fence": ns.fence, "from_pane": pane, "carry": ns.carry,
                "created_ts": created, "expires_ts": created + ns.ack_secs})
    if not held:
        print("owner: stale-fence")
        return failed("stale-fence", hid, new_pane, close_pane=True)
    if busy:
        close(new_pane)
        print(f"rollover: rollover in progress for pane {other['pane']}")
        return 1
    if not saved:
        print("rollover: carry notes not saved; this session keeps the lease")
        return failed("carry-unsaved", hid, new_pane, close_pane=True)
    scope_kind = ((_PAYLOAD_SELECTION.get() or {}).get("scope") or {}).get("kind")
    model, effort = recorded_launch_profile(ns.session)
    for name, value in (("model", model), ("effort", effort)):
        if value is None:
            print(f"[WARNING] rollover: no recorded {name} for this session; "
                  f"the new director starts on the account default {name}")
    try:
        run_herdr(exe, ["pane", "run", new_pane, rollover_launch(scope_kind, model, effort)],
                  env=env, json_result=False)
    except Exception:  # noqa: BLE001
        # herdr may have delivered the command before failing; the lease decides.
        with owner_transaction(rd) as tx:
            lease = dict(tx.current or {})
            clear_rollover_pending(rd, token)
        adopted = rollover_adopted(rd, handover=hid)
        if adopted is not None and handed_to(lease, adopted):
            return _handed_over(rd, ns, pane, adopted, started)
        if lease.get("session_id") != ns.session:
            print("rollover: lease moved without a handover ack; run the section-1 preflight")
            return failed("lease-moved", hid, new_pane, close_pane=False)
        print(f"rollover: could not start director in pane {new_pane}; this session keeps the lease")
        return failed("run-failed", hid, new_pane, close_pane=True)
    deadline = created + ns.ack_secs
    while time.time() < deadline and rollover_adopted(rd, handover=hid) is None:
        time.sleep(ns.poll_secs)
    # The lock waits out an adoption in progress; the lease decides.
    with owner_transaction(rd) as tx:
        lease = dict(tx.current or {})
        clear_rollover_pending(rd, token)
    adopted = rollover_adopted(rd, handover=hid)
    if lease.get("session_id") == ns.session:
        print(f"rollover: no ack from pane {new_pane} within {ns.ack_secs:g} s; "
              f"this session keeps the lease (fence {lease.get('fence')})")
        return failed("adoption-incomplete" if adopted else "no-ack", hid, new_pane,
                      close_pane=True)
    if adopted is not None and handed_to(lease, adopted):
        return _handed_over(rd, ns, pane, adopted, started)
    print("rollover: lease moved without a handover ack; run the section-1 preflight")
    return failed("lease-moved", hid, new_pane, close_pane=False)


DECISIONS_FILE = "decisions.jsonl"
DECISION_TEXT_MAX = 500
DECISIONS_BLOCK_MAX = 3000


def decision_id():
    return secrets.token_hex(6)


def _append_jsonl(path, recs, separators=None):
    """Append records as one write; a torn last line (no newline) gets one first."""
    data = "".join(json.dumps(r, sort_keys=True, separators=separators) + "\n"
                   for r in recs).encode("utf-8")
    try:
        tail = read_payload_bytes(path)[-1:]
    except FileNotFoundError:
        tail = b""
    if tail not in (b"", b"\n"):
        data = b"\n" + data
    append_payload(path, data)


def append_decision(rd, *recs):
    """Append decision-log records as one transaction, so a batch is never
    interleaved. Every writer holds the owner lock."""
    memory.append_decision_records(rd, list(recs))


LESSON_PHASES = ("plan", "implement", "repair", "review", "ship", "mech", "director")


def harvest_lesson_lines(text, task_id, phase):
    """Kept LESSON lines for one task and phase (references/lesson-harvest.md step 2)."""
    tag = f"LESSON: [{task_id} {phase}]"
    found, cur = [], None
    for raw in text.splitlines():
        s = raw.strip()
        body = s[2:].lstrip() if s.startswith("- ") else s
        if body.startswith("LESSON:"):
            if cur:
                found.append(cur)
            cur = body
        elif cur is not None and s and raw[:1] in (" ", "\t"):
            cur += " " + s
        else:
            if cur:
                found.append(cur)
            cur = None
    if cur:
        found.append(cur)
    return [f for f in found
            if (f == tag or f.startswith(tag + " ")) and f[len(tag):].strip() != "none"]


def append_lessons(rd, task_id, phase, source, text):
    """Append the kept lines the ledger lacks as one batch.
    -> (kept lines, number appended, whether the source had none)."""
    kept = harvest_lesson_lines(text, task_id, phase)
    path = Path(rd) / "tasks" / f"{task_id}.lessons.md"
    try:
        present = set(read_payload_text(path).splitlines())
    except FileNotFoundError:
        present = set()
    note = f"- note: no LESSON line found ({source})"
    new = [line for line in kept if line not in present]
    if (kept and not new) or (not kept and note in present):
        return kept, 0, not kept
    body = "\n".join(new if kept else [note])
    append_payload(path, f"## {now_iso()} {source}\n{body}\n".encode("utf-8"))
    return kept, len(new), not kept


def read_decisions(rd):
    """Parsed v1 dict lines in write order: the store's table, or the legacy
    decisions.jsonl before the store holds decisions (herdr_memory.decision_records).
    A bad line is skipped; a missing file is an empty log; any other read
    failure propagates."""
    recs = memory.decision_records(rd)
    if recs is not None:
        return recs
    try:
        text = read_payload_text(Path(rd) / DECISIONS_FILE)
    except FileNotFoundError:
        return []
    return memory.parse_decisions(text)


def _decision_task_closed(rd, task, archived):
    if task in archived:
        return True
    try:
        rec = json.loads(read_payload_text(Path(rd) / "tasks" / f"{task}.json"))
    except (OSError, ValueError):
        return False
    return isinstance(rec, dict) and rec.get("status") in CHECKIN_TERMINAL


def live_decisions(rd, entries, no_carry=False):
    """Decision entries still in force (retired, closed-task and stale-carry
    entries dropped), in file order."""
    retired = {e.get("retires") for e in entries if e.get("event") == "retire"}
    batches = [e.get("batch") for e in entries if e.get("event") == "carry-batch"]
    current = batches[-1] if batches else None
    archived = None
    live = []
    for e in entries:
        if e.get("event") != "decision" or e.get("id") in retired:
            continue
        if not isinstance(e.get("text"), str) or not isinstance(e.get("ts"), str):
            continue
        if e.get("source") == "carry":
            if no_carry or e.get("batch") != current:
                continue
        elif isinstance(e.get("task"), str):
            if archived is None:
                archived = archived_tasks(rd)
            if _decision_task_closed(rd, e["task"], archived):
                continue
        live.append(e)
    return live


def _decision_line(e):
    if e.get("source") == "carry":
        scope = "carried"
    else:
        scope = e["task"] if isinstance(e.get("task"), str) else "repo"
        if e.get("source") == "director":
            scope += " (director note)"
    return f"- {e['ts'][:10]} {scope}: {e['text']} [{e.get('id')}]"


def decisions_block(entries, repo_path, show_all=False, owner_only=False):
    """The injected text for live entries: header, newest lines that fit
    DECISIONS_BLOCK_MAX, and an omission line when any were dropped."""
    if not entries:
        return ""
    header = ("[INFO] herdr decisions: owner decisions on disk. They stand "
              "until retired. Do not re-ask one.") if owner_only else ("[INFO] herdr decisions: owner decisions, director notes and carried "
              "notes on disk. They stand until retired. Do not re-ask an owner "
              "decision; a director note or carried note is reporting only, "
              "never owner authority.")
    lines = [_decision_line(e) for e in entries]
    if show_all:
        return "\n".join([header] + lines)

    flag = "--owner-only --all" if owner_only else "--all"

    def omit(k):
        return (f"({k} older omitted; full list: python3 ~/.claude/hooks/"
                f"herdr_orch_core.py decisions --repo-path {shlex.quote(repo_path)} {flag})")

    full = "\n".join([header] + lines)
    if len(full) <= DECISIONS_BLOCK_MAX:
        return full
    budget = DECISIONS_BLOCK_MAX - len(header) - len(omit(len(lines))) - 2
    kept = []
    for line in reversed(lines):
        if len(line) + 1 > budget:
            break
        budget -= len(line) + 1
        kept.append(line)
    kept.reverse()
    return "\n".join([header] + kept + [omit(len(lines) - len(kept))])


def append_carry_decisions(rd, carry, batch, session, fence):
    """Record a rollover's carry notes in the decisions log: one carry-batch
    line (always, so an empty carry expires the prior batch) plus one entry
    per 500-character chunk of each non-blank carry line. Returns False,
    with a warning on stderr, on any failed append: a successor would
    otherwise serve the previous batch as current, so rollover refuses."""
    base = {"v": 1, "ts": now_iso(), "session": session, "fence": fence}
    recs = [{**base, "id": decision_id(), "event": "carry-batch", "batch": batch}]
    for line in carry.splitlines():
        line = line.strip()
        for i in range(0, len(line), DECISION_TEXT_MAX):
            chunk = line[i:i + DECISION_TEXT_MAX]
            text = chunk if i == 0 else f"(cont.) {chunk}"
            recs.append({**base, "id": decision_id(), "event": "decision", "task": None,
                         "source": "carry", "batch": batch, "text": text})
    try:
        append_decision(rd, *recs)
    except (OSError, ValueError) as exc:
        # stderr: rollover's last stdout line is the director's outcome.
        reason = exc.strerror if isinstance(exc, OSError) and exc.strerror else exc
        print(f"[WARNING] rollover: carry notes not saved to {memory.store_path(rd)} "
              f"({reason})", file=sys.stderr)
        return False
    return True


def _decision_text(raw) -> str:
    text = raw.strip()
    _require(text and len(text) <= DECISION_TEXT_MAX and not any(c in text for c in "\n\r\x00"),
             f"--text must be 1..{DECISION_TEXT_MAX} characters on one line without NUL")
    return text


def _note_decision(ns) -> int:
    text = _decision_text(ns.text)
    _require(ns.repo_wide or valid_task_id(ns.task), "invalid task id")
    with _fenced(ns) as rd:
        did = decision_id()
        memory.append_decision_records(
            rd, [{"v": 1, "ts": now_iso(), "id": did, "event": "decision",
                  "task": None if ns.repo_wide else ns.task, "source": ns.source,
                  "batch": None, "text": text, "session": ns.session, "fence": ns.fence}],
            ns.message)
    print(f"decision: {did}")
    return 0


QUEUE_FILE = "queue.json"
QUEUE_MAX = 10


def _set_queue(ns) -> int:
    """Write the director's queued-next todo ids; the fleet panel's Queue tab reads them."""
    _require(ns.repo_path, "--repo-path is required")
    ids = ns.todo
    _require(len(ids) <= QUEUE_MAX, f"at most {QUEUE_MAX} todos")
    _require(len(set(ids)) == len(ids), "duplicate todo id")
    for todo_id in ids:
        _require(valid_task_id(todo_id), f"invalid todo id: {todo_id}")
        _require((Path(ns.repo_path) / ".todos" / "pending" / f"{todo_id}.md").is_file(),
                 f"not a pending todo: {todo_id}")
    with _fenced(ns) as rd:
        write_json_atomic(Path(rd) / QUEUE_FILE, {"v": 1, "todos": ids, "ts": now_iso(),
                                                  "session": ns.session, "fence": ns.fence})
    print(f"queue: {len(ids)} todos")
    return 0


def _retire_decision(ns) -> int:
    with _fenced(ns) as rd:
        entries = read_decisions(rd)
        _require(any(e.get("event") == "decision" and e.get("id") == ns.id for e in entries),
                 "unknown decision id")
        if any(e.get("event") == "retire" and e.get("retires") == ns.id for e in entries):
            print(f"decision: {ns.id} already retired")
            return 0
        append_decision(rd, {"v": 1, "ts": now_iso(), "id": decision_id(), "event": "retire",
                             "retires": ns.id, "session": ns.session, "fence": ns.fence})
    print(f"retired: {ns.id}")
    return 0


def _capture_message(ns) -> int:
    """capture-message: store one owner message from stdin when --session holds the
    director lease. Exit 0 stored, 3 nothing stored (filtered text or not the holder)."""
    text = sys.stdin.buffer.read().decode("utf-8", "replace")
    if memory.filtered_message(text):
        return 3
    try:
        context = repository_context(ns.repo_path)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 3
    ns.repo_slug = _context_slug(context)
    ns.runtime = "claude"
    if not valid_repo_slug(ns.repo_slug):
        return 3
    select_payload(ns)
    rd = repo_dir(ns.repo_slug)
    if not _owner_path(rd).exists():
        return 3
    with owner_transaction(rd) as tx:
        lease = tx.current or {}
        if (lease.get("session_id") != ns.session
                or lease.get("control_tier", "launcher") != "launcher"):
            return 3
        mid = memory.insert_message(rd, ns.session, ns.source, text, ns.transcript)
    print(f"message: {mid}")
    return 0


def _note_request(ns) -> int:
    text = _decision_text(ns.text)
    _require(ns.repo_wide or valid_task_id(ns.task), "invalid task id")
    with _fenced(ns) as rd:
        rid, existed = memory.note_request(rd, None if ns.repo_wide else ns.task, text,
                                           ns.message, ns.session, ns.fence)
    print(f"request: {rid} already open" if existed else f"request: {rid}")
    return 0


def _close_request(ns) -> int:
    note = ns.note.strip() if ns.note else None
    _require(note is None or (len(note) <= DECISION_TEXT_MAX and not any(c in note for c in "\n\r\x00")),
             f"--note must be one line of at most {DECISION_TEXT_MAX} characters")
    with _fenced(ns) as rd:
        closed = memory.close_request(rd, ns.id, ns.outcome, note)
    print(f"request: {ns.id} closed ({ns.outcome})" if closed else f"request: {ns.id} already closed")
    return 0


def _ack_message(ns) -> int:
    _require(ns.task is None or valid_task_id(ns.task), "invalid task id")
    with _fenced(ns) as rd:
        memory.ack_messages(rd, ns.id, ns.task)
    print(f"acknowledged: {len(ns.id)}")
    return 0


def _note_link(ns) -> int:
    title = ns.title.strip()
    _require(title and len(title) <= memory.LINK_TITLE_MAX and not any(c in title for c in "\n\r\x00"),
             f"--title must be 1..{memory.LINK_TITLE_MAX} characters on one line")
    _require(memory.valid_link_url(ns.url), "--url must be an https URL without whitespace or control characters")
    _require(ns.repo_wide or valid_task_id(ns.task), "invalid task id")
    with _fenced(ns) as rd:
        lid = memory.note_link(rd, None if ns.repo_wide else ns.task, ns.kind, ns.url, title,
                               ns.session, ns.fence)
    print(f"link: {lid}")
    return 0


def _retire_link(ns) -> int:
    with _fenced(ns) as rd:
        retired = memory.retire_link(rd, ns.id)
    print(f"link: {ns.id} retired" if retired else f"link: {ns.id} already retired")
    return 0


def _restore_legacy_decisions(ns) -> int:
    with _fenced(ns) as rd:
        count = memory.restore_legacy_decisions(rd)
    print(f"restored: {count} decisions")
    return 0


def _reimport_decisions(ns) -> int:
    with _fenced(ns) as rd:
        count = memory.reimport_decisions(rd)
    print(f"reimported: {count} decisions")
    return 0


MEMORY_FENCED = {
    "note-request": _note_request, "close-request": _close_request,
    "ack-message": _ack_message, "note-link": _note_link, "retire-link": _retire_link,
    "restore-legacy-decisions": _restore_legacy_decisions,
    "reimport-decisions": _reimport_decisions,
}
MEMORY_VIEWS = ("brief", "requests", "task", "links", "messages", "search",
                "export-decisions", "panel")


def _terminal_task_status(rd, task):
    """The task record's status when terminal (or "archived"), else None."""
    if task in archived_tasks(rd):
        return "archived"
    try:
        rec = json.loads(read_payload_text(Path(rd) / "tasks" / f"{task}.json"))
    except (OSError, ValueError):
        return None
    status = rec.get("status") if isinstance(rec, dict) else None
    return status if status in CHECKIN_TERMINAL else None


def _memory(ns) -> int:
    """memory <view>: read-only store views; no lease and no owner lock."""
    if ns.repo_path:
        try:
            context = repository_context(ns.repo_path)
        except (OSError, ValueError, subprocess.SubprocessError):
            return 3
        ns.repo_slug = _context_slug(context)
        ns.runtime = "claude"
        select_payload(ns)
    _require(ns.repo_slug and valid_repo_slug(ns.repo_slug), "--repo-path or --repo-slug is required")
    rd = repo_dir(ns.repo_slug)
    view, limit = ns.view, max(1, ns.limit)
    if view == "export-decisions":
        sys.stdout.write(memory.export_decisions(rd))
        return 0
    if view == "panel":
        asks = [{"id": a["id"], "task": a["task"], "question": a["question"]} for a in live_asks(rd)]
        requests, links = memory.panel_parts(rd)
        print(json.dumps({"v": 1, "away_asks": asks, "requests": requests, "links": links},
                         sort_keys=True))
        return 0
    if view == "brief":
        _require(ns.repo_path, "brief needs --repo-path")
        out = memory.brief(rd, ns.repo_path, lambda task: _terminal_task_status(rd, task))
    elif view == "requests":
        out = memory.view_requests(rd, ns.all, limit)
    elif view == "task":
        _require(ns.task and valid_task_id(ns.task), "task needs a valid --task")
        out = memory.view_task(rd, ns.task, limit)
    elif view == "links":
        out = memory.view_links(rd, ns.task, limit)
    elif view == "messages":
        out = memory.view_messages(rd, ns.unacked, limit)
    else:
        _require(ns.terms, "search needs terms")
        out = memory.view_search(rd, ns.terms, limit)
        if out is None:
            print("memory: search needs SQLite FTS5", file=sys.stderr)
            return 5
    if out:
        print(out)
    return 0


AWAY_FILE = "away.json"
ASKS_FILE = "asks.jsonl"
ASK_QUESTION_MAX = 2000  # pr_post_guard.SHOWN_LIMIT: a gated-post question carries its full draft
ASK_OPTION_MAX = 100
ASK_OPTIONS_MAX = 4
ASK_DROP_REASONS = ("stale", "withdrawn", "superseded")


def read_away(rd):
    """-> (state, since): "on", "off" or "unreadable". A missing file is off; a file
    that is not a v1 record reads as on, so a damaged flag never reopens the stall."""
    try:
        rec = json.loads(read_payload_text(Path(rd) / AWAY_FILE))
    except FileNotFoundError:
        return "off", None
    except (OSError, ValueError):
        return "unreadable", None
    if not isinstance(rec, dict) or rec.get("v") != 1 or not isinstance(rec.get("on"), bool):
        return "unreadable", None
    return ("on", rec.get("since")) if rec["on"] else ("off", None)


def _jsonl_records(path):
    try:
        text = read_payload_text(path)
    except FileNotFoundError:
        return []
    out = []
    for line in text.splitlines():
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if isinstance(rec, dict) and rec.get("v") == 1 and isinstance(rec.get("id", ""), str):
            out.append(rec)
    return out


def read_asks(rd):
    """-> (asks oldest first, ids dropped, ids answered by a decision, retired or not)."""
    recs = _jsonl_records(Path(rd) / ASKS_FILE)
    asks = [r for r in recs if r.get("event") == "ask" and isinstance(r.get("id"), str)
            and "task" in r and (r["task"] is None or isinstance(r["task"], str))
            and isinstance(r.get("question"), str)]
    dropped = {r["drops"] for r in recs if r.get("event") == "drop" and isinstance(r.get("drops"), str)}
    answered = {r["ask"] for r in read_decisions(rd) if isinstance(r.get("ask"), str)}
    return asks, dropped, answered


def live_asks(rd):
    asks, dropped, answered = read_asks(rd)
    return [a for a in asks if a["id"] not in dropped and a["id"] not in answered]


def away_line(state, since, count):
    if state == "on":
        return f"away: on since {since}, {count} asks queued"
    if state == "unreadable":
        return f"away: unreadable (treated as on), {count} asks queued"
    return f"away: off, {count} asks queued" if count else None


def away_ask_line(line, facts, state, live, ctx):
    """Rewrite a check-in `next: ask` line while asks are queued (SKILL.md section 4)."""
    mine = next((a for a in live if a["task"] == facts["task_id"]), None)
    if mine and (state == "off" or mine["action"] in (None, facts["action"])):
        return f"  next: queued {mine['id']}"
    if state == "off":
        return line
    return "  next: run " + _command(
        Path(__file__).resolve(), "queue-ask", "--repo-slug", ctx["repo_slug"],
        "--session", ctx["session"], "--fence", ctx["fence"], "--task", facts["task_id"],
        "--action", facts["action"], "--question", line[len("  next: ask "):])


@contextlib.contextmanager
def _fenced_or_stale(ns):
    """Yield rd under the owner lock, or None after printing owner: stale-fence."""
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    rd = repo_dir(ns.repo_slug)
    with owner_transaction(rd) as tx:
        if tx.check(ns.session, ns.fence):
            yield rd
        else:
            print("owner: stale-fence")
            yield None


def _away(ns) -> int:
    with _fenced_or_stale(ns) as rd:
        if rd is None:
            return 1
        state, since = read_away(rd)
        if ns.on:
            if state != "on":
                since = now_iso()
                write_json_atomic(Path(rd) / AWAY_FILE, {"v": 1, "on": True, "since": since,
                                                         "session": ns.session, "fence": ns.fence})
            print(away_line("on", since, len(live_asks(rd))))
            return 0
        write_json_atomic(Path(rd) / AWAY_FILE, {"v": 1, "on": False, "since": None,
                                                 "session": ns.session, "fence": ns.fence})
        live = live_asks(rd)
        print(f"away: off, {len(live)} asks queued")
        for ask in live:
            status = None
            if valid_task_id(ask["task"]):
                try:
                    status = json.loads(read_payload_text(Path(rd) / "tasks" / f"{ask['task']}.json")).get("status")
                except (OSError, ValueError, AttributeError):
                    pass
            print(json.dumps({**ask, "task_status": status}, sort_keys=True))
    return 0


def _queue_ask(ns) -> int:
    question = ns.question.strip()
    _require(question and len(question) <= ASK_QUESTION_MAX,
             f"--question must be 1..{ASK_QUESTION_MAX} characters")
    _require(ns.repo_wide or valid_task_id(ns.task), "invalid task id")
    _require(len(ns.option) != 1 and len(ns.option) <= ASK_OPTIONS_MAX,
             f"--option takes 2..{ASK_OPTIONS_MAX} labels, or none")
    _require(all(0 < len(o) <= ASK_OPTION_MAX for o in ns.option),
             f"--option must be 1..{ASK_OPTION_MAX} characters")
    _require(ns.recommend is None or ns.recommend in ns.option, "--recommend must be one of the options")
    ask_actions = [name for name, (kind, _) in NEXT_ACTIONS.items() if kind == "ask"]
    _require(ns.action is None or ns.action in ask_actions,
             f"--action must be one of {', '.join(ask_actions)}")
    with _fenced_or_stale(ns) as rd:
        if rd is None:
            return 1
        _require(read_away(rd)[0] != "off", "away mode is off; ask with AskUserQuestion")
        task = None if ns.repo_wide else ns.task
        old = next((a for a in live_asks(rd) if a["task"] == task and (task or a["question"] == question)),
                   None)
        recs = []
        if old and not (task and old["action"] and ns.action and old["action"] != ns.action):
            print(f"ask: {old['id']} already queued")
            return 0
        if old:
            recs.append({"v": 1, "event": "drop", "drops": old["id"], "reason": "superseded",
                         "ts": now_iso(), "session": ns.session, "fence": ns.fence})
        aid = decision_id()
        recs.append({"v": 1, "event": "ask", "id": aid, "ts": now_iso(), "task": task,
                     "question": question, "options": ns.option, "recommendation": ns.recommend,
                     "action": ns.action, "session": ns.session, "fence": ns.fence})
        _append_jsonl(Path(rd) / ASKS_FILE, recs)
    print(f"ask: {aid} supersedes {old['id']}" if old else f"ask: {aid}")
    return 0


def _answer_ask(ns) -> int:
    text = _decision_text(ns.text)
    with _fenced_or_stale(ns) as rd:
        if rd is None:
            return 1
        asks, dropped, answered = read_asks(rd)
        ask = next((a for a in asks if a["id"] == ns.id), None)
        _require(ask is not None, "unknown ask id")
        if ns.id in answered:
            print(f"ask: {ns.id} already answered")
            return 0
        _require(ns.id not in dropped, "ask was dropped")
        did = decision_id()
        append_decision(rd, {"v": 1, "ts": now_iso(), "id": did, "event": "decision",
                             "task": ask["task"], "source": "owner", "batch": None, "text": text,
                             "ask": ns.id, "session": ns.session, "fence": ns.fence})
    print(f"decision: {did}")
    return 0


def _drop_ask(ns) -> int:
    with _fenced_or_stale(ns) as rd:
        if rd is None:
            return 1
        asks, dropped, answered = read_asks(rd)
        _require(any(a["id"] == ns.id for a in asks), "unknown ask id")
        if ns.id in dropped or ns.id in answered:
            print(f"ask: {ns.id} already closed")
            return 0
        _append_jsonl(Path(rd) / ASKS_FILE, [{"v": 1, "event": "drop", "drops": ns.id,
                                              "reason": ns.reason, "ts": now_iso(),
                                              "session": ns.session, "fence": ns.fence}])
    print(f"ask: {ns.id} dropped")
    return 0


def _decisions(ns) -> int:
    """decisions: print the live decisions block. Exit 0, 1 unreadable log, 3 silent
    (repository context or slug unresolved)."""
    try:
        context = repository_context(ns.repo_path)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 3
    ns.repo_slug = _context_slug(context)
    ns.runtime = "claude"
    if not valid_repo_slug(ns.repo_slug):
        return 3
    select_payload(ns)
    rd = repo_dir(ns.repo_slug)
    try:
        entries = live_decisions(rd, read_decisions(rd), no_carry=ns.no_carry)
    except memory.StoreLost:
        print("decisions: store missing after migration; see state-layout.md recovery")
        return 1
    except (OSError, ValueError) as exc:
        print(f"decisions: unreadable ({exc})")
        return 1
    if ns.owner_only:
        entries = [e for e in entries if e.get("source") == "owner"]
    block = decisions_block(entries, ns.repo_path, show_all=ns.all, owner_only=ns.owner_only)
    if block:
        print(block)
    return 0


def merge_authority(repo_slug, repo_path, runtime="claude", personal=False):
    """Who may merge in this repository: "director" or "human"; fails closed."""
    if not repo_path:
        return {"authority": "human", "personal_repository": None,
                "reason": "no --repo-path given"}
    try:
        context = repository_context(repo_path)
        if _context_slug(context) != repo_slug:
            return {"authority": "human", "personal_repository": None,
                    "reason": "repo-slug does not match repository identity"}
        owned = account_scope(context["root"], runtime, personal=personal)["personal_repository"]
    except Exception as exc:  # any failure keeps the human merge go
        return {"authority": "human", "personal_repository": None,
                "reason": f"cannot resolve repository scope: {exc}"}
    if owned is True:
        return {"authority": "director", "personal_repository": True,
                "reason": "personal repository"}
    return {"authority": "human", "personal_repository": owned,
            "reason": "not a personal repository"}


SHIP_CI_OK = frozenset({"SUCCESS", "NEUTRAL", "SKIPPED"})


def _co_review_module(name):
    path = Path(__file__).resolve().parents[1] / "skills" / "co-review" / "scripts" / f"{name}.py"
    spec = importlib.util.spec_from_file_location(f"dotfiles_{name}", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _ci_reasons(rollup):
    """Failing CI entries on the PR head; an empty rollup is itself a failure."""
    if not isinstance(rollup, list) or not rollup:
        return ["no status checks on the PR head"]
    bad = []
    for entry in rollup:
        entry = entry if isinstance(entry, dict) else {}
        kind = entry.get("__typename")
        name = entry.get("name") or entry.get("context") or "?"
        if kind == "CheckRun":
            if entry.get("status") != "COMPLETED" or entry.get("conclusion") not in SHIP_CI_OK:
                bad.append(f"{name}: {entry.get('status')}/{entry.get('conclusion')}")
        elif kind == "StatusContext":
            if entry.get("state") != "SUCCESS":
                bad.append(f"{name}: {entry.get('state')}")
        else:
            bad.append(f"{name}: unknown rollup entry {kind!r}")
    return bad


def _file_sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def _override_brief_mismatch(rd, task, task_id, launch, expected):
    """Why the report's owner-override decision differs from the ship brief's, or None."""
    claimed = expected.get("owner_override")
    claimed = claimed.get("decision") if isinstance(claimed, dict) else None
    rows = task.get("workers") if isinstance(task.get("workers"), list) else []
    ran = any(isinstance(r, dict) and r.get("phase") == "ship" and r.get("launch_id") == launch
              for r in rows)
    agent = launch_brief_agent(launch)
    briefed = set()
    if ran and agent:
        try:
            text = read_payload_text(brief_path(rd, task_id, agent))
        except (OSError, ValueError, TypeError):
            text = ""
        briefed.update(re.findall(r"(?m)^herdr-ship-owner-override: (\S+)[ \t]*$", text))
    if briefed == ({claimed} if claimed else set()):
        return None
    return (f"the report's owner override {claimed!r} does not match the ship brief's "
            f"{sorted(briefed) or 'none'}")


def merge_ready(rd, repo_slug, task_id, pr, repo, runtime="claude", personal=False):
    """Every director-merge precondition for one task (spec R2). Writes no ref or state."""
    reasons = []
    out = {"ready": False, "reasons": reasons, "pr_number": pr.get("number"),
           "head_sha": None, "base_sha": None,
           "report_path": None, "expected_path": None,
           "handoff_state": "none", "handoff_verdict": None}

    def fail(code, detail):
        reasons.append({"code": code, "detail": detail})

    try:
        task = json.loads(read_payload_text(rd / "tasks" / f"{task_id}.json"))
    except (OSError, ValueError) as exc:
        fail("task-state", f"task record unreadable: {exc}")
        return out
    worktree = task.get("worktree") or ""
    head, launch = task.get("review_head_sha"), task.get("ship_launch_id")
    out["head_sha"] = head
    live_head = None
    if not worktree:
        fail("head-moved", "task record has no worktree")
    else:
        try:
            live_head = context_git(worktree, "rev-parse", "HEAD")
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            fail("head-moved", f"cannot read the task worktree: {exc}")
    # Handoff currency is reported even when later checks fail: the director's
    # dispatch rule (section 6) reads it from this one run.
    # A launch id is path material: it must be a plain id inside this task's
    # artifacts, and ship.json is read without following links.
    launch_dir = ship_launch_dir(rd, task_id, launch)
    if launch and launch_dir is None:
        fail("handoff", f"invalid ship_launch_id {launch!r}")
    handoff = read_ship_handoff(launch_dir, launch) if launch_dir is not None else None
    if handoff is not None:
        out["handoff_verdict"] = handoff.get("verdict")
        current = live_head is not None and handoff.get("head_sha") == live_head == head
        out["handoff_state"] = "current" if current else "stale"
    authority = merge_authority(repo_slug, worktree, runtime, personal)
    if authority["authority"] != "director":
        fail("not-director-repo", authority["reason"])
    if task.get("status") != "reviewed" or not head or not launch:
        fail("task-state", f"status={task.get('status')} review_head_sha={head} "
                           f"ship_launch_id={launch}")
        return out
    if live_head is not None and live_head != head:
        fail("head-moved", f"live HEAD {live_head} is not the reviewed head {head}")
    if handoff is None or out["handoff_state"] != "current" or handoff.get("verdict") != "APPROVE":
        fail("handoff", f"launch={launch} state={out['handoff_state']} "
                        f"verdict={out['handoff_verdict']}")
        return out
    report_path, expected_path = handoff.get("report_path"), handoff.get("expected_path")
    for label, path, name in (("report_path", report_path, "report.json"),
                              ("expected_path", expected_path, "expected.json")):
        if not path or not contained(path, launch_dir):
            fail("handoff", f"{label} {path} is outside {launch_dir}; "
                            f"expected {Path(launch_dir) / 'run' / name}")
            return out
    out["report_path"], out["expected_path"] = report_path, expected_path
    try:
        report = json.loads(Path(report_path).read_text(encoding="utf-8"))
        expected = json.loads(Path(expected_path).read_text(encoding="utf-8"))
        same = (_file_sha256(report_path) == handoff.get("report_sha256")
                and _file_sha256(expected_path) == handoff.get("expected_sha256"))
    except (OSError, ValueError) as exc:
        fail("hash", f"gate files unreadable: {exc}")
        return out
    if not same:
        fail("hash", "report or expected identity changed after the handoff")
        return out
    mismatch = _override_brief_mismatch(rd, task, task_id, launch, expected)
    if mismatch:
        fail("override", mismatch)
    # baseRefOid can lag the branch by hours; the live base is origin's tip.
    base_tip = None
    try:
        listed = context_git(worktree, "ls-remote", "origin",
                             f"refs/heads/{pr.get('baseRefName')}").split()
        base_tip = listed[0] if len(listed) == 2 else None
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    out["base_sha"] = base_tip
    if len({live_head, pr.get("headRefOid"), expected.get("head")}) != 1:
        fail("head-moved", f"live={live_head} pr={pr.get('headRefOid')} "
                           f"expected={expected.get('head')}")
    gated_base, tree = expected.get("base"), expected.get("tree")
    if base_tip is None:
        fail("base-unreadable", f"cannot read the live {pr.get('baseRefName')} tip with git ls-remote")
    elif (gated_base != handoff.get("base_sha")
          or not all(isinstance(v, str) and SHA40_RE.fullmatch(v) for v in (gated_base, tree))):
        fail("identity", f"expected base={gated_base} tree={tree}; "
                         f"handoff base={handoff.get('base_sha')}")
    elif live_head is not None:
        # The reviewed tree is the head merged with the gated base; a base that
        # moved since only has to merge cleanly (co-review Freeze).
        try:
            check = _co_review_module("gate_report")._load_sibling("branch_delta").base_check(
                Path(worktree), live_head, gated_base, base_tip,
                str(pr.get("baseRefName")), tree)
        except Exception as exc:  # the gate fails closed
            check = {"reasons": [{"code": "identity", "detail": f"base check failed: {exc}"}]}
        for reason in check["reasons"]:
            fail(reason["code"], reason["detail"])
    default = (repo.get("defaultBranchRef") or {}).get("name")
    if (expected.get("repository") != repo.get("nameWithOwner")
            or expected.get("pr_number") != pr.get("number")
            or not expected.get("base_ref") == pr.get("baseRefName") == default):
        fail("identity", f"expected {expected.get('repository')}#{expected.get('pr_number')} "
                         f"{expected.get('base_ref')}; live "
                         f"{repo.get('nameWithOwner')}#{pr.get('number')} {pr.get('baseRefName')} "
                         f"(default {default})")
    if pr.get("state") != "OPEN" or pr.get("isDraft") is not False:
        fail("pr-state", f"state={pr.get('state')} isDraft={pr.get('isDraft')}")
    if pr.get("mergeable") != "MERGEABLE":
        fail("not-mergeable", f"mergeable={pr.get('mergeable')}")
    rollup = pr.get("statusCheckRollup")
    try:
        if isinstance(rollup, list):
            rollup = _co_review_module("gate_report").latest_check_runs(rollup)[0]
    except Exception as exc:  # the gate fails closed
        fail("ci", f"latest-run filter failed: {exc}")
    else:
        ci = _ci_reasons(rollup)
        if ci:
            fail("ci", "; ".join(ci))
    refused = task.get("merge_check")
    if (isinstance(refused, dict) and refused.get("result") == "fail"
            and refused.get("branch_head_sha") == live_head
            and refused.get("base_main_sha") == base_tip):
        fail("merge-refused", str(refused.get("reason")))
    try:
        verdict = _co_review_module("gate_report").evaluate(report, expected, Path(report_path).resolve().parent)
    except Exception as exc:  # the gate fails closed
        verdict = {"verdict": "INCOMPLETE", "approve_allowed": False, "reasons": [str(exc)]}
    if verdict.get("verdict") != "APPROVE" or verdict.get("approve_allowed") is not True:
        fail("gate", f"{verdict.get('verdict')}: {verdict.get('reasons')}")
    out["ready"] = not reasons
    return out


def fleet_repo_ok(root, slug) -> bool:
    """True when root/slug is a real repository state directory: a valid slug,
    a real directory (no link), holding a regular owner.json or a real tasks/."""
    if not valid_repo_slug(slug):
        return False
    base = Path(root) / slug
    try:
        if not stat.S_ISDIR(os.lstat(base).st_mode):
            return False
    except OSError:
        return False
    for name, want in (("owner.json", stat.S_ISREG), ("tasks", stat.S_ISDIR)):
        try:
            if want(os.lstat(base / name).st_mode):
                return True
        except OSError:
            continue
    return False


FLEET_SCOPE_FILE = "fleet-scope.json"


def repo_scope(rd, fence) -> str:
    """in, out or unreadable for a repository's fleet-scope.json, given the
    owner_snapshot fence. A mark holds only while its fence equals the
    snapshot's, so a later claim (or lost ownership evidence) voids it."""
    try:
        mark = json.loads(read_payload_text(Path(rd) / FLEET_SCOPE_FILE))
    except (FileNotFoundError, NotADirectoryError):
        return "in"
    except (OSError, ValueError):
        return "unreadable"
    if not (isinstance(mark, dict) and mark.get("v") == 1 and isinstance(mark.get("out"), bool)):
        return "unreadable"
    mfence = mark.get("fence")
    if mfence is not None and (not isinstance(mfence, int) or isinstance(mfence, bool)):
        return "unreadable"
    if not mark["out"]:
        return "in"
    if mfence is None:
        return "out" if fence == ABSENT else "in"
    return "out" if fence == mfence else "in"


def fleet_repo_slugs(root) -> list:
    try:
        names = payload_names(root)
    except OSError:
        return []
    return sorted(n for n in names if fleet_repo_ok(root, n))


PANE_STATUS_RE = re.compile(r"[a-z][a-z0-9_-]{0,31}\Z")


def fleet_pane(task, poll) -> str:
    """Worker pane state for the task's latest worker row, as herdr reports it."""
    if poll is None:
        return "unknown"
    workers = task.get("workers")
    row = workers[-1] if isinstance(workers, list) and workers else None
    if not isinstance(row, dict) or not all(_nonempty_str(row.get(k))
                                            for k in ("workspace_id", "agent", "pane_id")):
        return "none"
    found = _row_agents(row, poll["agents"])
    if found:
        status = found[0].get("agent_status")
        return status if isinstance(status, str) and PANE_STATUS_RE.match(status) else "unknown"
    if poll["agents_partial"]:
        return "unknown"
    return "gone" if row["workspace_id"] in poll["known"] else "absent"


def fleet_waiting(task, action, token, ask_tasks) -> str:
    """Who the task waits on, from records already read; a heuristic."""
    if task["task_id"] in ask_tasks:
        return "owner"
    if action != "none":
        return "owner" if NEXT_ACTIONS.get(action, ("read",))[0] == "ask" else "director"
    if token.endswith("?"):
        return "owner"
    status = task.get("status")
    if status == "blocked":
        return "director"
    if status in ("in-progress", "review-dispatched"):
        return "worker"
    return "none"


def _fleet_tasks(rd, payload_root, poll=None, ask_tasks=frozenset()):
    """-> (open task dicts in pending_report order, unreadable count)."""
    unreadable = 0
    try:
        names = payload_names(Path(rd) / "tasks")
    except (FileNotFoundError, NotADirectoryError):
        return [], 0
    except OSError:
        return [], 1
    tasks = []
    for name in sorted(names):
        if not name.endswith(".json") or "." in name[: -len(".json")]:
            continue
        try:
            task = json.loads(read_payload_text(Path(rd) / "tasks" / name))
            if not (isinstance(task, dict) and valid_task_id(task.get("task_id"))):
                raise ValueError("bad task record")
            if task.get("status") in CHECKIN_TERMINAL:
                continue
            action = pending_action(checkin_facts(rd, task, None, payload_root))
            since = pending_since(rd, task)
            token = task_state_token(task, task_ship_handoff(rd, task["task_id"], task))
            pane = fleet_pane(task, poll)
            waiting = fleet_waiting(task, action, token, ask_tasks)
        except Exception:  # noqa: BLE001 -- one bad record never fails the report
            unreadable += 1
            continue
        note = task.get("note")
        tasks.append({"task_id": task["task_id"], "status": _fleet_status(task.get("status") or "unknown"),
                      "pane": pane, "merge": "ready" if token == "merge?" else "no",
                      "waiting": waiting, "since": since, "action": action,
                      "note": note if isinstance(note, str) else None})
    tasks.sort(key=lambda t: (t["since"] is None, t["since"] or "", t["task_id"]))
    return tasks, unreadable


OTHER_ACCOUNT_FOLDER_RE = re.compile(r"[A-Za-z0-9._/-]+")


def _norm_path(path) -> str:
    return os.path.normpath(os.path.abspath(path))


def other_account() -> dict:
    """Name the other account and the command that starts its CEO, from the environment only.

    Resolves only HOME and this session's own CLAUDE_CONFIG_DIR; never any path of the other account.
    """
    if os.environ.get("CLAUDE_PERSONAL_ONLY") == "1":
        return {"kind": "none", "launch": None}
    folders = account_folders()
    home = _norm_path(os.environ.get("HOME") or Path.home())
    real_home = os.path.realpath(home)

    def config_forms(path):
        norm = _norm_path(path)
        forms = {norm}
        if norm.startswith(home + os.sep):
            forms.add(real_home + norm[len(home):])
        return forms

    own_config = os.environ.get("CLAUDE_CONFIG_DIR")
    if not own_config:
        own = "personal"
    else:
        own_forms = {_norm_path(own_config), os.path.realpath(own_config)}
        if own_forms & config_forms(folders["work"]["config"]):
            own = "work"
        elif own_forms & config_forms(folders["personal"]["config"]):
            own = "personal"
        else:
            return {"kind": "unknown", "launch": None}
    other = "personal" if own == "work" else "work"
    tree = _norm_path(folders[other]["tree"])
    if OTHER_ACCOUNT_FOLDER_RE.fullmatch(tree) is None:
        return {"kind": other, "launch": None}
    folder = "~" + tree[len(home):] if tree.startswith(home + os.sep) else tree
    return {"kind": other,
            "launch": f"(cd {folder} && unset CLAUDE_CONFIG_DIR WORKFLOW_PERSONAL_ACCOUNT && ceo)"}


def other_account_line(other) -> str:
    kind, launch = other["kind"], other["launch"]
    if kind == "none":
        return "other-account: none (CLAUDE_PERSONAL_ONLY=1)"
    if kind == "unknown":
        return "other-account: unknown (this state root belongs to neither the personal nor the work account)"
    head = f"other-account: {kind} (its CEO and directors are not read from here)"
    if launch is None:
        return head + "; no launch command: its folder path has characters ceo refuses"
    return f"{head}; see them with: {launch}"


def fleet_report(root, now) -> dict:
    """Read-only rollup of every repository under one state root."""
    payload_root = Path(root).parent
    repos = []
    poll, reason = _checkin_poll(argparse.Namespace(agents_json=None, workspaces_json=None))
    for slug in fleet_repo_slugs(root):
        rd = Path(root) / slug
        lease, fence = owner_snapshot(rd, now)
        scope = repo_scope(rd, fence)
        hidden = scope == "out" and lease != "live"
        try:
            live = live_asks(rd)
            asks = [{"id": _fleet_clean(a["id"]), "task": _fleet_clean(a["task"] or "repo-wide"),
                     "question": a["question"]}
                    for a in live]
            ask_tasks = {a["task"] for a in live if a["task"]}
        except (OSError, ValueError):
            asks, ask_tasks = None, frozenset()
        tasks, unreadable = _fleet_tasks(rd, payload_root, poll, ask_tasks)
        pending = sum(1 for t in tasks if t["action"] != "none")
        repos.append({"repo_slug": slug, "lease": lease, "open": len(tasks), "pending": pending,
                      "unreadable": unreadable,
                      "attention": ["director-down"] if lease != "live" and pending and not hidden else [],
                      "tasks": tasks, "asks": asks, "scope": scope, "hidden": hidden})
    return {"root": str(root), "poll": "ok" if poll is not None else f"failed ({reason})",
            "repos": repos, "other_account": other_account()}


# Open statuses from references/state-layout.md, plus pr-open-pending-merge, paused and unknown.
FLEET_STATUSES = frozenset({"kickoff", "in-progress", "blocked", "completed", "review-dispatched",
                            "changes-requested", "reviewed", "failed", "abandoned", "merged",
                            "pr-open-pending-merge", "paused", "unknown"})


def _fleet_clean(value) -> str:
    """Escape control characters so a record field cannot add or alter a report line."""
    return "".join(c if c.isprintable() else c.encode("unicode_escape").decode("ascii") for c in str(value))


def _fleet_status(value) -> str:
    return value if isinstance(value, str) and value in FLEET_STATUSES else f"unknown({_fleet_clean(value)})"


def fleet_text(report) -> str:
    lines = [f"root: {report['root']}", f"poll: {report['poll']}"]
    for r in report["repos"]:
        if r["hidden"]:
            n_asks = "unreadable" if r["asks"] is None else len(r["asks"])
            lines.append(f"out-of-scope {r['repo_slug']} open={r['open']} pending={r['pending']} asks={n_asks}")
            continue
        head = (f"repo {r['repo_slug']} lease={r['lease']} open={r['open']} "
                f"pending={r['pending']} asks={'unreadable' if r['asks'] is None else len(r['asks'])}")
        if r["unreadable"]:
            head += f" unreadable={r['unreadable']}"
        if r["attention"]:
            head += " attention=" + ",".join(r["attention"])
        if r["scope"] != "in":
            head += f" scope={r['scope']}"
        lines.append(head)
        for t in r["tasks"]:
            line = (f"  task {t['task_id']} status={t['status']} pane={t['pane']} merge={t['merge']} "
                    f"waiting={t['waiting']} since={_fleet_clean(t['since'] or 'unknown')} "
                    f"action={t['action']}")
            if t["note"]:
                line += " note=" + _fleet_clean((t["note"].splitlines() or [""])[0][:120])
            lines.append(line)
        for a in r["asks"] or []:
            first = _fleet_clean((str(a["question"]).splitlines() or [""])[0][:120])
            lines.append(f"  ask {a['id']} task={a['task']} question={first}")
    lines.append(f"repos: {len(report['repos'])}")
    lines.append(_fleet_clean(other_account_line(report["other_account"])))
    return "\n".join(lines)


RELAYS_FILE = "relays.jsonl"
RELAY_ASK_RE = re.compile(r"[0-9a-f]{12}\Z")


def relay_full_digest(slug, scope, text) -> str:
    blob = json.dumps({"relay": slug, "scope": scope, "text": text}, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode("utf-8")).hexdigest()


def relay_digest(slug, scope, text) -> str:
    """Draft hash for one relay: repository, scope (task:<id>, ask:<id> or repo) and text."""
    return relay_full_digest(slug, scope, text)[:8]


def relay_record_full(slug, rec) -> str:
    """Full digest of a stored relay, rebuilt from its scope and text."""
    scope = f"ask:{rec['ask']}" if rec.get("ask") else f"task:{rec['task']}" if rec.get("task") else "repo"
    return relay_full_digest(slug, scope, rec["text"])


def read_relays(rd):
    """-> (valid relay records oldest first, readable). A link, a non-regular
    file or a read error is unreadable; a bad line is skipped."""
    try:
        text = read_payload_text(Path(rd) / RELAYS_FILE)
    except FileNotFoundError:
        return [], True
    except (OSError, ValueError):
        return [], False
    out = []
    for line in text.splitlines():
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if (isinstance(rec, dict) and rec.get("v") == 1 and rec.get("event") == "relay"
                and isinstance(rec.get("id"), str) and isinstance(rec.get("text"), str)
                and not any(c in rec["text"] for c in "\n\r")
                and all(rec.get(k) is None or isinstance(rec.get(k), str) for k in ("task", "ask"))):
            out.append(rec)
    return out, True


def pending_relays(rd):
    """-> (relays no decision has taken, readable)."""
    relays, readable = read_relays(rd)
    try:
        taken = {d["relay"] for d in read_decisions(rd) if isinstance(d.get("relay"), str)}
    except (OSError, ValueError):
        taken = set()
    return [r for r in relays if r["id"] not in taken], readable


def relay_scope(rec) -> str:
    if rec.get("ask"):
        return f"ask:{rec['ask']}"
    return rec["task"] if rec.get("task") else "repo"


def relay_lines(rd):
    """Check-in lines for pending relays, then one for an unreadable file."""
    pending, readable = pending_relays(rd)
    lines = [f"relay {r['id']} scope={_fleet_clean(relay_scope(r))} text={_fleet_clean(r['text'][:200])}"
             + (" [cut at 200 characters; take-relay prints the full text]" if len(r["text"]) > 200 else "")
             for r in pending]
    if not readable:
        lines.append(f"unreadable-record {RELAYS_FILE}")
    return lines


def _take_relay(ns) -> int:
    with _fenced_or_stale(ns) as rd:
        if rd is None:
            return 1
        relays, _ = read_relays(rd)
        relay = next((r for r in relays if r["id"] == ns.id), None)
        _require(relay is not None, "unknown relay id")
        if any(d.get("relay") == ns.id for d in read_decisions(rd)):
            print(f"relay: {ns.id} already taken")
            return 0
        did = decision_id()
        via = relay.get("via")
        if not (via == "ceo" or (isinstance(via, str) and via.startswith("director:")
                                 and valid_repo_slug(via[len("director:"):]))):
            via = "ceo"
        rec = {"v": 1, "ts": now_iso(), "id": did, "event": "decision", "task": relay.get("task"),
               "source": "owner", "batch": None, "text": relay["text"], "relay": ns.id,
               "via": via, "session": ns.session, "fence": ns.fence}
        if relay.get("ask") and any(a["id"] == relay["ask"] for a in live_asks(rd)):
            rec["ask"] = relay["ask"]
        append_decision(rd, rec)
    print(f"decision: {did}")
    print(f"text: {relay['text']}")
    return 0


def _relay_instructions(digest, text, what="the relay") -> list:
    return [f"draft {digest}", text,
            "Ask the owner with AskUserQuestion: put the text above in the question body, "
            f"one option `Post {what} (draft {digest})` and one option `Skip (skip draft {digest})`. "
            "Then rerun the identical command."]


def _send_relay(root, slug, scope, task, ask, text, via, shown):
    """Shared relay gate: dedupe, draft spend, append. -> (rc, wake prefix or None).

    The caller completes the prefix with deliver_wake after releasing its locks.
    """
    digest = relay_digest(slug, scope, text)
    rd = Path(root) / slug
    full = relay_full_digest(slug, scope, text)
    with coordination.ordered_lock(rd / ".relays.lock", "relay"):
        relays, readable = read_relays(rd)
        if not readable:
            print(f"relay: {slug} unreadable-relays")
            return 1, None
        same = [r for r in relays if r.get("draft") == digest and relay_record_full(slug, r) == full]
        if same:
            first = same[0]
            for other in same[1:]:
                print(f"relay: {slug} duplicate {other['id']}")
            if first["id"] in {d.get("relay") for d in read_decisions(rd)}:
                print(f"relay: {first['id']} {slug} already-taken")
                return 0, None
            print(f"relay: {first['id']} {slug} already-pending")
            return 0, f"notice: {slug}"
        if ask is not None:
            live = next((a for a in live_asks(rd) if a["id"] == ask), None)
            if live is None:
                print(f"relay: {slug} unknown-ask")
                return 1, None
            task = live["task"]
        import pr_post_guard as ppg
        sid = ppg.shim_session_id()
        if not sid:
            print("relay: no Claude session id (CLAUDE_CODE_SESSION_ID); drafts are per session", file=sys.stderr)
            return 1, None
        gate = ppg.gate_dir()
        import ceo_guard
        if not ceo_guard.spend_matching(ppg, gate, sid, digest, shown, full):
            ppg.register_draft(gate, sid, digest, [full], shown, time.time())
            print("\n".join(_relay_instructions(digest, shown)))
            if ppg.draft_path(gate, sid, digest, "spent").exists():
                print(f"[WARNING] draft {digest} already ran once; read the target first: a duplicate is possible")
            print(f"relay: {slug} not-approved draft={digest}")
            return 3, None
        rid = decision_id()
        _append_jsonl(rd / RELAYS_FILE, [{"v": 1, "event": "relay", "id": rid, "ts": now_iso(),
                                          "source": "owner", "via": via, "task": task, "ask": ask,
                                          "text": text, "draft": digest, "session": sid}])
    return 0, f"relay: {rid} {slug}"


def _ceo_relay(ns, root) -> int:
    slug = ns.repo_slug
    if not fleet_repo_ok(root, slug):
        print(f"relay: {slug} not-a-repo")
        return 1
    text = _decision_text(sys.stdin.read().removesuffix("\n"))
    if ns.ask is not None:
        _require(RELAY_ASK_RE.match(ns.ask), "--ask must be 12 hex characters")
        scope = f"ask:{ns.ask}"
    elif ns.task is not None:
        _require(valid_task_id(ns.task), "invalid task id")
        scope = f"task:{ns.task}"
    else:
        scope = "repo"
    shown = f"Relay to director:{slug} ({scope}): {text}"
    rc, wake = _send_relay(root, slug, scope, ns.task, ns.ask, text, "ceo", shown)
    if wake:
        own_socket = os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET", "")
        print(f"{wake} {deliver_wake(Path(root) / slug, 'ceo', CEO_WAKE_EVENT, own_socket=own_socket)}")
    return rc


def _director_relay(ns) -> int:
    wake = None
    with _fenced_or_stale(ns) as rd:
        if rd is None:
            return 1
        if ns.to == ns.repo_slug:
            print(f"relay: {ns.to} own-repo")
            return 1
        root = Path(rd).parent
        if not fleet_repo_ok(root, ns.to):
            print(f"relay: {ns.to} not-a-repo")
            return 1
        text = _decision_text(sys.stdin.read().removesuffix("\n"))
        if ns.task is not None:
            _require(valid_task_id(ns.task), "invalid task id")
            scope = f"task:{ns.task}"
        else:
            scope = "repo"
        shown = f"Relay from director:{ns.repo_slug} to director:{ns.to} ({scope}): {text}"
        rc, wake = _send_relay(root, ns.to, scope, ns.task, None, text, f"director:{ns.repo_slug}", shown)
    if wake:
        own_socket = os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET", "")
        print(f"{wake} {deliver_wake(root / ns.to, 'ceo', CEO_WAKE_EVENT, own_socket=own_socket)}")
    return rc


def scope_full_digest(slug, mark, fence) -> str:
    blob = json.dumps({"fleet_scope": slug, "mark": mark, "fence": fence}, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(blob.encode("utf-8")).hexdigest()


def _ceo_scope(ns, root) -> int:
    """Owner-approved write of fleet-scope.json; the draft gate matches _ceo_relay."""
    slug = ns.repo_slug
    want = "out" if ns.out else "in"
    if not fleet_repo_ok(root, slug):
        print(f"scope: {slug} not-a-repo")
        return 1
    rd = Path(root) / slug
    lease, fence = owner_snapshot(rd, time.time())
    if repo_scope(rd, fence) == want:
        print(f"scope: {slug} already-{want}")
        return 0
    if want == "out":
        if lease == "live":
            print(f"scope: {slug} live-lease")
            return 1
        if fence == INVALID:
            print(f"scope: {slug} unreadable-lease")
            return 1
    mark_fence = None if want == "in" or fence == ABSENT else fence
    full = scope_full_digest(slug, want, mark_fence)
    digest = full[:8]
    import pr_post_guard as ppg
    sid = ppg.shim_session_id()
    if not sid:
        print("scope: no Claude session id (CLAUDE_CODE_SESSION_ID); drafts are per session", file=sys.stderr)
        return 1
    gate = ppg.gate_dir()
    if want == "out":
        shown = f"Mark repository {slug} out of scope in fleet-status (lease fence {'none' if mark_fence is None else mark_fence})"
    else:
        shown = f"Mark repository {slug} back in scope in fleet-status"
    import ceo_guard
    if not ceo_guard.spend_matching(ppg, gate, sid, digest, shown, full):
        ppg.register_draft(gate, sid, digest, [full], shown, time.time())
        print("\n".join(_relay_instructions(digest, shown, "the scope mark")))
        if ppg.draft_path(gate, sid, digest, "spent").exists():
            print(f"[WARNING] draft {digest} already ran once; read the target first: a duplicate is possible")
        print(f"scope: {slug} not-approved draft={digest}")
        return 3
    write_json_atomic(rd / FLEET_SCOPE_FILE, {"v": 1, "out": want == "out", "fence": mark_fence,
                                              "ts": now_iso(), "session": sid, "draft": digest})
    print(f"scope: {slug} {want}")
    return 0


def _ceo_slug(value):
    if not valid_repo_slug(value):
        raise argparse.ArgumentTypeError("invalid repo-slug")
    return value


def _ceo_main(argv) -> int:
    ap = argparse.ArgumentParser(allow_abbrev=False)
    sub = ap.add_subparsers(dest="cmd", required=True)
    fs = sub.add_parser("fleet-status", allow_abbrev=False)
    fs.add_argument("--json", action="store_true")
    cn = sub.add_parser("ceo-notice", allow_abbrev=False)
    group = cn.add_mutually_exclusive_group(required=True)
    group.add_argument("--repo-slug", type=_ceo_slug, default=None)
    group.add_argument("--all-live", action="store_true")
    cr = sub.add_parser("ceo-relay", allow_abbrev=False)
    cr.add_argument("--repo-slug", type=_ceo_slug, required=True)
    scope = cr.add_mutually_exclusive_group()
    scope.add_argument("--task", default=None)
    scope.add_argument("--ask", default=None)
    cs = sub.add_parser("ceo-scope", allow_abbrev=False)
    cs.add_argument("--repo-slug", type=_ceo_slug, required=True)
    flag = cs.add_mutually_exclusive_group(required=True)
    flag.add_argument("--out", action="store_true")
    flag.add_argument("--in", dest="inside", action="store_true")
    ns = ap.parse_args(argv)
    root = state_root()
    if ns.cmd == "ceo-relay":
        return _ceo_relay(ns, root)
    if ns.cmd == "ceo-scope":
        return _ceo_scope(ns, root)
    if ns.cmd == "fleet-status":
        report = fleet_report(root, time.time())
        print(json.dumps(report, separators=(",", ":")) if ns.json else fleet_text(report))
        return 0
    if ns.all_live:
        now = time.time()
        targets = [s for s in fleet_repo_slugs(root) if owner_lease(root / s, now) == "live"]
    else:
        targets = [ns.repo_slug]
    own_socket = os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET", "")
    sent = 0
    for slug in targets:
        if not fleet_repo_ok(root, slug):
            reason = "not-a-repo"
        else:
            reason = deliver_wake(root / slug, "ceo", CEO_WAKE_EVENT, own_socket=own_socket)
        sent += reason == "sent"
        print(f"notice: {slug} {reason}")
    print(f"notices: {sent}/{len(targets)}")
    return 0


def _main(argv=None) -> int:
    args = sys.argv[1:] if argv is None else list(argv)
    if args and args[0] in ("fleet-status", "ceo-notice", "ceo-relay", "ceo-scope"):
        return _ceo_main(args)

    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    def add(name, *args, fenced=False):
        p = sub.add_parser(name)
        p.add_argument("--repo-slug", required=True)
        p.add_argument("--repo-path", default=None)
        p.add_argument("--runtime", choices=("claude", "codex"), default=None)
        p.add_argument("--personal", action="store_true")
        if fenced:
            p.add_argument("--session", required=True)
            p.add_argument("--fence", type=int, required=True)
        for a in args:
            p.add_argument(a, required=True, **({"type": int} if a == "--fence" else {}))
        return p

    co = add("claim-owner", "--session", "--host")
    co.add_argument("--pid", type=int, required=True)   # was a positional-style required str
    co.add_argument("--stale-secs", type=int, default=None)  # test/override hook
    co.add_argument("--messaging-socket", default=None)
    co.add_argument("--thread-id", default=None)
    co.add_argument("--control-tier", choices=("launcher", "lead"), default="launcher")
    co.add_argument("--workspace-root", default=None)
    co.add_argument("--binding", default=None)
    ro = sub.add_parser("resume-owner")
    ro.add_argument("--repo-path", required=True)
    ro.add_argument("--session", required=True)
    ro.add_argument("--messaging-socket", required=True)
    ro.add_argument("--personal", action="store_true")
    ru = sub.add_parser("record-usage")
    ru.add_argument("--repo-path", required=True)
    ru.add_argument("--runtime", choices=("claude",), default="claude")
    ru.add_argument("--session", required=True)
    ru.add_argument("--workspace", required=True)
    ru.add_argument("--pane-id", required=True)
    ru.add_argument("--json", required=True)
    ru.add_argument("--personal", action="store_true")
    us = sub.add_parser("usage-status")
    us.add_argument("--repo-path", required=True)
    us.add_argument("--runtime", choices=("claude",), default="claude")
    us.add_argument("--session", required=True)
    us.add_argument("--workspace", default=None)
    us.add_argument("--pane-id", default=None)
    us.add_argument("--personal", action="store_true")
    cm = sub.add_parser("capture-message")
    cm.add_argument("--repo-path", required=True)
    cm.add_argument("--session", required=True)
    cm.add_argument("--source", choices=("chat", "answer"), required=True)
    cm.add_argument("--transcript", default="")
    cm.add_argument("--personal", action="store_true")
    mv = sub.add_parser("memory")
    mv.add_argument("view", choices=MEMORY_VIEWS)
    mv.add_argument("terms", nargs="*")
    mv.add_argument("--repo-path", default=None)
    mv.add_argument("--repo-slug", default=None)
    mv.add_argument("--personal", action="store_true")
    mv.add_argument("--all", action="store_true")
    mv.add_argument("--unacked", action="store_true")
    mv.add_argument("--task", default=None)
    mv.add_argument("--limit", type=int, default=memory.VIEW_LIMIT)
    dc = sub.add_parser("decisions")
    dc.add_argument("--repo-path", required=True)
    dc.add_argument("--personal", action="store_true")
    dc.add_argument("--no-carry", action="store_true")
    dc.add_argument("--all", action="store_true")
    dc.add_argument("--owner-only", action="store_true")
    ar = sub.add_parser("adopt-rollover")
    ar.add_argument("--repo-path", required=True)
    ar.add_argument("--session", required=True)
    ar.add_argument("--messaging-socket", required=True)
    ar.add_argument("--personal", action="store_true")
    wp = add("watch-pids")
    wp.add_argument("--messaging-socket", required=True)
    ib = add("issue-binding", "--task-id", fenced=True)
    ib.add_argument("--workspace-root", required=True)
    ib.add_argument("--expected-session", required=True)
    ib.add_argument("--lead-runtime", choices=("claude", "codex"), default="claude")
    ib.add_argument("--parent-task-id", default=None)
    sb = add("set-binding-status", fenced=True)
    sb.add_argument("--binding", required=True)
    sb.add_argument("--status", choices=("revoked", "completed"), required=True)
    ro = add("refresh-owner", "--session", "--fence")
    ro.add_argument("--messaging-socket", default=None)
    add("check-fence", "--session", "--fence")
    rv = add("rollover", fenced=True)
    rv.add_argument("--carry", default="")
    # Test seams only.
    rv.add_argument("--ack-secs", type=float, default=ROLLOVER_ACK_SECS, help=argparse.SUPPRESS)
    rv.add_argument("--poll-secs", type=float, default=ROLLOVER_POLL_SECS, help=argparse.SUPPRESS)
    wt = add("write-task", "--task-id", "--json", fenced=True)
    wt.add_argument("--binding", default=None)
    wt.add_argument("--present", action="store_true")
    # Launcher-scope only: no --binding, so _fenced_scoped never resolves a
    # lead subtree. A lead that needs a fresh start hands back to the director.
    add("reset-task", "--task-id", "--new-task-id", "--json", fenced=True)
    rsv = add("reserve-dispatch", "--task-id", "--launch-id", "--phase",
              "--workspace-id", "--pane-id", "--source-head-sha", fenced=True)
    # Required, unlike write-task's optional --binding: _fenced_scoped falls
    # through to LAUNCHER scope when it is absent, and a launcher-scope row
    # written here would bypass every herdr_dispatch validation.
    rsv.add_argument("--binding", required=True)
    for optional in ("--role", "--agent", "--model", "--effort"):
        rsv.add_argument(optional, default=None)
    # The FULL identity, not just --launch-id: launch_ids are not unique, so a
    # replayed enrichment keyed on one alone lands on whichever attempt is
    # current and mislabels it.
    enr = add("enrich-dispatch", "--task-id", "--launch-id", "--phase",
              "--workspace-id", "--pane-id", "--source-head-sha", "--json",
              fenced=True)
    enr.add_argument("--binding", required=True)
    rrp = add("reserve-reprompt", "--task-id", "--launch-id", "--phase",
              "--workspace-id", "--pane-id", "--source-head-sha",
              "--prompt-sha256", "--reservation-id", fenced=True)
    rrp.add_argument("--binding", required=True)
    rrp.add_argument("--expected-seq", type=int, required=True)
    erp = add("enrich-reprompt", "--task-id", "--launch-id", "--phase",
              "--workspace-id", "--pane-id", "--source-head-sha",
              "--reservation-id", "--status", fenced=True)
    erp.add_argument("--binding", required=True)
    erp.add_argument("--prompt-state", default=None)
    erp.add_argument("--seq", type=int, default=None)
    wi = add("write-index", "--workspace", "--json", fenced=True)
    wi.add_argument("--binding", default=None)
    add("write-capabilities", "--json", fenced=True)
    add("resolve-model", "--role", "--session")
    add("resolve-effort", "--role")
    add("routing-table", "--session")
    add("disable-model", "--model", fenced=True)
    ae = add("allow-edit", fenced=True)
    ae.add_argument("--minutes", type=int, required=True)
    ae.add_argument("--max-edits", type=int, default=3)
    ae.add_argument("--note", default="")
    mc = add("mech-caps")
    mc.add_argument("--max-turns", type=int, default=None)
    mc.add_argument("--max-budget-usd", type=float, default=None)
    add("mech-contract", "--task-id", "--worktree", "--base-sha")
    tc = add("think-caps")
    tc.add_argument("--max-turns", type=int, default=None)
    tc.add_argument("--max-budget-usd", type=float, default=None)
    rm = add("run-mech", "--task-id", "--workspace", "--agent", "--launch-id",
             "--model", "--worktree", "--base-sha", "--brief-file")
    rm.add_argument("--max-turns", type=int, required=True)
    rm.add_argument("--max-budget-usd", type=float, required=True)
    rm.add_argument("--timeout-secs", type=int, required=True)
    rm.add_argument("--effort", default=None)
    rt = add("run-think", "--think-id", "--kind", "--model", "--effort", "--cwd", fenced=True)
    rt.add_argument("--task-id", default=None)
    rt.add_argument("--max-turns", type=int, required=True)
    rt.add_argument("--max-budget-usd", type=float, required=True)
    rt.add_argument("--timeout-secs", type=int, required=True)
    rt.add_argument("--add-dir", action="append", default=[])
    rt.add_argument("--parent", default=None)
    add("classify-probe", "--model", "--json")
    cb = add("classify-banner", "--model", "--effort")
    cb.add_argument("--text-file", default=None)
    cb.add_argument("--text", default=None)
    cb.add_argument("--json", action="store_true")
    cb.add_argument("--after", default=None)
    cb.add_argument("--fresh-capture", action="store_true")
    ed = add(
        "emit-done",
        "--task-id",
        "--workspace",
        "--agent",
        "--phase",
        "--outcome",
        "--head-sha",
        "--base-sha",
    )
    ed.add_argument("--launch-id", default=None)
    ed.add_argument("--plan-artifacts", default=None)
    ed.add_argument("--reason", default=None)
    er = add(
        "emit-review",
        "--task-id",
        "--workspace",
        "--agent",
        "--reviewed-head-sha",
        "--outcome",
    )
    er.add_argument("--launch-id", default=None)
    for emitter in (ed, er):
        emitter.add_argument("--pane-id", default=None)
        emitter.add_argument("--source-head-sha", default=None)
        emitter.add_argument("--binding", default=None)
    er.add_argument("--findings-ref", default=None)
    er.add_argument("--blocking-count", type=int, default=0)
    er.add_argument("--reviewer-session", default=None)
    er.add_argument("--reviewed-base-sha", default=None)
    ee = add("emit-envelope", "--json", fenced=True)
    ee.add_argument("--binding", required=True)
    ie = add("integrate-envelope", fenced=True)
    ie.add_argument("--binding", required=True)
    ie.add_argument("--base-sha", default=None)
    ie.add_argument("--head-sha", default=None)
    ea = add("emit-artifacts", "--task-id", fenced=True)
    ea.add_argument("--binding", required=True)
    ea.add_argument("--file", action="append", default=[], required=True)
    tb = add("teardown-binding", fenced=True)
    tb.add_argument("--binding", required=True)
    tb.add_argument("--abandon", action="store_true")
    tb.add_argument("--no-artifacts", action="store_true")
    tb.add_argument("--descendants-terminated", action="store_true")
    tb.add_argument("--prune", action="store_true")
    rl = add("reconcile-leads", fenced=True)
    rl.add_argument("--apply", action="store_true")
    rl.add_argument("--stale-secs", type=int, default=900)
    rl.add_argument("--descendants-terminated", action="store_true")
    ck = add("checkin", "--session", "--fence")
    ck.add_argument("--messaging-socket", default=None)
    ck.add_argument("--agents-json", default=None)
    ck.add_argument("--workspaces-json", default=None)
    ck.add_argument("--all", action="store_true")
    add("close-outgoing", fenced=True)
    nx = add("next", "--session", "--fence")
    nx.add_argument("--messaging-socket", default=None)
    nx.add_argument("--agents-json", default=None)
    nx.add_argument("--workspaces-json", default=None)
    nx.add_argument("--all", action="store_true")
    st = add("status")
    st.add_argument("--archived", action="store_true")
    add("pending")
    add("review-deadlines")
    add("task-lead-status")
    add("deactivate-task-leads", fenced=True)
    add("activate-task-leads", fenced=True)
    add("should-dispatch-review", "--task-id", "--head-sha")
    add("confirm-completion", "--task-id", "--workspace", "--head-sha")
    add("confirm-review", "--task-id", "--workspace", "--head-sha")
    add("carry-review", "--task-id", fenced=True)
    add("accept-light", "--task-id", fenced=True)
    add("confirm-light", "--task-id", "--head-sha")
    dt = sub.add_parser("dev-tier")
    dt.add_argument("--worktree", required=True)
    dt.add_argument("--base-ref", required=True)
    dt.add_argument("--path", action="append", default=None)
    dt.add_argument("--designated", choices=("full",), default=None)
    cp = add("confirm-plan", "--task-id", "--workspace", "--head-sha")
    cp.add_argument("--payload-root", default=None)
    w = add("watch")
    w.add_argument("--interval", type=int, default=15)
    w.add_argument("--heartbeat-secs", type=int, default=None)
    w.add_argument("--debounce-secs", type=int, default=60)
    w.add_argument("--exit-on-signal", action="store_true")
    w.add_argument("--once", action="store_true")
    w.add_argument("--since-epoch", type=float, default=None)
    w.add_argument("--undelivered-only", action="store_true")
    w.add_argument("--grace-secs", type=int, default=None)
    w.add_argument("--messaging-socket", default=None)
    rb = add("render-brief", "--task-id", "--phase")
    for optional in ("--focus-file", "--findings", "--prior-handoff", "--owner-override"):
        rb.add_argument(optional, default=None)
    rb.add_argument("--artifact-class", choices=("advisory", "behavior"), default=None)
    rb.add_argument("--prd-cap", type=int, default=None)
    rb.add_argument("--tier", choices=("full", "delta"), default=None)
    rb.add_argument("--no-workflow", action="store_true")
    vc = add("verify-contract", "--task-id", "--worktree")
    vc.add_argument("--contract", default=None)
    vc.add_argument("--allow-unpinned", action="store_true")
    vc.add_argument("--validate-only", action="store_true")
    add("merge-authority")
    add("merge-ready", "--task-id", "--pr-json", "--repo-json")
    add("sync-main", "--branch")
    pt = add("present-task")
    pt.add_argument("--task-id", default=None)
    pt.add_argument("--all", action="store_true")
    pt.add_argument("--apply", action="store_true")
    pt.add_argument("--session", default=None)
    pt.add_argument("--fence", type=int, default=None)
    add("append-lessons", "--task-id", "--phase", "--source", fenced=True)
    nd = add("note-decision", fenced=True)
    nd.add_argument("--text", required=True)
    nd.add_argument("--source", choices=("owner", "director"), required=True)
    nd.add_argument("--message", action="append", default=[])
    scope_group = nd.add_mutually_exclusive_group(required=True)
    scope_group.add_argument("--task", default=None)
    scope_group.add_argument("--repo-wide", action="store_true")
    add("retire-decision", "--id", fenced=True)
    nr = add("note-request", "--text", fenced=True)
    nr.add_argument("--message", action="append", default=[])
    nr_scope = nr.add_mutually_exclusive_group(required=True)
    nr_scope.add_argument("--task", default=None)
    nr_scope.add_argument("--repo-wide", action="store_true")
    cr = add("close-request", "--id", fenced=True)
    cr.add_argument("--outcome", choices=memory.REQUEST_OUTCOMES, required=True)
    cr.add_argument("--note", default=None)
    am = add("ack-message", fenced=True)
    am.add_argument("--id", action="append", required=True)
    am.add_argument("--task", default=None)
    nl = add("note-link", "--url", "--title", fenced=True)
    nl.add_argument("--kind", choices=memory.LINK_KINDS, required=True)
    nl_scope = nl.add_mutually_exclusive_group(required=True)
    nl_scope.add_argument("--task", default=None)
    nl_scope.add_argument("--repo-wide", action="store_true")
    add("retire-link", "--id", fenced=True)
    add("restore-legacy-decisions", fenced=True)
    add("reimport-decisions", fenced=True)
    aw = add("away", fenced=True)
    aw_mode = aw.add_mutually_exclusive_group(required=True)
    aw_mode.add_argument("--on", action="store_true")
    aw_mode.add_argument("--off", action="store_true")
    qa = add("queue-ask", "--question", fenced=True)
    qa.add_argument("--option", action="append", default=[])
    qa.add_argument("--recommend", default=None)
    qa.add_argument("--action", default=None)
    qa_scope = qa.add_mutually_exclusive_group(required=True)
    qa_scope.add_argument("--task", default=None)
    qa_scope.add_argument("--repo-wide", action="store_true")
    add("answer-ask", "--id", "--text", fenced=True)
    add("take-relay", "--id", fenced=True)
    add("director-relay", "--to", fenced=True).add_argument("--task", default=None)
    add("drop-ask", "--id", fenced=True).add_argument("--reason", choices=[r for r in ASK_DROP_REASONS if r != "superseded"], required=True)
    sq = add("set-queue", fenced=True)
    sq.add_argument("--todo", action="append", default=[])
    ak = add("archive-task", "--task-id", fenced=True)
    ak.add_argument("--agents-json", default=None)
    ak.add_argument("--workspaces-json", default=None)
    ns = ap.parse_args(argv)

    if ns.cmd == "dev-tier":
        print(json.dumps(dev_tier(ns.worktree, ns.base_ref, paths=ns.path, designated=ns.designated),
                         sort_keys=True))
        return 0
    if ns.cmd == "resume-owner":
        return _resume_owner(ns)
    if ns.cmd == "adopt-rollover":
        return _adopt_rollover(ns)
    if ns.cmd == "record-usage":
        return _record_usage(ns)
    if ns.cmd == "usage-status":
        return _usage_status(ns)
    if ns.cmd == "decisions":
        return _decisions(ns)
    if ns.cmd == "capture-message":
        return _capture_message(ns)
    if ns.cmd == "memory":
        return _memory(ns)

    # Before select_payload: this verb answers "human" for a bad path or
    # slug instead of exiting 2, so the director never mistakes an error.
    if ns.cmd == "merge-authority":
        print(json.dumps(merge_authority(ns.repo_slug, ns.repo_path,
                                         ns.runtime or "claude", ns.personal),
                         sort_keys=True))
        return 0

    if ns.repo_path is not None or ns.runtime is not None or ns.personal:
        select_payload(ns)

    if ns.cmd == "watch-pids":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _sock, sock_pid, reason = validate_messaging_socket(ns.messaging_socket)
        _require(reason == "ok", f"invalid messaging socket ({reason})")
        pids, state = watch_state(sock_pid, ns.repo_slug)
        for pid in pids:
            print(pid)
        return 1 if state == "unknown" else 0

    if ns.cmd == "claim-owner":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        control_tier = ns.control_tier
        workspace_root = ns.workspace_root
        if control_tier == "lead":
            _require(workspace_root, "control-tier lead requires --workspace-root")
            # Absolute BEFORE realpath: canonicalizing a relative path would
            # silently bind the workspace to the invocation directory.
            _require(os.path.isabs(workspace_root), "workspace-root must be an absolute path")
            workspace_root = os.path.realpath(workspace_root)
            _require(os.path.isdir(workspace_root), "workspace-root must be an existing directory")
        else:
            _require(workspace_root is None, "workspace-root is only valid with --control-tier lead")
        if control_tier == "lead":
            _require(ns.binding, "control-tier lead requires --binding")
        else:
            _require(ns.binding is None, "--binding is only valid with --control-tier lead")
        kw = {} if ns.stale_secs is None else {"stale_secs": ns.stale_secs}
        try:
            context = repository_context(ns.repo_path or os.getcwd())
        except (OSError, ValueError, subprocess.SubprocessError):
            _require(ns.repo_path is None, "repo-path must resolve to a committed Git checkout")
            context = None
        expected_slug = None
        if context:
            try:
                remote = context_git(context["root"], "remote", "get-url", "origin")
            except subprocess.SubprocessError:
                remote = ""
            expected_slug = repo_slug(remote, context["common_dir"])
            _require(ns.repo_slug == expected_slug, "repo-slug does not match repository identity")
            if _PAYLOAD_SELECTION.get() is None:
                scope = account_scope(context["root"], ns.runtime or "claude", personal=ns.personal)
                _PAYLOAD_SELECTION.set({"context": context, "scope": scope})
        fence = claim_owner(repo_dir(ns.repo_slug), ns.session, ns.host, ns.pid,
                            messaging_socket=ns.messaging_socket, context=context, expected_slug=expected_slug, runtime=ns.runtime or "claude", thread_id=ns.thread_id, scope=(_PAYLOAD_SELECTION.get() or {}).get("scope"),
                            control_tier=control_tier, workspace_root=workspace_root, binding_id=ns.binding,
                            handover=env_handover() if control_tier == "launcher" else None, **kw)
        if fence is None:
            print("BUSY")
            return 1
        print(fence)
        return 0
    if ns.cmd == "check-fence":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        return (
            0 if check_fence(repo_dir(ns.repo_slug), ns.session, int(ns.fence)) else 1
        )
    if ns.cmd == "refresh-owner":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        return (
            0 if refresh_owner(repo_dir(ns.repo_slug), ns.session, int(ns.fence),
                               messaging_socket=ns.messaging_socket) else 1
        )
    if ns.cmd == "rollover":
        return _rollover(ns)
    if ns.cmd == "close-outgoing":
        return _close_outgoing(ns)
    if ns.cmd == "append-lessons":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(ns.phase in LESSON_PHASES, f"--phase must be one of {', '.join(LESSON_PHASES)}")
        _require(ns.source.strip() and not any(ch in ns.source for ch in "\n\r\x00"),
                 "--source must be one non-blank line")
        text = sys.stdin.buffer.read().decode("utf-8", "replace")
        rd = repo_dir(ns.repo_slug)
        with owner_transaction(rd) as tx:
            if not tx.check(ns.session, ns.fence):
                print("owner: stale-fence")
                return 1
            kept, appended, note = append_lessons(rd, ns.task_id, ns.phase, ns.source, text)
        print(json.dumps({"appended": appended, "lines": kept, "note": note}, sort_keys=True))
        return 0
    if ns.cmd == "note-decision":
        return _note_decision(ns)
    if ns.cmd == "retire-decision":
        return _retire_decision(ns)
    if ns.cmd in MEMORY_FENCED:
        return MEMORY_FENCED[ns.cmd](ns)
    if ns.cmd == "away":
        return _away(ns)
    if ns.cmd == "queue-ask":
        return _queue_ask(ns)
    if ns.cmd == "answer-ask":
        return _answer_ask(ns)
    if ns.cmd == "take-relay":
        return _take_relay(ns)
    if ns.cmd == "director-relay":
        return _director_relay(ns)
    if ns.cmd == "drop-ask":
        return _drop_ask(ns)
    if ns.cmd == "set-queue":
        return _set_queue(ns)
    if ns.cmd == "carry-review":
        return _carry_review(ns)
    if ns.cmd == "accept-light":
        return _accept_light(ns)
    if ns.cmd == "confirm-light":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        tf = repo_dir(ns.repo_slug) / "tasks" / f"{ns.task_id}.json"
        _require(contained(tf, state_root()), "escapes state root")
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError):
            sys.stderr.write("[X] no readable task record\n")
            return 1
        reason = confirm_light_reason(task, ns.head_sha)
        if reason is not None:
            sys.stderr.write(f"[X] {reason}\n")
            return 1
        return 0
    if ns.cmd == "write-task":
        _require(not (ns.present and ns.binding is not None),
                 "--present is launcher scope only; drop it with --binding")
        with _fenced_scoped(ns) as (rd, base):
            if ns.binding is not None:
                require_not_consumed(rd, ns.binding)
            _require(valid_task_id(ns.task_id), "invalid task-id")
            rec = _parse_payload(ns.json)
            # Persisting a non-dict (e.g. a bare `[]`) would later crash `status`
            # on `.get`; a task_id mismatch would mislabel the record under its file.
            _require(
                isinstance(rec, dict) and rec.get("task_id") == ns.task_id,
                "task json must be a JSON object whose task_id equals --task-id",
            )
            dest = base / "tasks" / f"{ns.task_id}.json"
            bound = ns.binding is not None
            # One snapshot of the existing record serves both the row rule and
            # the append-only check, which run together inside
            # resolve_task_workers, so the two cannot disagree.
            prior = read_prior_task(dest)
            # The record readers reject is never persisted: resolve and
            # validate the workers list before publishing, so an omitted key
            # inherits prior dispatch history rather than asserting none.
            rec["workers"] = resolve_task_workers(rec, prior, bound)
            if bound:
                _require(RETIRED_REVIEWS_KEY not in rec,
                         "retired_review_launch_ids is launcher-scope only")
            else:
                apply_retired_reviews(rec, prior, rec["workers"])
            apply_review_carry(rec, prior)
            apply_light_accept(rec, prior)
            apply_auto_repairs(rec, prior)
            apply_dev_tier(rec, prior)
            apply_iterate(rec, prior)
            apply_review_dispatch(rec, prior, rec["workers"])
            apply_workspace_keys(rec, prior)
            _require_record_within_reader_limit(rec)
            create_payload_dir(base / "tasks")
            write_json_atomic(dest, rec)
            if ns.present:
                # Same transaction, from the bytes on disk, so labels never regress.
                written = json.loads(read_payload_text(dest))
                result = apply_workspace_label(
                    written, task_label(written, task_ship_handoff(rd, ns.task_id, written)))
                if result["status"] == "unsupported":
                    sys.stderr.write(f"present: {result['reason']}\n")
            return 0
    if ns.cmd == "reset-task":
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(valid_task_id(ns.new_task_id), "invalid new-task-id")
        _require(ns.new_task_id != ns.task_id, "reset must open a fresh task id")
        rec = _parse_payload(ns.json)
        _require(
            isinstance(rec, dict) and rec.get("task_id") == ns.new_task_id,
            "reset json must be a JSON object whose task_id equals --new-task-id",
        )
        _require(rec.get("workers", []) == [],
                 "a reset opens with no dispatch history; append rows with write-task")
        _require(RETIRED_REVIEWS_KEY not in rec,
                 "a reset opens with no retired review launches")
        _require("reset_from" not in rec, "reset_from is set by the verb")
        _require("auto_repairs" not in rec, "auto_repairs is written only by write-task")
        _require(REVIEW_CARRY_KEY not in rec, "review_carry is written only by carry-review")
        _require(LIGHT_ACCEPT_KEY not in rec, "light_accept is written only by accept-light")
        _require(rec.get("dev_tier", "full") == "full", 'dev_tier may only be "full"')
        check_iterate(rec)
        apply_review_dispatch(rec, PRIOR_ABSENT, [])
        for key in (WORKSPACE_CLOSED_KEY, WORKSPACE_ROOT_PANE_KEY):
            _require(key not in rec, f"{key} is written only by close-idle and reopen")
        with _fenced_scoped(ns) as (rd, base):
            tasks = base / "tasks"
            _require(read_prior_task(tasks / f"{ns.task_id}.json") is not PRIOR_ABSENT,
                     "no task record to reset")
            _require(read_prior_task(tasks / f"{ns.new_task_id}.json") is PRIOR_ABSENT,
                     "reset target already exists")
            # A settlement file under the fresh id would match an empty
            # workers list vacuously through attempt_matches' legacy rule.
            for suffix in (".done.json", ".review.json"):
                try:
                    read_payload_text(tasks / f"{ns.new_task_id}{suffix}")
                except FileNotFoundError:
                    coordination.assert_transaction_current()
                    continue
                except (OSError, ValueError):
                    pass  # present but unreadable still counts as present
                _require(False, "reset target has settlement records")
            source = read_prior_task(tasks / f"{ns.task_id}.json")
            if isinstance(source, dict) and source.get("dev_tier") == "full":
                rec["dev_tier"] = "full"
            opened = {**rec, "workers": [], "reset_from": ns.task_id}
            _require_record_within_reader_limit(opened)
            create_payload_dir(tasks)
            write_json_atomic(tasks / f"{ns.new_task_id}.json", opened)
            return 0
    if ns.cmd == "reserve-dispatch":
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(valid_workspace_id(ns.workspace_id), "invalid workspace-id")
        _require(ns.phase in DESCENDANT_PHASES,
                 f"phase must be one of {'|'.join(DESCENDANT_PHASES)}")
        _require(ns.runtime is not None, "a reservation requires --runtime")
        _require(bool(SHA40_RE.fullmatch(ns.source_head_sha or "")),
                 "source-head-sha must be 40 hex characters")
        # Append-only means a bad pane id can never be removed, and the
        # <unreadable> sentinel it can produce is deliberately NOT overridden
        # by --descendants-terminated: one typo would leave the binding
        # tearable only by on-disk repair.
        _require(bool(SHELL_SAFE_RE.fullmatch(ns.pane_id or "")),
                 "pane-id must be shell-safe")
        _require(bool(SHELL_SAFE_RE.fullmatch(ns.launch_id or "")),
                 "launch-id must be shell-safe")
        with _fenced_scoped(ns) as (rd, base):
            require_not_consumed(rd, ns.binding)
            # Pin the task to the binding, as emit-envelope and emit-artifacts
            # do: outstanding_descendants scans every task file in the lead
            # subtree, so a row under a stray task id blocks teardown for a
            # task this binding does not own. This closes the path through
            # THIS verb only -- bound write-task is still unpinned, so the
            # shape stays reachable there (tracked with the other writer
            # residuals).
            rec_b = bindings.read_binding(rd, ns.binding)
            _require(rec_b is not None, "unknown dispatch binding")
            _require(ns.task_id == rec_b["task_id"],
                     "reservation task does not match the binding")
            dest = base / "tasks" / f"{ns.task_id}.json"
            prior = read_prior_task(dest)
            _require(prior is not PRIOR_ABSENT,
                     "no task record; write the task record before reserving")
            _require(prior is not PRIOR_CORRUPT and _valid_task_shape(prior),
                     "bound task record is malformed; reserve-dispatch "
                     "cannot repair it")
            # write-task validates this on the submitted payload; this verb
            # reads the record from disk, so it must check the record itself.
            _require(prior.get("task_id") == ns.task_id,
                     "task record task_id does not match --task-id")
            row = {
                "launch_id": ns.launch_id,
                "phase": ns.phase,
                "runtime": ns.runtime,
                "workspace_id": ns.workspace_id,
                "pane_id": ns.pane_id,
                "source_head_sha": ns.source_head_sha,
            }
            for name in ("role", "agent", "model", "effort"):
                value = getattr(ns, name)
                if value is not None:
                    row[name] = value
            _require(_native_worker_row(row),
                     "reservation is not a native dispatch row")
            if ns.phase == "review":
                # Pin the base the reviewer is dispatched against; bound
                # write-task keeps rows append-only, so the pin outlives a
                # later base_sha rewrite.
                pin = prior.get("base_sha")
                _require(isinstance(pin, str) and bool(SHA40_RE.fullmatch(pin)),
                         "a review reservation requires a 40-hex base_sha "
                         "on the task record")
                row["review_base_sha"] = pin
            workers = prior["workers"]
            identity = _attempt_tuple(row)
            if any(_attempt_tuple(worker) == identity for worker in workers):
                # Re-dispatching to an earlier head is legitimate -- a review
                # detour returns to a prior SHA. Only a SETTLED identity is
                # unsafe: outstanding_descendants empties only when the final
                # row is settled, so reserving one again would hide the live
                # pane it names.
                #
                # This covers the CURRENT row too, not just earlier ones. A
                # settled workers[-1] means the identity is being reused for a
                # new dispatch, not replayed -- treating that as an idempotent
                # retry would record nothing and blind teardown to the pane
                # the caller is about to start.
                try:
                    settle = json.loads(read_payload_text(
                        base / "tasks" / f"{ns.task_id}{_SETTLE_SUFFIX[ns.phase]}"
                    ))
                except FileNotFoundError:
                    # A vanished payload dir must not read as "unsettled",
                    # which would let the reservation through.
                    coordination.assert_transaction_current()
                    settle = None
                except (OSError, ValueError, RecursionError):
                    # RecursionError for the same reason read_prior_task
                    # catches it: deeply nested JSON must exit 2, not traceback.
                    _require(False, "settlement record is unreadable")
                _require(not _attempt_settled(row, settle),
                         "attempt identity is already settled; reserving it "
                         "again would hide a live pane from teardown")
                # Unsettled and already the current row: the crashed-lead
                # retry. Succeed writing nothing, so one pane is never
                # counted twice.
                if _attempt_tuple(workers[-1]) == identity:
                    return 0
            reserved = {**prior, "workers": [*workers, row]}
            _require_record_within_reader_limit(reserved)
            create_payload_dir(base / "tasks")
            write_json_atomic(dest, reserved)
            return 0
    if ns.cmd == "enrich-dispatch":
        _require(valid_task_id(ns.task_id), "invalid task-id")
        try:
            updates = json.loads(ns.json)
        except ValueError:
            updates = None
        _require(isinstance(updates, dict) and bool(updates),
                 "enrichment json must be a non-empty JSON object")
        # Identity preservation is structural: the identity keys are never in
        # the update, so every gate reading ATTEMPT_FIELDS observes an
        # unchanged value without any comparison having to be right.
        #
        # The cost: every OTHER field of a bound workers[-1] is mutable, so a
        # gate keying on one trusts the lead's own fence. The bound stop gate
        # and audit read role, account_id, pane_id and status (a lead that
        # mislabels its row loses only the nudge), and outstanding_descendants
        # reads reprompts, which only reserve-reprompt and enrich-reprompt
        # write. A new bound-path fact belongs in the identity tuple or a
        # settlement record, never here.
        _require("reprompts" not in updates, "an enrichment may not name reprompts")
        _require("review_base_sha" not in updates,
                 "an enrichment may not name review_base_sha")
        _require(not set(updates) & set(ATTEMPT_FIELDS),
                 "an enrichment may not name an attempt identity field")
        # Record-level keys belong to the task, not to one attempt. A row
        # carrying its own task_id/repo_slug/worktree makes scratch_policy's
        # _audit_target return None, which drops the audit entry silently
        # while leaving the permission decision unchanged.
        _require(not set(updates) & {"task_id", "repo_slug", "worktree"},
                 "an enrichment may not name a task record field")
        # Scalars only: a list or object here reaches readers that expect a
        # string (a non-ROLE_NAMES role already blinds the stop gate).
        _require(
            all(value is None or isinstance(value, (str, int, float, bool))
                for value in updates.values()),
            "enrichment values must be scalars",
        )
        with _fenced_scoped(ns) as (rd, base):
            require_not_consumed(rd, ns.binding)
            rec_b = bindings.read_binding(rd, ns.binding)
            _require(rec_b is not None, "unknown dispatch binding")
            _require(ns.task_id == rec_b["task_id"],
                     "enrichment task does not match the binding")
            dest = base / "tasks" / f"{ns.task_id}.json"
            prior = read_prior_task(dest)
            _require(prior is not PRIOR_ABSENT, "no task record to enrich")
            _require(prior is not PRIOR_CORRUPT and _valid_task_shape(prior),
                     "bound task record is malformed; enrich-dispatch "
                     "cannot repair it")
            _require(prior.get("task_id") == ns.task_id,
                     "task record task_id does not match --task-id")
            workers = prior["workers"]
            _require(bool(workers), "task record has no dispatch row to enrich")
            _require(
                _attempt_tuple(workers[-1]) == (
                    ns.launch_id, ns.phase, ns.runtime, ns.workspace_id,
                    ns.pane_id, ns.source_head_sha,
                ),
                "attempt identity is not the current attempt",
            )
            # Built from the record on disk, never from a caller's copy.
            updated = {**workers[-1], **updates}
            _require(_native_worker_row(updated),
                     "enrichment would produce a row its readers reject")
            enriched = {**prior, "workers": [*workers[:-1], updated]}
            _require_record_within_reader_limit(enriched)
            write_json_atomic(dest, enriched)
            return 0
    if ns.cmd in ("reserve-reprompt", "enrich-reprompt"):
        return _bound_reprompt_verb(ns)
    if ns.cmd == "write-index":
        with _fenced_scoped(ns) as (rd, base):
            if ns.binding is not None:
                require_not_consumed(rd, ns.binding)
            _require(valid_workspace_id(ns.workspace), "invalid workspace")
            try:
                rec = json.loads(ns.json)
            except ValueError:
                rec = None
            # Same guard as write-task: a non-dict index would read back as None
            # (read_index rejects it), silently orphaning the workspace's events.
            _require(isinstance(rec, dict), "index json must be a JSON object")
            create_payload_dir(base / "workspaces")
            write_json_atomic(base / "workspaces" / f"{ns.workspace}.json", rec)
            return 0
    if ns.cmd == "write-capabilities":
        with _fenced(ns) as rd:
            try:
                rec = json.loads(ns.json)
            except ValueError:
                rec = None
            _require(
                valid_capabilities(rec, ns.session),
                "capabilities json must be {v:1, session_id==--session, "
                "available:{fable,opus,sonnet,haiku all bool}}",
            )
            create_payload_dir(rd)
            write_json_atomic(rd / "capabilities.json", rec)
            return 0
    if ns.cmd == "issue-binding":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(
            ns.parent_task_id is None or valid_task_id(ns.parent_task_id),
            "invalid parent-task-id",
        )
        _require(
            isinstance(ns.expected_session, str) and bool(ns.expected_session),
            "expected-session must be nonempty",
        )
        ws = ns.workspace_root
        _require(os.path.isabs(ws), "workspace-root must be an absolute path")
        ws = os.path.realpath(ws)
        _require(os.path.isdir(ws), "workspace-root must be an existing directory")
        _require(
            coordination._valid_workspace_root(ws),
            "workspace-root must be below the filesystem root",
        )
        selection = _PAYLOAD_SELECTION.get()
        _require(
            selection is not None,
            "issue-binding requires repository context (--repo-path)",
        )
        _require(
            workspace_provenance_ok(ws, selection["context"]),
            "workspace-root must be a linked worktree of this repository, "
            "not the primary checkout",
        )
        rd = repo_dir(ns.repo_slug)
        with owner_transaction(rd, ns.session, ns.fence) as tx:
            _require(
                tx.current.get("control_tier", "launcher") == "launcher",
                "only a launcher owner issues bindings",
            )
            scope = (_PAYLOAD_SELECTION.get() or {}).get("scope") or {}
            rec = {
                "schema_version": 1,
                "binding_id": bindings.new_binding_id(),
                "parent": {
                    "tier": "launcher",
                    "task_id": ns.parent_task_id or ns.task_id,
                    "session_id": ns.session,
                },
                "tier": "lead",
                "task_id": ns.task_id,
                "repo_id": tx.bindings.get(tx.slug, {}).get("repo_id"),
                "repo_slug": ns.repo_slug,
                "workspace_root": ws,
                "account_id": tx.account_id,
                "account_kind": scope.get("kind") or "personal",
                "runtime": ns.lead_runtime,
                "expected_session_id": ns.expected_session,
                "created_fence": ns.fence,
                "status": "issued",
                "created_ts": now_iso(),
                "updated_ts": now_iso(),
            }
            _require(bindings.valid_binding(rec), "constructed binding is invalid")
            out = bindings.binding_path(rd, rec["binding_id"])
            _require(contained(out, state_root()), "escapes state root")
            create_payload_dir(out.parent)
            write_json_atomic(out, rec)
        print(rec["binding_id"])
        return 0
    if ns.cmd == "set-binding-status":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        rd = repo_dir(ns.repo_slug)
        with owner_transaction(rd, ns.session, ns.fence) as tx:
            _require(
                tx.current.get("control_tier", "launcher") == "launcher",
                "only a launcher owner transitions bindings",
            )
            rec = bindings.read_binding(rd, ns.binding)
            _require(rec is not None, "unknown dispatch binding")
            # completed is reachable only through the gated integrate-envelope
            # path (expected-base/head/approval checks); this generic verb
            # must not let a launcher shortcut those checks (herdr_bindings.
            # TRANSITIONS still allows claimed -> completed structurally,
            # integrate-envelope writes that transition directly under the
            # same launcher fence).
            _require(
                ns.status != "completed",
                "completed is reached only through integrate-envelope",
            )
            if rec["status"] == "claimed" or ns.status == "revoked":
                # A consumption record marks an integration in flight (or
                # one whose completed transition crashed). The freeze keys
                # on the consumption RECORD, never on the binding status:
                # status lives in a replayable per-binding file, so a
                # restored "issued" record must not open an issued ->
                # revoked path that strands the resumable integration. Any
                # transition out of claimed, or into the terminal revoked
                # state from any source status, is refused while a record
                # exists. Unreadable fails closed.
                try:
                    consumed = envelope.read_consumed(rd, ns.binding)
                except (ValueError, OSError):
                    consumed = "unreadable"
                _require(
                    consumed is None,
                    "binding has a consumption record; "
                    "resume integrate-envelope",
                )
            _require(
                bindings.can_transition(rec["status"], ns.status),
                f"illegal binding transition {rec['status']} -> {ns.status}",
            )
            write_json_atomic(
                bindings.binding_path(rd, ns.binding),
                dict(rec, status=ns.status, updated_ts=now_iso()),
            )
        return 0
    if ns.cmd == "resolve-model":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        rd = repo_dir(ns.repo_slug)
        available = read_capabilities(rd, ns.session)
        model, code = resolve_model(ns.role, available, read_config(rd))
        if code is not None:
            sys.stderr.write(
                {
                    3: "[X] capabilities map absent or stale; re-probe first\n",
                    4: "[X] no available model for role\n",
                    5: "[X] invalid role or config models override\n",
                }[code]
            )
            return code
        print(model)
        return 0
    if ns.cmd == "resolve-effort":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        level, code = role_effort(ns.role, read_config(repo_dir(ns.repo_slug)))
        if code is not None:
            sys.stderr.write("[X] invalid role or config effort block\n")
            return code
        print(level or "inherit")
        return 0
    if ns.cmd == "routing-table":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        rd = repo_dir(ns.repo_slug)
        cfg = read_config(rd)
        available = read_capabilities(rd, ns.session)
        table, code = routing_table(available, cfg)
        if code is not None:
            sys.stderr.write({3: "[X] capabilities map absent or stale; re-probe first\n",
                              5: "[X] invalid config models or effort block\n"}[code])
            return code
        print(json.dumps(table))
        return 0
    if ns.cmd == "disable-model":
        with _fenced(ns) as rd:
            _require(ns.model in CAP_MODELS, "model must be one of fable/opus/sonnet/haiku")
            available = read_capabilities(rd, ns.session)
            _require(available is not None, "capabilities map absent or stale")
            rec = {"v": 1, "session_id": ns.session, "available": dict(available)}
            rec["available"][ns.model] = False
            write_json_atomic(rd / "capabilities.json", rec)
            return 0
    if ns.cmd == "allow-edit":
        _require(ns.repo_path is not None, "allow-edit requires --repo-path")
        _require(1 <= ns.minutes <= ALLOW_EDIT_MAX_MINUTES,
                 f"--minutes must be an integer in 1..{ALLOW_EDIT_MAX_MINUTES}")
        _require(1 <= ns.max_edits <= ALLOW_EDIT_MAX_EDITS,
                 f"--max-edits must be an integer in 1..{ALLOW_EDIT_MAX_EDITS}")
        with _fenced(ns) as rd:
            rec = allow_edit_marker(ns.session, ns.fence, ns.minutes, ns.max_edits, ns.note)
            write_json_atomic(rd / ORCH_MARKER_FILE, rec)
            audit = {"v": 1, "ts": rec["ts"], "event": "allow-edit",
                     "marker_id": rec["marker_id"], "session_id": ns.session,
                     "fence": rec["fence"], "minutes": rec["minutes"],
                     "max_edits": rec["max_edits"], "expires": rec["expires"],
                     "note": rec["note"]}
            if not append_orch_edit(rd, audit):
                print("[WARNING] could not append to tasks/orch-edits.jsonl; the "
                      "edit guard cannot reserve budget until it is a writable regular file",
                      file=sys.stderr)
            print(f"expires {rec['expires']} marker {rec['marker_id']}")
            return 0
    if ns.cmd == "classify-probe":
        _require(ns.model in CAP_MODELS, "model must be one of fable/opus/sonnet/haiku")
        try:
            result = json.loads(ns.json)
        except ValueError:
            result = None
        print(classify_probe(result, ns.model))
        return 0
    if ns.cmd == "classify-banner":
        _require(ns.model in CAP_MODELS, "model must be one of fable/opus/sonnet/haiku")
        _require(ns.effort == "inherit" or ns.effort in EFFORT_LEVELS, "effort must be a level or inherit")
        _require((ns.text is None) != (ns.text_file is None), "pass exactly one of --text/--text-file")
        text = ns.text
        if ns.text_file is not None:
            try:
                text = Path(ns.text_file).read_text(errors="replace")
            except OSError:
                text = None
        _require(text is not None, "text-file not readable")
        parsed = parse_banner(text, after=ns.after) if ns.after is not None or ns.fresh_capture else None
        cls = classify_banner(parsed, ns.model, ns.effort)
        if ns.json:
            print(json.dumps({"class": cls, "model": (parsed or {}).get("model"),
                              "effort": (parsed or {}).get("effort")}))
        else:
            print(cls)
        return 0
    if ns.cmd in ("emit-done", "emit-review"):
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(valid_workspace_id(ns.workspace), "invalid workspace")
        if ns.runtime is not None and os.environ.get("HERDR_ENV") == "1":
            # Inside herdr the emitting pane must be the dispatched pane. The
            # caller-supplied --pane-id is matched against the task record
            # later; this ties it to the process that is running. Runs before
            # any directory is created, including when --pane-id is omitted
            # entirely: a native call with no pane id is never the dispatched
            # agent either, and must not reach create_payload_dir below.
            # Exit 3 is distinct from _require (2).
            if (os.environ.get("HERDR_PANE_ID") != ns.pane_id
                    or os.environ.get("HERDR_WORKSPACE_ID") != ns.workspace):
                sys.stderr.write("[X] not the designated agent\n")
                return 3
        for flag in ("head_sha", "base_sha", "reviewed_head_sha",
                     "reviewed_base_sha", "source_head_sha"):
            value = getattr(ns, flag, None)
            _require(value is None or bool(SHA40_RE.fullmatch(value)),
                     f"--{flag.replace('_', '-')} {_shown(value)} is not a full "
                     "40-character commit sha; pass the full value from git rev-parse HEAD")
        rd = repo_dir(ns.repo_slug)
        base = rd
        if getattr(ns, "binding", None) is not None:
            # A lead-scoped emit must be attempt-grounded: without the native
            # attempt fields there is no owner_transaction around publication,
            # and a revocation could race the write. The transactional
            # re-read below is the authoritative status check.
            _require(bindings.BINDING_ID_RE.fullmatch(ns.binding), "invalid binding id")
            _require(ns.runtime is not None,
                     "a binding-scoped emit requires the native attempt fields")
            base = rd / "leads" / ns.binding
        create_payload_dir(base / "tasks")
        if ns.cmd == "emit-done":
            done = {
                "v": 1,
                "task_id": ns.task_id,
                "workspace_id": ns.workspace,
                "agent": ns.agent,
                "phase": ns.phase,
                "outcome": ns.outcome,
                "head_sha": ns.head_sha,
                "base_sha": ns.base_sha,
                "ts": now_iso(),
            }
            if ns.plan_artifacts is not None:
                _require(ns.phase == "plan", "plan-artifacts requires phase plan")
                done["plan_artifacts"] = json.loads(ns.plan_artifacts)
            if ns.launch_id:
                done["launch_id"] = ns.launch_id
            if ns.reason is not None:
                _require(ns.reason in MECH_REASONS,
                         f"reason must be one of {'|'.join(MECH_REASONS)}")
                done["reason"] = ns.reason
            out = base / "tasks" / f"{ns.task_id}.done.json"
        else:
            done = {
                "v": 1,
                "task_id": ns.task_id,
                "workspace_id": ns.workspace,
                "agent": ns.agent,
                "phase": "review",
                "outcome": ns.outcome,
                "reviewed_head_sha": ns.reviewed_head_sha,
                "blocking_count": int(ns.blocking_count),
                "ts": now_iso(),
            }
            if ns.runtime is not None:
                # Review evidence must exist under the state root before a
                # native verdict lands. Inside herdr the file is mandatory;
                # outside (tests, operator repair) it stays optional, and
                # is_reviewed still refuses a native record without it.
                _require(
                    ns.findings_ref is not None or os.environ.get("HERDR_ENV") != "1",
                    "emit-review requires --findings-ref (absolute path under the "
                    "orchestration state root to a readable non-empty findings file)",
                )
                if ns.findings_ref is not None:
                    try:
                        evidence = findings_bytes(ns.findings_ref, state_root())
                    except ValueError as exc:
                        _require(False, f"findings-ref {exc}")
                    # Director-dispatched reviews only: lead reviews keep their own briefs.
                    if os.environ.get("HERDR_ENV") == "1" and getattr(ns, "binding", None) is None:
                        summary = findings_summary(evidence)
                        _require(summary is not None and summary["verdict"] == ns.outcome
                                 and summary["blocking"] == ns.blocking_count, FINDINGS_HEADER_HELP)
                    done["findings_sha256"] = hashlib.sha256(evidence).hexdigest()
            if ns.findings_ref:
                done["findings_ref"] = ns.findings_ref
            if getattr(ns, "binding", None) is not None:
                _require(
                    isinstance(ns.reviewer_session, str) and bool(ns.reviewer_session),
                    "a binding-scoped review emit requires --reviewer-session",
                )
            if ns.reviewer_session:
                done["reviewer_session_id"] = ns.reviewer_session
            # A distinct file so a review verdict never clobbers the impl
            # completion record -- the two coexist and are read independently.
            out = base / "tasks" / f"{ns.task_id}.review.json"
        if ns.launch_id:
            done["launch_id"] = ns.launch_id
        if ns.runtime is not None:
            _require(ns.launch_id and ns.pane_id and ns.source_head_sha,
                     "runtime attempt requires launch-id, pane-id, and source-head-sha")
            done.update(runtime=ns.runtime, pane_id=ns.pane_id, source_head_sha=ns.source_head_sha)
            done.update(
                emitter_pane_id=os.environ.get("HERDR_PANE_ID") or None,
                emitter_session_id=os.environ.get("CLAUDE_CODE_SESSION_ID") or None,
            )
        _require(contained(out, state_root()), "escapes state root")
        if ns.runtime is not None:
            with owner_transaction(rd) as tx:
                if getattr(ns, "binding", None) is not None:
                    require_not_consumed(rd, ns.binding)
                    rec_b = bindings.read_binding(rd, ns.binding)
                    _require(rec_b is not None, "unknown dispatch binding")
                    _require(rec_b["status"] == "claimed", "binding is not claimed")
                    lease = tx.lead_read(rec_b["workspace_root"])
                    _require(
                        lease is not None
                        and coordination._valid_lead_lease(lease)
                        and lease.get("binding_id") == ns.binding,
                        "workspace lease is missing, superseded, or a "
                        "legacy/no-generation record",
                    )
                    # The same registry-occupancy match lead_check enforces:
                    # the durable lead_ws entry must name this lease's
                    # binding at this exact fence and generation, or a
                    # replayed predecessor lease could publish stale worker
                    # records at the source.
                    ws_entry = tx.bindings.get(tx.slug, {}).get(
                        "lead_ws", {}
                    ).get(coordination.lead_lease_key(rec_b["workspace_root"]))
                    _require(
                        ws_entry is not None
                        and ws_entry["binding_id"] == lease["binding_id"]
                        and ws_entry["last_fence"] == lease["fence"]
                        and (lease.get("generation") is None
                             or ws_entry["generation"] == lease["generation"]),
                        "workspace occupancy does not corroborate the lease",
                    )
                try:
                    task = json.loads(read_payload_text(base / "tasks" / f"{ns.task_id}.json"))
                except (OSError, ValueError):
                    task = None
                if getattr(ns, "binding", None) is not None:
                    _require(has_native_attempt(task, done["phase"]),
                             "binding-scoped emit requires a recorded native attempt")
                    if ns.cmd == "emit-review":
                        # Dispatched-head pinning: a binding-scoped review verdict
                        # must name the currently dispatched review head, closing
                        # the intermediate-head dance (approved@H2 then approved@H
                        # while the task still dispatches H).
                        _require(isinstance(task, dict)
                                 and task.get("review_head_sha") == done["reviewed_head_sha"],
                                 "review emit must name the dispatched review head")
                        # Bind the approval to its base. The base on the task
                        # record is mutable state, not the reviewer's own
                        # observation -- a base rewritten while the reviewer is
                        # in flight would mislabel a genuine approval. The
                        # reviewer instead asserts the base it reviewed, and
                        # that assertion must equal the dispatched base at
                        # emit time, closing the window where a mid-review
                        # base rewrite could launder the approval onto a base
                        # the reviewer never saw.
                        _require(isinstance(task.get("base_sha"), str)
                                 and SHA40_RE.fullmatch(task["base_sha"]),
                                 "binding-scoped review emits require the dispatched "
                                 "base on the task record")
                        _require(isinstance(ns.reviewed_base_sha, str)
                                 and SHA40_RE.fullmatch(ns.reviewed_base_sha),
                                 "a binding-scoped review emit requires "
                                 "--reviewed-base-sha (the base the reviewer "
                                 "reviewed)")
                        review_rows = [
                            w for w in task.get("workers", [])
                            if isinstance(w, dict) and w.get("phase") == "review"
                        ]
                        row_pin = (review_rows[-1].get("review_base_sha")
                                   if review_rows else None)
                        _require(isinstance(row_pin, str)
                                 and bool(SHA40_RE.fullmatch(row_pin)),
                                 "the review row carries no pinned base")
                        _require(ns.reviewed_base_sha == row_pin,
                                 "reviewed base does not match the review "
                                 "row's pinned base")
                        _require(ns.reviewed_base_sha == task.get("base_sha"),
                                 "reviewed base does not match the dispatched base")
                        done["review_base_sha"] = ns.reviewed_base_sha
                _require(isinstance(task, dict) and attempt_matches(task, done, done["phase"], ns.workspace),
                         "result does not match the current dispatched attempt")
                # A ship gate closes its review attempt to new verdicts; readers keep it.
                _require(done["phase"] != "review"
                         or not any(isinstance(w, dict) and w.get("phase") == "ship"
                                    for w in (task.get("workers") or [])[-1:]),
                         "a ship gate has closed this review attempt")
                # Closes the overwrite-the-rejection path at one head: a binding-
                # scoped review verdict at a given reviewed_head_sha cannot be
                # replaced by a different outcome or a different reviewer session.
                # Identity authentication of the reviewer session is a recorded
                # follow-up. Identical re-emit stays allowed; a record at a
                # different head may be overwritten freely.
                if ns.cmd == "emit-review" and getattr(ns, "binding", None) is not None:
                    try:
                        prior = json.loads(read_payload_text(out))
                    except (OSError, ValueError):
                        prior = None
                    if isinstance(prior, dict) and prior.get("reviewed_head_sha") == done["reviewed_head_sha"] and (
                        prior.get("outcome") != done["outcome"]
                        or prior.get("reviewer_session_id") != done.get("reviewer_session_id")
                        or prior.get("blocking_count") != done.get("blocking_count")
                        or prior.get("findings_ref") != done.get("findings_ref")
                        or prior.get("findings_sha256") != done.get("findings_sha256")
                    ):
                        _require(False,
                                 "a same-revision review verdict cannot be replaced; "
                                 "re-dispatch the review at a new head")
                    # Per-head verdict journal: authoritative memory of every
                    # verdict emitted at each reviewed head across re-dispatches.
                    # The latest-record check above only remembers the last
                    # verdict; this scan remembers all of them, so a rejection at
                    # H cannot be laundered by dispatching H2 and returning to H.
                    # Republished atomically on every emit; teardown `--prune`
                    # deletes it only on a terminal binding.
                    entry = {
                        "reviewed_head_sha": done["reviewed_head_sha"],
                        "outcome": done["outcome"],
                        "reviewer_session_id": done.get("reviewer_session_id"),
                        "blocking_count": done.get("blocking_count"),
                        "findings_ref": done.get("findings_ref"),
                        "review_base_sha": done["review_base_sha"],
                        "ts": done["ts"],
                    }
                    gate_keys = ("outcome", "reviewer_session_id",
                                 "blocking_count", "findings_ref",
                                 "review_base_sha")
                    journal = base / "tasks" / f"{ns.task_id}.review-log.jsonl"
                    try:
                        raw_journal = read_payload_bytes(journal)
                    except FileNotFoundError:
                        raw_journal = b""
                    except (OSError, ValueError):
                        _require(False, "review journal is unreadable")
                    # Every entry is written whole with its newline, so a final
                    # segment without one is a torn append, never a whole entry:
                    # drop it and republish only the complete lines (spec D3).
                    complete, newline, _torn = raw_journal.rpartition(b"\n")
                    kept = complete + newline
                    try:
                        kept_text = kept.decode("utf-8")
                    except UnicodeDecodeError:
                        _require(False, "review journal is unreadable")
                    for line in kept_text.splitlines():
                        if not line.strip():
                            continue
                        try:
                            prior_entry = json.loads(line, object_pairs_hook=_no_dup_pairs)
                        except ValueError:
                            _require(False, "review journal is unreadable")
                        _require(_valid_review_journal_entry(prior_entry),
                                 "review journal is unreadable")
                        if (prior_entry.get("reviewed_head_sha")
                                == entry["reviewed_head_sha"]
                                and any(prior_entry.get(k) != entry[k]
                                        for k in gate_keys)):
                            _require(False,
                                     "a same-revision review verdict cannot be "
                                     "replaced; re-dispatch the review at a new head")
                    _require(_valid_review_journal_entry(entry),
                             "review emit does not form a valid journal entry")
                    write_bytes_atomic(
                        journal,
                        kept + (json.dumps(entry, separators=(",", ":")) + "\n").encode(),
                    )
                write_json_atomic(out, done)
        else:
            write_json_atomic(out, done)
        return 0
    if ns.cmd == "emit-envelope":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(bindings.BINDING_ID_RE.fullmatch(ns.binding), "invalid binding id")
        _require(len(ns.json.encode()) <= envelope.ENVELOPE_MAX_RAW,
                 "envelope json exceeds the raw size bound")
        try:
            supplied = json.loads(ns.json, object_pairs_hook=_no_dup_pairs)
        except ValueError:
            supplied = None
        _require(
            isinstance(supplied, dict)
            and set(supplied) == {"task_id", "attempt", "sequence", "summary"},
            "envelope json must supply exactly task_id, attempt, sequence, summary",
        )
        rd = repo_dir(ns.repo_slug)
        with owner_transaction(rd) as tx:
            require_not_consumed(rd, ns.binding)
            rec_b = bindings.read_binding(rd, ns.binding)
            _require(rec_b is not None, "unknown dispatch binding")
            _require(rec_b["status"] == "claimed", "binding is not claimed")
            # lead_check covers session, fence, account_id, and pins the fence
            # to this binding generation (herdr_coordination.py:738-755); the
            # raw lease read stays only to feed the independence comparison.
            _require(
                tx.lead_check(ns.session, ns.fence, rec_b["workspace_root"], ns.binding),
                "emitter is not the live lease holder for this binding",
            )
            try:
                lease = tx.lead_read(rec_b["workspace_root"])
            except ValueError:
                _require(False, "workspace lease is unreadable")
            rec = {
                "schema_version": 1,
                "binding_id": ns.binding,
                "task_id": supplied["task_id"],
                "attempt": supplied["attempt"],
                "fence": ns.fence,
                "sequence": supplied["sequence"],
                "ts": now_iso(),
                "summary": supplied["summary"],
            }
            _require(envelope.valid_envelope(rec),
                     "invalid or oversized return envelope (REJECTED, not stripped)")
            _require(rec["task_id"] == rec_b["task_id"],
                     "envelope task does not match the binding")
            base = rd / "leads" / ns.binding
            try:
                task_raw = read_payload_text(base / "tasks" / f"{rec['task_id']}.json")
                task_present = True
            except FileNotFoundError:
                task_raw = None
                task_present = False
            except OSError:
                _require(False, "task record is unreadable")
            if task_present:
                try:
                    task = json.loads(task_raw)
                except ValueError:
                    _require(False, "task record is unreadable")
            else:
                task = None
            # "Nothing dispatched" and "a dispatched attempt grounds this
            # envelope" both need the task record to actually be shaped like
            # a task: a file holding JSON null, a non-dict, a non-list
            # workers, or a worker row missing phase all fail closed here
            # rather than being read via latest_native_attempt/has_attempt_rows.
            _require(not task_present or _valid_task_shape(task),
                     "task record is malformed")
            # A null attempt (schema guarantees outcome != pr_ready) is a
            # terminal handback before any dispatched implement attempt: the
            # lease, binding, and sequence checks still run, but there is no
            # native attempt to ground against.
            if rec["attempt"] is not None:
                impl = latest_native_attempt(task, "implement")
                _require(impl is not None,
                         "envelope requires a recorded native implement attempt")
                att = rec["attempt"]
                _require(all(att[key] == impl[key] for key in ATTEMPT_FIELDS),
                         "envelope attempt does not match the dispatched attempt")
            else:
                _require(not has_attempt_rows(task, "implement"),
                         "a null-attempt envelope is only for tasks with no dispatched implement attempt")
            if rec["summary"]["outcome"] == "pr_ready":
                pr = rec["summary"]["pr"]
                ap = pr["approval"]
                _require(pr["repo_id"] == rec_b["repo_id"],
                         "envelope PR repository does not match the binding")
                _require(rec["summary"]["expected_base_sha"] == task.get("base_sha"),
                         "expected base does not match the dispatched base")
                review_att = latest_native_attempt(task, "review")
                _require(review_att is not None,
                         "pr_ready requires a recorded native review attempt")
                _require(review_att["pane_id"] != impl["pane_id"],
                         "review attempt must not run in the implement pane")
                try:
                    review = json.loads(read_payload_text(base / "tasks" / f"{rec['task_id']}.review.json"))
                except (OSError, ValueError):
                    review = None
                _require(isinstance(review, dict)
                         and is_reviewed(task, review, pr["head_sha"],
                                         review.get("workspace_id")),
                         "pr_ready requires a non-stale recorded approval")
                _require(review.get("reviewer_session_id") == ap["reviewer_session_id"]
                         and review.get("runtime") == ap["reviewer_runtime"],
                         "approval identity does not match the review record")
                _require(review.get("review_base_sha") == rec["summary"]["expected_base_sha"],
                         "approval does not cover the expected base")
                _require(ap["reviewer_session_id"] not in (
                             lease.get("session_id") if lease else None,
                             rec_b["expected_session_id"],
                             rec_b["parent"]["session_id"]),
                         "reviewer is not independent of the lead or launcher")
            prior = envelope.read_envelope(rd, ns.binding)
            _require(prior is None or rec["sequence"] > prior["sequence"],
                     "duplicate or stale envelope sequence")
            out = envelope.envelope_path(rd, ns.binding)
            _require(contained(out, state_root()), "escapes state root")
            create_payload_dir(out.parent)
            write_json_atomic(out, rec)
        return 0

    if ns.cmd == "emit-artifacts":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(bindings.BINDING_ID_RE.fullmatch(ns.binding), "invalid binding id")
        _require(0 < len(ns.file) <= envelope.ARTIFACTS_MAX_ENTRIES,
                 "between 1 and 32 --file arguments required")
        names = [os.path.basename(p) for p in ns.file]
        _require(len(set(names)) == len(names), "duplicate artifact name")
        rd = repo_dir(ns.repo_slug)
        with owner_transaction(rd) as tx:
            require_not_consumed(rd, ns.binding)
            rec_b = bindings.read_binding(rd, ns.binding)
            _require(rec_b is not None, "unknown dispatch binding")
            _require(rec_b["status"] == "claimed", "binding is not claimed")
            _require(
                tx.lead_check(ns.session, ns.fence, rec_b["workspace_root"], ns.binding),
                "emitter is not the live lease holder for this binding",
            )
            _require(ns.task_id == rec_b["task_id"],
                     "manifest task does not match the binding")
            store = envelope.artifact_store(rd, ns.binding)
            _require(contained(store, state_root()), "escapes state root")
            create_payload_dir(store)
            # STAGE 1 -- read and validate EVERY source before touching the
            # store: a failure on the third source must not have already
            # replaced the first artifact's previously preserved bytes.
            staged = []
            total = 0
            for src, name in zip(ns.file, names):
                _require(os.path.isabs(src), "artifact source must be absolute")
                try:
                    # Component-wise no-follow (a symlinked PARENT must not
                    # redirect which bytes get preserved), O_NONBLOCK so a
                    # FIFO source cannot block open() while we hold the
                    # global owner lock; the regular-file check runs on the
                    # fd before any read.
                    fd = envelope._open_nofollow(src)
                except (OSError, ValueError):
                    _require(False, "artifact source is unreadable")
                try:
                    st = os.fstat(fd)
                    _require(stat.S_ISREG(st.st_mode),
                             "artifact source must be a regular file")
                    _require(st.st_size <= envelope.ARTIFACT_MAX_FILE_BYTES,
                             "artifact source exceeds the per-file bound")
                    try:
                        data = _read_fd_capped(
                            fd, envelope.ARTIFACT_MAX_FILE_BYTES
                        )
                    except ValueError:
                        _require(False,
                                 "artifact source exceeds the per-file bound")
                finally:
                    os.close(fd)
                _require(len(data) <= envelope.ARTIFACT_MAX_FILE_BYTES,
                         "artifact source exceeds the per-file bound")
                total += len(data)
                _require(total <= envelope.ARTIFACTS_MAX_TOTAL_BYTES,
                         "artifacts exceed the total size bound")
                staged.append((name, data))
            rec = {
                "schema_version": 1,
                "binding_id": ns.binding,
                "task_id": ns.task_id,
                "artifacts": [{
                    "name": name,
                    "sha256": hashlib.sha256(data).hexdigest(),
                    "bytes": len(data),
                } for name, data in staged],
                "ts": now_iso(),
            }
            _require(envelope.valid_artifacts(rec), "invalid artifacts manifest")
            serialized = (
                json.dumps(rec, sort_keys=True, separators=(",", ":")) + "\n"
            ).encode()
            _require(len(serialized) <= envelope.ARTIFACTS_MAX_RAW,
                     "artifacts manifest exceeds the size bound")
            out = envelope.artifacts_path(rd, ns.binding)
            _require(contained(out, state_root()), "escapes state root")
            # STAGE 2 -- write every file under its digest-prefixed
            # (versioned) store name, descriptor-relative to ONE held
            # no-follow store handle: swapping artifacts/ for a symlink
            # mid-staging cannot redirect a single create/replace/unlink,
            # and a name from the prior manifest is never overwritten in
            # place (its bytes survive any interruption). Temp names are
            # exclusive and unpredictable (O_EXCL + O_NOFOLLOW: a planted
            # symlink at a guessable temp path must fail, never truncate
            # its target) and are unlinked on any failure.
            with coordination.payload_parent(store / ".anchor") as (sfd, _):
                for (name, data), art in zip(staged, rec["artifacts"]):
                    final = artifact_blob_name(art["sha256"])
                    tmp = f".tmp-{secrets.token_hex(8)}"
                    tfd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                                  | getattr(os, "O_NOFOLLOW", 0), 0o600,
                                  dir_fd=sfd)
                    try:
                        try:
                            _write_fd_all(tfd, data)
                            os.fsync(tfd)
                        finally:
                            os.close(tfd)
                        os.replace(tmp, final, src_dir_fd=sfd, dst_dir_fd=sfd)
                    except BaseException:
                        with contextlib.suppress(OSError):
                            os.unlink(tmp, dir_fd=sfd)
                        raise
                # STAGE 3 -- durability order: every blob's bytes are
                # fsynced above; fsync the store DIRECTORY so its entries
                # are durable BEFORE the manifest that names them, publish
                # the manifest, THEN drop store files it does not reference
                # (a crash before the publish leaves the prior manifest
                # pointing at its own still-intact bytes plus new files it
                # does not reference; stray temps sweep here too), and
                # fsync the directory again so the sweep's unlinks are
                # durable. Never sweep before the new manifest is durable.
                os.fsync(sfd)
                write_json_atomic(out, rec)
                keep = {artifact_blob_name(a["sha256"]) for a in rec["artifacts"]}
                for existing in os.listdir(sfd):
                    if existing not in keep:
                        with contextlib.suppress(FileNotFoundError):
                            os.unlink(existing, dir_fd=sfd)
                os.fsync(sfd)
        return 0

    if ns.cmd == "teardown-binding":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(bindings.BINDING_ID_RE.fullmatch(ns.binding), "invalid binding id")
        rd = repo_dir(ns.repo_slug)
        with owner_transaction(rd, ns.session, ns.fence) as tx:
            _require(tx.current.get("control_tier", "launcher") == "launcher",
                     "only a launcher owner tears down a binding")
            # 1. unknown binding refuses outright.
            rec_b = bindings.read_binding(rd, ns.binding)
            _require(rec_b is not None, "unknown dispatch binding")
            status = rec_b["status"]

            # 2. mode/transition routing (read-only; the actual transition
            # happens at step 9, after every validation below has passed).
            will_revoke = False
            mode = None
            if status == "issued":
                mode = "abandon"
                will_revoke = True
            elif status == "claimed":
                _require(
                    ns.abandon,
                    "a claimed binding tears down only with --abandon (integrate first)",
                )
                mode = "abandon"
                will_revoke = True
            elif status == "completed":
                mode = "complete"
            # else "revoked": mode resolved below, from a prior manifest if any.

            # A consumption record marks an integration in flight (or one
            # whose binding transition crashed): revoking now would strand
            # the resumable integrate-envelope. Finish it instead.
            try:
                consumed_rec = envelope.read_consumed(rd, ns.binding)
            except ValueError:
                _require(False, "consumption record is unreadable")
            _require(
                not (will_revoke and consumed_rec is not None),
                "binding has a consumption record; resume integrate-envelope "
                "instead of --abandon",
            )
            # The consumption freeze extends past will_revoke: a binding
            # ALREADY revoked while holding a consumption record is a
            # bypassed or crashed revocation, and releasing+pruning it
            # would launder the frozen evidence away. revoked is terminal
            # (no verb transitions out of it), so the only exit is
            # out-of-band manual repair that restores the claimed record
            # before integrate-envelope can resume.
            _require(
                not (status == "revoked" and consumed_rec is not None),
                "revoked binding holds a consumption record; "
                "explicit recovery required",
            )

            # 3. read manifest inputs -- no mutation past this point until
            # step 7. A validation failure here must not free the workspace.
            try:
                prior = envelope.read_teardown(rd, ns.binding)
            except ValueError:
                _require(False, "teardown manifest is unreadable")
            if mode is None:
                mode = prior["mode"] if prior is not None else "abandon"
            try:
                env = envelope.read_envelope(rd, ns.binding)
            except ValueError:
                _require(False, "return envelope is unreadable")
            env_digest = envelope.envelope_digest(env) if env is not None else None
            # A consumption record pins the envelope evidence, checked
            # BEFORE any release, manifest write, or prune: surviving
            # envelope bytes must BE the consumed ones (sequence and
            # digest), and when the envelope is gone the consumed digest
            # is authoritative for the manifest -- a conflicting
            # prior-manifest digest then refuses through the merge check
            # below.
            if consumed_rec is not None and env is not None:
                _require(
                    env["sequence"] == consumed_rec["sequence"]
                    and env_digest == consumed_rec["envelope_sha256"],
                    "surviving envelope does not match the consumption record",
                )
            if consumed_rec is not None and env is None:
                env_digest = consumed_rec["envelope_sha256"]
            try:
                artifacts_manifest = envelope.read_artifacts(rd, ns.binding)
            except ValueError:
                _require(False, "artifacts manifest is unreadable")

            journal = {}
            base = rd / "leads" / ns.binding
            for jf in payload_files(base / "tasks", "*.review-log.jsonl"):
                tid = jf.name[: -len(".review-log.jsonl")]
                try:
                    journal[tid] = hashlib.sha256(read_payload_bytes(jf)).hexdigest()
                except OSError:
                    _require(False, "review journal is unreadable")

            # Digest merge -- a re-run after --prune must not overwrite
            # retained audit digests with None/{}. Conflicts are checked
            # against the LIVE values before the fallback/merge below.
            if prior is not None:
                _require(
                    env_digest is None or prior["envelope_sha256"] is None
                    or env_digest == prior["envelope_sha256"],
                    "surviving content conflicts with the recorded teardown digest",
                )
                for tid, digest in journal.items():
                    prior_digest = prior["journal_sha256"].get(tid)
                    _require(
                        prior_digest is None or prior_digest == digest,
                        "surviving content conflicts with the recorded teardown digest",
                    )
                env_digest = env_digest or prior["envelope_sha256"]
                journal = {**prior["journal_sha256"], **journal}

            # Audit fields derive only from evidence belonging to THIS
            # binding: the entry's append-only release ledger and its own
            # occupancy (the ledger survives successor claims, so a retry
            # never adopts the successor's occupancy as ns.binding's). This
            # pre-release value feeds the size gate below; the FINAL record
            # recomputes it post-release (step 8).
            entry_before = tx.bindings.get(tx.slug, {}).get("lead_ws", {}).get(
                coordination.lead_lease_key(rec_b["workspace_root"])
            )
            generation = _binding_generation(entry_before, ns.binding)
            if generation is None and prior is not None:
                generation = prior["generation"]

            out = envelope.teardown_path(rd, ns.binding)
            prospective = {
                "schema_version": 1,
                "binding_id": ns.binding,
                "mode": mode,
                "envelope_sha256": env_digest,
                "journal_sha256": journal,
                "artifacts_present": artifacts_manifest is not None
                                     or bool(prior and prior["artifacts_present"]),
                "lease_released": False,
                "generation": generation,
                "ts": now_iso(),
            }
            _require(envelope.valid_teardown(prospective), "invalid teardown manifest")
            # Publish only what the bounded reader accepts, checked BEFORE
            # any release or prune: a manifest the retry cannot re-read
            # must never be the last copy of pruned audit digests.
            # (lease_released may flip to true in the final record; "false"
            # here is the longer spelling, so this size is the upper bound.
            # The final record is size-checked again before its write.)
            serialized = (
                json.dumps(prospective, sort_keys=True, separators=(",", ":")) + "\n"
            ).encode()
            _require(len(serialized) <= envelope.TEARDOWN_MAX_RAW,
                     "teardown manifest exceeds the size bound")
            _require(contained(out, state_root()), "escapes state root")

            # 4. artifact gate: verified bytes, never a caller assertion.
            if mode == "complete" and not ns.no_artifacts:
                _require(
                    artifacts_manifest is not None,
                    "no artifacts manifest; run emit-artifacts or pass --no-artifacts",
                )
                store = envelope.artifact_store(rd, ns.binding)
                for art in artifacts_manifest["artifacts"]:
                    path = store / artifact_blob_name(art["sha256"])
                    ok = False
                    data = b""
                    try:
                        with coordination.payload_parent(path) as (parent, name):
                            fd = os.open(
                                name,
                                os.O_RDONLY | os.O_NONBLOCK
                                | getattr(os, "O_NOFOLLOW", 0),
                                dir_fd=parent,
                            )
                            try:
                                st = os.fstat(fd)
                                ok = (
                                    stat.S_ISREG(st.st_mode)
                                    and st.st_size <= envelope.ARTIFACT_MAX_FILE_BYTES
                                )
                                if ok:
                                    chunks = []
                                    total = 0
                                    while True:
                                        chunk = os.read(fd, 65536)
                                        if not chunk:
                                            break
                                        total += len(chunk)
                                        if total > envelope.ARTIFACT_MAX_FILE_BYTES:
                                            ok = False
                                            break
                                        chunks.append(chunk)
                                    data = b"".join(chunks)
                            finally:
                                os.close(fd)
                    except (OSError, ValueError):
                        ok = False
                    _require(
                        ok
                        and len(data) == art["bytes"]
                        and hashlib.sha256(data).hexdigest() == art["sha256"],
                        f"recorded artifact {art['name']} is missing or "
                        "does not match its digest",
                    )

            # 5. descendants gate. The "<unreadable>" sentinel is not a
            # pane: --descendants-terminated asserts the operator terminated
            # PANES, not that unreadable dispatch records may be ignored.
            desc = outstanding_descendants(rd, ns.binding)
            _require("<unreadable>" not in desc,
                     "descendant records are unreadable; repair before teardown")
            _require(
                not desc or ns.descendants_terminated,
                "outstanding descendants " + ",".join(desc)
                + "; terminate panes then pass --descendants-terminated",
            )

            # 6. lease classification -- still read-only.
            try:
                lease = tx.lead_read(rec_b["workspace_root"])
                lease_corrupt = False
            except ValueError:
                lease = None
                lease_corrupt = True
            if lease is not None and not coordination._valid_lead_lease(lease):
                lease_corrupt = True
            entry = tx.bindings.get(tx.slug, {}).get("lead_ws", {}).get(
                coordination.lead_lease_key(rec_b["workspace_root"])
            )
            lease_valid = lease is not None and not lease_corrupt

            if (lease_valid and lease["binding_id"] != ns.binding) or (
                entry is not None and entry["binding_id"] not in (None, ns.binding)
            ):
                # A successor occupies this workspace: never touch it.
                release_action = None
            elif entry is not None and entry["binding_id"] is None and lease is None:
                # Already released.
                release_action = None
            elif (lease_valid and lease["binding_id"] == ns.binding) or (
                lease is None and not lease_corrupt
                and entry is not None and entry["binding_id"] == ns.binding
            ):
                release_action = "normal"
            elif lease_corrupt:
                _require(ns.abandon, "corrupt lease requires --abandon")
                release_action = "force"
            else:
                # Never claimed at all: nothing to release.
                release_action = None

            # 7. release. Attribution is the entry's append-only ledger,
            # written by lead_release in the SAME atomic registry write that
            # clears the occupancy -- there is no separate intent record and
            # no ordering to get wrong. A failed release leaves the
            # occupancy (and its evidence) intact for a clean retry; on an
            # already-released entry the call only removes a leftover or
            # replayed lease file and mutates nothing.
            if release_action == "normal":
                try:
                    tx.lead_release(
                        rec_b["workspace_root"], expected_binding=ns.binding
                    )
                except ValueError as exc:
                    # e.g. a legacy lease with no recorded generation: a
                    # clean refusal, never a traceback.
                    _require(False, f"cannot release lease: {exc}")
            elif release_action == "force":
                try:
                    tx.lead_release(
                        rec_b["workspace_root"], expected_binding=ns.binding,
                        force=True,
                    )
                except ValueError as exc:
                    # e.g. a corrupt lease with no registry entry behind it:
                    # a clean refusal, never a traceback.
                    _require(False, f"cannot release corrupt lease: {exc}")
            # 8. manifest write, from POST-release registry state.
            # lease_released is LEDGER-ONLY: true iff the post-release
            # registry ledger attributes a generation to ns.binding. Never
            # lead_release's return value or a bare file removal (replay
            # cleanup removes a file yet proves nothing for ns.binding),
            # and never a prior manifest's boolean -- a forged or stale
            # manifest must not vouch for a release the durable ledger
            # does not show. The prior manifest keeps only its generation
            # recovery role, ledger-first. The generation is recomputed
            # after the release so a release this run performed is
            # reflected, and the final record is re-validated and
            # re-checked against the size bound before it is written.
            entry_after = tx.bindings[tx.slug].get("lead_ws", {}).get(
                coordination.lead_lease_key(rec_b["workspace_root"])
            )
            lease_released = (
                ns.binding in (entry_after or {}).get("releases", {}).values()
            )
            final_generation = _binding_generation(entry_after, ns.binding)
            if final_generation is None and prior is not None:
                final_generation = prior["generation"]
            rec_t = {
                "schema_version": 1,
                "binding_id": ns.binding,
                "mode": mode,
                "envelope_sha256": env_digest,
                "journal_sha256": journal,
                "artifacts_present": artifacts_manifest is not None
                                     or bool(prior and prior["artifacts_present"]),
                "lease_released": lease_released,
                "generation": final_generation,
                "ts": now_iso(),
            }
            _require(envelope.valid_teardown(rec_t), "invalid teardown manifest")
            serialized = (
                json.dumps(rec_t, sort_keys=True, separators=(",", ":")) + "\n"
            ).encode()
            _require(len(serialized) <= envelope.TEARDOWN_MAX_RAW,
                     "teardown manifest exceeds the size bound")
            write_json_atomic(out, rec_t)

            # 9. binding transition for issued/claimed.
            if will_revoke:
                write_json_atomic(
                    bindings.binding_path(rd, ns.binding),
                    dict(rec_b, status="revoked", updated_ts=now_iso()),
                )

            # 10. --prune, last: the binding is terminal in every path here.
            # Unlinks are descriptor-relative through a no-follow parent so a
            # directory swapped for a symlink cannot redirect the removal.
            if ns.prune:
                try:
                    with coordination.payload_parent(
                        envelope.envelope_path(rd, ns.binding)
                    ) as (parent, name):
                        os.unlink(name, dir_fd=parent)
                except FileNotFoundError:
                    pass
                for jf in payload_files(base / "tasks", "*.review-log.jsonl"):
                    try:
                        with coordination.payload_parent(jf) as (parent, name):
                            os.unlink(name, dir_fd=parent)
                    except FileNotFoundError:
                        pass
        print(json.dumps({
            "binding_id": ns.binding,
            "mode": mode,
            "lease_released": rec_t["lease_released"],
            "pruned": bool(ns.prune),
        }, separators=(",", ":")))
        return 0

    if ns.cmd == "reconcile-leads":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        # A negative threshold would misclassify every lease; refuse before
        # the owner transaction opens, so nothing is touched.
        _require(ns.stale_secs >= 0, "--stale-secs must be non-negative")
        rd = repo_dir(ns.repo_slug)
        rows = []
        with owner_transaction(rd, ns.session, ns.fence) as tx:
            _require(tx.current.get("control_tier", "launcher") == "launcher",
                     "only a launcher owner reconciles leads")
            ws_map = tx.bindings[tx.slug].get("lead_ws", {})
            scanned = []
            for bf in sorted(payload_files(rd / "bindings", "*.json")):
                bid = bf.name[: -len(".json")]
                try:
                    rec_b = bindings.read_binding(rd, bid)
                except ValueError:
                    rec_b = "corrupt"
                if rec_b is None:
                    # read_binding returns None for an ABSENT file; this file
                    # was just enumerated, so None means its content parsed to
                    # JSON null -- corrupt, not skippable. (A non-slug filename
                    # that fails binding_path's id check raises ValueError and
                    # is already "corrupt" above.)
                    rec_b = "corrupt"
                scanned.append((bid, rec_b))
            corrupt_ids = [bid for bid, rec_b in scanned if rec_b == "corrupt"]
            _require(not (ns.apply and corrupt_ids),
                     "corrupt binding record " + ",".join(corrupt_ids)
                     + "; repair or remove it before apply")
            for bid, rec_b in scanned:
                if rec_b == "corrupt":
                    rows.append({"binding_id": bid, "task_id": None, "status": "corrupt",
                                 "workspace_root": None, "lease": "corrupt",
                                 "descendants": [], "action": "none"})
                    continue
                if rec_b is None:
                    continue
                ws = rec_b["workspace_root"]
                entry = ws_map.get(coordination.lead_lease_key(ws))
                own_entry = entry is not None and entry["binding_id"] == bid
                include = rec_b["status"] in ("issued", "claimed") or (
                    rec_b["status"] == "revoked" and own_entry
                )
                try:
                    lease = tx.lead_read(ws)
                    lease_ok = lease is None or coordination._valid_lead_lease(lease)
                except ValueError:
                    lease, lease_ok = None, False
                if not lease_ok:
                    # Normalize corrupt lease content to None here, once: no
                    # later code may call dict methods on a list-shaped (or
                    # otherwise malformed) lease.
                    lease = None
                # A terminal binding with a REPLAYED lease file: the entry
                # is released and the ledger attributes a generation to this
                # binding, yet a lease file naming it is back on disk. Apply
                # unlinks the file through the cleanup-only release path;
                # the ledger is never touched.
                replayed_lease = (
                    rec_b["status"] in ("revoked", "completed")
                    and entry is not None
                    and entry["binding_id"] is None
                    and bid in entry.get("releases", {}).values()
                    and lease is not None
                    and lease.get("binding_id") == bid
                )
                if not include and not replayed_lease:
                    continue
                if entry is not None and entry["binding_id"] not in (None, bid):
                    # Registry occupancy by ANOTHER binding outranks whatever
                    # the lease file says (teardown's successor-occupied
                    # skip): classify superseded up front so apply never
                    # attempts -- and never dies on -- a foreign release.
                    state = "superseded"
                elif not lease_ok:
                    state = "corrupt"
                elif lease is None:
                    state = "missing-own" if own_entry else "missing"
                elif lease["binding_id"] != bid:
                    state = "superseded"
                elif entry is not None and (
                    lease["fence"] != entry["last_fence"]
                    or lease.get("generation") != entry["generation"]
                ):
                    # The lease file disagrees with the registry's durable
                    # counters: a replayed older lease, not the live lead's
                    # record -- never a staleness (revoke/release)
                    # candidate. Boundary: a byte-identical same-fence
                    # replay with a stale heartbeat is indistinguishable
                    # without a durable heartbeat high-water mark; recorded
                    # as a follow-up, not fixed here.
                    state = "replayed-lease"
                else:
                    # Defensive: heartbeat arithmetic on a value validation
                    # somehow let through must corrupt THIS row, never abort
                    # the scan after earlier rows' mutations landed.
                    try:
                        fresh_lease = (
                            time.time() - lease["heartbeat_ts"] <= ns.stale_secs
                        )
                    except (TypeError, OverflowError):
                        fresh_lease = None
                    if fresh_lease is None:
                        state = "corrupt"
                    elif fresh_lease:
                        state = "live"
                    else:
                        state = "stale"
                desc = outstanding_descendants(rd, bid)
                action = "none"
                # A freshly issued, never-claimed binding is not abandoned
                # state: its lead simply has not claimed yet. Age-gate on
                # the record's own timestamp with the same threshold the
                # lease heartbeats use before revoking it.
                fresh_issued = (
                    rec_b["status"] == "issued"
                    and _binding_is_fresh(rec_b, ns.stale_secs)
                )
                if ns.apply and replayed_lease:
                    try:
                        tx.lead_release(ws, expected_binding=bid)
                    except ValueError:
                        action = "needs-manual-repair"
                    else:
                        action = "cleaned-replayed-lease"
                elif ns.apply and state != "live" and not fresh_issued:
                    # Ordered refusals BEFORE any revoke or release: a
                    # replayed lease is not the live lead's record (no
                    # heartbeat decision may be made from it), an unreadable
                    # descendant record is not terminated state (the flag
                    # asserts terminated panes, nothing more), and a claimed
                    # OR revoked binding holding a consumption record is
                    # frozen integration evidence -- revoking or releasing
                    # any of these would strand or destroy evidence.
                    # Unreadable consumption records fail closed the same way.
                    if state == "replayed-lease":
                        rows.append({
                            "binding_id": bid, "task_id": rec_b["task_id"],
                            "status": rec_b["status"], "workspace_root": ws,
                            "lease": state, "descendants": desc,
                            "action": "needs-manual-repair"})
                        continue
                    if entry is None and lease is not None:
                        # A lease file with NO corroborating registry entry
                        # is uncorroborated authority: its counters and
                        # identity vouch only for themselves. lead_claim
                        # refuses the same shape; reconcile must not revoke
                        # or release from it either (it would attribute a
                        # release from the lease alone). Manual repair only.
                        rows.append({
                            "binding_id": bid, "task_id": rec_b["task_id"],
                            "status": rec_b["status"], "workspace_root": ws,
                            "lease": state, "descendants": desc,
                            "action": "needs-manual-repair"})
                        continue
                    if "<unreadable>" in desc:
                        rows.append({
                            "binding_id": bid, "task_id": rec_b["task_id"],
                            "status": rec_b["status"], "workspace_root": ws,
                            "lease": state, "descendants": desc,
                            "action": "needs-manual-repair"})
                        continue
                    try:
                        consumed = envelope.read_consumed(rd, bid)
                    except (ValueError, OSError):
                        consumed = "unreadable"
                    if consumed == "unreadable":
                        rows.append({
                            "binding_id": bid, "task_id": rec_b["task_id"],
                            "status": rec_b["status"], "workspace_root": ws,
                            "lease": state, "descendants": desc,
                            "action": "needs-manual-repair"})
                        continue
                    if consumed is not None:
                        # A consumption record is frozen integration evidence
                        # regardless of the binding's (replayable) status. A
                        # claimed binding resumes integrate-envelope; any
                        # other status -- a replayed "issued" record, or an
                        # already-revoked one that cannot resume (that verb
                        # requires claimed) -- needs manual repair. Never
                        # revoke or release a consumed binding here, whatever
                        # its status file says.
                        rows.append({
                            "binding_id": bid, "task_id": rec_b["task_id"],
                            "status": rec_b["status"], "workspace_root": ws,
                            "lease": state, "descendants": desc,
                            "action": ("needs-integration-resume"
                                       if rec_b["status"] == "claimed"
                                       else "needs-manual-repair")})
                        continue
                    revoked_now = False
                    if rec_b["status"] in ("issued", "claimed"):
                        write_json_atomic(
                            bindings.binding_path(rd, bid),
                            dict(rec_b, status="revoked", updated_ts=now_iso()),
                        )
                        revoked_now = True
                        action = "revoked"
                    if state in ("stale", "corrupt", "missing-own"):
                        if desc and not ns.descendants_terminated:
                            action = "needs-descendant-termination"
                        else:
                            # A release this verb cannot perform (e.g. a
                            # legacy lease with no recorded generation) is
                            # reported per row, never allowed to abort the
                            # scan after earlier rows' mutations landed.
                            # Attribution rides lead_release's own atomic
                            # registry write; there is no separate receipt.
                            try:
                                tx.lead_release(
                                    ws,
                                    expected_binding=bid,
                                    force=(state == "corrupt"),
                                )
                            except ValueError:
                                # Never hide a revoke that already landed
                                # behind a repair-only action.
                                action = ("revoked+needs-manual-repair"
                                          if revoked_now
                                          else "needs-manual-repair")
                            else:
                                # A release that actually attributed this
                                # binding reads back from the post-call
                                # ledger; a bare file unlink does not.
                                entry_after = tx.bindings[tx.slug].get(
                                    "lead_ws", {}
                                ).get(coordination.lead_lease_key(ws))
                                attributed = bid in (
                                    (entry_after or {}).get("releases", {})
                                    .values()
                                )
                                if attributed:
                                    action = ("revoked+released" if revoked_now
                                              else "released")
                                else:
                                    action = ("revoked+cleaned-replayed-lease"
                                              if revoked_now
                                              else "cleaned-replayed-lease")
                rows.append({"binding_id": bid, "task_id": rec_b["task_id"],
                             "status": rec_b["status"], "workspace_root": ws,
                             "lease": state, "descendants": desc, "action": action})
        print(json.dumps({"bindings": rows}, separators=(",", ":")))
        return 0

    if ns.cmd == "integrate-envelope":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(bindings.BINDING_ID_RE.fullmatch(ns.binding), "invalid binding id")
        rd = repo_dir(ns.repo_slug)
        # owner_transaction serializes integration: one accept at a time (R10).
        with owner_transaction(rd, ns.session, ns.fence) as tx:
            _require(tx.current.get("control_tier", "launcher") == "launcher",
                     "only a launcher owner integrates envelopes")
            rec_b = bindings.read_binding(rd, ns.binding)
            _require(rec_b is not None, "unknown dispatch binding")
            if rec_b["status"] == "completed":
                # Idempotent retry: a caller that crashed after the
                # completed transition re-runs integrate. ONLY when the
                # one-shot consumption record matches the stored envelope
                # exactly (sequence and digest) is the recorded success
                # reported; anything else refuses below as before.
                try:
                    done_env = envelope.read_envelope(rd, ns.binding)
                    done_consumed = envelope.read_consumed(rd, ns.binding)
                except (ValueError, OSError):
                    done_env = done_consumed = None
                if (
                    done_env is not None
                    and done_consumed is not None
                    and done_env["task_id"] == rec_b["task_id"]
                    and done_consumed["sequence"] == done_env["sequence"]
                    and done_consumed["envelope_sha256"]
                    == envelope.envelope_digest(done_env)
                ):
                    print(json.dumps({
                        "binding_id": done_env["binding_id"],
                        "task_id": done_env["task_id"],
                        "outcome": done_env["summary"]["outcome"],
                        "sequence": done_env["sequence"],
                        "pr": done_env["summary"]["pr"],
                    }, separators=(",", ":")))
                    return 0
                # A completed binding whose evidence does NOT match (pruned,
                # tampered, or a replayed mismatch) is not an idempotent
                # success; it falls through to the refusal below.
            _require(rec_b["status"] == "claimed",
                     "binding is not claimed (completed evidence does not "
                     "match, or already revoked)")
            env = envelope.read_envelope(rd, ns.binding)
            _require(env is not None, "no return envelope for this binding")
            _require(env["task_id"] == rec_b["task_id"],
                     "envelope task does not match the binding")
            # A still-claimed binding superseded on its workspace must not
            # integrate: a live lease naming another binding wins. An absent
            # lease is normal (the lead exited after emitting); an unreadable
            # one fails closed.
            try:
                lease = tx.lead_read(rec_b["workspace_root"])
            except ValueError:
                _require(False, "workspace lease is unreadable")
            if lease is not None:
                _require(coordination._valid_lead_lease(lease),
                         "workspace lease is malformed")
            _require(lease is None or lease.get("binding_id") == ns.binding,
                     "workspace lease supersedes this binding")
            # The lease file alone is not proof of occupancy: deleting a
            # successor's lease must not re-enable a predecessor's claimed
            # binding. The registry's lead_ws entry survives file deletion
            # and durably names the current occupant.
            ws_entry = tx.bindings.get(tx.slug, {}).get("lead_ws", {}).get(
                coordination.lead_lease_key(rec_b["workspace_root"])
            )
            _require(ws_entry is not None,
                     "no registry occupancy for this workspace (the binding "
                     "predates the registry); explicit recovery required")
            _require(ws_entry["binding_id"] == ns.binding,
                     "workspace occupancy superseded this binding")
            try:
                consumed = envelope.read_consumed(rd, ns.binding)
            except ValueError:
                _require(False, "consumption record is unreadable")
            digest = envelope.envelope_digest(env)
            resumed = consumed is not None
            if resumed:
                _require(consumed["sequence"] == env["sequence"]
                         and consumed["envelope_sha256"] == digest,
                         "consumed record does not match the stored envelope")
            summary = env["summary"]
            # Live revalidation runs on EVERY integrate, resumed
            # included: the digest pin above proves the envelope is
            # the consumed one, not that the world it described still
            # holds. Base/head observations, attempt grounding,
            # approval staleness, and integrating-launcher
            # independence are re-checked before completion either
            # way; only the consumption record write is one-shot.
            base = rd / "leads" / ns.binding
            try:
                task_raw = read_payload_text(base / "tasks" / f"{env['task_id']}.json")
                task_present = True
            except FileNotFoundError:
                task_raw = None
                task_present = False
            except OSError:
                _require(False, "task record is unreadable")
            if task_present:
                try:
                    task = json.loads(task_raw)
                except ValueError:
                    _require(False, "task record is unreadable")
            else:
                task = None
            # Attempt grounding applies to EVERY outcome (defense-in-depth against
            # a task record rewritten -- or a successor attempt recorded -- after
            # emit): a non-null envelope attempt must still match the CURRENT
            # latest native implement row; a null-attempt envelope requires the
            # task (if any) to carry no native implement attempt. A stale blocked
            # envelope for attempt I1 is refused once a successor I2 is recorded.
            # See emit-envelope: only a genuinely absent task, or a well-formed
            # shape with no attempt rows, counts as "nothing dispatched" here --
            # and the same shape check grounds the non-null branch too, before
            # latest_native_attempt is consulted.
            _require(not task_present or _valid_task_shape(task),
                     "task record is malformed")
            impl = latest_native_attempt(task, "implement")
            if env["attempt"] is not None:
                _require(impl is not None
                         and all(env["attempt"][k] == impl[k] for k in ATTEMPT_FIELDS),
                         "envelope attempt no longer matches the dispatched attempt")
            else:
                _require(not has_attempt_rows(task, "implement"),
                         "a null-attempt envelope is only for tasks with no dispatched implement attempt")
            if summary["outcome"] == "pr_ready":
                _require(isinstance(ns.base_sha, str)
                         and SHA40_RE.fullmatch(ns.base_sha),
                         "integrating pr_ready requires --base-sha (live base observation)")
                _require(isinstance(ns.head_sha, str)
                         and SHA40_RE.fullmatch(ns.head_sha),
                         "integrating pr_ready requires --head-sha (live branch head observation)")
                pr = summary["pr"]
                _require(pr["repo_id"] == rec_b["repo_id"],
                         "envelope PR repository does not match the binding")
                if summary["expected_base_sha"] != ns.base_sha:
                    sys.stderr.write("[X] base moved since review; revalidate "
                                     "(rebase + fresh review) before integrating\n")
                    return 3
                if pr["head_sha"] != ns.head_sha:
                    sys.stderr.write("[X] branch head moved since review; a fresh "
                                     "review at the new head is required\n")
                    return 3
                try:
                    review = json.loads(read_payload_text(base / "tasks" / f"{env['task_id']}.review.json"))
                except (OSError, ValueError):
                    review = None
                _require(isinstance(review, dict),
                         "approval record is missing or unreadable")
                # Native grounding is mandatory at integrate too: a task record
                # stripped of its worker rows must not fall back to the legacy-
                # permissive branch inside attempt_matches/is_reviewed. The
                # implement-attempt match is enforced above for every outcome;
                # pr_ready adds the review attempt, staleness, and independence.
                # Reviewer-session authentication against a real dispatch is a
                # recorded follow-up.
                review_att = latest_native_attempt(task, "review")
                _require(impl is not None and review_att is not None,
                         "integration requires recorded native attempts")
                ap = pr["approval"]
                _require(review_att["pane_id"] != impl["pane_id"],
                         "review attempt must not run in the implement pane")
                _require(summary["expected_base_sha"] == task.get("base_sha"),
                         "expected base no longer matches the dispatched base")
                _require(review.get("review_base_sha") == summary["expected_base_sha"],
                         "approval does not cover the expected base")
                _require(ap["reviewer_session_id"] not in (
                             (lease or {}).get("session_id"),
                             rec_b["expected_session_id"],
                             rec_b["parent"]["session_id"]),
                         "reviewer is not independent of the lead or launcher")
                # Independence at emit excludes the ORIGINAL launcher; after a
                # launcher rotation the reviewer could BE the current launcher,
                # so the integrating session is excluded here.
                _require(ap["reviewer_session_id"] != ns.session,
                         "the integrating launcher cannot be the reviewer of record")
                _require(isinstance(review, dict)
                         and is_reviewed(task, review, pr["head_sha"],
                                         review.get("workspace_id"))
                         and review.get("reviewer_session_id") == ap["reviewer_session_id"]
                         and review.get("runtime") == ap["reviewer_runtime"],
                         "approval is stale or does not match the review record")
            if not resumed:
                out = envelope.consumed_path(rd, ns.binding)
                _require(contained(out, state_root()), "escapes state root")
                rec_c = {
                    "schema_version": 1,
                    "binding_id": ns.binding,
                    "sequence": env["sequence"],
                    "envelope_sha256": digest,
                    "outcome": env["summary"]["outcome"],
                    "integrated_by": ns.session,
                    "fence": ns.fence,
                    "ts": now_iso(),
                }
                # Size parity with the bounded reader (the teardown-manifest
                # pattern): a record the resume path cannot re-read must
                # never be written. Encoded bytes include the trailing
                # newline the atomic writer appends.
                serialized_c = (
                    json.dumps(rec_c, sort_keys=True, separators=(",", ":"))
                    + "\n"
                ).encode()
                _require(len(serialized_c) <= envelope.CONSUMED_MAX_RAW,
                         "consumption record exceeds the size bound")
                write_json_atomic(out, rec_c)
            write_json_atomic(
                bindings.binding_path(rd, ns.binding),
                dict(rec_b, status="completed", updated_ts=now_iso()),
            )
        print(json.dumps({
            "binding_id": env["binding_id"],
            "task_id": env["task_id"],
            "outcome": summary["outcome"],
            "sequence": env["sequence"],
            "pr": summary["pr"],
        }, separators=(",", ":")))
        return 0
    if ns.cmd in ("checkin", "next"):
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        if ns.cmd == "next":
            _require(ns.repo_path is not None and ns.runtime is not None,
                     "next requires --repo-path and --runtime")
        rd = repo_dir(ns.repo_slug)
        if not refresh_owner(rd, ns.session, ns.fence, ns.messaging_socket):
            print("owner: stale-fence")
            return 1
        acked = undelivered_blocks(rd)
        prune_context_records(keep=ns.session)
        ctx = None
        if ns.cmd == "next":
            ctx = {"repo_slug": ns.repo_slug, "runtime": ns.runtime, "personal": ns.personal,
                   "repo_path": _PAYLOAD_SELECTION.get()["context"]["root"],
                   "session": ns.session, "fence": ns.fence}
        away_state, away_since = read_away(rd)
        try:
            queued = live_asks(rd)
        except (OSError, ValueError):
            queued = []
        for line, task, facts in checkin_report(ns, rd):
            if line.startswith("changed: "):
                notice = away_line(away_state, away_since, len(queued))
                if notice:
                    print(notice)
            if ctx and line.startswith("changed: "):
                print("next: run " + _command(Path(__file__).resolve(), "present-task",
                                              "--repo-slug", ns.repo_slug, "--session", ns.session,
                                              "--fence", ns.fence, "--all", "--apply"))
            print(line)
            if ctx is None:
                continue
            extra = None
            if facts is not None:
                extra = next_line(task, facts, ctx)
                if extra and extra.startswith("  next: ask "):
                    extra = away_ask_line(extra, facts, away_state, queued, ctx)
            elif line.startswith(("stopped-process ", "process-scan: failed")):
                extra = "  next: read references/checkin-actions.md (stopped-process)"
            elif line.startswith("review-overdue "):
                extra = "  next: read references/review-dispatch-details.md (Review deadline bound)"
            elif line.startswith("rollover-due "):
                extra = "  next: read SKILL.md section 1a"
            elif line.startswith("rollover-outgoing "):
                extra = "  next: run " + _command(Path(__file__).resolve(), "close-outgoing",
                                                  "--repo-slug", ns.repo_slug, "--session",
                                                  ns.session, "--fence", ns.fence)
            elif line.startswith("relay "):
                extra = "  next: run " + _command(Path(__file__).resolve(), "take-relay", "--repo-slug",
                                                  ns.repo_slug, "--session", ns.session, "--fence",
                                                  ns.fence, "--id", line.split()[1])
            if extra:
                print(extra)
        write_drop_ack(rd, acked)
        return 0
    if ns.cmd == "pending":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        rd = repo_dir(ns.repo_slug)
        print(json.dumps(pending_report(rd, time.time()), separators=(",", ":")))
        return 0
    if ns.cmd == "review-deadlines":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        rd = repo_dir(ns.repo_slug)
        now_ns = time.time_ns()
        for tf in task_record_files(rd / "tasks"):
            try:
                task = json.loads(read_payload_text(tf))
            except (OSError, ValueError):
                continue
            if not isinstance(task, dict) or task.get("status") != "review-dispatched":
                continue
            d = review_deadline(rd, task, now_ns)
            print(f"review-deadline task={task.get('task_id')} launch={d['launch']} "
                  f"remaining={d['remaining']} state={d['state']} "
                  f"deadline_secs={d['deadline_secs']} hard_secs={d['hard_secs']} "
                  f"basis=contract:{d['contract']},files:{d['files']}")
        return 0
    if ns.cmd == "status":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        rd = repo_dir(ns.repo_slug)
        if ns.archived:
            print(json.dumps(archived_tasks(rd), sort_keys=True))
            return 0
        # Associate each workspace's events with its task via the workspace index,
        # then order per-task events chronologically (ts, event tie-breaker).
        by_task = {}
        for ef in payload_files(rd / "workspaces", "*.events.jsonl"):
            ws = ef.name[: -len(".events.jsonl")]
            idx = read_index(rd, ws) or {}
            tid = idx.get("task_id")
            if not tid:
                continue
            by_task.setdefault(tid, []).extend(
                parse_events(read_payload_text(ef).splitlines())
            )
        for task_events in by_task.values():
            task_events.sort(key=lambda r: (r.get("ts", ""), r.get("event", "")))
        result = {}
        totals = {k: 0 for k in SPEND_KEYS}
        totals["usd"] = 0.0
        untracked = 0
        primary = set()
        for tf in task_record_files(rd / "tasks"):
            try:
                task = json.loads(read_payload_text(tf))
            except ValueError:
                continue
            if not isinstance(task, dict):
                continue
            tid = task.get("task_id")
            primary.add(tf.name[: -len(".json")])
            sp = spend_path(rd, tid) if isinstance(tid, str) else None
            try:
                lines = read_payload_text(sp).splitlines() if sp and sp.is_file() else []
            except OSError:
                lines = []
            spend = fold_spend(lines, tid)
            for k in SPEND_KEYS:
                totals[k] += spend[k]
            workers = task.get("workers")
            if isinstance(workers, list):
                untracked += sum(
                    1 for w in workers if isinstance(w, dict) and w.get("role") != "mech"
                )
            effort_list = []
            if isinstance(workers, list):
                for w in workers:
                    if not isinstance(w, dict) or "effort" not in w:
                        effort_list.append("unknown")
                    else:
                        effort_list.append(w["effort"] if w["effort"] is not None else "inherit")
            result[tid] = {
                "status": task.get("status"),
                "fold": fold_status(by_task.get(tid, [])),
                "spend": spend,
                "workers_effort": effort_list,
                "usage": task_usage(rd, tid) if isinstance(tid, str) and valid_task_id(tid) else None,
            }
        totals["usd"] = round(totals["usd"], 4)
        totals["untracked_launches"] = untracked
        orphans = set()
        for suffix in (".spend.jsonl", ".done.json"):
            for f in payload_files(rd / "tasks", f"*{suffix}"):
                tid = f.name[: -len(suffix)]
                if valid_task_id(tid) and tid not in primary:
                    orphans.add(tid)
        result["_totals"] = totals
        result["_orphans"] = sorted(orphans)
        now = now_iso()
        scan = think_scan(rd, now)
        answers = list(scan["answers"].values())
        result["_think"] = {
            "launches": len(scan["launches"]),
            "answered": sum(1 for a in answers if a.get("status") == "answered"),
            "unanswered": sum(1 for a in answers if a.get("status") == "unanswered"),
            "usd": round(sum(a["total_cost_usd"] for a in answers
                             if _finite_nonneg(a.get("total_cost_usd")) and a.get("total_cost_usd") is not None), 4),
            "turns": sum(a["num_turns"] for a in answers
                         if _finite_nonneg(a.get("num_turns"), True) and a.get("num_turns") is not None),
            "usd_today": think_usd_today(scan, now[:10]),
            "live": scan["live"], "lost": scan["lost"], "skipped_files": scan["skipped_files"],
            "corrupt": scan["corrupt"],
        }
        print(json.dumps(result))
        return 0
    if ns.cmd == "task-lead-status":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        # Selection BEFORE rd. The rollback runbook reads this verb to confirm
        # the committed state, so it has to resolve the same payload root
        # admission does; resolving rd first let it report disabled while
        # admission read enabled.
        select_payload(ns)
        selection = _PAYLOAD_SELECTION.get()
        context, scope = selection["context"], selection["scope"]
        rd = repo_dir(ns.repo_slug)
        config_dir = Path(scope["account_root"])
        admit, admit_reason, levels = task_lead_admission(
            rd, ns.repo_slug, scope["account_id"], config_dir,
            context.get("repo_id")
        )
        enabled, gate_reason = herdr_caps.gate_enabled(
            rd, ns.repo_slug, scope["account_id"], context.get("repo_id"))
        # Admission stops at a disabled gate without reading the procedure, so
        # the operator's diagnostic is read here instead: a status verb that
        # said "procedure: null" whenever the gate was off would hide the one
        # fact needed to plan re-enabling it.
        procedure = (levels["procedure"] if levels["procedure"] is not None
                     else herdr_caps.procedure_capability(config_dir))
        print(json.dumps({
            "gate_enabled": enabled,
            "gate_reason": gate_reason,
            "core": levels["core"],
            "guard": levels["guard"],
            "procedure": procedure,
            "required": levels["required"],
            "account_id": scope["account_id"],
            "repo_slug": ns.repo_slug,
            "admit": admit,
            "admit_reason": admit_reason,
        }, sort_keys=True))
        return 0
    if ns.cmd == "deactivate-task-leads":
        return _publish_task_lead_gate(ns, False)
    if ns.cmd == "activate-task-leads":
        return _publish_task_lead_gate(ns, True)
    if ns.cmd == "should-dispatch-review":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        rd = repo_dir(ns.repo_slug)
        tf = rd / "tasks" / f"{ns.task_id}.json"
        _require(contained(tf, state_root()), "escapes state root")
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError):
            return 1
        return 0 if should_dispatch_review(task, ns.head_sha) else 1
    if ns.cmd == "present-task":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require((ns.task_id is None) == ns.all, "pass exactly one of --task-id or --all")
        _require(ns.task_id is None or valid_task_id(ns.task_id), "invalid task-id")
        _require(not ns.apply or (ns.session and ns.fence is not None),
                 "--apply needs --session and --fence")
        if not ns.apply:
            rd = repo_dir(ns.repo_slug)
            if ns.all:
                for row in present_all(rd, apply=False)[0]:
                    print(json.dumps(row, sort_keys=True))
                return 0
            print(_present_row(rd, ns.task_id)[1])
            return 0
        # Renames run under the owner transaction so no writer interleaves.
        with _fenced(ns) as rd:
            if ns.all:
                try:
                    rows, stopped = present_all(rd, apply=True)
                except Exception as exc:  # noqa: BLE001 -- DispatchError is lazily imported
                    _require(False, f"present-task: workspace list failed: {exc}")
                for row in rows:
                    print(json.dumps(row, sort_keys=True))
                if stopped:
                    sys.stderr.write("[X] present-task: herdr-unavailable\n")
                return 1 if stopped else 0
            task, label = _present_row(rd, ns.task_id)
            result = apply_workspace_label(task, label)
            print(label)
            if result["status"] == "unsupported":
                sys.stderr.write(f"[X] present-task: {result['reason']}\n")
                return 1
            return 0
    if ns.cmd == "archive-task":
        _require(valid_task_id(ns.task_id), "invalid task-id")
        # The polls run outside the owner lock; the close runs under it, as settle's does.
        poll, _ = _checkin_poll(ns)
        with _fenced(ns) as rd:
            outcome, detail, count = archive_task(rd, ns.task_id, poll)
            if outcome == "refused" and detail == "workspace-listed":
                kept = _close_listed_workspaces(ns, rd, count)
                if kept:
                    print(f"refused {ns.task_id} reason=workspace-listed{kept}")
                    return 1
                if kept == "":
                    outcome = "closed"
        if outcome == "closed":
            poll, _ = _checkin_poll(ns)
            with _fenced(ns) as rd:
                outcome, detail, count = archive_task(rd, ns.task_id, poll)
        if outcome == "refused":
            print(f"refused {ns.task_id} reason={detail}")
            return 1
        print(f"archived {ns.task_id} archive/{detail} files={count}")
        return 0
    if ns.cmd == "sync-main":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(ns.repo_path is not None, "sync-main needs --repo-path")
        _require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]*", ns.branch) is not None,
                 "invalid branch")
        result, code = sync_main(ns.repo_path, ns.branch)
        print(json.dumps(result, sort_keys=True))
        return code
    if ns.cmd == "merge-ready":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(ns.repo_path is not None, "merge-ready needs --repo-path")
        try:
            pr = json.loads(Path(ns.pr_json).read_text(encoding="utf-8"))
            repo = json.loads(Path(ns.repo_json).read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            _require(False, f"unreadable --pr-json/--repo-json: {exc}")
        _require(isinstance(pr, dict) and isinstance(repo, dict), "gh JSON must be objects")
        result = merge_ready(repo_dir(ns.repo_slug), ns.repo_slug, ns.task_id, pr, repo,
                             ns.runtime or "claude", ns.personal)
        print(json.dumps(result, sort_keys=True))
        return 0 if result["ready"] else 1
    if ns.cmd in ("confirm-completion", "confirm-plan"):
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(valid_workspace_id(ns.workspace), "invalid workspace")
        rd = repo_dir(ns.repo_slug)
        tf = rd / "tasks" / f"{ns.task_id}.json"
        df = rd / "tasks" / f"{ns.task_id}.done.json"
        _require(contained(tf, state_root()), "escapes state root")
        _require(contained(df, state_root()), "escapes state root")
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError):
            if ns.cmd == "confirm-completion":
                sys.stderr.write("[X] no readable task record\n")
            return 1
        try:
            done = json.loads(read_payload_text(df))
        except (OSError, ValueError):
            done = None
        if ns.cmd == "confirm-plan":
            payload_root = Path(ns.payload_root) if ns.payload_root else state_root().parent
            _require(contained(payload_root, state_root().parent), "payload-root escapes selected account scope")
            return 0 if is_plan_completed(task, done, ns.head_sha, ns.workspace, payload_root) else 1
        reason = completion_mismatch(task, done, ns.head_sha, ns.workspace)
        if reason is not None:
            sys.stderr.write(f"[X] {reason}\n")
            return 1
        return 0
    if ns.cmd == "confirm-review":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(valid_workspace_id(ns.workspace), "invalid workspace")
        rd = repo_dir(ns.repo_slug)
        tf = rd / "tasks" / f"{ns.task_id}.json"
        rf = rd / "tasks" / f"{ns.task_id}.review.json"
        _require(contained(tf, state_root()), "escapes state root")
        _require(contained(rf, state_root()), "escapes state root")
        try:
            task = json.loads(read_payload_text(tf))
        except (OSError, ValueError):
            sys.stderr.write("[X] no readable task record\n")
            return 1
        try:
            done = json.loads(read_payload_text(rf))
        except (OSError, ValueError):
            done = None
        reason = review_mismatch(task, done, ns.head_sha, ns.workspace)
        if reason is not None:
            sys.stderr.write(f"[X] {reason}\n")
            return 1
        return 0
    if ns.cmd == "watch":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(ns.interval >= 1, "interval must be >= 1")
        _require(ns.heartbeat_secs is None or ns.heartbeat_secs >= 1,
                 "heartbeat-secs must be >= 1")
        _require(ns.debounce_secs >= 1, "debounce-secs must be >= 1")
        _require(not (ns.once and ns.exit_on_signal), "once excludes exit-on-signal")
        _require(not ns.once or ns.since_epoch is not None, "once requires since-epoch")
        if ns.since_epoch is not None:
            _require(
                math.isfinite(ns.since_epoch) and ns.since_epoch >= 0,
                "since-epoch must be a finite float >= 0",
            )
        _require(ns.grace_secs is None or ns.undelivered_only,
                 "grace-secs requires undelivered-only")
        _require(not (ns.undelivered_only and ns.once), "undelivered-only excludes once")
        _require(ns.messaging_socket is None or ns.undelivered_only,
                 "messaging-socket requires undelivered-only")
        holder_pid = None
        if ns.messaging_socket is not None:
            _sock, holder_pid, reason = validate_messaging_socket(ns.messaging_socket)
            _require(reason == "ok", f"invalid messaging socket ({reason})")
        grace = BACKSTOP_GRACE_SECS if ns.grace_secs is None else ns.grace_secs
        _require(grace >= 30, "grace-secs must be >= 30")
        rd = repo_dir(ns.repo_slug)
        if ns.undelivered_only:
            if holder_pid is None:
                return _backstop_loop(rd, ns.interval, grace, ns.exit_on_signal, ns.since_epoch,
                                      ns.heartbeat_secs or BACKSTOP_HEARTBEAT_SECS)
            return _backstop_loop(rd, ns.interval, grace, ns.exit_on_signal, ns.since_epoch,
                                  ns.heartbeat_secs or BACKSTOP_REFRESH_SECS,
                                  holder_pid=holder_pid)
        if ns.once:
            snap, _failed = watch_scan(rd, {})
            since_ns = int(ns.since_epoch * 1e9)
            if any(mtime_ns > since_ns for mtime_ns, _size in snap.values()):
                print("signal", flush=True)
            if heartbeat_active(rd):
                print("heartbeat", flush=True)
            return 0
        return _watch_loop(
            rd, ns.interval, ns.heartbeat_secs or 1800, ns.debounce_secs,
            ns.exit_on_signal, ns.since_epoch,
        )
    if ns.cmd == "render-brief":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(ns.repo_path is not None and ns.runtime is not None,
                 "render-brief requires --repo-path and --runtime")
        rd = repo_dir(ns.repo_slug)
        record = json.loads(read_payload_text(rd / "tasks" / f"{ns.task_id}.json"))
        _require(isinstance(record, dict) and record.get("task_id") == ns.task_id,
                 "task record does not match --task-id")
        repo_root = _PAYLOAD_SELECTION.get()["context"]["root"]
        agent, text = render_brief(rd, record, ns, repo_root)
        data = text.encode("utf-8")
        path = brief_path(rd, ns.task_id, agent)
        parent, name = open_state_parent(coordination.payload_path(str(path)))
        try:
            atomic_bytes_at(parent, name, data)
        finally:
            os.close(parent)
        print(json.dumps({"agent": agent, "brief_path": str(path), "bytes": len(data),
                          "emit_phase": BRIEF_PHASES[ns.phase]["emit"], "phase": ns.phase,
                          "sha256": hashlib.sha256(data).hexdigest()}, sort_keys=True))
        return 0
    if ns.cmd == "verify-contract":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        wt = Path(ns.worktree)
        _require(wt.is_dir(), "worktree must be an existing directory")
        _require(
            not ns.allow_unpinned or ns.contract,
            "--allow-unpinned requires --contract",
        )
        task = None
        if ns.allow_unpinned:
            code, rec, actual_sha, message = load_contract(
                wt, ns.contract, None, ns.task_id)
            if ns.validate_only:
                # Best effort: direct and mech kickoffs pin before a record exists.
                tf = repo_dir(ns.repo_slug) / "tasks" / f"{ns.task_id}.json"
                try:
                    if contained(tf, state_root()):
                        task = json.loads(read_payload_text(tf))
                except (OSError, ValueError):
                    task = None
        else:
            tf = repo_dir(ns.repo_slug) / "tasks" / f"{ns.task_id}.json"
            _require(contained(tf, state_root()), "escapes state root")
            # A missing or corrupt task record is an integrity error (exit 2
            # via _require), never exit 5 -- exit 5 is reserved for a VALID
            # record that simply lacks pin fields, so the skill's grandfather
            # rule can never be satisfied by corruption.
            try:
                task = json.loads(read_payload_text(tf))
            except (OSError, ValueError):
                task = None
            _require(
                isinstance(task, dict), "task record missing or unreadable"
            )
            code, rec, actual_sha, message = load_pinned_contract(
                task, wt, ns.task_id, ns.contract)
        if code != 0:
            sys.stderr.write(f"[X] {message}\n")
            return code
        if ns.validate_only:
            base = task.get("base_sha") if isinstance(task, dict) else None
            if isinstance(base, str) and SHA40_RE.match(base):
                name = base_literal_command(rec["commands"], base)
                if name is not None:
                    ref = task.get("base_ref")
                    if not (isinstance(ref, str) and BASE_REF_RE.match(ref)):
                        ref = "<base_ref>"
                    _require(False, (
                        f"contract command {name!r} names the task base commit "
                        f"{base[:12]}; compute it at run time with "
                        f"base=$(git merge-base {ref} HEAD) "
                        "(references/contract-pinning.md, Scope and path checks)"))
            print(actual_sha)
            return 0
        return run_contract_commands(rec["commands"], str(wt))
    if ns.cmd == "mech-caps":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        caps, err = mech_caps(read_config(repo_dir(ns.repo_slug)),
                              ns.max_turns, ns.max_budget_usd)
        if err:
            sys.stderr.write(f"[X] {err}\n")
            return 5
        print(json.dumps(caps))
        return 0
    if ns.cmd == "think-caps":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        caps, err = think_caps(read_config(repo_dir(ns.repo_slug)),
                               ns.max_turns, ns.max_budget_usd)
        if err:
            sys.stderr.write(f"[X] {err}\n")
            return 5
        print(json.dumps(caps))
        return 0
    if ns.cmd == "mech-contract":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        wt = Path(ns.worktree)
        _require(wt.is_dir(), "worktree must be an existing directory")
        head = _git(str(wt), "rev-parse", "HEAD")
        _require(head is not None, "worktree must be a git checkout")
        _require(head == ns.base_sha, "worktree HEAD != --base-sha (adopted branch diverged)")
        _require(_git(str(wt), "status", "--porcelain") == "", "worktree must be clean")
        cfg = read_config(repo_dir(ns.repo_slug))
        _, err = mech_caps(cfg)
        if err:
            sys.stderr.write(f"[X] {err}\n")
            return 5
        rec = mech_contract(cfg, ns.task_id)
        if rec is None:
            sys.stderr.write("[X] config has no mech.contract_commands\n")
            return 5
        rel = f"claude/contracts/{ns.task_id}-contract.json"
        out = wt / rel
        _require(contained(out, wt), "contract path escapes the worktree")
        _require(not out.exists(), "contract already exists; use it or remove it deliberately")
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(rec, indent=2) + "\n")
        print(rel)
        return 0
    if ns.cmd == "run-mech":
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_task_id(ns.task_id), "invalid task-id")
        _require(valid_workspace_id(ns.workspace), "invalid workspace")
        for name in ("repo_slug", "task_id", "workspace", "agent", "launch_id",
                     "model", "worktree", "base_sha", "brief_file"):
            _require(SHELL_SAFE_RE.match(str(getattr(ns, name))),
                     f"--{name.replace('_', '-')} contains whitespace or a shell metacharacter")
        _require(valid_mech_agent(ns.agent, ns.task_id),
                 "agent must be agent_name('mech', task_id) or a -2..-9 collision variant")
        _require(ns.launch_id.startswith(ns.agent + "-"), "launch-id must be prefixed by the agent name")
        _require(ns.model in CAP_MODELS, "model must be a known alias")
        _require(ns.effort is None or ns.effort in EFFORT_LEVELS, "effort must be one of low/medium/high/xhigh/max")
        _require(SHA40_RE.match(ns.base_sha), "base-sha must be 40 hex")
        for k in ("max_turns", "max_budget_usd", "timeout_secs"):
            err = _cap_error(k, getattr(ns, k))
            _require(err is None, err or "")
        bf = Path(ns.brief_file)
        _require(bf.is_file() and not bf.is_symlink() and contained(bf, state_root()),
                 "brief-file must be a regular file under STATE_ROOT")
        try:
            brief = read_payload_text(bf)
        except (OSError, UnicodeDecodeError):
            brief = None
        _require(brief is not None, "brief-file is not readable as text")
        wt = Path(ns.worktree)
        _require(wt.is_dir() and _git(str(wt), "rev-parse", "--git-dir") is not None,
                 "worktree must be an existing git checkout")
        rd = repo_dir(ns.repo_slug)
        try:
            create_payload_dir(rd / "tasks")
        except OSError:
            pass  # run_mech's first append reports the unwritable ledger as exit 2
        return run_mech(rd, ns, brief, ns.timeout_secs)
    if ns.cmd == "run-think":
        _selected_headless_environment(ns.cwd)
        rd = repo_dir(ns.repo_slug)
        _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
        _require(valid_think_id(ns.think_id), "invalid think-id")
        _require(ns.kind in THINK_KINDS and think_kind(ns.think_id) == ns.kind, "kind must match the think-id")
        _require(ns.task_id is None or valid_task_id(ns.task_id), "invalid task-id")
        _require(ns.model in ROLE_ALIASES["think"], "model must be fable or opus")
        _require(ns.effort in THINK_EFFORTS, "effort must be high, xhigh, or max")
        for name in ("repo_slug", "think_id", "kind", "model", "effort", "cwd"):
            _require(SHELL_SAFE_RE.match(str(getattr(ns, name))),
                     f"--{name.replace('_', '-')} contains whitespace or a shell metacharacter")
        for k in ("max_turns", "max_budget_usd", "timeout_secs"):
            err = _cap_error(k, getattr(ns, k))
            _require(err is None, err or "")
        qf = think_dir(rd) / f"{ns.think_id}.question.md"
        _require(qf.is_file() and not qf.is_symlink(), "question file missing or not a regular file")
        try:
            question = read_payload_text(qf)
        except (OSError, UnicodeDecodeError):
            question = None
        _require(question is not None, "question file is not readable as text")
        is_retry = ns.think_id.endswith("-2")
        _require(is_retry == (ns.parent is not None), "a -2 id requires --parent and vice versa")
        cwd = Path(ns.cwd)
        _require(cwd.is_dir() and _git(str(cwd), "rev-parse", "--git-dir") is not None, "cwd must be a git checkout")
        remote = _git(str(cwd), "remote", "get-url", "origin")
        common = _git(str(cwd), "rev-parse", "--git-common-dir")
        common_abs = str((cwd / common).resolve()) if common else None
        _require(common_abs is not None and repo_slug(remote or "", common_abs) == ns.repo_slug,
                 "cwd does not belong to --repo-slug")
        add_dirs = []
        for tok in ns.add_dir:
            _require(tok in THINK_ADD_DIRS, "add-dir must be tasks or think")
            p = rd / tok
            _require(p.is_dir() and contained(p, state_root()), f"{tok} directory missing")
            add_dirs.append(str(p))
        ld, ad = think_dir(rd) / f"{ns.think_id}.launch.json", think_dir(rd) / f"{ns.think_id}.answer.json"
        _require(not ld.exists() and not ad.exists(), "launch or answer record already exists")
        caps = {"max_turns": ns.max_turns, "max_budget_usd": ns.max_budget_usd, "timeout_secs": ns.timeout_secs}
        attempt, budget = 1, ns.max_budget_usd
        if ns.parent is not None:
            _require(ns.think_id == ns.parent + "-2", "think-id must be the parent's -2 form")

            def _load(name):
                try:
                    return json.loads(read_payload_text(think_dir(rd) / name))
                except (OSError, ValueError):
                    return None
            plaunch, prec = _load(f"{ns.parent}.launch.json"), _load(f"{ns.parent}.answer.json")
            _require(valid_launch_record(plaunch, ns.parent) and plaunch["attempt"] == 1,
                     "parent must have a valid attempt-1 launch record")
            _require(valid_answer_record(prec, ns.parent) and prec.get("status") == "unanswered"
                     and prec.get("model_attributable") is True,
                     "parent must be a valid unanswered model-attributable record")
            for k in ("kind", "task_id", "model"):
                _require(prec.get(k) == plaunch.get(k), f"parent answer/launch disagree on {k}")
            _require(plaunch["kind"] == ns.kind and plaunch.get("task_id") == ns.task_id, "parent kind/task must match")
            _require(plaunch["model"] != ns.model, "retry must run on a different model than the parent")
            _require(ns.max_budget_usd == plaunch["caps"]["max_budget_usd"],
                     "retry --max-budget-usd must equal the parent launch's cap (the escalation budget)")
            try:
                same_q = read_payload_bytes(think_dir(rd) / f"{ns.parent}.question.md") == read_payload_bytes(qf)
            except OSError:
                same_q = False
            _require(same_q, "retry question must be byte-identical to the parent's")
            spent = prec.get("total_cost_usd")
            if spent is None:
                sys.stderr.write("[X] parent cost unknown; retry remainder undefined\n")
                return 4
            budget = round(plaunch["caps"]["max_budget_usd"] - spent, 4)   # remainder of the ESCALATION budget
            attempt = 2
            if budget < THINK_RETRY_FLOOR_USD:
                sys.stderr.write(f"[X] retry budget {budget} below the {THINK_RETRY_FLOOR_USD} floor\n")
                return 4
        cfg_caps, err = think_caps(read_config(rd))
        _require(err is None, err or "")
        with _fenced(ns), think_lock(rd):
            now = now_iso()
            scan = think_scan(rd, now)
            if scan["corrupt"]:
                sys.stderr.write(f"[X] corrupt launch record(s) {scan['corrupt']}; liveness unknown -- human cleanup\n")
                return 4
            live = [t for t in scan["live"] if t != ns.think_id]
            if live:
                sys.stderr.write(f"[X] escalation already live: {live[0]}\n")
                return 4
            spent_today = think_usd_today(scan, now[:10])
            if spent_today + budget > cfg_caps["daily_budget_usd"]:
                sys.stderr.write(f"[X] daily think budget: spent {spent_today} + {budget} > {cfg_caps['daily_budget_usd']}\n")
                return 4
            launch = {"v": 1, "think_id": ns.think_id, "kind": ns.kind, "task_id": ns.task_id,
                      "repo_slug": ns.repo_slug, "model": ns.model, "effort": ns.effort,
                      "caps": dict(caps, max_budget_usd=budget), "attempt": attempt,
                      "parent": ns.parent, "started": now, "pid": os.getpid()}
            if not publish_exclusive(ld, launch):
                sys.stderr.write("[X] launch record exists or is unwritable\n")
                return 2
        return run_think(rd, ns, question, launch, add_dirs)
    return 2


def _context_slug(context):
    """The repo slug for a resolved repository context (origin URL + common dir)."""
    try:
        remote = context_git(context["root"], "remote", "get-url", "origin")
    except subprocess.SubprocessError:
        remote = ""
    return repo_slug(remote, context["common_dir"])


def select_payload(ns):
    """Resolve context and scope, verify the slug, and pin the selection.

    Must run BEFORE repo_dir(): state_root() reads the pinned selection, so a
    verb that resolves rd first reads whatever CLAUDE_CONFIG_DIR happens to
    say instead of the account the repository actually selects.

    It is also what supplies owner_transaction's expected_slug, because that
    default is only filled when a selection is pinned.

    Idempotent, so a verb may call it without knowing whether the top-level
    flag handling already did.
    """
    if _PAYLOAD_SELECTION.get() is not None:
        return
    context = repository_context(ns.repo_path or os.getcwd())
    scope = account_scope(context["root"], ns.runtime or "claude", personal=ns.personal)
    _require(ns.repo_slug == _context_slug(context),
             "repo-slug does not match repository identity")
    _PAYLOAD_SELECTION.set({"context": context, "scope": scope})


def _publish_task_lead_gate(ns, enabled):
    """Write the task-lead gate record for one repo under the launcher fence."""
    verb = "activate" if enabled else "deactivate"
    _require(valid_repo_slug(ns.repo_slug), "invalid repo-slug")
    # Selection BEFORE rd, for the same reason as task-lead-status, and
    # because owner_transaction only fills expected_slug from a pinned
    # selection. Without it the off switch (step 2 of the rollback runbook)
    # exited 2 on its default args.
    select_payload(ns)
    selection = _PAYLOAD_SELECTION.get()
    context, scope = selection["context"], selection["scope"]
    rd = repo_dir(ns.repo_slug)
    with owner_transaction(rd, ns.session, ns.fence, context=context, scope=scope) as tx:
        _require(
            tx.current.get("control_tier", "launcher") == "launcher",
            f"only a launcher owner may {verb} task leads",
        )
        write_json_atomic(herdr_caps.gate_path(rd), {
            "schema_version": herdr_caps.GATE_SCHEMA_VERSION,
            "repo_slug": ns.repo_slug,
            "repo_id": tx.bindings.get(tx.slug, {}).get("repo_id"),
            "account_id": tx.account_id,
            "enabled": enabled,
        })
    return 0


def task_lead_admission(rd, repo_slug, account_id, config_dir, repo_id=None):
    """(admit, reason, levels) for a lead claim in this repository.

    Reads three advertised levels -- core's own constant, guard's constant
    from the shared module, and the installed procedure's marker -- plus the
    gate record. Refuses unless all three meet REQUIRED_CAPABILITY and the
    gate is enabled. See the activation gate design, section 4.1, for why
    core reads guard's constant and what that does and does not prove.
    """
    levels = {
        "core": herdr_caps.CORE_CAPABILITY,
        "guard": herdr_caps.GUARD_CAPABILITY,
        "procedure": None,
        "required": herdr_caps.REQUIRED_CAPABILITY,
    }
    # The GATE first, then the procedure. The procedure read touches a path an
    # attacker may control, so the cheap local check that can refuse outright
    # runs before it -- a disabled gate must not depend on that read behaving.
    # Callers wanting the procedure level for display (task-lead-status) read
    # it themselves; admission does not owe a diagnostic it need not compute.
    enabled, reason = herdr_caps.gate_enabled(rd, repo_slug, account_id, repo_id)
    if not enabled:
        return False, reason, levels
    levels["procedure"] = herdr_caps.procedure_capability(config_dir)
    for name in ("core", "guard", "procedure"):
        level = levels[name]
        if level is None:
            return False, f"{name} advertises no usable capability", levels
        if level < herdr_caps.REQUIRED_CAPABILITY:
            return False, (
                f"{name} advertises capability {level} "
                f"below the required {herdr_caps.REQUIRED_CAPABILITY}"
            ), levels
    return True, "task-lead dispatch is admissible", levels


SYNC_MAIN_REASONS = {
    20: "not-a-worktree", 21: "detached", 22: "not-on-branch", 23: "no-upstream",
    24: "fetch-failed", 25: "ahead", 26: "diverged", 27: "dirty",
    28: "ff-refused", 29: "inspect-error",
}
SYNC_MAIN_TIMEOUT = 120
# Paths `update --ai` consumes; a hand list, so a new installer input outside
# it under-reports and `update`'s staleness notice is the fallback.
UPDATE_AI_PREFIXES = ("install/", "herdr/", "codex/")
UPDATE_AI_FILES = ("claude/settings.json.tmpl",)


def _sync_main_head(checkout):
    try:
        return context_git(checkout, "rev-parse", "HEAD")
    except (OSError, subprocess.SubprocessError):
        return None


def sync_main(repo_path, branch):
    """Fast-forward the primary worktree through repo-sync.sh; (result, exit code)."""
    context = repository_context(repo_path)
    result = {"branch": branch, "checkout": context["primary_root"], "detail": "",
              "new_head": None, "old_head": None, "reason": "", "synced": False,
              "update_ai": False, "update_ai_paths": []}
    if not context["primary_known"]:
        result["reason"] = "no-primary"
        return result, 0
    checkout = context["primary_root"]
    head = _sync_main_head(checkout)
    result["old_head"] = result["new_head"] = head
    try:
        lock = context_git(checkout, "rev-parse", "--path-format=absolute",
                           "--git-path", "index.lock")
    except (OSError, subprocess.SubprocessError):
        result["reason"] = "error"
        return result, 1
    if os.path.exists(lock):
        result["reason"] = "locked"
        return result, 1
    script = Path(__file__).resolve().parents[2] / "install" / "common" / "repo-sync.sh"
    if not script.is_file():
        result["reason"] = "error"
        result["detail"] = "repo-sync.sh missing"
        return result, 1
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")}
    env["GIT_TERMINAL_PROMPT"] = "0"
    # RS10: a retry overlapping a sync left running by a dead verb may fail on
    # a git lock; that is reported as a skip and the next merge syncs again.
    proc = subprocess.Popen(
        ["bash", str(script), "--require-branch", branch, checkout], env=env,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        start_new_session=True)
    try:
        out, _ = proc.communicate(timeout=SYNC_MAIN_TIMEOUT)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        result["reason"] = "timeout"
        return result, 1
    lines = [ln for ln in out.splitlines() if ln.strip()]
    result["detail"] = lines[-1][:300] if lines else ""
    code = proc.returncode
    if code in SYNC_MAIN_REASONS:
        result["reason"] = SYNC_MAIN_REASONS[code]
        return result, 0
    if code == 30:
        result["reason"] = "uncertain"
        return result, 1
    if code != 0:
        result["reason"] = "error"
        return result, 1
    live = _sync_main_head(checkout)
    result["old_head"] = result["new_head"] = live
    forwarded = re.search(r"^\[OK\] fast-forwarded ([0-9a-f]{40,64})\.\.([0-9a-f]{40,64})$",
                          out, re.M)
    if forwarded is None and "[OK] already up to date" in out:
        result["reason"] = "up-to-date"
        result["synced"] = True
        return result, 0
    if forwarded is None or live != forwarded.group(2):
        result["reason"] = "uncertain"
        return result, 1
    old, new = forwarded.groups()
    result.update(reason="synced", synced=True, old_head=old, new_head=new)
    if (Path(checkout) / "install" / "common" / "ai-update.sh").exists():
        try:
            changed = context_git(checkout, "diff", "--name-only", old, new).splitlines()
        except (OSError, subprocess.SubprocessError):
            changed = []
        paths = sorted(f for f in changed
                       if f.startswith(UPDATE_AI_PREFIXES) or f in UPDATE_AI_FILES)
        result.update(update_ai=bool(paths), update_ai_paths=paths)
    return result, 0


def main(argv=None) -> int:
    selected = _PAYLOAD_SELECTION.set(None)
    try:
        return _main(argv)
    except memory.StoreError as exc:
        print(exc)
        return exc.code
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        sys.stderr.write(f"[X] {exc}\n")
        return 2
    finally:
        _PAYLOAD_SELECTION.reset(selected)


if __name__ == "__main__":
    sys.exit(main())
