#!/bin/zsh
# Builds MacMonitor.app into ./dist. Optionally pass --install to copy to /Applications.
set -euo pipefail
cd "$(dirname "$0")"

# xcodebuild comes with Xcode, not with the Command Line Tools, so use
# Xcode's when the Command Line Tools are what is selected.
XCODE_DEV=/Applications/Xcode.app/Contents/Developer
if [[ -z "${DEVELOPER_DIR:-}" && "$(xcode-select -p)" == /Library/Developer/CommandLineTools && -d "$XCODE_DEV" ]]; then
    export DEVELOPER_DIR="$XCODE_DEV"
fi

# Archive rather than build: an archive is what Xcode makes for distribution,
# so it leaves out the debugger entitlement and any test instrumentation.
ARCHIVE=build/MacMonitor.xcarchive
xcodebuild -project MacMonitor.xcodeproj -scheme MacMonitor \
    -destination 'generic/platform=macOS' -derivedDataPath build \
    -archivePath "$ARCHIVE" -quiet archive

APP=dist/MacMonitor.app
rm -rf "$APP"
mkdir -p dist
cp -R "$ARCHIVE/Products/Applications/MacMonitor.app" "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    rm -rf /Applications/MacMonitor.app
    cp -R "$APP" /Applications/
    echo "Installed to /Applications/MacMonitor.app"
fi
