#!/bin/bash
set -euo pipefail

usage() {
  echo 'Usage: scripts/build-dmg.sh [--arch arm64|x86_64] [--derived-data PATH] [--app PATH] [--output PATH]'
  echo 'Builds and signs Release, or signs and packages the supplied app without rebuilding.'
  echo '--arch x86_64 makes the separate Intel app (no Web Browser or CEF); the default is Apple silicon.'
}

SCHEME="VJDeck"
DMG_OUT="$(pwd)/VJDeck.dmg"
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
derived_data="$repo_root/build/DerivedData"
APP_PATH=""
ARCH="arm64"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch|--derived-data|--app|--output)
      [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 64; }
      case "$1" in
        --arch)
          [[ "$2" == arm64 || "$2" == x86_64 ]] || { usage >&2; exit 64; }
          ARCH="$2" ;;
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
  echo "Building $SCHEME (Release, $ARCH)..."
  if [[ "$ARCH" == arm64 ]]; then
    xcodebuild -project "$repo_root/VJDeck.xcodeproj" -scheme "$SCHEME" -configuration Release \
      -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" build -quiet
  else
    # The project builds arm64 only; the Intel app is its own x86_64 build, not universal.
    xcodebuild -project "$repo_root/VJDeck.xcodeproj" -scheme "$SCHEME" -configuration Release \
      -destination 'generic/platform=macOS' -derivedDataPath "$derived_data" \
      ARCHS=x86_64 ONLY_ACTIVE_ARCH=NO build -quiet
  fi
  APP_PATH="$derived_data/Build/Products/Release/$SCHEME.app"
fi

if [ ! -d "$APP_PATH" ]; then
  echo "Error: $APP_PATH not found"
  exit 1
fi

# A strongly linked macOS 27 framework would stop the app from launching on older systems.
"$repo_root/scripts/check-weak-frameworks.sh" "$APP_PATH"

# The updater refuses an app for the other kind of Mac, so a wrong slice would only fail later.
EXECUTABLE_ARCHS="$(lipo -archs "$APP_PATH/Contents/MacOS/$SCHEME" 2>/dev/null || true)"
if [[ "$EXECUTABLE_ARCHS" != "$ARCH" ]]; then
  echo "Error: $SCHEME executable is '${EXECUTABLE_ARCHS:-unreadable}', expected $ARCH only" >&2
  exit 1
fi
# A missing FFmpeg or Deno would only fail on use, and a missing update helper on the next update.
for item in Contents/Frameworks/{libavcodec,libavfilter,libavformat,libavutil,libswresample,libswscale}.dylib \
  Contents/Resources/ffmpeg Contents/Helpers/deno Contents/Helpers/VJDeckUpdateSwap; do
  if [ ! -f "$APP_PATH/$item" ] || { [[ "$item" != *.dylib ]] && [ ! -x "$APP_PATH/$item" ]; }; then
    echo "Error: the app is missing $item (or it is not executable)" >&2
    exit 1
  fi
done
# So must the code it loads and runs: an Apple silicon FFmpeg or Deno in the Intel app fails on use.
for item in "$APP_PATH"/Contents/Frameworks/*.dylib "$APP_PATH"/Contents/Helpers/* "$APP_PATH/Contents/Resources/ffmpeg"; do
  [ -f "$item" ] || continue
  item_archs="$(lipo -archs "$item" 2>/dev/null || true)"
  if [[ " $item_archs " != *" $ARCH "* ]]; then
    echo "Error: ${item#"$APP_PATH"/} has no $ARCH code ('${item_archs:-unreadable}')" >&2
    exit 1
  fi
done

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

CEF_FRAMEWORK="$APP_PATH/Contents/Frameworks/Chromium Embedded Framework.framework"
if [[ "$ARCH" == x86_64 ]]; then
  # The Intel app has no Web Browser, so no Chromium (WebBrowserFeature).
  if [ -e "$CEF_FRAMEWORK" ] || compgen -G "$APP_PATH/Contents/Frameworks/VJDeck Helper*.app" >/dev/null; then
    echo "Error: the Intel app must not contain Chromium Embedded Framework or its helpers" >&2
    exit 1
  fi
else
  # Web Browser helpers enter the Chromium sandbox through this library and exit without it, and
  # Chromium then aborts the app. Re-signing would seal a bundle without it, so check before signing.
  CEF_SANDBOX_LIB="$CEF_FRAMEWORK/Libraries/libcef_sandbox.dylib"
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
fi

# Deno keeps Deno Land's signature: the app seals its CDHash, so the updater can download Deno
# from Deno's own release (scripts/release.sh). --deep would re-sign it, so set it aside, re-sign
# everything else, put it back, and re-sign the app bundle alone to seal the original.
DENO="$APP_PATH/Contents/Helpers/deno"
if codesign -dv "$DENO" 2>&1 | grep -qx 'Signature=adhoc' || ! codesign --verify --strict "$DENO"; then
  echo "Error: Contents/Helpers/deno must keep Deno's own signature" >&2
  exit 1
fi
# Not in TEMP_DIR itself: that folder becomes the DMG.
mkdir "$TEMP_DIR/signed-deno"
cp -p "$DENO" "$TEMP_DIR/signed-deno/deno"

echo "Re-signing bundle (ad-hoc)..."
codesign --force --deep --sign - "$APP_PATH"
cp -p "$TEMP_DIR/signed-deno/deno" "$DENO"
rm -rf "$TEMP_DIR/signed-deno"
codesign --force --sign - "$APP_PATH"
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
