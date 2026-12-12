#!/bin/zsh
##############################
###### Claude Code Accounts
##############################
# Sourced from zsh/.zshenv so account routing exists in interactive, login,
# AND non-interactive shells (zsh -lc / zsh -c read .zshenv but never .zshrc;
# headless probes, hooks, and orchestrator dispatches run there). Zero output
# on success; sourcing uses builtins only -- Git ownership checks run only
# when claude or claude-account is invoked.
#
# Fable requires OAuth login (no API token), so work and personal need two
# separate logins. CLAUDE_CONFIG_DIR is the supported isolation mechanism:
# ~/.claude holds the personal login (the default -- the desktop app lands
# there); ~/.claude-work holds the work login. Routing precedence, highest
# first:
#   CLAUDE_PERSONAL_ONLY=1 / --personal > known personal repository
#   > non-empty CLAUDE_CONFIG_DIR > cwd under $CLAUDE_WORK_TREE > $HOME/.claude
# Set CLAUDE_PERSONAL_ONLY=1 in ~/.zshenv.local on personal-only machines;
# leave it unset on machines that use both accounts by repository.
# Workflow children bind WORKFLOW_PERSONAL_ACCOUNT=1 for personal quota in any
# repository; unlike machine policy, it preserves work repository plugin choices.
# Known personal repositories always use the personal account, even when
# launched from a work session that exported its account configuration.
# Either the checkout path or Git common-dir ownership marks a repository
# personal, so external linked worktrees and separate Git metadata stay safe.
# An exported-empty CLAUDE_CONFIG_DIR is treated as unset and is never
# propagated: the personal default unsets it, while work/custom launches
# receive an explicit non-empty path. Setting it to ~/.claude explicitly
# selects a different authentication namespace from the native default. If
# ~/.claude-work does not exist yet, claude creates it and prompts a fresh
# OAuth login for the work account.
CLAUDE_WORK_CONFIG_DIR="${CLAUDE_WORK_CONFIG_DIR:-$HOME/.claude-work}"
CLAUDE_WORK_TREE="${CLAUDE_WORK_TREE:-$HOME/Git/work}"
typeset -g WORKFLOW_CONTEXT_PY="${${(%):-%N}:A:h}/../claude/skills/lib/workflow_context.py"

function workflow_account_scope() {
    local target="$1" runtime="$2" personal="${3:-0}"
    [[ -r "$WORKFLOW_CONTEXT_PY" ]] || return 127
    command -v python3 >/dev/null 2>&1 || return 127
    local -a args=(account-scope --cwd "$target" --runtime "$runtime")
    [[ "$personal" == 1 ]] && args+=(--personal)
    command python3 "$WORKFLOW_CONTEXT_PY" "${args[@]}"
}

function workflow_scope_field() {
    command python3 -c '
import json, sys
scope = json.loads(sys.argv[1])
value = scope.get(sys.argv[2])
if not isinstance(value, str) or "\n" in value or "\0" in value:
    raise SystemExit(2)
print(value)
' "$1" "$2"
}

function workflow_scope_bool() {
    command python3 -c '
import json, sys
value = json.loads(sys.argv[1]).get(sys.argv[2])
if not isinstance(value, bool):
    raise SystemExit(2)
print(1 if value else 0)
' "$1" "$2"
}

# helper: resolve which config dir a claude launch would use from $PWD.
# :A resolves symlinks on both sides so a symlinked path into ~/Git/work
# still routes to the work account. Used by claude-account only: claude()
# deliberately inlines the same logic instead of calling this -- Claude
# Code's shell snapshot strips _-prefixed functions, and a wrapper that
# survived while this helper did not once exported an empty
# CLAUDE_CONFIG_DIR and dumped a config tree into the cwd (2026-08-30).
function _claude_config_dir() {
    emulate -L zsh
    local scope
    scope="$(workflow_account_scope "$PWD" claude)" || return $?
    workflow_scope_field "$scope" root
}

function claude-account() {    # claude-account() prints which Claude account/config dir a launch from this directory would use. ex: $ claude-account
    local cfg
    cfg="$(_claude_config_dir)" || {
        echo "[X] Claude account context is ambiguous; use --personal or CLAUDE_PERSONAL_ONLY=1."
        return 2
    }
    case "$cfg" in
        "$CLAUDE_WORK_CONFIG_DIR") echo "work ($cfg)" ;;
        "$HOME/.claude")           echo "personal ($cfg)" ;;
        *)                         echo "custom ($cfg)" ;;
    esac
}

# Herdr agent launches gate `gh` at exec time (claude/hooks/gh_post_shim.py).
# Resolved here because the Claude shell snapshot keeps functions, not this
# file's path; no leading underscore because the snapshot strips those.
typeset -g DOTFILES_GH_SHIM_HOME="${${(%):-%N}:A:h:h}/bin/herdr-shims"

# op-env (bin/op-env) loads a project's 1Password-resolved credentials into
# a launch. Resolved at source time for the same snapshot reason as above.
typeset -g DOTFILES_OP_ENV="${${(%):-%N}:A:h:h}/bin/op-env"

