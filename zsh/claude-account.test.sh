#!/bin/sh
# claude-account.test.sh -- behavioral tests for zsh/claude-account.zsh.
#
# Runs the real functions in zsh against a stub `claude` CLI that records the
# CLAUDE_CONFIG_DIR it received (distinguishing empty from unset) and its
# argv, in a sandbox HOME. Covers the spec's failure matrix: routing
# precedence, the never-empty invariant, and the snapshot case (wrapper
# defined, helper and vars stripped).

set -u
# Every case declares its routing context; the machine running the suite
# may itself be personal-only or inherit an account from an orchestrator.
unset CLAUDE_PERSONAL_ONLY CLAUDE_CONFIG_DIR CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR WORKFLOW_PERSONAL_ACCOUNT OP_ENV_FILE OP_ENV_ACTIVE GH_TOKEN

ACCT=zsh/claude-account.zsh
if [ ! -f "$ACCT" ]; then
    echo "FAIL: $ACCT not found (run from repo root)" >&2
    exit 2
fi

PASS=0
FAIL=0
pass() { printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL  %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

# --- static assertions (always run) ---
# Extract the claude() body, strip comments (the implementation comments
# reference the helper by name), then look for a real invocation.
if awk '/^function claude\(\)/,/^}/' "$ACCT" | sed 's/#.*//' | grep -q '_claude_config_dir'; then
    fail "wrapper is self-contained (no helper call in claude())"
else
    pass "wrapper is self-contained (no helper call in claude())"
fi

if ! command -v zsh >/dev/null 2>&1; then
    echo "SKIP: zsh not installed; behavioral cases run in CI (which installs zsh)"
    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
    [ "$FAIL" = 0 ]
    exit $?
fi

REPO="$(pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/claude-account-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
# Canonicalize: the wrapper normalizes with :A, so expectations must be
# symlink-free paths (macOS mktemp returns /var/..., which :A rewrites
# to /private/var/...).
TMP="$(cd "$TMP" && pwd -P)"
SBHOME="$TMP/home"
mkdir -p "$SBHOME/Git/work/proj" "$SBHOME/elsewhere" "$TMP/bin"

# Stub claude: records the env value (or UNSET) and each argv element on
# its own line (boundary-preserving), exits 0.
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
{
    printf 'cfg=%s\n' "${CLAUDE_CONFIG_DIR-UNSET}"
    for a in "$@"; do printf 'arg=%s\n' "$a"; done
} > "$RECORD"
exit 0
EOF
chmod +x "$TMP/bin/claude"

# run_case <label> <cwd> <zsh-body> <expected-cfg> [expected-argv]
# expected-argv is the space-joined argv (our expectations contain no
# spaces inside a single argument; per-arg lines remain in $RECORD).
# Sources claude-account.zsh directly (Task 2 adds .zshenv-driven modes).
run_case() {
    label="$1" cwd="$2" body="$3" want_cfg="$4" want_argv="${5-}"
    rec="$TMP/rec"
    : > "$rec"
    RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
        zsh -c "cd '$cwd' && source '$REPO/$ACCT' && $body" >/dev/null 2>&1
    got_cfg="$(sed -n 's/^cfg=//p' "$rec")"
    got_argv="$(sed -n 's/^arg=//p' "$rec" | tr '\n' ' ')"
    got_argv="${got_argv% }"
    if [ "$got_cfg" = "$want_cfg" ] && { [ -z "$want_argv" ] || [ "$got_argv" = "$want_argv" ]; }; then
        pass "$label"
    else
        fail "$label (cfg='$got_cfg' argv='$got_argv')"
    fi
}

# 1. The native default account requires an unset config variable; explicitly
# setting ~/.claude selects a separate authentication namespace in the CLI.
run_case "personal cwd uses native default account (config unset)" \
    "$SBHOME/elsewhere" "claude -p hi" "UNSET" "-p hi"

# 2. Work cwd, env unset: work dir injected.
run_case "work cwd routes to ~/.claude-work" \
    "$SBHOME/Git/work/proj" "claude" "$SBHOME/.claude-work"

# 3. Symlinked path INTO the work tree: cwd is a symlink outside the tree
# whose target is inside it; ${PWD:A} resolves to the real work-tree
# location, so it routes to work.
mkdir -p "$SBHOME/Git/work/real-proj"
ln -s "$SBHOME/Git/work/real-proj" "$SBHOME/work-shortcut"
run_case "symlinked path into work tree routes to work" \
    "$SBHOME/work-shortcut" "claude" "$SBHOME/.claude-work"

# 4. Non-empty env wins in unknown and work directories.
run_case "non-empty env wins from unknown cwd" \
    "$SBHOME/elsewhere" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude" "$SBHOME/custom"
run_case "non-empty env wins from work cwd" \
    "$SBHOME/Git/work/proj" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude" "$SBHOME/custom"
run_case "relative env value is normalized to absolute" \
    "$SBHOME/elsewhere" "CLAUDE_CONFIG_DIR=relcfg claude" "$SBHOME/elsewhere/relcfg"

# 5. Exported-empty env is consumed, never propagated.
run_case "exported-empty env treated as unset (personal cwd)" \
    "$SBHOME/elsewhere" "export CLAUDE_CONFIG_DIR=; claude" "UNSET"
run_case "exported-empty env treated as unset (work cwd)" \
    "$SBHOME/Git/work/proj" "export CLAUDE_CONFIG_DIR=; claude" "$SBHOME/.claude-work"

# 6. --personal overrides everything incl. custom env; flag not forwarded.
run_case "--personal beats custom env, flag filtered" \
    "$SBHOME/Git/work/proj" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude --personal -p hi" \
    "UNSET" "-p hi"
# Per spec, every argv element equal to --personal is the flag, even
# after -- (matches today's filter): it forces personal and is removed.
run_case "--personal after -- still forces personal and is filtered" \
    "$SBHOME/Git/work/proj" "claude -- --personal" "UNSET" "--"

# 7. Pre-set CLAUDE_WORK_* values are honored.
mkdir -p "$SBHOME/alt-tree/x"
run_case "pre-set CLAUDE_WORK_TREE/CONFIG_DIR are honored" \
    "$SBHOME/alt-tree/x" \
    "CLAUDE_WORK_TREE=$SBHOME/alt-tree CLAUDE_WORK_CONFIG_DIR=$SBHOME/.alt-work claude" \
    "$SBHOME/.alt-work"

# 8. Snapshot simulation: helper and vars stripped, wrapper still routes.
run_case "snapshot: helper+vars stripped, work cwd still routes" \
    "$SBHOME/Git/work/proj" \
    "unfunction _claude_config_dir; unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR; claude" \
    "$SBHOME/.claude-work"

# A personal-only machine must never launch through an inherited work or
# custom config, regardless of directory ownership.
run_case "personal-only machine routes work cwd to personal account" \
    "$SBHOME/Git/work/proj" "CLAUDE_PERSONAL_ONLY=1 claude" "UNSET"
run_case "personal-only machine overrides inherited work account" \
    "$SBHOME/Git/work/proj" \
    "CLAUDE_PERSONAL_ONLY=1 CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "personal-only machine overrides custom account in unknown cwd" \
    "$SBHOME/elsewhere" \
    "CLAUDE_PERSONAL_ONLY=1 CLAUDE_CONFIG_DIR=$SBHOME/custom claude" "UNSET"
run_case "personal-only machine ignores alternate work config" \
    "$SBHOME/Git/work/proj" \
    "CLAUDE_PERSONAL_ONLY=1 CLAUDE_WORK_CONFIG_DIR=$SBHOME/custom claude" "UNSET"
run_case "personal-only flag zero preserves work routing" \
    "$SBHOME/Git/work/proj" "CLAUDE_PERSONAL_ONLY=0 claude" "$SBHOME/.claude-work"
run_case "explicit default config normalizes to the native personal account" \
    "$SBHOME/Git/work/proj" "CLAUDE_CONFIG_DIR=$SBHOME/.claude claude" "UNSET"
run_case "snapshot: personal-only machine remains personal without helper" \
    "$SBHOME/Git/work/proj" \
    "unfunction _claude_config_dir; unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR; CLAUDE_PERSONAL_ONLY=1 CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" \
    "UNSET"

# Known personal ownership must win over inherited work/custom account
# settings. Use real Git repositories so external worktree routing depends
# on their canonical common directory, not a guessed worktree name.
PERSONAL="$SBHOME/Git/personal/proj"
PERSONAL_WT="$SBHOME/elsewhere/personal-worktree"
PERSONAL_WORK_WT="$SBHOME/Git/work/personal-worktree"
mkdir -p "$PERSONAL/nested" "$SBHOME/Git/personal-other"
git_fixture() {
    env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        git -c core.hooksPath=/dev/null -c commit.gpgsign=false \
        -c user.name=Test -c user.email=test@example.invalid "$@"
}
git_fixture init -q "$PERSONAL" || exit 2
git_fixture -C "$PERSONAL" commit -q --allow-empty -m fixture || exit 2
git_fixture -C "$PERSONAL" worktree add -q --detach "$PERSONAL_WT" || exit 2
git_fixture -C "$PERSONAL" worktree add -q --detach "$PERSONAL_WORK_WT" || exit 2
SEPARATE_WORK="$SBHOME/Git/personal/separate-work-metadata"
SEPARATE_EXTERNAL="$SBHOME/Git/personal/separate-external-metadata"
git_fixture init -q --separate-git-dir "$SBHOME/Git/work/personal-metadata.git" "$SEPARATE_WORK" || exit 2
git_fixture init -q --separate-git-dir "$SBHOME/external-personal-metadata.git" "$SEPARATE_EXTERNAL" || exit 2
mkdir -p "$PERSONAL_WT/nested"
ln -s "$PERSONAL" "$SBHOME/personal-shortcut"

run_case "personal repo overrides inherited work account" \
    "$PERSONAL" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "personal repo overrides inherited custom account" \
    "$PERSONAL" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude" "UNSET"
run_case "personal repo overrides inherited relative custom account" \
    "$PERSONAL" "CLAUDE_CONFIG_DIR=custom claude" "UNSET"
run_case "personal subdirectory overrides inherited work account" \
    "$PERSONAL/nested" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "symlink to personal repo overrides inherited work account" \
    "$SBHOME/personal-shortcut" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "external personal worktree overrides inherited work account" \
    "$PERSONAL_WT" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "external personal worktree subdirectory overrides custom account" \
    "$PERSONAL_WT/nested" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude" "UNSET"
run_case "personal worktree in work tree still uses personal account" \
    "$PERSONAL_WORK_WT" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "personal repo overrides overlapping work-tree setting" \
    "$PERSONAL" "CLAUDE_WORK_TREE=$SBHOME/Git claude" "UNSET"
run_case "inherited Git directory cannot mask personal ownership" \
    "$PERSONAL_WT" "GIT_DIR=$SBHOME/nonexistent CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "snapshot: personal root stays safe with helper and vars stripped" \
    "$PERSONAL" \
    "unfunction _claude_config_dir; unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR; CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" \
    "UNSET"
run_case "snapshot: external personal worktree stays safe with helper stripped" \
    "$PERSONAL_WT" \
    "unfunction _claude_config_dir; unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR; CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" \
    "UNSET"
run_case "personal path prefix requires a directory boundary" \
    "$SBHOME/Git/personal-other" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "$SBHOME/.claude-work"
run_case "personal checkout overrides separate Git metadata under work" \
    "$SEPARATE_WORK" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "personal checkout overrides separate Git metadata outside both trees" \
    "$SEPARATE_EXTERNAL" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
run_case "snapshot: personal checkout remains safe with separate work metadata" \
    "$SEPARATE_WORK" \
    "unfunction _claude_config_dir; CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"

# Git cannot recover the primary checkout path when it uses a separate Git
# directory and this linked checkout is external. Inherited work and custom
# routes must fail closed; an explicit personal request remains authorized.
SEPARATE_PRIMARY="$SBHOME/Git/personal/separate-primary"
SEPARATE_METADATA="$TMP/metadata/separate-primary.git"
SEPARATE_LINKED="$TMP/external-separate-linked"
mkdir -p "$(dirname "$SEPARATE_METADATA")"
git_fixture init -q --separate-git-dir "$SEPARATE_METADATA" "$SEPARATE_PRIMARY" || exit 2
git_fixture -C "$SEPARATE_PRIMARY" commit -q --allow-empty -m fixture || exit 2
git_fixture -C "$SEPARATE_PRIMARY" worktree add -q --detach "$SEPARATE_LINKED" || exit 2
run_refusal() {
    label="$1" cwd="$2" body="$3"
    rec="$TMP/rec"
    : > "$rec"
    out="$(RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
        zsh -c "cd '$cwd' && source '$REPO/$ACCT' && $body" 2>&1)"
    rc=$?
    if [ "$rc" = 2 ] && [ ! -s "$rec" ] && case "$out" in *ambiguous*) true;; *) false;; esac; then
        pass "$label"
    else
        fail "$label (status=$rc output='$out')"
    fi
}
run_refusal "external linked separate metadata refuses inherited work route" \
    "$SEPARATE_LINKED" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude"
