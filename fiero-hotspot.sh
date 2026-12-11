#!/bin/bash
#
# Fiero Hotspot - Automated Wi-Fi repeater daemon for Linux
# Copyright (C) 2026 Fiero
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.

set -u
shopt -s nullglob

# Static PATH: root must never resolve binaries from caller-controlled dirs
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

VERSION="2.4.3"

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ -f "$SCRIPT_DIR/lib/common.sh" ]; then
    COMMON_LIB="$SCRIPT_DIR/lib/common.sh"
elif [ -f "/usr/local/lib/fiero-hotspot/common.sh" ]; then
    COMMON_LIB="/usr/local/lib/fiero-hotspot/common.sh"
else
    echo "[ERR] Shared library lib/common.sh not found." >&2
    exit 1
fi
_common_mode=$(stat -c '%a' "$COMMON_LIB" 2>/dev/null || true)
if [[ ! "$_common_mode" =~ ^[0-7]*[0145][0145]$ ]]; then
    echo "[ERR] Shared library $COMMON_LIB has unsafe permissions (${_common_mode:-unknown})." >&2
    exit 1
fi
if [ "$COMMON_LIB" = "/usr/local/lib/fiero-hotspot/common.sh" ] &&
    [ "$(stat -c '%U' "$COMMON_LIB" 2>/dev/null || true)" != "root" ]; then
    echo "[ERR] Installed library $COMMON_LIB must be owned by root." >&2
    exit 1
fi
# shellcheck source=lib/common.sh
source "$COMMON_LIB"

CONFIG_FILE="/etc/fiero-hotspot.conf"
LOCK_FILE="/run/fiero-hotspot.lock"
CTRL_LOCK_FILE="/run/fiero-hotspot.ctrl.lock"
CTRL_LOCK_HELD=0
STATE_FINALIZED=0

# Per-instance state. Created by systemd (RuntimeDirectory=) or by us when
# running in the foreground. The directory is world-readable (0755) so the
# unprivileged event watcher (fiero-prompt.sh) can read state/events; secrets
# (the create_ap passphrase) are protected by their own 0600 file modes.
RUN_DIR="/run/fiero-hotspot"
PID_FILE="$RUN_DIR/create_ap.pid"
CONFDIR_FILE="$RUN_DIR/confdir"
IFACE_FILE="$RUN_DIR/ap_iface"
STOP_FLAG="$RUN_DIR/stopping"
AP_CONF="$RUN_DIR/create_ap.conf"
STATE_FILE="$RUN_DIR/state"
EVENTS_FILE="$RUN_DIR/events"
SNAP_DIR="$RUN_DIR/snapshot"
SNAP_IPFORWARD="$SNAP_DIR/ip_forward"
SNAP_IFACE_FWD="$SNAP_DIR/iface_forwarding"
SNAP_IPTABLES="$SNAP_DIR/iptables.rules"
SNAP_NM="$SNAP_DIR/nm.conf"
SNAP_NM_ABSENT="$SNAP_DIR/nm.absent"

UPSTREAM_GRACE="${UPSTREAM_GRACE:-5}"
UPSTREAM_RETRIES="${UPSTREAM_RETRIES:-2}"
UPSTREAM_BACKOFF="${UPSTREAM_BACKOFF:-2}"
UPSTREAM_SCAN_WAIT="${UPSTREAM_SCAN_WAIT:-6}"
DRIFT_MAX_RETRIES="${DRIFT_MAX_RETRIES:-5}"
DRIFT_WINDOW="${DRIFT_WINDOW:-120}"
EVENTS_MAX_LINES="${EVENTS_MAX_LINES:-500}"
DEVICE_CONFIRM="${DEVICE_CONFIRM:-5}"
AP_STOP_TIMEOUT="${AP_STOP_TIMEOUT:-15}"
[[ "$UPSTREAM_GRACE" =~ ^[0-9]+$ ]] || UPSTREAM_GRACE=5
[[ "$UPSTREAM_RETRIES" =~ ^[0-9]+$ ]] || UPSTREAM_RETRIES=2
[[ "$UPSTREAM_BACKOFF" =~ ^[0-9]+$ ]] || UPSTREAM_BACKOFF=2
[[ "$UPSTREAM_SCAN_WAIT" =~ ^[0-9]+$ ]] || UPSTREAM_SCAN_WAIT=6
[[ "$DRIFT_MAX_RETRIES" =~ ^[0-9]+$ ]] || DRIFT_MAX_RETRIES=5
[[ "$DRIFT_WINDOW" =~ ^[0-9]+$ ]] || DRIFT_WINDOW=120
[[ "$EVENTS_MAX_LINES" =~ ^[0-9]+$ ]] || EVENTS_MAX_LINES=500
[[ "$DEVICE_CONFIRM" =~ ^[1-9][0-9]*$ ]] || DEVICE_CONFIRM=5
[[ "$AP_STOP_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || AP_STOP_TIMEOUT=15
STEADY_POLL=2
UPSTREAM_POLL=1
UPSTREAM_RECHECK=1
AP_START_TIMEOUT=8
CONFDIR_TICKS=30
EXIT_CRASH=1
EXIT_UPSTREAM=75

acquire_ctrl_lock() {
    [ "${CTRL_LOCK_HELD:-0}" -eq 1 ] && return 0
    exec 7>"$CTRL_LOCK_FILE"
    flock -w 30 7 || log "WARN" "Timed out waiting for control lock; proceeding."
    CTRL_LOCK_HELD=1
}

release_ctrl_lock() {
    [ "${CTRL_LOCK_HELD:-0}" -eq 1 ] || return 0
    flock -u 7 2>/dev/null || true
    exec 7>&- || true
    CTRL_LOCK_HELD=0
}

prune_events() {
    [ -f "$EVENTS_FILE" ] || return 0
    local line_count tmp
    line_count=$(wc -l <"$EVENTS_FILE" 2>/dev/null || echo 0)
    if [ "$line_count" -gt "$EVENTS_MAX_LINES" ]; then
        tmp="$RUN_DIR/.events.tmp.$$"
        if tail -n 50 "$EVENTS_FILE" >"$tmp" 2>/dev/null && chmod 644 "$tmp" 2>/dev/null; then
            mv -f "$tmp" "$EVENTS_FILE" 2>/dev/null || rm -f "$tmp"
        else
            rm -f "$tmp"
        fi
    fi
}

# State/event IPC: the root daemon never touches the desktop. It publishes an
# atomic state snapshot ($STATE_FILE) and an append-only event stream
# ($EVENTS_FILE, STATE|MSG|CHANNEL|TS) that the unprivileged watcher in
# fiero-prompt.sh reads via inotify (tail -F).
# ponytail: a "|" or newline in MSG would shift trailing fields, so both are
# flattened; upgrade to length-prefixed records if messages ever need pipes.
set_state() {
    local state="$1" msg="${2:-}" ts tmp
    IFS=' .' read -r ts _ </proc/uptime 2>/dev/null || ts=0
    msg=$(printf '%s' "$msg" | tr '\n|' '  ')
    mkdir -p "$RUN_DIR" 2>/dev/null || true
    chmod 755 "$RUN_DIR" 2>/dev/null || true

    case "$state" in
    ERROR | DISCONNECTED | CHANNEL_UNSUPPORTED | STOPPED) STATE_FINALIZED=1 ;;
    *) STATE_FINALIZED=0 ;;
    esac

    # 1. Atomic state snapshot for CLI / inspection
    tmp="$RUN_DIR/.state.tmp.$$"
    if {
        printf 'STATE="%s"\nMSG="%s"\nCHANNEL="%s"\nTIMESTAMP="%s"\n' \
            "$state" "$msg" "${CHANNEL:-}" "$ts"
    } >"$tmp" 2>/dev/null && chmod 644 "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$STATE_FILE" 2>/dev/null || rm -f "$tmp"
    else
        rm -f "$tmp"
        log "ERR" "Failed to write state snapshot to $tmp."
    fi

    # 2. Append to the event stream (tail -F watchers wake on write)
    printf '%s|%s|%s|%s\n' "$state" "$msg" "${CHANNEL:-}" "$ts" >>"$EVENTS_FILE" 2>/dev/null || true
    chmod 644 "$EVENTS_FILE" 2>/dev/null || true
}

