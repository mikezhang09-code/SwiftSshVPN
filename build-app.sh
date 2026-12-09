#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$ROOT_DIR/build/SwiftSshVPN.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
TRACKED_HEV="$ROOT_DIR/Sources/SwiftSshVPN/Resources/hev-socks5-tunnel"
# hev is built here and copied into the app. The copy in Sources/ is what `swift build` and CI
# bundle; it is only replaced when UPDATE_TRACKED_HEV=1, so a normal build leaves git clean.
BUILT_HEV="$ROOT_DIR/build/hev/hev-socks5-tunnel"

echo "Building universal hev-socks5-tunnel (arm64 + x86_64)..."
cd "$ROOT_DIR"
TMP_HEV_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_HEV_DIR"' EXIT
make -C "$ROOT_DIR/vendor/hev-socks5-tunnel" clean >/dev/null
make -C "$ROOT_DIR/vendor/hev-socks5-tunnel" -j8 CFLAGS="-arch arm64 -mmacosx-version-min=13.0" LFLAGS="-arch arm64 -mmacosx-version-min=13.0" >/dev/null
cp "$ROOT_DIR/vendor/hev-socks5-tunnel/bin/hev-socks5-tunnel" "$TMP_HEV_DIR/hev-arm64"
make -C "$ROOT_DIR/vendor/hev-socks5-tunnel" clean >/dev/null
make -C "$ROOT_DIR/vendor/hev-socks5-tunnel" -j8 CFLAGS="-arch x86_64 -mmacosx-version-min=13.0" LFLAGS="-arch x86_64 -mmacosx-version-min=13.0" >/dev/null
cp "$ROOT_DIR/vendor/hev-socks5-tunnel/bin/hev-socks5-tunnel" "$TMP_HEV_DIR/hev-x86_64"
mkdir -p "$(dirname "$BUILT_HEV")"
lipo -create -arch arm64 "$TMP_HEV_DIR/hev-arm64" -arch x86_64 "$TMP_HEV_DIR/hev-x86_64" \
    -output "$BUILT_HEV"
chmod +x "$BUILT_HEV"
if [ "${UPDATE_TRACKED_HEV:-0}" = "1" ]; then
    cp "$BUILT_HEV" "$TRACKED_HEV"
    echo "Updated the tracked hev binary in Sources/ (commit it)."
fi
make -C "$ROOT_DIR/vendor/hev-socks5-tunnel" clean >/dev/null

echo "Building SwiftSshVPN (release)..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/SwiftSshVPN"
HELPER_PATH="$BIN_DIR/SwiftSshVPNHelper"
CTL_PATH="$BIN_DIR/swiftsshvpnctl"
BUNDLE_PATH="$BIN_DIR/SwiftSshVPN_SwiftSshVPN.bundle"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/SwiftSshVPN"
chmod +x "$MACOS_DIR/SwiftSshVPN"

if [ -d "$BUNDLE_PATH" ]; then
    cp -R "$BUNDLE_PATH" "$RESOURCES_DIR/"
    # Keep the SwiftPM resource bundle's copy the same as the one the app uses.
    cp "$BUILT_HEV" "$RESOURCES_DIR/$(basename "$BUNDLE_PATH")/hev-socks5-tunnel"
fi
cp "$HELPER_PATH" "$RESOURCES_DIR/SwiftSshVPNHelper"
# The command-line tool; Preferences > Allow command-line control turns it on.
cp "$CTL_PATH" "$RESOURCES_DIR/swiftsshvpnctl"
cp "$BUILT_HEV" "$RESOURCES_DIR/hev-socks5-tunnel"
cp "$ROOT_DIR/Sources/SwiftSshVPN/Resources/vpn-helper.sh" "$RESOURCES_DIR/vpn-helper.sh"
cp "$ROOT_DIR/Sources/SwiftSshVPN/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
cp "$ROOT_DIR/Sources/SwiftSshVPN/Resources/china_ipv4.txt" "$RESOURCES_DIR/china_ipv4.txt"
chmod +x "$RESOURCES_DIR/SwiftSshVPNHelper" "$RESOURCES_DIR/swiftsshvpnctl" "$RESOURCES_DIR/hev-socks5-tunnel" "$RESOURCES_DIR/vpn-helper.sh"

cat > "$CONTENTS_DIR/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>SwiftSshVPN</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.swiftsshvpn.macos</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SwiftSshVPN</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>SwiftSshVPN uses administrator privileges to configure the macOS utun VPN interface, routes, and DNS.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>SwiftSshVPN shows this folder in the Files window so you can copy files to and from your VPS.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>SwiftSshVPN shows this folder in the Files window so you can copy files to and from your VPS.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>SwiftSshVPN shows this folder in the Files window so you can copy files to and from your VPS.</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>SwiftSshVPN shows this folder in the Files window so you can copy files to and from your VPS.</string>
    <key>NSNetworkVolumesUsageDescription</key>
    <string>SwiftSshVPN shows this folder in the Files window so you can copy files to and from your VPS.</string>
</dict>
</plist>
EOF
plutil -insert SwiftSshVPNSourceRoot -string "$ROOT_DIR" "$CONTENTS_DIR/Info.plist"
# The commit this app was built from, shown in the log at connect, in disconnect snapshots
# and in support bundles. "-modified" marks uncommitted changes to tracked files.
GIT_COMMIT="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [ "$GIT_COMMIT" != "unknown" ] && [ -n "$(git -C "$ROOT_DIR" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    GIT_COMMIT="$GIT_COMMIT-modified"
fi
plutil -insert SwiftSshVPNGitCommit -string "$GIT_COMMIT" "$CONTENTS_DIR/Info.plist"

codesign --force --deep --sign - "$APP_DIR" 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true

echo "Built app at: $APP_DIR (commit $GIT_COMMIT)"
