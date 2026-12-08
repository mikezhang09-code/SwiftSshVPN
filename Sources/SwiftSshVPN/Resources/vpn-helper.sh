#!/bin/bash
set -u

HEV_BIN="$1"
SOCKS_PORT="$2"
VPS_IP="$3"
CONTROL_DIR="$4"
APP_PID="$5"
IPV6_TCP_ENABLED="${6:-1}"
BYPASS_CIDR_FILE="${7:-}"
PROXY_CIDR_FILE="${8:-}"
DNS_SERVERS="${9:-1.1.1.1 8.8.8.8}"
[ -z "${DNS_SERVERS// }" ] && DNS_SERVERS="1.1.1.1 8.8.8.8"

STATUS_FILE="$CONTROL_DIR/status"
LOG_FILE="$CONTROL_DIR/helper.log"
CONFIG_FILE="$CONTROL_DIR/hev.yml"
STOP_FILE="$CONTROL_DIR/stop"
# The app touches this (helper `refresh_routes` command) when SSH gets EADDRNOTAVAIL: the bypass
# routes then point at an address object macOS has replaced, even if the address looks unchanged.
REFRESH_FILE="$CONTROL_DIR/refresh_routes"
# The app names another VPS here (helper `move_vps` command) when it fails over. The answer,
# "ADDRESS ok" or "ADDRESS failed", goes to VPS_MOVED_FILE.
VPS_MOVE_FILE="$CONTROL_DIR/vps_move"
VPS_MOVED_FILE="$CONTROL_DIR/vps_moved"

exec >"$LOG_FILE" 2>&1

echo "starting" > "$STATUS_FILE"
echo "[helper] starting utun for VPS=$VPS_IP socks=127.0.0.1:$SOCKS_PORT app_pid=$APP_PID ipv6_tcp=$IPV6_TCP_ENABLED"

UTUN_IF=""
HEV_PID=""
IFACE=""
# IPv4 address of $IFACE when routes were last bound. Rejoining a network can hand out a new
# address behind the same gateway (an iPhone hotspot is always 172.20.10.1); the VPS host route
# must then be rebuilt or every new SSH connection fails with EADDRNOTAVAIL.
IFACE_ADDR=""
GATEWAY=""
GATEWAY6=""
SERVICE=""
ORIG_DNS=""
HAS_ORIG_DNS=0
BYPASS_ADDED=0
BYPASS6_ADDED=0
ROUTES_ADDED=0
IFSCOPE_ROUTES_ADDED=0
DNS_CHANGED=0
ROUTES6_ADDED=0
ROUTES6_LOW_ADDED=0
ROUTES6_HIGH_ADDED=0
IFSCOPE6_ROUTES_ADDED=0
CLEANED=0
TAILSCALE_BIN=""
TAILSCALE_UID="$(/bin/ps -o uid= -p "$APP_PID" 2>/dev/null | /usr/bin/tr -d ' ' || true)"
TAILSCALE_DNS_MANAGED=0
TAILSCALE_EXIT_NODE_MANAGED=0
TAILSCALE_SAVED_EXIT_NODE=""
TAILSCALE_SAVED_EXIT_NODE_IP=""
TAILSCALE_STATE_FILE="${TAILSCALE_STATE_FILE:-/var/run/swiftsshvpn/tailscale_state}"
ACTIVE_BYPASS4_FILE="$CONTROL_DIR/active_bypass4"
ACTIVE_BYPASS6_FILE="$CONTROL_DIR/active_bypass6"
BYPASS_CIDRS_APPLIED=0
PROXY_CIDRS_APPLIED=0

CUR_IFACE=""
CUR_ADDR=""
CUR_GATEWAY=""
CUR_GATEWAY6=""
CUR_SERVICE=""

# bounded SECS COMMAND...: runs the command with its stderr dropped, and gives up on it after
# SECS. Round 18 on the Mac: during a Wi-Fi switch the helper stood still for 105 s between
# deleting the bypass routes and pinning the new gateway. ssh failed with EADDRNOTAVAIL all that
# time, and the app's requests for a rebuild went unanswered. The log could not tell which of the
# commands in between hung, so each that talks to a system service is bounded, and named here
# when it is slow.
bounded() {
    local secs="$1" pid start="$SECONDS" ticks=0
    shift
    "$@" 2>/dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ $((SECONDS - start)) -gt "$secs" ]; then
            # Not waited for: a process stuck in the kernel would hold the helper here again.
            kill -KILL "$pid" 2>/dev/null
            disown "$pid" 2>/dev/null
            echo "[helper] Warning: gave up on a command after $secs s: $*" >&2
            return 124
        fi
        ticks=$((ticks + 1))
        if [ "$ticks" -lt 20 ]; then sleep 0.02; else sleep 0.1; fi
    done
    [ $((SECONDS - start)) -lt 3 ] || echo "[helper] a command took $((SECONDS - start)) s: $*" >&2
    wait "$pid" 2>/dev/null
}

flush_dns_cache() {
    bounded 2 /usr/bin/dscacheutil -flushcache >/dev/null || true
    bounded 2 /usr/bin/killall -HUP mDNSResponder >/dev/null || true
}

resolve_physical_network() {
    local default_info gw ifc phys_pair d6_info gw6 ifc6 svc candidate line

    default_info="$(/sbin/route -n get default 2>/dev/null || true)"
    gw="$(echo "$default_info" | awk '/gateway:/{print $2; exit}')"
    ifc="$(echo "$default_info" | awk '/interface:/{print $2; exit}')"

    # When another tunnel (e.g. Tailscale utun* or our own split utun) holds default,
    # resolve the underlying physical interface & gateway so VPS bypass and DNS target the real NIC.
    if [ -z "${ifc:-}" ] || echo "$ifc" | grep -qE '^(utun|lo|gif|stf|awdl|llw|ppp|ipsec)' || [ -z "${gw:-}" ]; then
        phys_pair="$(/usr/sbin/netstat -rn -f inet 2>/dev/null | awk '$1 == "default" && $4 !~ /^(utun|lo|gif|stf|awdl|llw|ppp|ipsec)/ && $2 ~ /^[0-9]+\./ {print $2 " " $4; exit}')"
        if [ -n "$phys_pair" ]; then
            gw="$(echo "$phys_pair" | awk '{print $1}')"
            ifc="$(echo "$phys_pair" | awk '{print $2}')"
        fi
    fi

    CUR_IFACE="${ifc:-}"
    CUR_GATEWAY="${gw:-}"
    CUR_ADDR=""
    if [ -n "$CUR_IFACE" ]; then
        CUR_ADDR="$(bounded 2 /usr/sbin/ipconfig getifaddr "$CUR_IFACE" || true)"
    fi
    CUR_GATEWAY6=""
    CUR_SERVICE=""

    if [ -n "$CUR_IFACE" ]; then
        d6_info="$(/sbin/route -n get -inet6 -ifscope "$CUR_IFACE" default 2>/dev/null || /sbin/route -n get -inet6 default 2>/dev/null || true)"
        gw6="$(echo "$d6_info" | awk '/gateway:/{print $2; exit}')"
        ifc6="$(echo "$d6_info" | awk '/interface:/{print $2; exit}')"
        if [ -n "${ifc6:-}" ] && [ "$ifc6" != "$CUR_IFACE" ]; then
            gw6="$(/usr/sbin/netstat -rn -f inet6 2>/dev/null | awk -v ifc="$CUR_IFACE" '$1 == "default" && $4 == ifc {print $2; exit}')"
        fi
        CUR_GATEWAY6="${gw6:-}"

        svc=""
        candidate=""
        while IFS= read -r line; do
            if echo "$line" | grep -qE '^\([0-9]+\) '; then
                candidate="$(echo "$line" | sed -E 's/^\([0-9]+\) //')"
            elif echo "$line" | grep -q "Device: $CUR_IFACE)"; then
                svc="$candidate"
                break
            fi
        done < <(bounded 5 /usr/sbin/networksetup -listnetworkserviceorder)
        # No answer in time: the same interface still belongs to the same service. Without a
        # service the original DNS servers would come back while the tunnel is up.
        [ -z "$svc" ] && [ "$CUR_IFACE" = "$IFACE" ] && svc="$SERVICE"
        CUR_SERVICE="$svc"
    fi
}

# The part of resolve_physical_network the watchdog needs every check: interface, gateway and
# address. It runs 3 commands; the full version also runs networksetup and reads every network
# service, about 50 short-lived processes, and round 11 measured the helper's commands at about
# 75 ms of CPU a second while idle. The watchdog calls the full version only when this one sees
# a change (or a refresh is requested), and compares the same three values as before.
resolve_physical_network_quick() {
    local parsed gw ifc phys_pair
    parsed="$(/sbin/route -n get default 2>/dev/null | awk '/gateway:/{g=$2} /interface:/{i=$2} END{print g " " i}')"
    gw="${parsed%% *}"
    ifc="${parsed#* }"
    if [ -z "${ifc:-}" ] || [[ "$ifc" =~ ^(utun|lo|gif|stf|awdl|llw|ppp|ipsec) ]] || [ -z "${gw:-}" ]; then
        phys_pair="$(/usr/sbin/netstat -rn -f inet 2>/dev/null | awk '$1 == "default" && $4 !~ /^(utun|lo|gif|stf|awdl|llw|ppp|ipsec)/ && $2 ~ /^[0-9]+\./ {print $2 " " $4; exit}')"
        if [ -n "$phys_pair" ]; then
            gw="${phys_pair%% *}"
            ifc="${phys_pair#* }"
        fi
    fi
    CUR_IFACE="${ifc:-}"
    CUR_GATEWAY="${gw:-}"
    CUR_ADDR=""
    if [ -n "$CUR_IFACE" ]; then
        CUR_ADDR="$(/usr/sbin/ipconfig getifaddr "$CUR_IFACE" 2>/dev/null || true)"
    fi
}

tailscale_daemon_running() {
    /usr/bin/pgrep -qf '[Tt]ailscale|io\.tailscale\.ipn'
}

