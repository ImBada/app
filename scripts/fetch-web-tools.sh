#!/bin/bash
set -euo pipefail

# Reproducibly fetch the web-video helper binaries used by VJDeck.
# Artifacts are staged under .web-tools/ and intentionally not committed.

MODE="fetch"
if [ "$#" -gt 1 ]; then
    echo "Usage: $0 [--verify-only]" >&2
    exit 64
fi
if [ "$#" -eq 1 ]; then
    if [ "$1" != "--verify-only" ]; then
        echo "Usage: $0 [--verify-only]" >&2
        exit 64
    fi
    MODE="verify"
fi

# yt-dlp's official PyInstaller "onedir" macOS build (yt-dlp_macos.zip): the yt-dlp_macos launcher
# plus its _internal/ Python runtime. Unlike the onefile yt-dlp_macos it does not unpack a ~70 MB
# runtime into $TMPDIR on every launch, so it starts quickly and writes nothing to disk.
YT_DLP_VERSION="2026.11.23"
# The release's SHA2-256SUMS entry for yt-dlp_macos.zip.
YT_DLP_ARCHIVE_SHA256="43fc87fc581f64b48c366ce20b9cacb9c2949cc1ac4b9eca56fe25ac52dbb63b"
# tree_digest of the unpacked folder, checked on every build. When updating yt-dlp, set the new
# archive checksum first; the fetch then stops and prints the unpacked folder's actual digest.
YT_DLP_TREE_SHA256="fb558d300ad7bdb907dffb67e5aed88a161a0839d4c56336687374e21a0d23fe"
YT_DLP_LICENSE_SHA256="7e12e5df4bae12cb21581ba157ced20e1986a0508dd10d0e8a4ab9a4cf94e85c"
YT_DLP_THIRD_PARTY_SHA256="510233b06ab5222b087d3384ac82ee3f369fde9991fb71e08175d88b72383584"

DENO_VERSION="2.9.6"
DENO_ARCHIVE_SHA256="213a2f304f04d3c9cb5220669afad138f60a5aab1fe80962abdeb8f35807a472"
DENO_BINARY_SHA256="b3ac3bd206e48c26026cadd80c1367e96c149f9c66130952382a642b09fa8a71"
DENO_LICENSE_SHA256="f62497fffecc0852960c8d3e6934b9db86d16396e9b604072e923892cae3a588"
# The separate Intel (x86_64) build ships this Deno instead.
DENO_X86_64_ARCHIVE_SHA256="7d4524b82bcc557fe020a1a5b56956ed42b992ae5b28026e8ad5d17329533f5f"
DENO_X86_64_BINARY_SHA256="ec9fbd8e8f5f6ca5ceb0ebe4a564636f2c698bf60e3187460ded400cc0147fd5"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
TOOLS_DIR="$PROJECT_DIR/.web-tools"
BIN_DIR="$TOOLS_DIR/bin"
BIN_X86_64_DIR="$TOOLS_DIR/bin-x86_64"
LICENSE_DIR="$TOOLS_DIR/licenses"
YT_DLP_DIR="$TOOLS_DIR/yt-dlp"
YT_DLP_EXECUTABLE="$YT_DLP_DIR/yt-dlp_macos"
# Where the onefile build used to be staged; removed after a successful fetch.
LEGACY_YT_DLP="$BIN_DIR/yt-dlp"
CREDITS_FILE="$PROJECT_DIR/Resources/Credits.rtf"

YT_DLP_ARCHIVE_URL="https://github.com/yt-dlp/yt-dlp/releases/download/${YT_DLP_VERSION}/yt-dlp_macos.zip"
YT_DLP_LICENSE_URL="https://raw.githubusercontent.com/yt-dlp/yt-dlp/${YT_DLP_VERSION}/LICENSE"
YT_DLP_THIRD_PARTY_URL="https://raw.githubusercontent.com/yt-dlp/yt-dlp/${YT_DLP_VERSION}/THIRD_PARTY_LICENSES.txt"
DENO_ARCHIVE_URL="https://github.com/denoland/deno/releases/download/v${DENO_VERSION}/deno-aarch64-apple-darwin.zip"
DENO_X86_64_ARCHIVE_URL="https://github.com/denoland/deno/releases/download/v${DENO_VERSION}/deno-x86_64-apple-darwin.zip"
DENO_LICENSE_URL="https://raw.githubusercontent.com/denoland/deno/v${DENO_VERSION}/LICENSE.md"

