#!/usr/bin/env bash
# QML checks, using the Qt tools of the container (Debian 13 ships Qt 6.8).
# Blocking: every .qml file must parse (qmlformat).
# Informational: qmllint. It cannot resolve the Quickshell/Hyprland imports, so its
# output is mostly noise today; the count is reported to spot big regressions.
set -u
cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=lib.sh
. .github/ci/lib.sh

QB=/usr/lib/qt6/bin
export LC_ALL=C.UTF-8  # qmlformat warns on a non-UTF-8 locale, which hides the real parse error
LIST=$(files '*.qml')
COUNT=$(printf '%s\n' "$LIST" | grep -c .)

bad=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    if ! err=$("$QB/qmlformat" "$f" 2>&1 >/dev/null); then echo "parse error in $f: $(printf '%s' "$err" | head -1)"; bad=$((bad + 1)); fi
done <<< "$LIST"
gate "qmlformat parses $COUNT QML files" "$bad"

lint=$(printf '%s\n' "$LIST" | xargs "$QB/qmllint" 2>&1 | grep -c -E '^Error|Error:')
echo "INFO  qmllint error lines (non-blocking): $lint"
summary "- qmllint error lines (non-blocking, mostly unresolved imports): **$lint**"

finish
