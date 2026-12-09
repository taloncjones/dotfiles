# Review dispatch details (SKILL.md section 5)

## Known stray stops (section 5)

Known stray stops: `co-review` and other helper sessions the reviewer spawns
inherit `HERDR_ENV` and `HERDR_WORKSPACE_ID` and appear with auto-derived
agent names. Headless children started through the shared bounded runner
carry `HERDR_BOUNDED_CHILD=1` and no pane identity; the stop gate allows
them before reading any state. Helpers in their own panes are released by
pane (`HERDR_PANE_ID` missing or different from the dispatched `pane_id`,
or, when a newer native row of another role follows the index role's row,
from that newest row's pane) and get no `emit-review` instruction. A
helper started interactively inside the reviewer's own pane keeps that
pane's identity, stays gated, and could emit: the reviewer must not spawn
one there. `run_headless`-launched one-shot workers (legacy mech, think)
are a separate case: they keep the inherited pane identity and are never
indexed by the stop gate regardless -- a legacy mech worker's own
`emit-done` call needs that inherited identity to be accepted as the
designated agent. Never read a helper's idle state as review completion,
and never accept a verdict from a pane other than the dispatched one (the
record's `emitter_pane_id` is the audit field; `emit-review` itself exits 3
for a foreign or missing pane).
A headless `--permission-mode plan` child is not write enforcement: it still
runs allowlisted Bash (for example `python3`) when a hook or prompt tells it
to, so only the bounded-child marker and the pane-bound emit guard keep a
helper from publishing.

## A worktree open during review (section 5 step 1)

(Should a `worktree open` ever be needed here despite the above,
it carries the same MANDATORY explicit `--cwd <repo_root>` and post-open
repo-anchor verification as section 2 step 5 -- the submodule-adjacency guard
applies to every `worktree create`/`open`, no exceptions.)

## Sized review deadline (section 5 step 2)

The active coordinator reads the review's `sized review deadline` from
`review-deadlines`: `deadline_secs` is the floor (900 s) plus the pinned
contract's summed `timeout_secs` plus 20 s per changed file, capped at the
ceiling (3600 s), and is the ceiling whenever an input cannot be read;
`hard_secs` adds a 600 s grace. Both are measured from this native row's
`started_ns`, keyed by `launch_id`, and recomputed on every call, so a
coordinator restart needs no extra state field. `config.json`
`review.deadline_floor_secs` / `review.deadline_ceiling_secs` override
the floor and ceiling.

## Review brief and emit-review rules (section 5 step 5)

current diff, intended behavior, and affected callers. It reports blockers,
advisories, and coverage gaps after safe reproductions where useful. It may
consult relevant reference skills as permitted by `review-change`; it
never applies fixes, launches another reviewer, posts externally, or runs
final co-review. `review-change` is herdr-agnostic; the herdr-specific
`emit-review` call lives in this brief. Render the brief (section 2 step 7)
with `--phase review`; the focus file names the intended behavior and what
to check.

`<findings_path>` is
`<account_payload>/herdr-orch/<slug>/artifacts/<task_id>/review-<launch_id>/findings.md`
(the same `<slug>` directory that holds `tasks/<task_id>.json`; a
review-specific launch directory that never collides with the plan-artifact
helper's); the rendered brief carries it. The reviewer creates the directory,
writes its report to a temporary name in that directory and renames it onto
`findings.md` (so a partial write is never the named file), and passes
exactly that path as `--findings-ref`. Content: blocking findings,
advisories, coverage gaps, reproduction evidence, or an explicit "no
findings" statement naming what was inspected. The report opens with a
three-line header (`Verdict: approved|changes-requested`, `Blocking: <n>`,
`Advisories: none` or titles joined by `; `); inside herdr an unbound
`emit-review` refuses a report whose header is missing or disagrees with
`--outcome` and `--blocking-count`. `emit-review` refuses a
`--findings-ref` that is not an absolute path under the orchestration state
root to a readable, non-blank regular file, refuses to emit without one
inside herdr, and pins the file's SHA-256 as `findings_sha256`. A findings
file inside the task worktree is refused by the verb. Then
`python3 "$CORE" emit-review --repo-slug <slug> --task-id <task_id> --workspace <ws_id> --agent rev-<...> --reviewed-head-sha <sha> --outcome approved|changes-requested --blocking-count <n> --findings-ref <path> --launch-id <launch_id> --runtime <runtime> --pane-id <pane_id> --source-head-sha <launch_source_head>`
(`<n>` = count of actual blocking findings; incomplete or missing review
evidence emits `changes-requested` with `<n>` possibly zero and never emits
`approved`), then the review agent goes idle and hands back --
it does NOT run `/handoff`; `emit-review` is its only signal.
In the review phase the review agent and director never push or open PRs.
The verdict lands in
`tasks/<task_id>.review.json`, separate from the impl `.done.json`.

## Review deadline bound (section 5 step 6)

before reading a verdict. Resolve the latest `phase: review` native row and
require its task, workspace, launch, agent, pane, source HEAD, and
`review_head_sha` to match the dispatched attempt. Read its line from
`review-deadlines` (the check-in also prints `review-overdue` for it).
Before any interrupt, re-read `tasks/<task_id>.review.json`: an exact
accepted review record for this attempt means read that verdict below and
do not interrupt.

- `running`: nothing to do.
- `overdue` with the recorded agent `working`: tell the user the review is
  past its sized deadline and re-arm the timer; do not interrupt.
- `overdue` with the recorded agent idle or absent, or `expired`: interrupt
  only that agent: `herdr agent send-keys <recorded-agent> esc`, then
  `herdr agent prompt <recorded-agent> /exit --wait --timeout 10000`. Wait
  at most 10 seconds for that named agent; if it remains live, re-check the
  tuple and run `herdr pane close <recorded-pane>`. Never use
  `release-agent` as an interrupt and never close the workspace. Herd's
  interactive start timeout bounds startup, not a running agent turn;
  exact-pane close is the controller's available interruption. Confirm the
  agent settled (the recorded agent and pane are gone). If you cannot,
  report the detached-process risk, leave the task `review-dispatched`,
  and do not relaunch, reset, or surface readiness until reconciliation;
  the next check-in repeats `review-overdue`. Once settled, re-read the
  review record (a verdict that landed during the interrupt wins: an
  exact record for the stopped row is read as its verdict below and the
  row is not retired). Only with no exact record, use `$CORE write-task`
  to carry the full task record forward with `status: changes-requested`
  and the stopped row's `launch_id` appended to
  `retired_review_launch_ids` (a retired launch's verdict never
  correlates, whatever lands later), report `review incomplete: sized
review deadline, <launch_id>`, and never fabricate a review record,
  blocker count, or approval. A late sidecar cannot change that
  non-approved status.
- After that write, re-dispatch without asking:
  `dispatch-gate ... --phase review --infra-rerun` (no director-side reset;
  the gate resets the stale verdict and counts the re-run). Record a note (`--source director`)
  from the result's `infra_rerun` field. When it refuses with
  `infrastructure re-run budget spent`, ask once per
  `references/auto-actions.md`. A review `changes-requested` verdict whose
  latest review row is not retired is not a deadline stop and keeps its
  handling.

## Stale review verdicts

SKILL.md section 4 points here.
 A review state
(`review-dispatched`, `reviewed`, or `changes-requested`) is honored only
while its recorded `review_head_sha` equals current HEAD. If HEAD has advanced
past it -- the branch moved during or after review, at any moment including
just before a merge -- the verdict is stale. Recover it in three steps:
(a) if a review agent for this task is still running, **stop it** using its
recorded agent and pane identity (send `esc` to the named `rev-<...>` agent,
then send `/exit`; close that exact review pane if it remains live; do
**not** `herdr workspace close`, which would tear down the shared task worktree),
since the review is now moot -- do this on every stale reset, whether it lands on
`completed` or `in-progress`, because a reset to `in-progress` will not
re-dispatch and so cannot rely on section 5's dispatch preflight to stop it;
(b) reset the task to `completed` (or `in-progress` if the new HEAD is not a
confirmed-complete revision); (c) clear `review_head_sha` to `null` and reset
`merge_check` to `null` (a stale review invalidates any recorded merge
check). Clearing the marker is what lets `should-dispatch-review` re-fire for
the new HEAD (it
compares `review_head_sha` against live HEAD, so a leftover value equal to HEAD
would wrongly suppress the re-dispatch). This recovers every "branch advanced"
case from whichever review state the task was in, so no review state is ever
permanently stranded -- the next check-in corrects it.

## Light dev tier

A repo with `.claude/herdr-dev-flow.json` at the task's merge base has two
development tiers, chosen from the changed paths (owner decision
`51b181b912cf`). The light tier is the default and has no task review. The
full tier (any path on the file's `full_paths`, any co-review gate or CI
path, or `dev_tier: "full"` on the task) keeps the PRD, the task review and
the re-review after a repair. Both tiers keep the full-suite run before the
worker's commit, CI and the final co-review gate.

- Decision: at each completion `checkin` reports `accept-light` when
  `dev-tier` returns `light` for the live HEAD, else `dispatch-review`. The
  verb recomputes the tier inside its transaction against the commit OIDs it
  captured, so a later commit or dirty tree cannot ship on it.
- Acceptance: `accept-light` writes `status: reviewed`,
  `review_head_sha: <head>` and a `light_accept` marker; no review record
  exists. `ship_pending`, `dispatch-gate --phase ship` and `merge-ready` read
  no review record and run unchanged; the ship gate adds a `confirm-light`
  check and refuses with `light acceptance does not hold`.
- Promotion: a light task whose diff reaches a full-tier path exits
  `accept-light` with status `promoted` and gets a task review (and a
  re-review after a repair), without a plan phase.
- Repair: a ship gate `CHANGES` writes `changes-requested`; the repair moves
  HEAD, `stale-review-reset` clears the pin and drops `light_accept`, and the
  next completion re-enters the tier choice. A light repair goes straight
  back to `accept-light`; a full repair gets a fresh task review.
- Full-suite step: `render-brief` fills `<full-suite-step>` in the implement
  and repair close block from the file's `full_suite` at the merge base (run
  it before each commit, emit `completed` only when it exits 0); an absent
  file renders nothing and an invalid file refuses the brief.
- Revoke: to put an accepted task on the full tier, write it `completed`
  with `review_head_sha` null and `dev_tier: "full"` in one `write-task`.

## Verify-contract exits

Moved from SKILL.md section 4, contract gate.

Exit 2 (invalid schema/path or corrupt task record) or 4 (hash mismatch) is an integrity halt: surface it and stop advancing this task; never dispatch review, never re-pin to clear it. Exit 3 (contract file missing) tries one recovery first: in the parent directory of the task's frozen spec (`plan_artifacts` entry with `kind: spec`), find the `contract-*.json` whose sha256 equals `contract_sha256`; exactly one match -> copy it byte-for-byte to `<worktree>/<contract_path>` (an ignored path outside the orchestrator edit guard's guarded set), re-read the sha, and re-run this gate once; no `plan_artifacts` (mech task) or no match -> the same integrity halt. Exit 5 fires only on a valid record lacking pin fields -- the grandfather path (task predates contracts): warn `[WARNING] no contract pinned (pre-contract task)` and treat this gate as passed.
