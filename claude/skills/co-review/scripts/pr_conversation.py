"""Capture a PR conversation as frozen data and render the reply draft from a report."""
from __future__ import annotations

import importlib.util
import json
import re
import subprocess
from pathlib import Path

SCHEMA_VERSION = 1
CLAIMS = ("fixed", "disputed", "deferred", "unanswered")
RESPONSE_KEYS = ("id", "claim", "source", "code_matches", "answer")
ID_RE = re.compile(r"[A-Za-z0-9._-]+")
_SUFFIX_RE = re.compile(r" \((?:new this round|still open)\)$")
_BLOCKER_RE = re.compile(r"^([A-Za-z0-9._-]+): (.+)$")
_MATERIAL = {"critical", "high", "major"}
_THREADS_QUERY = (
    "query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name)"
    "{pullRequest(number:$number){reviewThreads(first:100){pageInfo{hasNextPage} "
    "nodes{id isResolved isOutdated comments(first:50){pageInfo{hasNextPage} "
    "nodes{databaseId author{login} body createdAt commit{oid}}}}}}}}"
)
_STATUS_TEXT = {
    ("fixed", True): "fixed, verified",
    ("fixed", False): "fixed claimed, not verified in code",
    ("deferred", True): "deferred",
    ("deferred", False): "deferred",
    ("disputed", True): "disputed, code supports it",
    ("disputed", False): "disputed, code does not support it",
    ("unanswered", None): "no reply found",
}


