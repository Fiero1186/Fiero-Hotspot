#!/usr/bin/env bash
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

# ==============================================================================
# Fiero Hotspot - Automated Lifecycle & Resource Benchmark Test Harness
# ==============================================================================

set -euo pipefail

# Edge case test counters
EDGE_PASS=0
EDGE_FAIL=0
EDGE_SKIP=0

# ------------------------------------------------------------------------------
# 0. Root Privilege & Configuration Validation
# ------------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
	echo "[FATAL] test-harness.sh must be executed with root privileges." >&2
	exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=lib/common.sh
source "$REPO_ROOT/lib/common.sh"

CONFIG_FILE="/etc/fiero-hotspot.conf"
if [[ ! -f "$CONFIG_FILE" ]]; then
	echo "[FATAL] Configuration file '$CONFIG_FILE' not found." >&2
	exit 1
fi
if ! perm_info=$(validate_config_permissions "$CONFIG_FILE"); then
	echo "[FATAL] Config file '$CONFIG_FILE' has unsafe permissions (${perm_info%|*}, owner=${perm_info#*|}). Expected 600 or 640 root:*." >&2
	exit 1
fi

# shellcheck disable=SC1090
source "$CONFIG_FILE"

: "${INTERFACE:?[FATAL] INTERFACE variable is not set in $CONFIG_FILE}"
: "${TARGET_USER:?[FATAL] TARGET_USER variable is not set in $CONFIG_FILE}"
: "${TARGET_UID:?[FATAL] TARGET_UID variable is not set in $CONFIG_FILE}"

# ------------------------------------------------------------------------------
# 1. Logging Initialization
# ------------------------------------------------------------------------------
LOG_DIR="./test-logs-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOG_DIR"

# Tee all execution output to 01-lifecycle-execution.log
exec > >(tee -a "$LOG_DIR/01-lifecycle-execution.log") 2>&1

echo "======================================================================"
echo " Starting Fiero Hotspot Test Harness Benchmark"
echo " Timestamp  : $(date -Iseconds)"
echo " Log Directory: $LOG_DIR"
echo " Interface  : $INTERFACE"
echo " Target User: $TARGET_USER (UID: $TARGET_UID)"
echo "======================================================================"

# ------------------------------------------------------------------------------
# 2. D-Bus Monitor Subsystem & Cleanup Trap
# ------------------------------------------------------------------------------
DBUS_MONITOR_PID=""
PROMPT_WATCH_PID=""
EDGE_TMP_DIRS=()
CONFIG_BACKUP=""

# shellcheck disable=SC2317,SC2329 # invoked via trap
cleanup() {
	local exit_code=$?
	set +e
	if [[ -n "${CONFIG_BACKUP:-}" && -f "$CONFIG_BACKUP" ]]; then
		echo "[INFO] Restoring original /etc/fiero-hotspot.conf from backup..."
		cp -f "$CONFIG_BACKUP" /etc/fiero-hotspot.conf 2>/dev/null || true
		rm -f "$CONFIG_BACKUP" 2>/dev/null || true
	fi
	if [[ -n "${DBUS_MONITOR_PID:-}" ]]; then
		echo "[INFO] Terminating background D-Bus monitor (PID: $DBUS_MONITOR_PID)..."
		pkill -P "$DBUS_MONITOR_PID" 2>/dev/null || true
		kill -TERM "$DBUS_MONITOR_PID" 2>/dev/null || true
		wait "$DBUS_MONITOR_PID" 2>/dev/null || true
	fi
	if [[ -n "${PROMPT_WATCH_PID:-}" ]]; then
		echo "[INFO] Terminating background fiero-prompt watch (PID: $PROMPT_WATCH_PID)..."
		pkill -P "$PROMPT_WATCH_PID" 2>/dev/null || true
		kill -TERM "$PROMPT_WATCH_PID" 2>/dev/null || true
		wait "$PROMPT_WATCH_PID" 2>/dev/null || true
	fi
	if [[ ${#EDGE_TMP_DIRS[@]} -gt 0 ]]; then
		echo "[INFO] Cleaning up edge case test temp directories..."
		rm -rf "${EDGE_TMP_DIRS[@]}" 2>/dev/null || true
	fi
	exit "$exit_code"
}
trap cleanup EXIT INT TERM

echo "[INFO] Launching D-Bus notification monitor..."
su "$TARGET_USER" -s /bin/bash -c "export XDG_RUNTIME_DIR=/run/user/$TARGET_UID; export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$TARGET_UID/bus; exec dbus-monitor \"interface='org.freedesktop.Notifications'\"" >"$LOG_DIR/03-notifications-dbus.raw" 2>&1 &
DBUS_MONITOR_PID=$!

# The root daemon writes /run/fiero-hotspot/events and never touches D-Bus
# (v2.0.0). The unprivileged watcher tails that file and issues the
# notify-send calls, so it must be running for dbus-monitor to see a
# Notify signal. It self-exits if another watcher already holds the flock.
echo "[INFO] Launching fiero-prompt watch event consumer..."
su "$TARGET_USER" -s /bin/bash -c "export XDG_RUNTIME_DIR=/run/user/$TARGET_UID; export DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$TARGET_UID/bus; exec /usr/local/bin/fiero-prompt watch" >/dev/null 2>&1 &
PROMPT_WATCH_PID=$!
sleep 0.5

# ------------------------------------------------------------------------------
# 3. Environment Audit (00-environment-audit.log)
# ------------------------------------------------------------------------------
echo "[INFO] Capturing baseline environment audit..."
{
	echo "=== UNAME ==="
	uname -a || true
	echo -e "\n=== OS-RELEASE ==="
	cat /etc/os-release 2>/dev/null || true
	echo -e "\n=== LSPCI -K ==="
	lspci -k 2>/dev/null || true
	echo -e "\n=== LSUSB ==="
	lsusb 2>/dev/null || true
	echo -e "\n=== RFKILL LIST ALL ==="
	rfkill list all 2>/dev/null || true
	echo -e "\n=== IP ADDR ==="
	ip a 2>/dev/null || true
	echo -e "\n=== IW DEV ==="
	iw dev 2>/dev/null || true
	echo -e "\n=== IW PHY ==="
	iw phy 2>/dev/null || true
	echo -e "\n=== SYS CLASS POWER SUPPLY ==="
	find /sys/class/power_supply -type f -exec grep -H . {} + 2>/dev/null || true
} >"$LOG_DIR/00-environment-audit.log"

# ==============================================================================
# 4-8. EDGE CASE & UNIT-LEVEL TESTS (no hardware required, skippable)
# ==============================================================================
EDGE_TMP_DIR=$(mktemp -d)
EDGE_TMP_DIRS+=("$EDGE_TMP_DIR")

edge_result() {
	local name="$1" result="${2:-PASS}"
	case "$result" in
	PASS)
		EDGE_PASS=$((EDGE_PASS + 1))
		echo "[PASS] $name"
		;;
	FAIL)
		EDGE_FAIL=$((EDGE_FAIL + 1))
		echo "[FAIL] $name"
		;;
	SKIP)
		EDGE_SKIP=$((EDGE_SKIP + 1))
		echo "[SKIP] $name"
		;;
	esac
}

