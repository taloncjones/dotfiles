# Director merge (moved from SKILL.md section 6a)

Moved from SKILL.md section 6a: merge authority, the recovery pass, the gate settle and merge steps 0-7.

## Director merge

A personal repository is a checkout whose path or canonical owner is under
`~/Git/personal`. Where `merge-authority` prints `director`, the user's
standing authorization (2026-09-22, reaffirmed 2026-09-29) is the merge go
and the steps below run without asking. In a work repository the director
asks once with `AskUserQuestion`, with the options `Merge #<n> at <head>
(Recommended)` and `Hold`. It runs the same steps when the answer is merge.
That answer covers that head only, and a moved head asks again.

**Recovery first, before the stale-verdict rule, in every repository.** List
tasks with the section 4 check-in call plus `--all`:
`python3 "$CORE" checkin --repo-slug <slug> --session <id> --fence <fence> --all`
(without `--all` it skips `merged`). Only the writes, the sweeps and teardown below are
director-only; surfacing runs everywhere.

1. A task `reviewed` whose PR is `MERGED` with `headRefOid` equal to
   `review_head_sha`: here, `write-task` `merged` with `merge_check`
   `"merged_by": "observed"`, run the adapter's `sweep` for the task
   workspace, and run teardown (step 7). In a `human`
   repository only surface it. A PR merged at another head is surfaced,
   not recorded.
2. A task `merged` whose worktree still appears in `git worktree list` and
   whose record has no `teardown_blocked`: run the adapter's `sweep` for the task
   workspace, then rerun teardown.

**Merge, for a task `reviewed` whose `merge-ready` run reports
`handoff_state: "current"`.** "Surface" means: report it in every
check-in report while it holds, with no mutating retry.

**Settle the gate** (CHANGES: after step 0's write; INCOMPLETE: after step 0):
`settle --workspace-id <ship_ws> --launch-id <ship_launch_id>`, flags as
section 4; `<ship_ws>` is the ship row's `workspace_id`; report non-`settled`.

0. A handoff whose report `class` is `delta` or `small` is not handled here:
   section 6 rule (c) dispatches a full gate. Current handoff verdict
   `CHANGES`: `write-task` `changes-requested` (carrying every field; name the
   gate report in the note) and follow the changes-requested repair path; the
   repair moves HEAD and the handoff turns `stale`. A `CHANGES` repair needs no ask unless the task's
   `auto_repairs` is 2 or more; then ask (`next` prints the ask line). An
   infrastructure-lost `INCOMPLETE` re-runs without asking; an `INCOMPLETE`
   from red CI is repaired like `CHANGES`; any other `INCOMPLETE`: surface
   it; a human re-gate request writes `ship_launch_id: null`. Rules:
   `references/auto-actions.md`.
1. `APPROVE`: write `gh pr view <n> --json number,state,isDraft,mergeable,headRefOid,baseRefName,baseRefOid,statusCheckRollup`
   and `gh repo view --json nameWithOwner,defaultBranchRef` to the
   scratchpad, then
   `python3 "$CORE" merge-ready --repo-slug <slug> --repo-path <task worktree> --task-id <id> --pr-json <pr.json> --repo-json <repo.json>`.
   Exit 0 is the only ready. On exit 1 leave the task `reviewed` and act on
   the reason codes: `base-unreadable`, `ci` pending and `not-mergeable`
   with `mergeable=UNKNOWN` wait for the next check-in; `base-conflict` and
   every other code is surfaced. Any other exit or unparsable
   output is not ready.
2. Audit comment, exactly as ship step 5 with the handoff's `report_path`
   and `expected_path`: dedupe on `co-review-audit head=<head>`; a failure
   is reported, not a stop.
2a. `settle --workspace-id <ship_ws> --launch-id <ship_launch_id>`.
3. `gh pr merge <n> --squash --match-head-commit <head_sha>`. On a refusal,
   `write-task` the record with
   `merge_check: {"base_main_sha": <merge-ready base_sha>, "branch_head_sha": <head_sha>, "result": "fail", "reason": "<gh error text>", "ts": "..."}`
   and surface it. `merge-ready` reports `merge-refused` while that entry
   matches the live head and base, so the merge is not resent; a human
   clears it by writing `merge_check: null`, and a head or base move makes
   it stale.
4. `gh pr view <n> --json state,mergeCommit`; continue only on `MERGED`.
5. `write-task` the full record (carry `contract_path`, `contract_sha256`,
   `ship_launch_id`) with `status: merged` and
   `merge_check: {"base_main_sha": <merge-ready base_sha>, "branch_head_sha": <head_sha>, "result": "pass", "ts": "...", "gate_report": <report_path>, "merge_commit_sha": <mergeCommit oid>, "merged_by": "director"}`.
6. Run the adapter's `sweep` for the task workspace, then close the task's
   todo (todos skill). The sweep keeps the root pane and any pane a live
   process holds.
7. Teardown. First sync the main checkout, even if teardown later stops:
   `python3 "$CORE" sync-main --repo-slug <slug> --repo-path <repo path> --branch <defaultBranchRef name>`.
   Report a `reason` other than `synced` or `up-to-date`. On `update_ai: true`,
   tell the owner to run `update --ai` for `update_ai_paths`; never run it.
   Then run `/post-merge` for the PR in its director mode. Before it
   deletes anything, `git -C <worktree> rev-parse HEAD` must equal the
   merged PR's `headRefOid` (or be an ancestor of `origin/<default>`); a
   later, unpublished commit stops it with `teardown_blocked: "head-moved"`
   and the branch is kept. A dirty worktree stops it the same way:
   `write-task` `teardown_blocked: "<reason>"` (carrying every field) and
   surface it; a human finishes `/post-merge`. Lessons distillation stays a
   human step. Director-mode teardown ends with `archive-task` for the
   task; for a merged task it closes the task's emptied herdr workspace
   itself before archiving, so no hand close is needed. A refusal is reported as `archive deferred` and the task stays in
   place for the backfill.