# --- Configuration ---
# Only commands that touch the hotspot load the config; help and version work
# for any user, even before create_ap is installed.
load_config() {
    local cmd perm_info perm_rc
    for cmd in iw pgrep create_ap flock ip systemctl stat sed awk; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log "ERR" "Required command not found: $cmd. Run install.sh first."
            exit 1
        fi
    done

    perm_info=$(validate_config_permissions "$CONFIG_FILE") && perm_rc=0 || perm_rc=$?
    if [ "$perm_rc" -eq 2 ]; then
        log "ERR" "Config file not found at $CONFIG_FILE. Run install.sh first."
        exit 1
    elif [ "$perm_rc" -ne 0 ]; then
        log "ERR" "Config file $CONFIG_FILE has unsafe permissions (${perm_info%|*}, owner=${perm_info#*|}). Expected 600 or 640 root:*. Refusing to source."
        exit 1
    fi
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"

    if [ -z "${SSID:-}" ] || [ -z "${PASSWORD:-}" ] || [ -z "${INTERFACE:-}" ]; then
        log "ERR" "Config file is missing required values (SSID, PASSWORD, INTERFACE)."
        exit 1
    fi

    # --- v0.3 Backward Compatibility Check ---
    if [ -z "${SUPPORTED_CHANNELS:-}" ]; then
        log "WARN" "SUPPORTED_CHANNELS not found in config. Was install.sh v0.3 run? Using safe defaults."
        SUPPORTED_CHANNELS="1,2,3,4,5,6,7,8,9,10,11,36,40,44,48"
    fi
}

# --- create_ap Instance Tracking ---
# Fiero only ever touches the create_ap process it started (recorded in
# $PID_FILE). Other hotspots on the system - the linux-wifi-hotspot GUI,
# another create_ap - are left alone.
CREATE_AP_PID=""

ensure_run_dir() {
    install -d -m 0755 "$RUN_DIR"
}

read_state() {
    local line=""
    [ -f "$1" ] || return 1
    IFS= read -r line <"$1" 2>/dev/null || [ -n "$line" ] || return 1
    printf '%s\n' "$line"
}

is_create_ap_pid() {
    [[ "${1:-}" =~ ^[0-9]+$ ]] || return 1
    [ -d "/proc/$1" ] || return 1
    [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != "Z" ] || return 1
    tr '\0' ' ' <"/proc/$1/cmdline" 2>/dev/null | grep -qE '(^|/)create_ap( |$)'
}

current_pid() {
    local pid="${CREATE_AP_PID:-}"
    [ -n "$pid" ] || pid=$(read_state "$PID_FILE")
    is_create_ap_pid "$pid" && printf '%s' "$pid"
}

# create_ap writes its own PID to <confdir>/pid, and the AP interface it
# actually uses (ap0, or the physical card with --no-virt) to
# <confdir>/wifi_iface.
find_confdir() {
    local d pid=""
    for d in /tmp/create_ap.*.conf.*; do
        [ -f "$d/pid" ] || continue
        pid=""
        IFS= read -r pid <"$d/pid" 2>/dev/null || [ -n "$pid" ] || continue
        if [ "$pid" = "$1" ]; then
            printf '%s' "$d"
            return 0
        fi
    done
    return 1
}

is_confdir_path() {
    [[ "${1:-}" =~ ^/tmp/create_ap\.[A-Za-z0-9_.-]+\.conf\.[A-Za-z0-9]+$ ]]
}

# A confdir is ours to delete when it is already gone, or when no live
# create_ap owns it. If a newer instance has taken the path over, its pid file
# names a live create_ap and we refuse. A record left over from an earlier
# generation therefore cannot redirect the rm -rf at a new instance.
confdir_is_removable() {
    local owner=""
    is_confdir_path "${1:-}" || return 1
    [ -d "$1" ] || return 0
    IFS= read -r owner <"$1/pid" 2>/dev/null || [ -n "$owner" ] || return 1
    is_create_ap_pid "$owner" && return 1
    return 0
}

# --- Pre-launch state snapshot ---
# Capture the network and NetworkManager baseline create_ap is about to
# mutate, so a forced or crashed teardown can be rolled back exactly.
# Best effort by design: a tool we cannot run must not stop the hotspot, it
# only means that part of the baseline cannot be rolled back later.
snapshot_system_state() {
    ensure_run_dir
    # Once per daemon run. On channel drift launch_create_ap runs again while
    # the machine is already modified; re-snapshotting would capture the dirty
    # state as the new baseline, so an existing snapshot is kept.
    [ -d "$SNAP_DIR" ] && return 0
    install -d -m 0700 "$SNAP_DIR" 2>/dev/null || return 0
    (
        umask 077
        cat /proc/sys/net/ipv4/ip_forward >"$SNAP_IPFORWARD" 2>/dev/null
        cat "/proc/sys/net/ipv4/conf/$INTERFACE/forwarding" >"$SNAP_IFACE_FWD" 2>/dev/null
        if command -v iptables-save >/dev/null 2>&1; then
            iptables-save >"$SNAP_IPTABLES" 2>/dev/null || rm -f "$SNAP_IPTABLES"
        fi
        if [ -f /etc/NetworkManager/NetworkManager.conf ]; then
            cp -p /etc/NetworkManager/NetworkManager.conf "$SNAP_NM" 2>/dev/null ||
                rm -f "$SNAP_NM"
        else
            : >"$SNAP_NM_ABSENT"
        fi
    )
    # An empty capture is worse than none: it would roll back to a default.
    [ -s "$SNAP_IPFORWARD" ] || rm -f "$SNAP_IPFORWARD"
    [ -s "$SNAP_IFACE_FWD" ] || rm -f "$SNAP_IFACE_FWD"
    [ -s "$SNAP_IPTABLES" ] || rm -f "$SNAP_IPTABLES"
    log "INFO" "Captured pre-launch network baseline in $SNAP_DIR."
}

# Put the captured baseline back. Only called when create_ap did not get to
# clean up after itself, so it never races create_ap's own restore. Each part
# is independent: a missing file means "could not capture", not "reset it".
# Returns 1 when skipped because a foreign create_ap is active, 0 otherwise.
restore_system_state() {
    local own_pid="${1:-}" ap_iface="${2:-}"
    [ -d "$SNAP_DIR" ] || return 0
    # Another hotspot owns NAT right now; restoring would break it.
    # Our own instance ($own_pid) must be excluded: on the forced-teardown path
    # we SIGKILL it moments earlier, and signal delivery is asynchronous, so it
    # can still be visible to pgrep. Treating it as "another hotspot" would skip
    # the whole rollback and leave ip_forward and the NAT rules installed.
    local foreign_pids
    foreign_pids=$(pgrep -f '(^|/)create_ap( |$)' 2>/dev/null | grep -vxF "$own_pid" || true)
    if [ -n "$foreign_pids" ]; then
        log "WARN" "Another create_ap is running; skipping network rollback."
        return 1
    fi
    if [ -s "$SNAP_IPFORWARD" ]; then
        cat "$SNAP_IPFORWARD" >/proc/sys/net/ipv4/ip_forward 2>/dev/null ||
            log "ERR" "Failed to restore net.ipv4.ip_forward."
    fi
    if [ -s "$SNAP_IFACE_FWD" ]; then
        cat "$SNAP_IFACE_FWD" >"/proc/sys/net/ipv4/conf/$INTERFACE/forwarding" 2>/dev/null ||
            log "ERR" "Failed to restore forwarding for $INTERFACE."
    fi
    # Integrity gate: never feed a truncated or foreign file to iptables-restore.
    if [ -s "$SNAP_IPTABLES" ] && head -n1 "$SNAP_IPTABLES" 2>/dev/null | grep -q '^# Generated by'; then
        if command -v iptables-restore >/dev/null 2>&1; then
            iptables-restore <"$SNAP_IPTABLES" 2>/dev/null ||
                log "ERR" "Failed to restore the iptables ruleset."
        fi
    fi
    restore_nm_conf "$ap_iface"
    return 0
}

