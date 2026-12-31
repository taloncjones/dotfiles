#!/bin/sh
set -e

PASS=0
FAIL=0

assert() {
    label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        printf 'PASS  %s\n' "$label"
        PASS=$((PASS + 1))
    else
        printf 'FAIL  %s\n' "$label" >&2
        FAIL=$((FAIL + 1))
    fi
}

# The fixtures below run link.sh, so work from a scratch copy of the checkout.
. install/scratch-checkout.sh
live_dir="$PWD"
live_before="$(sweepable_files "$live_dir")"
scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT
make_scratch_checkout "$live_dir" "$scratch_dir"
cd "$scratch_dir"

assert "claude-plan-review skill exists" \
    test -f codex/skills/claude-plan-review/SKILL.md
assert "claude-spec-review skill exists" \
    test -f codex/skills/claude-spec-review/SKILL.md
assert "co-review skill exists" \
    test -f codex/skills/co-review/SKILL.md
assert "Claude review-change skill exists" \
    test -f claude/skills/review-change/SKILL.md
assert "Codex review-change skill exists" \
    test -f codex/skills/review-change/SKILL.md
# Snapshot/base/tree, privacy, cleanup, and route behavior are exercised by
# the registered review-helper and agent-runtime suites. Keep this suite
# focused on installed discovery and links to those shared implementations.
assert "claude-plan-review uses the shared native runtime" \
    rg -q 'agent_runtime' codex/skills/claude-plan-review/SKILL.md
assert "claude-spec-review selects the Claude runtime" \
    rg -q -- '--runtime claude' codex/skills/claude-spec-review/SKILL.md
assert "claude-spec-review asks the PRD review questions" \
    sh -c "rg -q 'acceptance criterion' codex/skills/claude-spec-review/SKILL.md && rg -q 'separable mechanisms' codex/skills/claude-spec-review/SKILL.md && rg -q 'existing tool' codex/skills/claude-spec-review/SKILL.md && rg -q 'before implementation' codex/skills/claude-spec-review/SKILL.md"
assert "co-review extracts the canonical policy and schema" \
    sh -c 'rg -q "policy --section POLICY" claude/skills/co-review/SKILL.md && rg -q "policy --section POLICY" codex/skills/co-review/SKILL.md && rg -q "GATE_REPORT.*schema" claude/skills/co-review/SKILL.md && rg -q "GATE_REPORT.*schema" codex/skills/co-review/SKILL.md'
assert "co-review requires four named independent seats" \
    sh -c 'rg -q "Run four" codex/skills/co-review/SKILL.md && rg -q "fresh, independent read-only 1200-second seats" codex/skills/co-review/SKILL.md && rg -q "claude.*,.*codex.*,.*breaker.*,.*verifier" codex/skills/co-review/SKILL.md'
assert "co-review names the light tier seats" \
    sh -c 'rg -q "light tier runs \`codex\` and \`verifier\`" codex/skills/co-review/SKILL.md'
assert "co-review refuses a claude_only seat set before any seat or probe" \
    sh -c 'rg -q "A claude_only seat set stops this Codex adapter INCOMPLETE before any seat or probe." codex/skills/co-review/SKILL.md'
assert "co-review pins the frozen diff and class" \
    sh -c 'rg -q -- "--no-renames" codex/skills/co-review/SKILL.md && rg -q "classify --diff" codex/skills/co-review/SKILL.md'
assert "co-review freezes evaluates and cleans up through shared helpers" \
    sh -c 'rg -q "REVIEW_HELPER.*prepare" claude/skills/co-review/SKILL.md && rg -q "REVIEW_HELPER.*verify" claude/skills/co-review/SKILL.md && rg -q "REVIEW_HELPER.*cleanup" claude/skills/co-review/SKILL.md && rg -q "report.json.*EXPECTED_IDENTITY" codex/skills/co-review/SKILL.md'
