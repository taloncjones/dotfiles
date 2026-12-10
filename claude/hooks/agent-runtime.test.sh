#!/usr/bin/env bash
set -uo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
export PYTHONPATH="$ROOT/claude/hooks${PYTHONPATH:+:$PYTHONPATH}"
export DOTFILES_TEST_ROOT="$ROOT"
export UV_CACHE_DIR="${TMPDIR:-/tmp}/dotfiles-agent-runtime-uv-cache"
if command -v uv >/dev/null 2>&1; then
  PYTHON=(uv run --offline --no-project python)
else
  PYTHON=(python3)
fi

"${PYTHON[@]}" - <<'PY'
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import agent_runtime as runtime


# Fixtures choose their account scope explicitly; inherited selectors must not
# turn a neutral test repository into a machine-policy personal repository.
os.environ.pop("WORKFLOW_PERSONAL_ACCOUNT", None)
os.environ.pop("CLAUDE_PERSONAL_ONLY", None)


PASS = 0
FAIL = 0


def check(name, test):
    global PASS, FAIL
    try:
        test()
    except Exception as exc:
        FAIL += 1
        print(f"FAIL  {name}: {exc}")
    else:
        PASS += 1
        print(f"PASS  {name}")


def raises(error, call, text=None):
    try:
        call()
    except error as exc:
        if text is not None:
            assert text in str(exc), (text, str(exc))
        return
    raise AssertionError(f"expected {error.__name__}")


def model(status="available", efforts=("low", "medium", "high", "xhigh")):
    return {"status": status, "efforts": list(efforts)}


def codex_capabilities():
    return {
        "models": {
            "gpt-6-astra": model(),
            "gpt-5.6-sol": model(),
            "gpt-5.6-terra": model(),
            "gpt-5.6-luna": model(efforts=("low", "medium", "high", "xhigh", "max")),
        }
    }


def test_model_catalog_discovers_effort_without_claiming_availability():
    with tempfile.TemporaryDirectory() as td:
        home = Path(td)
        (home / "models_cache.json").write_text(
            json.dumps(
                {
                    "models": [
                        {
                            "slug": "gpt-6-astra",
                            "supported_reasoning_levels": [
                                {"effort": "high"},
                                {"effort": "xhigh"},
                            ],
                        }
                    ]
                }
            )
        )
        caps = runtime.discover_capabilities("codex", {"CODEX_HOME": str(home)})
    assert caps == {
        "models": {
            "gpt-6-astra": {
                "status": "indeterminate",
                "efforts": ["high", "xhigh"],
            }
        },
        "source": "local-model-catalog",
        "authenticated_availability": False,
    }, caps
    route = runtime.resolve_route(
        "codex", "reviewer", risk="critical", capabilities=caps
    )
    assert route["capability"] == "supported", route
    assert route["availability"] == "indeterminate", route
    assert route["ready"] is False, route


def test_codex_role_table():
    caps = codex_capabilities()
    expected = {
        "controller": ("gpt-6-astra", "high"),
        "planner": ("gpt-6-astra", "high"),
        "reviewer": ("gpt-6-astra", "high"),
        "skeptic": ("gpt-6-astra", "high"),
        "implementation": ("gpt-5.6-terra", "medium"),
        "read_only": ("gpt-5.6-luna", "medium"),
        "think": ("gpt-6-astra", "high"),
    }
    for role, wanted in expected.items():
        route = runtime.resolve_route("codex", role, capabilities=caps)
        assert (route["model"], route["effort"]) == wanted, (role, route)
        assert route["availability"] == "available", route
        assert route["account_action"] == "preserve", route
        assert "account" not in route and "config_dir" not in route, route


def test_pipeline_steps_bind_to_policy_routes():
    expected = {
        "brainstorming": ("claude", "planner", "opus", "high"),
        "spec": ("claude", "planner", "opus", "high"),
        "writing-plans": ("claude", "planner", "opus", "high"),
        "implement": ("claude", "implementation", "sonnet", "medium"),
        "implementation-review": ("claude", "development_reviewer", "sonnet", "high"),
        "review-change": ("codex", "development_reviewer", "gpt-5.6-sol", "high"),
        "gateway": ("claude", "controller", "opus", "medium"),
        "read-only": ("claude", "read_only", "haiku", "medium"),
        "spec-review": ("codex", "reviewer", "gpt-6-astra", "high"),
        "plan-review": ("claude", "plan_reviewer", "fable", "medium"),
        "co-review": ("codex", "reviewer", "gpt-6-astra", "high"),
    }
    for step, (rt, role, wanted_model, wanted_effort) in expected.items():
        assert runtime.role_for_step(step) == role, (step, role)
        caps = codex_capabilities() if rt == "codex" else None
        route = runtime.resolve_route(rt, role, capabilities=caps)
        assert (route["model"], route["effort"]) == (wanted_model, wanted_effort), (step, route)


def test_plan_review_seat_is_separate_from_spec_review():
    # spec-review and co-review share the reviewer role and stay opus/high;
    # plan-review is the only step on the cheaper single-pass seat.
    assert runtime.role_for_step("plan-review") == "plan_reviewer"
    assert runtime.role_for_step("spec-review") == "reviewer"
    assert runtime.role_for_step("co-review") == "reviewer"
    plan_review = runtime.resolve_route("claude", "plan_reviewer")
    assert (plan_review["model"], plan_review["effort"]) == ("fable", "medium"), plan_review
    spec_review = runtime.resolve_route("claude", "reviewer")
    assert (spec_review["model"], spec_review["effort"]) == ("opus", "high"), spec_review
    # On Codex the new role is deliberately identical to reviewer, so the Codex
    # lane sees no behaviour change.
    codex = runtime.resolve_route(
        "codex", "plan_reviewer", capabilities=codex_capabilities()
    )
    assert (codex["model"], codex["effort"]) == ("gpt-6-astra", "high"), codex
    # The seat is one bounded pass: neither escalation axis applies to it.
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route("claude", "plan_reviewer", risk="critical"),
        "critical risk is unsupported for role",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "plan_reviewer",
            config={"difficulty": {"level": "hard", "proposed": "hard", "confirmed": True}},
        ),
        "difficulty is unsupported for role",
    )


def test_mechanical_step_maps_to_haiku_with_designation():
    assert runtime.role_for_step("mechanical") == "mechanical"
    cfg = {"mechanical": {"designated": True, "review_gate": True}}
    route = runtime.resolve_route("claude", "mechanical", config=cfg)
    assert (route["model"], route["effort"]) == ("haiku", "medium"), route


def test_planning_step_never_resolves_to_sonnet():
    route = runtime.resolve_route("claude", runtime.role_for_step("brainstorming"))
    assert route["model"] != "sonnet", route


def test_brainstorming_step_falls_back_to_fable_when_opus_unavailable():
    caps = {"models": {
        "opus": {"status": "unavailable", "efforts": ["high", "xhigh"]},
        "fable": {"status": "available", "efforts": ["high", "xhigh"]},
    }}
    route = runtime.resolve_route("claude", runtime.role_for_step("brainstorming"), capabilities=caps)
    assert (route["model"], route["effort"]) == ("fable", "high"), route


def test_pipeline_route_mutation_breaks_conformance():
    def conformance_assertion():
        route = runtime.resolve_route("claude", runtime.role_for_step("brainstorming"))
        assert route["model"] == "opus", route

    conformance_assertion()
    original = dict(runtime.PIPELINE_ROUTES)
    try:
        runtime.PIPELINE_ROUTES["brainstorming"] = "implementation"
        raises(AssertionError, conformance_assertion)
    finally:
        runtime.PIPELINE_ROUTES.clear()
        runtime.PIPELINE_ROUTES.update(original)
    conformance_assertion()


def test_unknown_pipeline_step_is_rejected():
    raises(runtime.RouteError, lambda: runtime.role_for_step("deploy"), "unknown pipeline step")


def test_route_step_cli_derives_role_from_pipeline_step():
    caps = json.dumps({"models": {"opus": {"status": "available", "efforts": ["high", "xhigh"]}}})
    step_process = subprocess.run(
        [sys.executable, runtime.__file__, "route", "--runtime", "claude",
         "--step", "brainstorming", "--capabilities-json", caps],
        check=True, capture_output=True, text=True,
    )
    route = json.loads(step_process.stdout)
    assert route["role"] == "planner", route
    assert (route["model"], route["effort"]) == ("opus", "high"), route
    assert route["ready"] is True, route

    both = subprocess.run(
        [sys.executable, runtime.__file__, "route", "--runtime", "claude",
         "--step", "brainstorming", "--role", "planner"],
        capture_output=True, text=True,
    )
    assert both.returncode != 0, both.stdout

    neither = subprocess.run(
        [sys.executable, runtime.__file__, "route", "--runtime", "claude"],
        capture_output=True, text=True,
    )
    assert neither.returncode != 0, neither.stdout


def test_route_cli_honors_config_routes_effort():
    at_floor = subprocess.run(
        [sys.executable, runtime.__file__, "route", "--runtime", "claude",
         "--role", "implementation", "--risk", "normal",
         "--config-json", json.dumps({"routes": {"implementation": {"effort": "low"}}})],
        check=True, capture_output=True, text=True,
    )
    route = json.loads(at_floor.stdout)
    assert route["requested_effort"] == "low", route

    below_raised_floor = subprocess.run(
        [sys.executable, runtime.__file__, "route", "--runtime", "claude",
         "--role", "implementation", "--risk", "normal",
         "--config-json", json.dumps({
             "difficulty": {"level": "hard", "proposed": "hard", "confirmed": True},
             "routes": {"implementation": {"effort": "low"}},
         })],
        capture_output=True, text=True,
    )
    assert below_raised_floor.returncode != 0, below_raised_floor.stdout
    error = json.loads(below_raised_floor.stdout)
    assert "below the sonnet/high role floor" in error["error"], error


def test_route_cli_rejects_repeated_config_json():
    difficulty_config = json.dumps(
        {"difficulty": {"level": "hard", "proposed": "hard", "confirmed": True}}
    )
    repeated = subprocess.run(
        [sys.executable, runtime.__file__, "route", "--runtime", "claude",
         "--role", "implementation", "--risk", "normal",
         "--config-json", difficulty_config,
         "--config-json", json.dumps({"routes": {}})],
        capture_output=True, text=True,
    )
    assert repeated.returncode != 0, repeated.stdout
    error = json.loads(repeated.stdout)
    assert "--config-json may be given once" in error["error"], error

    merged = subprocess.run(
        [sys.executable, runtime.__file__, "route", "--runtime", "claude",
         "--role", "implementation", "--risk", "normal",
         "--config-json", json.dumps(
             {"difficulty": {"level": "hard", "proposed": "hard", "confirmed": True},
              "routes": {}}
         )],
        check=True, capture_output=True, text=True,
    )
    route = json.loads(merged.stdout)
    assert route["requested_effort"] == "high", route
    assert route["difficulty"] == "hard", route


def _extract_route_config_snippet():
    doc = (
        Path(os.environ["DOTFILES_TEST_ROOT"])
        / "claude/skills/herdr-orchestration/references/dispatch-adapter.md"
    )
    text = doc.read_text()
    for block in re.findall(r"```bash\n(.*?)```", text, re.DOTALL):
        lines = block.splitlines()
        if lines and lines[0].strip().startswith('ROUTE_CONFIG="$(python3 -'):
            unindented = [line[3:] if line.startswith("   ") else line for line in lines]
            return "\n".join(
                line for line in unindented
                if not line.strip().startswith('python3 "$RUNTIME" route')
            )
    raise AssertionError("route config snippet not found in references/dispatch-adapter.md")


def test_skill_route_config_snippet_merges_difficulty():
    snippet = _extract_route_config_snippet()
    with tempfile.TemporaryDirectory() as tmp:
        config_path = Path(tmp) / "config.json"
        config_path.write_text(
            json.dumps({"routes": {"development_reviewer": {"effort": "high"}}})
        )
        script = snippet.replace(
            '"$STATE_ROOT/<slug>/config.json"', f'"{config_path}"'
        )
        script += "\nprintf '%s\\n' \"$ROUTE_CONFIG\"\n"

        env_without_difficulty = {
            k: v for k, v in os.environ.items() if k != "DIFFICULTY_JSON"
        }
        without_difficulty = subprocess.run(
            ["bash", "-c", script],
            capture_output=True, text=True,
            env=env_without_difficulty,
        )
        assert without_difficulty.returncode == 0, without_difficulty.stderr
        route_config = json.loads(without_difficulty.stdout)
        assert route_config == {
            "routes": {"development_reviewer": {"effort": "high"}}
        }, route_config

        env_with_difficulty = dict(os.environ)
        env_with_difficulty["DIFFICULTY_JSON"] = json.dumps(
            {"level": "hard", "proposed": "hard", "confirmed": True}
        )
        with_difficulty = subprocess.run(
            ["bash", "-c", script],
            capture_output=True, text=True,
            env=env_with_difficulty,
        )
        assert with_difficulty.returncode == 0, with_difficulty.stderr
        route_config_with_difficulty = json.loads(with_difficulty.stdout)
        assert route_config_with_difficulty == {
            "routes": {"development_reviewer": {"effort": "high"}},
            "difficulty": {"level": "hard", "proposed": "hard", "confirmed": True},
        }, route_config_with_difficulty

        routed = subprocess.run(
            [sys.executable, runtime.__file__, "route", "--runtime", "claude",
             "--role", "implementation", "--risk", "normal",
             "--config-json", with_difficulty.stdout.strip()],
            check=True, capture_output=True, text=True,
        )
        route = json.loads(routed.stdout)
        assert route["difficulty"] == "hard", route
        assert route["requested_effort"] == "high", route


