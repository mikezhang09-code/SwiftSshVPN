#!/bin/bash
# SwiftSshVPN release checks on a real Mac (Sprint 4: integration matrix, packet leaks, soak).
#
#   Scripts/mac-validate.sh routes            VPN connected: route, DNS, IPv6, PF and process checks
#   Scripts/mac-validate.sh leak [secs] [recovery]
#                                             VPN connected: capture the physical interface while
#                                             generating traffic; any packet to the internet that is
#                                             not SSH to the VPS is a leak. "recovery" also freezes
#                                             the SSH workers halfway, so the capture covers a repair.
#   Scripts/mac-validate.sh fault <freeze-ssh|kill-hev|restart-helper>
#                                             VPN connected: inject one failure, time the recovery
#   Scripts/mac-validate.sh soak [minutes]    VPN connected: sample resources and reachability
#                                             every 60 s into a CSV, then summarize
#   Scripts/mac-validate.sh dns               VPN connected: the app's DNS forwarder truncates
#                                             replies too large for the client and keeps DNSSEC
#                                             and plain answers apart in its cache
#   Scripts/mac-validate.sh cleanup           after Disconnect: everything the VPN changed is gone
#   Scripts/mac-validate.sh idle [secs]       Mac idle (VPN connected or not): CPU and wakeups of
#                                             the app, helper, hev and ssh, from powermetrics
#   Scripts/mac-validate.sh routewatch [secs] VPN connected: record the route to the VPS, the
#                                             interfaces and every routing change while you plug
#                                             in a USB iPhone, unplug it, sleep and wake
#   Scripts/mac-validate.sh arpflush [rounds] [watch_secs] [static]
#                                             VPN connected: which kind of route survives the
#                                             gateway's ARP entry being deleted
#   Scripts/mac-validate.sh idletcp user@host [minutes] [key file]
#                                             VPN connected: one ssh session to another server of
#                                             yours stays silent for that long (default 35) and
#                                             must still work at the end
#   Scripts/mac-validate.sh upload [minutes]  VPN connected: upload without a pause (default 10);
#                                             no SSH worker may exit
#
# Each run prints PASS/FAIL/WARN/INFO lines and saves a copy on the Desktop. Commands that need
# root ask for your password once through sudo. Written for macOS's bash 3.2.

set -u

ANCHOR="com.apple/swiftsshvpn.killswitch"
HELPER_LABEL="com.swiftsshvpn.helper"
# hev's own command line starts with its path; vpn-helper.sh only carries it as an argument.
HEV_PATTERN='^/Library/PrivilegedHelperTools/com\.swiftsshvpn\.helper/hev-socks5-tunnel( |$)'
STATE_FILE="$HOME/.swiftsshvpn-validate-vps"
TRACE_URL="https://www.cloudflare.com/cdn-cgi/trace"

PASS=0
FAIL=0
WARN=0

pass() { PASS=$((PASS + 1)); echo "PASS  $*"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL  $*"; }
warn() { WARN=$((WARN + 1)); echo "WARN  $*"; }
info() { echo "INFO  $*"; }

# check LABEL EXPECTED ACTUAL
check() {
    if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1 (expected ${2:-none}, got ${3:-none})"; fi
}

summary() {
    echo
    echo "Result: $PASS passed, $FAIL failed, $WARN warnings"
    echo "Report saved to $REPORT"
}

now_ms() { python3 -c 'import time; print(int(time.time()*1000))' 2>/dev/null || echo $(($(date +%s) * 1000)); }

route_if() { /sbin/route -n get "$@" 2>/dev/null | awk '/interface:/{print $2; exit}'; }

# The app's tunnel interface: the utun that holds hev's 198.18.0.1.
our_utun() {
    /sbin/ifconfig 2>/dev/null | awk '/^utun[0-9]+:/{i=$1; sub(":", "", i)} /inet 198\.18\.0\.1 /{print i; exit}'
}

# "gateway interface" of the physical default route (skips tunnels holding a default).
physical_default() {
    /usr/sbin/netstat -rn -f inet 2>/dev/null | awk '$1 == "default" && $4 !~ /^(utun|lo|gif|stf|awdl|llw|ppp|ipsec)/ && $2 ~ /^[0-9]+\./ {print $2 " " $4; exit}'
}

ssh_worker_pids() { pgrep -f 'ssh .*-D 127\.0\.0\.1:' 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }

# The VPS address: the remote end of an SSH worker's TCP connection, or else OpenSSH's last
# argument ("user@host") resolved to an IP.
detect_vps() {
    local pids host ip
    pids="$(ssh_worker_pids | tr ' ' ',')"
    [ -n "$pids" ] || return 1
    ip="$(lsof -nP -a -p "$pids" -iTCP -sTCP:ESTABLISHED -F n 2>/dev/null | awk '
        /^n.*->/ { peer = substr($0, index($0, "->") + 2)
                   if (peer ~ /^(127\.|\[::1\])/) next
                   sub(/:[0-9]+$/, "", peer); gsub(/[][]/, "", peer); print peer; exit }')"
    if [ -n "$ip" ]; then
        echo "$ip"
        return 0
    fi
    host="$(ps -o command= -p "${pids%%,*}" 2>/dev/null | awk '{print $NF}' | sed 's/.*@//')"
    [ -n "$host" ] || return 1
    if echo "$host" | grep -qE '^[0-9.]+$|:'; then
        echo "$host"
        return 0
    fi
    ip="$(dscacheutil -q host -a name "$host" 2>/dev/null | awk '/^ip_address:/{print $2; exit}')"
    [ -n "$ip" ] && echo "$ip"
}

# Prints "ms egress_ip", or nothing when the trace fails. Uses normal routing (the tunnel).
trace() {
    local start end body ip
    start="$(now_ms)"
    body="$(curl -s -m "${1:-6}" "$TRACE_URL" 2>/dev/null)" || return 1
    ip="$(echo "$body" | awk -F= '/^ip=/{print $2}')"
    [ -n "$ip" ] || return 1
    end="$(now_ms)"
    echo "$((end - start)) $ip"
}

# When the trace fails with the tunnel up, tests each layer on its own and prints e.g.
# "dns:fail udp53:fail tcp53:ok ip:ok socks:ok ns:1.1.1.1":
#   dns    a lookup through the system's resolver setting, as apps do
#   udp53  a lookup sent straight to 1.1.1.1 over UDP: utun, hev's UDP relay, the app's DNS forwarder
#   tcp53  the same over TCP: utun, hev and the SSH workers, skipping the app's DNS forwarder
#   ip     HTTPS to an IP literal through the tunnel (no DNS)
#   socks  HTTPS straight through the app's SOCKS port (no utun, no hev)
#   ns     the first nameserver macOS is using
diagnose_layers() {
    local dns=fail udp=fail tcp=fail ipr=fail socks=fail ns host="${TRACE_URL#https://}"
    host="${host%%/*}"
    dig +time=2 +tries=1 +short "$host" 2>/dev/null | grep -qE '^[0-9.]+$' && dns=ok
    dig @1.1.1.1 +notcp +time=2 +tries=1 +short "$host" 2>/dev/null | grep -qE '^[0-9.]+$' && udp=ok
    dig @1.1.1.1 +tcp +time=3 +tries=1 +short "$host" 2>/dev/null | grep -qE '^[0-9.]+$' && tcp=ok
    curl -s -m 5 "https://1.1.1.1/cdn-cgi/trace" 2>/dev/null | grep -q '^ip=' && ipr=ok
    curl -s -m 5 --socks5-hostname "127.0.0.1:${SOCKS_PORT:-1088}" "$TRACE_URL" 2>/dev/null | grep -q '^ip=' && socks=ok
    ns="$(scutil --dns 2>/dev/null | awk '/nameserver\[0\]/ {print $3; exit}')"
    echo "dns:$dns udp53:$udp tcp53:$tcp ip:$ipr socks:$socks ns:${ns:-none}"
}

# Open files held by hev (root-owned, so through sudo) as "total udp tcp"; empty when unknown.
# A hev UDP session holds one TCP control connection to the app and up to two UDP sockets.
hev_fd_count() {
    local pid
    pid="$(pgrep -f "$HEV_PATTERN" | head -1)"
    [ -n "$pid" ] || return 0
    sudo -n /usr/sbin/lsof -nP -p "$pid" 2>/dev/null | awk 'NR > 1 { n++; if ($8 == "UDP") u++; if ($8 == "TCP") t++ }
        END { if (n > 0) print n, u + 0, t + 0 }'
}

# Appends what an outage looks like from hev's side to FILE: its sockets by kind, and the end
# of its own log. Called on the first failed sample of each outage.
capture_outage() {
    local file="$1" diag="$2" pid run
    pid="$(pgrep -f "$HEV_PATTERN" | head -1)"
    run="$(active_session)"
    {
        echo "===== $(date '+%Y-%m-%d %H:%M:%S') outage begins: $diag"
        if [ -n "$pid" ]; then
            echo "-- hev (pid $pid) open files by kind:"
            sudo -n /usr/sbin/lsof -nP -p "$pid" 2>/dev/null | awk 'NR > 1 {k = ($8 == "TCP" || $8 == "UDP") ? ($5 " " $8) : $5; n[k]++} END {for (k in n) print "   " n[k], k}' | sort -nr | head -8
        else
            echo "-- hev is not running"
        fi
        if [ -n "$run" ]; then
            echo "-- last lines of $run/hev.log:"
            sudo -n tail -n 25 "$run/hev.log" 2>/dev/null | sed 's/^/   /'
        fi
        echo "-- DNS configuration (scutil --dns, first resolver):"
        scutil --dns 2>/dev/null | awk '/^resolver #2/ {exit} {print "   " $0}' | head -12
        echo
    } >> "$file"
}

pf_rule_count() { sudo -n /sbin/pfctl -a "$ANCHOR" -sr 2>/dev/null | grep -c . | tr -d ' '; }

need_sudo() {
    echo "Some checks need root; sudo may ask for your password."
    sudo -v || { echo "sudo is required for this check"; exit 1; }
}

need_vpn() {
    UTUN="$(our_utun)"
    if [ -z "$UTUN" ]; then
        echo "The VPN is not connected (no utun holds 198.18.0.1). Connect in Full VPN mode first."
        exit 1
    fi
    set -- $(physical_default)
    GATEWAY="${1:-}"
    PHYS="${2:-}"
    VPS="${VPS_IP:-$(detect_vps)}"
    if [ -z "$VPS" ]; then
        echo "Could not find the VPS address from the SSH workers. Run again with VPS_IP=<address>."
        exit 1
    fi
    echo "$VPS" > "$STATE_FILE"
    info "tunnel $UTUN · physical $PHYS via $GATEWAY · VPS $VPS"
}

tailscale_bin() {
    local c
    for c in /Applications/Tailscale.app/Contents/MacOS/Tailscale /usr/local/bin/tailscale /opt/homebrew/bin/tailscale; do
        [ -x "$c" ] && { echo "$c"; return 0; }
    done
    command -v tailscale 2>/dev/null
}

# ---------------------------------------------------------------------------------------------
cmd_routes() {
    need_sudo
    need_vpn

    check "VPS SSH traffic bypasses the tunnel" "$PHYS" "$(route_if "$VPS")"
    check "LAN gateway stays on the physical interface" "$PHYS" "$(route_if "$GATEWAY")"
    local ip
    for ip in 8.8.8.8 1.1.1.1 198.51.100.1; do
        check "$ip goes through the tunnel" "$UTUN" "$(route_if "$ip")"
    done

    local global6
    global6="$(/sbin/ifconfig "$PHYS" 2>/dev/null | awk '/inet6 / && $2 !~ /^fe80/ {print $2; exit}')"
    if /usr/sbin/netstat -rn -f inet6 2>/dev/null | awk -v u="$UTUN" '($1 == "::/1" || $1 == "8000::/1") && $NF == u {n++} END {exit n == 2 ? 0 : 1}'; then
        check "IPv6 traffic goes through the tunnel" "$UTUN" "$(route_if -inet6 2001:4860:4860::8888)"
    elif [ -n "$global6" ]; then
        fail "IPv6 is available on $PHYS ($global6) but ::/1 and 8000::/1 are not both on $UTUN"
    else
        info "IPv6: no global IPv6 address on $PHYS, not applicable"
    fi

    local ns n=0
    for ns in $(scutil --dns 2>/dev/null | awk '/^resolver #1/{f=1; next} /^resolver #/{f=0} f && /nameserver\[/{print $3}'); do
        n=$((n + 1))
        case "$ns" in
            127.*|::1) info "DNS server $ns is local (the app's resolver)";;
            10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|fe80*)
                warn "DNS server $ns is on the LAN, so lookups bypass the tunnel";;
            *) check "DNS server $ns goes through the tunnel" "$UTUN" "$(route_if "$ns")";;
        esac
    done
    [ "$n" -gt 0 ] || warn "no DNS servers found in the primary resolver"

    local ts
    if /sbin/ifconfig 2>/dev/null | grep -qE 'inet 100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'; then
        ts="$(route_if 100.100.100.100)"
        if [ -n "$ts" ] && [ "$ts" != "$UTUN" ]; then
            pass "Tailscale addresses stay on Tailscale's interface ($ts)"
        else
            fail "Tailscale addresses route through ${ts:-nothing}, not Tailscale's interface"
        fi
    else
        info "Tailscale: not connected"
    fi

    local rules
    rules="$(pf_rule_count)"
    if [ "${rules:-0}" -gt 0 ]; then
        info "System Kill Switch: on ($rules rules); PF $(sudo -n /sbin/pfctl -s info 2>/dev/null | awk '/^Status:/{print $2}')"
        check "Kill switch allows the live tunnel" "1" "$(sudo -n /sbin/pfctl -a "$ANCHOR" -sr 2>/dev/null | grep -c "pass out quick on $UTUN " | tr -d ' ')"
    else
        info "System Kill Switch: off"
    fi

    local hev workers
    hev="$(pgrep -f "$HEV_PATTERN" | wc -l | tr -d ' ')"
    workers="$(ssh_worker_pids | wc -w | tr -d ' ')"
    check "exactly one hev-socks5-tunnel process" "1" "$hev"
    if [ "$workers" -ge 1 ]; then pass "SSH workers running ($workers)"; else fail "no SSH workers running"; fi

    local t
    if t="$(trace)"; then
        set -- $t
        pass "internet reachable through the tunnel in $1 ms, egress $2"
        [ "$2" = "$VPS" ] || info "egress $2 differs from the SSH address $VPS (fine if the VPS has another public IP)"
    else
        fail "internet not reachable through the tunnel ($TRACE_URL)"
    fi
    summary
}

