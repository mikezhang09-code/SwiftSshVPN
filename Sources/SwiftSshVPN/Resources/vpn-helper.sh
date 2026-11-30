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

exec >"$LOG_FILE" 2>&1

echo "starting" > "$STATUS_FILE"
echo "[helper] starting utun for VPS=$VPS_IP socks=127.0.0.1:$SOCKS_PORT app_pid=$APP_PID ipv6_tcp=$IPV6_TCP_ENABLED"

UTUN_IF=""
HEV_PID=""
IFACE=""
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
IFSCOPE6_ROUTES_ADDED=0
CLEANED=0
TAILSCALE_BIN=""
TAILSCALE_UID="$(/bin/ps -o uid= -p "$APP_PID" 2>/dev/null | /usr/bin/tr -d ' ' || true)"
TAILSCALE_DNS_MANAGED=0
TAILSCALE_EXIT_NODE_MANAGED=0
TAILSCALE_SAVED_EXIT_NODE=""
ACTIVE_BYPASS4_FILE="$CONTROL_DIR/active_bypass4"
ACTIVE_BYPASS6_FILE="$CONTROL_DIR/active_bypass6"
BYPASS_CIDRS_APPLIED=0
PROXY_CIDRS_APPLIED=0

CUR_IFACE=""
CUR_GATEWAY=""
CUR_GATEWAY6=""
CUR_SERVICE=""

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
        done < <(/usr/sbin/networksetup -listnetworkserviceorder 2>/dev/null)
        CUR_SERVICE="$svc"
    fi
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

run_tailscale() {
    local out=""
    [ -n "$TAILSCALE_BIN" ] || return 1
    if out="$("$TAILSCALE_BIN" "$@" 2>/dev/null)"; then
        [ -n "$out" ] && printf '%s\n' "$out"
        return 0
    fi
    if [ -n "$TAILSCALE_UID" ] && [ "$TAILSCALE_UID" != "0" ]; then
        if out="$(/bin/launchctl asuser "$TAILSCALE_UID" "$TAILSCALE_BIN" "$@" 2>/dev/null)"; then
            [ -n "$out" ] && printf '%s\n' "$out"
            return 0
        fi
    fi
    return 1
}

disable_tailscale_magicdns_if_active() {
    local status_json prefs_json
    if ! /usr/bin/pgrep -qf '[Tt]ailscale|io\.tailscale\.ipn'; then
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
            echo "[helper] Temporarily disabled Tailscale MagicDNS (--accept-dns=false) to prevent en0 DNS poisoning; will restore on disconnect"
        else
            echo "[helper] Warning: detected active Tailscale MagicDNS but failed to set --accept-dns=false"
        fi
    else
        echo "[helper] Tailscale MagicDNS already disabled; leaving unchanged"
    fi
}

restore_tailscale_magicdns() {
    if [ "$TAILSCALE_DNS_MANAGED" -ne 1 ]; then
        return 0
    fi
    TAILSCALE_DNS_MANAGED=0
    if run_tailscale set --accept-dns=true >/dev/null; then
        /usr/bin/dscacheutil -flushcache >/dev/null 2>&1 || true
        /usr/bin/killall -HUP mDNSResponder >/dev/null 2>&1 || true
        echo "[helper] Restored Tailscale MagicDNS (--accept-dns=true)"
    else
        echo "[helper] Warning: failed to restore Tailscale MagicDNS (--accept-dns=true)"
    fi
}

pause_tailscale_exit_node_if_active() {
    local status_json prefs_json saved_exit
    if ! /usr/bin/pgrep -qf '[Tt]ailscale|io\.tailscale\.ipn'; then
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
    saved_exit="$(printf '%s\n' "$prefs_json" | /usr/bin/sed -nE 's/^[[:space:]]*"ExitNodeID"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | /usr/bin/head -n 1)"
    if [ -z "$saved_exit" ] || [ "$saved_exit" = "0" ]; then
        saved_exit="$(printf '%s\n' "$prefs_json" | /usr/bin/sed -nE 's/^[[:space:]]*"ExitNodeIP"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | /usr/bin/head -n 1)"
        if [ "$saved_exit" = "0.0.0.0" ] || [ "$saved_exit" = "::" ]; then
            saved_exit=""
        fi
    fi
    if [ -z "$saved_exit" ]; then
        return 0
    fi
    if run_tailscale set --exit-node= >/dev/null; then
        TAILSCALE_EXIT_NODE_MANAGED=1
        TAILSCALE_SAVED_EXIT_NODE="$saved_exit"
        sleep 0.25
        echo "[helper] Temporarily paused Tailscale Exit Node ($saved_exit) to prevent utun routing conflict; will restore on disconnect"
    else
        echo "[helper] Warning: detected active Tailscale Exit Node ($saved_exit) but failed to pause (--exit-node=)"
    fi
}

