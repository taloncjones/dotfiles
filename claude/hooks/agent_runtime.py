#!/usr/bin/env python3
from __future__ import annotations

import importlib.util
import json
import math
import os
import re
import signal
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Any


class RouteError(ValueError):
    pass


class UnsupportedLimitError(ValueError):
    pass


CODEX_MODELS = ("gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna")
CLAUDE_MODELS = ("fable", "opus", "sonnet", "haiku")
EFFORTS = ("low", "medium", "high", "xhigh")
EFFORT_RANK = {effort: rank for rank, effort in enumerate(EFFORTS)}
# Quality-tier floor for a config override, compared against the role's
# default model at this effort -- a stronger model may pass at a lower
# effort label, and a weaker model may pass at a higher one. A raising axis
# (critical risk, hard difficulty) raises the floor to the raised default.
EFFORT_FLOOR = "low"
RISK_LEVELS = ("normal", "critical")
DIFFICULTIES = ("routine", "hard")
AVAILABILITY = ("available", "unavailable", "indeterminate")
SANDBOXES = ("read-only", "workspace-write", "danger-full-access")

CODEX_ROUTES = {
    "controller": ("gpt-6-astra", "high"),
    "planner": ("gpt-6-astra", "high"),
    "reviewer": ("gpt-6-astra", "high"),
    "plan_reviewer": ("gpt-6-astra", "high"),
    "development_reviewer": ("gpt-5.6-sol", "high"),
    "skeptic": ("gpt-6-astra", "high"),
    "implementation": ("gpt-5.6-terra", "medium"),
    "read_only": ("gpt-5.6-luna", "medium"),
    "mechanical": ("gpt-5.6-luna", "medium"),
    "think": ("gpt-6-astra", "high"),
}

CLAUDE_ROUTES = {
    "controller": ("opus", "medium"),
    "planner": ("opus", "high"),
    "reviewer": ("opus", "high"),
    "plan_reviewer": ("fable", "medium"),
    "development_reviewer": ("sonnet", "high"),
    "skeptic": ("opus", "high"),
    "implementation": ("sonnet", "medium"),
    "read_only": ("haiku", "medium"),
    "mechanical": ("haiku", "medium"),
    "think": ("fable", "high"),
}

# Quality tier: comparable model/effort strength for the floor checks below,
# so a fallback or override is judged by capability rather than by effort
# label alone. fable/medium is a peer of opus/high (fable needs one less
# effort step for the same design quality), so fable carries a +1 tier offset
# over opus at any given effort label; sonnet and haiku progressively trail
# opus at that label. Codex models have no established peer relationships to
# each other, so their table keeps the prior effort-only comparison uniformly
# (offset 0) rather than special-casing the Codex runtime in the check itself.
CLAUDE_MODEL_TIER = {"fable": 1, "opus": 0, "sonnet": -1, "haiku": -2}
CODEX_MODEL_TIER = {codex_model: 0 for codex_model in CODEX_MODELS}


def _quality_tier(runtime: str, model: str, effort: str) -> int:
    offsets = CLAUDE_MODEL_TIER if runtime == "claude" else CODEX_MODEL_TIER
    return EFFORT_RANK[effort] + offsets[model]


# Same-account fallbacks applied when a role's DEFAULT model -- the one in the
# route table above -- is unavailable and the caller supplied no fallbacks for
# that role. planner and plan_reviewer swap to a fable entry at the tier that
# matches their opus default (fable/medium peers opus/high; fable/high peers
# opus/xhigh) rather than a literal same-effort swap, so a fable fallback is
# never actually weaker than the opus seat it replaces. The planner carries
# two entries so the swap lands on whichever quality floor applies -- the
# opus/high tier normally, the opus/xhigh tier under difficulty=hard, where a
# single fable/medium entry would be skipped by the tier rule and block the
# dispatch. think still roots on fable and keeps its opus/xhigh fallback,
# which only clears the tier check at think's base floor: risk=critical
# raises think's floor to fable/xhigh's own tier, one tier above anything
# opus can reach, so a critical-risk think dispatch with fable down now
# blocks for re-decision instead of silently under-serving on opus. Two
# deliberate limits:
#   - A caller who overrides the route to a different model owns that choice, so
#     the default does not fire. An explicit cheaper pick is never silently
#     escalated back to a higher tier.
#   - A config "fallbacks" entry for a role replaces the default outright,
#     including an empty list to disable fallback for that role.
CLAUDE_FALLBACKS: dict[str, list[dict[str, str]]] = {
    "planner": [
        {"model": "fable", "effort": "medium"},
        {"model": "fable", "effort": "high"},
    ],
    "plan_reviewer": [{"model": "opus", "effort": "high"}],
    "think": [{"model": "opus", "effort": "xhigh"}],
}

CODEX_FALLBACKS: dict[str, list[dict[str, str]]] = {}

# A typo in a default key would degrade silently to "no fallback" with no signal,
# so pin the default keys to real roles at import.
_UNKNOWN_FALLBACK_ROLES = (set(CLAUDE_FALLBACKS) - set(CLAUDE_ROUTES)) | (
    set(CODEX_FALLBACKS) - set(CODEX_ROUTES)
)
if _UNKNOWN_FALLBACK_ROLES:
    raise RouteError(
        f"unknown fallback role in defaults: {min(_UNKNOWN_FALLBACK_ROLES)}"
    )

# Bounded roles boot without MCP servers. The claude.ai connectors and plugin
# MCP listings cost ~2.6k prompt tokens per launch and none of these roles
# uses them (measured 2026-09-23).
SLIM_BOOT_ROLES = (
    "mechanical",
    "read_only",
    "reviewer",
    "development_reviewer",
    "skeptic",
    "plan_reviewer",
)
_UNKNOWN_SLIM_ROLES = set(SLIM_BOOT_ROLES) - set(CLAUDE_ROUTES)
if _UNKNOWN_SLIM_ROLES:
    raise RouteError(f"unknown slim boot role: {min(_UNKNOWN_SLIM_ROLES)}")