# ---------------------------------------------------------------------------------------------
cmd_leak() {
    local secs="${1:-60}" recovery="${2:-}"
    need_sudo
    need_vpn

    if [ -n "$(tailscale_bin)" ] && pgrep -qf '[Tt]ailscale|io\.tailscale\.ipn'; then
        warn "Tailscale is running (its network extension keeps running after the menu-bar app quits; turn it off in System Settings → VPN). Its own encrypted traffic leaves on $PHYS; it is listed below but does not count as a leak."
    fi

    local dir pcap local_addrs
    dir="$(mktemp -d /tmp/swiftsshvpn-leak.XXXXXX)"
    pcap="$dir/capture.pcap"
    local_addrs="$(/sbin/ifconfig "$PHYS" 2>/dev/null | awk '/inet6? /{print $2}' | sed 's/%.*//' | tr '\n' ' ')"
    info "capturing $PHYS for $secs s (local addresses: $local_addrs)"

    sudo /usr/sbin/tcpdump -n -i "$PHYS" -w "$pcap" \
        "not host $VPS and not arp and not net fe80::/10 and not ip6 multicast and not net 224.0.0.0/4 and not host 255.255.255.255 and not (udp port 67 or udp port 68)" \
        >/dev/null 2>&1 &
    local tcpdump_pid=$!
    # Which process owns each connection, to name the source of any leak.
    (
        while sudo -n kill -0 "$tcpdump_pid" 2>/dev/null; do
            sudo -n lsof -nP -i -F pcn 2>/dev/null | awk '/^c/ {c = substr($0, 2)} /^n.*->/ {print c "\t" substr($0, 2)}'
            sleep 3
        done
    ) > "$dir/sockets.txt" 2>/dev/null &
    sleep 2

    # Traffic that must all go through the tunnel: HTTPS, system DNS, IPv6 and ICMP.
    (
        end=$(($(date +%s) + secs - 4))
        while [ "$(date +%s)" -lt "$end" ]; do
            for u in https://www.google.com https://www.apple.com https://github.com https://www.wikipedia.org; do
                curl -s -m 5 -o /dev/null "$u"
            done
            dscacheutil -q host -a name "leak-$RANDOM.example.com" >/dev/null 2>&1
            curl -s -6 -m 4 -o /dev/null https://ipv6.google.com
            ping -c 1 -t 2 1.1.1.1 >/dev/null 2>&1
            sleep 1
        done
    ) &
    local traffic_pid=$!

    if [ "$recovery" = "recovery" ]; then
        sleep $((secs / 3))
        local frozen
        frozen="$(ssh_worker_pids)"
        info "freezing SSH workers ($frozen) to force a recovery during the capture"
        [ -n "$frozen" ] && kill -STOP $frozen 2>/dev/null
        sleep $((secs / 3))
        [ -n "$frozen" ] && kill -CONT $frozen 2>/dev/null
        info "released the frozen workers"
    fi

    wait "$traffic_pid" 2>/dev/null
    sleep 2
    sudo kill -INT "$tcpdump_pid" 2>/dev/null
    wait "$tcpdump_pid" 2>/dev/null

    # Outbound packets: the source is one of our addresses on the physical interface.
    sudo /usr/sbin/tcpdump -n -r "$pcap" 2>/dev/null | awk -v locals="$local_addrs" '
        function addr(a,   n, parts) {
            sub(/:$/, "", a)
            if (a ~ /:/) { if (a ~ /\./) sub(/\.[^.]*$/, "", a); return a }
            n = split(a, parts, ".")
            return n == 5 ? parts[1] "." parts[2] "." parts[3] "." parts[4] : a
        }
        function port(a,   n, parts) {
            sub(/:$/, "", a)
            if (a ~ /:/) { return (a ~ /\./) ? substr(a, match(a, /\.[^.]*$/) + 1) : "-" }
            n = split(a, parts, ".")
            return n == 5 ? parts[5] : "-"
        }
        function lan(a,   p) {
            if (a ~ /:/) { p = pfx64(a); return (p in onlink) }
            return a ~ /^(10\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.)/
        }
        function grp(x) { x = tolower(x); sub(/^0+/, "", x); return x == "" ? "0" : x }
        # The /64 network of an IPv6 address, so on-link neighbors (such as the router) count as LAN.
        function pfx64(a,   d, hn, tn, h, t, g, i, k) {
            d = index(a, "::")
            if (d) {
                hn = (d > 1) ? split(substr(a, 1, d - 1), h, ":") : 0
                tn = (d + 2 <= length(a)) ? split(substr(a, d + 2), t, ":") : 0
            } else { hn = split(a, h, ":"); tn = 0 }
            k = 0
            for (i = 1; i <= hn; i++) g[++k] = h[i]
            for (i = 1; i <= 8 - hn - tn; i++) g[++k] = "0"
            for (i = 1; i <= tn; i++) g[++k] = t[i]
            return grp(g[1]) ":" grp(g[2]) ":" grp(g[3]) ":" grp(g[4])
        }
        BEGIN {
            n = split(locals, l, " ")
            for (i = 1; i <= n; i++) { mine[l[i]] = 1; if (l[i] ~ /:/ && l[i] !~ /^fe80/) onlink[pfx64(l[i])] = 1 }
        }
        ($2 == "IP" || $2 == "IP6") && $4 == ">" {
            src = addr($3); dst = addr($5)
            if (!(src in mine)) next
            key = dst ":" port($5)
            if (lan(dst)) { if (port($5) == "53") dns[key]++; else lanc[key]++ }
            else if ($0 ~ /ICMP/ && $0 ~ /unreachable|time exceeded|packet too big|parameter problem/) {
                # The kernel answering a stray packet from outside, such as "port unreachable" for a
                # socket that has closed. It carries no data of ours, so it is not a leak.
                icmperr[key]++
            }
            else {
                leak[key]++
                # tcpdump does not always say "UDP" (QUIC prints as "quic, protected"), so a packet
                # with ports that is neither TCP nor ICMP counts as UDP.
                proto[key] = ($0 ~ /Flags \[/) ? "TCP" : (($0 ~ /ICMP/) ? "ICMP" : ((port($5) != "-") ? "UDP" : "other"))
                # A TCP flow is new if we sent its SYN during the capture; UDP and ICMP count as new.
                if ($0 !~ /Flags \[/ || $0 ~ /Flags \[S\]/) fresh[key] = 1
            }
        }
        END {
            for (k in leak) { printf "LEAK %s %d %s %s\n", k, leak[k], ((k in fresh) ? "new" : "old"), proto[k] }
            for (k in dns)  { printf "LANDNS %s %d\n", k, dns[k] }
            for (k in lanc) { printf "LAN %s %d\n", k, lanc[k] }
            for (k in icmperr) { printf "ICMPERR %s %d\n", k, icmperr[k] }
        }' > "$dir/classified.txt"

    local leaks landns lanpk icmperrs
    leaks="$(awk '$1 == "LEAK" {s += $3} END {print s + 0}' "$dir/classified.txt")"
    landns="$(awk '$1 == "LANDNS" {s += $3} END {print s + 0}' "$dir/classified.txt")"
    lanpk="$(awk '$1 == "LAN" {s += $3} END {print s + 0}' "$dir/classified.txt")"
    icmperrs="$(awk '$1 == "ICMPERR" {s += $3} END {print s + 0}' "$dir/classified.txt")"
    info "captured $(sudo /usr/sbin/tcpdump -n -r "$pcap" 2>/dev/null | wc -l | tr -d ' ') non-SSH packets on $PHYS"

    # Name the processes that had a connection to each leaked destination.
    awk -F'\t' 'FILENAME == ARGV[1] { if (!($2 in owner)) owner[$2] = $1; next }
        /^LEAK / {
            split($0, f, " "); dst = f[2]; sub(/:[^:]*$/, "", dst)
            who = ""
            for (c in owner) if (index(c, "->" dst ":") || index(c, "->[" dst "]:")) { if (index(who, owner[c]) == 0) who = who (who ? ", " : "") owner[c] }
            note = (f[4] == "old") ? "  [opened before the capture]" : ((f[5] == "UDP") ? "  [UDP: the capture cannot tell when it started]" : "")
            printf "        %s  %s %s packets  (%s)%s\n", f[2], f[3], f[5], (who ? who : "process unknown"), note
        }' "$dir/sockets.txt" "$dir/classified.txt" | sort -k2 -nr > "$dir/leaks.txt"

    # Other VPN clients send their own encrypted traffic on the physical interface by design.
    local vpn_clients='tailscale|IPNExtension|CloudflareWARP' others
    others="$(grep -v -iE "$vpn_clients" "$dir/leaks.txt")"
    if [ "$leaks" -eq 0 ]; then
        pass "no packets to the internet outside the SSH connection"
    elif [ ! -s "$dir/leaks.txt" ]; then
        # Never let a broken attribution step read as "only other VPN clients leaked".
        fail "$leaks packet(s) left $PHYS for the internet outside the tunnel, and the script could not attribute them; destinations:"
        awk '$1 == "LEAK" {print "        " $2 "  " $3 " " $5 " packets  (" $4 ")"}' "$dir/classified.txt" | head -15
    elif [ -z "$others" ]; then
        warn "$leaks packet(s) left $PHYS from another VPN client's own connections (Tailscale, Cloudflare WARP). These are not leaks; their background services keep running after the menu-bar apps quit:"
        head -15 "$dir/leaks.txt"
    elif ! echo "$others" | grep -qv 'opened before the capture'; then
        warn "$leaks packet(s) left $PHYS on connections that were already open before the capture began. macOS keeps a connection on the interface it started on, so connections opened before Connect stay outside the tunnel until they close; the Strict Kill Switch profile blocks them. Destinations:"
        head -15 "$dir/leaks.txt"
    else
        fail "$leaks packet(s) left $PHYS for the internet outside the tunnel, including new connections; top destinations:"
        head -15 "$dir/leaks.txt"
    fi
    if [ "$landns" -eq 0 ]; then
        pass "no DNS queries to the LAN (router)"
    else
        warn "$landns DNS packet(s) went to the LAN:"
        awk '$1 == "LANDNS" {print "        " $2 "  " $3 " packets"}' "$dir/classified.txt"
    fi
    info "$lanpk other LAN packet(s) (expected with LAN bypass on)"
    [ "$icmperrs" -gt 0 ] && info "$icmperrs ICMP error reply(s) to the internet, such as \"port unreachable\" for a socket that had closed; they carry no data and are not leaks"
    [ "$recovery" = "recovery" ] && info "this capture included a forced recovery"
    info "raw capture kept at $pcap"
    summary
}

# ---------------------------------------------------------------------------------------------
# wait_recovered MAX_SECS: polls until traffic flows through the tunnel again; prints seconds.
wait_recovered() {
    local max="$1" start now
    start="$(date +%s)"
    while :; do
        now="$(date +%s)"
        if [ "$(route_if 8.8.8.8)" = "$(our_utun)" ] && [ -n "$(our_utun)" ] && trace 4 >/dev/null; then
            echo $((now - start))
            return 0
        fi
        [ $((now - start)) -ge "$max" ] && return 1
        sleep 2
    done
}

# still_up SECS: the tunnel still carries traffic SECS seconds later (the app did not give up).
still_up() {
    sleep "$1"
    if [ -n "$(our_utun)" ] && trace 6 >/dev/null; then
        pass "tunnel still up $1 s later"
    else
        fail "tunnel gone $1 s later; the app gave up after the repair (check its log)"
    fi
}

# follow_log FILE T0 [sudo]: prints each line appended to FILE as "<ms since T0> <line>" until
# stop_follow ends it. Run it in the background with stderr discarded (its shell reports the
# tail it was following as "Terminated").
follow_log() {
    local file="$1" t0="$2" line
    if [ "${3:-}" = "sudo" ]; then sudo -n tail -n 0 -F "$file" 2>/dev/null; else tail -n 0 -F "$file" 2>/dev/null; fi |
        while IFS= read -r line; do echo "$(($(now_ms) - t0)) $line"; done
}

stop_follow() {
    [ -n "${1:-}" ] || return 0
    # Ending its tail lets the follower exit on its own, without a "Terminated" notice.
    sudo -n pkill -TERM -P "$1" 2>/dev/null || pkill -TERM -P "$1" 2>/dev/null
    wait "$1" 2>/dev/null
    return 0
}

# The helper run directory whose status is running:<utun>, if any.
active_session() {
    local d
    for d in /var/run/swiftsshvpn/session-*; do
        case "$(cat "$d/status" 2>/dev/null)" in running:*) echo "$d"; return 0;; esac
    done
    return 1
}

cmd_fault() {
    local kind="${1:-}" secs
    need_sudo
    need_vpn
    trace >/dev/null || { fail "traffic is not flowing before the fault; fix that first"; summary; return; }

    case "$kind" in
        freeze-ssh)
            local before
            before="$(ssh_worker_pids)"
            info "freezing every SSH worker ($before): the tunnel looks blackholed to the app"
            kill -STOP $before 2>/dev/null
            local t0 replaced=0 p
            t0="$(date +%s)"
            if secs="$(wait_recovered 180)"; then
                for p in $(ssh_worker_pids); do
                    case " $before " in *" $p "*) ;; *) replaced=1;; esac
                done
                pass "traffic recovered $secs s after the workers froze"
                [ "$replaced" -eq 1 ] && pass "new SSH workers replaced the frozen ones ($(ssh_worker_pids))" \
                    || warn "traffic recovered without new workers"
            else
                fail "no recovery within 180 s"
            fi
            kill -CONT $before 2>/dev/null
            info "check the app's Diagnostics for one recovery episode (recovery_started/ended), not a loop"
            ;;
        kill-hev)
            info "killing hev-socks5-tunnel; the helper should repair the tunnel"
            local rules_before
            rules_before="$(pf_rule_count)"
            local old_run t0 now newrun="" back="" tlog tail_pid=""
            old_run="$(active_session)"
            tlog="$(mktemp /tmp/swiftsshvpn-hevlog.XXXXXX)"
            # The helper deletes the run directory within a second of the repair, so follow its
            # log live, stamping each line with the milliseconds since the kill (1 s from now).
            if [ -n "$old_run" ]; then
                follow_log "$old_run/helper.log" "$(($(now_ms) + 1000))" > "$tlog" 2>/dev/null &
                tail_pid=$!
                sleep 1
            fi
            t0="$(now_ms)"
            sudo pkill -9 -f "$HEV_PATTERN"
            # Time each stage: the helper notices and cleans up, the app starts a new run, traffic flows.
            while :; do
                now="$(now_ms)"
                if [ -z "$newrun" ]; then
                    case "$(active_session)" in "" | "$old_run") ;; *) newrun=$((now - t0));; esac
                fi
                if [ -n "$newrun" ] && [ "$(route_if 8.8.8.8)" = "$(our_utun)" ] && trace 4 >/dev/null; then
                    back=$(($(now_ms) - t0))
                    break
                fi
                [ $((now - t0)) -ge 120000 ] && break
                sleep 0.5
            done
            stop_follow "$tail_pid"
            local noticed cleaned
            noticed="$(awk '/hev-socks5-tunnel exited/ {print $1; exit}' "$tlog")"
            cleaned="$(awk '/cleanup complete/ {print $1; exit}' "$tlog")"
            info "helper noticed after ${noticed:-?} ms, finished its cleanup after ${cleaned:-?} ms; the app's new tunnel was up after ${newrun:-?} ms"
            if [ -n "$back" ]; then
                pass "traffic recovered $((back / 1000)) s after hev was killed"
                still_up 10
            else
                fail "no recovery within 120 s"
            fi
            if [ -s "$tlog" ]; then
                info "the killed run's helper log (ms since the kill):"
                head -30 "$tlog" | sed 's/^/        /'
            else
                info "no helper log lines captured from the killed run (${old_run:-run not found})"
            fi
            rm -f "$tlog"
            [ "${rules_before:-0}" -gt 0 ] && info "kill switch rules before $rules_before, after $(pf_rule_count); run 'leak 90' during this fault to prove nothing escaped"
            ;;
        restart-helper)
            local rules_before
            rules_before="$(pf_rule_count)"
            info "restarting the privileged helper daemon while the VPN is up"
            local log=/var/log/swiftsshvpn-helper.log run_before run_after dlog dpid
            run_before="$(active_session)"
            dlog="$(mktemp /tmp/swiftsshvpn-daemonlog.XXXXXX)"
            follow_log "$log" "$(($(now_ms) + 1000))" sudo > "$dlog" 2>/dev/null &
            dpid=$!
            sleep 1
            # With the Kill Switch on, sample the anchor through the restart: equal counts
            # before and after can hide a few seconds with no rules loaded.
            local pfwatch="" pfpid="" t_restart
            if [ "${rules_before:-0}" -gt 0 ]; then
                pfwatch="$(mktemp /tmp/swiftsshvpn-pfwatch.XXXXXX)"
                (
                    end=$(($(now_ms) + 10000))
                    while :; do
                        t="$(now_ms)"
                        [ "$t" -lt "$end" ] || break
                        echo "$t $(pf_rule_count)"
                    done
                ) > "$pfwatch" 2>/dev/null &
                pfpid=$!
            fi
            t_restart="$(now_ms)"
            sudo launchctl kickstart -k "system/$HELPER_LABEL"
            sleep 3
            if secs="$(wait_recovered 60)"; then
                pass "traffic flows $secs s after the helper restart"
                still_up 10
            else
                fail "traffic did not come back within 60 s of the helper restart"
            fi
            check "kill switch rules unchanged by the restart" "${rules_before:-0}" "$(pf_rule_count)"
            if [ -n "$pfpid" ]; then
                wait "$pfpid" 2>/dev/null
                # Prints: samples, samples with no rules, first and last empty sample (ms since the restart).
                local pf_n pf_z pf_first pf_last
                read -r pf_n pf_z pf_first pf_last <<< "$(awk -v t0="$t_restart" '
                    { n++; if ($2 + 0 == 0) { z++; d = $1 - t0; if (first == "") first = d; last = d } }
                    END { printf "%d %d %s %s", n, z, (first == "" ? "-" : first), (last == "" ? "-" : last) }' "$pfwatch")"
                if [ "${pf_n:-0}" -eq 0 ]; then
                    warn "could not sample the kill switch rules during the restart"
                elif [ "$pf_z" -eq 0 ]; then
                    pass "kill switch rules stayed loaded throughout the restart ($pf_n samples over 10 s)"
                else
                    fail "kill switch rules were missing in $pf_z of $pf_n samples, from $pf_first ms to $pf_last ms after the restart; traffic could leave outside the tunnel"
                fi
                rm -f "$pfwatch"
            fi
            # The new daemon is meant to adopt the live run; otherwise the app had to repair it,
            # and with the Kill Switch on, run 'leak 90' alongside to see whether anything escaped.
            run_after="$(active_session)"
            if [ -n "$run_before" ] && [ "$run_after" = "$run_before" ]; then
                pass "the restarted daemon adopted the live run ($run_before)"
            else
                warn "the live run did not survive the restart (${run_before:-none} -> ${run_after:-none}); the app rebuilt the tunnel instead"
            fi
            stop_follow "$dpid"
            if [ -s "$dlog" ]; then
                info "helper daemon log since the restart (ms since the restart):"
                tail -20 "$dlog" | sed 's/^/        /'
            else
                info "the helper daemon wrote nothing to $log during the restart"
            fi
            rm -f "$dlog"
            ;;
        *)
            echo "usage: $0 fault <freeze-ssh|kill-hev|restart-helper>"
            exit 1
            ;;
    esac
    summary
}

