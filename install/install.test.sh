#!/bin/sh
set -e

PASS=0
FAIL=0
SKIP=0

assert() {
    label="$1"
    shift
    rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    if [ "$rc" = 0 ]; then
        printf 'PASS  %s\n' "$label"
        PASS=$((PASS + 1))
    elif [ "$rc" = 77 ]; then
        printf 'SKIP  %s\n' "$label"
        SKIP=$((SKIP + 1))
    else
        printf 'FAIL  %s\n' "$label" >&2
        FAIL=$((FAIL + 1))
    fi
}

assert "macOS Brewfile uses current Docker Desktop cask" \
    rg -q 'cask "docker-desktop"' install/macos/Brewfile.rb
assert "macOS Brewfile avoids renamed docker cask" \
    sh -c "! rg -q 'cask \"docker\"' install/macos/Brewfile.rb"
assert "workflow bootstrap no longer installs ECC" \
    sh -c "! rg -q 'ecc-install|ecc_status' install/common/claude-plugins.sh"
assert "workflow bootstrap no longer installs Superpowers" \
    sh -c "! rg -q 'superpowers-install|superpowers_status' install/common/claude-plugins.sh"
assert "cloud bootstrap installs no plugin" \
    sh -c "! rg -q 'ensure_plugin' bootstrap-cloud.sh && rg -q -- '--no-plugins' bootstrap-cloud.sh"

assert "cloud instructions stand alone without the machine install" \
    sh -c "test -s claude/cloud-instructions.md && ! rg -q -i '~/\\.claude|~/Git|^@|herdr|codex' claude/cloud-instructions.md"
assert "cloud merge exception still needs green CI and an independent review" \
    sh -c "tr -s ' \n' ' ' <claude/cloud-instructions.md | rg -q 'in a repository owned by the GitHub account .taloncjones., never another one. It still needs green CI, an approving review of the current head by a session that did not write the change, and every other check it names, all reread right before the merge'"
assert "cloud commit identity is personal only in owned repositories" \
    sh -c "tr -s ' \n' ' ' <claude/cloud-instructions.md | rg -q 'In a repository owned by the GitHub account .taloncjones., set its .user.name. .*In any other repository, ask Talon which identity to use'"
assert "cloud setup script fetches the tracked cloud instructions" \
    rg -q -F 'raw.githubusercontent.com/taloncjones/dotfiles/main/claude/cloud-instructions.md' CLAUDE.md

assert "ssh config includes config_cloudflared between config_local and config_personal" \
    awk '/^Include ~\/.ssh\/config_local$/{a=NR} /^Include ~\/.ssh\/config_cloudflared$/{b=NR} /^Include ~\/.ssh\/config_personal$/{c=NR} END{exit !(a && b && c && a<b && b<c)}' ssh/configs/config
assert "cloudflared ssh template carries the access ProxyCommand" \
    rg -q -F '    ProxyCommand cloudflared access ssh --hostname %h' ssh/configs/config_cloudflared.tmpl
assert "cloudflared ssh template hosts stay on the example.com placeholder" \
    sh -c "test -f ssh/configs/config_cloudflared.tmpl && rg -q '^Host ' ssh/configs/config_cloudflared.tmpl && ! rg '^Host ' ssh/configs/config_cloudflared.tmpl | rg -v -q '\\.ssh\\.example\\.com$'"
assert "link.sh seeds config_cloudflared machine-local, never symlinks it" \
    sh -c "rg -q -F 'seed_machine_local_file \"\$DOTFILEDIR\"/ssh/configs/config_cloudflared.tmpl \"\$HOME\"/.ssh/config_cloudflared' install/common/link.sh && ! rg -q 'ln -sf.*config_cloudflared' install/common/link.sh"
assert "link.sh links remote-access-doctor into ~/bin" \
    rg -q -F 'ln -sf "$DOTFILEDIR"/bin/remote-access-doctor "$HOME"/bin/remote-access-doctor' install/common/link.sh

assert "zed settings enforce account-pinned claude agent entries" \
    node -e '