def test_critical_routes_are_explicit_xhigh():
    caps = codex_capabilities()
    for role in ("reviewer", "think"):
        route = runtime.resolve_route("codex", role, risk="critical", capabilities=caps)
        assert route["model"] == "gpt-6-astra", route
        assert route["effort"] == "xhigh", route
        assert route["quality_floor"] == "xhigh", route
        assert route["risk"] == "critical", route


def test_development_reviewer_routes_normal_and_critical():
    assert runtime.CODEX_ROUTES["development_reviewer"] == ("gpt-5.6-sol", "high")
    assert runtime.CLAUDE_ROUTES["development_reviewer"] == ("sonnet", "high")
    for selected_runtime, expected_model, capabilities in (
        ("claude", "sonnet", None),
        ("codex", "gpt-5.6-sol", codex_capabilities()),
    ):
        ordinary = runtime.resolve_route(
            selected_runtime,
            "development_reviewer",
            capabilities=capabilities,
        )
        assert (ordinary["model"], ordinary["effort"], ordinary["risk"]) == (
            expected_model,
            "high",
            "normal",
        ), ordinary
        critical = runtime.resolve_route(
            selected_runtime,
            "development_reviewer",
            risk="critical",
            capabilities=capabilities,
        )
        assert (critical["model"], critical["effort"], critical["quality_floor"]) == (
            expected_model,
            "xhigh",
            "xhigh",
        ), critical


def test_parent_xhigh_is_not_inherited():
    route = runtime.resolve_route(
        "codex",
        "reviewer",
        config={"parent_effort": "xhigh"},
        capabilities=codex_capabilities(),
    )
    assert route["effort"] == "high", route
    assert route["requested_effort"] == "high", route


def test_mechanical_writing_needs_designation_and_review_gate():
    caps = codex_capabilities()
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route("codex", "mechanical", capabilities=caps),
        "designation",
    )
    route = runtime.resolve_route(
        "codex",
        "mechanical",
        config={"mechanical": {"designated": True, "review_gate": True}},
        capabilities=caps,
    )
    assert (route["model"], route["effort"]) == ("gpt-5.6-luna", "medium"), route
    assert route["review_gate"] is True, route


def test_aliases_efforts_and_diff_size_risk_are_rejected():
    caps = codex_capabilities()
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "codex",
            "reviewer",
            config={"routes": {"reviewer": {"model": "astra"}}},
            capabilities=caps,
        ),
        "full model ID",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "codex",
            "reviewer",
            config={"routes": {"reviewer": {"effort": "ultra"}}},
            capabilities=caps,
        ),
        "effort",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route("codex", "reviewer", risk="large_diff", capabilities=caps),
        "risk",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "codex", "reviewer", config={"account": "work"}, capabilities=caps
        ),
        "switch accounts",
    )
    forged = runtime.resolve_route("codex", "reviewer", capabilities=caps)
    raises(
        runtime.RouteError,
        lambda: runtime.launch_argv(
            {**forged, "model": "astra"},
            "/tmp/repo",
            "read-only",
            scope={"personal_repository": False},
        ),
        "full model ID",
    )


def test_unavailable_falls_back_but_indeterminate_does_not():
    caps = codex_capabilities()
    caps["models"]["gpt-6-astra"]["status"] = "unavailable"
    config = {"fallbacks": {"reviewer": [{"model": "gpt-5.6-sol", "effort": "high"}]}}
    route = runtime.resolve_route("codex", "reviewer", config=config, capabilities=caps)
    assert (route["model"], route["effort"]) == ("gpt-5.6-sol", "high"), route
    assert route["fallback"] == {
        "from": "gpt-6-astra",
        "reason": "requested-model-unavailable",
    }, route

    caps["models"]["gpt-6-astra"]["status"] = "indeterminate"
    route = runtime.resolve_route("codex", "reviewer", config=config, capabilities=caps)
    assert route["model"] == "gpt-6-astra", route
    assert route["availability"] == "indeterminate", route
    assert route["fallback"] is None, route


def test_fallback_never_lowers_critical_floor():
    caps = codex_capabilities()
    caps["models"]["gpt-6-astra"]["status"] = "unavailable"
    config = {"fallbacks": {"reviewer": [{"model": "gpt-5.6-sol", "effort": "high"}]}}
    route = runtime.resolve_route(
        "codex", "reviewer", risk="critical", config=config, capabilities=caps
    )
    assert route["model"] == "gpt-6-astra", route
    assert route["availability"] == "unavailable", route
    assert route["blocked_reason"] == "no-fallback-meets-quality-floor", route


def test_unknown_effort_capability_stays_explicit():
    caps = codex_capabilities()
    del caps["models"]["gpt-6-astra"]["efforts"]
    route = runtime.resolve_route(
        "codex", "reviewer", risk="critical", capabilities=caps
    )
    assert route["capability"] == "indeterminate", route
    assert route["ready"] is False, route
    assert route["blocked_reason"] == "effort-capability-indeterminate", route


def test_unsupported_effort_is_never_lowered():
    caps = codex_capabilities()
    caps["models"]["gpt-6-astra"]["efforts"] = ["low", "medium", "high"]
    route = runtime.resolve_route(
        "codex", "reviewer", risk="critical", capabilities=caps
    )
    assert route["effort"] == "xhigh", route
    assert route["capability"] == "unsupported", route
    assert route["ready"] is False, route
    assert route["blocked_reason"] == "requested-effort-unsupported", route


def test_explicit_provisional_launch_preserves_unknown_capability():
    caps = codex_capabilities()
    caps["models"]["gpt-6-astra"]["status"] = "indeterminate"
    route = runtime.resolve_route(
        "codex", "reviewer", config={"provisional": True}, capabilities=caps
    )
    assert route["ready"] is True, route
    assert route["availability"] == "indeterminate", route
    assert route["capability"] == "supported", route
    assert route["provisional"] is True, route
    assert route["provisional_reason"] == "model-availability-indeterminate", route
    claude = runtime.resolve_route(
        "claude", "reviewer", config={"provisional": True}, capabilities=None
    )
    assert claude["ready"] is True, claude
    assert claude["availability"] == "indeterminate", claude
    assert claude["capability"] == "indeterminate", claude
    assert claude["provisional_reason"] == (
        "model-availability-indeterminate+effort-capability-indeterminate"
    ), claude
    caps["models"]["gpt-6-astra"]["status"] = "unavailable"
    route = runtime.resolve_route(
        "codex", "reviewer", config={"provisional": True}, capabilities=caps
    )
    assert route["ready"] is False and route["provisional"] is False, route
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "codex", "reviewer", config={"provisional": "yes"}, capabilities=caps
        ),
        "provisional",
    )


def test_native_argv_mappings_are_exact():
    caps = codex_capabilities()
    codex_route = runtime.resolve_route("codex", "implementation", capabilities=caps)
    assert runtime.launch_argv(
        codex_route,
        "/tmp/work tree",
        "workspace-write",
        mode="interactive",
        scope={"personal_repository": False},
    ) == [
        "codex",
        "-m",
        "gpt-5.6-terra",
        "-c",
        'model_reasoning_effort="medium"',
        "-c",
        f'shell_environment_policy.set.BASH_ENV="{runtime.GH_SHIM_ANCHOR}"',
        "-C",
        "/tmp/work tree",
        "--sandbox",
        "workspace-write",
    ]
    assert runtime.launch_argv(
        codex_route,
        "/tmp/work tree",
        "read-only",
        mode="headless",
        scope={"personal_repository": False},
    ) == [
        "codex",
        "exec",
        "-m",
        "gpt-5.6-terra",
        "-c",
        'model_reasoning_effort="medium"',
        "-c",
        f'shell_environment_policy.set.BASH_ENV="{runtime.GH_SHIM_ANCHOR}"',
        "-C",
        "/tmp/work tree",
        "--sandbox",
        "read-only",
        "--json",
        "-",
    ]

    claude_caps = {"models": {"opus": model()}}
    claude_route = runtime.resolve_route("claude", "planner", capabilities=claude_caps)
    assert runtime.launch_argv(
        claude_route,
        "/tmp/work tree",
        "workspace-write",
        mode="headless",
        scope={"personal_repository": False},
    ) == [
        "claude",
        "--model",
        "opus",
        "--effort",
        "high",
        "--permission-mode",
        "auto",
        "-p",
        "--output-format",
        "stream-json",
        "--verbose",
    ]


def test_slim_boot_roles_launch_without_mcp_servers():
    assert set(runtime.SLIM_BOOT_ROLES) <= set(runtime.CLAUDE_ROUTES)
    assert runtime.SLIM_BOOT_ROLES == (
        "mechanical",
        "read_only",
        "reviewer",
        "development_reviewer",
        "skeptic",
        "plan_reviewer",
    )
    for role in runtime.SLIM_BOOT_ROLES:
        config = {"provisional": True}
        if role == "mechanical":
            config["mechanical"] = {"designated": True, "review_gate": True}
        route = runtime.resolve_route("claude", role, config=config)
        model, effort = runtime.CLAUDE_ROUTES[role]
        interactive = runtime.launch_argv(
            route,
            "/tmp/work tree",
            "read-only",
            mode="interactive",
            scope={"personal_repository": False},
        )
        settings = json.dumps({"permissions": {"deny": [
            "Edit(//tmp/work tree/**)", "Write(//tmp/work tree/**)"]}})
        assert interactive == [
            "claude", "--model", model, "--effort", effort,
            "--permission-mode", "auto", "--settings", settings,
            "--strict-mcp-config", *USAGE_ARGV,
        ], (role, interactive)
        headless = runtime.launch_argv(
            route,
            "/tmp/work tree",
            "read-only",
            mode="headless",
            scope={"personal_repository": False},
        )
        assert headless == [
            "claude",
            "--model",
            model,
            "--effort",
            effort,
            "--permission-mode",
            "auto",
            "--settings",
            settings,
            "--strict-mcp-config",
            "-p",
            "--output-format",
            "stream-json",
            "--verbose",
        ], (role, headless)


def test_interactive_read_only_rejects_glob_cwd():
    route = runtime.resolve_route("claude", "reviewer", config={"provisional": True})
    for bad in ("/tmp/a*b", "/tmp/[x]", "relative/dir"):
        try:
            runtime.launch_argv(route, bad, "read-only", mode="interactive",
                                scope={"personal_repository": False})
        except runtime.RouteError:
            continue
        raise AssertionError(bad)


def test_headless_read_only_rejects_glob_cwd():
    route = runtime.resolve_route("claude", "reviewer", config={"provisional": True})
    try:
        runtime.launch_argv(route, "/tmp/a*b", "read-only", mode="headless",
                            scope={"personal_repository": False})
    except runtime.RouteError:
        return
    raise AssertionError("headless glob cwd accepted")


def test_interactive_read_only_settings_parse_to_two_deny_rules():
    route = runtime.resolve_route("claude", "reviewer", config={"provisional": True})
    argv = runtime.launch_argv(route, "/w/t", "read-only", mode="interactive",
                               scope={"personal_repository": False})
    assert "plan" not in argv
    settings = json.loads(argv[argv.index("--settings") + 1])
    assert settings == {"permissions": {"deny": ["Edit(//w/t/**)", "Write(//w/t/**)"]}}


USAGE_ARGV = ["--plugin-dir", str(runtime.USAGE_PLUGIN_DIR)]


def test_headless_and_codex_argv_omit_usage_plugin():
    claude = runtime.resolve_route("claude", "implementation", config={"provisional": True})
    codex = runtime.resolve_route("codex", "implementation", capabilities=codex_capabilities())
    for route, mode in ((claude, "headless"), (codex, "interactive"), (codex, "headless")):
        argv = runtime.launch_argv(route, "/tmp/w", "workspace-write", mode=mode,
                                   scope={"personal_repository": False})
        assert "--plugin-dir" not in argv, (route.get("runtime"), mode, argv)


def test_full_boot_roles_and_codex_keep_mcp_servers():
    planner = runtime.resolve_route("claude", "planner", config={"provisional": True})
    interactive = runtime.launch_argv(
        planner,
        "/tmp/work tree",
        "workspace-write",
        mode="interactive",
        scope={"personal_repository": False},
    )
    assert interactive == [
        "claude",
        "--model",
        "opus",
        "--effort",
        "high",
        "--permission-mode",
        "auto",
        *USAGE_ARGV,
    ], interactive
    headless = runtime.launch_argv(
        planner,
        "/tmp/work tree",
        "workspace-write",
        mode="headless",
        scope={"personal_repository": False},
    )
    assert headless == [
        "claude",
        "--model",
        "opus",
        "--effort",
        "high",
        "--permission-mode",
        "auto",
        "-p",
        "--output-format",
        "stream-json",
        "--verbose",
    ], headless
    for role in ("controller", "implementation", "think"):
        route = runtime.resolve_route("claude", role, config={"provisional": True})
        for mode in ("interactive", "headless"):
            argv = runtime.launch_argv(
                route,
                "/tmp/work tree",
                "workspace-write",
                mode=mode,
                scope={"personal_repository": False},
            )
            assert "--strict-mcp-config" not in argv, (role, mode, argv)
    codex_route = runtime.resolve_route(
        "codex", "reviewer", capabilities=codex_capabilities()
    )
    argv = runtime.launch_argv(
        codex_route,
        "/tmp/work tree",
        "read-only",
        mode="headless",
        scope={"personal_repository": False},
    )
    assert "--strict-mcp-config" not in argv, argv


