#!/bin/bash
# End-to-end tests on a GitHub macOS runner, driven through swiftsshvpnctl. Run after
# Scripts/ci/setup.sh. Writes everything to $OUT and exits non-zero if any check fails.
#
#   Scripts/ci/e2e.sh [test...]        default: connect switch sshonly files jump profiles off
#
#   connect   Full VPN to ci-a1; traffic leaves from a1's address over a utun interface
#   switch    change to ci-e2 by hand; the tunnel is kept and nothing leaves outside the VPN
#   sshonly   connecting the SSH-only profile is refused and the VPN stays where it was
#   files     20 MB to ci-a1 and back over SFTP, byte for byte; large enough to be copied over
#             several connections at once
#   bigfile   a 512 MB file to ci-a1 and back, with one of its SFTP connections killed part way
#             each way: it must use several connections, arrive byte for byte, and resume
#             rather than start over
#   lossy     10% loss and 100 ms delay on the line to a1 for 3 minutes: the VPN must stay on a1
#   failover  the runner drops everything to a1:22; the app must move to ci-e2 within 75 s
#             without traffic leaving outside the VPN, then go back to ci-a1 once unblocked
#   speed     one download vs four at once through the tunnel, and a 100 MB SFTP download and
#             upload through the Files code, plain and with 150 ms added (information only)
#   jump      ci-jump: Full VPN with the system kill switch to a1's own sshd (127.0.0.1:22)
#             through a1 as the jump host. Traffic leaves from a1; the jump host stays routed
#             outside the tunnel; the hop runs with the app's options; killed workers come back
#             through pf; SFTP goes through the jump host too
#   profiles  export a profile with swiftsshvpnctl and import it again beside the original
#   off       disconnect; traffic leaves from the runner's own address, no utun default route
#
# Faults are made on the runner (pf and dummynet), never on the VPSes.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${APP:-$ROOT/build/SwiftSshVPN.app}"
CTL="$APP/Contents/Resources/swiftsshvpnctl"
OUT="${OUT:-${RUNNER_TEMP:-/tmp}/swiftsshvpn-e2e}"
TESTS="${*:-connect switch sshonly files jump profiles off}"
A1_HOST=168.138.193.187
E2_HOST=138.2.31.190
SOCKS=127.0.0.1:1088                       # the profiles' SOCKS port; the tunnel's way in
SPEED_URL=http://127.0.0.1:8099/100MB.bin  # served on a1's own loopback (sshvpn-ci-speed.service)
SPEED_BYTES=104857600
PF_ANCHOR=swiftsshvpn-ci                   # a top-level anchor of our own; see faults_on
LOSSY_SECONDS="${LOSSY_SECONDS:-180}"
BIG_MB="${BIG_MB:-512}"
mkdir -p "$OUT"
: > "$OUT/results.txt"
: > "$OUT/events.txt"

FAILS=0
pass() { echo "PASS  [$1] $2" | tee -a "$OUT/results.txt"; }
# On GitHub, failures and warnings are also annotations: shown on the run's page and readable
# through the public API (check-runs/<job>/annotations) without signing in, unlike the logs and
# the results artifact. Used by the weekly check of the scheduled run.
annotate() { [ -n "${GITHUB_ACTIONS:-}" ] && echo "::$1 title=$2::$(printf '%s' "$3" | sed 's/%/%25/g')" || true; }
fail() { echo "FAIL  [$1] $2" | tee -a "$OUT/results.txt"; FAILS=$((FAILS + 1)); annotate error "$1" "$2"; }
warn() { echo "WARN  [$1] $2" | tee -a "$OUT/results.txt"; annotate warning "$1" "$2"; }
info() { echo "INFO  [$1] $2" | tee -a "$OUT/results.txt"; }
step() { echo; echo "== $(date +%T) $*"; }
event() { echo "$(date +%T) $*" | tee -a "$OUT/events.txt"; }