assert "co-review prevents generic partner dispatch and automatic repeat loops" \
    sh -c 'rg -q "generic ./code-review" codex/skills/co-review/SKILL.md && ! rg -qi "auto.*repeat\|repeat.*auto\|review round" claude/skills/co-review/SKILL.md codex/skills/co-review/SKILL.md'
assert "document review binds a frozen plan" \
    rg -q 'FROZEN_PLAN_SHA256' codex/skills/claude-plan-review/SKILL.md
assert "review-change resolves the development reviewer route" \
    rg -q -- '--role development_reviewer' codex/skills/review-change/SKILL.md
assert "review-change resolves installed helpers and original account scope" \
    sh -c 'rg -q "REVIEW_SKILL_FILE" claude/skills/review-change/SKILL.md && rg -q "REVIEW_SKILL_FILE" codex/skills/review-change/SKILL.md && rg -q "source and .not Path.source..is_absolute" claude/skills/review-change/SKILL.md && rg -q "source and .not Path.source..is_absolute" codex/skills/review-change/SKILL.md && rg -q "account-scope" claude/skills/review-change/SKILL.md && rg -q "account-scope" codex/skills/review-change/SKILL.md'
assert "review-change has one bounded fresh native Codex reviewer" \
    sh -c 'rg -q "fresh native Codex child" codex/skills/review-change/SKILL.md && rg -q "fork_turns.*none" codex/skills/review-change/SKILL.md && rg -q "reasoning_effort" codex/skills/review-change/SKILL.md && rg -q "target worktree, pinned base, intended behavior" codex/skills/review-change/SKILL.md && rg -q "affected callers" codex/skills/review-change/SKILL.md && rg -q "interrupt_agent" codex/skills/review-change/SKILL.md && ! rg -q -- "--timeout-secs 600" codex/skills/review-change/SKILL.md'
assert "review-change cannot approve a PR or recurse into partners" \
    sh -c 'rg -q "task-local readiness" codex/skills/review-change/SKILL.md && rg -q "unknown evidence" claude/skills/review-change/SKILL.md && rg -q "unknown evidence" codex/skills/review-change/SKILL.md && rg -q "co-review, partners" codex/skills/review-change/SKILL.md'
assert "review-change blocks concrete major-or-higher defects" \
    sh -c 'rg -q "major, high, or critical" claude/skills/review-change/SKILL.md && rg -q "major, high, or critical" codex/skills/review-change/SKILL.md'

review_change_appends_rubric() {
    for f in claude/skills/review-change/SKILL.md codex/skills/review-change/SKILL.md; do
        grep -q '^required = (.*"claude/skills/co-review/references/failure-classes.md"' "$f" || return 1
        grep -qF 'RUBRIC="$REVIEW_ROOT/claude/skills/co-review/references/failure-classes.md"' "$f" || return 1
    done
    grep -qF "grep -q '^## Classes' \"\$RUBRIC\" || exit 2" claude/skills/review-change/SKILL.md &&
        grep -qF "sed -n '/^## Classes/,\$p' \"\$RUBRIC\" >>\"\$PROMPT_FILE\"" claude/skills/review-change/SKILL.md &&
        grep -qF 'Apply the appended review rubric' claude/skills/review-change/SKILL.md
}
codex_review_change_describes_rubric() {
    flat=$(tr '\n' ' ' <codex/skills/review-change/SKILL.md | tr -s ' ')
    printf '%s' "$flat" | grep -qF 'appends the complete `## Classes` section of `$RUBRIC`' &&
        printf '%s' "$flat" | grep -qF 'report an `Architecture` section'
}
assert "review-change appends the shared rubric" \
    review_change_appends_rubric
assert "codex review-change prompt describes the shared rubric" \
    codex_review_change_describes_rubric