nm_mentions_iface() {
    local file="$1" iface="$2" escaped
    [ -n "$iface" ] && [ -f "$file" ] || return 1
    escaped=$(escape_regex "$iface")
    grep -Eq "(^|[=;,[:space:]])(interface-name:)?${escaped}([;,[:space:]]|$)" "$file" 2>/dev/null
}

# create_ap adds the interface to unmanaged-devices= in NetworkManager.conf.
# Only rewrite the file when our physical or virtual AP interface is listed as
# an anchored token, so unrelated entries (e.g. wlan01 when INTERFACE=wlan0)
# or edits made while the hotspot was up are never clobbered.
restore_nm_conf() {
    local ap_iface="${1:-}"
    local nm_conf="/etc/NetworkManager/NetworkManager.conf"
    local matched=1
    if nm_mentions_iface "$nm_conf" "$INTERFACE" || nm_mentions_iface "$nm_conf" "$ap_iface"; then
        matched=0
    fi
    if [ -f "$SNAP_NM_ABSENT" ]; then
        if [ "$matched" -eq 0 ]; then
            rm -f "$nm_conf"
        fi
        return 0
    fi
    [ -f "$SNAP_NM" ] || return 0
    [ "$matched" -eq 0 ] || return 0
    cp -p "$SNAP_NM" "$nm_conf" 2>/dev/null ||
        log "ERR" "Failed to restore $nm_conf."
}

discard_snapshot() {
    rm -rf -- "$SNAP_DIR"
}

# PIDs of every descendant of $1, one per line, collected while $1 is still
# alive: once the parent dies its children are reparented to init and are no
# longer reachable by parent. Walking /proc instead of matching command lines
# means this can only ever match processes in our own tree and namespace, so
# it cannot reach a hostapd belonging to another instance or another mount
# namespace.
descendant_pids() {
    local -a queue next kids
    local p
    [ -n "${1:-}" ] || return 0
    queue=("$1")
    while [ "${#queue[@]}" -gt 0 ]; do
        next=()
        for p in "${queue[@]}"; do
            mapfile -t kids < <(pgrep -P "$p" 2>/dev/null)
            [ "${#kids[@]}" -gt 0 ] && next+=("${kids[@]}")
        done
        [ "${#next[@]}" -gt 0 ] || break
        printf '%s\n' "${next[@]}"
        queue=("${next[@]}")
    done
    return 0
}

# Terminate a captured descendant list. On a clean exit create_ap already
# reaped them, so the liveness probe keeps the common path at zero added
# latency.
kill_descendants() {
    local p killed=0
    [ -n "${1:-}" ] || return 0
    while read -r p; do
        [ -n "$p" ] || continue
        if kill -0 "$p" 2>/dev/null; then
            kill -TERM "$p" 2>/dev/null || true
            killed=1
        fi
    done <<<"$1"
    [ "$killed" -eq 1 ] || return 0
    sleep 1
    while read -r p; do
        [ -n "$p" ] || continue
        kill -KILL "$p" 2>/dev/null || true
    done <<<"$1"
}

# Write a root-only (0600) create_ap config so the passphrase never appears
# on a command line, where any local user could read it via ps or
# /proc/<pid>/cmdline.
write_create_ap_config() {
    local ch="$1"
    config_safe_value "$SSID" && config_safe_value "$PASSWORD" || return 1
    (
        umask 077
        {
            printf 'WIFI_IFACE=%s\n' "$INTERFACE"
            printf 'INTERNET_IFACE=%s\n' "$INTERFACE"
            printf 'SSID=%s\n' "$SSID"
            printf 'PASSPHRASE=%s\n' "$PASSWORD"
            printf 'CHANNEL=%s\n' "$ch"
        } >"$AP_CONF"
    )
}

launch_create_ap() {
    local ch="$1" confdir="" attempt
    ensure_run_dir
    rm -f "$CONFDIR_FILE" "$IFACE_FILE" "$SNAP_DIR/.clean"
    snapshot_system_state
    if write_create_ap_config "$ch"; then
        create_ap --config "$AP_CONF" 7>&- 9>&- &
    else
        log "WARN" "SSID or password contains a backslash or leading/trailing spaces, which create_ap's config file cannot hold. Passing them on the command line instead (visible to local users via ps)."
        create_ap "$INTERFACE" "$INTERFACE" "$SSID" "$PASSWORD" -c "$ch" 7>&- 9>&- &
    fi
    CREATE_AP_PID=$!
    printf '%s\n' "$CREATE_AP_PID" >"$PID_FILE"
    # Release control lock as soon as PID_FILE is written on initial start so
    # an overlapping stop does not wait through confdir discovery.
    release_ctrl_lock
    # Record the confdir as soon as create_ap creates it, so a crash during
    # startup still leaves a path to clean up. Bounded poll rather than a
    # fixed sleep: on a loaded system the directory may not exist yet.
    for ((attempt = 1; attempt <= CONFDIR_TICKS; attempt++)); do
        [ -f "$STOP_FLAG" ] && break
        confdir=$(find_confdir "$CREATE_AP_PID") || confdir=""
        [ -n "$confdir" ] && break
        kill -0 "$CREATE_AP_PID" 2>/dev/null || break
        [ "$attempt" -lt "$CONFDIR_TICKS" ] && sleep 0.1
    done
    [ -n "$confdir" ] && printf '%s\n' "$confdir" >"$CONFDIR_FILE"
    return 0
}

# Wait until our create_ap has a running hostapd and an AP interface.
wait_for_ap() {
    local attempt max_ticks=$((AP_START_TIMEOUT * 5))
    local confdir="" cached_confdir="" escaped_confdir="" ap_iface=""
    if [ -f "$CONFDIR_FILE" ]; then
        IFS= read -r confdir <"$CONFDIR_FILE" 2>/dev/null || true
        [ -d "$confdir" ] || confdir=""
    fi
    for ((attempt = 1; attempt <= max_ticks; attempt++)); do
        [ -f "$STOP_FLAG" ] && return 1
        kill -0 "$CREATE_AP_PID" 2>/dev/null || return 1
        if [ -z "$confdir" ] || [ ! -d "$confdir" ]; then
            confdir=$(find_confdir "$CREATE_AP_PID") || confdir=""
        fi
        if [ -n "$confdir" ] && [ -f "$confdir/wifi_iface" ]; then
            ap_iface=""
            IFS= read -r ap_iface <"$confdir/wifi_iface" 2>/dev/null || true
            if [ -n "$ap_iface" ] && iw dev "$ap_iface" info >/dev/null 2>&1; then
                if [ "$confdir" != "$cached_confdir" ]; then
                    escaped_confdir=$(escape_regex "$confdir")
                    cached_confdir="$confdir"
                fi
                if pgrep -f "hostapd.*${escaped_confdir}/hostapd.conf" >/dev/null; then
                    printf '%s\n' "$confdir" >"$CONFDIR_FILE"
                    printf '%s\n' "$ap_iface" >"$IFACE_FILE"
                    # create_ap has read its config; don't keep the passphrase around
                    rm -f "$AP_CONF"
                    return 0
                fi
            fi
        fi
        [ "$attempt" -lt "$max_ticks" ] && sleep 0.2
    done
    return 1
}