run_refusal "external linked separate metadata refuses inherited custom route" \
    "$SEPARATE_LINKED" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude"
run_case "external linked separate metadata accepts explicit personal route" \
    "$SEPARATE_LINKED" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude --personal" "UNSET"

# Unsetting the child's config must not alter its parent shell's account.
out="$(RECORD="$TMP/rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$PERSONAL' && source '$REPO/$ACCT' && export CLAUDE_CONFIG_DIR='$SBHOME/.claude-work'; claude; print -r -- \"\$CLAUDE_CONFIG_DIR\"")"
if [ "$out" = "$SBHOME/.claude-work" ]; then
    pass "personal launch preserves the parent shell's inherited work config"
else
    fail "personal launch preserves the parent shell's inherited work config (got '$out')"
fi

# PR99: external work worktrees use the selected repository account. Keep
# personal quota native and refuse launches when Git cannot prove ownership.
LINKED_WORK="$SBHOME/.herdr/worktrees/wrepo/wt"
LINKED_PERSONAL="$SBHOME/.herdr/worktrees/prepo/wt"
for repo in "$SBHOME/Git/work/wrepo" "$SBHOME/elsewhere/prepo"; do
    git_fixture init -q "$repo" || exit 2
    git_fixture -C "$repo" commit -q --allow-empty -m fixture || exit 2
