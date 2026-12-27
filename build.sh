#!/bin/zsh
# Builds Mekuri.app next to this folder (needs only the Command Line Tools, not Xcode)
# Assembles it elsewhere and then swaps it in, so a running app is not broken
set -e
cd "${0:A:h}"
APP="../Mekuri.app"
TMP="$(mktemp -d)"
NEW="$TMP/Mekuri.app"
mkdir -p "$NEW/Contents/MacOS"
cp Info.plist "$NEW/Contents/Info.plist"
swiftc -O -parse-as-library -target arm64-apple-macosx26.0 Sources/*.swift -o "$NEW/Contents/MacOS/S1Scan"
codesign --force --sign - "$NEW"
if [ -d "$APP" ]; then mv "$APP" "$TMP/old.app"; fi
mv "$NEW" "$APP"
echo "OK: ${APP:A}"
