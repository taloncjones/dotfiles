# Reconciliation and completion correlation (moved from SKILL.md section 4)

Moved from SKILL.md section 4: the full status reconciliation and the completion correlation facts. The full-record carry sentence for every `write-task` stays in SKILL.md.

## Full reconciliation

`python3 "$CORE" status --repo-slug <slug>` folds the per-workspace event logs into
per-task status. Reconcile that against a live `herdr agent list` /
`herdr workspace list` poll for each task's current worker:

| Live worker state                 | Action                                                                                                                                     |
| --------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `working`                         | report in-progress                                                                                                                         |
| `blocked`                         | status `blocked`; recommend focusing the workspace                                                                                         |
| `idle`/`done`                     | run the completion correlation (below); set `completed`/`paused`/`failed` accordingly -- **never** report success from `idle`/`done` alone |
| `unknown`                         | report unknown; do not advance status                                                                                                      |
| absent (agent+worktree both gone) | `abandoned`, if never completed                                                                                                            |

A legacy Claude `run-mech` worker is tracked by its spend ledger, not the agent
poll: read `references/legacy-wrappers.md` (section 4 blocks).

## Completion correlation

**Completion is director-confirmed, never inferred from `done`.**
Correlate these independent facts, all keyed to the same `task_id`/
`workspace_id`:

1. Resolve live HEAD in the task's worktree: `git rev-parse HEAD`.
2. Live git ancestry: that HEAD is ahead of the task record's `base_sha`
   (the director checks this itself -- it is not part of `$CORE`).
3. `python3 "$CORE" confirm-completion --repo-slug <slug> --task-id <task_id> --workspace <impl_ws> --head-sha <sha>`
   (exit 0/1) -- correlates `tasks/<task_id>.done.json` (`outcome: completed`,
   matching `head_sha`/`base_sha`, and `workspace_id` == the dispatched impl
   workspace) against the task record and the live HEAD passed in. The
   `--workspace` provenance check rejects a record from a foreign or older
   worker. Never re-derive this correlation by hand.
4. Live `herdr agent` state consistent with a finished worker.
5. **Phase gate:** the correlated `done.json`'s `phase` is `implement` (the
   final phase). A `phase: plan` record is a plan milestone -- run section 2a
   phase advancement, never `completed`/review. `confirm-completion` also enforces the implementation phase. Use
   `confirm-plan` for planning, matching the current attempt.
6. **Contract gate:** the task worktree is clean (`git status --porcelain`
   empty), `python3 "$CORE" verify-contract --repo-slug <slug> --task-id
<task_id> --worktree <path>` exits 0, and `git rev-parse HEAD` afterwards
   still equals the correlated HEAD (an advance during the run discards the
   result; re-correlate next check-in). On exit 1 the task stays
   `in-progress`: surface the failing command output and recommend
   resuming/re-briefing the implement worker, or Contract re-pin (`references/auto-actions.md`) -- never dispatch review. Exit 2
   (invalid schema/path or corrupt task record) or 4 (hash mismatch) is an
   integrity halt: surface it and stop advancing this task; never dispatch
   review, never re-pin to clear it. Exits 3 (contract file missing) and 5
   (no pin fields): read `references/review-dispatch-details.md` ("Verify-contract
   exits"). This gate augments facts 1-5; it
   never replaces them.

An unmatched, stale, or missing `done.json`, a HEAD that disagrees, or a
`confirm-completion` exit 1, is never completion.
