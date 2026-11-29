#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$ROOT_DIR/build/SwiftSshVPN.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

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
lipo -create -arch arm64 "$TMP_HEV_DIR/hev-arm64" -arch x86_64 "$TMP_HEV_DIR/hev-x86_64" \
    -output "$ROOT_DIR/Sources/SwiftSshVPN/Resources/hev-socks5-tunnel"
chmod +x "$ROOT_DIR/Sources/SwiftSshVPN/Resources/hev-socks5-tunnel"
make -C "$ROOT_DIR/vendor/hev-socks5-tunnel" clean >/dev/null

echo "Building SwiftSshVPN (release)..."
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="$BIN_DIR/SwiftSshVPN"
HELPER_PATH="$BIN_DIR/SwiftSshVPNHelper"
BUNDLE_PATH="$BIN_DIR/SwiftSshVPN_SwiftSshVPN.bundle"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/SwiftSshVPN"
chmod +x "$MACOS_DIR/SwiftSshVPN"

if [ -d "$BUNDLE_PATH" ]; then
    cp -R "$BUNDLE_PATH" "$RESOURCES_DIR/"
fi
cp "$HELPER_PATH" "$RESOURCES_DIR/SwiftSshVPNHelper"
cp "$ROOT_DIR/Sources/SwiftSshVPN/Resources/hev-socks5-tunnel" "$RESOURCES_DIR/hev-socks5-tunnel"
cp "$ROOT_DIR/Sources/SwiftSshVPN/Resources/vpn-helper.sh" "$RESOURCES_DIR/vpn-helper.sh"
cp "$ROOT_DIR/Sources/SwiftSshVPN/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
cp "$ROOT_DIR/Sources/SwiftSshVPN/Resources/china_ipv4.txt" "$RESOURCES_DIR/china_ipv4.txt"
chmod +x "$RESOURCES_DIR/SwiftSshVPNHelper" "$RESOURCES_DIR/hev-socks5-tunnel" "$RESOURCES_DIR/vpn-helper.sh"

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
</dict>
</plist>
EOF
plutil -insert SwiftSshVPNSourceRoot -string "$ROOT_DIR" "$CONTENTS_DIR/Info.plist"

codesign --force --deep --sign - "$APP_DIR" 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true

echo "Built app at: $APP_DIR"
