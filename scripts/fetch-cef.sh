#!/bin/bash
set -euo pipefail

# Download and extract OBS Project's prebuilt macOS arm64 Chromium Embedded Framework (CEF)
# into .cef/ for embedding in VJDeck.app. Mirrors the pattern used by scripts/fetch-web-tools.sh.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CEF_DIR="$PROJECT_DIR/.cef"
VERIFY_ONLY=0
FROM_DIST=""

usage() {
    echo "Usage: $0 [--verify-only | --from-dist <cef_binary_..._minimal dir>]" >&2
    exit 64
}
case "$#:${1:-}" in
    0:) ;;
    1:--verify-only) VERIFY_ONLY=1 ;;
    2:--from-dist) FROM_DIST="$2" ;;
    *) usage ;;
esac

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
# A CEF installed with --from-dist (a local build, e.g. from vjdeck/cef) is marked "local:<CEF version>".
LOCAL_MARKER_PREFIX="local:"

has_files() {
    [ -d "$CEF_DIR/Release/Chromium Embedded Framework.framework" ] \
        && [ -f "$CEF_DIR/Release/Chromium Embedded Framework.framework/Libraries/libcef_sandbox.dylib" ] \
        && [ -f "$CEF_DIR/build/libcef_dll_wrapper/Release/libcef_dll_wrapper.a" ] \
        && [ -f "$CEF_DIR/include/cef_app.h" ] \
        && [ -f "$CEF_DIR/include/cef_sandbox_mac.h" ] \
        && [ -f "$CEF_DIR/include/cef_version.h" ]
}

is_installed() {
    [ -f "$MARKER_FILE" ] && [ "$(cat "$MARKER_FILE")" = "${CEF_VERSION}_v${CEF_REVISION}" ] && has_files
}

is_local_installed() {
    [ -f "$MARKER_FILE" ] && [[ "$(cat "$MARKER_FILE")" == "$LOCAL_MARKER_PREFIX"* ]] && has_files
}

# Installs a local CEF binary distribution (make_distrib --minimal output) and builds
# libcef_dll_wrapper (Release, arm64) from its sources, matching the OBS tarball layout.
install_from_dist() {
    local dist="$1" version build_dir
    [ -d "$dist/Release/Chromium Embedded Framework.framework" ] && [ -f "$dist/include/cef_version.h" ] \
        && [ -d "$dist/libcef_dll" ] && [ -f "$dist/CMakeLists.txt" ] \
        || { echo "ERROR: $dist is not a CEF binary distribution" >&2; exit 1; }
    version="$(sed -n 's/^#define CEF_VERSION "\(.*\)"$/\1/p' "$dist/include/cef_version.h")"
    [ -n "$version" ] || { echo "ERROR: no CEF_VERSION in $dist/include/cef_version.h" >&2; exit 1; }
    command -v cmake > /dev/null && command -v ninja > /dev/null \
        || { echo "ERROR: cmake and ninja are required to build libcef_dll_wrapper" >&2; exit 1; }

    echo "=== Installing local CEF ${version} into .cef/ ==="
    mkdir -p "$CEF_DIR"
    rm -f "$MARKER_FILE"
    rm -rf "$CEF_DIR/Release" "$CEF_DIR/build" "$CEF_DIR/include" "$CEF_DIR/libcef_dll" "$CEF_DIR/cmake"
    for item in Release include libcef_dll cmake CMakeLists.txt LICENSE.txt CREDITS.html README.txt; do
        [ -e "$dist/$item" ] && rsync -a "$dist/$item" "$CEF_DIR/"
    done
    # make_distrib ships a flat framework; Xcode's embed step and codesign need the versioned
    # layout (Versions/A + symlinks) that the OBS tarball has.
    local fw="$CEF_DIR/Release/Chromium Embedded Framework.framework" name
    if [ ! -d "$fw/Versions" ]; then
        mkdir -p "$fw/Versions/A"
        for name in "Chromium Embedded Framework" Libraries Resources; do
            mv "$fw/$name" "$fw/Versions/A/"
            ln -s "Versions/Current/$name" "$fw/$name"
        done
        ln -s A "$fw/Versions/Current"
    fi

    echo "=== Building libcef_dll_wrapper (Release, arm64) ==="
    build_dir="$CEF_DIR/build/cmake"
    cmake -S "$CEF_DIR" -B "$build_dir" -G Ninja -DCMAKE_BUILD_TYPE=Release -DPROJECT_ARCH=arm64 > /dev/null
    cmake --build "$build_dir" --target libcef_dll_wrapper
    mkdir -p "$CEF_DIR/build/libcef_dll_wrapper/Release"
    cp "$build_dir/libcef_dll_wrapper/libcef_dll_wrapper.a" "$CEF_DIR/build/libcef_dll_wrapper/Release/"
    echo "${LOCAL_MARKER_PREFIX}${version}" > "$MARKER_FILE"

    is_local_installed || { echo "ERROR: local CEF install incomplete in $CEF_DIR" >&2; exit 1; }
    echo "=== Local CEF ${version} ready in .cef/ (run scripts/update-psl.sh if its Chromium version changed) ==="
}

if [ -n "$FROM_DIST" ]; then
    install_from_dist "$FROM_DIST"
    exit 0
fi

if is_local_installed; then
    echo "=== Using local CEF $(cat "$MARKER_FILE" | sed "s/^$LOCAL_MARKER_PREFIX//") in .cef/ (not the pinned OBS CEF ${CEF_VERSION}) ==="
    exit 0
fi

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
