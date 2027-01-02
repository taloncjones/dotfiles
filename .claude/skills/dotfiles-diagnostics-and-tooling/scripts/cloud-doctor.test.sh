#!/bin/sh
# cloud-doctor.test.sh -- cloud-doctor.sh verdicts for the short-rules install
# and for a container with no rules at all.
set -u

DOCTOR=.claude/skills/dotfiles-diagnostics-and-tooling/scripts/cloud-doctor.sh
[ -f "$DOCTOR" ] || { echo "FAIL: $DOCTOR not found (run from repo root)" >&2; exit 2; }

PASS=0; FAIL=0
pass() { printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL  %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/cloud-doctor-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/short"
cp claude/cloud-instructions.md "$TMP/short/CLAUDE.md"
rc=0; out="$(CLAUDE_CONFIG_DIR="$TMP/short" bash "$DOCTOR" 2>&1)" || rc=$?
if [ "$rc" = 0 ]; then pass "short rules exit 0"; else fail "short rules exit 0 (rc=$rc)"; fi
case "$out" in
    *"cloud-doctor: short rules only"*) pass "short rules get their own verdict" ;;
    *) fail "short rules get their own verdict" ;;
esac
case "$out" in
    *"[X]"*|*"re-run bootstrap-cloud.sh"*|*"all checks passed"*) fail "short rules are neither broken nor a full install" ;;
    *) pass "short rules are neither broken nor a full install" ;;
esac

mkdir -p "$TMP/empty"
rc=0; out="$(CLAUDE_CONFIG_DIR="$TMP/empty" bash "$DOCTOR" 2>&1)" || rc=$?
if [ "$rc" = 1 ]; then pass "missing rules exit 1"; else fail "missing rules exit 1 (rc=$rc)"; fi
case "$out" in
    *"Setup script"*) pass "missing rules point at the Setup script" ;;
    *) fail "missing rules point at the Setup script" ;;
esac

case "$out" in
    *"re-run bootstrap-cloud.sh"*) fail "missing rules never recommend the full bootstrap per asset" ;;
    *) pass "missing rules never recommend the full bootstrap per asset" ;;
esac

mkdir -p "$TMP/below"
{ echo "# Something else"; cat claude/cloud-instructions.md; } >"$TMP/below/CLAUDE.md"
rc=0; CLAUDE_CONFIG_DIR="$TMP/below" bash "$DOCTOR" >/dev/null 2>&1 || rc=$?
if [ "$rc" = 1 ]; then pass "a heading below line 1 still fails"; else fail "a heading below line 1 still fails (rc=$rc)"; fi

mkdir -p "$TMP/link"
ln -s "$(pwd -P)/claude/cloud-instructions.md" "$TMP/link/CLAUDE.md"
rc=0; out="$(CLAUDE_CONFIG_DIR="$TMP/link" bash "$DOCTOR" 2>&1)" || rc=$?
case "$rc:$out" in
    1:*"short rules only"*|0:*) fail "a symlink to the short rules still fails (rc=$rc)" ;;
    *) pass "a symlink to the short rules still fails" ;;
esac

mkdir -p "$TMP/other"
echo "# Something else" >"$TMP/other/CLAUDE.md"
rc=0; CLAUDE_CONFIG_DIR="$TMP/other" bash "$DOCTOR" >/dev/null 2>&1 || rc=$?
if [ "$rc" = 1 ]; then pass "an unrelated CLAUDE.md still fails"; else fail "an unrelated CLAUDE.md still fails (rc=$rc)"; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