# The herdr-fleet mod loads into the director only, via --plugin-dir. Resolved
# at source time for the same snapshot reason as above.
typeset -g DOTFILES_FLEET_PLUGIN="${${(%):-%N}:A:h:h}/claude/plugins/herdr-fleet"
typeset -g DOTFILES_USAGE_PLUGIN="${${(%):-%N}:A:h:h}/claude/plugins/herdr-usage"

function dotfiles_op_env_apply() {    # dotfiles_op_env_apply() loads a project's op-env exports into the current subshell; a no-op without op.env. ex: $ ( dotfiles_op_env_apply "$PWD"; command claude )
    [[ -x "${DOTFILES_OP_ENV:-}" ]] || return 0
    local exports
    exports="$("$DOTFILES_OP_ENV" shell-exports --cwd "$1")" || return 0
    eval "$exports"
}

function dotfiles_arm_gh_shim() {    # dotfiles_arm_gh_shim() puts the herdr gh shim first on PATH for an agent launched from this shell. ex: $ ( dotfiles_arm_gh_shim; command claude )
    export PATH="$DOTFILES_GH_SHIM_HOME:$PATH"
    [[ -n "${BASH_ENV:-}" ]] || export BASH_ENV="$DOTFILES_GH_SHIM_HOME/path.sh"
}

# dotfiles_gh_shim_wanted() is true in a herdr pane whose first gh is not the
# shim yet: the same test the post-gate hook applies to the session's PATH.
function dotfiles_gh_shim_wanted() {
    [[ "${HERDR_ENV:-}" == 1 && "${commands[gh]:-}" != */bin/herdr-shims/gh && -x "${DOTFILES_GH_SHIM_HOME:-}/gh" ]]
}

function claude() {    # claude() will launch Claude Code with the work account inside ~/Git/work, personal elsewhere. Pass --personal to force the personal account. ex: $ claude --personal
    emulate -L zsh
    if dotfiles_gh_shim_wanted; then
        (
            dotfiles_arm_gh_shim
            if [[ "${commands[gh]:-}" != "$DOTFILES_GH_SHIM_HOME/gh" ]]; then
                print -u2 "[X] claude: gh shim failed to arm -- refusing an unarmed launch. Run 'exec zsh -l' to drop this stale shell, then relaunch."
                exit 2
            fi
            claude "$@"
        )
        return $?
    fi
    local use_personal=0 arg cfg scope kind target="$PWD" take_cd=0 parse_cd=1
    local -a forwarded=()
    [[ "${CLAUDE_PERSONAL_ONLY:-}" == 1 ]] && use_personal=1
    for arg in "$@"; do
        case "$arg" in
            --personal) use_personal=1 ;;
            *) forwarded+=("$arg") ;;
        esac
        if (( take_cd )); then
            target="$arg"
            take_cd=0
        elif (( parse_cd )); then
            case "$arg" in
                --) parse_cd=0 ;;
                -C|--cd) take_cd=1 ;;
                --cd=*) target="${arg#--cd=}" ;;
                -C=*) target="${arg#-C=}" ;;
                -C?*) target="${arg#-C}" ;;
            esac
        fi
    done
    target="${target:A}"
    scope="$(workflow_account_scope "$target" claude "$use_personal")" || {
        echo "[X] Claude account context is ambiguous; relaunch with --personal or CLAUDE_PERSONAL_ONLY=1." >&2
        return 2
    }
    kind="$(workflow_scope_field "$scope" kind)" || return 2
    cfg="$(workflow_scope_field "$scope" root)" || return 2
    if [[ "$kind" == personal ]]; then
        # Preserve the native personal login and the caller's environment.
        (
            unset CLAUDE_CONFIG_DIR
            export WORKFLOW_PERSONAL_ACCOUNT=1
            (( $+functions[dotfiles_op_env_apply] )) && dotfiles_op_env_apply "$target"
            command claude "${forwarded[@]}"
        )
    else
        (
            (( $+functions[dotfiles_op_env_apply] )) && dotfiles_op_env_apply "$target"
            CLAUDE_CONFIG_DIR="$cfg" command claude "${forwarded[@]}"
        )
    fi
}

