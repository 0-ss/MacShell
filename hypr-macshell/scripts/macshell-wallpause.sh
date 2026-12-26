#!/bin/sh
# Pause / resume the animated wallpaper on one monitor (or all) through mpv's IPC socket.
#   macshell-wallpause.sh <output|all> <pause|resume>
run="${XDG_RUNTIME_DIR:-/tmp}"; v=$([ "$2" = pause ] && echo true || echo false)
# Remembered for a player that is not running yet (macshell-setwall.sh starts it paused then): the shell only reports a change once, and at
# login it does so before the video is up
if [ "$1" = all ]; then outs=$(hyprctl -j monitors 2>/dev/null | jq -r '.[].name' 2>/dev/null); else outs=$1; fi
for o in $outs; do printf '%s\n' "$2" > "$run/macshell-wall-$o"; done
send() {     # nc is not one of MacShell's dependencies (and only the OpenBSD one has -U and -N); python3 is
    if command -v python3 >/dev/null 2>&1; then
        timeout 2 python3 -SEc 'import socket, sys; s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(sys.stdin.buffer.read()); s.recv(256)' "$1"
    else timeout 1 nc -U -N "$1"; fi
}
for s in "$run"/macshell-mpv-*.sock; do
    [ -S "$s" ] || continue
    case "$1" in all) ;; *) [ "$s" = "$run/macshell-mpv-$1.sock" ] || continue ;; esac
    printf '{"command":["set_property","pause",%s]}\n' "$v" | send "$s" >/dev/null 2>&1
done