# ---------------------------------------------------------------------------------------------
cmd_soak() {
    local minutes="${1:-60}" interval=60
    need_sudo
    need_vpn
    local csv="$HOME/Desktop/swiftsshvpn-soak-$(date +%Y%m%d-%H%M%S).csv"
    local outages="${csv%.csv}-outages.txt"
    echo "time,app_rss_mb,hev_rss_mb,ssh_workers,ssh_pids,app_fds,tunnel_up,pf_rules,trace_ms,egress,network,diag,hev_fds,hev_udp,hev_tcp" > "$csv"
    info "sampling every $interval s for $minutes min into $csv"
    info "details of each outage go to $outages"
    info "use the Mac normally; also try sleep/wake and a Wi-Fi change during the run"
    info "press Ctrl-C to stop early; the summary is still printed"

    local i=0 end app hev rss_app rss_hev pids workers fds hevfds hevudp hevtcp up rules t ms ip net diag in_outage=0
    SOAK_STOP=0
    local sudo_lost=0
    trap 'SOAK_STOP=1' INT
    end=$(($(date +%s) + minutes * 60))
    while [ "$SOAK_STOP" -eq 0 ] && [ "$(date +%s)" -lt "$end" ]; do
        i=$((i + 1))
        app="$(pgrep -x SwiftSshVPN | head -1)"
        hev="$(pgrep -f "$HEV_PATTERN" | head -1)"
        rss_app="$( [ -n "$app" ] && ps -o rss= -p "$app" | awk '{printf "%.1f", $1 / 1024}')"
        rss_hev="$( [ -n "$hev" ] && ps -o rss= -p "$hev" | awk '{printf "%.1f", $1 / 1024}')"
        pids="$(ssh_worker_pids)"
        workers="$(echo "$pids" | wc -w | tr -d ' ')"
        fds="$( [ -n "$app" ] && lsof -p "$app" 2>/dev/null | wc -l | tr -d ' ')"
        up=0; [ -n "$(our_utun)" ] && [ "$(route_if 8.8.8.8)" = "$(our_utun)" ] && up=1
        # The sudo ticket times out while the Mac sleeps; without it hev's columns stay empty.
        if ! sudo -n true 2>/dev/null && [ "$sudo_lost" -eq 0 ]; then
            sudo_lost=1
            echo "$(date '+%H:%M:%S')  NOTE  sudo timed out (probably during a sleep): hev's sockets and log are no longer recorded; everything else still is."
        fi
        rules="$(pf_rule_count)"
        ms=""; ip=""
        diag=""
        read -r hevfds hevudp hevtcp <<< "$(hev_fd_count)"
        if t="$(trace 8)"; then
            set -- $t; ms="$1"; ip="$2"; in_outage=0
        elif [ "$up" -eq 1 ]; then
            diag="$(diagnose_layers)"
            [ "$in_outage" -eq 0 ] && capture_outage "$outages" "$diag"
            in_outage=1
        fi
        net="$(physical_default | awk '{print $2 "/" $1}')"
        echo "$(date +%H:%M:%S),${rss_app:-},${rss_hev:-},$workers,$(echo "$pids" | tr ' ' '/'),${fds:-},$up,${rules:-0},$ms,$ip,$net,$diag,${hevfds:-},${hevudp:-},${hevtcp:-}" >> "$csv"
        printf '%s  app %s MB  hev %s MB  workers %s  fds %s/%s (hev udp %s tcp %s)  tunnel %s  trace %s  %s%s\n' \
            "$(date +%H:%M:%S)" "${rss_app:--}" "${rss_hev:--}" "$workers" "${fds:--}" "${hevfds:--}" "${hevudp:--}" "${hevtcp:--}" "$up" "${ms:-FAIL}" "${net:-no network}" "${diag:+  [$diag]}"
        [ "$SOAK_STOP" -eq 0 ] && sleep "$interval"
    done
    trap - INT

    echo
    awk -F, 'NR == 1 {next}
        { n++
          if ($9 == "") fails++
          if ($7 != 1) down++
          if (n == 1) { a0 = $2; h0 = $3; f0 = $6 }
          a1 = $2; h1 = $3; f1 = $6
          if ($2 + 0 > amax) amax = $2 + 0
          if ($3 + 0 > hmax) hmax = $3 + 0
          if ($6 + 0 > fmax) fmax = $6 + 0
          if ($13 + 0 > hfmax) hfmax = $13 + 0
          if ($14 + 0 > humax) humax = $14 + 0
          if ($15 + 0 > htmax) htmax = $15 + 0
          if ($5 != prev && n > 1) changes++
          prev = $5
          if ($9 == "" && $7 == 1) { run++; if (run == 1) outages++; if (run > longest) longest = run } else run = 0
          if ($11 != pnet && n > 1) netchanges++
          pnet = $11
          if ($12 != "") diag[$12]++ }
        END {
          printf "INFO  %d samples, %d without traffic, %d with the tunnel down (VPN disconnected)\n", n, fails, down
          printf "INFO  %d outage(s) with the tunnel up but no traffic, longest %d sample(s); %d network change(s)\n", outages, longest, netchanges
          printf "INFO  app memory %s -> %s MB (max %.1f); hev %s -> %s MB (max %.1f)\n", a0, a1, amax, h0, h1, hmax
          printf "INFO  app open files %s -> %s (max %d); SSH worker set changed %d times\n", f0, f1, fmax, changes
          if (hfmax > 0) printf "INFO  hev open files: max %d (max %d UDP and %d TCP sockets)\n", hfmax, humax, htmax
          for (d in diag) printf "INFO  failed samples with %s: %d\n", d, diag[d]
        }' "$csv"
    info "in the diag column: dns = a lookup the way apps do it; udp53 = a lookup sent to 1.1.1.1 over UDP (hev's UDP relay and the app's DNS forwarder); tcp53 = the same over TCP (skips the forwarder); ip = HTTPS to 1.1.1.1 (no DNS); socks = HTTPS through the app's SOCKS port (no tunnel interface); ns = the nameserver macOS uses"
    [ -s "$outages" ] && info "hev's sockets and log at the start of each outage: $outages"
    info "a steady climb in memory or open files over hours, or many worker changes while idle, needs a look; paste this summary and the CSV"
    summary
}

