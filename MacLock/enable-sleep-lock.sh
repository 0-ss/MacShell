#!/usr/bin/env bash
# Add MacLock to Hypridle's pre-suspend hook without replacing existing idle settings.
# Lid-close is covered when logind's lid policy suspends the machine.
set -eu

cfg_home="${XDG_CONFIG_HOME:-$HOME/.config}"
hypr_dir="$cfg_home/hypr"
config="$hypr_dir/hypridle.conf"
lock_cmd="sh $cfg_home/quickshell/MacLock/lock-via-ipc.sh"
mkdir -p "$hypr_dir"

before=$(cksum "$config" 2>/dev/null || true)
python3 - "$config" "$lock_cmd" <<'PY'
import os
import re
import sys
import tempfile

path, lock_cmd = sys.argv[1:]
try:
    with open(path, "r", encoding="utf-8") as f:
        original = f.read()
except FileNotFoundError:
    original = ""

lines = original.splitlines()
# the hook may have been written by hand with ~ or $HOME: the script name is what counts
hooked = any(re.match(r"^\s*before_sleep_cmd\s*=.*MacLock/lock-via-ipc\.sh", line) for line in lines)
# inhibit_sleep = 3: Hypridle holds the suspend back until the session really is locked (for as long as logind lets it: 5 s). Its default (2) only does that when the command
# mentions "hyprlock"; with MacLock the computer went to sleep first, and woke up with the desktop in view before the lock appeared.
# A value the user chose is left alone.
waits = any(re.match(r"^\s*inhibit_sleep\s*=", line) for line in lines)

if hooked and waits:
    changed = original
else:
    start = end = None
    depth = 0
    for i, line in enumerate(lines):
        if start is None and re.match(r"^\s*general\s*\{\s*(?:#.*)?$", line):
            start = i
            depth = 1
            continue
        if start is not None:
            code = line.split("#", 1)[0]
            depth += code.count("{") - code.count("}")
            if depth <= 0:
                end = i
                break

    if start is None:
        if original and not original.endswith("\n"):
            lines.append("")
        lines.append("general {")
        start = len(lines) - 1
    if end is None:
        lines.append("}")
        end = len(lines) - 1
    if not waits:
        lines.insert(end, "    inhibit_sleep = 3")
        end += 1
    if not hooked:
        hook_idx = None
        for i in range(start + 1, end):
            if re.match(r"^\s*before_sleep_cmd\s*=", lines[i]):
                hook_idx = i
                break
        if hook_idx is None:
            lines.insert(end, f"    before_sleep_cmd = {lock_cmd}")
        else:
            line = lines[hook_idx]
            m = re.match(r"^(\s*before_sleep_cmd\s*=\s*)(.*?)(\s+#.*)?$", line)
            if m:
                existing = m.group(2).strip()
                suffix = m.group(3) or ""
                combined = f"{existing}; {lock_cmd}" if existing else lock_cmd
                lines[hook_idx] = f"{m.group(1)}{combined}{suffix}"
            else:
                lines[hook_idx] = f"    before_sleep_cmd = {lock_cmd}"
    changed = "\n".join(lines).rstrip() + "\n"

if changed != original:
    if os.path.exists(path) and not os.path.exists(path + ".macshell-backup"):
        with open(path + ".macshell-backup", "w", encoding="utf-8") as f:
            f.write(original)
    fd, tmp = tempfile.mkstemp(prefix=".hypridle.", dir=os.path.dirname(path), text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(changed)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)
PY
changed=no
[ "$(cksum "$config" 2>/dev/null || true)" = "$before" ] || changed=yes

# MacShell starts Hypridle itself, unless it already runs, or the user's own hypridle.service does that job: a second one next to it would run
# every timeout twice. A running one is only restarted for a changed file.
if command -v hypridle >/dev/null 2>&1; then
    if systemctl --user is-active --quiet hypridle.service 2>/dev/null; then
        [ "$changed" = no ] || systemctl --user restart hypridle.service || true
    elif [ "$changed" = no ] && pgrep -u "$(id -u)" -x hypridle >/dev/null 2>&1; then
        :
    else
        pkill -u "$(id -u)" -x hypridle 2>/dev/null || true
        if systemctl --user is-enabled --quiet hypridle.service 2>/dev/null; then systemctl --user start hypridle.service 2>/dev/null || true; fi
        # "start" also succeeds when a condition of the unit is not met (no WAYLAND_DISPLAY in the user manager) and nothing runs
        systemctl --user is-active --quiet hypridle.service 2>/dev/null || (hypridle >/dev/null 2>&1 &)
    fi
fi
