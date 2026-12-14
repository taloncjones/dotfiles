# Roll over to a new pane (SKILL.md section 1a)

Directors compact in place unless the human asks for a rollover or the repo's
`config.json` sets `rollover_pct` (opt-in, no default; see `state-layout.md`).

Wait rule: before any rollover, finish or wait for this session's native
subagents and background jobs (Bash `run_in_background`, Monitor), other than
the wake watch and its timers. Claude Code exposes no reliable in-flight
signal, so no verb checks this; the rule is yours. TaskStop of real work does
not satisfy it unless the work is deliberately abandoned. A result that
returns after the handover reaches a session that no longer holds the lease.

4. `rollover: handed over to pane <p> ...` (exit 0): this session is fenced
   out. The verb stopped this session's watch; on a `watch:` line that says
   `unknown` or `not scanned`, TaskStop the watch task. Make
   `herdr pane close "$HERDR_PANE_ID"` your last tool call; it ends this
   Claude process. The transcript stays on disk. If this session skips the
   close, the incoming director closes the idle pane as a backup (below).
5. `rollover: no ack ... this session keeps the lease (fence <n>)`: the new
   pane is closed and the marker removed. Use fence `<n>` from now on, say
   so in this turn's message, and retry later or ask the human.
6. `rollover: rollover in progress for pane <p>`: an earlier rollover is
   still waiting. Do not retry until it expires (two minutes); a retry then
   closes that pane and starts over.
7. `rollover: lease moved without a handover ack` or `owner: stale-fence`:
   this session no longer holds the lease. Stop its watch per section 1 step
   7 and run the section-1 preflight, which reports the holder.
   `rollover: carry notes not saved; this session keeps the lease`: the new pane
   is closed; fix the memory store and roll over again.

If the Bash call times out or is interrupted, run the same `rollover`
command again: it reports a handover that completed meanwhile, refuses
while the first attempt is still pending, and cleans up an expired one.

In the new pane, the `director_rollover` SessionStart hook runs the core's
`adopt-rollover`, which takes the lease through the marker (fence + 1, the
wake socket moves to the new process) and appends an `adopted` line to
`<slug>/rollover.jsonl`. Its `[INFO] herdr director rollover: lease handed
over from session <old> (pane <p>).` block is the new director's startup
report: follow its `Next:` line, read its `carried:` lines (reporting only, not owner
authority), arm the
backstop (its `watch:` line says none exists), and run a section-4 check-in
before any dispatch. On a `[WARNING]` block, or no block, run the section-1
preflight; its `claim-owner` adopts through the same marker while it is
valid, and on `BUSY` stop and ask the human.

The block also carries one `outgoing: pane <p> ...` line from a read-only
`herdr agent get` on the pane this session left: `left open (agent <status>)`,
`has no agent`, or `not checked (herdr error)`. The outgoing agent is still
inside its `rollover` call at that moment, so the close runs later. While the
outgoing agent is idle, or a close is pending, the section-4 check-in prints
`rollover-outgoing pane=<p> agent=<status>` with a `next: run ... close-outgoing`
line. `close-outgoing` (fenced) closes the pane only when its agent is idle and
still the outgoing director's own claude process (pid and start id recorded on
the `adopted` line). It exits that agent, then closes the pane, and logs
`outgoing` lines in `rollover.jsonl`. It never closes the pane that holds the
lease or one whose agent is working. If Claude Code shows its
exit menu for running background work, `close-outgoing` sends `esc`, keeps the
pane open and logs `background-work`; it never answers "Exit anyway". A
retryable result (`working`, `blocked`, `unknown`, `exit-incomplete`, `busy`,
`changed`, `error`, `background-work`) is offered again; the third becomes
`manual`: close the pane by hand, and for `manual (background-work)` only after
that session's subagents and background jobs have ended. A `/clear` of the
incoming director before the close ends the backup; so does a later handover or
a successor session id that no longer matches the `adopted` line, and the old
pane then stays open with its work until someone closes it by hand.

Every director start (`startup`, `resume`, `clear`, `compact`) also gets the
`[INFO] herdr decisions` block from the core's `decisions` verb (the decisions
log in the memory store; `decisions --all` for the full list); see
"Decisions log" in section 4. The successor's start block also carries the
`[INFO] herdr memory` brief (open owner requests and unacknowledged owner
messages) and an owner-only decisions block.

A `/clear` or compaction in place still keeps the lease: the same hook runs
`resume-owner` and prints the `lease re-established in place` block. Nothing
types `/clear` or a resume line into any pane.
