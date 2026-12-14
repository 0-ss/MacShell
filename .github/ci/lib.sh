#!/usr/bin/env bash
# Shared helpers for the CI checks. Sourced, not executed.
# Works on a plain checkout (no git needed), so it also runs in a bare container.

# summary <markdown>: append to the GitHub step summary when running in Actions.
summary() {
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"; fi
}

# files <find-name-pattern>: list files by name, skipping VCS and vendored dirs.
files() {
    find . -type f -name "$1" -not -path './.git/*' -not -path '*/node_modules/*' | sort
}

# shell_files: every *.sh plus extensionless files that start with a sh/bash shebang.
shell_files() {
    {
        files '*.sh'
        grep -rIl --exclude-dir=.git --exclude-dir=node_modules -m1 -E '^#!.*[[:space:]/](ba)?sh([[:space:]]|$)' . 2>/dev/null
    } | sort -u
}

# gate <name> <status>: print a clear pass/fail line; a failure makes finish() exit 1.
FAILED=0
gate() {
    if [ "$2" -eq 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; FAILED=1; fi
}

finish() {
    if [ "$FAILED" -ne 0 ]; then echo "One or more blocking checks failed."; exit 1; fi
    echo "All blocking checks passed."
}
