#!/bin/bash
# Build Airflow.app — a normal double-clickable Mac app bundle.
set -e
cd "$(dirname "$0")"

CONF=${1:-release}
swift build --product Airflow -c "$CONF"
BIN=$(swift build --product Airflow -c "$CONF" --show-bin-path)/Airflow

APP="$HOME/Applications/Airflow.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Airflow"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>Airflow</string>
    <key>CFBundleDisplayName</key>       <string>Airflow</string>
    <key>CFBundleIdentifier</key>        <string>org.stuhi.airflow</string>
    <key>CFBundleExecutable</key>        <string>Airflow</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key>           <string>1</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <key>NSHighResolutionCapable</key>   <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
    <key>CFBundleIconFile</key>          <string>AppIcon</string>
</dict>
</plist>
PLIST

# ad-hoc sign so Gatekeeper and Metal are happy
codesign --force --deep --sign - "$APP" 2>/dev/null || true

echo "built $APP"
