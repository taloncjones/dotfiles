#!/bin/zsh

DIRECTORY=""

# MacOS 
if [[ $(uname) == "Darwin" ]]; then
    if [[ $(uname -m) == "arm64" ]]; then
        DIRECTORY="/opt/homebrew/bin/brew"
    else 
        DIRECTORY="/usr/local/bin/brew"
    fi
else
# Linux
    if command -v brew >/dev/null 2>&1 && _brew_prefix="$(brew --prefix 2>/dev/null)" && [[ -n $_brew_prefix ]]; then
        DIRECTORY="$_brew_prefix/bin/brew"
    elif [[ ! -x /home/linuxbrew/.linuxbrew/bin/brew && -x $HOME/.linuxbrew/bin/brew ]]; then
        DIRECTORY="$HOME/.linuxbrew/bin/brew"
    else
        DIRECTORY="/home/linuxbrew/.linuxbrew/bin/brew"
    fi
    unset _brew_prefix
fi

eval "$($DIRECTORY shellenv)"
# pipx-installed tools
export PATH="$PATH:$HOME/.local/bin"

# GitHub token (requires gh from Homebrew PATH above); skip quietly when gh
# is missing or not yet authenticated instead of erroring on every login.
if command -v gh >/dev/null 2>&1; then
    _gh_token="$(gh auth token 2>/dev/null)" && export GITHUB_PERSONAL_ACCESS_TOKEN="$_gh_token"
    unset _gh_token
fi

# Armed herdr agent sessions: put the gh shim back in front after startup
# rewrote PATH. A no-op in any other shell (bin/herdr-shims/path.sh).
[[ -r "${${(%):-%N}:A:h:h}/bin/herdr-shims/path.sh" ]] && source "${${(%):-%N}:A:h:h}/bin/herdr-shims/path.sh"
