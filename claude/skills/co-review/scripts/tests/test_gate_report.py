"""Behavior tests for the structured co-review report gate."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parents[1]
SPEC = SCRIPTS / "gate_report.py"
_spec = importlib.util.spec_from_file_location("gate_report", SPEC)
gate = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gate)

SHA_A = "a" * 40
SHA_B = "b" * 40
QUOTA_ATTEMPT = {"runtime": "codex", "status": "error", "result": None,
                 "errors": ["You've hit your usage limit."]}
FILTER_NOTICE = "This content was flagged for possible cybersecurity risk. Try rephrasing."
FILTER_ATTEMPT = {"runtime": "codex", "status": "error", "exit_code": 1,
                  "result": "I will review the frozen change directly",
                  "errors": [FILTER_NOTICE]}
OVERRIDE_DECISION = "5940b9805e78"
LIMIT_NOTICE = "You've hit your session limit \u00b7 resets 3pm"
SMALL_CAPS = {"max_files": 3, "max_lines": 40, "sensitive_paths": []}


def modified(path: str) -> str:
    return f"diff --git a/{path} b/{path}\n--- a/{path}\n+++ b/{path}\n@@ -1 +1 @@\n-x\n+y\n"


SMALL_DIFF = modified("src/app.py") + modified("tests/test_app.py")
LESSONS_DIFF = ("diff --git a/claude/rules/personal/agent-lessons.md "
                "b/claude/rules/personal/agent-lessons.md\n+x\n")
AXES = (
    "ownership_authority",
    "dependency_boundaries",
    "contract_coherence",
    "state_effects",
    "lifecycle_operations",
    "demonstrability_constraints",
)
CHECKLIST = (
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


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


GOOD_TEST = {"command": "sh tests/run.sh", "exit_code": 0, "result": "12 passed"}


def seat_text(name: str, prefix: str = "evidence", **overrides) -> str:
    """Seat report prose ending in one valid co-review-seat block, with overrides."""
    body = {
        "seat": name,
        "verdict": "APPROVE",
        "findings": [],
        "coverage": {
            "architecture": {key: "seen" for key in AXES},
            "checklist": {key: "seen" for key in CHECKLIST},
        },
        "tests": [GOOD_TEST],
    }
    body.update(overrides)
    return f"{name} {prefix}\n\n```co-review-seat\n{json.dumps(body)}\n```\n"


class GateReportTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.expected = {
            "schema_version": 1,
            "run_id": "run-1",
            "repository": "owner/repo",
            "pr_number": 7,
            "head": SHA_A,
            "base": SHA_B,
            "base_ref": "main",
            "tree": SHA_A,
            "known_blockers": ["old-1"],
            "class": "full",
        }
        self.report = self._report()

    def tearDown(self):
        self.tmp.cleanup()

    def _write(self, relative: str, body: str) -> dict:
        path = self.root / relative
        path.write_text(body, encoding="utf-8")
        return {"artifact": relative, "sha256": digest(path)}

    def _write_bytes(self, relative: str, body: bytes) -> dict:
        path = self.root / relative
        path.write_bytes(body)
        return {"artifact": relative, "sha256": digest(path)}

    def _report(self):
        seats = {}
        for name in ("claude", "codex", "breaker", "verifier"):
            seat = self._write(f"{name}.txt", seat_text(name))
            seats[name] = {
                "status": "complete",
                **seat,
                "runtime": "known",
                "model": "unknown",
                "effort": "unknown",
            }
        frozen = self._write(
            "review.diff",
            "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -0,0 +1 @@\n+reviewed\n",
        )
        ci = self._write(
            "ci.json",
            json.dumps(
                {
                    "head": SHA_A,
                    "check_runs": [
                        {
                            "name": "tests",
                            "status": "COMPLETED",
                            "conclusion": "SUCCESS",
                        }
                    ],
                    "status_contexts": [],
                }
            ),
        )
        coverage = {name: "reviewed" for name in AXES + CHECKLIST}
        return {
            "schema_version": 1,
            "run_id": "run-1",
            "repository": "owner/repo",
            "pr_number": 7,
            "head": SHA_A,
            "base": SHA_B,
            "base_ref": "main",
            "tree": SHA_A,
            "reviewed_tree": SHA_A,
            "class": "full",
            "seats": seats,
            "findings": [],
            "prior_blockers": [
                {"id": "old-1", "disposition": "repaired", "evidence": "test"}
            ],
            "coverage": {
                "architecture": {key: coverage[key] for key in AXES},
                "checklist": {key: coverage[key] for key in CHECKLIST},
            },
            "preconditions": {"head": SHA_A, "tree": SHA_A, "diff": frozen, "ci": ci},
        }

    def verdict(self):
        return gate.evaluate(self.report, self.expected, self.root)

    def _light(self, diff_text: str, runtimes=("codex", "claude")):
        self.expected["class"] = "light"
        self.report["class"] = "light"
        seats = {}
        for name, runtime in zip(("codex", "verifier"), runtimes):
            seat = self._write(f"{name}.txt", seat_text(name))
            seats[name] = {"status": "complete", **seat, "runtime": runtime,
                           "model": "unknown", "effort": "unknown"}
        self.report["seats"] = seats
        self.report["preconditions"]["diff"] = self._write("review.diff", diff_text)

    def _lessons(self, diff_text: str, runtime: str = "claude"):
        self.expected["class"] = "lessons"
        self.report["class"] = "lessons"
        seat = self._write("verifier.txt", seat_text("verifier"))
        self.report["seats"] = {"verifier": {"status": "complete", **seat, "runtime": runtime,
                                             "model": "unknown", "effort": "unknown"}}
        self.report["preconditions"]["diff"] = self._write("review.diff", diff_text)

    def test_lessons_report_with_one_verifier_approves(self):
        self._lessons(LESSONS_DIFF)
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_lessons_class_over_mixed_diff_is_incomplete(self):
        self._lessons(LESSONS_DIFF + "diff --git a/README.md b/README.md\n+x\n")
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(result["reasons"], ["class lessons does not match the frozen diff"])

    def test_lessons_verifier_must_run_on_claude(self):
        self._lessons(LESSONS_DIFF, runtime="codex")
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(result["reasons"], ["lessons seat verifier must run on claude"])

    def test_lessons_needs_ci_checks(self):
        self._lessons(LESSONS_DIFF)
        self.report["preconditions"]["ci"] = self._write(
            "ci.json", json.dumps({"head": SHA_A, "check_runs": [], "status_contexts": []}))
        self.report["preconditions"]["no_ci"] = {"evidence": "repository has no workflows"}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(result["reasons"], ["class lessons needs CI check evidence"])

    def _small(self, diff_text: str = SMALL_DIFF, caps=SMALL_CAPS, runtimes=("codex", "claude")):
        self.expected["class"] = "small"
        self.report["class"] = "small"
        if caps is not None:
            self.expected["small"] = dict(caps)
        seats = {}
        for name, runtime in zip(("codex", "verifier"), runtimes):
            seat = self._write(f"{name}.txt", seat_text(name, tests=[]))
            seats[name] = {"status": "complete", **seat, "runtime": runtime,
                           "model": "unknown", "effort": "unknown"}
        self.report["seats"] = seats
        self.report["preconditions"]["diff"] = self._write("review.diff", diff_text)

    def test_small_report_inside_caps_approves_without_seat_tests(self):
        self._small()
        result = self.verdict()
        self.assertEqual((result["verdict"], result.get("escalate")), ("APPROVE", None))

    def test_small_class_over_a_larger_diff_is_refused(self):
        wide = SMALL_DIFF + "".join(modified(f"src/m{i}.py") for i in range(3))
        self._small(wide)
        result = self.verdict()
        self.assertIn("class small does not match the frozen diff", result["reasons"])
        self.assertEqual((result["verdict"], result["escalate"]), ("INCOMPLETE", "full"))

    def test_small_caps_are_recomputed_and_bounded(self):
        for label, caps, reason in (
            ("tighter", {**SMALL_CAPS, "max_lines": 1}, "class small does not match the frozen diff"),
            ("prefix", {**SMALL_CAPS, "sensitive_paths": ["src/"]}, "class small does not match the frozen diff"),
            ("over ceiling", {**SMALL_CAPS, "max_files": 6}, "small caps are invalid"),
            ("missing", None, "small caps are invalid"),
        ):
            with self.subTest(label):
                self._small(caps=caps)
                self.assertIn(reason, self.verdict()["reasons"])

    def test_small_claim_over_a_malformed_diff_is_refused(self):
        no_hunks = "".join(line + "\n" for line in SMALL_DIFF.split("\n") if not line.startswith("@@"))
        word_diff = SMALL_DIFF.replace("\n-", "\n[-").replace("\n+", "\n{+")
        for label, diff in (("no hunk headers", no_hunks), ("word diff", word_diff)):
            with self.subTest(label):
                self._small(diff)
                result = self.verdict()
                self.assertIn("class small does not match the frozen diff", result["reasons"])
                self.assertEqual((result["verdict"], result["escalate"]), ("INCOMPLETE", "full"))

    def test_small_report_with_a_small_block_is_refused(self):
        self._small()
        self.report["small"] = dict(SMALL_CAPS)
        self.assertIn("small report carries a small block", self.verdict()["reasons"])

    def test_small_block_on_another_class_is_refused(self):
        self.expected["small"] = dict(SMALL_CAPS)
        self.assertIn("small block on a non-small class", self.verdict()["reasons"])

    def test_small_needs_ci_checks_and_one_claude_one_codex_seat(self):
        self._small()
        self.report["preconditions"]["ci"] = self._write(
            "ci.json", json.dumps({"head": SHA_A, "check_runs": [], "status_contexts": []}))
        self.report["preconditions"]["no_ci"] = {"evidence": "repository has no workflows"}
        self.assertIn("class small needs CI check evidence", self.verdict()["reasons"])
        self._small(runtimes=("claude", "claude"))
        self.assertIn("small seats must be one claude and one codex runtime", self.verdict()["reasons"])

    def test_small_changes_escalates_to_full(self):
        self._small()
        self.report["findings"] = [{"id": "f", "severity": "major", "disposition": "confirmed",
                                    "scenario": "s", "evidence": "e", "impact": "i"}]
        result = self.verdict()
        self.assertEqual((result["verdict"], result.get("escalate")), ("CHANGES", "full"))
        self.expected["class"] = self.report["class"] = "full"
        del self.expected["small"]
        self.assertNotIn("escalate", self.verdict())

    def test_lessons_seat_set_is_only_the_verifier(self):
        self._lessons(LESSONS_DIFF)
        seat = self._write("codex.txt", "codex evidence\n")
        self.report["seats"]["codex"] = {"status": "complete", **seat, "runtime": "codex",
                                         "model": "unknown", "effort": "unknown"}
        self.assertIn("required seats are missing", self.verdict()["reasons"])

    def test_light_report_over_lessons_only_diff_with_no_ci_approves(self):
        self._light(LESSONS_DIFF)
        self.report["preconditions"]["ci"] = self._write(
            "ci.json", json.dumps({"head": SHA_A, "check_runs": [], "status_contexts": []}))
        self.report["preconditions"]["no_ci"] = {"evidence": "repository has no workflows"}
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_non_string_class_is_incomplete(self):
        self.report["class"] = self.expected["class"] = []
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("report class is invalid", result["reasons"])

    def test_audit_comment_names_one_lessons_seat(self):
        self._lessons(LESSONS_DIFF)
        body = gate.audit_comment(self.report, self.expected, self.root / "report.json")
        self.assertIn(f"<!-- co-review-audit head={SHA_A} run=run-1 tier=lessons -->", body)
        self.assertIn("- Tier: lessons (1 seat)", body)

    def test_light_report_over_markdown_diff_approves(self):
        self._light("diff --git a/README.md b/README.md\n+x\n")
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_light_class_over_code_diff_is_incomplete(self):
        self._light("diff --git a/claude/hooks/x.py b/claude/hooks/x.py\n+x\n")
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("class light does not match the frozen diff", result["reasons"])

    def test_light_recompute_uses_digest_bound_diff(self):
        self._light("diff --git a/README.md b/README.md\n+x\n")
        (self.root / "review.diff").write_text("diff --git a/x.py b/x.py\n", encoding="utf-8")
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_class_mismatch_and_missing_class_are_incomplete(self):
        self.expected["class"] = "light"
        self.assertIn("identity mismatch: class", self.verdict()["reasons"])
        self.expected["class"] = "full"
        del self.report["class"]
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_seat_set_must_match_class(self):
        self.report["class"] = self.expected["class"] = "light"
        self.assertIn("required seats are missing", self.verdict()["reasons"])
        self._light("diff --git a/README.md b/README.md\n+x\n")
        self.report["class"] = self.expected["class"] = "full"
        self.assertIn("required seats are missing", self.verdict()["reasons"])

    def test_light_seats_need_one_claude_and_one_codex_runtime(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("codex", "unknown"))
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_light_seat_runtime_must_be_a_string(self):
        for bad in ([], {}):
            self._light("diff --git a/README.md b/README.md\n+x\n")
            self.report["seats"]["verifier"]["runtime"] = bad
            self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def _override(self, prior_edit=None):
        """Put both Codex seats on Claude by owner override, with an earlier refusal each."""
        self.expected["owner_override"] = {"decision": OVERRIDE_DECISION, "seats": {}}
        for name in ("codex", "breaker"):
            self.report["seats"][name]["runtime"] = "claude"
            attempt = self._write(f"{name}.refused-attempt.json", json.dumps(FILTER_ATTEMPT))
            prior = {"run_id": "run-0", "repository": "owner/repo", "pr_number": 7,
                     "seats": {name: {"runtime": "codex", "sha256": attempt["sha256"]}}}
            if prior_edit:
                prior_edit(name, prior)
            prior_ref = self._write(f"{name}.refused-report.json", json.dumps(prior))
            self.expected["owner_override"]["seats"][name] = {
                "attempt_sha256": attempt["sha256"], "report_sha256": prior_ref["sha256"]}
            self.report["seats"][name]["codex_substitute"] = {
                "reason": "content_filter", "decision": OVERRIDE_DECISION,
                "attempt": attempt, "prior_report": prior_ref}

    def test_owner_override_content_filter_substitute_approves(self):
        self._override()
        result = self.verdict()
        self.assertEqual(result["verdict"], "APPROVE", result)
        attempt = self.report["seats"]["codex"]["codex_substitute"]["attempt"]
        self.assertIn(
            f"seat codex ran on claude by owner decision {OVERRIDE_DECISION} after a codex "
            f"content-filter refusal in run run-0: codex.refused-attempt.json "
            f"sha256={attempt['sha256']}",
            result["reasons"],
        )

    def test_owner_override_refuses_without_a_decision(self):
        no_decision = "seat codex codex_substitute is invalid: no owner decision covers this seat"
        mismatch = "seat codex codex_substitute is invalid: evidence does not match the owner override"
        for label, edit, want in (
            ("missing block", lambda e: e.pop("owner_override"), no_decision),
            ("other decision", lambda e: e["owner_override"].update(decision="0ff03c1d6648"), no_decision),
            ("seat absent", lambda e: e["owner_override"]["seats"].pop("codex"), no_decision),
            ("seats not a dict", lambda e: e["owner_override"].update(seats=["codex"]), no_decision),
            ("attempt digest", lambda e: e["owner_override"]["seats"]["codex"].update(attempt_sha256="0" * 64), mismatch),
            ("report digest", lambda e: e["owner_override"]["seats"]["codex"].update(report_sha256="0" * 64), mismatch),
        ):
            with self.subTest(label):
                self._override()
                edit(self.expected)
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(want, result["reasons"])

    def test_owner_override_refuses_without_a_prior_refusal(self):
        not_prior = "seat codex codex_substitute is invalid: prior report is not an earlier gate on this PR"
        for label, edit in (
            ("other pr", lambda n, p: p.update(pr_number=8)),
            ("other repository", lambda n, p: p.update(repository="owner/other")),
            ("same run", lambda n, p: p.update(run_id="run-1")),
            ("seat digest", lambda n, p: p["seats"][n].update(sha256="0" * 64)),
            ("seat runtime", lambda n, p: p["seats"][n].update(runtime="claude")),
        ):
            with self.subTest(label):
                self._override(prior_edit=edit)
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(not_prior, result["reasons"])
        self._override()
        quota = self._write("codex.refused-attempt.json", json.dumps(QUOTA_ATTEMPT))
        prior = {"run_id": "run-0", "repository": "owner/repo", "pr_number": 7,
                 "seats": {"codex": {"runtime": "codex", "sha256": quota["sha256"]}}}
        prior_ref = self._write("codex.refused-report.json", json.dumps(prior))
        self.expected["owner_override"]["seats"]["codex"] = {
            "attempt_sha256": quota["sha256"], "report_sha256": prior_ref["sha256"]}
        self.report["seats"]["codex"]["codex_substitute"].update(attempt=quota, prior_report=prior_ref)
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt is not a codex content-filter refusal",
            result["reasons"],
        )

    def test_owner_override_audit_comment_names_the_decision(self):
        self._override()
        (self.root / "report.json").write_text(json.dumps(self.report), encoding="utf-8")
        body = gate.audit_comment(self.report, self.expected, self.root / "report.json")
        lines = body.splitlines()
        for name in ("codex", "breaker"):
            line = (f"- Substitute: {name} seat ran on claude by owner decision "
                    f"{OVERRIDE_DECISION} after a codex content-filter refusal")
            self.assertIn(line, lines)
        self.assertLess(
            next(i for i, x in enumerate(lines) if x.startswith("- Tier:")),
            next(i for i, x in enumerate(lines) if x.startswith("- Substitute:")),
        )
        self.assertLess(
            next(i for i, x in enumerate(lines) if x.startswith("- Substitute:")),
            next(i for i, x in enumerate(lines) if x.startswith("- CI:")),
        )
        self.assertNotIn("refused-attempt", body)

    def test_owner_override_leaves_existing_reasons_unchanged(self):
        self._override()
        self.report["seats"]["codex"]["codex_substitute"]["reason"] = "quota"
        result = self.verdict()
        self.assertIn(
            "seat codex codex_substitute is invalid: record keys must be reason and attempt",
            result["reasons"],
        )
        quota = self._write("codex.refused-attempt.json", json.dumps(FILTER_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": quota}
        result = self.verdict()
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt produced a review result",
            result["reasons"],
        )
        self.assertFalse(gate.content_filter_refusal({**FILTER_ATTEMPT, "runtime": "claude"}))
        self.assertTrue(gate.content_filter_refusal({**FILTER_ATTEMPT, "status": "unparseable"}))

    def test_light_codex_substitute_after_quota_failure_approves(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "APPROVE")
        self.assertIn(
            f"seat codex ran on claude after a failed codex attempt (quota): "
            f"codex.codex-attempt.json sha256={attempt['sha256']}",
            result["reasons"],
        )

    def test_light_codex_substitute_accepts_unparseable_auth_failure(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        payload = {
            "runtime": "codex", "status": "unparseable", "result": None,
            "errors": ["no completed Codex turn", "Not logged in"],
        }
        attempt = self._write("codex.codex-attempt.json", json.dumps(payload))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "auth", "attempt": attempt}
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_light_codex_substitute_accepts_unavailable_reason(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "unavailable", "attempt": attempt}
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_light_without_any_codex_attempt_stays_incomplete(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("light seats must be one claude and one codex runtime", result["reasons"])
        self.assertIn("seat codex ran on claude without a codex_substitute", result["reasons"])

    def test_light_codex_seat_on_claude_needs_a_substitute(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "codex"))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("seat codex ran on claude without a codex_substitute", result["reasons"])

    def test_light_substitute_with_a_codex_verifier_stays_incomplete(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "codex"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("light seats must be one claude and one codex runtime", result["reasons"])

    def test_codex_substitute_rejects_attempts_that_are_not_access_failures(self):
        for status in ("timeout", "interrupted", "success"):
            with self.subTest(status=status):
                self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
                payload = {**QUOTA_ATTEMPT, "status": status}
                attempt = self._write("codex.codex-attempt.json", json.dumps(payload))
                self.report["seats"]["codex"]["codex_substitute"] = {
                    "reason": "quota", "attempt": attempt
                }
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(
                    "seat codex codex_substitute is invalid: "
                    "attempt status is not error or unparseable",
                    result["reasons"],
                )
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        payload = {**QUOTA_ATTEMPT, "result": "a full review"}
        attempt = self._write("codex.codex-attempt.json", json.dumps(payload))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt produced a review result",
            result["reasons"],
        )

    def test_codex_substitute_rejects_non_codex_or_errorless_attempts(self):
        no_runtime = {k: v for k, v in QUOTA_ATTEMPT.items() if k != "runtime"}
        cases = (
            ({**QUOTA_ATTEMPT, "runtime": "claude"}, "attempt runtime is not codex"),
            (no_runtime, "attempt runtime is not codex"),
            ({"status": "error", "error": "x"}, "attempt runtime is not codex"),
            ({**QUOTA_ATTEMPT, "errors": []}, "attempt errors are empty"),
            ({**QUOTA_ATTEMPT, "errors": ["   "]}, "attempt errors are empty"),
            ({**QUOTA_ATTEMPT, "errors": [5, None]}, "attempt errors are empty"),
            ({**QUOTA_ATTEMPT, "errors": "text"}, "attempt errors are empty"),
        )
        for payload, cause in cases:
            with self.subTest(payload=payload):
                self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
                attempt = self._write("codex.codex-attempt.json", json.dumps(payload))
                self.report["seats"]["codex"]["codex_substitute"] = {
                    "reason": "quota", "attempt": attempt
                }
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(
                    f"seat codex codex_substitute is invalid: {cause}", result["reasons"]
                )
        for body in ("[]", "usage limit"):
            with self.subTest(body=body):
                self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
                attempt = self._write("codex.codex-attempt.json", body)
                self.report["seats"]["codex"]["codex_substitute"] = {
                    "reason": "quota", "attempt": attempt
                }
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(
                    "seat codex codex_substitute is invalid: attempt is not a JSON object",
                    result["reasons"],
                )
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write_bytes("codex.codex-attempt.json", b"\xff\xfe{}")
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt is not a JSON object",
            result["reasons"],
        )

    def test_codex_substitute_rejects_bad_binding(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        attempt = {**attempt, "sha256": "0" * 64}
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt artifact digest does not match",
            result["reasons"],
        )

        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        missing = {"artifact": "missing.json", "sha256": "0" * 64}
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": missing}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt artifact cannot be read",
            result["reasons"],
        )

        original_root = self.root
        run = original_root / "run"
        run.mkdir()
        self.root = run
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        outside_path = original_root / "outside.json"
        outside_path.write_text(json.dumps(QUOTA_ATTEMPT), encoding="utf-8")
        escape = {"artifact": "../outside.json", "sha256": digest(outside_path)}
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": escape}
        result = self.verdict()
        self.root = original_root
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt artifact cannot be read",
            result["reasons"],
        )

    def test_codex_substitute_rejects_bad_record_shape(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "other", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: reason is not quota, auth or unavailable",
            result["reasons"],
        )

        bad_records = ({"attempt": attempt}, {"reason": "quota", "note": "x"}, "quota")
        for record in bad_records:
            with self.subTest(record=record):
                self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
                fresh_attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
                value = {**record, "attempt": fresh_attempt} if isinstance(record, dict) else record
                self.report["seats"]["codex"]["codex_substitute"] = value
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(
                    "seat codex codex_substitute is invalid: "
                    "record keys must be reason and attempt",
                    result["reasons"],
                )

        bad_attempts = (
            {"artifact": "codex.codex-attempt.json"},
            {"artifact": "", "sha256": "0" * 64},
        )
        for attempt_fields in bad_attempts:
            with self.subTest(attempt_fields=attempt_fields):
                self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
                self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
                self.report["seats"]["codex"]["codex_substitute"] = {
                    "reason": "quota", "attempt": attempt_fields
                }
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(
                    "seat codex codex_substitute is invalid: "
                    "attempt keys must be artifact and sha256",
                    result["reasons"],
                )

    def test_codex_substitute_needs_a_claude_seat_runtime(self):
        for runtime in ("codex", "unknown"):
            with self.subTest(runtime=runtime):
                self._light(
                    "diff --git a/README.md b/README.md\n+x\n", runtimes=(runtime, "claude")
                )
                attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
                self.report["seats"]["codex"]["codex_substitute"] = {
                    "reason": "quota", "attempt": attempt
                }
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(
                    "seat codex codex_substitute is invalid: seat runtime is not claude",
                    result["reasons"],
                )

    def test_codex_substitute_only_on_codex_routed_seats(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("codex", "claude"))
        attempt = self._write("verifier.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["verifier"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("seat verifier cannot take a codex_substitute", result["reasons"])

        for name in ("claude", "verifier"):
            with self.subTest(name=name):
                self.report = self._report()
                attempt = self._write(f"{name}.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
                self.report["seats"][name]["codex_substitute"] = {
                    "reason": "quota", "attempt": attempt
                }
                result = self.verdict()
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertIn(f"seat {name} cannot take a codex_substitute", result["reasons"])

    def test_full_tier_applies_the_same_codex_substitute_rule(self):
        self.report = self._report()
        self.report["seats"]["breaker"]["runtime"] = "claude"
        attempt = self._write("breaker.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["breaker"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "APPROVE")
        self.assertIn(
            f"seat breaker ran on claude after a failed codex attempt (quota): "
            f"breaker.codex-attempt.json sha256={attempt['sha256']}",
            result["reasons"],
        )

        self.report = self._report()
        self.report["seats"]["codex"]["runtime"] = "claude"
        timeout_attempt = self._write(
            "codex.codex-attempt.json", json.dumps({**QUOTA_ATTEMPT, "status": "timeout"})
        )
        self.report["seats"]["codex"]["codex_substitute"] = {
            "reason": "quota", "attempt": timeout_attempt
        }
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat codex codex_substitute is invalid: attempt status is not error or unparseable",
            result["reasons"],
        )

    def test_full_tier_codex_seat_on_claude_needs_a_substitute(self):
        self.report = self._report()
        self.report["seats"]["codex"]["runtime"] = "claude"
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("seat codex ran on claude without a codex_substitute", result["reasons"])

    def test_full_tier_rejects_a_shared_codex_attempt(self):
        self.report = self._report()
        self.report["seats"]["codex"]["runtime"] = "claude"
        self.report["seats"]["breaker"]["runtime"] = "claude"
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        self.report["seats"]["breaker"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat breaker codex_substitute is invalid: attempt is shared with seat codex",
            result["reasons"],
        )

        self.report = self._report()
        self.report["seats"]["codex"]["runtime"] = "claude"
        self.report["seats"]["breaker"]["runtime"] = "claude"
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        alias = {"artifact": "./codex.codex-attempt.json", "sha256": attempt["sha256"]}
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        self.report["seats"]["breaker"]["codex_substitute"] = {"reason": "quota", "attempt": alias}
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat breaker codex_substitute is invalid: attempt is shared with seat codex",
            result["reasons"],
        )

        self.report = self._report()
        self.report["seats"]["codex"]["runtime"] = "claude"
        self.report["seats"]["breaker"]["runtime"] = "claude"
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        symlink_path = self.root / "breaker.codex-attempt.json"
        symlink_path.symlink_to(self.root / "codex.codex-attempt.json")
        symlink_attempt = {"artifact": "breaker.codex-attempt.json", "sha256": attempt["sha256"]}
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        self.report["seats"]["breaker"]["codex_substitute"] = {
            "reason": "quota", "attempt": symlink_attempt
        }
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn(
            "seat breaker codex_substitute is invalid: attempt is shared with seat codex",
            result["reasons"],
        )

        self.report = self._report()
        self.report["seats"]["codex"]["runtime"] = "claude"
        self.report["seats"]["breaker"]["runtime"] = "claude"
        attempt_codex = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        attempt_breaker = self._write("breaker-2.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {
            "reason": "quota", "attempt": attempt_codex
        }
        self.report["seats"]["breaker"]["codex_substitute"] = {
            "reason": "quota", "attempt": attempt_breaker
        }
        result = self.verdict()
        self.assertEqual(result["verdict"], "APPROVE")

    def test_changes_verdict_keeps_the_substitute_note(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        self.report["findings"] = [{
            "id": "f1", "severity": "high", "disposition": "confirmed",
            "scenario": "s", "evidence": "e", "impact": "i",
        }]
        result = self.verdict()
        self.assertEqual(result["verdict"], "CHANGES")
        self.assertIn(
            f"seat codex ran on claude after a failed codex attempt (quota): "
            f"codex.codex-attempt.json sha256={attempt['sha256']}",
            result["reasons"],
        )

    def test_audit_comment_names_a_substitute_without_evidence_text(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        result = self._cli_audit(self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        body = result.stdout
        tier_index = body.index("- Tier:")
        substitute_index = body.index(
            "- Substitute: codex seat ran on claude after a codex quota failure"
        )
        ci_index = body.index("- CI:")
        self.assertGreater(substitute_index, tier_index)
        self.assertLess(substitute_index, ci_index)
        self.assertNotIn("codex.codex-attempt.json", body)
        self.assertNotIn("usage limit", body)

    def test_full_report_over_markdown_diff_approves(self):
        self.report["preconditions"]["diff"] = self._write(
            "review.diff", "diff --git a/README.md b/README.md\n+x\n")
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_schema_documents_class_and_seat_sets(self):
        shape = gate.schema()
        self.assertEqual(shape["light_seats"], ["codex", "verifier"])
        self.assertEqual(shape["full_seats"], ["claude", "codex", "breaker", "verifier"])
        self.assertEqual(shape["report_example"]["class"], "full")
        self.assertEqual(shape["expected_example"]["class"], "full")
        self.assertNotIn("required_seats", shape)
        self.assertEqual(
            shape["codex_substitute"]["seats"],
            {"light": ["codex"], "full": ["codex", "breaker"], "delta": [], "lessons": [],
             "small": ["codex"]},
        )
        self.assertEqual(shape["lessons_seats"], ["verifier"])
        self.assertEqual(shape["small_seats"], ["codex", "verifier"])
        self.assertEqual(
            shape["codex_substitute"]["reasons"], ["quota", "auth", "unavailable"]
        )

    def test_schema_documents_the_delta_tier(self):
        shape = gate.schema()
        self.assertEqual(shape["delta_seats"], ["claude", "verifier"])
        self.assertEqual(
            sorted(shape["delta"]["expected_fields"]),
            ["anchor_head", "max_files", "max_lines", "prior_head", "prior_run"],
        )
        self.assertIn("blast_radius", shape["delta"]["report_fields"])
        self.assertIn("escalate", shape["result_fields"])

    def test_lesson_shape_limit_seat_is_incomplete(self):
        body = json.dumps({"runtime": "claude", "status": "error",
                           "result": LIMIT_NOTICE, "errors": []})
        self.report["seats"]["codex"].update(self._write("codex.runtime.json", body))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(
            sorted(r for r in result["reasons"] if r.startswith("seat codex")),
            ["seat codex result is a usage-limit refusal",
             "seat codex runner status is not success"],
        )

    def test_parsed_limit_seat_reports_usage_limit_reason(self):
        # Real runner output: _fail_usage_limit moves the notice into errors.
        runner = gate._load_runner()
        stdout = json.dumps({"type": "result", "is_error": False, "result": LIMIT_NOTICE})
        parsed = runner.parse_runtime_result("claude", stdout)
        self.assertEqual((parsed["status"], parsed["result"]), ("error", None))
        reasons = []
        gate._seat_content_ok(json.dumps(parsed).encode(), "claude.runtime.json",
                              "claude", reasons)
        self.assertIn("seat claude result is a usage-limit refusal", reasons)

    def test_failed_runner_seat_is_incomplete(self):
        body = json.dumps({"runtime": "codex", "status": "error",
                           "result": None, "errors": ["boom"]})
        self.report["seats"]["codex"].update(self._write("codex.runtime.json", body))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(
            [r for r in result["reasons"] if r.startswith("seat codex")],
            ["seat codex runner status is not success"],
        )

    def test_success_shaped_limit_seat_is_incomplete(self):
        body = json.dumps({"runtime": "codex", "status": "success",
                           "result": "You've hit your usage limit.", "errors": []})
        self.report["seats"]["codex"].update(self._write("codex.runtime.json", body))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(
            [r for r in result["reasons"] if r.startswith("seat codex")],
            ["seat codex result is a usage-limit refusal"],
        )

    def test_native_limit_seat_is_incomplete(self):
        self.report["seats"]["codex"].update(
            self._write("codex.native.md", LIMIT_NOTICE + "\n"))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(
            [r for r in result["reasons"] if r.startswith("seat codex")],
            ["seat codex result is a usage-limit refusal"],
        )

    def test_truncated_runner_seat_is_incomplete(self):
        self.report["seats"]["codex"].update(
            self._write("codex.runtime.json", '{"runtime": "codex", "status": "succ'))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(
            [r for r in result["reasons"] if r.startswith("seat codex")],
            ["seat codex artifact is not runner JSON"],
        )

    def test_runner_seat_without_keys_is_incomplete(self):
        body = json.dumps({"result": "# Review\n\nAPPROVE"})
        self.report["seats"]["codex"].update(self._write("codex.runtime.json", body))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(
            [r for r in result["reasons"] if r.startswith("seat codex")],
            ["seat codex artifact is not runner JSON"],
        )

    def test_runner_seat_quoting_notice_approves(self):
        body = json.dumps({"runtime": "codex", "status": "success",
                           "result": seat_text("codex", prefix=f"Quoted: {LIMIT_NOTICE}"),
                           "errors": []})
        self.report["seats"]["codex"].update(self._write("codex.runtime.json", body))
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def _set_seat(self, name: str, text: str, native: bool = False):
        if native:
            entry = self._write(f"{name}.native.md", text)
        else:
            body = json.dumps({"runtime": "codex", "status": "success", "result": text})
            entry = self._write(f"{name}.runtime.json", body)
        self.report["seats"][name].update(entry)

    def _seat_reasons(self, name: str):
        result = self.verdict()
        return result, [r for r in result["reasons"] if r.startswith(f"seat {name} structured")]

    def test_runner_seat_with_block_approves(self):
        self._set_seat("codex", seat_text("codex"))
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_native_seat_with_block_approves(self):
        self._set_seat("breaker", seat_text("breaker"), native=True)
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_native_seat_without_block_is_missing(self):
        self._set_seat("breaker", "plain native review\n", native=True)
        result, reasons = self._seat_reasons("breaker")
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(reasons, ["seat breaker structured report is missing"])

    def test_trailing_note_without_block_is_missing(self):
        note = ("The monitor has expired; the suite already finished at 182 passed, "
                "0 failed. My review verdict stays **APPROVE**.")
        self._set_seat("claude", note)
        result, reasons = self._seat_reasons("claude")
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(reasons, ["seat claude structured report is missing"])

    def test_runner_result_that_is_not_text_is_missing(self):
        body = json.dumps({"runtime": "codex", "status": "success", "result": None})
        self.report["seats"]["codex"].update(self._write("codex.runtime.json", body))
        _, reasons = self._seat_reasons("codex")
        self.assertEqual(reasons, ["seat codex structured report is missing"])

    def test_two_blocks_are_ambiguous(self):
        self._set_seat("verifier", seat_text("verifier") * 2)
        result, reasons = self._seat_reasons("verifier")
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(reasons, ["seat verifier structured report is ambiguous"])

    def test_invalid_blocks_name_the_first_failing_key(self):
        short_coverage = seat_text("codex")
        good_cov = json.loads(short_coverage.split("```co-review-seat\n")[1].split("\n```")[0])["coverage"]
        no_fb = json.loads(json.dumps(good_cov))
        del no_fb["checklist"]["functional_behavior"]
        finding = {"id": "f1", "severity": "minor", "disposition": "refuted",
                   "scenario": "s", "evidence": "e"}
        cases = (
            ("body", "x\n```co-review-seat\n[]\n```\n"),
            ("body", "x\n```co-review-seat\nnot json\n```\n"),
            ("body", "x\n```co-review-seat\n"
                     + json.dumps({"seat": "codex", "verdict": "MAYBE"}) + "\n```\n"),
            ("seat", seat_text("claude")),
            ("verdict", seat_text("codex", verdict="MAYBE")),
            ("findings", seat_text("codex", findings=[{"id": "x"}])),
            ("findings", seat_text("codex", findings=[{**finding, "severity": "huge"}])),
            ("findings", seat_text("codex", findings=[finding, finding])),
            ("coverage", seat_text("codex", coverage=no_fb)),
            ("coverage", seat_text("codex", coverage={"architecture": good_cov["architecture"]})),
            ("tests", seat_text("codex", tests=[{**GOOD_TEST, "command": ""}])),
            ("tests", seat_text("codex", tests=[{**GOOD_TEST, "exit_code": True}])),
            ("tests", seat_text("codex", tests=[{**GOOD_TEST, "extra": 1}])),
            ("tests", seat_text("codex", tests="ran it")),
        )
        for key, text in cases:
            with self.subTest(key=key, text=text[:60]):
                self._set_seat("codex", text)
                result, reasons = self._seat_reasons("codex")
                self.assertEqual(result["verdict"], "INCOMPLETE")
                self.assertEqual(reasons, [f"seat codex structured report is invalid: {key}"])

    def test_block_with_valid_findings_is_accepted(self):
        finding = {"id": "f1", "severity": "minor", "disposition": "refuted",
                   "scenario": "s", "evidence": "e"}
        self._set_seat("codex", seat_text("codex", findings=[finding]))
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_failed_runner_seat_gets_no_structured_reason(self):
        body = json.dumps({"runtime": "codex", "status": "error", "result": None, "errors": ["boom"]})
        self.report["seats"]["codex"].update(self._write("codex.runtime.json", body))
        _, reasons = self._seat_reasons("codex")
        self.assertEqual(reasons, [])

    def test_digest_mismatch_gets_no_structured_reason(self):
        (self.root / "codex.txt").write_text("changed, no block\n", encoding="utf-8")
        result, reasons = self._seat_reasons("codex")
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("seat codex artifact digest does not match", result["reasons"])
        self.assertEqual(reasons, [])

    def test_seat_without_tests_blocks_functional_behavior(self):
        self._set_seat("codex", seat_text("codex", tests=[]))
        result = self.verdict()
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertEqual(
            result["reasons"],
            ["coverage functional_behavior lacks test evidence from seat codex"])

    def test_every_seat_without_tests_is_named_in_seat_order(self):
        for name in ("verifier", "claude"):
            self._set_seat(name, seat_text(name, tests=[]))
        self.assertEqual(self.verdict()["reasons"], [
            "coverage functional_behavior lacks test evidence from seat claude",
            "coverage functional_behavior lacks test evidence from seat verifier"])

    def test_accepted_nonmaterial_gap_admits_a_seat_without_tests(self):
        self._set_seat("codex", seat_text("codex", tests=[]))
        self.report["coverage"]["checklist"]["functional_behavior"] = {
            "gap": {"material": False, "reason": "docs-only change"},
            "accepted_by": "owner"}
        result = self.verdict()
        self.assertEqual(result["verdict"], "APPROVE")
        self.assertIn("coverage functional_behavior has an accepted nonmaterial gap",
                      result["reasons"])

    def test_material_functional_behavior_gap_stays_incomplete(self):
        self._set_seat("codex", seat_text("codex", tests=[]))
        self.report["coverage"]["checklist"]["functional_behavior"] = {
            "gap": {"material": True, "reason": "no suite"}, "accepted_by": "owner"}
        self.assertEqual(self.verdict()["reasons"],
                         ["coverage functional_behavior has a material gap"])

    def test_light_seat_without_block_is_missing(self):
        self._light("diff --git a/README.md b/README.md\n+x\n")
        self._set_seat("verifier", "no block here\n", native=True)
        _, reasons = self._seat_reasons("verifier")
        self.assertEqual(reasons, ["seat verifier structured report is missing"])

    def test_lessons_verifier_without_tests_lacks_evidence(self):
        self._lessons(LESSONS_DIFF)
        self._set_seat("verifier", seat_text("verifier", tests=[]), native=True)
        self.assertEqual(self.verdict()["reasons"], [
            "coverage functional_behavior lacks test evidence from seat verifier"])

    def test_substituted_seat_needs_a_block(self):
        self._light("diff --git a/README.md b/README.md\n+x\n", runtimes=("claude", "claude"))
        attempt = self._write("codex.codex-attempt.json", json.dumps(QUOTA_ATTEMPT))
        self.report["seats"]["codex"]["codex_substitute"] = {"reason": "quota", "attempt": attempt}
        self.assertEqual(self.verdict()["verdict"], "APPROVE")
        self._set_seat("codex", "no block\n", native=True)
        _, reasons = self._seat_reasons("codex")
        self.assertEqual(reasons, ["seat codex structured report is missing"])

    def test_schema_describes_the_seat_report(self):
        shape = gate.schema()["seat_report"]
        self.assertEqual(shape["fence"], "co-review-seat")
        self.assertEqual(shape["keys"], ["seat", "verdict", "findings", "coverage", "tests"])
        self.assertIn("co-review-seat", gate.schema()["seat_artifact_must_show"])

    def test_schema_states_seat_artifact_rule(self):
        text = gate.schema()["seat_artifact_must_show"]
        self.assertIn(".json", text)
        self.assertIn("usage-limit", text)

    def test_valid_report_approves(self):
        result = self.verdict()
        self.assertEqual(result["verdict"], "APPROVE")
        self.assertTrue(result["approve_allowed"])

    def test_schema_lists_structure_finding_fields(self):
        fields = gate.schema()["finding_fields"]
        self.assertIn("structure", fields["category"])
        self.assertIn("what moves where", fields["proposed_layout"])

    def test_confirmed_advisory_structure_finding_approves(self):
        self.report["findings"] = [{
            "id": "s1", "severity": "advisory", "disposition": "confirmed",
            "scenario": "fault rows keep landing in one test file",
            "evidence": "four PRs append to the same file",
            "category": "structure",
            "proposed_layout": "move voltage rows to test_voltage_faults.py",
        }]
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_confirmed_major_structure_finding_with_impact_changes(self):
        self.report["findings"] = [{
            "id": "s1", "severity": "major", "disposition": "confirmed",
            "scenario": "a new test file is not matched by the suite selector",
            "evidence": "the selector lists files by name",
            "impact": "new tests silently drop out of the CI configuration",
            "category": "structure",
            "proposed_layout": "select by directory glob in the suite config",
        }]
        self.assertEqual(self.verdict()["verdict"], "CHANGES")

    def test_missing_failed_or_empty_seat_is_incomplete(self):
        for mutation in (
            lambda: self.report["seats"].pop("codex"),
            lambda: self.report["seats"]["codex"].update(status="failed"),
            lambda: (self.root / "codex.txt").write_text("  \n", encoding="utf-8"),
        ):
            with self.subTest(mutation=mutation):
                baseline = self._report()
                self.report = baseline
                mutation()
                self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_bad_seat_digest_and_schema_fail_closed(self):
        self.report["seats"]["claude"]["sha256"] = "0" * 64
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        self.report = self._report()
        self.report["schema_version"] = 2
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_every_identity_mismatch_is_incomplete(self):
        for key, changed in {
            "run_id": "other",
            "repository": "other/repo",
            "pr_number": 8,
            "head": SHA_B,
            "base": SHA_A,
            "base_ref": "release",
            "tree": SHA_B,
        }.items():
            with self.subTest(key=key):
                self.report = self._report()
                self.report[key] = changed
                self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_precondition_identity_and_pr_number_must_be_ready_for_a_pr(self):
        self.report["preconditions"]["head"] = SHA_B
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        self.report = self._report()
        self.report["pr_number"] = 0
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_dirty_tree_missing_coverage_and_unknown_severity_are_incomplete(self):
        self.report["reviewed_tree"] = SHA_B
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        self.report = self._report()
        self.report["coverage"]["architecture"].pop(AXES[0])
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        self.report = self._report()
        self.report["findings"] = [
            {
                "id": "f",
                "severity": "bad",
                "disposition": "refuted",
                "scenario": "x",
                "evidence": "y",
            }
        ]
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_material_findings_require_impact_evidence_shape(self):
        finding = {
            "id": "f",
            "severity": "major",
            "disposition": "confirmed",
            "scenario": "x",
            "evidence": "y",
        }
        self.report["findings"] = [finding]
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        finding["impact"] = "Users can bypass the required check."
        self.assertEqual(self.verdict()["verdict"], "CHANGES")
        finding.update(disposition="unresolved")
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        for impact in ("", "  "):
            with self.subTest(impact=repr(impact)):
                finding["impact"] = impact
                self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")
        finding.pop("impact")
        finding.update(severity="advisory", disposition="confirmed")
        self.assertEqual(self.verdict()["verdict"], "APPROVE")

    def test_prior_blocker_omission_and_material_gap_are_incomplete(self):
        self.report["prior_blockers"] = []
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_extra_still_open_prior_blocker_cannot_be_ignored(self):
        self.expected["known_blockers"] = []
        self.report["prior_blockers"] = [
            {
                "id": "extra",
                "disposition": "still-open",
                "evidence": "unrepaired required contract",
            }
        ]
        self.assertEqual(self.verdict()["verdict"], "CHANGES")
        self.report = self._report()
        self.report["coverage"]["checklist"][CHECKLIST[0]] = {
            "gap": {"material": True, "reason": "missing"},
            "accepted_by": "owner",
        }
        self.assertEqual(self.verdict()["verdict"], "INCOMPLETE")

    def test_named_nonmaterial_gap_remains_visible_without_blocking(self):
        self.report["coverage"]["checklist"][CHECKLIST[0]] = {
            "gap": {"material": False, "reason": "not applicable"},
            "accepted_by": "owner",
        }
        result = self.verdict()
        self.assertEqual(result["verdict"], "APPROVE")
        self.assertIn("accepted nonmaterial gap", result["reasons"][0])

    def test_cli_uses_report_relative_artifacts_and_expected_identity(self):
        report_path = self.root / "report.json"
        expected_path = self.root / "expected.json"
        report_path.write_text(json.dumps(self.report), encoding="utf-8")
        expected_path.write_text(json.dumps(self.expected), encoding="utf-8")
        result = subprocess.run(
            [
                sys.executable,
                str(SPEC),
                "evaluate",
                "--report",
                str(report_path),
                "--expected",
                str(expected_path),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        (self.root / "claude.txt").write_text("changed\n", encoding="utf-8")
        result = subprocess.run(
            [
                sys.executable,
                str(SPEC),
                "evaluate",
                "--report",
                str(report_path),
                "--expected",
                str(expected_path),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 1)
        self.expected["run_id"] = "stale"
        expected_path.write_text(json.dumps(self.expected), encoding="utf-8")
        result = subprocess.run(
            [
                sys.executable,
                str(SPEC),
                "evaluate",
                "--report",
                str(report_path),
                "--expected",
                str(expected_path),
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 1)

    def _cli_audit(self, home: Path):
        report_path = self.root / "report.json"
        expected_path = self.root / "expected.json"
        report_path.write_text(json.dumps(self.report), encoding="utf-8")
        expected_path.write_text(json.dumps(self.expected), encoding="utf-8")
        return subprocess.run(
            [sys.executable, str(SPEC), "audit-comment",
             "--report", str(report_path), "--expected", str(expected_path)],
            capture_output=True, text=True, check=False,
            env={**os.environ, "HOME": str(home)},
        )

    def test_audit_comment_renders_every_field_once(self):
        result = self._cli_audit(self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        body = result.stdout
        self.assertEqual(
            body.count(f"<!-- co-review-audit head={SHA_A} run=run-1 tier=full -->"), 1)
        self.assertTrue(body.startswith("<!-- co-review-audit"))
        for text in ("Co-review gate: APPROVE", "- Run: run-1", f"- Head: {SHA_A}",
                     "- Tier: full (4 seats)", "- CI: 1/1 checks passed"):
            self.assertIn(text, body)
        self.assertNotIn("Report:", body)
        self.assertNotIn("Substitute", body)

    def test_base_check_cli_exit_codes(self):
        repo = self.root / "base-check-repo"
        repo.mkdir()
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env.update(GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
                   GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid",
                   GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)

        def git(*args):
            return subprocess.run(["git", "-C", str(repo), *args], check=True, env=env,
                                  capture_output=True, text=True).stdout.strip()

        git("init", "-q", "-b", "main")
        (repo / "a.txt").write_text("a\n")
        git("add", "a.txt")
        git("commit", "-qm", "base")
        gated = git("rev-parse", "HEAD")
        git("checkout", "-q", "-b", "topic")
        (repo / "f.txt").write_text("f\n")
        git("add", "f.txt")
        git("commit", "-qm", "feature")
        head = git("rev-parse", "HEAD")
        expected = self.root / "base-check-expected.json"
        expected.write_text(json.dumps({"base": gated, "base_ref": "main",
                                        "tree": git("rev-parse", f"{head}^{{tree}}")}))
        command = [sys.executable, str(SPEC), "base-check", "--repo", str(repo),
                   "--expected", str(expected), "--head", head, "--live-base"]

        ok = subprocess.run([*command, gated], capture_output=True, text=True,
                            check=False, env=env)
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertTrue(json.loads(ok.stdout)["pass"])

        git("checkout", "-q", "main")
        (repo / "f.txt").write_text("clash\n")
        git("add", "f.txt")
        git("commit", "-qm", "clash")
        bad = subprocess.run([*command, git("rev-parse", "HEAD")], capture_output=True,
                             text=True, check=False, env=env)
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
        self.assertEqual([r["code"] for r in json.loads(bad.stdout)["reasons"]],
                         ["base-conflict"])

    def test_audit_comment_refuses_non_approval(self):
        self.report["findings"] = [{"id": "f1", "severity": "high", "disposition": "confirmed",
                                    "scenario": "s", "evidence": "e", "impact": "i"}]
        changes = self._cli_audit(self.root)
        self.assertEqual((changes.returncode, changes.stdout), (1, ""))
        self.report["findings"] = []
        self.report["run_id"] = "other"
        incomplete = self._cli_audit(self.root)
        self.assertEqual((incomplete.returncode, incomplete.stdout), (1, ""))

    def test_policy_requires_exact_one_anchor_pair(self):
        with self.assertRaises(ValueError):
            gate.extract_policy("no anchors", "POLICY")
        with self.assertRaises(ValueError):
            gate.extract_policy(
                "<!-- gate-policy:start -->\na\n<!-- gate-policy:end -->\n<!-- gate-policy:start -->\nb\n<!-- gate-policy:end -->",
                "POLICY",
            )

    def test_invalidate_removes_expected_identity(self):
        target = self.root / "invalidate-target.json"
        target.write_text("{}", encoding="utf-8")
        self.assertEqual(gate.main(["invalidate", "--expected", str(target)]), 0)
        self.assertFalse(target.exists())

    def test_invalidate_missing_expected_identity_succeeds(self):
        target = self.root / "absent.json"
        self.assertEqual(gate.main(["invalidate", "--expected", str(target)]), 0)
        self.assertFalse(target.exists())


class ClaudeOnlySeatSetTests(unittest.TestCase):
    """The work-repository seat set: three Claude seats, no Codex anywhere."""

    THREE = ("claude", "breaker", "verifier")

    def setUp(self):
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import test_tier_gate as fx
        self.fx = fx
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def runner_json(self, run, report, name, runtime="claude"):
        seat = report["seats"][name]
        text = (run / seat["artifact"]).read_text(encoding="utf-8")
        body = json.dumps({"runtime": runtime, "status": "success", "result": text, "errors": []})
        (run / f"{name}.runtime.json").write_text(body, encoding="utf-8")
        seat.update({"artifact": f"{name}.runtime.json",
                     "sha256": hashlib.sha256(body.encode()).hexdigest(), "runtime": "claude"})

    def build(self, label, seats=THREE, seat_set="claude_only", report_set=True):
        run = self.root / label
        report, expected = self.fx.write_run(run, f"r-{label}", SHA_A, "full", seats)
        for name in seats:
            self.runner_json(run, report, name)
        if seat_set is not None:
            expected["seat_set"] = seat_set
            if report_set:
                report["seat_set"] = seat_set
        return run, report, expected

    def test_claude_only_full_with_three_claude_seats_approves(self):
        run, report, expected = self.build("ok")
        self.assertEqual(gate.evaluate(report, expected, run)["verdict"], "APPROVE")

    def test_report_without_seat_set_does_not_match_a_claude_only_identity(self):
        run, report, expected = self.build("nokey", report_set=False)
        result = gate.evaluate(report, expected, run)
        self.assertIn("identity mismatch: seat_set", result["reasons"])

    def test_runner_json_runtime_codex_is_refused(self):
        run, report, expected = self.build("codexjson")
        self.runner_json(run, report, "breaker", runtime="codex")
        self.assertNotEqual(gate.evaluate(report, expected, run)["verdict"], "APPROVE")

    def test_codex_seat_under_claude_only_is_refused(self):
        run, report, expected = self.build("codexseat", seats=("claude", "codex", "breaker", "verifier"))
        self.assertNotEqual(gate.evaluate(report, expected, run)["verdict"], "APPROVE")

    def test_codex_substitute_under_claude_only_is_refused(self):
        run, report, expected = self.build("subst")
        report["seats"]["breaker"]["codex_substitute"] = {
            "reason": "quota", "artifact": "x.json", "sha256": "0" * 64}
        self.assertNotEqual(gate.evaluate(report, expected, run)["verdict"], "APPROVE")

    def test_owner_override_under_claude_only_is_refused(self):
        run, report, expected = self.build("override")
        expected["owner_override"] = {"decision": "0" * 12, "seats": {}}
        self.assertNotEqual(gate.evaluate(report, expected, run)["verdict"], "APPROVE")

    def test_unknown_seat_set_is_incomplete(self):
        run, report, expected = self.build("bogus", seat_set="bogus")
        result = gate.evaluate(report, expected, run)
        self.assertEqual(result["verdict"], "INCOMPLETE")
        self.assertIn("seat_set is invalid", result["reasons"])

    def test_audit_names_the_seat_set_and_each_seat_runtime(self):
        run, report, expected = self.build("audit")
        (run / "report.json").write_text(json.dumps(report), encoding="utf-8")
        lines = gate.audit_comment(report, expected, run / "report.json").splitlines()
        self.assertIn("- Tier: full (3 seats)", lines)
        self.assertIn("- Seat set: claude_only", lines)
        self.assertIn("- Seats: claude claude/unknown, breaker claude/unknown, verifier claude/unknown", lines)
        run = self.root / "std"
        report, expected = self.fx.write_run(run, "r-std", SHA_A, "full", gate.FULL_SEATS, runtime="known")
        report["seat_set"] = expected["seat_set"] = "standard"
        (run / "report.json").write_text(json.dumps(report), encoding="utf-8")
        std = gate.audit_comment(report, expected, run / "report.json").splitlines()
        self.assertIn("- Tier: full (4 seats)", std)
        self.assertIn("- Seat set: standard", std)

    def test_standard_and_legacy_four_seat_reports_still_approve(self):
        for label, seat_set in (("legacy", None), ("standard", "standard")):
            run = self.root / label
            report, expected = self.fx.write_run(
                run, f"r-{label}", SHA_A, "full", gate.FULL_SEATS, runtime="known")
            if seat_set:
                report["seat_set"] = expected["seat_set"] = seat_set
            self.assertEqual(gate.evaluate(report, expected, run)["verdict"], "APPROVE", label)

    def test_schema_lists_the_claude_only_table_and_keeps_standard_seats(self):
        shape = gate.schema()
        self.assertEqual(shape["claude_only_seats"], {
            "full": ["claude", "breaker", "verifier"], "light": ["verifier"], "small": ["verifier"],
            "delta": ["claude", "verifier"], "lessons": ["verifier"]})
        self.assertEqual(shape["full_seats"], ["claude", "codex", "breaker", "verifier"])

    def test_seat_set_cli_classifies_work_personal_worktree_and_non_git_paths(self):
        home = self.root / "home"
        env = {k: v for k, v in os.environ.items()
               if k not in ("CLAUDE_PERSONAL_ONLY", "CLAUDE_CONFIG_DIR", "CLAUDE_WORK_TREE",
                            "CLAUDE_WORK_CONFIG_DIR", "WORKFLOW_PERSONAL_ACCOUNT")}
        env.update({"HOME": str(home), "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
                    "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"})
        for rel in ("Git/work/w", "Git/personal/p", "elsewhere"):
            (home / rel).mkdir(parents=True)
        for rel in ("Git/work/w", "Git/personal/p"):
            for args in (["init", "-q"], ["commit", "-q", "--allow-empty", "-m", "seed"]):
                subprocess.run(["git", "-C", str(home / rel), *args], check=True, env=env)
        subprocess.run(["git", "-C", str(home / "Git/personal/p"), "worktree", "add", "-q",
                        str(home / "elsewhere/pw")], check=True, env=env)
        subprocess.run(["git", "-C", str(home / "Git/work/w"), "worktree", "add", "-q",
                        str(home / "elsewhere/ww")], check=True, env=env)
        (home / "nogit").mkdir()
        for rel, want in (("Git/work/w", "claude_only"), ("Git/personal/p", "standard"),
                          ("elsewhere/pw", "standard"), ("elsewhere/ww", "claude_only"),
                          ("nogit", "claude_only"), ("missing", "claude_only")):
            result = subprocess.run([sys.executable, str(SPEC), "seat-set", "--repo", str(home / rel)],
                                    capture_output=True, text=True, env=env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["seat_set"], want, rel)

    def test_seat_set_fails_safe_when_the_classifier_raises(self):
        repo = self.root / "repo"
        repo.mkdir()
        subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)

        class Broken:
            @staticmethod
            def repository_context(path):
                return {}

            @staticmethod
            def account_scope(path, runtime):
                raise ValueError("ambiguous owner")

        original = gate._load_workflow_context
        gate._load_workflow_context = lambda: Broken
        try:
            result = gate.seat_set_for(str(repo))
        finally:
            gate._load_workflow_context = original
        self.assertEqual(result["seat_set"], "claude_only")
        self.assertIn("ambiguous owner", result["reason"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