edge_assert_equal() {
	local name="$1" actual="$2" expected="$3"
	if [[ "$actual" == "$expected" ]]; then
		edge_result "$name" PASS
	else
		edge_result "$name" FAIL
	fi
}

# ------------------------------------------------------------------------------
# 4. shquote() Unit Tests (sourced directly from lib/common.sh)
# ------------------------------------------------------------------------------
edge_assert_equal "Phase 4.1: shquote() simple string" "$(shquote "hello")" "'hello'"
edge_assert_equal "Phase 4.2: shquote() string with spaces" "$(shquote "hello world")" "'hello world'"
edge_assert_equal "Phase 4.3: shquote() single quotes" "$(shquote "Bob's")" "'Bob'\\''s'"
# shellcheck disable=SC2016
edge_assert_equal "Phase 4.4: shquote() dollar sign (literal)" "$(shquote '$HOME')" "'\$HOME'"
# shellcheck disable=SC2016
edge_assert_equal "Phase 4.5: shquote() backticks (literal)" "$(shquote '`whoami`')" "'\`whoami\`'"
edge_assert_equal "Phase 4.6: shquote() empty string" "$(shquote "")" "''"
edge_assert_equal "Phase 4.7: shquote() backslash" "$(shquote 'C:\path')" "'C:\\path'"
edge_assert_equal "Phase 4.8: shquote() double quotes" "$(shquote 'say "hi"')" "'say \"hi\"'"

# ------------------------------------------------------------------------------
# 5. Shared Helper Unit Tests (lib/common.sh)
# ------------------------------------------------------------------------------
# 5d. Interface detection (sourced from lib/common.sh)
MOCK_IW_DEV_OUT=""
iw() {
	if [ "${1:-}" = "dev" ]; then
		printf '%s\n' "$MOCK_IW_DEV_OUT"
	fi
}
MOCK_IW_DEV_OUT=$'Interface ap0\nInterface wlan0'
edge_assert_equal "Phase 5d.1: non-ap interface detected" "$(detect_wifi_interfaces | head -n1)" "wlan0"
MOCK_IW_DEV_OUT=$'Interface ap0\nInterface ap1'
edge_assert_equal "Phase 5d.2: only ap interfaces -> empty" "$(detect_wifi_interfaces | head -n1)" ""
unset -f iw
unset MOCK_IW_DEV_OUT

# 5e. RF channel parsing (sourced from lib/common.sh)
IW_PHY_FULL=$(
	cat <<'PHYEOF'
* 2412.000 MHz [1] (30.0 dBm)
* 2417.000 MHz [2] (30.0 dBm)
* 2422.000 MHz [3] (30.0 dBm)
* 2427.000 MHz [4] (30.0 dBm)
* 2432.000 MHz [5] (30.0 dBm)
* 2437.000 MHz [6] (30.0 dBm)
* 2442.000 MHz [7] (30.0 dBm)
* 2447.000 MHz [8] (30.0 dBm)
* 2452.000 MHz [9] (30.0 dBm)
* 2457.000 MHz [10] (30.0 dBm)
* 2462.000 MHz [11] (30.0 dBm)
* 5180.000 MHz [36] (23.0 dBm)
* 5200.000 MHz [40] (23.0 dBm)
* 5220.000 MHz [44] (23.0 dBm)
* 5240.000 MHz [48] (23.0 dBm)
PHYEOF
)

IW_PHY_RESTRICTED=$(
	cat <<'PHYEOF'
* 2412.000 MHz [1] (30.0 dBm)
* 2417.000 MHz [2] (0.0 dBm) (disabled)
* 2422.000 MHz [3] (0.0 dBm) (no IR)
* 2427.000 MHz [4] (0.0 dBm) (radar detection)
* 5180.000 MHz [36] (23.0 dBm)
PHYEOF
)

edge_assert_equal "Phase 5e.1: parse channels 1-11 and 36-48" "$(printf '%s\n' "$IW_PHY_FULL" | parse_supported_channels)" "1,2,3,4,5,6,7,8,9,10,11,36,40,44,48"
edge_assert_equal "Phase 5e.2: disabled/no IR/radar channels excluded" "$(printf '%s\n' "$IW_PHY_RESTRICTED" | parse_supported_channels)" "1,36"

# ------------------------------------------------------------------------------
# 6. fiero-prompt.sh & Shared Helper Unit Tests
# ------------------------------------------------------------------------------
# 6a. ac_online() (sourced from lib/common.sh) - power supply base override
PSU_MOCK="$EDGE_TMP_DIR/psu"
mkdir -p "$PSU_MOCK/Mains"
printf 'Mains\n' >"$PSU_MOCK/Mains/type"
printf '1\n' >"$PSU_MOCK/Mains/online"

_SAVE_POWER_SUPPLY="${POWER_SUPPLY:-}"
POWER_SUPPLY=""
if ac_online "$PSU_MOCK"; then
	edge_result "Phase 6a.1: ac_online() - Mains online=1" PASS
else
	edge_result "Phase 6a.1: ac_online() - Mains online=1" FAIL
fi

printf '0\n' >"$PSU_MOCK/Mains/online"
if ac_online "$PSU_MOCK"; then
	edge_result "Phase 6a.2: ac_online() - Mains online=0" FAIL
else
	edge_result "Phase 6a.2: ac_online() - Mains online=0" PASS
fi

rm -rf "$PSU_MOCK/Mains"
if ac_online "$PSU_MOCK"; then
	edge_result "Phase 6a.3: ac_online() - no Mains supply" FAIL
else
	edge_result "Phase 6a.3: ac_online() - no Mains supply" PASS
fi
POWER_SUPPLY="$_SAVE_POWER_SUPPLY"
unset _SAVE_POWER_SUPPLY

