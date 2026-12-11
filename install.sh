#!/bin/bash
set -e

UPDATE_MODE=0
for arg in "$@"; do
    case "$arg" in
        --update) UPDATE_MODE=1 ;;
        -h | --help)
            echo "Usage: sudo ./install.sh [--update]"
            echo ""
            echo "  --update  Refresh installed scripts, unit, udev rule, and sudoers"
            echo "            non-interactively while keeping an existing config."
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Usage: sudo ./install.sh [--update]" >&2
            exit 1
            ;;
    esac
done

if [ "$EUID" -ne 0 ]; then
    echo "Please run this installer with sudo."
    exit 1
fi

# Static PATH: root must never resolve binaries from caller-controlled dirs
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

# Secret-bearing files (config with WPA passphrase, sudoers drop-in) must never
# be world-readable, even for the instant between creation and chmod.
umask 077

echo "=== Fiero Hotspot Installer ==="

# ---------------------------------------------------------
# 1. DEPENDENCY AUDIT (Distro-Aware)
# ---------------------------------------------------------
REQUIRED_CMDS=("create_ap" "hostapd" "dnsmasq" "iw" "ip" "iptables" "notify-send" "pgrep" "pkill" "flock" "visudo")
MISSING_CMDS=()

for cmd in "${REQUIRED_CMDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        MISSING_CMDS+=("$cmd")
    fi
done

if [ ${#MISSING_CMDS[@]} -ne 0 ]; then
    echo "Error: Missing required dependencies:"
    for cmd in "${MISSING_CMDS[@]}"; do
        echo "  - $cmd"
    done
    echo ""

    # Map generic binaries to distro-specific package names
    PKGS_ARCH=""
    PKGS_DEB=""
    PKGS_RPM=""
    NEED_AUR_CREATE_AP=0
    for cmd in "${MISSING_CMDS[@]}"; do
        case "$cmd" in
            notify-send) PKGS_ARCH+="libnotify "; PKGS_DEB+="libnotify-bin "; PKGS_RPM+="libnotify " ;;
            pgrep|pkill) PKGS_ARCH+="procps-ng "; PKGS_DEB+="procps ";      PKGS_RPM+="procps-ng " ;;
            flock)       PKGS_ARCH+="util-linux "; PKGS_DEB+="util-linux "; PKGS_RPM+="util-linux " ;;
            ip)          PKGS_ARCH+="iproute2 ";  PKGS_DEB+="iproute2 ";    PKGS_RPM+="iproute " ;;
            visudo)      PKGS_ARCH+="sudo ";      PKGS_DEB+="sudo ";        PKGS_RPM+="sudo " ;;
            create_ap)   NEED_AUR_CREATE_AP=1 ;;
            *)           PKGS_ARCH+="$cmd ";      PKGS_DEB+="$cmd ";        PKGS_RPM+="$cmd " ;;
        esac
    done

    if [ -f /etc/os-release ]; then
        . /etc/os-release
        echo "To install missing packages, run:"
        # Use ID_LIKE as a fallback if ID is too specific (e.g., garuda -> arch)
        case "${ID_LIKE:-$ID}" in
            *arch*)
                if [ -n "$PKGS_ARCH" ]; then
                    echo "  Official repos: sudo pacman -S $PKGS_ARCH"
                fi
                if [ "$NEED_AUR_CREATE_AP" -eq 1 ]; then
                    echo "  AUR (required): yay -S linux-wifi-hotspot (or paru -S linux-wifi-hotspot)"
                fi
                ;;
            *debian*) if [ -n "$PKGS_DEB" ]; then echo "  sudo apt install $PKGS_DEB"; fi ;;
            *fedora*) if [ -n "$PKGS_RPM" ]; then echo "  sudo dnf install $PKGS_RPM"; fi ;;
            *)        if [ -n "$PKGS_ARCH" ]; then echo "  Please use your package manager to install: $PKGS_ARCH"; fi ;;
        esac
    else
        if [ -n "$PKGS_ARCH" ]; then
            echo "Please use your package manager to install: $PKGS_ARCH"
        fi
    fi

    if [ "$NEED_AUR_CREATE_AP" -eq 1 ] && [[ "${ID_LIKE:-$ID}" != *arch* ]]; then
        echo ""
        echo "  NOTE: 'create_ap' is dead upstream and is not packaged for this distro."
        echo "  Install the maintained fork (provides create_ap):"
        echo "    Debian/Ubuntu: .deb from https://github.com/lakinduakash/linux-wifi-hotspot/releases"
        echo "    Other distros: git clone https://github.com/lakinduakash/linux-wifi-hotspot && sudo make install"
    fi
    exit 1