done
git_fixture -C "$SBHOME/Git/work/wrepo" worktree add -q --detach "$LINKED_WORK" || exit 2
git_fixture -C "$SBHOME/elsewhere/prepo" worktree add -q --detach "$LINKED_PERSONAL" || exit 2
mkdir -p "$LINKED_WORK/sub"
run_case "linked worktree of a work repo routes to work" \
    "$LINKED_WORK" "claude" "$SBHOME/.claude-work"
run_case "subdirectory of a linked work worktree routes to work" \
    "$LINKED_WORK/sub" "claude" "$SBHOME/.claude-work"
run_case "linked worktree of a personal repo keeps native personal account" \
    "$LINKED_PERSONAL" "claude" "UNSET"
run_case "main checkout outside the work tree keeps native personal account" \
    "$SBHOME/elsewhere/prepo" "claude" "UNSET"
run_case "--personal overrides linked work repository and is filtered" \
    "$LINKED_WORK" "claude --personal -p hi" "UNSET" "-p hi"
run_case "explicit account overrides linked work repository default" \
    "$LINKED_WORK" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude" "$SBHOME/custom"
run_case "snapshot: helper and vars absent, linked worktree still routes" \
    "$LINKED_WORK" \
    "unfunction _claude_config_dir; unset CLAUDE_WORK_TREE CLAUDE_WORK_CONFIG_DIR; claude" \
    "$SBHOME/.claude-work"

mkdir -p "$TMP/personal-child"
cat > "$TMP/personal-child/claude" <<'EOF'
#!/bin/sh
printf '%s\n' "${CLAUDE_CONFIG_DIR-UNSET}" > "$RECORD.cfg"
printf '%s\n' "${CLAUDE_PERSONAL_ONLY-UNSET}" > "$RECORD.machine"
exec python3 "$CONTEXT_PROBE" account-scope --cwd "$PWD" --runtime claude > "$RECORD.scope"
EOF
chmod +x "$TMP/personal-child/claude"
out="$(RECORD="$TMP/rec" CONTEXT_PROBE="$REPO/claude/skills/lib/workflow_context.py" \
    HOME="$SBHOME" PATH="$TMP/personal-child:$TMP/bin:$PATH" \
    zsh -c "cd '$LINKED_WORK' && source '$REPO/$ACCT' && export CLAUDE_CONFIG_DIR='$SBHOME/.claude-work'; unset WORKFLOW_PERSONAL_ACCOUNT; claude --personal; printf '%s|%s' \"\$CLAUDE_CONFIG_DIR\" \"\${WORKFLOW_PERSONAL_ACCOUNT-UNSET}\"")"
kind="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["kind"])' "$TMP/rec.scope")"
if [ "$kind" = personal ] && [ "$(cat "$TMP/rec.cfg")" = UNSET ] \
    && [ "$(cat "$TMP/rec.machine")" = UNSET ] \
    && [ "$out" = "$SBHOME/.claude-work|UNSET" ]; then
    pass "personal linked-worktree child retains account scope without changing caller or machine policy"
else
    fail "personal linked-worktree child retains account scope (kind='$kind' caller='$out')"
fi

mkdir -p "$TMP/no-git" "$TMP/malformed-git"
ln -s "$(command -v python3)" "$TMP/no-git/python3"
ln -s "$TMP/bin/claude" "$TMP/no-git/claude"
run_refusal "git absent: linked worktree refuses unverified account" \
    "$LINKED_WORK" "PATH='$TMP/no-git' claude"
cat > "$TMP/malformed-git/git" <<'EOF'
#!/bin/sh
printf '%s\n%s\n' "$HOME/Git/work/wrepo/.git" "corrupted-second-line"
EOF
chmod +x "$TMP/malformed-git/git"
run_refusal "multiline git output refuses unverified account" \
    "$LINKED_WORK" "PATH='$TMP/malformed-git':\$PATH claude"