RUBRIC=claude/skills/co-review/references/failure-classes.md
CORRECTNESS_LENS='You are the staff engineer who maintains this code after it merges. Trace each changed function to its callers and to the tests that exercise it. Is the logic correct for every input and state those callers can produce, including errors, retries and interrupted runs? Does each test fail when the behavior it names breaks? Does the change fit the structure readers expect (the Structure fit class)?'
OPERATOR_LENS='You own every machine and session that loads this file, and you answer the support ticket when it breaks. What breaks on a machine that has not run `update` since the previous version, on a fresh cloud container, and under the work config directory (`CLAUDE_CONFIG_DIR` set)? What does a session already running the old version do when it next reads this text or runs this hook? Which hook, drift check or test should have caught a break here, and does it? What is the rollback, and does reverting the commit undo the machine state this change creates?'

# The slice every reviewer receives, blockquote markers and wrapping removed.
rubric_slice() {
    sed -n '/^## Classes/,$p' "$RUBRIC" | sed 's/^> *//' | tr '\n' ' ' | tr -s ' '
}
slice_has() {
    for needle in "$@"; do
        rubric_slice | grep -qF -- "$needle" || return 1
    done
}
structure_class_once() {
    [ "$(sed -n '/^## Classes/,$p' "$RUBRIC" | grep -c '^- Structure fit:')" = 1 ] &&
        slice_has 'submodules' 'what moves where'
}
md_files_with() {
    n=0
    for f in $(git ls-files '*.md'); do
        if sed 's/^> *//' "$f" | tr '\n' ' ' | tr -s ' ' | grep -qF -- "$1"; then
            n=$((n + 1))
        fi
    done
    echo "$n"
}
lens_prompts_single_surface() {
    [ "$(md_files_with "$CORRECTNESS_LENS")" = 1 ] &&
        [ "$(md_files_with "$OPERATOR_LENS")" = 1 ]
}

assert "rubric has one Structure fit class under ## Classes" \
    structure_class_once
assert "rubric routes lenses by changed path" \
    slice_has '### Lenses' 'mixed diff applies both' 'any other repository' \
        '`claude/skills/**`' '`claude/hooks/**`' '`claude/rules/**`' \
        '`claude/settings.json.tmpl`' '`codex/skills/**`' '`codex/hooks/**`' \
        '`git/hooks/**`' '`install/**`' '`zsh/**`' '`bootstrap*.sh`' \
        '`CLAUDE.md`' '`AGENTS.md`' '| Operator |' '| Correctness |'
assert "rubric carries the verbatim correctness lens" \
    slice_has "$CORRECTNESS_LENS"
assert "rubric carries the verbatim operator lens" \
    slice_has "$OPERATOR_LENS"
assert "rubric states structure reporting and severity" \
    slice_has '### Reporting structure and lenses' '`Architecture` section' \
        'is `advisory` by default' 'cites the applicable required contract' \
        'silently drop out of a configuration'
assert "lens prompts live only in the rubric" \
    lens_prompts_single_surface

assert "installer links repo-managed codex skills" \
    rg -q 'codex/skills' install/common/codex-links.sh
assert "installer keeps ~/.codex/skills as a real directory" \
    rg -q 'mkdir -p "\$HOME"/\.codex/skills' install/common/codex-links.sh
assert "installer sweeps snapshots of retired plugins" \
    rg -q 'Retired plugins \(ECC, Superpowers\)' install/common/codex-links.sh
assert "no Superpowers Codex install path remains" \
    sh -c "! rg -q '_codex_(stage|install|update)_superpowers_plugin\(\)' zsh/functions.zsh"
assert "plugin step no longer installs Superpowers" \
    sh -c "! rg -q 'superpowers-install' install/common/claude-plugins.sh"
assert "installer removes stale standalone Superpowers skill snapshots" \
    rg -q "name 'superpowers-\*'" install/common/codex-links.sh
assert "installer removes stale standalone ECC skill snapshots" \
    rg -q "name 'ecc-\*'" install/common/codex-links.sh
assert "Codex AGENTS routes to the owned planning skills" \
    sh -c "rg -q '\`writing-specs\`' codex/AGENTS.md && ! rg -q 'superpowers:' codex/AGENTS.md"
assert "Codex workflow marketplace manifest is retired" \
    test ! -e codex/.agents/plugins/marketplace.json
