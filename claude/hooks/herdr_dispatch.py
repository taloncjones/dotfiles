#!/usr/bin/env python3
"""Fenced Herdr launch adapter for Claude and Codex workers."""

from __future__ import annotations

import ctypes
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
import time
import uuid
from pathlib import Path
from typing import Any

import agent_runtime
import herdr_bindings as bindings
import herdr_orch_core as core
from herdr_dispatch_cli import (
    fresh_codex_hook_review_required as _fresh_codex_hook_review_required,
)
from herdr_dispatch_cli import NOT_AT_SHELL, metadata_argv, result_object
from herdr_dispatch_cli import herdr_call_timeout
from herdr_dispatch_cli import prompt_state as _prompt_state
from herdr_dispatch_cli import run_herdr as _run_herdr
from herdr_dispatch_cli import same_directory as _same_directory
from herdr_dispatch_cli import validate_agent as _validate_agent
from herdr_dispatch_cli import validate_pane as _validate_pane


class DispatchError(RuntimeError):
    """A dispatch precondition or current-attempt check failed."""


PHASES = ("plan", "implement", "review", "think", "read", "mechanical", "ship")
WAKE_EVENTS = ("stopped", "blocked", "review-stopped", "completed")
AGENT_STATES = core.IDLE_AGENT_STATES
PANE_READY_ATTEMPTS = 3
# Prompt text oh-my-zsh prints in its default update mode; reminder mode never prints it.
OMZ_UPDATE_PROMPT = "Would you like to update? [Y/n]"
SHELL_READY_POLLS = 10
SHELL_READY_POLL_SECS = 0.5
# macOS MAX_CANON: a longer line pasted into a canonical-mode tty is truncated.
PANE_RUN_MAX_BYTES = 1023
EXIT_WAIT_MS = 10_000
PANE_MARKER_ENV = "HERDR_PANE_ID"
LEFTOVER_WAIT_SECS = 2
LEFTOVER_POLL_SECS = 0.1
SETTLE_POLLS = 20
SETTLE_POLL_SECS = 0.5
# Wall-clock cap per wait, so a herdr call timing out (10 s each) cannot
# stretch one wait to SETTLE_POLLS timeouts.
SETTLE_WAIT_SECS = 10
# bin/op-env: a project's 1Password-resolved credentials for Claude panes.
OP_ENV = Path(__file__).resolve().parents[2] / "bin" / "op-env"
# Ready wait for a pane that resolves op-env: its 20 s op bound plus startup.
OP_ENV_READY_WAIT_MS = 50_000
# Claude Code's /exit menu when background work is running; option 1 exits.
# Requires the numbered option, not just the phrase, so prose is never
# mistaken for the menu. Human-verify H1: the live text is untested.
BACKGROUND_EXIT_MENU_RE = re.compile(
    r"background (?:tasks?|work|process(?:es)?)\s+(?:are|is)\s+still\s+running"
    r".{0,120}?1\.\s*exit\s+anyway",
    re.IGNORECASE | re.DOTALL,
)

# Launch-time facts copied from the attempt dict onto a bound row by the first
# enrichment. Record-level keys (task_id, repo_slug, worktree, branch) are
# deliberately absent: enrich-dispatch refuses the first three.
BOUND_LAUNCH_FACTS = (
    "runtime_binary",
    "difficulty",
    "difficulty_proposed",
    "difficulty_confirmed",
    "status",
    "started_ns",
    "capture_before_sha256",
    "account_id",
    "personal",
    "launch_failed_cause",
)
CORE_CALL_TIMEOUT_SECS = 30


def _runtime_binary(runtime: str, env: dict[str, str]) -> str:
    executable = shutil.which(runtime, path=env.get("PATH", os.defpath))
    if executable is None:
        raise DispatchError(f"runtime executable is unavailable: {runtime}")
    # Keep the entry name: versioned installations often use a runtime-named
    # symlink whose resolved target has a different basename.
    try:
        entry = Path(executable)
        selected = str(entry.parent.resolve(strict=True) / entry.name)
    except (OSError, RuntimeError) as exc:
        raise DispatchError(
            f"runtime executable parent cannot be resolved: {runtime}"
        ) from exc
    if ":" in str(Path(selected).parent) or any(c in selected for c in "\r\n"):
        raise DispatchError("runtime executable cannot be bound through PATH")
    return selected


def _pane_run(herdr_cli: str, pane_id: str, line: str, env: dict[str, str]) -> None:
    if len(line.encode()) > PANE_RUN_MAX_BYTES:
        raise DispatchError("pane-prep: line-too-long")
    _run_herdr(herdr_cli, ["pane", "run", pane_id, line], env=env, json_result=False)


def _wait_marker(herdr_cli, pane_id, marker, timeout_ms, env) -> dict[str, Any]:
    observed = _run_herdr(
        herdr_cli,
        ["pane", "wait-output", pane_id, "--match", marker,
         "--timeout", str(timeout_ms), "--source", "recent-unwrapped"],
        env=env,
        timeout_secs=timeout_ms / 1000 + 5,
    )
    if (
        observed.get("type") != "output_matched"
        or observed.get("pane_id") != pane_id
        or observed.get("matched_line") != marker
    ):
        raise DispatchError("target pane account environment probe was not current")
    return observed


def _split_marker_line(marker: str) -> str:
    # Printed in two halves so the command echo never contains the marker.
    half = len(marker) // 2
    return f"printf '%s%s\\n' {shlex.quote(marker[:half])} {shlex.quote(marker[half:])}"


def _wait_for_shell(herdr_cli: str, pane_id: str, env: dict[str, str]) -> None:
    marker = f"HERDR_SHELL_{uuid.uuid4().hex[:16]}"
    _pane_run(herdr_cli, pane_id, _split_marker_line(marker), env)
    for _ in range(PANE_READY_ATTEMPTS):
        try:
            _wait_marker(herdr_cli, pane_id, marker, 5000, env)
            return
        except DispatchError:
            continue
    try:
        text = _run_herdr(
            herdr_cli,
            ["pane", "read", pane_id, "--source", "recent-unwrapped", "--lines", "40"],
            env=env,
            json_result=False,
        )
    except DispatchError:
        text = ""
    if isinstance(text, str) and OMZ_UPDATE_PROMPT in text:
        raise DispatchError("pane-prep: shell-not-ready: omz-update-prompt")
    raise DispatchError("pane-prep: shell-not-ready")


def _await_pane_shell(
    herdr_cli: str, pane_id: str, workspace_id: str, cwd: Path, env: dict[str, str]
) -> None:
    """Retry the entry pane check while a fresh split pane's shell starts."""
    for attempt in range(SHELL_READY_POLLS):
        try:
            _validate_pane(herdr_cli, pane_id, workspace_id, cwd, env)
            return
        except DispatchError as exc:
            if str(exc) != NOT_AT_SHELL or attempt == SHELL_READY_POLLS - 1:
                raise
        time.sleep(SHELL_READY_POLL_SECS)


def _op_env_prep_line(cwd: str | os.PathLike[str], env: dict[str, str]) -> str | None:
    """Prep line that loads the project's op-env exports, or None without op.env."""
    try:
        located = subprocess.run(
            [str(OP_ENV), "locate", "--cwd", str(cwd)],
            env=env, capture_output=True, text=True, timeout=10, check=False,
        ).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    if not located:
        return None
    return 'eval "$(' + shlex.join([str(OP_ENV), "shell-exports", "--cwd", str(cwd)]) + ')"'


def _bind_pane_environment(
    herdr_cli: str,
    pane_id: str,
    workspace_id: str,
    cwd: str | os.PathLike[str],
    scope: dict,
    env: dict[str, str],
    *,
    prep_dir: Path,
    personal: bool = False,
    runtime: str | None = None,
    runtime_binary: str | None = None,
) -> None:
    launch_env = scope.get("launch_env")
    if not isinstance(launch_env, dict) or len(launch_env) > 4:
        raise DispatchError("account launch environment is invalid")
    account_id = scope.get("account_id")
    if not isinstance(account_id, str) or not account_id:
        raise DispatchError("account identity is invalid")
    if any(
        key
        not in (
            "CLAUDE_CONFIG_DIR",
            "CODEX_HOME",
            "CLAUDE_PERSONAL_ONLY",
            "WORKFLOW_PERSONAL_ACCOUNT",
        )
        or value is not None
        and not isinstance(value, str)
        for key, value in launch_env.items()
    ):
        raise DispatchError("account launch environment is invalid")

    bindings = {
        **launch_env,
        "HERDR_PERSONAL": "1" if personal else "0",
        "HERDR_ACCOUNT_ID": account_id,
    }
    token = f"HERDR_ACCOUNT_{uuid.uuid4().hex}"
    ready_marker = f"HERDR_READY_{uuid.uuid4().hex[:16]}"
    marker_split = len(ready_marker) // 2
    assignments = [
        f"unset {key}" if value is None else f"export {key}={shlex.quote(value)}"
        for key, value in bindings.items()
    ]
    probes = [
        f"printf '{token}:{key}=%s\\n' \"${{{key}-__UNSET__}}\"" for key in bindings
    ]
    if runtime is not None or runtime_binary is not None:
        if (
            runtime not in ("claude", "codex")
            or not isinstance(runtime_binary, str)
            or not Path(runtime_binary).is_absolute()
            or Path(runtime_binary).name != runtime
            or ":" in str(Path(runtime_binary).parent)
            or any(c in runtime_binary for c in "\r\n")
        ):
            raise DispatchError("runtime executable binding is invalid")
        # Herd's agent-start protocol fixes argv[0] to the runtime name.
        # Bypass wrappers in this owned idle task pane, then verify the exact
        # entry that its shell will resolve. Persistent shell files are untouched.
        assignments.extend(
            [
                f"unset -f '{runtime}' 2>/dev/null || :",
                f"unalias '{runtime}' 2>/dev/null || :",
                f'export PATH={shlex.quote(str(Path(runtime_binary).parent))}:"$PATH"',
                # The gh shim goes in front of the runtime dir, which can hold
                # the real gh (agent_runtime.arm_gh_shim, gh_post_shim.py).
                f'export PATH={shlex.quote(str(agent_runtime.GH_SHIM_DIR))}:"$PATH"',
                f'export BASH_ENV="${{BASH_ENV:-{agent_runtime.GH_SHIM_ANCHOR}}}"',
                "hash -r",
            ]
        )
        probes.append(
            f"printf '{token}:RUNTIME_BINARY=%s\\n' \"$(command -v '{runtime}')\""
        )
        probes.append(f"printf '{token}:GH=%s\\n' \"$(command -v gh)\"")
    # Only command text enters the prep script; values stay in the pane shell.
    # Codex shells drop exported variables (spec F18), so Claude panes only.
    ready_wait_ms = 10_000
    if runtime == "claude":
        op_env_line = _op_env_prep_line(cwd, env)
        if op_env_line is not None:
            assignments.append(op_env_line)
            ready_wait_ms = OP_ENV_READY_WAIT_MS
    ready_probe = _split_marker_line(ready_marker)
    stage = "shell-not-ready"
    script = None
    try:
        _wait_for_shell(herdr_cli, pane_id, env)
        stage = "script-write"
        prep_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        script = prep_dir / f"{uuid.uuid4().hex}.sh"
        fd = os.open(script, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as stream:
            stream.write("\n".join([*assignments, *probes, ready_probe]) + "\n")
        stage = "script-source"
        _pane_run(herdr_cli, pane_id, f". {shlex.quote(str(script))}", env)
        stage = "environment-probe"
        observed = _wait_marker(herdr_cli, pane_id, ready_marker, ready_wait_ms, env)
        stage = "script-cleanup"
        script.unlink(missing_ok=True)
        script = None
        stage = "environment-mismatch"
        read = observed.get("read") if isinstance(observed, dict) else None
        text = read.get("text") if isinstance(read, dict) else None
        expected = {
            f"{token}:{key}={'__UNSET__' if value is None else value}"
            for key, value in bindings.items()
        }
        expected.add(ready_marker)
        if runtime_binary is not None:
            expected.add(f"{token}:RUNTIME_BINARY={runtime_binary}")
            expected.add(f"{token}:GH={agent_runtime.GH_SHIM_DIR / 'gh'}")
        if not isinstance(text, str) or not expected.issubset(set(text.splitlines())):
            raise DispatchError(
                "target pane account environment or runtime executable could not be verified"
            )
        stage = "pane-validate"
        _validate_pane(herdr_cli, pane_id, workspace_id, cwd, env)
    except (DispatchError, OSError) as exc:
        if script is not None:
            try:
                script.unlink(missing_ok=True)
            except OSError:
                pass  # a cleanup error must not replace the prep failure being reported
        if str(exc).startswith("pane-prep: "):
            raise
        # The caller records any pane-prep failure as a launch_failed row.
        raise DispatchError(f"pane-prep: {stage}: {exc}") from exc


def _expected_slug(repository: dict, cwd: str | os.PathLike[str]) -> str:
    provider = agent_runtime._workflow_context_module()
    try:
        remote = provider.git(cwd, "remote", "get-url", "origin")
    except subprocess.SubprocessError:
        remote = ""
    return core.repo_slug(remote, repository["common_dir"])


def _payload_repo_dir(scope: dict, repo_slug: str) -> Path:
    return core.account_payload_root(scope) / "herdr-orch" / repo_slug


def _read_json(path: Path, label: str) -> Any:
    provider = agent_runtime._workflow_context_module()
    try:
        parent, name = provider.open_state_parent(path)
        try:
            fd = os.open(
                name,
                os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0),
                dir_fd=parent,
            )
        finally:
            os.close(parent)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("not a regular file")
            with os.fdopen(fd) as stream:
                content = stream.read(2_000_001)
            if len(content) > 2_000_000:
                raise OSError("record exceeds size limit")
        except BaseException:
            try:
                os.close(fd)
            except OSError:
                pass
            raise
        return json.loads(content)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        raise DispatchError(f"{label} is missing or unreadable") from exc


def _read_task(path: Path, task_id: str) -> dict[str, Any]:
    task = _read_json(path, "task record")
    if not isinstance(task, dict) or task.get("task_id") != task_id:
        raise DispatchError("task record does not match the requested task")
    workers = task.get("workers", [])
    if not isinstance(workers, list):
        raise DispatchError("task workers must be a list")
    return task


def _validate_task_context(
    task: dict[str, Any], repository: dict, repo_slug: str
) -> None:
    if (
        task.get("repo_slug") != repo_slug
        or not _same_directory(task.get("worktree"), repository["root"])
        or task.get("branch") != repository["branch"]
        or not isinstance(task.get("base_sha"), str)
        or not core.SHA40_RE.fullmatch(task["base_sha"])
    ):
        raise DispatchError("task does not match the designated worktree and branch")


def _check_todo_ready(
    task: dict[str, Any],
    cwd: str | os.PathLike[str],
    cli: str | os.PathLike[str],
    env: dict[str, str],
) -> None:
    if "todo_id" not in task:
        return
    todo_id = task["todo_id"]
    if not isinstance(todo_id, str):
        raise DispatchError("persisted TODO binding is invalid")
    try:
        process = subprocess.run(
            ["bash", os.fspath(cli), "ready", todo_id, "--online"],
            cwd=cwd,
            check=False,
            capture_output=True,
            text=True,
            timeout=15,
            env=env,
        )
        result = json.loads(process.stdout)
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
        raise DispatchError("TODO readiness check failed") from exc
    valid = (
        isinstance(result, dict)
        and result.get("task_id") == todo_id
        and isinstance(result.get("ready"), bool)
        and isinstance(result.get("dependencies"), list)
        and all(
            isinstance(item, dict)
            and set(item) == {"ref", "state"}
            and all(isinstance(item[key], str) for key in ("ref", "state"))
            for item in result.get("dependencies", [])
        )
    )
    if not valid or process.returncode not in (0, 2, 3):
        raise DispatchError("TODO readiness result is invalid")
    if process.returncode != 0 or result["ready"] is not True:
        raise DispatchError("TODO dependencies are not ready")


def _done_bytes(rd: Path, task_id: str) -> bytes | None:
    """Bytes of the task's done record, or None when missing or unreadable."""
    try:
        return core.read_payload_bytes(rd / "tasks" / f"{task_id}.done.json")
    except (OSError, ValueError):
        return None


def _refuse_superseding_late_done(rd, task, updated, task_id, phase, seen):
    """Refuse a reserve whose new row would supersede a done record that landed after `seen`."""
    raw = _done_bytes(rd, task_id)
    if raw is None or raw == seen:
        return
    try:
        done = json.loads(raw)
    except ValueError:
        return
    if not isinstance(done, dict) or done.get("phase") not in ("plan", "implement"):
        return
    row = core.latest_native_attempt(task, done["phase"])
    if row is None or row.get("launch_id") != done.get("launch_id"):
        return
    workspace = done.get("workspace_id")
    if not core.attempt_matches(task, done, done["phase"], workspace):
        return
    if core.attempt_matches(updated, done, done["phase"], workspace):
        return
    path = rd / "tasks" / f"{task_id}.done.json"
    raise DispatchError(
        f"{done['phase']} launch {done['launch_id']} recorded outcome {done.get('outcome')} "
        f"in {path} after this launch read the task; a {phase} launch would supersede "
        f"that record and the check-in would never act on it. Run the check-in again "
        f"and launch only if it still asks for one")


def _write_attempt(
    rd: Path,
    task_id: str,
    session: str,
    fence: int,
    repository: dict,
    scope: dict,
    repo_slug: str,
    attempt: dict[str, Any],
    todo_binding: tuple[bool, Any],
    done_seen: bytes | None,
) -> dict[str, Any]:
    task_path = rd / "tasks" / f"{task_id}.json"
    with core.owner_transaction(
        rd,
        session,
        fence,
        context=repository,
        scope=scope,
        expected_slug=repo_slug,
    ):
        task = _read_task(task_path, task_id)
        _validate_task_context(task, repository, repo_slug)
        if ("todo_id" in task, task.get("todo_id")) != todo_binding:
            raise DispatchError("persisted TODO binding changed before dispatch")
        workers = [*task.get("workers", []), attempt]
        updated = {**task, "workers": workers}
        _refuse_superseding_late_done(
            rd, task, updated, task_id, attempt["phase"], done_seen)
        core.write_json_atomic(task_path, updated)
        return updated


def _live_agent_status(result: Any, agent: str, runtime: str, pane_id: str) -> str | None:
    """Read agent_status from an `agent get` reply, or None if it is not ours.

    Deliberately not `_validate_agent`: that helper requires an idle (or, for
    reprompt, done) interactive-ready agent, which is the pre-launch contract
    and the exact inverse of what a post-prompt reconciliation has to accept.
    """
    if not isinstance(result, dict) or result.get("type") not in (
        "agent_info",
        "agent_started",
    ):
        return None
    embedded = result.get("agent")
    record = embedded if isinstance(embedded, dict) else result
    if (
        record.get("name") != agent
        or record.get("agent") != runtime
        or record.get("pane_id") != pane_id
    ):
        return None
    status = record.get("agent_status")
    return status if isinstance(status, str) else None


