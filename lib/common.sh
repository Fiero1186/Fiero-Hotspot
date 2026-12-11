# shellcheck shell=bash
#
# Shared helpers for Fiero-Hotspot (daemon, prompt watcher, installer, harness).
# Installed at /usr/local/lib/fiero-hotspot/common.sh (0644 root:root).

log() {
    local level="$1"
    shift
    if [ "$level" = "ERR" ]; then
        echo "[$level] $*" >&2
    else
        echo "[$level] $*"
    fi
}

shquote() {
    local s="${1:-}"
    s="${s//\'/\'\\\'\'}"
    printf "'%s'\n" "$s"
}

escape_regex() {
    # shellcheck disable=SC2016 # the sed expression is meant to be literal
    printf '%s' "${1:-}" | sed 's/[][\.|$(){}?+*^\\-]/\\&/g'
}

has_non_printable_ascii() {
    printf '%s' "${1:-}" | LC_ALL=C grep -q '[^ -~]'
}

# create_ap parses --config files with a plain `read` (no -r): backslashes
# are dropped and leading/trailing whitespace is trimmed. Only values that
# survive that unchanged can go through the file.
config_safe_value() {
    case "${1:-}" in *\\* | [[:space:]]* | *[[:space:]]) return 1 ;; esac
    return 0
}

valid_unix_username() {
    [[ "${1:-}" =~ ^[a-z_][a-z0-9_-]*\$?$ ]] && id -u "$1" >/dev/null 2>&1
}

_freq_to_channel() {
    local f="${1:-}"
    CH=""
    [[ "$f" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    f=$((10#${f%.*}))
    if [ "$f" -eq 2484 ]; then
        CH=14
    elif [ "$f" -ge 2412 ] && [ "$f" -le 2472 ]; then
        CH=$(((f - 2407) / 5))
    elif [ "$f" -ge 5035 ] && [ "$f" -lt 5950 ]; then
        CH=$(((f - 5000) / 5))
    elif [ "$f" -ge 5955 ] && [ "$f" -le 7115 ]; then
        CH=$(((f - 5950) / 5))
    fi
    [ -n "$CH" ]
}

freq_to_channel() {
    local CH=""
    _freq_to_channel "${1:-}" || true
    printf '%s' "$CH"
}

_parse_channel_from_info_line() {
    local line="${1:-}"
    local -a tokens=()
    local i v next
    FREQ=""
    IFS=$' \t\n' read -ra tokens <<<"$line"
    for ((i = 0; i + 1 < ${#tokens[@]}; i++)); do
        v="${tokens[i]//[()]/}"
        next="${tokens[i + 1]}"
        if [[ "$v" =~ ^[0-9]{4,5}(\.[0-9]+)?$ ]] && [[ "$next" == *MHz* ]]; then
            FREQ="$v"
            return 0
        fi
    done
    return 1
}

parse_channel_from_info_line() {
    local FREQ=""
    if _parse_channel_from_info_line "${1:-}"; then
        printf '%s\n' "$FREQ"
    fi
}

get_channel() {
    local info line found=""
    FREQ=""
    CH=""
    info=$(iw dev "${1:-}" info 2>/dev/null) || true
    [ -n "$info" ] || return 1
    while IFS= read -r line; do
        if [[ "$line" == *"channel "* ]]; then
            found="$line"
            break
        fi
    done <<<"$info"
    [ -n "$found" ] || return 1
    _parse_channel_from_info_line "$found" || return 1
    _freq_to_channel "$FREQ"
}

detect_wifi_interfaces() {
    iw dev 2>/dev/null | awk '$1=="Interface" && $2 !~ /^ap[0-9]+/ {print $2}' || true
}

parse_supported_channels() {
    awk '
        {
            low = tolower($0)
            if (low ~ /\* [0-9]+(\.[0-9]+)? mhz \[[0-9]+\]/ &&
                low !~ /(disabled|no ir|radar detection)/ &&
                match(low, /mhz \[[0-9]+\]/)) {
                ch = substr(low, RSTART + 5, RLENGTH - 6)
                out = (out == "" ? ch : out "," ch)
            }
        }
        END { printf "%s", out }
    ' || true
}

refresh_supported_channels() {
    local iface="${1:-${INTERFACE:-}}" phy="" fresh=""
    [ -n "$iface" ] || return 1
    if [ -r "/sys/class/net/$iface/phy80211/name" ]; then
        IFS= read -r phy <"/sys/class/net/$iface/phy80211/name" 2>/dev/null || true
    fi
    if [ -z "$phy" ]; then
        phy=$(iw dev "$iface" info 2>/dev/null | awk '/wiphy/{print "phy"$2; exit}')
    fi
    if [ -n "$phy" ]; then
        fresh=$(iw phy "$phy" info 2>/dev/null | parse_supported_channels)
    fi
    if [ -n "$fresh" ]; then
        # shellcheck disable=SC2034 # consumed by sourcing scripts
        SUPPORTED_CHANNELS="$fresh"
        return 0
    fi
    return 1
}

ac_online() {
    local base="${1:-/sys/class/power_supply}"
    local supply type_val online_val
    if [ -n "${POWER_SUPPLY:-}" ] && [ -f "$base/$POWER_SUPPLY/online" ]; then
        IFS= read -r online_val <"$base/$POWER_SUPPLY/online" 2>/dev/null || online_val=""
        [ "$online_val" = "1" ] && return 0
    fi
    local restore_nullglob=0
    shopt -q nullglob || restore_nullglob=1
    shopt -s nullglob
    for supply in "$base"/*; do
        if [ -f "$supply/type" ] && [ -f "$supply/online" ]; then
            IFS= read -r type_val <"$supply/type" 2>/dev/null || type_val=""
            case "$type_val" in
            Mains | USB)
                IFS= read -r online_val <"$supply/online" 2>/dev/null || online_val=""
                if [ "$online_val" = "1" ]; then
                    [ "$restore_nullglob" -eq 1 ] && shopt -u nullglob
                    return 0
                fi
                ;;
            esac
        fi
    done
    [ "$restore_nullglob" -eq 1 ] && shopt -u nullglob
    return 1
}

# Returns 0 when root-owned with mode 640 or 600; 1 on unsafe perms/owner
# (printing "perms|owner"); 2 when missing.
validate_config_permissions() {
    local cfg="$1" stat_out conf_perms="" conf_owner=""
    [ -f "$cfg" ] || return 2
    stat_out=$(stat -c '%a|%U' "$cfg" 2>/dev/null || true)
    if [ -n "$stat_out" ]; then
        conf_perms="${stat_out%%|*}"
        conf_owner="${stat_out#*|}"
    fi
    if [ "$conf_owner" != "root" ] || { [ "$conf_perms" != "640" ] && [ "$conf_perms" != "600" ]; }; then
        printf '%s|%s\n' "${conf_perms:-unknown}" "${conf_owner:-unknown}"
        return 1
    fi
    return 0
}
