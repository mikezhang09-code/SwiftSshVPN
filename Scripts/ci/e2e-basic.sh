#!/bin/bash
# End-to-end checks on a GitHub macOS runner, driven through swiftsshvpnctl. Run after
# Scripts/ci/setup.sh. Writes everything to $OUT and exits non-zero if any check fails.
#
#   connect  Full VPN to ci-a1; traffic leaves from a1's address over a utun interface
#   switch   change to ci-e2 by hand; the tunnel is kept and no sample leaves outside the VPN
#   sshonly  connecting the SSH-only profile is refused and the VPN stays on ci-e2
#   files    upload a file to ci-a1 and download it back, byte for byte
#   off      disconnect; traffic leaves from the runner's own address again, no utun route left
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${APP:-$ROOT/build/SwiftSshVPN.app}"
CTL="$APP/Contents/Resources/swiftsshvpnctl"
OUT="${OUT:-${RUNNER_TEMP:-/tmp}/swiftsshvpn-e2e}"
A1_HOST=168.138.193.187
E2_HOST=138.2.31.190
mkdir -p "$OUT"
: > "$OUT/results.txt"

FAILS=0
pass() { echo "PASS  [$1] $2" | tee -a "$OUT/results.txt"; }
fail() { echo "FAIL  [$1] $2" | tee -a "$OUT/results.txt"; FAILS=$((FAILS + 1)); }
info() { echo "INFO  [$1] $2" | tee -a "$OUT/results.txt"; }
step() { echo; echo "== $(date +%T) $*"; }

egress_ip() { curl -s -m 6 https://1.1.1.1/cdn-cgi/trace | sed -n 's/^ip=//p'; }
default_if() { route -n get 1.1.1.1 2>/dev/null | awk '/interface:/{print $2; exit}'; }
ctl() { "$CTL" "$@"; }

collect() {
    step "Collecting logs"
    ctl log 1000 > "$OUT/app.log" 2>&1 || true
    ctl status > "$OUT/status-at-end.txt" 2>&1 || true
    ctl bundle "$OUT/support-bundle-$(date +%H%M%S).json" > "$OUT/bundle-result.txt" 2>&1 || true
    sudo cp /var/log/swiftsshvpn-helper.log "$OUT/helper.log" 2>/dev/null && sudo chown "$(id -u)" "$OUT/helper.log" || true
    netstat -rn -f inet > "$OUT/routes-at-end.txt" 2>&1 || true
}
trap collect EXIT

step "Baseline"
RUNNER_IP="$(egress_ip)"
RUNNER_IF="$(default_if)"
info setup "runner leaves from ${RUNNER_IP:-?} on ${RUNNER_IF:-?}"
[ -n "$RUNNER_IP" ] || { fail setup "no internet before the VPN"; exit 1; }

step "Starting the app"
open "$APP"
for _ in $(seq 1 60); do ctl status > /dev/null 2>&1 && break; sleep 1; done
if ctl status > "$OUT/status-at-start.txt" 2>&1; then
    pass setup "app running, command-line control answering"
    cat "$OUT/status-at-start.txt"
else
    fail setup "swiftsshvpnctl could not reach the app"
    exit 1
fi
ctl profiles

step "connect: ci-a1"
START=$(date +%s)
if ctl connect ci-a1 --wait 120; then
    TOOK=$(( $(date +%s) - START ))
    IP="$(egress_ip)"; IF="$(default_if)"
    if [ "$IP" = "$A1_HOST" ] && [[ "$IF" == utun* ]]; then
        pass connect "connected in ${TOOK} s; traffic leaves from $IP on $IF"
    else
        fail connect "connected, but traffic leaves from ${IP:-nothing} on ${IF:-?}"
    fi
    CODE="$(curl -s -o /dev/null -m 15 -w '%{http_code}' https://github.com)"
    [ "$CODE" = "200" ] && pass connect "github.com loads through the VPN" || fail connect "github.com answered ${CODE:-nothing}"
else
    fail connect "did not connect within 120 s"
fi

step "switch: ci-a1 -> ci-e2"
( for _ in $(seq 1 60); do echo "$(date +%T) $(egress_ip || true)"; sleep 0.5; done ) > "$OUT/switch-egress.txt" &
SAMPLER=$!
START=$(date +%s)
if ctl connect ci-e2 --wait 120; then
    TOOK=$(( $(date +%s) - START ))
    sleep 3
    kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null
    IP="$(egress_ip)"
    [ "$IP" = "$E2_HOST" ] && pass switch "on ci-e2 after ${TOOK} s" || fail switch "after the switch traffic leaves from ${IP:-nothing}"
    LEAKS=$(grep -c " $RUNNER_IP\$" "$OUT/switch-egress.txt" || true)
    [ "$LEAKS" -eq 0 ] && pass switch "no sample left outside the VPN ($(wc -l < "$OUT/switch-egress.txt" | tr -d ' ') samples)" \
        || fail switch "$LEAKS samples left from the runner's own address"
    if ctl log 300 | grep -q "Switching to ci-e2; keeping"; then
        pass switch "the tunnel was kept up"
    else
        fail switch "the log does not show the tunnel being kept"
    fi
else
    kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null
    fail switch "did not reach ci-e2 within 120 s"
fi

step "sshonly: ci-sshonly is refused"
if ctl connect ci-sshonly > "$OUT/sshonly.txt" 2>&1; then
    fail sshonly "connect was accepted"
else
    grep -q "SSH and files only" "$OUT/sshonly.txt" && pass sshonly "refused: $(head -1 "$OUT/sshonly.txt")" \
        || fail sshonly "refused, but not for being SSH-only: $(head -1 "$OUT/sshonly.txt")"
fi
IP="$(egress_ip)"
[ "$IP" = "$E2_HOST" ] && pass sshonly "the VPN stayed on ci-e2" || fail sshonly "traffic now leaves from ${IP:-nothing}"

step "files: upload to ci-a1 and back"
WORK="$OUT/files"; mkdir -p "$WORK/back"
NAME="e2e-$(date +%s)-$RANDOM.bin"
head -c 20971520 /dev/urandom > "$WORK/$NAME"
if ctl upload "$WORK/$NAME" --to '~' --profile ci-a1 --existing replace --wait 300 \
   && ctl download "~/$NAME" --to "$WORK/back" --profile ci-a1 --existing replace --wait 300; then
    if cmp -s "$WORK/$NAME" "$WORK/back/$NAME"; then
        pass files "20 MB up and back, identical"
    else
        fail files "the file came back different"
    fi
else
    fail files "the transfer did not finish"
fi
rm -f "$WORK/$NAME" "$WORK/back/$NAME"

step "off: disconnect"
if ctl disconnect --wait 60; then
    sleep 2
    IP="$(egress_ip)"; IF="$(default_if)"
    [ "$IP" = "$RUNNER_IP" ] && [[ "$IF" != utun* ]] && pass off "traffic leaves from the runner again ($IP on $IF)" \
        || fail off "after disconnecting traffic leaves from ${IP:-nothing} on ${IF:-?}"
    if netstat -rn -f inet | awk '$1=="default"' | grep -q utun; then
        fail off "a default route through utun is left"
    else
        pass off "no default route through utun is left"
    fi
else
    fail off "did not disconnect within 60 s"
fi

echo
echo "== Results"
cat "$OUT/results.txt"
[ "$FAILS" -eq 0 ]