const fs=require("fs");
const raw=fs.readFileSync("zed/settings.json","utf8");
const o=JSON.parse(raw.replace(/^\s*\/\/.*$/gm,"").replace(/,\s*([}\]])/g,"$1"));
const a=o.agent_servers||{};
const want={"claude-personal":"personal","claude-acp":"personal","claude-work":"work"};
for(const k of Object.keys(want)){
  if(!(k in a))process.exit(1);
}
for(const[k,e]of Object.entries(a)){
  if(!k.startsWith("claude"))continue;
  if(!(k in want))process.exit(1);
  if(!e||e.type!=="custom")process.exit(1);
  if(e.command!=="~/bin/zed-claude-agent")process.exit(1);
  const args=e.args||[];
  if(args[0]!==want[k])process.exit(1);
  if(e.env&&(("CLAUDE_CONFIG_DIR" in e.env)||("ANTHROPIC_API_KEY" in e.env)))process.exit(1);
}
'

assert "zed agent wrapper pins the adapter version" \
    rg -q -F '@agentclientprotocol/claude-agent-acp@0.79.0' bin/zed-claude-agent

assert "link.sh links zed-claude-agent into ~/bin" \
    rg -q -F 'ln -sf "$DOTFILEDIR"/bin/zed-claude-agent "$HOME"/bin/zed-claude-agent' install/common/link.sh

assert "link.sh links herdr-zed-attach into ~/bin" \
    rg -q -F 'ln -sf "$DOTFILEDIR"/bin/herdr-zed-attach "$HOME"/bin/herdr-zed-attach' install/common/link.sh

assert "link.sh links zed settings" \
    rg -q -F 'ln -sf "$DOTFILEDIR"/zed/settings.json "$HOME/.config/zed/settings.json"' install/macos/link.sh

assert "macOS Brewfile installs zed cask" \
    rg -q 'cask "zed"' install/macos/Brewfile.rb
assert "macOS Brewfile installs node for agent adapters" \
    rg -q 'brew "node"' install/macos/Brewfile.rb

assert "link.sh runs the private store step without aborting the install" \
    rg -q -F 'bash "$DOTFILEDIR"/install/common/exocortex.sh install || echo "[WARNING]' install/common/link.sh
assert "cloud bootstrap never runs the private store step" \
    sh -c "! rg -q -i exocortex bootstrap-cloud.sh"

assert "link.sh links op-env into ~/bin" \
    rg -q -F 'ln -sf "$DOTFILEDIR"/bin/op-env "$HOME"/bin/op-env' install/common/link.sh
assert "link.sh links setup-op into ~/bin" \
    rg -q -F 'ln -sf "$DOTFILEDIR"/bin/setup-op "$HOME"/bin/setup-op' install/common/link.sh

