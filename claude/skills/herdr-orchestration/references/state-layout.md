# State layout

Account-private payload root (resolved by `workflow_context.py`):

```
STATE_ROOT = "<selected_account_root>/herdr-orch"
```

Work repositories default to work scope but may explicitly use personal quota.
Claude and Codex share the selected logical account's payload root; Codex's
actual `CODEX_HOME` remains its authentication/configuration root. Do not set
`CLAUDE_CONFIG_DIR` merely to point the core at payloads. Resolve the account
from the original repository before dispatch and validate native context at
each worker emission. Personal content never migrates into work payloads.

Ownership metadata lives separately at
`${XDG_STATE_HOME:-~/.local/state}/dotfiles/herdr-orch/coordination` (explicit
override: `HERDR_COORDINATION_ROOT`). It contains identity bindings, fences,
liveness, and account hashes, not plans, findings, or task text. Persistent
locks serialize controllers across runtime/account payload roots. A different
payload root does not grant a second owner for the same repository.

Lead ownership is a per-(repository, workspace) lease stored beside the slug's
`owner.json` as `lead-<key>.json`, where `<key>` is the first 16 hex chars of
sha256(workspace_root). Lead leases coexist with the launcher lease and with
each other; the launcher lease alone remains one-per-repository. A lead lease
is claimable only through a launcher-issued dispatch binding whose expected
session, account, runtime, repository, and workspace all match; a binding
whose parent is not a launcher is unclaimable (two tiers only). The
director-side procedure is in `task-leads.md`. A bound review row carries
`review_base_sha`, the task's `base_sha` at reservation; only `reserve-dispatch`
writes it and `enrich-dispatch` refuses it.

The orch-edit guard reads these records read-only (no lock) to classify a
session's role: a launcher-tier `owner.json` blanket-fences the session from
every repo edit; a lead lease (validated against its dispatch binding: parent
launcher, tier lead, status issued/claimed, matching runtime, repository,
workspace, account, and expected session) fences the session to edits whose
canonical destination is under its `workspace_root` and denies all others; a
session with neither record is a plain worker. Lead leases are discovered from
the authoritative coordination namespace, so a lead stays fenced even if its
payload-root binding is missing; a lead whose binding is missing, corrupt,
revoked, or completed is denied every repo edit (fail closed). The allow-edit
marker never widens a lead's workspace scope. Every edit target is canonicalized
from its raw token with symlinks and `..` resolved together, so a symlink- or
`..`-through-`.todos` path cannot escape the fence.

All state remains machine-local and untracked. Private PRD (and legacy spec/plan) copies live
in the selected payload tree's `artifacts/<task>/<launch>/` and are referenced
by immutable path/hash pairs.

## Layout

```
STATE_ROOT/
  context/<session_id>.json         # statusline-written host context fill ({v, session_id, used_pct, ts}); read by checkin; stale records (older than CONTEXT_FRESH_SECS, 600 s) are pruned by checkin
  <repo_slug>/
    owner.json                        # compatibility mirror of shared owner
    drop-ack.json                     # written only by checkin after its rows: {"v":1,"acked":[["<ws>.wake.json",<ts>],...]}, the dropped-blocked pairs it read; the backstop seeds exactly these as seen
    config.json                       # machine-local config
    task-lead-gate.json               # task-lead activation gate record; absence,
                                      # damage, or an identity mismatch reads as disabled
    probe-samples.jsonl                # diagnostic probe captures ({ts, cls, probe|raw}); best-effort append after every section-1 probe; safe to delete
    queue.json                        # todos queued to start next (see "queue.json" below); `set-queue` writes it
    rollover-pending.json             # section-1a handover marker {v, token, pane, from_session, from_fence, from_pane, carry, created_ts, expires_ts}; single-use, owner-lock only, 0600
    memory.sqlite3                    # per-repo memory store (see "memory.sqlite3" below): owner messages, requests, links, decisions log; 0600
    decisions.migrated                # marker: decisions moved into the store; outlives the store (see "Recovery")
    decisions.jsonl                   # pre-import legacy decisions file, left frozen (see "decisions.jsonl" below); read only on import and rollback
    decisions.jsonl.pre-restore       # backup `restore-legacy-decisions` makes of decisions.jsonl before it overwrites it
    away.json                         # away-mode flag (see "away.json and asks.jsonl" below); `away` writes it
    asks.jsonl                        # owner questions queued while away; `queue-ask` and `drop-ask` append
    fleet-scope.json                  # out-of-scope mark for `fleet-status` (see "fleet-scope.json" below); `ceo-scope` writes it
    relays.jsonl                      # owner direction relayed by the CEO (see "relays.jsonl" below); `ceo-relay` appends
    rollover.jsonl                    # rollover events: v2 {ts, event: adopted|handed-over|handover-failed|takeover|outgoing, handover, ...}; the adopted line is the handover ack; v1 lines are retired resume-helper outcomes
    tasks/
      <task_id>.json                  # durable task record
      <task_id>.done.json             # impl worker completion record
      <task_id>.review.json           # review worker verdict (separate file)
      <task_id>.spend.jsonl           # mech spend ledger (start/end lines)
      <task_id>.usage.json            # interactive-worker token usage per run (record-usage); not watched
      <task_id>.brief.md              # mech kickoff brief file (--brief-file)
      <task_id>.<agent>.brief.md      # rendered worker brief (render-brief); ship briefs (agent = launch id minus its 12-hex tail) are read by merge-ready, so deleting one makes an override gate unmergeable
      <task_id>.lessons.md            # lesson ledger, director-written, append-only (see Lesson ledger)
      orch-edits.jsonl                # tasks/orch-edits.jsonl bounded edit-marker audit
    bindings/
      <binding_id>.json               # launcher-issued lead dispatch binding
                                      # (ldb-<32hex>; schema_version 1; status
                                      # issued -> claimed -> completed|revoked;
                                      # written only under a launcher fence)
    leads/
      <binding_id>/                   # one lead's private record subtree
        owner.json                    # mirror of the lead's per-workspace lease
        tasks/                        # lead-scoped task/done/review records
                                      # (and tasks/<t>.policy.jsonl, the scratch
                                      # audit of a worker the lead launched)
        workspaces/                   # lead-scoped workspace index records
        envelope.json                 # versioned terminal return envelope
                                      # (schema_version 1; outcome pr_ready|
                                      # blocked|failed|cancelled; monotonic
                                      # sequence; size-capped, REJECT not strip;
                                      # written only by emit-envelope under the
                                      # owner lock; consumed once by the
                                      # launcher's integrate-envelope, which
                                      # transitions the binding claimed ->
                                      # completed after an expected-base check)
    think/
      <think_id>.question.md          # director-written brief (input contract)
      <think_id>.launch.json          # wrapper-written, create-exclusive, before launch (liveness)
      <think_id>.answer.json          # wrapper-written result (output contract)
    workspaces/
      <HERDR_WORKSPACE_ID>.json               # reverse index (task/repo/role)
      <HERDR_WORKSPACE_ID>.events.jsonl       # per-workspace hint log
      <HERDR_WORKSPACE_ID>.wake.json          # worker-status hook's wake marker: {"v":2,
                                               # "records":{path:[mtime_ns,size]},
                                               # "last_push":{event:epoch},
                                               # "last_delivery":{"event","reason","ts"}}.
                                               # Machine-local, written by the hook after
                                               # each delivery attempt. `records` advances
                                               # only on `sent` and covers the task's done, review and
                                               # ship-report files, so a debounced record change
                                               # is delayed, never dropped.
      <HERDR_WORKSPACE_ID>.wake.jsonl         # one {"v":1,"ts","event","reason"} line per
                                               # delivery attempt; diagnostic only, nothing reads it
    archive/
      <YYYY-MM>/                      # finished tasks moved by archive-task (see Archive);
        tasks/ artifacts/ workspaces/ # same relative paths as above; checkin, status and
                                      # present-task never read them
```

## Identity

### Task identity

- `task_id`: the canonical Jira key (`PROJ-123`) for a ticket; for a bare
  todo, the todos skill's **stable identifier** (its durable id/filename
  slug), never a truncated title -- so title edits and similar titles cannot
  alias one id. If the todo store exposes no stable id, mint `td-<8hex>`
  once and persist it in the todo record.
- All per-task artifacts key on `task_id`.

### Repo identity

- `repo_slug`: canonical, collision-resistant, derived from
  `git remote get-url origin` normalized to `<host>-<org>-<repo>`
  (lowercased, non-`[a-z0-9]` -> `-`) with a short hash of the canonical
  remote URL appended (`<normalized>-<8hex>`) so lossy normalization cannot
  alias two distinct remotes. No remote -> `local-<8hex>` of the git
  common-dir realpath. All worktrees of a repo share the common dir/remote,
  so they resolve identically. Example: `github-com-org-repo-a1b2c3d4`.

