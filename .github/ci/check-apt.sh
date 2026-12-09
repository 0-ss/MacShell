#!/usr/bin/env bash
# Verifies that the apt packages named in install.sh exist in the container's Debian release.
# Skips (exit 0, with a notice) while install.sh has no APT_QT_PKGS array, which is the
# case until the Debian 13 support lands on this branch.
set -u
cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=lib.sh
. .github/ci/lib.sh

[ -r /etc/os-release ] && . /etc/os-release
echo "Release: ${PRETTY_NAME:-unknown}"

PKGS=$(sed -n '/^APT_QT_PKGS=(/,/^)/p' install.sh | grep -oE '(qt6|qml6)[a-z0-9-]*')
if [ -z "$PKGS" ]; then
    echo "NOTICE: no APT_QT_PKGS array in install.sh, nothing to verify."
    summary "- apt package check skipped: no \`APT_QT_PKGS\` in install.sh"
    exit 0
fi

apt-get update -qq >/dev/null 2>&1 || { echo "apt-get update failed"; exit 1; }

missing=0
for p in $PKGS; do
    cand=$(apt-cache policy "$p" | awk '/Candidate/{print $2}')
    if [ -z "$cand" ] || [ "$cand" = "(none)" ]; then echo "MISSING  $p"; missing=$((missing + 1)); else echo "ok       $p $cand"; fi
done
gate "all $(printf '%s\n' "$PKGS" | grep -c .) apt packages exist in ${VERSION_CODENAME:-this release}" "$missing"
finish