: > "$TMP/rec"
err="$(RECORD="$TMP/rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -ec "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && claude" 2>&1 >/dev/null)"
rc=$?
got_cfg="$(sed -n 's/^cfg=//p' "$TMP/rec")"
if [ "$rc" = 0 ] && [ -z "$err" ] && [ "$got_cfg" = UNSET ]; then
    pass "set -e: non-repository cwd uses native personal without git noise"
else
    fail "set -e: non-repository cwd uses native personal (rc=$rc err='$err' cfg='$got_cfg')"
fi

# 9. Wrapper exit status passes through.
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
printf 'cfg=%s\nargv=%s\n' "${CLAUDE_CONFIG_DIR-UNSET}" "$*" > "$RECORD"
exit 7
EOF
chmod +x "$TMP/bin/claude"
RECORD="$TMP/rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && claude" >/dev/null 2>&1
rc=$?
if [ "$rc" = 7 ]; then
    pass "exit status passes through"
else
    fail "exit status passes through (got $rc, want 7)"
fi
# restore the recording stub
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
{
    printf 'cfg=%s\n' "${CLAUDE_CONFIG_DIR-UNSET}"
    printf 'argv=%s\n' "$*"
} > "$RECORD"
exit 0
EOF
chmod +x "$TMP/bin/claude"

# 10. claude-account labels.
acct_case() {
    label="$1" cwd="$2" envp="$3" want="$4"
    out="$(HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
        zsh -c "cd '$cwd' && source '$REPO/$ACCT' && $envp claude-account" 2>/dev/null)"
    case "$out" in
        "$want"*) pass "$label" ;;
        *) fail "$label (got '$out')" ;;
    esac
}
acct_case "claude-account: personal label" "$SBHOME/elsewhere" "" "personal"
acct_case "claude-account: work label" "$SBHOME/Git/work/proj" "" "work"
acct_case "claude-account: custom label" "$SBHOME/elsewhere" "CLAUDE_CONFIG_DIR=$SBHOME/custom" "custom"
acct_case "claude-account: linked work repository label" "$LINKED_WORK" "" "work"
acct_case "claude-account: linked personal repository label" "$LINKED_PERSONAL" "" "personal"
acct_case "claude-account: personal-only machine overrides work account" "$SBHOME/Git/work/proj" \
    "CLAUDE_PERSONAL_ONLY=1 CLAUDE_CONFIG_DIR=$SBHOME/.claude-work" "personal"
acct_case "claude-account: personal-only machine overrides unknown custom account" "$SBHOME/elsewhere" \
    "CLAUDE_PERSONAL_ONLY=1 CLAUDE_CONFIG_DIR=$SBHOME/custom" "personal"
acct_case "claude-account: personal repo overrides work label" "$PERSONAL" \
    "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work" "personal"
acct_case "claude-account: external personal worktree overrides work label" "$PERSONAL_WT" \
    "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work" "personal"
acct_case "claude-account: personal repo overrides overlapping work tree" "$PERSONAL" \
    "CLAUDE_WORK_TREE=$SBHOME/Git" "personal"
acct_case "claude-account: personal checkout overrides separate work metadata" "$SEPARATE_WORK" \
    "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work" "personal"
acct_case "claude-account: personal checkout overrides separate external metadata" "$SEPARATE_EXTERNAL" \
    "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work" "personal"

# --- shell-mode matrix: wrapper defined via .zshenv in -lc / -c / -ic ---
# ZDOTDIR sandbox mirrors the installed layout: $ZDOTDIR/.zshenv is a
# symlink to the repo file, so the sibling-path resolution is exercised.
ZDIR="$TMP/zdot"
mkdir -p "$ZDIR"
ln -s "$REPO/zsh/.zshenv" "$ZDIR/.zshenv"

# run_mode <label> <zsh-flags> <cwd> <zsh-body> <expected-cfg>
run_mode() {
    label="$1" flags="$2" cwd="$3" body="$4" want_cfg="$5"
    rec="$TMP/rec"
    : > "$rec"
    RECORD="$rec" HOME="$SBHOME" ZDOTDIR="$ZDIR" PATH="$TMP/bin:$PATH" \
        zsh "$flags" "cd '$cwd' && $body" >/dev/null 2>&1
    got_cfg="$(sed -n 's/^cfg=//p' "$rec")"
    if [ "$got_cfg" = "$want_cfg" ]; then
        pass "$label"
    else
        fail "$label (cfg='$got_cfg')"
    fi
}

# The full precedence ladder per startup mode (spec: matrix rows apply to
# every shell mode). Reuses the sandbox dirs and work-shortcut symlink
# created by the Task 1 cases.
for mode in "-lc" "-c" "-ic"; do
    run_mode "zsh $mode: linked work repository routes to work" \
        "$mode" "$LINKED_WORK" "claude" "$SBHOME/.claude-work"
    run_mode "zsh $mode: personal-only machine overrides inherited work account" \
        "$mode" "$SBHOME/Git/work/proj" \
        "CLAUDE_PERSONAL_ONLY=1 CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
    run_mode "zsh $mode: personal repo overrides inherited work account" \
        "$mode" "$PERSONAL" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
    run_mode "zsh $mode: external personal worktree overrides inherited work account" \
        "$mode" "$PERSONAL_WT" "CLAUDE_CONFIG_DIR=$SBHOME/.claude-work claude" "UNSET"
    run_mode "zsh $mode: personal cwd routes to ~/.claude" \
        "$mode" "$SBHOME/elsewhere" "claude" "UNSET"
    run_mode "zsh $mode: work cwd routes to ~/.claude-work" \
        "$mode" "$SBHOME/Git/work/proj" "claude" "$SBHOME/.claude-work"
    run_mode "zsh $mode: symlinked work path routes to work" \
        "$mode" "$SBHOME/work-shortcut" "claude" "$SBHOME/.claude-work"
    run_mode "zsh $mode: non-empty env wins" \
        "$mode" "$SBHOME/Git/work/proj" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude" "$SBHOME/custom"
    run_mode "zsh $mode: exported-empty env consumed (work cwd)" \
        "$mode" "$SBHOME/Git/work/proj" "CLAUDE_CONFIG_DIR= claude" "$SBHOME/.claude-work"
    run_mode "zsh $mode: exported-empty env consumed (personal cwd)" \
        "$mode" "$SBHOME/elsewhere" "CLAUDE_CONFIG_DIR= claude" "UNSET"
    run_mode "zsh $mode: --personal beats custom env" \
        "$mode" "$SBHOME/Git/work/proj" "CLAUDE_CONFIG_DIR=$SBHOME/custom claude --personal" "UNSET"
