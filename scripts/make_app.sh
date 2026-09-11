#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
APP="dist/SSH Tunnel.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SSHTunnel "$APP/Contents/MacOS/SSH Tunnel"
BUNDLE=.build/release/SSHTunnel_SSHTunnel.bundle
[ -d "$BUNDLE" ] && cp -R "$BUNDLE" "$APP/Contents/Resources/"
for loc in en zh-Hans; do
  mkdir -p "$APP/Contents/Resources/$loc.lproj"
  name="SSH Tunnel"; [ "$loc" = "zh-Hans" ] && name="SSH隧道"
  printf 'CFBundleDisplayName = "%s";\nCFBundleName = "%s";\n' "$name" "$name" \
    > "$APP/Contents/Resources/$loc.lproj/InfoPlist.strings"
done
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>SSH Tunnel</string>
  <key>CFBundleIdentifier</key><string>io.github.qianwch.sshtunnel</string>
  <key>CFBundleName</key><string>SSH Tunnel</string>
  <key>CFBundleDisplayName</key><string>SSH Tunnel</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>
    <string>en</string>
    <string>zh-Hans</string>
  </array>
  <key>NSHumanReadableCopyright</key><string>© 2026 qianwch</string>
</dict></plist>
PLIST
# CI releases inject the version via the VERSION env var (e.g. VERSION=1.0.1)
if [ -n "${VERSION:-}" ]; then
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
fi
codesign --force -s - "$APP"
echo "Built: $APP"