for command_name in awk codesign curl ditto file find grep sed shasum sort xargs xattr; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "ERROR: required command not found: $command_name" >&2
        exit 1
    fi
done

verify_sha256() {
    local path="$1"
    local expected="$2"
    local actual
    actual="$(shasum -a 256 "$path" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
        echo "ERROR: checksum mismatch for $(basename "$path")" >&2
        echo "  expected: $expected" >&2
        echo "  actual:   $actual" >&2
        exit 1
    fi
}

verify_existing() {
    local path="$1"
    local expected="$2"
    if [ ! -f "$path" ]; then
        echo "ERROR: required web tool artifact is missing: $path" >&2
        echo "Run scripts/fetch-web-tools.sh before building VJDeck." >&2
        exit 1
    fi
    verify_sha256 "$path" "$expected"
}

# SHA-256 over a folder's layout and contents: every directory and symlink by name, every regular
# file by content hash, and which files are executable. Finder .DS_Store files are ignored.
tree_digest() {
    local root="$1"
    (
        cd "$root"
        find . -type d ! -name . -print | LC_ALL=C sort | sed 's/^/d /'
        find . -type l -print | LC_ALL=C sort | while IFS= read -r link; do
            printf 'l %s -> %s\n' "$link" "$(readlink "$link")"
        done
        find . -type f -perm -u+x -print | LC_ALL=C sort | sed 's/^/x /'
        find . -type f ! -name .DS_Store -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | sed 's/^/f /'
        find . ! -type d ! -type l ! -type f -print | LC_ALL=C sort | sed 's/^/? /'
    ) | shasum -a 256 | awk '{print $1}'
}

verify_yt_dlp_tree() {
    local root="$1"
    local actual
    if [ ! -d "$root" ]; then
        echo "ERROR: required web tool artifact is missing: $root" >&2
        echo "Run scripts/fetch-web-tools.sh before building VJDeck." >&2
        exit 1
    fi
    actual="$(tree_digest "$root")"
    if [ "$actual" != "$YT_DLP_TREE_SHA256" ]; then
        echo "ERROR: yt-dlp folder does not match the pinned $YT_DLP_VERSION onedir build: $root" >&2
        echo "  expected tree digest: $YT_DLP_TREE_SHA256" >&2
        echo "  actual tree digest:   $actual" >&2
        exit 1
    fi
}

# Prints the path of every Mach-O file under a folder, one per line.
list_macho_files() {
    find "$1" -type f -print0 \
        | xargs -0 file --no-pad \
        | grep -v '(for architecture' \
        | grep ': Mach-O' \
        | sed 's/: Mach-O.*//'
}

# yt-dlp ships every Mach-O ad-hoc signed, and Apple Silicon refuses to load code with a broken
# signature. Each file is checked from a copy because codesign judges a file inside a *.framework
# folder as part of that bundle, and the release zip stores Python.framework's symlinks as plain
# copies, so that (unused) framework is not a valid bundle even though its code is validly signed.
verify_yt_dlp_signatures() {
    local root="$1"
    local check_dir="$FETCH_DIR/signature-check"
    local path
    local count=0
    mkdir "$check_dir"
    while IFS= read -r path; do
        cp "$path" "$check_dir/macho"
        if ! codesign --verify --strict "$check_dir/macho"; then
            echo "ERROR: yt-dlp runtime file has an invalid code signature: ${path#"$root"/}" >&2
            exit 1
        fi
        rm -f "$check_dir/macho"
        count=$((count + 1))
    done < <(list_macho_files "$root")
    rmdir "$check_dir"
    if [ "$count" -eq 0 ]; then
        echo "ERROR: no Mach-O files found in $root" >&2
        exit 1
    fi
    echo ">>> Verified code signatures of $count yt-dlp Mach-O files"
}

