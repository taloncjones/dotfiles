# Jira

Applies wherever a ticket is created (manually, `/start`, or `reconcile` backfill).

**Titles are executive-summary-friendly — skimmable at a glance; the description holds the detail.**

- Plain-language **outcome or impact**, not implementation. Lead with the result.
- Imperative or short noun phrase, ~6-10 words.
- No codenames, filenames, function names, error/fault codes, or unexpanded
  abbreviations in the title. Those belong in the description.
- Same title for the ticket and its PR where practical.

```
GOOD:
  Fix dropped messages on the device bus
  Add operating mode for shared resources
  Stop flash race during firmware update

AVOID:
  svc: NewMode in Handler::tick()
  fault-code trace + sensor error at threshold
  flash race (component-A != component-B)
```

**Descriptions link everything — no plain-text references.**

- Markdown-link every issue key (`[PROJ-###]($JIRA_URL/browse/PROJ-###)`)
  and every PR (`[repo #123](https://github.com/<org>/<repo>/pull/123)`,
  org/repo from `git remote get-url origin`). The editor does not
  auto-link plain text.
- Every ticket named in a Related/blocks context also gets a real Jira
  issue link, created in the same batch as the ticket: Blocks for
  ordering dependencies (inward = blocker, outward = blocked), Relates
  for context. At creation time, never as a fixup pass.