find_tailscale_bin() {
    local candidate
    for candidate in \
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale" \
        "/usr/local/bin/tailscale" \
        "/opt/homebrew/bin/tailscale"; do
        if [ -x "$candidate" ]; then
            TAILSCALE_BIN="$candidate"
            return 0
        fi
    done
    candidate="$(PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v tailscale 2>/dev/null || true)"
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
        TAILSCALE_BIN="$candidate"
        return 0
    fi
    return 1
}

_run_with_timeout() {
    local out_file="$1"
    shift
    local pid i=0
    "$@" >"$out_file" 2>/dev/null &
    pid=$!
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 40 ]; do
        sleep 0.1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        sleep 0.1
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        return 124
    fi
    wait "$pid"
}

run_tailscale() {
    local tmp_out rc=1
    [ -n "$TAILSCALE_BIN" ] || return 1
    tmp_out="$(/usr/bin/mktemp "${CONTROL_DIR:-/tmp}/ts.XXXXXX" 2>/dev/null)" || return 1
    if _run_with_timeout "$tmp_out" "$TAILSCALE_BIN" "$@"; then
        rc=0
    elif [ -n "$TAILSCALE_UID" ] && [ "$TAILSCALE_UID" != "0" ]; then
        if _run_with_timeout "$tmp_out" /bin/launchctl asuser "$TAILSCALE_UID" "$TAILSCALE_BIN" "$@"; then
            rc=0
        fi
    fi
    if [ "$rc" -eq 0 ] && [ -s "$tmp_out" ]; then
        /bin/cat "$tmp_out"
    fi
    rm -f "$tmp_out"
    return "$rc"
}

extract_tailscale_exit_node() {
    local prefs_json="$1"
    local val
    val="$(printf '%s\n' "$prefs_json" | /usr/bin/sed -nE 's/^[[:space:]]*"ExitNodeID"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | /usr/bin/head -n 1)"
    if [ -z "$val" ] || [ "$val" = "0" ]; then
        val="$(printf '%s\n' "$prefs_json" | /usr/bin/sed -nE 's/^[[:space:]]*"ExitNodeIP"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | /usr/bin/head -n 1)"
        if [ "$val" = "0.0.0.0" ] || [ "$val" = "::" ]; then
            val=""
        fi
    fi
    printf '%s' "$val"
}

# `tailscale set --exit-node=` accepts only an IP or a MagicDNS name, never the stable node ID
# that `debug prefs` reports (ExitNodeID). This finds the node's Tailscale IPv4 in
# `status --json`, in its Peer entry or in ExitNodeStatus (both list "ID" before "TailscaleIPs").
tailscale_ipv4_for_node() {
    local status_json="$1" node="$2"
    case "$node" in
        "") return 0 ;;
        *[!0-9.]*) ;;
        *) printf '%s' "$node"; return 0 ;;
    esac
    printf '%s\n' "$status_json" | /usr/bin/awk -v want="\"$node\"" '
        /"ID"[[:space:]]*:/ { found = (index($0, want) > 0); inips = 0; next }
        found && /"TailscaleIPs"/ { inips = 1 }
        found && inips && match($0, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/) { print substr($0, RSTART, RLENGTH); exit }
        found && inips && /\]/ { found = 0; inips = 0 }
    '
}

# The Tailscale journal records what this app changed so it can be undone even after a crash:
#   VERSION            journal format
#   OWNER              control directory of the run that made the change
#   SAVED_DNS_MANAGED  1 while MagicDNS is turned off by the app (it set --accept-dns=false)
#   SAVED_EXIT_NODE    exit node the app paused (it set --exit-node= to empty), as Tailscale
#                      reports it (normally the stable node ID)
#   SAVED_EXIT_NODE_IP that node's Tailscale IPv4, used to restore it if the ID cannot be
#                      resolved again at disconnect
# It is loaded into memory at start (load_tailscale_journal), so every later write keeps
# obligations left by an earlier, crashed run instead of overwriting them.
TAILSCALE_JOURNAL_VERSION=3

write_tailscale_state() {
    local dir tmp
    dir="$(/usr/bin/dirname "$TAILSCALE_STATE_FILE")"
    /bin/mkdir -p "$dir" >/dev/null 2>&1 || return 0
    tmp="${TAILSCALE_STATE_FILE}.tmp.$$"
    {
        printf 'VERSION=%s\n' "$TAILSCALE_JOURNAL_VERSION"
        printf 'OWNER=%s\n' "$(/usr/bin/basename "${CONTROL_DIR:-unknown}")"
        printf 'SAVED_DNS_MANAGED=%s\n' "$TAILSCALE_DNS_MANAGED"
        printf 'SAVED_EXIT_NODE=%s\n' "$TAILSCALE_SAVED_EXIT_NODE"
        printf 'SAVED_EXIT_NODE_IP=%s\n' "$TAILSCALE_SAVED_EXIT_NODE_IP"
    } > "$tmp" 2>/dev/null || return 0
    /bin/chmod 600 "$tmp" >/dev/null 2>&1 || true
    /bin/mv -f "$tmp" "$TAILSCALE_STATE_FILE" >/dev/null 2>&1 || true
}

read_tailscale_saved_exit_node() {
    [ -f "$TAILSCALE_STATE_FILE" ] || return 0
    /usr/bin/sed -nE 's/^SAVED_EXIT_NODE=(.*)$/\1/p' "$TAILSCALE_STATE_FILE" 2>/dev/null | /usr/bin/head -n 1
}

read_tailscale_saved_exit_node_ip() {
    [ -f "$TAILSCALE_STATE_FILE" ] || return 0
    /usr/bin/sed -nE 's/^SAVED_EXIT_NODE_IP=(.*)$/\1/p' "$TAILSCALE_STATE_FILE" 2>/dev/null | /usr/bin/head -n 1
}

read_tailscale_saved_dns_managed() {
    [ -f "$TAILSCALE_STATE_FILE" ] || return 0
    /usr/bin/sed -nE 's/^SAVED_DNS_MANAGED=(.*)$/\1/p' "$TAILSCALE_STATE_FILE" 2>/dev/null | /usr/bin/head -n 1
}

# Adopts any unfinished obligations recorded by an earlier run. Called once at start, before
# anything can rewrite the journal from (still empty) in-memory flags.
load_tailscale_journal() {
    local saved_dns saved_exit owner
    [ -f "$TAILSCALE_STATE_FILE" ] || return 0
    saved_dns="$(read_tailscale_saved_dns_managed)"
    saved_exit="$(read_tailscale_saved_exit_node)"
    owner="$(/usr/bin/sed -nE 's/^OWNER=(.*)$/\1/p' "$TAILSCALE_STATE_FILE" 2>/dev/null | /usr/bin/head -n 1)"
    if [ "$saved_dns" = "1" ]; then
        TAILSCALE_DNS_MANAGED=1
    fi
    if [ -n "$saved_exit" ]; then
        TAILSCALE_EXIT_NODE_MANAGED=1
        TAILSCALE_SAVED_EXIT_NODE="$saved_exit"
        TAILSCALE_SAVED_EXIT_NODE_IP="$(read_tailscale_saved_exit_node_ip)"
    fi
    if [ "$TAILSCALE_DNS_MANAGED" -eq 1 ] || [ "$TAILSCALE_EXIT_NODE_MANAGED" -eq 1 ]; then
        echo "[helper] Loaded unfinished Tailscale journal from ${owner:-an earlier run} (magicdns_off=$TAILSCALE_DNS_MANAGED exit_node=${TAILSCALE_SAVED_EXIT_NODE:-none})"
    fi
}

# Removes the journal only when no obligation remains in memory; because the journal is loaded
# at start, memory always includes everything the journal recorded.
clear_tailscale_state_if_idle() {
    if [ "$TAILSCALE_DNS_MANAGED" -eq 0 ] && [ "$TAILSCALE_EXIT_NODE_MANAGED" -eq 0 ]; then
        rm -f "$TAILSCALE_STATE_FILE" >/dev/null 2>&1 || true
    else
        write_tailscale_state
    fi
}

disable_tailscale_magicdns_if_active() {
    local status_json prefs_json prior_dns
    if ! tailscale_daemon_running; then
        return 0
    fi
    if ! find_tailscale_bin; then
        return 0
    fi
    status_json="$(run_tailscale status --json || true)"
    if ! printf '%s\n' "$status_json" | /usr/bin/grep -qE '"BackendState"[[:space:]]*:[[:space:]]*"Running"'; then
        return 0
    fi
    prefs_json="$(run_tailscale debug prefs || true)"
    if printf '%s\n' "$prefs_json" | /usr/bin/grep -qE '^[[:space:]]*"CorpDNS"[[:space:]]*:[[:space:]]*true([[:space:]]*,|[[:space:]]*$)'; then
        if run_tailscale set --accept-dns=false >/dev/null; then
            TAILSCALE_DNS_MANAGED=1
            write_tailscale_state
            echo "[helper] Temporarily disabled Tailscale MagicDNS (--accept-dns=false) to prevent en0 DNS poisoning; will restore on disconnect"
        else
            echo "[helper] Warning: detected active Tailscale MagicDNS but failed to set --accept-dns=false"
        fi
    else
        prior_dns="$(read_tailscale_saved_dns_managed)"
        if [ "$prior_dns" = "1" ] || [ "$TAILSCALE_DNS_MANAGED" -eq 1 ]; then
            TAILSCALE_DNS_MANAGED=1
        else
            echo "[helper] Tailscale MagicDNS already disabled; leaving unchanged"
        fi
    fi
}

restore_tailscale_magicdns() {
    if [ "$TAILSCALE_DNS_MANAGED" -ne 1 ]; then
        if [ "$(read_tailscale_saved_dns_managed)" = "1" ]; then
            TAILSCALE_DNS_MANAGED=1
        else
            return 0
        fi
    fi
    # The CLI path is only known if an earlier step this run looked it up; an obligation
    # inherited from a crashed run reaches here without that.
    if [ -z "$TAILSCALE_BIN" ] && ! find_tailscale_bin; then
        echo "[helper] Warning: Tailscale CLI missing during MagicDNS restoration; keeping journal"
        return 0
    fi
    if run_tailscale set --accept-dns=true >/dev/null; then
        TAILSCALE_DNS_MANAGED=0
        flush_dns_cache
        clear_tailscale_state_if_idle
        echo "[helper] Restored Tailscale MagicDNS (--accept-dns=true)"
    else
        echo "[helper] Warning: failed to restore Tailscale MagicDNS (--accept-dns=true); keeping journal"
    fi
}

