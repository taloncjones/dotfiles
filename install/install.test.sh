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

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
