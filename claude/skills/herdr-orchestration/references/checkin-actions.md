# Check-in actions (moved from SKILL.md section 4)

Moved from SKILL.md section 4: the per-action procedure for `relaunch-dead-worker`, `settle`, `stale-review-reset`, `carry-review` and `stopped-process`. Read the block a `next:` line names.

## relaunch-dead-worker

`relaunch-dead-worker` means the current plan or implement worker's agent is
missing from a well-formed herdr agent list, its launch has no done record,
and its row saw no launch, reprompt or event for 10 minutes; a reprompt cannot
reach it, so `next` asks the owner. On "relaunch": (1) re-run the check-in; go on only while
it reports this action for the same launch. (2) Run `herdr pane read` on
the named pane; a live agent there means herdr's list missed it: report it,
do not relaunch. (3) Pane at a shell: `render-brief --phase plan` or
`implement` (a `changes-requested` task renders `--phase repair` with the same
`--focus-file` and `--findings`), then `launch` into the same pane
(repair: `--phase implement`; `references/kickoff.md` step 7). (4) Pane gone: `herdr pane split`, launch into the
pane it prints; never reuse a pane no worker row names. Workspace
gone: recreate it as kickoff does, or ask the owner to stop. (5) After
`launch`, read `tasks/<task_id>.done.json`; if it names the dead launch, the
old worker's `emit-done` landed late and the new row superseded it: report it
and stop the new worker (best effort).
On "stop", `write-task` the status the owner names (`failed` or `abandoned`), and name any pushed task branch and open
draft PR (`ship.early`) in the report; both stay until the owner removes them.

## settle details

After an expired launch token (24 h), `settle` still proves the
occupant when the row is `launched`, last on its pane, and the pane runs the
runtime process the launch recorded (same pid and start time); a token naming
another launch, or a row launched before this check, stays `occupant-unverified`.
`settle` keeps its root pane (the first row's) and last pane, except in a
gate-only workspace (every row `ship`): there it closes the workspace
(`herdr workspace close`, never `--group`) once `workspace get` shows the
worktree (`workspace-closed`, else `kept-workspace-unverified`). It closes any other pane once every row that
used it is settled and releases it: a review or ship row on any settled
reason, a plan, implement or repair row only when it is superseded, failed at
launch, ship-reported, or its task is terminal. It also keeps a pane open
(`pane: kept-occupied`) while a non-shell process still has the foreground
or process-info fails or comes back empty, even once its own agent is gone.
After `/exit` is confirmed delivered (`agent_prompted`, `agent_prompt_stalled`
or `timeout`) and the agent is still live, settle reads the pane and sends
agent-bound keys only when Claude Code's background-work exit menu is
actually showing. When `/exit` returns `agent_not_running` (the agent left
the pane during the wait) or `agent_not_found`, settle skips the menu read.
Either way settle polls `herdr agent get <agent>` and reports `exited` once
herdr returns `agent_not_found` or reports the agent in another pane; the
row's agent is never judged by `agent list`. Before closing, settle waits
for the pane's foreground to return to its shell. Each wait takes about 10
seconds, or about 20 when herdr is slow.

After settle closes a pane, finds it already gone (`pane: absent`), or exits
the agent of a kept pane that is now agent-free with an idle shell, it stops
that pane's leftover processes: every live process whose readable
environment holds the pane's `HERDR_PANE_ID`, plus their descendants,
receives SIGCONT and SIGTERM, then SIGKILL after 2 seconds. Selection fails
safe: a process is signalled only when settle can prove it is the pane's.
Settle skips a process whose environment is unreadable or empty (macOS hides
the environment of many native binaries), and a process that detached from
the pane shell's session whose session leader is still a live process
(started with `setsid`, or a daemon): shared helpers that serve other panes
usually detach, so they survive. A process whose session leader has exited
or is a zombie (a Bash-tool command re-parented to pid 1) counts as the
pane's and is stopped. Before each signal
settle rechecks the pid's start time and skips a reused pid. A survivor is
judged by pid and start time, so one that execs or retitles still gets
SIGKILL. A kept pane is cleaned only by the call that exited its agent, and
only for processes that started before that call began. Settle never touches
the pane shell's own tree, `herdr` processes, other panes, or the caller's
own pane. The row result gains `stopped`, `still_running` and `skipped`
(lists of `pid` and `command`; `skipped` adds a `reason`) and
`leftover_scan` (`failed` or `own-pane`) only when they are non-empty.

## stale-review-reset

`stale-review-reset` also fires for a `completed` task pinned at HEAD: a
review dispatch interrupted after `dispatch-gate` reserved the pin but before
`review-dispatched` landed (a launch not accepted, or an accepted launch
whose status write was lost). The remedy is the same
stale-verdict reset: `write-task` the full record with `review_head_sha:
null` and the status unchanged. That write retires the latest review
launch (`retired_review_launch_ids`), and the next check-in reports
`dispatch-review`; run section 5's `dispatch-gate` again.

## carry-review

**`carry-review`.** A `reviewed` task whose HEAD moved, with an approval that
still verifies at its pin, reports `carry-review` ahead of
`stale-review-reset`. Run it without asking, as a long background run; the
command, exit codes and artifacts are in
`references/ship-carry-forward.md` (Task review carry). A ship gate CHANGES
verdict at the pin blocks the carry: `carry-review` exits 4 and the check-in
reports `stale-review-reset` instead.

## stopped-process

`stopped-process <task> pane=<pane> pid=<pid> started=<epoch> age=<n>m cmd=<name>`
means a process under the worker's runtime has been in state `T` (stopped).
`age` is the process age, an upper bound on the stop time: `ps` has no stop
time. No worker resumes a stopped child by itself.

1. Run `herdr pane read` on the pane to see whether the worker waits on the
   process. If it no longer waits, leave it; `settle` stops a closed pane's
   leftovers.
2. Before every signal, in order: (a) run a fresh check-in; it must print a
   `stopped-process` line with the same task, `pid` and `started` value (the
   pair names one process incarnation; a reused pid shows another `started`);
   (b) run `refresh-owner`; it must succeed (`owner: stale-fence` means a
   takeover: do not signal); (c) send the signal as the next command. Never
   signal a pid no fresh line names.
3. Resume: after step 2, `kill -CONT <pid>`. This is the only signal the
   director sends on its own. It is idempotent: repeat it after the next
   fresh check-in if unsure it ran.
4. Stop: when the pid shows again at a later check-in, or the pane shows the
   worker cannot proceed, ask the owner whether to stop the process, naming
   the task, `pid`, `started` and `cmd`. The go covers that incarnation only.
   After the go, run step 2 for that task, `pid` and `started`, then
   `kill -KILL <pid>`. Any mismatch voids the go; ask again for a new one.
5. `process-scan: failed` means `ps` failed and nothing was scanned. Re-run
   the check-in once; report to the owner if it repeats.