### Branch and worktree names

- Branch: `<user>/<task_id>/<slug>` (slash form, matching the repo
  convention; e.g. `<user>/PROJ-123/teardown-lifecycle`). `<user>` comes
  from machine-local `config.json`; `<slug>` is the kebab-case summary
  (<=32 chars).
- Worktree directory name: the branch with `/` -> `+` (filesystem-safe flat
  name under `.claude/worktrees/`; e.g.
  `<user>+PROJ-123+teardown-lifecycle`). The `+` is a directory encoding
  only, never the branch.

### Agent names vs display labels

- Agent name (herdr-compliant): `plan-<t>` / `impl-<t>` / `rev-<t>` where `<t>`
  = `task_id` lowercased, `[^a-z0-9-]` -> `-`, whole name truncated to 32.
  Verify uniqueness via `agent list`; each launch also gets a collision-resistant
  launch ID. Names are transport handles, not task identity.
- Display label: the workspace label is `<title>`, or `? <title>` for an
  owner wait (at most 25 characters, no ids), derived from the task record by `core.task_label`
  (SKILL.md section 8); director `director:<repo>`. Pane metadata carries
  role/runtime/model/status separately. Stable task and launch IDs stay
  behind the label.
- **One workspace/worktree per task.** git allows only one worktree per branch,
  so a task's plan -> implement -> review phases all run in the SAME
  worktree-backed workspace (a fresh agent per phase, sequentially). The
  workspace label follows the task title (`? ` for an owner wait)
  and its index `role` the current phase; there is never a second
  workspace on the same branch.

## Schemas

### `owner.json`

```json
{
  "session_id": "<id>",
  "host": "<host>",
  "pid": 12345,
  "pid_start": "ps:Thu Sep 25 10:00:00 2026",
  "heartbeat_ts": 1756300000.5,
  "fence": 3,
  "messaging_socket": "/tmp/cc-socks/12345.sock"
}
```

- **Atomic claim:** shared persistent `flock` locks cover owner validation and
  publication together. Locks are never unlinked. Atomic rename alone is not
  mutual exclusion. Reclaim/takeover advances a monotonic fence; refresh of
  the same runtime/thread/account owner retains it.
- **Fencing:** each mutation validates the shared session/fence/account binding
  under the same transaction as its write. Core code holds stable directory
  descriptors and rejects corrupt, nonregular, replaced, or ambiguous state.
  Lock order is owner then think; subprocesses run outside both, followed by
  revalidation. Legacy account owner records are reconciled conservatively.
- **Native owner identity:** records additionally distinguish runtime and the
  Codex controller's exact thread UUID. A saved session string alone does not
  permit another runtime/thread to reuse its fence.
- **Edit marker:** `orch-edit-allow.json` is account-local payload state, but
  only a `claim-owner` binding checked under the shared owner lock may mint it.
  It carries the session, fence, expiry, and edit budget; `orch-edits.jsonl`
  records marker mints, reservations, allows, and refusals.
- **Inbox socket:** `messaging_socket` is the owner's Claude Code inbox
  socket (`CLAUDE_CODE_MESSAGING_SOCKET`), or `null`. Written by
  `claim-owner`/`refresh-owner --messaging-socket`; `pid` is taken from the
  socket basename when one is stored (the Claude process). Read by the
  worker hook (`post_wake`) to push a wake line; absent in older records
  and treated as `null`. Past the heartbeat window, `post_wake` still
  delivers when the `pid` is alive and its `pid_start` matches or is absent.
- **Process start identity:** `pid_start` (from `process_start_id`:
  `linux:<boot_id>:<starttime>` or `ps:<lstart>`) is written at claim.
  Same-process adoption requires it to match; a record without it (written
  before this field) still adopts by pid alone for one release.
- **Liveness:** `claim-owner` takes the lease when the record is absent,
  when `heartbeat_ts` is older than `--stale-secs` (default 900 s; the owner
  refreshes it each turn), or when the holder is gone. "Gone" is judged
  only for a Claude launcher lease on the claimant's own `host` (a lease
  with no `host` field is corrupt and rejected) and in the claimant's own PID
  namespace, whose private mirror matches the shared record (`session_id`, `fence`, `pid`) and names a valid
  `messaging_socket` for that `pid`, while no live `rollover-pending.json`
  names the lease. The mirror's `pid_ns` records the claimant's PID
  namespace (Linux: `/proc/self/ns/pid` link plus `boot_id`; `null` on
  macOS). Any difference from the new claimant's, or a missing field while
  the claimant's is non-null, forbids early takeover; a stale heartbeat
  still expires the lease. The verdicts: the `pid` has no process (`pid-dead`); its start
  identity differs from `pid_start` under the same scheme
  (`pid-recycled`); or its identity is unconfirmed (no `pid_start`, or no
  probe result) and the socket path is missing (`socket-missing`). A holder
  whose start identity matches keeps the heartbeat rule, socket or not. A
  handover or same-process adoption is never judged. A takeover appends a
  `takeover` line to `rollover.jsonl` before writing the lease and prints
  `[INFO] lease holder gone (<reason>)` on stderr. A second director whose
  claim fails **yields** to read-only reporting and offers an explicit
  takeover.

### `rollover-pending.json`

Written by the `rollover` verb under the owner lock, only while the writer's
fence is current and no unexpired marker from the same session exists. It is
deleted only by compare-and-delete on `token`. `claim-owner` and
`adopt-rollover` adopt a fresh lease through it when the claimant's
`HERDR_PANE_ID` equals `pane`, its `HERDR_ROLLOVER_TOKEN` equals `token`
(constant-time compare), `time < expires_ts`, and the lease's session and
fence equal `from_session`/`from_fence`. In one owner transaction adoption
appends `{"v":2,"event":"adopted","handover":<sha256(token)[:16]>,...}` to
`rollover.jsonl`, deletes the marker, then writes the lease and the mirror;
the token itself is never logged. The adopted line also records `from_pane`
(the outgoing pane), `from_pid` and `from_pid_start` (the outgoing lease's pid
and start id). `close-outgoing` appends `{"event":"outgoing","handover":<id>,
"result":<word>,"attempt":<id>}` lines: `exiting` (intent, carries `attempt`),
retryable results, and a final `closed`, `gone`, `no-agent`, `not-outgoing`,
`lease-holder` or `manual`. A malformed or expired marker reads as
absent. `carry` (at most 4000 characters) is printed as `carried:` lines in
the new director's startup block.

### `memory.sqlite3`

SQLite file `STATE_ROOT/<slug>/memory.sqlite3`, mode 0600. It is created
whole in a temporary file and renamed into place, so a reader never sees a
half-built store. Tables: `meta`, `messages` (owner chat and
`AskUserQuestion` answers, `source: chat|answer`), `message_refs`
(`message_id`, `ref_kind` request|decision|task|ack, `ref_id`), `requests`
(`status` open|done|dropped|superseded), `links` (published artifact, PRD and
doc URLs; unique per task and URL) and `decisions` (`seq`, `id`, `rec`: the
decisions log, one JSON record per row).

- Usage (fenced like `note-decision`): `note-request --message <id> (--task
  <id> | --repo-wide) --text '<request>'`, `close-request --id <id> --outcome
  done|dropped|superseded`, `ack-message --id <id>`, `note-link (--task <id> |
  --repo-wide) --kind <kind> --url <https-url> --title '<title>'`,
  `retire-link --id <id>`. Record each owner message the turn the capture
  hook prints `[INFO] herdr memory`.
- Writers (owner-lock verbs only): `capture-message`, `note-request`,
  `close-request`, `ack-message`, `note-link`, `retire-link`,
  `note-decision`, `retire-decision`, `answer-ask`, `take-relay` and the
  `rollover` carry. The `director_memory.py` hook calls `capture-message`.
- Readers: the `memory` views, the SessionStart hook (the memory brief and
  the decisions block), the fleet panel (`memory panel`) and `read_decisions`.
- Unacknowledged message: a message stays unacknowledged until a
  `message_refs` row names it. Only a ref clears it: a request
  (`note-request --message`), a decision (`note-decision --message`), a task,
  or `ack-message`.
- Import: every store write re-parses `decisions.jsonl` under the owner lock
  and inserts its decisions with `INSERT OR IGNORE` by id, so the legacy file
  stays the source for entries it already holds. The legacy file is not
  written again; it stays frozen as the pre-import record.
- `decisions.migrated`: marker written at the first import. It outlives the
  store. Once it exists, a missing store refuses writes and `decisions` exits
  1 with `decisions: store missing after migration; see state-layout.md
  recovery`.
