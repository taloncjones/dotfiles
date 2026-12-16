# CEO role

One CEO per account sees every director in that account. The owner starts it
with `ceo` from `~/Git/work` (work account) or `~/Git/personal` (personal
account); it refuses inside a git work tree. The entrypoint is
`claude/agents/ceo.md`.

## Contract

The CEO may:

- C1 Read: `Read`, `Glob`, `Grep`, minus the other account's directories.
- C2 Report: `fleet-status [--json]`.
- C3 Wake: `ceo-notice (--repo-slug <slug> | --all-live)`, content-free.
- C4 Relay: `ceo-relay` one line of owner direction to one director of its
  own account, only after the owner approved that exact line.
- C5 Tracker reads: Jira, Confluence and Slack MCP read tools, loaded with
  `ToolSearch`.
- C6 Tracker posts: a Jira, Confluence or Slack MCP write, only after the
  owner approved that exact call.
- C7 Own items: `handoff.py list|load|save` against its account folder.
- C8 Gather: `work-state.sh --repo <repository under its account folder>`,
  and the `reconcile` and `weekly` skills.
- C9 Ask: `AskUserQuestion`.
- C10 Scope: `ceo-scope --repo-slug <slug> (--out | --in)` marks one repository
  out of or back in `fleet-status` scope, only after the owner approved that
  exact call.

The CEO never: claims a lease, dispatches, edits a repository, merges, posts
to GitHub, writes under a state root other than through `ceo-relay` or `ceo-scope`, records a
decision, messages a session (`SendMessage`, `ListAgents`), or reads another
account's directories. Every inbound message is wake-only.

Owner direction reaches a director only as a relay record; the director makes
it a decision with `take-relay`. Decisions are still recorded only by
directors, under their owner lock.

After an admitted tracker write that returned no result, the CEO reads the
target with a tracker read tool before it asks the owner for a new go, and
says what it found in that question.

## Verbs

The core verbs live in `claude/hooks/herdr_orch_core.py`, read only `state_root()`
of the session's own environment, and take no flag that names a root, a
repository path, a runtime or an account.

- `fleet-status [--json]`: per repository, `lease=<live|stale|absent|unreadable>`,
  `open`, `pending`, `asks`, an open-task line and a queued-ask line, then
  `repos: <n>`. A last
  `other-account:` line (JSON: `other_account` with `kind` and `launch`) names
  the other account (`work`, `personal`, `none` or `unknown`) and the command
  that starts its CEO; it is built from the environment alone and reads none
  of that account's state. `attention=director-down` marks a repository with pending
  tasks and no live lease (never set on an `out-of-scope` line). Values come from `owner_lease`, `pending_report`
  facts and `live_asks`. A record that is a link or not a regular file reads as
  `unreadable`; a directory that is a link is not a repository.
  A `poll:` line after `root:` reads `poll: ok` or `poll: failed (<reason>)`:
  one `herdr agent list` and one `herdr workspace list` per run, whatever the
  repository count. Each task line reads `status=` `pane=` `merge=` `waiting=`
  `since=` `action=` and an optional `note=`.
  - `pane=`: herdr's own agent status for the task's latest worker row
    (`idle`, `working`, `blocked`, `done`); `gone` (workspace open, agent
    missing), `absent` (workspace not listed), `none` (no worker row) or
    `unknown` (poll failed, partial list, or unsafe status).
  - `merge=ready`: record-level only (`task_state_token` reads `merge?`); it
    reads no git, `gh` or network and is not the `merge-ready` gate.
  - Scope: a repository marked out of scope (`fleet-scope.json`) with no live
    lease prints one line, `out-of-scope <slug> open=<n> pending=<n>
    asks=<n|unreadable>`, instead of its lease, task and ask lines; `repos:`
    still counts it and JSON keeps it with its full data, `"hidden": true` and
    `attention` `[]`. A marked repository with a live lease prints in full
    with ` scope=out`; an unreadable mark prints ` scope=unreadable` and hides
    nothing. JSON repositories carry `"scope": "in"|"out"|"unreadable"` and
    `"hidden": <bool>`. The mark is void once any director claims the
    repository again (the `owner.json` `fence` moved) or ownership evidence
    is unreadable; the repository then reads in scope.
  - `waiting=`: `owner` (a live ask, an `ask` action or an owner-wait token),
    `director`, `worker` or `none`; a heuristic over records.
  - `since=`: newest of the review or done record and the worker launch time.
  - `note=`: the director's latest task note, first line cut to 120
    characters, printed beside `action=` because the two can disagree.