CRITICAL_ROLES = ("reviewer", "development_reviewer", "skeptic", "think")
# Difficulty escalates effort within the role's model. The gateway is excluded on
# purpose: it runs at medium so routing judgment stays cheap and the budget lands
# on specialists. The mechanical and read_only tiers are excluded because they are
# human-designated per task -- a task too hard for them should not have been
# designated mechanical or read_only.
DIFFICULTY_ROLES = (
    "planner",
    "implementation",
    "reviewer",
    "development_reviewer",
    "skeptic",
    "think",
)
CONFIG_KEYS = (
    "routes",
    "fallbacks",
    "mechanical",
    "difficulty",
    "parent_effort",
    "provisional",
)

# Pipeline step -> role binding. The single source of truth for which role a
# planning pipeline step dispatches under; role -> model/effort stays in
# CLAUDE_ROUTES / CODEX_ROUTES. Steps are runtime-independent; the runtime
# picks the model table.
PIPELINE_ROUTES: dict[str, str] = {
    "brainstorming": "planner",
    "spec": "planner",
    "writing-plans": "planner",
    "spec-review": "reviewer",
    "plan-review": "plan_reviewer",
    "implement": "implementation",
    "implementation-review": "development_reviewer",
    "review-change": "development_reviewer",
    "co-review": "reviewer",
    "gateway": "controller",
    "read-only": "read_only",
    "mechanical": "mechanical",
}

# A step mapping to a role absent from either policy table would fail only at
# dispatch time, so pin the values to real roles at import.
_UNKNOWN_STEP_ROLES = {
    role
    for role in PIPELINE_ROUTES.values()
    if role not in CLAUDE_ROUTES or role not in CODEX_ROUTES
}
if _UNKNOWN_STEP_ROLES:
    raise RouteError(f"pipeline step maps to unknown role: {min(_UNKNOWN_STEP_ROLES)}")


def role_for_step(step: str) -> str:
    """Map a planning pipeline step to its policy role."""
    try:
        return PIPELINE_ROUTES[step]
    except (KeyError, TypeError):
        raise RouteError(f"unknown pipeline step: {step!r}")


def _workflow_context_module():
    path = (
        Path(__file__).resolve().parents[1] / "skills" / "lib" / "workflow_context.py"
    )
    spec = importlib.util.spec_from_file_location("dotfiles_workflow_context", path)
    if spec is None or spec.loader is None:
        raise RouteError(f"cannot load workflow context provider: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def execution_context(
    cwd: str | os.PathLike[str], runtime: str, personal: bool = False
) -> tuple[dict, dict]:
    try:
        provider = _workflow_context_module()
        repository = provider.repository_context(cwd)
        scope = provider.account_scope(cwd, runtime, personal=personal)
        return repository, scope
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise RouteError(f"cannot resolve workflow context: {exc}") from exc


def strip_pane_identity(environment: dict[str, str]) -> None:
    """A headless child is never the dispatched pane: drop the pane identity
    so the stop gate and the emit verbs treat it as foreign. HERDR_ENV and
    HERDR_WORKSPACE_ID stay; the git-remote guard and the scratch policy
    key on them."""
    environment.pop("HERDR_PANE_ID", None)
    environment.pop("HERDR_TAB_ID", None)


# Herdr agents run gh through this dir (gh_post_shim.py, bin/herdr-shims/).
GH_SHIM_DIR = Path(__file__).resolve().parents[2] / "bin" / "herdr-shims"
GH_SHIM_ANCHOR = GH_SHIM_DIR / "path.sh"


def arm_gh_shim(environment: dict[str, str]) -> None:
    """Put the gh shim first on a herdr child's PATH, and point BASH_ENV at
    the anchor that keeps it first after a login shell rewrites PATH."""
    if environment.get("HERDR_ENV") != "1":
        return
    entries = [e for e in environment.get("PATH", "").split(os.pathsep) if e and e != str(GH_SHIM_DIR)]
    environment["PATH"] = os.pathsep.join([str(GH_SHIM_DIR), *entries])
    if not environment.get("BASH_ENV"):
        environment["BASH_ENV"] = str(GH_SHIM_ANCHOR)


def _apply_launch_environment(environment: dict[str, str], scope: dict) -> None:
    for key, value in scope["launch_env"].items():
        if value is None:
            environment.pop(key, None)
        else:
            environment[key] = value


def _runtime_policy(runtime: str) -> tuple[dict[str, tuple[str, str]], tuple[str, ...]]:
    if runtime == "codex":
        return CODEX_ROUTES, CODEX_MODELS
    if runtime == "claude":
        return CLAUDE_ROUTES, CLAUDE_MODELS
    raise RouteError(f"unsupported runtime: {runtime}")


def _validate_config(config: dict[str, Any] | None) -> dict[str, Any]:
    if config is None:
        return {}
    if not isinstance(config, dict):
        raise RouteError("config must be an object")
    unknown = sorted(set(config) - set(CONFIG_KEYS))
    if unknown:
        if any("account" in key or "config_dir" in key for key in unknown):
            raise RouteError("runtime routing cannot switch accounts")
        raise RouteError(f"unsupported config keys: {', '.join(unknown)}")
    if "parent_effort" in config and config["parent_effort"] not in EFFORTS:
        raise RouteError("parent_effort must be a supported explicit effort")
    if "provisional" in config and not isinstance(config["provisional"], bool):
        raise RouteError("provisional must be a boolean")
    return config


def _difficulty(
    role: str, config: dict[str, Any]
) -> tuple[str | None, str | None, bool | None]:
    if "difficulty" not in config:
        return None, None, None
    block = config["difficulty"]
    if not isinstance(block, dict):
        raise RouteError("difficulty must be an object")
    if set(block) != {"level", "proposed", "confirmed"}:
        raise RouteError("difficulty config requires level, proposed, and confirmed")
    level = block["level"]
    if level not in DIFFICULTIES:
        raise RouteError(f"unsupported difficulty level: {level}")
    proposed = block["proposed"]
    if proposed is not None and proposed not in DIFFICULTIES:
        raise RouteError(f"unsupported proposed difficulty: {proposed}")
    if role not in DIFFICULTY_ROLES:
        raise RouteError(f"difficulty is unsupported for role: {role}")
    if block["confirmed"] is not True:
        raise RouteError("difficulty requires explicit human confirmation")
    return level, proposed, True


