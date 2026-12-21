#!/bin/bash
# Builds dist/MirrorDesk.dmg: a universal app and an Applications shortcut to drag it onto.
set -euo pipefail
cd "$(dirname "$0")/.."

UNIVERSAL=1 ./scripts/build-app.sh
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
cp -R dist/MirrorDesk.app "$staging/"
ln -s /Applications "$staging/Applications"
rm -f dist/MirrorDesk.dmg
hdiutil create -volname MirrorDesk -srcfolder "$staging" -fs HFS+ -format UDZO -imagekey zlib-level=9 \
    -ov dist/MirrorDesk.dmg >/dev/null
codesign --force --sign "${SIGN_IDENTITY:--}" dist/MirrorDesk.dmg
echo "Built dist/MirrorDesk.dmg ($(du -h dist/MirrorDesk.dmg | cut -f1))"
shasum -a 256 dist/MirrorDesk.dmg