# Ask our create_ap to stop and wait for it. create_ap's own cleanup restores
# ip_forward, iptables and NetworkManager, so it must be allowed to finish
# before anything else is removed.
# Mode: "final" (default, discards snapshot) or "drift" (preserves snapshot
# across channel-drift relaunch).
stop_create_ap() {
    local mode="${1:-final}"
    local pid ap_iface confdir clean=0 restored=0 tree i
    pid=$(current_pid) || pid=""
    ap_iface=$(read_state "$IFACE_FILE")
    confdir=$(read_state "$CONFDIR_FILE")

    if [ -n "$pid" ]; then
        # Collect our own tree while the parent is still alive; once it is gone
        # its children are reparented and unreachable by parent.
        tree=$(descendant_pids "$pid")
        # USR1 is create_ap's clean-exit signal (same as `create_ap --stop`)
        kill -USR1 "$pid" 2>/dev/null || true
        local fast_ticks=10 slow_ticks=0 total_ticks
        [ "$AP_STOP_TIMEOUT" -gt 1 ] && slow_ticks=$(( (AP_STOP_TIMEOUT - 1) * 2 ))
        total_ticks=$((fast_ticks + slow_ticks))
        for ((i = 0; i <= total_ticks; i++)); do
            kill -0 "$pid" 2>/dev/null || break
            if [ "$i" -lt "$total_ticks" ]; then
                if [ "$i" -lt "$fast_ticks" ]; then
                    sleep 0.1
                else
                    sleep 0.5
                fi
            fi
        done
        if kill -0 "$pid" 2>/dev/null; then
            log "WARN" "create_ap (pid $pid) did not exit within ${AP_STOP_TIMEOUT}s; forcing it."
            kill -TERM "$pid" 2>/dev/null || true
            sleep 2
            kill -KILL "$pid" 2>/dev/null || true
        else
            clean=1
        fi
        kill_descendants "$tree"
    elif [ -f "$SNAP_DIR/.clean" ]; then
        # Previous drift stop exited cleanly and no relaunch has dirtied state.
        clean=1
    fi

    # create_ap restores ip_forward, iptables and NetworkManager itself on a
    # clean exit. Only take over when it did not get the chance, so our
    # wholesale iptables restore never overwrites a clean one.
    if [ "$clean" -eq 0 ]; then
        if restore_system_state "$pid" "$ap_iface"; then
            restored=1
        fi
    fi

    if [ "$clean" -eq 0 ] && confdir_is_removable "$confdir"; then
        rm -rf -- "$confdir"
    fi

    # Only a leftover virtual interface is removed, never the physical card.
    # Deliberately never touches p2p-dev-* to prevent iwlwifi firmware crashes.
    if [ -n "$ap_iface" ] && [ "$ap_iface" != "${INTERFACE:-}" ] &&
        [[ "$ap_iface" =~ ^ap[0-9]+$ ]] && iw dev "$ap_iface" info >/dev/null 2>&1; then
        log "WARN" "Removing leftover AP interface $ap_iface."
        ip link set dev "$ap_iface" down 2>/dev/null || true
        iw dev "$ap_iface" del 2>/dev/null || true
    fi

    CREATE_AP_PID=""
    if [ "$mode" = "drift" ]; then
        if [ -d "$SNAP_DIR" ] && { [ "$clean" -eq 1 ] || [ "$restored" -eq 1 ]; }; then
            : >"$SNAP_DIR/.clean"
        fi
    else
        discard_snapshot
    fi
    rm -f "$PID_FILE" "$CONFDIR_FILE" "$IFACE_FILE" "$AP_CONF"
}

cleanup() {
    local had_ap=""
    had_ap=$(current_pid) || had_ap=""
    [ -n "$had_ap" ] || had_ap="$CREATE_AP_PID"
    acquire_ctrl_lock
    stop_create_ap final
    if [ "$STATE_FINALIZED" -eq 0 ] && [ ! -f "$STOP_FLAG" ] && [ -n "$had_ap" ]; then
        set_state "STOPPED" "Hotspot stopped"
    fi
    rm -f "$STOP_FLAG"
    release_ctrl_lock
}

detect_channel() {
    get_channel "$INTERFACE" && CHANNEL="$CH"
}

# Classify the upstream link. "gone" is not a disassociation: iw itself
# failed, which means the interface is missing, renamed, or its driver died.
# Waiting cannot bring an absent interface back, so it must not be treated
# like a roam, and a single transient error must not be fatal either.
LINK_STATE=""
LINK_FREQ=""
upstream_state() {
    local out rc
    LINK_FREQ=""
    out=$(iw dev "$INTERFACE" link 2>/dev/null)
    rc=$?
    if [ "$rc" -ne 0 ]; then
        LINK_STATE="gone"
    elif [[ "$out" == *"Connected to"* ]]; then
        LINK_STATE="up"
        if [[ "$out" =~ freq:[[:space:]]*([0-9]+(\.[0-9]+)?) ]]; then
            LINK_FREQ="${BASH_REMATCH[1]}"
        fi
    else
        LINK_STATE="down"
    fi
}

resolve_link_channel() {
    if [ -n "$LINK_FREQ" ] && _freq_to_channel "$LINK_FREQ"; then
        return 0
    fi
    get_channel "$INTERFACE"
}

check_drift_limit() {
    local now="$1" cutoff t
    local -a recent_drifts=()
    [ "$DRIFT_MAX_RETRIES" -gt 0 ] || return 0
    cutoff=$((now - DRIFT_WINDOW))
    if [ "${#DRIFT_TIMES[@]}" -gt 0 ]; then
        for t in "${DRIFT_TIMES[@]}"; do
            [ "$t" -ge "$cutoff" ] && recent_drifts+=("$t")
        done
    fi
    recent_drifts+=("$now")
    DRIFT_TIMES=("${recent_drifts[@]}")
    if [ "${#DRIFT_TIMES[@]}" -gt "$DRIFT_MAX_RETRIES" ]; then
        log "ERR" "Upstream channel flapped ${#DRIFT_TIMES[@]} times within ${DRIFT_WINDOW}s (limit: $DRIFT_MAX_RETRIES). Stopping hotspot."
        set_state "ERROR" "Hotspot stopped: upstream channel flapping"
        return 1
    fi
    return 0
}

# Relaunch create_ap on $1 after a drift stop. Returns:
#   0 = live, 1 = wait_for_ap crash, 2 = unsupported channel, 3 = stop requested.
relaunch_on_channel() {
    local target_ch="$1"
    if [[ ",$SUPPORTED_CHANNELS," != *",$target_ch,"* ]]; then
        log "ERR" "New channel $target_ch is unsupported for AP broadcast. Shutting down."
        set_state "CHANNEL_UNSUPPORTED" "Hotspot stopped: channel $target_ch unsupported"
        return 2
    fi
    CHANNEL="$target_ch"
    acquire_ctrl_lock
    if [ -f "$STOP_FLAG" ]; then
        release_ctrl_lock
        return 3
    fi
    launch_create_ap "$CHANNEL"
    if ! wait_for_ap; then
        if [ -f "$STOP_FLAG" ]; then
            log "INFO" "create_ap stopped on request."
            return 3
        fi
        log "ERR" "Failed to bring up AP on channel $CHANNEL within ${AP_START_TIMEOUT}s."
        set_state "ERROR" "Hotspot stopped: AP re-init failed"
        return 1
    fi
    log "INFO" "create_ap successfully restarted on channel $CHANNEL (pid $CREATE_AP_PID)."
    set_state "LIVE" "Hotspot is live on channel $CHANNEL!"
    return 0
}