# ---------------------------------------------------------------------------------------------
# Parts of dig's output: the header flags ("qr rd ra tc"), the reply size, the answer count.
dig_flags() { awk '/;; flags:/ { sub(/.*;; flags: /, ""); sub(/;.*/, ""); print; exit }'; }
dig_size() { awk '/MSG SIZE/ { print $NF; exit }'; }
dig_answers() { awk '/ANSWER: / { sub(/.*ANSWER: /, ""); sub(/,.*/, ""); print; exit }'; }
dig_has_flag() { case " $1 " in *" $2 "*) return 0 ;; *) return 1 ;; esac; }

# Every query goes to 1.1.1.1 over UDP, so it passes through utun, hev's UDP relay and the app's
# DNS forwarder and cache (Sprint 7, N5).
cmd_dns() {
    need_vpn
    local name="${DNS_BIG_NAME:-google.com}" type="${DNS_BIG_TYPE:-TXT}"
    local out size rsize flags n plain signed again nx1 nx2 nxname

    # Up to three tries: in the first seconds after connecting, the app may still be moving its
    # SSH workers (round 8b).
    for n in 1 2 3; do
        out="$(dig @1.1.1.1 +tcp +time=5 +tries=1 "$type" "$name" 2>/dev/null)"
        size="$(echo "$out" | dig_size)"
        [ -n "$size" ] && break
        [ "$n" -lt 3 ] && sleep 5
    done
    if [ -z "$size" ]; then
        fail "$type $name over TCP: no answer, so the size checks cannot run"
    else
        info "$type $name is $size bytes in full (asked over TCP)"
        out="$(dig @1.1.1.1 +notcp +noedns +ignore +time=5 +tries=1 "$type" "$name" 2>/dev/null)"
        flags="$(echo "$out" | dig_flags)"
        rsize="$(echo "$out" | dig_size)"
        if [ "$size" -gt 512 ]; then
            if dig_has_flag "$flags" tc && [ "${rsize:-99999}" -le 512 ]; then
                pass "without EDNS, the $size-byte answer came back truncated ($rsize bytes, flags: $flags)"
            else
                fail "without EDNS, a $size-byte answer must come back as at most 512 bytes with TC set (got ${rsize:-no reply} bytes, flags: ${flags:-none})"
            fi
            out="$(dig @1.1.1.1 +noedns +time=5 +tries=1 "$type" "$name" 2>/dev/null)"
            n="$(echo "$out" | dig_answers)"
            if echo "$out" | grep -q 'status: NOERROR' && [ "${n:-0}" -gt 0 ]; then
                pass "dig then asked again over TCP and got all $n records"
            else
                fail "dig's retry over TCP did not get the answer ($(echo "$out" | grep -o 'status: [A-Z]*' | head -1))"
            fi
        else
            warn "the answer is only $size bytes, too small to test truncation; run again with DNS_BIG_NAME=<name> DNS_BIG_TYPE=<type>"
        fi
        if [ "$size" -le 1232 ]; then
            out="$(dig @1.1.1.1 +notcp +bufsize=1232 +ignore +time=5 +tries=1 "$type" "$name" 2>/dev/null)"
            flags="$(echo "$out" | dig_flags)"
            if [ -n "$flags" ] && ! dig_has_flag "$flags" tc; then
                pass "with an EDNS size of 1232, the answer came back whole ($(echo "$out" | dig_size) bytes)"
            else
                fail "with an EDNS size of 1232, a $size-byte answer must come back whole (flags: ${flags:-no reply})"
            fi
        fi
    fi

    plain="$(dig @1.1.1.1 +notcp +nodnssec +time=5 +tries=1 A cloudflare.com 2>/dev/null)"
    signed="$(dig @1.1.1.1 +notcp +dnssec +time=5 +tries=1 A cloudflare.com 2>/dev/null)"
    again="$(dig @1.1.1.1 +notcp +nodnssec +time=5 +tries=1 A cloudflare.com 2>/dev/null)"
    if echo "$plain" | grep -qE '[[:space:]]IN[[:space:]]+A[[:space:]]' && ! echo "$plain" | grep -qE '[[:space:]]RRSIG[[:space:]]'; then
        pass "a plain query got addresses without signatures"
    else
        fail "a plain query for cloudflare.com should get addresses and no RRSIG"
    fi
    if echo "$signed" | grep -qE '[[:space:]]RRSIG[[:space:]]'; then
        pass "a DNSSEC query right after it got signatures, not the cached plain reply"
    else
        fail "a DNSSEC query (+dnssec) got no RRSIG: it was answered from the plain query's cache entry"
    fi
    if ! echo "$again" | grep -qE '[[:space:]]RRSIG[[:space:]]'; then
        pass "a plain query after that still got no signatures"
    else
        fail "a plain query got RRSIG records from the DNSSEC query's cache entry"
    fi

    # .invalid never exists (RFC 6761). Not example.com: its servers answer NOERROR with no
    # records for names that do not exist (round 8).
    nxname="nx-check-$(date +%s)-$$.invalid"
    nx1="$(dig @1.1.1.1 +notcp +time=5 +tries=1 A "$nxname" 2>/dev/null | grep -o 'status: [A-Z]*' | head -1)"
    nx2="$(dig @1.1.1.1 +notcp +time=5 +tries=1 A "$nxname" 2>/dev/null | grep -o 'status: [A-Z]*' | head -1)"
    check "a name that does not exist" "status: NXDOMAIN" "$nx1"
    check "the same name again, from the cache" "status: NXDOMAIN" "$nx2"

    info "the support bundle's dnsTruncatedReplies counter shows how often real apps got a truncated reply"
    summary
}