def test_bounded_run_passes_strict_mcp_config_for_reviewer():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        log = root / "log.json"
        executable(
            bindir / "claude",
            "python3 - \"$@\" <<'STUB'\n"
            "import json,os,sys\n"
            "json.dump({'argv':sys.argv[1:]},open(os.environ['RUN_LOG'],'w'))\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'ok',"
            "'num_turns':1,'total_cost_usd':0.1,'modelUsage':{'claude-opus-5':{}}}))\n"
            "STUB\n",
        )
        env = dict(os.environ)
        env.update({"PATH": f"{bindir}:{env['PATH']}", "RUN_LOG": str(log)})
        route = runtime.resolve_route(
            "claude", "reviewer", capabilities={"models": {"opus": model()}}
        )
        runtime.run_bounded(
            route, "review this", repo, "read-only", timeout_secs=5, env=env
        )
        call = json.loads(log.read_text())
        assert call["argv"] == [
            "--model",
            "opus",
            "--effort",
            "high",
            "--permission-mode",
            "auto",
            "--settings",
            json.dumps({"permissions": {"deny": [
                f"Edit(/{repo}/**)", f"Write(/{repo}/**)"]}}),
            "--strict-mcp-config",
            "-p",
            "--output-format",
            "stream-json",
            "--verbose",
        ], call


def test_arm_gh_shim_puts_the_shim_first_in_herdr_only():
    shim = str(runtime.GH_SHIM_DIR)
    env = {"HERDR_ENV": "1", "PATH": f"/a:{shim}:/b"}
    runtime.arm_gh_shim(env)
    assert env["PATH"] == f"{shim}:/a:/b", env
    assert env["BASH_ENV"] == str(runtime.GH_SHIM_ANCHOR), env
    kept = {"HERDR_ENV": "1", "PATH": "/a", "BASH_ENV": "/mine.sh"}
    runtime.arm_gh_shim(kept)
    assert kept == {"HERDR_ENV": "1", "PATH": f"{shim}:/a", "BASH_ENV": "/mine.sh"}, kept
    plain = {"PATH": "/a"}
    runtime.arm_gh_shim(plain)
    assert plain == {"PATH": "/a"}, plain


def test_personal_repository_codex_argv_disables_atlassian_plugin():
    route = runtime.resolve_route(
        "codex", "implementation", capabilities=codex_capabilities()
    )
    argv = runtime.launch_argv(
        route,
        "/tmp/personal-repository",
        "workspace-write",
        scope={"personal_repository": True},
    )
    assert argv == [
        "codex",
        "-m",
        "gpt-5.6-terra",
        "-c",
        'model_reasoning_effort="medium"',
        "-c",
        'plugins."atlassian@claude-plugins-official".enabled=false',
        "-c",
        f'shell_environment_policy.set.BASH_ENV="{runtime.GH_SHIM_ANCHOR}"',
        "-C",
        "/tmp/personal-repository",
        "--sandbox",
        "workspace-write",
    ], argv
    raises(
        TypeError,
        lambda: runtime.launch_argv(route, "/tmp/repository", "workspace-write"),
        "scope",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.launch_argv(
            route, "/tmp/repository", "workspace-write", scope=None
        ),
        "account scope",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.launch_argv(
            route,
            "/tmp/repository",
            "workspace-write",
            scope={"personal_repository": "yes"},
        ),
        "personal_repository",
    )


def test_personal_only_env_disables_atlassian_plugin_outside_personal_repo():
    route = runtime.resolve_route(
        "codex", "implementation", capabilities=codex_capabilities()
    )
    original = os.environ.get("CLAUDE_PERSONAL_ONLY")
    try:
        os.environ["CLAUDE_PERSONAL_ONLY"] = "1"
        argv = runtime.launch_argv(
            route,
            "/tmp/repository",
            "workspace-write",
            scope={"personal_repository": False},
        )
    finally:
        if original is None:
            os.environ.pop("CLAUDE_PERSONAL_ONLY", None)
        else:
            os.environ["CLAUDE_PERSONAL_ONLY"] = original
    assert (
        'plugins."atlassian@claude-plugins-official".enabled=false' in argv
    ), argv

    original = os.environ.get("CLAUDE_PERSONAL_ONLY")
    try:
        os.environ.pop("CLAUDE_PERSONAL_ONLY", None)
        argv = runtime.launch_argv(
            route,
            "/tmp/repository",
            "workspace-write",
            scope={"personal_repository": False},
        )
    finally:
        if original is not None:
            os.environ["CLAUDE_PERSONAL_ONLY"] = original
    assert (
        'plugins."atlassian@claude-plugins-official".enabled=false' not in argv
    ), argv


def test_claude_add_dirs_require_workspace_write():
    scope = {"personal_repository": False}
    route = {
        **runtime.resolve_route(
            "claude", "implementation", capabilities={"models": {"sonnet": model()}}
        ),
        "add_dirs": ["/tmp/shared-todos"],
    }
    argv = runtime.launch_argv(route, "/tmp/worktree", "workspace-write", scope=scope)
    assert argv == [
        "claude", "--model", route["model"], "--effort", route["effort"],
        "--add-dir", str(Path("/tmp/shared-todos").resolve()),
        "--permission-mode", "auto", *USAGE_ARGV,
    ], argv
    raises(
        runtime.RouteError,
        lambda: runtime.launch_argv(route, "/tmp/worktree", "read-only", scope=scope),
        "read-only Claude cannot make extra roots writable",
    )
    for bad in (["/"], ["relative"], ["/tmp"]):
        raises(
            runtime.RouteError,
            lambda bad=bad: runtime.launch_argv(
                {**route, "add_dirs": bad}, "/tmp/worktree/sub", "workspace-write", scope=scope
            ),
        )


def test_codex_lifecycle_roots_require_workspace_write():
    base_route = runtime.resolve_route(
        "codex", "reviewer", capabilities=codex_capabilities()
    )
    route = {
        **base_route,
        "add_dirs": ["/tmp/task-payload", "/tmp/coordination"],
    }
    raises(
        runtime.RouteError,
        lambda: runtime.launch_argv(
            route,
            "/tmp/worktree",
            "read-only",
            scope={"personal_repository": False},
        ),
        "cannot make lifecycle roots writable",
    )
    argv = runtime.launch_argv(
        route, "/tmp/worktree", "workspace-write", scope={"personal_repository": False}
    )
    assert argv[-4:] == [
        "--add-dir",
        str(Path("/tmp/task-payload").resolve()),
        "--add-dir",
        str(Path("/tmp/coordination").resolve()),
    ], argv
    approval_route = {**base_route, "lifecycle_approval": "auto-review"}
    approval_argv = runtime.launch_argv(
        approval_route,
        "/tmp/worktree",
        "read-only",
        scope={"personal_repository": False},
    )
    assert approval_argv[-4:] == [
        "-c",
        'approvals_reviewer="auto_review"',
        "-a",
        "on-request",
    ], approval_argv
    raises(
        runtime.RouteError,
        lambda: runtime.launch_argv(
            approval_route,
            "/tmp/worktree",
            "workspace-write",
            scope={"personal_repository": False},
        ),
        "read-only Codex",
    )
    for unsafe in (["/"], ["relative"], ["/tmp", "/tmp/other", "/tmp/third"]):
        candidate = {**route, "add_dirs": unsafe}
        raises(
            runtime.RouteError,
            lambda candidate=candidate: runtime.launch_argv(
                candidate,
                "/tmp/worktree",
                "workspace-write",
                scope={"personal_repository": False},
            ),
            "add_dirs",
        )
def test_codex_result_reports_tokens_and_unknown_observations():
    output = "\n".join(
        [
            json.dumps({"type": "thread.started", "thread_id": "thread-1"}),
            json.dumps(
                {
                    "type": "item.completed",
                    "item": {"type": "agent_message", "text": "answer"},
                }
            ),
            json.dumps(
                {
                    "type": "turn.completed",
                    "usage": {
                        "input_tokens": 12,
                        "cached_input_tokens": 3,
                        "output_tokens": 7,
                    },
                }
            ),
        ]
    )
    result = runtime.parse_runtime_result("codex", output)
    assert result["status"] == "success", result
    assert result["result"] == "answer", result
    assert result["token_usage"] == {
        "input_tokens": 12,
        "cached_input_tokens": 3,
        "output_tokens": 7,
        "total_tokens": 19,
    }, result
    assert result["total_cost_usd"] is None, result
    assert result["num_turns"] is None, result
    assert result["observed_model"] is None, result
    assert result["observed_effort"] is None, result
    assert result["observation"] == "unavailable-from-codex-jsonl", result


def test_codex_result_joins_multiple_agent_messages():
    output = "\n".join(
        [
            json.dumps(
                {
                    "type": "item.completed",
                    "item": {"type": "agent_message", "text": "first thoughts"},
                }
            ),
            json.dumps(
                {
                    "type": "item.completed",
                    "item": {"type": "agent_message", "text": "final verdict"},
                }
            ),
            json.dumps({"type": "turn.completed", "usage": {}}),
        ]
    )
    result = runtime.parse_runtime_result("codex", output)
    assert result["status"] == "success", result
    assert result["result"] == "first thoughts\n\nfinal verdict", result


def test_result_errors_and_malformed_output_fail_closed():
    malformed = runtime.parse_runtime_result("codex", "not json\n[]")
    assert malformed["status"] == "unparseable", malformed
    failed = runtime.parse_runtime_result(
        "codex", json.dumps({"type": "turn.failed", "error": {"message": "boom"}})
    )
    assert failed["status"] == "error" and failed["errors"] == ["boom"], failed
    claude = runtime.parse_runtime_result(
        "claude",
        json.dumps(
            {
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "result": "ok",
                "num_turns": 2,
                "total_cost_usd": 0.25,
                "modelUsage": {"claude-fable-5": {}},
            }
        ),
    )
    assert claude["status"] == "success", claude
    assert claude["observed_model"] == "claude-fable-5", claude
    assert claude["observed_effort"] is None, claude


LIMIT_NOTICE = "You\u2019ve hit your session limit \u00b7 resets 3pm (America/Los_Angeles)"


def test_usage_limit_refusal_matches_only_leading_notices():
    hits = [
        LIMIT_NOTICE,
        "You've hit your session limit",
        "You've hit your weekly limit \u00b7 resets Oct 2",
        "You've hit your Opus limit",
        "You've hit your usage limit. Upgrade to Pro or try again in 2 days.",
        "Claude AI usage limit reached|1717000000",
        "  \nUsage limit reached",
        "5-hour limit reached \u2219 resets 3pm",
    ]
    misses = [
        "# Co-review final gate\n\nThe runner mishandles \"You've hit your session limit\".",
        "I'll inspect the frozen change. You've hit your session limit is the lesson.",
        "APPROVE",
        "",
        None,
        {"k": 1},
        "You've hit your stride; no limit here at all but the word limit appears later",
    ]
    for text in hits:
        assert runtime.usage_limit_refusal(text) is True, text
    for text in misses:
        assert runtime.usage_limit_refusal(text) is False, text


def test_claude_success_shaped_limit_refusal_is_error():
    row = {"type": "result", "subtype": "success", "is_error": False,
           "result": LIMIT_NOTICE, "num_turns": 1,
           "modelUsage": {"claude-opus-5-5": {}}}
    result = runtime.parse_runtime_result("claude", json.dumps(row))
    assert result["status"] == "error", result
    assert result["result"] is None, result
    assert result["errors"] == [LIMIT_NOTICE], result


def test_claude_error_limit_refusal_nulls_result():
    row = {"type": "result", "subtype": "success", "is_error": True,
           "result": LIMIT_NOTICE, "num_turns": 1,
           "modelUsage": {"claude-opus-5-5": {}}}
    result = runtime.parse_runtime_result("claude", json.dumps(row))
    assert result["status"] == "error", result
    assert result["result"] is None, result
    assert result["errors"] == [LIMIT_NOTICE], result


def test_codex_limit_refusal_is_error():
    notice = "You've hit your usage limit. Upgrade to Pro or try again in 2 days."
    output = "\n".join(json.dumps(row) for row in (
        {"type": "thread.started", "thread_id": "t1"},
        {"type": "item.completed", "item": {"type": "agent_message", "text": notice}},
        {"type": "turn.completed", "usage": {"input_tokens": 1, "output_tokens": 1}},
    ))
    result = runtime.parse_runtime_result("codex", output)
    assert result["status"] == "error", result
    assert result["result"] is None, result
    assert result["errors"] == [notice], result


def test_quoted_limit_notice_stays_success():
    text = "# Co-review final gate\n\nThe seat quoted \"You've hit your session limit\" as evidence."
    row = {"type": "result", "subtype": "success", "is_error": False,
           "result": text, "num_turns": 3, "modelUsage": {"claude-opus-5-5": {}}}
    claude = runtime.parse_runtime_result("claude", json.dumps(row))
    assert claude["status"] == "success" and claude["result"] == text, claude
    output = "\n".join(json.dumps(row) for row in (
        {"type": "item.completed", "item": {"type": "agent_message", "text": text}},
        {"type": "turn.completed", "usage": {}},
    ))
    codex = runtime.parse_runtime_result("codex", output)
    assert codex["status"] == "success" and codex["result"] == text, codex


def executable(path, body):
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def init_repo(path):
    path.mkdir(parents=True, exist_ok=True)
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