fi


SRC_DIR=$(cd "$(dirname "$0")" && pwd)
if [ ! -f "$SRC_DIR/lib/common.sh" ]; then
    echo "Error: Shared library missing at $SRC_DIR/lib/common.sh" >&2
    exit 1
fi
# shellcheck source=lib/common.sh
source "$SRC_DIR/lib/common.sh"

CONFIG_PATH="/etc/fiero-hotspot.conf"
SUDOERS_FILE="/etc/sudoers.d/fiero-hotspot"
# sudo ignores sudoers.d files whose name contains a dot, so this temp file
# stays inert until it has been validated and renamed into place.
SUDOERS_TMP="/etc/sudoers.d/.fiero-hotspot.tmp"
CONFIG_TMP="${CONFIG_PATH}.tmp.$$"
UDEV_TMP=""
BACKUP_DIR=""
DEPLOY_COMMITTED=0

DEPLOY_PATHS=(
    "/usr/local/bin/fiero-hotspot"
    "/usr/local/bin/fiero-prompt"
    "/usr/local/lib/fiero-hotspot/common.sh"
    "/etc/systemd/system/fiero-hotspot.service"
    "/etc/udev/rules.d/99-fiero-hotspot.rules"
    "$CONFIG_PATH"
)

cleanup_install() {
    local rc=$?
    set +e
    rm -f "$SUDOERS_TMP" "$CONFIG_TMP"
    if [ -n "$UDEV_TMP" ]; then
        rm -f "$UDEV_TMP"
    fi
    if [ "$DEPLOY_COMMITTED" -eq 0 ] && [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
        local idx p
        for idx in "${!DEPLOY_PATHS[@]}"; do
            p="${DEPLOY_PATHS[$idx]}"
            if [ -f "$BACKUP_DIR/$idx.bak" ]; then
                mkdir -p "$(dirname "$p")" 2>/dev/null || true
                cp -a "$BACKUP_DIR/$idx.bak" "$p" 2>/dev/null || true
            elif [ -f "$BACKUP_DIR/$idx.absent" ]; then
                rm -f "$p" 2>/dev/null || true
            fi
        done
    fi
    [ -n "$BACKUP_DIR" ] && rm -rf "$BACKUP_DIR"
    exit "$rc"
}
trap cleanup_install EXIT

snapshot_deploy_targets() {
    BACKUP_DIR=$(mktemp -d /tmp/fiero-install-backup.XXXXXX)
    local idx p
    for idx in "${!DEPLOY_PATHS[@]}"; do
        p="${DEPLOY_PATHS[$idx]}"
        if [ -f "$p" ]; then
            cp -a "$p" "$BACKUP_DIR/$idx.bak"
        else
            : >"$BACKUP_DIR/$idx.absent"
        fi
    done
}

# Read one value from an existing config without polluting this shell.
conf_get() {
    (
        # shellcheck disable=SC1090
        . "$CONFIG_PATH" >/dev/null 2>&1
        printf '%s' "${!1:-}"
    )
}

# ---------------------------------------------------------
# 2. TARGET USER & EXISTING CONFIGURATION
# ---------------------------------------------------------
TARGET_USER="${SUDO_USER:-}"
KEEP_CONFIG=0

if [ "$UPDATE_MODE" -eq 1 ]; then
    if [ ! -f "$CONFIG_PATH" ]; then
        echo "Error: --update requires an existing configuration at $CONFIG_PATH."
        exit 1
    fi
    KEEP_CONFIG=1
else
    if [ -z "$TARGET_USER" ] || [ "$TARGET_USER" = "root" ]; then
        echo "Error: run the installer with sudo from the desktop user who should get the hotspot prompts,"
        echo "       e.g. 'sudo ./install.sh' - not from a root shell."
        exit 1
    fi
    if [ -f "$CONFIG_PATH" ]; then
        read -rp "Existing configuration found at $CONFIG_PATH. Keep it? [Y/n]: " KEEP_INPUT
        case "${KEEP_INPUT:-Y}" in
            [nN] | [nN][oO]) ;;
            *) KEEP_CONFIG=1 ;;
        esac
    fi
fi

