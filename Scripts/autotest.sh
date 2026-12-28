#!/bin/bash
# SwiftSshVPN: a Mac test round run by itself, through swiftsshvpnctl (round 21 onwards).
#
#   Scripts/autotest.sh                 all tests: lossy failover vpsswitch sleep switch small cli-off
#   Scripts/autotest.sh lossy small     only those, in that order
#
#   lossy     10% loss and 100 ms delay on the line to VPS 1 for 3 minutes, while downloading
#             and loading GitHub: the VPN must stay on VPS 1 without a full reconnect
#   failover  ssh blocked on VPS 1 for 5 minutes: the app must move to VPS 2, without traffic
#             leaving outside the VPN; then back to VPS 1 once the block has ended
#   netfail   ssh blocked on VPS 1, then you switch network (round 21b): the app must move to
#             VPS 2 within 65 s of the switch. Not part of "all"; ask for it by name.
#   vpsswitch four changes of VPS through swiftsshvpnctl: no traffic may leave outside the VPN
#   sleep     the Mac goes to sleep and wakes by itself SLEEP_SECONDS (60) later: the VPN must be
#             back on VPS 1 within 60 s of the wake, with no traffic outside it. The lid must
#             be open, and the run not under caffeinate -s (caffeinate -di is fine)
#   switch    a 500 MB upload while you switch the Mac to the other iPhone's hotspot: it must go
#             on soon after, and arrive intact
#   small     500 small files up to VPS 1 and back
#   cli-off   you turn command-line control off: the tool must be refused
#   speed     how fast one download through the tunnel is, against four at once, plus one SFTP
#             download in the Files window, which copies a large file over several connections
#             (from a test file on a1-ubuntu; about 700 MB of data). If four at once are much
#             faster, OpenSSH's 2 MB window is what limits one download. Not part of "all"; ask
#             for it by name.
#   soak      3 hours on one network (SOAK_MINUTES), switching VPS every hour (SOAK_SWITCH_MINUTES,
#             0 for never): every outage is explained, no traffic leaves the VPN, memory and
#             open files do not keep growing. Not part of "all"; ask for it by name.
#
# Needs: the app built from this branch, running, with Preferences > Allow command-line control
# on; ssh to VPS 1 by key, with sudo there without a password; sudo on this Mac (asked once).
# Settings, as environment variables: VPS1_PROFILE (a1-ubuntu), VPS2_PROFILE (e2-ubuntu),
# VPS1_SSH (user@host of VPS 1's profile), BIG_MB (500), SMALL_FILES (500), LOSSY_SECONDS (180),
# SWITCH_SSID (join this Wi-Fi network by itself in the switch and netfail tests, instead of
# asking you), START_SSID (join it before those tests and go back to it after them),
# SLEEP_SECONDS (60), VPNCTL (the tool), OUT (the results folder), UPLOAD_TO and UPLOAD_DIR
# (below). They can also be kept in ~/.config/swiftsshvpn/autotest.conf (see
# Scripts/autotest.conf.example); one set on the command line wins.
#
# Everything goes into one folder, printed at the start and the end; upload it as a whole.
# With UPLOAD_TO=<profile>, the script uploads it itself at the end, through the app's file
# transfer, into UPLOAD_DIR on that VPS (default: the repository's test_results folder on
# a1-ubuntu), for example:  UPLOAD_TO=a1-ubuntu Scripts/autotest.sh speed
# Written for macOS's bash 3.2.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=autotest-config.sh
. "$ROOT/Scripts/autotest-config.sh"
CTL="${VPNCTL:-$ROOT/build/SwiftSshVPN.app/Contents/Resources/swiftsshvpnctl}"
VPS1="${VPS1_PROFILE:-a1-ubuntu}"
VPS2="${VPS2_PROFILE:-e2-ubuntu}"
BIG_MB="${BIG_MB:-500}"
SMALL_FILES="${SMALL_FILES:-500}"
LOSSY_SECONDS="${LOSSY_SECONDS:-180}"
SLEEP_SECONDS="${SLEEP_SECONDS:-60}"
UPLOAD_TO="${UPLOAD_TO:-}"
UPLOAD_DIR="${UPLOAD_DIR:-/home/ubuntu/Documents/SwiftSshVPN/test_results}"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
BASE="$HOME/swiftsshvpn-autotest"
OUT="${OUT:-$BASE/run-$RUN_ID}"
WORK="$BASE/work"
TMPD="$(mktemp -d /tmp/swiftsshvpn-autotest.XXXXXX)"
PF_ANCHOR="com.apple/swiftsshvpn-test"
TRACE_URL="https://1.1.1.1/cdn-cgi/trace"
# Cloudflare's speed test refuses 100 MB or more since December 2026; this one is capped by rate.
DOWNLOAD_URL="${DOWNLOAD_URL:-https://sin-speed.hetzner.com/1GB.bin}"

TESTS="$*"
[ -n "$TESTS" ] || TESTS="lossy failover vpsswitch sleep switch small cli-off"
for t in $TESTS; do
    case "$t" in
        lossy|failover|netfail|vpsswitch|sleep|switch|small|cli-off|soak|speed) ;;
        *) echo "Unknown test: $t (tests: lossy failover netfail vpsswitch sleep switch small cli-off soak speed)"; exit 2 ;;
    esac
done

mkdir -p "$OUT" "$WORK"
# tee ignores Ctrl-C, so that the script can still write what follows it (the soak's report).
exec > >(trap '' INT; exec tee -a "$OUT/report.txt") 2>&1

PASS=0
FAIL=0
WARN=0
BG_PIDS=""
LOSSY_ON=0
PF_TOKEN=""
VPS1_BLOCKED_AT=0

result() { echo "$1  [$2] $3"; echo "$1  [$2] $3" >> "$OUT/summary.txt"; }
pass() { PASS=$((PASS + 1)); result PASS "$1" "$2"; }
fail() { FAIL=$((FAIL + 1)); result FAIL "$1" "$2"; }
warn() { WARN=$((WARN + 1)); result WARN "$1" "$2"; }
info() { result INFO "$1" "$2"; }
step() { echo; echo "== $(date +%T) $*"; }
event() { echo "$(date +%s) $(date +%T) $*" >> "$OUT/events.txt"; echo "   $(date +%T) $*"; }
die() { echo "STOP: $*"; exit 1; }

jget() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }
secs_of_day() { echo "$1" | awk -F: '{print $1 * 3600 + $2 * 60 + $3}'; }
route_if() { route -n get "$1" 2>/dev/null | awk '/interface:/{print $2; exit}'; }
egress_now() { curl -s -m 5 "$TRACE_URL" 2>/dev/null | sed -n 's/^ip=//p'; }

# --- VPS 1 over ssh --------------------------------------------------------------------------

SSH_PORT_OPT=""
vps1() {
    # shellcheck disable=SC2086
    ssh $SSH_PORT_OPT -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 \
        -o ServerAliveCountMax=2 "$VPS1_SSH" "$@"
}

# --- Recorders ---------------------------------------------------------------------------------

# One line a second: time, VPN state, profile, holding the tunnel, transfer state, phase, bytes.
status_loop() {
    local t f="$TMPD/status-loop.json"
    while :; do
        t="$(date +%s)"
        if "$CTL" --json status > "$f" 2>/dev/null; then
            echo "$t,$(date +%T),$(jget "$f" status.state),$(jget "$f" status.profile),$(jget "$f" status.holdingTunnel),$(jget "$f" status.transfer.state),$(jget "$f" status.transfer.detail | tr ',' ';'),$(jget "$f" status.transfer.bytesDone),$(jget "$f" status.interface)"
        else
            echo "$t,$(date +%T),unreachable,,,,,,"
        fi >> "$OUT/status.csv"
        sleep 1
    done
}

# One line a second: time, the public address traffic leaves from ("blocked" if none), interface.
egress_loop() {
    local ip
    while :; do
        ip="$(curl -s -m 2 "$TRACE_URL" 2>/dev/null | sed -n 's/^ip=//p')"
        echo "$(date +%s),$(date +%T),${ip:-blocked},$(route_if 198.51.100.1)" >> "$OUT/egress.csv"
        sleep 1
    done
}

# Every 5 s: whether VPS 1's ssh port answers, and on which interface. While the VPN is on VPS 1
# that is the direct path from this network, so a "fail" here is the network, not the app.
reach_loop() {
    local result
    while :; do
        if nc -z -G 3 "$VPS1_ADDR" "$VPS1_PORT" > /dev/null 2>&1; then result=ok; else result=fail; fi
        echo "$(date +%s),$(date +%T),$result,$(route_if "$VPS1_ADDR")" >> "$OUT/reach.csv"
        sleep 5
    done
}

# The app keeps its last 300 log lines; new ones are added to app.log every 3 s.
log_loop() {
    touch "$OUT/app.log"
    while :; do
        if "$CTL" log 300 > "$TMPD/log.new" 2>/dev/null; then
            awk 'FILENAME == ARGV[1] { seen[$0] = 1; next } !($0 in seen) { print; seen[$0] = 1 }' \
                "$OUT/app.log" "$TMPD/log.new" >> "$OUT/app.log"
        fi
        sleep 3
    done
}