# 6c. Frequency-to-channel conversion (sourced from lib/common.sh)
edge_assert_equal "Phase 6c.1: freq 2412 -> channel 1" "$(freq_to_channel 2412)" "1"
edge_assert_equal "Phase 6c.2: freq 2437 -> channel 6" "$(freq_to_channel 2437)" "6"
edge_assert_equal "Phase 6c.3: freq 2462 -> channel 11" "$(freq_to_channel 2462)" "11"
edge_assert_equal "Phase 6c.4: freq 2484 -> channel 14" "$(freq_to_channel 2484)" "14"
edge_assert_equal "Phase 6c.5: freq 5180 -> channel 36" "$(freq_to_channel 5180)" "36"
edge_assert_equal "Phase 6c.6: freq 5240 -> channel 48" "$(freq_to_channel 5240)" "48"
edge_assert_equal "Phase 6c.7: freq 5745 -> channel 149" "$(freq_to_channel 5745)" "149"
edge_assert_equal "Phase 6c.8: no freq -> empty (iw info fallback)" "$(freq_to_channel "")" ""
edge_assert_equal "Phase 6c.9: freq 5700 -> channel 140" "$(freq_to_channel 5700)" "140"
edge_assert_equal "Phase 6c.10: freq 5720 -> channel 144" "$(freq_to_channel 5720)" "144"
edge_assert_equal "Phase 6c.11: freq 5710 -> channel 142" "$(freq_to_channel 5710)" "142"

# 6c.12: Dual-layout channel parsing
CH_LINE_NEW="channel 144 (5720 MHz), width: 20 MHz, center1: 5720 MHz"
CH_LINE_LEGACY="channel 5720 MHz (144), width: 20 MHz, center1: 5720 MHz"
edge_assert_equal "Phase 6c.12: current iw layout parses 144" "$(freq_to_channel "$(parse_channel_from_info_line "$CH_LINE_NEW")")" "144"
edge_assert_equal "Phase 6c.13: legacy iw layout parses 144" "$(freq_to_channel "$(parse_channel_from_info_line "$CH_LINE_LEGACY")")" "144"

SUPPORTED_DEFAULT="1,2,3,4,5,6,7,8,9,10,11,36,40,44,48"

# 6e. fiero-prompt.sh AUTO_PROMPT=false early exit
PROMPT_SCRIPT="/usr/local/bin/fiero-prompt"
if [[ -f "$PROMPT_SCRIPT" ]]; then
	set +e
	AUTO_PROMPT=false "$PROMPT_SCRIPT" 2>/dev/null
	AP_RC=$?
	set -e
	if [[ "$AP_RC" -eq 0 ]]; then
		edge_result "Phase 6e.1: AUTO_PROMPT=false -> fiero-prompt exits 0" PASS
	else
		edge_result "Phase 6e.1: AUTO_PROMPT=false -> fiero-prompt exits 0" FAIL
	fi
else
	edge_result "Phase 6e.1: AUTO_PROMPT=false -> fiero-prompt exits 0" SKIP
fi

# ------------------------------------------------------------------------------
# 7. Credential Config Safety & Installed Library Parity (lib/common.sh)
# ------------------------------------------------------------------------------
# 7b. Credential config safety & permission validation (sourced from lib/common.sh)
if config_safe_value "ValidPass123" && ! config_safe_value 'bad\pass' && ! config_safe_value " leadspace" && ! config_safe_value "trailspace "; then
	edge_result "Phase 7b.1: config_safe_value rejects backslashes and edge spaces" PASS
else
	edge_result "Phase 7b.1: config_safe_value rejects backslashes and edge spaces" FAIL
fi

PERM_TEST_CFG="$EDGE_TMP_DIR/7b-perm.conf"
printf "SSID='Test'\n" >"$PERM_TEST_CFG"
chown root:"$TARGET_USER" "$PERM_TEST_CFG"
chmod 640 "$PERM_TEST_CFG"
if validate_config_permissions "$PERM_TEST_CFG" >/dev/null; then
	edge_result "Phase 7b.2: validate_config_permissions accepts 640 root" PASS
else
	edge_result "Phase 7b.2: validate_config_permissions accepts 640 root" FAIL
fi

chmod 644 "$PERM_TEST_CFG"
if ! validate_config_permissions "$PERM_TEST_CFG" >/dev/null; then
	edge_result "Phase 7b.3: validate_config_permissions rejects world-readable 644" PASS
else
	edge_result "Phase 7b.3: validate_config_permissions rejects world-readable 644" FAIL
fi

# ------------------------------------------------------------------------------
# 8. Config File Edge Cases
# ------------------------------------------------------------------------------
write_config() {
	local f="$1" ssid="$2" pass="$3" iface="$4"
	{
		printf 'SSID=%s\n' "$(shquote "$ssid")"
		printf 'PASSWORD=%s\n' "$(shquote "$pass")"
		printf 'INTERFACE=%s\n' "$(shquote "$iface")"
		printf 'SUPPORTED_CHANNELS=%s\n' "$(shquote "$SUPPORTED_DEFAULT")"
	} >"$f"
}

write_config "$EDGE_TMP_DIR/8a-ok" "Fiero Home" "fieropass123" "wlan0"
# shellcheck disable=SC1091
OK_OUT=$(source "$EDGE_TMP_DIR/8a-ok" && printf '%s|%s|%s' "${SSID:-}" "${PASSWORD:-}" "${INTERFACE:-}") || true
edge_assert_equal "Phase 8a.1: valid config sources without error" "$OK_OUT" "Fiero Home|fieropass123|wlan0"

write_config "$EDGE_TMP_DIR/8a-escaped" "Bob's" "p@ssw0rd" "wlan0"
# shellcheck disable=SC1091
ESC_OUT=$(source "$EDGE_TMP_DIR/8a-escaped" && printf '%s|%s|%s' "${SSID:-}" "${PASSWORD:-}" "${INTERFACE:-}") || true
edge_assert_equal "Phase 8a.2: shquoted config values expand correctly" "$ESC_OUT" "Bob's|p@ssw0rd|wlan0"

# shellcheck disable=SC2016
SSID_SPECIAL='O'"'"'Reilly $HOME `id` hotspot'
write_config "$EDGE_TMP_DIR/8a-special" "$SSID_SPECIAL" 'p@ss w0rd' 'wlan0'
# shellcheck disable=SC1091
SPECIAL_OUT=$(source "$EDGE_TMP_DIR/8a-special" && printf '%s' "${SSID:-}") || true
edge_assert_equal "Phase 8a.3: special chars in SSID source correctly" "$SPECIAL_OUT" "$SSID_SPECIAL"

