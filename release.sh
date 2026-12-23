#!/bin/bash
# Builds build/Peel-<version>.dmg.
#   ./release.sh             signed for this Mac only, to check the installer
#   ./release.sh --notarize  for sharing: signed with a Developer ID and checked by Apple
#   ./release.sh --finish    carry on waiting for Apple's check if --notarize gave up
# --notarize uses the Apple Developer account you're signed in to in Xcode. There are no passwords to set up.
# The first time, Xcode creates the Developer ID certificate on that account.
set -euo pipefail
cd "$(dirname "$0")"
TEAM="${TEAM_ID:-74ZJ8NCVPZ}"
APP="build/Peel.app"
VERSION=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
DMG="build/Peel-$VERSION.dmg"
ARCHIVE=build/Peel.xcarchive EXPORT=build/export OPTIONS=build/export.plist

if [ "${1:-}" = --notarize ]; then
  SIGN_IDENTITY="Apple Development" ./build.sh
  # Xcode signs and notarizes archives, so wrap the app in one.
  rm -rf "$ARCHIVE" "$EXPORT"
  mkdir -p "$ARCHIVE/Products/Applications"
  ditto "$APP" "$ARCHIVE/Products/Applications/Peel.app"
  cat > "$ARCHIVE/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>ApplicationProperties</key><dict>
<key>ApplicationPath</key><string>Applications/Peel.app</string>
<key>Architectures</key><array><string>arm64</string><string>x86_64</string></array>
<key>CFBundleIdentifier</key><string>$(plutil -extract CFBundleIdentifier raw Resources/Info.plist)</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$(plutil -extract CFBundleVersion raw Resources/Info.plist)</string>
<key>SigningIdentity</key><string>Apple Development</string>
<key>Team</key><string>$TEAM</string>
</dict>
<key>ArchiveVersion</key><integer>2</integer>
<key>CreationDate</key><date>$(date -u +%Y-%m-%dT%H:%M:%SZ)</date>
<key>Name</key><string>Peel</string>
<key>SchemeName</key><string>Peel</string>
</dict></plist>
EOF
  cat > "$OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>method</key><string>developer-id</string>
<key>destination</key><string>upload</string>
<key>signingStyle</key><string>automatic</string>
<key>teamID</key><string>$TEAM</string>
</dict></plist>
EOF
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" -exportOptionsPlist "$OPTIONS" -allowProvisioningUpdates
fi

if [ "${1:-}" = --notarize ] || [ "${1:-}" = --finish ]; then
  # Usually minutes, but a new developer account's first check can take hours.
  echo "Waiting for Apple…"
  for _ in $(seq 40); do
    xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$EXPORT" >/dev/null 2>&1 && break
    sleep 15
  done
  if [ ! -d "$EXPORT/Peel.app" ]; then
    echo "Apple hasn't approved it yet. Keep $ARCHIVE and run ./release.sh --finish later." >&2
    exit 1
  fi
  xcrun stapler validate "$EXPORT/Peel.app"
  rm -rf "$APP"
  ditto "$EXPORT/Peel.app" "$APP"
else
  ./build.sh
fi

# The app next to a shortcut to Applications. dmg-layout is the Finder window's saved look.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Peel.app"
ln -s /Applications "$STAGE/Applications"
[ -f Resources/dmg-layout ] && cp Resources/dmg-layout "$STAGE/.DS_Store"
rm -f "$DMG"
hdiutil create -quiet -volname "Peel" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
echo "Built $DMG"
spctl --assess --type execute -v "$APP" 2>&1 || echo "NOT NOTARIZED: other Macs will block it. Run ./release.sh --notarize"