def _bump_effort(effort: str) -> str:
    return EFFORTS[min(EFFORT_RANK[effort] + 1, len(EFFORTS) - 1)]


def _route_override(
    runtime: str,
    role: str,
    default_model: str,
    default_effort: str,
    config: dict[str, Any],
    floor_effort: str,
) -> tuple[str, str]:
    routes = config.get("routes", {})
    if not isinstance(routes, dict):
        raise RouteError("routes must be an object")
    unknown_roles = sorted(set(routes) - set(_runtime_policy(runtime)[0]))
    if unknown_roles:
        raise RouteError(f"unsupported route role: {unknown_roles[0]}")
    override = routes.get(role, {})
    if not isinstance(override, dict) or set(override) - {"model", "effort"}:
        raise RouteError("a route override may contain only model and effort")
    model = override.get("model", default_model)
    effort = override.get("effort", default_effort)
    known_models = _runtime_policy(runtime)[1]
    if model not in known_models:
        if runtime == "codex":
            raise RouteError(f"Codex routes require a supported full model ID: {model}")
        raise RouteError(f"unsupported Claude model: {model}")
    if effort not in EFFORTS:
        raise RouteError(f"unsupported effort: {effort}")
    if _quality_tier(runtime, model, effort) < _quality_tier(
        runtime, default_model, floor_effort
    ):
        raise RouteError(
            f"configured {model}/{effort} is below the "
            f"{default_model}/{floor_effort} role floor"
        )
    return model, effort


def _capability(
    capabilities: dict[str, Any] | None, model: str, effort: str
) -> tuple[str, str]:
    if capabilities is None or not isinstance(capabilities, dict):
        return "indeterminate", "indeterminate"
    models = capabilities.get("models")
    if not isinstance(models, dict):
        return "indeterminate", "indeterminate"
    record = models.get(model)
    if not isinstance(record, dict):
        return "indeterminate", "indeterminate"
    availability = record.get("status", "indeterminate")
    if availability not in AVAILABILITY:
        raise RouteError(f"invalid capability status for {model}: {availability}")
    efforts = record.get("efforts")
    if efforts is None:
        return availability, "indeterminate"
    if (
        not isinstance(efforts, list)
        or not all(isinstance(item, str) for item in efforts)
        or any(item not in (*EFFORTS, "max", "ultra") for item in efforts)
    ):
        raise RouteError(f"invalid effort capabilities for {model}")
    return availability, "supported" if effort in efforts else "unsupported"


def discover_capabilities(
    runtime: str, environment: dict[str, str] | None = None
) -> dict[str, Any] | None:
    if runtime == "claude":
        return None
    if runtime != "codex":
        raise RouteError(f"unsupported runtime: {runtime}")
    selected_env = os.environ if environment is None else environment
    codex_home = Path(
        selected_env.get(
            "CODEX_HOME", str(Path(selected_env.get("HOME", "~")) / ".codex")
        )
    ).expanduser()
    catalog_path = codex_home / "models_cache.json"
    try:
        catalog = json.loads(catalog_path.read_text())
    except FileNotFoundError:
        return None
    except (OSError, json.JSONDecodeError) as exc:
        raise RouteError(f"local model catalog is unreadable: {exc}") from exc
    if not isinstance(catalog, dict) or not isinstance(catalog.get("models"), list):
        raise RouteError("local model catalog has an unsupported shape")
    models = {}
    for record in catalog["models"]:
        if not isinstance(record, dict) or record.get("slug") not in CODEX_MODELS:
            continue
        levels = record.get("supported_reasoning_levels")
        if not isinstance(levels, list):
            raise RouteError(f"model catalog lacks effort levels for {record['slug']}")
        efforts = []
        for level in levels:
            if not isinstance(level, dict) or not isinstance(level.get("effort"), str):
                raise RouteError(
                    f"model catalog has an invalid effort for {record['slug']}"
                )
            effort = level["effort"]
            if effort not in (*EFFORTS, "max", "ultra"):
                raise RouteError(
                    f"model catalog has an unknown effort for {record['slug']}"
                )
            if effort not in efforts:
                efforts.append(effort)
        models[record["slug"]] = {
            "status": "indeterminate",
            "efforts": efforts,
        }
    return {
        "models": models,
        "source": "local-model-catalog",
        "authenticated_availability": False,
    }


def _fallbacks(
    runtime: str, role: str, config: dict[str, Any], allow_defaults: bool = True
) -> list[tuple[str, str]]:
    block = config.get("fallbacks", {})
    if not isinstance(block, dict):
        raise RouteError("fallbacks must be an object")
    roles = _runtime_policy(runtime)[0]
    unknown_roles = sorted(set(block) - set(roles))
    if unknown_roles:
        raise RouteError(f"unsupported fallback role: {unknown_roles[0]}")
    if role in block:
        records = block[role]
    elif allow_defaults:
        defaults = CLAUDE_FALLBACKS if runtime == "claude" else CODEX_FALLBACKS
        records = defaults.get(role, [])
    else:
        records = []
    if not isinstance(records, list):
        raise RouteError("role fallbacks must be a list")
    known_models = _runtime_policy(runtime)[1]
    result = []
    for record in records:
        if not isinstance(record, dict) or set(record) != {"model", "effort"}:
            raise RouteError("each fallback requires exactly model and effort")
        model, effort = record["model"], record["effort"]
        if model not in known_models:
            if runtime == "codex":
                raise RouteError(
                    f"Codex routes require a supported full model ID: {model}"
                )
            raise RouteError(f"unsupported Claude model: {model}")
        if effort not in EFFORTS:
            raise RouteError(f"unsupported fallback effort: {effort}")
        result.append((model, effort))
    return result