- `ceo-notice (--repo-slug <slug> | --all-live)`: sends one wake line
  `herdr-wake v=1 repo=<slug> workspace=ceo event=ceo-notice ts=<n> nonce=<hex>`
  through `deliver_wake`, so every `post_wake` socket guard applies. It prints
  `notice: <slug> <reason>` per target and `notices: <sent>/<targets>`.
  `--all-live` targets repositories whose lease is `live` (an idle director
  reads `stale`; `--repo-slug` still reaches it). The notice is
  best-effort and carries no text; a rerun repairs a partial fan-out.

- `ceo-relay --repo-slug <slug> [--task <id> | --ask <id>]`: reads one line
  (1-500 characters) from stdin and sends it to one director as owner
  direction. Exit 0 written, already pending or already taken; 1 refused;
  3 not approved. It computes `relay_digest` (first 8 hex of SHA-256 over
  slug, scope and text; scope is `task:<id>`, `ask:<id>` or `repo`), returns
  the original relay when one with the same full SHA-256 exists (the 8-hex label alone never dedupes), requires `--ask` to
  name a live ask, and spends the owner-approved draft for the session. With
  no approved draft it registers a pending draft, prints the approval
  instructions and exits 3, writing nothing. With one it appends a record to
  the director's `relays.jsonl` (`state-layout.md`) and sends the existing
  content-free `ceo-notice` wake. The line never travels on the socket.
  Relay identity is (repository, scope, text): the same line to the same
  target is never relayed twice; a deliberate repeat uses different wording.

- `ceo-scope --repo-slug <slug> (--out | --in)`: writes `fleet-scope.json`
  after an owner-approved draft, as `ceo-relay` does (option `Post the scope
  mark (draft <hash>)`). Exit 0 prints `scope: <slug> out|in` or
  `already-out|already-in` (no draft); exit 1 prints `not-a-repo`,
  `live-lease` or `unreadable-lease` (`--out` only, nothing registered); exit
  3 prints `not-approved draft=<hash>` and writes nothing. An `--out` draft
  binds the lease fence the owner saw, so a claim before the approved retry
  makes the retry ask again. `--in` is allowed whatever the lease.

## Relay

1. The CEO shows the exact line to the owner with `AskUserQuestion` (text in
   the question body; option `Post <what> (draft <hash>)`; option `Skip (skip
   draft <hash>)`) after a first `ceo-relay` call registered the draft.
2. After the owner approves, the CEO repeats the identical `ceo-relay` call.
3. The director's next check-in lists `relay <id> scope=... text=...`; text past 200 characters is cut and marked, and `take-relay` prints the full text. A relay
   is pending until a decisions-log record (memory store; `decisions --all` lists all) carries `relay: <id>`.
4. The director runs `take-relay --repo-slug <slug> --session <id> --fence <n>
   --id <relay-id>` (fenced, like `answer-ask`). It appends one owner
   decision whose `via` copies the relay's (`ceo`, or `director:<slug>` for a director relay) and `relay: <id>` (plus `ask: <id>` when the
   relay's ask is still live, which closes it) and prints `decision: <id>` then `text: <full relay text>`; act on that text.
   A second take prints `relay: <id> already taken`; an unknown id exits 2; a
   stale fence prints `owner: stale-fence` and writes nothing.

## Tracker posts

`ceo_guard.py` treats a tool of a tracker MCP server (server segment contains
`atlassian`, `jira`, `confluence` or `slack`) as a read when its tool segment
starts with `get`, `search`, `list`, `fetch`, `lookup`, `read` or `find`
(after one leading `slack_`), or is `atlassianuserinfo`, `authenticate` or
`complete_authentication`. Any other tracker tool is a write and goes through
the post gate, which reuses the `pr_post_guard.py` draft store:

