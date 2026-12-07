#!/bin/bash
set -euo pipefail

# Download and extract OBS Project's prebuilt macOS arm64 Chromium Embedded Framework (CEF)
# into .cef/ for embedding in VJDeck.app. Mirrors the pattern used by scripts/fetch-web-tools.sh.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CEF_DIR="$PROJECT_DIR/.cef"
VERIFY_ONLY=0

if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--verify-only" ]; }; then
    echo "Usage: $0 [--verify-only]" >&2
    exit 64
fi
if [ "$#" -eq 1 ]; then
    VERIFY_ONLY=1
fi

if [ "$(uname -m)" != "arm64" ]; then
    echo "ERROR: OBS CEF prebuilt bundle requires Apple Silicon (arm64)." >&2
    exit 1
fi

CEF_VERSION="7871"
CEF_REVISION="2"
CEF_ARCHIVE="cef_binary_${CEF_VERSION}_macos_arm64_v${CEF_REVISION}.tar.xz"
CEF_URL="https://cdn-fastly.obsproject.com/downloads/${CEF_ARCHIVE}"
CEF_SHA256="f1693ef12b28df06bbd9ebf215c9fe2d84e3066c220b905e71dc033bd5b6fbfc"
MARKER_FILE="$CEF_DIR/.cef-version"

is_installed() {
    [ -f "$MARKER_FILE" ] \
        && [ "$(cat "$MARKER_FILE")" = "${CEF_VERSION}_v${CEF_REVISION}" ] \
        && [ -d "$CEF_DIR/Release/Chromium Embedded Framework.framework" ] \
        && [ -f "$CEF_DIR/Release/Chromium Embedded Framework.framework/Libraries/libcef_sandbox.dylib" ] \
        && [ -f "$CEF_DIR/build/libcef_dll_wrapper/Release/libcef_dll_wrapper.a" ] \
        && [ -f "$CEF_DIR/include/cef_app.h" ] \
        && [ -f "$CEF_DIR/include/cef_sandbox_mac.h" ] \
        && [ -f "$CEF_DIR/include/cef_version.h" ]
}

if is_installed; then
    echo "=== CEF ${CEF_VERSION} (v${CEF_REVISION}) already installed in .cef/ ==="
    exit 0
fi

if [ "$VERIFY_ONLY" -eq 1 ]; then
    echo "ERROR: CEF ${CEF_VERSION} (v${CEF_REVISION}) is missing in .cef/. Run scripts/fetch-cef.sh first." >&2
    exit 1
fi

mkdir -p "$CEF_DIR"
TMP_ARCHIVE="$CEF_DIR/${CEF_ARCHIVE}.tmp"
rm -f "$TMP_ARCHIVE"

echo "=== Downloading OBS CEF ${CEF_VERSION} (arm64 v${CEF_REVISION}) ==="
curl -L --fail --progress-bar "$CEF_URL" -o "$TMP_ARCHIVE"

ACTUAL_SHA256="$(shasum -a 256 "$TMP_ARCHIVE" | awk '{print $1}')"
if [ "$ACTUAL_SHA256" != "$CEF_SHA256" ]; then
    echo "ERROR: CEF SHA-256 mismatch!" >&2
    echo "  Expected: $CEF_SHA256" >&2
    echo "  Actual:   $ACTUAL_SHA256" >&2
    rm -f "$TMP_ARCHIVE"
    exit 1
fi

echo "=== Extracting CEF into .cef/ ==="
rm -rf "$CEF_DIR/Release" "$CEF_DIR/build" "$CEF_DIR/include" "$CEF_DIR/libcef_dll" "$CEF_DIR/cmake"
tar -xf "$TMP_ARCHIVE" -C "$CEF_DIR"
rm -f "$TMP_ARCHIVE"
echo "${CEF_VERSION}_v${CEF_REVISION}" > "$MARKER_FILE"

if ! is_installed; then
    echo "ERROR: CEF extraction incomplete in $CEF_DIR" >&2
    exit 1
fi

echo "=== CEF ${CEF_VERSION} (v${CEF_REVISION}) ready in .cef/ ==="
