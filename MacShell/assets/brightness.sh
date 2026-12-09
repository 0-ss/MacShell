#!/bin/sh
# Brightness backend for MacBar.qml.
#   brightness.sh get       -> prints "<mode> <percent>"   (mode = bl | ddc | none)
#   brightness.sh set <1-100>
# Laptop panels use brightnessctl (sysfs backlight). If there is no backlight device (desktop PCs, external
# monitors) it falls back to ddcutil (DDC/CI, VCP feature 0x10) and sets every display ddcutil can see.
# ddcutil needs the i2c-dev kernel module and access to /dev/i2c-* (user in the "i2c" group, or a udev rule).
# Monitors are addressed by I2C bus (--bus): ddcutil --display N re-scans every bus on each call (~1 s), --bus does not.
# The bus list is re-detected whenever the set of connected monitors changes, so a monitor that was off at the first
# detection is picked up once it is on again.

cache="${XDG_RUNTIME_DIR:-/tmp}/macshell-ddc-buses"

bl_line() { command -v brightnessctl >/dev/null 2>&1 && brightnessctl -m -c backlight 2>/dev/null | head -n1; }
has_bl() { [ -n "$(bl_line)" ]; }
has_ddc() { command -v ddcutil >/dev/null 2>&1; }

# connected connectors, e.g. "card1-DP-1:connected card1-DP-3:connected ..."
sig() { for f in /sys/class/drm/card*-*/status; do printf '%s:%s ' "${f%/status}" "$(cat "$f" 2>/dev/null)"; done | sed 's|/sys/class/drm/||g'; }

ddc_buses() {
    s=$(sig)
    if [ -s "$cache" ] && [ "$(head -n1 "$cache")" = "$s" ]; then tail -n +2 "$cache"; return; fi
    b=$(ddcutil detect --brief 2>/dev/null | sed -n 's|^ *I2C bus: */dev/i2c-\([0-9][0-9]*\).*|\1|p')
    [ -n "$b" ] && { printf '%s\n%s\n' "$s" "$b" > "$cache"; printf '%s\n' "$b"; }
}

case "$1" in
get)
    l=$(bl_line)
    if [ -n "$l" ]; then
        p=$(printf '%s' "$l" | cut -d, -f4 | tr -d '%')
        echo "bl ${p:-50}"
    elif has_ddc; then
        n=$(ddc_buses | head -n1)
        [ -z "$n" ] && { echo "none 50"; exit 0; }
        r=$(ddcutil --bus "$n" getvcp 10 -t --sleep-multiplier .1 2>/dev/null | awk '$1=="VCP" && $3=="C" && $5>0 { printf "%d", $4*100/$5 }')
        [ -z "$r" ] && { rm -f "$cache"; echo "none 50"; exit 0; }
        echo "ddc $r"
    else
        echo "none 50"
    fi
    ;;
set)
    v=$(printf '%s' "$2" | tr -dc '0-9'); [ -z "$v" ] && exit 1
    [ "$v" -lt 1 ] && v=1; [ "$v" -gt 100 ] && v=100
    if has_bl; then
        brightnessctl -q -c backlight set "${v}%"
    elif has_ddc; then
        for n in $(ddc_buses); do
            # fast path first; some monitors need the normal checks and longer waits
            ( ddcutil --bus "$n" setvcp 10 "$v" --noverify --skip-ddc-checks --sleep-multiplier .1 >/dev/null 2>&1 \
              || ddcutil --bus "$n" setvcp 10 "$v" --noverify --sleep-multiplier .3 >/dev/null 2>&1 ) &
        done
        wait
    fi
    ;;
*) echo "usage: $0 get | set <1-100>" >&2; exit 2 ;;
esac
