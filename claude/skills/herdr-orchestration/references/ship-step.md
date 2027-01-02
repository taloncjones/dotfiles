# Task-local readiness and ship step (moved from SKILL.md section 6)

Moved from SKILL.md section 6: the readiness checks, the ship step, ship dispatch and the settle after `reviewed`.

## Task-local readiness

A task with `light_accept` is ready when `status: reviewed` AND `python3 "$CORE" confirm-light --repo-slug <slug> --task-id <task_id> --head-sha <sha>` exits 0. Otherwise:

A task has a completed task-local review only when `status: reviewed` AND
`python3 "$CORE" confirm-review --repo-slug <slug> --task-id <task_id> --workspace <review_ws> --head-sha <sha>`
exits 0 (`<sha>` is live HEAD via `git rev-parse HEAD`). That verb reads
`tasks/<task_id>.review.json` and passes only when ALL hold: `outcome ==
"approved"`; `blocking_count` is 0;
for a native record, `findings_ref` resolves to a readable, non-blank
regular file under the state root whose SHA-256 equals `findings_sha256`;
the record's `workspace_id` equals the
dispatched review workspace (provenance); and the task record's dispatched
`review_head_sha`, the review record's `reviewed_head_sha`, and live HEAD all
equal `<sha>`. So an approved-with-blocking verdict, a foreign worker's record,
or a branch advance after dispatch (even one where the reviewer logged the new
live SHA) never clears the task-local gate. Rely on the verb, never re-derive
the check by hand.

This outcome is task readiness only. It is not PR approval, does not authorize
publication or merge, and does not replace the final co-review for a finished
PR. Product verification remains scoped to the task's requirements; it does not
create an automatic advisory-fix or full-review loop.

Surface: "`<task_id>` review-change clean @ `<sha>`. Task-local review is
complete; final co-review is still required before PR merge." `changes-requested`
is not task-local readiness.

## Ship step

**Ship step.** Every check-in line with `action=ship` (section 4) runs this
step for that task, so a wake-driven check-in reaches the merge without a
human prompt. The action stops once the director parks the task: it writes
`ship_parked_head: <review_head_sha>` (every other field carried) whenever
it asks the owner, surfaces a stop, or waits on the owner. A new reviewed
head un-parks it.

Run `python3 "$CORE" merge-authority --repo-slug <slug> --repo-path <task worktree>`:
`director` means a personal repository, `human` (or a failed call) a work
repository. Resolve `ship` from `config.json` (`references/state-layout.md`).
When `ship` or its `merge` is absent, `merge` is `"auto"` if `account-scope`
reports `personal_repository` true, else `"human"`. `merge: "auto"` takes
effect only where `merge-authority` prints `director`; everywhere else the
director asks once before merging. Take `<owner/repo>` from
`git -C <worktree> remote get-url origin`; `gh` takes no `-C`, so pass
`--repo <owner/repo>`. When `ship.push` or `ship.pr` is false, report the
branch as reviewed, park the task, and run none of the steps below.
Otherwise, after `confirm-review` passes (`confirm-light` for a task with
`light_accept`):

1. Push: `git -C <worktree> push -u origin <branch>:<branch>` (explicit
   refspec, never a bare push). It is a no-op when the worker's early push
   (`ship.early`) already sent this head.
2. When `pr_number` is already on the task record (or
   `gh pr list --repo <owner/repo> --head <branch>` returns one), skip create
   and keep that number. When the task record has no `pr_number` and the PR
   found is a draft, it is the worker's early draft: write the PR body as
   below, replace its title and body with
   `gh pr edit <n> --repo <owner/repo> --title <plain-language outcome> --body-file <file>`,
   run `gh pr ready <n> --repo <owner/repo>`, then record `pr_number`.
   Otherwise write the PR body with Write to
   `<account_payload>/herdr-orch/<slug>/artifacts/<task_id>/pr-body.md`
   (outside every git work tree), following the `/pr` conventions
   (description, test plan, Jira link), then open a non-draft PR:
   `gh pr create --repo <owner/repo> --base <default> --head <branch> --title <plain-language outcome> --body-file <file>`
   (`<default>` is `default_base` without `origin/`). Write the full task
   record with `write-task`, adding `pr_number`.
3. Gate: ship dispatch below. A ship worker runs `co-review` and hands back
   `ship.json`.
4. Merge: section 6a, in both kinds of repository.

