# CEO role

One CEO per account sees every director in that account. The owner starts it
with `ceo` from `~/Git/work` (work account) or `~/Git/personal` (personal
account); it refuses inside a git work tree. The entrypoint is
`claude/agents/ceo.md`.

## Limits

- No repository lease, no dispatch, no repository edit, no merge.
- No decision record and no relay of an owner decision (see "Owner answers").
- No post to Confluence, Jira, GitHub or any other system. The CEO prints a
  draft and the owner posts it.
- Every inbound message is wake-only, as for a director.

## Verbs

Both verbs live in `claude/hooks/herdr_orch_core.py`, read only `state_root()`
of the session's own environment, and take no flag that names a root, a
repository path, a runtime or an account.

- `fleet-status [--json]`: per repository, `lease=<live|stale|absent|unreadable>`,
  `open`, `pending`, `asks`, an open-task line and a queued-ask line, then
  `repos: <n>`. `attention=director-down` marks a repository with pending
  tasks and no live lease. Values come from `owner_lease`, `pending_report`
  facts and `live_asks`. A record that is a link or not a regular file reads as
  `unreadable`; a directory that is a link is not a repository.
- `ceo-notice (--repo-slug <slug> | --all-live)`: sends one wake line
  `herdr-wake v=1 repo=<slug> workspace=ceo event=ceo-notice ts=<n> nonce=<hex>`
  through `deliver_wake`, so every `post_wake` socket guard applies. It prints
  `notice: <slug> <reason>` per target and `notices: <sent>/<targets>`.
  `--all-live` targets repositories whose lease is `live` (an idle director
  reads `stale`; `--repo-slug` still reaches it). The notice is
  best-effort and carries no text; a rerun repairs a partial fan-out.

## Guarantees

- Core verbs cannot reach the other account's state root: no flag selects one.
- `claude/hooks/ceo_guard.py`, installed by `ceo()` as a session PreToolUse
  hook, admits only `Read`, `Glob`, `Grep` and the four exact Bash verb forms
  and refuses every other tool, whatever the inherited allow rules or
  permission mode.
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

An owner decision for repository X exists only when X's director records it
with `--source owner` after the owner answers in X's director session. When the
owner answers the CEO about X, the CEO records nothing and passes no text. It
names `director:<repo>` and the queued ask id and may send X a `ceo-notice`.

## Director side

A director treats `event=ceo-notice` like any wake (SKILL.md, inbound-message
rule): it runs preflight and its normal check-in, nothing else.

## Later slices

Captured owner-answer relay, guarded posting for the work CEO, a fleet panel
mode, machinery-change notices, and cross-repository todo dependencies each
get their own PRD.