restore_tailscale_exit_node() {
    local saved_exit="$TAILSCALE_SAVED_EXIT_NODE"
    if [ "$TAILSCALE_EXIT_NODE_MANAGED" -ne 1 ] || [ -z "$saved_exit" ]; then
        return 0
    fi
    TAILSCALE_EXIT_NODE_MANAGED=0
    TAILSCALE_SAVED_EXIT_NODE=""
    if run_tailscale set --exit-node="$saved_exit" >/dev/null; then
        echo "[helper] Restored Tailscale Exit Node (--exit-node=$saved_exit)"
    else
        echo "[helper] Warning: failed to restore Tailscale Exit Node (--exit-node=$saved_exit)"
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

apply_physical_bindings() {
    local mode="${1:-full}"
    local raw_dns

    ORIG_DNS=""
    HAS_ORIG_DNS=0
    if [ -n "$SERVICE" ]; then
        raw_dns="$(/usr/sbin/networksetup -getdnsservers "$SERVICE" 2>/dev/null || true)"
        if echo "$raw_dns" | grep -qi "There aren't any DNS Servers"; then
            ORIG_DNS="Empty"
        else
            ORIG_DNS="$(echo "$raw_dns" | tr '\n' ' ' | xargs)"
            [ -z "$ORIG_DNS" ] && ORIG_DNS="Empty"
        fi
        HAS_ORIG_DNS=1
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
        if /usr/sbin/networksetup -setdnsservers "$SERVICE" $DNS_SERVERS >/dev/null 2>&1; then
            DNS_CHANGED=1
        else
            echo "[helper] Warning: failed to set DNS servers ($DNS_SERVERS) on service $SERVICE"
        fi
        /usr/bin/dscacheutil -flushcache >/dev/null 2>&1 || true
        /usr/bin/killall -HUP mDNSResponder >/dev/null 2>&1 || true
    fi

    apply_bypass_cidrs
}

verify_full_vpn_routing() {
    local bypass_line traffic_line bypass_if traffic_if dns_probe
    if echo "$VPS_IP" | grep -q ":"; then
        bypass_line="$(/sbin/route -n get -inet6 "$VPS_IP" 2>/dev/null || true)"
    else
        bypass_line="$(/sbin/route -n get "$VPS_IP" 2>/dev/null || true)"
    fi
    bypass_if="$(printf '%s\n' "$bypass_line" | awk '/interface:/{print $2; exit}')"

    dns_probe="$(echo "$DNS_SERVERS" | awk '{for(i=1;i<=NF;i++) if ($i !~ /:/) {print $i; exit}}')"
    [ -z "$dns_probe" ] && dns_probe="1.1.1.1"
    traffic_line="$(/sbin/route -n get "$dns_probe" 2>/dev/null || true)"
    traffic_if="$(printf '%s\n' "$traffic_line" | awk '/interface:/{print $2; exit}')"

    if [ "$bypass_if" = "$IFACE" ] && [ "$traffic_if" = "$UTUN_IF" ]; then
        echo "[helper] route verification passed (vps=$VPS_IP->$bypass_if, traffic($dns_probe)->$traffic_if)"
    else
        echo "[helper] Warning: route verification mismatch (vps=$VPS_IP->${bypass_if:-none} expected=${IFACE:-none}; traffic($dns_probe)->${traffic_if:-none} expected=${UTUN_IF:-none})"
    fi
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
            /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n add -net {} "$GATEWAY" < "$ACTIVE_BYPASS4_FILE" >/dev/null 2>&1 || true
        else
            /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n add -net {} -interface "$IFACE" < "$ACTIVE_BYPASS4_FILE" >/dev/null 2>&1 || true
        fi
        BYPASS_CIDRS_APPLIED=1
    fi

    if [ "$count6" -gt 0 ] && [ -n "$GATEWAY6" ]; then
        /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n add -inet6 -net {} "$GATEWAY6" < "$ACTIVE_BYPASS6_FILE" >/dev/null 2>&1 || true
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
        /usr/bin/xargs -P 8 -n 1 -I {} /sbin/route -n delete -net {} < "$ACTIVE_BYPASS4_FILE" >/dev/null 2>&1 || true
    fi
    if [ -s "$ACTIVE_BYPASS6_FILE" ]; then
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

    if [ "$DNS_CHANGED" -eq 1 ] && [ "$HAS_ORIG_DNS" -eq 1 ] && [ -n "$SERVICE" ]; then
        if [ "$ORIG_DNS" = "Empty" ]; then
            /usr/sbin/networksetup -setdnsservers "$SERVICE" Empty >/dev/null 2>&1 || true
        else
            # shellcheck disable=SC2086
            /usr/sbin/networksetup -setdnsservers "$SERVICE" $ORIG_DNS >/dev/null 2>&1 || true
        fi
        DNS_CHANGED=0
        /usr/bin/dscacheutil -flushcache >/dev/null 2>&1 || true
        /usr/bin/killall -HUP mDNSResponder >/dev/null 2>&1 || true
    fi
}

cleanup() {
    if [ "$CLEANED" -eq 1 ]; then
        return
    fi
    CLEANED=1
    echo "[helper] cleaning up..."

    if [ "$ROUTES_ADDED" -eq 1 ] && [ -n "$UTUN_IF" ]; then
        /sbin/route -n delete -net 0.0.0.0/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
        /sbin/route -n delete -net 128.0.0.0/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
    fi

    if [ "$ROUTES6_ADDED" -eq 1 ] && [ -n "$UTUN_IF" ]; then
        /sbin/route -n delete -inet6 -net ::/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
        /sbin/route -n delete -inet6 -net 8000::/1 -interface "$UTUN_IF" >/dev/null 2>&1 || true
    fi

    if [ -n "$UTUN_IF" ]; then
        remove_proxy_cidrs
        local dns_ip
        for dns_ip in $DNS_SERVERS; do
            /sbin/route -n delete -host "$dns_ip" -interface "$UTUN_IF" >/dev/null 2>&1 || true
        done
    fi

    remove_physical_bindings
    restore_tailscale_magicdns
    restore_tailscale_exit_node

    if [ -n "$HEV_PID" ] && kill -0 "$HEV_PID" 2>/dev/null; then
        kill -TERM "$HEV_PID" 2>/dev/null || true
        sleep 0.3
        kill -KILL "$HEV_PID" 2>/dev/null || true
    fi

    echo "stopped" > "$STATUS_FILE"
    echo "[helper] cleanup complete"
}

trap cleanup EXIT INT TERM

resolve_physical_network
IFACE="$CUR_IFACE"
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
HEV_RW_TIMEOUT="${HEV_RW_TIMEOUT:-120000}"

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
  log-file: $CONTROL_DIR/hev.log
  log-level: warn
EOF

"$HEV_BIN" "$CONFIG_FILE" &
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

/sbin/route -n add -inet6 -net ::/1 -interface "$UTUN_IF" >/dev/null 2>&1 && ROUTES6_ADDED=1
/sbin/route -n add -inet6 -net 8000::/1 -interface "$UTUN_IF" >/dev/null 2>&1 && ROUTES6_ADDED=1
apply_proxy_cidrs
verify_full_vpn_routing

echo "running:$UTUN_IF" > "$STATUS_FILE"
echo "[helper] VPN active on $UTUN_IF"

# Watchdog: exit cleanly on stop/app exit/hev exit, and refresh bypass/DNS on network switches
NET_CHECK_TICKS=0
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

    NET_CHECK_TICKS=$((NET_CHECK_TICKS + 1))
    if [ "$NET_CHECK_TICKS" -ge 8 ]; then
        NET_CHECK_TICKS=0
        resolve_physical_network
        if [ -n "$CUR_IFACE" ] && [ -n "$CUR_GATEWAY" ] && \
           { [ "$CUR_IFACE" != "$IFACE" ] || [ "$CUR_GATEWAY" != "$GATEWAY" ]; }; then
            echo "[helper] network changed ($IFACE/$GATEWAY -> $CUR_IFACE/$CUR_GATEWAY); refreshing bypass & DNS"
            # Switch the VPS host route first so SSH packets never loop into utun while bulk routes refresh
            switch_vps_bypass_route "$CUR_IFACE" "$CUR_GATEWAY" "$CUR_GATEWAY6"
            remove_physical_bindings "keep_vps"
            IFACE="$CUR_IFACE"
            GATEWAY="$CUR_GATEWAY"
            GATEWAY6="$CUR_GATEWAY6"
            SERVICE="$CUR_SERVICE"
            apply_physical_bindings "keep_vps"
            verify_full_vpn_routing
            echo "[helper] network refresh complete ($IFACE/$GATEWAY)"
        fi
    fi

    sleep 0.25
done