# Idle cost of the VPN's processes (plan N8), from one powermetrics sample of every process.
# Run it once connected and once disconnected, with the Mac idle, and compare. "Exited processes"
# counts every short-lived process on the Mac, including the helper's `sleep` (4 a second) and its
# network checks (every 2 s), so the difference between the two runs is the helper's share.
cmd_idle() {
    local secs="${1:-60}" plist helper_pids
    case "$secs" in ''|*[!0-9]*) fail "idle takes a whole number of seconds"; return ;; esac
    sudo -v || { fail "powermetrics needs root"; return; }
    plist="$(mktemp -t swiftsshvpn-idle)"
    helper_pids="$(pgrep -f 'vpn-helper\.sh' 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    if [ -n "$(our_utun)" ]; then info "VPN connected"; else info "VPN not connected"; fi
    info "sampling every process for $secs s; leave the Mac idle"
    if ! sudo /usr/bin/powermetrics --samplers tasks -i "$((secs * 1000))" -n 1 -f plist > "$plist" 2>/dev/null; then
        fail "powermetrics failed"
        rm -f "$plist"
        return
    fi
    if python3 - "$plist" "$helper_pids" <<'PY'
import plistlib, sys
raw = open(sys.argv[1], "rb").read().split(b"\0")
helper_pids = {int(p) for p in sys.argv[2].split(",") if p.strip()}
doc = None
for chunk in raw:
    chunk = chunk.strip()
    if chunk:
        try:
            doc = plistlib.loads(chunk)
            break
        except Exception:
            pass
if not isinstance(doc, dict) or not isinstance(doc.get("tasks"), list):
    print("INFO  powermetrics gave no task list")
    sys.exit(1)

