#!/bin/bash
# run_macos.sh - Radmin VPN on macOS (Wine + feth pair instead of a Linux TAP)
# Usage: ./run_macos.sh [--installer /path/to/Radmin_VPN_*.exe] [--no-ui] [--update]
#                       [--no-broadcast-routes] [--no-retina] [--import-crossover-id]
#                       [--fix-chat] [--help]
#
# Same pipeline as run.sh; only the host side differs:
#
#   macOS stack ← feth26 ⇄ feth5026 ← tap_bridge (BPF/NDRV) ← FIFO ← rvpnnetmp.sys ← RvControlSvc.exe
#
# macOS has no TAP device. Two fake-ethernet interfaces peered back to back act
# as one: the host gets the 26.x address on feth26, and every frame it sends
# there comes out of feth5026, where tap_bridge picks it up.
#
# Wine: free Wine by default — our own copy of pinned Wine Devel 11.18 in
# $DATA_DIR/wine (APFS-cloned from an identical "Wine Devel.app" in /Applications
# or ~/Applications if present, else downloaded and sha256-verified) with our
# Rosetta-safe wow64cpu.dll swapped in. Overrides: $WINE_BIN_DIR (custom Wine
# bin dir, used as-is) or RVPN_WINE=crossover. All run x86_64 code, so Apple
# Silicon needs Rosetta 2.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
# For the watchdog's self-restart. Absolute: safe regardless of working dir.
SELF="$DIR/$(basename "$0")"
ORIG_ARGS=("$@")

source "$DIR/lib.sh"

# ── Argument parsing (before Wine download / sudo) ───────────────────────────
usage() {
    cat <<'EOF'
Usage: ./run_macos.sh [options]

Options:
  --installer <path>     Use a specific Radmin_VPN_*.exe installer (first run / --update)
  --no-ui                Run only the VPN service, without launching the Radmin GUI
  --update               Update Radmin VPN to the pinned version (keeps prefix & Radmin ID)
  --no-broadcast-routes  Do not move broadcast (255.255.255.255) / multicast (224.0.0.0/4) to VPN
  --no-retina            Render the GUI at 1x resolution instead of native Retina
  --import-crossover-id  Import Radmin ID, networks, and MAC from CrossOver bottle RadminVPN
  --fix-chat             Patch Qt qwindows.dll to avoid font-table chat crashes (needs python3)
  -h, --help             Show this help and exit

Environment overrides:
  RVPN_WINE=crossover    Use CrossOver instead of bundled free Wine
  WINE_BIN_DIR=<dir>     Use a custom Wine bin directory as-is
  RVPN_TAP_DEV=feth26    Host feth interface name (must match feth<N>)
  RVPN_TAP_PEER=feth5026 Peer feth interface name (must match feth<N>)
  RVPN_ALLOW_CGNAT=1     Allow 100.64.0.0/10 uplink IPs (for CGNAT ISPs / Starlink)
  RVPN_DEBUG=1           Save a full diagnostic bundle on exit + enable +seh logging
  RVPN_TIMING=1          Prefix status lines with elapsed seconds
EOF
}

NO_UI=0
RETINA=1          # render the GUI at native Retina resolution (--no-retina: Wine's 1x, upscaled)
FORCE_IMPORT_ID=0 # --import-crossover-id: replace this prefix's Radmin ID with CrossOver's
DO_UPDATE=0
NO_BCAST_ROUTES=0
FIX_CHAT=0
INSTALLER=""
INSTALLER_EXPLICIT=""

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --installer)
            [ $# -ge 2 ] || die "--installer needs a path to Radmin_VPN_*.exe"
            INSTALLER="$2"; INSTALLER_EXPLICIT=1; shift ;;
        --installer=*) INSTALLER="${1#*=}"; INSTALLER_EXPLICIT=1 ;;
        --no-ui) NO_UI=1 ;;
        --no-retina) RETINA=0 ;;
        --import-crossover-id) FORCE_IMPORT_ID=1 ;;
        --no-broadcast-routes) NO_BCAST_ROUTES=1 ;;
        --update) DO_UPDATE=1 ;;
        --fix-chat) FIX_CHAT=1 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

[ "$(uname -s)" = "Darwin" ] || die "this launcher is for macOS; use ./run.sh on Linux"
[ "$(id -u)" -ne 0 ] || die "do not run with sudo — run ./run_macos.sh as your normal user (it asks for sudo when needed)"

