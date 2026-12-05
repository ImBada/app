#!/bin/bash
set -euo pipefail

# Keeps the bundled Public Suffix List in step with the bundled CEF.
#
#   scripts/update-psl.sh           Download effective_tld_names.dat for the Chromium version of the
#                                   installed CEF (.cef/), then update scripts/psl.lock, the notices
#                                   that link to it, and the Xcode project. Safe to rerun: every run
#                                   rewrites all of them from the target version.
#   scripts/update-psl.sh --check   Fail if the bundled list, its pin, its notices, the Xcode project
#                                   and the installed CEF disagree. bootstrap.sh and the app build run it.
#
# PSL_DOWNLOAD_URL overrides the download URL (tests use a file:// URL).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
LOCK_FILE="$SCRIPT_DIR/psl.lock"
PSL_FILE="$PROJECT_DIR/Resources/PublicSuffix/effective_tld_names.dat"
CEF_VERSION_HEADER="$PROJECT_DIR/.cef/include/cef_version.h"
PROJECT_YML="$PROJECT_DIR/project.yml"
PBXPROJ="$PROJECT_DIR/VJDeck.xcodeproj/project.pbxproj"
NOTICES_README="$PROJECT_DIR/Notices/README.md"
PSL_PATH_IN_CHROMIUM="net/base/registry_controlled_domains/effective_tld_names.dat"
# The Notices/README.md table row that describes the list.
NOTICE_ROW_PREFIX='| `PublicSuffixList-MPL-2.0.txt` |'

CHECK_ONLY=0
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--check" ]; }; then
    echo "Usage: $0 [--check]" >&2
    exit 64
fi
if [ "$#" -eq 1 ]; then
    CHECK_ONLY=1
fi

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

lock_value() {
    sed -n "s/^$1=//p" "$LOCK_FILE"
}

source_url() {
    echo "https://github.com/chromium/chromium/blob/$1/$PSL_PATH_IN_CHROMIUM"
}

notice_row() {
    grep -F "$NOTICE_ROW_PREFIX" "$NOTICES_README" || true
}

# "150.0.7871.287" from the installed CEF's cef_version.h.
cef_chromium_version() {
    [ -f "$CEF_VERSION_HEADER" ] \
        || fail "CEF is not installed ($CEF_VERSION_HEADER missing). Run scripts/fetch-cef.sh (for a new CEF, after updating its pin) first."
    awk '
        $1 == "#define" && $2 ~ /^CHROME_VERSION_(MAJOR|MINOR|BUILD|PATCH)$/ && $3 ~ /^[0-9]+$/ { v[$2] = $3 }
        END {
            if (v["CHROME_VERSION_MAJOR"] == "" || v["CHROME_VERSION_MINOR"] == "" ||
                v["CHROME_VERSION_BUILD"] == "" || v["CHROME_VERSION_PATCH"] == "") exit 1
            print v["CHROME_VERSION_MAJOR"] "." v["CHROME_VERSION_MINOR"] "." v["CHROME_VERSION_BUILD"] "." v["CHROME_VERSION_PATCH"]
        }
    ' "$CEF_VERSION_HEADER" || fail "could not read the Chromium version from $CEF_VERSION_HEADER"
}

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

# Rejects anything that is not a usable suffix list: an HTML error page, a truncated or re-encoded
# file, or one whose ICANN or private section is missing, out of order or empty.
validate_list() {
    local file="$1"
    head -n 3 "$file" | grep -q "Mozilla Public" || fail "the list lacks the MPL-2.0 header"
    iconv -f UTF-8 -t UTF-8 "$file" > /dev/null 2>&1 || fail "the list is not valid UTF-8"
    awk '
        /^\/\/ ===BEGIN ICANN DOMAINS===$/   { if (state != 0) bad = 1; state = 1; next }
        /^\/\/ ===END ICANN DOMAINS===$/     { if (state != 1) bad = 1; state = 2; next }
        /^\/\/ ===BEGIN PRIVATE DOMAINS===$/ { if (state != 2) bad = 1; state = 3; next }
        /^\/\/ ===END PRIVATE DOMAINS===$/   { if (state != 3) bad = 1; state = 4; next }
        /^[[:space:]]*$/ || /^\/\// { next }
        state == 1 { icann++ }
        state == 3 { private++ }
        END {
            # Thousands of rules in each section; demand a generous fraction of that.
            if (bad || state != 4 || icann < 1000 || private < 500) exit 1
        }
    ' "$file" || fail "the list's ICANN/private sections are missing, out of order or nearly empty"
}

