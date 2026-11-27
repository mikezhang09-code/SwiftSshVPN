#!/bin/bash
set -u

HEV_BIN="$1"
SOCKS_PORT="$2"
VPS_IP="$3"
CONTROL_DIR="$4"
APP_PID="$5"

STATUS_FILE="$CONTROL_DIR/status"
LOG_FILE="$CONTROL_DIR/helper.log"
CONFIG_FILE="$CONTROL_DIR/hev.yml"
STOP_FILE="$CONTROL_DIR/stop"

exec >"$LOG_FILE" 2>&1

echo "starting" > "$STATUS_FILE"
echo "[helper] starting utun for VPS=$VPS_IP socks=127.0.0.1:$SOCKS_PORT app_pid=$APP_PID"

DEFAULT_INFO="$(/sbin/route -n get default 2>/dev/null || true)"
GATEWAY="$(echo "$DEFAULT_INFO" | awk '/gateway:/{print $2; exit}')"
IFACE="$(echo "$DEFAULT_INFO" | awk '/interface:/{print $2; exit}')"

# When another tunnel (e.g. Tailscale utun*) holds a default route, resolve the underlying
# physical interface & gateway so VPS bypass and DNS settings still target the real NIC.
if [ -z "${IFACE:-}" ] || echo "$IFACE" | grep -qE '^(utun|lo|gif|stf|awdl|llw|ppp|ipsec)' || [ -z "${GATEWAY:-}" ]; then
    PHYS_PAIR="$(/usr/sbin/netstat -rn -f inet 2>/dev/null | awk '$1 == "default" && $4 !~ /^(utun|lo|gif|stf|awdl|llw|ppp|ipsec)/ && $2 ~ /^[0-9]+\./ {print $2 " " $4; exit}')"
    if [ -n "$PHYS_PAIR" ]; then
        GATEWAY="$(echo "$PHYS_PAIR" | awk '{print $1}')"
        IFACE="$(echo "$PHYS_PAIR" | awk '{print $2}')"
        echo "[helper] resolved underlying physical route: iface=$IFACE gateway=$GATEWAY"
    fi
fi

if [ -z "$IFACE" ]; then
    echo "error:No active default network interface found" > "$STATUS_FILE"
    exit 1
fi

DEFAULT6_INFO="$(/sbin/route -n get -inet6 default 2>/dev/null || true)"
GATEWAY6="$(echo "$DEFAULT6_INFO" | awk '/gateway:/{print $2; exit}')"

# Map BSD interface (e.g. en0) to macOS Network Service name (e.g. Wi-Fi)
SERVICE=""
while IFS= read -r line; do
    if echo "$line" | grep -qE '^\([0-9]+\) '; then
        CANDIDATE="$(echo "$line" | sed -E 's/^\([0-9]+\) //')"
    elif echo "$line" | grep -q "Device: $IFACE)"; then
        SERVICE="$CANDIDATE"
        break
    fi
done < <(/usr/sbin/networksetup -listnetworkserviceorder 2>/dev/null)

ORIG_DNS=""
HAS_ORIG_DNS=0
if [ -n "$SERVICE" ]; then
    RAW_DNS="$(/usr/sbin/networksetup -getdnsservers "$SERVICE" 2>/dev/null || true)"
    if echo "$RAW_DNS" | grep -qi "There aren't any DNS Servers"; then
        ORIG_DNS="Empty"
    else
        ORIG_DNS="$(echo "$RAW_DNS" | tr '\n' ' ' | xargs)"
        [ -z "$ORIG_DNS" ] && ORIG_DNS="Empty"
    fi
    HAS_ORIG_DNS=1
fi

echo "[helper] iface=$IFACE gateway=${GATEWAY:-none} service=${SERVICE:-none} orig_dns=${ORIG_DNS:-none}"

cat > "$CONFIG_FILE" << EOF
tunnel:
  name: utun
  mtu: 8500
  multi-queue: false
  ipv4: 198.18.0.1
  ipv6: 'fc00::1'