egress_ip() { curl -s -m 4 https://1.1.1.1/cdn-cgi/trace | sed -n 's/^ip=//p'; }
default_if() { route -n get 1.1.1.1 2>/dev/null | awk '/interface:/{print $2; exit}'; }
ctl() { "$CTL" "$@"; }
now() { date +%s; }
clock() { python3 -c 'import time; print(time.time())'; }
mbps() { awk -v b="$1" -v s="$2" 'BEGIN { if (s > 0) printf "%.1f", b / s / 1048576; else print "?" }'; }

# --- Recorders ---------------------------------------------------------------------------------

# Where traffic leaves, about once a second: epoch,clock,ip (or "blocked"),interface.
egress_loop() {
    echo "time,clock,ip,interface" > "$OUT/egress.csv"
    while :; do
        local ip
        ip="$(egress_ip)"
        echo "$(now),$(date +%T),${ip:-blocked},$(default_if)" >> "$OUT/egress.csv"
        sleep 1
    done
}
# The app keeps its last 300 log lines; poll it so nothing is lost on long tests.
log_loop() {
    while :; do ctl log 300 2>/dev/null; sleep 3; done | awk '!seen[$0]++ { print; fflush() }' >> "$OUT/app.log"
}
# Rows of egress.csv between two epochs that left from anywhere but the two VPSes. GitHub's
# runners share a pool of outgoing addresses and can change within a run (2027-01-01:
# .254 at the start, .255 at the end), so any address other than a VPS counts as outside.
leaks_between() {
    awk -F, -v a="$1" -v b="$2" -v v1="$A1_HOST" -v v2="$E2_HOST" \
        'NR > 1 && $1 >= a && $1 <= b && $3 != "blocked" && $3 != v1 && $3 != v2' "$OUT/egress.csv"
}
# True when traffic leaves outside the VPN: an address, and not one of the VPSes.
outside_vpn() { [ -n "$1" ] && [ "$1" != "$A1_HOST" ] && [ "$1" != "$E2_HOST" ]; }
# App log lines from clock $1 (HH:MM:SS) on.
log_from() { awk -v t="[$1]" 'substr($0, 1, 10) >= t' "$OUT/app.log"; }

PF_TOKEN=""
faults_off() {
    sudo pfctl -a "$PF_ANCHOR" -F all > /dev/null 2>&1 || true
    sudo dnctl -q flush > /dev/null 2>&1 || true
    if [ -n "$PF_TOKEN" ]; then sudo pfctl -X "$PF_TOKEN" > /dev/null 2>&1 || true; PF_TOKEN=""; fi
}
# Loads $1 as the test anchor's rules and makes sure pf is on and evaluates that anchor.
# Round 1 on the runner: rules under com.apple/ were filtered but never sent to dummynet,
# because the runner's main ruleset has no dummynet-anchor. So load macOS's default main
# ruleset plus our own anchor, in both the dummynet and the filter section (runner only).
PF_MAIN_LOADED=0
faults_on() {
    if [ "$PF_MAIN_LOADED" = 0 ]; then
        printf '%s\n' \
            'scrub-anchor "com.apple/*"' 'nat-anchor "com.apple/*"' 'rdr-anchor "com.apple/*"' \
            'dummynet-anchor "com.apple/*"' "dummynet-anchor \"$PF_ANCHOR\"" \
            'anchor "com.apple/*"' "anchor \"$PF_ANCHOR\"" \
            'load anchor "com.apple" from "/etc/pf.anchors/com.apple"' | sudo pfctl -q -f - \
            || fail setup "could not load the pf main ruleset"
        PF_MAIN_LOADED=1
    fi
    echo "$1" | sudo pfctl -q -a "$PF_ANCHOR" -f - || fail setup "pf refused: $1"
    [ -n "$PF_TOKEN" ] || PF_TOKEN="$(sudo pfctl -E 2>&1 | sed -n 's/^Token : //p')"
    { echo "== $(date +%T) $1"; sudo pfctl -sr 2>&1; sudo pfctl -s dummynet 2>&1
      sudo pfctl -a "$PF_ANCHOR" -sr 2>&1; sudo pfctl -a "$PF_ANCHOR" -s dummynet 2>&1; sudo dnctl list 2>&1; } >> "$OUT/pf.txt"
}

collect() {
    step "Collecting logs"
    faults_off
    [ -n "${LOGGER:-}" ] && { sleep 4; kill "$LOGGER" 2>/dev/null; }
    [ -n "${EGRESS:-}" ] && kill "$EGRESS" 2>/dev/null
    ctl status > "$OUT/status-at-end.txt" 2>&1 || true
    ctl bundle "$OUT/support-bundle-$(date +%H%M%S).json" > "$OUT/bundle-result.txt" 2>&1 || true
    sudo cp /var/log/swiftsshvpn-helper.log "$OUT/helper.log" 2>/dev/null && sudo chown "$(id -u)" "$OUT/helper.log" || true
    netstat -rn -f inet > "$OUT/routes-at-end.txt" 2>&1 || true
    echo
    echo "== Results"
    cat "$OUT/results.txt"
}
trap collect EXIT
trap 'exit 130' INT TERM

on_profile() { # name -> 0 if connected to it
    ctl --json status 2>/dev/null | python3 -c 'import json,sys
s=json.load(sys.stdin); st=s.get("status", s)
sys.exit(0 if st.get("state")=="connected" and st.get("profile")==sys.argv[1] else 1)' "$1"
}
connect_to() { # name -> connects (or stays) and checks the egress address
    local name="$1" host="$2"
    ctl connect "$name" --wait 120 > /dev/null || return 1
    local ip
    for _ in 1 2 3 4 5; do ip="$(egress_ip)"; [ "$ip" = "$host" ] && return 0; sleep 1; done
    return 1
}

# --- Setup -------------------------------------------------------------------------------------

step "Baseline"
RUNNER_IP="$(egress_ip)"
RUNNER_IF="$(default_if)"
info setup "runner leaves from ${RUNNER_IP:-?} on ${RUNNER_IF:-?}; tests: $TESTS"
[ -n "$RUNNER_IP" ] || { fail setup "no internet before the VPN"; exit 1; }

step "Starting the app"
open "$APP"
for _ in $(seq 1 60); do ctl status > /dev/null 2>&1 && break; sleep 1; done
if ctl status > "$OUT/status-at-start.txt" 2>&1; then
    pass setup "app running, command-line control answering ($(awk '/^build:/{print "build " $2}' "$OUT/status-at-start.txt"))"
else
    fail setup "swiftsshvpnctl could not reach the app"
    exit 1
fi
: > "$OUT/app.log"
log_loop & LOGGER=$!
egress_loop & EGRESS=$!

# --- Tests -------------------------------------------------------------------------------------

test_connect() {
    step "connect: ci-a1"
    local start took ip ifc code
    start=$(now)
    if ctl connect ci-a1 --wait 120; then
        took=$(( $(now) - start ))
        ip="$(egress_ip)"; ifc="$(default_if)"
        if [ "$ip" = "$A1_HOST" ] && [[ "$ifc" == utun* ]]; then
            pass connect "connected in ${took} s; traffic leaves from $ip on $ifc"
        else
            fail connect "connected, but traffic leaves from ${ip:-nothing} on ${ifc:-?}"
        fi
        code="$(curl -s -o /dev/null -m 15 -w '%{http_code}' https://github.com)"
        [ "$code" = "200" ] && pass connect "github.com loads through the VPN" || fail connect "github.com answered ${code:-nothing}"
    else
        fail connect "did not connect within 120 s"
    fi
}

test_switch() {
    step "switch: ci-a1 -> ci-e2"
    connect_to ci-a1 "$A1_HOST" || { fail switch "could not start from ci-a1"; return; }
    local t0 t1 mark leaks
    mark="$(date +%T)"; t0=$(now)
    event "switch to ci-e2"
    if ctl connect ci-e2 --wait 120 > /dev/null; then
        t1=$(now)
        sleep 3
        [ "$(egress_ip)" = "$E2_HOST" ] && pass switch "on ci-e2 after $((t1 - t0)) s" || fail switch "after the switch traffic does not leave from ci-e2"
        leaks="$(leaks_between "$t0" $((t1 + 3)))"
        [ -z "$leaks" ] && pass switch "nothing left outside the VPN" || fail switch "traffic left outside the VPN: $(echo "$leaks" | head -3 | tr '\n' ';')"
        sleep 4
        log_from "$mark" | grep -q "Switching to ci-e2; keeping" && pass switch "the tunnel was kept up" \
            || fail switch "the log does not show the tunnel being kept"
    else
        fail switch "did not reach ci-e2 within 120 s"
    fi
}

test_sshonly() {
    step "sshonly: ci-sshonly is refused"
    local before
    before="$(egress_ip)"
    if ctl connect ci-sshonly > "$OUT/sshonly.txt" 2>&1; then
        fail sshonly "connect was accepted"
    else
        grep -q "SSH and files only" "$OUT/sshonly.txt" && pass sshonly "refused: $(head -1 "$OUT/sshonly.txt")" \
            || fail sshonly "refused, but not for being SSH-only: $(head -1 "$OUT/sshonly.txt")"
    fi
    [ "$(egress_ip)" = "$before" ] && pass sshonly "the VPN stayed where it was ($before)" || fail sshonly "traffic moved"
}

test_files() {
    step "files: 20 MB to ci-a1 and back"
    local work="$OUT/files" name
    mkdir -p "$work/back"
    # One name, replaced each run, so runs do not pile files up in the CI user's home on a1.
    name="e2e-files.bin"
    head -c 20971520 /dev/urandom > "$work/$name"
    if ctl upload "$work/$name" --to '~' --profile ci-a1 --existing replace --wait 300 > /dev/null \
       && ctl download "~/$name" --to "$work/back" --profile ci-a1 --existing replace --wait 300 > /dev/null; then
        cmp -s "$work/$name" "$work/back/$name" && pass files "20 MB up and back, identical" || fail files "the file came back different"
    else
        fail files "the transfer did not finish"
    fi
    rm -f "$work/$name" "$work/back/$name"
}

# One field of the transfer in the app's status, or nothing when there is no transfer.
transfer_field() {
    ctl --json status 2>/dev/null | python3 -c '
import json, sys
def find(o):
    if isinstance(o, dict):
        if isinstance(o.get("transfer"), dict): return o["transfer"]
        for v in o.values():
            t = find(v)
            if t is not None: return t
    return None
try: t = find(json.load(sys.stdin)) or {}
except Exception: t = {}
v = t.get(sys.argv[1], "")
print("" if v is None else v)' "$1"
}
# The app's ssh processes that carry SFTP to a1, newest last.
sftp_pids() {
    ps -axo pid=,command= | awk -v h="$A1_HOST" '$NF == "sftp" && / -s / && index($0, h) { print $1 }'
}
# Starts a copy, kills its newest SFTP connection once 30% has arrived, and checks the result.
big_copy() { # label file-on-arrival ctl-arguments...
    local label="$1" arrived="$2"; shift 2
    local bytes=$((BIG_MB * 1048576)) mark state got pids moved again used deadline cut=""
    mark="$(date +%T)"
    if ! ctl "$@" --existing replace > "$OUT/bigfile-$label.txt" 2>&1; then
        fail bigfile "$label did not start: $(head -1 "$OUT/bigfile-$label.txt")"; return
    fi
    deadline=$(( $(now) + 300 ))
    while [ "$(now)" -lt "$deadline" ]; do
        state="$(transfer_field state)"; got="$(transfer_field bytesDone)"
        if [ "$state" = running ] && [ "${got:-0}" -ge $((bytes * 3 / 10)) ]; then
            pids="$(sftp_pids)"
            if [ "$(echo "$pids" | grep -c .)" -ge 2 ]; then
                cut="$(echo "$pids" | tail -1)"
                kill "$cut" 2> /dev/null && event "bigfile $label: killed SFTP connection $cut at $((got / 1048576)) MB"
                break
            fi
        fi
        [ "$state" = finished ] || [ "$state" = interrupted ] || [ "$state" = stopped ] && break
        sleep 0.5
    done
    [ -n "$cut" ] || warn bigfile "$label: no connection was cut (state ${state:-none}, $(( ${got:-0} / 1048576 )) MB, SFTP connections: $(sftp_pids | grep -c .))"
    if ! ctl wait transfer --timeout 900 > "$OUT/bigfile-$label-wait.txt" 2>&1; then
        fail bigfile "$label did not finish: $(head -1 "$OUT/bigfile-$label-wait.txt")"; return
    fi
    moved="$(transfer_field bytesMoved)"
    sleep 4   # lets the log recorder catch up
    used="$(log_from "$mark" | sed -n 's/.*\[Files\] copying over \([0-9]*\) connections.*/\1/p' | sort -n | tail -1)"
    [ "${used:-1}" -ge 2 ] && pass bigfile "$label used ${used} connections" || fail bigfile "$label used only one connection"
    if [ -n "$cut" ]; then
        log_from "$mark" | grep -q "\[Files\] connection lost" && pass bigfile "$label: the cut was noticed and the copy reconnected" \
            || warn bigfile "$label: the log shows no reconnect after the cut"
        if [ -n "$moved" ]; then
            again=$(( moved > bytes ? (moved - bytes) / 1048576 : 0 ))
            # Resuming sends again at most the last 16 MB window per file plus what was in flight;
            # starting over would send the 30% already done again.
            [ "$again" -le 64 ] && pass bigfile "$label resumed: $again MB sent again after the cut" \
                || fail bigfile "$label sent $again MB again after the cut: it started over"
        else
            warn bigfile "$label: the app did not report the bytes it sent"
        fi
    fi
    [ -f "$arrived" ] || fail bigfile "$label: nothing arrived at $arrived"
}

test_bigfile() {
    step "bigfile: $BIG_MB MB to ci-a1 and back, with a connection cut each way"
    connect_to ci-a1 "$A1_HOST" || { fail bigfile "could not connect to ci-a1"; return; }
    local work="$OUT/bigfile" name="e2e-big.bin" t0 t1
    mkdir -p "$work/back"
    rm -f "$work/back/$name"
    # One name, replaced each run, so runs do not pile files up in the CI user's home on a1.
    head -c $((BIG_MB * 1048576)) /dev/urandom > "$work/$name"
    t0="$(clock)"
    big_copy upload "$work/$name" upload "$work/$name" --to '~' --profile ci-a1
    t1="$(clock)"
    info bigfile "upload took $(awk -v a="$t0" -v z="$t1" 'BEGIN { printf "%.0f", z - a }') s"
    t0="$(clock)"
    big_copy download "$work/back/$name" download "~/$name" --to "$work/back" --profile ci-a1
    t1="$(clock)"
    info bigfile "download took $(awk -v a="$t0" -v z="$t1" 'BEGIN { printf "%.0f", z - a }') s"
    if [ -f "$work/back/$name" ]; then
        cmp -s "$work/$name" "$work/back/$name" && pass bigfile "$BIG_MB MB up and back, identical" \
            || fail bigfile "the file came back different"
    fi
    rm -f "$work/$name" "$work/back/$name"
}

test_lossy() {
    step "lossy: 10% loss, 100 ms delay to $A1_HOST:22 for $LOSSY_SECONDS s"
    connect_to ci-a1 "$A1_HOST" || { fail lossy "could not connect to ci-a1"; return; }
    curl -s -o /dev/null --socks5-hostname "$SOCKS" --limit-rate 1M -m $((LOSSY_SECONDS + 60)) \
        -w '%{http_code} %{size_download}\n' "$SPEED_URL" > "$OUT/lossy-download.txt" 2>&1 &
    local download=$! mark t_on t_off ok=0 n=0 away=0 code base slow
    sleep 10
    base="$(rtt_ms)"
    mark="$(date +%T)"
    sudo dnctl pipe 1 config plr 0.1 delay 100
    faults_on "dummynet out proto tcp from any to $A1_HOST port 22 pipe 1"
    t_on=$(now); event "lossy line on"
    slow="$(rtt_ms)"
    if [ "${slow:-0}" -ge $(( ${base:-0} + 80 )) ]; then
        pass lossy "the lossy line is on (round trip $base ms -> $slow ms)"
    else
        fail lossy "the lossy line did not take effect (round trip $base ms -> ${slow:-?} ms); see pf.txt"
    fi
    while [ "$(now)" -lt $((t_on + LOSSY_SECONDS)) ]; do
        code="$(curl -s -o /dev/null -m 20 -w '%{http_code}' https://github.com/ 2>/dev/null)"
        n=$((n + 1)); case "$code" in 2*|3*) ok=$((ok + 1)) ;; esac
        on_profile ci-a1 || away=$((away + 1))
        sleep 5
    done
    faults_off; t_off=$(now); event "lossy line off"
    sleep 20
    wait "$download"; local dl_exit=$?
    sleep 4
    [ "$away" -eq 0 ] && pass lossy "stayed connected to ci-a1 throughout" || fail lossy "not connected to ci-a1 at $away of $n checks"
    if log_from "$mark" | grep -q "full reconnect"; then
        fail lossy "the app gave up the SSH pool: $(log_from "$mark" | grep -m1 "full reconnect" | cut -c1-160)"
    else
        pass lossy "no full reconnect"
    fi
    info lossy "\"keeping the SSH pool on a slow network\" $(log_from "$mark" | grep -c "slow network") time(s)"
    case "$dl_exit" in
        0|28) pass lossy "the download kept going (HTTP code, bytes: $(cat "$OUT/lossy-download.txt"))" ;;
        *) fail lossy "the download broke (curl exit $dl_exit; $(cat "$OUT/lossy-download.txt"))" ;;
    esac
    [ $((ok * 10)) -ge $((n * 8)) ] && pass lossy "github.com loaded $ok of $n times" || warn lossy "github.com loaded only $ok of $n times"
}

