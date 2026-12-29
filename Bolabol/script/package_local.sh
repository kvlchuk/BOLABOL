#!/usr/bin/env bash
# Packages dist/Bolabol.app with the open-source Swift toolchain (no Xcode).
#
# Differences from script/build_and_run.sh:
#   * uses the swift.org toolchain + Command Line Tools SDK
#   * Metal shader stubs stand in for the missing Metal toolchain; the real
#     mlx.metallib is copied from the installed app instead of being compiled
#   * Info.plist is cloned from the installed app so Sparkle/TCC settings
#     survive the swap, with the version bumped
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Bolabol"
SWIFT_PRODUCT_NAME="NativeBolabol"
WORKER_NAME="NativeBolabolPolishWorker"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
INSTALLED_APP="${INSTALLED_APP:-/Applications/$APP_NAME.app}"
APP_VERSION="${APP_VERSION:-1.1.4}"
APP_BUILD="${APP_BUILD:-$(date +%Y%m%d%H%M)}"

TOOLCHAIN_BIN="${TOOLCHAIN_BIN:-$HOME/Library/Developer/Toolchains/swift-6.4.4-RELEASE.xctoolchain/usr/bin}"
# Committed stubs, so a rebuild works on a fresh clone and after a reboot
# (/tmp used to be wiped, breaking the build until the stubs were recreated).
METAL_STUB_DIR="${METAL_STUB_DIR:-$ROOT_DIR/script/metal-stubs}"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"

export PATH="$METAL_STUB_DIR:$TOOLCHAIN_BIN:$PATH"

cd "$ROOT_DIR"

pkill -x "$APP_NAME" >/dev/null 2>&1 || true
pkill -x "$SWIFT_PRODUCT_NAME" >/dev/null 2>&1 || true
pkill -x "$WORKER_NAME" >/dev/null 2>&1 || true

./script/patch_build_deps.sh >/dev/null
./script/strip_previews.sh >/dev/null

swift build -c release --arch arm64 --product "$SWIFT_PRODUCT_NAME" --sdk "$SDK_PATH"
swift build -c release --arch arm64 --product "$WORKER_NAME" --sdk "$SDK_PATH"

BUILD_DIR="$(swift build -c release --arch arm64 --show-bin-path --sdk "$SDK_PATH" 2>/dev/null || echo "$ROOT_DIR/.build/out/Products/Release")"
if [[ ! -f "$BUILD_DIR/$SWIFT_PRODUCT_NAME" ]]; then
  BUILD_DIR="$ROOT_DIR/.build/out/Products/Release"
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Frameworks" "$APP_BUNDLE/Contents/Resources/Logos"

cp "$BUILD_DIR/$SWIFT_PRODUCT_NAME" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$BUILD_DIR/$WORKER_NAME" "$APP_BUNDLE/Contents/MacOS/$WORKER_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/$WORKER_NAME"

# Sparkle
SPARKLE_SRC="$BUILD_DIR/Sparkle.framework"
if [[ ! -d "$SPARKLE_SRC" ]]; then
  SPARKLE_SRC="$(find "$ROOT_DIR/.build/artifacts" -name "Sparkle.framework" -type d | grep macos-arm64 | head -n 1)"
fi
/usr/bin/ditto "$SPARKLE_SRC" "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null || true

# Metal shader library + Swift compatibility dylib come from the installed app
# (the CLT SDK has no Metal compiler to build them here).
for resource in mlx.metallib libswiftCompatibilitySpan.dylib; do
  for dir in MacOS Frameworks; do
    if [[ -f "$INSTALLED_APP/Contents/$dir/$resource" ]]; then
      cp "$INSTALLED_APP/Contents/$dir/$resource" "$APP_BUNDLE/Contents/$dir/$resource"
      break
    fi
  done
done

# Icons and logos
cp "$ROOT_DIR/Sources/NativeBolabol/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
for svg_name in BOLABOL_LOGO.svg BOLABOL_LOGO_Full.svg BOLABOL_Wordmark.svg BOLABOL_status_bar_icon.svg; do
  svg_src="$ROOT_DIR/Sources/NativeBolabol/Resources/Logos/$svg_name"
  [[ -f "$svg_src" ]] && cp "$svg_src" "$APP_BUNDLE/Contents/Resources/Logos/$svg_name"
done

# Info.plist: clone the installed one so Sparkle/TCC keys survive, bump version.
if [[ -f "$INSTALLED_APP/Contents/Info.plist" ]]; then
  cp "$INSTALLED_APP/Contents/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
else
  cp "$ROOT_DIR/Sources/NativeBolabol/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$APP_BUNDLE/Contents/Info.plist"

/usr/bin/codesign --force --deep --timestamp=none --sign - "$APP_BUNDLE"

echo "Packaged: $APP_BUNDLE ($APP_VERSION build $APP_BUILD)"