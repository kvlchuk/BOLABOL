#!/usr/bin/env bash
# Packs an already-built dist/Bolabol.app into dist/BOLABOL.dmg.
#
# The DMG carries the compiled app, so a target Mac needs nothing installed:
# no Swift toolchain, no Xcode, no build steps. Only the app's own model files
# are fetched at runtime (Settings > Local models > Download).
#
# Usage: ./script/make_dmg.sh [path/to/Bolabol.app]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="${1:-$DIST_DIR/Bolabol.app}"
OUTPUT_DMG="$DIST_DIR/BOLABOL.dmg"
VOLNAME="Bolabol"

[[ -d "$APP_BUNDLE/Contents/MacOS" ]] || {
  echo "error: app bundle not found at $APP_BUNDLE (run ./script/package_local.sh first)" >&2
  exit 1
}

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo '?')"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo '?')"

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
/usr/bin/ditto "$APP_BUNDLE" "$STAGING/$VOLNAME.app"
ln -s /Applications "$STAGING/Applications"

# Instructions sit next to the app in the disk image, so whoever opens the
# DMG sees how to get past Gatekeeper without hunting for a README.
if [[ -f "$ROOT_DIR/INSTALL-RU.md" ]]; then
  cp "$ROOT_DIR/INSTALL-RU.md" "$STAGING/Инструкция.txt"
fi

rm -f "$OUTPUT_DMG" "$DIST_DIR/temp.dmg"
hdiutil create -fs HFS+ -srcfolder "$STAGING" -volname "$VOLNAME" -format UDRW \
  "$DIST_DIR/temp.dmg" >/dev/null
hdiutil convert "$DIST_DIR/temp.dmg" -format UDZO -imagekey zlib-level=9 -o "$OUTPUT_DMG" >/dev/null
rm -f "$DIST_DIR/temp.dmg"

echo "DMG: $OUTPUT_DMG"
echo "     app version $VERSION (build $BUILD), $(du -h "$OUTPUT_DMG" | cut -f1)"
shasum -a 256 "$OUTPUT_DMG"