#!/bin/bash
# Builds build/Peel.app for Apple silicon and Intel, with the Finder Quick Look extension inside it.
#   ./build.sh                                    signed for this Mac only
#   ./build.sh install [folder]                   also copies it to /Applications and turns the extension on
#   SIGN_IDENTITY="Apple Development" ./build.sh  signed with your certificate
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Peel.app"
EXT="$APP/Contents/PlugIns/PeelQuickLook.appex"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$EXT/Contents/MacOS"
for arch in arm64 x86_64; do
    FLAGS=(-O -swift-version 5 -target "$arch-apple-macosx14.0" -I CArchive)
    swiftc "${FLAGS[@]}" -module-name Peel *.swift -o "build/Peel-$arch" &
    pids+=($!)
    # An extension has no main of its own: the system's entry point loads PreviewController.
    swiftc "${FLAGS[@]}" -module-name PeelQuickLook -parse-as-library -application-extension \
        -Xlinker -e -Xlinker _NSExtensionMain Archive.swift Browser.swift PreviewPane.swift Welcome.swift QuickLook/PreviewController.swift \
        -o "build/PeelQuickLook-$arch" &
    pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
lipo -create build/Peel-{arm64,x86_64} -output "$APP/Contents/MacOS/Peel"
lipo -create build/PeelQuickLook-{arm64,x86_64} -output "$EXT/Contents/MacOS/PeelQuickLook"
rm build/Peel{,QuickLook}-{arm64,x86_64}
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp QuickLook/Info.plist "$EXT/Contents/"
SIGN=(--force --options runtime --sign "${SIGN_IDENTITY:--}")
[ -z "${SIGN_IDENTITY:-}" ] || SIGN+=(--timestamp)
# macOS only loads Quick Look extensions that are sandboxed.
codesign "${SIGN[@]}" --entitlements QuickLook/PeelQuickLook.entitlements "$EXT"
codesign "${SIGN[@]}" "$APP"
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