The director runs every `gh` read and non-post write itself (`pr view`,
`pr checks`, `pr ready`, `pr create`, `workflow run`, `run watch`,
`run view`, `run download`). It never hands a `gh` command to the owner.
When the gh shim, a hook, or the permission classifier refuses one, it says
which one refused and what it tried, once, and continues with everything
else.

On a `reviewed` task with a `stale` APPROVE handoff, read
`references/ship-carry-forward.md` before any ship dispatch decision.

**Ship dispatch.** Decide from one `merge-ready` run (section 6a step 1
shows the call; before a PR exists, pass `{}` in both the `--pr-json` and
`--repo-json` files); its `handoff_state` is `none`, `stale` (the handoff's head
is not the live head) or `current`. The ship agent's herdr name is the
`agent` field of the `workers[]` row whose `launch_id` equals
`ship_launch_id` (32 characters, `ship_agent_name` in `herdr_dispatch.py`;
the launch id itself is longer and does not resolve). It is live only when
`herdr agent get <that agent>` finds it in state `working`; `idle`, `done`
or not found (including a launch that never started) is not live, because
agents stay present after their work ends. A ship agent waiting on its own
background shell reads `working` through the dotfiles herdr rule, so it stays
live. Before any dispatch, and
whenever `handoff_state` is not `none`, close a pinned ship agent that is
present but not live, as for review panes: send `esc`, then `/exit` to
that agent name, then close that exact pane if it
remains. Dispatch a fresh ship launch, in
either kind of repository, only when the pinned agent is not live and (a)
`handoff_state` is `none`, (b) `handoff_state` is `stale`, or (c)
`handoff_state` is `current`, the handoff report has `class` `delta` or `small`, and
its verdict is not `APPROVE` (rule (c) passes `--tier full`);
every such relaunch brief carries `herdr-ship-brief: tier=full`: `dispatch-gate`
forces it for a stopped run and whenever the handoff of the row `ship_launch_id`
pins, on this head or an earlier one, has a verdict other than `APPROVE`, whatever `--tier` says. Never on a `current` non-APPROVE handoff
(section 6a step 0 owns it), except rule (c). Dispatch with
`python3 "$DISPATCH" dispatch-gate ... --phase ship --focus-file <file> [--tier full|delta --prior-handoff <ship.json>] [--owner-override <decision-id>] [--infra-rerun|--owner-approved]`
(`references/auto-actions.md`). Read `references/ship-carry-forward.md` (section "Ship dispatch details") for the tier briefs and relaunch limits before dispatching.
`--owner-override <decision-id>` rules: `references/dispatch-adapter.md`.
Every ship brief is the text `dispatch-gate` renders from the `brief:ship`
block of `references/brief-template.md`; never hand-write a ship brief or
copy one from another task.

The gate's base is the live tip from `git ls-remote` (not the lagging `baseRefOid`; co-review Freeze), and
`ship.json` `base_sha` copies the expected identity's `base`, so a fresh
gate gates the current PR base. A head behind that base is gated on its
merge result and needs no merge. On a `prepare` conflict the ship worker
records INCOMPLETE and the director's repair flow resolves it; no worker
merges the base into the branch. A base that moves cleanly after the gate needs no
re-gate: `merge-ready` re-checks it with `base-check`.

Decide from the pin alone: a ship row the pin does not name has no
authority and is never adopted. A ship launch is never reprompted;
further gate work is a fresh launch. Every
ship brief carries the exact line `herdr-ship-brief: stop-after-gate` and
its launch directory, and no merge authority. Launch it in a
`pane split` or gate-only workspace.
Once `ship.json` is written, section 6a settles the idle ship agent
(`handoff-recorded`); else close it by hand.

A ship worker's `## Lessons` section in `STATE_ROOT/<slug>/tasks/<task_id>.ship.md`
is not harvested at check-in; `/post-merge` step 1 reads it.

After `status: reviewed` is written, run
`python3 "$DISPATCH" settle --repo-slug <slug> --session <id> --fence <fence> --task-id <task> --workspace-id <ws> --cwd <worktree> --launch-id <implement launch>`:
the implementer exits and the root pane stays. `exit_requested` makes that
launch final: further work needs a fresh launch, never a reprompt.

A repair launch on a task whose workspace `close-idle` closed runs `reopen` first,
then `render-brief` and `launch` with the workspace and pane it prints
(`references/idle-workspaces.md`); `dispatch-gate` reopens by itself.
