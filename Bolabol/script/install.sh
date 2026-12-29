#!/usr/bin/env bash
# Install Bolabol.app into /Applications from a DMG (local path or latest private GitHub release).
set -euo pipefail

APP_NAME="Bolabol"
VOLUME_NAME="Bolabol"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
REPO="${BOLABOL_REPO:-kvlchuk/BOLABOL}"
DMG_PATTERN="${BOLABOL_DMG_PATTERN:-*.dmg}"
OPEN_AFTER=0
FROM_GITHUB=0
DMG_PATH=""
MOUNT_POINT=""
TMP_DIR=""

usage() {
  cat <<'USAGE'
Usage:
  ./script/install.sh /path/to/Bolabol.dmg [--open]
  ./script/install.sh --from-github [--open]

Options:
  --from-github   Download the DMG from the latest GitHub release of $REPO
                  (curl by default, gh when it is installed and authenticated)
  --open          Launch the installed app
  -h, --help      Show this help

Environment:
  INSTALL_DIR              Install destination (default: /Applications)
  BOLABOL_REPO         GitHub repo (default: Pavan-Gopa/Bolabol)
  BOLABOL_DMG_PATTERN  Release asset glob (default: Bolabol*.dmg)
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-github) FROM_GITHUB=1; shift ;;
    --open) OPEN_AFTER=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -n "$DMG_PATH" ]]; then
        echo "error: unexpected argument: $1" >&2
        exit 2
      fi
      DMG_PATH="$1"
      shift
      ;;
  esac
done

if [[ "$FROM_GITHUB" -eq 1 && -n "$DMG_PATH" ]]; then
  echo "error: pass either a DMG path or --from-github, not both" >&2
  exit 2
fi

if [[ "$FROM_GITHUB" -eq 0 && -z "$DMG_PATH" ]]; then
  usage >&2
  exit 2
fi

cleanup() {
  if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT" ]]; then
    hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null || true
  fi
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

if [[ "$FROM_GITHUB" -eq 1 ]]; then
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bolabol-install.XXXXXX")"
  echo "=== Downloading latest $DMG_PATTERN from $REPO ==="
  if command -v gh >/dev/null 2>&1; then
    gh release download -R "$REPO" -p "$DMG_PATTERN" -D "$TMP_DIR"
  else
    # Plain curl needs no login and, unlike a browser, leaves no
    # com.apple.quarantine attribute behind.
    ASSET_URL="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
      | grep -oE '"browser_download_url": *"[^"]+"' | head -n 1 | cut -d'"' -f4)"
    [[ -n "$ASSET_URL" ]] || {
      echo "error: no .dmg asset on the latest release of $REPO" >&2
      exit 1
    }
    echo "Downloading: $ASSET_URL"
    curl -fL --progress-bar -o "$TMP_DIR/BOLABOL.dmg" "$ASSET_URL"
  fi
  DMG_PATH="$(find "$TMP_DIR" -maxdepth 1 -type f -name '*.dmg' | sort | head -n 1)"
  if [[ -z "$DMG_PATH" || ! -f "$DMG_PATH" ]]; then
    echo "error: no DMG asset matched $DMG_PATTERN in the latest release of $REPO" >&2
    exit 1
  fi
  echo "Using: $DMG_PATH"
fi

if [[ ! -f "$DMG_PATH" ]]; then
  echo "error: DMG not found: $DMG_PATH" >&2
  exit 1
fi

echo "=== Attaching $DMG_PATH ==="
# Free a previous Bolabol volume if a prior install left it mounted.
if [[ -d "/Volumes/$VOLUME_NAME" ]]; then
  hdiutil detach "/Volumes/$VOLUME_NAME" -quiet 2>/dev/null || true
fi

ATTACH_OUTPUT="$(hdiutil attach "$DMG_PATH" -nobrowse -readonly 2>&1)" || {
  echo "error: hdiutil attach failed:" >&2
  printf '%s\n' "$ATTACH_OUTPUT" >&2
  exit 1
}

# Last path-looking field on lines that mention /Volumes (hdiutil table output).
MOUNT_POINT="$(printf '%s\n' "$ATTACH_OUTPUT" | grep -oE '/Volumes/[^[:space:]]+' | tail -n 1 || true)"

if [[ -z "$MOUNT_POINT" || ! -d "$MOUNT_POINT/$APP_NAME.app" ]]; then
  for candidate in "/Volumes/$VOLUME_NAME" /Volumes/Bolabol*; do
    if [[ -d "$candidate/$APP_NAME.app" ]]; then
      MOUNT_POINT="$candidate"
      break
    fi
  done
fi

if [[ -z "$MOUNT_POINT" || ! -d "$MOUNT_POINT/$APP_NAME.app" ]]; then
  echo "error: could not find $APP_NAME.app inside the DMG" >&2
  printf '%s\n' "$ATTACH_OUTPUT" >&2
  exit 1
fi

DEST="$INSTALL_DIR/$APP_NAME.app"
echo "=== Installing to $DEST ==="
mkdir -p "$INSTALL_DIR"
if [[ -d "$DEST" ]]; then
  rm -rf "$DEST"
fi
ditto "$MOUNT_POINT/$APP_NAME.app" "$DEST"

if [[ ! -x "$DEST/Contents/MacOS/Bolabol" ]]; then
  echo "warning: could not confirm executable Contents/MacOS/Bolabol" >&2
fi

# Builds are ad-hoc signed, not notarized. A browser download stamps the app
# with com.apple.quarantine and Gatekeeper then insists on right-click → Open;
# clearing the attribute makes a plain double-click work.
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

echo "=== Verifying signature (informational) ==="
codesign -dv --verbose=2 "$DEST" 2>&1 | sed -n '1,12p' || true
spctl -a -vv "$DEST" 2>&1 || true

echo "=== Installed: $DEST ==="
if [[ "$OPEN_AFTER" -eq 1 ]]; then
  open "$DEST"
fi