pause_tailscale_exit_node_if_active() {
    local status_json prefs_json saved_exit prior_exit
    if ! tailscale_daemon_running; then
        return 0
    fi
    if ! find_tailscale_bin; then
        return 0
    fi
    status_json="$(run_tailscale status --json || true)"
    if ! printf '%s\n' "$status_json" | /usr/bin/grep -qE '"BackendState"[[:space:]]*:[[:space:]]*"Running"'; then
        return 0
    fi
    prefs_json="$(run_tailscale debug prefs || true)"
    saved_exit="$(extract_tailscale_exit_node "$prefs_json")"
    if [ -z "$saved_exit" ]; then
        prior_exit="$(read_tailscale_saved_exit_node)"
        [ -z "$prior_exit" ] && prior_exit="$TAILSCALE_SAVED_EXIT_NODE"
        if [ -n "$prior_exit" ]; then
            TAILSCALE_EXIT_NODE_MANAGED=1
            if [ "$TAILSCALE_SAVED_EXIT_NODE" != "$prior_exit" ]; then
                TAILSCALE_SAVED_EXIT_NODE="$prior_exit"
                TAILSCALE_SAVED_EXIT_NODE_IP="$(read_tailscale_saved_exit_node_ip)"
            fi
            echo "[helper] Inherited unfinished Tailscale Exit Node journal ($prior_exit); will restore on disconnect"
        fi
        return 0
    fi
    if [ -n "$TAILSCALE_SAVED_EXIT_NODE" ] && [ "$TAILSCALE_SAVED_EXIT_NODE" != "$saved_exit" ]; then
        echo "[helper] Tailscale Exit Node is now $saved_exit (journal had $TAILSCALE_SAVED_EXIT_NODE); the user's current choice wins"
    fi
    TAILSCALE_EXIT_NODE_MANAGED=1
    TAILSCALE_SAVED_EXIT_NODE="$saved_exit"
    TAILSCALE_SAVED_EXIT_NODE_IP="$(tailscale_ipv4_for_node "$status_json" "$saved_exit")"
    write_tailscale_state
    if run_tailscale set --exit-node= >/dev/null; then
        sleep 0.25
        echo "[helper] Temporarily paused Tailscale Exit Node ($saved_exit, ip=${TAILSCALE_SAVED_EXIT_NODE_IP:-unknown}) to prevent utun routing conflict; will restore on disconnect"
    else
        TAILSCALE_EXIT_NODE_MANAGED=0
        TAILSCALE_SAVED_EXIT_NODE=""
        TAILSCALE_SAVED_EXIT_NODE_IP=""
        clear_tailscale_state_if_idle
        echo "[helper] Warning: detected active Tailscale Exit Node ($saved_exit) but failed to pause (--exit-node=)"
    fi
}

restore_tailscale_exit_node() {
    local saved_exit="$TAILSCALE_SAVED_EXIT_NODE" prefs_json live_exit status_json target
    if [ "$TAILSCALE_EXIT_NODE_MANAGED" -ne 1 ] || [ -z "$saved_exit" ]; then
        saved_exit="$(read_tailscale_saved_exit_node)"
        [ -n "$saved_exit" ] || return 0
        TAILSCALE_EXIT_NODE_MANAGED=1
        TAILSCALE_SAVED_EXIT_NODE="$saved_exit"
        TAILSCALE_SAVED_EXIT_NODE_IP="$(read_tailscale_saved_exit_node_ip)"
    fi
    if ! find_tailscale_bin; then
        echo "[helper] Warning: Tailscale CLI missing during exit node restoration ($saved_exit); keeping journal"
        return 0
    fi
    prefs_json="$(run_tailscale debug prefs || true)"
    live_exit="$(extract_tailscale_exit_node "$prefs_json")"
    if [ -n "$live_exit" ]; then
        TAILSCALE_EXIT_NODE_MANAGED=0
        TAILSCALE_SAVED_EXIT_NODE=""
        TAILSCALE_SAVED_EXIT_NODE_IP=""
        clear_tailscale_state_if_idle
        echo "[helper] Tailscale Exit Node changed by user during session ($live_exit); preserving user choice"
        return 0
    fi
    # Resolve the node again in case its address changed; fall back to the address saved at pause.
    status_json="$(run_tailscale status --json || true)"
    target="$(tailscale_ipv4_for_node "$status_json" "$saved_exit")"
    [ -n "$target" ] || target="$TAILSCALE_SAVED_EXIT_NODE_IP"
    if [ -z "$target" ]; then
        echo "[helper] Warning: cannot find a Tailscale IP for exit node $saved_exit; keeping journal"
        return 0
    fi
    if run_tailscale set --exit-node="$target" >/dev/null; then
        TAILSCALE_EXIT_NODE_MANAGED=0
        TAILSCALE_SAVED_EXIT_NODE=""
        TAILSCALE_SAVED_EXIT_NODE_IP=""
        clear_tailscale_state_if_idle
        echo "[helper] Restored Tailscale Exit Node $saved_exit (--exit-node=$target)"
    else
        echo "[helper] Warning: failed to restore Tailscale Exit Node $saved_exit (--exit-node=$target); keeping journal"
    fi
}

switch_vps_bypass_route() {
    local target_ifc="$1"
    local target_gw="$2"
    local target_gw6="$3"
    # Always delete + add rather than `route change`: on macOS XNU, `route change`
    # preserves the route's cached source address (`rt_ifa`), so switching subnets on the
    # same interface (e.g. Wi-Fi <-> hotspot on en0) otherwise leaves SSH failing with
    # EADDRNOTAVAIL ("Can't assign requested address").
    if echo "$VPS_IP" | grep -q ":"; then
        /sbin/route -n delete -inet6 -host "$VPS_IP" >/dev/null 2>&1 || true
        if [ -n "$target_gw6" ]; then
            if /sbin/route -n add -inet6 -host "$VPS_IP" "$target_gw6" >/dev/null 2>&1; then
                BYPASS6_ADDED=1
            else
                echo "[helper] Warning: failed to re-add IPv6 VPS bypass route for $VPS_IP via $target_gw6"
            fi
        else
            if /sbin/route -n add -inet6 -host "$VPS_IP" -interface "$target_ifc" >/dev/null 2>&1; then
                BYPASS6_ADDED=1
            else
                echo "[helper] Warning: failed to re-add IPv6 VPS bypass route for $VPS_IP on $target_ifc"
            fi
        fi
    else
        /sbin/route -n delete -host "$VPS_IP" >/dev/null 2>&1 || true
        if [ -n "$target_gw" ]; then
            if /sbin/route -n add -host "$VPS_IP" "$target_gw" >/dev/null 2>&1; then
                BYPASS_ADDED=1
            else
                echo "[helper] Warning: failed to re-add VPS bypass route for $VPS_IP via $target_gw"
            fi
        else
            if /sbin/route -n add -host "$VPS_IP" -interface "$target_ifc" >/dev/null 2>&1; then
                BYPASS_ADDED=1
            else
                echo "[helper] Warning: failed to re-add VPS bypass route for $VPS_IP on $target_ifc"
            fi
        fi
    fi
}

# A network change is noticed as soon as the new gateway and address appear, while macOS is
# still moving the interface's addresses, and the VPS route added at that moment can keep a
# source address that is gone a moment later. SSH then fails with EADDRNOTAVAIL until the route
# is added again. Round 7 on the Mac: the first SSH attempt after the helper's own refresh
# failed that way 31 times out of 34, and the first attempt after a rebuild about a second
# later worked 30 times out of 31. So after a network change the helper adds the VPS route
# once more after ROUTE_FOLLOWUP_DELAY_TICKS watchdog ticks (0.5 s each). The log line differs
# from "network refresh complete" on purpose: that one makes the app start fresh workers.
ROUTE_FOLLOWUP_DELAY_TICKS=2
ROUTE_FOLLOWUP_TICKS=0

tick_vps_route_followup() {
    [ "${ROUTE_FOLLOWUP_TICKS:-0}" -gt 0 ] || return 0
    ROUTE_FOLLOWUP_TICKS=$((ROUTE_FOLLOWUP_TICKS - 1))
    [ "$ROUTE_FOLLOWUP_TICKS" -eq 0 ] || return 0
    switch_vps_bypass_route "$IFACE" "$GATEWAY" "$GATEWAY6"
    echo "[helper] added the VPS route again now that the network change has settled ($IFACE/$GATEWAY)"
}

# configd flushes an interface's ARP entries when another interface comes or goes (a USB iPhone
# plugged in or unplugged) and on wake, with the default route unchanged. Round 12 on the Mac:
# each of 7 times it deleted the gateway's entry, connects to the VPS failed with ENETUNREACH
# within 0.1 to 0.6 s, while `route get` still showed the VPS route up, and kept failing until
# the route was deleted and added again; running ssh workers died on their next write. The
# watchdog does not see this as a network change, so a `route -n monitor` reader signals it
# (SIGUSR1) and the loop re-adds the routes through the gateway at once.
GATEWAY_FILE="$CONTROL_DIR/gateway"
GATEWAY_FLUSHED=0
GATEWAY_WATCH_PID=""

# gateway_flush_events GATEWAY_FILE: reads `route -n monitor` text and prints "flush" when a
# process other than the kernel deletes the cloned (ARP) entry for the gateway named in the
# file, read again at each event. The kernel's own expiry (pid 0) re-resolves by itself and is
# ignored. Also prints "tick" every 200 lines, so the reader can notice that the helper is gone.
gateway_flush_events() {
    /usr/bin/awk -v gwfile="$1" '
        /^RTM_/ {
            pending = ($0 ~ /^RTM_DELETE:/ && $0 ~ /WASCLONED/ && $0 !~ /pid: 0,/)
        }
        pending && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
            pending = 0
            gw = ""
            if ((getline gw < gwfile) > 0 && $1 == gw) { print "flush"; fflush() }
            close(gwfile)
        }
        NR % 200 == 0 { print "tick"; fflush() }
    '
}