def num(task, *keys):
    for k in keys:
        v = task.get(k)
        if isinstance(v, (int, float)):
            return float(v)
    return 0.0

def group(task):
    name = str(task.get("name", ""))
    pid = task.get("pid")
    if pid in helper_pids:
        return "helper script (vpn-helper.sh)"
    if name == "SwiftSshVPN":
        return "app"
    if name.startswith("com.swiftsshvpn") or name.startswith("SwiftSshVPNHelp"):
        return "helper daemon"
    if name.startswith("hev-socks5"):
        return "hev"
    if name == "ssh":
        return "ssh (all ssh processes)"
    if name == "DEAD_TASKS" or (isinstance(pid, int) and pid < 0):
        return "exited processes (whole Mac)"
    return None

totals = {}
all_cpu = 0.0
for t in doc["tasks"]:
    cpu = num(t, "cputime_ms_per_s")
    wakeups = num(t, "intr_wakeups_per_s") + num(t, "idle_wakeups_per_s")
    all_cpu += cpu
    g = group(t)
    if g:
        c = totals.setdefault(g, [0.0, 0.0, 0])
        c[0] += cpu
        c[1] += wakeups
        c[2] += 1
for g in ["app", "helper daemon", "helper script (vpn-helper.sh)", "hev", "ssh (all ssh processes)", "exited processes (whole Mac)"]:
    cpu, wakeups, n = totals.get(g, [0.0, 0.0, 0])
    print(f"INFO  {g:31} {cpu:7.2f} ms CPU/s  {wakeups:7.1f} wakeups/s  ({n} task(s))")
print(f"INFO  {'all processes':31} {all_cpu:7.2f} ms CPU/s")
PY
    then
        pass "powermetrics sample of $secs s"
    else
        fail "could not read powermetrics' output"
    fi
    rm -f "$plist"
    summary
}

cmd_cleanup() {
    need_sudo
    local vps utun_left
    vps="${VPS_IP:-$(cat "$STATE_FILE" 2>/dev/null)}"
    utun_left="$(our_utun)"
    check "no tunnel interface left (198.18.0.1)" "" "$utun_left"
    check "no IPv4 tunnel routes (0/1, 128.0/1) left" "0" \
        "$(/usr/sbin/netstat -rn -f inet 2>/dev/null | awk '($1 == "0/1" || $1 == "128.0/1") && $4 ~ /^utun/' | wc -l | tr -d ' ')"
    check "no IPv6 tunnel routes (::/1, 8000::/1) left" "0" \
        "$(/usr/sbin/netstat -rn -f inet6 2>/dev/null | awk '($1 == "::/1" || $1 == "8000::/1") && $NF ~ /^utun/' | wc -l | tr -d ' ')"
    if [ -n "$vps" ]; then
        # The helper's route is static (S in the flags). macOS also clones host routes for ordinary
        # traffic (W, no S), for example on Tailscale's utun when the exit node is this same VPS.
        # Those come and go by themselves and are only listed.
        check "no host route for the VPS $vps left" "0" \
            "$(/usr/sbin/netstat -rn -f inet 2>/dev/null | awk -v ip="$vps" '$1 == ip && $3 ~ /S/' | wc -l | tr -d ' ')"
        /usr/sbin/netstat -rn -f inet 2>/dev/null | awk -v ip="$vps" '$1 == ip {print "INFO  left: " $0}'
    else
        info "VPS address unknown (run 'routes' while connected first); skipped its host route check"
    fi
    check "kill switch rules removed" "0" "$(pf_rule_count)"
    check "no hev-socks5-tunnel process left" "0" "$(pgrep -f "$HEV_PATTERN" | wc -l | tr -d ' ')"
    check "no SSH workers left" "0" "$(ssh_worker_pids | wc -w | tr -d ' ')"

    check "no DNS servers left to restore" "0" \
        "$(sudo cat /var/db/swiftsshvpn/dns_journal 2>/dev/null | wc -l | tr -d ' ')"
    local svc dns
    while read -r svc; do
        dns="$(networksetup -getdnsservers "$svc" 2>/dev/null | tr '\n' ' ')"
        info "DNS for $svc: $dns"
        if [ "$dns" = "1.1.1.1 8.8.8.8 " ]; then
            warn "$svc has the VPN's default DNS servers; if you did not set them yourself: networksetup -setdnsservers \"$svc\" Empty"
        fi
    done < <(networksetup -listallnetworkservices 2>/dev/null | tail -n +2 | grep -v '^\*')

    local ts
    ts="$(tailscale_bin)"
    if [ -n "$ts" ] && "$ts" status --json >/dev/null 2>&1; then
        if "$ts" status --json 2>/dev/null | grep -q '"ExitNodeStatus"'; then
            info "Tailscale exit node: on (should match what you had before connecting)"
        else
            info "Tailscale exit node: off (should match what you had before connecting)"
        fi
    fi

    # Disconnect hands the network back (and turns a paused Tailscale exit node on again), which
    # can take several seconds, so allow up to 30 s.
    local t start waited
    start="$(date +%s)"
    while ! t="$(trace)"; do
        [ $(($(date +%s) - start)) -ge 30 ] && break
        sleep 2
    done
    waited=$(($(date +%s) - start))
    if [ -n "$t" ]; then
        set -- $t
        pass "internet reachable without the VPN after ${waited} s, egress $2"
    else
        fail "internet not reachable within 30 s after disconnect"
    fi
    summary
}

# ---------------------------------------------------------------------------------------------
# routewatch [secs]: records what happens to the route to the VPS while you plug an iPhone in by
# USB, unplug it, sleep and wake. In rounds 10 and 10b these made every ssh to the VPS fail with
# "Network is unreachable" while the default route kept its interface, gateway and address.
# Writes into a folder on the Desktop:
#   timeline.txt   every change, twice a second, of: a connect attempt to the VPS (only its
#                  immediate result; the socket closes before any SSH exchange), `route get` for
#                  the VPS, the physical default route and the interfaces' IPv4 addresses
#   snapshots.txt  the routing table (without the tunnel's bulk prefixes), interfaces and ARP
#                  entries at the start, at each moment the VPS becomes unreachable and at the end
#   monitor.txt    `route -n monitor`: every routing-table change macOS makes, timestamped
# Needs no root. Stops after secs (default 600) or at Ctrl-C.
cmd_routewatch() {
    local secs="${1:-600}" dir mon_pid
    need_vpn
    if ! command -v python3 >/dev/null 2>&1; then
        echo "python3 is needed (Xcode Command Line Tools)."
        exit 1
    fi
    dir="$HOME/Desktop/swiftsshvpn-routewatch-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$dir"
    info "recording for up to $secs s into $dir"
    info "now: plug the iPhone in by USB, wait 30 s, unplug it, wait 30 s; sleep the Mac for a minute and wake it; note the times"
    info "press Ctrl-C to stop early"

    (/sbin/route -n monitor 2>&1 | /usr/bin/perl -MTime::HiRes=time -MPOSIX=strftime -ne \
        'BEGIN { $| = 1 } my $t = time; printf "%s.%03d %s", strftime("%H:%M:%S", localtime $t), ($t - int $t) * 1000, $_') \
        > "$dir/monitor.txt" &
    mon_pid=$!

    trap 'true' INT
    python3 - "$VPS" "$secs" "$dir" <<'PY'
import errno, os, re, signal, socket, subprocess, sys, time

vps, secs, out = sys.argv[1], float(sys.argv[2]), sys.argv[3]
stop = False

def on_int(*_):
    global stop
    stop = True

signal.signal(signal.SIGINT, on_int)

def stamp():
    t = time.time()
    return time.strftime("%H:%M:%S", time.localtime(t)) + ".%03d" % int((t % 1) * 1000)

def run(args):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=3).stdout
    except Exception as e:
        return "(%s failed: %s)" % (args[0], e)

def probe():
    """The immediate result of a non-blocking connect to the VPS's SSH port: the route lookup
    and source-address choice happen here. Closed at once, before any SSH exchange."""
    family = socket.AF_INET6 if ":" in vps else socket.AF_INET
    s = socket.socket(family, socket.SOCK_STREAM)
    s.setblocking(False)
    try:
        code = s.connect_ex((vps, 22))
    finally:
        s.close()
    if code in (0, errno.EINPROGRESS):
        return "ok"
    return errno.errorcode.get(code, str(code))

def route_get(target):
    text = run(["/sbin/route", "-n", "get", target])
    fields = {}
    for line in text.splitlines():
        m = re.match(r"\s*(gateway|interface|flags):\s*(.*)", line)
        if m:
            fields[m.group(1)] = m.group(2).strip()
    if not fields:
        return "error: " + " ".join(text.split())[:120]
    return "%s via %s %s" % (fields.get("interface", "?"), fields.get("gateway", "-"), fields.get("flags", ""))

def addresses():
    pairs, name = [], None
    for line in run(["/sbin/ifconfig", "-a"]).splitlines():
        m = re.match(r"^([a-z0-9]+):", line)
        if m:
            name = m.group(1)
            continue
        m = re.match(r"\s+inet (\d+\.\d+\.\d+\.\d+)", line)
        if m and name and not name.startswith(("lo", "utun")):
            pairs.append("%s=%s" % (name, m.group(1)))
    return " ".join(pairs) or "none"

def physical_default():
    for line in run(["/usr/sbin/netstat", "-rn", "-f", "inet"]).splitlines():
        f = line.split()
        if len(f) >= 4 and f[0] == "default" and re.match(r"^\d+\.", f[1]) \
                and not re.match(r"^(utun|lo|gif|stf|awdl|llw|ppp|ipsec)", f[3]):
            return "%s via %s" % (f[3], f[1])
    return "none"

