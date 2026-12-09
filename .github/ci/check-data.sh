#!/usr/bin/env bash
# Lua, Python, language files and shaders.
# Blocking: Lua and Python syntax, JS syntax of the lang files, duplicate translation keys.
# Informational: pyflakes findings, shaders without a compiled .qsb (and the reverse).
set -u
cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=lib.sh
. .github/ci/lib.sh

bad=0
for f in $(files '*.lua'); do luac5.4 -p "$f" || { echo "lua syntax error: $f"; bad=1; }; done
gate "Lua syntax ($(files '*.lua' | wc -l) files)" "$bad"

bad=0
# ast.parse checks syntax without writing .pyc files (some are tracked in this repo).
for f in $(files '*.py'); do
    python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1])' "$f" || { echo "python syntax error: $f"; bad=1; }
done
gate "Python syntax ($(files '*.py' | wc -l) files)" "$bad"

pyc=$(find . -name '*.pyc' -not -path './.git/*' | sort)
echo "INFO  compiled .pyc files in the tree (non-blocking):${pyc:- none}"
summary "- compiled .pyc files in the tree: \`${pyc:- none}\`"

# Lang files are QML JS libraries: ".pragma library" is not valid plain JS, so strip it.
bad=0
dups=0
tmp=$(mktemp --suffix=.js)
for f in $(find . -path '*/lang/*.js' -type f -not -path './.git/*' | sort); do
    sed '/^\.pragma/d' "$f" > "$tmp"
    node --check "$tmp" || { echo "js syntax error: $f"; bad=1; }
    # A JS object silently keeps the last of two equal keys, so duplicates hide bugs.
    d=$(grep -oE '^[[:space:]]*"([^"\\]|\\.)*"[[:space:]]*:' "$f" | sed -E 's/[[:space:]]*:$//' | sort | uniq -d)
    if [ -n "$d" ]; then echo "duplicate keys in $f:"; printf '%s\n' "$d" | head -5; dups=1; fi
done
rm -f "$tmp"
gate "language files: JS syntax" "$bad"
gate "language files: no duplicate keys" "$dups"

if command -v pyflakes3 >/dev/null; then
    mapfile -t PYF < <(files "*.py")
    n=$(pyflakes3 "${PYF[@]}" 2>&1 | grep -c .)
    echo "INFO  pyflakes findings (non-blocking): $n"
    summary "- pyflakes findings (non-blocking): **$n**"
fi

# Shaders: the .qsb is what Quickshell loads, so a source without one is probably a forgotten build.
missing=""
for s in $(files '*.frag') $(files '*.vert'); do [ -f "$s.qsb" ] || missing="$missing $s"; done
orphan=""
for q in $(files '*.qsb'); do [ -f "${q%.qsb}" ] || orphan="$orphan $q"; done
echo "INFO  shaders without .qsb (non-blocking):${missing:- none}"
echo "INFO  .qsb without source (non-blocking):${orphan:- none}"
summary "- shaders without .qsb: \`${missing:- none}\`"
summary "- .qsb without source: \`${orphan:- none}\`"

finish