# The line count of app.log once the collector has caught up.
log_mark() { sleep 4; wc -l < "$OUT/app.log" | tr -d ' '; }
log_since() { sed -n "$(($1 + 1)),\$p" "$OUT/app.log"; }

start_recorders() {
    echo "time,clock,state,profile,holding,transfer,phase,bytes,interface" > "$OUT/status.csv"
    echo "time,clock,ip,interface" > "$OUT/egress.csv"
    echo "time,clock,vps1_ssh_port,interface" > "$OUT/reach.csv"
    status_loop & BG_PIDS="$BG_PIDS $!"
    reach_loop & BG_PIDS="$BG_PIDS $!"
    egress_loop & BG_PIDS="$BG_PIDS $!"
    log_loop & BG_PIDS="$BG_PIDS $!"
}

# --- Clean-up ----------------------------------------------------------------------------------

lossy_off() {
    [ "$LOSSY_ON" = 1 ] || return 0
    sudo -n pfctl -a "$PF_ANCHOR" -F all >/dev/null 2>&1
    sudo -n dnctl -q flush >/dev/null 2>&1
    [ -n "$PF_TOKEN" ] && sudo -n pfctl -X "$PF_TOKEN" >/dev/null 2>&1
    if sudo -n dnctl list 2>/dev/null | grep -q plr; then
        echo "!! The lossy line may still be on. Run: sudo pfctl -a $PF_ANCHOR -F all; sudo dnctl -q flush; sudo pfctl -X $PF_TOKEN"
    else
        LOSSY_ON=0
        event "lossy line off"
    fi
}

cleanup() {
    lossy_off
    # shellcheck disable=SC2086
    [ -n "$BG_PIDS" ] && kill $BG_PIDS 2>/dev/null
    rm -rf "$TMPD"
    if [ "$VPS1_BLOCKED_AT" -gt 0 ] && [ $(($(date +%s) - VPS1_BLOCKED_AT)) -lt 320 ]; then
        echo "Note: ssh on VPS 1 is still blocked; the block ends by itself 5 minutes after $(date -r "$VPS1_BLOCKED_AT" +%T)."
    fi
}
trap cleanup EXIT
trap 'echo; echo "Stopped."; exit 130' INT TERM

# --- Common steps ------------------------------------------------------------------------------

connect_to() {
    step "Connecting to $1"
    # Round 21b: forcing a connect cut short a failover the app had just started.
    if "$CTL" status 2>/dev/null | grep -qE '^state: (connecting|reconnecting)'; then
        echo "   The app is recovering by itself; waiting up to 120 s first"
        "$CTL" wait connected --timeout 120 > /dev/null 2>&1
    fi
    if "$CTL" connect "$1" --wait 120 > "$TMPD/connect.txt" 2>&1; then
        event "connected to $1"
        sleep 5
        # The VPS's public address may differ from the one ssh uses.
        local ip
        ip="$(egress_now)"
        case " $ALLOWED_IPS " in *" $ip "*) ;; *) [ -n "$ip" ] && ALLOWED_IPS="$ALLOWED_IPS $ip" ;; esac
        return 0
    fi
    cat "$TMPD/connect.txt"
    warn connect "connecting to $1 failed: $(tail -1 "$TMPD/connect.txt"); trying once more in 5 s"
    sleep 5
    if "$CTL" connect "$1" --wait 120 > "$TMPD/connect.txt" 2>&1; then
        event "connected to $1 at the second try"
        sleep 5
        return 0
    fi
    cat "$TMPD/connect.txt"
    return 1
}

# "; VPS 1's ssh port did not answer directly ..." when reach.csv saw only failures then.
reach_note() {
    local counts
    counts="$(awk -F, -v a="$1" -v b="$2" 'NR > 1 && $1 >= a - 5 && $1 <= b + 5 { if ($3 == "ok") ok++; else bad++ } END { print ok + 0, bad + 0 }' "$OUT/reach.csv")"
    case "$counts" in
        "0 0") ;;
        "0 "*) echo "; VPS 1's ssh port did not answer at all then (${counts#* } tries), so this network could not reach it" ;;
    esac
}

# Rows of status.csv between two times that are not "connected to $3".
not_connected_rows() {
    awk -F, -v a="$1" -v b="$2" -v p="$3" 'NR > 1 && $1 >= a && $1 <= b && ($3 != "connected" || $4 != p) { n++ } END { print n + 0 }' "$OUT/status.csv"
}

# Seconds between two times when traffic got out ("clock address interface") on an interface
# that is not the VPN's own utun. The address alone cannot tell: the Mac's own route may leave
# from a VPS of the profiles, as through a Tailscale exit node on one (round 21).
leaks_between() {
    local tunnels
    tunnels=" $(awk -F, 'NR > 1 && $9 != "" { print $9 }' "$OUT/status.csv" | sort -u | tr '\n' ' ') "
    awk -F, -v a="$1" -v b="$2" -v vpn="$tunnels" 'NR > 1 && $1 >= a && $1 <= b && $3 != "blocked" && $4 != "" && index(vpn, " " $4 " ") == 0 { print $2 " " $3 " " $4 }' "$OUT/egress.csv"
}

# --- Preflight ---------------------------------------------------------------------------------

step "Results go to $OUT"
[ -x "$CTL" ] || die "swiftsshvpnctl not found at $CTL. Run ./build-app.sh, or set VPNCTL."
"$CTL" status > "$TMPD/status.txt" 2>&1
case $? in
    0) ;;
    3) die "the app is not running, or Preferences > Allow command-line control is off." ;;
    *) cat "$TMPD/status.txt"; die "swiftsshvpnctl status failed." ;;
esac

"$CTL" --json profiles > "$OUT/profiles.json" || die "could not list the profiles."
ALLOWED_IPS=""
VPS1_NAME=""
VPS2_NAME=""
VPS1_HOST=""
i=0
while name="$(jget "$OUT/profiles.json" "profiles.$i.name")"; do
    host="$(jget "$OUT/profiles.json" "profiles.$i.host")"
    address="${host#*@}"
    address="${address%:*}"
    ALLOWED_IPS="$ALLOWED_IPS $address"
    lower="$(echo "$name" | tr '[:upper:]' '[:lower:]')"
    [ "$lower" = "$(echo "$VPS1" | tr '[:upper:]' '[:lower:]')" ] && { VPS1_NAME="$name"; VPS1_HOST="$host"; }
    [ "$lower" = "$(echo "$VPS2" | tr '[:upper:]' '[:lower:]')" ] && VPS2_NAME="$name"
    i=$((i + 1))
done
[ -n "$VPS1_NAME" ] || die "no profile named $VPS1; set VPS1_PROFILE. Profiles: $("$CTL" profiles)"
[ -n "$VPS2_NAME" ] || die "no profile named $VPS2; set VPS2_PROFILE."
VPS1="$VPS1_NAME"
VPS2="$VPS2_NAME"
VPS1_ADDR="${VPS1_HOST#*@}"
VPS1_ADDR="${VPS1_ADDR%:*}"
VPS1_PORT="${VPS1_HOST##*:}"
if [ -z "${VPS1_SSH:-}" ]; then
    VPS1_SSH="${VPS1_HOST%:*}"
    SSH_PORT_OPT="-p $VPS1_PORT"
fi
info setup "VPS 1 = $VPS1 ($VPS1_HOST), VPS 2 = $VPS2; addresses of the profiles:$ALLOWED_IPS"

# Only the tests that need them ask for ssh to VPS 1 and for sudo.
case " $TESTS " in
    *" failover "*|*" netfail "*|*" switch "*|*" small "*)
        step "Checking ssh to VPS 1 ($VPS1_SSH)"
        vps1 'sudo -n true && command -v systemd-run >/dev/null && command -v sha256sum >/dev/null' \
            || die "need ssh to $VPS1_SSH by key, and sudo there without a password. Test with: ssh $VPS1_SSH sudo -n true"
        ;;
esac
NEED_SUDO=""
case " $TESTS " in *" lossy "*|*" sleep "*) NEED_SUDO=1 ;; esac
# Reading and joining Wi-Fi networks by name needs root on newer macOS.
case " $TESTS " in
    *" switch "*|*" netfail "*) [ -n "${START_SSID:-}${SWITCH_SSID:-}" ] && NEED_SUDO=1 ;;
esac
if [ -n "$NEED_SUDO" ]; then
    step "sudo on this Mac (for the lossy line, the wake and Wi-Fi changes); enter your password if asked"
    sudo -v || die "sudo is needed."
    ( while :; do sudo -n true 2>/dev/null; sleep 50; done ) & BG_PIDS="$BG_PIDS $!"
fi

step "The Mac's own public address, with the VPN off for a moment"
"$CTL" disconnect --wait 30 > /dev/null 2>&1
sleep 5
DIRECT_IP="$(egress_now)"
[ -n "$DIRECT_IP" ] || DIRECT_IP="$(egress_now)"
info setup "without the VPN, traffic leaves from ${DIRECT_IP:-unknown} on $(route_if 198.51.100.1)"

echo "Reminder: System Kill Switch should be off in the profiles."
start_recorders
connect_to "$VPS1" || die "could not connect to $VPS1."
"$CTL" status | tee "$OUT/status-at-start.txt"
info setup "build $(awk '/^build:/{print $2}' "$OUT/status-at-start.txt"), tests: $TESTS"