# 8b. Config file permissions after a mock install
MOCK_CFG="$EDGE_TMP_DIR/mock-install.conf"
write_config "$MOCK_CFG" "Fiero" "hotspotpass" "wlan0"
chown root:"$TARGET_USER" "$MOCK_CFG"
chmod 640 "$MOCK_CFG"
if [[ "$(stat -c %a "$MOCK_CFG")" == "640" ]]; then
	edge_result "Phase 8b.1: config file mode 640" PASS
else
	edge_result "Phase 8b.1: config file mode 640" FAIL
fi
if [[ "$(stat -c %U "$MOCK_CFG")" == "root" ]]; then
	edge_result "Phase 8b.2: config file owned by root" PASS
else
	edge_result "Phase 8b.2: config file owned by root" FAIL
fi

# ------------------------------------------------------------------------------
# 9. CLI Subcommands & Privilege Isolation
# ------------------------------------------------------------------------------
SCRIPT_UNDER_TEST="/usr/local/bin/fiero-hotspot"

# Phase 9 exercises the *installed* copy. If it differs from the repository
# copy, every result below describes old code - say so loudly.
REPO_SCRIPT="$REPO_ROOT/fiero-hotspot.sh"
if [[ -f "$REPO_SCRIPT" ]] && ! cmp -s "$REPO_SCRIPT" "$SCRIPT_UNDER_TEST"; then
	echo "[HARD FAIL] $SCRIPT_UNDER_TEST differs from $REPO_SCRIPT - re-run install.sh to test your changes."
	echo "             Skipping Phase 9: every result below would describe stale code."
	edge_result "Phase 9.0: installed fiero-hotspot matches repository copy" FAIL
	HARD_FAIL=1
	PHASE9_BLOCKED=1
else
	edge_result "Phase 9.0: installed fiero-hotspot matches repository copy" PASS
	PHASE9_BLOCKED=0
fi

