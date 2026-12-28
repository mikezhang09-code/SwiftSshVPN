# Settings for the Mac test scripts (autotest.sh, mac-round.sh), sourced by both.
#
# Reads AUTOTEST_CONFIG (default ~/.config/swiftsshvpn/autotest.conf): one NAME=value per line,
# # for comments; see Scripts/autotest.conf.example. Only the names below are read, and the
# file is read as text, never run. A variable already set in the environment wins, so
#   SWITCH_SSID=Other Scripts/autotest.sh switch
# overrides the file for one run. Written for macOS's bash 3.2.

AUTOTEST_CONFIG="${AUTOTEST_CONFIG:-$HOME/.config/swiftsshvpn/autotest.conf}"
AUTOTEST_SETTINGS="START_SSID SWITCH_SSID START_WIFI_PASSWORD SWITCH_WIFI_PASSWORD UPLOAD_TO UPLOAD_DIR VPS1_PROFILE VPS2_PROFILE VPS1_SSH
SLEEP_SECONDS BIG_MB SMALL_FILES LOSSY_SECONDS ROUND_BRANCH ROUND_TESTS"

load_autotest_config() {
    [ -f "$AUTOTEST_CONFIG" ] || return 0
    local line name value isset
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in ''|'#'*) continue ;; esac
        case "$line" in *=*) ;; *) echo "autotest.conf: ignored (no =): $line" >&2; continue ;; esac
        name="${line%%=*}"; value="${line#*=}"
        name="$(echo "$name" | tr -d ' \t')"
        case " $(echo $AUTOTEST_SETTINGS) " in
            *" $name "*) ;;
            *) echo "autotest.conf: ignored unknown setting: $name" >&2; continue ;;
        esac
        # Spaces around the value, and one pair of quotes around it, are dropped.
        value="$(echo "$value" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        case "$value" in
            \"*\") value="${value#\"}"; value="${value%\"}" ;;
            \'*\') value="${value#\'}"; value="${value%\'}" ;;
        esac
        # $name is one of the names above, so this eval only reads that variable.
        eval "isset=\${$name+x}"
        [ -n "$isset" ] || export "$name=$value"
    done < "$AUTOTEST_CONFIG"
}
load_autotest_config