start_gateway_watch() {
    local helper_pid=$$
    (
        /sbin/route -n monitor 2>/dev/null | gateway_flush_events "$GATEWAY_FILE" | while read -r event; do
            kill -0 "$helper_pid" 2>/dev/null || exit 0
            [ "$event" = "flush" ] && kill -USR1 "$helper_pid" 2>/dev/null
        done
    ) &
    GATEWAY_WATCH_PID=$!
}

stop_gateway_watch() {
    [ -n "$GATEWAY_WATCH_PID" ] || return 0
    /usr/bin/pkill -TERM -P "$GATEWAY_WATCH_PID" 2>/dev/null || true
    kill -TERM "$GATEWAY_WATCH_PID" 2>/dev/null || true
    GATEWAY_WATCH_PID=""
}

# Re-adds the routes whose next hop is the gateway: the VPS route first, which carries SSH, then
# the scoped split routes that IP_BOUND_IF sockets use.
refresh_gateway_routes() {
    switch_vps_bypass_route "$IFACE" "$GATEWAY" "$GATEWAY6"
    if [ "$IFSCOPE_ROUTES_ADDED" -eq 1 ] && [ -n "$GATEWAY" ]; then
        /sbin/route -n delete -ifscope "$IFACE" -net 0.0.0.0/1 >/dev/null 2>&1 || true
        /sbin/route -n delete -ifscope "$IFACE" -net 128.0.0.0/1 >/dev/null 2>&1 || true
        /sbin/route -n add -ifscope "$IFACE" -net 0.0.0.0/1 "$GATEWAY" >/dev/null 2>&1 && \
            /sbin/route -n add -ifscope "$IFACE" -net 128.0.0.0/1 "$GATEWAY" >/dev/null 2>&1 || \
            echo "[helper] Warning: failed to re-add -ifscope $IFACE split routes via $GATEWAY"
    fi
}

# Re-adding the routes after a flush comes too late. Round 13: 83 to 728 ms after the flush,
# and workers carrying a download died in that window 5 times out of 7. Round 14: while the
# entry is learned again, every send through the gateway fails at once, whatever the route,
# the gateway itself included. Round 15: an entry pinned with `arp -s` is not cloned, configd
# left it alone through two USB plugs and unplugs, and the VPS stayed reachable throughout.
# So while connected the helper pins the gateway's ARP entry with the hardware address it has
# learned, and checks it every PIN_CHECK_EVERY ticks and after each flush.
# The pin must not outlive the network. After the first flush macOS uses the pin for
# interface-scoped traffic too and learns no entry beside it (rounds 15 and 16b), so a new
# router at the same address cannot be noticed from the ARP table. Instead, the app asks for a
# rebuild (REFRESH_FILE) whenever the Mac returns from having no uplink, as on every Wi-Fi
# switch. That removes the pin and learns the gateway afresh, even when the new network has the
# same gateway and gives the Mac the same address.
PINNED_GATEWAY=""
PINNED_MAC=""
PIN_WARNED=""
PIN_CHECK_EVERY=20
PIN_CHECK_TICKS=0

# arp_mac_for GATEWAY IFACE learned|pinned: reads `arp -n` text and prints the hardware address
# of the gateway's entry on IFACE: a learned one, or the pinned (permanent) one.
arp_mac_for() {
    /usr/bin/awk -v gw="($1)" -v ifc="$2" -v want="$3" '
        $2 == gw && $3 == "at" && $4 ~ /^[0-9a-fA-F]+(:[0-9a-fA-F]+)+$/ && $5 == "on" && $6 == ifc {
            permanent = ($0 ~ / permanent /)
            if ((want == "pinned") == permanent) { print $4; exit }
        }
    '
}

learned_gateway_mac() {
    local iface="$1" gw="$2" mac
    mac=$(/usr/sbin/arp -n "$gw" 2>/dev/null | arp_mac_for "$gw" "$iface" learned)
    # With the pin in place a ping would use the pin and learn nothing.
    if [ -z "$mac" ] && [ "$PINNED_GATEWAY" != "$gw" ]; then
        bounded 2 /sbin/ping -n -c 1 -t 1 -b "$iface" "$gw" >/dev/null || true
        mac=$(/usr/sbin/arp -n "$gw" 2>/dev/null | arp_mac_for "$gw" "$iface" learned)
    fi
    echo "$mac"
}

unpin_gateway_arp() {
    [ -n "$PINNED_GATEWAY" ] || return 0
    local i
    # Both the pin and the learned entry go: after a switch between two phones' hotspots, both
    # at 172.20.10.1, a learned entry left over would name the previous phone.
    for i in 1 2 3; do
        /usr/sbin/arp -d "$PINNED_GATEWAY" >/dev/null 2>&1 || true
        /usr/sbin/arp -n "$PINNED_GATEWAY" 2>/dev/null | /usr/bin/grep -q " at " || break
    done
    echo "[helper] removed the pin on the gateway's ARP entry ($PINNED_GATEWAY)"
    PINNED_GATEWAY=""
    PINNED_MAC=""
}

# pin_gateway_arp IFACE GATEWAY: pins the gateway at its learned hardware address; nothing to do
# when it is pinned there already.
pin_gateway_arp() {
    local iface="$1" gw="$2" mac pinned
    [ -n "$iface" ] && [ -n "$gw" ] || return 0
    mac=$(learned_gateway_mac "$iface" "$gw")
    if [ -z "$mac" ]; then
        if [ "$PINNED_GATEWAY" != "$gw" ] && [ "$PIN_WARNED" != "learn $gw" ]; then
            echo "[helper] could not learn the gateway's hardware address ($gw on $iface); its ARP entry is not pinned"
            PIN_WARNED="learn $gw"
        fi
        return 0
    fi
    [ "$PINNED_GATEWAY" = "$gw" ] && [ "$PINNED_MAC" = "$mac" ] && return 0
    if [ -n "$PINNED_GATEWAY" ]; then
        echo "[helper] the gateway's hardware address changed ($PINNED_GATEWAY at $PINNED_MAC -> $gw at $mac)"
    fi
    unpin_gateway_arp
    # A pin left by an earlier session makes `arp -s` fail; what counts is the entry after it.
    /usr/sbin/arp -s "$gw" "$mac" >/dev/null 2>&1 || true
    pinned=$(/usr/sbin/arp -n "$gw" 2>/dev/null | arp_mac_for "$gw" "$iface" pinned)
    if [ "$pinned" = "$mac" ]; then
        PINNED_GATEWAY="$gw"
        PINNED_MAC="$mac"
        PIN_WARNED=""
        echo "[helper] pinned the gateway's ARP entry ($gw at $mac on $iface) so configd's flushes leave the VPS route working"
    elif [ "$PIN_WARNED" != "pin $gw $mac" ]; then
        echo "[helper] Warning: could not pin the gateway's ARP entry ($gw at $mac on $iface)"
        PIN_WARNED="pin $gw $mac"
    fi
}

# Every PIN_CHECK_EVERY ticks and after each flush: the pin is still there and still right.
check_gateway_pin() {
    if [ -n "$PINNED_GATEWAY" ] && [ -z "$(/usr/sbin/arp -n "$PINNED_GATEWAY" 2>/dev/null | arp_mac_for "$PINNED_GATEWAY" "$IFACE" pinned)" ]; then
        echo "[helper] the pin on the gateway's ARP entry is gone ($PINNED_GATEWAY); pinning it again"
        PINNED_GATEWAY=""
        PINNED_MAC=""
    fi
    pin_gateway_arp "$IFACE" "$GATEWAY"
}

# Points the tunnel at another VPS while utun, its routes and DNS stay as they are, so that
# nothing leaves outside the tunnel while the app fails over to a backup. Before this the app
# stopped the helper first, and on 2026-12-08 the Mac was without the tunnel for 2 min 12 s.
# The route is added again even for the same VPS: a retry often follows a network change. The
# pin stays. Round 20: removing it here left the gateway unknown for 2 to 5 s, and the first ssh
# to the backup failed with "Network is unreachable" in both switches. When the network changed,
# the rebuild in the watchdog loop removes it; the app asks for that during a failover too.
move_vps_route() {
    local target added
    target="$(cat "$VPS_MOVE_FILE" 2>/dev/null)"
    rm -f "$VPS_MOVE_FILE"
    [ -n "$target" ] || return 0
    if [ "$target" != "$VPS_IP" ]; then
        if echo "$VPS_IP" | grep -q ":"; then
            /sbin/route -n delete -inet6 -host "$VPS_IP" >/dev/null 2>&1 || true
        else
            /sbin/route -n delete -host "$VPS_IP" >/dev/null 2>&1 || true
        fi
        echo "[helper] moving the VPS route from $VPS_IP to $target; the tunnel stays up"
    fi
    VPS_IP="$target"
    BYPASS_ADDED=0
    BYPASS6_ADDED=0
    switch_vps_bypass_route "$IFACE" "$GATEWAY" "$GATEWAY6"
    check_gateway_pin
    added=failed
    if [ "$BYPASS_ADDED" -eq 1 ] || [ "$BYPASS6_ADDED" -eq 1 ]; then added=ok; fi
    echo "$target $added" > "$VPS_MOVED_FILE.new"
    /bin/mv -f "$VPS_MOVED_FILE.new" "$VPS_MOVED_FILE"
}

# The DNS servers a network service had before the helper set its own. They are kept in a file,
# one "service<TAB>original<TAB>set by us" line per service, until they are restored. Without it,
# reading the servers a second time before restoring them (the retry after a failed route check,
# or the next connect after a crash) took the helper's own servers for the original ones, and
# disconnecting then "restored" those for good. The setting survives a reboot, so the file is
# not in /var/run.
DNS_JOURNAL_FILE="${DNS_JOURNAL_FILE:-/var/db/swiftsshvpn/dns_journal}"
NETWORKSETUP="${NETWORKSETUP:-/usr/sbin/networksetup}"

