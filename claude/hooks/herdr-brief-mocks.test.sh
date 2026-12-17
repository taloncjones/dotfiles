#!/bin/sh
# Contract suite for approved mocks in worker briefs: `review.py artifact
# --kind mock` freezes a mock, and render-brief hands each frozen mock to
# implement, repair and review briefs. No herdr, no network.
set -e
unset WORKFLOW_PERSONAL_ACCOUNT HERDR_PERSONAL CLAUDE_PERSONAL_ONLY
unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR CODEX_HOME XDG_STATE_HOME
unset HERDR_ENV HERDR_WORKSPACE_ID HERDR_PANE_ID HERDR_TAB_ID HERDR_ACCOUNT_ID
TMPDIR=$(python3 -c 'import os,tempfile; print(os.path.realpath(tempfile.gettempdir()))'); export TMPDIR

python3 - <<'PY'
import hashlib, json, os, subprocess, tempfile

CORE = os.path.abspath("claude/hooks/herdr_orch_core.py")
REVIEW = os.path.abspath("claude/skills/co-review/scripts/review.py")
tmp = os.path.realpath(tempfile.mkdtemp())
home = os.path.join(tmp, "home")
repo = os.path.join(home, "Git", "personal", "project")
os.environ.update(HOME=home, HERDR_COORDINATION_ROOT=os.path.join(tmp, "coord"),
                  GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                  GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
                  GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid")
os.environ.pop("CLAUDE_CONFIG_DIR", None)

def git(*args):
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True).stdout.strip()

os.makedirs(repo)
git("init", "-q", "-b", "main")
open(os.path.join(repo, "a.txt"), "w").write("a\n")
git("add", "a.txt"); git("commit", "-q", "-m", "a")
base = git("rev-parse", "HEAD")
git("remote", "add", "origin", "https://github.com/acme/widget.git")
git("checkout", "-q", "-b", "talon/td-mock-x/mocks")
os.makedirs(os.path.join(repo, ".todos", "pending"))
open(os.path.join(repo, ".todos", "pending", "td-mock-x.md"), "w").write(
    "---\ntitle: Mock fixture\n---\n\n## Problem\n\nFIXTURE-TODO-BODY\n")

