#!/bin/sh
# usage: sudo "/Library/Application Support/BrotherScanner/uninstall.sh"
[ "$(id -u)" = 0 ] || { echo "Run this with sudo." >&2; exit 1; }
LABEL=local.brother-scanner
launchctl bootout "gui/$(stat -f %u /dev/console)/$LABEL" 2>/dev/null
rm -f "/Library/LaunchAgents/$LABEL.plist"
rm -rf "/Library/Application Support/BrotherScanner"
pkgutil --forget "$LABEL" >/dev/null 2>&1
echo "Removed."