STREAM_JSON_FIXTURE = "\n".join(
    json.dumps(row)
    for row in (
        {"type": "system", "subtype": "hook_started", "hook_id": "h-1",
         "hook_name": "SessionStart:startup", "hook_event": "SessionStart",
         "session_id": "sess-fixture"},
        {"type": "system", "subtype": "hook_response", "hook_id": "h-1",
         "hook_name": "SessionStart:startup", "hook_event": "SessionStart",
         "exit_code": 0, "outcome": "success", "session_id": "sess-fixture"},
        {"type": "system", "subtype": "init", "session_id": "sess-fixture",
         "mcp_servers": []},
        {"type": "assistant", "session_id": "sess-fixture",
         "timestamp": "2026-09-24T18:13:00.253Z",
         "message": {"content": [{"type": "tool_use", "id": "t-1",
                                  "name": "Bash",
                                  "input": {"command": "git rev-parse --short HEAD"}}]}},
        {"type": "rate_limit_event", "session_id": "sess-fixture",
         "rate_limit_info": {"status": "allowed_warning"}},
        {"type": "user", "session_id": "sess-fixture",
         "timestamp": "2026-09-24T18:13:01.242Z",
         "message": {"content": [{"type": "tool_result", "tool_use_id": "t-1",
                                  "content": "8d61895"}]}},
        {"type": "assistant", "session_id": "sess-fixture",
         "timestamp": "2026-09-24T18:13:02.508Z",
         "message": {"content": [{"type": "text", "text": "8d61895"}]}},
        {"type": "result", "subtype": "success", "is_error": False,
         "result": "8d61895", "num_turns": 2, "session_id": "sess-fixture",
         "total_cost_usd": 0.01, "modelUsage": {"claude-opus-5-5": {}}},
    )
) + "\n"


def test_stream_json_result_parses_like_single_object():
    result = runtime.parse_runtime_result("claude", STREAM_JSON_FIXTURE)
    assert result["status"] == "success", result
    assert result["result"] == "8d61895", result
    assert result["num_turns"] == 2, result
    assert result["session_id"] == "sess-fixture", result
    assert result["observed_model"] == "claude-opus-5-5", result


def test_stream_json_result_survives_unicode_line_separators():
    for separator in (" ", " ", "\u0085"):
        row = {"type": "result", "subtype": "success", "is_error": False,
               "result": f"before{separator}after", "num_turns": 1,
               "session_id": "sess-fixture", "total_cost_usd": 0.01,
               "modelUsage": {"claude-opus-5-5": {}}}
        init = json.dumps({"type": "system", "subtype": "init",
                            "session_id": "sess-fixture", "mcp_servers": []})
        output = init + "\n" + json.dumps(row, ensure_ascii=False) + "\n"
        result = runtime.parse_runtime_result("claude", output)
        assert result["status"] == "success", (separator, result)
        assert result["result"] == f"before{separator}after", (separator, result)


def fake_claude_rows(bindir, rows, pidfile=None, sleep=30):
    """A fake `claude` that prints JSONL rows (raw strings allowed), then sleeps."""
    lines = "".join(
        f"print({row!r}, flush=True)\n" if isinstance(row, str)
        else f"print({json.dumps(row)!r}, flush=True)\n"
        for row in rows
    )
    record = f"open({str(pidfile)!r},'w').write(str(os.getpid()))\n" if pidfile else ""
    executable(
        bindir / "claude",
        "exec python3 - <<'STUB'\nimport os,time\n" + record + lines
        + f"time.sleep({sleep})\nSTUB\n",
    )


def claude_route():
    return runtime.resolve_route(
        "claude", "planner", capabilities={"models": {"opus": model()}}
    )


def test_timeout_while_working_keeps_partial_progress():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        rows = [json.loads(line) for line in STREAM_JSON_FIXTURE.splitlines()][:6]
        fake_claude_rows(bindir, rows)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        result = runtime.run_bounded(
            claude_route(), "prompt", repo, "read-only", timeout_secs=2.0, env=env
        )
        assert result["status"] == "timeout" and result["timed_out"] is True, result
        assert result["observation"] == "timeout-while-working", result
        assert result["session_id"] == "sess-fixture", result
        progress = result["progress"]
        assert progress["init_seen"] is True, progress
        assert progress["pending_hooks"] == [], progress
        assert progress["assistant_turns"] == 1, progress
        assert progress["tool_calls"] == 1, progress
        assert progress["last_tool"] == "Bash", progress
        assert progress["last_event_at"] == "2026-09-24T18:13:01.242Z", progress
        assert isinstance(progress["idle_secs_before_kill"], int), progress
        assert progress["rate_limit_status"] == "allowed_warning", progress


def test_timeout_skips_a_truncated_final_line():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        rows = [
            {"type": "system", "subtype": "init", "session_id": "s-trunc"},
            {"type": "assistant", "message": {"content": []}},
            {"type": "assistant", "message": {"content": []}},
            '{"type": "assistant", "message": {"cont',
        ]
        fake_claude_rows(bindir, rows)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        result = runtime.run_bounded(
            claude_route(), "prompt", repo, "read-only", timeout_secs=2.0, env=env
        )
        assert result["observation"] == "timeout-while-working", result
        assert result["progress"]["assistant_turns"] == 2, result
        assert result["session_id"] == "s-trunc", result


def test_timeout_before_init_names_the_pending_hook():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        rows = [{"type": "system", "subtype": "hook_started", "hook_id": "h-9",
                 "hook_name": "SessionStart:startup", "session_id": "s-hook"}]
        fake_claude_rows(bindir, rows)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        result = runtime.run_bounded(
            claude_route(), "prompt", repo, "read-only", timeout_secs=2.0, env=env
        )
        assert result["observation"] == "timeout-before-init", result
        assert result["progress"]["init_seen"] is False, result
        assert result["progress"]["pending_hooks"] == ["SessionStart:startup"], result


def test_timeout_before_first_turn():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        rows = [
            {"type": "system", "subtype": "init", "session_id": "s-idle"},
            {"type": "rate_limit_event", "rate_limit_info": {"status": "rejected"}},
        ]
        fake_claude_rows(bindir, rows)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        result = runtime.run_bounded(
            claude_route(), "prompt", repo, "read-only", timeout_secs=2.0, env=env
        )
        assert result["observation"] == "timeout-before-first-turn", result
        assert result["progress"]["assistant_turns"] == 0, result
        assert result["progress"]["rate_limit_status"] == "rejected", result


def test_timeout_without_timestamps_reports_null_timing():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        rows = [
            {"type": "system", "subtype": "init", "session_id": "s-nots"},
            {"type": "assistant", "message": {"content": []}},
        ]
        fake_claude_rows(bindir, rows)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        result = runtime.run_bounded(
            claude_route(), "prompt", repo, "read-only", timeout_secs=2.0, env=env
        )
        assert result["progress"]["last_event_at"] is None, result
        assert result["progress"]["idle_secs_before_kill"] is None, result


def test_timeout_never_leaks_tool_input():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        marker = "LEAK-MARKER-7f3a"
        rows = [
            {"type": "system", "subtype": "init", "session_id": "s-leak"},
            {"type": "assistant", "message": {"content": [
                {"type": "tool_use", "id": "t", "name": "Bash",
                 "input": {"command": f"echo {marker}"}}]}},
        ]
        fake_claude_rows(bindir, rows)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        result = runtime.run_bounded(
            claude_route(), "prompt", repo, "read-only", timeout_secs=2.0, env=env
        )
        assert result["progress"]["last_tool"] == "Bash", result
        assert marker not in json.dumps(result), result


def test_codex_timeout_progress_counts_by_item_type():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        rows = [
            {"type": "thread.started", "thread_id": "th-1"},
            {"type": "item.completed", "item": {"type": "reasoning"}},
            {"type": "item.completed", "item": {"type": "command_execution"}},
            {"type": "item.completed", "item": {"type": "agent_message", "text": "x"}},
            {"type": "item.completed", "item": {"type": "file_change"}},
        ]
        lines = "".join(f"print({json.dumps(row)!r}, flush=True)\n" for row in rows)
        executable(
            bindir / "codex",
            "exec python3 - <<'STUB'\nimport time\n" + lines + "time.sleep(30)\nSTUB\n",
        )
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        result = runtime.run_bounded(
            route, "prompt", repo, "workspace-write", timeout_secs=2.0, env=env
        )
        assert result["observation"] == "timeout-while-working", result
        assert result["session_id"] == "th-1", result
        assert result["progress"] == {
            "init_seen": True, "pending_hooks": None, "assistant_turns": 1,
            "tool_calls": 2, "last_tool": "file_change", "last_event_at": None,
            "idle_secs_before_kill": None, "rate_limit_status": None,
        }, result