if [[ "${PHASE9_BLOCKED:-0}" -eq 0 ]]; then

	run_as_nobody() {
		if command -v setpriv >/dev/null 2>&1; then
			setpriv --reuid="$(id -u nobody)" --regid="$(id -g nobody)" --clear-groups "$@"
		else
			# shellcheck disable=SC2016 # positional args expand inside inner bash -c
			su -s /bin/bash nobody -c '"$1" "$2"' _ "$@"
		fi
	}

	# 9a. Unprivileged execution, bare auto-elevation & error routing
	set +e
	SU_START_OUT=$(run_as_nobody "$SCRIPT_UNDER_TEST" start 2>&1)
	SU_START_RC=$?
	SU_STOP_OUT=$(run_as_nobody "$SCRIPT_UNDER_TEST" stop 2>&1)
	SU_STOP_RC=$?
	SU_STATUS_OUT=$(su - "$TARGET_USER" -c "$SCRIPT_UNDER_TEST status" 2>&1)
	SU_STATUS_RC=$?
	SU_CLIENTS_OUT=$(su - "$TARGET_USER" -c "$SCRIPT_UNDER_TEST clients" 2>&1)
	SU_CLIENTS_RC=$?
	SU_VERSION_OUT=$(su - "$TARGET_USER" -c "$SCRIPT_UNDER_TEST version" 2>&1)
	SU_VERSION_RC=$?
	SU_MODE_OUT=$(su - "$TARGET_USER" -c "$SCRIPT_UNDER_TEST mode" 2>&1)
	SU_MODE_RC=$?
	set -e

	if [[ "$SU_START_RC" -eq 1 ]]; then
		edge_result "Phase 9a.1: unprivileged start -> exit 1" PASS
	else
		edge_result "Phase 9a.1: unprivileged start -> exit 1" FAIL
	fi
	if [[ "$SU_START_OUT" == *"Starting the hotspot requires root"* ]]; then
		edge_result "Phase 9a.2: unprivileged start -> correct error message" PASS
	else
		edge_result "Phase 9a.2: unprivileged start -> correct error message" FAIL
	fi

	if [[ "$SU_STOP_RC" -eq 1 ]]; then
		edge_result "Phase 9a.3: unprivileged stop -> exit 1" PASS
	else
		edge_result "Phase 9a.3: unprivileged stop -> exit 1" FAIL
	fi
	if [[ "$SU_STOP_OUT" == *"Stopping the hotspot requires root"* ]]; then
		edge_result "Phase 9a.4: unprivileged stop -> correct error message" PASS
	else
		edge_result "Phase 9a.4: unprivileged stop -> correct error message" FAIL
	fi

	if [[ "$SU_STATUS_RC" -eq 0 ]] && [[ "$SU_STATUS_OUT" == *"=== Fiero Hotspot Status ==="* ]]; then
		edge_result "Phase 9a.5: bare status as target user -> exit 0 via auto-sudo" PASS
	else
		edge_result "Phase 9a.5: bare status as target user -> exit 0 via auto-sudo" FAIL
	fi
	set +e
	SU_STATUS_DENIED_OUT=$(run_as_nobody "$SCRIPT_UNDER_TEST" status 2>&1)
	SU_STATUS_DENIED_RC=$?
	set -e
	if [[ "$SU_STATUS_DENIED_RC" -eq 1 ]] && [[ "$SU_STATUS_DENIED_OUT" == *"Status requires root"* ]]; then
		edge_result "Phase 9a.6: unprivileged status (nobody) -> exit 1 + error" PASS
	else
		edge_result "Phase 9a.6: unprivileged status (nobody) -> exit 1 + error" FAIL
	fi

	if [[ "$SU_CLIENTS_RC" -eq 1 ]]; then
		edge_result "Phase 9a.7: unprivileged clients -> exit 1" PASS
	else
		edge_result "Phase 9a.7: unprivileged clients -> exit 1" FAIL
	fi
	if [[ "$SU_CLIENTS_OUT" == *"Client listing requires root"* ]]; then
		edge_result "Phase 9a.8: unprivileged clients -> correct error message" PASS
	else
		edge_result "Phase 9a.8: unprivileged clients -> correct error message" FAIL
	fi

	if [[ "$SU_VERSION_RC" -eq 0 ]]; then
		edge_result "Phase 9a.10: unprivileged version -> exit 0" PASS
	else
		edge_result "Phase 9a.10: unprivileged version -> exit 0" FAIL
	fi
	if [[ "$SU_VERSION_OUT" == *"fiero-hotspot v"* ]]; then
		edge_result "Phase 9a.11: unprivileged version -> outputs version string" PASS
	else
		edge_result "Phase 9a.11: unprivileged version -> outputs version string" FAIL
	fi

	if [[ "$SU_MODE_RC" -eq 1 ]]; then
		edge_result "Phase 9a.12: unprivileged mode -> exit 1" PASS
	else
		edge_result "Phase 9a.12: unprivileged mode -> exit 1" FAIL
	fi
	if [[ "$SU_MODE_OUT" == *"Mode toggle requires root"* ]]; then
		edge_result "Phase 9a.13: unprivileged mode -> correct error message" PASS
	else
		edge_result "Phase 9a.13: unprivileged mode -> correct error message" FAIL
	fi

	# Ensure no raw permission denied or flock errors leaked
	SU_ALL_OUTPUT="$SU_START_OUT $SU_STOP_OUT $SU_STATUS_OUT $SU_CLIENTS_OUT $SU_VERSION_OUT"
	if [[ "$SU_ALL_OUTPUT" != *"Permission denied"* ]] && [[ "$SU_ALL_OUTPUT" != *"Bad file descriptor"* ]]; then
		edge_result "Phase 9a.9: no Permission denied or flock errors in unprivileged output" PASS
	else
		edge_result "Phase 9a.9: no Permission denied or flock errors in unprivileged output" FAIL
	fi

	# 9b. CLI dispatcher & help fallbacks
	set +e
	HELP_EMPTY=$("$SCRIPT_UNDER_TEST" 2>&1)
	HELP_EMPTY_RC=$?
	HELP_H=$("$SCRIPT_UNDER_TEST" -h 2>&1)
	HELP_H_RC=$?
	HELP_DOUBLE=$("$SCRIPT_UNDER_TEST" --help 2>&1)
	HELP_DOUBLE_RC=$?
	HELP_WORD=$("$SCRIPT_UNDER_TEST" help 2>&1)
	HELP_WORD_RC=$?
	HELP_BOGUS=$("$SCRIPT_UNDER_TEST" bogus 2>&1)
	HELP_BOGUS_RC=$?
	set -e

	if [[ "$HELP_EMPTY_RC" -eq 0 ]]; then
		edge_result "Phase 9b.1: no arguments -> exit 0" PASS
	else
		edge_result "Phase 9b.1: no arguments -> exit 0" FAIL
	fi
	if [[ "$HELP_H_RC" -eq 0 ]]; then
		edge_result "Phase 9b.2: -h flag -> exit 0" PASS
	else
		edge_result "Phase 9b.2: -h flag -> exit 0" FAIL
	fi
	if [[ "$HELP_DOUBLE_RC" -eq 0 ]]; then
		edge_result "Phase 9b.3: --help flag -> exit 0" PASS
	else
		edge_result "Phase 9b.3: --help flag -> exit 0" FAIL
	fi
	if [[ "$HELP_WORD_RC" -eq 0 ]]; then
		edge_result "Phase 9b.4: 'help' subcommand -> exit 0" PASS
	else
		edge_result "Phase 9b.4: 'help' subcommand -> exit 0" FAIL
	fi

	for help_var in HELP_EMPTY HELP_H HELP_DOUBLE HELP_WORD; do
		if [[ "${!help_var}" != *"Usage: fiero-hotspot"* ]]; then
			edge_result "Phase 9b.5: all help paths print usage" FAIL
			break
		fi
	done
	if [[ "$HELP_EMPTY" == *"Usage: fiero-hotspot"* ]] && [[ "$HELP_H" == *"Usage: fiero-hotspot"* ]] &&
		[[ "$HELP_DOUBLE" == *"Usage: fiero-hotspot"* ]] && [[ "$HELP_WORD" == *"Usage: fiero-hotspot"* ]]; then
		edge_result "Phase 9b.5: all help paths print usage" PASS
	fi

	# 9b-new. version subcommand and aliases
	set +e
	SCRIPT_VERSION=$(grep -m1 '^VERSION=' "$SCRIPT_UNDER_TEST" | cut -d'"' -f2)
	EXPECTED_VERSION="fiero-hotspot v${SCRIPT_VERSION}"
	VER_LONG="$("$SCRIPT_UNDER_TEST" version 2>&1)"
	VER_LONG_RC=$?
	VER_SHORT=$("$SCRIPT_UNDER_TEST" -v 2>&1)
	VER_SHORT_RC=$?
	VER_DASH=$("$SCRIPT_UNDER_TEST" --version 2>&1)
	VER_DASH_RC=$?
	set -e

	if [[ "$VER_LONG_RC" -eq 0 ]]; then
		edge_result "Phase 9b.8: 'version' -> exit 0" PASS
	else
		edge_result "Phase 9b.8: 'version' -> exit 0" FAIL
	fi
	if [[ "$VER_LONG" == "$EXPECTED_VERSION" ]]; then
		edge_result "Phase 9b.9: 'version' -> correct output" PASS
	else
		edge_result "Phase 9b.9: 'version' -> correct output" FAIL
	fi
	if [[ "$VER_SHORT_RC" -eq 0 ]]; then
		edge_result "Phase 9b.10: '-v' flag -> exit 0" PASS
	else
		edge_result "Phase 9b.10: '-v' flag -> exit 0" FAIL
	fi
	if [[ "$VER_SHORT" == "$EXPECTED_VERSION" ]]; then
		edge_result "Phase 9b.11: '-v' flag -> correct output" PASS
	else
		edge_result "Phase 9b.11: '-v' flag -> correct output" FAIL
	fi
	if [[ "$VER_DASH_RC" -eq 0 ]]; then
		edge_result "Phase 9b.12: '--version' flag -> exit 0" PASS
	else
		edge_result "Phase 9b.12: '--version' flag -> exit 0" FAIL
	fi
	if [[ "$VER_DASH" == "$EXPECTED_VERSION" ]]; then
		edge_result "Phase 9b.13: '--version' flag -> correct output" PASS
	else
		edge_result "Phase 9b.13: '--version' flag -> correct output" FAIL
	fi

	# 9b-new2. mode subcommand: config file updates
	CONFIG_BACKUP="$EDGE_TMP_DIR/fiero-hotspot.conf.bak"
	cp -f /etc/fiero-hotspot.conf "$CONFIG_BACKUP" 2>/dev/null || true

	"$SCRIPT_UNDER_TEST" mode auto >/dev/null 2>&1
	MODE_AUTO_VAL=$(grep '^AUTO_PROMPT=' /etc/fiero-hotspot.conf 2>/dev/null | cut -d= -f2)
	if [[ "$MODE_AUTO_VAL" == "'true'" ]] || [[ "$MODE_AUTO_VAL" == "true" ]]; then
		edge_result "Phase 9b.14: 'mode auto' -> AUTO_PROMPT=true in config" PASS
	else
		edge_result "Phase 9b.14: 'mode auto' -> AUTO_PROMPT=true in config" FAIL
	fi

	"$SCRIPT_UNDER_TEST" mode manual >/dev/null 2>&1
	MODE_MAN_VAL=$(grep '^AUTO_PROMPT=' /etc/fiero-hotspot.conf 2>/dev/null | cut -d= -f2)
	if [[ "$MODE_MAN_VAL" == "'false'" ]] || [[ "$MODE_MAN_VAL" == "false" ]]; then
		edge_result "Phase 9b.15: 'mode manual' -> AUTO_PROMPT=false in config" PASS
	else
		edge_result "Phase 9b.15: 'mode manual' -> AUTO_PROMPT=false in config" FAIL
	fi

	"$SCRIPT_UNDER_TEST" mode on >/dev/null 2>&1
	MODE_ON_VAL=$(grep '^AUTO_PROMPT=' /etc/fiero-hotspot.conf 2>/dev/null | cut -d= -f2)
	if [[ "$MODE_ON_VAL" == "'true'" ]] || [[ "$MODE_ON_VAL" == "true" ]]; then
		edge_result "Phase 9b.16: 'mode on' alias -> AUTO_PROMPT=true in config" PASS
	else
		edge_result "Phase 9b.16: 'mode on' alias -> AUTO_PROMPT=true in config" FAIL
	fi

	"$SCRIPT_UNDER_TEST" mode off >/dev/null 2>&1
	MODE_OFF_VAL=$(grep '^AUTO_PROMPT=' /etc/fiero-hotspot.conf 2>/dev/null | cut -d= -f2)
	if [[ "$MODE_OFF_VAL" == "'false'" ]] || [[ "$MODE_OFF_VAL" == "false" ]]; then
		edge_result "Phase 9b.17: 'mode off' alias -> AUTO_PROMPT=false in config" PASS
	else
		edge_result "Phase 9b.17: 'mode off' alias -> AUTO_PROMPT=false in config" FAIL
	fi

	# Restore original config file
	if [[ -n "${CONFIG_BACKUP:-}" && -f "$CONFIG_BACKUP" ]]; then
		cp -f "$CONFIG_BACKUP" /etc/fiero-hotspot.conf 2>/dev/null || true
		rm -f "$CONFIG_BACKUP" 2>/dev/null || true
		CONFIG_BACKUP=""
	fi

	if [[ "$HELP_BOGUS_RC" -eq 1 ]]; then
		edge_result "Phase 9b.6: unknown subcommand -> exit 1" PASS
	else
		edge_result "Phase 9b.6: unknown subcommand -> exit 1" FAIL
	fi
	if [[ "$HELP_BOGUS" == *"[ERR] Unknown action: 'bogus'"* ]]; then
		edge_result "Phase 9b.7: unknown subcommand -> correct error" PASS
	else
		edge_result "Phase 9b.7: unknown subcommand -> correct error" FAIL
	fi

	# 9c. Cleanup trap isolation
	#
	# The previous version of this phase used a marker file under /tmp named
	# /tmp/create_ap.test_trap_cleanup_marker_$$ and asserted it survived. That
	# assertion could never fail: the path does not match is_confdir_path() (no
	# .conf. component), so the real cleanup would never have removed it anyway -
	# and Phase 9 runs before Phase 10 starts a hotspot, so there is nothing to
	# protect in the first place. What is actually worth proving is that a
	# read-only subcommand leaves daemon state untouched, and - crucially - that
	# the measurement is sensitive enough to notice when state does change.
	run_dir_fingerprint() {
		# Phase 9c runs before anything creates /run/fiero-hotspot (that is
		# Phase 10's job), so `find` legitimately fails on a missing directory.
		# Under `set -o pipefail` that non-zero status survives `sort` and
		# aborted the whole harness here via set -e. An empty fingerprint is
		# the correct answer for "no daemon state exists", so swallow it.
		#
		# Size and mtime are part of the fingerprint, not just the names.
		# `stop` creates nothing new once the directory exists: it rewrites
		# `state` and appends a line to `events`. A name-only list compared
		# equal, so the 9c.2 positive control failed on every run after the
		# first - the test was poisoning its own next-run baseline.
		find /run/fiero-hotspot -maxdepth 2 -printf '%p %s %T@\n' 2>/dev/null | sort || true
	}

	FINGERPRINT_BEFORE=$(run_dir_fingerprint)
	for _sub in help bogus status clients version mode doctor; do
		# </dev/null: bare `mode` prompts interactively (read -rp in
		# mode_hotspot) and would block forever on the harness's inherited
		# stdin. EOF makes read fail -> "No change." -> still read-only,
		# which is what 9c.1 needs.
		"$SCRIPT_UNDER_TEST" "$_sub" >/dev/null 2>&1 </dev/null || true
	done
	if [[ "$(run_dir_fingerprint)" == "$FINGERPRINT_BEFORE" ]]; then
		edge_result "Phase 9c.1: read-only subcommands leave /run/fiero-hotspot untouched" PASS
	else
		edge_result "Phase 9c.1: read-only subcommands leave /run/fiero-hotspot untouched" FAIL
	fi

	# Positive control. `stop` writes state and the stop flag, so the fingerprint
	# must differ. If it does not, 9c.1 is measuring nothing and would pass
	# forever - which is exactly the bug this control exists to prevent.
	FINGERPRINT_BEFORE=$(run_dir_fingerprint)
	"$SCRIPT_UNDER_TEST" stop >/dev/null 2>&1 || true
	if [[ "$(run_dir_fingerprint)" != "$FINGERPRINT_BEFORE" ]]; then
		edge_result "Phase 9c.2: control - stop does change /run/fiero-hotspot" PASS
	else
		edge_result "Phase 9c.2: control - stop does change /run/fiero-hotspot" FAIL
	fi

	# 9d. Service status output format check
	set +e
	STATUS_ROOT_OUT=$("$SCRIPT_UNDER_TEST" status 2>&1)
	STATUS_ROOT_RC=$?
	set -e

	if [[ "$STATUS_ROOT_RC" -eq 0 ]]; then
		edge_result "Phase 9d.1: status as root -> exit 0" PASS
	else
		edge_result "Phase 9d.1: status as root -> exit 0" FAIL
	fi

	if [[ "$STATUS_ROOT_OUT" == *"Service"* ]] && [[ "$STATUS_ROOT_OUT" == *":"* ]]; then
		edge_result "Phase 9d.2: status output contains Service field" PASS
	else
		edge_result "Phase 9d.2: status output contains Service field" FAIL
	fi

	if [[ "$STATUS_ROOT_OUT" == *"Mode"* ]] && [[ "$STATUS_ROOT_OUT" == *":"* ]]; then
		edge_result "Phase 9d.4: status output contains Mode field" PASS
	else
		edge_result "Phase 9d.4: status output contains Mode field" FAIL
	fi

	# Count occurrences of "inactive" in status output
	INACTIVE_COUNT=$(printf '%s\n' "$STATUS_ROOT_OUT" | grep -c "inactive" || true)
	if [[ "$INACTIVE_COUNT" -le 1 ]]; then
		edge_result "Phase 9d.3: no duplicate inactive in status output" PASS
	else
		edge_result "Phase 9d.3: no duplicate inactive in status output" FAIL
	fi

