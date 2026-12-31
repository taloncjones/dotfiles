#!/usr/bin/env bash
# todos-sync.sh - run `todos.sh sync` every 5 minutes on a personal machine.
#
#   todos-sync.sh install     write and load the launchd agent / systemd timer
#   todos-sync.sh run         one sync cycle (what the unit executes)
#   todos-sync.sh status      unit path, failure count, alert line
#   todos-sync.sh uninstall   stop the unit and remove its files
#
# Called by exocortex.sh install after .todos is linked. State lives in
# <state>: last.log, failures, alert (zsh prints it), run.lock.
set -u

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTFILEDIR="${DOTFILEDIR:-$(cd -P "$HERE/../.." && pwd)}"
# The unit runs the primary checkout's copy, not a worktree's that can be removed.
SELF="$DOTFILEDIR/install/common/todos-sync.sh"
TODOS_SH="$DOTFILEDIR/claude/skills/todos/scripts/todos.sh"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/todos-sync"
LABEL=dotfiles.todos-sync
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UNIT_DIR="$HOME/.config/systemd/user"
SERVICE="$UNIT_DIR/dotfiles-todos-sync.service"
TIMER="$UNIT_DIR/dotfiles-todos-sync.timer"
THRESHOLD=3
# Below the 5 minute interval, above the ~60 s a locked 1Password signer waits.
LIMIT="${TODOS_SYNC_LIMIT:-120}"

say()  { printf '[todos-sync] %s\n' "$1"; }
warn() { printf '[todos-sync] WARNING: %s\n' "$1" >&2; }

write_file() {
  # write_file <path>: stdin to <path> through a temp file and rename.
  local tmp="$1.tmp.$$"
  mkdir -p "$(dirname "$1")" && cat >"$tmp" && mv -f "$tmp" "$1"
}

# The unit starts without the shell's environment; zsh reads the alert from the same root.
xml() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g'; }

darwin() { [ "$(uname)" = Darwin ]; }
domain() { printf 'gui/%s' "$(id -u)"; }

install_launchd() {
  local env=""
  mkdir -p "$STATE"
  [ -z "${XDG_STATE_HOME:-}" ] \
    || env="<key>EnvironmentVariables</key><dict><key>XDG_STATE_HOME</key><string>$(xml "$XDG_STATE_HOME")</string></dict>"
  write_file "$PLIST" <<PLIST || { warn "cannot write $PLIST"; return 0; }
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$(xml "$SELF")</string><string>run</string></array>
  <key>WorkingDirectory</key><string>$(xml "$DOTFILEDIR")</string>
  $env
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$(xml "$STATE/agent.log")</string>
  <key>StandardErrorPath</key><string>$(xml "$STATE/agent.log")</string>
</dict>
</plist>
PLIST
  launchctl bootout "$(domain)/$LABEL" >/dev/null 2>&1 || true
  if launchctl bootstrap "$(domain)" "$PLIST" >/dev/null 2>&1; then
    say "loaded $LABEL (every 5 minutes)"
  else
    warn "launchctl bootstrap failed for $PLIST; rerun install"
  fi
}

install_systemd() {
  if ! systemctl --user show-environment >/dev/null 2>&1; then
    warn "no systemd user manager; background todo sync not installed"
    return 0
  fi
  local env=""
  mkdir -p "$STATE"
  [ -z "${XDG_STATE_HOME:-}" ] || env="Environment=\"XDG_STATE_HOME=$XDG_STATE_HOME\""
  write_file "$SERVICE" <<UNIT || { warn "cannot write $SERVICE"; return 0; }
[Unit]
Description=Sync the todo store

[Service]
Type=oneshot
ExecStart=/bin/bash $SELF run
$env
WorkingDirectory=$DOTFILEDIR
UNIT
  write_file "$TIMER" <<UNIT || { warn "cannot write $TIMER"; return 0; }
[Unit]
Description=Sync the todo store every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  if systemctl --user enable --now dotfiles-todos-sync.timer >/dev/null 2>&1; then
    say "enabled dotfiles-todos-sync.timer (every 5 minutes)"
  else
    warn "systemctl enable failed for dotfiles-todos-sync.timer; rerun install"
  fi
}

cmd_install() {
  if darwin; then install_launchd; else install_systemd; fi
  return 0
}

