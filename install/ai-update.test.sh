#!/bin/sh
# ai-update.test.sh -- behavioral tests for install/common/ai-update.sh:
# the Claude/Codex-layer-only update path (`update --ai`). Verifies the
# scoped path creates and repairs the same Claude + Codex symlink surfaces
# as the full install, without sudo, brew, or the zsh/git/ssh layers.
set -u

AI_UPDATE=install/common/ai-update.sh
[ -f "$AI_UPDATE" ] || { echo "FAIL: $AI_UPDATE not found (run from repo root)" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 required"; exit 0; }

PASS=0; FAIL=0
pass() { printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL  %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/ai-update-test.XXXXXX")"
TMP="$(cd "$TMP" && pwd)"
trap 'rm -rf "$TMP"' EXIT

# The update moves leftover ECC files out of its own checkout, so it runs from a
# scratch copy: on a live checkout it would move real files into this test's
# temporary HOME, which the trap deletes.
LIVE="$(pwd)"
live_untracked() { git -C "$LIVE" ls-files --others -- claude/agents claude/commands claude/hooks; }
LIVE_BEFORE="$(live_untracked)"
DOTFILEDIR="$TMP/repo"
export DOTFILEDIR
mkdir -p "$DOTFILEDIR"
git ls-files -z --cached --others --exclude-standard | tar --null -T - -cf - | tar -xf - -C "$DOTFILEDIR"
git -C "$DOTFILEDIR" init -q
git -C "$DOTFILEDIR" add -A
AI_UPDATE="$DOTFILEDIR/$AI_UPDATE"

# One leftover that the first run must move to the scratch HOME's backup.
printf 'ecc\n' >"$DOTFILEDIR/claude/commands/leftover.md"
printf '%s commands/leftover.md\n' "$(git hash-object --no-filters "$DOTFILEDIR/claude/commands/leftover.md")" \
    >>"$DOTFILEDIR/install/common/ecc-legacy-blobs.txt"

# Run the scoped update against a scratch HOME with a SANITIZED environment:
# CODEX_HOME pinned into the scratch (inheriting the real one would let the
# Codex reconcilers write to the live ~/.codex), CLAUDE_CONFIG_DIR cleared,
# and PATH reduced to a stub bin holding only the tools the script needs
# (bash, git, python3, coreutils via symlinks) with NO claude, codex, zsh,
# or uv -- so claude-plugins.sh takes its existing warn-and-skip branch and
# nothing clones or installs (no network).
SCRATCH_HOME="$TMP/home"
mkdir -p "$SCRATCH_HOME"
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"
for tool in bash sh git python3 mkdir rm ln mv cp cat grep sed awk find dirname basename date chmod rmdir touch wc sort head tail tr printf env; do
    p="$(command -v "$tool" 2>/dev/null)" && ln -s "$p" "$STUB_BIN/$tool" 2>/dev/null
done
run_ai_update() {
    env -i HOME="$SCRATCH_HOME" PATH="$STUB_BIN" TMPDIR="$TMP" \
        CODEX_HOME="$SCRATCH_HOME/.codex" DOTFILEDIR="$DOTFILEDIR" \
        bash "$AI_UPDATE"
}
if run_ai_update >"$TMP/out.log" 2>&1; then
    pass "ai-update exits 0 against scratch HOME"
else
    fail "ai-update exits 0 against scratch HOME (see $TMP/out.log)"
fi
if [ ! -e "$DOTFILEDIR/claude/commands/leftover.md" ] &&
   [ "$(cat "$SCRATCH_HOME"/.local/state/dotfiles/ecc-retired-*/claude/commands/leftover.md)" = ecc ]; then
    pass "ai-update moves a leftover ECC file to the backup"
else
    fail "ai-update moves a leftover ECC file to the backup"
fi

# Claude layer: both config dirs linked and settings reconciled.
for cdir in .claude .claude-work; do
    [ -L "$SCRATCH_HOME/$cdir/hooks" ] \
        && pass "$cdir/hooks symlinked" || fail "$cdir/hooks symlinked"
    [ -f "$SCRATCH_HOME/$cdir/settings.json" ] \
        && pass "$cdir/settings.json reconciled" || fail "$cdir/settings.json reconciled"
done

# Codex layer: shared skills and hooks linked by link_codex_surfaces.
[ -L "$SCRATCH_HOME/.codex/skills/handoff" ] \
    && pass "codex shared skill handoff linked" || fail "codex shared skill handoff linked"
[ -L "$SCRATCH_HOME/.codex/hooks/rm_guard.py" ] \
    && pass "codex rm_guard hook linked" || fail "codex rm_guard hook linked"
grep -q 'hooks = true' "$SCRATCH_HOME/.codex/config.toml" 2>/dev/null \
    && pass "codex hooks feature enabled" || fail "codex hooks feature enabled"

# Repair: delete a Codex skill link and re-run; it must come back.
rm -f "$SCRATCH_HOME/.codex/skills/handoff"
run_ai_update >/dev/null 2>&1
[ -L "$SCRATCH_HOME/.codex/skills/handoff" ] \
    && pass "re-run repairs deleted codex skill link" || fail "re-run repairs deleted codex skill link"

# Scope: the zsh/git/ssh layers are untouched.
[ ! -e "$SCRATCH_HOME/.zshrc" ] && [ ! -e "$SCRATCH_HOME/.gitconfig" ] && [ ! -e "$SCRATCH_HOME/.ssh/config" ] \
    && pass "no zsh/git/ssh files created" || fail "no zsh/git/ssh files created"

# No sudo: no non-comment line may invoke sudo.
! grep -qE '^[^#]*\bsudo\b' "$AI_UPDATE" \
    && pass "ai-update.sh contains no sudo invocation" || fail "ai-update.sh contains no sudo invocation"

# Failure propagation: a reconcile failure must fail the run. Simulate by
# making python3 unavailable in the stub PATH (reconcile requires it in
# strict mode); ai-update must exit non-zero, not print Done.
NOPY_BIN="$TMP/nopy-bin"
mkdir -p "$NOPY_BIN"
for tool in bash sh git mkdir rm ln mv cp cat grep sed awk find dirname basename date chmod rmdir touch wc sort head tail tr printf env; do
    p="$(command -v "$tool" 2>/dev/null)" && ln -s "$p" "$NOPY_BIN/$tool" 2>/dev/null
done
if env -i HOME="$TMP/home2" PATH="$NOPY_BIN" TMPDIR="$TMP" \
    CODEX_HOME="$TMP/home2/.codex" DOTFILEDIR="$DOTFILEDIR" \
    bash "$AI_UPDATE" >"$TMP/nopy.log" 2>&1; then
    fail "ai-update fails when reconcile cannot run (missing python3)"
else
    pass "ai-update fails when reconcile cannot run (missing python3)"
fi

# Retired-plugin sweep end to end. The scratch HOME's ~/.claude still
# registers ECC in project scope, with a known marketplace, a clone and a
# cache. A stub claude mimics CLI 2.1.282's `plugin marketplace remove`.
# SWEEP_STUB=fail makes it fail; SWEEP_STUB=lie makes it a no-op.
SWEEP_HOME="$TMP/sweep-home"
mkdir -p "$SWEEP_HOME/.claude/plugins/cache/ecc/ecc/2.2.0" "$SWEEP_HOME/.claude/plugins/marketplaces/ecc"
printf '{"version": 2, "plugins": {"ecc@ecc": [{"scope": "project", "projectPath": "%s/gone"}]}}\n' \
    "$TMP" >"$SWEEP_HOME/.claude/plugins/installed_plugins.json"
printf '{"ecc": {"source": {"source": "git", "url": "https://github.com/affaan-m/ECC.git"}}}\n' \
    >"$SWEEP_HOME/.claude/plugins/known_marketplaces.json"
printf '{"enabledPlugins": {"ecc@ecc": false}}\n' >"$SWEEP_HOME/.claude/settings.json"
SWEEP_STUB_BIN="$TMP/sweep-stub-bin"
mkdir -p "$SWEEP_STUB_BIN"
for tool in "$STUB_BIN"/*; do ln -s "$(readlink "$tool")" "$SWEEP_STUB_BIN/${tool##*/}"; done
cat >"$SWEEP_STUB_BIN/claude" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$SWEEP_TRACE"
case "${SWEEP_STUB:-ok}" in
    fail) exit 1 ;;
    lie) exit 0 ;;