# zsh.sh runs against stubbed uname, brew, cat, sudo and chsh; PATH is pinned so
# the real sudo, chsh and /etc/shells are never reached.
# args: kernel arch brew_body(empty = no brew) shell shells_fixture_content
run_zsh() {
    zt=$(mktemp -d) || return 1
    mkdir "$zt/bin"
    printf '%s\n' "$5" >"$zt/shells-fixture"
    printf '#!/bin/sh\nif [ "$1" = /etc/shells ]; then exec /bin/cat "%s/shells-fixture"; fi\nexec /bin/cat "$@"\n' "$zt" >"$zt/bin/cat"
    printf '#!/bin/sh\n/bin/cat >>"%s/shells-append"\necho sudo >>"%s/sudo"\n' "$zt" "$zt" >"$zt/bin/sudo"
    printf '#!/bin/sh\necho "$*" >>"%s/chsh"\n' "$zt" >"$zt/bin/chsh"
    printf '#!/bin/sh\nif [ "$1" = -m ]; then echo %s; else echo %s; fi\n' "$2" "$1" >"$zt/bin/uname"
    if [ -n "$3" ]; then
        printf '#!/bin/sh\n%s\n' "$3" >"$zt/bin/brew"
    fi
    chmod +x "$zt"/bin/*
    PATH="$zt/bin:/usr/bin:/bin" SHELL="$4" /bin/bash install/common/zsh.sh >"$zt/out" 2>&1
}

zsh_chsh_got() {
    run_zsh "$@" || return 1
    r=0
    grep -qx -- "-s $ZSH_WANT" "$zt/chsh" || r=1
    rm -rf "$zt"
    return "$r"
}

zsh_case_prefix_chsh() {
    ZSH_WANT=/opt/custombrew/bin/zsh zsh_chsh_got Linux x86_64 'echo /opt/custombrew' /bin/false '/bin/bash'
}
zsh_case_prefix_append() {
    run_zsh Linux x86_64 'echo /opt/custombrew' /bin/false '/bin/bash' || return 1
    r=0
    grep -qx -- /opt/custombrew/bin/zsh "$zt/shells-append" || r=1
    rm -rf "$zt"
    return "$r"
}
zsh_case_no_brew() {
    if PATH="/usr/bin:/bin" command -v brew >/dev/null 2>&1; then return 1; fi
    ZSH_WANT=/home/linuxbrew/.linuxbrew/bin/zsh zsh_chsh_got Linux x86_64 '' /bin/false '/bin/bash'
}
zsh_case_brew_empty() {
    ZSH_WANT=/home/linuxbrew/.linuxbrew/bin/zsh zsh_chsh_got Linux x86_64 'exit 0' /bin/false '/bin/bash'
}
zsh_case_brew_fails_silent() {
    ZSH_WANT=/home/linuxbrew/.linuxbrew/bin/zsh zsh_chsh_got Linux x86_64 'exit 1' /bin/false '/bin/bash'
}
zsh_case_brew_fails_output() {
    ZSH_WANT=/home/linuxbrew/.linuxbrew/bin/zsh zsh_chsh_got Linux x86_64 'echo /opt/bogusbrew; exit 1' /bin/false '/bin/bash'
}
zsh_case_macos_arm64() {
    ZSH_WANT=/opt/homebrew/bin/zsh zsh_chsh_got Darwin arm64 'echo /opt/custombrew' /bin/false '/bin/bash'
}
zsh_case_macos_x86() {
    ZSH_WANT=/usr/local/bin/zsh zsh_chsh_got Darwin x86_64 'echo /opt/custombrew' /bin/false '/bin/bash'
}
zsh_case_skip_chsh() {
    run_zsh Linux x86_64 'echo /opt/custombrew' /opt/custombrew/bin/zsh '/bin/bash' || return 1
    r=0
    [ ! -e "$zt/chsh" ] || r=1
    rm -rf "$zt"
    return "$r"
}
zsh_case_skip_append() {
    run_zsh Linux x86_64 'echo /opt/custombrew' /bin/false '/opt/custombrew/bin/zsh' || return 1
    r=0
    [ ! -e "$zt/sudo" ] || r=1
    [ -e "$zt/chsh" ] || r=1
    rm -rf "$zt"
    return "$r"
}

assert "zsh.sh on Linux passes the brew prefix zsh to chsh" zsh_case_prefix_chsh
assert "zsh.sh on Linux appends the brew prefix zsh to /etc/shells" zsh_case_prefix_append
assert "zsh.sh on Linux falls back to linuxbrew zsh without brew" zsh_case_no_brew
assert "zsh.sh on Linux falls back when brew --prefix prints nothing" zsh_case_brew_empty
assert "zsh.sh on Linux falls back when brew --prefix fails silently" zsh_case_brew_fails_silent
assert "zsh.sh on Linux falls back when brew --prefix fails with output" zsh_case_brew_fails_output
assert "zsh.sh on macOS arm64 keeps /opt/homebrew zsh" zsh_case_macos_arm64
assert "zsh.sh on macOS x86_64 keeps /usr/local zsh" zsh_case_macos_x86
assert "zsh.sh skips chsh when SHELL already matches" zsh_case_skip_chsh
assert "zsh.sh skips the /etc/shells append when the entry exists" zsh_case_skip_append

# TEST_FORCE_SYSTEM_BREW=1 simulates a host with the system linuxbrew, to exercise the skip path.
system_brew() { [ -n "$TEST_FORCE_SYSTEM_BREW" ] || [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; }

# Linux brew prefix detection in linux.sh and zsh/.zprofile. Stub brew prints its own path on
# shellenv so the case can see which prefix was used. PATH is pinned to the stub dir.
brew_stub() {
    mkdir -p "$1/bin"
    printf '%s\n' '#!/bin/sh' 'case $1 in --prefix) echo "${STUB_PREFIX:-}";; shellenv) echo "echo SEEN:$0 >>\"$SEEN_LOG\"";; esac' >"$1/bin/brew"
    chmod +x "$1/bin/brew"
}
run_profile() {
    pt=$(mktemp -d) || return 1
    mkdir -p "$pt/bin" "$pt/home"
    printf '#!/bin/sh\necho Linux\n' >"$pt/bin/uname"
    chmod +x "$pt/bin/uname"
    : >"$pt/seen"
}
profile_source() {
    HOME="$pt/home" SEEN_LOG="$pt/seen" PATH="$pt/bin:/usr/bin:/bin" zsh -c 'source zsh/.zprofile' >"$pt/out" 2>&1
}
profile_case_prefix() {
    run_profile || return 1
    brew_stub "$pt/pfx"
    ln -s "$pt/pfx/bin/brew" "$pt/bin/brew"
    STUB_PREFIX="$pt/pfx" profile_source
    r=0
    grep -qx "SEEN:$pt/pfx/bin/brew" "$pt/seen" || r=1
    rm -rf "$pt"
    return "$r"
}
profile_case_home_fallback() {
    run_profile || return 1
    ! system_brew || { rm -rf "$pt"; return 77; }
    brew_stub "$pt/home/.linuxbrew"
    profile_source
    r=0
    grep -qx "SEEN:$pt/home/.linuxbrew/bin/brew" "$pt/seen" || r=1
    rm -rf "$pt"
    return "$r"
}
profile_case_default() {
    run_profile || return 1
    ! system_brew || { rm -rf "$pt"; return 77; }
    profile_source
    r=0
    grep -q '/home/linuxbrew/.linuxbrew/bin/brew' "$pt/out" || r=1
    rm -rf "$pt"
    return "$r"
}
# linux.sh: stub curl emits an installer that creates $HOME/.linuxbrew; brew is absent from PATH until then.
linux_case_home_install() {
    lt=$(mktemp -d) || return 1
    ! system_brew || { rm -rf "$lt"; return 77; }
    mkdir -p "$lt/bin" "$lt/home"
    printf '%s\n' '#!/bin/sh' 'echo "mkdir -p \$HOME/.linuxbrew/bin; cp $LT_BREW \$HOME/.linuxbrew/bin/brew"' >"$lt/bin/curl"
    printf '%s\n' '#!/bin/sh' 'echo "$0" >>"$SEEN_LOG"' >"$lt/brew-src"
    chmod +x "$lt/brew-src"
    chmod +x "$lt/bin/curl"
    : >"$lt/seen"
    r=0
    HOME="$lt/home" LT_BREW="$lt/brew-src" SEEN_LOG="$lt/seen" DOTFILEDIR="$PWD" PATH="$lt/bin:/usr/bin:/bin" /bin/bash install/linux/linux.sh >"$lt/out" 2>&1 || true
    grep -q "$lt/home/.linuxbrew/bin/brew" "$lt/out" "$lt/seen" || r=1
    rm -rf "$lt"
    return "$r"
}

# linux.sh: installer leaves no brew anywhere; must exit 1 naming both paths before any eval.
linux_case_no_brew() {
    lt=$(mktemp -d) || return 1
    ! system_brew || { rm -rf "$lt"; return 77; }
    mkdir -p "$lt/bin" "$lt/home"
    printf '%s\n' '#!/bin/sh' 'echo true' >"$lt/bin/curl"
    chmod +x "$lt/bin/curl"
    r=0
    lrc=0
    HOME="$lt/home" DOTFILEDIR="$PWD" PATH="$lt/bin:/usr/bin:/bin" /bin/bash install/linux/linux.sh >"$lt/out" 2>&1 || lrc=$?
    [ "$lrc" = 1 ] || r=1
    grep -q '/home/linuxbrew/.linuxbrew/bin/brew' "$lt/out" || r=1
    grep -q "$lt/home/.linuxbrew/bin/brew" "$lt/out" || r=1
    rm -rf "$lt"
    return "$r"
}

assert ".zprofile on Linux uses the brew --prefix path" profile_case_prefix
assert ".zprofile on Linux falls back to the HOME linuxbrew" profile_case_home_fallback
assert ".zprofile on Linux defaults to the system linuxbrew path" profile_case_default
assert "linux.sh uses the HOME linuxbrew when the installer put it there" linux_case_home_install
assert "linux.sh exits 1 naming both prefixes when no brew is installed" linux_case_no_brew

# defaults.sh: stubbed PlistBuddy; PATH is the stub dir alone so a missed stub cannot touch the machine.
run_defaults() {
    dt=$(mktemp -d) || return 1
    mkdir "$dt/bin" "$dt/home"
    for c in osascript defaults sysadminctl sudo launchctl mv; do
        printf '#!/bin/sh\nexit 0\n' >"$dt/bin/$c"
    done
    printf '%s\n' '#!/bin/sh' 'PATH=/usr/bin:/bin' 'printf "%s\n" "$2" >>"$PB_LOG"' \
        '[ -e "$PB_KEYS.fail" ] && exit 1' 'set -- $2' \
        'case $1 in Set) grep -qxF -- "$2" "$PB_KEYS" || exit 1;; Add) grep -qxF -- "$2" "$PB_KEYS" && exit 1; echo "$2" >>"$PB_KEYS";; *) exit 2;; esac' >"$dt/bin/PlistBuddy"
    chmod +x "$dt"/bin/*
    ln -s "$(command -v grep)" "$dt/bin/grep"
    : >"$dt/keys"
    [ -z "$1" ] || printf '%s\n' "$1" >"$dt/keys"
    [ -z "$2" ] || : >"$dt/keys.fail"
    : >"$dt/log"
}
defaults_run() {
    HOME="$dt/home" PATH="$dt/bin" PLISTBUDDY="$dt/bin/PlistBuddy" PB_LOG="$dt/log" PB_KEYS="$dt/keys" \
        /bin/bash -c 'set -euo pipefail; source install/macos/defaults.sh' >"$dt/out" 2>&1
}
DESK=':DesktopViewSettings:IconViewSettings:arrangeBy'
FK=':FK_StandardViewSettings:IconViewSettings:arrangeBy'
STD=':StandardViewSettings:IconViewSettings:arrangeBy'

defaults_case_missing_keys() {
    run_defaults '' '' || return 1
    defaults_run || { rm -rf "$dt"; return 1; }
    printf '%s\n' "Set $DESK grid" "Add $DESK string grid" "Set $FK grid" "Add $FK string grid" \
        "Set $STD grid" "Add $STD string grid" >"$dt/want"
    r=0
    cmp -s "$dt/want" "$dt/log" || r=1
    rm -rf "$dt"
    return "$r"
}
defaults_case_existing_keys() {
    run_defaults "$(printf '%s\n%s\n%s\n' "$DESK" "$FK" "$STD")" '' || return 1
    defaults_run || { rm -rf "$dt"; return 1; }
    printf '%s\n' "Set $DESK grid" "Set $FK grid" "Set $STD grid" >"$dt/want"
    r=0
    cmp -s "$dt/want" "$dt/log" || r=1
    rm -rf "$dt"
    return "$r"
}
defaults_case_rerun() {
    run_defaults '' '' || return 1
    defaults_run || { rm -rf "$dt"; return 1; }
    : >"$dt/log"
    defaults_run || { rm -rf "$dt"; return 1; }
    printf '%s\n' "Set $DESK grid" "Set $FK grid" "Set $STD grid" >"$dt/want"
    r=0
    cmp -s "$dt/want" "$dt/log" || r=1
    [ "$(wc -l <"$dt/keys" | tr -d ' ')" = 3 ] || r=1
    rm -rf "$dt"
    return "$r"
}
defaults_case_partial() {
    run_defaults "$(printf '%s\n' "$FK")" '' || return 1
    defaults_run || { rm -rf "$dt"; return 1; }
    printf '%s\n' "Set $DESK grid" "Add $DESK string grid" "Set $FK grid" \
        "Set $STD grid" "Add $STD string grid" >"$dt/want"
    r=0
    cmp -s "$dt/want" "$dt/log" || r=1
    [ "$(wc -l <"$dt/keys" | tr -d ' ')" = 3 ] || r=1
    rm -rf "$dt"
    return "$r"
}
defaults_case_failure_aborts() {
    run_defaults '' fail || return 1
    r=0
    ! defaults_run || r=1
    printf '%s\n' "Set $DESK grid" "Add $DESK string grid" >"$dt/want"
    cmp -s "$dt/want" "$dt/log" || r=1
    rm -rf "$dt"
    return "$r"
}

assert "defaults.sh adds missing Finder keys after Set fails" defaults_case_missing_keys
assert "defaults.sh uses Set only when Finder keys exist" defaults_case_existing_keys
assert "defaults.sh rerun is idempotent" defaults_case_rerun
assert "defaults.sh converges from a partial key state" defaults_case_partial
assert "defaults.sh aborts when Set and Add both fail" defaults_case_failure_aborts

printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" = 0 ]
