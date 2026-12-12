# Plans

When creating or entering plan mode:

1. Check current branch for Jira ticket: `git branch --show-current | grep -oE '[A-Z]+-[0-9]+'`
2. If Jira ticket found:
   - Name plan file: `~/.claude/plans/<JIRA-KEY>-<topic-slug>.md` (e.g., `PROJ-123-add-widget.md`)
   - Start plan with header:

     ```
     # <JIRA-KEY>: <Ticket Summary>

     Jira: $JIRA_URL/browse/<JIRA-KEY>
     Branch: <branch-name>

     ## Summary
     ...
     ```

3. If no Jira ticket: use default random naming
