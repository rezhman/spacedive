#!/bin/bash
# Builds .build/Spacedive.app and signs it, without installing it.
# With --universal it runs on Intel Macs too, which takes twice as long.
set -euo pipefail
cd "$(dirname "$0")/.."

name="Spacedive Local Signing"
app=.build/Spacedive.app

if [ "${1:-}" = --universal ]; then archs="arm64 x86_64"; else archs=$(uname -m); fi
binaries=()
for arch in $archs; do
    swift build -c release --arch "$arch"
    binaries+=("$(swift build -c release --arch "$arch" --show-bin-path)/Spacedive")
done

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
lipo -create "${binaries[@]}" -output "$app/Contents/MacOS/Spacedive"
cp scripts/spacedive_skydive.png "$app/Contents/Resources/"
cp scripts/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp scripts/Info.plist "$app/Contents/Info.plist"

if security find-identity -p codesigning | grep -q "$name"; then identity="$name"; else identity=-; fi
codesign --force --options runtime --entitlements scripts/Spacedive.entitlements --sign "$identity" "$app"