# Watch the upstream link while the AP runs: follow channel changes, stop when
# upstream is gone for good, stop when create_ap dies.
monitor_hotspot() {
    local last_channel="$CHANNEL" down_since="" next_check=0 retries=0
    local backoff="$UPSTREAM_BACKOFF" poll_int="$STEADY_POLL" now current_ch rc
    DRIFT_TIMES=()

    while true; do
        if [ -f "$STOP_FLAG" ]; then
            log "INFO" "create_ap stopped on request."
            return 0
        fi
        if ! kill -0 "$CREATE_AP_PID" 2>/dev/null; then
            if [ -f "$STOP_FLAG" ]; then
                log "INFO" "create_ap stopped on request."
                return 0
            fi
            log "ERR" "create_ap process exited unexpectedly. Shutting down hotspot."
            set_state "ERROR" "Hotspot stopped: create_ap process exited"
            return "$EXIT_CRASH"
        fi

        IFS=' .' read -r now _ </proc/uptime 2>/dev/null || now=0
        upstream_state

        if [ "$LINK_STATE" = "up" ]; then
            down_since=""
            retries=0
            next_check=0
            backoff="$UPSTREAM_BACKOFF"
            poll_int="$STEADY_POLL"

            current_ch=""
            if resolve_link_channel; then current_ch="$CH"; fi
            if [ -n "$current_ch" ] && [ "$current_ch" != "$last_channel" ]; then
                log "WARN" "Upstream channel changed ($last_channel -> $current_ch). Re-evaluating AP..."
                if [[ ",$SUPPORTED_CHANNELS," != *",$current_ch,"* ]]; then
                    log "ERR" "New channel $current_ch is unsupported for AP broadcast. Shutting down."
                    set_state "CHANNEL_UNSUPPORTED" "Hotspot stopped: channel $current_ch unsupported"
                    return 0
                fi

                check_drift_limit "$now" || return "$EXIT_UPSTREAM"

                set_state "CHANNEL_DRIFT" "Hotspot restarting: channel changed to $current_ch"
                stop_create_ap drift
                [ -f "$STOP_FLAG" ] && return 0

                # stop_create_ap can take AP_STOP_TIMEOUT seconds. The upstream
                # may have dropped or moved again in that window, so re-read it
                # instead of relaunching a create_ap against a dead or moved link.
                if ! detect_channel; then
                    log "INFO" "Upstream went away during the channel switch; not relaunching."
                    set_state "DISCONNECTED" "Hotspot stopped: upstream Wi-Fi disconnected"
                    return "$EXIT_UPSTREAM"
                fi
                if [ "$CHANNEL" != "$current_ch" ]; then
                    log "WARN" "Upstream moved again ($current_ch -> $CHANNEL) during the switch."
                fi

                last_channel="$CHANNEL"
                relaunch_on_channel "$CHANNEL"
                rc=$?
                [ "$rc" -eq 2 ] && return 0
                [ "$rc" -eq 3 ] && return 0
                [ "$rc" -ne 0 ] && return "$EXIT_CRASH"
            fi
        elif [ "$LINK_STATE" = "gone" ]; then
            # A failed iw call is a device-level problem. Re-check once so a
            # single transient error is not fatal, then stop.
            log "WARN" "iw failed on $INTERFACE. Re-checking in ${DEVICE_CONFIRM}s."
            sleep "$DEVICE_CONFIRM"
            [ -f "$STOP_FLAG" ] && return 0
            upstream_state
            if [ "$LINK_STATE" = "gone" ]; then
                log "ERR" "Interface $INTERFACE is unusable (iw exits non-zero). Was it renamed or removed? Shutting down hotspot."
                set_state "DISCONNECTED" "Hotspot stopped: interface $INTERFACE is gone"
                return "$EXIT_UPSTREAM"
            fi
            log "INFO" "$INTERFACE responded again; continuing."
            down_since=""
            next_check=0
            retries=0
        else
            # Genuine disassociation: on single-radio (#channels <= 1) cards, an
            # active AP locks the radio to one channel so the STA cannot scan
            # off-channel while ap0 is up. Hold briefly for same-channel roams,
            # then free the radio for UPSTREAM_SCAN_WAIT seconds before giving up.
            if [ -z "$down_since" ]; then
                down_since="$now"
                retries=0
                next_check=$((now + UPSTREAM_GRACE))
                poll_int="$UPSTREAM_POLL"
            elif [ "$now" -ge "$next_check" ]; then
                if [ "$retries" -ge "$UPSTREAM_RETRIES" ]; then
                    local reconnected=0 scan_i
                    if [ "$UPSTREAM_SCAN_WAIT" -gt 0 ]; then
                        log "WARN" "Upstream still down; temporarily stopping AP for up to ${UPSTREAM_SCAN_WAIT}s to allow off-channel scan."
                        stop_create_ap drift
                        if command -v nmcli >/dev/null 2>&1; then
                            nmcli device wifi rescan ifname "$INTERFACE" >/dev/null 2>&1 || true
                        fi
                        for ((scan_i = 0; scan_i < UPSTREAM_SCAN_WAIT; scan_i++)); do
                            [ -f "$STOP_FLAG" ] && return 0
                            upstream_state
                            if [ "$LINK_STATE" = "gone" ]; then
                                sleep "$DEVICE_CONFIRM"
                                [ -f "$STOP_FLAG" ] && return 0
                                upstream_state
                                if [ "$LINK_STATE" = "gone" ]; then
                                    set_state "DISCONNECTED" "Hotspot stopped: interface $INTERFACE is gone"
                                    log "ERR" "Interface $INTERFACE is unusable (iw exits non-zero). Was it renamed or removed? Shutting down hotspot."
                                    return "$EXIT_UPSTREAM"
                                fi
                            elif [ "$LINK_STATE" = "up" ] && resolve_link_channel; then
                                CHANNEL="$CH"
                                reconnected=1
                                break
                            fi
                            [ "$scan_i" -lt $((UPSTREAM_SCAN_WAIT - 1)) ] && sleep 1
                        done
                    fi
                    if [ "$reconnected" -eq 1 ]; then
                        if [[ ",$SUPPORTED_CHANNELS," != *",$CHANNEL,"* ]]; then
                            log "ERR" "New channel $CHANNEL is unsupported for AP broadcast. Shutting down."
                            set_state "CHANNEL_UNSUPPORTED" "Hotspot stopped: channel $CHANNEL unsupported"
                            return 0
                        fi
                        IFS=' .' read -r now _ </proc/uptime 2>/dev/null || now=0
                        check_drift_limit "$now" || return "$EXIT_UPSTREAM"
                        if [ "$CHANNEL" != "$last_channel" ]; then
                            log "INFO" "Upstream reconnected on channel $CHANNEL (was $last_channel); relaunching AP."
                            set_state "CHANNEL_DRIFT" "Hotspot restarting: channel changed to $CHANNEL"
                        else
                            log "INFO" "Upstream reconnected on channel $CHANNEL during scan; relaunching AP."
                            set_state "STARTING" "Restarting hotspot on channel $CHANNEL..."
                        fi
                        last_channel="$CHANNEL"
                        relaunch_on_channel "$CHANNEL"
                        rc=$?
                        [ "$rc" -eq 2 ] && return 0
                        [ "$rc" -eq 3 ] && return 0
                        [ "$rc" -ne 0 ] && return "$EXIT_CRASH"
                        down_since=""
                        retries=0
                        next_check=0
                        backoff="$UPSTREAM_BACKOFF"
                        poll_int="$STEADY_POLL"
                        sleep "$poll_int"
                        continue
                    fi
                    set_state "DISCONNECTED" "Hotspot stopped: upstream Wi-Fi disconnected"
                    log "ERR" "Upstream Wi-Fi disconnected permanently. Shutting down hotspot."
                    return "$EXIT_UPSTREAM"
                fi
                retries=$((retries + 1))
                log "WARN" "Upstream still down; retry window $retries/$UPSTREAM_RETRIES for ${backoff}s."
                next_check=$((now + backoff))
                backoff=$((backoff * 2))
                poll_int="$UPSTREAM_RECHECK"
            fi
        fi
        sleep "$poll_int"
    done
}

# Daemon exit path: this process owns both the create_ap child and the
# $STOP_FLAG IPC file, so a normal exit tears down both.
set_daemon_traps() {
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 0' TERM
}