test_failover() {
    step "failover: drop everything to $A1_HOST:22"
    connect_to ci-a1 "$A1_HOST" || { fail failover "could not connect to ci-a1"; return; }
    local mark t_block t_conn=0 took leaks at
    mark="$(date +%T)"
    faults_on "block drop out quick proto tcp from any to $A1_HOST port 22"
    sudo pfctl -q -k 0.0.0.0/0 -k "$A1_HOST" 2>/dev/null || true
    t_block=$(now); event "a1 blocked"
    while [ "$(now)" -lt $((t_block + 180)) ]; do
        if on_profile ci-e2; then t_conn=$(now); break; fi
        sleep 1
    done
    if [ "$t_conn" -gt 0 ]; then
        took=$((t_conn - t_block))
        if [ "$took" -le 75 ]; then pass failover "on ci-e2 $took s after the block"
        elif [ "$took" -le 110 ]; then warn failover "on ci-e2 $took s after the block (target 75 s)"
        else fail failover "on ci-e2 only $took s after the block"; fi
        sleep 4
        at="$(log_from "$mark" | grep -m1 "Auto-failing over" | cut -c2-9)"
        [ -n "$at" ] && info failover "\"Auto-failing over\" at $at (blocked at $mark)"
    else
        fail failover "not on ci-e2 within 180 s of the block"
        t_conn=$(now)
    fi
    leaks="$(leaks_between "$t_block" $((t_conn + 10)))"
    [ -z "$leaks" ] && pass failover "nothing left outside the VPN" \
        || fail failover "traffic left outside the VPN ($(echo "$leaks" | wc -l | tr -d ' ') samples): $(echo "$leaks" | head -3 | tr '\n' ';')"
    faults_off; event "a1 unblocked"
    sleep 5
    connect_to ci-a1 "$A1_HOST" && pass failover "back on ci-a1 after the block" || fail failover "could not go back to ci-a1"
}