if [ "$KEEP_CONFIG" -eq 1 ]; then
    perm_info=$(validate_config_permissions "$CONFIG_PATH") && perm_rc=0 || perm_rc=$?
    if [ "$perm_rc" -ne 0 ]; then
        echo "Error: Existing config $CONFIG_PATH has unsafe permissions (${perm_info%|*}, owner=${perm_info#*|}). Expected 600 or 640 root:*."
        exit 1
    fi
    existing_user=$(conf_get TARGET_USER)
    if [ -n "$existing_user" ] && valid_unix_username "$existing_user"; then
        TARGET_USER="$existing_user"
    fi
    if [ -z "$TARGET_USER" ] || [ "$TARGET_USER" = "root" ] || ! valid_unix_username "$TARGET_USER"; then
        echo "Error: Could not determine a valid non-root TARGET_USER."
        exit 1
    fi
    AUTO_PROMPT=$(conf_get AUTO_PROMPT)
    AUTO_PROMPT="${AUTO_PROMPT:-true}"
    AUTO_START_ON_TIMEOUT=$(conf_get AUTO_START_ON_TIMEOUT)
    AUTO_START_ON_TIMEOUT="${AUTO_START_ON_TIMEOUT:-true}"
    AUTO_STOP_ON_TIMEOUT=$(conf_get AUTO_STOP_ON_TIMEOUT)
    AUTO_STOP_ON_TIMEOUT="${AUTO_STOP_ON_TIMEOUT:-true}"
    echo "Keeping existing configuration (target user: $TARGET_USER)."
fi
TARGET_UID=$(id -u "$TARGET_USER")

