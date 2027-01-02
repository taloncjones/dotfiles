# Sourced by the suites that run link.sh or ai-update.sh. Both delete leftover ECC
# files from their own checkout, so those suites run from a scratch copy.

# Copy a checkout, uncommitted work included, into an empty directory.
# Usage: make_scratch_checkout <live checkout> <existing empty dir>
make_scratch_checkout() {
    (cd "$1" && git ls-files -z --cached --others --exclude-standard | tar --null -T - -cf -) |
        tar -xf - -C "$2"
    git -C "$2" init -q
    git -C "$2" add -A
}

# List the untracked files the ECC sweep looks at.
# Usage: sweepable_files <checkout>
sweepable_files() {
    git -C "$1" ls-files --others -- claude/agents claude/commands claude/hooks
}

# Succeed when every file in an earlier listing is still there. New files are fine:
# a hook that runs meanwhile can write __pycache__.
# Usage: still_present <checkout> <earlier sweepable_files output>
still_present() {
    printf '%s\n' "$2" | while IFS= read -r file; do
        [ -z "$file" ] || [ -e "$1/$file" ] || [ -L "$1/$file" ] || {
            echo "missing from $1: $file" >&2
            exit 1
        }
    done
}