def test_sigterm_to_the_uv_wrapper_reaps_the_seat_once():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        pidfile = root / "child.pid"
        rows = [
            {"type": "system", "subtype": "init", "session_id": "s-sig"},
            {"type": "assistant", "message": {"content": []}},
            {"type": "assistant", "message": {"content": []}},
        ]
        fake_claude_rows(bindir, rows, pidfile=pidfile, sleep=60)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        prompt = root / "prompt.txt"
        prompt.write_text("Reply ok\n")
        launcher = (
            ["uv", "run", "--offline", "--no-project", "python"]
            if shutil.which("uv")
            else [sys.executable]
        )
        wrapper = subprocess.Popen(
            [*launcher, runtime.__file__, "run", "--runtime", "claude",
             "--role", "reviewer", "--risk", "normal", "--provisional",
             "--cwd", str(repo), "--sandbox", "read-only",
             "--timeout-secs", "60", "--prompt-file", str(prompt)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
        )
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and not (
            pidfile.exists() and pidfile.read_text()
        ):
            time.sleep(0.05)
        assert pidfile.exists(), "fake claude never started"
        time.sleep(0.5)
        started = time.monotonic()
        wrapper.send_signal(signal.SIGTERM)
        time.sleep(0.2)
        if wrapper.poll() is None:
            wrapper.send_signal(signal.SIGTERM)
        out, _err = wrapper.communicate(timeout=10)
        assert time.monotonic() - started < 10
        result = json.loads(out)
        assert result["observation"] == "runner-interrupted", result
        assert result["status"] == "interrupted" and result["timed_out"] is False, result
        assert result["signal"] == "SIGTERM", result
        assert result["progress"]["assistant_turns"] == 2, result
        assert wrapper.returncode == 1, wrapper.returncode
        child = int(pidfile.read_text())
        deadline = time.monotonic() + 5
        alive = True
        while time.monotonic() < deadline:
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                alive = False
                break
            time.sleep(0.05)
        if alive:
            os.kill(child, 9)
        assert not alive, f"seat {child} survived the runner interrupt"


def test_inherited_ignored_sighup_stays_ignored():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        executable(
            bindir / "claude",
            "exec python3 - <<'STUB'\n"
            "import json,os,signal\n"
            "os.kill(os.getppid(), signal.SIGHUP)\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,"
            "'result':'ok','num_turns':1,'modelUsage':{'claude-opus-5-5':{}}}))\n"
            "STUB\n",
        )
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        previous = signal.signal(signal.SIGHUP, signal.SIG_IGN)
        try:
            result = runtime.run_bounded(
                claude_route(), "prompt", repo, "read-only", timeout_secs=10, env=env
            )
            assert signal.getsignal(signal.SIGHUP) is signal.SIG_IGN
        finally:
            signal.signal(signal.SIGHUP, previous)
        assert result["status"] == "success", result


def test_signal_during_popen_still_reaps_the_child():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        pidfile = root / "child.pid"
        fake_claude_rows(bindir, [], pidfile=pidfile, sleep=60)
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        real_popen = subprocess.Popen

        def popen_then_signal(*args, **kwargs):
            process = real_popen(*args, **kwargs)
            # The patch also catches _descendants()' `ps` call; signal only
            # for the seat launch itself.
            if not str(args[0][0]).endswith("claude"):
                return process
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not (
                pidfile.exists() and pidfile.read_text()
            ):
                time.sleep(0.05)
            os.kill(os.getpid(), signal.SIGTERM)
            return process

        runtime.subprocess.Popen = popen_then_signal
        try:
            result = runtime.run_bounded(
                claude_route(), "prompt", repo, "read-only", timeout_secs=30, env=env
            )
        finally:
            runtime.subprocess.Popen = real_popen
        assert result["observation"] == "runner-interrupted", result
        child = int(pidfile.read_text())
        deadline = time.monotonic() + 5
        alive = True
        while time.monotonic() < deadline:
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                alive = False
                break
            time.sleep(0.05)
        if alive:
            os.kill(child, 9)
        assert not alive, f"seat {child} survived a signal during Popen"


def test_read_only_child_writes_no_bytecode():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        log = root / "log.json"
        executable(
            bindir / "claude",
            "python3 - \"$@\" <<'STUB'\n"
            "import json,os\n"
            "json.dump({'value': os.environ.get('PYTHONDONTWRITEBYTECODE','UNSET')},open(os.environ['RUN_LOG'],'w'))\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'ok',"
            "'num_turns':1,'modelUsage':{'claude-opus-5-5':{}}}))\n"
            "STUB\n",
        )
        env = dict(os.environ)
        env.pop("PYTHONDONTWRITEBYTECODE", None)
        env.update({"PATH": f"{bindir}:{env['PATH']}", "RUN_LOG": str(log)})
        runtime.run_bounded(claude_route(), "prompt", repo, "read-only", timeout_secs=10, env=env)
        read_only = json.loads(log.read_text())["value"]
        runtime.run_bounded(claude_route(), "prompt", repo, "workspace-write", timeout_secs=10, env=env)
        writable = json.loads(log.read_text())["value"]
        assert read_only == "1", read_only
        assert writable == "UNSET", writable


def test_run_uses_argv_and_unsets_default_claude_config():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        log = root / "log.json"
        executable(
            bindir / "claude",
            "python3 - \"$@\" <<'STUB'\n"
            "import json,os,sys\n"
            "json.dump({'argv':sys.argv[1:],'cwd':os.getcwd(),"
            "'config':os.environ.get('CLAUDE_CONFIG_DIR','UNSET')},open(os.environ['RUN_LOG'],'w'))\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'ok',"
            "'num_turns':1,'total_cost_usd':0.1,'modelUsage':{'claude-fable-5':{}}}))\n"
            "STUB\n",
        )
        env = dict(os.environ)
        env.update(
            {
                "PATH": f"{bindir}:{env['PATH']}",
                "RUN_LOG": str(log),
                "CLAUDE_CONFIG_DIR": str(root / "wrong-account"),
            }
        )
        route = runtime.resolve_route(
            "claude", "planner", capabilities={"models": {"opus": model()}}
        )
        result = runtime.run_bounded(
            route,
            "prompt with $HOME and `literal`",
            repo,
            "workspace-write",
            timeout_secs=5,
            env=env,
        )
        call = json.loads(log.read_text())
        assert call["config"] == "UNSET", call
        assert os.path.samefile(call["cwd"], repo), call
        assert call["argv"] == runtime.launch_argv(
            route,
            repo,
            "workspace-write",
            mode="headless",
            scope={"personal_repository": False},
        )[1:], call
        assert result["status"] == "success", result


def test_run_bounded_strips_pane_identity_from_the_child():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        log = root / "log.json"
        executable(
            bindir / "claude",
            "python3 - \"$@\" <<'STUB'\n"
            "import json,os,sys\n"
            "json.dump({k:os.environ.get(k,'UNSET') for k in ('HERDR_PANE_ID','HERDR_TAB_ID','HERDR_ENV','HERDR_WORKSPACE_ID')},open(os.environ['RUN_LOG'],'w'))\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'ok',"
            "'num_turns':1,'total_cost_usd':0.1,'modelUsage':{'claude-fable-5':{}}}))\n"
            "STUB\n",
        )
        env = dict(os.environ)
        env.update(
            {
                "PATH": f"{bindir}:{env['PATH']}",
                "RUN_LOG": str(log),
                "HERDR_ENV": "1",
                "HERDR_WORKSPACE_ID": "w1",
                "HERDR_PANE_ID": "w1:p1",
                "HERDR_TAB_ID": "w1:t1",
            }
        )
        # "planner"'s default claude model is opus (agent_runtime.py's route
        # table), not fable; the capabilities dict must cover whichever model
        # the bare default actually resolves to, or the route comes back
        # indeterminate rather than ready.
        route = runtime.resolve_route(
            "claude", "planner", capabilities={"models": {"opus": model()}}
        )
        runtime.run_bounded(route, "prompt", repo, "workspace-write", timeout_secs=5, env=env)
        call = json.loads(log.read_text())
        assert call["HERDR_PANE_ID"] == "UNSET" and call["HERDR_TAB_ID"] == "UNSET", call
        assert call["HERDR_ENV"] == "1" and call["HERDR_WORKSPACE_ID"] == "w1", call


def test_run_bounded_arms_the_gh_shim_for_a_herdr_child():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        log = root / "log.json"
        executable(
            bindir / "claude",
            "python3 - \"$@\" <<'STUB'\n"
            "import json,os,sys\n"
            "json.dump({'first':os.environ['PATH'].split(':')[0],'bash_env':os.environ.get('BASH_ENV','UNSET')},open(os.environ['RUN_LOG'],'w'))\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'ok',"
            "'num_turns':1,'total_cost_usd':0.1,'modelUsage':{'claude-fable-5':{}}}))\n"
            "STUB\n",
        )
        route = runtime.resolve_route(
            "claude", "planner", capabilities={"models": {"opus": model()}}
        )
        env = dict(os.environ)
        env.pop("BASH_ENV", None)
        env.update({"PATH": f"{bindir}:{env['PATH']}", "RUN_LOG": str(log), "HERDR_ENV": "1"})
        runtime.run_bounded(route, "prompt", repo, "workspace-write", timeout_secs=5, env=env)
        seen = json.loads(log.read_text())
        assert seen == {"first": str(runtime.GH_SHIM_DIR), "bash_env": str(runtime.GH_SHIM_ANCHOR)}, seen


def test_run_bounded_marks_the_child_as_bounded():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        log = root / "log.json"
        executable(
            bindir / "claude",
            "python3 - \"$@\" <<'STUB'\n"
            "import json,os,sys\n"
            "json.dump({k:os.environ.get(k,'UNSET') for k in ('HERDR_BOUNDED_CHILD','HERDR_PANE_ID','HERDR_ENV','HERDR_WORKSPACE_ID')},open(os.environ['RUN_LOG'],'w'))\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'ok',"
            "'num_turns':1,'total_cost_usd':0.1,'modelUsage':{'claude-fable-5':{}}}))\n"
            "STUB\n",
        )
        route = runtime.resolve_route(
            "claude", "planner", capabilities={"models": {"opus": model()}}
        )
        env = dict(os.environ)
        env.pop("HERDR_BOUNDED_CHILD", None)
        env.update(
            {
                "PATH": f"{bindir}:{env['PATH']}",
                "RUN_LOG": str(log),
                "HERDR_ENV": "1",
                "HERDR_WORKSPACE_ID": "w1",
                "HERDR_PANE_ID": "w1:p1",
            }
        )
        runtime.run_bounded(route, "prompt", repo, "workspace-write", timeout_secs=5, env=env)
        absent = json.loads(log.read_text())
        env["HERDR_BOUNDED_CHILD"] = "0"
        runtime.run_bounded(route, "prompt", repo, "workspace-write", timeout_secs=5, env=env)
        zero = json.loads(log.read_text())
        original = runtime.execution_context

        def conflicting_launch_env(cwd, runtime_name, personal=False):
            repository, scope = original(cwd, runtime_name, personal)
            launch_env = {**scope["launch_env"], "HERDR_BOUNDED_CHILD": None}
            return repository, {**scope, "launch_env": launch_env}

        runtime.execution_context = conflicting_launch_env
        try:
            runtime.run_bounded(route, "prompt", repo, "workspace-write", timeout_secs=5, env=env)
        finally:
            runtime.execution_context = original
        conflicting = json.loads(log.read_text())

        assert absent["HERDR_BOUNDED_CHILD"] == "1", absent
        assert zero["HERDR_BOUNDED_CHILD"] == "1", zero
        assert conflicting["HERDR_BOUNDED_CHILD"] == "1", conflicting
        assert absent["HERDR_PANE_ID"] == "UNSET", absent
        assert absent["HERDR_ENV"] == "1" and absent["HERDR_WORKSPACE_ID"] == "w1", absent


def test_bounded_child_runs_the_stop_gate_silently():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        config = root / "gate-config"
        state = config / "herdr-orch" / "slug-x"
        (state / "workspaces").mkdir(parents=True)
        (state / "tasks").mkdir()
        (state / "workspaces" / "w1.json").write_text(
            json.dumps({"task_id": "PROJ-1", "repo_slug": "slug-x", "role": "impl"})
        )
        (state / "tasks" / "PROJ-1.json").write_text(
            json.dumps(
                {
                    "v": 1,
                    "task_id": "PROJ-1",
                    "base_sha": "b" * 40,
                    "workers": [
                        {
                            "role": "impl",
                            "phase": "implement",
                            "workspace_id": "w1",
                            "agent": "impl-proj-1",
                            "ts": "2026-09-06T12:00:00Z",
                        }
                    ],
                }
            )
        )
        hook = Path(os.environ["DOTFILES_TEST_ROOT"]) / "claude" / "hooks" / "herdr_stop_gate.py"
        payload = json.dumps(
            {
                "hook_event_name": "Stop",
                "session_id": "11111111-1111-1111-1111-111111111111",
                "stop_hook_active": False,
            }
        )
        log = root / "gate.json"
        executable(
            bindir / "claude",
            "python3 - <<'STUB'\n"
            "import json,os,subprocess,sys\n"
            "env={k:v for k,v in os.environ.items() if k not in "
            "('WORKFLOW_PERSONAL_ACCOUNT','CLAUDE_PERSONAL_ONLY','HERDR_PERSONAL','HERDR_ACCOUNT_ID')}\n"
            "env['CLAUDE_CONFIG_DIR']=os.environ['GATE_CONFIG']\n"
            "p=subprocess.run([sys.executable,os.environ['GATE_HOOK']],input=os.environ['GATE_PAYLOAD'],"
            "capture_output=True,text=True,env=env)\n"
            "json.dump({'rc':p.returncode,'out':p.stdout,'err':p.stderr},open(os.environ['RUN_LOG'],'w'))\n"
            "print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':'ok',"
            "'num_turns':1,'total_cost_usd':0.1,'modelUsage':{'claude-fable-5':{}}}))\n"
            "STUB\n",
        )
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("HERDR_BOUNDED_CHILD", "HERDR_PERSONAL", "HERDR_ACCOUNT_ID")
        }
        env.update(
            {
                "PATH": f"{bindir}:{env['PATH']}",
                "RUN_LOG": str(log),
                "HERDR_ENV": "1",
                "HERDR_WORKSPACE_ID": "w1",
                "HERDR_PANE_ID": "w1:p1",
                "GATE_CONFIG": str(config),
                "GATE_HOOK": str(hook),
                "GATE_PAYLOAD": payload,
            }
        )
        control_env = {
            k: v
            for k, v in env.items()
            if k not in ("WORKFLOW_PERSONAL_ACCOUNT", "CLAUDE_PERSONAL_ONLY")
        }
        control_env["CLAUDE_CONFIG_DIR"] = str(config)
        control = subprocess.run(
            [sys.executable, str(hook)], input=payload, capture_output=True,
            text=True, env=control_env,
        )
        route = runtime.resolve_route(
            "claude", "planner", capabilities={"models": {"opus": model()}}
        )
        runtime.run_bounded(route, "prompt", repo, "workspace-write", timeout_secs=20, env=env)
        bounded = json.loads(log.read_text())

        assert control.returncode == 2 and "herdr-stop-gate" in control.stderr, control
        assert bounded == {"rc": 0, "out": "", "err": ""}, bounded


def test_run_consumes_shared_work_account_scope():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        repo = root / "Git" / "work" / "project"
        init_repo(repo)
        bindir = root / "bin"
        bindir.mkdir()
        log = root / "config"
        executable(
            bindir / "claude",
            "printf '%s' \"${CLAUDE_CONFIG_DIR-UNSET}\" > \"$RUN_LOG\"\n"
            "printf '%s\\n' '{\"type\":\"result\",\"subtype\":\"success\","
            "\"is_error\":false,\"result\":\"ok\",\"num_turns\":1,"
            "\"total_cost_usd\":0.1}'\n",
        )
        old = dict(os.environ)
        try:
            os.environ.update(
                {
                    "HOME": str(root),
                    "CLAUDE_WORK_TREE": str(root / "Git" / "work"),
                    "CLAUDE_WORK_CONFIG_DIR": str(root / ".claude-work"),
                }
            )
            os.environ.pop("CLAUDE_CONFIG_DIR", None)
            env = dict(os.environ)
            env.update({"PATH": f"{bindir}:{env['PATH']}", "RUN_LOG": str(log)})
            route = runtime.resolve_route(
                "claude", "planner", capabilities={"models": {"opus": model()}}
            )
            result = runtime.run_bounded(
                route,
                "prompt",
                repo,
                "workspace-write",
                timeout_secs=5,
                env=env,
            )
        finally:
            os.environ.clear()
            os.environ.update(old)
        assert Path(log.read_text()).resolve() == (root / ".claude-work").resolve(), log.read_text()
        assert result["account_kind"] == "work", result


def test_bounded_codex_plugin_policy_uses_resolved_repository_scope():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        log = root / "argv"
        executable(
            bindir / "codex",
            "printf '%s\\n' \"$@\" > \"$RUN_LOG\"\n"
            "printf '%s\\n' '{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}'\n",
        )
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        old = dict(os.environ)
        try:
            os.environ.update(
                {
                    "HOME": str(root),
                    "CLAUDE_WORK_TREE": str(root / "Git" / "work"),
                    "CLAUDE_WORK_CONFIG_DIR": str(root / ".claude-work"),
                }
            )
            for name, repository, selectors, expect_disabled in (
                (
                    "personal repository",
                    root / "Git" / "personal" / "project",
                    {},
                    True,
                ),
                ("work repository", root / "Git" / "work" / "project", {}, False),
                (
                    "custom account",
                    root / "Git" / "work" / "custom-project",
                    {"CLAUDE_CONFIG_DIR": str(root / ".claude-custom")},
                    False,
                ),
                (
                    "explicit personal quota",
                    root / "Git" / "work" / "quota-project",
                    {"WORKFLOW_PERSONAL_ACCOUNT": "1"},
                    False,
                ),
            ):
                init_repo(repository)
                for key in (
                    "CLAUDE_CONFIG_DIR",
                    "WORKFLOW_PERSONAL_ACCOUNT",
                    "CLAUDE_PERSONAL_ONLY",
                ):
                    os.environ.pop(key, None)
                os.environ.update(selectors)
                env = {
                    **os.environ,
                    "PATH": f"{bindir}:{os.environ['PATH']}",
                    "RUN_LOG": str(log),
                }
                result = runtime.run_bounded(
                    route,
                    "prompt",
                    repository,
                    "workspace-write",
                    timeout_secs=5,
                    env=env,
                )
                argv = log.read_text().splitlines()
                disabled = 'plugins."atlassian@claude-plugins-official".enabled=false'
                assert (disabled in argv) is expect_disabled, (name, argv)
                assert result["status"] == "success", (name, result)
        finally:
            os.environ.clear()
            os.environ.update(old)