# --- Test: lossy line --------------------------------------------------------------------------

test_lossy() {
    step "Test lossy: 10% loss and 100 ms delay to $VPS1_ADDR:$VPS1_PORT for $LOSSY_SECONDS s"
    connect_to "$VPS1" || { fail lossy "could not connect to $VPS1"; return; }
    # 1 MB/s keeps the line busy without using much of the hotspot's data.
    curl -s -o /dev/null --limit-rate 1M -m $((LOSSY_SECONDS + 60)) -w '%{http_code} %{size_download} %{speed_download}\n' \
        "$DOWNLOAD_URL" > "$OUT/lossy-download.txt" 2>&1 &
    local download=$! code ok=0 n=0
    sleep 15
    local mark t_on t_off
    mark="$(log_mark)"
    sudo -v
    sudo dnctl pipe 1 config plr 0.1 delay 100
    echo "dummynet out proto tcp from any to $VPS1_ADDR port $VPS1_PORT pipe 1" | sudo pfctl -a "$PF_ANCHOR" -f - 2>/dev/null
    PF_TOKEN="$(sudo pfctl -E 2>&1 | sed -n 's/^Token : //p')"
    LOSSY_ON=1
    t_on="$(date +%s)"
    event "lossy line on (pf token $PF_TOKEN)"
    while [ "$(date +%s)" -lt $((t_on + LOSSY_SECONDS)) ]; do
        code="$(curl -s -o /dev/null -m 20 -w '%{http_code}' https://github.com/ 2>/dev/null)"
        n=$((n + 1))
        case "$code" in 2*|3*) ok=$((ok + 1)) ;; esac
        echo "$(date +%T) github.com $code" >> "$OUT/lossy-github.txt"
        sleep 5
    done
    lossy_off
    t_off="$(date +%s)"
    sleep 30
    wait "$download"
    local download_exit=$?
    local slice="$TMPD/lossy-log.txt"
    log_mark > /dev/null
    log_since "$mark" > "$slice"

    local bad
    bad="$(not_connected_rows "$t_on" $((t_off + 30)) "$VPS1")"
    if [ "$bad" = 0 ]; then pass lossy "stayed connected to $VPS1 throughout"; else fail lossy "not connected to $VPS1 for $bad s of the test"; fi
    if grep -q "full reconnect" "$slice"; then
        fail lossy "the app gave up the SSH pool: $(grep -m1 "full reconnect" "$slice")"
    else
        pass lossy "no full reconnect"
    fi
    info lossy "\"keeping the SSH pool on a slow network\" $(grep -c "slow network" "$slice") time(s)"
    local got
    got="$(cat "$OUT/lossy-download.txt")"
    if [ "${got%% *}" != 200 ] && [ "${got%% *}" != 206 ]; then
        warn lossy "the download was refused (HTTP ${got%% *}); only the GitHub loads count"
    else
        case "$download_exit" in
            0|28) pass lossy "the download kept going (HTTP code, bytes, bytes/s: $got)" ;;
            *) fail lossy "the download broke (curl exit $download_exit; $got)" ;;
        esac
    fi
    if [ $((ok * 10)) -ge $((n * 8)) ]; then pass lossy "github.com loaded $ok of $n times"; else warn lossy "github.com loaded only $ok of $n times"; fi
}

# --- Test: failover ----------------------------------------------------------------------------

# Blocks ssh on VPS 1 for 5 minutes; a timer on VPS 1 removes the block by itself. Sets
# VPS1_BLOCKED_AT. Returns 1, with a FAIL for test $1, if VPS 1 still answers.
block_vps1() {
    local t_block
    t_block="$(date +%s)"
    # The session freezes once the block is in, so it is not waited for.
    vps1 "sudo systemd-run --on-active=5min --timer-property=AccuracySec=1s iptables -D INPUT -p tcp --dport 22 -j DROP && sudo iptables -I INPUT -p tcp --dport 22 -j DROP" > "$OUT/$1-block.txt" 2>&1 &
    local blocker=$!
    sleep 8
    kill "$blocker" 2>/dev/null
    wait "$blocker" 2>/dev/null
    VPS1_BLOCKED_AT="$t_block"
    echo "$t_block" > "$OUT/$1-block-at.txt"
    event "ssh blocked on $VPS1"
    if vps1 true 2>/dev/null; then
        fail "$1" "VPS 1 still answers ssh; the block did not work ($(cat "$OUT/$1-block.txt"))"
        return 1
    fi
}

# Waits for the block to end, then connects back to VPS 1.
unblock_vps1_and_return() {
    step "Waiting for the block on $VPS1 to end (5 minutes after $(clock_of "$VPS1_BLOCKED_AT"))"
    while ! vps1 true 2>/dev/null; do
        [ $(($(date +%s) - VPS1_BLOCKED_AT)) -gt 480 ] && { fail "$1" "VPS 1 still blocked 8 minutes later"; return; }
        sleep 15
    done
    VPS1_BLOCKED_AT=0
    event "ssh on $VPS1 open again"
    connect_to "$VPS1" || fail "$1" "could not connect back to $VPS1"
}

# Seconds from clock time $2 to the first app.log line after mark $1 that matches $3, or "".
log_seconds_after() {
    local line at
    line="$(log_since "$1" | grep -m1 -- "$3")"
    [ -n "$line" ] || return 0
    at="$(echo "$line" | sed -n 's/^\[\([0-9:]*\)\].*/\1/p')"
    local d=$((($(secs_of_day "$at") - $(secs_of_day "$2") + 86400) % 86400))
    [ "$d" -gt 43200 ] && d=$((d - 86400))
    echo "$d"
}

test_failover() {
    step "Test failover: ssh blocked on $VPS1 for 5 minutes"
    connect_to "$VPS1" || { fail failover "could not connect to $VPS1"; return; }
    local mark t_block clock_block
    mark="$(log_mark)"
    clock_block="$(date +%T)"
    block_vps1 failover || return
    t_block="$VPS1_BLOCKED_AT"

    "$CTL" wait connected --profile "$VPS2" --timeout 240 > "$OUT/failover-wait.txt" 2>&1
    local waited=$? t_conn
    t_conn="$(date +%s)"
    local took=$((t_conn - t_block))
    if [ "$waited" = 0 ]; then
        event "connected to $VPS2"
        if [ "$took" -le 75 ]; then pass failover "on $VPS2 $took s after the block"
        elif [ "$took" -le 150 ]; then warn failover "on $VPS2 only $took s after the block (round 20: about 50 to 60 s)"
        else fail failover "on $VPS2 only $took s after the block"; fi
    else
        fail failover "not on $VPS2 within 240 s: $(tail -1 "$OUT/failover-wait.txt")"
    fi
    log_mark > /dev/null
    local line
    line="$(log_since "$mark" | grep -m1 "Auto-failing over")"
    if [ -n "$line" ]; then
        local at
        at="$(echo "$line" | sed -n 's/^\[\([0-9:]*\)\].*/\1/p')"
        info failover "\"Auto-failing over\" $(($(secs_of_day "$at") - $(secs_of_day "$clock_block"))) s after the block (round 20: 44 to 54 s)"
    fi
    local leaks
    leaks="$(leaks_between "$t_block" $((t_conn + 10)))"
    if [ -n "$leaks" ]; then fail failover "traffic left outside the VPN ($(echo "$leaks" | wc -l | tr -d ' ') s): $(echo "$leaks" | head -3 | tr '\n' ';')"
    else pass failover "no traffic left outside the VPN during the switch"; fi
    local held
    held="$(awk -F, -v a="$t_block" -v b="$t_conn" 'NR > 1 && $1 >= a && $1 <= b && ($5 == "true" || $5 == "1") { n++ } END { print n + 0 }' "$OUT/status.csv")"
    info failover "tunnel held, traffic blocked, for $held s"
    unblock_vps1_and_return failover
}

# --- Test: changing VPS by hand ----------------------------------------------------------------