assert "Codex AGENTS defaults implementation work to worktrees" \
    rg -q '## Worktree Default' codex/AGENTS.md
assert "Codex AGENTS defines default skill routing" \
    rg -q '## Default Skill Routing' codex/AGENTS.md
assert "Codex AGENTS no longer routes to retired ECC skills" \
    sh -c "! rg -q 'ecc:' codex/AGENTS.md"
assert "Codex AGENTS keeps project-specific product names out of global defaults" \
    sh -c "! rg -q 'Peru BESS|TimescaleDB|edge/cloud/simulator|dashboard/UI' codex/AGENTS.md claude/global-instructions.md"

project_skill_bridge_is_complete() {
    [ -L .agents/skills ] || return 1
    [ "$(readlink .agents/skills)" = "../.claude/skills" ] || return 1
    [ "$(cd .agents/skills && pwd -P)" = "$(cd .claude/skills && pwd -P)" ]
}

assert "project Codex skills bridge to canonical Claude sources" \
    project_skill_bridge_is_complete

plugin_enabled_value() {
    config="$1"
    plugin="$2"
    awk -v plugin="$plugin" '
        function clean(line) {
            sub(/[[:space:]]*#.*/, "", line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            return line
        }
        {
            line = clean($0)
            if (line == "[plugins.\"" plugin "\"]") {
                in_plugin = 1
                next
            }
            if (in_plugin && line ~ /^\[/) exit
        }
        in_plugin && line ~ /^enabled[[:space:]]*=/ {
            sub(/^[^=]*=[[:space:]]*/, "", line)
            print line
            exit
        }
    ' "$config"
}

dedupes_managed_workflow_plugins() {
    tmp_home="$(mktemp -d)"
    mkdir -p "$tmp_home/.codex"
    cat >"$tmp_home/.codex/config.toml" <<'TOML'
[plugins."superpowers@dotfiles-workflows"]
enabled = true

[plugins."superpowers@openai-curated"] # account-provisioned
enabled = true # duplicate

[plugins."superpowers@claude-plugins-official"]
enabled = true

[plugins."ecc@dotfiles-workflows"]
enabled = true

[plugins."ecc@ecc"] # upstream marketplace
enabled = true # duplicate

[plugins."unrelated@example"]
enabled = true
TOML

    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >/dev/null

    [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "superpowers@dotfiles-workflows")" = false ] &&
        [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "superpowers@openai-curated")" = false ] &&
        [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "superpowers@claude-plugins-official")" = false ] &&
        [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "ecc@dotfiles-workflows")" = false ] &&
        [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "ecc@ecc")" = false ] &&
        [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "unrelated@example")" = true ] || {
            rm -rf "$tmp_home"
            return 1
        }

    first_cksum="$(cksum "$tmp_home/.codex/config.toml")"
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >/dev/null
    second_cksum="$(cksum "$tmp_home/.codex/config.toml")"
    rm -rf "$tmp_home"
    [ "$first_cksum" = "$second_cksum" ]
}

assert "installer disables retired ECC and Superpowers Codex plugins" \
    dedupes_managed_workflow_plugins

dedupes_without_managed_copy() {
    tmp_home="$(mktemp -d)"
    mkdir -p "$tmp_home/.codex"
    cat >"$tmp_home/.codex/config.toml" <<'TOML'
[plugins."superpowers@openai-curated"]
enabled = true

[plugins."superpowers@claude-plugins-official"]
enabled = true
TOML
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >/dev/null
    [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "superpowers@openai-curated")" = false ] &&
        [ "$(plugin_enabled_value "$tmp_home/.codex/config.toml" "superpowers@claude-plugins-official")" = false ]
    rc=$?
    rm -rf "$tmp_home"
    return $rc
}

assert "installer disables Superpowers copies when the managed copy is absent" \
    dedupes_without_managed_copy

assert "plugin lifecycle re-runs workflow dedupe post-install" \
    rg -q '^reconcile_codex_workflow_plugins_for_install$' install/common/claude-plugins.sh

removes_stale_claude_web_codex_hook() {
    tmp_home="$(mktemp -d)"
    tmp_repo="$tmp_home/dotfiles"
    mkdir -p "$tmp_repo/.codex/hooks"
    printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"%s/.codex/hooks/session-start.sh"}]}]}}\n' \
        "$tmp_repo" >"$tmp_repo/.codex/hooks.json"
    printf '#!/bin/sh\n[ "${CLAUDE_CODE_REMOTE:-}" = true ] || exit 0\nexec "$PWD/bootstrap-cloud.sh"\n' \
        >"$tmp_repo/.codex/hooks/session-start.sh"

    for path in install zsh git ssh claude bin ghostty codex; do
        ln -s "$PWD/$path" "$tmp_repo/$path"
    done

    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$tmp_repo" bash install/common/link.sh >/dev/null
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$tmp_repo" bash install/common/link.sh >/dev/null
    result=0
    test ! -e "$tmp_repo/.codex/hooks.json" || result=1
    test ! -e "$tmp_repo/.codex/hooks/session-start.sh" || result=1
    test ! -e "$tmp_repo/.codex" || result=1
    rm -rf "$tmp_home"
    return "$result"
}

