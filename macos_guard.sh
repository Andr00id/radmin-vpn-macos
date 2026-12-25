#!/bin/bash
# macos_guard.sh - root-side helper & crash-safe teardown for run_macos.sh.
# Usage: sudo macos_guard.sh <launcher-pid> <routes-state-file> <tap-dev> <tap-peer> \
#                            <wineserver> <wineprefix> <lock-pid-file> <guard-fifo> <guard-pid-file>
#
# Started once as root at launch. While run_macos.sh is running, it stays awake
# on <guard-fifo> (immune to SIGHUP/SIGINT/SIGTERM and surviving MacBook sleep
# after the user's sudo ticket expires) and executes validated ifconfig updates
# sent by run_macos.sh's netsh relay.
#
# When run_macos.sh exits abnormally (crash, kill -9, Terminal closed, or clean
# exit after sudo expired), read() hits EOF (0 ms) or kill -0 fails: the guard
# checks that no newer launcher has taken over <lock-pid-file>, then stops
# tap_bridge, asks wineserver to quit as the invoking user, restores saved
# routes (preserving -cloning), destroys the feth pair, and cleans temp files.
#
# Every user-supplied value is strictly validated before root acts on it.
set -u
trap '' HUP INT TERM

PARENT="${1:-}"
STATE="${2:-}"
TAP_DEV="${3:-}"
TAP_PEER="${4:-}"
WINESERVER="${5:-}"
PREFIX="${6:-}"
LOCK_PID_FILE="${7:-}"
GUARD_FIFO="${8:-}"
GUARD_PID_FILE="${9:-}"

[[ "$PARENT" =~ ^[0-9]+$ ]] || exit 1
[[ "$TAP_DEV" =~ ^feth[0-9]+$ && "$TAP_PEER" =~ ^feth[0-9]+$ ]] || exit 1

_valid_ipv4() {
    local ip="$1" a b c d IFS=.
    [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
    read -r a b c d <<< "$ip"
    [ "$((10#$a))" -le 255 ] && [ "$((10#$b))" -le 255 ] && \
    [ "$((10#$c))" -le 255 ] && [ "$((10#$d))" -le 255 ]
}

_valid_ipv6() {
    local ip="$1"
    [ "${#ip}" -ge 2 ] && [ "${#ip}" -le 39 ] || return 1
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$ip" == *:* ]] || return 1
    [[ "$ip" != *:::* ]] || return 1
    return 0
}

_handle_cmd() {
    local verb a1 a2 rest
    read -r verb a1 a2 rest <<< "$1"
    case "$verb" in
        CLEAN_EXIT)
            return 2
            ;;
        ADDR4)
            [ -z "$rest" ] && _valid_ipv4 "$a1" && _valid_ipv4 "$a2" || return 0
            ifconfig "$TAP_DEV" inet "$a1" netmask "$a2" up >/dev/null 2>&1 || true
            ;;
        ADDR6)
            [ -z "$a2" ] && _valid_ipv6 "$a1" || return 0
            ifconfig "$TAP_DEV" inet6 "$a1" prefixlen 128 alias >/dev/null 2>&1 || true
            ;;
        UP)
            ifconfig "$TAP_DEV" up >/dev/null 2>&1 || true
            ;;
        FLUSH)
            local a
            for a in $(ifconfig "$TAP_DEV" 2>/dev/null | awk '$1 == "inet" {print $2}'); do
                _valid_ipv4 "$a" && ifconfig "$TAP_DEV" inet "$a" delete >/dev/null 2>&1 || true
            done
            for a in $(ifconfig "$TAP_DEV" 2>/dev/null | awk '$1 == "inet6" && $2 !~ /^fe80:/ {sub(/%.*/, "", $2); print $2}'); do
                _valid_ipv6 "$a" && ifconfig "$TAP_DEV" inet6 "$a" delete >/dev/null 2>&1 || true
            done
            ;;
    esac
    return 0
}

if [ -n "$GUARD_PID_FILE" ] && [ ! -L "$GUARD_PID_FILE" ]; then
    rm -f "$GUARD_PID_FILE" 2>/dev/null
    printf '%s\n' "$$" > "$GUARD_PID_FILE" 2>/dev/null
fi