# Resolve relative --installer to an absolute path now so restarts stay valid.
if [ -n "$INSTALLER" ] && [[ "$INSTALLER" != /* ]]; then
    if [ -f "$INSTALLER" ]; then
        INSTALLER="$(cd "$(dirname "$INSTALLER")" && pwd)/$(basename "$INSTALLER")"
    fi
fi

# Everything that must outlive an update of this folder: downloads, the Wine
# prefix (with your Radmin ID), the bundled Wine.
DATA_DIR="${RADMIN_DATA_DIR:-$HOME/Library/Application Support/radmin-vpn-macos}"
if [[ "$DATA_DIR" != /* ]]; then
    mkdir -p "$DATA_DIR"
    DATA_DIR="$(cd "$DATA_DIR" && pwd)"
fi
DOWNLOAD_DIR="$DATA_DIR"

BUILD_DIR="${BUILD_DIR:-$DIR/build}"
if [[ "$BUILD_DIR" != /* ]] && [ -d "$BUILD_DIR" ]; then
    BUILD_DIR="$(cd "$BUILD_DIR" && pwd)"
fi

# A release archive downloaded with a browser carries the quarantine flag onto
# every file it unpacks, and Gatekeeper then refuses to run build/tap_bridge.
# Only our own folder is touched.
xattr -dr com.apple.quarantine "$DIR" 2>/dev/null || true

# ── Pinned downloads ──────────────────────────────────────────────────────────
# Wine Devel for macOS (Gcenx). We run our own copy of it, in $DATA_DIR/wine,
# with build/wow64cpu.dll swapped in (see src/wow64cpu/cpu.c: upstream Wine's
# 32<->64-bit switch misbehaves under Rosetta and kills every 32-bit program
# with a window — Radmin's GUI and its installer).
WINE_VERSION="wine-11.18"
WINE_PKG_URL="https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.18/wine-devel-11.18-osx64.tar.xz"
WINE_PKG_SHA256="aa0ea4c82e636ae7bca2076387cb0a5affa26509ad13f119ecd0d62bd7ba6f82"
# innounp (Inno Setup unpacker, jrathlev/InnoUnpacker-Windows-GUI): pulls the
# MSI out of Radmin's installer, which we then install with Wine's own msiexec
# — no Inno Setup wizard, no GUI at all during installation.
INNOUNP_URL="https://github.com/jrathlev/InnoUnpacker-Windows-GUI/releases/download/ui_2_2_13/innounp-2.zip"
INNOUNP_SHA256="10fce27b6344b7674d5625cc34afca1c88c12183d957c6d93e401097fa2556cd"
# The MSI inside Radmin_VPN_2.1.4951.1.exe (pairs with RADMIN_SHA256_PINNED).
RADMIN_MSI_SHA256_PINNED="2297709bea978cef39c1c6124c6bb16a20125b64e2be5ef470bc9d0429d4bda3"

# Download $1 to $2 and check its sha256 ($3); removes the file on mismatch.
_fetch_verified() {
    local url="$1" dest="$2" want="$3" got
    curl -fL --retry 3 --progress-bar -o "$dest.part" "$url" || { rm -f "$dest.part"; return 1; }
    got=$(_sha256_of "$dest.part")
    if [ "$got" != "$want" ]; then
        rm -f "$dest.part"
        warn "sha256 mismatch for $url"
        return 1
    fi
    mv -f "$dest.part" "$dest"
}

# ── Wine discovery ────────────────────────────────────────────────────────────
CX_ROOT="/Applications/CrossOver.app/Contents/SharedSupport/CrossOver"
CX_BOTTLE_NAME="${CX_BOTTLE_NAME:-RadminVPN}"
CX_BOTTLE_DIR="$HOME/Library/Application Support/CrossOver/Bottles/$CX_BOTTLE_NAME"
USE_CROSSOVER=0
WINE_APP="$DATA_DIR/wine/Wine Devel.app"
WINE_LIB64="$WINE_APP/Contents/Resources/wine/lib/wine/x86_64-windows"

_wine_app_version() { "$1/Contents/Resources/wine/bin/wine" --version 2>/dev/null | head -n1; }

# Our copy of the pinned Wine: an APFS clone of an identical "Wine Devel.app"
# already in /Applications (instant, no extra space), else a verified download.
_provision_wine() {
    local src tarball="$DATA_DIR/wine-devel.tar.xz" tmp_dir="$DATA_DIR/wine/.unpack.$$"
    mkdir -p "$DATA_DIR/wine"
    for src in "/Applications/Wine Devel.app" "$HOME/Applications/Wine Devel.app"; do
        if [ "$(_wine_app_version "$src")" = "$WINE_VERSION" ]; then
            say "Copying $src for Radmin VPN's own use..."
            rm -rf "$WINE_APP"
            if ! cp -cR "$src" "$WINE_APP" 2>/dev/null; then
                # Remove any partial copy before non-clone fallback (avoids nesting).
                rm -rf "$WINE_APP"
                cp -R "$src" "$WINE_APP" || die "could not copy $src"
            fi
            xattr -dr com.apple.quarantine "$WINE_APP" 2>/dev/null || true
            return 0
        fi
    done
    say "Downloading Wine Devel 11.18 for macOS (~190 MB, once)..."
    _fetch_verified "$WINE_PKG_URL" "$tarball" "$WINE_PKG_SHA256" \
        || die "Wine download failed — check the connection and re-run"
    rm -rf "$tmp_dir"
    mkdir -p "$tmp_dir"
    if ! tar -xJf "$tarball" -C "$tmp_dir"; then
        rm -rf "$tmp_dir" "$tarball"
        die "could not unpack $tarball"
    fi
    rm -f "$tarball"
    if [ ! -x "$tmp_dir/Wine Devel.app/Contents/Resources/wine/bin/wine" ]; then
        rm -rf "$tmp_dir"
        die "unexpected layout in the Wine package"
    fi
    rm -rf "$WINE_APP"
    mv "$tmp_dir/Wine Devel.app" "$WINE_APP"
    rm -rf "$tmp_dir"
    xattr -dr com.apple.quarantine "$WINE_APP" 2>/dev/null || true
    good "Wine installed in $DATA_DIR/wine"
}

# Swap our Rosetta-safe wow64cpu.dll into our Wine copy (idempotent).
_patch_wine() {
    local dll="$BUILD_DIR/wow64cpu.dll"
    [ -f "$dll" ] || die "missing $dll — run 'make -f Makefile.macos' first"
    cmp -s "$dll" "$WINE_LIB64/wow64cpu.dll" && return 0
    cp -f "$dll" "$WINE_LIB64/wow64cpu.dll" || die "could not patch $WINE_LIB64"
    good "Installed the Rosetta-safe wow64cpu.dll into Wine"
}

_find_wine() {
    if [ "${RVPN_WINE:-}" = "crossover" ]; then
        [ -x "$CX_ROOT/bin/wine" ] || die "RVPN_WINE=crossover, but CrossOver is not installed"
        USE_CROSSOVER=1
        return 0
    fi
    if [ -n "${WINE_BIN_DIR:-}" ]; then
        [ -x "$WINE_BIN_DIR/wine" ] || die "WINE_BIN_DIR=$WINE_BIN_DIR does not contain an executable wine binary"
        # Your own Wine, used as is: without our wow64cpu.dll, Radmin's GUI
        # crashes under Rosetta (the VPN service itself still runs).
        export PATH="$WINE_BIN_DIR:$PATH"
        return 0
    fi
    [ "$(_wine_app_version "$WINE_APP")" = "$WINE_VERSION" ] || _provision_wine
    _patch_wine
    export PATH="$WINE_APP/Contents/Resources/wine/bin:$PATH"
}

# ── Prerequisites checked before touching Wine downloads ──────────────────────
if [ "$(uname -m)" = "arm64" ] && ! arch -x86_64 /usr/bin/true 2>/dev/null; then
    die "Rosetta 2 is not installed (Wine runs x86_64 code). Install it with:
    softwareupdate --install-rosetta --agree-to-license"
fi
for f in tap_bridge rvpnnetmp.sys adapter_hook.dll rvpn_launcher.exe netsh.exe netsh64.exe drvinst.exe wow64cpu.dll; do
    [ -f "$BUILD_DIR/$f" ] || die "missing $BUILD_DIR/$f — run 'make -f Makefile.macos' first"
done

_find_wine

if [ "$USE_CROSSOVER" -eq 1 ]; then
    # CrossOver's `wine` is a wrapper that picks the prefix from CX_BOTTLE;
    # its wineserver is the real binary and wants WINEPREFIX instead.
    export CX_BOTTLE="$CX_BOTTLE_NAME"
    export WINEPREFIX="$CX_BOTTLE_DIR"
    wine()       { "$CX_ROOT/bin/wine" "$@"; }
    wineserver() { "$CX_ROOT/bin/wineserver" "$@"; }
    # The wrapper's --version prints CrossOver's own version; the loader has Wine's.
    wine_version_str() { "$CX_ROOT/bin/wineloader" --version 2>/dev/null | head -n1; }
else
    export WINEPREFIX="${WINEPREFIX:-$DATA_DIR/wineprefix}"
    if [[ "$WINEPREFIX" != /* ]]; then
        mkdir -p "$WINEPREFIX"
        WINEPREFIX="$(cd "$WINEPREFIX" && pwd)"
    fi
fi
wineboot() { wine wineboot "$@"; }

# lib.sh's version parsing uses GNU sed's \+, which BSD sed does not have.
wine_major() { wine_version_str | sed -nE 's/^wine-([0-9]+).*/\1/p'; }

# The SO_REUSEPORT shim lib.sh preloads on Linux is not needed here: wineserver
# sets SO_REUSEPORT itself under __APPLE__ (see src/rvpn_reuseport.c).
boot_wineserver() { wineserver -p 9>&-; }

# Stop the prefix's Wine session and wait until it is really gone (capped):
# -k only asks the server to quit. A wine command started meanwhile attaches
# to the dying server and stalls, and the server rewrites the registry on its
# way out over any offline edit made in between.
wine_stop() {
    wineserver -k 9>&- 2>/dev/null || true
    _timeout 30 wineserver -w 9>&- 2>/dev/null || true
}

# RVPN_TIMING=1: show seconds since launch on every status line.
if [ "${RVPN_TIMING:-0}" = "1" ]; then
    _T0=$(date +%s)
    _el() { printf '%4ss' "$(( $(date +%s) - _T0 ))"; }
    say()  { echo    "[*] $(_el) $1"; }
    good() { echo -e "${GREEN}[+]${NC} $(_el) $1"; }
    warn() { echo -e "${YELLOW}[!]${NC} $(_el) $1"; }
fi

# `timeout` is GNU coreutils and perl's `exec` would bypass the wine() shell
# function CrossOver needs, so run the command in the background and kill the
# whole process tree on expiry (SIGTERM, then SIGKILL fallback so a wedged
# child can never hang wait).
_kill_tree() {
    local sig="$1" pid="$2" c
    for c in $(pgrep -P "$pid" 2>/dev/null || true); do _kill_tree "$sig" "$c"; done
    kill "-$sig" "$pid" 2>/dev/null || true
}
_timeout() {
    local s="$1" p k rc=0; shift
    "$@" & p=$!
    (
        sleep "$s"
        _kill_tree TERM "$p"
        sleep 1
        _kill_tree KILL "$p"
    ) >/dev/null 2>&1 9>&- & k=$!
    wait "$p" 2>/dev/null || rc=$?
    { _kill_tree KILL "$k"; wait "$k"; } 2>/dev/null || true
    return "$rc"
}

export WINEDEBUG=-all
RADMIN="$WINEPREFIX/drive_c/Program Files (x86)/Radmin VPN"
TAP_DEV="${RVPN_TAP_DEV:-feth26}"
TAP_PEER="${RVPN_TAP_PEER:-feth5026}"
[[ "$TAP_DEV" =~ ^feth[0-9]+$ ]] || die "invalid RVPN_TAP_DEV: $TAP_DEV (expected feth<N>)"
[[ "$TAP_PEER" =~ ^feth[0-9]+$ ]] || die "invalid RVPN_TAP_PEER: $TAP_PEER (expected feth<N>)"
[ "$TAP_DEV" != "$TAP_PEER" ] || die "RVPN_TAP_DEV and RVPN_TAP_PEER must differ"

CMD_FILE="/tmp/radmin_netsh_cmd"
LOG="$WINEPREFIX/drive_c/ProgramData/Famatech/Radmin VPN/service.log"
MAC_FILE="$WINEPREFIX/radmin_mac"
RELAY_PID=""
BRIDGE_PID=""
SVC_PID=""
SLEEP_PID=""
SUDO_KEEPALIVE_PID=""
WATCHDOG_PID=""
RESTART_REQUESTED=0
RVPN_RESTARTS="${RVPN_RESTARTS:-0}"
MAX_RESTARTS=3
# User-owned 0700 dir (not /tmp): stores lock, netsh IPC, guard FIFO, and routes state.
STATE_DIR="$HOME/Library/Caches/radmin-vpn-macos"
ROUTES_STATE="$STATE_DIR/routes.state"
NETSH_CMD_DIR="$STATE_DIR/netsh"
NETSH_LOG_FILE="$STATE_DIR/radmin_netsh_all.log"
LOCK_DIR="$STATE_DIR/launcher.lock"
LOCK_PID_FILE="$LOCK_DIR/pid"
GUARD_FIFO="$STATE_DIR/guard.fifo"
GUARD_PID_FILE="$STATE_DIR/guard.pid"
GUARD_ACTIVE="${RVPN_GUARD_ACTIVE:-0}"
SAVED_ROUTES=""   # "kind dest iface flag" lines to put back on exit

# adapter_hook.dll matches the host interface by this name; netsh_wrapper.exe
# writes atomic command files into our private 0700 dir instead of /tmp.
export RVPN_TAP_NAME="$TAP_DEV"
export RVPN_CMD_DIR="Z:$NETSH_CMD_DIR"
export RVPN_NETSH_LOG="Z:$NETSH_LOG_FILE"

INSTALLER_URL="${RADMIN_INSTALLER_URL:-$(radmin_installer_url)}"

ensure_installer() {
    [ -n "$INSTALLER" ] && [ -f "$INSTALLER" ] && return 0
    local name d
    name="$(radmin_installer_name)"
    for d in "$DIR" "$BUILD_DIR" "$DOWNLOAD_DIR"; do
        [ -f "$d/$name" ] && { INSTALLER="$d/$name"; return 0; }
    done
    if [ "$DO_UPDATE" -eq 0 ]; then
        for d in "$DIR" "$BUILD_DIR"; do
            INSTALLER=$(find "$d" -maxdepth 1 -name 'Radmin_VPN_*.exe' -print -quit 2>/dev/null || true)
            [ -n "$INSTALLER" ] && return 0
        done
    fi
    mkdir -p "$DOWNLOAD_DIR"
    INSTALLER="$DOWNLOAD_DIR/$name"
    say "Downloading Radmin VPN $RADMIN_VERSION..."
    curl -fL --retry 3 --progress-bar -o "$INSTALLER.part" "$INSTALLER_URL" \
        || { rm -f "$INSTALLER.part"; die "download failed for $INSTALLER_URL"; }
    mv -f "$INSTALLER.part" "$INSTALLER"
}
if [ "$DO_UPDATE" -eq 1 ] && [ -z "$INSTALLER_EXPLICIT" ]; then
    INSTALLER=""
fi

# ── CIDR & IP validation helpers ─────────────────────────────────────────────
_cidr_mask() {
    local raw="$1" n m=() i
    [[ "$raw" =~ ^[0-9]{1,2}$ ]] || return 1
    n=$((10#$raw))
    [ "$n" -ge 0 ] && [ "$n" -le 32 ] || return 1
    for i in 0 1 2 3; do
        if [ "$n" -ge 8 ]; then m+=(255); n=$((n - 8))
        else m+=($(( 256 - (1 << (8 - n)) ))); n=0; fi
    done
    local IFS=.; echo "${m[*]}"
}

_valid_ipv4() {
    local ip="$1" a b c d IFS=.
    [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
    read -r a b c d <<< "$ip"
    [ "$((10#$a))" -le 255 ] && [ "$((10#$b))" -le 255 ] && \
    [ "$((10#$c))" -le 255 ] && [ "$((10#$d))" -le 255 ]
}

# ── Routes ────────────────────────────────────────────────────────────────────
# macOS keeps one unscoped route per destination, so "append" as on Linux is not
# possible: we move the route to the feth and remember where it was (including
# whether it had the CLONING flag). A route that did not exist before is
# recorded with iface "-" and deleted on exit. SAVED_ROUTES is mirrored to
# $ROUTES_STATE for macos_guard.sh, which restores it as root if we die without
# being able to (no tty, no sudo ticket, or MacBook sleep).
#
# Prints "<iface> <cloning|plain>" when an exact match for <kind> <dest[/len]>
# exists, else nothing. Matches BOTH destination and mask so e.g. a /16 is
# never misidentified as a /8.
_route_exact_info() {   # _route_exact_info <-host|-net> <dest[/len]>
    local kind="$1" dest="$2" net="${2%/*}" probe="${2%/*}" want_mask=""
    if [ "$kind" = "-net" ]; then
        probe="${net%.*}.$(( ${net##*.} + 1 ))"
        if [[ "$dest" == */* ]]; then
            want_mask=$(_cidr_mask "${dest#*/}" || true)
        fi
    fi
    route -n get "$probe" 2>/dev/null | awk -v d="$net" -v k="$kind" -v wm="$want_mask" '
        /destination:/ { dst = $2 }
        /mask:/        { msk = $2 }
        /interface:/   { ifc = $2 }
        /flags:/       { if ($0 ~ /(<|,)CLONING(,|>)/) cl = 1 }
        END {
            if (dst != d || ifc == "") exit
            if (k == "-host") {
                if (msk != "" && msk != "255.255.255.255") exit
            } else if (wm != "" && msk != wm) {
                exit
            }
            print ifc, (cl ? "cloning" : "plain")
        }'
}

_route_exact_iface() {
    local info
    info=$(_route_exact_info "$1" "$2")
    printf '%s' "${info%% *}"
}

_save_routes_state() {
    mkdir -p "$STATE_DIR"
    printf '%s' "$SAVED_ROUTES" > "$ROUTES_STATE"
}

steal_route() {   # steal_route <-host|-net> <dest>
    local kind="$1" dest="$2" info orig orig_flag
    info=$(_route_exact_info "$kind" "$dest")
    orig="${info%% *}"
    orig_flag="${info#* }"
    [ "$orig" = "$TAP_DEV" ] && return 0

    local prev_saved="$SAVED_ROUTES"
    if [ -n "$orig" ]; then
        # Record before mutating so a sudden crash mid-change is undone too;
        # roll back the record if the route never actually moved.
        SAVED_ROUTES+="$kind $dest $orig ${orig_flag:-plain}"$'\n'; _save_routes_state
        sudo route -n change "$kind" "$dest" -interface "$TAP_DEV" >/dev/null 2>&1 || true
        # `route change` can report success yet leave a cloning route such as
        # 224.0.0.0/4 on its interface: check, and replace it if it stuck.
        if [ "$(_route_exact_iface "$kind" "$dest")" != "$TAP_DEV" ]; then
            sudo route -n delete "$kind" "$dest" >/dev/null 2>&1 || true
            sudo route -n add "$kind" "$dest" -interface "$TAP_DEV" >/dev/null 2>&1 || true
        fi
    else
        SAVED_ROUTES+="$kind $dest - plain"$'\n'; _save_routes_state
        sudo route -n add "$kind" "$dest" -interface "$TAP_DEV" >/dev/null 2>&1 || true
    fi

    if [ "$(_route_exact_iface "$kind" "$dest")" = "$TAP_DEV" ]; then
        return 0
    fi
    # Move failed: if the original route is untouched, don't leave a bogus entry.
    if [ "$(_route_exact_iface "$kind" "$dest")" = "$orig" ]; then
        SAVED_ROUTES="$prev_saved"
        _save_routes_state
    fi
    return 1
}

restore_routes() {   # must run before the feth is destroyed
    local kind dest iface rflag ok=1
    sudo -n true 2>/dev/null || ok=0
    if [ "$ok" -eq 1 ]; then
        while read -r kind dest iface rflag; do
            [ -n "$dest" ] || continue
            # delete + add rather than change: change can silently not apply.
            sudo -n route -n delete "$kind" "$dest" >/dev/null 2>&1 || true
            if [ "$iface" != "-" ]; then
                # If the interface disappeared (e.g. unplugged USB Ethernet),
                # skip rather than leaving routes.state stuck forever.
                if ! ifconfig "$iface" >/dev/null 2>&1; then
                    continue
                fi
                if [ "${rflag:-}" = "cloning" ]; then
                    sudo -n route -n add "$kind" "$dest" -cloning -interface "$iface" >/dev/null 2>&1 \
                        || sudo -n route -n add "$kind" "$dest" -interface "$iface" >/dev/null 2>&1 || ok=0
                else
                    sudo -n route -n add "$kind" "$dest" -interface "$iface" >/dev/null 2>&1 || ok=0
                fi
            fi
        done <<< "$SAVED_ROUTES"
    fi
    SAVED_ROUTES=""
    # Without sudo, leave the state file: macos_guard.sh restores from it.
    [ "$ok" -eq 1 ] && rm -f "$ROUTES_STATE"
    return "$(( 1 - ok ))"
}

# ── netsh relay ───────────────────────────────────────────────────────────────
# netsh.exe (src/netsh_wrapper.c) writes Linux `ip` command lines. Rather than
# feed them to a root shell, match the four shapes it can produce and send the
# validated action to macos_guard.sh over fd 9 (survives MacBook sleep even
# after sudo expires), with sudo -n ifconfig as fallback.
relay_one() {
    local cmd="$1" ip4='([0-9]{1,3}\.){3}[0-9]{1,3}'
    # Groups: 1 = address, 2 = last repeated octet of ip4, 3 = prefix length.
    if [[ "$cmd" =~ ^ip\ addr\ add\ ($ip4)/([0-9]{1,2})\  ]]; then
        # Capture all BASH_REMATCH groups before calling _valid_ipv4 (which uses =~).
        local ip="${BASH_REMATCH[1]}" prefix="${BASH_REMATCH[3]}" mask
        _valid_ipv4 "$ip" || { echo "relay: rejected invalid IPv4: $ip"; return 0; }
        mask=$(_cidr_mask "$prefix") || { echo "relay: rejected invalid CIDR: $prefix"; return 0; }
        if [ "$GUARD_ACTIVE" -eq 1 ]; then
            printf 'ADDR4 %s %s\n' "$ip" "$mask" >&9 || true
        else
            sudo -n ifconfig "$TAP_DEV" inet "$ip" netmask "$mask" up || true
        fi
    elif [[ "$cmd" =~ ^ip\ -6\ addr\ add\ ([0-9a-fA-F:]+)/128\  ]]; then
        local ip6="${BASH_REMATCH[1]}"
        if [ "$GUARD_ACTIVE" -eq 1 ]; then
            printf 'ADDR6 %s\n' "$ip6" >&9 || true
        else
            sudo -n ifconfig "$TAP_DEV" inet6 "$ip6" prefixlen 128 alias || true
        fi
    elif [[ "$cmd" =~ ^ip\ link\ set\ [a-z0-9]+\ up$ ]]; then
        if [ "$GUARD_ACTIVE" -eq 1 ]; then
            printf 'UP\n' >&9 || true
        else
            sudo -n ifconfig "$TAP_DEV" up || true
        fi
    elif [[ "$cmd" =~ ^ip\ addr\ flush\  ]]; then
        if [ "$GUARD_ACTIVE" -eq 1 ]; then
            printf 'FLUSH\n' >&9 || true
        else
            local a
            for a in $(ifconfig "$TAP_DEV" 2>/dev/null | awk '$1 == "inet" {print $2}'); do
                sudo -n ifconfig "$TAP_DEV" inet "$a" delete || true
            done
        fi
    else
        echo "relay: dropped unrecognised command: $cmd"
    fi
    return 0
}

_process_relay_file() {
    local f="$1" line p
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(printf '%s' "$line" | tr -d '\r')
        IFS=';' read -ra parts <<< "$line"
        for p in "${parts[@]}"; do
            p="${p#"${p%%[![:space:]]*}"}"
            p="${p% 2>/dev/null}"
            p="${p%"${p##*[![:space:]]}"}"
            [ -n "$p" ] && relay_one "$p" 2>&1 || true
        done
    done < "$f"
}

# ── Teardown ──────────────────────────────────────────────────────────────────
stop_tap_bridge() {   # stop any tap_bridge and wait so its exit unlink() won't race
    sudo -n pkill -x tap_bridge 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -x tap_bridge >/dev/null 2>&1 || return 0
        sleep 0.2
    done
    sudo -n pkill -9 -x tap_bridge 2>/dev/null || true
    sleep 0.1
}

destroy_feth() {   # -n: never hang on a password prompt with no tty
    sudo -n ifconfig "$TAP_DEV" destroy 2>/dev/null || true
    sudo -n ifconfig "$TAP_PEER" destroy 2>/dev/null || true
}

HAVE_SUDO=0   # cleanup only touches root state once sudo was primed

collect_debug_bundle() {
    local bund="/tmp/rvpn_debug_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$bund" 2>/dev/null || return 0
    cp /tmp/radmin_*.log "$NETSH_LOG_FILE" "$bund/" 2>/dev/null || true
    iconv -f UTF-16LE -t UTF-8 "$LOG" > "$bund/service.log.txt" 2>/dev/null || cp "$LOG" "$bund/service.log" 2>/dev/null || true
    cp "$WINEPREFIX/drive_c/radmin_crash.log" "$WINEPREFIX/drive_c/radmin_hook_debug.log" "$bund/" 2>/dev/null || true
    {
        echo "== ifconfig $TAP_DEV =="; ifconfig "$TAP_DEV" 2>&1
        echo; echo "== routes =="; netstat -rn -f inet 2>&1
    } > "$bund/net_state.txt" 2>&1 || true
    say "Debug bundle saved to: $bund"
    if [ -s "$WINEPREFIX/drive_c/radmin_crash.log" ]; then
        warn "CRASH captured — summary:"
        grep -E 'CRASH|code=0x|access-violation|  #0[0-3] ' "$WINEPREFIX/drive_c/radmin_crash.log" | tail -12 || true
    fi
}

cleanup() {
    # Best effort, every step: after the Terminal window closes the first echo
    # fails with EIO, and under set -e that silently skipped all the rest.
    set +e
    # A second launcher refused by the lock must leave the running one alone.
    [ "${OWN_LOCK:-0}" -eq 1 ] || return 0
    # A dying service during teardown must not look like a crash to restart.
    trap '' USR1
    [ -n "$WATCHDOG_PID" ] && kill "$WATCHDOG_PID" 2>/dev/null || true
    [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null || true
    echo
    say "Closing Radmin VPN..."
    if [ "${RVPN_DEBUG:-0}" = "1" ] && [ "$RESTART_REQUESTED" -eq 0 ]; then
        collect_debug_bundle
    fi
    wine_stop
    [ -n "$RELAY_PID" ] && kill "$RELAY_PID" 2>/dev/null || true
    local clean_root=1
    if [ "$HAVE_SUDO" -eq 1 ]; then
        if sudo -n true 2>/dev/null; then
            # Bridge first, so it isn't left reading a destroyed interface.
            stop_tap_bridge
            restore_routes || clean_root=0
            destroy_feth
        else
            clean_root=0
        fi
    fi
    rm -f "$CMD_FILE" "${CMD_FILE}.proc" /tmp/rvpn_b2d /tmp/rvpn_d2b \
          /tmp/rvpn_d2b_high /tmp/rvpn_d2b_low /tmp/rvpn_mac
    rm -rf "$NETSH_CMD_DIR"
    if [ "$RESTART_REQUESTED" -eq 1 ]; then
        export RVPN_RESTARTS=$((RVPN_RESTARTS + 1))
        say "Restarting Radmin VPN (attempt $RVPN_RESTARTS of $MAX_RESTARTS)..."
        # Same PID, so the keepalive keeps serving us and the guardian keeps
        # waiting on fd 9; both see the fresh session. Un-ignore USR1 first:
        # a signal ignored across exec stays ignored, and bash can't trap it
        # again — the watchdog would be dead after the first restart.
        trap - USR1
        exec "$SELF" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
    fi
    [ -n "$SUDO_KEEPALIVE_PID" ] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    # Tell macos_guard.sh we finished cleanly ONLY when root teardown succeeded;
    # otherwise closing fd 9 wakes it immediately (0 ms) to finish as root.
    if [ "$GUARD_ACTIVE" -eq 1 ]; then
        [ "$clean_root" -eq 1 ] && printf 'CLEAN_EXIT\n' >&9 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
    fi
    rm -f "$LOCK_PID_FILE"
    rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

# The watchdog signals USR1 when the bridge or the service is gone: tear
# everything down and start over (cleanup re-execs us), a few times at most.
on_crash() {
    # Only crashes in quick succession count towards the limit.
    if [ -n "${SESSION_START:-}" ] && [ $(( $(date +%s) - SESSION_START )) -gt 600 ]; then
        RVPN_RESTARTS=0
    fi
    if [ "$RVPN_RESTARTS" -ge "$MAX_RESTARTS" ]; then
        warn "VPN failed $RVPN_RESTARTS times in a row — giving up. Logs: /tmp/radmin_bridge.log, /tmp/radmin_service.log"
        exit 1
    fi
    warn "$(cat "$STATE_DIR/crash_reason" 2>/dev/null || echo 'VPN component died') — restarting the VPN"
    RESTART_REQUESTED=1
    exit 1
}
trap on_crash USR1

dump_diagnostics_macos() {
    echo ""
    warn "$1"
    echo ""
    echo "--- Processes ---"
    for _p in tap_bridge wineserver RvControlSvc.exe; do
        if pgrep -f "$_p" >/dev/null 2>&1; then
            echo "  [alive] $_p"
        else
            echo "  [dead]  $_p"
        fi
    done
    echo ""
    dump_log "driver"           /tmp/radmin_driver.log
    dump_log "bridge"           /tmp/radmin_bridge.log
    dump_log "relay"            /tmp/radmin_relay.log
    dump_log "service (wine)"   /tmp/radmin_service.log
    dump_log "service (Radmin)" "$LOG" utf16
    dump_log "hook"             "$WINEPREFIX/drive_c/radmin_hook_debug.log"
    dump_log "crash"            "$WINEPREFIX/drive_c/radmin_crash.log"
    dump_log "gui"              /tmp/radmin_gui.log
    echo "--- default route ---"
    route -n get 1.1.1.1 2>&1 | sed 's/^/  /'
    echo "--- ifconfig $TAP_DEV ---"
    ifconfig "$TAP_DEV" 2>&1 | sed 's/^/  /'
    echo "--- routes ---"
    netstat -rn -f inet 2>/dev/null | grep -E "^(default|26|224|255)" | sed 's/^/  /'
    echo ""
}

say "Radmin VPN for macOS"

# Atomic single-launcher lock (mkdir is atomic on POSIX). A watchdog restart
# re-execs with our own PID, which we let through.
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true
_acquire_lock() {
    local other
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_PID_FILE"
        return 0
    fi
    other=$(cat "$LOCK_PID_FILE" 2>/dev/null || true)
    if [ "$other" = "$$" ]; then
        return 0
    fi
    if [ -n "$other" ] && kill -0 "$other" 2>/dev/null \
       && ps -o command= -p "$other" 2>/dev/null | grep -q run_macos; then
        die "Radmin VPN is already running (launcher pid $other). Stop it first (Ctrl+C in its window)."
    fi
    # Stale lock left by a hard kill.
    rm -f "$LOCK_PID_FILE"
    rmdir "$LOCK_DIR" 2>/dev/null || true
    mkdir "$LOCK_DIR" 2>/dev/null || die "could not acquire launcher lock $LOCK_DIR"
    printf '%s\n' "$$" > "$LOCK_PID_FILE"
}
_acquire_lock
OWN_LOCK=1

WINE_MAJOR=$(wine_major || echo 0)
if ! [ "${WINE_MAJOR:-0}" -ge 11 ] 2>/dev/null; then
    die "Wine $(wine_version_str || echo '?') too old or not runnable — requires Wine >= 11.0"
fi
if [ "$USE_CROSSOVER" -eq 1 ]; then
    say "Wine: $(wine_version_str) (CrossOver, bottle $CX_BOTTLE_NAME)"
else
    say "Wine: $(wine_version_str)"
fi

# Warn early if another VPN/proxy owns the default route (utun*).
_uplink=$(route -n get 1.1.1.1 2>/dev/null | awk '/interface:/ {print $2; exit}' || true)
case "$_uplink" in
    utun*)
        warn "Default route goes through $_uplink (another VPN/proxy). Direct peer connections may fail or stay on relay — exclude 26.0.0.0/8 and *.radminte.com or disable it."
        ;;
esac

sudo -v || die "sudo is required for the feth interfaces, BPF and routes"
HAVE_SUDO=1
# The launcher's own restarts and cleanup use sudo long after the 5-minute
# ticket would expire. Guarded so watchdog restarts never spawn duplicates.
if [ -z "${RVPN_KEEPALIVE_STARTED:-}" ]; then
    ( while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null; sleep 60; done ) 9>&- &
    SUDO_KEEPALIVE_PID=$!; disown
    export RVPN_KEEPALIVE_STARTED=1
fi

# Root-side helper & crash-safe teardown that survives us (see macos_guard.sh).
# Started once per launch; fd 9 stays open across watchdog execs and gives the
# guard 0 ms EOF wake when we exit, plus lets netsh survive MacBook sleep.
if [ -z "${RVPN_GUARD_STARTED:-}" ]; then
    if [ "$USE_CROSSOVER" -eq 1 ]; then _ws="$CX_ROOT/bin/wineserver"; else _ws=$(command -v wineserver || true); fi
    rm -f "$GUARD_FIFO" "$GUARD_PID_FILE"
    mkfifo -m 600 "$GUARD_FIFO"
    if sudo -b /usr/bin/nohup /bin/bash "$DIR/macos_guard.sh" \
            "$$" "$ROUTES_STATE" "$TAP_DEV" "$TAP_PEER" \
            "$_ws" "$WINEPREFIX" "$LOCK_PID_FILE" "$GUARD_FIFO" "$GUARD_PID_FILE" \
            </dev/null >/dev/null 2>&1; then
        _gpid=""
        for _ in $(seq 1 50); do
            if [ -s "$GUARD_PID_FILE" ]; then
                _gpid=$(cat "$GUARD_PID_FILE" 2>/dev/null || true)
                [ -n "$_gpid" ] && break
            fi
            sleep 0.1
        done
        if [ -n "$_gpid" ] && ps -p "$_gpid" >/dev/null 2>&1; then
            exec 9>"$GUARD_FIFO"
            GUARD_ACTIVE=1
            export RVPN_GUARD_ACTIVE=1
        else
            rm -f "$GUARD_FIFO" "$GUARD_PID_FILE"
            warn "macos_guard.sh did not become ready — cleanup needs this terminal open"
        fi
    else
        rm -f "$GUARD_FIFO" "$GUARD_PID_FILE"
        warn "could not start macos_guard.sh — cleanup needs this terminal open"
    fi
    export RVPN_GUARD_STARTED=1
fi

# A previous run that died before cleanup (and before its guardian could act)
# leaves stolen routes behind: put them back now.
if [ -s "$ROUTES_STATE" ] && [ "$RVPN_RESTARTS" -eq 0 ]; then
    SAVED_ROUTES=$(cat "$ROUTES_STATE")$'\n'
    say "Restoring routes left by an earlier run..."
    restore_routes || true
fi

# ── 1. Quiet the prefix ───────────────────────────────────────────────────────
pkill -f "RvControlSvc\.exe|RvRvpnGui\.exe|rvpn_launcher\.exe" 2>/dev/null || true
sleep 0.3
wine_stop
scrub_ndis_driver

# ── 2. Install / update Radmin ────────────────────────────────────────────────
install_radmin() {
    ensure_installer
    [ -n "$INSTALLER" ] && [ -f "$INSTALLER" ] || die "installer not found"
    if ! verify_installer "$INSTALLER"; then
        case "$INSTALLER" in
            "$DOWNLOAD_DIR"/*)
                rm -f -- "$INSTALLER"
                die "installer failed verification; cached copy removed — re-run to download it again" ;;
            *)
                die "installer failed verification — refusing to run it" ;;
        esac
    fi
    if [ "$USE_CROSSOVER" -eq 1 ] && [ ! -f "$WINEPREFIX/cxbottle.conf" ]; then
        say "Creating CrossOver bottle $CX_BOTTLE_NAME..."
        "$CX_ROOT/bin/cxbottle" --bottle "$CX_BOTTLE_NAME" --create --template win10_64 \
            --description "Radmin VPN (radmin-vpn-linux macOS port)" 9>&- >/dev/null
    fi
    mkdir -p "$WINEPREFIX"
    wineboot --init 9>&- >/dev/null 2>&1 || true
    if [ "$USE_CROSSOVER" -eq 1 ]; then
        wine_stop
        say "Running installer..."
        wine "$INSTALLER" /VERYSILENT /NORESTART 9>&- >/dev/null 2>&1 || true
        say "Waiting for installer to finish..."
        for _ in $(seq 1 60); do
            sleep 0.5
            [ -f "$RADMIN/RvControlSvc.exe" ] && break
        done
    else
        install_from_msi
    fi
    [ -f "$RADMIN/RvControlSvc.exe" ] || die "installation failed"
    wine_stop
    scrub_ndis_driver
    import_crossover_identity
    wine reg add "HKLM\\SYSTEM\\CurrentControlSet\\Services\\RvControlSvc" /v Start /t REG_DWORD /d 4 /f 9>&- > /dev/null 2>&1 || true
    wine_stop
}

# Free Wine: skip the Inno Setup wrapper (it crashes, see INNOUNP_URL) and
# install the MSI it carries with Wine's own msiexec.
install_from_msi() {
    local tools="$DATA_DIR/tools" inst_hash msi_dir msi want msi_rc attempt cur_ver
    inst_hash=$(_sha256_of "$INSTALLER" 2>/dev/null | cut -c1-16)
    [ -n "$inst_hash" ] || inst_hash="$RADMIN_VERSION"
    msi_dir="$DATA_DIR/msi-$inst_hash"
    if [ ! -f "$tools/innounp.exe" ]; then
        mkdir -p "$tools"
        say "Downloading innounp (Inno Setup unpacker)..."
        _fetch_verified "$INNOUNP_URL" "$tools/innounp-2.zip" "$INNOUNP_SHA256" \
            || die "innounp download failed"
        unzip -o -q -j "$tools/innounp-2.zip" innounp.exe -d "$tools" || die "could not unpack innounp"
        rm -f "$tools/innounp-2.zip"
    fi
    msi=$(find "$msi_dir" -maxdepth 2 -name 'RadminVPN_*.msi' -print -quit 2>/dev/null || true)
    if [ -z "$msi" ] || [ ! -f "$msi" ]; then
        say "Extracting the Radmin MSI from the installer..."
        rm -rf "$msi_dir"
        mkdir -p "$msi_dir"
        # Wildcard extraction so custom --installer versions work too.
        _timeout 300 wine "$tools/innounp.exe" -x -y -d"Z:$msi_dir" "Z:$INSTALLER" \
            "{tmp}\\RadminVPN_*.msi" 9>&- >/dev/null 2>&1 || true
        msi=$(find "$msi_dir" -maxdepth 2 -name 'RadminVPN_*.msi' -print -quit 2>/dev/null || true)
        [ -n "$msi" ] && [ -f "$msi" ] || die "could not extract the MSI from $INSTALLER"
    fi
    want=""
    if [ -z "$INSTALLER_EXPLICIT" ] && [ "$RADMIN_VERSION" = "$RADMIN_DEFAULT_VERSION" ]; then
        want="$RADMIN_MSI_SHA256_PINNED"
    fi
    if [ -n "$want" ] && [ "$(_sha256_of "$msi")" != "$want" ]; then
        rm -rf "$msi_dir"
        die "the extracted MSI does not match the pinned sha256 — refusing to install it"
    fi
    cp -f "$msi" "$WINEPREFIX/drive_c/radmin_setup.msi"
    # msiexec under a fresh prefix can stop half-way on its first run (RPC
    # service start-up); allow one retry, verifying both exit code and version
    # so --update never falsely claims success when old files already exist.
    local installed_ok=0
    for attempt in 1 2; do
        say "Installing Radmin VPN from the MSI (attempt $attempt)..."
        msi_rc=0
        _timeout 600 wine msiexec /i 'C:\radmin_setup.msi' /qn '/l*v' 'C:\radmin_msi.log' \
            9>&- >/dev/null 2>&1 || msi_rc=$?
        wine_stop
        if [ -f "$RADMIN/RvControlSvc.exe" ] && [ -f "$RADMIN/RvRvpnGui.exe" ]; then
            if [ "$DO_UPDATE" -eq 1 ] && [ -z "$INSTALLER_EXPLICIT" ]; then
                cur_ver="$(radmin_installed_version)"
                if [ "$cur_ver" = "$RADMIN_VERSION" ] || [ "$msi_rc" -eq 0 ]; then
                    installed_ok=1
                    break
                fi
            elif [ "$msi_rc" -eq 0 ] || [ "$attempt" -eq 2 ]; then
                installed_ok=1
                break
            fi
        fi
    done
    rm -f "$WINEPREFIX/drive_c/radmin_setup.msi"
    if [ "$installed_ok" -eq 1 ]; then
        rm -f "$WINEPREFIX/drive_c/radmin_msi.log"
    else
        die "MSI installation failed (exit code $msi_rc — see $WINEPREFIX/drive_c/radmin_msi.log)"
    fi
}

# Moving from a CrossOver install: carry the Radmin identity (RID, its server
# password, name, joined networks, GUI state) over from the bottle, so friends
# keep seeing the same peer. Registry sections are copied as-is between the two
# Wine prefixes, offline (the wineserver must be down so it doesn't overwrite).
import_crossover_identity() {
    if [ "$USE_CROSSOVER" -eq 1 ]; then
        [ "$FORCE_IMPORT_ID" -eq 1 ] && warn "--import-crossover-id ignored: already running under CrossOver"
        return 0
    fi
    [ -f "$CX_BOTTLE_DIR/system.reg" ] || return 0
    if ! grep -aq '^"RID"=' "$CX_BOTTLE_DIR/system.reg"; then
        [ "$FORCE_IMPORT_ID" -eq 1 ] && die "--import-crossover-id: no Radmin RID found in $CX_BOTTLE_DIR/system.reg"
        return 0
    fi
    if [ "$FORCE_IMPORT_ID" -eq 0 ] && grep -aq '^"RID"=' "$WINEPREFIX/system.reg" 2>/dev/null; then
        return 0   # already has an identity of its own
    fi
    # -w: -k only asks the server to quit, and it saves the registry on its
    # way out — on top of whatever we write here if we don't wait.
    wine_stop
    local f
    # The adapter MAC lives next to the registry; keep it with the identity.
    [ -f "$CX_BOTTLE_DIR/radmin_mac" ] && cp -f "$CX_BOTTLE_DIR/radmin_mac" "$WINEPREFIX/radmin_mac"
    # Match Famatech sections case-insensitively (both [Software\\...\\Famatech]
    # and all subkeys), regardless of Wine's casing of Software/Wow6432Node.
    export RVPN_SECT_RE='^\[software\\\\(wow6432node\\\\)?famatech(\\\\|\])'
    for f in system.reg user.reg; do
        [ -f "$CX_BOTTLE_DIR/$f" ] && [ -f "$WINEPREFIX/$f" ] || continue
        awk '/^\[/ { skip = (tolower($0) ~ ENVIRON["RVPN_SECT_RE"]) } !skip' "$WINEPREFIX/$f" > "$WINEPREFIX/$f.rvpn"
        { echo; awk '/^\[/ { keep = (tolower($0) ~ ENVIRON["RVPN_SECT_RE"]) } keep' "$CX_BOTTLE_DIR/$f"; } \
            >> "$WINEPREFIX/$f.rvpn"
        mv "$WINEPREFIX/$f.rvpn" "$WINEPREFIX/$f"
    done
    good "Imported your Radmin ID and networks from the CrossOver bottle $CX_BOTTLE_NAME"
}

INSTALLED_VERSION="$(radmin_installed_version)"
if [ ! -f "$RADMIN/RvControlSvc.exe" ]; then
    say "Installing Radmin VPN $RADMIN_VERSION (first run — this takes a moment)..."
    install_radmin
    INSTALLED_VERSION="$(radmin_installed_version)"
    good "Radmin VPN ${INSTALLED_VERSION:-$RADMIN_VERSION} installed"
elif [ "$DO_UPDATE" -eq 1 ]; then
    if [ -z "$INSTALLER_EXPLICIT" ] && [ -n "$INSTALLED_VERSION" ] && ! version_gt "$RADMIN_VERSION" "$INSTALLED_VERSION"; then
        good "Radmin VPN $INSTALLED_VERSION is already current — nothing to update"
    else
        say "Updating Radmin VPN ${INSTALLED_VERSION:-?} → $RADMIN_VERSION (prefix and RID are kept)..."
        install_radmin
        INSTALLED_VERSION="$(radmin_installed_version)"
        good "Radmin VPN updated to ${INSTALLED_VERSION:-$RADMIN_VERSION}"
    fi
elif [ -n "$INSTALLED_VERSION" ] && version_gt "$RADMIN_VERSION" "$INSTALLED_VERSION"; then
    warn "Radmin VPN $INSTALLED_VERSION installed, $RADMIN_VERSION validated — run './run_macos.sh --update'"
fi
# Once per launch: a watchdog restart must not redo it.
if [ "$FORCE_IMPORT_ID" -eq 1 ] && [ "$RVPN_RESTARTS" -eq 0 ]; then
    if [ "$USE_CROSSOVER" -eq 0 ] && [ ! -f "$CX_BOTTLE_DIR/system.reg" ]; then
        die "--import-crossover-id: no CrossOver bottle at $CX_BOTTLE_DIR"
    fi
    import_crossover_identity
fi

install_components

# ── 3. Adapter MAC ────────────────────────────────────────────────────────────
ADAPTER_MAC=""
if [ -f "$MAC_FILE" ]; then
    ADAPTER_MAC=$(tr -d ' \t\r\n' < "$MAC_FILE")
fi
if ! [[ "$ADAPTER_MAC" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]]; then
    ADAPTER_MAC=$(printf '02:%02x:%02x:%02x:%02x:%02x' \
        $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)))
    printf '%s\n' "$ADAPTER_MAC" > "$MAC_FILE"
    good "Generated adapter MAC: $ADAPTER_MAC"
fi
# Atomic write without following any planted /tmp/rvpn_mac symlink.
_mac_tmp=$(mktemp /tmp/rvpn_mac.XXXXXX)
chmod 600 "$_mac_tmp"
printf '%b' "$(echo "$ADAPTER_MAC" | sed 's/://g; s/../\\x&/g')" > "$_mac_tmp"
mv -f "$_mac_tmp" /tmp/rvpn_mac

# ── 4. feth pair ──────────────────────────────────────────────────────────────
say "Creating feth pair $TAP_DEV ⇄ $TAP_PEER..."
destroy_feth
sudo ifconfig "$TAP_PEER" create     || die "cannot create $TAP_PEER"
sudo ifconfig "$TAP_DEV" create      || die "cannot create $TAP_DEV"
sudo ifconfig "$TAP_DEV" lladdr "$ADAPTER_MAC"
sudo ifconfig "$TAP_DEV" peer "$TAP_PEER" || die "cannot peer $TAP_DEV with $TAP_PEER"
# Disable IPv6 on the bridge-only peer so XNU/mDNSResponder won't emit NDP/RS on it.
sudo ifconfig "$TAP_PEER" inet6 ifdisabled 2>/dev/null || true
sudo ifconfig "$TAP_PEER" mtu 1500 up
sudo ifconfig "$TAP_DEV" mtu 1500 up
good "$TAP_DEV up (MAC=$ADAPTER_MAC)"

# ── 5. Bridge ─────────────────────────────────────────────────────────────────
say "Starting tap_bridge..."
stop_tap_bridge
rm -f /tmp/rvpn_b2d /tmp/rvpn_d2b /tmp/rvpn_d2b_high /tmp/rvpn_d2b_low /tmp/radmin_bridge.log
sudo "$BUILD_DIR/tap_bridge" "$TAP_DEV" "$TAP_PEER" 9>&- > /tmp/radmin_bridge.log 2>&1 &
BRIDGE_PID=$!
for _ in $(seq 1 20); do
    [ -p /tmp/rvpn_b2d ] && [ -p /tmp/rvpn_d2b_low ] && break
    sleep 0.1
done
if [ ! -p /tmp/rvpn_b2d ] || [ ! -p /tmp/rvpn_d2b_low ]; then
    cat /tmp/radmin_bridge.log >&2
    die "tap_bridge failed to create FIFOs"
fi
good "tap_bridge running (pid=$BRIDGE_PID)"

# ── 6. Registry ───────────────────────────────────────────────────────────────
say "Detecting adapter GUID..."
TAP_GUID=$(_timeout 20 wine wmic path Win32_NetworkAdapter get Name,GUID 9>&- 2>/dev/null \
    | tr -d '\r' | awk -v dev="$TAP_DEV" '$NF == dev && $1 ~ /^\{[0-9A-Fa-f-]{36}\}$/ { print $1; exit }' || true)
if [ -z "$TAP_GUID" ]; then
    h=$(printf '%s\n' "$ADAPTER_MAC" | sed 's/://g' | md5 -q)
    TAP_GUID="{${h:0:8}-${h:8:4}-4${h:12:3}-${h:16:4}-${h:20:12}}"
fi
good "Adapter GUID: $TAP_GUID"

say "Configuring registry..."
{
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}\0099" /v NetCfgInstanceId /t REG_SZ /d "$TAP_GUID" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}\0099" /v MatchingDeviceId /t REG_SZ /d "${TAP_GUID}\\RvNetMP60" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Network\{4d36e972-e325-11ce-bfc1-08002be10318}\\${TAP_GUID}\Connection" /v Name /t REG_SZ /d "Radmin VPN" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Network\{4d36e972-e325-11ce-bfc1-08002be10318}\\${TAP_GUID}\Connection" /v PnpInstanceID /t REG_SZ /d "ROOT\NET\0099" /f
wine reg add "HKLM\Software\Wow6432Node\Famatech\RadminVPN\1.0\Firewall" /v AdapterId /t REG_SZ /d "$TAP_GUID" /f
wine reg add "HKLM\SOFTWARE\Famatech\RadminVPN\1.0\Registration" /f
wine reg add "HKCU\Software\Wine\DllOverrides" /v winemenubuilder.exe /t REG_SZ /d "" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v DisplayName /t REG_SZ /d "Radmin VPN TAP Bridge" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v ImagePath /t REG_EXPAND_SZ /d "C:\windows\system32\drivers\rvpnnetmp.sys" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v Start /t REG_DWORD /d 2 /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v Type /t REG_DWORD /d 1 /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v Group /t REG_SZ /d "NDIS" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v ErrorControl /t REG_DWORD /d 0 /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\RvControlSvc" /v Start /t REG_DWORD /d 4 /f || true
} 9>&- > /dev/null 2>&1
rm -f /tmp/radmin_driver.log

# ── GUI rendering ─────────────────────────────────────────────────────────────
# Radmin's Qt GUI asks for "MS Shell Dlg 2", i.e. Tahoma. Wine resolves that to
# its own stand-in tahoma.ttf (revision 0.001, ~1000 glyphs, odd shapes). macOS
# ships Microsoft's real Tahoma 5.x; a copy in the prefix's Fonts dir wins
# because Wine keeps the higher-revision face when two share a name.
for _f in "Tahoma.ttf:tahoma.ttf" "Tahoma Bold.ttf:tahomabd.ttf"; do
    _src="/System/Library/Fonts/Supplemental/${_f%%:*}"
    [ -f "$_src" ] && cp -f "$_src" "$WINEPREFIX/drive_c/windows/Fonts/${_f##*:}" 2>/dev/null || true
done
# Retina: let the Mac driver expose real pixels and tell Windows apps the
# screen is 192 DPI; Qt then scales itself by 2 (QT_AUTO_SCREEN_SCALE_FACTOR
# in start_gui) instead of macOS blowing up a 1x bitmap.
if [ "$RETINA" -eq 1 ]; then _retina=y; _dpi=192; else _retina=n; _dpi=96; fi
{
wine reg add "HKCU\\Software\\Wine\\Mac Driver" /v RetinaMode /t REG_SZ /d "$_retina" /f
wine reg add "HKCU\\Control Panel\\Desktop" /v LogPixels /t REG_DWORD /d "$_dpi" /f
wine reg add "HKLM\\System\\CurrentControlSet\\Hardware Profiles\\Current\\Software\\Fonts" /v LogPixels /t REG_DWORD /d "$_dpi" /f
} 9>&- > /dev/null 2>&1

wine_stop
boot_wineserver
good "Registry configured"

# ── 7. netsh relay ────────────────────────────────────────────────────────────
rm -rf "$NETSH_CMD_DIR"
mkdir -p "$NETSH_CMD_DIR"
chmod 700 "$NETSH_CMD_DIR"
rm -f "$CMD_FILE" "${CMD_FILE}.proc" /tmp/radmin_relay.log "$NETSH_LOG_FILE"
(
    # Never let a single failed ifconfig kill the relay loop.
    set +e
    while kill -0 $$ 2>/dev/null; do   # never outlive the launcher
        for f in "$NETSH_CMD_DIR"/cmd.*; do
            [ -f "$f" ] || continue
            _process_relay_file "$f" >> /tmp/radmin_relay.log 2>&1
            rm -f "$f"
        done
        # Legacy fallback if anything still wrote directly to /tmp/radmin_netsh_cmd.
        if [ -f "$CMD_FILE" ] && [ ! -L "$CMD_FILE" ]; then
            if mv "$CMD_FILE" "${CMD_FILE}.proc" 2>/dev/null; then
                _process_relay_file "${CMD_FILE}.proc" >> /tmp/radmin_relay.log 2>&1
                rm -f "${CMD_FILE}.proc"
            fi
        fi
        sleep 0.1
    done
) &
RELAY_PID=$!; disown

# ── 8. Service ────────────────────────────────────────────────────────────────
rm -f "$LOG" "$WINEPREFIX/drive_c/radmin_driver.log" \
      "$WINEPREFIX/drive_c/radmin_hook_debug.log" \
      "$WINEPREFIX/drive_c/radmin_crash.log" \
      /tmp/radmin_service.log
export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}netsh.exe=n"

say "Starting Radmin VPN service..."
_svc_winedebug="${RVPN_SVC_WINEDEBUG:--all}"
[ "${RVPN_DEBUG:-0}" = "1" ] && [ -z "${RVPN_SVC_WINEDEBUG:-}" ] && _svc_winedebug="+seh,+tid,+pid"
(
    cd "$RADMIN" || exit 1
    export WINEDEBUG="$_svc_winedebug" WINE_LARGE_ADDRESS_AWARE=1
    # exec bypasses shell functions, so name CrossOver's wrapper explicitly.
    # Absolute paths: CrossOver's wrapper does not resolve a bare exe name
    # against the current directory.
    if [ "$USE_CROSSOVER" -eq 1 ]; then
        exec "$CX_ROOT/bin/wine" "$RADMIN/rvpn_launcher.exe" /run
    fi
    exec wine "$RADMIN/rvpn_launcher.exe" /run
) 9>&- > /tmp/radmin_service.log 2>&1 &
SVC_PID=$!

say "Waiting for service to become ready..."
SERVICE_START=$(date +%s)
vpn_ip=""
for _ in $(seq 1 120); do
    sleep 0.5
    if [ -f "$LOG" ]; then
        log_txt=$(iconv -f UTF-16LE -t UTF-8 "$LOG" 2>/dev/null || true)
        if printf '%s' "$log_txt" | grep -qE 'Service version: *1\.4'; then
            die "Radmin VPN 1.4 is not supported — run './run_macos.sh --update'"
        fi
        # Pure BSD awk: zero python3 / Xcode CLT dependency.
        vpn_ip=$(printf '%s\n' "$log_txt" | awk '
            /adapter ready/ { ready = 1 }
            /Registered as/ || (/IP:/ && !/0\.0\.0\.0/) {
                if (match($0, /26\.[0-9]+\.[0-9]+\.[0-9]+/))
                    ip = substr($0, RSTART, RLENGTH)
            }
            END { if (ready && ip != "") print ip }
        ')
        [ -n "$vpn_ip" ] && break
    fi
    # rvpn_launcher.exe stays alive for the lifetime of RvControlSvc.exe, so
    # checking SVC_PID directly avoids false positives from unrelated processes.
    if ! kill -0 "$SVC_PID" 2>/dev/null; then
        dump_diagnostics_macos "Service started then died (waited $(( $(date +%s) - SERVICE_START ))s)"
        die "service exited"
    fi
done

if [ -z "$vpn_ip" ]; then
    dump_diagnostics_macos "Service alive but never became ready (timed out after $(( $(date +%s) - SERVICE_START ))s)"
    die "Service never reported ready — see diagnostics above."
fi
good "Adapter ready — VPN IP: $vpn_ip"

# ── 9. Address and routes ─────────────────────────────────────────────────────
if [ "$GUARD_ACTIVE" -eq 1 ]; then
    printf 'ADDR4 %s 255.0.0.0\n' "$vpn_ip" >&9 || true
else
    sudo ifconfig "$TAP_DEV" inet "$vpn_ip" netmask 255.0.0.0 up 2>/dev/null || true
fi
# Wait briefly for guard's ifconfig to take effect before checking routes.
for _ in 1 2 3 4 5 6 7 8 9 10; do
    ifconfig "$TAP_DEV" 2>/dev/null | grep -q "inet $vpn_ip " && break
    sleep 0.05
done
steal_route -net 26.0.0.0/8 || warn "could not route 26.0.0.0/8 to $TAP_DEV"
good "Route: 26.0.0.0/8 → $TAP_DEV"
# Minecraft Java "Open to LAN" group, as on Linux (issue #17).
steal_route -host 224.0.2.60 || true
if [ "$NO_BCAST_ROUTES" = "0" ]; then
    # LAN-game discovery. Moves these off your Wi-Fi until exit; Bonjour and
    # AirDrop pick their interface explicitly and are not affected.
    steal_route -host 255.255.255.255 && good "Route: broadcast → $TAP_DEV" \
        || warn "could not move the broadcast route to $TAP_DEV"
    steal_route -net 224.0.0.0/4 && good "Route: multicast → $TAP_DEV (--no-broadcast-routes to skip both)" \
        || warn "could not move the multicast route to $TAP_DEV"
fi

# Optional chat-window font patch (opt-in via --fix-chat, mirrors run.sh).
if [ "$FIX_CHAT" -eq 1 ]; then
    if [ -f "$DIR/patch_qwindows_font.py" ] && [ -f "$RADMIN/platforms/qwindows.dll" ]; then
        if python3 -c '' 2>/dev/null; then
            python3 "$DIR/patch_qwindows_font.py" "$RADMIN/platforms/qwindows.dll" >/dev/null 2>&1 \
                && good "chat fix applied (qwindows.dll patched)" \
                || warn "qwindows.dll patch failed — chat may crash"
        else
            warn "--fix-chat requires python3 (xcode-select --install)"
        fi
    fi
fi

# ── Watchdog ──────────────────────────────────────────────────────────────────
# If the bridge, service, or netsh relay dies, Radmin can keep showing peers
# online while nothing passes. Notice it and have on_crash restart the VPN.
SESSION_START=$(date +%s)
rm -f "$STATE_DIR/crash_reason"
(
    set +e
    while kill -0 $$ 2>/dev/null; do
        sleep 3
        reason=""
        pgrep -x tap_bridge >/dev/null 2>&1 || reason="tap_bridge stopped (see /tmp/radmin_bridge.log)"
        kill -0 "$SVC_PID" 2>/dev/null || reason="Radmin service stopped (see /tmp/radmin_service.log)"
        [ -n "$RELAY_PID" ] && { kill -0 "$RELAY_PID" 2>/dev/null || reason="netsh relay stopped (see /tmp/radmin_relay.log)"; }
        if [ -n "$reason" ]; then
            echo "$reason" > "$STATE_DIR/crash_reason"
            kill -USR1 $$ 2>/dev/null
            break
        fi
    done
) 9>&- &
WATCHDOG_PID=$!; disown

# ── 10. GUI ───────────────────────────────────────────────────────────────────
GUI_PID=""
rm -f /tmp/radmin_gui.log
start_gui() {
    # Qt Quick's default distance-field text turns blurry under Wine; native
    # glyph rasterisation keeps it crisp. Wine passes these to the Qt process.
    (
        cd "$RADMIN" || exit 1
        export QML_DISABLE_DISTANCEFIELD=1
        [ "$RETINA" -eq 1 ] && export QT_AUTO_SCREEN_SCALE_FACTOR=1
        WINEDEBUG="${RVPN_GUI_WINEDEBUG:--all}" wine "$RADMIN/RvRvpnGui.exe"
    ) 9>&- > /tmp/radmin_gui.log 2>&1 &
    GUI_PID=$!
}
if [ "$NO_UI" -eq 0 ]; then
    say "Starting GUI..."
    start_gui
else
    say "--no-ui: GUI not launched (service runs headless)"
fi

good "Radmin VPN running — close the GUI or press Ctrl+C to stop."

GUI_RESTARTED=0
while [ -n "$GUI_PID" ]; do
    _gui_rc=0
    wait "$GUI_PID" || _gui_rc=$?
    [ "$_gui_rc" -eq 0 ] && break
    if [ "$GUI_RESTARTED" -eq 0 ]; then
        warn "GUI exited abnormally (code $_gui_rc) — VPN stays up, restarting the GUI once"
        GUI_RESTARTED=1
        start_gui
    else
        warn "GUI crashed again (code $_gui_rc) — continuing headless, VPN still up. Ctrl+C to stop."
        GUI_PID=""
    fi
done
if [ -z "$GUI_PID" ]; then
    # Headless: idle until Ctrl+C or the watchdog. `wait` on a short-lived
    # sleep keeps us interruptible by its USR1.
    while true; do
        sleep 60 9>&- &
        SLEEP_PID=$!
        wait "$SLEEP_PID" || true
        SLEEP_PID=""
    done
fi
