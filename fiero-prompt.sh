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

# Static PATH: never resolve binaries from caller-controlled dirs
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

# --- Event watcher mode: `fiero-prompt watch` ---
# Unprivileged daemon that tails /run/fiero-hotspot/events (tail -F uses
# kernel inotify for event reads, with a 30s read -t liveness check on the
# user bus and lock) and raises desktop notifications. The root daemon never
# touches D-Bus; it only appends STATE|MSG|CHANNEL|TS records.
watch_events() {
    local watch_lock="${XDG_RUNTIME_DIR:-/run/user/$EUID}/fiero-prompt.watch.lock"
    local event_file="/run/fiero-hotspot/events"
    local state msg urgency

    exec 8>"$watch_lock"
    flock -n 8 || exit 0

    # The daemon's RuntimeDirectory owns this path; create only best-effort
    # (foreground runs, fresh installs) - tail -F picks the file up whenever
    # it appears.
    [ -d "${event_file%/*}" ] || mkdir -p "${event_file%/*}" 2>/dev/null || true
    touch "$event_file" 2>/dev/null || true

    # tail runs as a coprocess rather than the left side of a pipeline so the
    # reader can kill it. With `tail | while`, a vanished D-Bus socket only
    # ends the reader: tail keeps blocking on the (idle) event file, this
    # shell stays in the pipeline wait holding fd 8, and the flock is never
    # released - so no new watcher can ever start.
    coproc TAILER { exec tail -n0 -F "$event_file" 8>&- 2>/dev/null; }
    local tail_pid="$TAILER_PID"
    local poll_s="${FIERO_WATCH_POLL:-30}"
    local read_rc=0
    [[ "$poll_s" =~ ^[0-9]+$ ]] && [ "$poll_s" -gt 0 ] || poll_s=30

    trap 'kill "$tail_pid" 2>/dev/null || true; wait "$tail_pid" 2>/dev/null || true' EXIT TERM INT

    while true; do
        if IFS='|' read -t "$poll_s" -r state msg _; then
            [ -n "$state" ] || continue
            if [ ! -S "${USER_BUS:-}" ] || [ ! -e "$watch_lock" ]; then
                break
            fi
            urgency="normal"
            case "$state" in
            CHANNEL_UNSUPPORTED | DISCONNECTED | ERROR) urgency="critical" ;;
            STARTING | CHANNEL_DRIFT) urgency="low" ;;
            esac
            /usr/bin/notify-send -a "Fiero Hotspot" "Hotspot" "$msg" \
                --icon=network-wireless \
                --urgency="$urgency" 8>&- 2>/dev/null || true
        else
            read_rc=$?
            # read returns >128 on timeout; anything <=128 is EOF/pipe close.
            [ "$read_rc" -le 128 ] && break
            if [ ! -S "${USER_BUS:-}" ] || [ ! -e "$watch_lock" ]; then
                break
            fi
        fi
    done <&"${TAILER[0]}"

    # Single teardown for both exit paths (EOF, or bus/lock loss via break).
    # Waiting here rather than inside the loop matters: reaping a coproc
    # unsets $TAILER, and referencing ${TAILER[0]} afterwards is a fatal
    # unbound-variable error under `set -u`.
    kill "$tail_pid" 2>/dev/null || true
    wait "$tail_pid" 2>/dev/null || true
    trap - EXIT TERM INT
}

if [ "${1:-}" = "watch" ]; then
    USER_BUS="/run/user/$EUID/bus"
    [ -S "$USER_BUS" ] || exit 0
    # udev -> systemd-run -> su hands us a stripped environment with no
    # XDG_RUNTIME_DIR, so libnotify cannot fall back to $XDG_RUNTIME_DIR/bus.
    # Set the address explicitly or every notification is dropped silently.
    export DBUS_SESSION_BUS_ADDRESS="unix:path=$USER_BUS"
    watch_events
    exit 0
fi

