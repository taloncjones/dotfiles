# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository Overview

Personal dotfiles for macOS and Linux. Manages shell config, git, SSH, VS Code settings, and Claude Code configuration via symlinks.

## Commands

```bash
./bootstrap.sh              # Full install (or ./install/install.sh directly)
./bootstrap-cloud.sh        # Claude-only setup for ephemeral cloud containers
update                      # Update dotfiles and dependencies (alias)
update --ai                 # Refresh only the Claude/Codex layer (no sudo/brew/vscode)
reload                      # Replace the shell with a fresh login zsh (alias; re-reads .zshenv)
setup-claude                # Add CLAUDE.md/.claude to .git/info/exclude in any repo
bin/dotfiles-test-env sh <suite>  # Run one suite or check with the herdr pane env scrubbed
```

**Tests from a herdr pane:** run `bash bin/dotfiles-tests` for every suite,
or `bin/dotfiles-test-env CMD...` for one suite or contract check (e.g.
`bin/dotfiles-test-env sh zsh/codex-account.test.sh`). Both scrub the pane
environment (`HERDR_*`, account selectors, `BASH_ENV`, gh tokens, the gh-shim
`PATH` entry) and keep `HOME`, `TMPDIR` and the cwd. Never hand-write an
`env -u` list.

**Cloud sessions:** claude.ai/code containers are ephemeral. No plugin is
declared or installed in a cloud session any more (Superpowers is retired,
2026-09, like ECC). The repo SessionStart hook
(`.claude/hooks/session-start.sh`, gated on `CLAUDE_CODE_REMOTE`, matcher
`startup|resume`) runs `bootstrap-cloud.sh` to symlink the `~/.claude` assets,
reconcile `settings.json` from the template, and set the personal git author.

Project threads run no repo hooks, so that bootstrap never happens there. They
get the short rules in `claude/cloud-instructions.md` instead, from this
**Setup script** on the cloud environment (runs before launch; the result is
cached for about two days, so a rule edit on `main` can take that long to
arrive):

```bash
#!/bin/bash
# Personal rules for cloud sessions: claude/cloud-instructions.md in taloncjones/dotfiles
mkdir -p ~/.claude
curl -fsSL --retry 3 --max-time 30 -o ~/.claude/CLAUDE.md.tmp \
  https://raw.githubusercontent.com/taloncjones/dotfiles/main/claude/cloud-instructions.md \
  && mv ~/.claude/CLAUDE.md.tmp ~/.claude/CLAUDE.md || true
```

Do not use `bootstrap-cloud.sh` as the Setup script of a shared environment: it
puts the Mac's hooks, permissions and model choice into every repository's
sessions, and the global instructions point at herdr and Codex, which are not
there. Keep `cloud-instructions.md` self-contained, and update it when a rule
it condenses changes in `global-instructions.md` or `operating-principles.md`.

Custom base images are unsupported; the snapshot is the equivalent.

## Architecture

Install flow, symlink and seed targets, the hook catalogue, and the Codex
plugin and Herdr notes live in
`.claude/skills/dotfiles-architecture-contract/references/install-layout.md`.
Read it before changing any of them, and update it in the same change.

- `settings.json` is seeded and reconciled from `claude/settings.json.tmpl`, never symlinked.
- `claude/agents/` is whitelist-tracked; installers must not write into it.
- Personal Claude launches keep `CLAUDE_CONFIG_DIR` unset; never hardcode an account-to-directory map.
- Never run `herdr integration install claude` (or `codex`) on a dotfiles-managed machine.
- Never commit credentials or copy a token into a tracked file.

## Code Standards

- Shell scripts: `#!/usr/bin/env bash` or `#!/bin/zsh`
- Platform detection: `if [[ $(uname) == "Darwin" ]]; then`

## Commits

Format: `<scope>: <summary>` (imperative mood, <75 chars)

Examples: `zsh: Add geoip lookup function`, `install: Fix Brewfile path`