done

# .zshenv contract: silent on success, no external commands.
out="$(HOME="$SBHOME" ZDOTDIR="$ZDIR" zsh -c 'true' 2>&1)"
if [ -z "$out" ]; then
    pass ".zshenv is silent on startup"
else
    fail ".zshenv is silent on startup (got: $out)"
fi
if grep -vE '^[[:space:]]*#|^[[:space:]]*$' zsh/.zshenv | grep -qE '\$\(|`'; then
    fail ".zshenv runs no external commands (no command substitution)"
else
    pass ".zshenv runs no external commands (no command substitution)"
fi

# Degraded state 1: dangling ~/.zshenv symlink is a silent no-op.
ZBROKEN="$TMP/zdot-broken"
mkdir -p "$ZBROKEN"
ln -s "$TMP/nonexistent/.zshenv" "$ZBROKEN/.zshenv"
out="$(HOME="$SBHOME" ZDOTDIR="$ZBROKEN" zsh -c 'true' 2>&1)"
if [ -z "$out" ]; then
    pass "broken .zshenv link degrades to silent no-op"
else
    fail "broken .zshenv link degrades to silent no-op (got: $out)"
fi

# Degraded state 2: the tracked .zshenv runs but its sibling
# claude-account.zsh is missing -> silent, and claude falls through to
# the bare binary (stub sees no injected value).
ZDEG="$TMP/zdot-degraded"
mkdir -p "$ZDEG/zsh-copy"
cp "$REPO/zsh/.zshenv" "$ZDEG/zsh-copy/.zshenv"
ln -s "$ZDEG/zsh-copy/.zshenv" "$ZDEG/.zshenv"
: > "$TMP/rec"
out="$(RECORD="$TMP/rec" HOME="$SBHOME" ZDOTDIR="$ZDEG" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/Git/work/proj' && claude" 2>&1)"
got_cfg="$(sed -n 's/^cfg=//p' "$TMP/rec")"
if [ -z "$out" ] && [ "$got_cfg" = "UNSET" ]; then
    pass "missing sibling: silent no-op, bare binary runs"
else
    fail "missing sibling: silent no-op, bare binary runs (out='$out' cfg='$got_cfg')"
fi

# Degraded state 3: unreadable sibling -> same silent no-op (-r guard).
cp "$REPO/zsh/claude-account.zsh" "$ZDEG/zsh-copy/claude-account.zsh"
chmod 000 "$ZDEG/zsh-copy/claude-account.zsh"
: > "$TMP/rec"
out="$(RECORD="$TMP/rec" HOME="$SBHOME" ZDOTDIR="$ZDEG" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/Git/work/proj' && claude" 2>&1)"
got_cfg="$(sed -n 's/^cfg=//p' "$TMP/rec")"
chmod 644 "$ZDEG/zsh-copy/claude-account.zsh"
if [ -z "$out" ] && [ "$got_cfg" = "UNSET" ]; then
    pass "unreadable sibling: silent no-op, bare binary runs"
else
    fail "unreadable sibling: silent no-op, bare binary runs (out='$out' cfg='$got_cfg')"
fi

# ~/.zshenv.local is sourced when present.
echo 'export ZSHENV_LOCAL_MARK=1' > "$SBHOME/.zshenv.local"
val="$(HOME="$SBHOME" ZDOTDIR="$ZDIR" zsh -c 'echo "${ZSHENV_LOCAL_MARK:-missing}"' 2>/dev/null)"
rm -f "$SBHOME/.zshenv.local"
if [ "$val" = "1" ]; then
    pass ".zshenv sources ~/.zshenv.local"
else
    fail ".zshenv sources ~/.zshenv.local (got '$val')"
fi

# run_case expects one "arg=<value>" line per argv element; restore that
# stub shape (the two rewrites above left the boundary-losing "argv=$*" one).
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
{
    printf 'cfg=%s\n' "${CLAUDE_CONFIG_DIR-UNSET}"
    for a in "$@"; do printf 'arg=%s\n' "$a"; done
} > "$RECORD"
exit 0
EOF
chmod +x "$TMP/bin/claude"

# Recording caffeinate stub: no case starts the real one.
cat >"$TMP/bin/caffeinate" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$CAFF"
EOF
chmod +x "$TMP/bin/caffeinate"
CAFF="$TMP/caff"; export CAFF; : >"$CAFF"

PREFIX='--agent director --settings {"crossSessionInbound":"accept","autoCompactWindow":350000} --plugin-dir '"$REPO"'/claude/plugins/herdr-fleet --plugin-dir '"$REPO"'/claude/plugins/herdr-usage'
rec="$TMP/rec"; : >"$rec"
RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && unset HERDR_ENV && director" >/dev/null 2>"$TMP/err"
rc=$?
if [ "$rc" = 2 ] && [ ! -s "$rec" ] && [ ! -s "$CAFF" ] && grep -q 'HERDR_ENV is not 1' "$TMP/err"; then
    pass "director refuses outside a herdr pane"
else
    fail "director refuses outside a herdr pane (rc=$rc)"
fi
run_case "director adds auto permission mode by default" \
    "$SBHOME/elsewhere" "HERDR_ENV=1 director" "UNSET" "$PREFIX --permission-mode auto"
run_case "director passes --permission-mode manual through" \
    "$SBHOME/elsewhere" "HERDR_ENV=1 director --permission-mode manual" \
    "UNSET" "$PREFIX --permission-mode manual"
run_case "director passes --permission-mode default through" \
    "$SBHOME/elsewhere" "HERDR_ENV=1 director --permission-mode default" \
    "UNSET" "$PREFIX --permission-mode default"