def test_codex_caps_reject_before_invocation():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        marker = root / "invoked"
        executable(bindir / "codex", f"touch '{marker}'\n")
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        raises(
            runtime.UnsupportedLimitError,
            lambda: runtime.run_bounded(
                route,
                "prompt",
                repo,
                "workspace-write",
                timeout_secs=5,
                max_turns=3,
                env=env,
            ),
            "max_turns",
        )
        assert not marker.exists(), marker


def test_timeout_kills_the_process_group():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        executable(bindir / "codex", "sleep 30\n")
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        started = time.monotonic()
        result = runtime.run_bounded(
            route,
            "prompt",
            repo,
            "workspace-write",
            timeout_secs=0.2,
            env=env,
        )
        elapsed = time.monotonic() - started
        assert elapsed < 3, elapsed
        assert result["status"] == "timeout", result
        assert result["timed_out"] is True, result
        assert result["total_cost_usd"] is None, result
        assert result["observation"] == "timeout-before-init", result


def test_wall_clock_deadline_fires_after_a_simulated_sleep():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        executable(bindir / "codex", "sleep 30\n")
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        real_clock = runtime._deadline_clock
        real_slice = runtime._WAIT_SLICE_SECS
        begin = real_clock()
        runtime._deadline_clock = lambda: real_clock() + (
            10000 if real_clock() - begin > 1 else 0
        )
        runtime._WAIT_SLICE_SECS = 0.2
        try:
            started = time.monotonic()
            result = runtime.run_bounded(
                route, "prompt", repo, "workspace-write", timeout_secs=600, env=env
            )
            elapsed = time.monotonic() - started
        finally:
            runtime._deadline_clock = real_clock
            runtime._WAIT_SLICE_SECS = real_slice
        assert elapsed < 10, elapsed
        assert result["status"] == "timeout", result
        assert result["timed_out"] is True, result


def test_sliced_wait_keeps_the_prompt_and_late_output():
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        executable(
            bindir / "codex",
            "p=$(cat)\nsleep 1\n"
            "printf '%s\\n' \"{\\\"type\\\":\\\"item.completed\\\",\\\"item\\\":"
            "{\\\"type\\\":\\\"agent_message\\\",\\\"text\\\":\\\"got:$p\\\"}}\"\n"
            "printf '%s\\n' '{\"type\":\"turn.completed\",\"usage\":{}}'\n",
        )
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        real_slice = runtime._WAIT_SLICE_SECS
        runtime._WAIT_SLICE_SECS = 0.2
        try:
            result = runtime.run_bounded(
                route, "hello", repo, "workspace-write", timeout_secs=30, env=env
            )
        finally:
            runtime._WAIT_SLICE_SECS = real_slice
        assert result["status"] == "success", result
        assert "got:hello" in result["result"], result


def test_timeout_returns_when_a_detached_child_holds_the_pipe():
    # Regression: a runtime CLI that detaches its worker with setsid() escapes
    # the killed process group and keeps the stdout pipe open. An unbounded
    # drain then blocks forever (the observed 34-minute "timeout" hang). The
    # bounded drain must return a timeout result promptly regardless.
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        # The fake codex forks a setsid grandchild that records its pid, then
        # sleeps holding stdout; the direct child sleeps too. killpg alone
        # reaps the child but not the detached grandchild -- the ppid snapshot
        # in _kill_after_timeout must catch and kill it.
        pidfile = root / "worker.pid"
        executable(
            bindir / "codex",
            "exec python3 -c '"
            "import os,sys,time\n"
            "if os.fork()==0:\n"
            "    os.setsid()\n"
            f'    open("{pidfile}","w").write(str(os.getpid()))\n'
            "    time.sleep(120); sys.exit(0)\n"
            "time.sleep(120)'\n",
        )
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        started = time.monotonic()
        # 1.0s (not 0.2s) so the worker reliably forks, setsids, and records
        # its pid BEFORE cleanup runs -- the assertion below needs a worker
        # that was alive and detached when the timeout fired.
        result = runtime.run_bounded(
            route,
            "prompt",
            repo,
            "workspace-write",
            timeout_secs=1.0,
            env=env,
        )
        elapsed = time.monotonic() - started
        # 1.0s timeout + a bounded 5s drain, comfortably under 10s -- never
        # the unbounded hang.
        assert elapsed < 10, elapsed
        assert result["status"] == "timeout", result
        assert result["timed_out"] is True, result
        # The unchanged _descendants()/kill loop still catches and reaps this
        # setsid grandchild by ppid snapshot before the drain runs, so the
        # pipe closes normally and this stays a before-init timeout.
        assert result["observation"] == "timeout-before-init", result
        # The detached (setsid) worker must be dead too, not left running
        # after the runner reported a timeout.
        deadline = time.monotonic() + 5
        while not pidfile.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        assert pidfile.exists(), "worker never recorded its pid"
        worker = int(pidfile.read_text())
        deadline = time.monotonic() + 5
        alive = True
        while time.monotonic() < deadline:
            try:
                os.kill(worker, 0)
            except ProcessLookupError:
                alive = False
                break
            time.sleep(0.05)
        if alive:
            os.kill(worker, 9)
        assert not alive, f"detached worker {worker} survived timeout cleanup"


def test_timeout_reports_pipe_held_when_descendants_miss_the_worker():
    # If _descendants() fails to find a detached worker (for example a
    # ps-parsing gap), the kill loop cannot reap it and the pipe stays open;
    # this is the timeout-pipe-held path the pipe-held drain sets.
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bindir = root / "bin"
        bindir.mkdir()
        repo = root / "repo"
        init_repo(repo)
        pidfile = root / "worker.pid"
        executable(
            bindir / "codex",
            "exec python3 -c '"
            "import os,sys,time\n"
            "if os.fork()==0:\n"
            "    os.setsid()\n"
            f'    open("{pidfile}","w").write(str(os.getpid()))\n'
            "    time.sleep(120); sys.exit(0)\n"
            "time.sleep(120)'\n",
        )
        env = dict(os.environ)
        env["PATH"] = f"{bindir}:{env['PATH']}"
        route = runtime.resolve_route(
            "codex", "implementation", capabilities=codex_capabilities()
        )
        real_descendants = runtime._descendants
        runtime._descendants = lambda root_pid: []
        try:
            result = runtime.run_bounded(
                route, "prompt", repo, "workspace-write", timeout_secs=1.0, env=env
            )
        finally:
            runtime._descendants = real_descendants
        assert result["status"] == "timeout", result
        assert result["observation"] == "timeout-pipe-held", result
        deadline = time.monotonic() + 5
        while not pidfile.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        assert pidfile.exists(), "worker never recorded its pid"
        worker = int(pidfile.read_text())
        os.kill(worker, 9)


def test_route_and_launch_plan_cli_emit_json_contracts():
    caps = json.dumps(codex_capabilities())
    route_process = subprocess.run(
        [
            sys.executable,
            runtime.__file__,
            "route",
            "--runtime",
            "codex",
            "--role",
            "implementation",
            "--capabilities-json",
            caps,
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    route = json.loads(route_process.stdout)
    assert route["model"] == "gpt-5.6-terra" and route["ready"] is True, route
    provisional_caps = json.dumps(
        {"models": {"gpt-5.6-terra": {"status": "indeterminate", "efforts": ["medium"]}}}
    )
    provisional_process = subprocess.run(
        [
            sys.executable, runtime.__file__, "route", "--runtime", "codex",
            "--role", "implementation", "--capabilities-json", provisional_caps,
            "--provisional",
        ],
        check=True, capture_output=True, text=True,
    )
    provisional = json.loads(provisional_process.stdout)
    assert provisional["ready"] is True and provisional["provisional"] is True, provisional
    with tempfile.TemporaryDirectory() as td:
        repo = Path(td) / "repo"
        init_repo(repo)
        plan_process = subprocess.run(
            [
                sys.executable,
                runtime.__file__,
                "launch-plan",
                "--runtime",
                "codex",
                "--role",
                "implementation",
                "--capabilities-json",
                caps,
                "--cwd",
                str(repo),
                "--sandbox",
                "workspace-write",
            ],
            check=True,
            capture_output=True,
            text=True,
        )
    plan = json.loads(plan_process.stdout)
    assert plan["argv"][0:4] == ["codex", "-m", "gpt-5.6-terra", "-c"], plan
    assert plan["limits"] == {
        "max_budget_usd": None,
        "max_turns": None,
        "timeout_secs": None,
    }, plan


def test_launch_plan_applies_personal_repository_plugin_policy():
    caps = json.dumps(codex_capabilities())
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        repo = root / "Git" / "personal" / "project"
        init_repo(repo)
        environment = {
            **os.environ,
            "HOME": str(root),
            "CLAUDE_WORK_TREE": str(root / "Git" / "work"),
        }
        environment.pop("WORKFLOW_PERSONAL_ACCOUNT", None)
        environment.pop("CLAUDE_PERSONAL_ONLY", None)
        plan_process = subprocess.run(
            [
                sys.executable,
                runtime.__file__,
                "launch-plan",
                "--runtime",
                "codex",
                "--role",
                "implementation",
                "--capabilities-json",
                caps,
                "--cwd",
                str(repo),
                "--sandbox",
                "workspace-write",
            ],
            check=True,
            capture_output=True,
            text=True,
            env=environment,
        )
    plan = json.loads(plan_process.stdout)
    assert 'plugins."atlassian@claude-plugins-official".enabled=false' in plan["argv"], plan


def test_claude_controller_is_opus_medium():
    route = runtime.resolve_route("claude", "controller")
    assert (route["model"], route["effort"]) == ("opus", "medium"), route
    assert route["quality_floor"] == "medium", route
    # A model trade-down below the opus/low floor is still rejected; opus/low
    # itself is a valid config choice.
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "controller",
            config={"routes": {"controller": {"model": "sonnet", "effort": "low"}}},
        ),
        "configured sonnet/low is below the opus/low role floor",
    )
    controller_low = runtime.resolve_route(
        "claude", "controller", config={"routes": {"controller": {"effort": "low"}}}
    )
    assert (controller_low["model"], controller_low["effort"]) == ("opus", "low"), controller_low
    # Every other Claude role tuple is unchanged.
    expected = {
        "planner": ("opus", "high"),
        "plan_reviewer": ("fable", "medium"),
        "reviewer": ("opus", "high"),
        "skeptic": ("opus", "high"),
        "implementation": ("sonnet", "medium"),
        "read_only": ("haiku", "medium"),
    }
    for role, tup in expected.items():
        r = runtime.resolve_route("claude", role)
        assert (r["model"], r["effort"]) == tup, (role, r)


def test_claude_controller_fallback_respects_medium_floor():
    # A fallback AT the floor tier is accepted from a different model: fable/low
    # is a peer of opus/medium by tier (fable carries a +1 tier offset over
    # opus at any given effort label), matching the controller's floor exactly.
    ok_caps = {"models": {"opus": model(status="unavailable"), "fable": model()}}
    ok = runtime.resolve_route(
        "claude",
        "controller",
        config={"fallbacks": {"controller": [{"model": "fable", "effort": "low"}]}},
        capabilities=ok_caps,
    )
    assert ok["ready"] is True, ok
    assert (ok["model"], ok["effort"]) == ("fable", "low"), ok

    # sonnet sits a tier below opus at any given effort label, so a same-label
    # sonnet/medium fallback no longer meets the controller's opus/medium floor
    # under the tier-aware check (it did under the old effort-only one).
    sonnet_caps = {"models": {"opus": model(status="unavailable"), "sonnet": model()}}
    sonnet_blocked = runtime.resolve_route(
        "claude",
        "controller",
        config={"fallbacks": {"controller": [{"model": "sonnet", "effort": "medium"}]}},
        capabilities=sonnet_caps,
    )
    assert sonnet_blocked["ready"] is False, sonnet_blocked
    assert sonnet_blocked["blocked_reason"] == "no-fallback-meets-quality-floor", sonnet_blocked

    # A sub-floor (low) fallback is still skipped and blocks.
    block_caps = {"models": {"opus": model(status="unavailable"), "haiku": model()}}
    blocked = runtime.resolve_route(
        "claude",
        "controller",
        config={"fallbacks": {"controller": [{"model": "haiku", "effort": "low"}]}},
        capabilities=block_caps,
    )
    assert blocked["ready"] is False, blocked
    assert blocked["blocked_reason"] == "no-fallback-meets-quality-floor", blocked