def snapshot(why):
    table = run(["/usr/sbin/netstat", "-rn", "-f", "inet"]).splitlines()
    keep = [l for l in table if l.startswith(("Destination", "default", vps + " ", "0/1", "128.0/1"))
            or "link#" in l or re.match(r"^(172\.20\.10|192\.168|10\.|169\.254)", l)]
    with open(os.path.join(out, "snapshots.txt"), "a") as f:
        f.write("===== %s %s\n" % (stamp(), why))
        f.write("--- route -n get %s\n%s" % (vps, run(["/sbin/route", "-n", "get", vps])))
        f.write("--- netstat -rn -f inet (default, VPS, links, local subnets)\n%s\n" % "\n".join(keep))
        f.write("--- ifconfig -a\n%s" % run(["/sbin/ifconfig", "-a"]))
        f.write("--- arp -an\n%s\n" % run(["/usr/sbin/arp", "-an"]))

timeline = open(os.path.join(out, "timeline.txt"), "a", buffering=1)

def emit(text):
    line = "%s %s" % (stamp(), text)
    print(line, flush=True)
    timeline.write(line + "\n")

snapshot("start")
end = time.time() + secs
last = {}
down_since = None
episodes = []
while not stop and time.time() < end:
    state = {
        "connect": probe(),
        "vps route": route_get(vps),
        "default": physical_default(),
        "addresses": addresses(),
    }
    for key, value in state.items():
        if last.get(key) != value:
            emit("%-9s %s" % (key, value))
    if state["connect"] != "ok" and down_since is None:
        down_since = time.time()
        snapshot("VPS unreachable: " + state["connect"])
    elif state["connect"] == "ok" and down_since is not None:
        episodes.append(time.time() - down_since)
        emit("connect   ok again after %.1f s" % episodes[-1])
        down_since = None
    last = state
    time.sleep(0.5)
snapshot("end")
if down_since is not None:
    emit("connect   still failing at the end (%.1f s)" % (time.time() - down_since))
print()
if episodes:
    print("INFO  the VPS was unreachable %d time(s): %s" % (len(episodes), ", ".join("%.1f s" % e for e in episodes)))
elif down_since is None:
    print("INFO  the VPS stayed reachable throughout")
PY
    trap - INT
    pkill -TERM -P "$mon_pid" 2>/dev/null
    wait "$mon_pid" 2>/dev/null
    info "files: $dir (timeline.txt, snapshots.txt, monitor.txt); upload the folder with the support bundle"
}

# ---------------------------------------------------------------------------------------------
# arpflush [rounds] [watch_secs]: which kind of route survives the gateway's ARP entry being
# flushed. In rounds 12 and 13 configd deleted it whenever a USB iPhone came or went and on wake,
# and for a few hundred milliseconds every route through the gateway failed with ENETUNREACH;
# running ssh workers died on their next write. Test routes to TEST-NET-3 addresses (packets to
# them go to the gateway and are dropped upstream):
#   host-via-gw     203.0.113.10  route add -host <ip> <gateway>            (as the VPS route is)
#   host-ifscope    203.0.113.11  route add -ifscope <if> -host <ip> <gateway>
#   bound-if        203.0.113.12  no host route; the socket is bound to the interface (IP_BOUND_IF)
#   vps             the VPS itself, through the helper's route (TCP connect only)
#   gateway         the gateway itself, on the local link
# Each round deletes the gateway's ARP entry (`arp -d`) and probes every 20 ms for 3 s: a TCP
# connect (its immediate result only; the socket closes at once) and, except for the VPS, a
# small UDP datagram sent on a connected socket, as an established connection would send. Then
# it watches for watch_secs (default 120) while you plug a USB iPhone in and unplug it.
# Round 14 showed every form failing alike, the gateway itself included, for 50 to 130 ms.
# With a third argument `static`, it pins the gateway's ARP entry first (`arp -s`), skips the
# rounds (`arp -d` would remove the pin) and only watches, to see whether configd's flush
# leaves a static entry alone. The pin is removed at the end. Setting and removing it each
# cause one short blip of their own, as `arp -d` does.
# Writes a report on the Desktop.
cmd_arpflush() {
    local rounds="${1:-5}" watch="${2:-120}" mode="${3:-}" mac=""
    # Global, not local: the EXIT trap runs after this function has returned. The trap uses
    # sudo without -n: a watch longer than sudo's 5 minutes left the pin in place in round 15.
    ARPFLUSH_PINNED=""
    need_sudo
    need_vpn
    if ! command -v python3 >/dev/null 2>&1; then
        echo "python3 is needed (Xcode Command Line Tools)."
        exit 1
    fi
    if [ -z "$GATEWAY" ] || [ -z "$PHYS" ]; then
        echo "No physical gateway found."
        exit 1
    fi
    if [ "$mode" = "static" ]; then
        mac=$(/usr/sbin/arp -n "$GATEWAY" 2>/dev/null | awk '$3 == "at" && $4 ~ /:/ {print $4; exit}')
        if [ -z "$mac" ]; then
            echo "Could not read the gateway's hardware address from: $(/usr/sbin/arp -n "$GATEWAY" 2>&1)"
            exit 1
        fi
        rounds=0
        # macOS's arp has taken more than one form for this; try each, first over the learned
        # entry and then after deleting it, and show what each one says.
        local pinned=0 attempt out
        for attempt in "plain" "ifscope" "-i" "delete+plain" "delete+ifscope" "delete+-i"; do
            case "$attempt" in
                delete+*) sudo -n /usr/sbin/arp -d "$GATEWAY" >/dev/null 2>&1 ;;
            esac
            case "$attempt" in
                *plain)   out=$(sudo -n /usr/sbin/arp -s "$GATEWAY" "$mac" 2>&1) ;;
                *ifscope) out=$(sudo -n /usr/sbin/arp -s "$GATEWAY" "$mac" ifscope "$PHYS" 2>&1) ;;
                *-i)      out=$(sudo -n /usr/sbin/arp -i "$PHYS" -s "$GATEWAY" "$mac" 2>&1) ;;
            esac
            if [ $? -eq 0 ] && /usr/sbin/arp -n "$GATEWAY" 2>/dev/null | grep -q permanent; then
                info "arp -s worked as: $attempt"
                pinned=1
                break
            fi
            info "arp -s as $attempt: ${out:-no output, but the entry is not permanent}"
        done
        if [ "$pinned" -ne 1 ]; then
            echo "Could not pin the gateway. Entry now: $(/usr/sbin/arp -n "$GATEWAY" 2>&1)"
            echo "Route to it: $(/sbin/route -n get "$GATEWAY" 2>&1 | awk '/interface:|gateway:|flags:/{printf "%s ", $0}')"
            exit 1
        fi
        ARPFLUSH_PINNED="$GATEWAY"
        info "pinned the gateway: $(/usr/sbin/arp -n "$GATEWAY" 2>&1)"
    fi
    sudo -n /sbin/route -n add -host 203.0.113.10 "$GATEWAY" >/dev/null 2>&1
    sudo -n /sbin/route -n add -ifscope "$PHYS" -host 203.0.113.11 "$GATEWAY" >/dev/null 2>&1
    trap 'sudo -n /sbin/route -n delete -host 203.0.113.10 >/dev/null 2>&1; sudo -n /sbin/route -n delete -ifscope "$PHYS" -host 203.0.113.11 >/dev/null 2>&1; if [ -n "${ARPFLUSH_PINNED:-}" ]; then for i in 1 2 3; do sudo /usr/sbin/arp -d "$ARPFLUSH_PINNED" >/dev/null 2>&1; /usr/sbin/arp -n "$ARPFLUSH_PINNED" 2>/dev/null | grep -q " permanent " || break; done; echo "INFO  removed the pin: $(/usr/sbin/arp -n "$ARPFLUSH_PINNED" 2>&1)"; fi' EXIT
    info "host-via-gw:  $(/sbin/route -n get 203.0.113.10 2>&1 | awk '/interface:|gateway:|flags:/{printf "%s ", $0}')"
    info "host-ifscope: $(/sbin/route -n get -ifscope "$PHYS" 203.0.113.11 2>&1 | awk '/interface:|gateway:|flags:/{printf "%s ", $0}')"
    info "$rounds rounds of deleting the gateway's ARP entry, then $watch s to plug a USB iPhone in and out (Ctrl-C ends the watch)"

    trap 'true' INT
    python3 - "$VPS" "$GATEWAY" "$PHYS" "$rounds" "$watch" <<'PY'
import errno, signal, socket, subprocess, sys, time

vps, gateway, phys, rounds, watch = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), float(sys.argv[5])

def arp_entry():
    out = subprocess.run(["/usr/sbin/arp", "-n", gateway], capture_output=True, text=True).stdout.strip()
    return out or "(no entry)"

def interfaces():
    return " ".join(sorted(name for _, name in socket.if_nameindex()))
IP_BOUND_IF = 25
ifindex = socket.if_nametoindex(phys)
stop = False

def on_int(*_):
    global stop
    stop = True

signal.signal(signal.SIGINT, on_int)

FORMS = [
    ("host-via-gw", "203.0.113.10", False, True),
    ("host-ifscope", "203.0.113.11", True, True),
    ("bound-if", "203.0.113.12", True, True),
    ("vps", vps, False, False),
    ("gateway", gateway, False, True),
]

def bound(s, bind):
    if bind:
        s.setsockopt(socket.IPPROTO_IP, IP_BOUND_IF, ifindex)
    return s