assert "installer removes stale Claude-web hooks from the Codex project surface" \
    removes_stale_claude_web_codex_hook

preserves_multi_command_codex_hook_manifest() {
    tmp_home="$(mktemp -d)"
    tmp_repo="$tmp_home/dotfiles"
    mkdir -p "$tmp_repo/.codex/hooks"
    printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"%s/.codex/hooks/session-start.sh"},{"type":"command","command":"echo keep-me"}]}]}}\n' \
        "$tmp_repo" >"$tmp_repo/.codex/hooks.json"
    printf '#!/bin/sh\n[ "${CLAUDE_CODE_REMOTE:-}" = true ] || exit 0\nexec "$PWD/bootstrap-cloud.sh"\n' \
        >"$tmp_repo/.codex/hooks/session-start.sh"

    for path in install zsh git ssh claude bin ghostty codex; do
        ln -s "$PWD/$path" "$tmp_repo/$path"
    done

    cp "$tmp_repo/.codex/hooks.json" "$tmp_home/manifest.before"
    cp "$tmp_repo/.codex/hooks/session-start.sh" "$tmp_home/script.before"
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$tmp_repo" bash install/common/link.sh >/dev/null
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$tmp_repo" bash install/common/link.sh >/dev/null
    result=0
    cmp -s "$tmp_repo/.codex/hooks.json" "$tmp_home/manifest.before" || result=1
    cmp -s "$tmp_repo/.codex/hooks/session-start.sh" "$tmp_home/script.before" || result=1
    rm -rf "$tmp_home"
    return "$result"
}

assert "installer preserves a multi-command Codex hook manifest" \
    preserves_multi_command_codex_hook_manifest

sweeps_empty_codex_project_dirs() {
    tmp_home="$(mktemp -d)"
    tmp_repo="$tmp_home/dotfiles"
    mkdir -p "$tmp_repo/.codex/hooks"

    for path in install zsh git ssh claude bin ghostty codex; do
        ln -s "$PWD/$path" "$tmp_repo/$path"
    done

    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$tmp_repo" bash install/common/link.sh >/dev/null
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$tmp_repo" bash install/common/link.sh >/dev/null
    result=0
    test ! -e "$tmp_repo/.codex" || result=1
    rm -rf "$tmp_home"
    return "$result"
}

assert "installer sweeps empty legacy Codex project dirs" \
    sweeps_empty_codex_project_dirs