CLEAN_EXIT=0
if [ -n "$GUARD_FIFO" ] && [ -p "$GUARD_FIFO" ] && [ ! -L "$GUARD_FIFO" ]; then
    while true; do
        if IFS= read -t 1 -r line; then
            _handle_cmd "$line"
            if [ $? -eq 2 ]; then
                CLEAN_EXIT=1
                break
            fi
        else
            # Either 1s timeout or immediate EOF when launcher closed fd 9.
            kill -0 "$PARENT" 2>/dev/null || break
        fi
    done < "$GUARD_FIFO"
else
    while kill -0 "$PARENT" 2>/dev/null; do
        sleep 1
    done
fi

[ -n "$GUARD_FIFO" ] && [ ! -L "$GUARD_FIFO" ] && rm -f "$GUARD_FIFO" 2>/dev/null
[ -n "$GUARD_PID_FILE" ] && [ ! -L "$GUARD_PID_FILE" ] && rm -f "$GUARD_PID_FILE" 2>/dev/null

# Clean exit already completed teardown in run_macos.sh.
[ "$CLEAN_EXIT" -eq 1 ] && exit 0

# Quick-restart guard: if a NEW run_macos.sh already took over the lock, do NOT
# tear down its bridge, wineserver, or feth interfaces.
if [ -n "$LOCK_PID_FILE" ] && [ -f "$LOCK_PID_FILE" ] && [ ! -L "$LOCK_PID_FILE" ]; then
    cur_pid=$(cat "$LOCK_PID_FILE" 2>/dev/null || true)
    if [[ "$cur_pid" =~ ^[0-9]+$ ]] && [ "$cur_pid" != "$PARENT" ] \
       && kill -0 "$cur_pid" 2>/dev/null \
       && ps -o command= -p "$cur_pid" 2>/dev/null | grep -q run_macos; then
        exit 0
    fi
fi

pkill -x tap_bridge 2>/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x tap_bridge >/dev/null 2>&1 || break
    sleep 0.2
done
pkill -9 -x tap_bridge 2>/dev/null

# The Wine session (service, GUI, winedevice) belongs to the user, and a
# persistent wineserver keeps it alive after the launcher is gone. Stop it as
# that user, never as root: the binary and prefix come from the user's side.
if [ -n "$WINESERVER" ] && [ -x "$WINESERVER" ] && [ -d "$PREFIX" ] && [ -n "${SUDO_UID:-}" ]; then
    sudo -u "#$SUDO_UID" env WINEPREFIX="$PREFIX" "$WINESERVER" -k >/dev/null 2>&1
fi

ip4='[0-9]{1,3}(\.[0-9]{1,3}){3}'
if [ -n "$STATE" ] && [ -f "$STATE" ] && [ ! -L "$STATE" ]; then
    while read -r kind dest iface rflag; do
        [[ "$kind" == "-host" || "$kind" == "-net" ]] || continue
        [[ "$dest" =~ ^${ip4}(/[0-9]{1,2})?$ ]] || continue
        [[ "$iface" == "-" || "$iface" =~ ^[a-zA-Z0-9_]+$ ]] || continue
        route -n delete "$kind" "$dest" >/dev/null 2>&1
        if [ "$iface" != "-" ]; then
            if [ "${rflag:-}" = "cloning" ]; then
                route -n add "$kind" "$dest" -cloning -interface "$iface" >/dev/null 2>&1 \
                    || route -n add "$kind" "$dest" -interface "$iface" >/dev/null 2>&1
            else
                route -n add "$kind" "$dest" -interface "$iface" >/dev/null 2>&1
            fi
        fi
    done < "$STATE"
    rm -f "$STATE"
fi

ifconfig "$TAP_DEV" destroy 2>/dev/null
ifconfig "$TAP_PEER" destroy 2>/dev/null

# Fixed /tmp paths used by the bridge/driver. rm never follows symlinks.
rm -f /tmp/rvpn_b2d /tmp/rvpn_d2b /tmp/rvpn_d2b_high /tmp/rvpn_d2b_low /tmp/rvpn_mac \
      /tmp/radmin_netsh_cmd /tmp/radmin_netsh_cmd.proc

# Clean up the launcher lock only if it still belongs to our dead parent.
if [ -n "$LOCK_PID_FILE" ] && [ -f "$LOCK_PID_FILE" ] && [ ! -L "$LOCK_PID_FILE" ]; then
    cur_pid=$(cat "$LOCK_PID_FILE" 2>/dev/null || true)
    if [ "$cur_pid" = "$PARENT" ]; then
        rm -f "$LOCK_PID_FILE" 2>/dev/null
        rmdir "$(dirname "$LOCK_PID_FILE")" 2>/dev/null
    fi
fi
exit 0