def tcp_probe(ip, bind):
    port = 22 if ip == vps else 9
    s = bound(socket.socket(socket.AF_INET, socket.SOCK_STREAM), bind)
    s.setblocking(False)
    try:
        code = s.connect_ex((ip, port))
    finally:
        s.close()
    return "ok" if code in (0, errno.EINPROGRESS) else errno.errorcode.get(code, str(code))

udp = {}
for name, ip, bind, use_udp in FORMS:
    if use_udp:
        s = bound(socket.socket(socket.AF_INET, socket.SOCK_DGRAM), bind)
        s.setblocking(False)
        try:
            s.connect((ip, 9))
        except OSError:
            pass
        udp[name] = s

# Only errors from this Mac's routing count. A refused or unreachable reply from the far end
# (an ICMP error reported on the next send) is not a routing failure.
LOCAL_ERRORS = {errno.ENETUNREACH, errno.ENETDOWN, errno.EADDRNOTAVAIL, errno.EHOSTUNREACH}

def udp_probe(name):
    try:
        udp[name].send(b"x")
        return "ok"
    except BlockingIOError:
        return "ok"
    except OSError as e:
        if e.errno not in LOCAL_ERRORS:
            return "ok"
        return errno.errorcode.get(e.errno, str(e.errno))

def sample():
    out = {}
    for name, ip, bind, use_udp in FORMS:
        out[name + " tcp"] = tcp_probe(ip, bind)
        if use_udp:
            out[name + " udp"] = udp_probe(name)
    return out

def stamp():
    t = time.time()
    return time.strftime("%H:%M:%S", time.localtime(t)) + ".%03d" % int((t % 1) * 1000)

def watch_window(seconds, t0, label):
    """Probes every 20 ms; returns {probe: [(start_ms, end_ms, errno)]} relative to t0."""
    windows, open_ = {}, {}
    end = time.time() + seconds
    last_check, last_arp, last_ifs = 0.0, None, None
    while not stop and time.time() < end:
        if label == "watch" and time.time() - last_check >= 0.5:
            # USB iPhones appear as new interfaces; the pin (if any) shows as "permanent".
            last_check = time.time()
            a, i = arp_entry(), interfaces()
            if a != last_arp:
                print("%s gateway ARP      %s" % (stamp(), a), flush=True)
                last_arp = a
            if i != last_ifs:
                print("%s interfaces       %s" % (stamp(), i), flush=True)
                last_ifs = i
        now = (time.time() - t0) * 1000
        for key, result in sample().items():
            if result != "ok" and key not in open_:
                open_[key] = (now, result)
                if label == "watch":
                    print("%s %-18s %s" % (stamp(), key, result), flush=True)
            elif result == "ok" and key in open_:
                start, err = open_.pop(key)
                windows.setdefault(key, []).append((start, now, err))
                if label == "watch":
                    print("%s %-18s ok again after %.0f ms" % (stamp(), key, now - start), flush=True)
        time.sleep(0.02)
    now = (time.time() - t0) * 1000
    for key, (start, err) in open_.items():
        windows.setdefault(key, []).append((start, None, err))
    return windows

keys = list(sample().keys())
print("INFO  before: " + ", ".join("%s=%s" % kv for kv in sample().items()))
totals = {k: [] for k in keys}
for r in range(1, rounds + 1):
    if stop:
        break
    subprocess.run(["sudo", "-n", "/usr/sbin/arp", "-d", "-i", phys, gateway], capture_output=True)
    subprocess.run(["sudo", "-n", "/usr/sbin/arp", "-d", gateway], capture_output=True)
    t0 = time.time()
    w = watch_window(3.0, t0, "round")
    print("\nround %d (%s): gateway ARP entry deleted" % (r, stamp()))
    for k in keys:
        spans = w.get(k, [])
        totals[k].extend(spans)
        if not spans:
            print("  %-18s ok throughout" % k)
        else:
            shown = "; ".join(
                "%s from +%.0f ms %s" % (err, s, ("to +%.0f ms" % e) if e is not None else "to the end (3 s)")
                for s, e, err in spans[:5])
            print("  %-18s %s%s" % (k, shown, (" (+%d more)" % (len(spans) - 5)) if len(spans) > 5 else ""))
    time.sleep(2)

if not stop and watch > 0:
    print("\nINFO  now plug a USB iPhone in; a minute later unplug it; repeat once, a minute apart. %d s, Ctrl-C ends it." % watch)
    w = watch_window(watch, time.time(), "watch")
    print("\nDuring the watch (failures per probe):")
    for k in keys:
        spans = w.get(k, [])
        lengths = ["%.0f ms" % (e - s) if e is not None else "to the end" for s, e, _ in spans]
        print("  %-18s %s" % (k, ("%d: %s" % (len(spans), ", ".join(lengths[:12]))) if spans else "none"))
    print("INFO  gateway ARP at the end: %s" % arp_entry())

if rounds > 0:
    print("\nSummary over the rounds (failures per probe):")
for k in (keys if rounds > 0 else []):
    spans = totals[k]
    if not spans:
        print("  %-18s none" % k)
    else:
        lengths = ["%.0f ms" % (e - s) if e is not None else ">3 s" for s, e, _ in spans]
        print("  %-18s %d: %s%s" % (k, len(spans), ", ".join(lengths[:12]), " ..." if len(lengths) > 12 else ""))
PY
    trap - INT
    summary
}

# ---------------------------------------------------------------------------------------------
# idletcp user@host [minutes] [key file]: release gate "an idle tunneled TCP session survives 30 minutes".
# The server must not be the VPS the VPN uses (its traffic bypasses the tunnel), and its sshd
# must not send keepalives itself (ClientAliveInterval 0, the OpenSSH default).
cmd_idletcp() {
    local target="${1:-}" minutes="${2:-35}" key="${3:-}" host out start took
    local opts=(-o ServerAliveInterval=0 -o TCPKeepAlive=no -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=30)
    if [ -z "$target" ]; then
        echo "Usage: Scripts/mac-validate.sh idletcp user@host [minutes] [key file]"
        exit 1
    fi
    if [ -n "$key" ]; then
        [ -f "$key" ] || { echo "No key file at $key"; exit 1; }
        opts+=(-i "$key" -o IdentitiesOnly=yes)
    fi
    need_vpn
    host="$(ssh -G "$target" 2>/dev/null | awk '$1 == "hostname" {print $2; exit}')"
    check "$target goes through the tunnel" "$UTUN" "$(route_if "${host:-$target}")"
    [ "$FAIL" -eq 0 ] || { echo "Use a server other than the VPN's own VPS."; summary; return; }
    # A failed login says nothing about idle connections, so it is not a FAIL.
    if ! ssh "${opts[@]}" "$target" true; then
        warn "could not log in to $target, so nothing was tested. Give the key the app's profile uses: idletcp $target $minutes ~/.ssh/KEY"
        summary
        return
    fi
    info "one ssh session to $target, silent for $minutes min; keep the Mac awake and on the same network"
    start="$(date +%s)"
    out="$(caffeinate -i ssh "${opts[@]}" \
        "$target" "sleep $((minutes * 60)); echo still-alive")"
    took=$(($(date +%s) - start))
    if [ "$out" = "still-alive" ]; then
        pass "the idle session still worked after $took s"
    else
        fail "the idle session ended after $took s of $((minutes * 60))"
    fi
    summary
}

# ---------------------------------------------------------------------------------------------
# upload [minutes]: release gate "no worker exits during a saturating upload". A full uplink
# delays SSH's keepalive replies, which must not make ssh give up.
cmd_upload() {
    local minutes="${1:-10}" before after pid gone=0 end n=0 bad=0 line code speed total=0
    need_vpn
    before="$(ssh_worker_pids)"
    info "SSH workers: $before"
    info "uploading for $minutes min to speed.cloudflare.com; Ctrl-C stops early without a result"
    end=$(($(date +%s) + minutes * 60))
    while [ "$(date +%s)" -lt "$end" ]; do
        line="$(head -c 20000000 /dev/zero | curl -s -m 300 -o /dev/null -w '%{http_code} %{speed_upload}' \
            -H 'Content-Type: application/octet-stream' --data-binary @- https://speed.cloudflare.com/__up)"
        code="${line%% *}"
        speed="${line##* }"
        speed="${speed%%.*}"
        n=$((n + 1))
        if [ "$code" = "200" ]; then
            total=$((total + 20))
            info "$(date +%T) 20 MB at $((speed * 8 / 1000)) kbit/s"
        else
            bad=$((bad + 1))
            info "$(date +%T) upload failed (HTTP ${code:-none})"
            sleep 2
        fi
    done
    after=" $(ssh_worker_pids) "
    for pid in $before; do
        case "$after" in *" $pid "*) ;; *) gone=$((gone + 1)) ;; esac
    done
    info "$total MB uploaded in $n requests"
    check "SSH workers that exited during the upload" "0" "$gone"
    check "uploads that failed" "0" "$bad"
    summary
}

# ---------------------------------------------------------------------------------------------
CMD="${1:-}"
[ $# -gt 0 ] && shift
case "$CMD" in
    routes|leak|fault|soak|dns|cleanup|idle|routewatch|arpflush|idletcp|upload) ;;
    *)
        sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'
        exit 1
        ;;
esac
REPORT="$HOME/Desktop/swiftsshvpn-$CMD-$(date +%Y%m%d-%H%M%S).txt"
exec > >(trap '' INT; tee "$REPORT") 2>&1
echo "SwiftSshVPN validation: $CMD $* · $(date) · macOS $(sw_vers -productVersion 2>/dev/null)"
"cmd_$CMD" "$@"
