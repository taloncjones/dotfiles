# Iterate mode

Procedure for a task the owner marked `iterate`. While the field is `"on"`, a
confirmed implement completion reports `owner-feedback` instead of
`dispatch-review` or `accept-light`. The owner tests each round, the director
relays feedback to the same worker, and the owner's approval turns the mode off.
Merge authority and the ship gate do not change. The state field is in
`references/state-layout.md`.

## Turn the mode on

- `kick off <item> iterate` writes `"iterate": "on"` in the kickoff record. It
  combines with `direct`; a raw item still plans first. With `as mech` it is
  refused in one line: a mech runner is not a reprompt target.
- It works the same in a repository without `.claude/herdr-dev-flow.json`.
- Mid-task, on the owner's word: one full-record `write-task` with
  `"iterate": "on"`, then `note-decision --source owner`.
- The write is refused while a review pin exists or the newest `workers` row is
  a review or ship row. On `review-dispatched`, tell the owner the mode starts
  after the verdict. On `reviewed` or `changes-requested`, start the next
  implement attempt first (a repair launch, or a fresh implement launch carrying
  the owner's request), then write `"on"` with `status: completed` and
  `review_head_sha: null` (the stale-verdict reset shape) when a pin remains.
- Every iterate write omits `workers`, so dispatch history and its `reprompts`
  entries are inherited, never rewritten.
- An implement launch on an iterate task gets one focus-file line: "Iterate
  mode: the owner tests each round. Before emit-done, end your turn with a
  Try-it note: what changed this round and how to run or see it."

## Feedback round

The round id is the done record's `launch_id` and `ts`. An answer applies once,
to the round it was asked about.

1. On `owner-feedback`, read the worker's last message (`herdr pane read`) and
   `git diff --stat <base_sha>..HEAD`. Post a skim of at most five lines: head,
   what changed this round, how to run or see it, and the round id.
2. Ask with `AskUserQuestion`: "Approve: run the review" and "Still testing".
   The owner types feedback as the free-text answer (prose in Codex; a queued
   ask in away mode).
3. Before acting on an answer, re-run the check-in and read `done.json`. It
   applies only while the check-in still reports `owner-feedback`, the done
   record's `launch_id` and `ts` equal the round id the owner answered, and the
   worker's agent is idle or done. Otherwise the answer is stale: drop it
   (`drop-ask --reason stale` for a queued ask) and ask at the current round.
4. Put the feedback verbatim in a prompt file under the scratchpad with one
   closing line: apply it, commit, end with a Try-it note, and run the same
   `emit-done` command again. Rebuild it from the owner's answer in the
   director memory store if lost.
5. Send it with the adapter `reprompt` verb (`--phase implement`, the latest
   implement launch id). The status stays `completed`; the check-in reports
   `none` until the worker emits the next round.

When `reprompt` refuses:

- Agent busy: wait for the next check-in.
- A prior entry is `starting` or `uncertain`: never resend that turn. Read the
  pane. If the worker took the feedback, wait for its done record. If it is
  idle without it, the entry blocks every later reprompt of the row
  (`references/task-leads.md`, Recovery): ask the owner, end the prior worker,
  and send the feedback by a fresh implement launch.
- Agent verified absent (`herdr pane read` shows no agent in the pane, and
  `herdr agent get` reports `agent_not_found`): `render-brief --phase implement
  --focus-file <feedback file>`, then `launch` as `references/checkin-actions.md`
  (relaunch-dead-worker) steps 3-5 describe. Its step 5 late-record check
  compares the done record's `ts` with the new launch, since a record naming the
  old launch is expected from the previous round. Never launch while `herdr
  agent get` still finds the old agent.

A feedback round is not watched for stalls. When the owner asks about a round,
read the pane.

## Approval

1. Record approval only under the stale-answer rule above: the check-in still
   reports `owner-feedback` for the round id the owner approved, and the agent
   is idle or done.
2. Write the full record with `"iterate": "off"`, omitting `workers`. Then
   `note-decision --source owner` naming the head.
3. The next check-in reports `dispatch-review` (full tier) or `accept-light`
   (light tier) at the live head. Continue with `references/review-dispatch.md`.

"Still testing" changes nothing.