def resolve_route(
    runtime: str,
    role: str,
    risk: str = "normal",
    config: dict[str, Any] | None = None,
    capabilities: dict[str, Any] | None = None,
) -> dict[str, Any]:
    policy, _ = _runtime_policy(runtime)
    if role not in policy:
        raise RouteError(f"unsupported role: {role}")
    if risk not in RISK_LEVELS:
        raise RouteError(
            "risk must be normal or explicitly critical; diff size is not criticality"
        )
    if risk == "critical" and role not in CRITICAL_ROLES:
        raise RouteError(f"critical risk is unsupported for role: {role}")
    selected_config = _validate_config(config)
    if role == "mechanical":
        mechanical = selected_config.get("mechanical")
        if not isinstance(mechanical, dict):
            raise RouteError("mechanical writing requires an explicit task designation")
        if set(mechanical) != {"designated", "review_gate"}:
            raise RouteError("mechanical config requires designation and review gate")
        if mechanical.get("designated") is not True:
            raise RouteError("mechanical writing requires an explicit task designation")
        if mechanical.get("review_gate") is not True:
            raise RouteError("mechanical writing requires an explicit review gate")

    default_model, default_effort = policy[role]
    difficulty, difficulty_proposed, difficulty_confirmed = _difficulty(
        role, selected_config
    )
    # Each axis was already checked for role eligibility -- risk above, difficulty
    # inside _difficulty -- so an unsupported designation has raised by now rather
    # than being absorbed into this maximum.
    targets = [EFFORT_RANK[default_effort]]
    if difficulty == "hard":
        targets.append(EFFORT_RANK[_bump_effort(default_effort)])
    if risk == "critical":
        targets.append(EFFORT_RANK["xhigh"])
    raised = len(targets) > 1
    default_effort = EFFORTS[max(targets)]
    floor_effort = default_effort if raised else EFFORT_FLOOR
    requested_model, requested_effort = _route_override(
        runtime,
        role,
        default_model,
        default_effort,
        selected_config,
        floor_effort,
    )
    quality_floor = default_effort
    availability, capability = _capability(
        capabilities, requested_model, requested_effort
    )
    selected_model, selected_effort = requested_model, requested_effort
    fallback = None
    blocked_reason = None

    candidates = _fallbacks(
        runtime, role, selected_config, requested_model == default_model
    )
    if availability == "unavailable":
        for candidate_model, candidate_effort in candidates:
            if _quality_tier(runtime, candidate_model, candidate_effort) < _quality_tier(
                runtime, default_model, quality_floor
            ):
                continue
            candidate_availability, candidate_capability = _capability(
                capabilities, candidate_model, candidate_effort
            )
            if (
                candidate_availability == "available"
                and candidate_capability == "supported"
            ):
                selected_model, selected_effort = candidate_model, candidate_effort
                availability, capability = candidate_availability, candidate_capability
                fallback = {
                    "from": requested_model,
                    "reason": "requested-model-unavailable",
                }
                break
        if fallback is None:
            blocked_reason = "no-fallback-meets-quality-floor"

    if blocked_reason is None:
        if availability == "unavailable":
            blocked_reason = "requested-model-unavailable"
        elif availability == "indeterminate":
            blocked_reason = "model-availability-indeterminate"
            if capability == "indeterminate":
                blocked_reason += "+effort-capability-indeterminate"
        elif capability == "indeterminate":
            blocked_reason = "effort-capability-indeterminate"
        elif capability == "unsupported":
            blocked_reason = "requested-effort-unsupported"

    ready = availability == "available" and capability == "supported"
    provisional_reason = None
    if (
        selected_config.get("provisional")
        and blocked_reason
        and all(part.endswith("indeterminate") for part in blocked_reason.split("+"))
    ):
        provisional_reason, blocked_reason, ready = blocked_reason, None, True
    return {
        "runtime": runtime,
        "role": role,
        "risk": risk,
        "difficulty": difficulty,
        "difficulty_proposed": difficulty_proposed,
        "difficulty_confirmed": difficulty_confirmed,
        "requested_model": requested_model,
        "requested_effort": requested_effort,
        "model": selected_model,
        "effort": selected_effort,
        "quality_floor": quality_floor,
        "availability": availability,
        "capability": capability,
        "ready": ready,
        "blocked_reason": blocked_reason,
        "provisional": provisional_reason is not None,
        "provisional_reason": provisional_reason,
        "fallback": fallback,
        "account_action": "preserve",
        "review_gate": role != "mechanical"
        or selected_config["mechanical"]["review_gate"],
    }


def _checked_cwd(cwd: str | os.PathLike[str]) -> str:
    path = os.fspath(cwd)
    if not path or "\x00" in path:
        raise RouteError("cwd must be a non-empty path")
    return path


def _add_dirs(route: dict[str, Any], cwd: str) -> list[str]:
    values = route.get("add_dirs", [])
    if not isinstance(values, list) or len(values) > 2:
        raise RouteError("add_dirs must be a list of at most two narrow roots")
    cwd_path = Path(cwd).resolve()
    selected = []
    for value in values:
        if not isinstance(value, str) or not value or "\x00" in value:
            raise RouteError("add_dirs entries must be absolute paths")
        path = Path(value)
        if not path.is_absolute() or ".." in path.parts:
            raise RouteError(
                "add_dirs entries must be absolute paths without traversal"
            )
        resolved = path.resolve()
        if (
            resolved == Path(resolved.anchor)
            or cwd_path == resolved
            or resolved in cwd_path.parents
        ):
            raise RouteError(
                "add_dirs cannot grant a worktree parent or filesystem root"
            )
        normalized = str(resolved)
        if normalized in selected:
            raise RouteError("add_dirs entries must be unique")
        selected.append(normalized)
    return selected


USAGE_PLUGIN_DIR = Path(__file__).resolve().parents[2] / "claude" / "plugins" / "herdr-usage"


