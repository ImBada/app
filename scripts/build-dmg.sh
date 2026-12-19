#!/bin/bash
set -euo pipefail

usage() {
  echo 'Usage: scripts/build-dmg.sh [--derived-data PATH] [--app PATH] [--output PATH]'
  echo 'Builds and signs Release, or signs and packages the supplied app without rebuilding.'
}

SCHEME="VJDeck"
DMG_OUT="$(pwd)/VJDeck.dmg"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
derived_data="$repo_root/build/DerivedData"
APP_PATH=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --derived-data|--app|--output)
      [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 64; }
      case "$1" in
        --derived-data) derived_data="$2" ;;
        --app) APP_PATH="$2" ;;
        --output) DMG_OUT="$2" ;;
      esac
      shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
done

if [[ -z "$APP_PATH" ]]; then
  echo "Building $SCHEME (Release)..."
  xcodebuild -project "$repo_root/VJDeck.xcodeproj" -scheme "$SCHEME" -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" build -quiet
  APP_PATH="$derived_data/Build/Products/Release/$SCHEME.app"
fi

if [ ! -d "$APP_PATH" ]; then
  echo "Error: $APP_PATH not found"
  exit 1
fi

# A strongly linked macOS 27 framework would stop the app from launching on older systems.
"$repo_root/scripts/check-weak-frameworks.sh" "$APP_PATH"

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

# Web Browser helpers enter the Chromium sandbox through this library and exit without it, and
# Chromium then aborts the app. Re-signing would seal a bundle without it, so check before signing.
CEF_SANDBOX_LIB="$APP_PATH/Contents/Frameworks/Chromium Embedded Framework.framework/Libraries/libcef_sandbox.dylib"
if [ ! -f "$CEF_SANDBOX_LIB" ]; then
  echo "Error: missing ${CEF_SANDBOX_LIB#"$APP_PATH"/}" >&2
  exit 1
fi
# The re-sign below seals this dylib as a resource (its hash only) without checking it is loadable
# code, so check its own signature: an unsigned or damaged copy fails dlopen in every helper.
if ! codesign --verify --strict "$CEF_SANDBOX_LIB"; then
  echo "Error: invalid code signature: ${CEF_SANDBOX_LIB#"$APP_PATH"/}" >&2
  exit 1
fi

echo "Re-signing bundle (ad-hoc)..."
codesign --force --deep --sign - "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"

# The app seal only hashes yt-dlp's onedir runtime in Contents/Resources; --deep neither signs nor
# checks its Mach-O files, so check each one's own (upstream ad-hoc) signature. Each is checked
# from a copy because codesign judges files inside the runtime's Python.framework folder as part
# of a bundle, and the release zip flattens that framework's symlinks into plain copies.
YT_DLP_RUNTIME="$APP_PATH/Contents/Resources/yt-dlp"
if [ -d "$YT_DLP_RUNTIME" ]; then
  mkdir "$TEMP_DIR/signature-check"
  checked=0
  while IFS= read -r macho; do
    cp "$macho" "$TEMP_DIR/signature-check/macho"
    if ! codesign --verify --strict "$TEMP_DIR/signature-check/macho"; then
      echo "Error: invalid code signature: ${macho#"$APP_PATH"/}" >&2
      exit 1
    fi
    checked=$((checked + 1))
  done < <(find "$YT_DLP_RUNTIME" -type f -print0 | xargs -0 file --no-pad \
    | grep -v '(for architecture' | grep ': Mach-O' | sed 's/: Mach-O.*//')
  rm -rf "$TEMP_DIR/signature-check"
  if [ "$checked" -eq 0 ]; then
    echo "Error: no Mach-O files found in $YT_DLP_RUNTIME" >&2
    exit 1
  fi
  echo "Verified $checked yt-dlp Mach-O signatures"
fi

echo "Packaging DMG..."
mkdir -p "$(dirname "$DMG_OUT")"
ditto "$APP_PATH" "$TEMP_DIR/$SCHEME.app"
ln -s /Applications "$TEMP_DIR/Applications"
hdiutil create -volname "$SCHEME" -srcfolder "$TEMP_DIR" -ov -format UDZO "$DMG_OUT" -quiet

SIZE=$(du -h "$DMG_OUT" | cut -f1 | xargs)
echo "Done: $DMG_OUT ($SIZE)"
