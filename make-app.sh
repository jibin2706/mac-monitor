#!/bin/zsh
# Builds MacMonitor.app into ./dist. Optionally pass --install to copy to /Applications.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

APP=dist/MacMonitor.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/MacMonitor "$APP/Contents/MacOS/MacMonitor"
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