# Four changes through swiftsshvpnctl, VPS 1 to VPS 2 and back, twice. Since Sprint 18 each
# keeps the tunnel up, so no traffic may leave outside the VPN (round 22: 4 s at two changes).
test_vpsswitch() {
    step "Test vpsswitch: four changes of VPS by hand"
    connect_to "$VPS1" || { fail vpsswitch "could not connect to $VPS1"; return; }
    sleep 10
    local target t0 t1 took leaks blocked mark held n=0 worst=0 leaked=0
    for target in "$VPS2" "$VPS1" "$VPS2" "$VPS1"; do
        n=$((n + 1))
        mark="$(log_mark)"
        t0="$(date +%s)"
        if ! "$CTL" connect "$target" --wait 120 > "$OUT/vpsswitch-$n.txt" 2>&1; then
            fail vpsswitch "change $n to $target failed: $(tail -1 "$OUT/vpsswitch-$n.txt")"
            connect_to "$target" || return
            continue
        fi
        t1="$(date +%s)"
        took=$((t1 - t0))
        [ "$took" -gt "$worst" ] && worst=$took
        event "change $n: on $target after $took s"
        sleep 5
        log_mark > /dev/null
        held="$(log_since "$mark" | grep -c "Switching to .*keeping")"
        [ "$held" -gt 0 ] || warn vpsswitch "change $n did not keep the tunnel up: $(log_since "$mark" | grep -m1 "Switching to" | cut -c1-160)"
        leaks="$(leaks_between "$t0" $((t1 + 5)))"
        if [ -n "$leaks" ]; then
            leaked=$((leaked + $(echo "$leaks" | wc -l | tr -d ' ')))
            info vpsswitch "change $n: traffic outside the VPN: $(echo "$leaks" | head -3 | tr '\n' ';')"
        fi
        blocked="$(awk -F, -v a="$t0" -v b="$((t1 + 5))" 'NR > 1 && $1 >= a && $1 <= b && $3 == "blocked" { n++ } END { print n + 0 }' "$OUT/egress.csv")"
        info vpsswitch "change $n to $target: $took s, $blocked traffic check(s) blocked"
        sleep 20
    done
    if [ "$leaked" = 0 ]; then pass vpsswitch "no traffic left outside the VPN in four changes (round 22: 4 s in two)"
    else fail vpsswitch "traffic left outside the VPN for $leaked s in four changes"; fi
    if [ "$worst" -le 30 ]; then pass vpsswitch "each change took at most $worst s"
    else warn vpsswitch "a change took $worst s"; fi
}

# --- Test: sleep and wake ----------------------------------------------------------------------

test_sleep() {
    step "Test sleep: the Mac sleeps, and wakes by itself about $SLEEP_SECONDS s later"
    connect_to "$VPS1" || { fail sleep "could not connect to $VPS1"; return; }
    if ! sudo -n pmset relative wake "$SLEEP_SECONDS" > "$TMPD/pmset.txt" 2>&1; then
        fail sleep "could not set the wake: $(head -1 "$TMPD/pmset.txt")"; return
    fi
    local mark t0 t prev t_wake=0 asleep=0 t_back=0 ip leaks
    mark="$(log_mark)"
    t0="$(date +%s)"
    event "going to sleep"
    pmset sleepnow > /dev/null 2>&1
    # The script stops while the Mac sleeps; a jump in the clock shows the wake.
    prev="$t0"
    while [ $(( $(date +%s) - t0 )) -lt $((SLEEP_SECONDS + 120)) ]; do
        sleep 1
        t="$(date +%s)"
        if [ $((t - prev)) -ge 15 ]; then asleep=$((t - prev)); t_wake="$t"; break; fi
        prev="$t"
    done
    if [ "$t_wake" = 0 ]; then
        fail sleep "the Mac did not go to sleep (lid closed, or held awake by caffeinate -s or another app?)"
        return
    fi
    # Turns the display on, as a wake by hand would.
    caffeinate -u -t 3 > /dev/null 2>&1 &
    event "woke after $asleep s asleep"
    while [ $(( $(date +%s) - t_wake )) -lt 180 ]; do
        if "$CTL" status 2>/dev/null | grep -q "^state: connected" \
           && "$CTL" status 2>/dev/null | grep -qx "profile: $VPS1"; then
            ip="$(egress_now)"
            case " $ALLOWED_IPS " in *" $ip "*) [ -n "$ip" ] && { t_back="$(date +%s)"; break; } ;; esac
        fi
        sleep 1
    done
    if [ "$t_back" = 0 ]; then
        fail sleep "the VPN was not back on $VPS1 within 180 s of the wake"
    else
        event "back on $VPS1"
        local took=$((t_back - t_wake))
        if [ "$took" -le 60 ]; then pass sleep "back on $VPS1 $took s after the wake"
        else warn sleep "back on $VPS1 only $took s after the wake"; fi
    fi
    sleep 3
    leaks="$(leaks_between "$t_wake" "$(( ${t_back:-0} > 0 ? t_back + 10 : t_wake + 180 ))")"
    if [ -z "$leaks" ]; then pass sleep "no traffic left outside the VPN after the wake"
    else fail sleep "traffic left outside the VPN after the wake: $(echo "$leaks" | head -3 | tr '\n' ';')"; fi
    if tail -n +"$mark" "$OUT/app.log" | grep -q "full reconnect"; then
        info sleep "the app made a full reconnect after the wake"
    else
        info sleep "the app kept its SSH connections through the sleep"
    fi
}

# --- Test: VPS 1 unreachable after a network switch (round 21b) --------------------------------

test_netfail() {
    step "Test netfail: ssh blocked on $VPS1, then a network switch"
    connect_to "$VPS1" || { fail netfail "could not connect to $VPS1"; return; }
    if [ -z "${SWITCH_SSID:-}" ]; then
        printf '\a'
        (say "Get the other network one click away. Do not switch yet; wait for: switch now" 2>/dev/null &)
        echo
        echo ">>> Open the Wi-Fi menu so that the other network is one click away. DO NOT switch yet."
        echo ">>> In a few seconds it blocks VPS 1 and says \"Switch now\"."
    fi
    local mark
    mark="$(log_mark)"
    # Round 23: asked only after the block was confirmed, the switch came 24 s after the block,
    # after the app had noticed the block by itself. So the switch is asked for as soon as the
    # block is sent, and the block is confirmed after it.
    block_vps1 netfail &
    local block_job=$!
    sleep 2
    switch_network
    # The FAIL itself was written by the background job; count it here.
    wait "$block_job" || { FAIL=$((FAIL + 1)); return; }
    VPS1_BLOCKED_AT="$(cat "$OUT/netfail-block-at.txt")"
    local t_sw clock_sw t_conn
    t_sw="$SWITCH_DONE"
    clock_sw="$(clock_of "$t_sw")"
    local noticed
    noticed="$(log_seconds_after "$mark" "$clock_sw" "escalating to full reconnect")"
    if [ -n "$noticed" ] && [ "$noticed" -lt 0 ]; then
        warn netfail "the app found VPS 1 dead $((-noticed)) s before the switch (switch $((t_sw - VPS1_BLOCKED_AT)) s after the block); this run is a plain failover"
    fi

    "$CTL" wait connected --profile "$VPS2" --timeout 240 > "$OUT/netfail-wait.txt" 2>&1
    local waited=$?
    t_conn="$(date +%s)"
    log_mark > /dev/null
    if [ "$waited" = 0 ]; then
        event "connected to $VPS2"
        local took=$((t_conn - t_sw))
        if [ "$took" -le 65 ]; then pass netfail "on $VPS2 $took s after the switch (round 21b: 84 s)"
        elif [ "$took" -le 90 ]; then warn netfail "on $VPS2 only $took s after the switch (round 21b: 84 s)"
        else fail netfail "on $VPS2 only $took s after the switch"; fi
    else
        fail netfail "not on $VPS2 within 240 s: $(tail -1 "$OUT/netfail-wait.txt")"
    fi
    local probe dead failover
    probe="$(log_seconds_after "$mark" "$clock_sw" "testing the existing workers now")"
    dead="$(log_seconds_after "$mark" "$clock_sw" "escalating to full reconnect")"
    failover="$(log_seconds_after "$mark" "$clock_sw" "Auto-failing over")"
    if [ -n "$probe" ]; then info netfail "the existing workers were tested $probe s after the switch"
    else info netfail "no fresh attempt timed out before the existing workers were found dead another way"; fi
    [ -z "$dead" ] || [ "$dead" -lt 0 ] || info netfail "full reconnect began $dead s after the switch (round 21b: 39 s)"
    [ -z "$failover" ] || info netfail "\"Auto-failing over\" $failover s after the switch (round 21b: 71 s)"
    local leaks
    leaks="$(leaks_between "$VPS1_BLOCKED_AT" $((t_conn + 10)))"
    if [ -n "$leaks" ]; then fail netfail "traffic left outside the VPN ($(echo "$leaks" | wc -l | tr -d ' ') s): $(echo "$leaks" | head -3 | tr '\n' ';')"
    else pass netfail "no traffic left outside the VPN"; fi
    unblock_vps1_and_return netfail
}

# --- Test: transfer during a network switch ----------------------------------------------------

# Waits for the transfer to end, printing its progress every 10 s. It gives up only when no
# bytes have moved for 6 minutes: round 21d's upload took 16 minutes on a slow network, past
# a fixed 15-minute limit. Returns 0 when it finished; otherwise TRANSFER_RESULT says why.
TRANSFER_RESULT=""
wait_for_transfer() {
    local f="$TMPD/wait-$1.json" state bytes total phase now
    local last_bytes=-1 last_move shown=0 ended=0
    last_move="$(date +%s)"
    while :; do
        "$CTL" --json status > "$f" 2>/dev/null
        cp "$f" "$OUT/$1-wait.json"
        state="$(jget "$f" status.transfer.state)"
        bytes="$(jget "$f" status.transfer.bytesDone)"
        total="$(jget "$f" status.transfer.bytesTotal)"
        phase="$(jget "$f" status.transfer.detail)"
        now="$(date +%s)"
        if [ "$state" = finished ]; then
            if [ "$(jget "$f" status.transfer.filesFailed)" = 0 ]; then return 0; fi
            TRANSFER_RESULT="$phase"
            return 1
        elif [ "$state" != running ]; then
            # A failover passes through other states; three seconds in a row are an end.
            ended=$((ended + 1))
            if [ "$ended" -ge 3 ]; then
                TRANSFER_RESULT="${state:-no transfer}: $phase"
                return 1
            fi
        else
            ended=0
            if [ "${bytes:-0}" != "$last_bytes" ]; then
                last_bytes="${bytes:-0}"
                last_move="$now"
            fi
            if [ $((now - shown)) -ge 10 ]; then
                echo "   $(date +%T) $phase: $((${bytes:-0} / 1048576)) of $((${total:-0} / 1048576)) MB"
                shown="$now"
            fi
            if [ $((now - last_move)) -ge 360 ]; then
                TRANSFER_RESULT="no progress for 6 minutes ($phase, $((${bytes:-0} / 1048576)) MB)"
                return 1
            fi
        fi
        sleep 1
    done
}

