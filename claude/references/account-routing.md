# Account Routing

- Set `export CLAUDE_PERSONAL_ONLY=1` in `~/.zshenv.local` on a personal-only
  machine. Leave it unset on a work machine that uses both Claude accounts.
- A checkout or canonical repository owner under `~/Git/personal` selects
  `~/.claude`, even with inherited work-account settings or an external
  linked worktree. Shared dotfiles never carry machine account credentials.
- Work repositories default to the work account. `claude --personal` may use personal quota there; account guards must
  allow this deliberate override. Default personal subprocesses unset
  `CLAUDE_CONFIG_DIR`; an explicit `~/.claude` may select a different
  authentication namespace.
- Capture the intended account before moving to a temporary review directory.
  Apply its explicit environment mapping to headless workers and partner
  reviewers, including removal of `CLAUDE_CONFIG_DIR` for native personal auth.