esac
cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
[ "$1 $2 $3" = "plugin marketplace remove" ] || exit 0
python3 - "$cfg" "$4" <<'PY'
import json, os, shutil, sys
cfg, market = sys.argv[1:]
reg_path = os.path.join(cfg, "plugins", "installed_plugins.json")
mk_path = os.path.join(cfg, "plugins", "known_marketplaces.json")
reg = json.load(open(reg_path))
reg["plugins"] = {k: v for k, v in reg["plugins"].items() if not k.endswith("@" + market)}
json.dump(reg, open(reg_path, "w"))
mk = json.load(open(mk_path))
mk.pop(market, None)
json.dump(mk, open(mk_path, "w"))
shutil.rmtree(os.path.join(cfg, "plugins", "marketplaces", market), ignore_errors=True)
PY
EOF
chmod +x "$SWEEP_STUB_BIN/claude"
: >"$TMP/sweep-trace"
if env -i HOME="$SWEEP_HOME" PATH="$SWEEP_STUB_BIN" TMPDIR="$TMP" SWEEP_TRACE="$TMP/sweep-trace" \
        CODEX_HOME="$SWEEP_HOME/.codex" DOTFILEDIR="$DOTFILEDIR" \
        bash "$AI_UPDATE" >"$TMP/sweep.log" 2>&1 &&
   ! grep -q ecc "$SWEEP_HOME/.claude/settings.json" &&
   ! grep -q ecc "$SWEEP_HOME/.claude/plugins/installed_plugins.json" &&
   ! grep -q ecc "$SWEEP_HOME/.claude/plugins/known_marketplaces.json" &&
   [ ! -e "$SWEEP_HOME/.claude/plugins/cache/ecc" ] && [ ! -e "$SWEEP_HOME/.claude/plugins/marketplaces/ecc" ]; then
    pass "update --ai sweeps a registered ECC and leaves no ecc key"
