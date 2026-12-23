#!/bin/sh
# Installs for the current user only; no administrator rights needed.
set -eu
cd "$(dirname "$0")"
make build/brother-scanner
LABEL=local.brother-scanner
APP="$HOME/Library/Application Support/BrotherScanner/Brother Scanner.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
mkdir -p "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp build/brother-scanner "$APP/Contents/MacOS/brother-scanner"
# "-" is ad-hoc. A real identity keeps the Local Network permission across rebuilds.
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key><array><string>$APP/Contents/MacOS/brother-scanner</string></array>
	<key>AssociatedBundleIdentifiers</key><string>$LABEL</string>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
# bootout finishes asynchronously, so bootstrap can briefly fail
n=0
until launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; do
  n=$((n + 1)); [ $n -lt 10 ] || { echo "could not start the service" >&2; exit 1; }; sleep 0.5
done
echo "Installed. If macOS asks, allow \"Brother Scanner\" to use the local network."
