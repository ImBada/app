#!/bin/bash
set -euo pipefail

# Offline tests for scripts/update-psl.sh --check: each case runs the script in a throwaway copy of
# the files it reads, with one thing out of step, and expects a failure naming the problem.
PROJECT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TEST_DIR="$(mktemp -d /tmp/vjdeck-psl-test.XXXXXX)"
trap 'rm -rf "$TEST_DIR"' EXIT

# A fake CEF header for the locked Chromium version, so the tests do not need .cef/.
LOCKED_VERSION="$(sed -n 's/^chromium_version=//p' "$PROJECT_DIR/scripts/psl.lock")"
IFS=. read -r MAJOR MINOR BUILD PATCH <<< "$LOCKED_VERSION"

make_copy() {
    local dir="$TEST_DIR/$1"
    mkdir -p "$dir/scripts" "$dir/Resources/PublicSuffix" "$dir/Notices" "$dir/.cef/include"
    cp "$PROJECT_DIR/scripts/update-psl.sh" "$PROJECT_DIR/scripts/psl.lock" "$dir/scripts/"
    cp "$PROJECT_DIR/Resources/PublicSuffix/effective_tld_names.dat" "$dir/Resources/PublicSuffix/"
    cp "$PROJECT_DIR/project.yml" "$dir/"
    cp "$PROJECT_DIR/Notices/README.md" "$dir/Notices/"
    printf '#define CHROME_VERSION_MAJOR %s\n#define CHROME_VERSION_MINOR %s\n#define CHROME_VERSION_BUILD %s\n#define CHROME_VERSION_PATCH %s\n' \
        "$MAJOR" "$MINOR" "$BUILD" "$PATCH" > "$dir/.cef/include/cef_version.h"
    echo "$dir"
}

expect_failure() {
    local name="$1" dir="$2" message="$3"
    if "$dir/scripts/update-psl.sh" --check > "$dir/check.log" 2>&1; then
        echo "ERROR: $name: --check passed" >&2
        exit 1
    fi
    grep -qF "$message" "$dir/check.log" || {
        echo "ERROR: $name: unexpected output:" >&2
        cat "$dir/check.log" >&2
        exit 1
    }
}

# In step: passes.
dir="$(make_copy ok)"
"$dir/scripts/update-psl.sh" --check > /dev/null

# CEF moved to another Chromium without updating the list.
dir="$(make_copy cef-moved)"
sed -i '' "s/CHROME_VERSION_PATCH .*/CHROME_VERSION_PATCH $((PATCH + 1))/" "$dir/.cef/include/cef_version.h"
expect_failure "CEF version" "$dir" "but the installed CEF is Chromium $MAJOR.$MINOR.$BUILD.$((PATCH + 1))"

# The list was edited or replaced without updating the pin.
dir="$(make_copy list-edited)"
echo "example.invalid" >> "$dir/Resources/PublicSuffix/effective_tld_names.dat"
expect_failure "list hash" "$dir" "does not match scripts/psl.lock"

# A notice still links another Chromium version.
dir="$(make_copy notice-stale)"
sed -i '' "s#chromium/blob/$LOCKED_VERSION/#chromium/blob/0.0.0.0/#" "$dir/project.yml"
expect_failure "notice link" "$dir" "project.yml does not link the Chromium $LOCKED_VERSION list"

# CEF missing entirely.
dir="$(make_copy no-cef)"
rm "$dir/.cef/include/cef_version.h"
expect_failure "missing CEF" "$dir" "CEF is not installed"

echo "Public Suffix List pin tests passed."
