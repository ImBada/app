#!/bin/bash
set -euo pipefail

# Prepare a clean checkout for XcodeGen and verify the checked-in libraries.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--verify-only" ]; }; then
    echo "Usage: $0 [--verify-only]" >&2
    exit 64
fi

if [ "$(uname -m)" != "arm64" ]; then
    echo "ERROR: VJDeck's checked-in FFmpeg libraries and Deno helper require Apple Silicon (arm64)." >&2
    exit 1
fi

for dependency in \
    Frameworks/FFmpeg/bin/ffmpeg \
    Frameworks/FFmpeg/lib/libavcodec.dylib \
    Frameworks/FFmpeg/lib/libavformat.dylib \
    Frameworks/FFmpeg/lib/libavfilter.dylib \
    Frameworks/FFmpeg/lib/libavutil.dylib \
    Frameworks/FFmpeg/lib/libswresample.dylib \
    Frameworks/FFmpeg/lib/libswscale.dylib \
    Frameworks/Syphon.framework/Syphon; do
    if [ ! -f "$PROJECT_DIR/$dependency" ]; then
        echo "ERROR: missing checked-in dependency: $dependency" >&2
        exit 1
    fi
done

verify_notice() {
    local path="$1"
    local expected="$2"
    local actual
    if [ ! -f "$PROJECT_DIR/$path" ]; then
        echo "ERROR: missing source notice: $path" >&2
        exit 1
    fi
    actual="$(shasum -a 256 "$PROJECT_DIR/$path" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
        echo "ERROR: source notice checksum mismatch: $path" >&2
        exit 1
    fi
}

verify_notice Notices/FFmpeg-LGPL-2.1.txt 246041b6ecf9bc32d718a62c57877c78b5eb397b6467e74ed7ae2626ab189c30
verify_notice Notices/dav1d-BSD-2-Clause.txt dd92c3c2247c5651606fc23a5e2d6a1ebc5ace9a3e49cbde0e12f05ad1cb1ee5
verify_notice Notices/Syphon-BSD.txt 2d488394b367687709bc453601f423271d82d4b4d00354ade6b1d9e489aefaee
verify_notice Notices/PublicSuffixList-MPL-2.0.txt 3f3d9e0024b1921b067d6f7f88deb4a60cbe7a78e76c64e3f1d7fc3b779b9d04
# Chromium 150.0.7871.287's copy of the list: update it together with CEF (scripts/fetch-cef.sh).
verify_notice Resources/PublicSuffix/effective_tld_names.dat 4155611645690529d1bbea0cfe653b0c45f63b028e0ba039de29a97edc3204ca

"$SCRIPT_DIR/fetch-web-tools.sh" "$@"
"$SCRIPT_DIR/fetch-cef.sh" "$@"
echo "=== VJDeck bootstrap verified; run xcodegen generate ==="