preserves_codex_hook_with_unrecognized_script() {
    tmp_home="$(mktemp -d)"
    tmp_repo="$tmp_home/dotfiles"
    mkdir -p "$tmp_repo/.codex/hooks"
    printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"%s/.codex/hooks/session-start.sh"}]}]}}\n' \
        "$tmp_repo" >"$tmp_repo/.codex/hooks.json"
    printf '#!/bin/sh\necho not-the-legacy-bootstrap\n' \
        >"$tmp_repo/.codex/hooks/session-start.sh"

    for path in install zsh git ssh claude bin ghostty codex; do
        ln -s "$PWD/$path" "$tmp_repo/$path"
    done

    cp "$tmp_repo/.codex/hooks.json" "$tmp_home/manifest.before"
    cp "$tmp_repo/.codex/hooks/session-start.sh" "$tmp_home/script.before"
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$tmp_repo" bash install/common/link.sh >/dev/null
    result=0
    cmp -s "$tmp_repo/.codex/hooks.json" "$tmp_home/manifest.before" || result=1
    cmp -s "$tmp_repo/.codex/hooks/session-start.sh" "$tmp_home/script.before" || result=1
    rm -rf "$tmp_home"
    return "$result"
}

assert "installer preserves a Codex hook whose script is not the legacy bootstrap" \
    preserves_codex_hook_with_unrecognized_script

links_shared_workflow_surfaces() (
    tmp_home="$(mktemp -d)"
    trap 'rm -rf "$tmp_home"' EXIT
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >/dev/null
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >/dev/null
    for skill in repo-recall post-merge todos handoff kickoff voice brainstorming writing-specs writing-plans; do
        [ "$(readlink "$tmp_home/.codex/skills/$skill")" = "$PWD/claude/skills/$skill" ] || return 1
        [ -f "$tmp_home/.codex/skills/$skill/SKILL.md" ] || return 1
    done
    [ "$(readlink "$tmp_home/.codex/skills/herdr-orchestration")" = "$PWD/codex/skills/herdr-orchestration" ] || return 1
    [ -f "$tmp_home/.codex/skills/herdr-orchestration/SKILL.md" ] || return 1
    [ "$(readlink "$tmp_home/.codex/skills/review-change")" = "$PWD/codex/skills/review-change" ] || return 1
    [ -f "$tmp_home/.codex/skills/review-change/SKILL.md" ] || return 1
    printf 'A concrete fixture sentence.\n' >"$tmp_home/voice.txt"
    voice_resolver=$(sed -n '/^V=/,/^fi$/p' "$PWD/claude/skills/voice/SKILL.md")
    [ -n "$voice_resolver" ] || return 1
    for voice_home in "$tmp_home/.codex" "$tmp_home/missing-codex"; do
        HOME="$tmp_home" CODEX_HOME="$voice_home" CLAUDE_CONFIG_DIR="$tmp_home/.claude" \
            bash -c "$voice_resolver"'
                python3 "$V" lint \
                    --kind pr-body --file "$1" >/dev/null
            ' _ "$tmp_home/voice.txt" || return 1
    done
    [ "$(readlink "$tmp_home/.codex/rules/agent-lessons.md")" = "$PWD/claude/rules/personal/agent-lessons.md" ] || return 1
    [ "$(readlink "$tmp_home/.codex/hooks/herdr_worktree_guard.py")" = "$PWD/claude/hooks/herdr_worktree_guard.py" ] || return 1
    [ "$(rg -c 'command = .*herdr_worktree_guard.py' "$tmp_home/.codex/config.toml")" -eq 1 ] || return 1
    [ "$(readlink "$tmp_home/.codex/hooks/rm_guard.py")" = "$PWD/claude/hooks/rm_guard.py" ] || return 1
    [ "$(rg -c 'command = .*rm_guard.py' "$tmp_home/.codex/config.toml")" -eq 1 ] || return 1
    [ "$(readlink "$tmp_home/.codex/hooks/git_remote_guard.py")" = "$PWD/claude/hooks/git_remote_guard.py" ] || return 1
    [ "$(readlink "$tmp_home/.codex/hooks/planning_artifact_guard.py")" = "$PWD/claude/hooks/planning_artifact_guard.py" ] || return 1
    [ "$(rg -c 'command = .*planning_artifact_guard.py' "$tmp_home/.codex/config.toml")" -eq 1 ] || return 1
    [ "$(readlink "$tmp_home/.codex/hooks/signer_guard.py")" = "$PWD/claude/hooks/signer_guard.py" ] || return 1
    [ "$(rg -c 'command = .*signer_guard.py' "$tmp_home/.codex/config.toml")" -eq 1 ] || return 1
    [ "$(readlink "$tmp_home/.codex/hooks/shell_hint.py")" = "$PWD/claude/hooks/shell_hint.py" ] || return 1
    [ "$(rg -c 'command = .*shell_hint.py' "$tmp_home/.codex/config.toml")" -eq 1 ] || return 1
    rg -q 'matcher = ".*\|shell\|.*"' "$tmp_home/.codex/config.toml" || return 1
    python3 - "$tmp_home/.codex/config.toml" <<'PY' || return 1
import sys
import tomllib

with open(sys.argv[1], "rb") as source:
    config = tomllib.load(source)
entries = [entry for entry in config["hooks"]["PreToolUse"]
           if any("git_remote_guard.py" in hook["command"] for hook in entry["hooks"])]
assert len(entries) == 1
assert {"exec_command", "shell_command", "unified_exec", "apply_patch"} <= set(entries[0]["matcher"].split("|"))
PY
    printf '%s\n' '{"tool_name":"exec_command","tool_input":{"cmd":"herdr worktree create task"}}' |
        "$tmp_home/.codex/hooks/herdr_worktree_guard.py" >/dev/null 2>&1 && return 1
    [ "$?" -eq 2 ]
)

