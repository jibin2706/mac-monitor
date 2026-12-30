#!/bin/zsh
# Builds MacMonitor.app into ./dist. Optionally pass --install to copy to /Applications.
set -euo pipefail
cd "$(dirname "$0")"

# The Command Line Tools toolchain ships without the SwiftUI macro plugin
# (@State and friends), so build with Xcode's when that is what's selected.
XCODE_DEV=/Applications/Xcode.app/Contents/Developer
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == /Library/Developer/CommandLineTools && -d "$XCODE_DEV" ]]; then
    export DEVELOPER_DIR="$XCODE_DEV"
fi

swift build -c release

APP=dist/MacMonitor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/MacMonitor "$APP/Contents/MacOS/MacMonitor"
# SwiftPM's default build system records the deployment target as the SDK
# version, which makes macOS treat the app as built against an old SDK.
# Restamp it with the SDK actually used.
BIN="$APP/Contents/MacOS/MacMonitor"
MINOS=$(vtool -show-build "$BIN" | awk '/minos/ {print $2}')
vtool -set-build-version macos "$MINOS" "$(xcrun --show-sdk-version)" -replace -output "$BIN" "$BIN"

cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>      <string>MacMonitor</string>
    <key>CFBundleIdentifier</key>      <string>io.jibin.macmonitor</string>
    <key>CFBundleName</key>            <string>MacMonitor</string>
    <key>CFBundleIconFile</key>        <string>AppIcon</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>1.0</string>
    <key>LSMinimumSystemVersion</key>  <string>14.0</string>
    <key>LSUIElement</key>             <true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    rm -rf /Applications/MacMonitor.app
    cp -R "$APP" /Applications/
    echo "Installed to /Applications/MacMonitor.app"
fi
