#!/bin/bash
# Builds dist/MirrorDesk.app
set -euo pipefail
cd "$(dirname "$0")/.."

# UNIVERSAL=1 builds for Apple Silicon and Intel (for releases); otherwise this Mac only.
if [ "${UNIVERSAL:-0}" = 1 ]; then
    swift build -c release --product MirrorDesk --arch arm64 --arch x86_64
    binary=.build/apple/Products/Release/MirrorDesk
else
    swift build -c release --product MirrorDesk
    binary=.build/release/MirrorDesk
fi
app=dist/MirrorDesk.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
cp Resources/scrcpy-server Resources/scrcpy-LICENSE.txt Resources/AppIcon.icns "$app/Contents/Resources/"
# Ad-hoc by default; set SIGN_IDENTITY to a real certificate to distribute the app.
codesign --force --sign "${SIGN_IDENTITY:--}" "$app"
echo "Built $app ($(du -sh "$app" | cut -f1))"
