# Review dispatch (moved from SKILL.md section 5)

Moved from SKILL.md section 5: the review dispatch body. The step 3 Deadline timer paragraph stays in SKILL.md and runs at every preflight.

## Review dispatch

The review runs **in the task's own worktree**, not a separate workspace. git
allows only one worktree per branch, so a second workspace on the branch is
impossible (`herdr worktree open` just re-attaches to the impl workspace).
Independence comes from a **fresh review agent** with clean context, distinct
from the implementation session. It runs the bounded single-seat
`review-change` skill and never edits its subject.

Write the focus file (intended behavior, what to check, affected callers;
`references/kickoff.md`), then run one command:
`python3 "$DISPATCH" dispatch-gate --repo-slug <slug> --repo-path <repo> --runtime <claude|codex> --session <id> --fence <fence> --task-id <task_id> --phase review --focus-file <file>`.
It refuses (exit 2) unless `should-dispatch-review` passes at live HEAD and
the worktree is clean and ahead of base. It then runs the adapter's `sweep`
for this workspace, which exits stale reviewers, ship workers whose handoff
is recorded, and superseded implement and repair workers (exit 3 while a
reviewer stays live; never `herdr workspace close`). It renders the reviewer
brief, splits a fresh pane off the implement pane, resolves
`route --step implementation-review` and launches it read-only, and only then writes
`review-dispatched`, `review_head_sha` and the index role `review`, so a
failed launch leaves nothing to reset. Exit 3 names the step left
(`references/dispatch-adapter.md`). Never rebuild these steps by hand.

Helper sessions a reviewer spawns, and which of them may emit: read
`references/review-dispatch-details.md` before trusting any review-pane state.

**Dev tiers.** `.claude/herdr-dev-flow.json` lists the full-tier paths; a repo
without it is all full tier. When the check-in reports `accept-light` instead
of `dispatch-review`, run the `python3 "$DISPATCH" accept-light` line `next`
prints: it records `reviewed` with `light_accept` and no task review (exit 3
`promoted`: a task review is due). A repair re-enters the choice at its next
completion. An iterate task reports `owner-feedback` in place of either action
until the owner approves (`references/iterate-mode.md`). Details: `references/review-dispatch-details.md` ("Light dev tier").

1. Do not resume the implementer while review is pending. A `worktree open`
   here: `references/review-dispatch-details.md`.
2. A `--provisional` route stays unknown evidence: block any result whose
   `ready` field remains false. The sized review deadline formula:
   `references/review-dispatch-details.md`.
3. Run the verb's `follow_up` lines: the deadline timer below and, for a
   Jira task, step 4.


4. **Jira writeback** (kind == `"jira"` only): on successful dispatch,
   transition the ticket to In Review -- see section 10.
5. Prompt the review agent to run **`review-change`** over the pinned base,
   current diff, intended behavior, and affected callers. Brief it with the
   Reviewer brief variant (`references/brief-template.md`); the findings path
   and `emit-review` rules are in `references/review-dispatch-details.md`.

6. At every coordinator check-in while `review-dispatched`, enforce the bound
   before reading a verdict. Follow `references/review-dispatch-details.md`
   (Review deadline bound); a `running` deadline needs nothing.

   `write-task` also retires on its own: whenever a write changes a
   non-null `review_head_sha` (a stale-verdict reset, an orphaned-pin reset,
   or a re-pin), it appends the prior record's latest review launch to
   `retired_review_launch_ids`. The list is append-only; carry it forward or
   omit it, never shorten it. `write-task` does not refuse a pin change
   while a review is live: it cannot see liveness, every reset above needs
   the change, and the change itself retires the old launch.

   Otherwise read the reviewer's completion record.

   Then resolve its `findings_ref`, READ the file, and compare its SHA-256
   with the record's `findings_sha256` (the same rule `confirm-review` applies
   to every native record). A missing, empty, relative, out-of-root,
   symlinked, unreadable, or digest-mismatched findings file is an integrity
   halt, not a verdict: surface the record path, the findings path, and the
   failing reason; do not set `reviewed`, do not set `changes-requested`, do
   not re-dispatch; leave the task in `review-dispatched` for the human.
   Recovery is a human decision: reset per the stale-verdict rule (status
   `completed`, `review_head_sha` null) so a fresh review dispatches at the
   same head, or restore the file byte-for-byte from the reviewer's pane if
   it still exists. The verdict is honoured only after the file has been read
   and its blocking list reconciled with `blocking_count`. Read the findings
   header (its first three lines) and the `## Lessons` section; read the body
   only for changes-requested.
   Once the digest matches, run the Lesson harvest (section 4) on the
   findings file before the verdict or stale-reset `write-task`; on an
   integrity halt, skip the Lesson harvest.

   First confirm it covers the
   dispatched revision: the reviewer's `reviewed_head_sha` must
   equal both the dispatched `review_head_sha` and current HEAD. If any
   disagree (the branch advanced, or the reviewer logged the wrong SHA), the
   verdict is stale -- do **not** record it; apply the section-4 stale-verdict
   rule (reset to `completed`/`in-progress` and clear `review_head_sha`) so a
   fresh review dispatches. Only when all three SHAs agree:
   - `changes-requested` or blocking findings -> `status: changes-requested`,
     event `changes-requested`, and surface the findings or incomplete evidence
     for deliberate development repair (`references/auto-actions.md`); render the repair brief (section 2
     step 7) with `--phase repair --findings <the review record's findings_ref
     or the ship handoff's report_path>`. Run a scoped `review-change` only when
     the repair needs fresh evidence; structural repairs return to design. An
     exhausted final `co-review --fix` budget never resets or re-enters its gate
     here. Record the stop in the task/handoff and return control to the user.
     Diagnosis, a new head, a resumed session or this development branch of the
     workflow cannot renew the allowance; require new explicit user direction
     after the stop before another cycle.
   - only `approved` with no blocking findings and complete evidence ->
     `status: reviewed`, event `reviewed`. Advisories remain visible and do not
     create an automatic fix queue.

On `action=confirm-review`, the `python3 "$DISPATCH" accept-review` line
`next` prints runs this approved branch, the Lesson harvest and both
settles; exit 2 is a refusal, exit 3 a step or settle to re-run.

When a Claude review record arrives and `checkin` shows the task `dirty=yes`,
tell the human before any phase advance; acceptance itself is unchanged
(`reviewed_head_sha`, stale-verdict rule).
