#!/bin/bash
# SwiftSshVPN: one Mac test round in one command. Updates the repository, rebuilds and reopens
# the app only when the code changed, runs Scripts/autotest.sh and uploads the results.
#
#   Scripts/mac-round.sh                   ROUND_TESTS on ROUND_BRANCH (main)
#   Scripts/mac-round.sh speed sleep       only those tests
#   ROUND_BRANCH=sprint21/x Scripts/mac-round.sh
#
# Settings come from ~/.config/swiftsshvpn/autotest.conf (see Scripts/autotest.conf.example)
# or the environment. Without ROUND_TESTS the round runs
#   lossy failover vpsswitch sleep small, plus switch when SWITCH_SSID is set,
# all of which need nothing from you once started (sudo asks for your password once).
# UPLOAD_TO defaults to a1-ubuntu; set UPLOAD_TO=none to keep the results on the Mac only.
#
# It stops, changing nothing, if tracked files have uncommitted changes. Quitting the app to
# reopen a new build disconnects the VPN; the tests connect again. Written for bash 3.2.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=autotest-config.sh
. "$ROOT/Scripts/autotest-config.sh"
APP="$ROOT/build/SwiftSshVPN.app"
CTL="$APP/Contents/Resources/swiftsshvpnctl"
BUNDLE_ID="com.swiftsshvpn.macos"
BRANCH="${ROUND_BRANCH:-main}"

say_step() { echo; echo "== $(date +%T) $*"; }
stop() { printf '\a'; echo "STOP: $*"; exit 1; }

TESTS="$*"
if [ -z "$TESTS" ]; then
    if [ -n "${ROUND_TESTS:-}" ]; then
        TESTS="$ROUND_TESTS"
    else
        TESTS="lossy failover vpsswitch sleep small"
        [ -n "${SWITCH_SSID:-}" ] && TESTS="$TESTS switch"
    fi
fi
case "${UPLOAD_TO:-}" in
    none) UPLOAD_TO="" ;;
    "") UPLOAD_TO="a1-ubuntu" ;;
esac

cd "$ROOT" || stop "cannot enter $ROOT"

say_step "Updating to $BRANCH"
[ -z "$(git status --porcelain --untracked-files=no)" ] \
    || stop "tracked files have uncommitted changes; commit or stash them first:
$(git status --short --untracked-files=no)"
git fetch -q origin || stop "git fetch failed"
if [ "$(git branch --show-current)" != "$BRANCH" ]; then
    git switch -q "$BRANCH" || stop "could not switch to $BRANCH"
fi
git pull -q --ff-only || stop "git pull failed (has $BRANCH been rewritten?)"
HEAD="$(git rev-parse --short HEAD)"
echo "   at $HEAD: $(git log -1 --format=%s)"

built=""
[ -f "$APP/Contents/Info.plist" ] && built="$(plutil -extract SwiftSshVPNGitCommit raw "$APP/Contents/Info.plist" 2>/dev/null)"
running=""
running="$("$CTL" status 2>/dev/null | sed -n 's/^build: //p')"

if [ "$built" != "$HEAD" ]; then
    say_step "Building $HEAD (the app was ${built:-not built})"
    if pgrep -x SwiftSshVPN > /dev/null; then
        echo "   Quitting the app; the VPN disconnects until the tests connect again"
        osascript -e "tell application id \"$BUNDLE_ID\" to quit" > /dev/null 2>&1
        for _ in $(seq 1 30); do pgrep -x SwiftSshVPN > /dev/null || break; sleep 1; done
        pgrep -x SwiftSshVPN > /dev/null && stop "the app did not quit; quit it by hand and run this again"
    fi
    ./build-app.sh > /tmp/swiftsshvpn-build.log 2>&1 || { tail -20 /tmp/swiftsshvpn-build.log; stop "the build failed (full log: /tmp/swiftsshvpn-build.log)"; }
    echo "   built"
    running=""
fi

if [ "$running" != "$HEAD" ]; then
    if pgrep -x SwiftSshVPN > /dev/null && [ -n "$running" ]; then
        say_step "The running app is $running; reopening $HEAD"
        osascript -e "tell application id \"$BUNDLE_ID\" to quit" > /dev/null 2>&1
        for _ in $(seq 1 30); do pgrep -x SwiftSshVPN > /dev/null || break; sleep 1; done
    fi
    say_step "Opening the app"
    open "$APP" || stop "could not open $APP"
    ok=""
    for _ in $(seq 1 30); do
        if "$CTL" status > /dev/null 2>&1; then ok=1; break; fi
        sleep 1
    done
    if [ -z "$ok" ]; then
        printf '\a'
        echo ">>> The app does not answer the command-line tool. In the app: Preferences > turn ON"
        echo ">>> Allow command-line control. Then press Enter."
        read -r _
        "$CTL" status > /dev/null 2>&1 || stop "the app still does not answer swiftsshvpnctl"
    fi
fi
running="$("$CTL" status 2>/dev/null | sed -n 's/^build: //p')"
[ "$running" = "$HEAD" ] || echo "   Note: the app reports build ${running:-unknown}, not $HEAD"

say_step "Running: $TESTS"
# caffeinate -di keeps the Mac awake without blocking the sleep test's own sleep.
# shellcheck disable=SC2086
UPLOAD_TO="$UPLOAD_TO" exec caffeinate -di "$ROOT/Scripts/autotest.sh" $TESTS
