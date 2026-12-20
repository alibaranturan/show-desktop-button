#!/bin/bash
# Builds the app, copies it to ~/Applications and starts it at login (LaunchAgent).
set -euo pipefail
cd "$(dirname "$0")"
TMP="$(mktemp -d)"
BUILD_DIR="$TMP" ./build.sh
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$HOME/Applications/ShowDesktopButton.app"
cp -R "$TMP/ShowDesktopButton.app" "$HOME/Applications/"
rm -rf "$TMP"
LABEL="io.github.showdesktopbutton"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array><string>$HOME/Applications/ShowDesktopButton.app/Contents/MacOS/ShowDesktopButton</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ProcessType</key><string>Interactive</string>
</dict></plist>
PL
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed. Grant Accessibility permission to ShowDesktopButton when prompted."