# Stop-client exit path. This process initiates a teardown but owns none of
# the daemon's state. $STOP_FLAG is daemon-owned IPC: it is created here but
# read by the still-running monitor_hotspot() to tell a requested stop apart
# from an unexpected crash. Running `cleanup` on exit would delete that flag
# before the daemon could observe it.
# No EXIT trap on purpose: stop_create_ap has already run synchronously on
# the normal path, so only abnormal signals need handling here.
set_client_traps() {
    trap 'stop_create_ap final; release_ctrl_lock; exit 130' INT
    trap 'stop_create_ap final; release_ctrl_lock; exit 0' TERM
}

foreign_create_ap_running() {
    local escaped_if f pid=""
    escaped_if=$(escape_regex "$INTERFACE")
    if pgrep -f "(^|/)create_ap[[:space:]].*[[:space:]]${escaped_if}([[:space:]]|$)" >/dev/null 2>&1; then
        return 0
    fi
    for f in "/tmp/create_ap.${INTERFACE}.conf."*/pid; do
        [ -f "$f" ] || continue
        pid=""
        IFS= read -r pid <"$f" 2>/dev/null || [ -n "$pid" ] || continue
        if is_create_ap_pid "$pid"; then
            return 0
        fi
    done
    return 1
}

# Auto-elevate passwordless CLI subcommands (start/stop/restart/status) when
# running from the installed binary and permitted by NOPASSWD sudoers.
require_root_or_auto_sudo() {
    local action="$1" err_msg="$2"
    if [ "$EUID" -eq 0 ]; then
        return 0
    fi
    if [ "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")" = "/usr/local/bin/fiero-hotspot" ] &&
        [ -x /usr/bin/sudo ] &&
        /usr/bin/sudo -n -l /usr/local/bin/fiero-hotspot "$action" >/dev/null 2>&1; then
        exec /usr/bin/sudo -n /usr/local/bin/fiero-hotspot "$action"
    fi
    log "ERR" "$err_msg"
    exit 1
}

start_hotspot() {
    require_root_or_auto_sudo start "Starting the hotspot requires root. Run: sudo fiero-hotspot start"
    load_config

    exec 9>"$LOCK_FILE"
    flock -n 9 || {
        log "INFO" "Another instance is running. Exiting."
        exit 0
    }

    acquire_ctrl_lock

    # Leftover from an earlier run of ours (e.g. a killed foreground session)
    if [ -n "$(current_pid)" ]; then
        log "WARN" "Stopping stale create_ap from a previous run..."
        stop_create_ap final
    fi

    if foreign_create_ap_running; then
        log "WARN" "create_ap is already running on $INTERFACE (started outside Fiero?). Not touching it."
        log "WARN" "Stop it first, e.g.: sudo create_ap --stop $INTERFACE"
        release_ctrl_lock
        set_state "ERROR" "Hotspot not started: another hotspot is already running on $INTERFACE"
        exit 0
    fi

    ensure_run_dir
    rm -f "$STOP_FLAG"
    # A snapshot from an earlier run describes a machine state that no longer
    # exists; never let it be applied to this one.
    discard_snapshot
    prune_events

    # trap fires on normal exit and on SIGINT/SIGTERM; cleanup is idempotent
    set_daemon_traps

    log "INFO" "Starting hotspot process..."

    if refresh_supported_channels "$INTERFACE"; then
        log "INFO" "Using live channel list: $SUPPORTED_CHANNELS"
    fi

    if ! detect_channel; then
        log "ERR" "Could not detect WiFi channel on $INTERFACE. Aborting."
        set_state "DISCONNECTED" "Hotspot could not start: no upstream Wi-Fi detected"
        release_ctrl_lock
        exit 0
    fi

    if [[ ",$SUPPORTED_CHANNELS," != *",$CHANNEL,"* ]]; then
        log "ERR" "Channel $CHANNEL is not supported for AP broadcast on this hardware. Aborting."
        set_state "CHANNEL_UNSUPPORTED" "Hotspot could not start: Channel $CHANNEL is unsupported"
        release_ctrl_lock
        exit 0
    fi

    set_state "STARTING" "Starting hotspot on channel $CHANNEL..."

    log "INFO" "Launching create_ap in background..."
    launch_create_ap "$CHANNEL"

    if ! wait_for_ap; then
        if [ -f "$STOP_FLAG" ]; then
            log "INFO" "create_ap stopped on request."
            exit 0
        fi
        if kill -0 "$CREATE_AP_PID" 2>/dev/null; then
            log "ERR" "create_ap failed to start (pid $CREATE_AP_PID, no AP within ${AP_START_TIMEOUT}s)."
        else
            log "ERR" "create_ap exited during startup."
        fi
        set_state "ERROR" "Hotspot could not start (see: journalctl -u fiero-hotspot)"
        exit 1
    fi

    log "INFO" "create_ap is live (pid $CREATE_AP_PID, AP interface $(read_state "$IFACE_FILE"))."
    set_state "LIVE" "Hotspot is live! SSID: $SSID"

    monitor_hotspot
    exit $?
}

stop_hotspot() {
    require_root_or_auto_sudo stop "Stopping the hotspot requires root. Run: sudo fiero-hotspot stop"
    set_client_traps
    load_config

    # Run by hand while systemd owns the hotspot: let systemd stop it, so
    # the service state stays correct. (INVOCATION_ID is set for processes
    # started by systemd, including ExecStop=.)
    if [ -z "${INVOCATION_ID:-}" ] && systemctl is-active --quiet fiero-hotspot.service 2>/dev/null; then
        log "INFO" "Stopping fiero-hotspot.service..."
        if systemctl stop fiero-hotspot.service; then
            exit 0
        fi
        log "WARN" "systemctl stop failed. Falling back to direct process teardown."
    fi

    acquire_ctrl_lock
    ensure_run_dir
    touch "$STOP_FLAG"
    log "INFO" "Stopping hotspot..."
    stop_create_ap final

    if ac_online /sys/class/power_supply; then
        set_state "STOPPED" "Hotspot stopped manually"
    else
        set_state "STOPPED" "Hotspot stopped (charger unplugged)"
    fi
    release_ctrl_lock
}

restart_hotspot() {
    require_root_or_auto_sudo restart "Restarting the hotspot requires root. Run: sudo fiero-hotspot restart"
    load_config
    if [ -z "${INVOCATION_ID:-}" ] && systemctl is-active --quiet fiero-hotspot.service 2>/dev/null; then
        log "INFO" "Restarting fiero-hotspot.service..."
        systemctl restart fiero-hotspot.service
        exit $?
    fi
    if [ -n "$(current_pid)" ]; then
        acquire_ctrl_lock
        ensure_run_dir
        touch "$STOP_FLAG"
        log "INFO" "Stopping running hotspot before restart..."
        stop_create_ap final
        set_state "STOPPED" "Hotspot restarting"
        release_ctrl_lock
    fi
    start_hotspot
}

