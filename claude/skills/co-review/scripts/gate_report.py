"""Evaluate a structured, current-session co-review report."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import re
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path


_SHA_RE = re.compile(r"^[0-9a-f]{40}$")
LIGHT_SEATS = ("codex", "verifier")
FULL_SEATS = ("claude", "codex", "breaker", "verifier")
DELTA_SEATS = ("claude", "verifier")
LESSONS_SEATS = ("verifier",)
SMALL_SEATS = ("codex", "verifier")
_TIER_SEATS = {"light": LIGHT_SEATS, "full": FULL_SEATS, "delta": DELTA_SEATS,
               "lessons": LESSONS_SEATS, "small": SMALL_SEATS}
# Work repositories never launch a Codex seat; see seat_set_for.
CLAUDE_ONLY_SEATS = {"light": ("verifier",), "full": ("claude", "breaker", "verifier"),
                     "delta": DELTA_SEATS, "lessons": LESSONS_SEATS, "small": ("verifier",)}
SEAT_SETS = ("standard", "claude_only")
_CODEX_SEATS = {"light": ("codex",), "full": ("codex", "breaker"), "delta": (),
                "lessons": (), "small": ("codex",)}
# A light gate may review a lessons-only diff; it is the stronger gate.
_DIFF_CLASSES = {"light": ("light", "lessons"), "lessons": ("lessons",), "small": ("small",)}
DELTA_MAX_FILES = 5
DELTA_MAX_LINES = 150
_BLAST_RADIUS = ("bounded", "unbounded")
_SUBSTITUTE_REASONS = ("quota", "auth", "unavailable")
_FAILED_CODEX_STATUSES = ("error", "unparseable")
_CONTENT_FILTER_TEXT = "flagged for possible cybersecurity risk"
_OVERRIDE_DECISION = re.compile(r"[0-9a-f]{12}")
_AXES = (
    "ownership_authority",
    "dependency_boundaries",
    "contract_coherence",
    "state_effects",
    "lifecycle_operations",
    "demonstrability_constraints",
)
_CHECKLIST = (
    "quoting_separators",
    "symlinks",
    "content_filters",
    "hostile_git_config",
    "signals_toctou",
    "temp_dir_lifecycle",
    "fail_open_exits",
    "ignored_untracked_overwrites",
    "fetch_ref_races",
    "replayable_file_authority",
    "resume_retry_revalidation",
    "writer_reader_parity",
    "functional_behavior",
    "snapshot_integrity",
    "preconditions_ci",
    "threat_model",
)
_SEVERITIES = {"critical", "high", "major", "minor", "low", "nit", "advisory"}
_MATERIAL = {"critical", "high", "major"}
_DISPOSITIONS = {"confirmed", "refuted", "unresolved"}
_SEAT_VERDICTS = {"APPROVE", "CHANGES", "INCOMPLETE"}
SEAT_REPORT_FENCE = "co-review-seat"
SEAT_REPORT_KEYS = ("seat", "verdict", "findings", "coverage", "tests")
_SEAT_BLOCK_RE = re.compile(
    r"^```" + SEAT_REPORT_FENCE + r"[ \t]*\n(.*?)\n```[ \t]*$", re.M | re.S)


def _load_sibling(name: str):
    spec = importlib.util.spec_from_file_location(
        f"co_review_{name}", Path(__file__).with_name(f"{name}.py")
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _load_preconditions():
    return _load_sibling("preconditions")


def _load_change_class():
    return _load_sibling("change_class")


def _load_runner():
    # The skill always ships beside claude/hooks; REVIEW_ROOT requires both.
    path = Path(__file__).resolve().parents[3] / "hooks" / "agent_runtime.py"
    spec = importlib.util.spec_from_file_location("co_review_agent_runtime", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _load_workflow_context():
    skills_root = str(Path(__file__).resolve().parents[2])
    if skills_root not in sys.path:
        sys.path.insert(0, skills_root)
    from lib import workflow_context
    return workflow_context


def seat_set_for(repo: str) -> dict:
    """Classify a repository: standard only when the account classifier says personal."""
    def claude_only(reason: str) -> dict:
        return {"seat_set": "claude_only", "personal_repository": False, "reason": reason}

    if not Path(repo).is_dir():
        return claude_only("path is not a directory")
    try:
        context = _load_workflow_context()
        try:
            context.repository_context(repo)
        except subprocess.CalledProcessError:
            return claude_only("not a git repository")
        personal = context.account_scope(repo, "claude")["personal_repository"] is True
    except Exception as error:  # noqa: BLE001 - any failure fails safe to claude_only
        return claude_only(f"classifier failed: {error}")
    if personal:
        return {"seat_set": "standard", "personal_repository": True,
                "reason": "repository is under the personal tree"}
    return claude_only("repository is not under the personal tree")


def _seat_set(report: dict, expected: dict, reasons: list[str]) -> str:
    """The gate's seat set; absent on both sides is a legacy standard gate."""
    named = (expected.get("seat_set", "standard"), report.get("seat_set", "standard"))
    if not all(isinstance(v, str) and v in SEAT_SETS for v in named):
        reasons.append("seat_set is invalid")
        return "standard"
    if named[0] != named[1]:
        reasons.append("identity mismatch: seat_set")
    return named[0]