fi # end of PHASE9_BLOCKED guard

# ==============================================================================
# 10. Lifecycle Startup Benchmark
# ==============================================================================
STARTUP_SUCCESS=false
STARTUP_TIME_MS=0
VIRTUAL_IFACE=""
STARTUP_SKIPPED=false

SUPPORTED_CHANNELS="${SUPPORTED_CHANNELS:-1,2,3,4,5,6,7,8,9,10,11,36,40,44,48,149,153,157,161,165}"

CURRENT_CHANNEL=""
if get_channel "$INTERFACE"; then
	CURRENT_CHANNEL="$CH"
fi

if [[ -z "$CURRENT_CHANNEL" ]] || [[ ",$SUPPORTED_CHANNELS," != *",$CURRENT_CHANNEL,"* ]]; then
	echo "[WARN] Upstream Wi-Fi on unsupported channel ${CURRENT_CHANNEL:-none}. Lifecycle startup skipped."
	STARTUP_SKIPPED=true
else
	echo "[INFO] Starting fiero-hotspot.service..."
	START_TS=$(date +%s%N)
	systemctl start fiero-hotspot.service

	# Poll every 0.5s for up to 15s
	for _ in $(seq 1 30); do
		AP_IFACE=$(iw dev | awk '$1=="Interface" && $2~/^ap[0-9]+/ {print $2}' | head -n1)
		if [[ -n "$AP_IFACE" ]] && pgrep -f "hostapd.*/tmp/create_ap" >/dev/null 2>&1; then
			END_TS=$(date +%s%N)
			STARTUP_TIME_MS=$(((END_TS - START_TS) / 1000000))
			STARTUP_SUCCESS=true
			VIRTUAL_IFACE="$AP_IFACE"
			echo "[PASS] Service reached operational state in ${STARTUP_TIME_MS} ms (Interface: $VIRTUAL_IFACE)"
			break
		fi
		sleep 0.5
	done

	if [[ "$STARTUP_SUCCESS" != "true" ]]; then
		echo "[FAIL] Service startup timed out (15s threshold exceeded)."
	fi
