#!/bin/sh
LABEL=local.brother-scanner
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Library/Application Support/BrotherScanner"
echo "Removed."