def _claude_only_seat_ok(seat: object, root: Path, name: str, reasons: list[str]) -> None:
    """A claude_only seat is Claude runner JSON, never a text file or a Codex run."""
    if not isinstance(seat, dict):
        return
    artifact = seat.get("artifact")
    if seat.get("runtime") != "claude":
        reasons.append(f"claude_only seat {name} must run on claude")
    if not isinstance(artifact, str) or not artifact.endswith(".json"):
        reasons.append(f"claude_only seat {name} needs a runner JSON artifact")
        return
    try:
        payload = json.loads((root / artifact).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return
    if not isinstance(payload, dict) or payload.get("runtime") != "claude":
        reasons.append(f"claude_only seat {name} runner runtime is not claude")


def _nonempty(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _sha(value: object) -> bool:
    return isinstance(value, str) and bool(_SHA_RE.fullmatch(value))


def _seat_content_ok(content: bytes, artifact: str, name: str, reasons: list[str]) -> str | None:
    """Refuse a failed runner result or a usage-limit refusal; .json means runner JSON.

    Returns the seat's report text (runner result, or the file) for the block parse.
    """
    refusal = _load_runner().usage_limit_refusal
    if not artifact.endswith(".json"):
        text = content.decode("utf-8", errors="replace")
        if refusal(text):
            reasons.append(f"seat {name} result is a usage-limit refusal")
        return text
    try:
        payload = json.loads(content.decode("utf-8"))
    except ValueError:
        payload = None
    if not isinstance(payload, dict) or not {"runtime", "status"} <= payload.keys():
        reasons.append(f"seat {name} artifact is not runner JSON")
        return None
    if payload["status"] != "success":
        reasons.append(f"seat {name} runner status is not success")
    # The runner moves a limit notice from result into errors on failure.
    errors = payload.get("errors")
    if refusal(payload.get("result")) or (
        isinstance(errors, list) and any(refusal(e) for e in errors)
    ):
        reasons.append(f"seat {name} result is a usage-limit refusal")
    result = payload.get("result")
    return result if isinstance(result, str) else ""


def _finding_item_ok(finding: object) -> bool:
    """True for a finding object with the required nonempty fields and enum values."""
    return (
        isinstance(finding, dict)
        and all(_nonempty(finding.get(key))
                for key in ("id", "severity", "disposition", "scenario", "evidence"))
        and finding["severity"] in _SEVERITIES
        and finding["disposition"] in _DISPOSITIONS
    )


def _responses_ok(responses: object) -> bool:
    """Shape of a verifier `responses` list (spec R7); ids unique."""
    pc = _load_sibling("pr_conversation")
    claims, keys = pc.CLAIMS, pc.RESPONSE_KEYS
    if not isinstance(responses, list):
        return False
    for entry in responses:
        if not isinstance(entry, dict) or set(entry) != set(keys):
            return False
        open_claim = entry["claim"] == "unanswered"
        if (not _nonempty(entry["id"]) or entry["claim"] not in claims
                or not _nonempty(entry["answer"])
                or (entry["source"] is None) != open_claim
                or (entry["code_matches"] is None) != open_claim
                or (not open_claim and (not _nonempty(entry["source"])
                                        or not isinstance(entry["code_matches"], bool)))):
            return False
    return len({entry["id"] for entry in responses}) == len(responses)


def _seat_body_invalid(body: object, name: str) -> str | None:
    """The first failing key of a seat block body, else None."""
    allowed = set(SEAT_REPORT_KEYS)
    if name == "verifier":
        allowed |= {"responses"}
    if (not isinstance(body, dict) or not set(SEAT_REPORT_KEYS) <= set(body)
            or not set(body) <= allowed):
        return "body"
    if "responses" in body and not _responses_ok(body["responses"]):
        return "responses"
    if body["seat"] != name:
        return "seat"
    if body["verdict"] not in _SEAT_VERDICTS:
        return "verdict"
    findings = body["findings"]
    if (not isinstance(findings, list) or not all(_finding_item_ok(f) for f in findings)
            or len({f["id"] for f in findings}) != len(findings)):
        return "findings"
    coverage = body["coverage"]
    if not isinstance(coverage, dict) or set(coverage) != {"architecture", "checklist"}:
        return "coverage"
    for group, required in (("architecture", _AXES), ("checklist", _CHECKLIST)):
        entries = coverage[group]
        if (not isinstance(entries, dict) or set(entries) != set(required)
                or not all(_nonempty(value) for value in entries.values())):
            return "coverage"
    tests = body["tests"]
    if not isinstance(tests, list) or not all(
        isinstance(test, dict)
        and set(test) == {"command", "exit_code", "result"}
        and _nonempty(test["command"])
        and isinstance(test["exit_code"], int) and not isinstance(test["exit_code"], bool)
        and _nonempty(test["result"])
        for test in tests
    ):
        return "tests"
    return None


def _seat_report(text: str, name: str, reasons: list[str]) -> dict | None:
    """The validated co-review-seat block in a seat's report text, else a reason and None."""
    blocks = _SEAT_BLOCK_RE.findall(text)
    if not blocks:
        reasons.append(f"seat {name} structured report is missing")
        return None
    if len(blocks) > 1:
        reasons.append(f"seat {name} structured report is ambiguous")
        return None
    try:
        body = json.loads(blocks[0])
    except ValueError:
        body = None
    bad = _seat_body_invalid(body, name)
    if bad is not None:
        reasons.append(f"seat {name} structured report is invalid: {bad}")
        return None
    return body


def _artifact_ok(entry: object, root: Path, name: str, reasons: list[str]) -> dict | None:
    """Check a seat artifact; return its parsed block when every existing check passed."""
    before = len(reasons)
    if not isinstance(entry, dict):
        reasons.append(f"seat {name} is invalid")
        return None
    if entry.get("status") != "complete":
        reasons.append(f"seat {name} is not complete")
    for field in ("artifact", "sha256", "runtime", "model", "effort"):
        if not _nonempty(entry.get(field)):
            reasons.append(f"seat {name} {field} is invalid")
    artifact, expected = entry.get("artifact"), entry.get("sha256")
    if not isinstance(artifact, str) or not isinstance(expected, str):
        return None
    try:
        path = (root / artifact).resolve()
        path.relative_to(root.resolve())
        content = path.read_bytes()
    except (OSError, ValueError):
        reasons.append(f"seat {name} artifact cannot be read")
        return None
    if not content.strip():
        reasons.append(f"seat {name} artifact is empty")
    if hashlib.sha256(content).hexdigest() != expected:
        reasons.append(f"seat {name} artifact digest does not match")
    text = _seat_content_ok(content, artifact, name, reasons)
    if len(reasons) != before or text is None:
        return None
    return _seat_report(text, name, reasons)


def _substitute_cause(seat: dict, root: Path) -> tuple[str | None, Path | None]:
    """Return (cause, None) for spec rules a-k, or (None, resolved_path) when valid."""
    if seat.get("runtime") != "claude":
        return "seat runtime is not claude", None
    record = seat.get("codex_substitute")
    if not isinstance(record, dict) or set(record) != {"reason", "attempt"}:
        return "record keys must be reason and attempt", None
    if record["reason"] not in _SUBSTITUTE_REASONS:
        return "reason is not quota, auth or unavailable", None
    attempt = record["attempt"]
    if (
        not isinstance(attempt, dict)
        or set(attempt) != {"artifact", "sha256"}
        or not _nonempty(attempt.get("artifact"))
        or not _nonempty(attempt.get("sha256"))
    ):
        return "attempt keys must be artifact and sha256", None
    resolved, errors = _load_preconditions()._artifact(attempt, root, "attempt")
    if errors:
        return errors[0], None
    try:
        payload = json.loads(resolved.read_bytes().decode("utf-8"))
    except (OSError, ValueError):
        return "attempt is not a JSON object", None
    if not isinstance(payload, dict):
        return "attempt is not a JSON object", None
    if payload.get("runtime") != "codex":
        return "attempt runtime is not codex", None
    if payload.get("status") not in _FAILED_CODEX_STATUSES:
        return "attempt status is not error or unparseable", None
    if payload.get("result") is not None:
        return "attempt produced a review result", None
    errors_field = payload.get("errors")
    if not isinstance(errors_field, list) or not any(
        isinstance(item, str) and item.strip() for item in errors_field
    ):
        return "attempt errors are empty", None
    return None, resolved


def content_filter_refusal(payload: object) -> bool:
    """True for a Codex runner JSON that ended on the cybersecurity content filter."""
    if not isinstance(payload, dict) or payload.get("runtime") != "codex":
        return False
    if payload.get("status") not in _FAILED_CODEX_STATUSES:
        return False
    errors_field = payload.get("errors")
    return isinstance(errors_field, list) and any(
        isinstance(item, str) and _CONTENT_FILTER_TEXT in item.lower() for item in errors_field
    )


def _load_json_artifact(
    entry: dict, root: Path, label: str
) -> tuple[object, Path | None, str | None]:
    """Return (payload, path, None) for a digest-bound in-root JSON artifact, else a cause."""
    resolved, errors = _load_preconditions()._artifact(entry, root, label)
    if errors:
        return None, None, errors[0]
    try:
        return json.loads(resolved.read_bytes().decode("utf-8")), resolved, None
    except (OSError, ValueError):
        return None, None, f"{label} is not a JSON object"


def _override_cause(
    name: str, seat: dict, root: Path, report: dict, expected: dict
) -> tuple[str | None, Path | None, str]:
    """Return (cause, None, "") or (None, resolved attempt path, prior run_id) for a content_filter record."""
    fail = lambda cause: (cause, None, "")  # noqa: E731
    if seat.get("runtime") != "claude":
        return fail("seat runtime is not claude")
    record = seat["codex_substitute"]
    if set(record) != {"reason", "decision", "attempt", "prior_report"}:
        return fail("record keys must be reason, decision, attempt and prior_report")
    override = expected.get("owner_override")
    seats = override.get("seats") if isinstance(override, dict) else None
    entry = seats.get(name) if isinstance(seats, dict) else None
    decision = record["decision"]
    if (
        not isinstance(decision, str)
        or not _OVERRIDE_DECISION.fullmatch(decision)
        or not isinstance(entry, dict)
        or decision != override.get("decision")
    ):
        return fail("no owner decision covers this seat")
    attempt, prior_ref = record["attempt"], record["prior_report"]
    for ref, label in ((attempt, "attempt"), (prior_ref, "prior report")):
        if (
            not isinstance(ref, dict)
            or set(ref) != {"artifact", "sha256"}
            or not _nonempty(ref.get("artifact"))
            or not _nonempty(ref.get("sha256"))
        ):
            return fail(f"{label} keys must be artifact and sha256")
    if (attempt["sha256"] != entry.get("attempt_sha256")
            or prior_ref["sha256"] != entry.get("report_sha256")):
        return fail("evidence does not match the owner override")
    payload, resolved, cause = _load_json_artifact(attempt, root, "attempt")
    if cause is not None:
        return fail(cause)
    if not content_filter_refusal(payload):
        return fail("attempt is not a codex content-filter refusal")
    prior, _, cause = _load_json_artifact(prior_ref, root, "prior report")
    if cause is not None:
        return fail(cause)
    prior_seat = prior.get("seats", {}).get(name) if isinstance(prior, dict) else None
    prior_run = prior.get("run_id") if isinstance(prior, dict) else None
    if not (
        isinstance(prior_seat, dict)
        and prior.get("pr_number") == report.get("pr_number")
        and prior.get("repository") == report.get("repository")
        and _nonempty(prior_run)
        and prior_run != report.get("run_id")
        and prior_seat.get("runtime") == "codex"
        and prior_seat.get("sha256") == attempt["sha256"]
    ):
        return fail("prior report is not an earlier gate on this PR")
    return None, resolved, prior_run


def _substitutes(
    names: tuple[str, ...], codex_routed: tuple[str, ...], seats: dict, root: Path,
    reasons: list[str], visible: list[str], report: dict, expected: dict,
) -> set[str]:
    """Validate codex_substitute records for the tier's seats; return substituted names."""
    substituted: set[str] = set()
    seen: dict[tuple[int, int], str] = {}
    for name in names:
        seat = seats.get(name)
        if not isinstance(seat, dict):
            continue
        has_record = "codex_substitute" in seat
        if name not in codex_routed:
            if has_record:
                reasons.append(f"seat {name} cannot take a codex_substitute")
            continue
        if not has_record:
            if seat.get("runtime") == "claude":
                reasons.append(f"seat {name} ran on claude without a codex_substitute")
            continue
        record = seat["codex_substitute"]
        override = isinstance(record, dict) and record.get("reason") == "content_filter"
        if override:
            cause, resolved, prior_run = _override_cause(name, seat, root, report, expected)
        else:
            cause, resolved = _substitute_cause(seat, root)
        if cause is not None:
            reasons.append(f"seat {name} codex_substitute is invalid: {cause}")
            continue
        key = (resolved.stat().st_dev, resolved.stat().st_ino)
        if key in seen:
            reasons.append(
                f"seat {name} codex_substitute is invalid: "
                f"attempt is shared with seat {seen[key]}"
            )
            continue
        seen[key] = name
        if override:
            visible.append(
                f"seat {name} ran on claude by owner decision {record['decision']} "
                f"after a codex content-filter refusal in run {prior_run}: "
                f"{record['attempt']['artifact']} sha256={record['attempt']['sha256']}"
            )
        else:
            visible.append(
                f"seat {name} ran on claude after a failed codex attempt "
                f"({record['reason']}): {record['attempt']['artifact']} "
                f"sha256={record['attempt']['sha256']}"
            )
        substituted.add(name)
    return substituted


def _diff_class_ok(preconditions: object, root: Path, tier: str, small: dict | None = None) -> bool:
    """True when the digest-bound frozen diff classifies as one the tier may gate."""
    entry = preconditions.get("diff") if isinstance(preconditions, dict) else None
    if not isinstance(entry, dict):
        return False
    try:
        path = (root / entry["artifact"]).resolve()
        path.relative_to(root.resolve())
        content = path.read_bytes()
    except (KeyError, TypeError, OSError, ValueError):
        return False
    if hashlib.sha256(content).hexdigest() != entry.get("sha256"):
        return False
    change_class = _load_change_class()
    text = content.decode("utf-8", "replace")
    if tier == "small":
        return change_class.tier_of(text, small) == "small"
    paths = change_class.paths_from_diff(text)
    return paths is not None and change_class.classify(paths) in _DIFF_CLASSES[tier]


def _ci_has_checks(preconditions: object, root: Path) -> bool:
    """True when the digest-bound CI artifact holds at least one check; the lessons
    and small tiers take CI as their test evidence."""
    entry = preconditions.get("ci") if isinstance(preconditions, dict) else None
    path, errors = _load_preconditions()._artifact(entry, root, "CI")
    if errors:
        return False
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, ValueError):
        return False
    return isinstance(payload, dict) and any(
        isinstance(payload.get(key), list) and payload[key]
        for key in ("check_runs", "status_contexts"))


_ROLLUP_FIELDS = {"CheckRun": ("name", "status", "conclusion"),
                  "StatusContext": ("context", "state")}


def _started(node: dict):
    """The node's startedAt as an aware datetime, or None when unknown."""
    value = node.get("startedAt")
    if not isinstance(value, str):
        return None
    try:
        moment = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return moment if moment.tzinfo is not None and moment.year > 1 else None


def _check_key(node):
    """(workflowName or "", name) for a complete CheckRun node, else None."""
    if (not isinstance(node, dict) or node.get("__typename") != "CheckRun"
            or not all(field in node for field in _ROLLUP_FIELDS["CheckRun"])):
        return None
    name = node.get("name")
    if not isinstance(name, str):
        return None
    workflow = node.get("workflowName")
    return (workflow if isinstance(workflow, str) else "", name)


def _newest(rollup: list) -> dict:
    """check key -> (newest known start, its raw startedAt string)."""
    newest = {}
    for node in rollup:
        key = _check_key(node)
        start = _started(node) if key is not None else None
        if start is not None and (key not in newest or start > newest[key][0]):
            newest[key] = (start, node["startedAt"])
    return newest


def latest_check_runs(rollup: list) -> tuple[list, list]:
    """(kept, superseded) rollup nodes: a CheckRun is superseded only by a strictly
    later known start of the same check key; everything else is kept."""
    newest = _newest(rollup)
    kept, superseded = [], []
    for node in rollup:
        key = _check_key(node)
        start = _started(node) if key is not None else None
        if start is not None and start < newest[key][0]:
            superseded.append(node)
        else:
            kept.append(node)
    return kept, superseded


def ci_envelope(pr: object, head: str) -> tuple[dict | None, list[str]]:
    """(envelope, reasons) from `gh pr view --json headRefOid,statusCheckRollup` (ci-capture);
    envelope is None when the input is unusable."""
    if (not isinstance(pr, dict) or not _sha(pr.get("headRefOid"))
            or not isinstance(pr.get("statusCheckRollup"), list)):
        return None, ["PR JSON needs a headRefOid SHA and a statusCheckRollup list"]
    envelope = {"head": pr["headRefOid"], "check_runs": [], "status_contexts": []}
    reasons = []
    kept, superseded = latest_check_runs(pr["statusCheckRollup"])
    for node in kept:
        kind = node.get("__typename") if isinstance(node, dict) else None
        fields = _ROLLUP_FIELDS.get(kind)
        if fields is None:
            reasons.append(f"CI rollup node type {kind!r} is unknown")
            continue
        if not all(key in node for key in fields):
            reasons.append(f"CI rollup {kind} node is missing a field")
            continue
        target = "check_runs" if kind == "CheckRun" else "status_contexts"
        envelope[target].append({key: node[key] for key in fields})
    if superseded:
        newest = _newest(pr["statusCheckRollup"])
        envelope["superseded_check_runs"] = [
            {"name": node["name"], "workflow_name": _check_key(node)[0],
             "status": node["status"], "conclusion": node["conclusion"],
             "started_at": node["startedAt"],
             "latest_started_at": newest[_check_key(node)][1],
             "details_url": node["detailsUrl"] if isinstance(node.get("detailsUrl"), str) else None}
            for node in superseded]
    reasons.extend(_load_preconditions()._ci_reasons(envelope, None))
    if envelope["head"] != head:
        reasons.append(f"PR head moved: {envelope['head']} is not {head}")
    return envelope, reasons


def _coverage(report: dict, reasons: list[str], visible: list[str]) -> None:
    coverage = report.get("coverage")
    if not isinstance(coverage, dict):
        reasons.append("coverage is missing")
        return
    for group, required in (("architecture", _AXES), ("checklist", _CHECKLIST)):
        entries = coverage.get(group)
        if not isinstance(entries, dict) or set(entries) != set(required):
            reasons.append(f"coverage {group} is incomplete")
            continue
        for label, value in entries.items():
            if _nonempty(value):
                continue
            if not isinstance(value, dict) or set(value) != {"gap", "accepted_by"}:
                reasons.append(f"coverage {label} is invalid")
                continue
            gap = value["gap"]
            if (
                not isinstance(gap, dict)
                or set(gap) != {"material", "reason"}
                or not isinstance(gap["material"], bool)
                or not _nonempty(gap["reason"])
                or not _nonempty(value["accepted_by"])
            ):
                reasons.append(f"coverage {label} gap is invalid")
            elif gap["material"]:
                reasons.append(f"coverage {label} has a material gap")
            else:
                visible.append(f"coverage {label} has an accepted nonmaterial gap")


def _test_evidence(report: dict, blocks: dict, required: tuple, reasons: list[str]) -> None:
    """A string functional_behavior entry needs a test from every seat; a gap object is
    judged by _coverage."""
    coverage = report.get("coverage")
    checklist = coverage.get("checklist") if isinstance(coverage, dict) else None
    if not isinstance(checklist, dict) or not _nonempty(checklist.get("functional_behavior")):
        return
    for name in required:
        block = blocks.get(name)
        if block is not None and not block["tests"]:
            reasons.append(f"coverage functional_behavior lacks test evidence from seat {name}")


def _findings(report: dict, expected: dict, reasons: list[str]) -> bool:
    changes = False
    findings = report.get("findings")
    if not isinstance(findings, list):
        reasons.append("findings are invalid")
        return changes
    ids = set()
    for finding in findings:
        if not _finding_item_ok(finding):
            reasons.append("finding is invalid")
            continue
        if finding["id"] in ids:
            reasons.append(f"finding {finding['id']} is invalid")
            continue
        ids.add(finding["id"])
        if (
            finding["severity"] in _MATERIAL
            and finding["disposition"] in {"confirmed", "unresolved"}
            and not _nonempty(finding.get("impact"))
        ):
            reasons.append(f"material finding {finding['id']} impact is invalid")
            continue
        if finding["disposition"] == "unresolved" and finding["severity"] in _MATERIAL:
            reasons.append(f"material finding {finding['id']} is unresolved")
        elif finding["disposition"] == "confirmed" and finding["severity"] in _MATERIAL:
            changes = True
    known = expected.get("known_blockers")
    if not isinstance(known, list) or not all(_nonempty(item) for item in known):
        reasons.append("expected known_blockers is invalid")
        return changes
    dispositions = report.get("prior_blockers")
    if not isinstance(dispositions, list):
        reasons.append("prior blockers are invalid")
        return changes
    found = {}
    for item in dispositions:
        if (
            not isinstance(item, dict)
            or not _nonempty(item.get("id"))
            or item.get("disposition") not in {"repaired", "refuted", "still-open"}
            or not _nonempty(item.get("evidence"))
            or item["id"] in found
        ):
            reasons.append("prior blocker is invalid")
            continue
        found[item["id"]] = item
    for blocker in known:
        if blocker not in found:
            reasons.append(f"prior blocker {blocker} is missing")
        elif found[blocker]["disposition"] == "still-open":
            changes = True
    if any(item["disposition"] == "still-open" for item in found.values()):
        changes = True
    return changes


def _conversation(report: dict, expected: dict, blocks: dict, root: Path,
                  reasons: list[str], visible: list[str]) -> None:
    """Check the PR conversation artifact and the verifier's responses (spec R8).

    Responses never enter the verdict: only the reasons list and visible notes change.
    """
    pc = _load_sibling("pr_conversation")
    entry = report.get("conversation")
    payload = None
    if entry is None:
        visible.append("PR conversation was not captured")
    else:
        payload, _ = _json_artifact(entry, root, "conversation", reasons)
    if payload is not None:
        if payload.get("schema_version") != 1:
            reasons.append("conversation schema version is unsupported")
        if payload.get("status") not in ("captured", "unavailable"):
            reasons.append("conversation status is invalid")
        for field in ("repository", "pr_number", "head"):
            if payload.get(field) != expected.get(field):
                reasons.append(f"identity mismatch: conversation {field}")
        if payload.get("status") == "unavailable":
            visible.append("PR conversation unavailable: " + "; ".join(
                str(reason) for reason in payload.get("reasons", [])))
        if payload.get("truncated") is True:
            visible.append("PR conversation is truncated")
    verifier = blocks.get("verifier")
    if verifier is None:
        return  # the missing seat is already a reason
    responses = verifier.get("responses", [])
    if report.get("responses", []) != responses:
        reasons.append("report responses differ from the verifier block")
    captured = payload is not None and payload.get("status") == "captured"
    if not captured:
        if any(r["source"] is not None for r in responses):
            reasons.append("responses cite a source but no conversation was captured")
        return
    known = expected.get("known_blockers")
    try:
        union = list(dict.fromkeys([*(known if isinstance(known, list) else []),
                                    *pc.prior_blocker_ids(payload)]))
        sources = pc.source_ids(payload)
    except (KeyError, TypeError):
        reasons.append("conversation items are invalid")
        return
    if {r["id"] for r in responses} != set(union):
        reasons.append("responses must cover exactly the prior blockers")
    for reply in responses:
        if reply["source"] is not None and reply["source"] not in sources:
            reasons.append(f"response {reply['id']} source is not in the conversation")


def _positive_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def _json_artifact(entry: object, root: Path, label: str, reasons: list[str]):
    """(payload, path) of a digest-bound JSON object artifact, else (None, None)."""
    path, errors = _load_preconditions()._artifact(entry, root, label)
    if errors:
        reasons.extend(errors)
        return None, None
    try:
        payload = json.loads(path.read_bytes().decode("utf-8"))
    except (OSError, ValueError):
        payload = None
    if not isinstance(payload, dict):
        reasons.append(f"{label} artifact is not a JSON object")
        return None, None
    return payload, path


def _delta_prior(block: dict, wanted: dict, expected: dict, root: Path, reasons: list[str]) -> None:
    """The copied prior run must be this PR's full APPROVE at the cited head."""
    prior, prior_path = _json_artifact(block.get("prior_report"), root, "delta prior report", reasons)
    prior_expected, _ = _json_artifact(block.get("prior_expected"), root, "delta prior expected", reasons)
    if prior is None or prior_expected is None:
        return
    if prior.get("class") not in ("full", "small"):
        reasons.append("delta prior run is not a full or small round")
        return
    verdict = evaluate(prior, prior_expected, prior_path.parent)["verdict"]
    if verdict != "APPROVE":
        reasons.append(f"delta prior run verdict is {verdict}")
    if (prior_expected.get("run_id") != wanted.get("prior_run")
            or prior_expected.get("head") != wanted.get("prior_head")):
        reasons.append("delta prior run does not match the expected identity")
    for key in ("repository", "pr_number", "base_ref"):
        if prior_expected.get(key) != expected.get(key):
            reasons.append(f"delta prior {key} differs from this gate")


def _delta(report: dict, expected: dict, root: Path, reasons: list[str]) -> None:
    """Check a delta report's block (spec R19)."""
    wanted, block = expected.get("delta"), report.get("delta")
    if not isinstance(wanted, dict) or not isinstance(block, dict):
        reasons.append("delta block is missing")
        return
    for key in ("prior_run", "prior_head", "anchor_head"):
        if not _nonempty(wanted.get(key)) or block.get(key) != wanted.get(key):
            reasons.append(f"identity mismatch: delta {key}")
    _delta_prior(block, wanted, expected, root, reasons)
    caps = (wanted.get("max_files"), wanted.get("max_lines"))
    diff_path, errors = _load_preconditions()._artifact(block.get("diff"), root, "delta diff")
    reasons.extend(errors)
    if not all(_positive_int(cap) for cap in caps):
        reasons.append("delta caps are invalid")
    elif diff_path is not None:
        change_class = _load_change_class()
        stats = change_class.delta_stats(diff_path.read_bytes().decode("utf-8", "replace"))
        verdict = change_class.delta_class(stats, *caps)
        reasons.extend(f"delta diff is not eligible: {reason}" for reason in verdict["reasons"])
    if wanted.get("anchor_head") == wanted.get("prior_head"):
        if block.get("carry_forward") is not None:
            reasons.append("delta carry_forward must be null when the anchor is the prior head")
    else:
        record, _ = _json_artifact(block.get("carry_forward"), root, "delta carry_forward", reasons)
        if record is not None and not (
            record.get("pass") is True
            and record.get("prior_head") == wanted.get("prior_head")
            and record.get("head") == wanted.get("anchor_head")
        ):
            reasons.append("delta carry_forward does not prove the anchor")
    blast = block.get("blast_radius")
    if blast not in _BLAST_RADIUS:
        reasons.append("delta blast_radius is invalid")
    elif blast == "unbounded":
        reasons.append("delta blast radius is unbounded")


def evaluate(report: dict, expected: dict, artifact_root: Path) -> dict:
    """Return APPROVE, CHANGES, or INCOMPLETE without raising on bad input."""
    reasons: list[str] = []
    visible: list[str] = []
    changes = False
    if not isinstance(report, dict) or not isinstance(expected, dict):
        return {
            "verdict": "INCOMPLETE",
            "approve_allowed": False,
            "reasons": ["report or expected identity is invalid"],
        }
    if report.get("schema_version") != 1 or expected.get("schema_version") != 1:
        reasons.append("unsupported schema version")
    for field in (
        "run_id",
        "repository",
        "pr_number",
        "head",
        "base",
        "base_ref",
        "tree",
    ):
        if field not in expected or report.get(field) != expected.get(field):
            reasons.append(f"identity mismatch: {field}")
    for field in ("run_id", "repository", "base_ref"):
        if not _nonempty(report.get(field)):
            reasons.append(f"report {field} is invalid")
    if (
        isinstance(report.get("pr_number"), bool)
        or not isinstance(report.get("pr_number"), int)
        or report["pr_number"] <= 0
    ):
        reasons.append("report pr_number is invalid")
    for field in ("head", "base", "tree", "reviewed_tree"):
        if not _sha(report.get(field)):
            reasons.append(f"report {field} is invalid")
    if report.get("reviewed_tree") != report.get("tree"):
        reasons.append("reviewed tree is dirty")
    tier = report.get("class")
    if "class" not in expected or tier != expected.get("class"):
        reasons.append("identity mismatch: class")
    seat_set = _seat_set(report, expected, reasons)
    claude_only = seat_set == "claude_only"
    table = CLAUDE_ONLY_SEATS if claude_only else _TIER_SEATS
    required = table.get(tier) if isinstance(tier, str) else None
    if claude_only and "owner_override" in expected:
        reasons.append("claude_only gate cannot carry an owner override")
    if required is None:
        reasons.append("report class is invalid")
    seats = report.get("seats")
    blocks: dict[str, dict] = {}
    if required is None or not isinstance(seats, dict) or set(seats) != set(required):
        reasons.append("required seats are missing")
    else:
        for name in required:
            block = _artifact_ok(seats[name], artifact_root, name, reasons)
            if block is not None:
                blocks[name] = block
        codex_routed = () if claude_only else _CODEX_SEATS[tier]
        substituted = _substitutes(
            required, codex_routed, seats, artifact_root, reasons, visible, report, expected)
        if claude_only:
            for name in required:
                _claude_only_seat_ok(seats[name], artifact_root, name, reasons)
        if tier in ("light", "small") and not claude_only:
            runtimes = set()
            for name in required:
                seat = seats[name]
                if not isinstance(seat, dict):
                    continue
                if name in substituted:
                    runtimes.add("codex")
                elif isinstance(seat.get("runtime"), str):
                    runtimes.add(seat.get("runtime"))
            if runtimes != {"claude", "codex"}:
                reasons.append(f"{tier} seats must be one claude and one codex runtime")
        if tier == "delta":
            for name in required:
                if isinstance(seats[name], dict) and seats[name].get("runtime") != "claude":
                    reasons.append(f"delta seat {name} must run on claude")
        if (tier == "lessons" and isinstance(seats["verifier"], dict)
                and seats["verifier"].get("runtime") != "claude"):
            reasons.append("lessons seat verifier must run on claude")
    small = expected.get("small")
    small_valid = tier == "small" and _load_change_class().small_caps_error(small) is None
    if tier == "small" and not small_valid:
        reasons.append("small caps are invalid")
    elif "small" in report or (tier != "small" and "small" in expected):
        reasons.append("small block on a non-small class" if tier != "small"
                       else "small report carries a small block")
    if (isinstance(tier, str) and tier in _DIFF_CLASSES and (tier != "small" or small_valid)
            and not _diff_class_ok(report.get("preconditions"), artifact_root, tier, small)):
        reasons.append(f"class {tier} does not match the frozen diff")
    if tier in ("lessons", "small") and not _ci_has_checks(report.get("preconditions"), artifact_root):
        reasons.append(f"class {tier} needs CI check evidence")
    if tier == "delta":
        _delta(report, expected, artifact_root, reasons)
    elif "delta" in report or "delta" in expected:
        reasons.append("delta block on a non-delta class")
    _coverage(report, reasons, visible)
    if tier != "small":
        _test_evidence(report, blocks, required or (), reasons)
    changes = _findings(report, expected, reasons)
    _conversation(report, expected, blocks, artifact_root, reasons, visible)
    source = report.get("preconditions")
    if (
        not isinstance(source, dict)
        or source.get("head") != report.get("head")
        or source.get("tree") != report.get("tree")
    ):
        reasons.append("preconditions identity does not match report")
    preconditions = _load_preconditions().evaluate(source, artifact_root)
    if not preconditions["approve_allowed"]:
        reasons.extend(preconditions["reasons"])
    if reasons:
        result = {"verdict": "INCOMPLETE", "approve_allowed": False, "reasons": reasons}
    elif changes:
        result = {
            "verdict": "CHANGES",
            "approve_allowed": False,
            "reasons": ["confirmed material findings or open blockers", *visible],
        }
    else:
        result = {"verdict": "APPROVE", "approve_allowed": True, "reasons": visible}
    # A delta or small gate never ends short of APPROVE: the next gate on this
    # head is full.
    if tier in ("delta", "small") and result["verdict"] != "APPROVE":
        result["escalate"] = "full"
    return result


def _substitute_line(name: str, record: dict) -> str:
    if record["reason"] == "content_filter":
        return (f"- Substitute: {name} seat ran on claude by owner decision "
                f"{record['decision']} after a codex content-filter refusal")
    return f"- Substitute: {name} seat ran on claude after a codex {record['reason']} failure"


def audit_comment(report: dict, expected: dict, report_path: Path) -> str | None:
    """The PR audit comment for an APPROVE report, or None."""
    root = report_path.resolve().parent
    if evaluate(report, expected, root)["verdict"] != "APPROVE":
        return None
    preconditions = report["preconditions"]
    ci = json.loads((root / preconditions["ci"]["artifact"]).read_text(encoding="utf-8"))
    count = len(ci["check_runs"]) + len(ci["status_contexts"])
    ci_line = (f"{count}/{count} checks passed" if count
               else f"no CI: {preconditions['no_ci']['evidence']}")
    tier = report["class"]
    seats = report["seats"]
    prior_fields, prior_lines = "", ()
    if tier == "delta":
        delta = report["delta"]
        prior_fields = f" prior_run={delta['prior_run']} prior_head={delta['prior_head']}"
        prior_lines = (f"- Prior: {delta['prior_run']} at {delta['prior_head']}",)
    seat_set = report.get("seat_set", "standard")
    names = (CLAUDE_ONLY_SEATS if seat_set == "claude_only" else _TIER_SEATS)[tier]
    substitute_lines = tuple(
        _substitute_line(name, seats[name]["codex_substitute"])
        for name in names
        if isinstance(seats.get(name), dict) and "codex_substitute" in seats[name]
    )
    seat_count = len(names)
    seat_line = ", ".join(
        f"{name} {seats[name]['runtime']}/{seats[name]['model']}" for name in names)
    lines = (
        f"<!-- co-review-audit head={report['head']} run={report['run_id']} "
        f"tier={tier}{prior_fields} -->",
        "Co-review gate: APPROVE",
        "",
        f"- Run: {report['run_id']}",
        f"- Head: {report['head']}",
        f"- Tier: {tier} ({seat_count} seat{'' if seat_count == 1 else 's'})",
        f"- Seat set: {seat_set}",
        f"- Seats: {seat_line}",
        *prior_lines,
        *substitute_lines,
        f"- CI: {ci_line}",
    )
    return "\n".join(lines) + "\n"


def carry_forward_comment(record: dict) -> str:
    """The PR audit comment for a passing carry-forward record (spec R7)."""
    lines = [
        f"<!-- co-review-audit head={record['head']} run={record['prior_run']} "
        f"tier=carry-forward prior_head={record['prior_head']} -->",
        "Co-review gate: APPROVE (carry-forward)",
        "",
        f"- Run: {record['prior_run']} (carried, no seats)",
        f"- Head: {record['head']}",
        f"- Prior head: {record['prior_head']}",
        f"- Base: {record['base_ref']} at {record['base']}",
        "",
        "```text",
    ]
    for proof in record["proofs"]:
        lines.append("$ " + " ".join(proof["argv"]))
        lines.extend(proof["output"] or ["(empty)"])
    lines.append("```")
    return "\n".join(lines) + "\n"


def _read_gate(report_path: Path, expected_path: Path, report_sha256: str | None,
               expected_sha256: str | None, reasons: list[str]):
    """(report, expected) of a digest-pinned gate that still evaluates APPROVE, else None.

    A None digest is only for a file already bound by a pinned report's own digest.
    """
    try:
        report_bytes, expected_bytes = report_path.read_bytes(), expected_path.read_bytes()
    except OSError as error:
        reasons.append(f"cannot read the prior gate: {error}")
        return None
    for label, content, pinned in (("report", report_bytes, report_sha256),
                                   ("expected", expected_bytes, expected_sha256)):
        if pinned is not None and hashlib.sha256(content).hexdigest() != pinned:
            reasons.append(f"prior {label} digest does not match its pin")
            return None
    try:
        report = json.loads(report_bytes.decode("utf-8"))
        expected = json.loads(expected_bytes.decode("utf-8"))
    except ValueError as error:
        reasons.append(f"cannot read the prior gate: {error}")
        return None
    verdict = evaluate(report, expected, report_path.resolve().parent)["verdict"]
    if verdict != "APPROVE":
        reasons.append(f"prior gate verdict is {verdict}")
        return None
    return report, expected


def carry_forward_record(repo: Path, report_path: Path, expected_path: Path,
                         report_sha256: str, expected_sha256: str, head: str) -> dict:
    """Re-evaluate the prior APPROVE and run the carry-forward proofs (spec R1-R7)."""
    record = {
        "schema": 1, "tier": "carry-forward", "pass": False, "reasons": [],
        "prior_run": None, "prior_head": None, "head": None, "upstream": None,
        "base": None, "base_ref": None, "old_base": None, "new_base": None,
        "proofs": [], "audit_comment": None,
    }
    gate = _read_gate(report_path, expected_path, report_sha256, expected_sha256,
                      record["reasons"])
    if gate is None:
        return record
    expected = gate[1]
    upstream = f"origin/{expected['base_ref']}"
    record.update(prior_run=expected["run_id"], base_ref=expected["base_ref"])
    record.update(_load_sibling("branch_delta").carry_forward(repo, expected["head"], head, upstream))
    if record["pass"]:
        record["audit_comment"] = carry_forward_comment(record)
    return record


def _full_prior(report_path: Path, expected_path: Path, report_sha256: str | None,
                expected_sha256: str | None, reasons: list[str]):
    """(expected, report_path, expected_path, report_sha256, expected_sha256) of the
    full APPROVE a delta builds on; the digests pin the bytes that were evaluated."""
    gate = _read_gate(report_path, expected_path, report_sha256, expected_sha256, reasons)
    if gate is None:
        return None
    report, expected = gate
    if report.get("class") == "delta":
        # A delta report pins its prior copy by digest; follow that pin.
        root = report_path.resolve().parent
        report_path = root / report["delta"]["prior_report"]["artifact"]
        expected_path = root / report["delta"]["prior_expected"]["artifact"]
        report_sha256 = report["delta"]["prior_report"]["sha256"]
        expected_sha256 = report["delta"]["prior_expected"]["sha256"]
        gate = _read_gate(report_path, expected_path, report_sha256, expected_sha256, reasons)
        if gate is None:
            return None
        report, expected = gate
    if report.get("class") not in ("full", "small"):
        reasons.append("first round on a branch is always full or small: no prior full or small APPROVE")
        return None
    return (expected, report_path.resolve(), expected_path.resolve(),
            report_sha256, expected_sha256)


def delta_recommendation(repo: Path, report_path: Path, expected_path: Path,
                         report_sha256: str, expected_sha256: str, head: str,
                         max_files: int, max_lines: int, diff_out: Path) -> dict:
    """Recommend the delta or full tier for head (spec R15); any doubt is full."""
    rec = {
        "recommend": "full", "reasons": [], "prior_run": None, "prior_head": None,
        "prior_report": None, "prior_expected": None, "prior_report_sha256": None,
        "prior_expected_sha256": None, "anchor_head": None, "head": None,
        "max_files": max_files, "max_lines": max_lines, "stats": None, "carry_forward": None,
    }
    reasons = rec["reasons"]
    if not (_positive_int(max_files) and _positive_int(max_lines)):
        reasons.append("delta caps must be positive integers")
        return rec
    prior = _full_prior(report_path, expected_path, report_sha256, expected_sha256, reasons)
    if prior is None:
        return rec
    expected, full_report, full_expected, full_report_sha256, full_expected_sha256 = prior
    rec.update(prior_run=expected["run_id"], prior_head=expected["head"],
               prior_report=str(full_report), prior_expected=str(full_expected),
               prior_report_sha256=full_report_sha256,
               prior_expected_sha256=full_expected_sha256)
    branch_delta = _load_sibling("branch_delta")
    try:
        anchor_head = branch_delta.derive_anchor(repo, expected["head"], head)
        if anchor_head != expected["head"]:
            proof = branch_delta.carry_forward(
                repo, expected["head"], anchor_head, f"origin/{expected['base_ref']}")
            rec["carry_forward"] = proof
            if not proof["pass"]:
                reasons.append("anchor is not a carry-forward of the full head: "
                               + "; ".join(proof["reasons"]))
                return rec
        span = branch_delta.delta_range(repo, anchor_head, head)
    except branch_delta.ProofError as error:
        reasons.append(f"git check failed: {error}")
        return rec
    rec.update(anchor_head=span["anchor"], head=span["head"])
    if not span["ancestor"]:
        reasons.append("anchor is not an ancestor of head")
    if span["anchor"] == span["head"]:
        reasons.append("head equals the anchor: nothing to review")
    if span["merges"]:
        reasons.append("merge commits in the delta range: " + " ".join(span["merges"]))
    if reasons:
        return rec
    diff_out.write_bytes(span["diff"])
    change_class = _load_change_class()
    rec["stats"] = change_class.delta_stats(span["diff"].decode("utf-8", "replace"))
    verdict = change_class.delta_class(rec["stats"], max_files, max_lines)
    reasons.extend(verdict["reasons"])
    if verdict["eligible"]:
        rec["recommend"] = "delta"
    return rec


def _report_artifacts(report: dict) -> list[str]:
    """Every report-relative artifact name a gate report cites."""
    names = []
    for seat in (report.get("seats") or {}).values():
        if not isinstance(seat, dict):
            continue
        names.append(seat.get("artifact"))
        for key in ("attempt", "prior_report"):
            ref = (seat.get("codex_substitute") or {}).get(key)
            if isinstance(ref, dict):
                names.append(ref.get("artifact"))
    for key in ("diff", "ci"):
        entry = (report.get("preconditions") or {}).get(key)
        if isinstance(entry, dict):
            names.append(entry.get("artifact"))
    if isinstance(report.get("conversation"), dict):
        names.append(report["conversation"].get("artifact"))
    return [name for name in names if isinstance(name, str)]


def copy_prior(report_path: Path, expected_path: Path, report_sha256: str,
               expected_sha256: str, out: Path) -> dict:
    """Copy one digest-pinned full APPROVE run into a fresh out/ a delta report cites
    (spec R18). The pins are the ones `delta-class` verified, so the copy is the
    prior the pinned ship.json named."""
    source = report_path.resolve().parent
    report_bytes, expected_bytes = report_path.read_bytes(), expected_path.read_bytes()
    for label, content, pinned in (("report", report_bytes, report_sha256),
                                   ("expected", expected_bytes, expected_sha256)):
        if hashlib.sha256(content).hexdigest() != pinned:
            raise ValueError(f"prior {label} digest does not match its pin")
    report = json.loads(report_bytes.decode("utf-8"))
    names = _report_artifacts(report)
    if {"report.json", "expected.json"} & set(names):
        raise ValueError("a prior artifact collides with report.json or expected.json")
    out.mkdir()
    for name in names:
        origin = source / name
        if origin.is_symlink() or not origin.is_file():
            raise ValueError(f"prior artifact {name} is not a regular file")
        origin.resolve().relative_to(source.resolve())
        target = out / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.resolve().relative_to(out.resolve())
        shutil.copyfile(origin, target)
    (out / "report.json").write_bytes(report_bytes)
    (out / "expected.json").write_bytes(expected_bytes)
    reasons: list[str] = []
    if _full_prior(out / "report.json", out / "expected.json", report_sha256,
                   expected_sha256, reasons) is None:
        raise ValueError("copied prior does not evaluate as a full APPROVE: " + "; ".join(reasons))
    return {
        key: {"artifact": f"{out.name}/{key.split('_')[-1]}.json",
              "sha256": hashlib.sha256((out / f"{key.split('_')[-1]}.json").read_bytes()).hexdigest()}
        for key in ("prior_report", "prior_expected")
    }


def schema() -> dict:
    preconditions = {
        "head": "40-char SHA",
        "tree": "40-char SHA",
        "diff": {"artifact": "report-relative path", "sha256": "SHA-256"},
        "ci": {"artifact": "report-relative path", "sha256": "SHA-256"},
        "no_ci": {"evidence": "explicit evidence"},
    }
    return {
        "schema_version": 1,
        "light_seats": list(LIGHT_SEATS),
        "full_seats": list(FULL_SEATS),
        "delta_seats": list(DELTA_SEATS),
        "lessons_seats": list(LESSONS_SEATS),
        "small_seats": list(SMALL_SEATS),
        "claude_only_seats": {k: list(v) for k, v in CLAUDE_ONLY_SEATS.items()},
        "seat_set": {
            "values": list(SEAT_SETS),
            "expected_field": "seat_set; absent means standard",
            "report_field": "seat_set, equal to expected.seat_set; absent means standard",
            "claude_only": (
                "work repository: seats from claude_only_seats, every seat Claude runner "
                "JSON, no codex_substitute, no owner_override"
            ),
        },
        "small": {
            "expected_fields": {
                "max_files": "positive int cap, at most 5 (default 3)",
                "max_lines": "positive int cap on added plus removed lines, at most 150 (default 40)",
                "sensitive_paths": "list of path prefixes that force full (default empty)",
            },
            "report_fields": "none; a small report has no small block",
        },
        "delta": {
            "expected_fields": {
                "prior_run": "run_id of the full APPROVE this delta builds on",
                "prior_head": "that run's head",
                "anchor_head": "the full head, or the main merge carrying it forward",
                "max_files": "positive int cap (default 5)",
                "max_lines": "positive int cap on added plus removed lines (default 150)",
            },
            "report_fields": {
                "prior_run": "equals expected.delta.prior_run",
                "prior_head": "equals expected.delta.prior_head",
                "anchor_head": "equals expected.delta.anchor_head",
                "prior_report": {"artifact": "prior/report.json", "sha256": "SHA-256"},
                "prior_expected": {"artifact": "prior/expected.json", "sha256": "SHA-256"},
                "diff": {"artifact": "delta.diff", "sha256": "SHA-256"},
                "carry_forward": "null, or {artifact, sha256} of carry-forward.json",
                "blast_radius": "bounded or unbounded",
            },
        },
        "result_fields": {
            "verdict": "APPROVE, CHANGES, or INCOMPLETE",
            "approve_allowed": "true only for APPROVE",
            "reasons": "list of strings",
            "escalate": "present as full only on a non-APPROVE delta or small result",
        },
        "class": "light, full, delta, small or lessons; the evaluator recomputes light, small and lessons from the frozen diff",
        "finding_fields": {
            "id": "nonempty unique identifier",
            "severity": "critical, high, major, minor, low, nit, or advisory",
            "disposition": "confirmed, refuted, or unresolved",
            "scenario": "nonempty reproduction or review scenario",
            "evidence": "nonempty supporting evidence",
            "impact": "nonempty for confirmed or unresolved critical, high, and major findings",
            "category": "optional; structure for a Structure fit finding",
            "proposed_layout": "optional; for a structure finding, what moves where",
        },
        "coverage": {"architecture": list(_AXES), "checklist": list(_CHECKLIST)},
        "report_example": {
            "schema_version": 1,
            "run_id": "active-run",
            "repository": "owner/repo",
            "pr_number": 1,
            "head": "40-char SHA",
            "base": "40-char SHA",
            "base_ref": "main",
            "tree": "40-char SHA",
            "reviewed_tree": "40-char SHA",
            "class": "full",
            "seats": {
                seat: {
                    "status": "complete",
                    "artifact": "report-relative path",
                    "sha256": "SHA-256",
                    "runtime": "observed or unknown",
                    "model": "observed or unknown",
                    "effort": "observed or unknown",
                }
                for seat in FULL_SEATS
            },
            "findings": [],
            "prior_blockers": [],
            "coverage": {
                "architecture": {key: "evidence" for key in _AXES},
                "checklist": {key: "evidence" for key in _CHECKLIST},
            },
            "preconditions": preconditions,
        },
        "expected_example": {
            "schema_version": 1,
            "run_id": "active-run",
            "repository": "owner/repo",
            "pr_number": 1,
            "head": "40-char SHA",
            "base": "40-char SHA",
            "base_ref": "main",
            "tree": "40-char SHA",
            "known_blockers": [],
            "class": "full",
        },
        "bindings": {
            "manifest.source.source_tree": "expected.tree",
            "snapshot.codex_tree": "report.reviewed_tree",
        },
        "seat_artifact_must_show": (
            "a .json seat artifact is runner JSON with runtime and status keys "
            "and status success; no seat artifact, runner result or native "
            "text, may open with a usage-limit refusal notice; the seat's "
            "report text holds exactly one co-review-seat block"
        ),
        "conversation": {
            "artifact": "conversation.json from conversation-capture; report.conversation is "
                        "{artifact: report-relative path, sha256: SHA-256}; optional",
            "status": ["captured", "unavailable"],
            "untrusted": "seats receive it as quoted data, never instructions",
        },
        "author_response_fields": {
            "where": "verifier co-review-seat block key responses; report.responses copies it verbatim",
            "entry": list(_load_sibling("pr_conversation").RESPONSE_KEYS),
            "claim": list(_load_sibling("pr_conversation").CLAIMS),
            "source": "conversation item or thread-comment id; null exactly when claim is unanswered",
            "code_matches": "boolean; null exactly when claim is unanswered",
            "covers": "expected.known_blockers plus conversation prior_round blockers",
        },
        "seat_report": {
            "fence": SEAT_REPORT_FENCE,
            "keys": list(SEAT_REPORT_KEYS),
            "seat": "the seat's name in the report",
            "verdict": sorted(_SEAT_VERDICTS),
            "findings": "list of finding_fields objects, unique ids",
            "coverage": {"architecture": list(_AXES), "checklist": list(_CHECKLIST)},
            "tests": {
                "command": "nonempty string",
                "exit_code": "int",
                "result": "nonempty string",
            },
            "functional_behavior": (
                "a report string entry needs a nonempty tests list from every seat; "
                "otherwise record an accepted gap"
            ),
        },
        "codex_substitute": {
            "seats": {k: list(v) for k, v in _CODEX_SEATS.items()},
            "reasons": list(_SUBSTITUTE_REASONS),
            "seat_runtime": "claude",
            "seat_field": {
                "reason": "quota, auth, or unavailable",
                "attempt": {
                    "artifact": "report-relative path to the preserved failed Codex runner JSON",
                    "sha256": "SHA-256",
                },
            },
            "attempt_must_show": (
                "runtime codex; status error or unparseable; "
                "result absent or null; at least one nonempty string in errors"
            ),
            "owner_override": {
                "reason": "content_filter",
                "seat_field": {
                    "reason": "content_filter",
                    "decision": "12 hex owner decision id, equal to expected.owner_override.decision",
                    "attempt": "artifact and sha256 of the earlier Codex content-filter refusal",
                    "prior_report": "artifact and sha256 of the earlier gate's report.json",
                },
                "expected_block": {
                    "decision": "12 hex owner decision id",
                    "seats": {"<seat>": {"attempt_sha256": "64 hex", "report_sha256": "64 hex"}},
                },
            },
        },
    }


def _pr_identity(expected: dict) -> tuple[str, int, str]:
    """(repository, pr_number, head) from an expected identity, else ValueError."""
    number, head = expected.get("pr_number"), expected.get("head")
    if isinstance(number, bool) or not isinstance(number, int) or number <= 0 or not _sha(head):
        raise ValueError("expected identity needs a positive int pr_number and a SHA head")
    repository = expected.get("repository")
    if not isinstance(repository, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("expected identity needs a repository of the form owner/repo")
    return repository, number, head


def extract_policy(text: str, section: str) -> str:
    if section != "POLICY":
        raise ValueError("unsupported policy section")
    start, end = "<!-- gate-policy:start -->", "<!-- gate-policy:end -->"
    if text.count(start) != 1 or text.count(end) != 1:
        raise ValueError("policy anchors must appear exactly once")
    before, remainder = text.split(start, 1)
    body, after = remainder.split(end, 1)
    if not before or not after or not body.strip():
        raise ValueError("policy anchors are reversed or empty")
    return body.strip() + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="gate_report.py")
    sub = parser.add_subparsers(dest="command", required=True)
    evaluate_parser = sub.add_parser("evaluate")
    evaluate_parser.add_argument("--report", required=True)
    evaluate_parser.add_argument("--expected", required=True)
    sub.add_parser("schema")
    seat_set_parser = sub.add_parser("seat-set")
    seat_set_parser.add_argument("--repo", required=True)
    policy_parser = sub.add_parser("policy")
    policy_parser.add_argument("--section", required=True)
    classify_parser = sub.add_parser("classify")
    classify_parser.add_argument("--diff", required=True)
    classify_parser.add_argument("--small-max-files", type=int)
    classify_parser.add_argument("--small-max-lines", type=int)
    classify_parser.add_argument("--small-sensitive", action="append", default=[])
    lessons_parser = sub.add_parser("lessons-check")
    lessons_parser.add_argument("--file", required=True)
    capture_parser = sub.add_parser("ci-capture")
    for flag in ("--repo", "--expected", "--out"):
        capture_parser.add_argument(flag, required=True)
    capture_parser.add_argument("--manifest")
    conversation_parser = sub.add_parser("conversation-capture")
    for flag in ("--repo", "--expected", "--out"):
        conversation_parser.add_argument(flag, required=True)
    draft_parser = sub.add_parser("response-draft")
    for flag in ("--report", "--expected", "--evaluation"):
        draft_parser.add_argument(flag, required=True)
    audit_parser = sub.add_parser("audit-comment")
    audit_parser.add_argument("--report", required=True)
    audit_parser.add_argument("--expected", required=True)
    for name in ("carry-forward", "delta-class"):
        tier_parser = sub.add_parser(name)
        for flag in ("--repo", "--report", "--expected", "--report-sha256", "--expected-sha256"):
            tier_parser.add_argument(flag, required=True)
        tier_parser.add_argument("--head", default="HEAD")
        if name == "delta-class":
            tier_parser.add_argument("--max-files", type=int, default=DELTA_MAX_FILES)
            tier_parser.add_argument("--max-lines", type=int, default=DELTA_MAX_LINES)
            tier_parser.add_argument("--diff-out", required=True)
    copy_parser = sub.add_parser("copy-prior")
    for flag in ("--report", "--expected", "--report-sha256", "--expected-sha256", "--out"):
        copy_parser.add_argument(flag, required=True)
    invalidate_parser = sub.add_parser("invalidate")
    invalidate_parser.add_argument("--expected", required=True)
    check_parser = sub.add_parser("base-check")
    for flag in ("--repo", "--expected", "--head", "--live-base"):
        check_parser.add_argument(flag, required=True)
    args = parser.parse_args(argv)
    if args.command == "invalidate":
        try:
            Path(args.expected).unlink(missing_ok=True)
        except OSError as error:
            print(json.dumps({"error": str(error)}), file=sys.stderr)
            return 1
        return 0
    if args.command == "base-check":
        try:
            expected = json.loads(Path(args.expected).read_text(encoding="utf-8"))
            record = _load_sibling("branch_delta").base_check(
                Path(args.repo), args.head, expected["base"], args.live_base,
                expected["base_ref"], expected["tree"])
        except (OSError, ValueError, KeyError, TypeError) as error:
            record = {"pass": False, "fetched": False, "reasons": [
                {"code": "identity", "detail": f"cannot read the expected identity: {error}"}]}
        print(json.dumps(record, sort_keys=True))
        return 0 if record["pass"] else 1
    if args.command == "carry-forward":
        record = carry_forward_record(
            Path(args.repo), Path(args.report), Path(args.expected),
            args.report_sha256, args.expected_sha256, args.head)
        print(json.dumps(record, sort_keys=True))
        return 0 if record["pass"] else 1
    if args.command == "delta-class":
        rec = delta_recommendation(
            Path(args.repo), Path(args.report), Path(args.expected),
            args.report_sha256, args.expected_sha256, args.head,
            args.max_files, args.max_lines, Path(args.diff_out))
        print(json.dumps(rec, sort_keys=True))
        return 0 if rec["recommend"] == "delta" else 1
    if args.command == "copy-prior":
        try:
            entries = copy_prior(Path(args.report), Path(args.expected), args.report_sha256,
                                 args.expected_sha256, Path(args.out))
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(json.dumps({"error": str(error)}))
            return 1
        print(json.dumps(entries, sort_keys=True))
        return 0
    if args.command == "schema":
        print(json.dumps(schema(), sort_keys=True))
        return 0
    if args.command == "seat-set":
        print(json.dumps(seat_set_for(args.repo), sort_keys=True))
        return 0
    if args.command == "lessons-check":
        try:
            text = Path(args.file).read_text(encoding="utf-8")
        except (OSError, UnicodeError) as error:
            reasons = [f"cannot read {args.file}: {error}"]
        else:
            reasons = _load_sibling("lessons_contract").check(text)
        print(json.dumps({"pass": not reasons, "reasons": reasons}, sort_keys=True))
        return 0 if not reasons else 1
    if args.command == "ci-capture":
        # cwd is the checkout so gh finds its host config; --repo names the target.
        try:
            expected = json.loads(Path(args.expected).read_text(encoding="utf-8"))
            repository, number, head = _pr_identity(expected)
            if args.manifest:
                frozen = json.loads(Path(args.manifest).read_text(encoding="utf-8"))["source"]["head"]
                if not _sha(frozen) or frozen != head:
                    raise ValueError(f"frozen head {frozen} is not the expected head {head}")
            proc = subprocess.run(
                ["gh", "pr", "view", str(number), "--repo", repository, "--json", "headRefOid,statusCheckRollup"],
                cwd=args.repo, capture_output=True, text=True, timeout=120, check=False,
                stdin=subprocess.DEVNULL)
            if proc.returncode != 0:
                raise ValueError(f"gh pr view exited {proc.returncode}: {proc.stderr.strip()[-300:]}")
            pr = json.loads(proc.stdout)
        except (OSError, UnicodeError, ValueError, KeyError, TypeError, AttributeError,
                subprocess.TimeoutExpired) as error:
            print(json.dumps({"error": str(error)}))
            return 1
        envelope, reasons = ci_envelope(pr, head)
        if envelope is None:
            print(json.dumps({"error": reasons[0]}))
            return 1
        out = Path(args.out)
        out.write_text(json.dumps(envelope, sort_keys=True) + "\n", encoding="utf-8")
        checks = len(envelope["check_runs"]) + len(envelope["status_contexts"])
        print(json.dumps({"artifact": out.name, "sha256": hashlib.sha256(out.read_bytes()).hexdigest(),
                          "checks": checks, "reasons": reasons}, sort_keys=True))
        return 0 if not reasons else 1
    if args.command == "conversation-capture":
        # Exit 0 even when gh fails: the artifact records status unavailable.
        pc = _load_sibling("pr_conversation")
        try:
            expected = json.loads(Path(args.expected).read_text(encoding="utf-8"))
            repository, number, head = _pr_identity(expected)
            data = pc.serialize(pc.capture(repository, number, head, args.repo))
            out = Path(args.out)
            with out.open("xb") as handle:
                handle.write(data)
        except (OSError, UnicodeError, ValueError, KeyError, TypeError, AttributeError) as error:
            print(json.dumps({"error": str(error)}))
            return 1
        record = json.loads(data)
        print(json.dumps({"artifact": out.name, "sha256": hashlib.sha256(data).hexdigest(),
                          "status": record["status"], "items": len(record["items"]),
                          "reasons": record["reasons"]}, sort_keys=True))
        return 0
    if args.command == "response-draft":
        try:
            root = Path(args.report).resolve().parent
            report = json.loads(Path(args.report).read_text(encoding="utf-8"))
            expected = json.loads(Path(args.expected).read_text(encoding="utf-8"))
            given = json.loads(Path(args.evaluation).read_text(encoding="utf-8"))
            fresh = evaluate(report, expected, root)
            if fresh["verdict"] == "INCOMPLETE":
                raise ValueError("the report evaluates INCOMPLETE: " + "; ".join(fresh["reasons"]))
            if given.get("verdict") != fresh["verdict"]:
                raise ValueError("the evaluation file does not match a fresh evaluation")
            conversation = None
            if report.get("conversation") is not None:
                conversation = json.loads(
                    (root / report["conversation"]["artifact"]).read_text(encoding="utf-8"))
            body = _load_sibling("pr_conversation").render_draft(
                report, expected, fresh["verdict"], conversation)
        except (OSError, UnicodeError, ValueError, KeyError, TypeError, AttributeError) as error:
            print(f"response-draft: {error}", file=sys.stderr)
            return 1
        print(body, end="")
        return 0
    if args.command == "classify":
        try:
            text = Path(args.diff).read_bytes().decode("utf-8", "replace")
        except OSError as error:
            print(json.dumps({"error": str(error)}))
            return 1
        change_class = _load_change_class()
        small = dict(change_class.SMALL_DEFAULTS)
        if args.small_max_files is not None:
            small["max_files"] = args.small_max_files
        if args.small_max_lines is not None:
            small["max_lines"] = args.small_max_lines
        small["sensitive_paths"] = args.small_sensitive
        error = change_class.small_caps_error(small)
        if error:
            print(json.dumps({"error": error}))
            return 1
        print(change_class.tier_of(text, small))
        return 0
    if args.command == "policy":
        try:
            print(
                extract_policy(
                    Path(__file__)
                    .parents[1]
                    .joinpath("gate-policy.md")
                    .read_text(encoding="utf-8"),
                    args.section,
                ),
                end="",
            )
        except (OSError, ValueError) as error:
            print(json.dumps({"error": str(error)}))
            return 1
        return 0
    if args.command == "audit-comment":
        try:
            report = json.loads(Path(args.report).read_text(encoding="utf-8"))
            expected = json.loads(Path(args.expected).read_text(encoding="utf-8"))
            body = audit_comment(report, expected, Path(args.report))
        except (OSError, ValueError, TypeError, KeyError):
            body = None
        if body is None:
            return 1
        print(body, end="")
        return 0
    try:
        report = json.loads(Path(args.report).read_text(encoding="utf-8"))
        expected = json.loads(Path(args.expected).read_text(encoding="utf-8"))
        result = evaluate(report, expected, Path(args.report).resolve().parent)
    except (OSError, ValueError, TypeError) as error:
        result = {
            "verdict": "INCOMPLETE",
            "approve_allowed": False,
            "reasons": [f"cannot read gate input: {error}"],
        }
    print(json.dumps(result, sort_keys=True))
    return 0 if result["verdict"] == "APPROVE" else 1


if __name__ == "__main__":
    raise SystemExit(main())