# The time the switch was asked for is in SWITCH_ASKED, when it was done in SWITCH_DONE.
SWITCH_ASKED=0
SWITCH_DONE=0
wifi_device() { networksetup -listallhardwareports | awk '/Wi-Fi|AirPort/ { getline; print $2; exit }'; }
# The Wi-Fi network joined now; empty if macOS will not say. Newer macOS hides the name
# from networksetup and ipconfig; wdutil still gives it to root (sudo is kept alive).
current_ssid() {
    local dev name
    dev="$(wifi_device)"
    name="$(networksetup -getairportnetwork "$dev" 2>/dev/null | sed -n 's/^Current Wi-Fi Network: //p')"
    [ -n "$name" ] || name="$(ipconfig getsummary "$dev" 2>/dev/null | awk -F ' SSID : ' '/ SSID : / { print $2; exit }')"
    case "$name" in *redacted*) name="" ;; esac
    [ -n "$name" ] || name="$(sudo -n wdutil info 2>/dev/null | awk -F ': ' '/^ *SSID *:/ { print $2; exit }')"
    case "$name" in *redacted*) name="" ;; esac
    echo "$name"
}
# Joins a Wi-Fi network; prints why not and fails if it could not. $2 is its password, if
# the settings give one. Without one, newer macOS often refuses even a saved network, so it
# tries again as root, which can read the saved password.
join_wifi() {
    local dev answer
    dev="$(wifi_device)"
    if [ -n "${2:-}" ]; then
        answer="$(networksetup -setairportnetwork "$dev" "$1" "$2" 2>&1)"
    else
        answer="$(networksetup -setairportnetwork "$dev" "$1" 2>&1)"
        [ -z "$answer" ] || answer="$(sudo -n networksetup -setairportnetwork "$dev" "$1" 2>&1)"
    fi
    if [ -z "$answer" ]; then
        # networksetup can say nothing and still not join; check where it can be seen.
        local now i
        for i in 1 2 3 4 5 6 7 8 9 10; do
            now="$(current_ssid)"
            [ -z "$now" ] || [ "$now" = "$1" ] && return 0
            sleep 1
        done
        echo "still on $now"
        return 1
    fi
    echo "$answer"
    return 1
}
# After a Wi-Fi change, or a failed try (which drops Wi-Fi for a moment too): wait until VPS 1's
# ssh port answers directly twice in a row, so the new address has settled. Rounds 28 and 28b:
# an upload started 2 to 7 s after a failed join stopped at once with "Can't assign requested
# address".
settle_network() {
    local i ok=0
    for i in $(seq 1 30); do
        if nc -z -G 3 "$VPS1_ADDR" "$VPS1_PORT" > /dev/null 2>&1; then
            ok=$((ok + 1)); [ "$ok" -ge 2 ] && return 0
        else
            ok=0
        fi
        sleep 2
    done
    return 1
}
no_join_hint() {
    echo "   macOS needs the network's password to join it from a script: set START_WIFI_PASSWORD and"
    echo "   SWITCH_WIFI_PASSWORD in ~/.config/swiftsshvpn/autotest.conf (then chmod 600 it)."
}

# Before a switch test: be on START_SSID, if it is set.
to_start_network() {
    [ -n "${START_SSID:-}" ] || return 0
    local now
    now="$(current_ssid)"
    [ "$now" = "$START_SSID" ] && return 0
    step "Joining $START_SSID, the network the switch tests start on (now on ${now:-a network macOS will not name})"
    if join_wifi "$START_SSID" "${START_WIFI_PASSWORD:-}" > "$TMPD/join.txt"; then
        event "joined $START_SSID"
        "$CTL" wait connected --timeout 120 > /dev/null 2>&1
    else
        warn setup "could not join $START_SSID: $(head -1 "$TMPD/join.txt")"
        [ -n "${START_WIFI_PASSWORD:-}" ] || no_join_hint
    fi
    settle_network
}
# After a switch test: back to START_SSID, if it is set, and wait for the VPN.
back_to_start_network() {
    [ -n "${START_SSID:-}" ] && [ -n "${SWITCH_SSID:-}" ] || return 0
    step "Back to $START_SSID"
    if join_wifi "$START_SSID" "${START_WIFI_PASSWORD:-}" > "$TMPD/join.txt"; then
        event "joined $START_SSID again"
        "$CTL" wait connected --timeout 120 > /dev/null 2>&1 || echo "   The VPN was not connected within 120 s; the next test connects again"
    else
        warn setup "could not go back to $START_SSID: $(head -1 "$TMPD/join.txt")"
        [ -n "${START_WIFI_PASSWORD:-}" ] || no_join_hint
    fi
    settle_network
    "$CTL" wait connected --timeout 60 > /dev/null 2>&1
}

switch_network() {
    SWITCH_ASKED="$(date +%s)"
    if [ -n "${SWITCH_SSID:-}" ]; then
        if join_wifi "$SWITCH_SSID" "${SWITCH_WIFI_PASSWORD:-}" > "$TMPD/join.txt"; then
            SWITCH_DONE="$(date +%s)"
            event "joined $SWITCH_SSID"
            return
        fi
        echo "   Could not join $SWITCH_SSID by itself: $(head -1 "$TMPD/join.txt")"
        [ -n "${SWITCH_WIFI_PASSWORD:-}" ] || no_join_hint
    fi
    printf '\a'
    (say "Switch now" 2>/dev/null &)
    echo
    echo ">>> SWITCH NOW to the other network, then press Enter."
    read -r _
    SWITCH_DONE="$(date +%s)"
    event "switched to the other hotspot ($((SWITCH_DONE - SWITCH_ASKED)) s after being asked)"
}

test_switch() {
    step "Test switch: a ${BIG_MB} MB upload across a hotspot switch"
    connect_to "$VPS1" || { fail switch "could not connect to $VPS1"; return; }
    local big="$WORK/r21-big.bin"
    if [ ! -f "$big" ] || [ "$(stat -f %z "$big")" != $((BIG_MB * 1048576)) ]; then
        dd if=/dev/urandom of="$big" bs=1048576 count="$BIG_MB" 2>/dev/null
    fi
    local mine
    mine="$(shasum -a 256 "$big" | awk '{print $1}')"
    local ready_mark
    ready_mark="$(log_mark)"
    if [ -z "${SWITCH_SSID:-}" ]; then
        # One request only. Rounds 21b and 21c: a "get ready, then press Enter" request was taken
        # for the switch itself, and the network changed before the upload began.
        printf '\a'
        (say "Upload starting. Do not switch yet; wait for: switch now" 2>/dev/null &)
        echo
        echo ">>> The upload starts now. DO NOT switch yet."
        echo ">>> Open the Wi-Fi menu if you like, and wait until it says \"Switch now\"."
    fi
    local mark
    mark="$(log_mark)"
    if log_since "$ready_mark" | grep -q "\[Network\] Path changed"; then
        warn switch "the network changed before the upload began; the switch is not tested"
        return
    fi
    "$CTL" upload "$big" --to '~' --existing replace > "$TMPD/upload.txt" 2>&1 \
        || { fail switch "the upload did not start: $(cat "$TMPD/upload.txt")"; return; }
    event "upload started"
    local tenth=$((BIG_MB * 1048576 / 10)) bytes state f="$TMPD/switch.json"
    while :; do
        "$CTL" --json status > "$f" 2>/dev/null
        state="$(jget "$f" status.transfer.state)"
        bytes="$(jget "$f" status.transfer.bytesDone)"
        [ "$state" = running ] || break
        [ "${bytes:-0}" -ge "$tenth" ] && break
        sleep 1
    done
    if [ "$state" = finished ]; then
        warn switch "the upload finished before the switch; try a larger BIG_MB"
        return
    elif [ "$state" != running ]; then
        fail switch "the upload $state before the switch: $(jget "$f" status.transfer.detail)$(reach_note "$(date +%s)" "$(date +%s)")"
        return
    fi
    switch_network
    wait_for_transfer switch
    local waited=$? t_end
    t_end="$(date +%s)"
    event "upload ended"
    local last_running
    last_running="$(awk -F, 'NR > 1 && $6 == "running" { t = $1 } END { print t + 0 }' "$OUT/status.csv")"
    if [ "$waited" != 0 ]; then
        fail switch "the upload did not finish: $TRANSFER_RESULT"
    elif [ "$last_running" -lt "$SWITCH_DONE" ]; then
        warn switch "the upload ended $((SWITCH_DONE - last_running)) s before the switch was done, so the switch was not tested; try a larger BIG_MB"
    else
        pass switch "the upload finished, $((t_end - SWITCH_DONE)) s after the switch"
        # The longest time without progress, counted from when the switch was asked for.
        local stall
        stall="$(awk -F, -v a="$SWITCH_ASKED" -v b="$t_end" 'NR > 1 && $1 >= a && $1 <= b && $6 == "running" {
                if (last == "") { last = $1; prev = $8; next }
                if ($8 + 0 > prev + 0) { if ($1 - last > max) max = $1 - last; last = $1; prev = $8 } }
            END { if (last != "" && b - last > max) max = b - last; print max + 0 }' "$OUT/status.csv")"
        if [ "$stall" -le 20 ]; then pass switch "it stalled for at most $stall s around the switch (round 19: 29 s)"
        elif [ "$stall" -le 35 ]; then warn switch "it stalled for $stall s around the switch (target 10 to 15 s)"
        else fail switch "it stalled for $stall s around the switch"; fi
    fi
    local reach
    reach="$(awk -F, -v a="$SWITCH_DONE" 'NR > 1 && $1 >= a && $3 == "ok" { print $1 - a; exit }' "$OUT/reach.csv")"
    if [ -n "$reach" ]; then info switch "VPS 1's ssh port answered directly $reach s after the switch"
    else warn switch "VPS 1's ssh port never answered directly after the switch: the new network could not reach VPS 1"; fi
    log_mark > /dev/null
    info switch "\"no answer for 8 s\" logged: $(log_since "$mark" | grep -c "no answer for")x; transfer reconnects: $(log_since "$mark" | grep -c "connection lost after")"
    info switch "VPN not connected to $VPS1 for $(not_connected_rows "$SWITCH_ASKED" "$t_end" "$VPS1") s after the switch; no traffic got out for $(awk -F, -v a="$SWITCH_ASKED" -v b="$t_end" 'NR > 1 && $1 >= a && $1 <= b && $3 == "blocked" { n++ } END { print n + 0 }' "$OUT/egress.csv") s"

    # ssh to VPS 1 may fail while the new network settles.
    local theirs="" tries=0
    while [ -z "$theirs" ] && [ "$tries" -lt 9 ]; do
        theirs="$(vps1 "sha256sum r21-big.bin" 2>/dev/null | awk '{print $1}')"
        [ -n "$theirs" ] || sleep 10
        tries=$((tries + 1))
    done
    if [ -z "$theirs" ]; then fail switch "could not read the checksum on VPS 1 for 90 s"
    elif [ "$theirs" = "$mine" ]; then pass switch "checksums match"
    else fail switch "checksums differ (Mac $mine, VPS $theirs)"; fi
}