def _ready_gate():
    path = Path(__file__).with_name("pr_ready_gate.py")
    spec = importlib.util.spec_from_file_location("co_review_pr_ready_gate", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def gh_json(args: list[str], cwd: str) -> object:
    """Run gh in cwd and parse its JSON output; ValueError on any failure."""
    proc = subprocess.run(["gh", *args], cwd=cwd, capture_output=True, text=True,
                          timeout=120, check=False, stdin=subprocess.DEVNULL)
    if proc.returncode != 0:
        raise ValueError(f"gh {args[0]} exited {proc.returncode}: {proc.stderr.strip()[-200:]}")
    return json.loads(proc.stdout)


def _pages(payload: object) -> list[dict]:
    """Flatten a `gh api --paginate --slurp` array of pages into its records."""
    if not isinstance(payload, list):
        raise ValueError("gh page list is not an array")
    records = []
    for page in payload:
        records.extend(page if isinstance(page, list) else [page])
    return records


def _login(user: object) -> str:
    return user["login"] if isinstance(user, dict) and user.get("login") else "ghost"


def normalize(pr: dict, comments: list, reviews: list, threads: list) -> list[dict]:
    """One item per source record; a missing required field raises KeyError."""
    items = [{
        "id": "pr-body", "kind": "pr_body", "author": _login(pr["user"]),
        "created_at": pr["created_at"], "updated_at": pr["updated_at"],
        "body": pr["body"] or "", "head": None,
    }]
    for comment in comments:
        items.append({
            "id": f"issuecomment-{comment['id']}", "kind": "issue_comment",
            "author": _login(comment["user"]), "created_at": comment["created_at"],
            "updated_at": comment["updated_at"], "body": comment["body"] or "", "head": None,
        })
    for review in reviews:
        if not review.get("submitted_at"):
            continue  # a pending review has no place in time
        items.append({
            "id": f"pullrequestreview-{review['id']}", "kind": "review",
            "author": _login(review["user"]), "created_at": review["submitted_at"],
            "body": review["body"] or "", "head": review["commit_id"],
        })
    for thread in threads:
        thread_comments = [{
            "id": f"discussion_r{c['databaseId']}", "author": _login(c["author"]),
            "created_at": c["createdAt"], "body": c["body"] or "",
            "head": (c["commit"] or {}).get("oid"),
        } for c in thread["comments"]["nodes"]]
        first = thread_comments[0]
        items.append({
            "id": f"thread-{thread['id']}", "kind": "thread", "author": first["author"],
            "created_at": first["created_at"], "body": first["body"], "head": first["head"],
            "resolved": thread["isResolved"], "outdated": thread["isOutdated"],
            "comments": thread_comments,
        })
    return items


def _blockers(body: str) -> list[dict]:
    """`<id>: <title>` lines after the verdict line, up to the first blank line."""
    lines = body.splitlines()
    start = next((i for i, line in enumerate(lines) if line.startswith("<!-- co-review:")), None)
    if start is None:
        return []
    found, after_verdict = [], False
    for line in lines[start + 1:]:
        if not line.strip():
            if after_verdict:
                break
            continue
        if not after_verdict:
            after_verdict = True
            continue
        match = _BLOCKER_RE.match(line.rstrip())
        if match and match.group(1) != "Structure":
            found.append({"id": match.group(1), "title": _SUFFIX_RE.sub("", match.group(2))})
    return found


def prior_round(items: list[dict], viewer: str) -> tuple[dict | None, str | None]:
    """(prior round record, reason): the viewer's newest co-review marker, no fallback."""
    ready = _ready_gate()
    entries = [
        {"author": item["author"], "body": item["body"], "created_at": item["created_at"],
         "id": int(item["id"].rsplit("-", 1)[1]), "item": item["id"]}
        for item in items if item["kind"] in ("issue_comment", "review")
    ]
    try:
        found = ready.select_marker_entry(entries, {viewer}, require_findings=False)
    except ready.GateInputError:
        return None, "prior co-review marker is malformed; kept every item"
    if found is None:
        return None, None
    entry, marker = found
    return {"item": entry["item"], "created_at": entry["created_at"],
            "marker_head": marker["sha"], "blockers": _blockers(entry["body"])}, None


def filter_since(items: list[dict], cutoff: str) -> list[dict]:
    """Keep the PR body and every item touched at or after the cutoff instant."""
    ready = _ready_gate()
    start = ready._parse_instant(cutoff)

    def late(value: object) -> bool:
        instant = ready._parse_instant(value)
        return instant is not None and instant >= start

    kept = []
    for item in items:
        if item["kind"] == "pr_body":
            keep = True
        elif item["kind"] == "thread":
            keep = any(late(c["created_at"]) for c in item["comments"])
        else:
            keep = late(item["created_at"]) or late(item.get("updated_at"))
        if keep:
            kept.append(item)
    return kept


def serialize(artifact: dict) -> bytes:
    """Deterministic bytes with no backtick, so a prompt fence cannot be closed."""
    text = json.dumps(artifact, sort_keys=True, ensure_ascii=True, indent=1)
    return (text.replace("`", "\\u0060") + "\n").encode("ascii")


def capture(repository: str, number: int, head: str, cwd: str, runner=gh_json) -> dict:
    """The conversation artifact. A gh failure yields status unavailable, never a raise."""
    artifact = {
        "schema_version": SCHEMA_VERSION, "status": "captured", "repository": repository,
        "pr_number": number, "head": head, "live_head": None, "pr_author": None,
        "viewer": None, "prior_round": None, "truncated": False, "reasons": [], "items": [],
    }
    owner, name = repository.split("/")
    try:
        viewer = runner(["api", "user"], cwd)["login"]
        pr = runner(["api", f"repos/{repository}/pulls/{number}"], cwd)
        comments = _pages(runner(
            ["api", "--paginate", "--slurp", f"repos/{repository}/issues/{number}/comments"], cwd))
        reviews = _pages(runner(
            ["api", "--paginate", "--slurp", f"repos/{repository}/pulls/{number}/reviews"], cwd))
        graph = runner(["api", "graphql", "-f", f"query={_THREADS_QUERY}", "-f", f"owner={owner}",
                        "-f", f"name={name}", "-F", f"number={number}"], cwd)
        connection = graph["data"]["repository"]["pullRequest"]["reviewThreads"]
        threads = connection["nodes"]
        items = normalize(pr, comments, reviews, threads)
        live_head = pr["head"]["sha"]
        pr_author = _login(pr["user"])
    except (ValueError, KeyError, TypeError, AttributeError, OSError, subprocess.TimeoutExpired) as error:
        artifact["status"] = "unavailable"
        artifact["reasons"].append(f"gh capture failed: {str(error)[:200]}")
        return artifact
    artifact.update(viewer=viewer, live_head=live_head, pr_author=pr_author)
    if live_head != head:
        artifact["reasons"].append(f"PR head {live_head} moved from the gated head")
    if connection["pageInfo"]["hasNextPage"] or any(
            t["comments"]["pageInfo"]["hasNextPage"] for t in threads):
        artifact["truncated"] = True
        artifact["reasons"].append("review threads exceed the page limit; some are missing")
    record, reason = prior_round(items, viewer)
    if reason:
        artifact["reasons"].append(reason)
    if record is not None:
        artifact["prior_round"] = record
        items = filter_since(items, record["created_at"])
    artifact["items"] = sorted(items, key=lambda item: (item["created_at"], item["id"]))
    return artifact


def source_ids(artifact: dict) -> set[str]:
    """Every id a response `source` may cite: items and thread comments."""
    ids = set()
    for item in artifact.get("items", []):
        ids.add(item["id"])
        ids.update(c["id"] for c in item.get("comments", []))
    return ids


def prior_blocker_ids(artifact: dict | None) -> list[str]:
    record = (artifact or {}).get("prior_round")
    return [b["id"] for b in record["blockers"]] if record else []


def _line(text: object) -> str:
    return " ".join(str(text).replace("@", "").split())[:300]


def _checked_id(value: object) -> str:
    if not isinstance(value, str) or not ID_RE.fullmatch(value):
        raise ValueError(f"id {value!r} is not safe to render")
    return value


def render_draft(report: dict, expected: dict, verdict: str, conversation: dict | None) -> str:
    """The marker body below the marker line, from an already evaluated report."""
    union = list(dict.fromkeys(
        [*expected.get("known_blockers", []), *prior_blocker_ids(conversation)]))
    record = (conversation or {}).get("prior_round")
    titles = {b["id"]: b["title"] for b in record["blockers"]} if record else {}
    findings = [f for f in report.get("findings", [])
                if f["severity"] in _MATERIAL and f["disposition"] == "confirmed"]
    blockers = {_checked_id(f["id"]): f["scenario"].splitlines()[0][:100] for f in findings}
    for item in report.get("prior_blockers", []):
        if item["disposition"] == "still-open":
            blockers.setdefault(_checked_id(item["id"]), titles.get(item["id"], item["id"]))
    lines = [f"Co-review verdict: {verdict}"]
    for blocker_id, title in blockers.items():
        mark = ""
        if union:
            mark = " (still open)" if blocker_id in union else " (new this round)"
        lines.append(_line(f"{blocker_id}: {title}{mark}"))
    for finding in report.get("findings", []):
        if (finding.get("category") == "structure" and finding["disposition"] == "confirmed"
                and finding.get("proposed_layout")):
            lines.append(_line(f"Structure: {_checked_id(finding['id'])}: {finding['proposed_layout']}"))
            break
    if union and conversation is not None and conversation["status"] == "captured":
        by_id = {r["id"]: r for r in report.get("responses", [])}
        lines.append("")
        lines.append("Replies since the last review:")
        for blocker_id in union:
            reply = by_id[_checked_id(blocker_id)]
            status = _STATUS_TEXT[(reply["claim"], reply["code_matches"])]
            lines.append(_line(f"- {blocker_id} ({status}): {reply['answer']}"))
    if conversation is None:
        lines.append("PR conversation not weighed: PR conversation was not captured")
    elif conversation["status"] == "unavailable":
        lines.append(_line(
            "PR conversation not weighed: " + "; ".join(conversation["reasons"])))
    return "\n".join(lines) + "\n"