else
    fail "update --ai sweeps a registered ECC and leaves no ecc key (see $TMP/sweep.log)"
fi
for f in settings.json plugins/installed_plugins.json plugins/known_marketplaces.json; do
    cp "$SWEEP_HOME/.claude/$f" "$TMP/first.${f##*/}"
done
: >"$TMP/sweep-trace"
if env -i HOME="$SWEEP_HOME" PATH="$SWEEP_STUB_BIN" TMPDIR="$TMP" SWEEP_TRACE="$TMP/sweep-trace" SWEEP_STUB=fail \
        CODEX_HOME="$SWEEP_HOME/.codex" DOTFILEDIR="$DOTFILEDIR" \
        bash "$AI_UPDATE" >"$TMP/sweep2.log" 2>&1 &&
   [ ! -s "$TMP/sweep-trace" ] &&
   cmp -s "$SWEEP_HOME/.claude/settings.json" "$TMP/first.settings.json" &&
   cmp -s "$SWEEP_HOME/.claude/plugins/installed_plugins.json" "$TMP/first.installed_plugins.json" &&
   cmp -s "$SWEEP_HOME/.claude/plugins/known_marketplaces.json" "$TMP/first.known_marketplaces.json"; then
    pass "second update --ai calls no claude subcommand and changes nothing"
else
    fail "second update --ai calls no claude subcommand and changes nothing"
fi
# A sweep that cannot finish fails the run, but only after the reconcile and
# Codex steps have run.
printf '{"ecc": {}}\n' >"$SWEEP_HOME/.claude/plugins/known_marketplaces.json"
rm -f "$SWEEP_HOME/.codex/skills/handoff"
if env -i HOME="$SWEEP_HOME" PATH="$SWEEP_STUB_BIN" TMPDIR="$TMP" SWEEP_TRACE="$TMP/sweep-trace" SWEEP_STUB=lie \
        CODEX_HOME="$SWEEP_HOME/.codex" DOTFILEDIR="$DOTFILEDIR" \
        bash "$AI_UPDATE" >"$TMP/sweep3.log" 2>&1; then
    fail "update --ai fails on an unfinished sweep after running Codex"
