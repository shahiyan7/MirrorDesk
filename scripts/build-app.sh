#!/bin/bash
# Builds dist/MirrorDesk.app
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product MirrorDesk
app=dist/MirrorDesk.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/MirrorDesk "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
cp Resources/scrcpy-server Resources/scrcpy-LICENSE.txt Resources/AppIcon.icns "$app/Contents/Resources/"
# Ad-hoc by default; set SIGN_IDENTITY to a real certificate to distribute the app.
codesign --force --sign "${SIGN_IDENTITY:--}" "$app"
echo "Built $app ($(du -sh "$app" | cut -f1))"
