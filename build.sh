#!/bin/bash
# Builds ShowDesktopButton.app (needs Xcode command line tools: xcode-select --install)
set -euo pipefail
cd "$(dirname "$0")"
APP="ShowDesktopButton.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O main.swift -o "$APP/Contents/MacOS/ShowDesktopButton"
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
codesign --force --sign - "$APP"
echo "Built: $PWD/$APP"