# --- Test: many small files --------------------------------------------------------------------

test_small() {
    step "Test small: $SMALL_FILES small files up to $VPS1 and back"
    connect_to "$VPS1" || { fail small "could not connect to $VPS1"; return; }
    local name="r21-small-$RUN_ID"
    local dir="$WORK/$name" back="$WORK/back-$RUN_ID" i
    mkdir -p "$dir" "$back"
    for i in $(seq 1 "$SMALL_FILES"); do echo "file $i" > "$dir/f$i.txt"; done
    local t0 t1 t2 up_ok=1 down_ok=1
    t0="$(date +%s)"
    "$CTL" upload "$dir" --to '~' --wait 900 > "$OUT/small-upload.txt" 2>&1 || up_ok=0
    t1="$(date +%s)"
    "$CTL" download "~/$name" --to "$back" --wait 900 > "$OUT/small-download.txt" 2>&1 || down_ok=0
    t2="$(date +%s)"
    local up=$((t1 - t0)) down=$((t2 - t1))
    if [ "$up_ok" = 0 ]; then fail small "upload: $(tail -1 "$OUT/small-upload.txt")$(reach_note "$t0" "$t1")"
    elif [ "$up" -lt 40 ]; then pass small "upload took $up s (round 19 rate: 67 s)"
    elif [ "$up" -lt 67 ]; then warn small "upload took $up s (round 19 rate: 67 s)"
    else fail small "upload took $up s (round 19 rate: 67 s)"; fi
    if [ "$down_ok" = 0 ]; then fail small "download: $(tail -1 "$OUT/small-download.txt")$(reach_note "$t1" "$t2")"
    else info small "download took $down s"; fi
    local here there
    here="$(ls "$back/$name" 2>/dev/null | wc -l | tr -d ' ')"
    there="$(vps1 "ls $name | wc -l" 2>/dev/null | tr -d ' ')"
    if [ "$here" = "$SMALL_FILES" ] && [ "$there" = "$SMALL_FILES" ]; then pass small "$SMALL_FILES files on both sides"
    else fail small "files: $here back on the Mac, ${there:-?} on VPS 1, of $SMALL_FILES"; fi
    vps1 "rm -rf $name" 2>/dev/null
    rm -rf "$dir" "$back"
}

# --- Test: soak --------------------------------------------------------------------------------

SOAK_MINUTES="${SOAK_MINUTES:-180}"
SOAK_SWITCH_MINUTES="${SOAK_SWITCH_MINUTES:-60}"
HEV_PATTERN='^/Library/PrivilegedHelperTools/com\.swiftsshvpn\.helper/hev-socks5-tunnel( |$)'

# Every 30 s: the app's CPU, memory and open files, hev's CPU and memory, the SSH workers.
resource_loop() {
    local app hev line
    while :; do
        line="$(date +%s),$(date +%T)"
        app="$(pgrep -x SwiftSshVPN | head -1)"
        if [ -n "$app" ]; then
            line="$line,$(ps -o pcpu=,rss= -p "$app" | awk '{printf "%s,%.1f", $1, $2 / 1024}'),$(lsof -p "$app" 2>/dev/null | wc -l | tr -d ' ')"
        else
            line="$line,,,"
        fi
        hev="$(pgrep -f "$HEV_PATTERN" | head -1)"
        if [ -n "$hev" ]; then
            line="$line,$(ps -o pcpu=,rss= -p "$hev" | awk '{printf "%s,%.1f", $1, $2 / 1024}')"
        else
            line="$line,,"
        fi
        echo "$line,$(pgrep -f 'ssh .*-D 127\.0\.0\.1:' | wc -l | tr -d ' ')" >> "$OUT/resources.csv"
        sleep 30
    done
}

# Every 15 s: github.com over HTTPS, as a browser would load it (DNS, TCP, TLS, a page); then
# the same small request to 1.1.1.1 through the VPN and straight out of the Wi-Fi interface,
# so that a slow network can be told from a slow tunnel (round 22: pages took 4 s on a hotspot).
web_loop() {
    local result vpn direct uplink
    while :; do
        result="$(curl -s -o /dev/null -m 20 -w '%{http_code},%{time_total}' https://github.com/ 2>/dev/null)"
        vpn="$(curl -s -o /dev/null -m 10 -w '%{time_total}' "$TRACE_URL" 2>/dev/null)"
        uplink="$(route_if "$VPS1_ADDR")"
        direct=""
        [ -n "$uplink" ] && direct="$(curl -s -o /dev/null -m 10 --interface "$uplink" -w '%{time_total}' "$TRACE_URL" 2>/dev/null)"
        echo "$(date +%s),$(date +%T),${result:-000,},${vpn:-},${direct:-}" >> "$OUT/web.csv"
        sleep 15
    done
}

# Log lines from app.log whose clock time falls between two epoch times, give or take.
clock_of() { date -r "$1" +%T 2>/dev/null || date -d "@$1" +%T; }

log_between() {
    awk -v a="$(clock_of "$1")" -v b="$(clock_of "$2")" '
        function s(t) { split(t, p, ":"); return p[1] * 3600 + p[2] * 60 + p[3] }
        BEGIN { sa = s(a); span = (s(b) - sa + 86400) % 86400 }
        match($0, /^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\]/) {
            if ((s(substr($0, 2, 8)) - sa + 86400) % 86400 <= span) print }' "$OUT/app.log"
}

# The scheduled VPS changes, "start end" per line, in soak-switches.txt.
in_scheduled() {
    awk -v a="$1" -v b="$2" '$1 <= b + 15 && $2 >= a - 5 { hit = 1 } END { exit !hit }' "$OUT/soak-switches.txt"
}