elif grep -qF '[ai-update] [X] retired plugin sweep incomplete' "$TMP/sweep3.log" &&
     ! grep -qF '[ai-update] Done.' "$TMP/sweep3.log" &&
     [ -L "$SWEEP_HOME/.codex/skills/handoff" ]; then
    pass "update --ai fails on an unfinished sweep after running Codex"
else
    fail "update --ai fails on an unfinished sweep after running Codex"
fi

# An older-format registry is skipped by the sweep and stays green; a corrupt
# one fails the run.
for shape in older corrupt; do
    SK_HOME="$TMP/sk-home-$shape"
    mkdir -p "$SK_HOME/.claude/plugins" "$SK_HOME/.codex"
    case "$shape" in
        older) printf '{"plugins": {"ecc@ecc": {"scope": "user"}}}\n' ;;
        corrupt) printf '{"plugins": null}\n' ;;
    esac >"$SK_HOME/.claude/plugins/installed_plugins.json"
    sk_rc=0
    env -i HOME="$SK_HOME" PATH="$STUB_BIN" TMPDIR="$TMP" CODEX_HOME="$SK_HOME/.codex" \
        DOTFILEDIR="$DOTFILEDIR" bash "$AI_UPDATE" >"$TMP/sk.log" 2>&1 || sk_rc=$?
    if [ "$shape" = older ]; then
        if [ "$sk_rc" = 0 ] && grep -qF '[ai-update] Done.' "$TMP/sk.log"; then
            pass "update --ai stays green when the sweep skips an older-format registry"
        else
            fail "update --ai stays green when the sweep skips an older-format registry"
        fi
    else
        if [ "$sk_rc" = 1 ] &&
           grep -qF "[ai-update] [X] unreadable plugin registry in $SK_HOME/.claude (" "$TMP/sk.log" &&
           grep -qF '[ai-update] [X] retired plugin sweep incomplete' "$TMP/sk.log" &&
           ! grep -qF '[ai-update] Done.' "$TMP/sk.log"; then
            pass "update --ai fails on a corrupt non-v2 registry after running Codex"
        else
            fail "update --ai fails on a corrupt non-v2 registry after running Codex"
        fi
    fi
done

# herdr detection override: a valid remote cache yields the override; an
# invalid one fails the run after the later steps ran.
HM_HOME="$TMP/hm-home"
mkdir -p "$HM_HOME/.local/state/herdr/agent-detection/remote"
printf 'id = "claude"\nversion = "1"\n' >"$HM_HOME/.local/state/herdr/agent-detection/remote/claude.toml"
if env -i HOME="$HM_HOME" PATH="$STUB_BIN" TMPDIR="$TMP" \
        CODEX_HOME="$HM_HOME/.codex" DOTFILEDIR="$DOTFILEDIR" \
        bash "$AI_UPDATE" >"$TMP/hm.log" 2>&1 &&
   head -1 "$HM_HOME/.config/herdr/agent-detection/claude.toml" | grep -qF 'dotfiles-generated'; then
    pass "update --ai writes the herdr detection override from a valid cache"
else
    fail "update --ai writes the herdr detection override from a valid cache (see $TMP/hm.log)"
fi
printf 'broken = [\n' >"$HM_HOME/.local/state/herdr/agent-detection/remote/claude.toml"
rm -f "$HM_HOME/.codex/skills/handoff"
if env -i HOME="$HM_HOME" PATH="$STUB_BIN" TMPDIR="$TMP" \
        CODEX_HOME="$HM_HOME/.codex" DOTFILEDIR="$DOTFILEDIR" \
        bash "$AI_UPDATE" >"$TMP/hm2.log" 2>&1; then
    fail "update --ai fails on an invalid herdr remote cache after later steps"
elif grep -qF 'herdr detection override failed' "$TMP/hm2.log" && [ -L "$HM_HOME/.codex/skills/handoff" ]; then
    pass "update --ai fails on an invalid herdr remote cache after later steps"
else
    fail "update --ai fails on an invalid herdr remote cache after later steps"
fi

[ "$(live_untracked)" = "$LIVE_BEFORE" ] \
    && pass "live checkout keeps its untracked files" || fail "live checkout keeps its untracked files"

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