socks5:
  port: $SOCKS_PORT
  address: 127.0.0.1
  udp: 'udp'
  pipeline: true

misc:
  task-stack-size: 606208
  tcp-buffer-size: 524288
  connect-timeout: 15000
  read-write-timeout: 120000
  log-file: $CONTROL_DIR/hev.log
  log-level: warn
EOF

UTUN_IF=""
HEV_PID=""
BYPASS_ADDED=0
BYPASS6_ADDED=0
ROUTES_ADDED=0
DNS_CHANGED=0
ROUTES6_ADDED=0
CLEANED=0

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

    if [ "$BYPASS_ADDED" -eq 1 ]; then
        if [ -n "$GATEWAY" ]; then
            /sbin/route -n delete -host "$VPS_IP" "$GATEWAY" >/dev/null 2>&1 || true
        else
            /sbin/route -n delete -host "$VPS_IP" -interface "$IFACE" >/dev/null 2>&1 || true
        fi
    fi

    if [ "$BYPASS6_ADDED" -eq 1 ]; then
        if [ -n "$GATEWAY6" ]; then
            /sbin/route -n delete -inet6 -host "$VPS_IP" "$GATEWAY6" >/dev/null 2>&1 || true
        else
            /sbin/route -n delete -inet6 -host "$VPS_IP" -interface "$IFACE" >/dev/null 2>&1 || true
        fi
    fi

    if [ "$DNS_CHANGED" -eq 1 ] && [ "$HAS_ORIG_DNS" -eq 1 ] && [ -n "$SERVICE" ]; then
        if [ "$ORIG_DNS" = "Empty" ]; then
            /usr/sbin/networksetup -setdnsservers "$SERVICE" Empty >/dev/null 2>&1 || true
        else
            # shellcheck disable=SC2086
            /usr/sbin/networksetup -setdnsservers "$SERVICE" $ORIG_DNS >/dev/null 2>&1 || true
        fi
        /usr/bin/dscacheutil -flushcache >/dev/null 2>&1 || true
        /usr/bin/killall -HUP mDNSResponder >/dev/null 2>&1 || true
    fi

    if [ -n "$HEV_PID" ] && kill -0 "$HEV_PID" 2>/dev/null; then
        kill -TERM "$HEV_PID" 2>/dev/null || true
        sleep 0.3
        kill -KILL "$HEV_PID" 2>/dev/null || true
    fi

    echo "stopped" > "$STATUS_FILE"
    echo "[helper] cleanup complete"
}

trap cleanup EXIT INT TERM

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

# Add VPS bypass route before redirecting default routes so SSH traffic never loops into utun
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

# Split default routes (0/1 + 128/1) keep the underlying default route intact as a safety net
/sbin/route -n add -net 0.0.0.0/1 -interface "$UTUN_IF"
/sbin/route -n add -net 128.0.0.0/1 -interface "$UTUN_IF"
ROUTES_ADDED=1

/sbin/route -n add -inet6 -net ::/1 -interface "$UTUN_IF" >/dev/null 2>&1 && ROUTES6_ADDED=1
/sbin/route -n add -inet6 -net 8000::/1 -interface "$UTUN_IF" >/dev/null 2>&1 && ROUTES6_ADDED=1

if [ -n "$SERVICE" ]; then
    /usr/sbin/networksetup -setdnsservers "$SERVICE" 1.1.1.1 8.8.8.8 >/dev/null 2>&1 && DNS_CHANGED=1
    /usr/bin/dscacheutil -flushcache >/dev/null 2>&1 || true
    /usr/bin/killall -HUP mDNSResponder >/dev/null 2>&1 || true
fi

echo "utun:$UTUN_IF" > "$STATUS_FILE"
echo "running:$UTUN_IF" > "$STATUS_FILE"
echo "[helper] VPN active on $UTUN_IF"

# Watchdog: exit cleanly if user requests stop, GUI app dies, or hev exits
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
    sleep 0.25
done