assert "installer shares maintained workflows and Herd guard with Codex" \
    links_shared_workflow_surfaces

preserves_custom_codex_lesson_destinations() (
    tmp_root="$(mktemp -d)"
    trap 'rm -rf "$tmp_root"' EXIT
    tmp_home="$tmp_root/absent-home"

    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >/dev/null
    [ "$(readlink "$tmp_home/.codex/rules/agent-lessons.md")" = "$PWD/claude/rules/personal/agent-lessons.md" ] || return 1
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >/dev/null
    [ "$(readlink "$tmp_home/.codex/rules/agent-lessons.md")" = "$PWD/claude/rules/personal/agent-lessons.md" ] || return 1

    file_home="$tmp_root/file-home"
    mkdir -p "$file_home/.codex/rules"
    printf 'custom lesson file\n' >"$file_home/.codex/rules/agent-lessons.md"
    HOME="$file_home" CODEX_HOME="$file_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >"$file_home/install.out" 2>"$file_home/install.err"
    [ ! -L "$file_home/.codex/rules/agent-lessons.md" ] || return 1
    [ "$(cat "$file_home/.codex/rules/agent-lessons.md")" = 'custom lesson file' ] || return 1
    rg -q -F "Preserving existing Codex path: $file_home/.codex/rules/agent-lessons.md" "$file_home/install.err" || return 1

    directory_home="$tmp_root/directory-home"
    mkdir -p "$directory_home/.codex/rules/agent-lessons.md"
    printf 'custom lesson directory\n' >"$directory_home/.codex/rules/agent-lessons.md/keep.txt"
    HOME="$directory_home" CODEX_HOME="$directory_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >"$directory_home/install.out" 2>"$directory_home/install.err"
    [ -d "$directory_home/.codex/rules/agent-lessons.md" ] || return 1
    [ "$(cat "$directory_home/.codex/rules/agent-lessons.md/keep.txt")" = 'custom lesson directory' ] || return 1
    [ ! -e "$directory_home/.codex/rules/agent-lessons.md/agent-lessons.md" ] || return 1
    rg -q -F "Preserving existing Codex path: $directory_home/.codex/rules/agent-lessons.md" "$directory_home/install.err" || return 1

)

assert "installer preserves custom Codex lesson files and directories" \
    preserves_custom_codex_lesson_destinations