fi

# ------------------------------------------------------------------------------
# 11. Resource Footprint Snapshot
# ------------------------------------------------------------------------------
RESOURCE_SNAPSHOT=""
if [[ "$STARTUP_SUCCESS" == "true" ]]; then
	echo "[INFO] Capturing resource footprint..."
	# shellcheck disable=SC2009
	RESOURCE_SNAPSHOT=$(ps -eo pid,ppid,cmd,%cpu,rss | grep -E "create_ap|hostapd|dnsmasq" | grep -v grep || true)
	echo "$RESOURCE_SNAPSHOT"
	echo "[INFO] Holding active state for 5 seconds..."
	sleep 5
fi

# ------------------------------------------------------------------------------
# 12. Lifecycle Teardown Benchmark
# ------------------------------------------------------------------------------
TEARDOWN_SUCCESS=false
TEARDOWN_TIME_MS=0

if [[ "$STARTUP_SKIPPED" == "true" ]]; then
	echo "[INFO] Lifecycle teardown skipped because startup was skipped."
	TEARDOWN_SUCCESS=true
else
	echo "[INFO] Stopping fiero-hotspot.service..."
	STOP_TS=$(date +%s%N)
	systemctl stop fiero-hotspot.service

	# Poll every 0.5s for up to 10s
	for _ in $(seq 1 20); do
		REMAINING_IFACE=$(iw dev | awk '$1=="Interface" && $2~/^ap[0-9]+/ {print $2}' | head -n1)
		if [[ -z "$REMAINING_IFACE" ]]; then
			STOP_END_TS=$(date +%s%N)
			TEARDOWN_TIME_MS=$(((STOP_END_TS - STOP_TS) / 1000000))
			TEARDOWN_SUCCESS=true
			echo "[PASS] Service teardown completed in ${TEARDOWN_TIME_MS} ms"
			break
		fi
		sleep 0.5
	done

	if [[ "$TEARDOWN_SUCCESS" != "true" ]]; then
		echo "[FAIL] Service teardown timed out (10s threshold exceeded)."
	fi
fi

# ------------------------------------------------------------------------------
# 13. Post-Execution Logs Harvesting
# ------------------------------------------------------------------------------
echo "[INFO] Collecting system journals, dmesg, and leak audit logs..."

journalctl -u fiero-hotspot.service --no-pager -o short-precise >"$LOG_DIR/02-service-journal-full.log" 2>&1 || true

su "$TARGET_USER" -s /bin/bash -c "journalctl --user -b --no-pager -o short-precise" >"$LOG_DIR/04-user-session-journal.log" 2>&1 ||
	journalctl _UID="$TARGET_UID" -b --no-pager -o short-precise >"$LOG_DIR/04-user-session-journal.log" 2>&1 || true

dmesg -T --color=never >"$LOG_DIR/05-dmesg-full.log" 2>&1 || true

{
	echo "=== ACTIVE PROCESS AUDIT ==="
	# shellcheck disable=SC2009
	ps aux | grep -E "create_ap|hostapd|dnsmasq" | grep -v grep || true
	echo -e "\n=== WIRELESS INTERFACES ==="
	iw dev || true
	echo -e "\n=== IP LINKS ==="
	ip link || true
	echo -e "\n=== TEMPORARY DIRECTORY AUDIT ==="
	ls -la /tmp/create_ap* /tmp/fiero* 2>&1 || true
} >"$LOG_DIR/06-leak-audit.log"