- `memory export-decisions` prints the store's decisions in the legacy
  line format. Rollback cutover: `restore-legacy-decisions` (fenced) backs up
  `decisions.jsonl` to `decisions.jsonl.pre-restore`, rewrites it from the
  store and prints `restored: <n> decisions`; `reimport-decisions` (fenced)
  reads it back into the store and prints `reimported: <n> decisions`.

#### Recovery

- Store lost after migration: restore `memory.sqlite3` from a backup, or
  accept the loss by deleting the `decisions.migrated` marker. Reads then
  return to the legacy `decisions.jsonl` (decisions written after the import
  are gone; messages, requests and links have no legacy home).
- Rollback runbook: (1) in each repo's director pane, run
  `restore-legacy-decisions` with the live session and fence and check for
  `restored: <n> decisions`; (2) exit the director; (3) revert the PR and run
  `update --ai`. Machine state that stays: `memory.sqlite3`,
  `decisions.migrated`, `decisions.jsonl.pre-restore`. Messages, requests and
  links have no legacy home and stay only in the store.

### `decisions.jsonl`

Legacy file, frozen at import (see `memory.sqlite3` above); the live log is
the store's `decisions` table. Format, as written before the import: append-only, one JSON object per line, `v: 1`. Writers: `note-decision`
(fenced; `event: decision`, `source: owner` or `source: director` from `--source`, `task` a task id or null for
repo-wide, `text` at most 500 characters), `retire-decision` (fenced;
`event: retire`, `retires: <id>`), and the `rollover` verb's carry (inside
the marker's owner transaction: one `event: carry-batch` line with
`batch: <handover id>`, then one `source: carry` decision per 500-character
chunk); if that append fails for any reason, the verb warns on stderr, refuses the
handover (`handover-failed`, reason `carry-unsaved`) and this lease stays. An append first adds a newline
when the file ends in a torn line. A decision is live unless a retire names it, its task is failed,
abandoned, merged or archived, or it is a carry entry whose batch is not the
last `carry-batch`. Unparseable lines, other versions, and entries of the wrong shape (a non-string `text`, `ts`, `id` or `retires`) are skipped one by one. The
`decisions --repo-path <P> [--no-carry] [--all] [--owner-only]` verb prints the live entries
(newest kept, 3000 characters unless `--all`); `--owner-only` keeps only
`source: owner` entries, the authority listing. Director lines print as
`(director note)`. The SessionStart hook injects that block. `answer-ask`
always writes `source: owner`. Legacy entries (written before `--source`
existed) all read `source: owner` and are never rewritten.

### `queue.json`

`{"v": 1, "todos": [<todo id>, ...], "ts": <iso>, "session": <id>, "fence": <n>}`,
rewritten whole by `set-queue --repo-slug S --repo-path P --session ID --fence F
[--todo ID ...]` (fenced; atomic). It refuses, writing nothing, an id that is
not a todo id, an id with no `<repo-path>/.todos/pending/<id>.md`, a repeated
id, more than 10 ids, a stale fence or a foreign session. No `--todo` clears
the queue. `session` and `fence` are an audit trail only. The fleet panel's
Queue tab reads the file for display; nothing else does. A missing file is an
empty queue; a file of another shape reads as unreadable.

### `fleet-scope.json`

`{"v":1,"out":<bool>,"fence":<int|null>,"ts":<iso>,"session":<id>,"draft":<8 hex>}`,
replaced whole (atomic) by `ceo-scope --out|--in` after an owner-approved
draft, never deleted. A missing file reads as in scope; any other shape reads
as unreadable. `fence` is the `owner.json` fence when the mark was set (`null`
when `owner.json` was missing, and for `--in`). The mark hides a repository in
`fleet-status` only while `out` is true, the lease is not live and the fence
still equals the current `owner.json` fence (or is `null` with no
`owner.json`). A new claim moves the fence and voids the mark; the file stays
on disk unused.

### `away.json` and `asks.jsonl`

`away.json`: `{"v":1,"on":<bool>,"since":<iso>|null,"session":<id>,"fence":<n>}`,
replaced whole (atomic) by `away --on|--off`, never deleted. A missing file is
off; an unparseable file reads as on. It gates only whether `next` prints
`queue-ask` instead of `ask` and whether `queue-ask` accepts a write.

`asks.jsonl`: append-only, `v: 1`, torn tails handled as in `decisions.jsonl`.
`event: ask` (`id`, `ts`, `task` or null, `question` of at most 2000
characters (newlines allowed), `options` of 0 or 2-4 labels, `recommendation`, `action` or null)
is written by `queue-ask`. `event: drop` (`drops: <ask id>`, `reason`
`stale`, `withdrawn` or `superseded`) is written by `drop-ask` and by a
superseding `queue-ask`. `answer-ask` writes one decision record to the
memory store in `note-decision`'s shape plus `"ask": <ask id>`. A live ask has no drop and no
decision (retired or not) naming it. Readers skip unparseable lines. The
fleet panel's Queue tab lists live asks.

### `relays.jsonl`

Append-only, `v: 1`, written only by `ceo-relay` (the CEO session) and `director-relay` (a
director, see `director-relay.md`), each after the owner approved the exact
line, under `<repo>/.relays.lock`, and read by `checkin` and `next`. One record
per relay: `{"v": 1, "event": "relay", "id", "ts", "source": "owner",
"via": "ceo" or "director:<slug>", "task": <id|null>, "ask": <id|null>, "text": <one line of at
most 500 characters>, "draft": <8 hex digest>, "session"}`. A relay is
pending until a memory-store decision record carries `relay: <id>`; `take-relay`
writes that record. Readers skip a torn tail, a line that does not parse and
a record without a string `id` or a one-line `text`; a link or non-regular
file reads as unreadable and check-in prints `unreadable-record relays.jsonl`.

### `config.json`

```json
{
  "v": 1,
  "user": "<user>",
  "default_base": "origin/main",
  "epics": ["PROJ-100"],
  "soft_cap": 3,
  "models": {
    "plan": ["fable", "opus"],
    "impl": ["sonnet", "opus"],
    "review": ["opus", "sonnet"],
    "mech": ["haiku", "sonnet"],
    "think": ["fable", "opus"]
  },
  "effort": { "plan": "high", "impl": null, "review": "high", "think": "high" },
  "routes": {
    "implementation": { "effort": "medium" },
    "mechanical": { "effort": "medium" }
  },
  "mech": {
    "max_turns": 40,
    "max_budget_usd": 2.0,
    "timeout_secs": 1800,
    "contract_commands": [
      {
        "name": "core-tests",
        "run": "sh claude/hooks/herdr-orch.test.sh",
        "timeout_secs": 600
      }
    ]
  },
  "think": {
    "max_turns": 15,
    "max_budget_usd": 3.0,
    "timeout_secs": 900,
    "daily_budget_usd": 10.0
  },
  "review": {
    "deadline_floor_secs": 900,
    "deadline_ceiling_secs": 3600
  }
}
```

Validation: required `user`, `default_base`; `epics` a (possibly empty)
list; `soft_cap` a positive int (default 3); `models` optional (falls back
to the built-in preferences). `models`, when present, must be an object keyed
by the canonical resolver roles `plan`/`impl`/`review`/`mech`/`think` (no
`director` -- its model is fixed at session launch), each value a list of
the aliases `fable`/`opus`/`sonnet`/`haiku`; `haiku` is legal only in
`models.mech`, and `models.think` may name only `fable`/`opus` (`sonnet` or
`haiku` under `think` is a config error, exit 5 -- deep think is the strong
tier only, by construction). A malformed `models` block (non-object, a
non-list override, a token outside the alias set, `haiku` under a
non-`mech` role, or `sonnet`/`haiku` under `think`) makes `resolve-model`
exit 5.

`effort` is optional and mirrors `models`'s validation: when present it must
be an object whose keys are a subset of `plan`/`impl`/`review`/`mech`/`think`
and whose values are a string in `low`/`medium`/`high`/`xhigh`/`max` or
`null` (`null` means _inherit_: no `--effort` flag, the worker takes the
CLI's own default for its model; an explicit top-level `"effort": null` is
itself a malformed block, unlike an absent key). `think` is constrained
further -- its value must be `high`/`xhigh`/`max`, never `null`/`low`/`medium`
-- so `resolve-effort --role think` never prints `inherit`: "deep think"
means the strong tier at high effort or above, by construction, in config,
resolver, wrapper validation, and tests alike. A non-object, an unknown key,
a boolean or number, or a value outside the set makes every effort-resolving
verb (`resolve-effort`, `routing-table`) exit 5. Absent keys fall back to the
built-in defaults (`plan` high, `impl` inherit, `review` high, `mech`
inherit, `think` high).