status_hotspot() {
    require_root_or_auto_sudo status "Status requires root. Run: sudo fiero-hotspot status"
    load_config

    local svc_state pid ap_iface ap_channel ap_freq client_count ac_status

    svc_state=$(systemctl is-active fiero-hotspot.service 2>/dev/null || true)
    svc_state="${svc_state:-inactive}"

    pid=$(current_pid) || pid=""
    if [ "$svc_state" != "active" ] && [ -n "$pid" ]; then
        svc_state="running in foreground (pid $pid)"
    fi

    ap_iface=""
    [ -n "$pid" ] && ap_iface=$(read_state "$IFACE_FILE")
    ap_iface="${ap_iface:-none}"

    if [ "$ap_iface" != "none" ]; then
        ap_channel=""
        ap_freq=""
        if get_channel "$ap_iface"; then
            ap_channel="$CH"
            ap_freq="$FREQ"
        fi
        client_count=$(iw dev "$ap_iface" station dump 2>/dev/null | grep -c "^Station " || true)
    else
        ap_channel="-"
        ap_freq="-"
        client_count=0
    fi

    if ac_online /sys/class/power_supply; then
        ac_status="Connected"
    else
        ac_status="Battery"
    fi

    local freq_display="-"
    if [ -n "$ap_freq" ] && [ "$ap_freq" != "-" ]; then
        freq_display="${ap_freq} MHz"
    fi

    local channel_display="-"
    if [ -n "$ap_channel" ] && [ "$ap_channel" != "-" ]; then
        channel_display="${ap_channel} (${freq_display})"
    fi

    printf "=== Fiero Hotspot Status ===\n"
    printf "  Service    : %s\n" "$svc_state"
    if [ "${AUTO_PROMPT:-true}" = "true" ]; then
        printf "  Mode       : Auto (Prompt on AC)\n"
    else
        printf "  Mode       : Manual (CLI only)\n"
    fi
    printf "  AP iface   : %s\n" "$ap_iface"
    printf "  SSID       : %s\n" "$SSID"
    printf "  Channel    : %s\n" "$channel_display"
    printf "  AC Power   : %s\n" "$ac_status"
    printf "  Clients    : %s\n" "$client_count"
}

clients_hotspot() {
    if [ "$EUID" -ne 0 ]; then
        log "ERR" "Client listing requires root. Run: sudo fiero-hotspot clients"
        exit 1
    fi
    load_config

    local pid ap_iface confdir
    pid=$(current_pid) || pid=""
    ap_iface=""
    [ -n "$pid" ] && ap_iface=$(read_state "$IFACE_FILE")

    if [ -z "$ap_iface" ]; then
        log "INFO" "Hotspot is not running. No AP interface found."
        exit 0
    fi

    # The service runs with a private /tmp; /proc/<pid>/root reaches the
    # create_ap process's own view of it from outside the sandbox.
    local -A mac_to_ip=() mac_to_host=()
    local lease_file
    confdir=$(read_state "$CONFDIR_FILE")
    for lease_file in /var/lib/misc/dnsmasq.leases "/proc/$pid/root$confdir/dnsmasq.leases"; do
        if [ "$lease_file" != "/var/lib/misc/dnsmasq.leases" ] && ! is_confdir_path "$confdir"; then
            continue
        fi
        [ -f "$lease_file" ] || continue
        while IFS=' ' read -r _expiry mac ip hostname _rest; do
            [ -n "${mac:-}" ] || continue
            mac="${mac,,}"
            mac_to_ip["$mac"]="${ip:--}"
            if [ -n "${hostname:-}" ] && [ "$hostname" != "*" ]; then
                mac_to_host["$mac"]="$hostname"
            fi
        done <"$lease_file"
    done

    local station_output
    station_output=$(iw dev "$ap_iface" station dump 2>/dev/null)

    # iw prints "\tsignal:  \t-45 [-47, -46] dBm" (two spaces, a tab, and an
    # optional per-chain list), so match any whitespace and stop at the number.
    local current_mac="" line
    local -a rows=()
    local station_re='^Station ([0-9a-fA-F:]+)'
    local signal_re='^[[:space:]]*signal:[[:space:]]+(-?[0-9]+)'
    while IFS= read -r line; do
        if [[ "$line" =~ $station_re ]]; then
            current_mac="${BASH_REMATCH[1],,}"
        elif [[ "$line" =~ $signal_re ]]; then
            [ -n "$current_mac" ] || continue
            local signal="${BASH_REMATCH[1]}"
            local ip="${mac_to_ip[$current_mac]:--}"
            local host="${mac_to_host[$current_mac]:--}"
            rows+=("$(printf "  %-17s %-10s %-15s %s" "$current_mac" "${signal} dBm" "$ip" "$host")")
        fi
    done <<<"$station_output"

    if [ "${#rows[@]}" -eq 0 ]; then
        log "INFO" "No clients connected."
        exit 0
    fi

    printf "=== Fiero Hotspot Clients ===\n"
    printf "  %-17s %-10s %-15s %s\n" "MAC" "Signal" "IP" "Hostname"
    printf "  %-17s %-10s %-15s %s\n" "─────────────────" "──────────" "───────────────" "─────────────"
    printf '%s\n' "${rows[@]}"
}

update_auto_prompt() {
    local val="$1" target="${TARGET_USER:-${SUDO_USER:-root}}"
    local tmp="${CONFIG_FILE}.tmp.$$" line replaced=0
    if ! (
        umask 077
        {
            while IFS= read -r line || [ -n "$line" ]; do
                if [[ "$line" == AUTO_PROMPT=* ]]; then
                    printf "AUTO_PROMPT='%s'\n" "$val"
                    replaced=1
                else
                    printf '%s\n' "$line"
                fi
            done <"$CONFIG_FILE"
            if [ "$replaced" -eq 0 ]; then
                printf "AUTO_PROMPT='%s'\n" "$val"
            fi
        } >"$tmp"
    ); then
        rm -f "$tmp"
        log "ERR" "Failed to stage updated config $tmp."
        exit 1
    fi
    if ! chown root:"$target" "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        log "ERR" "Failed to set owner on $CONFIG_FILE to root:$target."
        exit 1
    fi
    chmod 640 "$tmp" 2>/dev/null || {
        rm -f "$tmp"
        log "ERR" "Failed to set permissions on $tmp."
        exit 1
    }
    mv -f "$tmp" "$CONFIG_FILE" 2>/dev/null || {
        rm -f "$tmp"
        log "ERR" "Failed to replace $CONFIG_FILE."
        exit 1
    }
}

mode_hotspot() {
    if [ "$EUID" -ne 0 ]; then
        log "ERR" "Mode toggle requires root. Run: sudo fiero-hotspot mode"
        exit 1
    fi
    load_config

    local current="${AUTO_PROMPT:-true}" ans
    case "${1:-}" in
    auto | enable | on)
        update_auto_prompt 'true'
        log "INFO" "Auto-prompt enabled."
        ;;
    manual | disable | off)
        update_auto_prompt 'false'
        log "INFO" "Auto-prompt disabled (manual mode)."
        ;;
    "")
        if [ "$current" = "true" ]; then
            printf "Current mode: Auto (Prompt on AC)\n"
            read -rp "Switch to Manual? [y/N]: " ans
        else
            printf "Current mode: Manual (CLI only)\n"
            read -rp "Switch to Auto? [y/N]: " ans
        fi
        case "${ans}" in
        [yY] | [yY][eE][sS])
            if [ "$current" = "true" ]; then
                update_auto_prompt 'false'
                log "INFO" "Switched to manual mode."
            else
                update_auto_prompt 'true'
                log "INFO" "Switched to auto mode."
            fi
            ;;
        *)
            log "INFO" "No change."
            ;;
        esac
        ;;
    *)
        log "ERR" "Unknown mode: '$1'. Use 'auto' or 'manual'."
        exit 1
        ;;
    esac
}