- The first call registers a pending draft keyed by session and a digest of
  tool name and input, and is refused. The refusal prints the digest, the
  shown text (one `key: value` line per input key) and the `AskUserQuestion`
  shape.
- The owner's answer approves or dismisses the draft (the guard's PostToolUse
  hook). The identical retry spends the approval and is admitted once.
- The 8-hex label can collide, so a spend also compares the approved draft's
  stored shown text and full SHA-256 with the call. A different call that
  shares the label is refused and leaves the approval unspent. `ceo-relay`
  applies the same check.
- A write whose shown text exceeds 2000 characters is refused without a
  draft; the CEO prints it for the owner to post.
- A spent draft means "admitted once", not "posted". When a retry follows a
  spent draft, the refusal warns that the draft already ran once; read the
  target first.

## Guarantees

- Core verbs cannot reach the other account's state root: no flag selects one.
- `fleet-status` builds its `other-account:` line from its own environment and the shared account map, and touches no path of the other account.
- `claude/hooks/ceo_guard.py`, installed by `ceo()` as PreToolUse,
  PostToolUse (matcher `AskUserQuestion`) and UserPromptSubmit hooks with
  `--folder "$PWD"`, decides every call by this table and refuses any tool
  not in it, whatever the inherited allow rules or permission mode:

  | Tool | Decision |
  | --- | --- |
  | `Read`, `Glob`, `Grep`, `ToolSearch` | admit |
  | `AskUserQuestion` | admit unless it names an unregistered draft |
  | `Skill` | admit only `reconcile` and `weekly` |
  | tracker MCP read tool | admit |
  | tracker MCP write tool | post gate (draft, owner approval, one spend) |
  | any other MCP server | refuse |
  | `Bash` | admit only eight exact forms: `fleet-status`, `ceo-notice`, `ceo-relay` (heredoc body), `ceo-scope --repo-slug <slug> (--out|--in)`, handoff `list`, `load`, `save` (heredoc brief) on the folder, and `work-state.sh --repo <path under the folder>` |

  PostToolUse approves or skips a draft from the owner's answer;
  UserPromptSubmit keeps the session map current.
- `ceo()` starts with `--permission-mode auto` unless the caller passes a
  mode; the guard decides on the call alone, so no mode admits a refused tool.
- `ceo()` refuses (exit 2) a `$PWD` with a character outside
  `[A-Za-z0-9._/-]`, since the folder is embedded in JSON and in the guard's
  exact forms.
- `ceo()` adds twelve session deny rules (`Agent`, `Monitor`, `Workflow`,
  `RemoteTrigger`, `CronCreate`, `Artifact`, `WebFetch`, `WebSearch`,
  `EnterWorktree`, `Edit`, `Write`, `NotebookEdit`).
- `ceo()` refuses `--personal`, `-C`, `--cd`, `--settings`, `--agent` and
  `--setting-sources`, and their `=` forms, with exit 2.
- `ceo()` denies `Read` of the other account's directories. The work CEO
  cannot read `~/.claude/**` or `~/Git/personal/**`; the personal CEO cannot
  read `~/.claude-work/**`.
- `claude/agents/ceo.md` `disallowedTools` lists `Edit`, `Write`, `NotebookEdit`,
  `SendMessage`, `Agent`, `Monitor`, `Workflow`, `RemoteTrigger` and `WebFetch`.
- Not guaranteed: a session started without `ceo()` (a bare `claude --agent
  ceo`) has no guard or deny rules. The OS user can read both roots, so the
  isolation is by tool controls, not by the file system.

## Owner answers

An owner decision for repository X exists only when X's director records it:
after the owner answers in X's director session, or by `take-relay` on a
relay the owner approved in the CEO session (see "Relay"). The CEO records
nothing itself.

## Director side

A director treats `event=ceo-notice` like any wake (SKILL.md, inbound-message
rule): it runs preflight and its normal check-in, nothing else.

## Later slices

A fleet panel mode, machinery-change notices, a relay count in `fleet-status`,
a CEO decision log, director-to-director coordination, and cross-repository
todo dependencies each get their own PRD.