run_case "director passes --permission-mode=default through" \
    "$SBHOME/elsewhere" "HERDR_ENV=1 director --permission-mode=default" \
    "UNSET" "$PREFIX --permission-mode=default"
run_case "director keeps work-account routing" \
    "$SBHOME/Git/work/proj" "HERDR_ENV=1 director" "$SBHOME/.claude-work"

mkdir -p "$SBHOME/Git/personal/dotfiles/sub"
GUARD="--allowedTools Read(/**) Edit(/**) Read(~/.herdr/worktrees/dotfiles/**) Edit(~/.herdr/worktrees/dotfiles/**)"
GPREFIX="--agent director $GUARD ${PREFIX#--agent director }"
run_case "director in the dotfiles checkout passes the guard-edit rules once" \
    "$SBHOME/Git/personal/dotfiles" "HERDR_ENV=1 director" "UNSET" \
    "$GPREFIX --permission-mode auto"
run_case "director under the dotfiles checkout passes the guard-edit rules" \
    "$SBHOME/Git/personal/dotfiles/sub" "HERDR_ENV=1 director" "UNSET" \
    "$GPREFIX --permission-mode auto"

run_case "director keeps a prompt clear of the variadic guard rules" \
    "$SBHOME/Git/personal/dotfiles" "HERDR_ENV=1 director fix-it --permission-mode manual" "UNSET" \
    "$GPREFIX fix-it --permission-mode manual"

run_case "director --afk opens with the /afk prompt" \
    "$SBHOME/Git/personal/dotfiles" "HERDR_ENV=1 director --afk --permission-mode manual" "UNSET" \
    "$GPREFIX /afk --permission-mode manual"

run_case "director --afk survives a trailing variadic flag" \
    "$SBHOME/Git/personal/dotfiles" "HERDR_ENV=1 director --afk --allowedTools Read Bash" "UNSET" \
    "$GPREFIX --permission-mode auto /afk --allowedTools Read Bash"

# With the plugin directory missing, director launches with no --plugin-dir.
rec="$TMP/rec"; : >"$rec"
RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && DOTFILES_FLEET_PLUGIN='$TMP/missing' && DOTFILES_USAGE_PLUGIN='$TMP/missing' && HERDR_ENV=1 director" >/dev/null 2>&1
if [ -s "$rec" ] && ! grep -q -- '--plugin-dir' "$rec"; then
    pass "director omits --plugin-dir when the plugin directory is missing"
else
    fail "director omits --plugin-dir when the plugin directory is missing"
fi

# A missing usage directory drops only its own --plugin-dir.
rec="$TMP/rec"; : >"$rec"
RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && DOTFILES_USAGE_PLUGIN='$TMP/missing' && HERDR_ENV=1 director" >/dev/null 2>&1
if grep -q -- 'plugins/herdr-fleet' "$rec" && ! grep -q -- 'herdr-usage' "$rec"; then
    pass "director omits the usage plugin when its directory is missing"
else
    fail "director omits the usage plugin when its directory is missing"
fi

# caffeinate binds to the launch subshell: the stub claude records its pid
# chain and exits 7; the pid caffeinate got must be in that chain and must not
# be the calling shell.
mkdir -p "$TMP/bin7"
cp "$TMP/bin/caffeinate" "$TMP/bin7/caffeinate"
cat >"$TMP/bin7/claude" <<'EOF'
#!/bin/sh
i=0; while [ ! -s "$CAFF" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
p=$$; while [ "$p" -gt 1 ]; do echo "$p"; p=$(ps -o ppid= -p "$p" | tr -d ' '); done > "$CHAIN"
exit 7
EOF
chmod +x "$TMP/bin7/claude"
: >"$CAFF"
CHAIN="$TMP/chain" HOME="$SBHOME" PATH="$TMP/bin7:$PATH" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && echo \$\$ > '$TMP/top' && HERDR_ENV=1 director" >/dev/null 2>&1
rc=$?
wpid="$(sed -n 3p "$CAFF")"
if [ "$rc" = 7 ]; then
    pass "director returns claude's exit status"
else
    fail "director returns claude's exit status (rc=$rc)"
fi
if [ "$(sed -n 1p "$CAFF")" = -is ] && [ "$(sed -n 2p "$CAFF")" = -w ] \
    && [ "$(wc -l <"$CAFF" | tr -d ' ')" = 3 ] && grep -qx "$wpid" "$TMP/chain" \
    && [ "$wpid" != "$(cat "$TMP/top")" ]; then
    pass "director binds caffeinate -is -w to the launch subshell"
else
    fail "director binds caffeinate -is -w to the launch subshell (caff='$(tr '\n' ' ' <"$CAFF")')"
fi

# Without caffeinate on PATH: same argv, empty stderr, status propagated.
mkdir -p "$TMP/sys" "$TMP/bin8"
for d in $(printf '%s' "$PATH" | tr ':' ' '); do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
        n="${f##*/}"
        [ "$n" = caffeinate ] || [ -e "$TMP/sys/$n" ] || { [ -x "$f" ] && ln -s "$f" "$TMP/sys/$n"; } || true
    done
done
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$ARGV"\nexit 7\n' >"$TMP/bin8/claude"
chmod +x "$TMP/bin8/claude"
ARGV="$TMP/argv" HOME="$SBHOME" PATH="$TMP/bin8:$TMP/sys" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && HERDR_ENV=1 director" >/dev/null 2>"$TMP/err"
rc=$?
if [ "$rc" = 7 ] && [ ! -s "$TMP/err" ] && [ "$(sed -n 1,2p "$TMP/argv" | tr '\n' ' ')" = "--agent director " ] \
    && grep -qx auto "$TMP/argv"; then
    pass "director without caffeinate launches claude unchanged and stays quiet"
else
    fail "director without caffeinate launches claude unchanged (rc=$rc err='$(cat "$TMP/err")')"
fi

# --- herdr gh shim arming ---------------------------------------------------
# claude() arms a subshell for the launch when HERDR_ENV=1: the gh shim first
# on PATH and BASH_ENV at its anchor. The calling shell stays unarmed.
mkdir -p "$TMP/armbin" "$TMP/pyonly" "$TMP/othergh"
ln -s "$(command -v python3)" "$TMP/pyonly/python3"
# Ubuntu ships gh in /usr/bin; this puts a non-shim gh on every OS's fixture PATH.
printf '#!/bin/sh\nexit 0\n' >"$TMP/othergh/gh"
chmod +x "$TMP/othergh/gh"
cat >"$TMP/armbin/claude" <<'EOF'
#!/bin/sh
found=$(command -v gh)
case "$found" in
    "$SHIM_GH") found=shim ;;
    */othergh/gh) found=other ;;