phy_supports_ap_sta() {
    local phy="$1"
    iw phy "$phy" info 2>/dev/null | awk '
        /valid interface combinations:/ { in_combo = 1; next }
        in_combo && /^[^[:space:]]/ { in_combo = 0 }
        in_combo {
            if ($0 ~ /^[[:space:]]*\*/) {
                if (has_sta && has_ap) { found = 1 }
                has_sta = 0; has_ap = 0
            }
            if ($0 ~ /#\{[^}]*(^|[^[:alnum:]_])managed([^[:alnum:]_]|$)[^}]*\}[[:space:]]*<=[[:space:]]*[1-9]/) has_sta = 1
            if ($0 ~ /#\{[^}]*(^|[^[:alnum:]_\/])AP([^[:alnum:]_\/]|$)[^}]*\}[[:space:]]*<=[[:space:]]*[1-9]/) has_ap = 1
        }
        END {
            if (has_sta && has_ap) found = 1
            exit(found ? 0 : 1)
        }
    '
}

doctor_hotspot() {
    if [ "$EUID" -ne 0 ]; then
        log "ERR" "Running diagnostics requires root. Run: sudo fiero-hotspot doctor"
        exit 1
    fi

    local pass_cnt=0 warn_cnt=0 fail_cnt=0
    local cmd missing=() perm_info perm_rc phy uid

    printf "=== Fiero Hotspot Diagnostics ===\n"
    doc_pass() { pass_cnt=$((pass_cnt + 1)); printf "  [PASS] %s\n" "$1"; }
    doc_warn() { warn_cnt=$((warn_cnt + 1)); printf "  [WARN] %s\n" "$1"; }
    doc_fail() { fail_cnt=$((fail_cnt + 1)); printf "  [FAIL] %s\n" "$1"; }

    for cmd in iw pgrep create_ap hostapd dnsmasq iptables flock ip systemctl stat sed awk notify-send; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        doc_pass "All required runtime dependencies found"
    else
        doc_fail "Missing commands: ${missing[*]}"
    fi

    doc_pass "Shared library loaded: $COMMON_LIB"

    perm_info=$(validate_config_permissions "$CONFIG_FILE") && perm_rc=0 || perm_rc=$?
    if [ "$perm_rc" -eq 0 ]; then
        doc_pass "Config $CONFIG_FILE permissions (${perm_info:-ok}) and root ownership"
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
        if [ -n "${SSID:-}" ] && [ -n "${PASSWORD:-}" ] && [ -n "${INTERFACE:-}" ]; then
            doc_pass "Config contains required keys (INTERFACE=$INTERFACE, SSID=$SSID)"
        else
            doc_fail "Config is missing required values (SSID, PASSWORD, INTERFACE)"
        fi
        if config_safe_value "${SSID:-}" && config_safe_value "${PASSWORD:-}"; then
            doc_pass "Credentials compatible with create_ap --config (hidden from ps)"
        else
            doc_warn "SSID or PASSWORD has backslashes or edge spaces (will pass on argv)"
        fi
    elif [ "$perm_rc" -eq 2 ]; then
        doc_fail "Config file not found at $CONFIG_FILE"
    else
        doc_fail "Config $CONFIG_FILE has unsafe permissions (${perm_info%|*}, owner=${perm_info#*|})"
    fi

    if [ -n "${INTERFACE:-}" ] && iw dev "$INTERFACE" info >/dev/null 2>&1; then
        doc_pass "Wireless interface $INTERFACE is present"
        phy=$(iw dev "$INTERFACE" info 2>/dev/null | awk '/wiphy/{print "phy"$2; exit}')
        if [ -n "$phy" ] && phy_supports_ap_sta "$phy"; then
            doc_pass "Hardware ($phy) supports simultaneous managed + AP mode"
        else
            doc_fail "Hardware (${phy:-unknown}) did not advertise simultaneous managed + AP support"
        fi
        if iw dev "$INTERFACE" link 2>/dev/null | grep -q "Connected to"; then
            if refresh_supported_channels "$INTERFACE"; then :; fi
            if get_channel "$INTERFACE"; then
                if [[ ",${SUPPORTED_CHANNELS:-}," == *",$CH,"* ]]; then
                    doc_pass "Upstream Wi-Fi connected on supported channel $CH (${FREQ} MHz)"
                else
                    doc_warn "Upstream Wi-Fi connected on unsupported/restricted channel $CH (${FREQ} MHz)"
                fi
            else
                doc_warn "Upstream Wi-Fi connected, but channel could not be parsed"
            fi
        else
            doc_warn "Upstream Wi-Fi on $INTERFACE is currently disconnected"
        fi
    elif [ -n "${INTERFACE:-}" ]; then
        doc_fail "Configured wireless interface $INTERFACE not found via iw"
    fi

    if command -v rfkill >/dev/null 2>&1 && rfkill list wifi 2>/dev/null | grep -qiE '(Soft|Hard) blocked: yes'; then
        doc_fail "Wi-Fi is rfkill-blocked (run: rfkill unblock wifi)"
    else
        doc_pass "No rfkill Wi-Fi blocks detected"
    fi

    if ac_online /sys/class/power_supply; then
        doc_pass "AC/USB-PD power supply currently online"
    else
        doc_warn "AC power offline (on battery)"
    fi

    if [ -f /etc/systemd/system/fiero-hotspot.service ]; then
        doc_pass "Systemd unit installed (/etc/systemd/system/fiero-hotspot.service)"
    else
        doc_warn "Systemd unit not installed at /etc/systemd/system/fiero-hotspot.service"
    fi

    if [ -f /etc/udev/rules.d/99-fiero-hotspot.rules ]; then
        if grep -q -- '--property=KillMode=process' /etc/udev/rules.d/99-fiero-hotspot.rules; then
            doc_pass "udev rule installed with KillMode=process"
        else
            doc_warn "udev rule missing --property=KillMode=process"
        fi
    else
        doc_warn "udev rule not installed at /etc/udev/rules.d/99-fiero-hotspot.rules"
    fi

    if [ -f /etc/sudoers.d/fiero-hotspot ]; then
        if command -v visudo >/dev/null 2>&1 && visudo -cf /etc/sudoers.d/fiero-hotspot >/dev/null 2>&1; then
            if grep -q '/usr/local/bin/fiero-hotspot start' /etc/sudoers.d/fiero-hotspot; then
                doc_pass "sudoers drop-in valid (/etc/sudoers.d/fiero-hotspot)"
            else
                doc_warn "sudoers drop-in missing CLI rules (run: sudo ./install.sh --update)"
            fi
        else
            doc_fail "sudoers drop-in failed visudo validation"
        fi
    else
        doc_warn "sudoers drop-in not installed at /etc/sudoers.d/fiero-hotspot"
    fi

    if [ -n "${TARGET_USER:-}" ] && uid=$(id -u "$TARGET_USER" 2>/dev/null); then
        if [ -S "/run/user/$uid/bus" ]; then
            doc_pass "User D-Bus session bus active (/run/user/$uid/bus)"
        else
            doc_warn "User D-Bus bus absent (/run/user/$uid/bus); desktop prompts unavailable"
        fi
    fi

    if [ -n "${INTERFACE:-}" ] && foreign_create_ap_running && [ -z "$(current_pid)" ]; then
        doc_warn "A foreign create_ap instance appears active on $INTERFACE"
    fi

    printf '%s\n' "----------------------------------------"
    printf "  Summary: %d passed, %d warning(s), %d failure(s)\n" "$pass_cnt" "$warn_cnt" "$fail_cnt"
    [ "$fail_cnt" -eq 0 ]
}

usage() {
    printf "Usage: fiero-hotspot {start|stop|restart|status|clients|mode|doctor|version|help}\n"
    printf "\n"
    printf "  start    Start the hotspot daemon\n"
    printf "  stop     Stop the hotspot daemon\n"
    printf "  restart  Restart the hotspot daemon\n"
    printf "  status   Show hotspot status dashboard\n"
    printf "  clients  List connected clients\n"
    printf "  mode     Toggle or set trigger mode (auto|manual)\n"
    printf "  doctor   Run hardware, permission, and integration diagnostics\n"
    printf "  version  Show version information (also: -v, --version)\n"
    printf "  help     Show this help message\n"
}

case "${1:-}" in
start) start_hotspot ;;
stop) stop_hotspot ;;
restart) restart_hotspot ;;
status) status_hotspot ;;
clients) clients_hotspot ;;
mode | toggle) mode_hotspot "${2:-}" ;;
doctor) doctor_hotspot ;;
version | -v | --version)
    printf "fiero-hotspot v%s\n" "$VERSION"
    ;;
help | -h | --help | "")
    usage
    ;;
*)
    log "ERR" "Unknown action: '$1'. Run 'fiero-hotspot help' for usage."
    exit 1
    ;;
esac

# END OF FILE
