#!/bin/bash
LABEL="io.github.showdesktopbutton"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/ShowDesktopButton.app"
echo "Removed. You can also remove it from System Settings > Privacy & Security > Accessibility."
