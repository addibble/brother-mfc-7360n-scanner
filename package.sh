#!/bin/sh
# Builds build/BrotherScanner.pkg, which installs for every user of a Mac.
#   APP_IDENTITY="Developer ID Application: ..."  PKG_IDENTITY="Developer ID Installer: ..."
#   NOTARY_PROFILE=name   (from: xcrun notarytool store-credentials name)
# Without these the package works, but macOS makes you approve it in System Settings.
set -eu
cd "$(dirname "$0")"
make build/brother-scanner
ROOT=build/pkgroot; DIR="$ROOT/Library/Application Support/BrotherScanner"; APP="$DIR/Brother Scanner.app"
rm -rf "$ROOT"; mkdir -p "$APP/Contents/MacOS" "$ROOT/Library/LaunchAgents"
cp Support/Info.plist "$APP/Contents/"; cp build/brother-scanner "$APP/Contents/MacOS/"
cp Support/uninstall-pkg.sh "$DIR/uninstall.sh"
chmod +x "$DIR/uninstall.sh" Support/scripts/*
if [ -n "${APP_IDENTITY:-}" ]; then codesign --force --options runtime --timestamp --sign "$APP_IDENTITY" "$APP"
else codesign --force --sign - "$APP"; fi
cat > "$ROOT/Library/LaunchAgents/local.brother-scanner.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>local.brother-scanner</string>
	<key>ProgramArguments</key><array><string>/Library/Application Support/BrotherScanner/Brother Scanner.app/Contents/MacOS/brother-scanner</string></array>
	<key>AssociatedBundleIdentifiers</key><string>local.brother-scanner</string>
	<key>LimitLoadToSessionType</key><string>Aqua</string>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
# Without this, Installer may "relocate" the app onto another copy it finds.
pkgbuild --analyze --root "$ROOT" build/components.plist >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO build/components.plist
pkgbuild --root "$ROOT" --component-plist build/components.plist --scripts Support/scripts --identifier local.brother-scanner \
  --version 1.0 --ownership recommended --min-os-version 13.0 build/component.pkg >/dev/null
cat > build/distribution.xml <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>Brother MFC-7360N Scanner</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
  <domains enable_localSystem="true" enable_currentUserHome="false" enable_anywhere="false"/>
  <volume-check><allowed-os-versions><os-version min="13.0"/></allowed-os-versions></volume-check>
  <choices-outline><line choice="main"/></choices-outline>
  <choice id="main"><pkg-ref id="local.brother-scanner"/></choice>
  <pkg-ref id="local.brother-scanner">component.pkg</pkg-ref>
</installer-gui-script>
EOF
set -- --distribution build/distribution.xml --package-path build
[ -z "${PKG_IDENTITY:-}" ] || set -- "$@" --sign "$PKG_IDENTITY"
productbuild "$@" build/BrotherScanner.pkg >/dev/null
if [ -n "${NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit build/BrotherScanner.pkg --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple build/BrotherScanner.pkg
fi
echo "Built build/BrotherScanner.pkg"
