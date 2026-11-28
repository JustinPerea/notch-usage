#!/bin/zsh
# Builds build/NotchUsage.app: swift build, bundle, ad-hoc sign.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/check-no-personal-data.sh
swift build -c release
APP=build/NotchUsage.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/NotchUsage "$APP/Contents/MacOS/NotchUsage"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.notchusage.app</string>
    <key>CFBundleName</key><string>NotchUsage</string>
    <key>CFBundleExecutable</key><string>NotchUsage</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSUIElement</key><true/>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"
echo "built $APP"
