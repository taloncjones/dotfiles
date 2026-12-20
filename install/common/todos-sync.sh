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
SELF="$HERE/todos-sync.sh"
DOTFILEDIR="${DOTFILEDIR:-$(cd -P "$HERE/../.." && pwd)}"
TODOS_SH="$DOTFILEDIR/claude/skills/todos/scripts/todos.sh"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/todos-sync"
LABEL=dotfiles.todos-sync
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UNIT_DIR="$HOME/.config/systemd/user"
SERVICE="$UNIT_DIR/dotfiles-todos-sync.service"
TIMER="$UNIT_DIR/dotfiles-todos-sync.timer"
THRESHOLD=3

say()  { printf '[todos-sync] %s\n' "$1"; }
warn() { printf '[todos-sync] WARNING: %s\n' "$1" >&2; }

write_file() {
  # write_file <path>: stdin to <path> through a temp file and rename.
  local tmp="$1.tmp.$$"
  mkdir -p "$(dirname "$1")" && cat >"$tmp" && mv -f "$tmp" "$1"
}

darwin() { [ "$(uname)" = Darwin ]; }
domain() { printf 'gui/%s' "$(id -u)"; }

install_launchd() {
  mkdir -p "$STATE"
  write_file "$PLIST" <<PLIST || { warn "cannot write $PLIST"; return 0; }
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$SELF</string><string>run</string></array>
  <key>WorkingDirectory</key><string>$DOTFILEDIR</string>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$STATE/agent.log</string>
  <key>StandardErrorPath</key><string>$STATE/agent.log</string>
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
  mkdir -p "$STATE"
  write_file "$SERVICE" <<UNIT || { warn "cannot write $SERVICE"; return 0; }
[Unit]
Description=Sync the todo store

[Service]
Type=oneshot
ExecStart=/bin/bash $SELF run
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

cmd_run() {
  mkdir -p "$STATE"
  exec 9>>"$STATE/run.lock"
  python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null || exit 0

  PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  export PATH
  cd "$DOTFILEDIR" || exit 0
  local out rc=0 before after
  out=$(bash "$TODOS_SH" sync 2>&1) || rc=$?
  before=$(failures_now)

  # A busy store says nothing about sync health: keep the count, repair the alert.
  if printf '%s\n' "$out" | grep -q 'store is busy'; then
    reconcile_alert "$before"
    exit 0
  fi

  printf '%s\n' "$out" | write_file "$STATE/last.log"
  if [ "$rc" -eq 0 ] && ! printf '%s\n' "$out" | grep -q 'todos: sync skipped:'; then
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
  say "removed the todo sync unit"
}

case "${1:-}" in
  install) cmd_install ;;
  run) cmd_run ;;
  status) cmd_status ;;
  uninstall) cmd_uninstall ;;
  *) printf 'usage: todos-sync.sh {install|run|status|uninstall}\n' >&2; exit 2 ;;
esac