function director() {    # director() launches the herdr director with inbound messaging and auto permissions through claude(), under caffeinate -is when available. ex: $ director
    emulate -L zsh
    if [[ "${HERDR_ENV:-}" != 1 ]]; then
        echo "[X] director: run inside a herdr pane (HERDR_ENV is not 1)." >&2
        return 2
    fi
    local arg
    local -a mode=(--permission-mode auto)
    local -a fleet=()
    local -a args=()
    local -a afk=()
    [[ -d "$DOTFILES_FLEET_PLUGIN" ]] && fleet=(--plugin-dir "$DOTFILES_FLEET_PLUGIN")
    [[ -d "$DOTFILES_USAGE_PLUGIN" ]] && fleet+=(--plugin-dir "$DOTFILES_USAGE_PLUGIN")
    for arg in "$@"; do
        [[ "$arg" == --permission-mode || "$arg" == --permission-mode=* ]] && mode=()
        # --afk opens the session in away mode: /afk precedes the user's args so a
        # trailing variadic flag cannot swallow it.
        [[ "$arg" == --afk ]] || args+=("$arg")
    done
    (( ${#args} != $# )) && afk=(/afk)
    # In the dotfiles checkout the guard hooks are the product: allow rules
    # let the director read and edit them without the auto-mode classifier.
    # Workers keep the classifier and report blocked:; the director applies
    # that edit under an allow-edit marker. The rules precede a fixed flag so
    # the variadic allow list cannot swallow a prompt in "$@".
    local -a guard=()
    local dotfiles_root="${HOME}/Git/personal/dotfiles"
    dotfiles_root="${dotfiles_root:A}"
    if [[ "${PWD:A}" == "$dotfiles_root" || "${PWD:A}" == "$dotfiles_root"/* ]]; then
        guard=(--allowedTools 'Read(/**)' 'Edit(/**)' 'Read(~/.herdr/worktrees/dotfiles/**)' 'Edit(~/.herdr/worktrees/dotfiles/**)')
    fi
    (
        # -i blocks idle sleep; -s blocks system sleep, but only on AC power.
        # A closed lid still sleeps unless the Mac runs in clamshell mode
        # (AC power and an external display).
        if (( $+commands[caffeinate] )); then
            zmodload zsh/system
            local launcher=$sysparams[pid]
            caffeinate -is -w "$launcher" &!
        fi
        claude --agent director "${guard[@]}" --settings '{"crossSessionInbound":"accept","autoCompactWindow":350000}' "${fleet[@]}" "${mode[@]}" "${afk[@]}" "${args[@]}"
    )
}

function ceo() {    # ceo() launches the per-account CEO (read-only fleet view) through claude() with a Bash guard and per-account deny rules. ex: $ cd ~/Git/work && ceo
    emulate -L zsh
    if command git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        echo "[X] ceo: run from a folder above your repositories, not inside one." >&2
        return 2
    fi
    local scope kind root arg core settings
    for arg in "$@"; do
        case "$arg" in
            --personal|--personal=*|-C|-C*|--cd|--cd=*)
                echo "[X] ceo: $arg would run a different account than the folder's; cd to the account folder instead." >&2
                return 2
                ;;
            --settings|--settings=*|--agent|--agent=*|--setting-sources|--setting-sources=*)
                echo "[X] ceo: $arg would replace the guard settings or the ceo agent." >&2
                return 2
                ;;
        esac
    done
    if [[ "$PWD" == *[^A-Za-z0-9._/-]* ]]; then
        echo "[X] ceo: the folder path may use only letters, digits, . _ / and -; cd to a plainly named folder." >&2
        return 2
    fi
    scope="$(workflow_account_scope "$PWD" claude)" || {
        echo "[X] ceo: could not resolve the Claude account for this folder." >&2
        return 2
    }
    kind="$(workflow_scope_field "$scope" kind)" || return 2
    root="$(workflow_scope_field "$scope" account_root)" || return 2
    local deny
    case "$kind" in
        personal) deny='"Read(~/.claude-work/**)"' ;;
        work) deny='"Read(~/.claude/**)","Read(~/Git/personal/**)"' ;;
        *)
            echo "[X] ceo: account kind '$kind' is neither personal nor work." >&2
            return 2
            ;;
    esac
    core="$root/hooks/herdr_orch_core.py"
    local guard allow
    guard="python3 $root/hooks/ceo_guard.py --core $core --folder $PWD"
    allow='"Bash(python3 '"$core"' fleet-status:*)","Bash(python3 '"$core"' ceo-notice:*)"'
    allow+=',"Bash(python3 '"$core"' ceo-relay:*)"'
    allow+=',"Bash(python3 '"$core"' ceo-scope:*)"'
    allow+=',"Bash(python3 '"$root"'/skills/handoff/scripts/handoff.py list:*)"'
    allow+=',"Bash(python3 '"$root"'/skills/handoff/scripts/handoff.py load:*)"'
    allow+=',"Bash(python3 '"$root"'/skills/handoff/scripts/handoff.py save:*)"'
    allow+=',"Bash(bash '"$root"'/skills/lib/work-state.sh:*)"'
    settings='{"permissions":{"allow":['"$allow"'],"deny":['"$deny"',"Agent","Monitor","Workflow","RemoteTrigger","CronCreate","Artifact","WebFetch","WebSearch","EnterWorktree","Edit","Write","NotebookEdit"]},"hooks":{"PreToolUse":[{"matcher":".*","hooks":[{"type":"command","command":"'"$guard"'"}]}],"PostToolUse":[{"matcher":"AskUserQuestion","hooks":[{"type":"command","command":"'"$guard"'"}]}],"UserPromptSubmit":[{"hooks":[{"type":"command","command":"'"$guard"'"}]}]}}'
    local -a mode=(--permission-mode auto)
    for arg in "$@"; do
        [[ "$arg" == --permission-mode || "$arg" == --permission-mode=* ]] && mode=()
    done
    claude --agent ceo "${mode[@]}" --settings "$settings" "$@"
}
