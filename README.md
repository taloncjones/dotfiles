# dotfiles

Personal dotfiles for managing development environment configuration across macOS and Linux systems.

## Features

- **ZSH configuration** with oh-my-zsh, custom theme, and plugins
- **Git configuration** with fail-loud identity routing for personal/work contexts
- **SSH configuration** with 1Password integration and pinned per-context keys
- **VS Code settings** and keybindings
- **Homebrew packages** managed via Brewfiles
- **Custom utilities** and shell functions
- **CLAUDE.md template system** for Claude Code projects

## Quick Start (Fresh Mac)

1. **Install Xcode Command Line Tools** (required for `git`):

   ```bash
   xcode-select --install
   ```

   A dialog will appear — click **Install** and wait for it to finish.

2. **Clone the repo** (use HTTPS since SSH keys won't exist yet):

   ```bash
   git clone https://github.com/taloncjones/dotfiles.git ~/Git/personal/dotfiles
   ```

3. **Run bootstrap:**

   ```bash
   cd ~/Git/personal/dotfiles
   ./bootstrap.sh
   ```

4. **Set up work identity** (writes machine-local files not tracked in the repo):

   ```bash
   identity-setup
   ```

   This wizard writes `~/.gitconfig-work`, `~/.ssh/id_ed25519_work.pub`, and
   `~/.ssh/config_local`. Skip if you only use the personal identity.

5. **No remote switch needed:** once the 1Password SSH agent is configured,
   pushes route over SSH automatically — `url.insteadOf`/`pushInsteadOf` in
   the identity includes rewrite `github.com` remotes to the pinned SSH
   aliases, so the HTTPS clone URL is fine to keep.

> **Note:** You can clone the repo to any directory — the install scripts dynamically resolve paths, so symlinks will work regardless of location.

### What bootstrap does

The install script will:

1. Install Homebrew (if not already installed)
2. Install all packages from Brewfiles
3. Install oh-my-zsh and plugins
4. Create symbolic links to configuration files
5. Seed machine-local identity files from templates (first install only)
6. Set macOS defaults (macOS only)

#### Install Flow

```mermaid
flowchart TD
    A[bootstrap.sh] --> B[install/install.sh]
    B --> C{Platform?}

    C -->|macOS| D[macos/macos.sh]
    D --> D1[Install Homebrew]
    D1 --> D2[Brewfile.rb packages]
    D2 --> D3[VSCode extensions]
    D3 --> D4[Xcode CLI tools]

    C -->|Linux| E[linux/linux.sh]
    E --> E1[apt packages]
    E1 --> E2[Install Linuxbrew]
    E2 --> E3[Brewfile.rb packages]

    D4 --> F[oh-my-zsh + plugins]
    E3 --> F

    F --> G{Platform?}
    G -->|macOS| H[macos/link.sh]
    G -->|Linux| I[linux/link.sh]

    H --> J[macos/defaults.sh]
    J --> K[common/zsh.sh]
    I --> K

    K --> L[Set Homebrew ZSH as default]

    subgraph "Symlinks"
        H --> H1[zsh, git, ssh, vscode, zed, claude]
        I --> I1[zsh, git, ssh, claude]
    end
```

### Post-Installation Steps

#### 1. 1Password CLI Integration (Optional)

To enable 1Password shell plugin integration:

1. Open 1Password app
2. Go to Settings → Developer
3. Enable "Use the SSH agent"
4. Enable "Integrate with 1Password CLI"

This will create `~/.config/op/plugins.sh` which is automatically sourced by `.zshrc`.

#### 2. Reload Shell

```bash
exec zsh
```

Or log out and log back in to activate Homebrew ZSH.

#### 3. Verify Installation

```bash
# Check which ZSH is running
which zsh
# Should show: /opt/homebrew/bin/zsh (macOS ARM) or /usr/local/bin/zsh (macOS Intel)

# Check dotfiles environment variable
echo $DOTFILEDIR
# Should show the path to this repository

# Verify identity chain
identity-doctor
```

## Directory Structure

```
dotfiles/
├── install/          # Installation scripts
│   ├── common/       # Platform-agnostic (Brewfile, ZSH setup, shared linking)
│   ├── macos/        # macOS-specific (apps, defaults, linking)
│   └── linux/        # Linux-specific (packages, linking)
├── zsh/              # ZSH configuration
│   ├── .zshrc        # Main ZSH config
│   ├── .zprofile     # ZSH profile
│   ├── aliases.zsh   # Shell aliases
│   ├── claude-account.zsh # claude() account wrapper (sourced by .zshenv)
│   ├── functions.zsh # Shell functions
│   ├── scripts/      # Modular utility scripts
│   └── theme.zsh     # Custom theme
├── git/              # Git configuration
│   ├── .gitconfig    # Main config; no [user] block (useConfigOnly + includeIf routing)
│   ├── hooks/        # Global git hooks (symlinked to ~/.config/git/hooks)
│   │   └── post-checkout  # Hydrates .todos/ and .planning/ into new worktrees
│   ├── personal/     # Personal git identity (tracked)
│   │   └── .gitconfig-personal
│   └── work/         # Work git identity template (machine-local; never tracked)
│       └── .gitconfig-work.tmpl
├── vscode/           # VS Code settings and extensions
├── zed/              # Zed settings (account-pinned Claude agent entries)
├── ssh/              # SSH configuration
│   ├── configs/      # SSH config files (main config + personal/work includes)
│   │   └── agent.toml  # 1Password agent template (seeded machine-local on install)
│   └── keys/         # Personal public key only (work key is machine-local)
│       └── id_ed25519_personal.pub
├── ghostty/          # Ghostty terminal config
├── bin/              # Custom utility scripts
│   ├── dotfiles-repair  # Bring an older machine back to a known-good state
│   ├── identity-doctor  # Verify the full identity chain (also: git identity)
│   ├── identity-setup   # Interactive wizard to write machine-local work identity
│   └── setup-claude     # Add CLAUDE.md/.claude to .git/info/exclude in any repo
├── claude/           # Claude Code configuration
│   ├── global-instructions.md  # Global instructions (installed as ~/.claude/CLAUDE.md)
│   ├── references/         # On-demand detail the global instructions point at
│   ├── settings.json.tmpl  # Settings template (seeded to ~/.claude/settings.json on first install)
│   ├── commands/           # Custom slash commands
│   └── hooks/              # Pre/post tool hooks
├── codex/            # Codex (OpenAI CLI) configuration
│   ├── AGENTS.md     # Repo-owned Codex workflow policy
│   ├── hooks/        # Codex PreToolUse hooks
│   └── skills/       # Native review and Herd adapters
├── LICENSE           # MIT license
└── NOTICE            # Third-party attributions
```

Two directory pairs in this tree differ only by a leading dot, and the dot
means something specific: `claude/` is the SOURCE of the global Claude Code
config, symlinked out to `~/.claude/` and `~/.claude-work/` (CLAUDE.md,
hooks, skills, commands, rules, references, contracts) so every repo you open picks it
up; `.claude/` is this repo's own PROJECT-level Claude config, read only
when the dotfiles repo itself is open (the committed `settings.json`, which
pins Superpowers off since its retirement, `hooks/session-
start.sh`, and the `dotfiles-*` skills, plus untracked session state).
Likewise `vscode/` holds the global VS Code settings, keybindings, and
extensions that `link.sh` installs into the user profile, while `.vscode/`
holds workspace settings applied only when this repo is open in the editor.
Rule of thumb: the dotted directory is config for tools working in this
repo; the undotted directory is config this repo installs onto the machine.

## Key Commands

### Dotfiles Management

```bash
# Navigate to dotfiles directory
dotfiles

# Update dotfiles and dependencies
update

# Refresh only the Claude/Codex layer (no sudo/brew/vscode)
update --ai

# Reload ZSH configuration
reload
```

### Shell Utilities

```bash
# List all available aliases
aliaslist

# List all available functions
functionlist

# Extract any compressed archive
extract file.tar.gz

# Show file/directory size
fs ~/Documents

# Show file permissions
permissions file.txt
```

### Claude Code Project Setup

```bash
# In any git repo: add CLAUDE.md and .claude/ to .git/info/exclude
setup-claude
```

This keeps Claude configuration local to your machine without polluting the repo's `.gitignore`.

### Identity Routing

Git and SSH identity is split between a tracked personal config and machine-local work config. Neither employer names nor work keys are stored in the repo.

**How it works:**

- `~/.gitconfig` has no `[user]` block. `user.useConfigOnly = true` makes git refuse to commit (with a clear error) in any repo outside `~/Git/personal` and `~/Git/work` rather than silently guessing.
- `includeIf "gitdir/i:~/Git/personal/"` loads `~/.gitconfig-personal` (tracked). `includeIf "gitdir/i:~/Git/work/"` loads `~/.gitconfig-work` (machine-local, seeded from `git/work/.gitconfig-work.tmpl`).
- `url.insteadOf` in each include rewrites `git@github.com:` remotes to the correct SSH alias (`Git-Personal` or `Git-work`) automatically — no manual `update-remote` needed.
- SSH: `~/.ssh/config` includes `~/.ssh/config_local` (machine-local hosts) first, then `config_personal` and `config_work`. The personal key is pinned for `github.com` and `Git-Personal`. The work key (`~/.ssh/id_ed25519_work.pub`) is machine-local and pinned via `config_work`.
- 1Password agent config (`~/.config/1Password/ssh/agent.toml`) is seeded from `ssh/configs/agent.toml` on first install — real vault/item names stay off the repo.
- Screen-lock fallback: `config_personal` lists `~/.ssh/id_ed25519_git_fallback` as a second identity for `github.com`/`Git-Personal`. The 1Password agent stops serving keys the moment the vault locks (which macOS ties to the screen lock), so a machine-local, GitHub-only on-disk key keeps unattended git fetch/push working. Generate it with `ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519_git_fallback` and add the `.pub` to GitHub; machines without the key are unaffected (ssh skips a missing `IdentityFile`). Deliberate tradeoff: the key is unencrypted at rest (FileVault only) and readable by any process running as the user, so on a machine with this key a locked vault no longer gates git-over-SSH -- only generate it where that is acceptable (encrypted disk, single-user machine). Where only single-repo access is needed, a repo-scoped read-only deploy key is the lower-privilege alternative to an account-wide key.
- The `claude()` ZSH wrapper selects the work account under `~/Git/work`, including external linked worktrees whose canonical owner is there, and the native personal account otherwise; `--personal` permits personal quota in a work repo. `claude-account` shows the routing. Defined in `zsh/claude-account.zsh` and sourced from `~/.zshenv`, it also covers non-interactive and login shells. Native personal launches unset `CLAUDE_CONFIG_DIR`; work and custom accounts use an explicit non-empty directory. Herd dispatch binds the selected account and runtime environment to the actual pane before launching a worker.

**Setting up work identity on a new machine:**

```bash
identity-setup   # writes ~/.gitconfig-work, ~/.ssh/id_ed25519_work.pub, ~/.ssh/config_local
identity-doctor  # verify the full chain (also available as: git identity)
```

### Agent Credentials (op-env)

Agent sessions can sign commits, push and call APIs without the 1Password desktop app. A project opts in with two untracked files at its main checkout root; without them nothing changes.

```bash
cd ~/Git/personal/<project>
setup-op                                      # project.env template + service-account token (input hidden)
$EDITOR project.env                           # NAME=op://<vault>/<item>/<field>, references only
setup-op --signing-key op://<vault>/<item>    # optional: this machine's SSH signing key
identity-doctor                               # "agent credentials (op-env)" shows each path
```

```mermaid
flowchart LR
  L["claude() / director()\nzed-claude-agent\nherdr Claude pane"] -->|"eval op-env shell-exports"| R["bin/op-env"]
  R -->|"op run --no-masking (bounded)"| OP[("1Password service account")]
  R -->|"GH_TOKEN, API tokens\nGIT_CONFIG_SYSTEM (HTTPS)\ngpg.ssh.program = op-env-sign"| A["agent"]
  A -->|push| GH["https://github.com"]
  A -->|"commit -S"| S["bin/op-env-sign"] -->|"op read | ssh-add -t TTL -"| SA["plain ssh-agent"]
```

**How it works:**

- `op.env` (mode 600, never committed) holds the project's 1Password service-account token and, optionally, `OP_SIGNING_KEY`, `OP_SIGNING_PUBKEY`, `OP_SIGNING_TTL` (default `1h`) and `OP_ENV_ALLOW`. `project.env` lists `op://` references. A name is accepted only when it is an uppercase identifier ending in `_TOKEN`, `_KEY`, `_SECRET`, `_PASSWORD` or `_PAT`, or when `op.env` lists it on an `OP_ENV_ALLOW=NAME1,NAME2` line (uppercase identifiers only). Even when listed, these reserved names stay refused: `PATH`, `HOME`, `SHELL`, `ENV`, `IFS`, `SHELLOPTS`, `BASHOPTS`, and `PS0` to `PS4`, and the prefixes `BASH_`, `PROMPT`, `LD_`, `DYLD_`, `GIT_`, `OP_`, `CLAUDE_`. In a project with `op.env`, the pre-commit hook refuses literal values in `project.env`; in every repository it refuses a staged `op.env` and never prints a matched secret.
- `claude()`/`director()`, `zed-claude-agent` and herdr Claude worker panes eval `bin/op-env shell-exports`, which resolves `project.env` with `op run --no-masking` (bounded by `OP_ENV_OP_TIMEOUT`, default 20 s) and exports the values into that launch only. The token itself is never exported.
- A tracked `project.env` in the current worktree takes precedence over the one beside `op.env`, so checking out an untrusted branch can choose which vault items load.
- `GH_TOKEN` in `project.env` switches the session's git to HTTPS: `git/agent-https.gitconfig`, loaded as `GIT_CONFIG_SYSTEM`, rewrites every GitHub remote form to `https://github.com/`. A `GH_TOKEN` credential helper, set at command scope through `GIT_CONFIG_COUNT`, resets the `credential.https://github.com.helper` list only, so no other helper for github.com stores the token. Interactive shells keep the SSH aliases.
- Signing: git calls `bin/op-env-sign`, which loads the machine's key from 1Password into a plain `ssh-agent` (`~/.local/state/dotfiles/op-env-signing.sock`) with `ssh-add -t <ttl>` on first use and again after the TTL; the key never touches disk, and the agent starts with only `PATH` in its environment. `commit.gpgsign` still comes from the identity includes.
- The same files work on macOS and on a headless Linux VM (needs `op`, `ssh-agent`, git 2.34+, OpenSSH 8.4+).
- Codex sessions are not covered: Codex's `shell_environment_policy` drops exported variables from its shells.

**One vault per project.** Create a vault for the project, a read-only service account scoped to that vault, and only the items agents need. Personal and work projects each get their own token, so the GitHub token always belongs to the account that owns the repo.

**Signing keys are per machine.** Create one SSH Key item per machine or VM in the project vault, add its public key on GitHub as a Signing Key (Settings, SSH and GPG keys), and run `setup-op --signing-key`. Revoke one machine by deleting its key on GitHub and its item in 1Password. In a work repo whose employer requires 1Password-backed signing, leave `OP_SIGNING_KEY` unset.

**Blast radius.** While `op.env` exists, any process running as you can read the whole project vault, and every agent session holds the resolved values and can sign as the machine key. Keep the vault small.

**Rotation and expiry.** Service-account tokens can expire. Create a new token, run `setup-op --rotate` (it keeps the signing settings), then revoke the old token in 1Password. Running sessions keep their resolved values until they exit; signing stops at the next key reload.

### Remote Access

**Status:** unverified. The client stanza below is inert until a zone is
edited in; the host runbook has not been exercised end to end. Replace
this line with a dated summary once the probes at the end pass.

Attach to a herdr session or an SSH shell on another machine through
Cloudflare Tunnel + Access. Both ends speak only outbound HTTPS, so it
coexists with Proton VPN (the default VPN) on either side.

**Decision (2026-09):** Cloudflare WARP warp-to-warp was retired on
2026-09-05 because its full-tunnel client conflicted with Proton VPN.
Tailscale and similar mesh VPNs add a second tunnel interface and defeat
Proton's exit-country routing, and router port-forwarding exposes sshd
to the internet and fails behind CGNAT. Cloudflare Tunnel + Access needs
no inbound port, adds an identity login in front of sshd, and uses the
`cloudflared` binary already in the common Brewfile.

**Claude sessions need no tunnel.** `claude --remote-control` on the host
dials out to Anthropic; connect from claude.ai/code or the mobile app.
Run it inside a herdr pane so it survives terminal close and sleep.
The tunnel is for `herdr --remote` (a full terminal workspace) and
plain `ssh`. No `herdr integration install` is needed for any of this;
that command stays off dotfiles machines (see CLAUDE.md).

**Client (any machine running these dotfiles):**

1. `link.sh` seeds `~/.ssh/config_cloudflared` from
   `ssh/configs/config_cloudflared.tmpl` and `~/.ssh/config` includes it.
   The seeded placeholder `*.ssh.example.com` matches nothing.
2. Edit the zone in `~/.ssh/config_cloudflared` (never the template).
3. `ssh <host>.ssh.<zone>` runs `cloudflared access ssh` as the
   ProxyCommand, which opens the Access login in a browser once; the
   token is cached under `~/.cloudflared/` for the Access app's session
   length (default 24 hours). Then `herdr --remote <host>.ssh.<zone>`
   attaches to the host's session.
4. Before a `herdr --remote` attach when the token may have expired, run
   `cloudflared access login https://<host>.ssh.<zone>` first; an expired
   token inside the ProxyCommand can leave the attach waiting on a
   browser.
5. `remote-access-doctor` reports the client and host state (read-only).
   It cannot see the host's SSH PATH or sshd state; those are runbook
   checks.

**Host (once per session host, manual, never run by the installer):**

1. Enable Remote Login (macOS System Settings > General > Sharing; on
   Linux, install and enable `sshd`). Optional hardening:
   `ListenAddress 127.0.0.1` in `sshd_config` so sshd is reachable only
   through the tunnel; skip it if LAN SSH is wanted.
2. `cat ~/.ssh/id_ed25519_personal.pub >> ~/.ssh/authorized_keys`;
   keep `PasswordAuthentication no`.
3. `cloudflared tunnel login`, then `cloudflared tunnel create <host>`
   and `cloudflared tunnel route dns <host> <host>.ssh.<zone>`.
4. Ingress: public hostname `<host>.ssh.<zone>` -> `ssh://localhost:22`
   (dashboard-managed tunnel, or `ingress:` in `~/.cloudflared/config.yml`).
   Under a VPN that drops UDP, add `protocol: http2`.
5. `cloudflared service install <token>` (launchd on macOS, systemd on
   Linux). The token is a secret; it lives only in the unit.
6. Zero Trust > Access > Applications: self-hosted app for
   `<host>.ssh.<zone>` with an Allow policy on your login identity.
7. If `herdr --remote` reports `herdr: command not found`, the SSH
   command shell is non-login and lacks Homebrew's PATH; add
   `export PATH="/opt/homebrew/bin:$PATH"` (or the Linuxbrew path) to
   `~/.zshenv.local` on the host.

Revocation: delete the Access session in the dashboard and remove the
key from `authorized_keys`.

**Probes:** record one dated pass/fail/skipped line per probe and update
the Status line above: P1 tunnel connector up across sleep; P2 ssh
through Access; P3 client on Proton; P4 host on Proton (http2 fallback
if QUIC flaps); P5 herdr --remote attach, repeated after the Access
token expires; P6 claude --remote-control from the mobile app; P7 ssh
refused after removing the pubkey (second gate).

### Zed Terminal Threads

Zed's Agent Panel lists Terminal Threads beside its ACP threads. Attaching
to a herdr pane from one puts the herdr-hosted agent in that sidebar: the
thread is a second viewport onto the same `claude` CLI process herdr is
already running, so nothing is duplicated and nothing new is launched.

**Flow:** open the project in Zed, run `agent: new terminal thread` from
the Command Palette (the action is `agent::NewTerminalThread`, bindable in
your machine-local Zed keymap; the per-project "+" menu on Zed 1.20 does
not offer it), then run `herdr-zed-attach` in the new thread.

**Matching:** the project root is `git rev-parse --show-toplevel` of the
thread's cwd (the cwd itself outside a repository). An agent matches when
its cwd or foreground cwd is at or under that root. Every herdr worktree is
its own toplevel, so a worktree opened in Zed finds its own worker and the
main checkout finds the director. With no match the script lists every
live agent and exits 1; with several it lists the candidates and exits 2.
Pass a pane ID or agent name to pick one: `herdr-zed-attach w1:p1`.

**Caveats:** the sidebar label stays `herdr-zed-attach` and does not follow
the agent's title (title forwarding is not built). Zed's
`agent.terminal_init_command` is deliberately not used because it runs in
every Terminal Thread, not only the ones you want attached. Zed tasks
cannot target a Terminal Thread, so there is no one-click task.

**Remote Control:** a pane started with `claude --remote-control` answers
from the mobile app and from this Zed thread at once, because both are
views onto one CLI process. ACP threads in Zed cannot get Remote Control,
so this is the route for anything that needs it or runs unattended.

### Worktree Hydration

`git`'s `core.hooksPath` (set in `.gitconfig`) points at `~/.config/git/hooks`, which is symlinked to `git/hooks/` in this repo. The `post-checkout` hook fires on `git worktree add` and hydrates untracked directories into the new worktree:

- **`.todos/`** — whole-directory symlink to the main worktree (no per-branch state).
- **`.planning/`** — if present in the main worktree, applies the maintenance/workspace partition (symlinks for shared records, per-worktree copies for execution state). See the hook source for details.

The hook is a no-op in repos that have neither `.todos/` nor `.planning/` in the main worktree.

### Claude Code Configuration

The `claude/` directory is symlinked to `~/.claude/` and `~/.claude-work/` and provides:

**Commands** (`/command`):

- `/afk` - Queue herdr director questions while away
- `/back` - Ask the queued questions on return
- `/checks` - View CI status
- `/commit` - Create a commit with auto-detected scope
- `/done` - Finish work and clean up
- `/explain` - Deep dive explanation
- `/handoff` - Save an immutable brief keyed by account, repository, and task
- `/jira` - Interact with linked Jira ticket
- `/kickoff` - Resume an explicit saved task after checking live Git state
- `/lint` - Run linters and formatters
- `/pr` - Create a pull request
- `/ready` - Verify and finalize for review
- `/rebase` - Smart git rebase
- `/refresh` - Refresh codebase context
- `/start` - Start new work
- `/status` - Check current work status
- `/switch` - Switch between worktrees
- `/test` - Run project tests
- `/worktree` - Git worktree management

**Skills** (`claude/skills/`, loaded on demand by trigger phrases):

- `brief`, `todos`, `weekly` - daily/weekly planning built on the `.todos/` backlog
  - `todos.sh dashboard [--open] [--out PATH]` renders pending, completed, and
    `.todos/research/*.md` notes into a static HTML page at
    `~/.local/state/dotfiles/dashboard/<account_id>/<repo_slug>.html` by
    default; task and TODO state remain read-only. Use `--runtime codex`
    for Codex and retain `--personal` for a personal account in a work repo
  - Every dashboard row expands to the todo's rendered PRD. `todos.sh serve
    [--open]` serves the same board on 127.0.0.1 (the URL carries a per-run token;
    a request without it is refused) with forms that append a
    note to a pending todo's Problem, Solution or Verification section
    through `todos.sh note <exact-id> <section>`
- `review-change` - bounded single-seat development review
- `co-review`, `codex-spec-review`, `codex-plan-review` - dual-model (Claude + Codex) final/spec/plan review gates
- `handoff`, `kickoff` - shared Claude/Codex restart records; no global newest-task selection; `handoff retire` archives a finished task
- `voice` - shared prose lint and independent rewrite with protected facts
- `pr-status` - one read-only table of open PRs: head, CI, co-review at head, bench, body currency, draft, and what each waits on
- `herdr-orchestration` - Claude-led shared lifecycle; Codex supplies bounded UI/prose/review work
- `lib/workflow_context.py` - canonical repository identity and account scope
- `ship`, `post-merge`, `reconcile`, `wrap` - delivery, teardown, Jira drift repair, session exit
- `model-tuning` - per-model deltas and retirement playbook for current Claude models
- `lib/work-state.sh` - shared PR/worktree state gathering (tested by `lib/test_work_state.sh`)

Codex discovers maintained handoff/kickoff and voice skills directly, alongside its own
`review-change`, `co-review`, `claude-plan-review`, `claude-spec-review`, and the installed
`herdr-orchestration` compatibility entrypoint. The canonical Claude-led
workflow is `claude/skills/herdr-orchestration/SKILL.md`. Superpowers is retired (2026-09); the owned `brainstorming`, `writing-specs`, and
`writing-plans` skills replace it, shared from `claude/skills/`. Duplicate
discovery and incompatible Claude imports are reconciled by the installer.
The shared catastrophic-delete guard also checks both runtimes' shell calls;
ordinary removals continue through each runtime's approval policy.

Herd resolves model and effort together through `claude/hooks/agent_runtime.py`.
Claude controls, plans, and implements by default. Codex UI implementation uses
the shared skill's explicit Astra/high override; Terra/medium remains the general
Codex implementation default. Luna/medium serves bounded reads; Sol/high is the
Codex development-review route. Critical review uses xhigh explicitly.
A running controller keeps its actual launch model/effort until restarted.
Requested settings and observed runtime evidence are reported separately.

Handoff history lives under
`${XDG_STATE_HOME:-~/.local/state}/dotfiles/workflows/handoffs`, partitioned by
account, canonical repository, and task. `handoff list` presents candidates
and `handoff retire` moves a finished task out of it; `kickoff` requires a
selected task. Personal Claude use remains supported in work repositories
through `claude --personal`. Default personal subprocesses
unset `CLAUDE_CONFIG_DIR`; Codex preserves the user's actual `CODEX_HOME`.
Ambiguous external worktrees require an explicit personal choice instead of
inheriting an unverified work account.

**Hooks** (pre/post tool execution):

- `account_guard.py` - Warn at session start when Claude account does not match directory convention
- `handoff_notice.py` - List saved handoffs for the current repository at session start with a kickoff hint
- `herdr_pending_notice.py` - Say at session start when herdr tasks await a director that is not running
- `block_secrets.py` - Block reads/writes of files containing secrets
- `cache_jira_url.py` - Cache the linked Jira instance URL after MCP calls
- `commit_guard.py` - Enforce commit message standards (no attribution, no emojis)
- `emoji_guard.py` - Block emojis in edited files
- `format_files.py` - Auto-format edited files the repo already formats with prettier
- `no_ai_attribution_bash.py` - Block AI attribution phrases in shell command bodies (agent names from `git/hooks/agent-tokens`)
- `no_ai_comments.py` - Block tool-generated comments in code
- `planning_artifact_guard.py` - Refuse staging or committing private specs, plans, and verification contracts in Claude and native Codex shell events
- `protect_claude_md.py` - Warn before editing global CLAUDE.md
- `rm_guard.py` - Reject catastrophic removal commands, and warn on zsh variable pitfalls, in Claude and native Codex shell events
- `scratch_policy.py` - Answer Claude residual permission prompts for verified scratch-only cleanup; Codex retains its native approval flow
- `shell_hint.py` - Warn (never block) when a shell tool call backgrounds a job with a bare `&`, in Claude and native Codex shell events

## Configuration

### Python Environment Management

This dotfiles setup uses **uv** (not pyenv) for Python management:

```bash
# Create a virtual environment
uv venv

# Install packages
uv pip install requests

# Run a script with dependencies
uv run script.py

# Manage Python versions
uv python install 3.12
uv python pin 3.12
```

### Git Contexts

Git identity is fail-loud by design: committing outside `~/Git/personal` or
`~/Git/work` produces an error rather than silently using a wrong identity.

- `~/Git/personal/*` — personal email and signing key (from `~/.gitconfig-personal`)
- `~/Git/work/*` — work email and signing key (from `~/.gitconfig-work`, machine-local)

To customize personal identity edit `git/personal/.gitconfig-personal`. To customize
work identity run `identity-setup` or edit `~/.gitconfig-work` directly.

### Global Git Hooks

`.gitconfig` sets `core.hooksPath` to `~/.config/git/hooks`, which the installer
symlinks to `git/hooks/` in this repo. Two hooks are described below. The `post-checkout` hook is a no-op
for repos that do not use `.todos/` or `.planning/`, and `commit-msg` enforces
attribution, subject-length, and emoji policy, so both are safe to leave
globally enabled.

**`commit-msg`** — runs on every commit before the message is recorded. Agent
names come from `git/hooks/agent-tokens`, one lowercase token per line; the
Bash attribution hooks in `claude/hooks/` and `codex/hooks/` read the same
file. Three layers, in order:

- **Strip** (no `rg` needed): removes agent attribution lines from line 2 onward
  while preserving other line content. Stripped shapes: `Co-Authored-By`
  trailers that name an agent as a whole word, use a `noreply` or `no-reply`
  mailbox, or use a `[bot]` address (a person's `users.noreply.github.com`
  address is kept); `Generated-with:`, `Generated-by:`, and bare `Session:`
  trailer keys with any value; `<agent>-Session:` keys with any value, or any
  `*Session*:` key whose value is a URL; and `Generated with|by <agent>` footer
  lines, emoji prefix included. Rewriting adds LF to an unterminated retained
  final line. A message with nothing to strip is not rewritten. When it strips,
  the hook prints `commit-msg: stripped N agent attribution line(s).` on stderr.
  A missing `awk`/`grep`/`sed`/`mktemp`, or a missing or invalid
  `agent-tokens`, fails closed (the commit is refused).
- **Subject length** (no `rg` needed): refuses a first line of 75 or more characters
  (bytes, trailing whitespace ignored) with
  `commit-msg: subject is N characters; keep it under 75.` Subjects git
  generates are exempt: merges (`Merge branch ...`, `Merge tag ...`,
  `Merge pull request ...`, `Merge <url>`, and the other `git merge` forms),
  `Revert "..."`, `Reapply "..."`, and `fixup!`/`squash!`/`amend!` subjects.
- **Block** (needs `rg`; warns and skips without it): rejects inline attribution
  in the subject or body, co-author lines naming an agent anywhere in the line
  (a leading word boundary only for `aider`, which also matches inside
  surnames like Raider), and emojis.

`DOTFILES_SKIP_COMMIT_MSG_GUARD=1` bypasses every layer. The hook cannot reach a
squash merge: GitHub composes that message from the PR body, so the guard for PR
descriptions is the `attribution.pr = ""` opt-out in `claude/settings.json.tmpl`
(with `attribution.commit = ""` and `attribution.sessionUrl = false` as the first
line of defense for commits). Keep those set; the hook is the backstop for
sessions where `settings.json` did not load.

**`post-checkout`** — runs after `git worktree add` (and other branch checkouts).
Hydrates untracked worktree directories from the main checkout:

- **`.todos/`** — symlinked to the main worktree in maintenance mode (whole-directory;
  no per-branch state). Skipped in workspace mode.
- **`.planning/`** — if present in the main worktree, applies a maintenance/workspace
  partition. In maintenance mode: `codebase/`, `quick/`, `todos/`, `ROADMAP.md`, and
  `TODO.md` are symlinked to main; `STATE.md` and `config.json` are copied (per-branch
  isolation). In workspace mode the hook skips entirely and the worktree owns its
  `.planning/`.

Environment flags: `GSD_HOOK_REPAIR=1` (maintenance: replace wrong-shape paths with
canonical symlinks) and `GSD_HOOK_ISOLATE=1` (workspace: convert leftover maintenance
symlinks to per-worktree copies).

### Adding New Packages

**CLI tools (all platforms):**

```bash
# Add to install/common/Brewfile.rb
brew "package-name"
```

**macOS applications:**

```bash
# Add to install/macos/Brewfile.rb
cask "app-name" unless system("test -e /Applications/AppName.app")

# Or from App Store:
mas "App Name", id: 123456789
```

Then run `update` to install.

## Environment Variables

- `$DOTFILEDIR` - Absolute path to this repository
- `$EDITOR` - Set to `nano` (or customize in `.zshrc`)
- `$VEDITOR` - Set to `code` (VS Code)

## Troubleshooting

### ZSH plugins not loading

```bash
# Reinstall oh-my-zsh plugins
cd ~/.oh-my-zsh/custom/plugins
rm -rf zsh-autosuggestions zsh-syntax-highlighting

# Run update to reinstall
update
```

### 1Password SSH not working

Ensure 1Password app is running and SSH agent is enabled in Settings → Developer.

### VS Code settings not syncing

Check that symlinks exist:

```bash
ls -la ~/Library/Application\ Support/Code/User/settings.json
# Should show: -> /path/to/dotfiles/vscode/settings.json
```

### Recovering an older machine

If a machine was set up before the current dotfiles layout (symlinks pointing at
a deleted sibling checkout, `~/.codex/` hooks orphaned, machine-local
`~/.claude/settings.json` truncated, etc.), run:

```bash
dotfiles-repair
```

`bin/dotfiles-repair` is idempotent. It fast-forwards the dotfiles repo,
re-runs `link.sh` (which replaces dangling/stale symlinks), verifies
`~/.claude/settings.json` is healthy, and de-dupes any `[features].hooks`
duplication in `~/.codex/config.toml`. Restart Claude Code / Codex sessions
afterward so plugins and hooks reload.

Running plain `./bootstrap.sh` only does the first-time install steps and will
not repair pre-existing state.

## License

Released under the MIT License. See [LICENSE](LICENSE) for terms.
Third-party attributions (git hooks derived from the now-retired ECC,
GSD-derived statusline) are listed in [NOTICE](NOTICE).