# One download through the tunnel: prints bytes/second, or 0.
one_download() {
    curl -s -o /dev/null --socks5-hostname "$SOCKS" -m 180 -w '%{speed_download}' "$SPEED_URL" 2>/dev/null || echo 0
}
# Four at once: prints the total bytes/second.
four_downloads() {
    local t0 t1 i
    t0="$(python3 -c 'import time; print(time.time())')"
    for i in 1 2 3 4; do
        curl -s -o /dev/null --socks5-hostname "$SOCKS" -m 240 "$SPEED_URL" &
    done
    wait
    t1="$(python3 -c 'import time; print(time.time())')"
    awk -v b=$((SPEED_BYTES * 4)) -v a="$t0" -v z="$t1" 'BEGIN { printf "%.0f", b / (z - a) }'
}
rtt_ms() { # TCP connect time to a1:22, outside the tunnel (the VPS route bypasses it)
    python3 - "$A1_HOST" <<'EOF'
import socket, sys, time
best = None
for _ in range(5):
    t = time.time()
    try:
        s = socket.create_connection((sys.argv[1], 22), timeout=5)
    except OSError:
        continue
    d = (time.time() - t) * 1000
    s.close()
    best = d if best is None else min(best, d)
print(f"{best:.0f}" if best is not None else "")
EOF
}
speed_round() { # label
    local label="$1" r i s
    r="$(rtt_ms 2>/dev/null || echo "?")"
    for i in 1 2 3; do
        s="$(one_download)"
        echo "$label,one,$i,$s,$r" >> "$OUT/speed.csv"
        info speed "$label: one download $(mbps "$s" 1) MB/s (round trip ${r} ms)"
    done
    for i in 1 2; do
        s="$(four_downloads)"
        echo "$label,four,$i,$s,$r" >> "$OUT/speed.csv"
        info speed "$label: four at once $(mbps "$s" 1) MB/s in total"
    done
}
# A 100 MB SFTP download and upload through the app's Files code: bytes/second in speed.csv.
sftp_round() { # label
    local label="$1" work="$OUT/files" r t0 t1 s used
    mkdir -p "$work"
    rm -f "$work/100MB.bin"
    r="$(rtt_ms 2>/dev/null || echo "?")"
    t0="$(clock)"
    if ctl download /srv/sshvpn-ci-speed/100MB.bin --to "$work" --profile ci-a1 --existing replace --wait 300 > /dev/null; then
        t1="$(clock)"
        s="$(awk -v b="$SPEED_BYTES" -v a="$t0" -v z="$t1" 'BEGIN { printf "%d", b / (z - a) }')"
        echo "$label,sftp-down,1,$s,$r" >> "$OUT/speed.csv"
        info speed "$label: SFTP download of 100 MB $(mbps "$s" 1) MB/s"
    else
        warn speed "$label: the SFTP download did not finish"
        return
    fi
    # Replaces the same file in the CI user's home each run.
    t0="$(clock)"
    if ctl upload "$work/100MB.bin" --to '~' --profile ci-a1 --existing replace --wait 300 > /dev/null; then
        t1="$(clock)"
        s="$(awk -v b="$SPEED_BYTES" -v a="$t0" -v z="$t1" 'BEGIN { printf "%d", b / (z - a) }')"
        echo "$label,sftp-up,1,$s,$r" >> "$OUT/speed.csv"
        info speed "$label: SFTP upload of 100 MB $(mbps "$s" 1) MB/s"
    else
        warn speed "$label: the SFTP upload did not finish"
    fi
    used="$(ctl log 400 | sed -n 's/.*\[Files\] copying over \([0-9]*\) connections.*/\1/p' | tail -1)"
    info speed "$label: the Files code used up to ${used:-1} connections"
    rm -f "$work/100MB.bin"
}

