#!/bin/bash
set -euo pipefail

# Download VJDeck's FFmpeg build (shared libraries, ffmpeg CLI, headers) from a pinned
# vjdeck/ffmpeg release into .ffmpeg/<arch>/: arm64 for the Apple silicon app, x86_64 for the
# separate Intel app. Every build includes it. To change FFmpeg, publish a new release there
# (see its README) and update the tag and hashes below.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
FFMPEG_DIR="$PROJECT_DIR/.ffmpeg"
VERIFY_ONLY=0

case "$#:${1:-}" in
    0:) ;;
    1:--verify-only) VERIFY_ONLY=1 ;;
    *) echo "Usage: $0 [--verify-only]" >&2; exit 64 ;;
esac

# Tags are v<FFmpeg version>-r<n>; the assets are FFmpeg-<FFmpeg version>-<arch>.zip.
FFMPEG_RELEASE="v9.1-r1"
FFMPEG_ARM64_SHA256="525bc5f5e2c7c73430c112408cce971ae71c444a3cea0be1e8dede9daaa86a64"
FFMPEG_X86_64_SHA256="fd07eef15a37fcce866883d47b04f14c3628f4da1bd3bf2d8dc0f1ac7a3b490c"
FFMPEG_VERSION="${FFMPEG_RELEASE#v}"
FFMPEG_VERSION="${FFMPEG_VERSION%-r*}"
FFMPEG_RELEASE_URL="https://github.com/vjdeck/ffmpeg/releases/download/$FFMPEG_RELEASE"
LIBS=(libavcodec libavformat libavfilter libavutil libswresample libswscale)

# The libraries and CLI for this architecture, and every header the module map names.
has_files() {
    local dir="$1" arch="$2" file header
    for file in "${LIBS[@]/#/$dir/lib/}" "$dir/bin/ffmpeg"; do
        [[ "$file" == */bin/ffmpeg ]] || file="$file.dylib"
        [ -f "$file" ] && [ "$(lipo -archs "$file" 2>/dev/null)" = "$arch" ] || return 1
    done
    [ -x "$dir/bin/ffmpeg" ] && [ -f "$dir/include/module.modulemap" ] || return 1
    while read -r header; do
        [ -f "$dir/include/$header" ] || return 1
    done < <(sed -n 's/^ *header "\(.*\)"$/\1/p' "$dir/include/module.modulemap")
}

# The marker records the release and zip hash that the folder was extracted from, and the
# checksum list (made from that verified zip) catches any file changed or removed since.
is_installed() {
    local dir="$1" arch="$2" sha256="$3"
    [ -f "$dir/.ffmpeg-release" ] && [ "$(cat "$dir/.ffmpeg-release")" = "$FFMPEG_RELEASE $sha256" ] \
        && [ -s "$dir/.sha256sums" ] && (cd "$dir" && shasum -a 256 -c --quiet .sha256sums >/dev/null 2>&1) \
        && has_files "$dir" "$arch"
}

install_arch() {
    local arch="$1" sha256="$2"
    local dir="$FFMPEG_DIR/$arch"
    local asset="FFmpeg-$FFMPEG_VERSION-$arch.zip"
    if is_installed "$dir" "$arch" "$sha256"; then
        echo "=== FFmpeg $FFMPEG_RELEASE ($arch) already installed in .ffmpeg/$arch ==="
        return
    fi
    if [ "$VERIFY_ONLY" -eq 1 ]; then
        echo "ERROR: FFmpeg $FFMPEG_RELEASE ($arch) is missing or changed in .ffmpeg/$arch. Run scripts/fetch-ffmpeg.sh." >&2
        exit 1
    fi

    mkdir -p "$FFMPEG_DIR"
    local archive
    archive="$(mktemp "$FFMPEG_DIR/.$asset.XXXXXX")"
    echo "=== Downloading $asset ($FFMPEG_RELEASE) ==="
    if ! curl --fail --location --retry 3 --silent --show-error --output "$archive" "$FFMPEG_RELEASE_URL/$asset"; then
        rm -f "$archive"
        echo "ERROR: could not download $FFMPEG_RELEASE_URL/$asset" >&2
        exit 1
    fi
    local actual
    actual="$(shasum -a 256 "$archive" | awk '{print $1}')"
    if [ "$actual" != "$sha256" ]; then
        rm -f "$archive"
        echo "ERROR: $asset SHA-256 mismatch (expected $sha256, got $actual)" >&2
        exit 1
    fi
    rm -rf "$dir"
    ditto -x -k "$archive" "$dir"
    rm -f "$archive"
    has_files "$dir" "$arch" || { echo "ERROR: $asset is missing files or has no $arch code" >&2; exit 1; }
    # The list is written beside the folder first so that it does not list itself.
    (cd "$dir" && find . -type f -print0 | sort -z | xargs -0 shasum -a 256) > "$archive.sums"
    mv "$archive.sums" "$dir/.sha256sums"
    echo "$FFMPEG_RELEASE $sha256" > "$dir/.ffmpeg-release"
    echo "=== FFmpeg $FFMPEG_RELEASE ($arch) ready in .ffmpeg/$arch ==="
}

install_arch arm64 "$FFMPEG_ARM64_SHA256"
install_arch x86_64 "$FFMPEG_X86_64_SHA256"