# read_service_dns SERVICE: prints its DNS servers on one line, or "Empty" when none are set.
# Fails when the service does not exist.
read_service_dns() {
    local raw
    raw="$(bounded 5 "$NETWORKSETUP" -getdnsservers "$1")" || return 1
    case "$raw" in
        *"There aren't any DNS Servers"*) echo "Empty"; return 0 ;;
    esac
    printf '%s\n' "$raw" | awk '
        NF == 0 { next }
        NF > 1 || $1 !~ /^[0-9a-fA-F:.]+(%[0-9a-zA-Z]+)?$/ { bad = 1; exit }
        { out = out (out == "" ? "" : " ") $1 }
        END { if (bad || out == "") exit 1; print out }
    '
}

# dns_journal_field SERVICE 2|3: prints the saved original (2) or the servers we set (3).
dns_journal_field() {
    [ -f "$DNS_JOURNAL_FILE" ] || return 0
    SVC="$1" awk -F '\t' -v field="$2" '$1 == ENVIRON["SVC"] { print $field; exit }' "$DNS_JOURNAL_FILE"
}

# dns_journal_write SERVICE [ORIGINAL SET]: replaces the service's line, or removes it.
dns_journal_write() {
    local dir tmp
    dir="$(/usr/bin/dirname "$DNS_JOURNAL_FILE")"
    [ -d "$dir" ] || /bin/mkdir -p -m 700 "$dir" 2>/dev/null || return 1
    tmp="$DNS_JOURNAL_FILE.new"
    {
        [ -f "$DNS_JOURNAL_FILE" ] && SVC="$1" awk -F '\t' '$1 != ENVIRON["SVC"]' "$DNS_JOURNAL_FILE"
        [ $# -ge 3 ] && printf '%s\t%s\t%s\n' "$1" "$2" "$3"
        :
    } > "$tmp" 2>/dev/null || return 1
    if [ -s "$tmp" ]; then
        /bin/mv -f "$tmp" "$DNS_JOURNAL_FILE"
    else
        /bin/rm -f "$tmp" "$DNS_JOURNAL_FILE"
    fi
}

# remember_original_dns SERVICE: sets ORIG_DNS. When the service still has the servers an earlier
# call set, the original saved then is kept; otherwise what it has now is the original.
remember_original_dns() {
    local current saved ours
    ours="$(echo $DNS_SERVERS)"
    current="$(read_service_dns "$1")" || current="Empty"
    saved="$(dns_journal_field "$1" 2)"
    if [ -n "$saved" ] && [ "$current" = "$(dns_journal_field "$1" 3)" ]; then
        ORIG_DNS="$saved"
    else
        ORIG_DNS="$current"
    fi
    dns_journal_write "$1" "$ORIG_DNS" "$ours" \
        || echo "[helper] Warning: could not save the original DNS servers of $1"
}

# restore_service_dns SERVICE ORIGINAL: the saved line goes only once the servers read back right.
restore_service_dns() {
    # shellcheck disable=SC2086
    bounded 5 "$NETWORKSETUP" -setdnsservers "$1" $2 >/dev/null || true
    if [ "$(read_service_dns "$1")" = "$2" ]; then
        dns_journal_write "$1" || true
        return 0
    fi
    echo "[helper] Warning: could not restore the DNS servers of $1 ($2); trying again on the next connect"
    return 1
}

# Lines left by a run that ended without restoring. A service that no longer has our servers was
# changed since, and is left alone; one that does not exist now keeps its line.
restore_leftover_dns() {
    [ -s "$DNS_JOURNAL_FILE" ] || return 0
    local entries svc orig ours current
    entries="$(cat "$DNS_JOURNAL_FILE")"
    while IFS=$'\t' read -r svc orig ours; do
        [ -n "$svc" ] && [ -n "$orig" ] || continue
        current="$(read_service_dns "$svc")" || continue
        if [ "$current" = "$ours" ]; then
            restore_service_dns "$svc" "$orig" \
                && echo "[helper] restored the DNS servers of $svc ($orig), left over from an earlier run"
        else
            dns_journal_write "$svc" || true
        fi
    done <<< "$entries"
}

apply_physical_bindings() {
    local mode="${1:-full}" dns_result

    # DNS_CHANGED=1 here means this service still has our servers from an earlier call in this
    # run (a switch between two Wi-Fi networks, or the retry after a failed route check), so the
    # original is known.
    if [ "$DNS_CHANGED" -eq 0 ]; then
        ORIG_DNS=""
        HAS_ORIG_DNS=0
        if [ -n "$SERVICE" ]; then
            remember_original_dns "$SERVICE"
            HAS_ORIG_DNS=1
        fi
    fi

    echo "[helper] iface=$IFACE gateway=${GATEWAY:-none} service=${SERVICE:-none} orig_dns=${ORIG_DNS:-none}"

    # Add VPS bypass host route before redirecting default routes so SSH traffic never loops into utun
    if [ "$mode" != "keep_vps" ]; then
        if echo "$VPS_IP" | grep -q ":"; then
            if [ -n "$GATEWAY6" ]; then
                /sbin/route -n add -inet6 -host "$VPS_IP" "$GATEWAY6" && BYPASS6_ADDED=1
            else
                /sbin/route -n add -inet6 -host "$VPS_IP" -interface "$IFACE" && BYPASS6_ADDED=1
            fi
        else
            if [ -n "$GATEWAY" ]; then
                /sbin/route -n add -host "$VPS_IP" "$GATEWAY" && BYPASS_ADDED=1
            else
                /sbin/route -n add -host "$VPS_IP" -interface "$IFACE" && BYPASS_ADDED=1
            fi
        fi
    fi

    # Keep physical-interface scoped split routes intact so apps binding via IP_BOUND_IF
    # (such as Tailscale NEPacketTunnelProvider) do not hit ENETUNREACH when 0/1 + 128/1 are active.
    if [ -n "$GATEWAY" ]; then
        if /sbin/route -n add -ifscope "$IFACE" -net 0.0.0.0/1 "$GATEWAY" >/dev/null 2>&1 && \
           /sbin/route -n add -ifscope "$IFACE" -net 128.0.0.0/1 "$GATEWAY" >/dev/null 2>&1; then
            IFSCOPE_ROUTES_ADDED=1
        else
            echo "[helper] Warning: failed to add -ifscope $IFACE split routes via $GATEWAY"
        fi
    else
        if /sbin/route -n add -ifscope "$IFACE" -net 0.0.0.0/1 -interface "$IFACE" >/dev/null 2>&1 && \
           /sbin/route -n add -ifscope "$IFACE" -net 128.0.0.0/1 -interface "$IFACE" >/dev/null 2>&1; then
            IFSCOPE_ROUTES_ADDED=1
        else
            echo "[helper] Warning: failed to add -ifscope $IFACE split routes via interface"
        fi
    fi

    if [ -n "$GATEWAY6" ]; then
        if /sbin/route -n add -inet6 -ifscope "$IFACE" -net ::/1 "$GATEWAY6" >/dev/null 2>&1 && \
           /sbin/route -n add -inet6 -ifscope "$IFACE" -net 8000::/1 "$GATEWAY6" >/dev/null 2>&1; then
            IFSCOPE6_ROUTES_ADDED=1
        else
            echo "[helper] Warning: failed to add IPv6 -ifscope $IFACE split routes via $GATEWAY6"
        fi
    fi

    # Prevent mDNSResponder (scoped en0 queries) or any IP_BOUND_IF($IFACE) socket from sending
    # plaintext UDP/53 to public DNS over the physical NIC, which causes GFW DNS poisoning.
    local dns_ip
    for dns_ip in 1.1.1.1 8.8.8.8 1.0.0.1 8.8.4.4 $DNS_SERVERS; do
        /sbin/route -n add -ifscope "$IFACE" -host "$dns_ip" -interface "$IFACE" -reject >/dev/null 2>&1 || \
        /sbin/route -n add -ifscope "$IFACE" -host "$dns_ip" 127.0.0.1 -reject >/dev/null 2>&1 || \
        echo "[helper] Warning: failed to install scoped DNS reject route for $dns_ip on $IFACE"
    done

    if [ -n "$SERVICE" ]; then
        # shellcheck disable=SC2086
        bounded 5 "$NETWORKSETUP" -setdnsservers "$SERVICE" $DNS_SERVERS >/dev/null
        dns_result=$?
        # One that was given up on (124) may have taken effect, so it is restored later too.
        if [ "$dns_result" -eq 0 ] || [ "$dns_result" -eq 124 ]; then
            DNS_CHANGED=1
        fi
        if [ "$dns_result" -ne 0 ]; then
            echo "[helper] Warning: failed to set DNS servers ($DNS_SERVERS) on service $SERVICE"
        fi
        flush_dns_cache
    fi

    apply_bypass_cidrs
}

# ipv4_in_cidr_file IP FILE
# Succeeds when IP falls inside any IPv4 prefix listed in FILE (one per line).
ipv4_in_cidr_file() {
    local ip="$1" file="$2"
    [ -n "$file" ] && [ -s "$file" ] || return 1
    /usr/bin/awk -v ip="$ip" '
        function toint(a,   p) { split(a, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
        BEGIN { target = toint(ip); found = 0 }
        /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ {
            n = split($0, c, "/")
            bits = (n == 2) ? c[2] + 0 : 32
            size = 2 ^ (32 - bits)
            base = int(toint(c[1]) / size) * size
            if (target >= base && target < base + size) { found = 1; exit }
        }
        END { exit(found ? 0 : 1) }
    ' "$file"
}

# ipv6_readiness HAS_V6_NETWORK LOW_ADDED HIGH_ADDED LOOKUP_IF UTUN_IF
# Prints the IPv6 routing state for logs. Fails only when IPv6 could leak around the tunnel:
# the physical network has IPv6 (HAS_V6_NETWORK=1) and either ::/1 or 8000::/1 is missing from
# utun, or a sample IPv6 destination does not resolve to utun. Without IPv6 on the physical
# network nothing can leak, so it is reported as not applicable rather than as a pass.
ipv6_readiness() {
    local has_v6="$1" low="$2" high="$3" lookup_if="$4" utun="$5"
    if [ "$has_v6" != "1" ]; then
        echo "v6 n/a (no IPv6 on the physical network; ::/1=$low 8000::/1=$high)"
        return 0
    fi
    if [ "$low" != "1" ] || [ "$high" != "1" ]; then
        echo "v6 FAIL (::/1=$low 8000::/1=$high; IPv6 would bypass $utun)"
        return 1
    fi
    if [ "$lookup_if" != "$utun" ]; then
        echo "v6 FAIL (2001:4860:4860::8888 -> ${lookup_if:-none}, expected $utun)"
        return 1
    fi
    echo "v6 ok (::/1 + 8000::/1 -> $utun)"
    return 0
}

# Returns 0 when every route is right, 2 when only the VPS route leaves on another interface
# (SSH may fail, but nothing bypasses the tunnel), and 1 when traffic could bypass the tunnel.
verify_full_vpn_routing() {
    local bypass_line traffic_line dns_line ipv6_line
    local bypass_if traffic_if dns_if ipv6_if="" ipv6_state ipv6_ok=0 has_v6=0 traffic_ok=0
    local dns_probe general_probe="" candidate
    if echo "$VPS_IP" | grep -q ":"; then
        bypass_line="$(/sbin/route -n get -inet6 "$VPS_IP" 2>/dev/null || true)"
    else
        bypass_line="$(/sbin/route -n get "$VPS_IP" 2>/dev/null || true)"
    fi
    bypass_if="$(printf '%s\n' "$bypass_line" | awk '/interface:/{print $2; exit}')"

    # Verify a non-DNS public IPv4 address outside the bypass table goes through utun,
    # proving general split routes (0/1 + 128/1) rather than only per-DNS host routes.
    # Candidates inside a configured bypass prefix are meant to leave on the physical
    # interface, so they are skipped rather than reported as failures.
    for candidate in 198.51.100.1 93.184.216.34 151.101.1.69 203.0.113.1; do
        [ "$candidate" = "$VPS_IP" ] && continue
        ipv4_in_cidr_file "$candidate" "${BYPASS_CIDR_FILE:-}" && continue
        general_probe="$candidate"
        break
    done
    if [ -n "$general_probe" ]; then
        traffic_line="$(/sbin/route -n get "$general_probe" 2>/dev/null || true)"
        traffic_if="$(printf '%s\n' "$traffic_line" | awk '/interface:/{print $2; exit}')"
        [ "$traffic_if" = "$UTUN_IF" ] && traffic_ok=1
    else
        traffic_if="skipped (every probe address is bypassed)"
        traffic_ok=1
    fi

    dns_probe="$(echo "$DNS_SERVERS" | awk '{for(i=1;i<=NF;i++) if ($i !~ /:/) {print $i; exit}}')"
    [ -z "$dns_probe" ] && dns_probe="1.1.1.1"
    dns_line="$(/sbin/route -n get "$dns_probe" 2>/dev/null || true)"
    dns_if="$(printf '%s\n' "$dns_line" | awk '/interface:/{print $2; exit}')"

    [ -n "$GATEWAY6" ] && has_v6=1
    if [ "$ROUTES6_LOW_ADDED" -eq 1 ] || [ "$ROUTES6_HIGH_ADDED" -eq 1 ]; then
        ipv6_line="$(/sbin/route -n get -inet6 2001:4860:4860::8888 2>/dev/null || true)"
        ipv6_if="$(printf '%s\n' "$ipv6_line" | awk '/interface:/{print $2; exit}')"
    fi
    if ipv6_state="$(ipv6_readiness "$has_v6" "$ROUTES6_LOW_ADDED" "$ROUTES6_HIGH_ADDED" "$ipv6_if" "$UTUN_IF")"; then
        ipv6_ok=1
    fi

    if [ "$bypass_if" = "$IFACE" ] && [ "$traffic_ok" -eq 1 ] && [ "$dns_if" = "$UTUN_IF" ] && [ "$ipv6_ok" -eq 1 ]; then
        echo "[helper] route verification passed (vps=$VPS_IP->$bypass_if, traffic(${general_probe:-none})->$traffic_if, dns($dns_probe)->$dns_if, $ipv6_state, ipv6_tcp=$IPV6_TCP_ENABLED)"
        return 0
    fi

    echo "[helper] Warning: route verification mismatch (vps=$VPS_IP->${bypass_if:-none} expected=${IFACE:-none}; traffic(${general_probe:-none})->${traffic_if:-none} expected=${UTUN_IF:-none}; dns($dns_probe)->${dns_if:-none}; $ipv6_state)"
    if [ "$traffic_ok" -eq 1 ] && [ "$dns_if" = "$UTUN_IF" ] && [ "$ipv6_ok" -eq 1 ]; then
        return 2
    fi
    return 1
}

# Round 15 on the Mac: during a Wi-Fi switch with a USB iPhone plugged in, the default route was
# on the iPhone (en9) for a moment while the VPS route already resolved to Wi-Fi (en0). Two checks
# 0.25 s apart both failed, the helper exited, and with ssh down too the app gave up and the VPN
# disconnected. So while only the VPS route is wrong, the routes are rebuilt for whatever network
# is there at the next network check, up to ROUTE_SETTLE_MAX times 2 s apart.
ROUTE_SETTLE_MAX=8
ROUTE_SETTLE_CHECKS=0

# may_keep_settling VERIFY_RESULT: succeeds, and counts one more check, while waiting is allowed.
may_keep_settling() {
    [ "$1" -eq 2 ] && [ "$ROUTE_SETTLE_CHECKS" -lt "$ROUTE_SETTLE_MAX" ] || return 1
    ROUTE_SETTLE_CHECKS=$((ROUTE_SETTLE_CHECKS + 1))
}

# Bulk route tool: the helper binary's `--routes` mode writes every prefix through one
# routing socket instead of launching /sbin/route once per prefix.
ROUTE_BATCH_TOOL="${ROUTE_BATCH_TOOL:-$(/usr/bin/dirname "$0")/SwiftSshVPNHelper}"

# bulk_routes_batch add|delete FILE [GATEWAY]
# Returns non-zero only when the tool could not run at all, so callers fall back to the
# per-route path. Partial failures (exit 2) are logged and accepted.
bulk_routes_batch() {
    local op="$1" file="$2" gw="${3:-}" out rc
    [ -x "$ROUTE_BATCH_TOOL" ] || return 1
    if [ -n "$gw" ]; then
        out="$("$ROUTE_BATCH_TOOL" --routes "$op" --file "$file" --gateway "$gw" 2>&1)"
        rc=$?
    else
        out="$("$ROUTE_BATCH_TOOL" --routes "$op" --file "$file" 2>&1)"
        rc=$?
    fi
    [ -n "$out" ] && echo "[helper] $out"
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]
}

apply_bypass_cidrs() {
    : > "$ACTIVE_BYPASS4_FILE"
    : > "$ACTIVE_BYPASS6_FILE"
    BYPASS_CIDRS_APPLIED=0
    [ -n "$BYPASS_CIDR_FILE" ] && [ -s "$BYPASS_CIDR_FILE" ] || return 0

    local cidr count4=0 count6=0
    while IFS= read -r cidr || [ -n "$cidr" ]; do
        [ -n "$cidr" ] || continue
        case "$cidr" in
            \#*) continue ;;
            *:*)
                [ -n "$GATEWAY6" ] && printf '%s\n' "$cidr" >> "$ACTIVE_BYPASS6_FILE" && count6=$((count6 + 1))
                ;;
            *)
                printf '%s\n' "$cidr" >> "$ACTIVE_BYPASS4_FILE" && count4=$((count4 + 1))
                ;;
        esac
    done < "$BYPASS_CIDR_FILE"

    if [ "$count4" -gt 0 ]; then
        if [ -n "$GATEWAY" ]; then
            if ! bulk_routes_batch add "$ACTIVE_BYPASS4_FILE" "$GATEWAY"; then
                echo "[helper] route batch tool unavailable; adding IPv4 bypass routes one by one"
                /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n add -net {} "$GATEWAY" < "$ACTIVE_BYPASS4_FILE" >/dev/null 2>&1 || true
            fi
        else
            /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n add -net {} -interface "$IFACE" < "$ACTIVE_BYPASS4_FILE" >/dev/null 2>&1 || true
        fi
        BYPASS_CIDRS_APPLIED=1
    fi

    if [ "$count6" -gt 0 ] && [ -n "$GATEWAY6" ]; then
        # Link-local gateways carry a %scope the batch tool does not encode; those fall back.
        if ! bulk_routes_batch add "$ACTIVE_BYPASS6_FILE" "$GATEWAY6"; then
            /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n add -inet6 -net {} "$GATEWAY6" < "$ACTIVE_BYPASS6_FILE" >/dev/null 2>&1 || true
        fi
        BYPASS_CIDRS_APPLIED=1
    fi

    if [ "$BYPASS_CIDRS_APPLIED" -eq 1 ]; then
        echo "[helper] applied split-tunnel bypass routes (v4=$count4, v6=$count6)"
    fi
}