def _personal_repository(scope: dict) -> bool:
    if not isinstance(scope, dict):
        raise RouteError("account scope must be an object")
    personal_repository = scope.get("personal_repository")
    if not isinstance(personal_repository, bool):
        raise RouteError("account scope lacks a boolean personal_repository")
    return personal_repository


def launch_argv(
    route: dict[str, Any],
    cwd: str | os.PathLike[str],
    sandbox: str,
    mode: str = "interactive",
    *,
    scope: dict,
) -> list[str]:
    if not isinstance(route, dict):
        raise RouteError("route must be an object")
    runtime = route.get("runtime")
    model = route.get("model")
    effort = route.get("effort")
    if runtime not in ("claude", "codex") or not isinstance(model, str):
        raise RouteError("route lacks a supported runtime and model")
    if model not in _runtime_policy(runtime)[1]:
        detail = "full model ID" if runtime == "codex" else "model"
        raise RouteError(f"route lacks a supported {detail}: {model}")
    if effort not in EFFORTS:
        raise RouteError("route lacks a supported explicit effort")
    if route.get("ready") is not True:
        raise RouteError(
            f"route is not ready: {route.get('blocked_reason') or 'unknown'}"
        )
    if sandbox not in SANDBOXES:
        raise RouteError(f"unsupported sandbox: {sandbox}")
    if mode not in ("interactive", "headless"):
        raise RouteError(f"unsupported launch mode: {mode}")
    selected_cwd = _checked_cwd(cwd)
    personal_repository = _personal_repository(scope)
    # The machine-wide personal-only policy disables Atlassian regardless of
    # repository, matching the interactive path in zsh/codex-account.zsh.
    disable_atlassian = (
        personal_repository or os.environ.get("CLAUDE_PERSONAL_ONLY") == "1"
    )

    if runtime == "codex":
        add_dirs = _add_dirs(route, selected_cwd)
        if add_dirs and sandbox == "read-only":
            raise RouteError("read-only Codex cannot make lifecycle roots writable")
        lifecycle_approval = route.get("lifecycle_approval")
        if lifecycle_approval not in (None, "auto-review"):
            raise RouteError("unsupported Codex lifecycle approval policy")
        if lifecycle_approval and sandbox != "read-only":
            raise RouteError("lifecycle auto-review is only for read-only Codex")
        argv = ["codex"]
        if mode == "headless":
            argv.append("exec")
        argv.extend(
            [
                "-m",
                model,
                "-c",
                f'model_reasoning_effort="{effort}"',
                *(
                    [
                        "-c",
                        'plugins."atlassian@claude-plugins-official".enabled=false',
                    ]
                    if disable_atlassian
                    else []
                ),
                # Codex passes only core variables to its shells. PATH carries
                # an armed gh shim; this anchor keeps it first in bash and is
                # a no-op otherwise.
                "-c",
                f'shell_environment_policy.set.BASH_ENV="{GH_SHIM_ANCHOR}"',
                "-C",
                selected_cwd,
                "--sandbox",
                sandbox,
            ]
        )
        for directory in add_dirs:
            argv.extend(["--add-dir", directory])
        if lifecycle_approval:
            argv.extend(["-c", 'approvals_reviewer="auto_review"', "-a", "on-request"])
        if mode == "headless":
            argv.extend(["--json", "-"])
        return argv

    add_dirs = _add_dirs(route, selected_cwd)
    if add_dirs and sandbox == "read-only":
        raise RouteError("read-only Claude cannot make extra roots writable")

    permission_modes = {"read-only": "auto", "workspace-write": "auto"}
    if sandbox not in permission_modes:
        raise RouteError(
            "Claude cannot enforce danger-full-access as a sandbox setting"
        )
    argv = ["claude", "--model", model, "--effort", effort]
    for directory in add_dirs:
        argv.extend(["--add-dir", directory])
    if sandbox == "read-only":
        # Plan mode strands an interactive reviewer on approval menus and makes
        # a headless one refuse any command that writes (even a temp-dir test
        # run); deny file-tool writes under the cwd instead ("//" marks an
        # absolute path).
        if not os.path.isabs(selected_cwd) or any(ch in selected_cwd for ch in "*?[]()\\"):
            raise RouteError("read-only Claude cwd cannot be expressed as a deny rule")
        deny = [f"Edit(/{selected_cwd}/**)", f"Write(/{selected_cwd}/**)"]
        argv.extend(["--permission-mode", "auto",
                     "--settings", json.dumps({"permissions": {"deny": deny}})])
    else:
        argv.extend(["--permission-mode", permission_modes[sandbox]])
    if route.get("role") in SLIM_BOOT_ROLES:
        argv.append("--strict-mcp-config")
    if mode == "headless":
        argv.extend(["-p", "--output-format", "stream-json", "--verbose"])
    elif USAGE_PLUGIN_DIR.is_dir():
        argv.extend(["--plugin-dir", str(USAGE_PLUGIN_DIR)])
    return argv


def _json_objects(output: str) -> list[dict[str, Any]]:
    # str.splitlines() also splits on U+2028/U+2029/U+0085 and other
    # non-newline separators, which a model can emit unescaped inside a
    # JSON string value and fracture that line's JSON.
    records = []
    for line in output.split("\n"):
        try:
            value = json.loads(line)
        except (json.JSONDecodeError, TypeError):
            continue
        if isinstance(value, dict):
            records.append(value)
    if not records:
        try:
            value = json.loads(output)
        except (json.JSONDecodeError, TypeError):
            value = None
        if isinstance(value, dict):
            records.append(value)
    return records


def _nonnegative_int(value: Any) -> int | None:
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        return None
    return value


def _nonnegative_number(value: Any) -> int | float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if value < 0 or not math.isfinite(value):
        return None
    return value


# A usage-limit refusal can arrive as an ordinary completion whose text is
# the limit notice. Anchored at the start so a review that quotes it passes.
USAGE_LIMIT_RE = re.compile(
    r"\s*(?:you(?:'|\u2019)ve (?:hit|reached) your (?:[\w-]+ ){0,3}limit\b"
    r"|claude(?: ai)? usage limit reached"
    r"|(?:5-hour|session|weekly|daily|opus|usage) limit reached)",
    re.IGNORECASE,
)