if [ "$KEEP_CONFIG" -eq 0 ]; then
    # ---------------------------------------------------------
    # 3. INTERFACE & HARDWARE DISCOVERY
    # ---------------------------------------------------------
    mapfile -t WIFI_IFACES < <(detect_wifi_interfaces)
    if [ "${#WIFI_IFACES[@]}" -eq 0 ]; then
        echo "Could not detect a Wi-Fi interface."
        exit 1
    elif [ "${#WIFI_IFACES[@]}" -eq 1 ]; then
        INTERFACE="${WIFI_IFACES[0]}"
    else
        echo "Multiple Wi-Fi interfaces found:"
        for i in "${!WIFI_IFACES[@]}"; do
            echo "  $((i + 1))) ${WIFI_IFACES[$i]}"
        done
        while true; do
            read -rp "Which one is connected to the upstream Wi-Fi? [1]: " IFACE_CHOICE
            IFACE_CHOICE="${IFACE_CHOICE:-1}"
            if [[ "$IFACE_CHOICE" =~ ^[0-9]+$ ]] && [ "$IFACE_CHOICE" -ge 1 ] && [ "$IFACE_CHOICE" -le "${#WIFI_IFACES[@]}" ]; then
                INTERFACE="${WIFI_IFACES[$((IFACE_CHOICE - 1))]}"
                break
            fi
            echo "Please enter a number between 1 and ${#WIFI_IFACES[@]}."
        done
    fi

    POWER_SUPPLY=""
    usb_supply=""
    supply_type=""
    restore_nullglob=0
    shopt -q nullglob || restore_nullglob=1
    shopt -s nullglob
    for supply in /sys/class/power_supply/*; do
        [ -f "$supply/type" ] || continue
        supply_type=""
        IFS= read -r supply_type <"$supply/type" 2>/dev/null || true
        case "$supply_type" in
            Mains)
                POWER_SUPPLY="${supply##*/}"
                break
                ;;
            USB)
                if [ -z "$usb_supply" ]; then
                    usb_supply="${supply##*/}"
                fi
                ;;
        esac
    done
    if [ "$restore_nullglob" -eq 1 ]; then
        shopt -u nullglob
    fi
    POWER_SUPPLY="${POWER_SUPPLY:-$usb_supply}"

    if [ -z "$POWER_SUPPLY" ]; then
        echo "Could not detect the AC power supply name."
        exit 1
    fi

    echo "Detected Wi-Fi interface: $INTERFACE"
    echo "Detected power supply: $POWER_SUPPLY"

    # ---------------------------------------------------------
    # 4. RF SPECTRUM DISCOVERY
    # ---------------------------------------------------------
    echo "Discovering supported RF channels for $INTERFACE..."
    SUPPORTED_CHANNELS=""

    if refresh_supported_channels "$INTERFACE"; then
        echo "Safe broadcast channels detected: $SUPPORTED_CHANNELS"
    else
        SUPPORTED_CHANNELS="1,2,3,4,5,6,7,8,9,10,11,36,40,44,48"
        echo "Warning: Could not parse PHY dynamically. Defaulting to safe fallback channels."
    fi

    # ---------------------------------------------------------
    # 5. SSID & PASSPHRASE VALIDATION
    # ---------------------------------------------------------
    echo ""
    read -rp "Enter SSID for the hotspot: " SSID

    if [ -z "$SSID" ]; then
        echo "Error: SSID cannot be empty."
        exit 1
    fi
    if [ "${#SSID}" -gt 32 ]; then
        echo "Error: SSID must be 32 characters or fewer (802.11 limit)."
        exit 1
    fi
    if has_non_printable_ascii "$SSID"; then
        echo "Error: SSID contains non-printable characters."
        exit 1
    fi
    if ! config_safe_value "$SSID"; then
        echo "Error: SSID must not contain a backslash or start/end with a space."
        exit 1
    fi

    while true; do
        read -rsp "Enter password for the hotspot (8-63 chars): " PASSWORD
        echo
        read -rsp "Confirm password: " PASSWORD_CONFIRM
        echo

        if [ "$PASSWORD" != "$PASSWORD_CONFIRM" ]; then
            echo "Error: Passwords do not match. Please try again."
            continue
        fi

        if [ "${#PASSWORD}" -lt 8 ]; then
            echo "Error: Password must be at least 8 characters long (WPA2 requirement). Please try again."
            continue
        fi

        if [ "${#PASSWORD}" -gt 63 ]; then
            echo "Error: Password must be 63 characters or fewer (WPA2 limit). Please try again."
            continue
        fi

        if has_non_printable_ascii "$PASSWORD"; then
            echo "Error: Password may only use printable ASCII characters (WPA2 requirement). Please try again."
            continue
        fi

        if ! config_safe_value "$PASSWORD"; then
            echo "Error: Password must not contain a backslash or start/end with a space (it could not be kept out of the process list). Please try again."
            continue
        fi

        break
    done
    echo

    # ---------------------------------------------------------
    # 5b. AUTO_PROMPT SELECTION
    # ---------------------------------------------------------
    read -rp "Enable automatic hotspot prompt on charger connection? [Y/n]: " AUTO_PROMPT_INPUT
    case "${AUTO_PROMPT_INPUT:-Y}" in
        [nN] | [nN][oO]) AUTO_PROMPT="false" ;;
        *) AUTO_PROMPT="true" ;;
    esac

    # ---------------------------------------------------------
    # 5c. TIMEOUT FALLBACKS
    # ---------------------------------------------------------
    # Only asked when a prompt can actually appear.
    if [ "$AUTO_PROMPT" = "true" ]; then
        read -rp "Start the hotspot if the plugged-in prompt is not answered? [Y/n]: " AUTO_START_INPUT
        case "${AUTO_START_INPUT:-Y}" in
            [nN] | [nN][oO]) AUTO_START_ON_TIMEOUT="false" ;;
            *) AUTO_START_ON_TIMEOUT="true" ;;
        esac
        read -rp "Stop the hotspot if the unplugged prompt is not answered? [Y/n]: " AUTO_STOP_INPUT
        case "${AUTO_STOP_INPUT:-Y}" in
            [nN] | [nN][oO]) AUTO_STOP_ON_TIMEOUT="false" ;;
            *) AUTO_STOP_ON_TIMEOUT="true" ;;
        esac
    else
        AUTO_START_ON_TIMEOUT="true"
        AUTO_STOP_ON_TIMEOUT="true"
    fi

    # ---------------------------------------------------------
    # 6. CONFIGURATION
    # ---------------------------------------------------------
    snapshot_deploy_targets
    cat >"$CONFIG_TMP" <<EOF
SSID=$(shquote "$SSID")
PASSWORD=$(shquote "$PASSWORD")
INTERFACE=$(shquote "$INTERFACE")
POWER_SUPPLY=$(shquote "$POWER_SUPPLY")
SUPPORTED_CHANNELS=$(shquote "$SUPPORTED_CHANNELS")
TARGET_USER=$(shquote "$TARGET_USER")
TARGET_UID=$(shquote "$TARGET_UID")
AUTO_PROMPT=$(shquote "$AUTO_PROMPT")
AUTO_START_ON_TIMEOUT=$(shquote "$AUTO_START_ON_TIMEOUT")
AUTO_STOP_ON_TIMEOUT=$(shquote "$AUTO_STOP_ON_TIMEOUT")
EOF

    chown root:"$TARGET_USER" "$CONFIG_TMP"
    chmod 640 "$CONFIG_TMP"
    mv "$CONFIG_TMP" "$CONFIG_PATH"
    echo "Config written to $CONFIG_PATH (permissions 640)."
