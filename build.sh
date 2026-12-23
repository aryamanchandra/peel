#!/bin/bash
# Builds build/Peel.app (ad-hoc signed, local use only), with the Finder Quick Look extension inside it.
# "./build.sh install" also copies it to /Applications (or a folder you name) and turns the extension on.
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Peel.app"
EXT="$APP/Contents/PlugIns/PeelQuickLook.appex"
FLAGS=(-O -swift-version 5 -target arm64-apple-macosx14.0 -I CArchive)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$EXT/Contents/MacOS"
swiftc "${FLAGS[@]}" -module-name Peel *.swift -o "$APP/Contents/MacOS/Peel"
# An extension has no main of its own: the system's entry point loads PreviewController.
swiftc "${FLAGS[@]}" -module-name PeelQuickLook -parse-as-library -application-extension \
    -Xlinker -e -Xlinker _NSExtensionMain Archive.swift Browser.swift QuickLook/PreviewController.swift \
    -o "$EXT/Contents/MacOS/PeelQuickLook"
cp Info.plist "$APP/Contents/"
cp QuickLook/Info.plist "$EXT/Contents/"
cp AppIcon.icns "$APP/Contents/Resources/"
# macOS only loads Quick Look extensions that are sandboxed.
codesign --force --sign - --entitlements QuickLook/PeelQuickLook.entitlements "$EXT"
codesign --force --sign - "$APP"
echo "Built $APP"

if [ "${1:-}" = install ]; then
    DEST="${2:-/Applications}/Peel.app"
    pluginkit -r "$PWD/$EXT" 2>/dev/null || true # so Finder doesn't use the build folder's copy
    rm -rf "$DEST"
    ditto "$APP" "$DEST"
    # Opening the app would register the extension eventually; this does it now.
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
    pluginkit -a "$DEST/Contents/PlugIns/PeelQuickLook.appex"
    qlmanage -r >/dev/null 2>&1
    echo "Installed $DEST"
fi