def _update_attempt(
    rd: Path,
    task_id: str,
    session: str,
    fence: int,
    repository: dict,
    scope: dict,
    repo_slug: str,
    launch_id: str,
    **updates: Any,
) -> dict[str, Any]:
    task_path = rd / "tasks" / f"{task_id}.json"
    with core.owner_transaction(
        rd,
        session,
        fence,
        context=repository,
        scope=scope,
        expected_slug=repo_slug,
    ):
        task = _read_task(task_path, task_id)
        _validate_task_context(task, repository, repo_slug)
        workers = task.get("workers", [])
        if not workers or not isinstance(workers[-1], dict):
            raise DispatchError("current task has no launch attempt")
        if workers[-1].get("launch_id") != launch_id:
            raise DispatchError("readiness does not belong to the current attempt")
        updated = {**workers[-1], **updates}
        core.write_json_atomic(task_path, {**task, "workers": [*workers[:-1], updated]})
        return updated


class _LauncherRecords:
    """Launcher-scope attempt writer: the in-process owner-transaction path."""

    def __init__(self, rd, task_id, session, fence, repository, scope, repo_slug,
                 todo_binding, done_seen):
        self.rd = rd
        self.done_seen = done_seen
        self.task_id = task_id
        self.session = session
        self.fence = fence
        self.repository = repository
        self.scope = scope
        self.repo_slug = repo_slug
        self.todo_binding = todo_binding

    def reserve(self, attempt: dict[str, Any]) -> dict[str, Any]:
        try:
            return _write_attempt(
                self.rd, self.task_id, self.session, self.fence, self.repository,
                self.scope, self.repo_slug, attempt, self.todo_binding, self.done_seen,
            )
        except ValueError as exc:
            # owner_transaction refuses a stale or foreign fence with a bare
            # ValueError; the adapter's callers only handle DispatchError.
            raise DispatchError(f"launcher record write refused: {exc}") from exc

    def update(self, launch_id: str, **fields: Any) -> dict[str, Any]:
        try:
            return _update_attempt(
                self.rd, self.task_id, self.session, self.fence, self.repository,
                self.scope, self.repo_slug, launch_id, **fields,
            )
        except ValueError as exc:
            raise DispatchError(f"launcher record write refused: {exc}") from exc


