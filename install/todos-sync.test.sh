#!/usr/bin/env bash
# todos-sync.test.sh -- behavioral tests for install/common/todos-sync.sh.
# Hermetic: temp HOME per case, stubbed launchctl/systemctl/osascript/
# notify-send/uname in $HOME/.local/bin (the run PATH keeps that directory
# first), local bare remotes. No test touches real launchd, systemd or network.
set -u

REPO="$(pwd -P)"
SYNC="$REPO/install/common/todos-sync.sh"
ZSHRC="$REPO/zsh/.zshrc"
[ -f "$SYNC" ] || { echo "FAIL: $SYNC not found (run from repo root)" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not installed"; exit 0; }

PASS=0; FAIL=0
pass() { printf 'PASS  %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL  %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }
check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/todos-sync-test.XXXXXX")" || exit 2
TMP="$(cd "$TMP" && pwd -P)"
HOLDERS=""
cleanup() {
  for p in $HOLDERS; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT

GCFG="$TMP/gitconfig"
printf '[user]\n\tname = Fixture\n\temail = fixture@example.invalid\n[init]\n\tdefaultBranch = main\n[core]\n\thooksPath = /dev/null\n[commit]\n\tgpgsign = false\n' >"$GCFG"
g() { GIT_CONFIG_GLOBAL="$GCFG" GIT_CONFIG_NOSYSTEM=1 git "$@"; }

# new_home <name> <uname>: HOME with recording stubs in .local/bin.
new_home() {
  local h="$TMP/$1" b="$TMP/$1/.local/bin"
  mkdir -p "$b"
  printf '%s\n' "$2" >"$h/uname.txt"
  printf '#!/bin/sh\ncat "%s/uname.txt"\n' "$h" >"$b/uname"
  for s in launchctl osascript notify-send; do
    printf '#!/bin/sh\necho "%s $*" >>"%s/calls.log"\nexit 0\n' "$s" "$h" >"$b/$s"
  done
  printf '#!/bin/sh\necho "systemctl $*" >>"%s/calls.log"\n[ "$1 $2" = "--user show-environment" ] && exit "${SYSTEMCTL_ENV_RC:-0}"\nexit 0\n' "$h" >"$b/systemctl"
  chmod +x "$b"/*
  : >"$h/calls.log"
  printf '%s' "$h"
}

# sx <home> <command...>: run with the stubs first on PATH.
sx() {
  local h="$1"; shift
  env -u CLAUDE_CONFIG_DIR -u CLAUDE_PERSONAL_ONLY -u WORKFLOW_PERSONAL_ACCOUNT \
    -u XDG_STATE_HOME -u TODOS_OFFLINE -u TODOS_LOCK_WAIT -u GIT_SSH_COMMAND \
    HOME="$h" PATH="$h/.local/bin:$PATH" DOTFILEDIR="$REPO" \
    GIT_CONFIG_GLOBAL="$GCFG" GIT_CONFIG_NOSYSTEM=1 "$@"
}
state_of() { printf '%s/.local/state/dotfiles/todos-sync' "$1"; }

# store_fixture <home>: bare remote, store clone, and a dotfiles checkout $h/df
# whose .todos links into the store. DOTFILEDIR for run points at it.
store_fixture() {
  local h="$1" seed="$1/seed"
  g init -q --bare "$h/remote.git"
  g init -q "$seed"
  mkdir -p "$seed/repos/dotfiles/.todos/pending" "$seed/repos/dotfiles/.todos/completed"
  : >"$seed/repos/dotfiles/.todos/pending/.gitkeep"; : >"$seed/repos/dotfiles/.todos/completed/.gitkeep"
  printf 'TODO.md\n*.tmp.*\n*.swp\n*~\n.DS_Store\n' >"$seed/.gitignore"
  g -C "$seed" add -A; g -C "$seed" commit -qm seed; g -C "$seed" push -q "$h/remote.git" main
  g clone -q "$h/remote.git" "$h/store"
  g -C "$h/store" config todos.store true
  g init -q "$h/df"
  ln -s "$REPO/claude" "$h/df/claude"
  ln -s "$h/store/repos/dotfiles/.todos" "$h/df/.todos"
}
run_sync() { local h="$1"; shift; sx "$h" env DOTFILEDIR="$h/df" "$@" bash "$SYNC" run >"$h/run.out" 2>&1; }
stray() { printf -- '---\ncreated: 2026-01-01\ntitle: Stray\n---\n' >"$1/store/repos/dotfiles/.todos/pending/2026-01-01-stray.md"; }
break_remote() { g -C "$1/store" remote set-url origin "$1/missing.git"; }
notify_count() { grep -c -E '^(osascript|notify-send) ' "$1/calls.log"; }

# --- launchd (R7) ---
H=$(new_home mac Darwin); PLIST="$H/Library/LaunchAgents/dotfiles.todos-sync.plist"
sx "$H" bash "$SYNC" install >/dev/null 2>&1; rc=$?
uid=$(id -u)
if [ "$rc" = 0 ] && grep -q '<string>dotfiles.todos-sync</string>' "$PLIST" \
    && grep -q '<integer>300</integer>' "$PLIST" && grep -q "<string>$SYNC</string>" "$PLIST" \
    && grep -q "<key>WorkingDirectory</key><string>$REPO</string>" "$PLIST" \
    && grep -q '<key>RunAtLoad</key><true/>' "$PLIST" \
    && [ "$(sed -n 1p "$H/calls.log")" = "launchctl bootout gui/$uid/dotfiles.todos-sync" ] \
    && [ "$(sed -n 2p "$H/calls.log")" = "launchctl bootstrap gui/$uid $PLIST" ]; then
  pass "launchd: install loads the agent"; else fail "launchd: install loads the agent ($rc)"; fi
: >"$H/calls.log"
sx "$H" bash "$SYNC" install >/dev/null 2>&1
check "launchd: reinstall reloads the agent" \
  "launchctl bootout gui/$uid/dotfiles.todos-sync|launchctl bootstrap gui/$uid $PLIST" \
  "$(sed -n 1p "$H/calls.log")|$(sed -n 2p "$H/calls.log")"

# --- systemd (R8) ---
H=$(new_home lin Linux); UD="$H/.config/systemd/user"
sx "$H" bash "$SYNC" install >/dev/null 2>&1; rc=$?
if [ "$rc" = 0 ] && grep -q '^Type=oneshot$' "$UD/dotfiles-todos-sync.service" \
    && grep -q "^ExecStart=/bin/bash $SYNC run$" "$UD/dotfiles-todos-sync.service" \
    && grep -q "^WorkingDirectory=$REPO$" "$UD/dotfiles-todos-sync.service" \
    && grep -q '^OnBootSec=2min$' "$UD/dotfiles-todos-sync.timer" \
    && grep -q '^OnUnitActiveSec=5min$' "$UD/dotfiles-todos-sync.timer" \
    && [ "$(sed -n 2p "$H/calls.log")" = "systemctl --user daemon-reload" ] \
    && [ "$(sed -n 3p "$H/calls.log")" = "systemctl --user enable --now dotfiles-todos-sync.timer" ]; then
  pass "systemd: installs and enables the timer"; else fail "systemd: installs and enables the timer ($rc)"; fi
: >"$H/calls.log"
sx "$H" bash "$SYNC" install >/dev/null 2>&1
if grep -q '^systemctl --user enable --now dotfiles-todos-sync.timer$' "$H/calls.log" \
    && grep -q '^systemctl --user daemon-reload$' "$H/calls.log"; then
  pass "systemd: reinstall re-enables a disabled timer"; else fail "systemd: reinstall re-enables a disabled timer"; fi

H=$(new_home nolin Linux)
out=$(sx "$H" env SYSTEMCTL_ENV_RC=1 bash "$SYNC" install 2>&1); rc=$?
if [ "$rc" = 0 ] && [ ! -e "$H/.config/systemd" ] && ! grep -q 'enable' "$H/calls.log" \
    && case "$out" in *WARNING*) true ;; *) false ;; esac; then
  pass "systemd: no user manager skips cleanly"; else fail "systemd: no user manager skips cleanly ($rc|$out)"; fi

# The job starts without the shell's environment, so a custom state root travels in the unit.
H="$(new_home 'xdg&mac' Darwin)"
sx "$H" env XDG_STATE_HOME="$H/state" bash "$SYNC" install >/dev/null 2>&1
check "launchd: unit carries XDG_STATE_HOME and escapes paths" "$H/state" \
  "$(python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["EnvironmentVariables"]["XDG_STATE_HOME"])' "$H/Library/LaunchAgents/dotfiles.todos-sync.plist" 2>&1)"
H=$(new_home xdglin Linux)
sx "$H" env XDG_STATE_HOME="$H/state" bash "$SYNC" install >/dev/null 2>&1
check "systemd: unit carries XDG_STATE_HOME" "Environment=\"XDG_STATE_HOME=$H/state\"" \
  "$(grep '^Environment=' "$H/.config/systemd/user/dotfiles-todos-sync.service")"

# --- run (R10) ---
H=$(new_home runok Linux); store_fixture "$H"; stray "$H"
run_sync "$H"; rc=$?
if [ "$rc" = 0 ] && g -C "$H/remote.git" ls-tree -r --name-only main | grep -q 'pending/2026-01-01-stray.md' \
    && [ "$(cat "$(state_of "$H")/failures")" = 0 ]; then
  pass "run: pushes a stray edit"; else fail "run: pushes a stray edit ($rc|$(cat "$H/run.out"))"; fi

H=$(new_home overlap Linux); store_fixture "$H"; S=$(state_of "$H"); mkdir -p "$S"
python3 -c '
import fcntl, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").write("ready")
time.sleep(60)' "$S/run.lock" "$H/ready" &
HOLDERS="$HOLDERS $!"
n=0; while [ ! -e "$H/ready" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
stray "$H"
run_sync "$H"; rc=$?
if [ "$rc" = 0 ] && [ ! -e "$S/last.log" ] && [ ! -e "$S/failures" ] \
    && ! g -C "$H/remote.git" ls-tree -r --name-only main | grep -q 'stray'; then
  pass "run: overlapping run exits without touching state"; else fail "run: overlapping run exits without touching state ($rc)"; fi

# A signer that never returns must not hold the locks: the run ends and counts as a failure.
H=$(new_home signer Linux); store_fixture "$H"; stray "$H"; S=$(state_of "$H")
# It needs a second to clean up after TERM, as git may to remove its index.lock.
stuck_signer() {
  printf '#!/bin/sh\ntrap "sleep 1; echo done >%s/cleaned; exit 1" TERM\necho $$ >"%s/signer.pid"\nsleep 300 &\nwait\n' "$1" "$1" >"$1/signer"
  chmod +x "$1/signer"
  g -C "$1/store" config commit.gpgsign true; g -C "$1/store" config gpg.format ssh
  g -C "$1/store" config gpg.ssh.program "$1/signer"; g -C "$1/store" config user.signingkey "key::ssh-ed25519 AAAA"
}
stuck_signer "$H"
run_sync "$H" TODOS_SYNC_LIMIT=3; rc=$?
if [ "$rc" = 0 ] && [ -s "$H/signer.pid" ] && ! kill -0 "$(cat "$H/signer.pid")" 2>/dev/null \
    && [ "$(cat "$S/failures")" = 1 ] && grep -q 'todos: sync skipped: timed out after 3 seconds' "$S/last.log" \
    && [ -e "$H/cleaned" ] && [ ! -e "$H/store/.git/index.lock" ]; then
  pass "run: a stuck signer is stopped and counted"
else fail "run: a stuck signer is stopped and counted ($rc|$(cat "$S/failures" 2>/dev/null)|$(cat "$S/last.log" 2>/dev/null))"; fi
g -C "$H/store" config commit.gpgsign false
run_sync "$H"
check "run: the next run pushes the edit" "0|1" \
  "$(tr -d '\n' <"$S/failures")|$(g -C "$H/remote.git" ls-tree -r --name-only main | grep -c stray)"

# launchd stops a job by signalling its process group; the sync must not outlive it.
H=$(new_home stopped Linux); store_fixture "$H"; stray "$H"; stuck_signer "$H"
sx "$H" env DOTFILEDIR="$H/df" TODOS_SYNC_LIMIT=60 python3 -c 'import os, sys
os.setsid()
open(sys.argv[2], "w").write(str(os.getpid()))
os.execvp("bash", ["bash", sys.argv[1], "run"])' "$SYNC" "$H/job.pid" >/dev/null 2>&1 &
HOLDERS="$HOLDERS $!"
n=0; while [ ! -s "$H/signer.pid" ] && [ "$n" -lt 200 ]; do sleep 0.1; n=$((n + 1)); done
kill -TERM -- "-$(cat "$H/job.pid")"
n=0; while kill -0 "$(cat "$H/signer.pid")" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
if [ -s "$H/signer.pid" ] && ! kill -0 "$(cat "$H/signer.pid")" 2>/dev/null; then pass "run: stopping the job stops its sync"
else fail "run: stopping the job stops its sync"; kill -KILL "$(cat "$H/signer.pid")" 2>/dev/null; fi

# --- signal (R11) ---
H=$(new_home nopy Linux); store_fixture "$H"; S=$(state_of "$H")
printf '#!/bin/sh\nexit 127\n' >"$H/.local/bin/python3"; chmod +x "$H/.local/bin/python3"
run_sync "$H"
check "signal: a broken python3 counts as a failure" "1" "$(tr -d '\n' <"$S/failures" 2>/dev/null)"

H=$(new_home local Linux); store_fixture "$H"; S=$(state_of "$H"); mkdir -p "$S"; printf '2\n' >"$S/failures"
rm "$H/df/.todos"; mkdir -p "$H/df/.todos/pending"
run_sync "$H"
check "signal: an unlinked store counts as a failure" "3|alert" \
  "$(tr -d '\n' <"$S/failures")|$([ -f "$S/alert" ] && echo alert || echo none)"

H=$(new_home sig Linux); store_fixture "$H"; stray "$H"; break_remote "$H"; S=$(state_of "$H")
for _ in 1 2 3 4; do run_sync "$H"; done
if [ "$(cat "$S/failures")" = 4 ] && [ -f "$S/alert" ] && grep -q 'todos: sync skipped:' "$S/last.log" \
    && grep -q '^todo sync failing for 4 runs: ' "$S/alert" && [ "$(notify_count "$H")" = 1 ]; then
  pass "signal: third failure writes alert and notifies once"
else fail "signal: third failure writes alert and notifies once ($(cat "$S/failures" 2>/dev/null)|$(notify_count "$H")|$(cat "$H/run.out"))"; fi

H=$(new_home busy Linux); store_fixture "$H"; S=$(state_of "$H"); mkdir -p "$S"
LOCK="$(g -C "$H/store" rev-parse --path-format=absolute --git-common-dir)/todos-sync.lock"
python3 "$REPO/claude/skills/todos/scripts/todos_store.py" lock "$LOCK" 0 -- sleep 60 &
HOLDERS="$HOLDERS $!"; sleep 1
run_sync "$H" TODOS_LOCK_WAIT=0; rc=$?
check "signal: busy run is neutral" "0|no|no|no" \
  "$rc|$([ -e "$S/last.log" ] && echo yes || echo no)|$([ -e "$S/failures" ] && echo yes || echo no)|$([ -e "$S/alert" ] && echo yes || echo no)"
printf '3\n' >"$S/failures"; rm -f "$S/alert"
run_sync "$H" TODOS_LOCK_WAIT=0
a1=$([ -f "$S/alert" ] && echo alert || echo none)
printf '0\n' >"$S/failures"; printf 'stale\n' >"$S/alert"
run_sync "$H" TODOS_LOCK_WAIT=0
a2=$([ -f "$S/alert" ] && echo alert || echo none)
check "signal: busy run reconciles alert" "alert|none|0" "$a1|$a2|$(tr -d '\n' <"$S/failures")"

H=$(new_home ok Linux); store_fixture "$H"; S=$(state_of "$H"); mkdir -p "$S"
printf '4\n' >"$S/failures"; printf 'todo sync failing for 4 runs: x; see y\n' >"$S/alert"
run_sync "$H"
check "signal: success clears alert" "0|none" \
  "$(tr -d '\n' <"$S/failures")|$([ -f "$S/alert" ] && echo alert || echo none)"

H=$(new_home recon Linux); store_fixture "$H"; stray "$H"; break_remote "$H"; S=$(state_of "$H"); mkdir -p "$S"
printf '5\n' >"$S/failures"
run_sync "$H"
check "signal: alert reconciled from failure count" "6|alert|0" \
  "$(tr -d '\n' <"$S/failures")|$([ -f "$S/alert" ] && echo alert || echo none)|$(notify_count "$H")"

# --- zsh (R12) ---
H="$TMP/zsh"; mkdir -p "$H"
sed -n '/^# todos-sync notice/,/^unset _todos_sync_alert/p' "$ZSHRC" >"$TMP/notice.zsh"
quiet=$(HOME="$H" zsh -f "$TMP/notice.zsh" 2>&1)
mkdir -p "$H/.local/state/dotfiles/todos-sync"
printf 'todo sync failing for 3 runs: boom; see log\n' >"$H/.local/state/dotfiles/todos-sync/alert"
loud=$(HOME="$H" zsh -f "$TMP/notice.zsh" 2>&1)
check "zsh: prints the alert line" "|[WARNING] todo sync failing for 3 runs: boom; see log" "$quiet|$loud"

work=$(HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude-work" zsh -f "$TMP/notice.zsh" 2>&1)
personal=$(HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" zsh -f "$TMP/notice.zsh" 2>&1)
check "zsh: a shell on another account's config stays quiet" "|$loud" "$work|$personal"

# --- status and uninstall (R13) ---
H=$(new_home stat Linux); S=$(state_of "$H"); mkdir -p "$S"
printf '7\n' >"$S/failures"; printf 'todo sync failing for 7 runs: boom; see log\n' >"$S/alert"
out=$(sx "$H" bash "$SYNC" status)
if printf '%s\n' "$out" | grep -q '^unit: .*dotfiles-todos-sync.timer$' && printf '%s\n' "$out" | grep -q '^exists: no$' \
    && printf '%s\n' "$out" | grep -q '^failures: 7$' && printf '%s\n' "$out" | grep -q '^alert: todo sync failing for 7 runs'; then
  pass "status: prints failures and alert"; else fail "status: prints failures and alert ($out)"; fi

H=$(new_home primary Darwin); mkdir -p "$H/primary"
sx "$H" env DOTFILEDIR="$H/primary" bash "$SYNC" install >/dev/null 2>&1
check "install: the unit runs the DOTFILEDIR copy, not the caller's" "1|0" \
  "$(grep -c "<string>$H/primary/install/common/todos-sync.sh</string>" "$H/Library/LaunchAgents/dotfiles.todos-sync.plist")|$(grep -c "<string>$SYNC</string>" "$H/Library/LaunchAgents/dotfiles.todos-sync.plist")"

H=$(new_home unmac Darwin); PLIST="$H/Library/LaunchAgents/dotfiles.todos-sync.plist"
sx "$H" bash "$SYNC" install >/dev/null 2>&1; : >"$H/calls.log"
sx "$H" bash "$SYNC" uninstall >/dev/null 2>&1
check "uninstall: removes the launchd unit" "gone|launchctl bootout gui/$(id -u)/dotfiles.todos-sync" \
  "$([ -e "$PLIST" ] && echo here || echo gone)|$(sed -n 1p "$H/calls.log")"

H=$(new_home unalert Linux); S=$(state_of "$H"); mkdir -p "$S"
printf '3\n' >"$S/failures"; printf 'todo sync failing\n' >"$S/alert"
sx "$H" bash "$SYNC" uninstall >/dev/null 2>&1
check "uninstall: clears the alert" "none|none" \
  "$([ -e "$S/alert" ] && echo alert || echo none)|$([ -e "$S/failures" ] && echo count || echo none)"

H=$(new_home unlin Linux); UD="$H/.config/systemd/user"
sx "$H" bash "$SYNC" install >/dev/null 2>&1; : >"$H/calls.log"
sx "$H" bash "$SYNC" uninstall >/dev/null 2>&1
check "uninstall: removes the systemd units" \
  "gone|systemctl --user disable --now dotfiles-todos-sync.timer|systemctl --user stop dotfiles-todos-sync.service|systemctl --user daemon-reload" \
  "$([ -e "$UD/dotfiles-todos-sync.timer" ] || [ -e "$UD/dotfiles-todos-sync.service" ] && echo here || echo gone)|$(sed -n 1p "$H/calls.log")|$(sed -n 2p "$H/calls.log")|$(sed -n 3p "$H/calls.log")"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