def usage_limit_refusal(text: Any) -> bool:
    return isinstance(text, str) and USAGE_LIMIT_RE.match(text) is not None


def _fail_usage_limit(parsed: dict[str, Any]) -> dict[str, Any]:
    text = parsed["result"]
    if not usage_limit_refusal(text):
        return parsed
    return {
        **parsed,
        "status": "error",
        "result": None,
        "errors": [*parsed["errors"], text.strip()],
    }


def _codex_error(record: dict[str, Any]) -> str:
    error = record.get("error")
    if isinstance(error, dict) and isinstance(error.get("message"), str):
        return error["message"]
    if isinstance(error, str):
        return error
    if isinstance(record.get("message"), str):
        return record["message"]
    return "runtime error"


def parse_runtime_result(runtime: str, output: str) -> dict[str, Any]:
    if runtime not in ("claude", "codex"):
        raise RouteError(f"unsupported runtime: {runtime}")
    if not isinstance(output, str):
        raise TypeError("output must be text")
    records = _json_objects(output)
    if not records:
        return {
            "runtime": runtime,
            "status": "unparseable",
            "result": None,
            "errors": ["no runtime JSON object"],
            "token_usage": None,
            "total_cost_usd": None,
            "num_turns": None,
            "session_id": None,
            "observed_model": None,
            "observed_effort": None,
            "observation": "missing-runtime-metadata",
        }

    if runtime == "claude":
        result_records = [
            record for record in records if record.get("type") == "result"
        ]
        if not result_records:
            return parse_runtime_result("claude", "")
        record = result_records[-1]
        errors = record.get("errors")
        if not isinstance(errors, list) or not all(
            isinstance(item, str) for item in errors
        ):
            errors = []
        is_error = record.get("is_error") is True or str(
            record.get("subtype", "")
        ).startswith("error")
        model_usage = record.get("modelUsage")
        observed_model = None
        if isinstance(model_usage, dict) and len(model_usage) == 1:
            observed_model = next(iter(model_usage))
        return _fail_usage_limit({
            "runtime": "claude",
            "status": "error" if is_error else "success",
            "subtype": record.get("subtype"),
            "result": record.get("structured_output", record.get("result")),
            "errors": errors,
            "token_usage": record.get("usage")
            if isinstance(record.get("usage"), dict)
            else None,
            "total_cost_usd": _nonnegative_number(record.get("total_cost_usd")),
            "num_turns": _nonnegative_int(record.get("num_turns")),
            "session_id": record.get("session_id")
            if isinstance(record.get("session_id"), str)
            else None,
            "observed_model": observed_model,
            "observed_effort": None,
            "observation": "model-usage-only"
            if observed_model
            else "missing-runtime-metadata",
        })

    errors = [
        _codex_error(record)
        for record in records
        if record.get("type") in ("error", "turn.failed")
    ]
    messages = []
    for record in records:
        if record.get("type") != "item.completed":
            continue
        item = record.get("item")
        if isinstance(item, dict) and item.get("type") == "agent_message":
            text = item.get("text")
            if isinstance(text, str):
                messages.append(text)
    completed = [record for record in records if record.get("type") == "turn.completed"]
    usage = None
    if completed and isinstance(completed[-1].get("usage"), dict):
        native_usage = completed[-1]["usage"]
        input_tokens = _nonnegative_int(native_usage.get("input_tokens"))
        output_tokens = _nonnegative_int(native_usage.get("output_tokens"))
        cached_tokens = _nonnegative_int(native_usage.get("cached_input_tokens"))
        if input_tokens is not None and output_tokens is not None:
            usage = {
                "input_tokens": input_tokens,
                "cached_input_tokens": cached_tokens or 0,
                "output_tokens": output_tokens,
                "total_tokens": input_tokens + output_tokens,
            }
    status = "error" if errors else "success" if completed else "unparseable"
    if status == "unparseable" and not errors:
        errors = ["no completed Codex turn"]
    thread_ids = [
        record.get("thread_id")
        for record in records
        if record.get("type") == "thread.started"
        and isinstance(record.get("thread_id"), str)
    ]
    return _fail_usage_limit({
        "runtime": "codex",
        "status": status,
        "result": "\n\n".join(messages) if messages else None,
        "errors": errors,
        "token_usage": usage,
        "total_cost_usd": None,
        "num_turns": None,
        "session_id": thread_ids[-1] if thread_ids else None,
        "observed_model": None,
        "observed_effort": None,
        "observation": "unavailable-from-codex-jsonl",
    })


def _as_text(value: Any) -> str:
    # TimeoutExpired.stdout is raw bytes even for a text-mode Popen.
    if isinstance(value, bytes):
        return value.decode("utf-8", errors="replace")
    return value if isinstance(value, str) else ""


def _timestamp_seconds(value: Any) -> float | None:
    if not isinstance(value, str):
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def _claude_progress(records: list[dict[str, Any]], stopped_at: float) -> dict[str, Any]:
    started: dict[Any, Any] = {}
    assistant_turns = tool_calls = 0
    last_tool = last_event_at = rate_limit_status = None
    last_seconds = None
    for record in records:
        kind, subtype = record.get("type"), record.get("subtype")
        if kind == "system" and subtype == "hook_started":
            started[record.get("hook_id")] = record.get("hook_name")
        elif kind == "system" and subtype == "hook_response":
            started.pop(record.get("hook_id"), None)
        elif kind == "assistant":
            assistant_turns += 1
            message = record.get("message")
            content = message.get("content") if isinstance(message, dict) else None
            for block in content if isinstance(content, list) else []:
                if isinstance(block, dict) and block.get("type") == "tool_use":
                    tool_calls += 1
                    name = block.get("name")
                    last_tool = name if isinstance(name, str) else None
        elif kind == "rate_limit_event":
            info = record.get("rate_limit_info")
            if isinstance(info, dict) and isinstance(info.get("status"), str):
                rate_limit_status = info["status"]
        seconds = _timestamp_seconds(record.get("timestamp"))
        if seconds is not None and (last_seconds is None or seconds > last_seconds):
            last_seconds, last_event_at = seconds, record["timestamp"]
    return {
        "init_seen": any(
            r.get("type") == "system" and r.get("subtype") == "init" for r in records
        ),
        "pending_hooks": [name for name in started.values() if isinstance(name, str)],
        "assistant_turns": assistant_turns,
        "tool_calls": tool_calls,
        "last_tool": last_tool,
        "last_event_at": last_event_at,
        "idle_secs_before_kill": None
        if last_seconds is None
        else max(0, round(stopped_at - last_seconds)),
        "rate_limit_status": rate_limit_status,
    }


