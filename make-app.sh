#!/bin/zsh
# Builds MacMonitor.app into ./dist. Options, which can be combined:
#   --install  also copy it to /Applications
#   --dmg      also pack it into dist/MacMonitor-<version>.dmg, the file
#              that goes on a GitHub release
set -euo pipefail
cd "$(dirname "$0")"

install=0
dmg=0
for arg in "$@"; do
    case "$arg" in
        --install) install=1 ;;
        --dmg) dmg=1 ;;
        *) echo "usage: $0 [--install] [--dmg]" >&2; exit 2 ;;
    esac
done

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

if (( install )); then
    rm -rf /Applications/MacMonitor.app
    cp -R "$APP" /Applications/
    echo "Installed to /Applications/MacMonitor.app"
fi

if (( dmg )); then
    VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
    DMG="dist/MacMonitor-$VERSION.dmg"
    # The app beside a link to /Applications, so that installing is one drag.
    STAGE=$(mktemp -d)
    trap 'rm -rf "$STAGE"' EXIT
    cp -R "$APP" "$STAGE/"
    ln -s /Applications "$STAGE/Applications"
    hdiutil create -quiet -volname MacMonitor -srcfolder "$STAGE" -ov -format UDZO "$DMG"
    echo "Built $DMG"
fi