validate_executables() {
    local entries
    local machos
    if [ ! -x "$YT_DLP_EXECUTABLE" ] || [ ! -x "$BIN_DIR/deno" ] || [ ! -x "$BIN_X86_64_DIR/deno" ]; then
        echo "ERROR: yt-dlp and Deno must be executable" >&2
        exit 1
    fi
    # The onedir build is exactly the yt-dlp_macos launcher and its _internal/ runtime folder.
    entries="$(cd "$YT_DLP_DIR" && find . -mindepth 1 -maxdepth 1 ! -name .DS_Store | LC_ALL=C sort | tr '\n' ' ')"
    if [ "$entries" != "./_internal ./yt-dlp_macos " ] \
        || [ ! -f "$YT_DLP_DIR/_internal/Python" ] \
        || [ ! -f "$YT_DLP_DIR/_internal/base_library.zip" ]; then
        echo "ERROR: yt-dlp is not the expected onedir layout (yt-dlp_macos + _internal/)" >&2
        exit 1
    fi
    if ! file "$YT_DLP_EXECUTABLE" | grep -q "Mach-O universal binary.*arm64"; then
        echo "ERROR: yt-dlp is not the expected universal macOS executable" >&2
        exit 1
    fi
    # Every native library in the runtime must carry an Apple Silicon slice.
    machos="$(find "$YT_DLP_DIR" -type f -print0 | xargs -0 file --no-pad | grep -v '(for architecture' | grep ': Mach-O' || true)"
    if [ -z "$machos" ] || grep -qv 'arm64' <<<"$machos"; then
        echo "ERROR: yt-dlp runtime contains Mach-O files without an arm64 slice" >&2
        exit 1
    fi
    if ! file "$BIN_DIR/deno" | grep -q "arm64"; then
        echo "ERROR: Deno is not an Apple Silicon executable" >&2
        exit 1
    fi
    if [ "$(file -b "$BIN_X86_64_DIR/deno")" != "Mach-O 64-bit executable x86_64" ]; then
        echo "ERROR: the Intel build's Deno is not an x86_64 executable" >&2
        exit 1
    fi
}

print_versions() {
    echo "yt-dlp: $("$YT_DLP_EXECUTABLE" --version)"
    echo "Deno:    $("$BIN_DIR/deno" --version | head -n 1)"
}

verify_credits_versions() {
    if [ ! -f "$CREDITS_FILE" ]; then
        echo "ERROR: About credits file is missing: $CREDITS_FILE" >&2
        exit 1
    fi
    if ! grep -Fq "yt-dlp $YT_DLP_VERSION macOS build" "$CREDITS_FILE"; then
        echo "ERROR: Credits.rtf does not list pinned yt-dlp $YT_DLP_VERSION" >&2
        exit 1
    fi
    if ! grep -Fq "Deno $DENO_VERSION (MIT)" "$CREDITS_FILE"; then
        echo "ERROR: Credits.rtf does not list pinned Deno $DENO_VERSION" >&2
        exit 1
    fi
}

if [ "$MODE" = "verify" ]; then
    verify_yt_dlp_tree "$YT_DLP_DIR"
    verify_existing "$BIN_DIR/deno" "$DENO_BINARY_SHA256"
    verify_existing "$BIN_X86_64_DIR/deno" "$DENO_X86_64_BINARY_SHA256"
    verify_existing "$LICENSE_DIR/yt-dlp-Unlicense.txt" "$YT_DLP_LICENSE_SHA256"
    verify_existing "$LICENSE_DIR/yt-dlp-Third-Party.txt" "$YT_DLP_THIRD_PARTY_SHA256"
    verify_existing "$LICENSE_DIR/Deno-MIT.txt" "$DENO_LICENSE_SHA256"
    validate_executables
    verify_credits_versions
    echo "=== Web video tools verified ==="
    echo "yt-dlp: $YT_DLP_VERSION"
    echo "Deno:    $DENO_VERSION"
    exit 0
fi

mkdir -p "$BIN_DIR" "$BIN_X86_64_DIR" "$LICENSE_DIR"
FETCH_DIR="$(mktemp -d "$TOOLS_DIR/.fetch.XXXXXX")"
cleanup() {
    if [ -d "$FETCH_DIR" ]; then
        find "$FETCH_DIR" -depth -delete
    fi
}
trap cleanup EXIT