test_speed() {
    step "speed: through the tunnel to ci-a1"
    connect_to ci-a1 "$A1_HOST" || { fail speed "could not connect to ci-a1"; return; }
    echo "setting,kind,round,bytes_per_s,rtt_ms" > "$OUT/speed.csv"
    local probe
    probe="$(curl -s -o /dev/null --socks5-hostname "$SOCKS" -m 30 -r 0-1023 -w '%{http_code}' "$SPEED_URL")"
    [ "$probe" = "206" ] || [ "$probe" = "200" ] || { fail speed "the test file on a1 did not answer (HTTP ${probe:-nothing})"; return; }
    speed_round plain
    sftp_round plain
    local base slow
    base="$(rtt_ms)"
    sudo dnctl pipe 2 config delay 150
    faults_on "dummynet out proto tcp from any to $A1_HOST port 22 pipe 2"
    slow="$(rtt_ms)"
    if [ "${slow:-0}" -ge $(( ${base:-0} + 120 )) ]; then
        speed_round "plus 150 ms"
        sftp_round "plus 150 ms"
    else
        fail speed "the added delay did not take effect (round trip $base ms -> ${slow:-?} ms); see pf.txt"
    fi
    faults_off
    pass speed "measured (see speed.csv)"
}

test_jump() {
    step "jump: ci-jump, through a1 to 127.0.0.1:22, system kill switch on"
    local start took ip ifc route_if t0 t1 back leaks
    start=$(now)
    if ! ctl connect ci-jump --wait 120 > "$OUT/jump-connect.txt" 2>&1; then
        fail jump "did not connect within 120 s: $(tail -1 "$OUT/jump-connect.txt")"
        return
    fi
    took=$(( $(now) - start ))
    ip="$(egress_ip)"; ifc="$(default_if)"
    if [ "$ip" = "$A1_HOST" ] && [[ "$ifc" == utun* ]]; then
        pass jump "connected in ${took} s; traffic leaves from $ip on $ifc"
    else
        fail jump "connected, but traffic leaves from ${ip:-nothing} on ${ifc:-?}"
    fi
    route_if="$(route -n get "$A1_HOST" 2>/dev/null | awk '/interface:/{print $2; exit}')"
    [[ -n "$route_if" && "$route_if" != utun* ]] && pass jump "the jump host is routed outside the tunnel (via $route_if)" \
        || fail jump "the jump host is routed via ${route_if:-nothing}"
    ps -axo pid=,command= > "$OUT/jump-processes.txt"
    # The hop: ssh -W to the VPS with the app's options, not a bare -J.
    if grep -F -- "-W [127.0.0.1]:22" "$OUT/jump-processes.txt" | grep -F "StrictHostKeyChecking=yes" | grep -F "BatchMode=yes" \
        | grep -qF "IdentitiesOnly=yes"; then
        pass jump "the jump host's ssh runs with the app's host-key check, batch mode and key"
    else
        fail jump "no jump host ssh with the app's options (see jump-processes.txt)"
    fi

    # Kill the pool; with the kill switch on, it can only come back if pf lets ssh reach the jump host.
    t0=$(now)
    event "killing ci-jump's ssh workers"
    pkill -TERM -f -- "-D 127.0.0.1:.*ProxyCommand=" || pkill -TERM -f "ProxyCommand=.*$A1_HOST"
    back=""
    for _ in $(seq 1 90); do
        sleep 1
        if on_profile ci-jump && [ "$(egress_ip)" = "$A1_HOST" ]; then back=$(now); break; fi
    done
    if [ -n "$back" ]; then
        pass jump "back through the jump host $((back - t0)) s after its workers were killed"
    else
        fail jump "not back through the jump host within 90 s of killing its workers"
    fi
    t1=$(( ${back:-$(now)} + 2 ))
    leaks="$(leaks_between "$t0" "$t1")"
    [ -z "$leaks" ] && pass jump "nothing left outside the VPN meanwhile" \
        || fail jump "traffic left outside the VPN: $(echo "$leaks" | head -3 | tr '\n' ';')"

    # SFTP through the jump host, both ways.
    local work="$OUT/jump-files"
    mkdir -p "$work/back"
    head -c 2097152 /dev/urandom > "$work/e2e-jump.bin"
    if ctl upload "$work/e2e-jump.bin" --to '~' --profile ci-jump --existing replace --wait 180 > "$work/up.txt" 2>&1 \
        && ctl download '~/e2e-jump.bin' --to "$work/back" --profile ci-jump --existing replace --wait 180 > "$work/down.txt" 2>&1 \
        && cmp -s "$work/e2e-jump.bin" "$work/back/e2e-jump.bin"; then
        pass jump "SFTP through the jump host: 2 MB up and back, byte for byte"
    else
        fail jump "SFTP through the jump host failed: $(tail -1 "$work/up.txt" "$work/down.txt" 2>/dev/null | tr '\n' ' ')"
    fi

    # The test above switched into ci-jump with the tunnel kept up; now connect from scratch,
    # so the helper starts with the jump host's address and the kill switch from the start.
    ctl disconnect --wait 60 > /dev/null 2>&1
    if ctl connect ci-jump --wait 120 > "$OUT/jump-fresh.txt" 2>&1; then
        ip="$(egress_ip)"
        route_if="$(route -n get "$A1_HOST" 2>/dev/null | awk '/interface:/{print $2; exit}')"
        if [ "$ip" = "$A1_HOST" ] && [[ -n "$route_if" && "$route_if" != utun* ]]; then
            pass jump "connected from scratch: traffic leaves from $ip, the jump host routed via $route_if"
        else
            fail jump "connected from scratch, but traffic leaves from ${ip:-nothing} and the jump host is routed via ${route_if:-nothing}"
        fi
        sudo pfctl -a com.apple/250.SwiftSshVPN -sr > "$OUT/jump-pf.txt" 2>&1 || true
        sudo pfctl -sA > "$OUT/pf-anchors.txt" 2>&1 || true
    else
        fail jump "did not connect from scratch within 120 s: $(tail -1 "$OUT/jump-fresh.txt")"
    fi
}