# 1. artifact --kind mock freezes a PNG and an HTML file and returns the sha256.
mock_dir = os.path.join(repo, "docs", "superpowers", "mocks")
os.makedirs(mock_dir)
png_bytes = b"\x89PNG\r\n\x1a\nFIXTURE-PNG"
html_bytes = b"<html><body>FIXTURE-HTML</body></html>\n"
open(os.path.join(mock_dir, "screen.png"), "wb").write(png_bytes)
open(os.path.join(mock_dir, "screen.html"), "wb").write(html_bytes)
frozen = []
for name, content in (("screen.png", png_bytes), ("screen.html", html_bytes)):
    p = subprocess.run(["python3", REVIEW, "artifact", "--repo", repo, "--kind", "mock",
                        "--path", "docs/superpowers/mocks/" + name, "--task-id", "td-mock-x",
                        "--runtime", "claude"], capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    ref = json.loads(p.stdout)
    assert ref["kind"] == "mock" and ref["sha256"] == hashlib.sha256(content).hexdigest(), ref
    assert os.path.basename(ref["path"]).endswith(os.path.splitext(name)[1]), ref
    assert open(ref["path"], "rb").read() == content
    frozen.append({"kind": ref["kind"], "path": ref["path"], "sha256": ref["sha256"]})
bad = os.path.join(mock_dir, "notes.txt")
open(bad, "w").write("x\n")
p = subprocess.run(["python3", REVIEW, "artifact", "--repo", repo, "--kind", "mock",
                    "--path", "docs/superpowers/mocks/notes.txt", "--task-id", "td-mock-x",
                    "--runtime", "claude"], capture_output=True, text=True)
assert p.returncode != 0, "a .txt file must not freeze as a mock"

# 1b. --kind spec matches its suffix exactly: .MD is refused.
open(os.path.join(mock_dir, "PRD.MD"), "w").write("# prd\n")
p = subprocess.run(["python3", REVIEW, "artifact", "--repo", repo, "--kind", "spec",
                    "--path", "docs/superpowers/mocks/PRD.MD", "--task-id", "td-mock-x",
                    "--runtime", "claude"], capture_output=True, text=True)
assert p.returncode != 0, "an .MD file must not freeze as a spec"

# 2. render-brief: a task with mocks names each mock in implement, repair and review briefs.
import importlib.util
spec = importlib.util.spec_from_file_location("core", CORE)
c = importlib.util.module_from_spec(spec); spec.loader.exec_module(c)
slug = c._context_slug(c.repository_context(repo))
rd = os.path.join(home, ".claude", "herdr-orch", slug)
os.makedirs(os.path.join(rd, "tasks"), exist_ok=True)
findings = os.path.join(rd, "artifacts", "td-mock-x", "review-L1", "findings.md")
os.makedirs(os.path.dirname(findings), exist_ok=True)
open(findings, "w").write("Verdict: changes-requested\nBlocking: 1\nAdvisories: none\n\nFIXTURE-FINDING\n")
focus = os.path.join(tmp, "focus.md"); open(focus, "w").write("FIXTURE-FOCUS\n")
record = {"v": 1, "task_id": "td-mock-x", "repo_slug": slug, "kind": "todo", "todo_id": "td-mock-x",
          "title": "Mock fixture", "branch": "talon/td-mock-x/mocks", "worktree": repo,
          "workspace_id": "w9", "base_ref": "origin/main", "base_sha": base, "status": "reviewed",
          "contract_path": "claude/contracts/td-mock-x-contract.json", "contract_sha256": "0" * 64,
          "plan_artifacts": frozen, "workers": []}
task_file = os.path.join(rd, "tasks", "td-mock-x.json")

def render(*extra):
    p = subprocess.run(["python3", CORE, "render-brief", "--repo-slug", slug, "--repo-path", repo,
                        "--runtime", "claude", "--task-id", "td-mock-x", *extra],
                       capture_output=True, text=True)
    assert p.returncode == 0, (extra, p.stderr)
    return open(json.loads(p.stdout)["brief_path"]).read()

open(task_file, "w").write(json.dumps(record))
for extra in (("--phase", "implement"),
              ("--phase", "repair", "--focus-file", focus, "--findings", findings)):
    brief = render(*extra)
    assert "## Approved mocks" in brief, extra
    for ref in frozen:
        assert ref["path"] in brief, (extra, ref["path"])
    flat = " ".join(brief.split())
    assert "Open every file before building" in flat and "needs_design" in flat, extra
review = render("--phase", "review", "--focus-file", focus)
assert "## Approved mocks" in review and "check the build against" in " ".join(review.split())
for ref in frozen:
    assert ref["path"] in review

# 3. A task without mocks renders no mock section.
open(task_file, "w").write(json.dumps({**record, "plan_artifacts": []}))
for extra in (("--phase", "implement"),
              ("--phase", "repair", "--focus-file", focus, "--findings", findings),
              ("--phase", "review", "--focus-file", focus)):
    assert "Approved mocks" not in render(*extra), extra
# 4. A lead brief names each mock too.
open(task_file, "w").write(json.dumps(record))
lead = render("--phase", "lead", "--focus-file", focus)
assert "## Approved mocks" in lead, "lead brief lacks the mock block"
for ref in frozen:
    assert ref["path"] in lead, ref["path"]

# 4b. A mock that is not a frozen copy with a matching digest refuses the render.
def render_refused(mock):
    open(task_file, "w").write(json.dumps({**record, "plan_artifacts": [mock]}))
    p = subprocess.run(["python3", CORE, "render-brief", "--repo-slug", slug, "--repo-path", repo,
                        "--runtime", "claude", "--task-id", "td-mock-x", "--phase", "implement"],
                       capture_output=True, text=True)
    assert p.returncode != 0, mock
    assert mock["path"] in p.stderr, p.stderr
good = frozen[0]
render_refused({"kind": "mock", "path": "/nonexistent/not-frozen.txt", "sha256": "0" * 64})
src = os.path.join(mock_dir, "screen.png")
render_refused({"kind": "mock", "path": src, "sha256": hashlib.sha256(png_bytes).hexdigest()})
render_refused({**good, "sha256": "f" * 64})
txt = os.path.join(os.path.dirname(good["path"]), "mock-notes.txt")
open(txt, "w").write("x\n")
render_refused({"kind": "mock", "path": txt, "sha256": hashlib.sha256(b"x\n").hexdigest()})

# 5. A plan brief gains the freeze-and-list block only when the focus file names mock paths.
plain_focus = os.path.join(tmp, "plain-focus.md"); open(plain_focus, "w").write("FIXTURE-FOCUS\n")
mock_focus = os.path.join(tmp, "mock-focus.md")
open(mock_focus, "w").write("FIXTURE-FOCUS\nApproved mock: docs/superpowers/mocks/screen.png\n")
open(task_file, "w").write(json.dumps({**record, "plan_artifacts": []}))
plain_plan = render("--phase", "plan", "--artifact-class", "advisory", "--focus-file", plain_focus)
assert "Approved mocks" not in plain_plan
mock_plan = render("--phase", "plan", "--artifact-class", "advisory", "--focus-file", mock_focus)
flat = " ".join(mock_plan.split())
assert "## Approved mocks" in mock_plan and "--kind mock" in flat and "beside the PRD" in flat, flat

print("herdr-brief-mocks: ok")
PY