fetch_verified() {
    local url="$1"
    local destination="$2"
    local expected="$3"
    local temporary="$FETCH_DIR/$(basename "$destination").download"

    if [ -f "$destination" ]; then
        if [ "$(shasum -a 256 "$destination" | awk '{print $1}')" = "$expected" ]; then
            return
        fi
        echo ">>> Replacing invalid local artifact: $(basename "$destination")"
    fi

    echo ">>> Downloading $(basename "$destination")"
    curl --fail --location --retry 3 --output "$temporary" "$url"
    verify_sha256 "$temporary" "$expected"
    mv -f "$temporary" "$destination"
}

install_yt_dlp() {
    local archive="$FETCH_DIR/yt-dlp_macos.zip"
    local unpacked="$FETCH_DIR/yt-dlp"

    if [ -d "$YT_DLP_DIR" ] && [ "$(tree_digest "$YT_DLP_DIR")" = "$YT_DLP_TREE_SHA256" ]; then
        return
    fi
    if [ -e "$YT_DLP_DIR" ] || [ -L "$YT_DLP_DIR" ]; then
        echo ">>> Replacing invalid local artifact: yt-dlp/"
    fi

    # Nothing from the download is unpacked or run until the archive checksum matches.
    echo ">>> Downloading yt-dlp_macos.zip"
    curl --fail --location --retry 3 --output "$archive" "$YT_DLP_ARCHIVE_URL"
    verify_sha256 "$archive" "$YT_DLP_ARCHIVE_SHA256"
    ditto -x -k "$archive" "$unpacked"
    xattr -dr com.apple.quarantine "$unpacked"
    verify_yt_dlp_tree "$unpacked"
    verify_yt_dlp_signatures "$unpacked"

    if [ -e "$YT_DLP_DIR" ] || [ -L "$YT_DLP_DIR" ]; then
        find "$YT_DLP_DIR" -depth -delete
    fi
    mv "$unpacked" "$YT_DLP_DIR"
}

install_yt_dlp
fetch_verified "$YT_DLP_LICENSE_URL" "$LICENSE_DIR/yt-dlp-Unlicense.txt" "$YT_DLP_LICENSE_SHA256"
fetch_verified "$YT_DLP_THIRD_PARTY_URL" "$LICENSE_DIR/yt-dlp-Third-Party.txt" "$YT_DLP_THIRD_PARTY_SHA256"

install_deno() {
    local url="$1" archive_sha256="$2" binary_sha256="$3" destination="$4"
    local archive="$FETCH_DIR/$(basename "$url")"
    local extracted="$FETCH_DIR/$(basename "$url" .zip)"
    if [ -f "$destination" ] \
        && [ "$(shasum -a 256 "$destination" | awk '{print $1}')" = "$binary_sha256" ]; then
        chmod 755 "$destination"
        return
    fi
    echo ">>> Downloading $(basename "$url")"
    curl --fail --location --retry 3 --output "$archive" "$url"
    verify_sha256 "$archive" "$archive_sha256"
    ditto -x -k "$archive" "$extracted"
    if [ ! -f "$extracted/deno" ]; then
        echo "ERROR: verified Deno archive did not contain deno" >&2
        exit 1
    fi
    verify_sha256 "$extracted/deno" "$binary_sha256"
    mv -f "$extracted/deno" "$destination"
    chmod 755 "$destination"
}

install_deno "$DENO_ARCHIVE_URL" "$DENO_ARCHIVE_SHA256" "$DENO_BINARY_SHA256" "$BIN_DIR/deno"
install_deno "$DENO_X86_64_ARCHIVE_URL" "$DENO_X86_64_ARCHIVE_SHA256" "$DENO_X86_64_BINARY_SHA256" \
    "$BIN_X86_64_DIR/deno"
fetch_verified "$DENO_LICENSE_URL" "$LICENSE_DIR/Deno-MIT.txt" "$DENO_LICENSE_SHA256"
validate_executables
verify_credits_versions

if [ -e "$LEGACY_YT_DLP" ]; then
    rm -f "$LEGACY_YT_DLP"
    echo ">>> Removed the old onefile yt-dlp from .web-tools/bin/"
fi

echo "=== Web video tools ready ==="
print_versions
echo "Output:  $TOOLS_DIR"
