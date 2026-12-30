#!/bin/zsh
# Regenerates the app icon (MacMonitor/Assets.xcassets/AppIcon.appiconset)
# from make-icon.swift.
set -euo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

swiftc -O -o "$tmp/make-icon" make-icon.swift
"$tmp/make-icon" "$tmp/icon_1024.png"

iconset=../MacMonitor/Assets.xcassets/AppIcon.appiconset
for size in 16 32 128 256 512; do
    sips -z $size $size "$tmp/icon_1024.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z $double $double "$tmp/icon_1024.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done

echo "Built MacMonitor/Assets.xcassets/AppIcon.appiconset"