remove_bypass_cidrs() {
    if [ "$BYPASS_CIDRS_APPLIED" -ne 1 ]; then
        return 0
    fi
    if [ -s "$ACTIVE_BYPASS4_FILE" ]; then
        bulk_routes_batch delete "$ACTIVE_BYPASS4_FILE" || \
            /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n delete -net {} < "$ACTIVE_BYPASS4_FILE" >/dev/null 2>&1 || true
    fi
    if [ -s "$ACTIVE_BYPASS6_FILE" ]; then
        bulk_routes_batch delete "$ACTIVE_BYPASS6_FILE" || \
            /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n delete -inet6 -net {} < "$ACTIVE_BYPASS6_FILE" >/dev/null 2>&1 || true
    fi
    : > "$ACTIVE_BYPASS4_FILE"
    : > "$ACTIVE_BYPASS6_FILE"
    BYPASS_CIDRS_APPLIED=0
}

apply_proxy_cidrs() {
    [ -n "$PROXY_CIDR_FILE" ] && [ -s "$PROXY_CIDR_FILE" ] && [ -n "$UTUN_IF" ] || return 0
    local cidr count=0
    while IFS= read -r cidr || [ -n "$cidr" ]; do
        [ -n "$cidr" ] || continue
        case "$cidr" in
            \#*) continue ;;
            *:*)
                /sbin/route -n add -inet6 -net "$cidr" -interface "$UTUN_IF" >/dev/null 2>&1 && count=$((count + 1)) || true
                ;;
            *)
                /sbin/route -n add -net "$cidr" -interface "$UTUN_IF" >/dev/null 2>&1 && count=$((count + 1)) || true
                ;;
        esac
    done < "$PROXY_CIDR_FILE"
    if [ "$count" -gt 0 ]; then
        PROXY_CIDRS_APPLIED=1
        echo "[helper] applied $count explicit proxy CIDR route(s) via $UTUN_IF"
    fi
}

