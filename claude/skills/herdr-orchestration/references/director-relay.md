# Director relay

Send one line of owner direction from this repository's director to another
repository's director in the same account. Plain cross-session messages stay
wake-only; only this verb (and the CEO's `ceo-relay`) writes a relay.

## Verb

```bash
printf '%s\n' "<one line, 1-500 characters>" | python3 "$CORE" director-relay \
  --repo-slug <own slug> --session <id> --fence <n> --to <target slug> [--task <id>]
```

Fenced like `take-relay`. Scope is the target's whole repository, or one task
with `--task`. There is no `--ask` scope. The target is looked up in the
sender's own state root, so only directors of the same account are reachable.

## Procedure

1. Run the verb. With no approved draft it registers one, prints the
   instructions and `relay: <target> not-approved draft=<hash>`, writes
   nothing, and exits 3.
2. Ask the owner once with `AskUserQuestion`: the printed line in the question
   body, one option `Post the relay (draft <hash>)`, one `Skip (skip draft <hash>)`.
3. On the post answer, rerun the identical command. It spends the draft,
   appends one record to the target's `relays.jsonl` with
   `"via": "director:<own slug>"`, sends the `ceo-notice` wake, and prints
   `relay: <id> <target> <wake reason>`.

While the owner is away, queue the question (`away-mode.md`) instead of asking.

## Output and exit codes

- `0`: relayed, or `relay: <id> <target> already-pending` / `already-taken`.
- `1`: `own-repo` (`--to` is `--repo-slug`), `not-a-repo`, `unreadable-relays`,
  or `owner: stale-fence`. Nothing is written.
- `2`: invalid text (empty, over 500 characters, more than one line) or task id.
- `3`: `not-approved`. An approval for a different line stays unspent.

## Target side

The target's check-in prints `relay <id> scope=<scope> text=<text>`. It takes it
with `take-relay --id <id>`; the decision's `via` is `director:<sender slug>`.
Dedupe is by target repository, scope and text, as for `ceo-relay`.
