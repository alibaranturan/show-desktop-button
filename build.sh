#!/bin/bash
# Builds ShowDesktopButton.app (needs the Xcode command line tools: xcode-select --install).
# Set SIGN_IDENTITY to a code-signing identity to keep the Accessibility permission across
# rebuilds; it defaults to ad-hoc signing.
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
# BUILD_DIR: where to put the .app (default: next to the sources). Use a folder that is not
# synced by iCloud/Dropbox, those add file attributes that break code signing.
OUT="${BUILD_DIR:-$SRC}"
mkdir -p "$OUT"
APP="$OUT/ShowDesktopButton.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O "$SRC/main.swift" -o "$APP/Contents/MacOS/ShowDesktopButton"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>ShowDesktopButton</string>
<key>CFBundleIdentifier</key><string>io.github.showdesktopbutton</string>
<key>CFBundleExecutable</key><string>ShowDesktopButton</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PL
xattr -cr "$APP"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
echo "Built: $APP"