test_soak() {
    step "Test soak: $SOAK_MINUTES minutes, a VPS change every $SOAK_SWITCH_MINUTES minutes (0: none)"
    connect_to "$VPS1" || { fail soak "could not connect to $VPS1"; return; }
    echo "time,clock,app_cpu,app_rss_mb,app_files,hev_cpu,hev_rss_mb,ssh_workers" > "$OUT/resources.csv"
    echo "time,clock,code,seconds,vpn_trace_s,direct_trace_s" > "$OUT/web.csv"
    : > "$OUT/soak-switches.txt"
    resource_loop & local resources=$!
    web_loop & local web=$!
    BG_PIDS="$BG_PIDS $resources $web"
    echo ">>> Leave the Mac on this network, plugged in, with the lid open. Light use is fine."
    echo ">>> Ctrl-C ends the soak early; the report is still written for the part that ran."
    SOAK_STOP=0
    trap 'SOAK_STOP=1' INT

    local t0 now end next_switch next_beat target=$VPS2 started
    t0="$(date +%s)"
    end=$((t0 + SOAK_MINUTES * 60))
    next_beat=$((t0 + 300))
    next_switch=$((t0 + SOAK_SWITCH_MINUTES * 60))
    [ "$SOAK_SWITCH_MINUTES" -gt 0 ] || next_switch=$((end + 1))
    local mark
    mark="$(log_mark)"
    while [ "$SOAK_STOP" = 0 ]; do
        now="$(date +%s)"
        [ "$now" -ge "$end" ] && break
        if [ "$now" -ge "$next_switch" ]; then
            started="$now"
            connect_to "$target" || warn soak "the scheduled change to $target failed"
            echo "$started $(date +%s)" >> "$OUT/soak-switches.txt"
            if [ "$target" = "$VPS2" ]; then target=$VPS1; else target=$VPS2; fi
            next_switch=$((next_switch + SOAK_SWITCH_MINUTES * 60))
        fi
        if [ "$now" -ge "$next_beat" ]; then
            echo "   $(date +%T) $(((now - t0) / 60)) of $SOAK_MINUTES min: $("$CTL" status 2>/dev/null | awk -F': ' '/^state:/{s=$2} /^profile:/{p=$2} END{print s, p}'), no traffic for $(awk -F, -v a="$t0" 'NR > 1 && $1 >= a && $3 == "blocked" { n++ } END { print n + 0 }' "$OUT/egress.csv") s so far"
            next_beat=$((next_beat + 300))
        fi
        sleep 5
    done
    trap 'echo; echo "Stopped."; exit 130' INT
    [ "$SOAK_STOP" = 0 ] || info soak "ended early by Ctrl-C after $((($(date +%s) - t0) / 60)) minutes"
    kill "$resources" "$web" 2>/dev/null
    local t1
    t1="$(date +%s)"
    log_mark > /dev/null
    soak_report "$t0" "$t1" "$mark"
}

soak_report() {
    local t0=$1 t1=$2 mark=$3
    step "Soak report"
    local outages="$OUT/soak-outages.txt"
    : > "$outages"

    # Gaps in traffic: from the first failed second to the next good one.
    awk -F, -v a="$t0" -v b="$t1" 'NR > 1 && $1 >= a && $1 <= b {
            if ($3 == "blocked") { if (start == "") start = $1 }
            else if (start != "") { print start, $1; start = "" } }
        END { if (start != "") print start, b }' "$OUT/egress.csv" > "$TMPD/gaps.txt"
    local start stop len n_sched=0 n_short=0 n_long=0 longest=0 unexplained=0 worst=""
    while read -r start stop; do
        len=$((stop - start))
        # The check times out after 2 s and runs about every 2 s, so on a slow network two late
        # answers in a row already make 5 s (round 22: 39 such, with nothing wrong in the app).
        [ "$len" -ge 10 ] || { n_short=$((n_short + 1)); continue; }
        if in_scheduled "$start" "$stop"; then
            n_sched=$((n_sched + 1))
            echo "== $(clock_of "$start") $len s, during a scheduled VPS change" >> "$outages"
            continue
        fi
        n_long=$((n_long + 1))
        [ "$len" -gt "$longest" ] && { longest=$len; worst="$(clock_of "$start")"; }
        {
            echo "== $(clock_of "$start") $len s without traffic"
            log_between $((start - 20)) $((stop + 5)) | grep -E '\[(ssh|VPN|helper|Network|Files)\]|Reconnect|Disconnect|Starting|error' | grep -v 'CONNECT' | head -25
            echo
        } >> "$outages"
        log_between $((start - 20)) $((stop + 5)) | grep -qE 'Path changed|path changed|network changed|gateway changed|Woke from sleep|Auto-failing|escalating|Reconnect' || unexplained=$((unexplained + 1))
    done < "$TMPD/gaps.txt"
    local total blocked
    total="$(awk -F, -v a="$t0" -v b="$t1" 'NR > 1 && $1 >= a && $1 <= b { n++ } END { print n + 0 }' "$OUT/egress.csv")"
    blocked="$(awk -F, -v a="$t0" -v b="$t1" 'NR > 1 && $1 >= a && $1 <= b && $3 == "blocked" { n++ } END { print n + 0 }' "$OUT/egress.csv")"
    info soak "$total traffic checks, $blocked failed; $n_short gap(s) under 10 s, $n_sched during scheduled VPS changes, $n_long other gap(s) of 10 s or more (longest $longest s${worst:+ at $worst})"
    if [ "$n_long" = 0 ]; then pass soak "no unscheduled gap in traffic of 10 s or more"
    elif [ "$longest" -le 30 ]; then pass soak "$n_long unscheduled gap(s), none over 30 s; details in soak-outages.txt"
    elif [ "$longest" -le 120 ]; then warn soak "$n_long unscheduled gap(s), the longest $longest s at $worst; details in soak-outages.txt"
    else fail soak "a gap of $longest s at $worst; details in soak-outages.txt"; fi
    [ "$unexplained" = 0 ] || warn soak "$unexplained gap(s) with no network change, reconnect or failover in the log around them"

    # Traffic outside the VPN. A scheduled change disconnects for a moment, and without the
    # kill switch traffic then takes the Mac's own route: a known gap, reported apart.
    local leaks lstart lrest ts outside=0 during=0
    leaks="$(leaks_between "$t0" "$t1")"
    if [ -n "$leaks" ]; then
        while read -r lstart lrest; do
            ts="$(awk -F, -v c="$lstart" -v a="$t0" 'NR > 1 && $2 == c && $1 >= a { print $1; exit }' "$OUT/egress.csv")"
            if [ -n "$ts" ] && in_scheduled "$ts" "$ts"; then during=$((during + 1)); else outside=$((outside + 1)); fi
        done <<< "$leaks"
    fi
    [ "$during" = 0 ] || warn soak "traffic took the Mac's own route for $during s during scheduled VPS changes (a change by hand keeps the tunnel up since Sprint 18)"
    if [ "$outside" = 0 ]; then pass soak "no traffic left outside the VPN otherwise"
    else fail soak "traffic left outside the VPN for $outside s outside the scheduled changes: $(echo "$leaks" | head -3 | tr '\n' ';')"; fi

    # What the app did.
    local slice="$TMPD/soak-log.txt"
    log_since "$mark" > "$slice"
    info soak "app log: $(grep -c 'escalating to full reconnect' "$slice") full reconnect(s), $(grep -c 'Auto-failing over' "$slice") failover(s), $(grep -c 'network path changed\|physical gateway changed' "$slice") worker refresh(es) after a network change, $(grep -c 'fresh workers failed' "$slice") failed refresh(es), $(grep -c 'slow network' "$slice") slow-network keep(s)"
    local helper_trouble
    helper_trouble="$(grep -E '\[helper\].*(fail|timed out|not respond|unresponsive|error)' "$slice" | grep -vc 'route batch')"
    [ "$helper_trouble" = 0 ] || warn soak "$helper_trouble helper line(s) with a failure; see app.log"

    # Resources: growth from the first ten minutes to the last ten.
    awk -F, -v a="$t0" -v b="$t1" 'NR > 1 && $1 >= a && $1 <= b && $4 != "" {
            if ($1 <= a + 600) { r0 += $4; f0 += $5; n0++ }
            if ($1 >= b - 600) { r1 += $4; f1 += $5; n1++ }
            if ($4 + 0 > rmax) rmax = $4 + 0
            if ($5 + 0 > fmax) fmax = $5 + 0
            if ($7 + 0 > hmax) hmax = $7 + 0
            if ($8 + 0 > wmax) wmax = $8 + 0
            cpu += $3; n++ }
        END { if (n0 == 0 || n1 == 0) { print "none"; exit }
              printf "%.0f %.0f %.0f %.0f %.0f %.0f %.0f %d %.1f\n", r0 / n0, r1 / n1, rmax, f0 / n0, f1 / n1, fmax, hmax, wmax, cpu / n }' \
        "$OUT/resources.csv" > "$TMPD/res.txt"
    local r0 r1 rmax f0 f1 fmax hmax wmax cpu
    read -r r0 r1 rmax f0 f1 fmax hmax wmax cpu < "$TMPD/res.txt"
    if [ "$r0" = none ]; then
        warn soak "no resource samples"
    else
        info soak "app memory $r0 -> $r1 MB (max $rmax), open files $f0 -> $f1 (max $fmax), average CPU $cpu%; hev up to $hmax MB; up to $wmax SSH worker(s)"
        if [ $((r1 - r0)) -gt 150 ] || [ $((f1 - f0)) -gt 300 ]; then warn soak "memory or open files kept growing (memory +$((r1 - r0)) MB, files +$((f1 - f0)))"
        else pass soak "no steady growth in memory or open files"; fi
        [ "$wmax" -le 8 ] || warn soak "up to $wmax SSH worker processes at once; old workers may not be retired"
    fi

    local speeds
    speeds="$(awk -F, 'NR > 1 && $5 != "" && $6 != "" { v[++n] = $5; d[n] = $6 }
        function med(a, n,   i, j, t) { for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t } return a[int((n + 1) / 2)] }
        END { if (n) printf "%.2f %.2f %d", med(v, n), med(d, n), n }' "$OUT/web.csv")"
    if [ -n "$speeds" ]; then
        set -- $speeds
        info soak "a small HTTPS request took $1 s through the VPN and $2 s straight out of the Wi-Fi (medians of $3)"
    fi

    local ok all
    ok="$(awk -F, 'NR > 1 && $3 ~ /^[23]/ { n++ } END { print n + 0 }' "$OUT/web.csv")"
    all="$(awk -F, 'NR > 1 { n++ } END { print n + 0 }' "$OUT/web.csv")"
    if [ $((ok * 100)) -ge $((all * 98)) ]; then pass soak "github.com loaded $ok of $all times"
    else warn soak "github.com loaded only $ok of $all times"; fi

    local state
    state="$("$CTL" status 2>/dev/null | awk -F': ' '/^state:/{print $2}')"
    if [ "$state" = connected ]; then pass soak "still connected at the end"
    else fail soak "the VPN is $state at the end"; fi
}

