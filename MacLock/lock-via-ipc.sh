#!/bin/sh
# Each WlSessionLock instance is used once. Start a fresh IPC-capable instance per lock.
set -u

# the answer is the last line: Quickshell prints its warnings (a locale that is not generated, for one) on the same stream, before it
get_state() {
    qs -c MacLock ipc call lockscreen state 2>/dev/null | tail -n 1
}

lock_now() {
    exec qs -c MacLock ipc call lockscreen lock
}

state=$(get_state)
case "$state" in
    ready)
        lock_now
        ;;
    busy)
        # Already locked or currently entering the lock; don't start a competing locker.
        exit 0
        ;;
    stopping)
        # Unlock animation completed, but the prior WlSessionLock process is still exiting.
        tries=0
        while [ "$state" = "stopping" ] && [ "$tries" -lt 60 ]; do
            sleep 0.1
            state=$(get_state)
            tries=$((tries + 1))
        done
        if [ "$state" = "stopping" ]; then
            printf '%s\n' 'MacLock is still shutting down; try the lock key again in a moment.' >&2
            exit 1
        fi
        ;;
esac

# No live IPC endpoint: create a new instance, wait for it, then request the lock.
# start_lock PREFIX...: 1 = it ended before it was ready, 2 = it is running but does not answer
start_lock() {
    "$@" qs -c MacLock >/dev/null 2>&1 &
    daemon_pid=$!
    tries=0
    while [ "$tries" -lt 60 ]; do
        state=$(get_state)
        case "$state" in
            ready) lock_now ;;
            busy) exit 0 ;;
        esac
        kill -0 "$daemon_pid" 2>/dev/null || return 1
        sleep 0.1
        tries=$((tries + 1))
    done
    return 2
}

export MACLOCK_DAEMON=1
result=1
# With a user manager it gets a systemd scope of its own. Started by hypridle.service (before_sleep_cmd, lock_cmd) it belonged to that service,
# and restarting or stopping Hypridle killed the lock screen with the session still locked ("the lockscreen app died").
if timeout 2 systemd-run --user --scope --quiet --collect true >/dev/null 2>&1; then
    start_lock systemd-run --user --scope --quiet --collect
    result=$?
fi
[ "$result" -ne 1 ] || start_lock env

printf '%s\n' 'MacLock IPC did not become ready. Check that Quickshell can load the MacLock config.' >&2
exit 1