fi

# ---------------------------------------------------------
# 7. DEPLOYMENT
# ---------------------------------------------------------
if [ -z "$BACKUP_DIR" ]; then
    snapshot_deploy_targets
fi
install -d -m 755 -o root -g root /usr/local/lib/fiero-hotspot
install -m 644 -o root -g root "$SRC_DIR/lib/common.sh" /usr/local/lib/fiero-hotspot/common.sh
echo "Installed shared library to /usr/local/lib/fiero-hotspot/common.sh (permissions 644)."

install -m 755 -o root -g root "$SRC_DIR/fiero-hotspot.sh" /usr/local/bin/fiero-hotspot
echo "Installed script to /usr/local/bin/fiero-hotspot (permissions 755)."

install -m 755 -o root -g root "$SRC_DIR/fiero-prompt.sh" /usr/local/bin/fiero-prompt
echo "Installed script to /usr/local/bin/fiero-prompt (permissions 755)."

install -m 644 -o root -g root "$SRC_DIR/fiero-hotspot.service" /etc/systemd/system/fiero-hotspot.service
echo "Installed systemd unit to /etc/systemd/system/fiero-hotspot.service"

UDEV_TMP=$(mktemp /tmp/fiero-udev.XXXXXX)
escaped_target=$(printf '%s' "$TARGET_USER" | sed 's/[&/\]/\\&/g')
sed "s/@TARGET_USER@/${escaped_target}/g" "$SRC_DIR/99-fiero-hotspot.rules" >"$UDEV_TMP"
install -d -m 755 -o root -g root /etc/udev/rules.d
install -m 644 -o root -g root "$UDEV_TMP" /etc/udev/rules.d/99-fiero-hotspot.rules
rm -f "$UDEV_TMP"
UDEV_TMP=""
echo "Installed udev rule to /etc/udev/rules.d/99-fiero-hotspot.rules"

# Validate before installing: a broken file in /etc/sudoers.d breaks sudo
# for the whole system.
cat >"$SUDOERS_TMP" <<EOF
$TARGET_USER ALL=(root) NOPASSWD: \\
    /usr/bin/systemctl start fiero-hotspot.service, \\
    /usr/bin/systemctl stop fiero-hotspot.service, \\
    /usr/local/bin/fiero-hotspot start, \\
    /usr/local/bin/fiero-hotspot stop, \\
    /usr/local/bin/fiero-hotspot restart, \\
    /usr/local/bin/fiero-hotspot status
EOF
chmod 440 "$SUDOERS_TMP"
chown root:root "$SUDOERS_TMP"
if ! visudo -cf "$SUDOERS_TMP" >/dev/null; then
    echo "Error: generated sudoers rule failed validation; not installing it."
    exit 1
fi
mv -f "$SUDOERS_TMP" "$SUDOERS_FILE"
echo "Installed sudoers drop-in to $SUDOERS_FILE (permissions 440)."

DEPLOY_COMMITTED=1

udevadm control --reload-rules
systemctl daemon-reload

echo
echo "Installation complete."
if [ "$AUTO_PROMPT" = "true" ]; then
    echo "When the charger is connected/disconnected, a desktop prompt will ask"
    echo "whether to start/stop the hotspot. Unanswered prompts fall back to:"
    echo "  start on plug-in timeout : $AUTO_START_ON_TIMEOUT"
    echo "  stop on unplug timeout   : $AUTO_STOP_ON_TIMEOUT"
    echo "(edit both in $CONFIG_PATH)"
    TEST_CMD="sudo systemctl start fiero-hotspot.service"
else
    echo "Manual mode: use 'fiero-hotspot start' to start and 'fiero-hotspot stop' to stop."
    TEST_CMD="fiero-hotspot start"
fi
echo "You can manually test it with: $TEST_CMD"
echo ""
echo "Hardened systemd unit installed. Inspect exposure with: systemd-analyze security fiero-hotspot.service"

# END OF FILE