esac
printf '%s|%s\n' "$found" "${BASH_ENV:-}" > "$RECORD"
EOF
chmod +x "$TMP/armbin/claude"
SHIMS="$REPO/bin/herdr-shims"
for herdr in 1 0; do
    : > "$TMP/rec"
    after=$(env -u BASH_ENV RECORD="$TMP/rec" HOME="$SBHOME" HERDR_ENV="$herdr" CLAUDE_PERSONAL_ONLY=1 \
        PATH="$TMP/armbin:$TMP/pyonly:$TMP/othergh:/usr/bin:/bin" SHIM_GH="$SHIMS/gh" \
        zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && claude -p hi; print -r -- \"\$PATH\"" 2>/dev/null)
    if [ "$herdr" = 1 ]; then want="shim|$SHIMS/path.sh"; else want="other|"; fi
    case "$after" in
        *herdr-shims*) leaked=yes ;;
        *) leaked=no ;;
    esac
    if [ "$(cat "$TMP/rec")" = "$want" ] && [ "$leaked" = no ]; then
        pass "HERDR_ENV=$herdr: claude arms the gh shim only for the launch"
    else
        fail "HERDR_ENV=$herdr: claude arms the gh shim only for the launch (got '$(cat "$TMP/rec")' leaked=$leaked)"
    fi
done

# If arming silently fails to put the shim first on PATH, claude() must
# refuse the unarmed launch instead of running claude anyway.
: > "$TMP/rec"
err="$(env -u BASH_ENV RECORD="$TMP/rec" HOME="$SBHOME" HERDR_ENV=1 CLAUDE_PERSONAL_ONLY=1 \
    PATH="$TMP/armbin:$TMP/pyonly:$TMP/othergh:/usr/bin:/bin" SHIM_GH="$SHIMS/gh" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && function dotfiles_arm_gh_shim() { :; }; claude -p hi" 2>&1 >/dev/null)"
rc=$?
if [ "$rc" = 2 ] && [ ! -s "$TMP/rec" ] && case "$err" in *unarmed*) true;; *) false;; esac; then
    pass "claude refuses an unarmed launch when arming does not put the shim first on PATH"
else
    fail "claude refuses an unarmed launch when arming does not put the shim first on PATH (rc=$rc err='$err')"
fi

# --- op-env: project credentials reach the launch, never the caller ------
mkdir -p "$TMP/opbin"
cat >"$TMP/opbin/op" <<'EOF'
#!/bin/sh
[ "$1" = run ] || exit 1
while [ "$1" != -- ]; do shift; done
shift
GH_TOKEN=resolved-gh exec "$@"
EOF
cat >"$TMP/opbin/claude" <<'EOF'
#!/bin/sh
printf 'gh=%s sa=%s\n' "${GH_TOKEN-UNSET}" "${OP_SERVICE_ACCOUNT_TOKEN-UNSET}" >"$RECORD"
EOF
chmod +x "$TMP/opbin/op" "$TMP/opbin/claude"
for kind in personal work; do
    proj="$SBHOME/Git/$kind/opproj"
    git init -q "$proj"
    printf 'OP_SERVICE_ACCOUNT_TOKEN=sa-fixture\n' >"$proj/op.env"
    chmod 600 "$proj/op.env"
    printf 'GH_TOKEN=op://V/gh/token\n' >"$proj/project.env"
    : >"$TMP/rec"
    after="$(RECORD="$TMP/rec" HOME="$SBHOME" PATH="$TMP/opbin:$PATH" \
        zsh -c "cd '$proj' && source '$REPO/$ACCT' && claude; print -r -- \"\${GH_TOKEN-UNSET}\"" 2>/dev/null)"
    if [ "$(cat "$TMP/rec")" = "gh=resolved-gh sa=UNSET" ] && [ "$after" = UNSET ]; then
        pass "$kind project: op-env credentials reach claude only"
    else
        fail "$kind project: op-env credentials reach claude only (rec='$(cat "$TMP/rec")' after='$after')"
    fi
done
: >"$TMP/rec"
RECORD="$TMP/rec" HOME="$SBHOME" PATH="$TMP/opbin:$PATH" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && claude" >/dev/null 2>&1
if [ "$(cat "$TMP/rec")" = "gh=UNSET sa=UNSET" ]; then
    pass "unconfigured directory: claude gets no op-env credentials"
else
    fail "unconfigured directory: claude gets no op-env credentials (rec='$(cat "$TMP/rec")')"
fi


# --- ceo launcher ---
mkdir -p "$SBHOME/Git/personal/repo" "$SBHOME/Git/work/proj2"
git init -q "$SBHOME/Git/personal/repo"
ceo_settings() {    # ceo_settings <account_root> <deny list> <folder>
    core="$1/hooks/herdr_orch_core.py"
    guard="python3 $1/hooks/ceo_guard.py --core $core --folder $3"
    allow='"Bash(python3 '"$core"' fleet-status:*)","Bash(python3 '"$core"' ceo-notice:*)","Bash(python3 '"$core"' ceo-relay:*)","Bash(python3 '"$core"' ceo-scope:*)","Bash(python3 '"$1"'/skills/handoff/scripts/handoff.py list:*)","Bash(python3 '"$1"'/skills/handoff/scripts/handoff.py load:*)","Bash(python3 '"$1"'/skills/handoff/scripts/handoff.py save:*)","Bash(bash '"$1"'/skills/lib/work-state.sh:*)"'
    printf '%s' '{"permissions":{"allow":['"$allow"'],"deny":['"$2"',"Agent","Monitor","Workflow","RemoteTrigger","CronCreate","Artifact","WebFetch","WebSearch","EnterWorktree","Edit","Write","NotebookEdit"]},"hooks":{"PreToolUse":[{"matcher":".*","hooks":[{"type":"command","command":"'"$guard"'"}]}],"PostToolUse":[{"matcher":"AskUserQuestion","hooks":[{"type":"command","command":"'"$guard"'"}]}],"UserPromptSubmit":[{"hooks":[{"type":"command","command":"'"$guard"'"}]}]}}'
}
rec="$TMP/rec"; : >"$rec"
RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/Git/personal/repo' && source '$REPO/$ACCT' && ceo" >/dev/null 2>"$TMP/err"
rc=$?
if [ "$rc" = 2 ] && [ ! -s "$rec" ] && grep -q 'not inside one' "$TMP/err"; then
    pass "ceo refuses inside a git work tree"