`routes` is optional and is validated by the native `agent_runtime.py`
resolver, not the core: `models`/`effort` above govern only the legacy
`routing-table`/`run-mech`/`run-think` wrapper path. When present, `routes`
must be an object keyed by the resolver's own role names (`controller`,
`planner`, `implementation`, `reviewer`, `plan_reviewer`,
`development_reviewer`, `read_only`, `mechanical`, `think`); each value is an
object containing only `model` and/or `effort`. `model` must be a model the
runtime recognizes (a supported alias for Claude, a full model ID for
Codex) -- omit it to keep the role's default model, since a model pin is
runtime-specific and does not travel between `claude` and `codex` configs;
`effort` must be one of `low`/`medium`/`high`/`xhigh`. A route cannot fall
below the role's own floor: the resolver enforces a floor that compares the
configured model/effort's quality tier against the role's default model at
`low` (`EFFORT_FLOOR` in `agent_runtime.py`; an opus role therefore accepts
`sonnet/medium` but not `sonnet/low`), raised to the role's own
default effort when a critical-risk or otherwise hard-floored dispatch calls
for it, and a configured `model`/`effort` below that floor is rejected. A
malformed `routes` block (non-object, an unknown role, an override key other
than `model`/`effort`, an unrecognized model, an unsupported effort, or a
below-floor override) fails the `route` call and blocks that dispatch.

`mech` is optional and fails closed: absent -> `mech_caps` falls back to the
built-in defaults above (`max_turns` 40, `max_budget_usd` 2.0, `timeout_secs`
1800, no `contract_commands` template); present, it must be a JSON object
with only the keys `max_turns` (int, 1-500), `max_budget_usd` (number, 0-50),
`timeout_secs` (int, 60-14400), and `contract_commands` (a `commands` array
in the same shape as the contract schema below); an unknown key, an
out-of-bounds value, or an invalid `contract_commands` entry makes
`mech-caps`/`mech-contract` exit 5 with a concrete message -- never silently
clamped or defaulted.

`think` is optional and fails closed the same way, minus `contract_commands`
(a deep-think run is read-only, so it has no commands to run): absent ->
`think_caps` falls back to the built-in defaults above (`max_turns` 15,
`max_budget_usd` 3.0, `timeout_secs` 900, `daily_budget_usd` 10.0); present,
it must be a JSON object with only the keys `max_turns` (int, 1-500),
`max_budget_usd` (number, 0-50, and never above `daily_budget_usd`),
`timeout_secs` (int, 60-14400), and `daily_budget_usd` (number, 0 < x <= 200);
an unknown key or an out-of-bounds value makes `think-caps` exit 5. Missing/
invalid config -> mutating actions refuse with a concrete message. `review`
optional: `deadline_floor_secs` and `deadline_ceiling_secs`, each a non-bool
int in [60, 14400] (defaults 900 and 3600; a bad value takes its default; a
ceiling below the floor is raised to it). `review-deadlines` sizes each
review as floor + the pinned contract's summed `timeout_secs` + 20 s per
changed file, capped at the ceiling, or the ceiling when an input is
unknown; the hard bound adds 600 s. `rollover_pct` is an optional opt-in with no
default, a non-bool int in [10, 95]: `checkin` prints `rollover-due` when the
session's fresh context record (at most 600 s old) reaches it. Absent or invalid
means no `rollover-due`, and the director compacts in place. This file
holds the only employer/user identifiers; the shipped skill and fixtures
never contain them.

`ship` is optional and read only by the director's ship step (SKILL.md
section 6), never by core. Shape: `{"ship": {"push": true, "pr": true,
"merge": "auto"}}`. An optional
`"delta": {"max_files": 5, "max_lines": 150}` (positive ints, those defaults
when absent) sets the caps the director's delta-tier step (SKILL.md section 6)
passes to `delta-class` and binds in the ship brief. An optional
`"small": {"max_files": 3, "max_lines": 40, "sensitive_paths": []}` sets the
small-tier caps (`ship.small`): positive ints up to 5 files and 150 lines
(defaults 3 and 40) and path prefixes that force a full gate (no empty
prefix, no whitespace). `dispatch-gate` renders them as
`herdr-ship-small-caps:` and `herdr-ship-small-sensitive:` brief lines and
refuses invalid values. An optional `"early"` sets what the implement worker
sends to GitHub from its first commit on; `render-brief` reads it and refuses
any other value:

| `early`   | The implement worker                                                     |
| --------- | ------------------------------------------------------------------------ |
| `"auto"`  | pushes the task branch, and opens a draft PR only in a public repository |
| `"draft"` | pushes the task branch and opens a draft PR                              |
| `"push"`  | pushes the task branch and opens no PR                                   |
| `"off"`   | pushes nothing; the work stays local until the ship step                 |