remove_proxy_cidrs() {
    if [ "$PROXY_CIDRS_APPLIED" -ne 1 ] || [ -z "$PROXY_CIDR_FILE" ] || [ ! -s "$PROXY_CIDR_FILE" ]; then
        return 0
    fi
    local cidr
    while IFS= read -r cidr || [ -n "$cidr" ]; do
        [ -n "$cidr" ] || continue
        case "$cidr" in
            \#*) continue ;;
            *:*) /sbin/route -n delete -inet6 -net "$cidr" >/dev/null 2>&1 || true ;;
            *)   /sbin/route -n delete -net "$cidr" >/dev/null 2>&1 || true ;;
        esac
    done < "$PROXY_CIDR_FILE"
    PROXY_CIDRS_APPLIED=0
}

remove_physical_bindings() {
    local mode="${1:-full}"
    local dns_ip
    remove_bypass_cidrs
    if [ -n "$IFACE" ]; then
        for dns_ip in 1.1.1.1 8.8.8.8 1.0.0.1 8.8.4.4 $DNS_SERVERS; do
            /sbin/route -n delete -ifscope "$IFACE" -host "$dns_ip" >/dev/null 2>&1 || true
        done
    fi

    if [ "$IFSCOPE_ROUTES_ADDED" -eq 1 ] && [ -n "$IFACE" ]; then
        /sbin/route -n delete -ifscope "$IFACE" -net 0.0.0.0/1 >/dev/null 2>&1 || true
        /sbin/route -n delete -ifscope "$IFACE" -net 128.0.0.0/1 >/dev/null 2>&1 || true
        IFSCOPE_ROUTES_ADDED=0
    fi

    if [ "$IFSCOPE6_ROUTES_ADDED" -eq 1 ] && [ -n "$IFACE" ]; then
        /sbin/route -n delete -inet6 -ifscope "$IFACE" -net ::/1 >/dev/null 2>&1 || true
        /sbin/route -n delete -inet6 -ifscope "$IFACE" -net 8000::/1 >/dev/null 2>&1 || true
        IFSCOPE6_ROUTES_ADDED=0
    fi

    if [ "$mode" != "keep_vps" ]; then
        if [ "$BYPASS_ADDED" -eq 1 ]; then
            if [ -n "$GATEWAY" ]; then
                /sbin/route -n delete -host "$VPS_IP" "$GATEWAY" >/dev/null 2>&1 || true
            elif [ -n "$IFACE" ]; then
                /sbin/route -n delete -host "$VPS_IP" -interface "$IFACE" >/dev/null 2>&1 || true
            fi
            BYPASS_ADDED=0
        fi

        if [ "$BYPASS6_ADDED" -eq 1 ]; then
            if [ -n "$GATEWAY6" ]; then
                /sbin/route -n delete -inet6 -host "$VPS_IP" "$GATEWAY6" >/dev/null 2>&1 || true
            elif [ -n "$IFACE" ]; then
                /sbin/route -n delete -inet6 -host "$VPS_IP" -interface "$IFACE" >/dev/null 2>&1 || true
            fi
            BYPASS6_ADDED=0
        fi
    fi

    # On a switch within one service (Wi-Fi to Wi-Fi) the servers stay as they are.
    if [ "$DNS_CHANGED" -eq 1 ] && [ "$HAS_ORIG_DNS" -eq 1 ] && [ -n "$SERVICE" ] && \
       ! { [ "$mode" = "keep_vps" ] && [ "$SERVICE" = "$CUR_SERVICE" ]; }; then
        restore_service_dns "$SERVICE" "$ORIG_DNS" || true
        DNS_CHANGED=0
        flush_dns_cache
    fi
}

cleanup() {
    if [ "$CLEANED" -eq 1 ]; then
        return
    fi
    CLEANED=1
    echo "[helper] cleaning up..."
    stop_gateway_watch
    unpin_gateway_arp

    # When hev dies its utun goes with it, and the kernel drops every route bound to that
    # interface. `route ... -interface utunN` then cannot find the interface and falls back to
    # resolving "utunN" as a host name, which stalled each delete for seconds (a hev crash took
    # 20 s to clean up), so only delete those routes while the interface still exists.
    local utun_present=0
    if [ -n "$UTUN_IF" ] && /sbin/ifconfig "$UTUN_IF" >/dev/null 2>&1; then
        utun_present=1
    elif [ -n "$UTUN_IF" ]; then
        echo "[helper] $UTUN_IF is already gone; its routes went with it"
    fi

    if [ "$ROUTES_ADDED" -eq 1 ] && [ "$utun_present" -eq 1 ]; then
        /sbin/route -n delete -net 0.0.0.0/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
        /sbin/route -n delete -net 128.0.0.0/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
    fi

    if [ "$utun_present" -eq 1 ]; then
        [ "$ROUTES6_LOW_ADDED" -eq 1 ] && { /sbin/route -n delete -inet6 -net ::/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true; }
        [ "$ROUTES6_HIGH_ADDED" -eq 1 ] && { /sbin/route -n delete -inet6 -net 8000::/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true; }
    fi

    if [ -n "$UTUN_IF" ]; then
        remove_proxy_cidrs
    fi
    if [ "$utun_present" -eq 1 ]; then
        local dns_ip
        for dns_ip in $DNS_SERVERS; do
            /sbin/route -n delete -host "$dns_ip" -interface "$UTUN_IF" >/dev/null 2>&1 || true
        done
    fi

    remove_physical_bindings

    # Before Tailscale: its CLI can take seconds, the daemon kills this script 3.5 s after asking
    # it to stop, and a hev left running keeps its utun. Tailscale has its own journal.
    if [ -n "$HEV_PID" ] && kill -0 "$HEV_PID" 2>/dev/null; then
        kill -TERM "$HEV_PID" 2>/dev/null || true
        sleep 0.3
        kill -KILL "$HEV_PID" 2>/dev/null || true
    fi
    restore_tailscale_magicdns
    restore_tailscale_exit_node

    echo "stopped" > "$STATUS_FILE"
    echo "[helper] cleanup complete"
}

trap cleanup EXIT INT TERM

load_tailscale_journal
restore_leftover_dns

resolve_physical_network
IFACE="$CUR_IFACE"
IFACE_ADDR="$CUR_ADDR"
GATEWAY="$CUR_GATEWAY"
GATEWAY6="$CUR_GATEWAY6"
SERVICE="$CUR_SERVICE"

if [ -z "$IFACE" ]; then
    echo "error:No active default network interface found" > "$STATUS_FILE"
    exit 1
fi

if [ "$IPV6_TCP_ENABLED" = "1" ] || [ "$IPV6_TCP_ENABLED" = "true" ]; then
    IPV6_TCP_YAML="true"
else
    IPV6_TCP_YAML="false"
fi

HEV_MTU="${HEV_MTU:-8500}"
HEV_MULTI_QUEUE="${HEV_MULTI_QUEUE:-false}"
HEV_TASK_STACK_SIZE="${HEV_TASK_STACK_SIZE:-606208}"
HEV_TCP_BUFFER_SIZE="${HEV_TCP_BUFFER_SIZE:-524288}"
HEV_CONNECT_TIMEOUT="${HEV_CONNECT_TIMEOUT:-15000}"
HEV_RW_TIMEOUT="${HEV_RW_TIMEOUT:-3600000}"
# launchd starts daemons, and so this script and hev, with a soft limit of 256 open files.
# hev holds one descriptor per TCP flow and two per UDP session (DNS included), so a burst
# of DNS retries after a network change can use them all. (The app ends each UDP session
# after 30 s; hev alone would keep it for the whole read-write timeout.) hev's own default
# (65535) is above what macOS accepts (OPEN_MAX, 10240), so its own attempt to raise the
# limit fails; the limit is raised for it here.
HEV_NOFILE="${HEV_NOFILE:-10240}"

cat > "$CONFIG_FILE" << EOF
tunnel:
  name: utun
  mtu: $HEV_MTU
  multi-queue: $HEV_MULTI_QUEUE
  ipv4: 198.18.0.1
  ipv6: 'fc00::1'
  ipv6-tcp: $IPV6_TCP_YAML

socks5:
  port: $SOCKS_PORT
  address: 127.0.0.1
  udp: 'udp'
  pipeline: true

misc:
  task-stack-size: $HEV_TASK_STACK_SIZE
  tcp-buffer-size: $HEV_TCP_BUFFER_SIZE
  connect-timeout: $HEV_CONNECT_TIMEOUT
  read-write-timeout: $HEV_RW_TIMEOUT
  limit-nofile: $HEV_NOFILE
  log-file: $CONTROL_DIR/hev.log
  log-level: warn
EOF

(
    ulimit -n "$HEV_NOFILE" 2>/dev/null \
        || echo "[helper] could not raise hev's open-file limit to $HEV_NOFILE; it stays at $(ulimit -n)"
    exec "$HEV_BIN" "$CONFIG_FILE"
) &
HEV_PID=$!

# Wait for hev-socks5-tunnel to create and configure the utun interface with 198.18.0.1
for _ in $(seq 1 40); do
    if ! kill -0 "$HEV_PID" 2>/dev/null; then
        echo "error:hev-socks5-tunnel exited unexpectedly (see helper.log)" > "$STATUS_FILE"
        exit 1
    fi
    UTUN_IF="$(/sbin/ifconfig | awk '/^utun[0-9]+:/{gsub(":", "", $1); iface=$1} /198\.18\.0\.1/{print iface; exit}')"
    if [ -n "$UTUN_IF" ]; then
        break
    fi
    sleep 0.10