else
    fail "ceo refuses inside a git work tree (rc=$rc)"
fi
PS=$(ceo_settings "$SBHOME/.claude" '"Read(~/.claude-work/**)"' "$SBHOME/Git/personal")
run_case "ceo personal argv has allow, deny and guard hook" \
    "$SBHOME/Git/personal" "ceo" "UNSET" \
    "--agent ceo --permission-mode auto --settings $PS"
WS=$(ceo_settings "$SBHOME/.claude-work" '"Read(~/.claude/**)","Read(~/Git/personal/**)"' "$SBHOME/Git/work")
run_case "ceo work argv has allow, deny and guard hook" \
    "$SBHOME/Git/work" "ceo" "$SBHOME/.claude-work" \
    "--agent ceo --permission-mode auto --settings $WS"
run_case "ceo caller permission mode replaces the default and keeps the hook" \
    "$SBHOME/Git/work" "ceo --permission-mode plan" "$SBHOME/.claude-work" \
    "--agent ceo --settings $WS --permission-mode plan"
: >"$rec"
RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/elsewhere' && source '$REPO/$ACCT' && CLAUDE_CONFIG_DIR='$TMP/custom' ceo" >/dev/null 2>"$TMP/err"
rc=$?
if [ "$rc" = 2 ] && [ ! -s "$rec" ] && grep -q 'neither personal nor work' "$TMP/err"; then
    pass "ceo refuses an unknown account"
else
    fail "ceo refuses an unknown account (rc=$rc)"
fi

mkdir -p "$SBHOME/Git/work/with space"
: >"$rec"
RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/Git/work/with space' && source '$REPO/$ACCT' && ceo" >/dev/null 2>"$TMP/err"
rc=$?
if [ "$rc" = 2 ] && [ ! -s "$rec" ] && [ "$(wc -l <"$TMP/err" | tr -d ' ')" = 1 ] && grep -q '^\[X\] ceo: the folder path' "$TMP/err"; then
    pass "ceo refuses a folder path holding a space"
else
    fail "ceo refuses a folder path holding a space (rc=$rc)"
fi

# literal deny entries and matcher, not rebuilt with the launcher's expression
: >"$rec"
RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
    zsh -c "cd '$SBHOME/Git/work' && source '$REPO/$ACCT' && ceo" >/dev/null 2>&1
ceo_argv="$(cat "$rec")"
ceo_ok=1
for lit in '"Agent","Monitor","Workflow","RemoteTrigger","CronCreate","Artifact","WebFetch","WebSearch","EnterWorktree","Edit","Write","NotebookEdit"' \
    '"matcher":".*"' '"Read(~/.claude/**)","Read(~/Git/personal/**)"'; do
    case "$ceo_argv" in *"$lit"*) ;; *) ceo_ok=0; ceo_missing="$lit" ;; esac
done
if [ "$ceo_ok" = 1 ]; then
    pass "ceo settings hold the literal deny entries and the catch-all matcher"
else
    fail "ceo settings hold the literal deny entries and the catch-all matcher (missing $ceo_missing)"
fi
for flag in --personal -C --cd; do
    : >"$rec"
    RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
        zsh -c "cd '$SBHOME/Git/work' && source '$REPO/$ACCT' && ceo $flag $SBHOME/Git/personal" >/dev/null 2>"$TMP/err"
    rc=$?
    if [ "$rc" = 2 ] && [ ! -s "$rec" ] && [ "$(wc -l <"$TMP/err" | tr -d ' ')" = 1 ] && grep -q -e "$flag" "$TMP/err"; then
        pass "ceo refuses $flag with one reason line"
    else
        fail "ceo refuses $flag with one reason line (rc=$rc)"
    fi
done
for flag in --personal=1 -C=$SBHOME/Git/personal --cd=$SBHOME/Git/personal; do
    : >"$rec"
    RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
        zsh -c "cd '$SBHOME/Git/work' && source '$REPO/$ACCT' && ceo $flag" >/dev/null 2>"$TMP/err"
    rc=$?
    if [ "$rc" = 2 ] && [ ! -s "$rec" ]; then
        pass "ceo refuses ${flag%%=*}= form"
    else
        fail "ceo refuses ${flag%%=*}= form (rc=$rc)"
    fi
done

for flag in --settings --agent --setting-sources; do
    : >"$rec"
    RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
        zsh -c "cd '$SBHOME/Git/work' && source '$REPO/$ACCT' && ceo $flag x" >/dev/null 2>"$TMP/err"
    rc=$?
    if [ "$rc" = 2 ] && [ ! -s "$rec" ] && [ "$(wc -l <"$TMP/err" | tr -d ' ')" = 1 ] && grep -q -e "$flag" "$TMP/err"; then
        pass "ceo refuses $flag with one reason line"
    else
        fail "ceo refuses $flag with one reason line (rc=$rc)"
    fi
    : >"$rec"
    RECORD="$rec" HOME="$SBHOME" PATH="$TMP/bin:$PATH" \
        zsh -c "cd '$SBHOME/Git/work' && source '$REPO/$ACCT' && ceo $flag=x" >/dev/null 2>"$TMP/err"
    rc=$?
    if [ "$rc" = 2 ] && [ ! -s "$rec" ]; then
        pass "ceo refuses $flag= form"
    else
        fail "ceo refuses $flag= form (rc=$rc)"
    fi
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