Absent, it is `"auto"` where `merge-authority` prints `director` (a personal
repository) and `"off"` elsewhere. A draft PR runs `pull_request` CI on every
push, so a private repository gets one only by choosing `"draft"`. `push:
false` forces `"off"`; `pr: false`, or an origin that is not on GitHub, allows
the push but no PR. `push` and `pr` are
booleans defaulting to true; `merge`
is `"auto"` (squash-merge on a co-review APPROVE) or `"human"` (report for
the owner's confirm). When the block or `merge` is absent, `merge` is
`"auto"` when `claude/skills/lib/workflow_context.py account-scope --cwd
<repo> --runtime claude` reports `personal_repository` true (repo under the
personal root), and `"human"` otherwise (work repo, repo outside both roots,
or `account-scope` unavailable). `kind` is not used: it follows the running
account, not the repo. `push: false` or `pr: false` makes the director report
the branch as reviewed and leave push and PR to the owner. A malformed block
(non-object, unknown key, non-boolean `push`/`pr`, other `merge` value) makes the director fall back to
`merge: "human"` and report the config error.

### `task-lead-gate.json`

The task-lead activation gate record. The writers are `activate-task-leads`
and `deactivate-task-leads`, both under a launcher fence.

```json
{
  "schema_version": 1,
  "repo_slug": "<slug>",
  "repo_id": "<id or null>",
  "account_id": "<account>",
  "enabled": false
}
```

**Absence means disabled.** So does every damaged, malformed, wrong-version,
or identity-mismatched state: an unreadable file, non-JSON content, a
non-object body, an unsupported `schema_version`, a `repo_slug` or
`account_id` that does not match the caller, or an `enabled` value that is
not a boolean. There is no `updated_ts` field.

`repo_id` is nullable. When it is `null` the record makes no identity claim
to corroborate. When it is set, the caller's own resolved `repo_id` must
equal it; a record that names a repository identity the caller cannot
corroborate (the caller has none to compare) is **refused**, not accepted --
this is the same fail-closed rule `claim-owner` already applies to a
binding's `repo_id`.

Reading the record is not the whole admission decision. A lead is admitted
only when the record additionally reads `enabled: true` and core, guard, and
the installed procedure each advertise a capability at or above the required
level (the procedure's advertised level is carried by the capability marker
in the skill's `SKILL.md`).

`activate-task-leads` writes `enabled: true` and `deactivate-task-leads`
writes `enabled: false`. Both write the same five fields, with the live
`repo_id`, so a rerun leaves identical bytes.

### `capabilities.json` -- legacy Claude strong-model availability

Machine-local, per `repo_slug`, written by `write-capabilities` at preflight
(section 1 step 6) and flipped downward by `disable-model` (section 8
verify-after-launch). Never committed.

```json
{
  "v": 1,
  "session_id": "<director session id>",
  "available": { "fable": false, "opus": true, "sonnet": true, "haiku": true }
}
```

`v` must be the integer 1 (not `true`); `available` must carry exactly the four
aliases, each a boolean; `haiku` is legal only in `models.mech`. `resolve-model`
treats the map as stale (exit 3) when `session_id` != the live director
session, so a restart / `/clear` triggers a fresh probe. `resolve-model` filters
each role's preference list by this map and prints the first available alias,
or exits 3 (stale/absent), 4 (no survivor), or 5 (invalid role / malformed
`models`).

### `tasks/<task_id>.json` -- durable task record

Written by the owning director via `$CORE write-task`, and -- for binding-scoped
records -- by `$CORE reserve-dispatch` and `$CORE enrich-dispatch`, which own
introducing and mutating worker rows respectively.
`herdr_dispatch.py` still writes launcher-scope records directly. Binding-scoped
rows are introduced only by `reserve-dispatch` and mutated only by
`enrich-dispatch`; `launch --binding` calls those verbs and never writes a
`leads/` record itself. A bound row's `reprompts` list is written only by
`$CORE reserve-reprompt` (appends a `starting` entry) and
`$CORE enrich-reprompt` (records its outcome); `enrich-dispatch` refuses the
key, and `reprompt --binding` calls those verbs.

```json
{
  "v": 1,
  "task_id": "PROJ-123",
  "repo_slug": "github-com-org-repo-a1b2c3d4",
  "kind": "jira",
  "branch": "<user>/PROJ-123/teardown-lifecycle",
  "worktree": "/abs/path/to/worktree",
  "base_ref": "origin/main",
  "base_sha": "<40hex>",
  "title": "Teardown lifecycle",
  "workspace_id": "w1",
  "workers": [
    {
      "role": "impl",
      "phase": "implement",
      "workspace_id": "w1",
      "agent": "impl-proj-123",
      "peer_name": "impl-proj-123",
      "model": "sonnet",
      "effort": "high",
      "created_by_this_orch": true,
      "started": "..."
    },
    {
      "role": "mech",
      "phase": "implement",
      "workspace_id": "w1",
      "agent": "mech-proj-123",
      "peer_name": null,
      "model": "haiku",
      "effort": null,
      "launch_id": "mech-proj-123-20260901T200000Z",
      "caps": { "max_turns": 40, "max_budget_usd": 2.0, "timeout_secs": 1800 },
      "created_by_this_orch": true,
      "started": "..."
    }
  ],
  "review_head_sha": null,
  "review_outcome": null,
  "retired_review_launch_ids": [],
  "stop_recorded": null,
  "contract_path": "claude/contracts/PROJ-123-contract.json",
  "contract_sha256": "<64hex>",
  "merge_check": null,
  "ship_launch_id": null,
  "auto_repairs": 0,
  "teardown_blocked": null,
  "pr_number": null,
  "status": "kickoff|in-progress|blocked|completed|review-dispatched|changes-requested|reviewed|failed|abandoned|merged",
  "created": "...",
  "updated": "..."
}
```

`title` (Jira summary or todo title) is the label's title source;
`workspace_id` is the task's own Herdr workspace, the label target. Both
are set at kickoff.

`auto_repairs` counts repair rounds. `write-task` owns it: +1 when status
enters `changes-requested`, reset to 0 when status becomes `merged`,
inherited otherwise (a `reviewed` write keeps it). At 2, `next` stops
printing auto-repair and prints an ask line on both the review and the ship
leg. `reset-task`
refuses the key; a non-integer value counts as the limit.

`ship_launch_id` is the ship launch the director pinned at dispatch (only
its handoff counts). `teardown_blocked` is the reason a director teardown
stopped (a human clears it by finishing `/post-merge`).

`workers` is a list, not a single field -- phase advancement (implement ->
review) appends a new entry rather than overwriting.

`retired_review_launch_ids` (launcher scope only) lists review launch ids
whose verdicts never correlate: `is_reviewed` and the check-in's
`review_correlates` skip a record whose `launch_id` is listed, and a
present non-list value retires every record. `write-task` owns it: an
omitted key inherits the prior list, a supplied list must start with the
prior list (append-only), and each new id must name a `phase: review` row.
A write that changes a non-null `review_head_sha` retires the latest
review launch on its own. The director adds the stopped launch at a
sized-deadline stop. Bound `write-task` and `reset-task` refuse the key.

`review_dispatch_launch_id` records the review launch that backed the last
`review-dispatched` claim. `write-task` is the only writer: it inherits the
key when omitted and refuses a supplied change. A claim (status enters
`review-dispatched`, or the pin moves while in it) needs the newest `workers`
row to be a `launched` review at the pinned head whose launch is neither the
recorded one nor retired. `reset-task` refuses the key and the status.

`iterate` (optional, `"on"` or `"off"`) marks an owner-designated fast-iteration
task: while `"on"`, no task review or light acceptance is due and the check-in
reports `owner-feedback` per finished round. `write-task` inherits it when
omitted and refuses other values, a record that is `"on"` with a non-null
`review_head_sha`, and turning it on unless the newest `workers` row is a `plan`
or `implement` row. `reset-task` refuses the same bad values. Approval writes
`"off"`. Procedure: `references/iterate-mode.md`.

`dev_tier` (optional, only `"full"`) is the owner or kickoff designation of the
full dev tier. It is sticky: `write-task` inherits it when omitted and refuses a
write that removes or changes it, and `reset-task` copies it from the reset
source. `light_accept` is written only by `accept-light`: `head`,
`merge_base`, `dev_flow_sha256` (the file's bytes at the merge base) and `ts`.
`write-task` inherits it when omitted, refuses a changed value, and drops it
when `review_head_sha` changes; `reset-task` refuses it. A record never holds
both `dev_tier: "full"` and `light_accept`: a full designation added after a
light acceptance comes in the write that resets the task to `completed` with
`review_head_sha` null. `confirm-light` and the ship gate recompute the tier
and do not trust the marker.

The repo file `.claude/herdr-dev-flow.json` (tracked in the repo, read at the
merge base) is `{"v": 1, "full_paths": [...], "full_suite": "<command>"}`.
`full_paths` holds 1 to 200 repo-relative entries: a trailing `/` is a
directory prefix, any other entry an exact file. `full_suite` is optional.
Any other key or an invalid entry makes the file invalid, and an absent or
invalid file means every task is full tier. `dev-tier` also treats the
co-review gate and CI paths as full.

`review_carry` (launcher scope) is written only by `carry-review`: it holds
`reviewed_head_sha`, `head`, `from_pin`, `review_launch_id`, `upstream`,
`upstream_sha`, `new_base`, `contract_sha256`, `contract_exit`, `audit`,
`audit_sha256` and `ts`. `is_reviewed` accepts a review record whose head and
launch it names when `head` equals `review_head_sha`. `write-task` inherits it
when omitted, refuses a changed value, and drops it when the pin changes. The
audit file is `artifacts/<task_id>/review-carry/<head>.json`, one per proved
head, read by no decision.

`workspace_closed` (`{"workspace_id", "ts"}`) is written only by `close-idle`
after it closes the record's workspace; it keeps `worktree`, `branch` and
`workspace_id`. `workspace_root_pane` (a pane id) is written only by `reopen`,
in the same write as the new `workspace_id`: the pane a gate or repair launch
splits or uses. `write-task` inherits both when omitted and refuses a changed
value. While the record has `workspace_root_pane`, it also refuses a change
to `workspace_id`. A `workspace_id` change without it drops `workspace_closed`.
`reset-task` refuses both. `label_target` returns no workspace while
`workspace_closed` names the record's `workspace_id`.

`stop_recorded` (`{"launch_id", "ts"}`, or absent) names the done record of
a paused or failed plan or implement attempt the director has recorded.
While it equals the current done record's `launch_id` and `ts`, check-in
reports no `paused` or `failed` action for that record, so the stopped
row's idle agent surfaces as `exit-idle-worker`. `write-task` does not
validate it: a value that matches nothing leaves the action firing.

The examples above include legacy rows. Every new native dispatch has
`launch_id`, `phase`, `runtime`, `workspace_id`, `pane_id`, and
`source_head_sha`. Both `emit-done` and `emit-review` must match the latest
current-phase attempt's complete tuple. Partial native tuples are invalid;
legacy fallback applies only to records that predate native attempts.

`write-task` enforces that contract at the writer for every row NEW in a write,
so no write can add a row its readers reject, by shape or by value.
`_native_worker_row` requires a `phase` in `DESCENDANT_PHASES`, a `runtime`
key, a non-empty string for every attempt field, and the identity values
settlement requires: `runtime` in `claude`/`codex`, `source_head_sha`
matching `SHA40_RE`, `workspace_id` passing `valid_workspace_id`, and a
`pane_id` other than the reserved `<unreadable>` sentinel that
`outstanding_descendants` returns for a record it cannot read. A row the
writer accepts can therefore always be settled by `emit-done` or
`emit-review`; before this rule a row with `runtime: "other"` was accepted
and then refused at settlement forever, keeping teardown blocked. A first
write that omits `workers` persists `[]` rather than a record carrying no
`workers` key. A later write that omits `workers` inherits the prior list
rather than clearing it, so only an explicit list can change dispatch
history. New rows must carry a `phase` on the unbound path and the full
native tuple, with valid values, on the binding-scoped path.

On the unbound path an explicit `workers` list may rewrite rows but may not
have fewer rows than the prior record's list when that list is readable
(`_readable_row_count`): an explicit `[]` over a dispatched record would
otherwise read as "nothing was ever dispatched". A prior that is corrupt, not
an object, or whose `workers` is not a list has no measurable history, so the
repair route below still accepts any explicit list there. A legitimate fresh
start is `reset-task`, described after the repair routes.

The pass-through of a row its reader would refuse is binding-scoped only. On
that path the append-only prefix is inherited unchanged and is not re-checked,
which keeps a record holding a pre-contract legacy row writable rather than
stranding it. Such a record is still persisted with that legacy row, and
`outstanding_descendants` still reads it as `<unreadable>`, so teardown stays
blocked until the row itself is repaired. An unbound write that omits `workers`
also inherits its prior rows unchecked, but that branch first requires
`_valid_task_shape(prior)`, so those rows are reader-valid by construction.

Two pre-contract record shapes need a manual repair, and both are recoverable
on the unbound path only. A record whose `workers` holds a row with no `phase`,
and a record persisted with no `workers` key at all, are both refused whichever
route is taken. For the phase-less row, supplying the record in full trips the
new-row rule and omitting `workers` trips the prior-shape check. For the record
with no `workers` key, supplying it verbatim IS the omit route, so both spellings
trip the prior-shape check. Recover by editing the record -- add a
`phase` to every stale row, or insert `"workers": []` -- then write it
explicitly. The unbound path has no append-only prefix, so a corrected explicit
list is accepted. On the binding-scoped path neither route works and
`teardown-binding` refuses before `--descendants-terminated` is consulted, so
the record must be repaired on disk first.

`reset-task --task-id <old> --new-task-id <new> --json <record>` is the
launcher-scope fresh start. It writes `tasks/<new>.json` from the supplied
record with `workers` forced to `[]` and `reset_from: <old>` added, and it
never reads back, rewrites, or deletes the old record, its `.done.json` or
`.review.json`, or any workspace index entry. It refuses when the ids are
equal, the payload names a non-empty `workers` or a `reset_from`, the old
record is absent, the new record already exists, or a settlement file already
exists under the new id (an empty `workers` list would match it vacuously
through the legacy rule in `attempt_matches`). There is no bound form: a lead
that needs a fresh start hands back to the director for a new binding.
`reset_from` is an additive key every reader ignores. Drop `auto_repairs` (and
`review_carry`) from a payload copied from a stored record; `reset-task`
refuses both.

A refused dispatch row cannot hide a live pane. `reserve-dispatch` introduces
bound worker rows and `enrich-dispatch` mutates the current one. A lead reserves
its attempt under the owner transaction after the pane exists and before it
starts an agent, so a later `write-task` that exits 2 cannot erase the evidence:
dispatch history is append-only, the reserved row survives the refusal, and
`outstanding_descendants` still reports its pane.

`reserve-dispatch` refuses an attempt identity that a settlement record already
matches, because `outstanding_descendants` gates on the FINAL row alone: a
settled identity re-appended as that row reports a live successor's pane as
already settled, and teardown would release the lease over it. An UNSETTLED
repeat is allowed -- that is a legitimate re-dispatch back to a prior head.

**Bound `write-task` is not settlement-aware and does not enforce this.** It
still carries rows forward under the append-only prefix and the native row
rule, so re-appending a settled identity through `write-task` directly does
empty the outstanding set and does release the lease over a live pane. Closing
that needs a settlement-aware writer contract; it is tracked separately and is
not fixed by the reservation work.

A reservation whose lead died before it could settle blocks both
`teardown-binding` and `reconcile-leads` until an operator passes
`--descendants-terminated`. That is deliberate: `emit-done --binding` requires a
live, registry-corroborated lead lease, so no other actor can settle on a dead
lead's behalf.

Planning has a separate `plan_artifacts` list in both task and completion:
exactly one `spec` (the PRD) and at most one `plan` (a legacy spec+plan pair), each with absolute `path` and `sha256`.
Any number of `mock` entries (approved PNG, JPG, HTML, SVG or PDF designs, frozen
with `review.py artifact --kind mock` from `docs/superpowers/mocks/`) may sit
beside them; `render-brief` hands them to implement, lead, repair and review briefs.
`render-brief` and `confirm-plan` refuse a mock that is not a frozen copy under
the task's artifacts with an allowed suffix and a matching `sha256`. The optional
task field `expected_mocks` (list of source paths the director named in the plan
focus) makes `confirm-plan` refuse a plan record unless its mocks' source paths equal
the list exactly (no duplicate source or digest); a malformed list is refused.
`confirm-plan` verifies hashes, selected payload containment, and current
attempt identity. It does not require HEAD ahead of base. Implementation
completion requires its own current HEAD/base/contract gates.
When the task record has no `plan_artifacts` (absent or null), `confirm-plan`
and check-in verify the correlated plan completion's list instead, with the
same checks. Without a pinned payload selection, a task with no `repo_id`
takes the slug's canonical `repo_id` from the coordination registry
(`bindings.json`). An unbound or unreadable registry leaves `repo_id` unset,
so refs that carry repository metadata (`task`, `source`) refuse.

`peer_name` is the worker's Claude Code session name as `ListAgents` showed
it after launch (dispatch-time discovery metadata, retained for
diagnostics), or `null` when discovery found zero or several candidates.
The second `workers[]` entry above shows a `mech` dispatch: `peer_name` is
always `null` (no
`ListAgents` discovery for a headless worker; see SKILL.md section 8, Mech
launch), and `caps` is a legacy mech-specific field -- its `launch_id` names
the live headless run (`<agent>-<YYYYMMDDTHHMMSSZ>`, also correlated in the
spend ledger below) and `caps` is the resolved `mech-caps` output for that
launch (`max_turns`/`max_budget_usd`/`timeout_secs`).

`effort` is `"<level>"|null` (the value passed on the launch line, never the
observed one) -- `null` means `inherit` (no `--effort` flag). **Legacy
records:** an entry written before effort routing landed lacks the
`effort` key entirely; readers treat a missing key as `effort: "unknown"`
(distinct from the explicit `null` that means inherit), and a full-record
rewrite preserves their meaning. Native attempt validation is stricter than
legacy carry-forward. Every new dispatch includes explicit requested effort;
observed model/effort are separate fields or unknown when not exposed.

`contract_path` (worktree-relative) and `contract_sha256` are the
verification-contract pin, written by the director at implement dispatch
(the sha256 of the untracked contract file on disk; see the contract section below).
Records predating the feature lack both fields -- `verify-contract` then
exits 5 and the skill's grandfather rule applies. `merge_check` records the
latest post-rebase speculative merge check:

```json
{
  "base_main_sha": "<40hex>",
  "branch_head_sha": "<40hex>",
  "result": "pass|fail|conflict",
  "ts": "..."
}
```

Only `pass`/`fail`/`conflict` are ever recorded; infrastructure or integrity
trouble writes nothing (retried next check-in). Any `merge_check` whose SHAs
do not match live HEAD and current `origin/<default>` is stale -- ignored and
re-run; it is nulled whenever `review_head_sha` is cleared.

A director merge (herdr-orchestration section 6a) records `result: pass`
with three more keys: `"gate_report"` (the handoff's `report_path`),
`"merge_commit_sha"`, and `"merged_by"` (`director` or `observed`). A
refused director merge records `result: fail` with `"reason"` (the gh error
text); a human clears it with `null`.

### `artifacts/<task_id>/ship-<launch_id>/ship.json` -- ship handoff

Written by a herdr ship worker whose brief carries
`herdr-ship-brief: stop-after-gate`, at path
`STATE_ROOT/<slug>/artifacts/<task_id>/ship-<launch_id>/ship.json`, last
and atomically (temp file, rename), for any terminal gate verdict:

```json
{
  "task_id": "PROJ-123",
  "launch_id": "ship-PROJ-123-20260925T000000Z",
  "pr_number": 42,
  "pr_url": "https://github.com/o/r/pull/42",
  "head_sha": "<40hex>",
  "base_ref": "main",
  "base_sha": "<40hex>",
  "tree_sha": "<40hex>",
  "report_path": "<path under this launch dir>",
  "report_sha256": "<64hex>",
  "expected_path": "<path under this launch dir>",
  "expected_sha256": "<64hex>",
  "verdict": "APPROVE|CHANGES|INCOMPLETE",
  "written_at": "..."
}
```

A run that dies before a verdict writes none. The retained co-review
`RUN_DIR` (report and expected identity) lives in the same launch
directory.

### `tasks/<task_id>.done.json` -- worker-emitted completion record

The authoritative completion signal, **not** `/handoff`. Written by a
worker via `$CORE emit-done` at end of a phase.

```json
{
  "v": 1,
  "task_id": "PROJ-123",
  "workspace_id": "w1",
  "agent": "impl-proj-123",
  "phase": "implement",
  "outcome": "completed|failed|paused",
  "head_sha": "<40hex>",
  "base_sha": "<40hex>",
  "ts": "..."
}
```

Optional fields, both `emit-done`-accepted and mech-specific: `launch_id`
(correlates this record to a specific `workers[]` entry/spend-ledger launch;
omitted by a non-mech worker) and `reason` (one of `max_turns`/`max_budget`/
`timeout`/`no_emit`/`error`/`needs_design`/`blocked_on_human`/`other`; an
unrecognized token is rejected). `dirty` (bool) is written only by the
`run-mech` wrapper itself on a cap-hit/timeout/error record it emits on the
worker's behalf (never by `emit-done`'s CLI): `true` when the worktree had
uncommitted changes at the moment the wrapper wrote the record.

### `tasks/<task_id>.review.json` -- review worker verdict

A **review** worker writes its verdict to a **separate** file via
`$CORE emit-review` (never the impl `.done.json`, so a review verdict can never
clobber the completion record). `blocking_count` is the number of blocking
findings the reviewer classified; the merge gate rejects any non-zero count
even under an `approved` outcome:

```json
{
  "v": 1,
  "task_id": "PROJ-123",
  "workspace_id": "w9",
  "agent": "rev-proj-123",
  "phase": "review",
  "outcome": "approved|changes-requested",
  "reviewed_head_sha": "<40hex>",
  "blocking_count": 0,
  "findings_ref": "<path to full /code-review output>",
  "ts": "..."
}
```

The merge gate (`$CORE confirm-review --workspace <review_ws> --head-sha <sha>`)
is merge-ready only when ALL hold: `outcome == "approved"`; `blocking_count`
is 0; the record's `workspace_id` equals the dispatched review workspace
(provenance -- a foreign or older worker's record is rejected); and the task
record's dispatched `review_head_sha`, this record's `reviewed_head_sha`, and
current HEAD are all equal. `changes-requested`, any blocking finding, a
provenance mismatch, or a dispatched/reviewed/HEAD mismatch is never
merge-ready. `$CORE confirm-completion` takes the same `--workspace` provenance
check for the impl `.done.json`.

### `tasks/<task_id>.usage.json` -- interactive usage snapshots

Written by `$CORE record-usage` from the herdr-usage mod on each Stop of an
interactive worker; replaced per run, never appended, and not in `WATCH_DIRS`
or `BACKSTOP_DIRS`, so a write wakes nothing. Shape:
`{"v":1,"task_id":...,"runs":{<run>:{"launch_id","phase","agent","session_id",
"seq","ts","cost_usd_estimate","agents":{"main"|<agentId>:{input_tokens,
output_tokens,cache_read_input_tokens,cache_creation_input_tokens,turns}}}}}`.
The verb accepts a write only from the process the dispatcher recorded
(`runtime_pid`, `runtime_started_ns`) for the pane's current attempt, keeps at
most 64 runs, and exits 5 on a malformed file (`status` then shows
`{"error": "unreadable"}`; rename the file to recover). `$CORE usage-status`
reads it; `status` adds a `usage` fold per task. A run's `cost_usd_estimate`
must be null or a number from 0 to 1,000,000 (`USAGE_MAX_COST_USD`); anything
else is malformed. Both
verbs take `--personal` to select the personal state root, and the mod
forwards it when `HERDR_PERSONAL=1`.

### `tasks/<task_id>.spend.jsonl` -- mech spend ledger

Append-only, per-task, written only by `$CORE run-mech` (single writer, one
`start` line before the headless launch and one `end` line after it returns
or times out -- never by `emit-done` or the director). Read and folded
only by `$CORE status`.

```json
{"v": 1, "task_id": "PROJ-123", "workspace_id": "w1", "agent": "mech-proj-123", "launch_id": "mech-proj-123-20260901T200000Z", "kind": "start", "role": "mech", "model": "haiku", "ts": "2026-09-01T20:00:00Z", "max_turns": 40, "max_budget_usd": 2.0, "timeout_secs": 1800}
{"v": 1, "task_id": "PROJ-123", "workspace_id": "w1", "agent": "mech-proj-123", "launch_id": "mech-proj-123-20260901T200000Z", "kind": "end", "subtype": "success", "is_error": false, "num_turns": 12, "total_cost_usd": 0.83, "duration_ms": 45000, "models_used": ["haiku"], "downgrade": false, "errors": [], "model_attributable": false, "record_written_by": "worker", "git_ok": true, "exit_code": 0, "session_id": "<id>", "ts": "2026-09-01T20:05:00Z"}
```

Accepted-line rules (`valid_spend_line`; anything else is skipped, counted in
`skipped_lines`, never fatal): `v` must be the integer 1; `kind` must be
`start`/`end`; `task_id` must match the file's own task and `launch_id` must
be a non-empty string; an `end` line additionally requires `num_turns` (a
finite non-negative int) and `total_cost_usd` (a finite non-negative
number) to both be present. The `end` line also carries `errors` (list),
`model_attributable` (bool -- the within-role-fallback trigger, SKILL.md
section 4), and `git_ok` (bool -- whether the wrapper could read a trustworthy
HEAD/porcelain in the worktree at completion).

`$CORE status` folds each task's lines (`fold_spend`) into a `spend` object
(`usd`, `turns`, `launches`, `unknown_cost_launches`, `skipped_lines`) and
adds two summary keys alongside the per-task results: `_totals` (the same
keys summed across every task, plus `untracked_launches` -- non-`mech`
`workers[]` entries, which carry no ledger) and `_orphans` (a sorted list of
task ids with a `.spend.jsonl`/`.done.json` sidecar but no primary
`tasks/<task_id>.json` -- surfaced for human cleanup, never auto-adopted or
relaunched).

### `think/<think_id>.launch.json` -- deep-think liveness record

Written by `$CORE run-think`, create-exclusive (`O_CREAT|O_EXCL`; a
collision is exit 2, nothing else written), before the headless launch:

```json
{
  "v": 1,
  "think_id": "think-triage-20260904170000",
  "kind": "triage",
  "task_id": null,
  "repo_slug": "<slug>",
  "model": "fable",
  "effort": "high",
  "caps": { "max_turns": 15, "max_budget_usd": 3.0, "timeout_secs": 900 },
  "attempt": 1,
  "parent": null,
  "started": "2026-09-04T17:00:00Z",
  "pid": 12345
}
```

It carries the effective launch-time caps, so lost-detection and budget
math never depend on current config. A launch is **live** while its
`.launch.json` has no matching `.answer.json` and `started` is younger than
its own `caps.timeout_secs + 120s`; older is **lost**. `attempt` is `1` or
`2`; `parent` is the attempt-1 `think_id` (or `null`) -- attempt 2 (a
retry after a model-attributable failure) ties the two attempts into one
escalation for budget purposes. `think/.lock` is a repo-wide lock file held
(`fcntl.flock`, exclusive) by `run-think` from the liveness scan through the
daily-budget check to this file's create-exclusive write, released before
`claude` is launched. Validated whole on read (`valid_launch_record`): every
field typed and in range, `attempt`/`parent` consistent with the id suffix;
an invalid record is `corrupt` and `run-think` refuses (exit 4) while one
exists, since liveness cannot be judged.

### `think/<think_id>.answer.json` -- deep-think output contract

Written atomically by `$CORE run-think` (same-directory temp file, fsync,
`os.link`, temp removed on every path) in every outcome:

```json
{
  "v": 1,
  "think_id": "think-triage-20260904170000",
  "kind": "triage",
  "task_id": null,
  "repo_slug": "<slug>",
  "model": "fable",
  "effort": "high",
  "caps": { "max_turns": 15, "max_budget_usd": 3.0, "timeout_secs": 900 },
  "status": "answered|unanswered",
  "reason": null,
  "answer": {
    "recommendation": "...",
    "rationale": "...",
    "options": [],
    "confidence": "high"
  },
  "subtype": "success",
  "is_error": false,
  "num_turns": 6,
  "total_cost_usd": 1.12,
  "duration_ms": 184000,
  "models_used": ["claude-fable-5-1"],
  "downgrade": false,
  "model_attributable": false,
  "permission_denials": 0,
  "errors": [],
  "session_id": "<uuid>",
  "attempt": 1,
  "parent": null,
  "started": "2026-09-04T17:00:00Z",
  "ts": "2026-09-04T17:03:04Z"
}
```

`status: answered` requires `subtype: success` AND a `structured_output`
that passes `valid_think_answer` (required keys present, no extra keys at
either level, every type/enum/length bound honoured against the schema
restated in SKILL.md section 8, Deep-think escalation). Every other case is
`unanswered` with `reason` in `max_turns`/`max_budget`/`timeout`/
`no_answer`/`error` (`no_answer` = success without a valid structured
object); `answer` is `null` when unanswered. `downgrade`/`model_attributable`/
`errors` reuse the mech ledger's helpers verbatim. `attempt`/`parent` are
copied from the launch record.

### `_think` status object

`$CORE status` gains a top-level `_think` summary folded from
`think/*.launch.json` and `think/*.answer.json`:

```json
"_think": {"launches": 3, "answered": 2, "unanswered": 1, "usd": 1.52, "turns": 9,
           "usd_today": 1.52, "live": ["think-triage-20260904170000"],
           "lost": ["think-incident-20260903120000"], "corrupt": [], "skipped_files": 2}
```

`launches` counts launch records; `answered`/`unanswered` count answer files
by `status`; `usd`/`turns` sum non-null values; `usd_today` sums committed
spend over launches whose `started` falls in the current UTC day (the
daily-ceiling input, reservation semantics: numeric answer cost when one
exists, else the launch's reserved cap -- live, lost, unwritable-answer, and
null-cost runs all count at their cap, never double-counted); `live`/`lost`
list launch records with no answer, split by the launch-liveness rule above
using each record's own `timeout_secs`; unparseable or wrong-`v` files are
skipped and counted in `skipped_files`, never fatal. No per-task field.
`_think` cannot collide with a task id.

### `workspaces/<HERDR_WORKSPACE_ID>.json` -- reverse index

Read by the monitoring hook; written by the director via
`$CORE write-index`.

```json
{
  "task_id": "PROJ-123",
  "repo_slug": "github-com-org-repo-a1b2c3d4",
  "role": "impl"
}
```

`role` is one of `impl`, `review` (matches the worker's phase/role, not the
agent-name prefix directly). A `plan`-phase worker uses `impl` -- its lifecycle
hints are impl-like (`stopped`/`blocked`), not review; the plan-vs-implement
distinction lives in the task record's `workers[].phase`, not the index role.

### `workspaces/<HERDR_WORKSPACE_ID>.events.jsonl` -- per-workspace hint log

Append-only, **per-workspace**, written only by that workspace's hook
(single writer per file, so no cross-writer interleaving). The
director merges across files on read (`$CORE status`). See
`event-schema.md` for the event vocabulary and fold rule.

### `claude/contracts/<task_id>-contract.json` -- verification contract (worktree-local, untracked and ignored)

The only per-task artifact that lives in the task worktree rather than under
`STATE_ROOT`: written by the plan worker (or `mech-contract`), never
committed (ignored machine-wide by `git/.gitignore_global` and refused by
`planning_artifact_guard.py`), pinned by hash into the task record at
implement dispatch, executed by the `verify-contract` verb (worker gate,
pre-review gate, post-rebase merge gate -- SKILL.md sections 2, 4, and 6),
and frozen by the plan worker as `contract-<hex>.json` beside the frozen
PRD under `artifacts/<task_id>/<launch_id>/` (the director's
recovery source when the worktree copy is missing; a mech contract has none).

```json
{
  "v": 1,
  "task_id": "PROJ-123",
  "commands": [
    {
      "name": "core-tests",
      "run": "sh claude/hooks/herdr-orch.test.sh",
      "timeout_secs": 600
    }
  ]
}
```

Validation is fail-closed: `v` must be integer 1; `task_id` must match; 1-32
commands, each `{name, run[, timeout_secs 1-3600]}` with unique non-blank
names and no unknown keys. Commands run via `/bin/sh -c` from the worktree root with the
system grep first on PATH and `BASH_ENV` and `BASH_FUNC_*` dropped from the
environment, and must be repo-local, deterministic, and worktree-safe: no STATE_ROOT
writes, no machine-state mutation, no network, no secret echo. Full
requirements: the task's private PRD under `docs/superpowers/specs/` and the
authoring rules echoed in `brief-template.md`.

## Archive

`archive-task` moves one finished task out of the paths the director reads,
into `archive/<YYYY-MM>/`, under the owner fence:

    python3 "$CORE" archive-task --repo-slug <slug> --session <id> --fence <fence> --task-id <task>

It never deletes, copies or rewrites a file. Each entry is renamed to the
same relative path below the month directory. Move order: `tasks/<task>.json`
first; `artifacts/<task>/`; every other `tasks/<task>.<suffix>` sidecar;
then, per claimed workspace, its `.events.jsonl`, `.wake.json`,
`.wake.jsonl` and last its `.json` index. A workspace is claimed only when
its live index names the task; an archived index never claims, and a
workspace id another task reused stays.

It moves nothing and prints `refused <task> reason=<code>` (exit 1) on the
first failing check: `already-archived` (a live and an archived record, or
archived records in two months), `not-found`, `unreadable`, `not-terminal`
(status not `merged`, `abandoned` or `failed`), `teardown-blocked`,
`worktree-present` (the task's or any worker's worktree path exists),
`poll-unavailable`, `workspace-listed` (herdr lists any of the task's
workspaces), `destination-exists`, `unexpected-type`. Success prints
`archived <task> archive/<YYYY-MM> files=<n>`.

For a `merged` task, when herdr itself was polled (no override files) and
`workspace-listed` is the only refusal, `archive-task` closes the task's
emptied herdr workspace under the held fence, then polls again and
archives. A workspace is closed only when herdr's checkout for it is the
task worktree, no agent sits in its panes, and every pane is an idle
shell. Otherwise it prints
`refused <task> reason=workspace-listed workspace=<ws> kept=<why>` (exit 1)
and moves nothing. The `kept` codes: `other-worktree` (checkout is not the
task worktree, or herdr could not say), `live-agent` (an agent in a pane,
or a malformed agent row), `busy-pane` (a non-shell foreground process or
failed inspection), `malformed-pane` (a pane row herdr cannot place, or no
pane row for the workspace at all), `changed` (the pre-close re-check found a difference),
`close-failed` (the close raised; a re-run polls fresh). `abandoned` and
`failed` tasks never close a workspace.

The month is the one holding the archived record, else the current UTC
month; the record moves first, so an interrupted run finishes in the same
month. Every call replans from disk, so a call after an interruption of
the process moves whatever is left (`files=0` when nothing is). Host power
loss is outside that guarantee: no fsync, no ordering claim. `checkin`,
`status` and `present-task` list only `tasks/` and `workspaces/`, so they
skip the archive. `status --archived` lists it, read-only:
`{"<task>": {"status": "<status>", "archive": "<YYYY-MM>"}}`. `/post-merge`
reads an archived ledger, findings file or ship report at the same relative
path under `archive/*/`.

`/post-merge` director mode archives the task at the end of teardown and
reports a refusal as deferred. One-time backfill, run by the director by
hand, safe to rerun; the archived ids finish any interrupted run:

```sh
{ python3 "$CORE" status --repo-slug <slug> \
    | python3 -c 'import json,sys; [print(k) for k, v in json.load(sys.stdin).items() if not k.startswith("_") and v.get("status") in ("merged", "abandoned", "failed")]'
  python3 "$CORE" status --repo-slug <slug> --archived \
    | python3 -c 'import json,sys; [print(k) for k in json.load(sys.stdin)]'
} | sort -u | while read -r t; do
  python3 "$CORE" archive-task --repo-slug <slug> --session <id> --fence <fence> --task-id "$t" || true
done
```

## Lesson ledger

`tasks/<task_id>.lessons.md` holds the rule lessons and harvest notes for one
task (SKILL.md section 4, Lesson harvest); lessons that name a fixable defect
go to todos instead. The transition verbs write every line here through
`append-lessons`; the director files a defect line in its todo as well. Only the director writes it, by convention and only while
it holds the owner fence, at the check-in that reads a completion record or a
review findings file and in the turn it handles friction itself. The file is
append-only: each batch is one shell append (`>>`) of a
`## <UTC timestamp> <source>` header and its lines, and it is never rewritten,
so an interrupted append can only leave a truncated last line. Readers use
three kinds of line: the batch header, a lesson line that starts with the
`LESSON:` prefix and a `[<task_id> <phase>]` tag, and a note
`no LESSON line found (<source>)`; they ignore any other line. A lesson line
already present is not appended again. `/post-merge` step 1 reads the ledger
before teardown, as unverified candidates; teardown does not remove it, and
`archive-task` later moves it under `archive/<YYYY-MM>/tasks/` (see
Archive). It is
machine-local, never committed, and invisible to the core's record and orphan
scans, which key on `.json` and `.jsonl` suffixes.

```mermaid
flowchart LR
  w[plan, implement, repair, mech worker] -- lines in the emit-done message --> pane[pane text]
  r[reviewer] -- Lessons section --> f[findings.md]
  s[ship worker] -- Lessons section --> sm[ship.md]
  d[director friction] --> h
  pane --> h{check-in harvest}
  f --> h
  h -- fixable defect --> todo[owning or new todo]
  h -- rule or note --> led[tasks/task_id.lessons.md]
  led --> pm[/post-merge step 1/]
  f --> pm
  sm --> pm
  todo -- task's own todo file --> pm
  pm -- admission filter, cap, confirm --> al[agent-lessons.md]
  pm -- hookable --> ht[hook todo]
```