done

if [ -z "$UTUN_IF" ]; then
    echo "error:Timed out waiting for utun interface" > "$STATUS_FILE"
    exit 1
fi

echo "[helper] utun interface up: $UTUN_IF"

disable_tailscale_magicdns_if_active
pause_tailscale_exit_node_if_active
apply_physical_bindings

# Split default routes (0/1 + 128/1) keep the underlying default route intact as a safety net
if /sbin/route -n add -net 0.0.0.0/1 -interface "$UTUN_IF" && \
   /sbin/route -n add -net 128.0.0.0/1 -interface "$UTUN_IF"; then
    ROUTES_ADDED=1
else
    echo "error:Failed to add utun split routes for $UTUN_IF" > "$STATUS_FILE"
    exit 1
fi

local_dns_ip=""
for local_dns_ip in $DNS_SERVERS; do
    /sbin/route -n add -host "$local_dns_ip" -interface "$UTUN_IF" >/dev/null 2>&1 || true
done

# IPv6 is routed into utun even when hev does not carry IPv6 TCP (ipv6_tcp=0): hev then
# fails those connections fast and apps fall back to IPv4, instead of IPv6 leaking around the
# tunnel on the physical interface.
/sbin/route -n add -inet6 -net ::/1 -interface "$UTUN_IF" >/dev/null 2>&1 && ROUTES6_LOW_ADDED=1
/sbin/route -n add -inet6 -net 8000::/1 -interface "$UTUN_IF" >/dev/null 2>&1 && ROUTES6_HIGH_ADDED=1
if [ "$ROUTES6_LOW_ADDED" -eq 1 ] || [ "$ROUTES6_HIGH_ADDED" -eq 1 ]; then
    ROUTES6_ADDED=1
fi
apply_proxy_cidrs
if ! verify_full_vpn_routing; then
    echo "[helper] Retrying Full VPN route verification after repair..."
    sleep 0.25
    switch_vps_bypass_route "$IFACE" "$GATEWAY" "$GATEWAY6"
    /sbin/route -n add -net 0.0.0.0/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
    /sbin/route -n add -net 128.0.0.0/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
    if ! verify_full_vpn_routing; then
        echo "error:Full VPN route verification failed (vps=${VPS_IP}, iface=${IFACE}, utun=${UTUN_IF})" > "$STATUS_FILE"
        exit 1
    fi
fi

echo "running:$UTUN_IF" > "$STATUS_FILE"
echo "[helper] VPN active on $UTUN_IF"

# Watchdog: exit cleanly on stop/app exit/hev exit, and refresh bypass/DNS on network switches.
# It ticks every 0.5 s (it was 0.25 s; each tick starts /bin/sleep) and checks the network every
# NET_CHECK_EVERY ticks, every 2 s as before.
WATCHDOG_TICK=0.5
NET_CHECK_EVERY=4
echo "$GATEWAY" > "$GATEWAY_FILE"
pin_gateway_arp "$IFACE" "$GATEWAY"
trap 'GATEWAY_FLUSHED=1' USR1
start_gateway_watch
NET_CHECK_TICKS=0
FORCE_NET_REFRESH=0
NEXT_ROUTE_FOLLOWUP=0
while true; do
    if [ -f "$STOP_FILE" ]; then
        echo "[helper] stop requested"
        break
    fi
    if ! kill -0 "$APP_PID" 2>/dev/null; then
        echo "[helper] app pid $APP_PID exited; restoring network"
        break
    fi
    if ! kill -0 "$HEV_PID" 2>/dev/null; then
        echo "[helper] hev-socks5-tunnel exited"
        break
    fi

    if [ -f "$REFRESH_FILE" ]; then
        rm -f "$REFRESH_FILE"
        FORCE_NET_REFRESH=1
        NET_CHECK_TICKS="$NET_CHECK_EVERY"
    fi

    if [ -f "$VPS_MOVE_FILE" ]; then
        move_vps_route
        # The network may have changed since the last check; look now.
        NET_CHECK_TICKS="$NET_CHECK_EVERY"
    fi

    if [ "$GATEWAY_FLUSHED" -eq 1 ]; then
        GATEWAY_FLUSHED=0
        # Only when the network is otherwise unchanged (a USB device, a wake on the same
        # network). A real change, or one still settling, goes through the network check below,
        # now rather than at its next turn.
        resolve_physical_network_quick
        if [ -n "$GATEWAY" ] && [ "$CUR_IFACE" = "$IFACE" ] && [ "$CUR_GATEWAY" = "$GATEWAY" ] && [ "$CUR_ADDR" = "$IFACE_ADDR" ]; then
            check_gateway_pin
            if [ "$PINNED_GATEWAY" = "$GATEWAY" ]; then
                # The flush took only the learned, interface-scoped entry, which comes back by
                # itself; re-adding the VPS route would open a gap of its own.
                echo "[helper] the gateway's learned ARP entry on $IFACE was flushed ($GATEWAY); the pin holds"
            else
                refresh_gateway_routes
                echo "[helper] the gateway's ARP entry on $IFACE was flushed ($GATEWAY); added the routes through it again"
            fi
        else
            NET_CHECK_TICKS="$NET_CHECK_EVERY"
        fi
    fi

    tick_vps_route_followup

    PIN_CHECK_TICKS=$((PIN_CHECK_TICKS + 1))
    if [ "$PIN_CHECK_TICKS" -ge "$PIN_CHECK_EVERY" ]; then
        PIN_CHECK_TICKS=0
        check_gateway_pin
    fi

    NET_CHECK_TICKS=$((NET_CHECK_TICKS + 1))
    if [ "$NET_CHECK_TICKS" -ge "$NET_CHECK_EVERY" ]; then
        NET_CHECK_TICKS=0
        resolve_physical_network_quick
        if [ "$FORCE_NET_REFRESH" -eq 1 ] || [ "$CUR_IFACE" != "$IFACE" ] || [ "$CUR_GATEWAY" != "$GATEWAY" ] || [ "$CUR_ADDR" != "$IFACE_ADDR" ]; then
            # Something changed (or a refresh was asked for): read the gateway6 and service too.
            resolve_physical_network
        fi
        # An empty CUR_ADDR means the interface has no address yet (mid-rejoin); wait for it
        # rather than treating it as a change. A requested refresh also waits for an address.
        if [ -n "$CUR_IFACE" ] && [ -n "$CUR_GATEWAY" ] && [ -n "$CUR_ADDR" ] && \
           { [ "$FORCE_NET_REFRESH" -eq 1 ] || [ "$CUR_IFACE" != "$IFACE" ] || [ "$CUR_GATEWAY" != "$GATEWAY" ] || [ "$CUR_ADDR" != "$IFACE_ADDR" ]; }; then
            if [ "$FORCE_NET_REFRESH" -eq 1 ] && [ "$CUR_IFACE" = "$IFACE" ] && [ "$CUR_GATEWAY" = "$GATEWAY" ] && [ "$CUR_ADDR" = "$IFACE_ADDR" ]; then
                if [ "$ROUTE_SETTLE_CHECKS" -gt 0 ]; then
                    echo "[helper] checking the VPS route again ($ROUTE_SETTLE_CHECKS of $ROUTE_SETTLE_MAX, $IFACE/$GATEWAY addr=$CUR_ADDR)"
                else
                    echo "[helper] route rebuild requested by the app ($IFACE/$GATEWAY addr=$CUR_ADDR); refreshing bypass & DNS"
                fi
                NEXT_ROUTE_FOLLOWUP=0
            else
                echo "[helper] network changed ($IFACE/$GATEWAY addr=${IFACE_ADDR:-none} -> $CUR_IFACE/$CUR_GATEWAY addr=$CUR_ADDR); refreshing bypass & DNS"
                NEXT_ROUTE_FOLLOWUP="$ROUTE_FOLLOWUP_DELAY_TICKS"
            fi
            FORCE_NET_REFRESH=0
            # The pin goes before the VPS route moves, on every rebuild, and is set again below.
            # Round 16: the Mac's address changed on the same gateway, the pin was kept, and for
            # 105 s every ssh failed with "Can't assign requested address" through 11 rebuilds,
            # until the user disconnected. Without a pin, three such changes in round 10 recovered
            # in 3 to 11 s.
            unpin_gateway_arp
            # Switch the VPS host route first so SSH packets never loop into utun while bulk routes refresh
            switch_vps_bypass_route "$CUR_IFACE" "$CUR_GATEWAY" "$CUR_GATEWAY6"
            remove_physical_bindings "keep_vps"
            IFACE="$CUR_IFACE"
            IFACE_ADDR="$CUR_ADDR"
            GATEWAY="$CUR_GATEWAY"
            GATEWAY6="$CUR_GATEWAY6"
            SERVICE="$CUR_SERVICE"
            echo "$GATEWAY" > "$GATEWAY_FILE"
            check_gateway_pin
            apply_physical_bindings "keep_vps"
            verify_full_vpn_routing
            VERIFY_RESULT=$?
            if [ "$VERIFY_RESULT" -ne 0 ]; then
                echo "[helper] Retrying network-switch route verification..."
                sleep 0.25
                switch_vps_bypass_route "$IFACE" "$GATEWAY" "$GATEWAY6"
                apply_physical_bindings "keep_vps"
                verify_full_vpn_routing
                VERIFY_RESULT=$?
            fi
            if [ "$VERIFY_RESULT" -eq 0 ]; then
                ROUTE_SETTLE_CHECKS=0
                echo "[helper] network refresh complete ($IFACE/$GATEWAY)"
                ROUTE_FOLLOWUP_TICKS="$NEXT_ROUTE_FOLLOWUP"
            elif may_keep_settling "$VERIFY_RESULT"; then
                echo "[helper] the VPS route does not match the network yet; keeping the tunnel and checking again in 2 s"
                FORCE_NET_REFRESH=1
            else
                echo "error:Route verification failed after network refresh" > "$STATUS_FILE"
                break
            fi
        fi
    fi

    # In the background so that SIGUSR1 (a gateway flush) ends the wait at once.
    sleep "$WATCHDOG_TICK" &
    wait $! 2>/dev/null
done