check() {
    [ -f "$LOCK_FILE" ] || fail "missing $LOCK_FILE"
    [ -f "$PSL_FILE" ] || fail "missing $PSL_FILE"
    local locked_version locked_sha actual_sha cef_version url row
    locked_version="$(lock_value chromium_version)"
    locked_sha="$(lock_value sha256)"
    [[ "$locked_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$locked_sha" =~ ^[0-9a-f]{64}$ ]] \
        || fail "$LOCK_FILE needs chromium_version=<a.b.c.d> and sha256=<64 hex> lines"

    actual_sha="$(sha256_of "$PSL_FILE")"
    [ "$actual_sha" = "$locked_sha" ] \
        || fail "Resources/PublicSuffix/effective_tld_names.dat does not match scripts/psl.lock. Run scripts/update-psl.sh."

    cef_version="$(cef_chromium_version)"
    [ "$cef_version" = "$locked_version" ] \
        || fail "the bundled Public Suffix List is from Chromium $locked_version, but the installed CEF is Chromium $cef_version. Run scripts/update-psl.sh."

    # The app's Licenses README (project.yml and the generated project) and Notices/README.md.
    url="$(source_url "$locked_version")"
    grep -qE "^ +Source: ${url//./\\.}\$" "$PROJECT_YML" \
        || fail "project.yml's Licenses README does not cite the Chromium $locked_version list. Run scripts/update-psl.sh."
    grep -qF "Source: $url\\n" "$PBXPROJ" \
        || fail "VJDeck.xcodeproj does not cite the Chromium $locked_version list. Run xcodegen generate (or scripts/update-psl.sh)."
    row="$(notice_row)"
    [ -n "$row" ] || fail "Notices/README.md has no row for PublicSuffixList-MPL-2.0.txt"
    [[ "$row" == *"[Chromium $locked_version]($url)"* && "$row" == *"SHA-256 \`$locked_sha\`"* ]] \
        || fail "Notices/README.md does not cite the Chromium $locked_version list and its SHA-256. Run scripts/update-psl.sh."

    echo "Public Suffix List: Chromium $locked_version, matches the installed CEF"
}

update() {
    local old_version new_version download_url work download new_sha
    command -v xcodegen > /dev/null 2>&1 || fail "xcodegen is required to regenerate the Xcode project"
    old_version="$(lock_value chromium_version)"
    new_version="$(cef_chromium_version)"
    download_url="${PSL_DOWNLOAD_URL:-https://raw.githubusercontent.com/chromium/chromium/$new_version/$PSL_PATH_IN_CHROMIUM}"

    # Download and validate before touching a tracked file.
    work="$(mktemp -d)"
    # shellcheck disable=SC2064  # expand now: `work` is local and gone when the trap runs.
    trap "rm -rf '$work'" EXIT
    download="$work/effective_tld_names.dat"
    echo "Downloading $download_url"
    curl -fsSL --retry 3 -o "$download" "$download_url" || fail "download failed: $download_url"
    validate_list "$download"
    new_sha="$(sha256_of "$download")"

    # Rewrite every output from the target version (not from the old pin), so a rerun repairs an
    # interrupted update. The lock goes last: until it is written, --check keeps failing.
    local url_re='https://github\.com/chromium/chromium/blob/[^/]+/net/base/registry_controlled_domains/effective_tld_names\.dat'
    local new_url
    new_url="$(source_url "$new_version")"
    sed -i '' -E "s#^( +Source: )${url_re}\$#\\1${new_url}#" "$PROJECT_YML"
    (cd "$PROJECT_DIR" && xcodegen generate > /dev/null)
    sed -i '' -E \
        -e "/^\\| \`PublicSuffixList-MPL-2\\.0\\.txt\` \\|/ s#\\[Chromium [0-9.]+\\]\\(${url_re}\\)#[Chromium ${new_version}](${new_url})#" \
        -e "/^\\| \`PublicSuffixList-MPL-2\\.0\\.txt\` \\|/ s#SHA-256 \`[0-9a-f]{64}\`#SHA-256 \`${new_sha}\`#" \
        "$NOTICES_README"
    cp "$download" "$PSL_FILE"
    sed -i '' \
        -e "s/^chromium_version=.*/chromium_version=$new_version/" \
        -e "s/^sha256=.*/sha256=$new_sha/" \
        "$LOCK_FILE"

    check
    if [ "$old_version" = "$new_version" ]; then
        echo "Public Suffix List rewritten for Chromium $new_version"
    else
        echo "Updated the Public Suffix List: Chromium $old_version -> $new_version"
    fi
    echo "Run the WebBrowserCookieScopeTests and commit the list, scripts/psl.lock, the notices and the project."
}

if [ "$CHECK_ONLY" -eq 1 ]; then
    check
else
    update
fi