def test_claude_planner_falls_back_to_fable():
    # Opus is the requested planner tier. fable/medium is the tier peer of
    # opus/high and is tried first; this fixture's fable capability omits
    # "medium" from its supported efforts, so that candidate is skipped on
    # capability grounds and the loop lands on the next tier-eligible entry,
    # fable/high.
    caps = {
        "models": {
            "opus": model(status="unavailable"),
            "fable": model(efforts=("high", "xhigh")),
        }
    }
    route = runtime.resolve_route("claude", "planner", capabilities=caps)
    assert route["ready"] is True, route
    assert (route["model"], route["effort"]) == ("fable", "high"), route
    assert route["fallback"] == {
        "from": "opus",
        "reason": "requested-model-unavailable",
    }, route
    # The requested tier is still reported alongside the served one.
    assert (route["requested_model"], route["requested_effort"]) == (
        "opus",
        "high",
    ), route

    # While opus is available the default never fires.
    healthy = runtime.resolve_route(
        "claude",
        "planner",
        capabilities={"models": {"opus": model(efforts=("high", "xhigh"))}},
    )
    assert healthy["ready"] is True, healthy
    assert (healthy["model"], healthy["effort"]) == ("opus", "high"), healthy
    assert healthy["fallback"] is None, healthy

    # An explicit config entry replaces the default outright, including an empty
    # list to disable fallback for the role.
    disabled = runtime.resolve_route(
        "claude",
        "planner",
        config={"fallbacks": {"planner": []}},
        capabilities=caps,
    )
    assert disabled["ready"] is False, disabled
    assert disabled["blocked_reason"] == "no-fallback-meets-quality-floor", disabled

    # A caller who routes planning to a strictly weaker model owns that
    # choice, but the tier-aware floor check refuses it immediately rather
    # than deferring to availability-based blocking -- haiku/medium never
    # reaches opus/low's tier regardless of whether haiku is reachable.
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "planner",
            config={"routes": {"planner": {"model": "haiku", "effort": "medium"}}},
            capabilities={
                "models": {"haiku": model(status="unavailable"), "opus": model()}
            },
        ),
        "configured haiku/medium is below the opus/low role floor",
    )


def test_planner_fallback_prefers_fable_medium_at_the_base_floor():
    # fable/medium is the tier peer of opus/high and the first fallback
    # entry, so it is selected outright when its effort is actually
    # supported (unlike test_claude_planner_falls_back_to_fable's fixture,
    # which omits "medium" to exercise the capability-skip path instead).
    caps = {"models": {"opus": model(status="unavailable"), "fable": model()}}
    route = runtime.resolve_route("claude", "planner", capabilities=caps)
    assert route["ready"] is True, route
    assert (route["model"], route["effort"]) == ("fable", "medium"), route
    assert route["fallback"] == {
        "from": "opus",
        "reason": "requested-model-unavailable",
    }, route


def test_planner_sonnet_fallback_refused_below_opus_high_tier():
    # sonnet sits a tier below opus at any given effort label, so an explicit
    # sonnet/high fallback can never satisfy planner's opus/high floor even
    # though the effort label matches literally.
    caps = {"models": {"opus": model(status="unavailable"), "sonnet": model()}}
    route = runtime.resolve_route(
        "claude",
        "planner",
        config={"fallbacks": {"planner": [{"model": "sonnet", "effort": "high"}]}},
        capabilities=caps,
    )
    assert route["ready"] is False, route
    assert route["blocked_reason"] == "no-fallback-meets-quality-floor", route


def test_route_override_is_tier_aware_not_effort_only():
    # sonnet/low sits below planner's opus/low role floor, so it is refused;
    # opus/low meets the floor directly; sonnet/medium is a tier peer of
    # opus/low, so a config may trade the model down at a higher effort;
    # fable/medium is a tier peer of opus/high and is accepted even though
    # "medium" is a lower effort label than "high".
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "planner",
            config={"routes": {"planner": {"model": "sonnet", "effort": "low"}}},
        ),
        "configured sonnet/low is below the opus/low role floor",
    )
    at_floor = runtime.resolve_route(
        "claude", "planner", config={"routes": {"planner": {"effort": "low"}}}
    )
    assert (at_floor["model"], at_floor["effort"]) == ("opus", "low"), at_floor
    medium = runtime.resolve_route(
        "claude", "planner", config={"routes": {"planner": {"effort": "medium"}}}
    )
    assert (medium["model"], medium["effort"]) == ("opus", "medium"), medium
    traded_down = runtime.resolve_route(
        "claude",
        "planner",
        config={"routes": {"planner": {"model": "sonnet", "effort": "medium"}}},
    )
    assert (traded_down["model"], traded_down["effort"]) == ("sonnet", "medium"), traded_down
    accepted = runtime.resolve_route(
        "claude",
        "planner",
        config={"routes": {"planner": {"model": "fable", "effort": "medium"}}},
        capabilities={"models": {"fable": model()}},
    )
    assert accepted["ready"] is True, accepted
    assert (accepted["model"], accepted["effort"]) == ("fable", "medium"), accepted


def test_implementation_defaults_to_medium():
    claude_route = runtime.resolve_route("claude", "implementation")
    assert (claude_route["model"], claude_route["effort"]) == ("sonnet", "medium"), claude_route
    codex_route = runtime.resolve_route(
        "codex", "implementation", capabilities=codex_capabilities()
    )
    assert (codex_route["model"], codex_route["effort"]) == ("gpt-5.6-terra", "medium"), codex_route


def test_config_effort_below_floor_refused_at_or_above_honored():
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "implementation",
            config={"routes": {"implementation": {"model": "haiku", "effort": "low"}}},
        ),
        "configured haiku/low is below the sonnet/low role floor",
    )
    at_floor = runtime.resolve_route(
        "claude",
        "implementation",
        config={"routes": {"implementation": {"effort": "low"}}},
    )
    assert (at_floor["model"], at_floor["effort"]) == ("sonnet", "low"), at_floor
    above_floor = runtime.resolve_route(
        "claude",
        "implementation",
        config={"routes": {"implementation": {"effort": "high"}}},
    )
    assert (above_floor["model"], above_floor["effort"]) == ("sonnet", "high"), above_floor
    reviewer_low = runtime.resolve_route(
        "claude",
        "reviewer",
        config={"routes": {"reviewer": {"effort": "low"}}},
    )
    assert (reviewer_low["model"], reviewer_low["effort"]) == ("opus", "low"), reviewer_low
    # The floor is shared by both runtimes; Codex models carry tier offset 0.
    codex_low = runtime.resolve_route(
        "codex",
        "implementation",
        config={"routes": {"implementation": {"effort": "low"}}},
        capabilities=codex_capabilities(),
    )
    assert (codex_low["model"], codex_low["effort"]) == ("gpt-5.6-terra", "low"), codex_low


def test_critical_floor_still_binds_override():
    # risk=critical raises think's floor to xhigh, so a configured medium
    # override -- which would clear the base EFFORT_FLOOR -- is still refused.
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "think",
            risk="critical",
            config={"routes": {"think": {"effort": "medium"}}},
        ),
        "configured fable/medium is below the fable/xhigh role floor",
    )
    at_raised_floor = runtime.resolve_route(
        "claude",
        "think",
        risk="critical",
        config={"routes": {"think": {"effort": "xhigh"}}},
    )
    assert (at_raised_floor["model"], at_raised_floor["effort"]) == ("fable", "xhigh"), at_raised_floor


def test_claude_fallback_defaults_are_scoped():
    # think is the only role that still roots on fable. Its opus/xhigh
    # fallback matches fable/high's tier exactly, so it still clears think's
    # base floor when fable goes.
    caps = {"models": {"fable": model(status="unavailable"), "opus": model()}}
    normal = runtime.resolve_route("claude", "think", capabilities=caps)
    assert normal["ready"] is True, normal
    assert (normal["model"], normal["effort"]) == ("opus", "xhigh"), normal

    # risk=critical raises think's floor to fable/xhigh's own tier -- one tier
    # above anything opus can reach, since opus/xhigh tops out at fable/high's
    # tier. A critical-risk think dispatch with fable down now correctly
    # blocks for re-decision instead of silently under-serving on opus, which
    # the old effort-only comparison could not distinguish from a real match.
    critical = runtime.resolve_route(
        "claude", "think", risk="critical", capabilities=caps
    )
    assert critical["ready"] is False, critical
    assert critical["blocked_reason"] == "no-fallback-meets-quality-floor", critical
    assert critical["quality_floor"] == "xhigh", critical

    # A Claude role with no default still blocks rather than inventing one.
    reviewer_caps = {"models": {"opus": model(status="unavailable"), "sonnet": model()}}
    reviewer = runtime.resolve_route(
        "claude", "reviewer", capabilities=reviewer_caps
    )
    assert reviewer["ready"] is False, reviewer
    assert reviewer["blocked_reason"] == "no-fallback-meets-quality-floor", reviewer

    # Codex is unaffected: CODEX_FALLBACKS is empty, so behaviour is unchanged.
    codex_caps = {"models": {"gpt-6-astra": model(status="unavailable")}}
    codex = runtime.resolve_route("codex", "planner", capabilities=codex_caps)
    assert codex["ready"] is False, codex
    assert codex["blocked_reason"] == "no-fallback-meets-quality-floor", codex

    # A typo in a default key would degrade silently to "no fallback", so the
    # shipped tables must only name real roles.
    claude_unknown = set(runtime.CLAUDE_FALLBACKS) - set(runtime.CLAUDE_ROUTES)
    codex_unknown = set(runtime.CODEX_FALLBACKS) - set(runtime.CODEX_ROUTES)
    assert not claude_unknown, claude_unknown
    assert not codex_unknown, codex_unknown


def test_difficulty_requires_confirmation():
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "implementation",
            config={"difficulty": {"level": "hard", "proposed": "hard", "confirmed": False}},
        ),
        "difficulty requires explicit human confirmation",
    )


def test_difficulty_confirmation_is_identity_not_truthiness():
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "implementation",
            config={"difficulty": {"level": "hard", "proposed": "hard", "confirmed": 1}},
        ),
        "difficulty requires explicit human confirmation",
    )


def test_difficulty_rejects_malformed_blocks():
    for block, message in (
        ({"level": "hard", "confirmed": True}, "difficulty config requires level, proposed, and confirmed"),
        (
            {"level": "hard", "proposed": "hard", "confirmed": True, "extra": 1},
            "difficulty config requires level, proposed, and confirmed",
        ),
        ({"level": "epic", "proposed": None, "confirmed": True}, "unsupported difficulty level: epic"),
        ({"level": "hard", "proposed": "epic", "confirmed": True}, "unsupported proposed difficulty: epic"),
    ):
        raises(
            runtime.RouteError,
            lambda block=block: runtime.resolve_route(
                "claude", "implementation", config={"difficulty": block}
            ),
            message,
        )


def test_explicit_null_difficulty_is_not_treated_as_absent():
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude", "implementation", config={"difficulty": None}
        ),
        "difficulty must be an object",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude", "implementation", config={"difficulty": "hard"}
        ),
        "difficulty must be an object",
    )
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude", "controller", config={"difficulty": None}
        ),
        "difficulty must be an object",
    )


def test_difficulty_is_refused_for_ineligible_roles():
    for role in ("controller", "read_only"):
        raises(
            runtime.RouteError,
            lambda role=role: runtime.resolve_route(
                "claude",
                role,
                config={"difficulty": {"level": "hard", "proposed": None, "confirmed": True}},
            ),
            f"difficulty is unsupported for role: {role}",
        )
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "mechanical",
            config={
                "mechanical": {"designated": True, "review_gate": True},
                "difficulty": {"level": "hard", "proposed": None, "confirmed": True},
            },
        ),
        "difficulty is unsupported for role: mechanical",
    )


def test_hard_difficulty_raises_implementation_effort():
    route = runtime.resolve_route(
        "claude",
        "implementation",
        config={"difficulty": {"level": "hard", "proposed": "hard", "confirmed": True}},
    )
    assert route["model"] == "sonnet", route
    assert route["effort"] == "high", route
    assert route["quality_floor"] == "high", route
    assert route["difficulty"] == "hard", route
    assert route["difficulty_proposed"] == "hard", route
    assert route["difficulty_confirmed"] is True, route


def test_routine_difficulty_leaves_effort_unchanged():
    route = runtime.resolve_route(
        "claude",
        "implementation",
        config={"difficulty": {"level": "routine", "proposed": "routine", "confirmed": True}},
    )
    assert route["effort"] == "medium", route
    assert route["quality_floor"] == "medium", route
    assert route["difficulty"] == "routine", route


def test_absent_difficulty_preserves_existing_semantics():
    plain = runtime.resolve_route("claude", "implementation")
    assert plain["effort"] == "medium", plain
    assert plain["difficulty"] is None, plain
    assert plain["difficulty_proposed"] is None, plain
    assert plain["difficulty_confirmed"] is None, plain
    critical = runtime.resolve_route("claude", "reviewer", risk="critical")
    assert critical["effort"] == "xhigh", critical
    assert critical["quality_floor"] == "xhigh", critical
    assert critical["difficulty"] is None, critical


def test_bump_effort_saturates_at_the_top_rung():
    assert runtime._bump_effort("high") == "xhigh"
    assert runtime._bump_effort("xhigh") == "xhigh"
    assert runtime._bump_effort("medium") == "high"


def test_hard_and_critical_together_resolve_to_xhigh_once():
    route = runtime.resolve_route(
        "claude",
        "reviewer",
        risk="critical",
        config={"difficulty": {"level": "hard", "proposed": None, "confirmed": True}},
    )
    assert route["effort"] == "xhigh", route
    assert route["quality_floor"] == "xhigh", route
    assert route["difficulty_proposed"] is None, route


def test_critical_risk_still_refused_for_planner_with_difficulty():
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "planner",
            risk="critical",
            config={"difficulty": {"level": "hard", "proposed": "hard", "confirmed": True}},
        ),
        "critical risk is unsupported for role: planner",
    )


def test_route_override_below_raised_floor_is_refused():
    raises(
        runtime.RouteError,
        lambda: runtime.resolve_route(
            "claude",
            "implementation",
            config={
                "difficulty": {"level": "hard", "proposed": "hard", "confirmed": True},
                "routes": {"implementation": {"effort": "medium"}},
            },
        ),
        "configured sonnet/medium is below the sonnet/high role floor",
    )


