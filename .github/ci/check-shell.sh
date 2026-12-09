#!/usr/bin/env bash
# Shell checks. Blocking: syntax (bash -n) and shellcheck at error severity.
# Informational: shellcheck warnings, reported but never failing.
#
# SC2066 is excluded on purpose: install.sh loops over a single quoted path
# ("for f in "$HYPR_DIR/hyprland.lua"") which is harmless, not a bug.
set -u
cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=lib.sh
. .github/ci/lib.sh

LIST=$(shell_files)
COUNT=$(printf '%s\n' "$LIST" | grep -c .)
echo "Checking $COUNT shell scripts"

syntax_bad=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    bash -n "$f" || { echo "syntax error in $f"; syntax_bad=1; }
done <<< "$LIST"
gate "bash -n on $COUNT scripts" "$syntax_bad"

# shellcheck disable=SC2086  # intentional word splitting of the file list
printf '%s\n' "$LIST" | xargs shellcheck -S error --exclude=SC2066 -f gcc
gate "shellcheck (error severity)" "$?"

warn=$(printf '%s\n' "$LIST" | xargs shellcheck -S warning --exclude=SC2066 -f gcc 2>&1 | grep -c ': warning:')
echo "INFO  shellcheck warnings (non-blocking): $warn"
summary "- shellcheck warnings (non-blocking): **$warn**"

finish
