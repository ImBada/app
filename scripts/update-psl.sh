#!/bin/bash
set -euo pipefail

# Keeps the bundled Public Suffix List in step with the bundled CEF.
#
#   scripts/update-psl.sh           Download effective_tld_names.dat for the Chromium version of the
#                                   installed CEF (.cef/), then update scripts/psl.lock, the notices
#                                   that link to it, and the Xcode project.
#   scripts/update-psl.sh --check   Fail if the bundled list, its pin, its notices and the installed
#                                   CEF disagree. scripts/bootstrap.sh runs this.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
LOCK_FILE="$SCRIPT_DIR/psl.lock"
PSL_FILE="$PROJECT_DIR/Resources/PublicSuffix/effective_tld_names.dat"
CEF_VERSION_HEADER="$PROJECT_DIR/.cef/include/cef_version.h"
NOTICE_FILES=("$PROJECT_DIR/project.yml" "$PROJECT_DIR/Notices/README.md")
PSL_PATH_IN_CHROMIUM="net/base/registry_controlled_domains/effective_tld_names.dat"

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

# "150.0.7871.287" from the installed CEF's cef_version.h.
cef_chromium_version() {
    [ -f "$CEF_VERSION_HEADER" ] || fail "CEF is not installed ($CEF_VERSION_HEADER missing). Run scripts/fetch-cef.sh first."
    awk '
        $1 == "#define" && $2 ~ /^CHROME_VERSION_(MAJOR|MINOR|BUILD|PATCH)$/ { v[$2] = $3 }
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

check() {
    [ -f "$LOCK_FILE" ] || fail "missing $LOCK_FILE"
    [ -f "$PSL_FILE" ] || fail "missing $PSL_FILE"
    local locked_version locked_sha actual_sha cef_version notice
    locked_version="$(lock_value chromium_version)"
    locked_sha="$(lock_value sha256)"
    [ -n "$locked_version" ] && [ -n "$locked_sha" ] || fail "$LOCK_FILE needs chromium_version= and sha256= lines"

    actual_sha="$(sha256_of "$PSL_FILE")"
    [ "$actual_sha" = "$locked_sha" ] \
        || fail "Resources/PublicSuffix/effective_tld_names.dat does not match scripts/psl.lock. Run scripts/update-psl.sh."

    cef_version="$(cef_chromium_version)"
    [ "$cef_version" = "$locked_version" ] \
        || fail "the bundled Public Suffix List is from Chromium $locked_version, but the installed CEF is Chromium $cef_version. Run scripts/update-psl.sh."

    for notice in "${NOTICE_FILES[@]}"; do
        grep -qF "$(source_url "$locked_version")" "$notice" \
            || fail "${notice#"$PROJECT_DIR/"} does not link the Chromium $locked_version list. Run scripts/update-psl.sh."
    done
    grep -qF "$locked_sha" "$PROJECT_DIR/Notices/README.md" \
        || fail "Notices/README.md does not list the bundled list's SHA-256. Run scripts/update-psl.sh."

    echo "Public Suffix List: Chromium $locked_version, matches the installed CEF"
}

update() {
    local old_version old_sha new_version raw_url work download new_sha notice
    old_version="$(lock_value chromium_version)"
    old_sha="$(lock_value sha256)"
    new_version="$(cef_chromium_version)"
    raw_url="https://raw.githubusercontent.com/chromium/chromium/$new_version/$PSL_PATH_IN_CHROMIUM"

    work="$(mktemp -d)"
    # shellcheck disable=SC2064  # expand now: `work` is local and gone when the trap runs.
    trap "rm -rf '$work'" EXIT
    download="$work/effective_tld_names.dat"
    echo "Downloading $raw_url"
    curl -fsSL --retry 3 -o "$download" "$raw_url" || fail "download failed: $raw_url"

    # Refuse anything that does not look like the list (an HTML error page, a truncated file).
    head -n 3 "$download" | grep -q "Mozilla Public" || fail "downloaded file lacks the MPL-2.0 header"
    grep -q "===BEGIN ICANN DOMAINS===" "$download" || fail "downloaded file lacks the ICANN section"
    grep -q "===END PRIVATE DOMAINS===" "$download" || fail "downloaded file lacks the private section"
    [ "$(wc -c < "$download")" -gt 100000 ] || fail "downloaded file is too small"

    new_sha="$(sha256_of "$download")"
    if [ "$new_version" = "$old_version" ] && [ "$new_sha" = "$old_sha" ] && [ "$(sha256_of "$PSL_FILE")" = "$new_sha" ]; then
        echo "Already up to date: Chromium $new_version"
        check
        return
    fi

    mv "$download" "$PSL_FILE"
    sed -i '' \
        -e "s/^chromium_version=.*/chromium_version=$new_version/" \
        -e "s/^sha256=.*/sha256=$new_sha/" \
        "$LOCK_FILE"
    for notice in "${NOTICE_FILES[@]}"; do
        sed -i '' \
            -e "s#$(source_url "$old_version")#$(source_url "$new_version")#g" \
            -e "s#\[Chromium $old_version\]#[Chromium $new_version]#g" \
            -e "s#$old_sha#$new_sha#g" \
            "$notice"
    done

    if command -v xcodegen >/dev/null 2>&1; then
        (cd "$PROJECT_DIR" && xcodegen generate >/dev/null)
    else
        echo "NOTE: xcodegen not found; run 'xcodegen generate' so the app's Licenses README picks up the new link." >&2
    fi

    check
    echo "Updated the Public Suffix List: Chromium $old_version -> $new_version"
    echo "Run the WebBrowserCookieScopeTests and commit the list, scripts/psl.lock, the notices and the project."
}

if [ "$CHECK_ONLY" -eq 1 ]; then
    check
else
    update
fi