def test_hard_implementation_without_fallback_blocks():
    route = runtime.resolve_route(
        "claude",
        "implementation",
        config={"difficulty": {"level": "hard", "proposed": "hard", "confirmed": True}},
        capabilities={
            "models": {
                "sonnet": model("unavailable", ["high", "xhigh"]),
                "opus": model("available", ["high", "xhigh"]),
            }
        },
    )
    assert route["ready"] is False, route
    assert route["blocked_reason"] == "no-fallback-meets-quality-floor", route
    assert route["quality_floor"] == "high", route


def test_hard_planner_selects_fable_high_at_the_opus_xhigh_tier():
    # Under difficulty=hard the floor rises to opus/xhigh's tier. fable/medium
    # (the first fallback entry) is tier-eligible at the base floor but not
    # here, so it is skipped by the tier check itself (not by a capability
    # gap -- "medium" is deliberately included below); fable/high is the
    # first entry whose tier reaches opus/xhigh.
    route = runtime.resolve_route(
        "claude",
        "planner",
        config={"difficulty": {"level": "hard", "proposed": "hard", "confirmed": True}},
        capabilities={
            "models": {
                "opus": model("unavailable", ["high", "xhigh"]),
                "fable": model("available", ["medium", "high", "xhigh"]),
            }
        },
    )
    assert route["quality_floor"] == "xhigh", route
    assert route["model"] == "fable", route
    assert route["effort"] == "high", route
    assert route["ready"] is True, route


def test_configured_fallback_below_raised_floor_is_skipped_not_promoted():
    route = runtime.resolve_route(
        "claude",
        "implementation",
        config={
            "difficulty": {"level": "hard", "proposed": "hard", "confirmed": True},
            "fallbacks": {"implementation": [{"model": "haiku", "effort": "medium"}]},
        },
        capabilities={
            "models": {
                "sonnet": model("unavailable", ["high", "xhigh"]),
                "haiku": model("available", ["medium", "high"]),
            }
        },
    )
    assert route["ready"] is False, route
    assert route["blocked_reason"] == "no-fallback-meets-quality-floor", route
    assert route["effort"] == "high", route


def test_policy_document_matches_the_route_table():
    doc = (
        Path(os.environ["DOTFILES_TEST_ROOT"])
        / "claude/skills/herdr-orchestration/references/pipeline-worker-mapping.md"
    )
    text = doc.read_text()
    checked_roles = set()
    rows = 0
    for line in text.splitlines():
        if not line.startswith("|"):
            continue
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        if len(cells) < 3:
            continue
        role, spec = cells[1], cells[2]
        if role not in runtime.CLAUDE_ROUTES or "/" not in spec:
            continue
        model, _, effort = spec.partition("/")
        # Assert per ROW, not per role. The table names planner three times and
        # reviewer twice; collecting into a dict first would let a later row
        # overwrite -- and thereby hide -- drift in an earlier one.
        assert runtime.CLAUDE_ROUTES[role] == (model, effort), (
            role,
            model,
            effort,
            runtime.CLAUDE_ROUTES[role],
        )
        checked_roles.add(role)
        rows += 1
    assert rows >= 6, rows
    assert len(checked_roles) >= 4, checked_roles
    assert runtime.CLAUDE_FALLBACKS["planner"] == [
        {"model": "fable", "effort": "medium"},
        {"model": "fable", "effort": "high"},
    ], runtime.CLAUDE_FALLBACKS
    assert runtime.CLAUDE_FALLBACKS["plan_reviewer"] == [
        {"model": "opus", "effort": "high"}
    ], runtime.CLAUDE_FALLBACKS
    for role in runtime.DIFFICULTY_ROLES:
        assert role in runtime.CLAUDE_ROUTES, role
    assert "difficulty=hard" in doc.read_text()


for name, test in (
    ("Claude controller routes to opus/medium", test_claude_controller_is_opus_medium),
    ("Claude planner falls back to fable", test_claude_planner_falls_back_to_fable),
    ("planner fallback prefers fable/medium at the base floor", test_planner_fallback_prefers_fable_medium_at_the_base_floor),
    ("planner sonnet fallback refused below opus/high tier", test_planner_sonnet_fallback_refused_below_opus_high_tier),
    ("route override is tier-aware, not effort-only", test_route_override_is_tier_aware_not_effort_only),
    ("Claude fallback defaults are scoped to the fable-rooted role", test_claude_fallback_defaults_are_scoped),
    ("Claude controller fallback respects the medium floor", test_claude_controller_fallback_respects_medium_floor),
    ("implementation defaults to medium", test_implementation_defaults_to_medium),
    ("config effort below floor refused, at or above honored", test_config_effort_below_floor_refused_at_or_above_honored),
    ("critical floor still binds override", test_critical_floor_still_binds_override),
    ("model catalog separates effort support from availability", test_model_catalog_discovers_effort_without_claiming_availability),
    ("Codex role table uses Astra, Terra and Luna", test_codex_role_table),
    ("critical review and think explicitly use xhigh", test_critical_routes_are_explicit_xhigh),
    ("development reviewer routes normally and escalates only for critical risk", test_development_reviewer_routes_normal_and_critical),
    ("parent xhigh is not inherited", test_parent_xhigh_is_not_inherited),
    ("mechanical writing requires designation and review", test_mechanical_writing_needs_designation_and_review_gate),
    ("aliases, unsupported effort and diff-size risk reject", test_aliases_efforts_and_diff_size_risk_are_rejected),
    ("confirmed unavailable falls back; indeterminate does not", test_unavailable_falls_back_but_indeterminate_does_not),
    ("fallback cannot lower the critical quality floor", test_fallback_never_lowers_critical_floor),
    ("unknown effort capability remains explicit", test_unknown_effort_capability_stays_explicit),
    ("unsupported effort is never silently lowered", test_unsupported_effort_is_never_lowered),
    ("explicit provisional launch preserves unknown capability", test_explicit_provisional_launch_preserves_unknown_capability),
    ("native Claude and Codex argv are exact", test_native_argv_mappings_are_exact),
    ("slim boot roles launch without MCP servers", test_slim_boot_roles_launch_without_mcp_servers),
    ("interactive read-only rejects a glob cwd", test_interactive_read_only_rejects_glob_cwd),
    ("headless read-only rejects a glob cwd", test_headless_read_only_rejects_glob_cwd),
    ("interactive read-only settings parse to two deny rules",test_interactive_read_only_settings_parse_to_two_deny_rules),
    ("full boot roles and Codex keep MCP servers", test_full_boot_roles_and_codex_keep_mcp_servers),
    ("headless and Codex argv omit the usage plugin", test_headless_and_codex_argv_omit_usage_plugin),
    ("bounded reviewer run passes strict MCP config", test_bounded_run_passes_strict_mcp_config_for_reviewer),
    ("personal Codex argv requires valid scope", test_personal_repository_codex_argv_disables_atlassian_plugin),
    ("herdr children get the gh shim first on PATH", test_arm_gh_shim_puts_the_shim_first_in_herdr_only),
    (
        "CLAUDE_PERSONAL_ONLY disables Atlassian outside personal repos",
        test_personal_only_env_disables_atlassian_plugin_outside_personal_repo,
    ),
    ("run_bounded arms the gh shim for a herdr child", test_run_bounded_arms_the_gh_shim_for_a_herdr_child),
    ("Claude add_dirs require workspace-write", test_claude_add_dirs_require_workspace_write),
    ("Codex lifecycle roots require workspace-write", test_codex_lifecycle_roots_require_workspace_write),
    ("Codex JSONL reports tokens and unknown observations", test_codex_result_reports_tokens_and_unknown_observations),
    ("Codex JSONL joins multiple agent messages", test_codex_result_joins_multiple_agent_messages),
    ("error and malformed runtime output fail closed", test_result_errors_and_malformed_output_fail_closed),
    ("usage limit refusal matches only leading notices", test_usage_limit_refusal_matches_only_leading_notices),
    ("claude success-shaped limit refusal is error", test_claude_success_shaped_limit_refusal_is_error),
    ("claude error limit refusal nulls result", test_claude_error_limit_refusal_nulls_result),
    ("codex limit refusal is error", test_codex_limit_refusal_is_error),
    ("quoted limit notice stays success", test_quoted_limit_notice_stays_success),
    ("bounded run uses argv and native personal Claude env", test_run_uses_argv_and_unsets_default_claude_config),
    ("run_bounded strips the pane identity from the child", test_run_bounded_strips_pane_identity_from_the_child),
    ("run_bounded marks the child as bounded", test_run_bounded_marks_the_child_as_bounded),
    ("bounded child runs the stop gate silently", test_bounded_child_runs_the_stop_gate_silently),
    ("bounded run consumes the shared work account scope", test_run_consumes_shared_work_account_scope),
    ("bounded Codex launch applies repository plugin policy", test_bounded_codex_plugin_policy_uses_resolved_repository_scope),
    ("Codex rejects unsupported caps before invocation", test_codex_caps_reject_before_invocation),
    ("bounded run kills the process group on timeout", test_timeout_kills_the_process_group),
    ("wall-clock deadline fires after a simulated sleep", test_wall_clock_deadline_fires_after_a_simulated_sleep),
    ("sliced wait keeps the prompt and late output", test_sliced_wait_keeps_the_prompt_and_late_output),
    ("bounded run returns when a detached child holds the pipe", test_timeout_returns_when_a_detached_child_holds_the_pipe),
    ("timeout reports pipe-held when descendants miss the worker", test_timeout_reports_pipe_held_when_descendants_miss_the_worker),
    ("stream-json result parses like the single object", test_stream_json_result_parses_like_single_object),
    ("stream-json result survives unicode line separators", test_stream_json_result_survives_unicode_line_separators),
    ("timeout while working keeps partial progress", test_timeout_while_working_keeps_partial_progress),
    ("timeout skips a truncated final line", test_timeout_skips_a_truncated_final_line),
    ("timeout before init names the pending hook", test_timeout_before_init_names_the_pending_hook),
    ("timeout before the first turn", test_timeout_before_first_turn),
    ("timeout without timestamps reports null timing", test_timeout_without_timestamps_reports_null_timing),
    ("timeout never leaks tool input", test_timeout_never_leaks_tool_input),
    ("Codex timeout progress counts by item type", test_codex_timeout_progress_counts_by_item_type),
    ("sigterm to the uv wrapper reaps the seat once", test_sigterm_to_the_uv_wrapper_reaps_the_seat_once),
    ("inherited ignored SIGHUP stays ignored", test_inherited_ignored_sighup_stays_ignored),
    ("signal during Popen still reaps the child", test_signal_during_popen_still_reaps_the_child),
    ("read-only child writes no bytecode", test_read_only_child_writes_no_bytecode),
    ("route and launch-plan CLI emit JSON contracts", test_route_and_launch_plan_cli_emit_json_contracts),
    ("launch-plan applies personal repository plugin policy", test_launch_plan_applies_personal_repository_plugin_policy),
    ("difficulty requires confirmation", test_difficulty_requires_confirmation),
    ("difficulty confirmation is identity not truthiness", test_difficulty_confirmation_is_identity_not_truthiness),
    ("difficulty rejects malformed blocks", test_difficulty_rejects_malformed_blocks),
    ("explicit null difficulty is not treated as absent", test_explicit_null_difficulty_is_not_treated_as_absent),
    ("difficulty is refused for ineligible roles", test_difficulty_is_refused_for_ineligible_roles),
    ("hard difficulty raises implementation effort", test_hard_difficulty_raises_implementation_effort),
    ("routine difficulty leaves effort unchanged", test_routine_difficulty_leaves_effort_unchanged),
    ("absent difficulty preserves existing semantics", test_absent_difficulty_preserves_existing_semantics),
    ("bump effort saturates at the top rung", test_bump_effort_saturates_at_the_top_rung),
    ("hard and critical together resolve to xhigh once", test_hard_and_critical_together_resolve_to_xhigh_once),
    ("critical risk still refused for planner with difficulty", test_critical_risk_still_refused_for_planner_with_difficulty),
    ("route override below raised floor is refused", test_route_override_below_raised_floor_is_refused),
    ("hard implementation without fallback blocks", test_hard_implementation_without_fallback_blocks),
    ("hard planner selects fable/high at the opus/xhigh tier", test_hard_planner_selects_fable_high_at_the_opus_xhigh_tier),
    ("configured fallback below raised floor is skipped not promoted", test_configured_fallback_below_raised_floor_is_skipped_not_promoted),
    ("policy document matches the route table", test_policy_document_matches_the_route_table),
    ("pipeline steps bind to policy routes", test_pipeline_steps_bind_to_policy_routes),
    ("plan review seat is separate from spec review", test_plan_review_seat_is_separate_from_spec_review),
    ("mechanical step maps to haiku with designation", test_mechanical_step_maps_to_haiku_with_designation),
    ("planning step never resolves to sonnet", test_planning_step_never_resolves_to_sonnet),
    ("brainstorming step falls back to fable", test_brainstorming_step_falls_back_to_fable_when_opus_unavailable),
    ("pipeline route mutation breaks conformance", test_pipeline_route_mutation_breaks_conformance),
    ("unknown pipeline step is rejected", test_unknown_pipeline_step_is_rejected),
    ("route --step derives role from pipeline step", test_route_step_cli_derives_role_from_pipeline_step),
    ("route CLI honors config routes effort", test_route_cli_honors_config_routes_effort),
    ("route CLI rejects repeated config-json", test_route_cli_rejects_repeated_config_json),
    ("skill route config snippet merges difficulty", test_skill_route_config_snippet_merges_difficulty),
):
    check(name, test)

print(f"\n{PASS} passed, {FAIL} failed")
raise SystemExit(FAIL != 0)
PY