# ------------------------------------------------------------------------------
# 14. Leak Audit & Exit Matrix Evaluation
# ------------------------------------------------------------------------------
HARD_FAIL=0
WARNINGS=0

# Check lingering orphan processes
LINGERING_PIDS=$(pgrep -f "hostapd.*/tmp/create_ap|create_ap|dnsmasq.*/tmp/create_ap" || true)
if [[ -n "$LINGERING_PIDS" ]]; then
	echo "[HARD FAIL] Lingering orphan processes detected: $LINGERING_PIDS"
	HARD_FAIL=1
fi

# Check uncleaned virtual interfaces
LINGERING_IFACES=$(iw dev | awk '$1=="Interface" && $2~/^ap[0-9]+/ {print $2}' || true)
if [[ -n "$LINGERING_IFACES" ]]; then
	echo "[HARD FAIL] Uncleaned virtual interface detected: $LINGERING_IFACES"
	HARD_FAIL=1
fi

# Check lifecycle timeouts. A skipped lifecycle is not a pass: the hotspot was
# never started, so the run is reported INCOMPLETE (exit 2), not PASS.
INCOMPLETE=0
if [[ "$STARTUP_SKIPPED" != "true" ]]; then
	if [[ "$STARTUP_SUCCESS" != "true" ]] || [[ "$TEARDOWN_SUCCESS" != "true" ]]; then
		HARD_FAIL=1
	fi
else
	echo "[INCOMPLETE] Hotspot start/stop was not tested (upstream on unsupported channel ${CURRENT_CHANNEL:-none})."
	echo "             Connect to a network on a supported channel and re-run before calling this a pass."
	INCOMPLETE=1
fi

# Check dmesg for kernel panic or firmware crash traces
# Filter out benign boot-time firmware probe fallbacks (e.g. iwlwifi fallback to older ucode)
DMESG_FAILS=$(grep -Ei "kernel panic|firmware.*fail|call trace" "$LOG_DIR/05-dmesg-full.log" | grep -vEi "firmware: failed to load.*\.ucode" || true)
if [[ -n "$DMESG_FAILS" ]]; then
	echo "[HARD FAIL] Kernel panic or firmware error traces detected in dmesg."
	HARD_FAIL=1
fi

# Notification check (Warning only)
NOTIFICATION_COUNT=$(grep -c "member=Notify" "$LOG_DIR/03-notifications-dbus.raw" 2>/dev/null || true)
if [[ "$NOTIFICATION_COUNT" -eq 0 ]]; then
	echo "[WARNING] No notification signals captured on D-Bus session bus."
	WARNINGS=$((WARNINGS + 1))
fi

# Edge case suite results roll into the exit matrix
if [[ "$EDGE_FAIL" -gt 0 ]]; then
	echo "[HARD FAIL] Edge case tests failed: $EDGE_FAIL failed, $EDGE_PASS passed, $EDGE_SKIP skipped."
	HARD_FAIL=1
fi

# ------------------------------------------------------------------------------
# 15. Summary Report Generation
# ------------------------------------------------------------------------------
if [[ "$STARTUP_SKIPPED" == "true" ]]; then
	SUMMARY_STARTUP="SKIPPED (Unsupported Channel: ${CURRENT_CHANNEL:-none})"
	SUMMARY_TEARDOWN="SKIPPED"
else
	if [[ "$STARTUP_SUCCESS" == "true" ]]; then
		SUMMARY_STARTUP="PASS (${STARTUP_TIME_MS} ms)"
	else
		SUMMARY_STARTUP="FAIL (Timeout)"
	fi
	if [[ "$TEARDOWN_SUCCESS" == "true" ]]; then
		SUMMARY_TEARDOWN="PASS (${TEARDOWN_TIME_MS} ms)"
	else
		SUMMARY_TEARDOWN="FAIL (Timeout)"
	fi
fi
{
	echo "======================================================================"
	echo "                     FIERO HOTSPOT TEST SUMMARY                       "
	echo "======================================================================"
	echo "Execution Timestamp : $(date -Iseconds)"
	echo "Log Directory       : $LOG_DIR"
	echo "Interface           : $INTERFACE"
	echo "Target User (UID)   : $TARGET_USER ($TARGET_UID)"
	echo "----------------------------------------------------------------------"
	echo "Startup Status      : $SUMMARY_STARTUP"
	echo "Teardown Status     : $SUMMARY_TEARDOWN"
	echo "Process Leak Audit  : $([[ -z "$LINGERING_PIDS" ]] && echo "PASS (0 orphans)" || echo "FAIL (Lingering PIDs: $LINGERING_PIDS)")"
	echo "Interface Leak Audit: $([[ -z "$LINGERING_IFACES" ]] && echo "PASS (Clean)" || echo "FAIL (Lingering: $LINGERING_IFACES)")"
	echo "Kernel/Firmware Dmesg: $([[ -z "$DMESG_FAILS" ]] && echo "PASS (No crashes)" || echo "FAIL (Traces found)")"
	echo "D-Bus Notifications : $([[ "$NOTIFICATION_COUNT" -gt 0 ]] && echo "PASS ($NOTIFICATION_COUNT captured)" || echo "WARNING (0 captured / headless session)")"
	echo "Edge Case Tests     : $EDGE_PASS passed / $EDGE_FAIL failed / $EDGE_SKIP skipped"
	echo "----------------------------------------------------------------------"
	if [[ -n "$RESOURCE_SNAPSHOT" ]]; then
		echo "Active Resource Footprint:"
		echo "$RESOURCE_SNAPSHOT"
		echo "----------------------------------------------------------------------"
	fi
	if [[ "$HARD_FAIL" -ne 0 ]]; then
		echo "Final Test Result   : HARD FAIL (Exit 1)"
	elif [[ "$INCOMPLETE" -ne 0 ]]; then
		echo "Final Test Result   : INCOMPLETE - lifecycle not tested (Exit 2)"
	else
		echo "Final Test Result   : PASS (Exit 0)"
	fi
	echo "======================================================================"
} >"$LOG_DIR/summary.txt"

cat "$LOG_DIR/summary.txt"

if [[ "$HARD_FAIL" -ne 0 ]]; then
	exit 1
fi
if [[ "$INCOMPLETE" -ne 0 ]]; then
	exit 2
fi

exit 0

# END OF FILE
