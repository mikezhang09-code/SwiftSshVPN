#!/bin/bash
# Prepares a GitHub macOS runner to drive SwiftSshVPN without anyone at the screen:
#   - the CI SSH key (from $CI_SSH_KEY) and the VPSes' host keys, so no host key is asked about;
#   - test profiles and preferences (command-line control on);
#   - the privileged helper, installed with sudo and authorized for this build, so the app
#     never asks for an administrator password.
# Run after ./build-app.sh. CI only: it replaces this user's SwiftSshVPN profiles.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${APP:-$ROOT/build/SwiftSshVPN.app}"
RES="$APP/Contents/Resources"
SUPPORT="$HOME/Library/Application Support/SwiftSshVPN"
KEY="$HOME/.ssh/sshvpn-ci"

: "${CI_SSH_KEY:?CI_SSH_KEY is not set (the repository secret is only given to runs from this repository)}"

# The VPSes the tests use. Fixed ids so the scripts can name them.
A1_HOST=168.138.193.187
E2_HOST=138.2.31.190
CI_USER=sshvpn-ci

echo "== SSH key and host keys"
mkdir -p "$HOME/.ssh" "$SUPPORT"
chmod 700 "$HOME/.ssh"
umask 077
printf '%s\n' "$CI_SSH_KEY" > "$KEY"
chmod 600 "$KEY"
ssh-keygen -y -f "$KEY" > /dev/null || { echo "CI_SSH_KEY is not a usable private key" >&2; exit 1; }
grep -v '^#' "$ROOT/Scripts/ci/known_hosts" > "$SUPPORT/known_hosts"
grep -v '^#' "$ROOT/Scripts/ci/known_hosts" >> "$HOME/.ssh/known_hosts"
# The jump test reaches a1's own sshd at 127.0.0.1:22 through a1: the same host keys, under
# 127.0.0.1. Only in the app's file, so nothing else on the runner trusts them for localhost.
grep "^$A1_HOST " "$ROOT/Scripts/ci/known_hosts" | sed "s/^$A1_HOST /127.0.0.1 /" >> "$SUPPORT/known_hosts"
umask 022

echo "== Profiles"
profile() { # name id host vpnAllowed
    cat <<EOF
  {"id":"$2","name":"$1","hostname":"$3","port":22,"username":"$CI_USER",
   "authMode":"SSH Key","privateKeyPath":"$KEY","proxyMode":"Full VPN (utun)",
   "vpnAllowed":$4,"autoReconnect":true,"killSwitch":false,"systemKillSwitch":false,
   "bypassLAN":true,"bypassChinaIPs":false,"sshPoolSize":2,"autoFailoverAfterAttempts":3}
EOF
}
{
    echo "["
    profile ci-a1      11111111-0000-4000-8000-0000000000a1 "$A1_HOST" true;  echo ","
    profile ci-e2      11111111-0000-4000-8000-0000000000e2 "$E2_HOST" true;  echo ","
    profile ci-sshonly 11111111-0000-4000-8000-00000000005f "$A1_HOST" false; echo ","
    # Through a1 to a1's own sshd on its loopback, with the system kill switch on: the jump host
    # must be routed outside the tunnel and allowed through pf.
    cat <<EOF
  {"id":"11111111-0000-4000-8000-0000000000a3","name":"ci-jump","hostname":"127.0.0.1","port":22,
   "username":"$CI_USER","authMode":"SSH Key","privateKeyPath":"$KEY","proxyMode":"Full VPN (utun)",
   "vpnAllowed":true,"autoReconnect":true,"killSwitch":false,"systemKillSwitch":true,
   "bypassLAN":true,"bypassChinaIPs":false,"sshPoolSize":2,"autoFailoverAfterAttempts":3,
   "jumpHost":"$A1_HOST"}
EOF
    echo "]"
} > "$SUPPORT/profiles.json"
plutil -lint "$SUPPORT/profiles.json" >/dev/null 2>&1 || python3 -m json.tool "$SUPPORT/profiles.json" >/dev/null

D=com.swiftsshvpn.macos
defaults write "$D" allowCommandLineControl -bool true
defaults write "$D" autoFailover -bool true
defaults write "$D" autoConnectOnLaunch -bool false
defaults write "$D" selectedProfileId -string 11111111-0000-4000-8000-0000000000a1

echo "== Privileged helper"
CDHASH="$(codesign -dvvv "$APP" 2>&1 | sed -n 's/^CDHash=//p' | head -1 | tr 'A-F' 'a-f')"
[ -n "$CDHASH" ] || { echo "Could not read the app's cdhash; was it signed by build-app.sh?" >&2; exit 1; }
TMP="$(mktemp -d)"
printf '{"cdhash":"%s","uid":%s}' "$CDHASH" "$(id -u)" > "$TMP/auth.json"
cat > "$TMP/helper.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.swiftsshvpn.helper</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Library/PrivilegedHelperTools/com.swiftsshvpn.helper/SwiftSshVPNHelper</string>
        <string>--daemon</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>1</integer>
    <key>StandardOutPath</key>
    <string>/var/log/swiftsshvpn-helper.log</string>
    <key>StandardErrorPath</key>
    <string>/var/log/swiftsshvpn-helper.log</string>
</dict>
</plist>
EOF
# The same steps as TunnelHelperClient.installShellCommand, with sudo in place of the
# administrator dialog.
DIR=/Library/PrivilegedHelperTools/com.swiftsshvpn.helper
sudo /bin/launchctl bootout system/com.swiftsshvpn.helper >/dev/null 2>&1 || true
sudo /bin/rm -f /var/run/com.swiftsshvpn.helper.sock
sudo /bin/mkdir -p "$DIR"
sudo /bin/chmod 755 "$DIR"
sudo /usr/sbin/chown root:wheel "$DIR"
sudo /usr/bin/install -m 755 -o root -g wheel "$RES/SwiftSshVPNHelper" "$DIR/SwiftSshVPNHelper"
sudo /usr/bin/install -m 755 -o root -g wheel "$RES/hev-socks5-tunnel" "$DIR/hev-socks5-tunnel"
sudo /usr/bin/install -m 755 -o root -g wheel "$RES/vpn-helper.sh" "$DIR/vpn-helper.sh"
sudo /usr/bin/install -m 644 -o root -g wheel "$TMP/auth.json" "$DIR/authorized-client.json"
sudo /usr/bin/install -m 644 -o root -g wheel "$TMP/helper.plist" /Library/LaunchDaemons/com.swiftsshvpn.helper.plist
sudo /bin/launchctl enable system/com.swiftsshvpn.helper >/dev/null 2>&1 || true
sudo /bin/launchctl bootstrap system /Library/LaunchDaemons/com.swiftsshvpn.helper.plist
rm -rf "$TMP"
for _ in $(seq 1 50); do
    [ -S /var/run/com.swiftsshvpn.helper.sock ] && break
    sleep 0.2
done
[ -S /var/run/com.swiftsshvpn.helper.sock ] || { echo "The helper did not start" >&2; sudo tail -20 /var/log/swiftsshvpn-helper.log >&2 || true; exit 1; }
echo "helper running, authorized for uid $(id -u), cdhash $CDHASH"