test_profiles() {
    step "profiles: export ci-e2, import it beside the original"
    local file="$OUT/profiles-export.json"
    rm -f "$file"
    if ! ctl export "$file" ci-e2 > "$OUT/profiles-export.txt" 2>&1; then
        fail profiles "export failed: $(tail -1 "$OUT/profiles-export.txt")"
        return
    fi
    python3 - "$file" "$E2_HOST" > "$OUT/profiles-check.txt" 2>&1 <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["format"] == "swiftsshvpn-profiles", data.get("format")
assert [p["name"] for p in data["profiles"]] == ["ci-e2"], data["profiles"]
assert any(line.startswith(sys.argv[2] + " ") for line in data["knownHosts"]), data["knownHosts"]
text = open(sys.argv[1]).read()
assert "BEGIN OPENSSH PRIVATE KEY" not in text
print("ok")
PY
    grep -qx ok "$OUT/profiles-check.txt" && pass profiles "exported ci-e2 with its host keys and no key material" \
        || fail profiles "the export is not as expected: $(tail -1 "$OUT/profiles-check.txt")"
    if ctl import "$file" > "$OUT/profiles-import-skip.txt" 2>&1 && grep -q "0 added" "$OUT/profiles-import-skip.txt"; then
        pass profiles "importing it again skips the existing profile"
    else
        fail profiles "import with the default (skip): $(head -1 "$OUT/profiles-import-skip.txt")"
    fi
    if ctl import "$file" --existing keep-both > "$OUT/profiles-import.txt" 2>&1 \
        && ctl profiles | grep -q "ci-e2 (2)"; then
        pass profiles "imported beside the original as \"ci-e2 (2)\""
    else
        fail profiles "import with keep-both: $(head -1 "$OUT/profiles-import.txt")"
    fi
}

test_off() {
    step "off: disconnect"
    if ctl disconnect --wait 60 > /dev/null; then
        sleep 2
        local ip ifc
        ip="$(egress_ip)"; ifc="$(default_if)"
        outside_vpn "$ip" && [[ "$ifc" != utun* ]] && pass off "traffic leaves from the runner again ($ip on $ifc)" \
            || fail off "after disconnecting traffic leaves from ${ip:-nothing} on ${ifc:-?}"
        netstat -rn -f inet | awk '$1=="default"' | grep -q utun && fail off "a default route through utun is left" \
            || pass off "no default route through utun is left"
    else
        fail off "did not disconnect within 60 s"
    fi
}

for t in $TESTS; do
    case "$t" in
        connect|switch|sshonly|files|bigfile|lossy|failover|speed|jump|profiles|off) "test_$t" ;;
        *) fail setup "unknown test: $t" ;;
    esac
done

[ "$FAILS" -eq 0 ]