preserves_custom_codex_skill_destinations() (
    tmp_home="$(mktemp -d)"
    trap 'rm -rf "$tmp_home"' EXIT
    for skill in repo-recall claude-plan-review; do
        mkdir -p "$tmp_home/.codex/skills/$skill"
        printf 'custom skill\n' >"$tmp_home/.codex/skills/$skill/SKILL.md"
    done
    for skill in todos co-review; do
        printf 'custom file\n' >"$tmp_home/.codex/skills/$skill"
    done
    ln -s "$tmp_home/missing-old-skill" "$tmp_home/.codex/skills/post-merge"
    mkdir -p "$tmp_home/custom-target"
    printf 'keep target\n' >"$tmp_home/custom-target/personal.txt"
    ln -s "$tmp_home/custom-target" "$tmp_home/.codex/skills/claude-spec-review"
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" bash install/common/link.sh >"$tmp_home/install.out" 2>"$tmp_home/install.err"
    for skill in repo-recall claude-plan-review; do
        [ ! -L "$tmp_home/.codex/skills/$skill" ] || return 1
        [ "$(cat "$tmp_home/.codex/skills/$skill/SKILL.md")" = 'custom skill' ] || return 1
        [ ! -e "$tmp_home/.codex/skills/$skill/$skill" ] || return 1
        rg -q -F "Preserving existing Codex path: $tmp_home/.codex/skills/$skill" "$tmp_home/install.err" || return 1
    done
    for skill in todos co-review; do
        [ ! -L "$tmp_home/.codex/skills/$skill" ] || return 1
        [ "$(cat "$tmp_home/.codex/skills/$skill")" = 'custom file' ] || return 1
        rg -q -F "Preserving existing Codex path: $tmp_home/.codex/skills/$skill" "$tmp_home/install.err" || return 1
    done
    [ "$(readlink "$tmp_home/.codex/skills/post-merge")" = "$PWD/claude/skills/post-merge" ] || return 1
    [ "$(readlink "$tmp_home/.codex/skills/claude-spec-review")" = "$PWD/codex/skills/claude-spec-review" ] || return 1
    [ "$(cat "$tmp_home/custom-target/personal.txt")" = 'keep target' ] || return 1
    [ ! -e "$tmp_home/custom-target/claude-spec-review" ]
)

assert "installer preserves custom skill directories and files while refreshing symlinks" \
    preserves_custom_codex_skill_destinations

preserves_custom_git_guard() (
    tmp_home="$(mktemp -d)"
    trap 'rm -rf "$tmp_home"' EXIT
    mkdir -p "$tmp_home/.codex/hooks"
    printf 'custom git guard\n' >"$tmp_home/.codex/hooks/git_remote_guard.py"
    HOME="$tmp_home" CODEX_HOME="$tmp_home/.codex" DOTFILEDIR="$PWD" \
        bash install/common/link.sh >/dev/null 2>"$tmp_home/install.err"
    [ ! -L "$tmp_home/.codex/hooks/git_remote_guard.py" ] || return 1
    [ "$(cat "$tmp_home/.codex/hooks/git_remote_guard.py")" = 'custom git guard' ] || return 1
    rg -q -F 'Preserving existing Codex path:' "$tmp_home/install.err"
)

assert "installer preserves a custom Codex git metadata guard" \
    preserves_custom_git_guard

isolates_fixture_codex_home() (
    caller_codex_home="$(mktemp -d)"
    trap 'rm -rf "$caller_codex_home"' EXIT
    printf '[plugins."ecc@ecc"]\nenabled = true\n' >"$caller_codex_home/config.toml"
    cp "$caller_codex_home/config.toml" "$caller_codex_home/config.before"
    result=0
    CODEX_HOME="$caller_codex_home" dedupes_managed_workflow_plugins || result=1
    cmp -s "$caller_codex_home/config.before" "$caller_codex_home/config.toml" || result=1
    return "$result"
)

assert "installer fixtures preserve an inherited caller Codex home" \
    isolates_fixture_codex_home
assert "live checkout keeps its untracked files" \
    still_present "$live_dir" "$live_before"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