# --- Test: speed -------------------------------------------------------------------------------

# The test file is served on a1-ubuntu's own loopback (sshvpn-ci-speed.service, the GitHub runner
# tests use it too), so only the tunnel reaches it: a download goes through the app's SOCKS port.
SPEED_URL="${SPEED_URL:-http://127.0.0.1:8099/100MB.bin}"
SPEED_BYTES=104857600

# VPS 1's local SOCKS port, from the app's saved profiles.
vps1_socks_port() {
    local f="$HOME/Library/Application Support/SwiftSshVPN/profiles.json" i=0 name
    while name="$(jget "$f" "$i.name")"; do
        if [ "$name" = "$VPS1" ]; then jget "$f" "$i.socksPort"; return; fi
        i=$((i + 1))
    done
    echo 1088
}
speed_time() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }

test_speed() {
    step "Test speed: downloads through the tunnel from $VPS1"
    connect_to "$VPS1" || { fail speed "could not connect to $VPS1"; return; }
    local socks probe i s t0 t1 one_best=0 four_best=0
    socks="127.0.0.1:$(vps1_socks_port)"
    echo "kind,round,bytes_per_s" > "$OUT/speed.csv"
    probe="$(curl -s -o /dev/null --socks5-hostname "$socks" -m 30 -r 0-1023 -w '%{http_code}' "$SPEED_URL")"
    case "$probe" in
        200|206) ;;
        *) fail speed "the test file did not answer through $socks (HTTP ${probe:-nothing}); it is only on a1-ubuntu"; return ;;
    esac
    for i in 1 2; do
        s="$(curl -s -o /dev/null --socks5-hostname "$socks" -m 150 -w '%{speed_download}' "$SPEED_URL" 2>/dev/null)"
        s="${s%.*}"; s="${s:-0}"
        echo "one,$i,$s" >> "$OUT/speed.csv"
        [ "$s" -gt "$one_best" ] && one_best=$s
        info speed "one download: $(awk -v b="$s" 'BEGIN { printf "%.1f", b / 1048576 }') MB/s"
    done
    t0="$(speed_time)"
    local pids=""
    for i in 1 2 3 4; do
        curl -s -o /dev/null --socks5-hostname "$socks" -m 240 -w '%{size_download}\n' "$SPEED_URL" >> "$TMPD/speed-four.txt" 2>/dev/null &
        pids="$pids $!"
    done
    # Only these four: a bare `wait` also waits for the recorders, which never end (round 26).
    # shellcheck disable=SC2086
    wait $pids
    t1="$(speed_time)"
    four_best="$(awk -v a="$t0" -v z="$t1" '{ b += $1 } END { printf "%.0f", b / (z - a) }' "$TMPD/speed-four.txt")"
    echo "four,1,$four_best" >> "$OUT/speed.csv"
    info speed "four at once: $(awk -v b="$four_best" 'BEGIN { printf "%.1f", b / 1048576 }') MB/s in total"
    t0="$(speed_time)"
    if "$CTL" download /srv/sshvpn-ci-speed/100MB.bin --to "$WORK" --profile "$VPS1" --existing replace --wait 600 > /dev/null; then
        t1="$(speed_time)"
        local sftp used
        sftp="$(awk -v b="$SPEED_BYTES" -v a="$t0" -v z="$t1" 'BEGIN { printf "%.0f", b / (z - a) }')"
        echo "sftp,1,$sftp" >> "$OUT/speed.csv"
        used="$("$CTL" log 400 | sed -n 's/.*\[Files\] copying over \([0-9]*\) connections.*/\1/p' | tail -1)"
        info speed "SFTP download of 100 MB in the Files window: $(awk -v b="$sftp" 'BEGIN { printf "%.1f", b / 1048576 }') MB/s over ${used:-1} connections"
    else
        warn speed "the SFTP download did not finish"
    fi
    rm -f "$WORK/100MB.bin"
    # Round 26: 7.2 vs 11.6 MB/s was reported as "not much faster", yet one download was 40%
    # below what the line carried. Report the ratio and what a larger window could gain.
    local ratio
    ratio="$(awk -v a="$four_best" -v b="$one_best" 'BEGIN { if (b > 0) printf "%.1f", a / b; else print 0 }')"
    if [ "$one_best" -gt 0 ] && [ $((four_best * 10)) -ge $((one_best * 13)) ]; then
        info speed "four at once are ${ratio}x one download: the 2 MB window holds single downloads back on this network; a larger window could bring one download up to about $(awk -v b="$four_best" 'BEGIN { printf "%.1f", b / 1048576 }') MB/s"
    else
        info speed "four at once are only ${ratio}x one download: this network, not the window, is the limit"
    fi
    pass speed "measured (see speed.csv)"
}

# --- Run ---------------------------------------------------------------------------------------

for t in $TESTS; do
    case "$t" in
        lossy) test_lossy ;;
        failover) test_failover ;;
        switch) to_start_network; test_switch; back_to_start_network ;;
        small) test_small ;;
        soak) test_soak ;;
        netfail) to_start_network; test_netfail; back_to_start_network ;;
        vpsswitch) test_vpsswitch ;;
        sleep) test_sleep ;;
        speed) test_speed ;;
    esac
done

step "Support bundle and logs"
"$CTL" wait connected --timeout 120 > /dev/null 2>&1
"$CTL" bundle "$OUT/support-bundle.json" || warn finish "no support bundle"
"$CTL" status > "$OUT/status-at-end.txt"
for f in "$ROOT/logs/disconnects.log" "$HOME/Library/Logs/SwiftSshVPN/disconnects.log"; do
    if [ -f "$f" ]; then cp "$f" "$OUT/disconnects.log"; break; fi
done
vps1 "rm -f r21-big.bin" 2>/dev/null

case " $TESTS " in
    *" cli-off "*)
        step "Test cli-off"
        printf '\a'
        echo ">>> In the app: Preferences > turn OFF Allow command-line control. Then press Enter (or type s and Enter to skip)."
        read -r answer
        if [ "$answer" != s ]; then
            # The recorders now get refusals; stop them first.
            # shellcheck disable=SC2086
            kill $BG_PIDS 2>/dev/null
            BG_PIDS=""
            "$CTL" status > /dev/null 2>&1
            code=$?
            if [ "$code" = 3 ]; then pass cli-off "refused while off (exit 3)"; else fail cli-off "exit $code while off; expected 3"; fi
            echo "   Turn it back on for the next run."
        fi
        ;;
esac

echo
echo "Result: $PASS passed, $FAIL failed, $WARN warnings" | tee -a "$OUT/summary.txt"

if [ -n "$UPLOAD_TO" ]; then
    step "Uploading the results to $UPLOAD_TO:$UPLOAD_DIR"
    case " $TESTS " in
        *" cli-off "*)
            printf '\a'
            echo ">>> Turn Allow command-line control back ON, then press Enter to upload (or type s and Enter to skip)."
            read -r answer
            [ "$answer" = s ] && UPLOAD_TO=""
            ;;
    esac
fi
if [ -n "$UPLOAD_TO" ]; then
    # The recorders stop first, so the folder does not change while it is copied.
    # shellcheck disable=SC2086
    [ -n "$BG_PIDS" ] && kill $BG_PIDS 2>/dev/null
    BG_PIDS=""
    sleep 1
    # Three tries: a network change just before can stop the first one at once.
    for try in 1 2 3; do
        if "$CTL" upload "$OUT" --to "$UPLOAD_DIR" --profile "$UPLOAD_TO" --existing replace --wait 900 > "$TMPD/results-upload.txt" 2>&1; then
            echo "Uploaded: $UPLOAD_TO:$UPLOAD_DIR/$(basename "$OUT")"
            exit 0
        fi
        [ "$try" = 3 ] && break
        echo "   try $try did not finish: $(grep '^Gave up\|^Still not' "$TMPD/results-upload.txt" | tail -1); trying again in 10 s"
        sleep 10
        settle_network
    done
    echo "The upload did not finish:"
    grep -v '^Started; follow it' "$TMPD/results-upload.txt" | tail -8 | sed 's/^/   /'
    cp "$TMPD/results-upload.txt" "$OUT/results-upload.txt" 2>/dev/null
fi
echo "Upload this folder: $OUT"