[[ "${BASH_SOURCE[0]}" == */* ]] && _src_dir="${BASH_SOURCE[0]%/*}" || _src_dir="."
SCRIPT_DIR=$(cd "$_src_dir" && pwd)
if [ -f "$SCRIPT_DIR/lib/common.sh" ]; then
    COMMON_LIB="$SCRIPT_DIR/lib/common.sh"
elif [ -f "/usr/local/lib/fiero-hotspot/common.sh" ]; then
    COMMON_LIB="/usr/local/lib/fiero-hotspot/common.sh"
else
    echo "[ERR] Shared library lib/common.sh not found." >&2
    exit 1
fi
# shellcheck source=lib/common.sh
source "$COMMON_LIB"

# Serialises the debounce/supersede step below. Held only for that step, not
# while the notification is on screen, so a charger flip during an open
# prompt can still reach the code that cancels the stale prompt.
USER_LOCK="${XDG_RUNTIME_DIR:-/run/user/$EUID}/fiero-prompt.lock"

CONFIG_FILE="/etc/fiero-hotspot.conf"
perm_info=$(validate_config_permissions "$CONFIG_FILE") && perm_rc=0 || perm_rc=$?
if [ "$perm_rc" -eq 0 ]; then
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
elif [ "$perm_rc" -eq 1 ]; then
    echo "[WARN] Config file has unsafe permissions (${perm_info%|*}, owner=${perm_info#*|}). Refusing to source." >&2
    exit 0
fi

SUPPORTED_CHANNELS="${SUPPORTED_CHANNELS:-1,2,3,4,5,6,7,8,9,10,11,36,40,44,48}"

USER_BUS="/run/user/$EUID/bus"
if [ ! -S "$USER_BUS" ]; then
    echo "[WARN] D-Bus session bus not found at $USER_BUS; skipping desktop notification." >&2
    exit 0
fi
DBUS_SESSION_BUS_ADDRESS="unix:path=$USER_BUS"
export DBUS_SESSION_BUS_ADDRESS

# One detached watcher per user session: it survives this process and keeps
# translating daemon state events into desktop notifications (flock-guarded,
# so only the first spawn wins). Probe the lock first to skip setsid+bash on
# steady-state events; fds 8/9 are closed so it never inherits a held lock.
watch_lock="${XDG_RUNTIME_DIR:-/run/user/$EUID}/fiero-prompt.watch.lock"
if command -v setsid >/dev/null 2>&1; then
    [ -d "${watch_lock%/*}" ] || mkdir -p "${watch_lock%/*}" 2>/dev/null || true
    if (
        exec 8>"$watch_lock"
        flock -n 8
    ) 2>/dev/null; then
        setsid --fork bash "${BASH_SOURCE[0]}" watch >/dev/null 2>&1 <&- 3>&- 8>&- 9>&-
    fi
fi

if [ "${AUTO_PROMPT:-true}" != "true" ]; then
    exit 0
fi
STATE_FILE="/run/user/$EUID/fiero-prompt.state"
COOLDOWN=11

if ac_online /sys/class/power_supply; then
    current_state="online"
else
    current_state="offline"
fi

# --- Timestamp cooldown debounce: udev power events fire in clusters 1-3s apart.
# The state file persists (never deleted) so duplicate events stay blocked even if
# the user clicks an action immediately after our run.
[ -d "${STATE_FILE%/*}" ] || mkdir -p "${STATE_FILE%/*}" 2>/dev/null || true
exec 9>"$USER_LOCK"
if ! flock -w 5 9; then
    exit 0
fi
printf -v now '%(%s)T' -1
[[ "${now:-}" =~ ^[0-9]+$ ]] || exit 0

if [ -f "$STATE_FILE" ]; then
    old_ts=""
    old_state=""
    old_pid=""
    IFS=: read -r old_ts old_state old_pid _ <"$STATE_FILE" 2>/dev/null || true

    # Only trust well-formed numeric fields from the user-writable state file
    if [[ "${old_pid:-}" =~ ^[0-9]+$ ]] && [[ "${old_ts:-}" =~ ^[0-9]+$ ]]; then
        if [ "$old_state" = "$current_state" ] && [ $((now - ${old_ts:-0})) -lt $COOLDOWN ]; then
            # Duplicate event within the cooldown window -> debounced.
            exit 0
        fi
        if [ "$old_state" != "$current_state" ] && [ "$old_pid" != "$$" ]; then
            # Power state flipped while a prompt was pending -> kill it and its
            # notify-send child so the stale fallback never executes.
            if [ -d "/proc/$old_pid" ]; then
                old_comm=""
                IFS= read -r old_comm <"/proc/$old_pid/comm" 2>/dev/null || true
                if [[ "$old_comm" == fiero-prompt* ]]; then
                    pkill -P "$old_pid" 2>/dev/null || true
                    kill "$old_pid" 2>/dev/null || true
                fi
            fi
        fi
    fi
fi

echo "$now:$current_state:$$" >"$STATE_FILE"
flock -u 9
exec 9>&-

# A newer charger event may have replaced this prompt while it was open.
still_current() {
    local cur_pid=""
    IFS=: read -r _ _ cur_pid _ <"$STATE_FILE" 2>/dev/null || true
    [ "$cur_pid" = "$$" ]
}

# --- Service state awareness: don't prompt when there is nothing to do.
# This runs after the state update above, so that e.g. unplugging while a
# "Start?" prompt is open still cancels that prompt even though nothing needs
# stopping.
if [ "$current_state" = "online" ] && systemctl is-active --quiet fiero-hotspot.service; then
    exit 0
fi
if [ "$current_state" = "offline" ] && ! systemctl is-active --quiet fiero-hotspot.service; then
    exit 0
fi

if [ "$current_state" = "online" ]; then
    if [ -z "${INTERFACE:-}" ]; then
        INTERFACE=$(detect_wifi_interfaces | head -n1)
    fi
    refresh_supported_channels "$INTERFACE" || true
    CURRENT_CHANNEL=""
    link_out=$(iw dev "$INTERFACE" link 2>/dev/null || true)
    if [[ "$link_out" == *"Connected to"* ]]; then
        if [[ "$link_out" =~ freq:[[:space:]]*([0-9]+(\.[0-9]+)?) ]]; then
            if _freq_to_channel "${BASH_REMATCH[1]}"; then
                CURRENT_CHANNEL="$CH"
            fi
        fi
        if [ -z "$CURRENT_CHANNEL" ] && get_channel "$INTERFACE"; then
            CURRENT_CHANNEL="$CH"
        fi
    fi

    if [ -z "$CURRENT_CHANNEL" ]; then
        /usr/bin/notify-send -a "Fiero Hotspot" "Hotspot" "Hotspot not started: not connected to WiFi" \
            --icon=network-wireless 2>/dev/null || true
        exit 0
    fi

    if [[ ",$SUPPORTED_CHANNELS," != *",$CURRENT_CHANNEL,"* ]]; then
        /usr/bin/notify-send -a "Fiero Hotspot" "Hotspot" "Hotspot not started: Channel $CURRENT_CHANNEL is unsupported" \
            --icon=network-wireless 2>/dev/null || true
        exit 0
    fi
    result=$(/usr/bin/notify-send -a "Fiero Hotspot" "AC connected. Start Fiero Hotspot?" \
        --icon=network-wireless \
        --expire-time=10000 \
        --action="start=Start" \
        --action="ignore=Ignore" 2>/dev/null)
    notify_rc=$?
    still_current || exit 0
    if [ "$notify_rc" -ne 0 ] && [ -z "$result" ]; then
        exit 0
    fi
    # Explicit ignore -> exit. Timeout or dismissed -> start unless the user
    # opted out (AUTO_START_ON_TIMEOUT='false') and we are still on AC.
    if [ "$result" = "ignore" ]; then
        exit 0
    fi
    if [ -z "$result" ]; then
        if [ "${AUTO_START_ON_TIMEOUT:-true}" != "true" ] || ! ac_online /sys/class/power_supply; then
            exit 0
        fi
    fi
    # The cable can be pulled while the prompt sits on screen; re-read the
    # power state now so a manual "Start" never brings the AP up on battery.
    ac_online /sys/class/power_supply || exit 0
    sudo -n /usr/bin/systemctl start fiero-hotspot.service || /usr/bin/notify-send -a "Fiero Hotspot" "Hotspot" "Failed to start service: sudo permission denied" --icon=network-wireless --urgency=critical 2>/dev/null || true
else
    result=$(/usr/bin/notify-send -a "Fiero Hotspot" "AC disconnected. Stop Fiero Hotspot?" \
        --icon=network-wireless \
        --expire-time=10000 \
        --action="stop=Stop" \
        --action="keep=Keep Running" 2>/dev/null) || true
    still_current || exit 0
    # Explicit keep -> exit. Timeout -> stop (the safe choice on battery)
    # unless the user opted out (AUTO_STOP_ON_TIMEOUT='false') or the charger
    # came back while the prompt was open.
    if [ "$result" = "keep" ]; then
        exit 0
    fi
    if [ -z "$result" ]; then
        if [ "${AUTO_STOP_ON_TIMEOUT:-true}" != "true" ] || ac_online /sys/class/power_supply; then
            exit 0
        fi
    fi
    sudo -n /usr/bin/systemctl stop fiero-hotspot.service || /usr/bin/notify-send -a "Fiero Hotspot" "Hotspot" "Failed to stop service: sudo permission denied" --icon=network-wireless --urgency=critical 2>/dev/null || true
fi

# END OF FILE