def _codex_progress(records: list[dict[str, Any]]) -> dict[str, Any]:
    items = [
        record["item"]
        for record in records
        if record.get("type") == "item.completed" and isinstance(record.get("item"), dict)
    ]
    tools = [
        item.get("type")
        for item in items
        if item.get("type") not in ("agent_message", "reasoning")
    ]
    return {
        "init_seen": any(record.get("type") == "thread.started" for record in records),
        "pending_hooks": None,
        "assistant_turns": sum(1 for item in items if item.get("type") == "agent_message"),
        "tool_calls": len(tools),
        "last_tool": tools[-1] if tools and isinstance(tools[-1], str) else None,
        "last_event_at": None,
        "idle_secs_before_kill": None,
        "rate_limit_status": None,
    }


def _stopped_session_id(runtime: str, records: list[dict[str, Any]]) -> str | None:
    key = "session_id" if runtime == "claude" else "thread_id"
    for record in records:
        if isinstance(record.get(key), str):
            return record[key]
    return None


def _stopped_result(
    runtime: str,
    status: str,
    stdout: str,
    stderr: str,
    stopped_at: float,
    pipe_held: bool,
    signum: int | None = None,
) -> dict[str, Any]:
    """Result for a seat the runner stopped: a timeout or a stop signal."""
    records = _json_objects(stdout)
    progress = (
        _claude_progress(records, stopped_at)
        if runtime == "claude"
        else _codex_progress(records)
    )
    if status == "interrupted":
        observation = "runner-interrupted"
    elif pipe_held:
        observation = "timeout-pipe-held"
    elif not progress["init_seen"]:
        observation = "timeout-before-init"
    elif not progress["assistant_turns"]:
        observation = "timeout-before-first-turn"
    else:
        observation = "timeout-while-working"
    result = {
        "runtime": runtime,
        "status": status,
        "result": None,
        "errors": [stderr] if stderr else [],
        "token_usage": None,
        "total_cost_usd": None,
        "num_turns": None,
        "session_id": _stopped_session_id(runtime, records),
        "observed_model": None,
        "observed_effort": None,
        "observation": observation,
        "timed_out": status == "timeout",
        "progress": progress,
    }
    if signum is not None:
        result["signal"] = signal.Signals(signum).name
    return result


def _with_scope(result: dict[str, Any], scope: dict) -> dict[str, Any]:
    result["account_kind"] = scope["kind"]
    result["account_id"] = scope["account_id"]
    result["scope_id"] = scope["scope_id"]
    return result