class _BoundRecords:
    """Binding-scoped attempt writer: the core's reserve/enrich verbs as
    subprocesses, each followed by a read-back of the bound record.

    The adapter never writes a leads/ record itself, so the bound row keeps
    its sole-writer property (introduced only by reserve-dispatch, mutated
    only by enrich-dispatch)."""

    def __init__(self, *, rd, task_id, session, fence, repository, repo_slug,
                 binding, runtime, personal, cwd, env, todo_binding):
        self.rd = rd
        self.base = rd / "leads" / binding
        self.task_id = task_id
        self.session = session
        self.fence = fence
        self.repository = repository
        self.repo_slug = repo_slug
        self.binding = binding
        self.runtime = runtime
        self.personal = personal
        self.cwd = os.fspath(cwd)
        self.env = env
        self.todo_binding = todo_binding
        self.identity: tuple[str, ...] | None = None

    def _core(self, verb: str, *args: str) -> None:
        argv = [
            sys.executable, str(Path(core.__file__).resolve()), verb,
            "--repo-slug", self.repo_slug, "--repo-path", self.cwd,
            "--runtime", self.runtime,
        ]
        if self.personal:
            argv.append("--personal")
        argv += [
            "--session", self.session, "--fence", str(self.fence),
            "--binding", self.binding, "--task-id", self.task_id, *args,
        ]
        try:
            process = subprocess.run(
                argv, check=False, capture_output=True, text=True,
                timeout=CORE_CALL_TIMEOUT_SECS, env=self.env,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise DispatchError(
                f"bound record write failed: {verb}: {type(exc).__name__}"
            ) from exc
        if process.returncode != 0:
            lines = process.stderr.strip().splitlines() or ["no reason given"]
            raise DispatchError(f"bound record write refused: {verb}: {lines[0][:200]}")

    def _identity_args(self) -> list[str]:
        assert self.identity is not None
        launch_id, phase, _runtime, workspace_id, pane_id, source_head_sha = self.identity
        return [
            "--launch-id", launch_id, "--phase", phase,
            "--workspace-id", workspace_id, "--pane-id", pane_id,
            "--source-head-sha", source_head_sha,
        ]

    def _current(self) -> tuple[dict[str, Any], dict[str, Any]]:
        task = _read_task(self.base / "tasks" / f"{self.task_id}.json", self.task_id)
        workers = task.get("workers", [])
        row = workers[-1] if workers and isinstance(workers[-1], dict) else None
        if row is None or tuple(row.get(key) for key in core.ATTEMPT_FIELDS) != self.identity:
            raise DispatchError("bound reservation is not the current row")
        return task, row

    def reserve(self, attempt: dict[str, Any]) -> dict[str, Any]:
        self.identity = tuple(attempt[key] for key in core.ATTEMPT_FIELDS)
        route = ["--role", attempt["role"], "--agent", attempt["agent"],
                 "--model", attempt["model"]]
        if isinstance(attempt.get("effort"), str):
            route += ["--effort", attempt["effort"]]
        self._core("reserve-dispatch", *self._identity_args(), *route)
        facts = {key: attempt.get(key) for key in BOUND_LAUNCH_FACTS}
        self._core("enrich-dispatch", *self._identity_args(), "--json", json.dumps(facts))
        task, _row = self._current()
        _validate_task_context(task, self.repository, self.repo_slug)
        if ("todo_id" in task, task.get("todo_id")) != self.todo_binding:
            raise DispatchError("persisted TODO binding changed before dispatch")
        return task

    def seed(self, row: dict[str, Any]) -> None:
        """Adopt an existing bound row's identity (the reprompt path)."""
        self.identity = tuple(row[key] for key in core.ATTEMPT_FIELDS)

    def reprompts(self) -> list[dict[str, Any]]:
        """The final bound row's reprompt entries, read back from disk."""
        _task, row = self._current()
        entries = row.get("reprompts", [])
        if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
            raise DispatchError("bound reprompt history is malformed")
        return entries

    def reserve_reprompt(self, prompt_sha: str, expected_seq: int, reservation_id: str) -> None:
        self._core("reserve-reprompt", *self._identity_args(),
                   "--prompt-sha256", prompt_sha, "--expected-seq", str(expected_seq),
                   "--reservation-id", reservation_id)

    def mark_reprompt(self, reservation_id: str, status: str, prompt_state=None) -> None:
        args = ["--reservation-id", reservation_id, "--status", status]
        if prompt_state is not None and core.SHELL_SAFE_RE.fullmatch(prompt_state):
            args += ["--prompt-state", prompt_state]
        self._core("enrich-reprompt", *self._identity_args(), *args)

    def update(self, launch_id: str, **fields: Any) -> dict[str, Any]:
        if self.identity is None or launch_id != self.identity[0]:
            raise DispatchError("readiness does not belong to the current attempt")
        self._core("enrich-dispatch", *self._identity_args(), "--json", json.dumps(fields))
        _task, row = self._current()
        # task_id is a record-level key the bound row never carries; the
        # in-memory copy needs it for metadata_argv only.
        return {**row, "task_id": self.task_id}


def _read_binding_record(rd: Path, binding: Any) -> dict[str, Any]:
    if not isinstance(binding, str) or not bindings.BINDING_ID_RE.fullmatch(binding):
        raise DispatchError("invalid binding id")
    try:
        record = bindings.read_binding(rd, binding)
    except ValueError as exc:
        raise DispatchError("unknown or corrupt dispatch binding") from exc
    if record is None:
        raise DispatchError("unknown or corrupt dispatch binding")
    return record


def _check_bound_launch(record: dict[str, Any], task_id: str, repository: dict) -> None:
    if record.get("status") != "claimed":
        raise DispatchError("binding is not claimed")
    if record.get("task_id") != task_id:
        raise DispatchError("binding does not name this task")
    if not _same_directory(record.get("workspace_root"), repository["root"]):
        raise DispatchError("binding workspace does not match the launch worktree")


def _attempt_context(prompt: str, attempt: dict[str, Any]) -> str:
    return (
        f"{prompt.rstrip()}\n\nLifecycle attempt context:\n"
        "This adapter block is authoritative over conflicting lifecycle fields in the task "
        "text. The reserved attempt is "
        f"launch_id={attempt['launch_id']} phase={attempt['phase']} "
        f"runtime={attempt['runtime']} workspace_id={attempt['workspace_id']} "
        f"pane_id={attempt['pane_id']} source_head_sha={attempt['source_head_sha']}. "
    )


def _lifecycle_prompt(
    prompt: str,
    attempt: dict[str, Any],
    task: dict[str, Any],
    base: Path,
    personal: bool,
    *,
    approval_mediated: bool,
    binding: str | None = None,
) -> str:
    if attempt["phase"] == "ship":
        launch_dir = core.ship_launch_dir(base, attempt["task_id"], attempt["launch_id"])
        return (
            f"{_attempt_context(prompt, attempt)}"
            "A ship attempt publishes no emit record and runs no core emitter. "
            f"Its result is {(launch_dir / 'ship.json').resolve()}, written last as the "
            "brief directs; the director reads it by this launch_id."
        )
    suffix = "review" if attempt["phase"] == "review" else "done"
    result = (base / "tasks" / f"{attempt['task_id']}.{suffix}.json").resolve()
    emitter = Path(core.__file__).resolve()
    coordination = core.coordination.coordination_root().resolve()
    command = [
        "python3",
        str(emitter),
        f"emit-{suffix}",
        "--repo-path",
        attempt["worktree"],
        "--runtime",
        attempt["runtime"],
    ]
    if personal:
        command.append("--personal")
    command += [
        "--repo-slug",
        attempt["repo_slug"],
        "--task-id",
        attempt["task_id"],
    ]
    if binding is not None:
        command += ["--binding", binding]
    command += [
        "--workspace",
        attempt["workspace_id"],
        "--agent",
        attempt["agent"],
        "--launch-id",
        attempt["launch_id"],
        "--pane-id",
        attempt["pane_id"],
        "--source-head-sha",
        attempt["source_head_sha"],
    ]
    if suffix == "done":
        command += ["--phase", attempt["phase"], "--base-sha", task["base_sha"]]
    elif binding is not None:
        final_row = task["workers"][-1] if task.get("workers") else {}
        pin = final_row.get("review_base_sha") if isinstance(final_row, dict) else None
        if not isinstance(pin, str) or not core.SHA40_RE.fullmatch(pin):
            raise DispatchError("bound review row has no pinned review_base_sha")
        command += ["--reviewed-base-sha", pin]
    context = (
        f"{_attempt_context(prompt, attempt)}"
        f"Publish the final result only with this emitter identity: {shlex.join(command)}. "
        f"Supply only its required outcome and final-result fields. The emitter writes {result} "
        f"and its lock under {coordination}."
    )
    if binding is not None and suffix == "review":
        context += (
            " This binding-scoped review emit also requires --reviewer-session "
            "<your own session id>; append it yourself, the adapter cannot know it."
        )
    if not approval_mediated:
        return context
    return (
        f"{context}\n\nLifecycle publication authorization:\n"
        "Keep the source tree read-only. You may request approval only for the exact emitter "
        "above. Do not request other writes. If that exact emitter approval is rejected, "
        "report blocked and do not claim completion."
    )


def ship_agent_name(launch_id: str) -> str:
    """Fit a ship launch id in herdr's 32-character agent name, keeping the hex tail."""
    if len(launch_id) <= 32:
        return launch_id
    return f"{launch_id[:-13][:19]}-{launch_id[-12:]}"


def _task_label_result(rd, task_id, herdr_cli, env):
    """Relabel the task's workspace from the record on disk; never raises."""
    try:
        task = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
        label = core.task_label(task, core.task_ship_handoff(rd, task_id, task))
        return core.apply_workspace_label(task, label, herdr_cli=herdr_cli, env=env)
    except Exception as exc:  # noqa: BLE001 -- a label never changes the caller's outcome
        return {"status": "unsupported", "label": None, "workspace_id": None,
                "reason": (str(exc) or type(exc).__name__)[:200]}


def _refuse_superseding_live_review(base, task, task_id, phase, bound, herdr_cli, env):
    """Refuse a launch whose new row would supersede a live, verdict-less review."""
    if phase == "review" or phase in core.TRAILING_PHASES["review"]:
        return
    row = core.latest_native_attempt(task, "review")
    if row is None or not isinstance(row.get("agent"), str) or not row["agent"]:
        return
    if not core.attempt_matches(task, row, "review", row["workspace_id"]):
        return
    launch_id = row["launch_id"]
    if core.review_retired(task, {"launch_id": launch_id}):
        return
    stop = (f"herdr agent prompt {row['agent']} /exit, then herdr pane close "
            f"{row['pane_id']} if it stays listed")
    retire = f"append {launch_id} to retired_review_launch_ids with write-task"
    hatch = f"stop it ({stop})" if bound else f"retire it ({retire})"
    try:
        review = _sidecar(base, task_id, ".review.json")
    except DispatchError as exc:
        path = base / "tasks" / f"{task_id}.review.json"
        recheck = f"launch again, and remove {path} only if the record is still unreadable"
        repair = (f"Stop it ({stop}), {recheck}" if bound else
                  f"Retire it ({retire}) and launch again, or stop the reviewer "
                  f"if it is still listed, {recheck}")
        raise DispatchError(
            f"cannot read the review record for review {launch_id} ({exc}); "
            f"a {phase} launch would supersede it. {repair}") from exc
    if isinstance(review, dict) and review.get("launch_id") == launch_id:
        return
    try:
        agents = _agents_snapshot(herdr_cli, env)
        if any(_malformed_agent(a) for a in agents):
            raise DispatchError("malformed agent list member")
    except DispatchError as exc:
        repair = ("Restore a readable, well-formed herdr agent list and launch again; "
                  "stopping the reviewer does not clear this" if bound else
                  f"Restore a readable, well-formed herdr agent list and launch again, or {hatch}")
        raise DispatchError(
            f"cannot read herdr agent liveness for review {launch_id} "
            f"({str(exc)[:200]}); a {phase} launch would supersede it. {repair}") from exc
    if any(a.get("name") == row["agent"] and a.get("pane_id") == row["pane_id"]
           for a in agents):
        raise DispatchError(
            f"review {launch_id} is still live with no verdict; a {phase} launch would "
            f"supersede it and its emit-review would be refused. Wait for its verdict, "
            f"or {hatch} and launch again")


MEMORY_WAIT_SECS = 240
MEMORY_POLL_SECS = 10


def _read_free_pct() -> int | None:
    """Percent of memory available (macOS), or None when it cannot be read."""
    try:
        out = subprocess.run(
            ["sysctl", "-n", "kern.memorystatus_level"],
            capture_output=True, text=True, timeout=5, check=True,
        ).stdout
        return int(out.strip())
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def _hold_for_memory() -> None:
    """Wait for free memory to reach the launch floor; refuse if it never does."""
    try:
        floor = int(os.environ.get("HERDR_LAUNCH_MIN_FREE_PCT", "10"))
    except ValueError:
        floor = 10
    level = _read_free_pct()
    if level is None or level >= floor:
        return
    print(f"[INFO] memory-short: {level}% free (< {floor}%); waiting to launch",
          file=sys.stderr)
    deadline = time.monotonic() + MEMORY_WAIT_SECS
    while time.monotonic() < deadline:
        time.sleep(min(MEMORY_POLL_SECS, max(0.0, deadline - time.monotonic())))
        level = _read_free_pct()
        if level is None or level >= floor:
            return
    raise DispatchError(f"memory-short: {level}% free (< {floor}%)")


def launch(
    *,
    repo_slug: str,
    task_id: str,
    session: str,
    fence: int,
    workspace_id: str,
    pane_id: str,
    phase: str,
    agent: str,
    route: dict[str, Any],
    cwd: str | os.PathLike[str],
    sandbox: str,
    prompt: str,
    herdr_cli: str = "herdr",
    env: dict[str, str] | None = None,
    start_timeout_ms: int = 30_000,
    prompt_timeout_ms: int = 120_000,
    personal: bool = False,
    todos_cli: str | os.PathLike[str] | None = None,
    binding: str | None = None,
) -> dict[str, Any]:
    """Launch into an explicit existing shell pane and record strict provenance."""
    if phase not in PHASES:
        raise DispatchError(f"unsupported phase: {phase} (expected one of: {', '.join(PHASES)})")
    if binding is not None and phase not in core.DESCENDANT_PHASES:
        raise DispatchError("a binding-scoped launch supports only plan, implement, or review")
    if not core.valid_task_id(task_id) or not core.valid_workspace_id(workspace_id):
        raise DispatchError("invalid task or workspace identity")
    if not isinstance(prompt, str) or not prompt.strip():
        raise DispatchError("prompt must be non-empty text")
    if route.get("runtime") not in ("claude", "codex"):
        raise DispatchError("route runtime is unsupported")
    if phase == "ship" and (route["runtime"] != "claude" or sandbox != "read-only"):
        raise DispatchError("a ship launch requires the claude runtime and the read-only sandbox")
    if phase == "ship" and not core.valid_task_id(agent):
        raise DispatchError("a ship agent name must be a plain id")
    if route.get("ready") is not True:
        raise DispatchError("route is not ready")
    if route.get("difficulty") is not None and route.get("difficulty_confirmed") is not True:
        raise DispatchError("route difficulty must be confirmed")
    if isinstance(fence, bool) or not isinstance(fence, int) or fence < 1:
        raise DispatchError("fence must be a positive integer")
    for name, value in (
        ("start_timeout_ms", start_timeout_ms),
        ("prompt_timeout_ms", prompt_timeout_ms),
    ):
        if isinstance(value, bool) or not isinstance(value, int) or value < 1:
            raise DispatchError(f"{name} must be a positive integer")
    if not 3_000 < start_timeout_ms <= 300_000:
        raise DispatchError(
            "start_timeout_ms must be greater than 3000 and at most 300000"
        )

    _hold_for_memory()

    child_env = dict(os.environ if env is None else env)
    base_env = dict(child_env)
    if child_env.get("HERDR_ENV") != "1":
        raise DispatchError("launch requires a Herdr-managed environment")

    runtime = route["runtime"]
    try:
        repository, scope = agent_runtime.execution_context(cwd, runtime, personal)
    except agent_runtime.RouteError as exc:
        raise DispatchError(str(exc)) from exc
    if repo_slug != _expected_slug(repository, cwd):
        raise DispatchError("repo slug does not match repository context")
    rd = _payload_repo_dir(scope, repo_slug)
    base = rd
    if binding is not None:
        _check_bound_launch(_read_binding_record(rd, binding), task_id, repository)
        base = rd / "leads" / binding
    done_seen = _done_bytes(rd, task_id)
    pending_task = _read_task(base / "tasks" / f"{task_id}.json", task_id)
    _validate_task_context(pending_task, repository, repo_slug)
    closed = pending_task.get(core.WORKSPACE_CLOSED_KEY)
    if isinstance(closed, dict) and closed.get("workspace_id") == workspace_id:
        raise DispatchError(
            f"workspace {workspace_id} is closed: run reopen, then launch into its pane")
    if phase == "ship" and any(
            isinstance(w, dict) and w.get("pane_id") == pane_id and w.get("phase") != "ship"
            for w in pending_task.get("workers", [])):
        # Settle never closes a pane an implementer or reviewer used, so a
        # gate there would outlive its verdict.
        raise DispatchError("a ship launch needs its own pane: split one in the task workspace")
    if binding is not None and phase == "review":
        head = pending_task.get("review_head_sha")
        if not isinstance(head, str) or head != repository["head"]:
            raise DispatchError(
                "a binding-scoped review dispatch requires review_head_sha equal to HEAD"
            )
    todo_binding = ("todo_id" in pending_task, pending_task.get("todo_id"))
    if todos_cli is None:
        todos_cli = (
            Path(__file__).resolve().parents[1] / "skills/todos/scripts/todos.sh"
        )
    _refuse_superseding_live_review(
        base, pending_task, task_id, phase, binding is not None, herdr_cli, child_env)
    _check_todo_ready(pending_task, repository["root"], todos_cli, child_env)
    if binding is None:
        records = _LauncherRecords(
            rd, task_id, session, fence, repository, scope, repo_slug, todo_binding,
            done_seen,
        )
    else:
        records = _BoundRecords(
            rd=rd, task_id=task_id, session=session, fence=fence,
            repository=repository, repo_slug=repo_slug, binding=binding,
            runtime=runtime, personal=personal, cwd=cwd, env=base_env,
            todo_binding=todo_binding,
        )
    agent_runtime._apply_launch_environment(child_env, scope)
    runtime_binary = _runtime_binary(runtime, child_env)
    _await_pane_shell(herdr_cli, pane_id, workspace_id, cwd, child_env)
    launch_id = f"{agent}-{uuid.uuid4().hex[:12]}"
    if phase == "ship":
        agent = ship_agent_name(launch_id)
    started_ns = time.time_ns()
    attempt = {
        "launch_id": launch_id,
        "phase": phase,
        "runtime": runtime,
        "runtime_binary": runtime_binary,
        "workspace_id": workspace_id,
        "pane_id": pane_id,
        "source_head_sha": repository["head"],
        "task_id": task_id,
        "agent": agent,
        "role": route["role"],
        "model": route["model"],
        "effort": route["effort"],
        "difficulty": route.get("difficulty"),
        "difficulty_proposed": route.get("difficulty_proposed"),
        "difficulty_confirmed": route.get("difficulty_confirmed"),
        "status": "starting",
        "started_ns": started_ns,
        "capture_before_sha256": None,
        "account_id": scope["account_id"],
        "personal": personal,
        "repo_slug": repo_slug,
        "worktree": repository["root"],
        "branch": repository["branch"],
        "launch_failed_cause": None,
    }
    try:
        _bind_pane_environment(
            herdr_cli, pane_id, workspace_id, cwd, scope, child_env,
            prep_dir=rd / "prep", personal=personal,
            runtime=runtime, runtime_binary=runtime_binary,
        )
    except DispatchError as exc:
        if str(exc).startswith("pane-prep: "):
            # Status and cause in one write, so no row is failed without a cause.
            records.reserve({**attempt, "status": "launch_failed",
                             "launch_failed_cause": str(exc)[:200]})
        raise

    pre_capture = _run_herdr(
        herdr_cli,
        ["pane", "read", pane_id, "--source", "detection", "--lines", "200"],
        env=child_env,
        json_result=False,
    )
    assert isinstance(pre_capture, str)
    attempt["capture_before_sha256"] = hashlib.sha256(pre_capture.encode()).hexdigest()
    task = records.reserve(attempt)

    try:
        launch_route = route
        if runtime == "codex" and sandbox == "workspace-write":
            launch_route = {
                **route,
                "add_dirs": [
                    str(rd.resolve()),
                    str(core.coordination.coordination_root().resolve()),
                ],
            }
        elif runtime == "codex" and sandbox == "read-only":
            launch_route = {**route, "lifecycle_approval": "auto-review"}
        elif runtime == "claude" and sandbox == "workspace-write":
            # A worktree .todos symlink resolves outside the cwd, and auto mode
            # does not answer the resulting write prompt.
            # Only the main checkout's own .todos is granted: the link itself
            # is untrusted. Any other target is skipped before _add_dirs runs.
            todos = Path(cwd, ".todos")
            if todos.is_symlink():
                target = todos.resolve()
                canonical = (Path(repository["common_dir"]).resolve().parent / ".todos").resolve()
                existing = list(route.get("add_dirs", []))
                if (
                    target.is_dir()
                    and target == canonical
                    and str(target) not in existing
                    and len(existing) < 2
                ):
                    launch_route = {**route, "add_dirs": [*existing, str(target)]}
        native = agent_runtime.launch_argv(
            launch_route, cwd, sandbox, mode="interactive", scope=scope
        )
        start_result = _run_herdr(
            herdr_cli,
            [
                "agent",
                "start",
                agent,
                "--kind",
                runtime,
                "--pane",
                pane_id,
                "--timeout",
                str(start_timeout_ms),
                "--",
                *native[1:],
            ],
            env=child_env,
            timeout_secs=start_timeout_ms / 1000 + 5,
            json_result=True,
        )
        assert isinstance(start_result, dict)
        _validate_agent(start_result, agent, runtime, pane_id, native)
        current = _run_herdr(
            herdr_cli,
            ["agent", "get", agent],
            env=child_env,
            json_result=True,
        )
        assert isinstance(current, dict)
        _validate_agent(current, agent, runtime, pane_id)
        post_capture = _run_herdr(
            herdr_cli,
            ["pane", "read", pane_id, "--source", "detection", "--lines", "200"],
            env=child_env,
            json_result=False,
        )
        assert isinstance(post_capture, str)
        if post_capture == pre_capture:
            raise DispatchError("post-launch capture has no fresh readiness boundary")
        capture_after_sha256 = hashlib.sha256(post_capture.encode()).hexdigest()
        if runtime == "codex" and _fresh_codex_hook_review_required(
            pre_capture, post_capture
        ):
            records.update(
                launch_id,
                status="blocked",
                blocked_reason="codex-hook-review-required",
                capture_after_sha256=capture_after_sha256,
            )
            return {
                "status": "blocked",
                "reason": "codex-hook-review-required",
                "launch_id": launch_id,
                "prompt_state": None,
                "completion_candidate": False,
                "completion_authoritative": False,
                "observed_model": None,
                "observed_effort": None,
                "observation": "fresh-native-hook-review-modal",
                "strict_ready": False,
                "presentation": {
                    "status": "not-attempted",
                    "reason": "blocked-before-prompt",
                },
            }
        identity = _runtime_identity(herdr_cli, pane_id, runtime, child_env)
        records.update(
            launch_id,
            status="ready",
            capture_after_sha256=capture_after_sha256,
            runtime_pid=identity and identity["pid"],
            runtime_started_ns=identity and identity["started_ns"],
        )
        launch_prompt = _lifecycle_prompt(
            prompt,
            attempt,
            task,
            base,
            personal,
            approval_mediated=runtime == "codex" and sandbox == "read-only",
            binding=binding,
        )
        # The reconciled region spans the prompt AND its reply parsing. A
        # --wait failure does not mean the prompt was not accepted, so the
        # agent is observed once before the attempt is called a failure.
        # _prompt_state must be inside: it binds prompt_state for both
        # branches, and it keeps an unexpected reply shape reconcilable
        # instead of fatal.
        try:
            prompt_result = _run_herdr(
                herdr_cli,
                [
                    "agent",
                    "prompt",
                    agent,
                    launch_prompt,
                    "--wait",
                    # Bound the wait to acceptance. herdr's default predicate
                    # is idle|done|blocked -- the first turn FINISHING -- so
                    # without --until a normally-long first turn times out and
                    # a live, briefed worker is recorded launch_failed.
                    "--until",
                    "working",
                    "--until",
                    "blocked",
                    "--timeout",
                    str(prompt_timeout_ms),
                ],
                env=child_env,
                timeout_secs=prompt_timeout_ms / 1000 + 5,
                json_result=True,
            )
            assert isinstance(prompt_result, dict)
            prompt_state = _prompt_state(prompt_result)
            prompt_wait = "accepted"
            prompt_wait_cause = None
        except DispatchError as exc:
            # A --wait failure is not proof the prompt was refused: it covers a
            # timeout, a transport fault, and an unexpected reply alike. Ask the
            # agent once. Only a live agent rescues the attempt; the re-poll's
            # own failure is swallowed so the recorded error stays the prompt's.
            # agent_blocked is herdr stating it refused the submission before
            # writing any input: delivery is PROVABLY absent, so no observation
            # can rescue it. Checked before polling, because an agent that
            # unblocks and starts an unrelated turn would otherwise read as
            # live. Matches the code result_object appends.
            if str(exc).endswith(": agent_blocked"):
                raise
            observed = None
            try:
                polled = _run_herdr(
                    herdr_cli,
                    ["agent", "get", agent],
                    env=child_env,
                    json_result=True,
                )
                observed = _live_agent_status(polled, agent, runtime, pane_id)
            except DispatchError:
                observed = None
            # Readiness proved the agent idle, so only a turn that began after
            # it can show working or done -- either way the brief landed.
            #
            # `blocked` is NOT accepted here, even though the wait itself may
            # match it. herdr refuses a submission to an already-blocked agent
            # with agent_blocked BEFORE writing any input, and `agent get`
            # cannot tell that refusal apart from a brief that was delivered
            # and then hit a permission prompt. Recording the refusal as
            # launched would strand a phantom worker the controller waits on
            # forever. On the accepted path the agent_prompted envelope proves
            # delivery, so `--until blocked` stays correct there.
            if observed not in ("working", "done"):
                raise
            prompt_state = observed
            prompt_wait = "late-ready"
            # Keep WHY the wait failed: late-ready alone cannot distinguish a
            # benign timeout from a transport fault or an unexpected reply.
            # Bounded because a nonzero exit carries herdr's whole stderr and
            # this string is persisted into the shared task record.
            prompt_wait_cause = str(exc)[:200]
        final_attempt = records.update(
            launch_id,
            status="launched",
            prompt_state=prompt_state,
            prompt_wait=prompt_wait,
            prompt_wait_cause=prompt_wait_cause,
        )
        metadata = metadata_argv(final_attempt, "working", started_ns)
        try:
            _run_herdr(
                herdr_cli,
                metadata[1:],
                env=child_env,
                json_result=False,
            )
            presentation = {"status": "applied", "reason": None}
        except DispatchError as exc:
            presentation = {"status": "unsupported", "reason": str(exc)}
    except DispatchError:
        try:
            records.update(launch_id, status="launch_failed")
        except DispatchError:
            pass
        raise

    # Outside the try above: a label failure must never record launch_failed.
    if binding is not None:
        label = {"status": "skipped", "label": None, "workspace_id": None,
                 "reason": "lead-scope"}
    else:
        try:
            with core.owner_transaction(rd, session, fence, context=repository,
                                        scope=scope, expected_slug=repo_slug):
                label = _task_label_result(rd, task_id, herdr_cli, child_env)
        except Exception as exc:  # noqa: BLE001 -- a stale fence only loses the label
            label = {"status": "unsupported", "label": None, "workspace_id": None,
                     "reason": (str(exc) or type(exc).__name__)[:200]}

    inspected = inspect(
        repo_slug,
        task_id,
        phase,
        workspace_id,
        cwd=cwd,
        runtime=runtime,
        personal=personal,
        binding=binding,
    )
    candidate = inspected["completion_candidate"]
    return {
        "status": "launched",
        "launch_id": launch_id,
        "prompt_state": prompt_state,
        "prompt_wait": prompt_wait,
        "prompt_wait_cause": prompt_wait_cause,
        "completion_candidate": candidate,
        "completion_authoritative": False,
        "observed_model": None,
        "observed_effort": None,
        "observation": "not-exposed-by-herdr-agent-metadata",
        "strict_ready": False,
        "presentation": presentation,
        "label": label,
    }


def inspect(
    repo_slug: str,
    task_id: str,
    phase: str,
    workspace_id: str,
    *,
    cwd: str | os.PathLike[str],
    runtime: str = "claude",
    personal: bool = False,
    binding: str | None = None,
) -> dict[str, Any]:
    """Inspect current attempt provenance without treating pane state as completion."""
    if (
        not core.valid_repo_slug(repo_slug)
        or not core.valid_task_id(task_id)
        or phase not in PHASES
        or not core.valid_workspace_id(workspace_id)
    ):
        raise DispatchError("invalid inspect identity")
    try:
        repository, scope = agent_runtime.execution_context(cwd, runtime, personal)
    except agent_runtime.RouteError as exc:
        raise DispatchError(str(exc)) from exc
    if repo_slug != _expected_slug(repository, cwd):
        raise DispatchError("repo slug does not match repository context")
    rd = _payload_repo_dir(scope, repo_slug)
    base = rd
    if binding is not None:
        _read_binding_record(rd, binding)
        base = rd / "leads" / binding
    task = _read_task(base / "tasks" / f"{task_id}.json", task_id)
    _validate_task_context(task, repository, repo_slug)
    workers = task.get("workers", [])
    matches = [
        worker
        for worker in workers
        if isinstance(worker, dict) and worker.get("phase") == phase
    ]
    attempt = matches[-1] if matches else None
    suffix = "review" if phase == "review" else "done"
    result_path = base / "tasks" / f"{task_id}.{suffix}.json"
    try:
        result = _read_json(result_path, "attempt result")
    except DispatchError:
        result = None
    result_matches = isinstance(result, dict) and core.attempt_matches(
        task, result, phase, workspace_id
    )
    candidate = result_matches and result.get("outcome") in ("completed", "approved")
    return {
        "task_id": task_id,
        "phase": phase,
        "current_attempt": attempt,
        "result_matches_attempt": result_matches,
        "result_outcome": result.get("outcome") if isinstance(result, dict) else None,
        "completion_candidate": candidate,
        "completion_authoritative": False,
        "strict_ready": bool(attempt)
        and attempt.get("status") in ("ready", "launched")
        and attempt.get("observed_model") is not None
        and attempt.get("observed_effort") is not None,
    }


def wake(
    thread_id: str,
    *,
    event: str,
    repo_slug: str,
    workspace_id: str,
    queue_validated: bool = False,
) -> dict[str, str]:
    """Refuse native queue use until its pinned-thread behavior is smoke-tested."""
    try:
        uuid.UUID(thread_id)
    except (ValueError, AttributeError) as exc:
        raise DispatchError("thread ID must be a UUID") from exc
    if event not in WAKE_EVENTS:
        raise DispatchError("wake event is outside the closed vocabulary")
    if not core.valid_repo_slug(repo_slug) or not core.valid_workspace_id(workspace_id):
        raise DispatchError("wake metadata identity is invalid")
    if not queue_validated:
        return {
            "status": "unsupported",
            "reason": "native-queue-not-smoke-validated",
            "fallback": "bounded-watch",
        }
    return {
        "status": "unsupported",
        "reason": "native-queue-adapter-unavailable",
        "fallback": "bounded-watch",
    }


REPROMPT_OBSERVATION = "session-identity-not-exposed-by-herdr"


class _RejectedDelivery(DispatchError):
    """The reprompt was PROVABLY not accepted: the delivery process never ran.

    Only this pre-acceptance signal is retry-safe. A nonzero exit, timeout, or
    malformed reply can each occur AFTER the prompt was accepted (--wait), so
    they are classified uncertain, never retry-safe.
    """


def _find_current_target(task, launch_id, phase, workspace_id, runtime):
    workers = task.get("workers", [])
    if not isinstance(workers, list):
        raise DispatchError("task workers must be a list")
    target = next(
        (w for w in workers
         if isinstance(w, dict) and w.get("launch_id") == launch_id),
        None,
    )
    if target is None:
        raise DispatchError("named launch is not present in the task record")
    matching = [w for w in workers if isinstance(w, dict) and w.get("phase") == phase]
    if not matching or matching[-1] is not target:
        raise DispatchError("named launch is no longer the current attempt for its phase")
    if target.get("status") != "launched":
        raise DispatchError("named launch is not a live launched attempt")
    if target.get("runtime") != runtime:
        raise DispatchError("named launch runtime does not match")
    if target.get("workspace_id") != workspace_id:
        raise DispatchError("named launch workspace does not match")
    for key in ("pane_id", "agent"):
        if not isinstance(target.get(key), str) or not target[key]:
            raise DispatchError("named launch lacks pane or agent identity")
    return target


def _write_target_reprompts(task, task_path, launch_id, reprompts):
    workers = task.get("workers", [])
    new_workers = []
    replaced = False
    for worker in workers:
        if (
            isinstance(worker, dict)
            and worker.get("launch_id") == launch_id
            and not replaced
        ):
            new_workers.append({**worker, "reprompts": reprompts})
            replaced = True
        else:
            new_workers.append(worker)
    if not replaced:
        raise DispatchError("named launch vanished before write")
    core.write_json_atomic(task_path, {**task, "workers": new_workers})


def _set_reprompt_status(task, task_path, launch_id, seq, status, prompt_state):
    """Update reprompt entry `seq` using an already-read `task` (call inside an
    open owner transaction)."""
    target = next(
        (w for w in task.get("workers", [])
         if isinstance(w, dict) and w.get("launch_id") == launch_id),
        None,
    )
    if target is None:
        raise DispatchError("named launch vanished before recording")
    reprompts = list(target.get("reprompts", []))
    if seq >= len(reprompts) or not isinstance(reprompts[seq], dict):
        raise DispatchError("reprompt record entry missing")
    entry = {**reprompts[seq], "status": status}
    if prompt_state is not None:
        entry["prompt_state"] = prompt_state
    reprompts[seq] = entry
    _write_target_reprompts(task, task_path, launch_id, reprompts)


def _mark_reprompt(rd, task_id, session, fence, repository, scope, repo_slug,
                   launch_id, seq, *, status, prompt_state=None, best_effort=False):
    """Open a fresh owner transaction to set a reprompt entry's status."""
    task_path = rd / "tasks" / f"{task_id}.json"
    try:
        with core.owner_transaction(
            rd, session, fence, context=repository, scope=scope,
            expected_slug=repo_slug,
        ):
            task = _read_task(task_path, task_id)
            _set_reprompt_status(task, task_path, launch_id, seq, status, prompt_state)
    except (DispatchError, OSError, ValueError):
        if best_effort:
            return
        raise


def _deliver_reprompt(herdr_cli, agent, prompt, prompt_timeout_ms, env):
    """Deliver one turn; classify into (delivered,state) | (uncertain,None) |
    raise _RejectedDelivery (provable pre-acceptance rejection only).

    Only a process-CREATION failure (FileNotFoundError/PermissionError -- the
    delivery binary never ran) is retry-safe rejection. A timeout, a nonzero
    exit, any other OSError (which may arise while communicating AFTER the child
    started), a decode failure, or a malformed/non-`agent_prompted` reply are
    all uncertain -- the turn may have been accepted, so never resend.
    Output is captured as bytes and decoded explicitly so invalid UTF-8 cannot
    escape as a ValueError that a caller might mistake for a pre-delivery fault.
    """
    argv = ["agent", "prompt", agent, prompt, "--wait",
            "--until", "working", "--until", "blocked",
            "--timeout", str(prompt_timeout_ms)]
    # The invariant: the ONLY provably-retry-safe outcome is a process-CREATION
    # failure (the delivery binary never ran). Once the process has started,
    # every failure -- timeout, communication error, nonzero exit, undecodable
    # or unparseable output, or a non-agent_prompted reply -- is uncertain,
    # because the turn may already have been accepted. Never resend an uncertain.
    try:
        process = subprocess.run(
            [herdr_cli, *argv], env=env, check=False, capture_output=True,
            timeout=herdr_call_timeout(prompt_timeout_ms / 1000 + 5, env),
        )
    except (FileNotFoundError, PermissionError) as exc:
        raise _RejectedDelivery("reprompt delivery could not start") from exc
    except (subprocess.TimeoutExpired, OSError):
        return ("uncertain", None)  # started; outcome unknown
    if process.returncode != 0:
        return ("uncertain", None)
    try:
        stdout = process.stdout.decode("utf-8")
        result = result_object(stdout, "Herdr agent prompt")
        prompted = result.get("type") == "agent_prompted"
    except (DispatchError, ValueError, AttributeError):
        # Any failure to read a clean reply: the turn may have landed.
        return ("uncertain", None)
    if not prompted:
        return ("uncertain", None)
    return ("delivered", _prompt_state(result))


def _entry_by_reservation(records, reservation_id):
    return next((e for e in records.reprompts()
                 if e.get("reservation_id") == reservation_id), None)


def _bound_reprompt_result(launch_id, phase, status, entry_seq, state):
    return {"status": status, "launch_id": launch_id, "phase": phase,
            "reprompt_seq": entry_seq, "prompt_state": state,
            "observation": REPROMPT_OBSERVATION}


def _reprompt_bound(*, rd, repository, repo_slug, binding, task_id, session, fence,
                    workspace_id, launch_id, phase, cwd, prompt, runtime, herdr_cli,
                    env, prompt_timeout_ms, personal):
    """Bound reprompt: probe, reserve through the core, deliver with no lock
    held, record the outcome through the core. See task-leads.md."""
    _check_bound_launch(_read_binding_record(rd, binding), task_id, repository)
    base = rd / "leads" / binding
    task = _read_task(base / "tasks" / f"{task_id}.json", task_id)
    _validate_task_context(task, repository, repo_slug)
    workers = task.get("workers", [])
    if (not isinstance(workers, list) or not workers
            or not isinstance(workers[-1], dict)
            or workers[-1].get("launch_id") != launch_id):
        raise DispatchError("named launch is not the final bound attempt; re-dispatch instead")
    target = _find_current_target(task, launch_id, phase, workspace_id, runtime)
    if target.get("exit_requested"):
        raise DispatchError("exit was requested for this launch; relaunch for further work")
    entries = target.get("reprompts", [])
    if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
        raise DispatchError("bound reprompt history is malformed")
    if any(e.get("status") in ("starting", "uncertain") for e in entries):
        raise DispatchError("a prior reprompt on this launch is unresolved; re-dispatch")
    expected_seq = len(entries)
    reservation_id = uuid.uuid4().hex
    prompt_sha = hashlib.sha256(prompt.encode()).hexdigest()
    agent = target["agent"]

    records = _BoundRecords(
        rd=rd, task_id=task_id, session=session, fence=fence, repository=repository,
        repo_slug=repo_slug, binding=binding, runtime=runtime, personal=personal,
        cwd=cwd, env=env, todo_binding=("todo_id" in task, task.get("todo_id")),
    )
    records.seed(target)

    # Probe before reserving: started_ns is then stamped after the worker was
    # seen idle, so a done record from the previous turn cannot settle this one.
    try:
        current = _run_herdr(herdr_cli, ["agent", "get", agent], env=env, json_result=True)
        assert isinstance(current, dict)
        _validate_agent(current, agent, runtime, target["pane_id"], states=AGENT_STATES)
    except (DispatchError, OSError, ValueError) as exc:
        if isinstance(exc, DispatchError):
            raise
        raise DispatchError(f"reprompt could not confirm the live agent: {exc}") from exc

    reserve_error = None
    try:
        records.reserve_reprompt(prompt_sha, expected_seq, reservation_id)
    except DispatchError as exc:
        reserve_error = exc
    try:
        entry = _entry_by_reservation(records, reservation_id)
    except DispatchError:
        entry = None
    if reserve_error is not None:
        if entry is not None:
            try:
                records.mark_reprompt(reservation_id, "failed")
            except DispatchError:
                pass
        raise reserve_error
    if entry is None or entry.get("status") != "starting":
        raise DispatchError("reprompt reservation could not be confirmed; nothing was sent")
    seq = entry["seq"]

    try:
        outcome, state = _deliver_reprompt(herdr_cli, agent, prompt, prompt_timeout_ms, env)
    except _RejectedDelivery:
        try:
            records.mark_reprompt(reservation_id, "failed")
        except DispatchError:
            pass
        raise DispatchError("reprompt delivery was rejected before acceptance")

    recorded = "delivered" if outcome == "delivered" else "uncertain"
    try:
        records.mark_reprompt(reservation_id, recorded, state)
    except DispatchError:
        # The write may have committed with its acknowledgment lost, or been
        # refused (lease lost, binding revoked). Read the entry back by id.
        try:
            entry = _entry_by_reservation(records, reservation_id)
        except DispatchError:
            entry = None
        if entry is not None and entry.get("status") != "starting":
            recorded = entry["status"]
            state = entry.get("prompt_state", state)
        else:
            recorded = "delivered-unrecorded" if outcome == "delivered" else "uncertain"
            try:
                records.mark_reprompt(reservation_id, recorded, state)
            except DispatchError:
                pass
    status = "reprompted" if recorded == "delivered" else recorded
    return _bound_reprompt_result(launch_id, phase, status, seq, state)


def reprompt(*, repo_slug, task_id, session, fence, workspace_id, launch_id,
             phase, cwd, prompt, runtime="claude", herdr_cli="herdr",
             env=None, prompt_timeout_ms=120_000, personal=False, binding=None):
    """Append a follow-up turn to a named, still-live dispatched worker.

    With `binding`, the target is the final row of that lead binding's task
    record and every write goes through the core's bound reprompt verbs."""
    if phase not in PHASES:
        raise DispatchError(f"unsupported phase: {phase} (expected one of: {', '.join(PHASES)})")
    if phase == "ship":
        raise DispatchError("a ship launch is never reprompted; dispatch a fresh ship launch")
    if not core.valid_task_id(task_id) or not core.valid_workspace_id(workspace_id):
        raise DispatchError("invalid task or workspace identity")
    if not isinstance(launch_id, str) or not launch_id:
        raise DispatchError("launch_id must be non-empty text")
    if not isinstance(prompt, str) or not prompt.strip():
        raise DispatchError("prompt must be non-empty text")
    if isinstance(fence, bool) or not isinstance(fence, int) or fence < 1:
        raise DispatchError("fence must be a positive integer")
    if (isinstance(prompt_timeout_ms, bool)
            or not isinstance(prompt_timeout_ms, int)
            or not 0 < prompt_timeout_ms <= 300_000):
        # Upper-bounded so a pathological value cannot overflow subprocess
        # timeout math during delivery and strand a recorded intent.
        raise DispatchError(
            "prompt_timeout_ms must be between 1 and 300000"
        )
    if runtime not in ("claude", "codex"):
        raise DispatchError("route runtime is unsupported")

    child_env = dict(os.environ if env is None else env)
    if child_env.get("HERDR_ENV") != "1":
        raise DispatchError("reprompt requires a Herdr-managed environment")

    try:
        repository, scope = agent_runtime.execution_context(cwd, runtime, personal)
    except agent_runtime.RouteError as exc:
        raise DispatchError(str(exc)) from exc
    if repo_slug != _expected_slug(repository, cwd):
        raise DispatchError("repo slug does not match repository context")
    rd = _payload_repo_dir(scope, repo_slug)
    if binding is not None:
        return _reprompt_bound(
            rd=rd, repository=repository, repo_slug=repo_slug, binding=binding,
            task_id=task_id, session=session, fence=fence, workspace_id=workspace_id,
            launch_id=launch_id, phase=phase, cwd=cwd, prompt=prompt, runtime=runtime,
            herdr_cli=herdr_cli, env=child_env, prompt_timeout_ms=prompt_timeout_ms,
            personal=personal,
        )
    task_path = rd / "tasks" / f"{task_id}.json"
    prompt_sha = hashlib.sha256(prompt.encode()).hexdigest()
    started_ns = time.time_ns()

    # Transaction 1: record intent (crash marker), fence-validated. A bad/lost
    # fence or a persistence error surfaces from owner_transaction as
    # ValueError/OSError; convert it to a DispatchError refusal (nothing has
    # been delivered). Validation DispatchErrors propagate unchanged.
    try:
        with core.owner_transaction(
            rd, session, fence, context=repository, scope=scope,
            expected_slug=repo_slug,
        ):
            task = _read_task(task_path, task_id)
            _validate_task_context(task, repository, repo_slug)
            target = _find_current_target(task, launch_id, phase, workspace_id, runtime)
            if target.get("exit_requested"):
                raise DispatchError(
                    "exit was requested for this launch; relaunch for further work")
            agent = target["agent"]
            pane_id = target["pane_id"]
            reprompts = list(target.get("reprompts", []))
            # Refuse to stack a new turn on an unresolved prior one: a "starting"
            # (in-flight/crashed) or "uncertain" (timeout/ambiguous) entry means
            # a previous turn may already have landed. Reconcile it before
            # sending another, so a retry can never double-deliver. "delivered",
            # "delivered-unrecorded" (a distinct next pass) and "failed" (nothing
            # delivered) do not block. Cross-session concurrency is already
            # serialized by the owner fence.
            if any(
                isinstance(entry, dict)
                and entry.get("status") in ("starting", "uncertain")
                for entry in reprompts
            ):
                raise DispatchError(
                    "a prior reprompt on this launch is unresolved; reconcile it "
                    "before sending another"
                )
            seq = len(reprompts)
            reprompts.append({
                "seq": seq, "started_ns": started_ns,
                "prompt_sha256": prompt_sha, "status": "starting",
            })
            _write_target_reprompts(task, task_path, launch_id, reprompts)
    except (OSError, ValueError) as exc:
        raise DispatchError(f"reprompt could not record intent: {exc}") from exc

    # Live-agent validation: idle or done, interactive-ready, on the recorded
    # pane. Read-only herdr query, safe outside the fence; a failure here
    # delivered nothing, so intent is marked failed (retry-safe), not orphaned.
    try:
        current = _run_herdr(herdr_cli, ["agent", "get", agent], env=child_env,
                             json_result=True)
        assert isinstance(current, dict)
        _validate_agent(current, agent, runtime, pane_id, states=AGENT_STATES)
    except (DispatchError, OSError, ValueError) as exc:
        # Readiness probe failed (validation, transport, or a decode/parse
        # error). Nothing was delivered, so mark the intent failed (retry-safe)
        # rather than stranding it at "starting", and refuse cleanly.
        _mark_reprompt(rd, task_id, session, fence, repository, scope, repo_slug,
                       launch_id, seq, status="failed", best_effort=True)
        if isinstance(exc, DispatchError):
            raise
        raise DispatchError(
            f"reprompt could not confirm the live agent: {exc}"
        ) from exc

    # Transaction 2: re-validate current-for-phase, deliver (acceptance), and
    # record the outcome -- ALL under one held fence, so no superseding writer
    # or ownership transfer can slip between validation and acceptance.
    # `agent prompt --wait` returns at prompt acceptance (agent transitions to
    # "working"), not turn completion (matching launch), so the critical section
    # is bounded to acceptance, not the worker's whole turn.
    delivered = {"done": False, "outcome": None, "state": None}
    try:
        with core.owner_transaction(
            rd, session, fence, context=repository, scope=scope,
            expected_slug=repo_slug,
        ):
            task = _read_task(task_path, task_id)
            _validate_task_context(task, repository, repo_slug)
            _find_current_target(task, launch_id, phase, workspace_id, runtime)
            outcome, state = _deliver_reprompt(herdr_cli, agent, prompt,
                                               prompt_timeout_ms, child_env)
            delivered.update(done=True, outcome=outcome, state=state)
            _set_reprompt_status(
                task, task_path, launch_id, seq,
                "delivered" if outcome == "delivered" else "uncertain", state,
            )
    except _RejectedDelivery:
        # Provable pre-acceptance rejection: nothing delivered, retry-safe.
        _mark_reprompt(rd, task_id, session, fence, repository, scope, repo_slug,
                       launch_id, seq, status="failed", best_effort=True)
        raise DispatchError("reprompt delivery was rejected before acceptance")
    except (DispatchError, OSError, ValueError) as exc:
        # If the exception fired BEFORE delivery (supersession, task-context,
        # fence, persistence-on-read), nothing was delivered -> refuse and mark
        # the intent failed (retry-safe). If AFTER delivery, the turn landed and
        # only recording failed -> delivered-unrecorded; never resend.
        if not delivered["done"]:
            _mark_reprompt(rd, task_id, session, fence, repository, scope,
                           repo_slug, launch_id, seq, status="failed",
                           best_effort=True)
            if isinstance(exc, DispatchError):
                raise
            raise DispatchError(
                f"reprompt could not be validated or delivered: {exc}"
            ) from exc
        status = ("delivered-unrecorded"
                  if delivered["outcome"] == "delivered" else "uncertain")
        # Best-effort re-persist the true outcome in a fresh transaction so the
        # entry is not stranded at "starting" -- a "delivered-unrecorded" entry
        # does not block a later distinct pass, and a persisted "uncertain" one
        # correctly does. If this also fails (storage still down), the entry
        # stays "starting" and blocks pending manual reconciliation, which is
        # the safe fallback.
        _mark_reprompt(rd, task_id, session, fence, repository, scope, repo_slug,
                       launch_id, seq, status=status,
                       prompt_state=delivered["state"], best_effort=True)
        return {"status": status, "launch_id": launch_id, "phase": phase,
                "reprompt_seq": seq, "prompt_state": delivered["state"],
                "observation": REPROMPT_OBSERVATION}

    result_status = "reprompted" if delivered["outcome"] == "delivered" else "uncertain"
    return {"status": result_status, "launch_id": launch_id, "phase": phase,
            "reprompt_seq": seq, "prompt_state": delivered["state"],
            "observation": REPROMPT_OBSERVATION}


def _repo_context(repo_slug, cwd, runtime, personal, env, verb):
    """(child_env, repository, scope, rd) for a director-scope adapter verb."""
    if runtime not in ("claude", "codex"):
        raise DispatchError("route runtime is unsupported")
    child_env = dict(os.environ if env is None else env)
    if child_env.get("HERDR_ENV") != "1":
        raise DispatchError(f"{verb} requires a Herdr-managed environment")
    try:
        repository, scope = agent_runtime.execution_context(cwd, runtime, personal)
    except agent_runtime.RouteError as exc:
        raise DispatchError(str(exc)) from exc
    if repo_slug != _expected_slug(repository, cwd):
        raise DispatchError("repo slug does not match repository context")
    return child_env, repository, scope, _payload_repo_dir(scope, repo_slug)


def _settle_context(repo_slug, task_id, workspace_id, cwd, runtime, personal, env, verb):
    if not core.valid_task_id(task_id) or not core.valid_workspace_id(workspace_id):
        raise DispatchError("invalid task or workspace identity")
    return _repo_context(repo_slug, cwd, runtime, personal, env, verb)


def _sidecar(rd: Path, task_id: str, suffix: str) -> dict[str, Any] | None:
    try:
        record = json.loads(core.read_payload_text(rd / "tasks" / f"{task_id}{suffix}"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as exc:
        raise DispatchError(f"settlement record is unreadable: {task_id}{suffix}") from exc
    return record if isinstance(record, dict) else None


def _agents_snapshot(herdr_cli, env):
    agents = _run_herdr(herdr_cli, ["agent", "list"], env=env).get("agents")
    if not isinstance(agents, list):
        raise DispatchError("herdr agent or pane list is malformed")
    return agents


def _raw_panes(herdr_cli, workspace_id, env):
    try:
        panes = _run_herdr(herdr_cli, ["pane", "list", "--workspace", workspace_id],
                           env=env).get("panes")
    except DispatchError as exc:
        # A workspace settle (or the owner) already closed has no panes left.
        if not str(exc).endswith(": workspace_not_found"):
            raise
        panes = []
    if not isinstance(panes, list):
        raise DispatchError("herdr agent or pane list is malformed")
    return panes


def _snapshot(herdr_cli, workspace_id, env):
    agents = _agents_snapshot(herdr_cli, env)
    panes = _raw_panes(herdr_cli, workspace_id, env)
    return (agents,
            [p for p in panes if isinstance(p, dict) and p.get("workspace_id") == workspace_id])


def _malformed_agent(agent):
    # Unplaceable in any pane. A missing name is normal: hand-started agents.
    return not isinstance(agent, dict) or not (
        isinstance(agent.get("pane_id"), str) and agent["pane_id"])


def _other_occupants(agents, row):
    """List members that keep the row's pane: malformed ones, or other agents in it."""
    return [a for a in agents if _malformed_agent(a)
            or (a.get("pane_id") == row["pane_id"] and a.get("name") != row["agent"])]


def _row_agent(herdr_cli, row, env):
    """Whether the row's named agent is ("gone", None), ("present", record) or ("unknown", None)."""
    try:
        result = _run_herdr(herdr_cli, ["agent", "get", row["agent"]], env=env)
    except DispatchError as exc:
        return ("gone", None) if str(exc).endswith(": agent_not_found") else ("unknown", None)
    record = result.get("agent")
    # A pane-addressed row (agent == pane id) names no herdr agent: nameless
    # hand-started directors match by pane only.
    by_pane = row["agent"] == row["pane_id"]
    if (result.get("type") != "agent_info" or not isinstance(record, dict)
            or (not by_pane and record.get("name") != row["agent"])
            or not isinstance(record.get("pane_id"), str) or not record["pane_id"]):
        return "unknown", None
    if record["pane_id"] != row["pane_id"]:
        return "gone", None
    return "present", record


def _poll(check):
    deadline = time.monotonic() + SETTLE_WAIT_SECS
    for attempt in range(SETTLE_POLLS):
        if check():
            return True
        if attempt == SETTLE_POLLS - 1 or time.monotonic() >= deadline:
            return False
        time.sleep(SETTLE_POLL_SECS)
    return False


def _await_gone(herdr_cli, row, env):
    return _poll(lambda: _row_agent(herdr_cli, row, env)[0] == "gone")


# /exit delivery is confirmed only by these two SKILL.md codes: stalled is
# the accepted-submission code, timeout is documented only as not itself a
# failure. Everything else (incl. agent_blocked) fails closed by default.
_EXIT_DELIVERED_PREFIX = "Herdr agent prompt did not report success: "
_EXIT_DELIVERED_CODES = frozenset({"agent_prompt_stalled", "timeout"})

# herdr says the agent is gone: agent_not_running (it left the pane during
# --wait) or agent_not_found (nothing to deliver to). Only a fresh agent
# get decides; settle never reads the pane or sends keys after these.
_EXIT_GONE_CODES = frozenset({"agent_not_running", "agent_not_found"})


def _send_exit(herdr_cli, row, env):
    """Send /exit. -> "exited", "still-live", or "delivered" (menu and gone wait follow)."""
    try:
        result = _run_herdr(herdr_cli, ["agent", "prompt", row["agent"], "/exit", "--wait",
                               "--timeout", str(EXIT_WAIT_MS)],
                   env=env, timeout_secs=EXIT_WAIT_MS / 1000 + 5)
        # A well-formed-but-wrong result (e.g. {"id": ..., "result": {}}) is
        # not proof of delivery; only a genuine agent_prompted envelope is.
        _prompt_state(result)
    except DispatchError as exc:
        message = str(exc)
        code = (message[len(_EXIT_DELIVERED_PREFIX):]
                if message.startswith(_EXIT_DELIVERED_PREFIX) else None)
        if code in _EXIT_GONE_CODES:
            return "exited" if _await_gone(herdr_cli, row, env) else "still-live"
        if code not in _EXIT_DELIVERED_CODES:
            return "still-live"
    return "delivered"


def _answer_exit_menu(herdr_cli, row, env):
    """Answer the background-work exit menu when it shows. -> "exited" when the
    send found the agent gone, else None (the caller still awaits gone)."""
    if _row_agent(herdr_cli, row, env)[0] == "gone":
        return None
    text = _run_herdr(herdr_cli, ["pane", "read", row["pane_id"], "--source", "detection",
                                  "--lines", "20"], env=env, json_result=False)
    if BACKGROUND_EXIT_MENU_RE.search(text):
        # Target the agent by name (the pane id for pane-addressed rows).
        # herdr resolves TARGET at call time and refuses with agent_not_found if it is gone, so there
        # is no occupant snapshot left to go stale between read and send.
        try:
            _run_herdr(herdr_cli, ["agent", "send-keys", row["agent"], "1", "enter"],
                       env=env, json_result=False)
        except DispatchError as exc:
            if str(exc).endswith(": agent_not_found"):
                return "exited"
            raise
    return None


def _dismiss_background_exit_menu(herdr_cli, row, env):
    """True when the background-work exit menu showed and esc was sent."""
    text = _run_herdr(herdr_cli, ["pane", "read", row["pane_id"], "--source", "detection",
                                  "--lines", "20"], env=env, json_result=False)
    if not BACKGROUND_EXIT_MENU_RE.search(text):
        return False
    _run_herdr(herdr_cli, ["agent", "send-keys", row["agent"], "esc"], env=env, json_result=False)
    return True


def _exit_agent(herdr_cli, row, env):
    sent = _send_exit(herdr_cli, row, env)
    if sent != "delivered":
        return sent
    if _answer_exit_menu(herdr_cli, row, env) == "exited":
        return "exited"
    return "exited" if _await_gone(herdr_cli, row, env) else "still-live"


def _pane_ids(panes):
    return {p["pane_id"] for p in panes if isinstance(p.get("pane_id"), str) and p["pane_id"]}


def _pane_verdict(task, row, agents, panes, reasons):
    pane_id = row["pane_id"]
    if pane_id not in [p.get("pane_id") for p in panes]:
        return "absent"
    # Only this task's gate rows in the workspace: no implementer pane to keep.
    gate_only = all(w.get("phase") == "ship" for w in task["workers"]
                    if isinstance(w, dict) and w.get("workspace_id") == row.get("workspace_id"))
    # Distinct ids: herdr can list one pane twice.
    last = len(_pane_ids(panes)) < 2
    if last and not gate_only:
        return "kept-last-pane"
    sharing = [i for i, w in enumerate(task["workers"])
               if isinstance(w, dict) and w.get("pane_id") == pane_id]
    # The first row's pane, or the pane reopen recorded, is the workspace root;
    # a repair may still follow.
    roots = (task["workers"][0].get("pane_id"), task.get(core.WORKSPACE_ROOT_PANE_KEY))
    if not gate_only and pane_id in roots:
        return "kept-shared"
    if not all(core.row_releases_pane(task, i, reasons(i)) for i in sharing):
        return "kept-shared"
    if any(reasons(i) is None for i in sharing):
        return "kept-unsettled"
    if _other_occupants(agents, row):
        return "kept-occupied"
    return "close-workspace" if last else "close"


def _idle_shell_pid(herdr_cli, pane_id, env):
    """The pane's shell pid when its foreground is only that shell, else None.

    An empty or failed process inspection is unverified, not idle.
    """
    try:
        result = _run_herdr(herdr_cli, ["pane", "process-info", "--pane", pane_id], env=env)
    except DispatchError:
        return None
    info = result.get("process_info") if isinstance(result, dict) else None
    if not isinstance(info, dict):
        return None
    shell_pid = info.get("shell_pid")
    foreground = info.get("foreground_processes")
    if isinstance(shell_pid, bool) or not isinstance(shell_pid, int) or shell_pid < 1:
        return None
    # An empty list is `all([])`-vacuously "idle" but is also herdr's shape
    # for a failed process inspection; a real idle shell reports itself as
    # one foreground entry, never zero.
    if not isinstance(foreground, list) or not foreground:
        return None
    if all(isinstance(item, dict) and item.get("pid") == shell_pid for item in foreground):
        return shell_pid
    return None


def _pane_idle(herdr_cli, pane_id, env):
    """True only when the pane's foreground pid equals its shell pid."""
    return _idle_shell_pid(herdr_cli, pane_id, env) is not None


def _await_pane_idle(herdr_cli, pane_id, env):
    """The shell pid from the last idle check, or None if the pane never went idle."""
    found = []
    def check():
        found[:] = [_idle_shell_pid(herdr_cli, pane_id, env)]
        return found[0] is not None
    return found[0] if _poll(check) else None


def _process_table():
    """{pid: (ppid, stat, start epoch, command)} for every process."""
    out = subprocess.run(["ps", "-A", "-ww", "-o", "pid=,ppid=,stat=,lstart=,command="],
                         capture_output=True, text=True, check=True, timeout=10,
                         env={**os.environ, "LC_ALL": "C"}).stdout
    table = {}
    for line in out.splitlines():
        words = line.split(None, 8)
        if len(words) < 9:
            continue
        started = time.mktime(time.strptime(" ".join(words[3:8]), "%a %b %d %H:%M:%S %Y"))
        table[int(words[0])] = (int(words[1]), words[2], started, words[8])
    return table


def _process_environ(pid):
    """The process's NAME=value entries, or None when unreadable."""
    try:
        if sys.platform == "darwin":
            return _darwin_environ(pid)
        data = Path(f"/proc/{pid}/environ").read_bytes()
        return [e.decode(errors="replace") for e in data.split(b"\0") if e]
    except (OSError, ValueError):
        return None


def _darwin_environ(pid):
    libc = ctypes.CDLL(None, use_errno=True)
    size = ctypes.c_int(0)
    length = ctypes.c_size_t(ctypes.sizeof(size))
    if libc.sysctl((ctypes.c_int * 2)(1, 8), 2, ctypes.byref(size), ctypes.byref(length), None, 0):
        raise OSError(ctypes.get_errno(), "KERN_ARGMAX")
    buf = ctypes.create_string_buffer(size.value)
    length = ctypes.c_size_t(size.value)
    if libc.sysctl((ctypes.c_int * 3)(1, 49, pid), 3, buf, ctypes.byref(length), None, 0):
        raise OSError(ctypes.get_errno(), "KERN_PROCARGS2")
    data = buf.raw[:length.value]
    argc = int.from_bytes(data[:4], sys.byteorder)
    rest = data[4:]
    # exec path, NUL padding, argc argv strings, then environment up to an empty entry
    rest = rest[rest.index(b"\0"):].lstrip(b"\0")
    entries = []
    for item in rest.split(b"\0")[argc:]:
        if not item:
            break
        entries.append(item.decode(errors="replace"))
    return entries


def _session_of(pid):
    return os.getsid(pid)


def _marker_value(pid, environs):
    """(readable, PANE_MARKER_ENV value or None); reads each environment once.

    An empty or unreadable environment is not readable: it proves nothing
    about which pane owns the process.
    """
    if pid not in environs:
        environs[pid] = _process_environ(pid)
    prefix = PANE_MARKER_ENV + "="
    for entry in environs[pid] or ():
        if entry.startswith(prefix):
            return True, entry[len(prefix):]
    return bool(environs[pid]), None


def _leftover_targets(pane_id, keep_root, started_before, table):
    """({pid: (start epoch, command)}, {pid: (command, reason)}) for the pane.

    Targets: readable-environment processes marked with the pane's id, plus
    their descendants, all still in the pane shell's session. Anything that
    cannot be proven the pane's (unreadable environment, detached session) is
    skipped, never targeted.
    """
    children = {}
    for pid, (ppid, _, _, _) in table.items():
        children.setdefault(ppid, []).append(pid)
    # The keep_root subtree is excluded; a herdr process only blocks itself and
    # the walk through it (the herdr server is every pane's ancestor).
    off_limits = {pid for pid, row in table.items()
                  if row[3].split()[0].rsplit("/", 1)[-1] == "herdr"}
    stack = [keep_root] if keep_root is not None else []
    while stack:
        pid = stack.pop()
        if pid not in off_limits:
            off_limits.add(pid)
            stack.extend(children.get(pid, ()))
    ancestor = os.getpid()
    while ancestor in table and ancestor not in off_limits:
        off_limits.add(ancestor)
        ancestor = table[ancestor][0]
    environs = {}
    live = [pid for pid in table if not table[pid][1].startswith("Z")]
    live_leaders = set(live)
    marks = {pid: _marker_value(pid, environs) for pid in live}
    # Another pane's process and everything above it is a pane host, never a leftover.
    for pid, (_, mark) in marks.items():
        while mark not in (None, pane_id) and pid in table and pid not in off_limits:
            off_limits.add(pid)
            pid = table[pid][0]
    # A process is in the pane when it shares the shell's session or its session
    # leader is gone or a zombie; only a live foreign leader marks it detached.
    pane_sid = None
    if keep_root is not None:
        try:
            pane_sid = _session_of(keep_root)
        except OSError:
            pane_sid = keep_root

    def in_pane_session(pid):
        try:
            sid = _session_of(pid)
        except OSError:
            return False
        return sid == pane_sid or sid not in live_leaders

    roots = [pid for pid in live if pid not in off_limits and marks[pid] == (True, pane_id)
             and (started_before is None or table[pid][2] + 2 <= started_before)]
    targets, skipped, stack = {}, {}, list(roots)
    while stack:
        pid = stack.pop()
        if pid in targets or pid in skipped or pid in off_limits or pid not in marks:
            continue
        if not marks[pid][0]:
            skipped[pid] = (table[pid][3], "unreadable-environment")
        elif not in_pane_session(pid):
            skipped[pid] = (table[pid][3], "detached-session")
        else:
            targets[pid] = (table[pid][2], table[pid][3])
            stack.extend(children.get(pid, ()))
    return targets, skipped


def _start_time(pid):
    """The pid's start epoch from ps, or None when it is gone."""
    out = subprocess.run(["ps", "-ww", "-o", "lstart=", "-p", str(pid)],
                         capture_output=True, text=True, timeout=10,
                         env={**os.environ, "LC_ALL": "C"}).stdout.strip()
    if not out:
        return None
    return time.mktime(time.strptime(out, "%a %b %d %H:%M:%S %Y"))


def _still_alive(targets, refused):
    """Targets (minus refused) still running as the process selected, by pid and start time."""
    table = _process_table()
    return {pid: ident for pid, ident in targets.items()
            if pid not in refused and pid in table and not table[pid][1].startswith("Z")
            and table[pid][2] == ident[0]}


def _wait_gone(targets, refused):
    deadline = time.monotonic() + LEFTOVER_WAIT_SECS
    alive = _still_alive(targets, refused)
    while alive and time.monotonic() < deadline:
        time.sleep(LEFTOVER_POLL_SECS)
        alive = _still_alive(targets, refused)
    return alive


def _signal_all(targets, refused, changed, *signals):
    """Signal each target whose pid still has its selection-time start time."""
    for pid, (started, _) in targets.items():
        for sig in signals:
            current = _start_time(pid)
            if current is None:
                break
            if current != started:
                changed.add(pid)
                break
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                break
            except PermissionError:
                refused.add(pid)
                break


def stop_pane_leftovers(pane_id, keep_root=None, started_before=None):
    """Stop live processes a pane started that are no longer under its shell.

    Marked by the pane's HERDR_PANE_ID (readable environment only) plus their
    descendants, in the pane's session; SIGCONT and SIGTERM, then SIGKILL for
    survivors, each signal only to a pid whose start time still matches the
    selection. Returns only the non-empty keys of {stopped, still_running,
    skipped: [{pid, command, reason}], leftover_scan: failed|own-pane}.
    Never raises.
    """
    if os.environ.get(PANE_MARKER_ENV) == pane_id:
        return {"leftover_scan": "own-pane"}
    targets, skipped, alive, refused, changed, failed = {}, {}, {}, set(), set(), False
    try:
        targets, skipped = _leftover_targets(pane_id, keep_root, started_before, _process_table())
        alive = dict(targets)
        _signal_all(targets, refused, changed, signal.SIGCONT, signal.SIGTERM)
        alive = _wait_gone(targets, refused | changed)
        if alive:
            _signal_all(alive, refused, changed, signal.SIGKILL)
            alive = _wait_gone(alive, refused | changed)
    except (OSError, subprocess.SubprocessError, ValueError):
        failed = True
    running = {pid: targets[pid] for pid in targets if pid in alive or pid in refused}
    report = {}
    gone = sorted(set(targets) - set(running) - changed)
    if gone:
        report["stopped"] = [{"pid": pid, "command": targets[pid][1]} for pid in gone]
    if running:
        report["still_running"] = [{"pid": pid, "command": running[pid][1]}
                                   for pid in sorted(running)]
    skips = [{"pid": pid, "command": cmd, "reason": reason}
             for pid, (cmd, reason) in skipped.items()]
    skips += [{"pid": pid, "command": targets[pid][1], "reason": "identity-changed"}
              for pid in changed]
    if skips:
        report["skipped"] = sorted(skips, key=lambda item: item["pid"])
    if failed:
        report["leftover_scan"] = "failed"
    return report


def outgoing_identity(herdr_cli, pane_id, adopted, lease_pid, env):
    """"ok" when the pane's foreground holds the outgoing director's own claude
    process (recorded pid and start id); else lease-holder, not-outgoing or error."""
    try:
        result = _run_herdr(herdr_cli, ["pane", "process-info", "--pane", pane_id], env=env)
    except DispatchError:
        return "error"
    info = result.get("process_info") if isinstance(result, dict) else None
    foreground = info.get("foreground_processes") if isinstance(info, dict) else None
    if not isinstance(foreground, list) or not all(isinstance(p, dict) for p in foreground):
        return "error"
    if lease_pid is not None and any(p.get("pid") == lease_pid for p in foreground):
        return "lease-holder"
    from_pid, from_start = adopted.get("from_pid"), adopted.get("from_pid_start")
    if not _is_int(from_pid) or not isinstance(from_start, str):
        return "not-outgoing"
    if not any(p.get("pid") == from_pid and isinstance(p.get("argv0"), str)
               and Path(p["argv0"]).name == "claude" for p in foreground):
        return "not-outgoing"
    if core.coordination.process_start_id(from_pid) != from_start:
        return "not-outgoing"
    return "ok"


def outgoing_state(herdr_cli, pane_id, adopted, lease_pid, own_pane, env):
    """ready, or why the outgoing pane must be left alone. Never raises."""
    if pane_id == own_pane:
        return "lease-holder"
    row = {"agent": pane_id, "pane_id": pane_id}
    try:
        found, record = _row_agent(herdr_cli, row, env)
        if found == "unknown":
            return "error"
        if found == "gone":
            try:
                _run_herdr(herdr_cli, ["pane", "get", pane_id], env=env)
            except DispatchError as exc:
                return "gone" if str(exc).endswith(": pane_not_found") else "error"
            return "no-agent"
        status = record.get("agent_status")
        if status not in core.IDLE_AGENT_STATES:
            return status if status in ("working", "blocked") else "unknown"
        identity = outgoing_identity(herdr_cli, pane_id, adopted, lease_pid, env)
        return "ready" if identity == "ok" else identity
    except (DispatchError, OSError, ValueError, TypeError):
        return "error"


def close_shell_pane(herdr_cli, pane_id, rd, session, fence, env):
    """Close a pane whose agent is gone and whose shell is idle. -> closed, gone,
    busy, changed, stale or error. Never raises."""
    row = {"agent": pane_id, "pane_id": pane_id}
    try:
        if _row_agent(herdr_cli, row, env)[0] != "gone":
            return "busy"
        try:
            _run_herdr(herdr_cli, ["pane", "get", pane_id], env=env)
        except DispatchError as exc:
            return "gone" if str(exc).endswith(": pane_not_found") else "error"
        if not _await_pane_idle(herdr_cli, pane_id, env):
            return "busy"
        # The probes and close run inside the owner lock, so the lease cannot move
        # under them. herdr has no compare-and-close; the shell probe goes last.
        def probe_and_close(_info):
            try:
                gone = _row_agent(herdr_cli, row, env)[0] == "gone"
                if not gone or not _pane_idle(herdr_cli, pane_id, env):
                    return "changed"
                _run_herdr(herdr_cli, ["pane", "close", pane_id], env=env)
                return "closed"
            except (DispatchError, OSError, ValueError, TypeError):
                return "error"

        verdict, info = core.outgoing_authority(rd, session, fence, act=probe_and_close)
        if verdict == "stale":
            return "stale"
        if verdict == "error":
            return "error"
        if verdict != "ok":
            return "changed"
        return info["acted"]
    except (DispatchError, OSError, ValueError, TypeError):
        return "error"


def _stop_word(verdict):
    """The result word for an authority verdict that is not ok."""
    return {"stale": "stale", "error": "error"}.get(verdict, "none")


def _outgoing_attempt(rd, session, fence, own_pane, herdr_cli, env, info):
    """Run the close sequence. -> a result word, or "stale" / "none" to stop with no write."""
    adopted, lease_pid = info["adopted"], info["lease_pid"]
    pane = adopted["from_pane"]
    row = {"agent": pane, "pane_id": pane}
    pending = any(r.get("result") == "exiting" for r in info["outgoing"])
    state = outgoing_state(herdr_cli, pane, adopted, lease_pid, own_pane, env)
    if state == "no-agent" and pending:
        return close_shell_pane(herdr_cli, pane, rd, session, fence, env)
    if state != "ready":
        return state
    verdict, gate = core.outgoing_authority(rd, session, fence)
    if verdict != "ok":
        return _stop_word(verdict)
    if gate["lease_pid"] is not None and gate["lease_pid"] == adopted.get("from_pid"):
        return "lease-holder"
    attempt = uuid.uuid4().hex
    core.append_rollover_event(rd, event="outgoing", handover=adopted["handover"],
                               session=session, pane=pane, result="exiting", attempt=attempt)

    def recheck_and_exit(back):
        # Runs inside the owner lock: status and identity are read again here,
        # so work started during the lock wait is never sent /exit.
        if not any(r.get("result") == "exiting" and r.get("attempt") == attempt
                   for r in back["outgoing"]):
            return "error"
        # The pane may have changed hands while the exiting record was written.
        if back["lease_pid"] is not None and back["lease_pid"] == adopted.get("from_pid"):
            return "lease-holder"
        state = outgoing_state(herdr_cli, pane, adopted, back["lease_pid"], own_pane, env)
        if state != "ready":
            return state
        try:
            # A menu left by an interrupted attempt is dismissed before any /exit.
            if _dismiss_background_exit_menu(herdr_cli, row, env):
                return "background-work"
            return _send_exit(herdr_cli, row, env)
        except (DispatchError, OSError, ValueError, TypeError):
            return "error"

    verdict, back = core.outgoing_authority(rd, session, fence, act=recheck_and_exit)
    if verdict != "ok":
        return _stop_word(verdict)
    sent = back["acted"]
    if sent not in ("exited", "delivered", "still-live"):
        return sent
    if sent != "exited" and _row_agent(herdr_cli, row, env)[0] != "gone":
        verdict, gate = core.outgoing_authority(rd, session, fence)
        if verdict != "ok":
            return _stop_word(verdict)
        if gate["lease_pid"] is not None and gate["lease_pid"] == adopted.get("from_pid"):
            return "lease-holder"
        if outgoing_identity(herdr_cli, pane, adopted, gate["lease_pid"], env) != "ok":
            return "exit-incomplete"
        if _dismiss_background_exit_menu(herdr_cli, row, env):
            return "background-work"
        if not _await_gone(herdr_cli, row, env):
            return "exit-incomplete"
    return close_shell_pane(herdr_cli, pane, rd, session, fence, env)


def close_outgoing(rd, session, fence, own_pane, herdr_cli, env):
    """Close the predecessor pane the last handover left open; -> one printed line.
    Never raises."""
    verdict, info = core.outgoing_authority(rd, session, fence)
    if verdict == "stale":
        return "owner: stale-fence"
    if verdict == "error":
        return "outgoing: not checked (rollover log unreadable)"
    if verdict == "none":
        return "outgoing: none"
    adopted = info["adopted"]
    pane = adopted["from_pane"]
    if not herdr_cli:
        result = "error"
    else:
        try:
            result = _outgoing_attempt(rd, session, fence, own_pane, herdr_cli, env, info)
        except (DispatchError, OSError, ValueError, TypeError, KeyError):
            result = "error"
    if result == "stale":
        return "owner: stale-fence"
    if result == "none":
        return "outgoing: none"
    fields = {}
    prior = [r for r in info["outgoing"] if r.get("result") in core.OUTGOING_RETRYABLE]
    if result in core.OUTGOING_RETRYABLE and len(prior) >= 2:
        fields = {"reason": result}
        result = "manual"
    try:
        core.append_rollover_event(rd, event="outgoing", handover=adopted["handover"],
                                   session=session, pane=pane, result=result, **fields)
    except OSError:
        pass
    if result == "closed":
        return f"outgoing: closed pane {pane} (agent idle)"
    if result == "gone":
        return f"outgoing: pane {pane} already closed"
    if result == "manual":
        return (f"outgoing: pane {pane} left open ({fields['reason']}); "
                "close it by hand after 3 attempts")
    return f"outgoing: pane {pane} left open ({result})"


START_SLOP_NS = 3 * 10**9  # two whole-second etime reads plus call latency


def _etime_seconds(text):
    """Parse ps etime `[[dd-]hh:]mm:ss` to seconds, or None."""
    match = re.fullmatch(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)", (text or "").strip())
    if not match:
        return None
    days, hours, minutes, seconds = (int(g or 0) for g in match.groups())
    return ((days * 24 + hours) * 60 + minutes) * 60 + seconds


def _process_started_ns(pid, cmdline):
    """Start time of local process `pid` when its command equals `cmdline`."""
    try:
        result = subprocess.run(
            ["ps", "-ww", "-o", "etime=", "-o", "command=", "-p", str(pid)],
            capture_output=True, text=True, timeout=5, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    parts = result.stdout.strip().split(None, 1)
    if result.returncode != 0 or len(parts) != 2 or parts[1].strip() != cmdline.strip():
        return None
    elapsed = _etime_seconds(parts[0])
    return None if elapsed is None else time.time_ns() - elapsed * 10**9


def _runtime_identity(herdr_cli, pane_id, runtime, env):
    """{"pid", "started_ns"} of the pane's one runtime process, or None."""
    try:
        result = _run_herdr(herdr_cli, ["pane", "process-info", "--pane", pane_id], env=env)
    except DispatchError:
        return None
    info = result.get("process_info") if isinstance(result, dict) else None
    foreground = info.get("foreground_processes") if isinstance(info, dict) else None
    if not isinstance(foreground, list):
        return None
    found = [p for p in foreground
             if isinstance(p, dict) and isinstance(p.get("argv0"), str)
             and Path(p["argv0"]).name == runtime]
    if len(found) != 1:
        return None
    pid, cmdline = found[0].get("pid"), found[0].get("cmdline")
    if isinstance(pid, bool) or not isinstance(pid, int) or pid < 1:
        return None
    if not isinstance(cmdline, str) or not cmdline.strip():
        return None
    started = _process_started_ns(pid, cmdline)
    return None if started is None else {"pid": pid, "started_ns": started}


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _same_incarnation(row, runtime_identity):
    if row.get("status") != "launched" or not isinstance(runtime_identity, dict):
        return False
    pid, started = row.get("runtime_pid"), row.get("runtime_started_ns")
    if not _is_int(pid) or not _is_int(started):
        return False
    return (runtime_identity.get("pid") == pid
            and abs(runtime_identity.get("started_ns", 0) - started) <= START_SLOP_NS)


def _pane_launch_token(panes, row):
    entry = next((p for p in panes if p.get("pane_id") == row["pane_id"]), None)
    tokens = entry.get("tokens") if entry else None
    return tokens.get("launch_id") if isinstance(tokens, dict) else None


def _occupant_proven(task, index, panes, runtime_identity=None):
    # The launch token names this attempt, or (token expired) the pane still
    # runs the runtime process the launch recorded; and no later row claims
    # the pane: a successor may be reserved (row written) before its agent starts.
    row = task["workers"][index]
    if not any(p.get("pane_id") == row["pane_id"] for p in panes):
        return False
    token = _pane_launch_token(panes, row)
    if token is not None and token != row["launch_id"]:
        return False
    if token is None and not _same_incarnation(row, runtime_identity):
        return False
    return not any(isinstance(w, dict) and w.get("pane_id") == row["pane_id"]
                   for w in task["workers"][index + 1:])


def _mark_exit_requested(task_path, task, index, reason):
    # Persisted before /exit so an interrupted exit stays authorized (rule 0b).
    task["workers"][index] = {**task["workers"][index], "exit_requested": reason}
    core.write_json_atomic(task_path, task)


def _workspace_on_task_worktree(herdr_cli, task, workspace_id, env):
    """True only when herdr reports the workspace's checkout is the task worktree."""
    worktree = task.get("worktree")
    if not isinstance(worktree, str) or not worktree:
        return False
    try:
        workspace = _run_herdr(herdr_cli, ["workspace", "get", workspace_id],
                               env=env).get("workspace")
    except DispatchError:
        return False
    tree = workspace.get("worktree") if isinstance(workspace, dict) else None
    checkout = tree.get("checkout_path") if isinstance(tree, dict) else None
    return _same_directory(checkout, worktree)


def _workspace_kept(herdr_cli, task, workspace_id, env):
    """-> (kept code or None, pane ids): why the workspace may not be closed."""
    if not _workspace_on_task_worktree(herdr_cli, task, workspace_id, env):
        return "other-worktree", set()
    agents = _agents_snapshot(herdr_cli, env)
    raw = _raw_panes(herdr_cli, workspace_id, env)
    # A row herdr cannot place proves nothing about what runs there: keep.
    if not all(isinstance(p, dict) and isinstance(p.get("pane_id"), str) and p["pane_id"]
               and isinstance(p.get("workspace_id"), str) and p["workspace_id"] for p in raw):
        return "malformed-pane", set()
    panes = [p for p in raw if p["workspace_id"] == workspace_id]
    ids = _pane_ids(panes)
    if any(_malformed_agent(a) or a["pane_id"] in ids or a.get("workspace_id") == workspace_id
           for a in agents):
        return "live-agent", ids
    # An open workspace always has a pane: none seen means the list is unreliable.
    if not ids:
        return "malformed-pane", ids
    if not all(_pane_idle(herdr_cli, pane_id, env) for pane_id in sorted(ids)):
        return "busy-pane", ids
    return None, ids


def close_emptied_workspace(herdr_cli, task, workspace_id, env):
    """Close a merged task's emptied workspace. -> "closed" or a kept code.

    Caller holds the owner fence. herdr has no compare-and-close, so the
    checks run twice and the close follows the second.
    """
    try:
        kept, ids = _workspace_kept(herdr_cli, task, workspace_id, env)
        if kept:
            return kept
        kept, fresh_ids = _workspace_kept(herdr_cli, task, workspace_id, env)
    except DispatchError:
        return "changed"
    if kept or fresh_ids != ids:
        return "changed"
    try:
        _run_herdr(herdr_cli, ["workspace", "close", workspace_id], env=env,
                   json_result=False)
    except DispatchError:
        return "close-failed"
    return "closed"


def _utc_stamp():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _workspaces_on(herdr_cli, worktree, env):
    """Ids of the workspaces herdr lists with `worktree` as their checkout."""
    listed = _run_herdr(herdr_cli, ["workspace", "list"], env=env).get("workspaces")
    if not isinstance(listed, list):
        raise DispatchError("herdr workspace list is malformed")
    found = []
    for row in listed:
        tree = row.get("worktree") if isinstance(row, dict) else None
        checkout = tree.get("checkout_path") if isinstance(tree, dict) else None
        if core.valid_workspace_id(row.get("workspace_id")) and _same_directory(checkout, worktree):
            found.append(row["workspace_id"])
    return found


def _workspace_panes(herdr_cli, workspace_id, env):
    """Pane ids herdr lists in one workspace."""
    panes = _run_herdr(herdr_cli, ["pane", "list", "--workspace", workspace_id],
                       env=env).get("panes")
    if not isinstance(panes, list):
        raise DispatchError("herdr pane list is malformed")
    return _pane_ids([p for p in panes
                      if isinstance(p, dict) and p.get("workspace_id") == workspace_id])


def close_idle(*, repo_slug, task_id, session, fence, workspace_id, cwd,
               runtime="claude", herdr_cli="herdr", env=None, personal=False):
    """Close a parked reviewed task's agent-free workspace; the worktree, branch and record stay."""
    child_env, repository, scope, rd = _settle_context(
        repo_slug, task_id, workspace_id, cwd, runtime, personal, env, "close-idle")
    try:
        with core.owner_transaction(rd, session, fence, context=repository, scope=scope,
                                    expected_slug=repo_slug):
            task_path = rd / "tasks" / f"{task_id}.json"
            task = _read_task(task_path, task_id)
            head, worktree = task.get("review_head_sha"), task.get("worktree")
            if not (task.get("status") == "reviewed" and head
                    and head == task.get("ship_parked_head")
                    and task.get("workspace_id") == workspace_id
                    and isinstance(worktree, str) and Path(worktree).is_dir()):
                raise DispatchError(
                    "close-idle needs a reviewed task parked at its reviewed head, the "
                    "workspace its record names, and its worktree on disk")
            _validate_task_context(task, repository, repo_slug)
            result = {"workspace_id": workspace_id}
            marker = task.get(core.WORKSPACE_CLOSED_KEY)
            if (isinstance(marker, dict) and marker.get("workspace_id") == workspace_id
                    and workspace_id not in _workspaces_on(herdr_cli, worktree, child_env)):
                return {"status": "already-closed", **result}
            outcome = close_emptied_workspace(herdr_cli, task, workspace_id, child_env)
            if outcome != "closed":
                return {"status": "kept", "kept": outcome, **result}
            core.write_json_atomic(task_path, {
                **task, core.WORKSPACE_CLOSED_KEY: {"workspace_id": workspace_id,
                                                    "ts": _utc_stamp()}})
            return {"status": "closed", **result}
    except (OSError, ValueError) as exc:
        raise DispatchError(f"close-idle could not hold the owner fence: {exc}") from exc


def _claim_index(rd, workspace_id, task_id, repo_slug):
    """Own the workspace's index: create it, keep this task's, refuse another's."""
    path = core.index_path(rd, workspace_id)
    core.create_payload_dir(path.parent)
    for _ in range(2):
        try:
            index = json.loads(core.read_payload_text(path))
        except FileNotFoundError:
            index = None
        except (OSError, ValueError):
            raise DispatchError(f"reopen refused: index-conflict: {path.name} is unreadable")
        if index is None:
            if core.publish_exclusive(path, {"task_id": task_id, "repo_slug": repo_slug,
                                             "role": "impl"}):
                return
            continue
        if (isinstance(index, dict) and index.get("task_id") == task_id
                and index.get("repo_slug") == repo_slug):
            return
        raise DispatchError(f"reopen refused: index-conflict: {path.name} names another task")
    raise DispatchError(f"reopen refused: index-conflict: could not create {path.name}")


def _reopen_locked(rd, repository, repo_slug, task_id, herdr_cli, env):
    """Find or open the task worktree's workspace and record it. Caller holds the owner fence."""
    task_path = rd / "tasks" / f"{task_id}.json"
    task = _read_task(task_path, task_id)
    if task.get("repo_slug") != repo_slug:
        raise DispatchError("reopen refused: the task belongs to another repository")
    worktree, recorded = task.get("worktree"), task.get("workspace_id")
    on_tree = (_workspaces_on(herdr_cli, worktree, env)
               if isinstance(worktree, str) and worktree else [])
    if recorded in on_tree:
        _claim_index(rd, recorded, task_id, repo_slug)
        if core.WORKSPACE_CLOSED_KEY in task:
            task = {k: v for k, v in task.items() if k != core.WORKSPACE_CLOSED_KEY}
            core.write_json_atomic(task_path, task)
        root = task.get(core.WORKSPACE_ROOT_PANE_KEY)
        if not isinstance(root, str) or not root:
            return {"status": "open", "workspace_id": recorded, "pane_id": None}
        if root in _workspace_panes(herdr_cli, recorded, env):
            return {"status": "open", "workspace_id": recorded, "pane_id": root}
        raise DispatchError(
            f"reopen refused: root-pane-gone: {root} is not in {recorded}; close the "
            "workspace by hand and run reopen again")
    if not (isinstance(worktree, str) and Path(worktree).is_dir()):
        raise DispatchError("reopen refused: worktree-missing")
    primary = repository.get("primary_root")
    if repository.get("primary_known") is not True or not primary:
        raise DispatchError("reopen refused: primary-unknown: no proven main checkout")
    if len(on_tree) > 1:
        raise DispatchError("reopen refused: ambiguous-workspace: " + ", ".join(on_tree))
    if not on_tree:
        _run_herdr(herdr_cli, ["worktree", "open", "--cwd", primary, "--path", worktree,
                               "--no-focus"], env=env, timeout_secs=60, json_result=False)
        on_tree = _workspaces_on(herdr_cli, worktree, env)
        if len(on_tree) != 1:
            raise DispatchError("reopen refused: open-unconfirmed: herdr lists "
                                f"{len(on_tree)} workspaces on the worktree")
    workspace_id = on_tree[0]
    _claim_index(rd, workspace_id, task_id, repo_slug)
    panes = _workspace_panes(herdr_cli, workspace_id, env)
    if len(panes) != 1:
        raise DispatchError(
            f"reopen refused: pane-ambiguous: {workspace_id} holds {len(panes)} panes; "
            "close the workspace by hand and run reopen again")
    (pane_id,) = panes
    core.write_json_atomic(task_path, {
        **{k: v for k, v in task.items() if k != core.WORKSPACE_CLOSED_KEY},
        "workspace_id": workspace_id, core.WORKSPACE_ROOT_PANE_KEY: pane_id})
    _task_label_result(rd, task_id, herdr_cli, env)
    return {"status": "reopened", "workspace_id": workspace_id, "pane_id": pane_id}


def _reopen_under_fence(*, rd, repository, scope, repo_slug, task_id, session, fence,
                        herdr_cli, env):
    try:
        with core.owner_transaction(rd, session, fence, context=repository, scope=scope,
                                    expected_slug=repo_slug):
            return _reopen_locked(rd, repository, repo_slug, task_id, herdr_cli, env)
    except (OSError, ValueError) as exc:
        raise DispatchError(f"reopen could not hold the owner fence: {exc}") from exc


def reopen(*, repo_slug, task_id, session, fence, cwd, runtime="claude",
           herdr_cli="herdr", env=None, personal=False):
    """Give a task whose workspace is closed a workspace on its worktree, and record it."""
    if not core.valid_task_id(task_id):
        raise DispatchError("invalid task identity")
    child_env, repository, scope, rd = _repo_context(
        repo_slug, cwd, runtime, personal, env, "reopen")
    return _reopen_under_fence(rd=rd, repository=repository, scope=scope, repo_slug=repo_slug,
                               task_id=task_id, session=session, fence=fence,
                               herdr_cli=herdr_cli, env=child_env)


def _settle_index(herdr_cli, task_path, task, index, reasons, workspace_id, env):
    row = task["workers"][index]
    reason = reasons(index)
    base = {"launch_id": row.get("launch_id"), "reason": reason}
    started_before = time.time()
    shell_pid = None
    if reason is None or not _nonempty_str_row(row):
        return {**base, "status": "not-settled"}
    state, record = _row_agent(herdr_cli, row, env)
    if state == "unknown":
        raise DispatchError("settle could not read the row's agent")
    agents, panes = _snapshot(herdr_cli, workspace_id, env)
    agent = "absent"
    if state == "present" and record.get("agent_status") not in AGENT_STATES:
        return {**base, "status": "busy", "agent": "busy", "pane": "untouched"}
    if state == "present":
        identity = (_runtime_identity(herdr_cli, row["pane_id"], row.get("runtime"), env)
                    if _pane_launch_token(panes, row) is None else None)
        if not _occupant_proven(task, index, panes, identity):
            return {**base, "status": "occupant-unverified", "agent": "live",
                    "pane": "untouched"}
        if not row.get("exit_requested"):
            _mark_exit_requested(task_path, task, index, reason)
        agent = _exit_agent(herdr_cli, row, env)
        agents, panes = _snapshot(herdr_cli, workspace_id, env)
        if agent == "exited" and _row_agent(herdr_cli, row, env)[0] != "gone":
            # The exit verdict can go stale before this read; trust the
            # freshest one before deciding whether to close.
            agent = "still-live"
    pane = _pane_verdict(task, row, agents, panes, reasons)
    closing = pane in ("close", "close-workspace")
    if closing and agent == "still-live":
        # The agent never actually exited; keep the pane rather than close
        # one whose agent is still working.
        pane = "kept-occupied"
    elif closing and not (shell_pid := _await_pane_idle(herdr_cli, row["pane_id"], env)):
        # No registered agent is live, but an untracked live process (the
        # user's own shell command) could still occupy the pane.
        pane = "kept-occupied"
    elif closing:
        # herdr has no compare-and-close; re-read right before closing and
        # keep the pane on any change since the verdict snapshot.
        fresh_agents, fresh_panes = _snapshot(herdr_cli, workspace_id, env)
        if _pane_ids(fresh_panes) != _pane_ids(panes):
            pane = "kept-changed"
        elif _row_agent(herdr_cli, row, env)[0] != "gone":
            agent, pane = "still-live", "kept-occupied"
        elif _other_occupants(fresh_agents, row):
            pane = "kept-occupied"
        elif pane == "close-workspace":
            if _workspace_on_task_worktree(herdr_cli, task, workspace_id, env):
                # Never pass the group flag: it also closes linked worktree workspaces.
                _run_herdr(herdr_cli, ["workspace", "close", workspace_id], env=env,
                           json_result=False)
                pane = "workspace-closed"
            else:
                pane = "kept-workspace-unverified"
        else:
            _run_herdr(herdr_cli, ["pane", "close", row["pane_id"]], env=env)
            pane = "closed"
    status = ("exit-incomplete"
              if agent == "still-live" and pane not in ("closed", "workspace-closed")
              else "settled")
    leftovers = _settle_leftovers(herdr_cli, workspace_id, row, agent, pane, shell_pid,
                                  started_before, env)
    return {**base, "status": status, "agent": agent, "pane": pane, **leftovers}


def _settle_leftovers(herdr_cli, workspace_id, row, agent, pane, shell_pid, started_before, env):
    """Stop the row pane's leftover processes when settle closed it, found it gone,
    or itself exited the agent of a kept pane that is now agent-free and idle."""
    pane_id = row["pane_id"]
    if pane in ("closed", "workspace-closed"):
        return stop_pane_leftovers(pane_id, keep_root=shell_pid)
    if pane == "absent":
        return stop_pane_leftovers(pane_id)
    if pane in ("kept-last-pane", "kept-shared", "kept-unsettled") and agent == "exited":
        try:
            agents, _ = _snapshot(herdr_cli, workspace_id, env)
        except DispatchError:
            return {}
        if any(_malformed_agent(a) or a.get("pane_id") == pane_id for a in agents):
            return {}
        idle_pid = _idle_shell_pid(herdr_cli, pane_id, env)
        if idle_pid is not None:
            return stop_pane_leftovers(pane_id, keep_root=idle_pid, started_before=started_before)
    return {}


def _nonempty_str_row(row):
    return all(isinstance(row.get(k), str) and row[k] for k in ("agent", "pane_id"))


def _settlement_reasons(task, rd, task_id, head):
    done = _sidecar(rd, task_id, ".done.json")
    review = _sidecar(rd, task_id, ".review.json")
    payload_root = rd.parent.parent
    ship_report = core.ship_report_ns(rd, task_id)
    ship_handoffs = core.ship_handoff_launches(rd, task_id, task)
    return lambda i: core.row_settlement(task, i, done=done, review=review,
                                         head=head, payload_root=payload_root,
                                         ship_report=ship_report,
                                         ship_handoffs=ship_handoffs)


def settle(*, repo_slug, task_id, session, fence, workspace_id, launch_id, cwd,
           runtime="claude", herdr_cli="herdr", env=None, personal=False):
    """Exit a settled worker row's idle agent and close its pane once every row that used it releases it."""
    child_env, repository, scope, rd = _settle_context(
        repo_slug, task_id, workspace_id, cwd, runtime, personal, env, "settle")
    try:
        with core.owner_transaction(rd, session, fence, context=repository, scope=scope,
                                    expected_slug=repo_slug):
            task_path = rd / "tasks" / f"{task_id}.json"
            task = _read_task(task_path, task_id)
            _validate_task_context(task, repository, repo_slug)
            index = next((i for i, w in enumerate(task.get("workers", []))
                          if isinstance(w, dict) and w.get("launch_id") == launch_id
                          and w.get("workspace_id") == workspace_id), None)
            if index is None:
                raise DispatchError("no worker row for that launch in the workspace")
            reasons = _settlement_reasons(task, rd, task_id, repository["head"])
            result = _settle_index(herdr_cli, task_path, task, index, reasons,
                                   workspace_id, child_env)
            return {**result, "label": _task_label_result(rd, task_id, herdr_cli, child_env)}
    except (OSError, ValueError) as exc:
        raise DispatchError(f"settle could not hold the owner fence: {exc}") from exc


def sweep(*, repo_slug, task_id, session, fence, workspace_id, cwd,
          runtime="claude", herdr_cli="herdr", env=None, personal=False):
    """Settle every worker row of the task in one workspace, oldest first."""
    child_env, repository, scope, rd = _settle_context(
        repo_slug, task_id, workspace_id, cwd, runtime, personal, env, "sweep")
    try:
        with core.owner_transaction(rd, session, fence, context=repository, scope=scope,
                                    expected_slug=repo_slug):
            task_path = rd / "tasks" / f"{task_id}.json"
            task = _read_task(task_path, task_id)
            _validate_task_context(task, repository, repo_slug)
            reasons = _settlement_reasons(task, rd, task_id, repository["head"])
            rows = [_settle_index(herdr_cli, task_path, task, i, reasons,
                                  workspace_id, child_env)
                    for i, w in enumerate(task.get("workers", []))
                    if isinstance(w, dict) and w.get("workspace_id") == workspace_id]
            return {"status": "swept", "rows": rows}
    except (OSError, ValueError) as exc:
        raise DispatchError(f"sweep could not hold the owner fence: {exc}") from exc


def _core_run(verb, *args, ctx, stdin=None):
    """One core CLI call at director scope; the CompletedProcess."""
    argv = [sys.executable, str(Path(core.__file__).resolve()), verb,
            "--repo-slug", ctx["repo_slug"], "--repo-path", ctx["repo_path"],
            "--runtime", ctx["runtime"], *(["--personal"] if ctx["personal"] else []), *args]
    try:
        return subprocess.run(argv, input=stdin, capture_output=True, text=True, check=False,
                              timeout=CORE_CALL_TIMEOUT_SECS, env=ctx["env"])
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise DispatchError(f"core {verb} failed: {type(exc).__name__}") from exc


def _core_ok(verb, *args, ctx, stdin=None):
    """stdout of a core call that must succeed, else DispatchError naming it."""
    process = _core_run(verb, *args, ctx=ctx, stdin=stdin)
    if process.returncode != 0:
        reason = (process.stderr.strip() or process.stdout.strip() or "no reason given").splitlines()[0]
        raise DispatchError(f"{verb} refused: {reason[:200]}")
    return process.stdout


def _core_step(verb, *args, ctx, stdin=None):
    """(ok, stdout or reason) for a core call after the verb's first write.
    Never raises: a failure here is reported as incomplete, not refused."""
    try:
        process = _core_run(verb, *args, ctx=ctx, stdin=stdin)
    except DispatchError as exc:
        return False, f"{exc} (outcome unknown; re-run to replay)"
    if process.returncode != 0:
        return False, (process.stderr.strip() or process.stdout.strip() or "no reason given").splitlines()[0][:200]
    return True, process.stdout


def _last_row(task, phase):
    rows = [w for w in task.get("workers", []) if isinstance(w, dict) and w.get("phase") == phase]
    return rows[-1] if rows else None


def accept_review(*, repo_slug, repo_path, runtime, task_id, session, fence,
                  personal=False, herdr_cli="herdr", env=None):
    """Record an approved review as reviewed, file its lessons, and settle the
    implementer and reviewer (SKILL.md section 5 step 6, approved branch)."""
    if not core.valid_task_id(task_id):
        raise DispatchError("invalid task identity")
    child_env, _repository, _scope, rd = _repo_context(
        repo_slug, repo_path, runtime, personal, env, "accept-review")
    ctx = {"repo_slug": repo_slug, "repo_path": str(repo_path), "runtime": runtime,
           "personal": personal, "env": child_env}
    fenced = ("--session", session, "--fence", str(fence))
    task = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
    worktree = task.get("worktree") or ""
    head = core._git(worktree, "rev-parse", "HEAD")
    if not head:
        raise DispatchError("cannot read the task worktree HEAD")
    review_row, impl_row = _last_row(task, "review"), _last_row(task, "implement")
    if review_row is None:
        raise DispatchError("no review row to accept")
    replay = task.get("status") == "reviewed"
    if not replay:
        _core_ok("confirm-review", "--task-id", task_id, "--workspace",
                 review_row.get("workspace_id") or "", "--head-sha", head, ctx=ctx)
    review = _sidecar(rd, task_id, ".review.json") or {}
    try:
        text = core.read_payload_text(Path(review.get("findings_ref") or ""))
    except (OSError, ValueError):
        text = ""
    source = f"findings {review_row.get('launch_id')}"
    harvested = json.loads(_core_ok("append-lessons", "--task-id", task_id, "--phase", "review",
                                    "--source", source, *fenced, ctx=ctx, stdin=text))
    lessons = {"source": source, "lines": harvested["lines"], "appended": harvested["appended"]}
    if not replay:
        summary = core.findings_summary(text.encode("utf-8")) or {}
        note = (f"review-change approved at {head[:7]} (0 blocking; "
                f"advisories: {summary.get('advisories', 'unknown')})")
        ok, detail = _core_step("write-task", "--task-id", task_id, "--present", *fenced,
                                "--json", json.dumps({**task, "status": "reviewed", "note": note}),
                                ctx=ctx)
        if not ok:
            return {"status": "incomplete", "step": "write-task", "detail": detail,
                    "task_id": task_id, "head": head, "settle": [], "lessons": lessons}
    results = []
    for row in (impl_row, review_row):
        if row is None:
            continue
        try:
            status = settle(repo_slug=repo_slug, task_id=task_id, session=session, fence=fence,
                            workspace_id=row.get("workspace_id"), launch_id=row.get("launch_id"),
                            cwd=worktree, runtime=runtime, herdr_cli=herdr_cli, env=child_env,
                            personal=personal).get("status")
        except DispatchError as exc:
            status = f"error: {exc}"[:200]
        results.append({"launch_id": row.get("launch_id"), "status": status})
    porcelain = core._git(worktree, "--no-optional-locks", "status", "--porcelain")
    return {"status": "reviewed", "task_id": task_id, "head": head,
            "dirty": "no" if porcelain == "" else "yes", "lessons": lessons, "settle": results}


def accept_light(*, repo_slug, repo_path, runtime, task_id, session, fence,
                 personal=False, herdr_cli="herdr", env=None):
    """Record a completed light-tier task as reviewed (no task review) and settle
    its implementer; a task whose diff reaches a full-tier path is reported
    promoted and left for dispatch-review."""
    if not core.valid_task_id(task_id):
        raise DispatchError("invalid task identity")
    child_env, _repository, _scope, rd = _repo_context(
        repo_slug, repo_path, runtime, personal, env, "accept-light")
    ctx = {"repo_slug": repo_slug, "repo_path": str(repo_path), "runtime": runtime,
           "personal": personal, "env": child_env}
    fenced = ("--session", session, "--fence", str(fence))
    task = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
    worktree = task.get("worktree") or ""
    head = core._git(worktree, "rev-parse", "HEAD")
    if not head:
        raise DispatchError("cannot read the task worktree HEAD")
    if core.confirm_light_reason(task, head) is not None:
        process = _core_run("accept-light", "--task-id", task_id, *fenced, ctx=ctx)
        if process.returncode == 3:
            try:
                reasons = json.loads(process.stdout).get("reasons", [])
            except ValueError:
                reasons = []
            return {"status": "promoted", "task_id": task_id, "head": head,
                    "reasons": reasons, "settle": []}
        if process.returncode != 0:
            reason = (process.stderr.strip() or process.stdout.strip() or "no reason given").splitlines()[0]
            raise DispatchError(f"accept-light refused: {reason[:200]}")
        _core_step("present-task", "--task-id", task_id, "--apply", *fenced, ctx=ctx)
    results = []
    impl_row = _last_row(task, "implement")
    if impl_row is not None:
        try:
            status = settle(repo_slug=repo_slug, task_id=task_id, session=session, fence=fence,
                            workspace_id=impl_row.get("workspace_id"),
                            launch_id=impl_row.get("launch_id"), cwd=worktree, runtime=runtime,
                            herdr_cli=herdr_cli, env=child_env, personal=personal).get("status")
        except DispatchError as exc:
            status = f"error: {exc}"[:200]
        results.append({"launch_id": impl_row.get("launch_id"), "status": status})
    porcelain = core._git(worktree, "--no-optional-locks", "status", "--porcelain")
    return {"status": "light-accepted", "task_id": task_id, "head": head,
            "dirty": "no" if porcelain == "" else "yes", "settle": results}


CONTRACT_NOT_IGNORED = ("contract is not ignored: run update to link ~/.gitignore_global, "
                        "or add claude/contracts/ to the repository's ignore rules")


def _git_ok(worktree, *args, env):
    return subprocess.run(["git", "-C", worktree, *args], capture_output=True,
                          env=env, check=False).returncode == 0


def advance(*, repo_slug, repo_path, runtime, task_id, session, fence, focus_file=None,
            personal=False, herdr_cli="herdr", env=None):
    """Advance a confirmed plan to its implement launch (references/phase-advance.md)."""
    if not core.valid_task_id(task_id):
        raise DispatchError("invalid task identity")
    _hold_for_memory()
    child_env, _repository, _scope, rd = _repo_context(
        repo_slug, repo_path, runtime, personal, env, "advance")
    ctx = {"repo_slug": repo_slug, "repo_path": str(repo_path), "runtime": runtime,
           "personal": personal, "env": child_env}
    fenced = ("--session", session, "--fence", str(fence))
    task = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
    done = _sidecar(rd, task_id, ".done.json") or {}
    worktree = task.get("worktree") or ""
    head = core._git(worktree, "rev-parse", "HEAD")
    if not head:
        raise DispatchError("cannot read the task worktree HEAD")
    plan_row = _last_row(task, "plan")
    if plan_row is None:
        raise DispatchError("no plan row to advance")
    ws, pane = plan_row.get("workspace_id") or "", plan_row.get("pane_id") or ""
    confirmed = _core_run("confirm-plan", "--task-id", task_id, "--workspace", ws,
                          "--head-sha", head, ctx=ctx)
    if confirmed.returncode != 0:
        workers = task.get("workers", [])
        later = workers[workers.index(plan_row) + 1:]
        hint = ("; an implement row follows this plan attempt; relaunch by hand "
                "(references/phase-advance.md)"
                if any(isinstance(w, dict) and w.get("phase") == "implement" for w in later) else "")
        raise DispatchError("confirm-plan refused" + hint)
    porcelain = core._git(worktree, "status", "--porcelain")
    if porcelain is None or porcelain:
        raise DispatchError("worktree is dirty")
    rel = task.get("contract_path") or f"claude/contracts/{task_id}-contract.json"
    warnings = []
    if task.get("contract_sha256"):
        pin = _core_ok("verify-contract", "--task-id", task_id, "--worktree", worktree,
                       "--validate-only", ctx=ctx).strip()
    else:
        if _git_ok(worktree, "ls-files", "--error-unmatch", "--", rel, env=child_env):
            warnings.append("legacy tracked contract; untrack it with git rm --cached "
                            "before the branch ships")
        elif not (Path(worktree) / rel).is_file():
            raise DispatchError(f"contract missing: {rel}")
        elif not _git_ok(worktree, "check-ignore", "-q", "--", rel, env=child_env):
            raise DispatchError(CONTRACT_NOT_IGNORED)
        pin = _core_ok("verify-contract", "--task-id", task_id, "--worktree", worktree,
                       "--contract", rel, "--allow-unpinned", "--validate-only", ctx=ctx).strip()
    routes = core.read_config(rd).get("routes", {})
    route = agent_runtime.resolve_route(runtime, agent_runtime.role_for_step("implement"),
                                        "normal", {"routes": routes, "provisional": True})
    if not route.get("ready"):
        raise DispatchError("implement route is not ready")
    source = f"pane {pane} (plan)"
    try:
        text = _run_herdr(herdr_cli, ["pane", "read", pane, "--source", "recent-unwrapped",
                                      "--lines", "200"], env=child_env, json_result=False)
    except DispatchError:
        text, source = "", f"pane {pane} unreadable (plan)"
    harvested = json.loads(_core_ok("append-lessons", "--task-id", task_id, "--phase", "plan",
                                    "--source", source, *fenced, ctx=ctx, stdin=text))
    lessons = {"source": source, "lines": harvested["lines"], "appended": harvested["appended"]}
    record = {**task, "plan_artifacts": task.get("plan_artifacts") or done.get("plan_artifacts"),
              "contract_path": rel, "contract_sha256": pin,
              "note": "plan confirmed; implement launch pending"}

    def incomplete(step, detail):
        return {"status": "incomplete", "step": step, "detail": str(detail)[:200],
                "task_id": task_id, "lessons": lessons, "warnings": warnings}

    ok, detail = _core_step("write-task", "--task-id", task_id, "--present", *fenced,
                            "--json", json.dumps(record), ctx=ctx)
    if not ok:
        return incomplete("write-task", detail)
    focus = ["--focus-file", str(focus_file)] if focus_file else []
    ok, rendered = _core_step("render-brief", "--task-id", task_id, "--phase", "implement",
                              *focus, ctx=ctx)
    if not ok:
        return incomplete("render-brief", rendered)
    brief = json.loads(rendered)
    try:
        settled = settle(repo_slug=repo_slug, task_id=task_id, session=session, fence=fence,
                         workspace_id=ws, launch_id=plan_row.get("launch_id"), cwd=worktree,
                         runtime=runtime, herdr_cli=herdr_cli, env=child_env, personal=personal)
    except DispatchError as exc:
        return incomplete("settle", exc)
    if settled.get("status") != "settled":
        return incomplete("settle", settled.get("status"))
    try:
        launched = launch(repo_slug=repo_slug, task_id=task_id, session=session, fence=fence,
                          workspace_id=ws, pane_id=pane, phase="implement", agent=brief["agent"],
                          route=route, cwd=worktree, sandbox="workspace-write",
                          prompt=core.read_payload_text(Path(brief["brief_path"])),
                          herdr_cli=herdr_cli, env=child_env, personal=personal)
    except DispatchError as exc:
        return incomplete("launch", exc)
    if launched.get("status") != "launched":
        return incomplete("launch", launched.get("status"))
    return {"status": "advanced", "task_id": task_id, "launch_id": launched.get("launch_id"),
            "agent": brief["agent"], "brief_path": brief["brief_path"],
            "contract_sha256": pin, "lessons": lessons, "warnings": warnings}



def _gate_split(herdr_cli, pane_id, worktree, env):
    """A fresh pane split off pane_id, for one gate attempt."""
    split = _run_herdr(herdr_cli, ["pane", "split", pane_id, "--direction", "right",
                                   "--no-focus", "--cwd", worktree], env=env)
    pane = (split.get("pane") or {}).get("pane_id") if isinstance(split, dict) else None
    if not isinstance(pane, str) or not pane:
        raise DispatchError("pane split returned no pane id")
    return pane


def _gate_incomplete(phase, task_id, step, detail, **extra):
    return {"status": "incomplete", "phase": phase, "task_id": task_id, "step": step,
            "detail": str(detail)[:200], **extra}


def _gate_place(phase, *, ctx, rd, task, impl, repo_slug, task_id, session, fence,
                herdr_cli, env):
    """-> (task, workspace_id, pane_id) to split for the gate, or an incomplete result.

    The implement row's workspace is used while it is open on the task worktree;
    otherwise the worktree is reopened and the record re-read."""
    ws = impl.get("workspace_id") or ""
    if _workspace_on_task_worktree(herdr_cli, task, ws, env):
        return task, ws, impl["pane_id"]
    try:
        opened = _reopen_under_fence(
            rd=rd, repository=ctx["repository"], scope=ctx["scope"], repo_slug=repo_slug,
            task_id=task_id, session=session, fence=fence, herdr_cli=herdr_cli, env=env)
        if not opened["pane_id"]:
            raise DispatchError("the reopened workspace has no recorded root pane to split")
        task = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
    except DispatchError as exc:
        return _gate_incomplete(phase, task_id, "reopen", exc)
    return task, opened["workspace_id"], opened["pane_id"]


INFRA_RERUN_LIMIT = 2


def _infra_budget(task, phase, head, infra_rerun, owner_approved):
    """The infra_reruns map to write for a counted re-run, or None; refuses a spent budget."""
    reruns = task.get("infra_reruns") if isinstance(task.get("infra_reruns"), dict) else {}
    entry = reruns.get(phase) if isinstance(reruns.get(phase), dict) else {}
    seen = entry.get("count") if entry.get("head") == head and isinstance(entry.get("count"), int) else 0
    if owner_approved:
        return None
    if seen >= INFRA_RERUN_LIMIT:
        raise DispatchError(
            f"infrastructure re-run budget spent for the {phase} gate at this head; "
            "ask the owner, then pass --owner-approved")
    if not infra_rerun:
        return None
    return {**reruns, phase: {"head": head, "count": seen + 1}}


def _is_deadline_stop(task, head):
    """A review stopped at its deadline: changes-requested at HEAD, latest review launch retired."""
    latest = _last_row(task, "review")
    return (task.get("status") == "changes-requested" and task.get("review_head_sha") == head
            and latest is not None
            and latest.get("launch_id") in (task.get("retired_review_launch_ids") or []))


def _dispatch_review_gate(*, ctx, rd, task, head, repo_slug, task_id, session, fence,
                          focus_file, tier, prior_handoff, runtime, personal, herdr_cli, env,
                          infra_rerun=False, owner_approved=False, owner_override=None):
    _infra_budget(task, "review", head, infra_rerun, owner_approved)
    if tier or prior_handoff:
        raise DispatchError("--tier and --prior-handoff apply to the ship gate only")
    if owner_override:
        raise DispatchError("--owner-override applies to the ship gate only")
    worktree = task.get("worktree") or ""
    if infra_rerun:
        if not _is_deadline_stop(task, head):
            raise DispatchError("--infra-rerun needs a review stopped at its deadline at this head")
    else:
        _core_ok("should-dispatch-review", "--task-id", task_id, "--head-sha", head, ctx=ctx)
        if task.get("review_head_sha"):
            # launch() runs before the new pin is written; a kept pin would retire
            # the fresh reviewer as the prior pin's review.
            raise DispatchError("review_head_sha is set; clear it (stale-review-reset) first")
    porcelain = core._git(worktree, "status", "--porcelain")
    if porcelain is None or porcelain:
        raise DispatchError("worktree is dirty")
    base = task.get("base_sha") or ""
    if head == base or core._git_ancestor(worktree, base, head) != "yes":
        raise DispatchError("HEAD is not ahead of the task base")
    impl = _last_row(task, "implement")
    if impl is None:
        raise DispatchError("no implement row to split the review pane from")
    routes = core.read_config(rd).get("routes", {})
    route = agent_runtime.resolve_route(
        runtime, agent_runtime.role_for_step("implementation-review"), "normal",
        {"routes": routes, "provisional": True})
    if not route.get("ready"):
        raise DispatchError("implementation-review route is not ready")
    ws = impl.get("workspace_id") or ""
    reviews = {w.get("launch_id") for w in task.get("workers", [])
               if isinstance(w, dict) and w.get("phase") == "review"}
    # A reopened workspace holds rows the implement row's workspace does not.
    workspaces = [ws] + sorted({w["workspace_id"] for w in task.get("workers", [])
                                if isinstance(w, dict) and w.get("workspace_id")
                                and w["workspace_id"] != ws})
    swept = {"rows": []}
    try:
        for workspace_id in workspaces:
            result = sweep(repo_slug=repo_slug, task_id=task_id, session=session, fence=fence,
                           workspace_id=workspace_id, cwd=worktree, runtime=runtime,
                           herdr_cli=herdr_cli, env=env, personal=personal)
            swept["rows"].extend(result.get("rows", []))
    except DispatchError as exc:
        return _gate_incomplete("review", task_id, "sweep", exc)
    live = [r.get("launch_id") for r in swept.get("rows", [])
            if r.get("launch_id") in reviews and r.get("status") != "settled"]
    if live:
        return _gate_incomplete("review", task_id, "sweep",
                                "a review row is still live: " + ", ".join(map(str, live)))
    if infra_rerun:
        # The sweep rewrites the record, so re-read it before the combined write.
        current = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
        if not _is_deadline_stop(current, head):
            raise DispatchError("--infra-rerun needs a review stopped at its deadline at this head")
        reruns = _infra_budget(current, "review", head, True, False)
        record = {**current, "status": "completed", "review_head_sha": None,
                  "infra_reruns": reruns}
        ok, detail = _core_step("write-task", "--task-id", task_id, "--present",
                                "--session", session, "--fence", str(fence),
                                "--json", json.dumps(record), ctx=ctx)
        if not ok:
            return _gate_incomplete("review", task_id, "write-task", detail)
    placed = _gate_place("review", ctx=ctx, rd=rd, task=task, impl=impl, repo_slug=repo_slug,
                         task_id=task_id, session=session, fence=fence,
                         herdr_cli=herdr_cli, env=env)
    if isinstance(placed, dict):
        return placed
    task, ws, root_pane = placed
    ok, rendered = _core_step("render-brief", "--task-id", task_id, "--phase", "review",
                              "--focus-file", str(focus_file), ctx=ctx)
    if not ok:
        return _gate_incomplete("review", task_id, "render-brief", rendered)
    brief = json.loads(rendered)
    try:
        pane = _gate_split(herdr_cli, root_pane, worktree, env)
    except DispatchError as exc:
        return _gate_incomplete("review", task_id, "pane-split", exc)
    try:
        launched = launch(repo_slug=repo_slug, task_id=task_id, session=session, fence=fence,
                          workspace_id=ws, pane_id=pane, phase="review", agent=brief["agent"],
                          route=route, cwd=worktree, sandbox="read-only",
                          prompt=core.read_payload_text(Path(brief["brief_path"])),
                          herdr_cli=herdr_cli, env=env, personal=personal)
    except DispatchError as exc:
        return _gate_incomplete("review", task_id, "launch", exc, pane_id=pane)
    if launched.get("status") != "launched":
        return _gate_incomplete("review", task_id, "launch", launched.get("status"), pane_id=pane)
    launch_id = launched.get("launch_id")
    fenced = ("--session", session, "--fence", str(fence))
    current = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
    record = {**current, "status": "review-dispatched", "review_head_sha": head,
              "note": f"review dispatched at {head[:7]}"}
    ok, detail = _core_step("write-task", "--task-id", task_id, "--present", *fenced,
                            "--json", json.dumps(record), ctx=ctx)
    if not ok:
        return _gate_incomplete("review", task_id, "write-task", detail,
                                launch_id=launch_id, pane_id=pane)
    index = {"repo_slug": repo_slug, "role": "review", "task_id": task_id}
    ok, detail = _core_step("write-index", "--workspace", ws, *fenced,
                            "--json", json.dumps(index), ctx=ctx)
    if not ok:
        return _gate_incomplete("review", task_id, "write-index", detail,
                                launch_id=launch_id, pane_id=pane)
    account = ["--runtime", runtime] + (["--personal"] if personal else [])
    follow_up = [core._command(Path(core.__file__).resolve(), "review-deadlines",
                               "--repo-slug", repo_slug, *account)]
    if task.get("kind") == "jira":
        follow_up.append("jira: transition to In Review (SKILL.md section 10)")
    return {"status": "dispatched", "phase": "review", "task_id": task_id,
            "launch_id": launch_id, "agent": brief["agent"], "pane_id": pane,
            "brief_path": brief["brief_path"], "head_sha": head, "follow_up": follow_up}


def _dispatch_ship_gate(*, ctx, rd, task, head, repo_slug, task_id, session, fence,
                        focus_file, tier, prior_handoff, runtime, personal, herdr_cli, env,
                        infra_rerun=False, owner_approved=False, owner_override=None):
    if runtime != "claude":
        raise DispatchError("the ship gate runs on the claude runtime")
    if task.get("status") != "reviewed" or task.get("review_head_sha") != head:
        raise DispatchError("ship needs a reviewed task whose review_head_sha is live HEAD")
    if task.get("light_accept") is not None:
        reason = core.confirm_light_reason(task, head)
        if reason is not None:
            raise DispatchError(
                f"light acceptance does not hold: {reason}; reset the task to completed")
    worktree = task.get("worktree") or ""
    impl = _last_row(task, "implement")
    if impl is None:
        raise DispatchError("no implement row to split the ship pane from")
    routes = core.read_config(rd).get("routes", {})
    route = agent_runtime.resolve_route("claude", "reviewer", "normal",
                                        {"routes": routes, "provisional": True})
    if not route.get("ready"):
        raise DispatchError("reviewer route is not ready")
    pinned_id = task.get("ship_launch_id")
    pinned, stopped, handoff = None, False, None
    if pinned_id:
        pinned = next((w for w in task.get("workers", [])
                       if isinstance(w, dict) and w.get("launch_id") == pinned_id), None)
        if pinned is None:
            raise DispatchError("ship_launch_id names no worker row")
        state, record = _row_agent(herdr_cli, pinned, env)
        if state == "unknown" or (state == "present" and record.get("agent_status") == "working"):
            raise DispatchError("the pinned ship agent may still be running")
        launch_dir = core.ship_launch_dir(rd, task_id, pinned_id)
        handoff = core.read_ship_handoff(launch_dir, pinned_id) if launch_dir is not None else None
        stopped = handoff is None
    for other in task.get("workers", []):
        if (not isinstance(other, dict) or other.get("phase") != "ship"
                or other.get("launch_id") == pinned_id or other.get("status") == "settled"):
            continue
        state, record = _row_agent(herdr_cli, other, env)
        if state == "unknown" or (state == "present" and record.get("agent_status") == "working"):
            raise DispatchError("a ship agent may still be running (an unpinned ship row)")
    reruns = _infra_budget(task, "ship", head, infra_rerun, owner_approved)
    if stopped:
        if not owner_approved and task.get("ship_relaunch_head") == task["review_head_sha"]:
            raise DispatchError("relaunch budget spent for this head; park the task")
        if tier == "delta":
            raise DispatchError("a stopped-run relaunch is a full gate; drop --tier delta")
        tier = "full"
    elif handoff is not None and handoff.get("verdict") != "APPROVE":
        tier = "full"
    fenced = ("--session", session, "--fence", str(fence))
    placed = _gate_place("ship", ctx=ctx, rd=rd, task=task, impl=impl, repo_slug=repo_slug,
                         task_id=task_id, session=session, fence=fence,
                         herdr_cli=herdr_cli, env=env)
    if isinstance(placed, dict):
        return placed
    task, ws, root_pane = placed
    args = ["--task-id", task_id, "--phase", "ship", "--focus-file", str(focus_file)]
    if tier:
        args += ["--tier", tier]
    if prior_handoff:
        args += ["--prior-handoff", str(prior_handoff)]
    if owner_override:
        args += ["--owner-override", str(owner_override)]
    ok, rendered = _core_step("render-brief", *args, ctx=ctx)
    if not ok:
        return _gate_incomplete("ship", task_id, "render-brief", rendered)
    brief = json.loads(rendered)
    if stopped or reruns is not None:
        record = dict(task)
        if stopped:
            record["ship_relaunch_head"] = task["review_head_sha"]
        if reruns is not None:
            record["infra_reruns"] = reruns
        ok, detail = _core_step("write-task", "--task-id", task_id, *fenced,
                                "--json", json.dumps(record), ctx=ctx)
        if not ok:
            return _gate_incomplete("ship", task_id, "write-task", detail)
    try:
        pane = _gate_split(herdr_cli, root_pane, worktree, env)
    except DispatchError as exc:
        return _gate_incomplete("ship", task_id, "pane-split", exc)
    try:
        launched = launch(repo_slug=repo_slug, task_id=task_id, session=session, fence=fence,
                          workspace_id=ws, pane_id=pane, phase="ship", agent=brief["agent"],
                          route=route, cwd=worktree, sandbox="read-only",
                          prompt=core.read_payload_text(Path(brief["brief_path"])),
                          herdr_cli=herdr_cli, env=env, personal=personal)
    except DispatchError as exc:
        return _gate_incomplete("ship", task_id, "launch", exc, pane_id=pane)
    if launched.get("status") != "launched":
        return _gate_incomplete("ship", task_id, "launch", launched.get("status"), pane_id=pane)
    launch_id = launched.get("launch_id")
    current = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
    ok, detail = _core_step("write-task", "--task-id", task_id, "--present", *fenced,
                            "--json", json.dumps({**current, "ship_launch_id": launch_id}),
                            ctx=ctx)
    if not ok:
        return _gate_incomplete("ship", task_id, "write-task", detail,
                                launch_id=launch_id, pane_id=pane)
    settled = []
    if pinned is not None:
        try:
            settled.append(settle(repo_slug=repo_slug, task_id=task_id, session=session,
                                  fence=fence, workspace_id=pinned.get("workspace_id") or ws,
                                  launch_id=pinned_id, cwd=worktree, runtime=runtime,
                                  herdr_cli=herdr_cli, env=env, personal=personal))
        except DispatchError as exc:
            settled.append({"launch_id": pinned_id, "status": "error", "detail": str(exc)[:200]})
    return {"status": "dispatched", "phase": "ship", "task_id": task_id,
            "launch_id": launch_id, "agent": brief["agent"], "pane_id": pane,
            "brief_path": brief["brief_path"], "head_sha": head, "follow_up": [],
            "settle": settled}


def dispatch_gate(*, repo_slug, repo_path, runtime, task_id, session, fence, phase, focus_file,
                  tier=None, prior_handoff=None, personal=False, herdr_cli="herdr", env=None,
                  infra_rerun=False, owner_approved=False, owner_override=None):
    """Dispatch or re-dispatch a review or ship gate (references/dispatch-adapter.md)."""
    if infra_rerun and owner_approved:
        raise DispatchError("--infra-rerun and --owner-approved are mutually exclusive")
    if not core.valid_task_id(task_id):
        raise DispatchError("invalid task identity")
    gates = {"review": _dispatch_review_gate, "ship": _dispatch_ship_gate}
    if phase not in gates:
        raise DispatchError("dispatch-gate phase must be review or ship")
    _hold_for_memory()
    child_env, repository, scope, rd = _repo_context(
        repo_slug, repo_path, runtime, personal, env, "dispatch-gate")
    if not Path(focus_file).is_file():
        raise DispatchError(f"focus file missing: {focus_file}")
    ctx = {"repo_slug": repo_slug, "repo_path": str(repo_path), "runtime": runtime,
           "personal": personal, "env": child_env, "repository": repository, "scope": scope}
    task = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
    head = core._git(task.get("worktree") or "", "rev-parse", "HEAD")
    if not head:
        raise DispatchError("cannot read the task worktree HEAD")
    result = gates[phase](ctx=ctx, rd=rd, task=task, head=head, repo_slug=repo_slug,
                          task_id=task_id, session=session, fence=fence, focus_file=focus_file,
                          tier=tier, prior_handoff=prior_handoff, runtime=runtime,
                          personal=personal, herdr_cli=herdr_cli, env=child_env,
                          infra_rerun=infra_rerun, owner_approved=owner_approved,
                          owner_override=owner_override)
    if infra_rerun:
        fresh = _read_task(rd / "tasks" / f"{task_id}.json", task_id)
        entry = (fresh.get("infra_reruns") or {}).get(phase) or {}
        if entry.get("head") == head:
            result["infra_rerun"] = {"phase": phase, "head": head, "count": entry.get("count")}
    return result


def runtime_main(argv: list[str] | None = None) -> int:
    from herdr_dispatch_cli import runtime_main as cli_runtime_main

    return cli_runtime_main(argv)


def main(argv: list[str] | None = None) -> int:
    from herdr_dispatch_cli import main as cli_main

    return cli_main(argv)


if __name__ == "__main__":
    raise SystemExit(main())