failures_now() {
  local n
  n=$(cat "$STATE/failures" 2>/dev/null || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  printf '%s' "$n"
}

last_detail() {
  # The last skip line, else the last non-empty line, of the stored log.
  local d
  d=$(grep 'todos: sync skipped:' "$STATE/last.log" 2>/dev/null | tail -n 1)
  [ -n "$d" ] || d=$(grep -v '^$' "$STATE/last.log" 2>/dev/null | tail -n 1)
  printf '%s' "$d"
}

notify() {
  local msg="$1"
  if darwin; then
    osascript -e "display notification \"$msg\" with title \"todo sync\"" >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null 2>&1; then
    notify-send "todo sync" "$msg" >/dev/null 2>&1 || true
  fi
}

reconcile_alert() {
  # The alert file exists exactly when failures >= THRESHOLD.
  local n="$1"
  if [ "$n" -ge "$THRESHOLD" ]; then
    printf 'todo sync failing for %s runs: %s; see %s/last.log\n' "$n" "$(last_detail)" "$STATE" \
      | write_file "$STATE/alert"
  else
    rm -f "$STATE/alert"
  fi
}

bounded_sync() {
  # `todos.sh sync` in its own process group, stopped after LIMIT seconds or when
  # this job is stopped: a signer waiting for approval must not hold the locks.
  python3 - "$LIMIT" "$TODOS_SH" <<'PY'
import os, signal, subprocess, sys, time

limit, script = sys.argv[1:]


def signal_group(sig):
    """Send sig to the job's group; False when no live member is left."""
    job.poll()  # reap the leader, so only live members count
    try:
        os.killpg(job.pid, sig)
    except (ProcessLookupError, PermissionError):  # macOS reports a dead group as EPERM
        return False
    return True


def stop():
    """TERM, up to 5 s for the whole group (git removes its index.lock), then KILL."""
    for sig, wait in ((signal.SIGTERM, 5), (signal.SIGKILL, 1)):
        signal_group(sig)
        deadline = time.monotonic() + wait
        while signal_group(0):
            if time.monotonic() > deadline:
                break
            time.sleep(0.05)
        else:
            return


def stopped(signum, frame):
    raise SystemExit(128 + signum)


for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
    signal.signal(sig, stopped)
job = subprocess.Popen(["bash", script, "sync"], stdin=subprocess.DEVNULL, start_new_session=True)
try:
    code = job.wait(timeout=float(limit))
except subprocess.TimeoutExpired:
    stop()
    print(f"todos: sync skipped: timed out after {limit} seconds")
    code = 124
except SystemExit:
    stop()
    raise
sys.exit(code)
PY
}

cmd_run() {
  PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  export PATH
  mkdir -p "$STATE"
  cd "$DOTFILEDIR" || exit 0
  local out rc=0 before after
  exec 9>>"$STATE/run.lock"
  out=$(python3 -c '
import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(75)' 2>&1) || rc=$?
  [ "$rc" -ne 75 ] || exit 0
  if [ "$rc" -eq 0 ]; then
    out=$(bounded_sync 2>&1) || rc=$?
  else
    out="todos: sync skipped: python3 cannot take the run lock (exit $rc) $out"
  fi
  before=$(failures_now)

  # A busy store says nothing about sync health: keep the count, repair the alert.
  if printf '%s\n' "$out" | grep -q 'store is busy'; then
    reconcile_alert "$before"
    exit 0
  fi

  printf '%s\n' "$out" | write_file "$STATE/last.log"
  if [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -qE 'todos: (sync skipped:|\.todos is local)'; then
    printf '0\n' | write_file "$STATE/failures"
    reconcile_alert 0
    exit 0
  fi

  after=$((before + 1))
  printf '%s\n' "$after" | write_file "$STATE/failures"
  reconcile_alert "$after"
  if [ "$after" -eq "$THRESHOLD" ]; then
    notify "todo sync failing for $after runs; see $STATE/last.log"
  fi
  exit 0
}

cmd_status() {
  local unit="$PLIST"
  darwin || unit="$TIMER"
  printf 'unit: %s\n' "$unit"
  if [ -e "$unit" ]; then printf 'exists: yes\n'; else printf 'exists: no\n'; fi
  printf 'failures: %s\n' "$(failures_now)"
  if [ -f "$STATE/alert" ]; then printf 'alert: %s\n' "$(sed -n '1p' "$STATE/alert")"; fi
}

cmd_uninstall() {
  if darwin; then
    launchctl bootout "$(domain)/$LABEL" >/dev/null 2>&1 || true
    rm -f "$PLIST"
  else
    systemctl --user disable --now dotfiles-todos-sync.timer >/dev/null 2>&1 || true
    systemctl --user stop dotfiles-todos-sync.service >/dev/null 2>&1 || true
    rm -f "$TIMER" "$SERVICE"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f "$STATE/alert" "$STATE/failures"
  say "removed the todo sync unit"
}

case "${1:-}" in
  install) cmd_install ;;
  run) cmd_run ;;
  status) cmd_status ;;
  uninstall) cmd_uninstall ;;
  *) printf 'usage: todos-sync.sh {install|run|status|uninstall}\n' >&2; exit 2 ;;
esac