def _descendants(root_pid: int) -> list[int]:
    """Every live descendant pid of root_pid, found by walking `ps` ppid
    links. Taken BEFORE the root is killed: a worker that called setsid()
    has left the root's process group, but its ppid still names the root (or
    an intermediate) until that parent dies, so this snapshot is how an
    escaped worker is caught. Best effort; [] when `ps` is unavailable."""
    try:
        listing = subprocess.run(
            ["ps", "-eo", "pid=,ppid="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    children: dict[int, list[int]] = {}
    for line in listing.splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        try:
            pid, ppid = int(parts[0]), int(parts[1])
        except ValueError:
            continue
        children.setdefault(ppid, []).append(pid)
    found: list[int] = []
    stack = [root_pid]
    while stack:
        parent = stack.pop()
        for child in children.get(parent, []):
            if child not in found:
                found.append(child)
                stack.append(child)
    return found


def _kill_after_timeout(
    process: subprocess.Popen, drain_secs: float = 5.0
) -> tuple[str, str, bool]:
    """Terminate a timed-out child AND its escaped workers, then drain its
    output WITHOUT hanging.

    The child runs in its own session (start_new_session=True), so
    os.killpg(pid) reaches the child and every descendant still in its group.
    A descendant that called setsid() -- e.g. a runtime CLI that detaches its
    model worker -- escapes that group: it would keep running (and editing)
    after the runner reports a timeout, and it keeps the stdout/stderr pipe
    open, which makes an UNBOUNDED communicate() block forever draining a
    pipe that never reaches EOF (the observed 34-minute "timeout that never
    returned"). So: snapshot the descendant tree by ppid FIRST, SIGKILL the
    group, then SIGKILL each snapshotted descendant individually (catching
    the setsid worker), then drain with a bound. Returns (stdout, stderr,
    pipe_held); stdout keeps what the child wrote before the kill.

    Best effort by construction: a worker whose intermediate parent already
    exited before the snapshot has been reparented to init, so its ppid no
    longer links it to this tree and it is not found. Such a worker is
    orphaned to the OS rather than tracked; the runner still returns."""
    victims = _descendants(process.pid)
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        pass
    try:
        process.kill()
    except (ProcessLookupError, OSError):
        pass
    for pid in victims:
        try:
            os.kill(pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            pass
    try:
        stdout, stderr = process.communicate(timeout=drain_secs)
        return _as_text(stdout), _as_text(stderr), False
    except subprocess.TimeoutExpired as drain:
        # A detached (setsid) descendant still holds the pipe; stop waiting.
        # The exception still carries everything read so far.
        partial = _as_text(drain.stdout)
        for stream in (process.stdout, process.stderr, process.stdin):
            try:
                if stream is not None:
                    stream.close()
            except OSError:
                pass
        return partial, "", True


_STOP_SIGNALS = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
# time.monotonic stops during system sleep, so a deadline on it outlives the
# wall-clock budget; time.time keeps counting. Tests patch both names.
_deadline_clock = time.time
_WAIT_SLICE_SECS = 5.0


class _RunnerInterrupted(Exception):
    def __init__(self, signum: int) -> None:
        super().__init__(signum)
        self.signum = signum


class _StopSignals:
    """Turn a stop signal into _RunnerInterrupted once the seat child exists.

    A signal before the child exists is held and raised by arm(), so a signal
    landing inside Popen still reaps the child. A disposition inherited as
    SIG_IGN (nohup) is left alone."""

    def __init__(self) -> None:
        self.previous: dict[int, Any] = {}
        self.pending: int | None = None
        self.armed = False

    def install(self) -> None:
        if threading.current_thread() is not threading.main_thread():
            return
        for sig in _STOP_SIGNALS:
            if signal.getsignal(sig) is signal.SIG_IGN:
                continue
            self.previous[sig] = signal.signal(sig, self._handle)

    def _handle(self, signum: int, _frame: Any) -> None:
        if not self.armed:
            if self.pending is None:
                self.pending = signum
            return
        self.ignore()
        raise _RunnerInterrupted(signum)

    def arm(self) -> None:
        self.armed = True
        if self.pending is not None:
            self.ignore()
            raise _RunnerInterrupted(self.pending)

    def ignore(self) -> None:
        for sig in self.previous:
            signal.signal(sig, signal.SIG_IGN)

    def restore(self) -> None:
        for sig, handler in self.previous.items():
            # getsignal() returns None for a handler not installed from Python.
            signal.signal(sig, signal.SIG_DFL if handler is None else handler)


def run_bounded(
    route: dict[str, Any],
    prompt: str,
    cwd: str | os.PathLike[str],
    sandbox: str,
    *,
    timeout_secs: float,
    max_turns: int | None = None,
    max_budget_usd: float | None = None,
    env: dict[str, str] | None = None,
    personal: bool = False,
) -> dict[str, Any]:
    runtime = route.get("runtime") if isinstance(route, dict) else None
    if runtime not in ("claude", "codex"):
        raise RouteError("route lacks a supported runtime")
    if isinstance(timeout_secs, bool) or not isinstance(timeout_secs, (int, float)):
        raise UnsupportedLimitError("timeout_secs must be a positive number")
    if not math.isfinite(timeout_secs) or timeout_secs <= 0:
        raise UnsupportedLimitError("timeout_secs must be a positive number")
    if runtime == "codex" and max_turns is not None:
        raise UnsupportedLimitError("Codex cannot enforce max_turns")
    if runtime == "codex" and max_budget_usd is not None:
        raise UnsupportedLimitError("Codex cannot enforce max_budget_usd")

    _repository, scope = execution_context(cwd, runtime, personal)
    argv = launch_argv(route, cwd, sandbox, mode="headless", scope=scope)
    if runtime == "claude":
        if max_turns is not None:
            if (
                isinstance(max_turns, bool)
                or not isinstance(max_turns, int)
                or max_turns <= 0
            ):
                raise UnsupportedLimitError("max_turns must be a positive integer")
            argv.extend(["--max-turns", str(max_turns)])
        if max_budget_usd is not None:
            if (
                isinstance(max_budget_usd, bool)
                or not isinstance(max_budget_usd, (int, float))
                or not math.isfinite(max_budget_usd)
                or max_budget_usd <= 0
            ):
                raise UnsupportedLimitError("max_budget_usd must be a positive number")
            argv.extend(["--max-budget-usd", str(max_budget_usd)])

    child_env = dict(os.environ if env is None else env)
    strip_pane_identity(child_env)
    _apply_launch_environment(child_env, scope)
    arm_gh_shim(child_env)
    # herdr_stop_gate allows any stop carrying this: a bounded child is a
    # helper, and a `-p` child does act on a stop-hook nudge.
    child_env["HERDR_BOUNDED_CHILD"] = "1"
    if sandbox == "read-only":
        # Review seats run repository code in co-review snapshots; bytecode
        # caches there make snapshot cleanup refuse.
        child_env["PYTHONDONTWRITEBYTECODE"] = "1"
    stops = _StopSignals()
    stops.install()
    process = None
    try:
        process = subprocess.Popen(
            argv,
            cwd=_checked_cwd(cwd),
            env=child_env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        stops.arm()
        deadline = _deadline_clock() + timeout_secs
        pending_input = prompt
        while True:
            remaining = deadline - _deadline_clock()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(argv, timeout_secs)
            try:
                stdout, stderr = process.communicate(
                    pending_input, timeout=min(_WAIT_SLICE_SECS, remaining)
                )
                break
            except subprocess.TimeoutExpired:
                pending_input = None
    except subprocess.TimeoutExpired:
        stops.ignore()
        stdout, stderr, pipe_held = _kill_after_timeout(process)
        return _with_scope(
            _stopped_result(runtime, "timeout", stdout, stderr.strip(), time.time(), pipe_held),
            scope,
        )
    except _RunnerInterrupted as interrupted:
        stdout, stderr = "", ""
        if process is not None:
            stdout, stderr, _pipe_held = _kill_after_timeout(process)
        return _with_scope(
            _stopped_result(
                runtime, "interrupted", stdout, stderr.strip(), time.time(),
                False, interrupted.signum,
            ),
            scope,
        )
    finally:
        # A late signal only records from here on; it must not raise past the result.
        stops.armed = False
        stops.restore()

    result = _with_scope(parse_runtime_result(runtime, stdout), scope)
    result["exit_code"] = process.returncode
    result["timed_out"] = False
    if process.returncode != 0 and result["status"] == "success":
        result["status"] = "error"
    if stderr.strip():
        result["errors"] = [*result["errors"], stderr.strip()]
    return result


def main(argv: list[str] | None = None) -> int:
    from herdr_dispatch_cli import runtime_main

    return runtime_main(argv)


if __name__ == "__main__":
    raise SystemExit(main())
