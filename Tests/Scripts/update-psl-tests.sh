#!/bin/bash
set -euo pipefail

# Offline tests for scripts/update-psl.sh. Each case runs the script in a throwaway copy of the files
# it reads and writes, with a fake CEF version header, a file:// download and a stand-in xcodegen.
PROJECT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TEST_DIR="$(mktemp -d /tmp/vjdeck-psl-test.XXXXXX)"
trap 'rm -rf "$TEST_DIR"' EXIT

LOCKED_VERSION="$(sed -n 's/^chromium_version=//p' "$PROJECT_DIR/scripts/psl.lock")"
LOCKED_SHA="$(sed -n 's/^sha256=//p' "$PROJECT_DIR/scripts/psl.lock")"
IFS=. read -r MAJOR MINOR BUILD PATCH <<< "$LOCKED_VERSION"
NEXT_VERSION="$MAJOR.$MINOR.$BUILD.$((PATCH + 1))"

# Stand-in for xcodegen: copies project.yml's Licenses README source line into the project file,
# the one piece of its output the updater depends on.
FAKE_BIN="$TEST_DIR/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/xcodegen" <<'EOF'
#!/bin/bash
set -euo pipefail
url="$(sed -nE 's#^ +Source: (https://github.com/chromium/chromium/blob/[^ ]+/effective_tld_names\.dat)$#\1#p' project.yml)"
sed -i '' -E "s#https://github\.com/chromium/chromium/blob/[^/]+/net/base/registry_controlled_domains/effective_tld_names\.dat#$url#g" VJDeck.xcodeproj/project.pbxproj
EOF
chmod +x "$FAKE_BIN/xcodegen"
export PATH="$FAKE_BIN:$PATH"

write_cef_header() {
    local version="$1" file="$2" major minor build patch
    IFS=. read -r major minor build patch <<< "$version"
    printf '#define CHROME_VERSION_MAJOR %s\n#define CHROME_VERSION_MINOR %s\n#define CHROME_VERSION_BUILD %s\n#define CHROME_VERSION_PATCH %s\n' \
        "$major" "$minor" "$build" "$patch" > "$file"
}

make_copy() {
    local dir="$TEST_DIR/$1"
    mkdir -p "$dir/scripts" "$dir/Resources/PublicSuffix" "$dir/Notices" "$dir/.cef/include" "$dir/VJDeck.xcodeproj"
    cp "$PROJECT_DIR/scripts/update-psl.sh" "$PROJECT_DIR/scripts/psl.lock" "$dir/scripts/"
    cp "$PROJECT_DIR/Resources/PublicSuffix/effective_tld_names.dat" "$dir/Resources/PublicSuffix/"
    cp "$PROJECT_DIR/project.yml" "$dir/"
    cp "$PROJECT_DIR/VJDeck.xcodeproj/project.pbxproj" "$dir/VJDeck.xcodeproj/"
    cp "$PROJECT_DIR/Notices/README.md" "$dir/Notices/"
    write_cef_header "$LOCKED_VERSION" "$dir/.cef/include/cef_version.h"
    echo "$dir"
}

snapshot() {
    (cd "$1" && shasum scripts/psl.lock Resources/PublicSuffix/effective_tld_names.dat project.yml \
        VJDeck.xcodeproj/project.pbxproj Notices/README.md)
}

expect_check_failure() {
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

# A download that the updater must refuse, leaving every tracked file untouched.
expect_update_rejected() {
    local name="$1" list="$2" message="$3" dir before
    dir="$(make_copy "reject-$name")"
    write_cef_header "$NEXT_VERSION" "$dir/.cef/include/cef_version.h"
    before="$(snapshot "$dir")"
    if PSL_DOWNLOAD_URL="file://$list" "$dir/scripts/update-psl.sh" > "$dir/update.log" 2>&1; then
        echo "ERROR: update accepted $name" >&2
        exit 1
    fi
    grep -qF "$message" "$dir/update.log" || {
        echo "ERROR: $name: unexpected output:" >&2
        cat "$dir/update.log" >&2
        exit 1
    }
    [ "$(snapshot "$dir")" = "$before" ] || { echo "ERROR: $name: tracked files changed" >&2; exit 1; }
}

# --- --check ---

dir="$(make_copy ok)"
"$dir/scripts/update-psl.sh" --check > /dev/null

dir="$(make_copy cef-moved)"
write_cef_header "$NEXT_VERSION" "$dir/.cef/include/cef_version.h"
expect_check_failure "CEF version" "$dir" "but the installed CEF is Chromium $NEXT_VERSION"

dir="$(make_copy list-edited)"
echo "example.invalid" >> "$dir/Resources/PublicSuffix/effective_tld_names.dat"
expect_check_failure "list hash" "$dir" "does not match scripts/psl.lock"

dir="$(make_copy yml-stale)"
sed -i '' "s#^\( *Source: https://github.com/chromium/chromium/blob/\)$LOCKED_VERSION/#\10.0.0.0/#" "$dir/project.yml"
expect_check_failure "project.yml source" "$dir" "project.yml's Licenses README does not cite"

# The right URL only in a comment does not count.
dir="$(make_copy yml-comment-only)"
sed -i '' "s#^\( *Source: https://github.com/chromium/chromium/blob/\)$LOCKED_VERSION/#\10.0.0.0/#" "$dir/project.yml"
echo "# Source: https://github.com/chromium/chromium/blob/$LOCKED_VERSION/net/base/registry_controlled_domains/effective_tld_names.dat" >> "$dir/project.yml"
expect_check_failure "project.yml comment" "$dir" "project.yml's Licenses README does not cite"

dir="$(make_copy pbxproj-stale)"
sed -i '' "s#chromium/blob/$LOCKED_VERSION/net#chromium/blob/0.0.0.0/net#" "$dir/VJDeck.xcodeproj/project.pbxproj"
expect_check_failure "pbxproj" "$dir" "VJDeck.xcodeproj does not cite"

dir="$(make_copy readme-sha-stale)"
sed -i '' "s#$LOCKED_SHA#$(printf '0%.0s' {1..64})#" "$dir/Notices/README.md"
expect_check_failure "README hash" "$dir" "Notices/README.md does not cite"

dir="$(make_copy no-cef)"
rm "$dir/.cef/include/cef_version.h"
expect_check_failure "missing CEF" "$dir" "CEF is not installed"

# --- update: refused downloads ---

LISTS="$TEST_DIR/lists"
mkdir -p "$LISTS"
GOOD_LIST="$LISTS/good.dat"
# A valid list that differs from the bundled one, as a new Chromium's would.
cp "$PROJECT_DIR/Resources/PublicSuffix/effective_tld_names.dat" "$GOOD_LIST"
sed -i '' 's#^// ===END PRIVATE DOMAINS===$#example-new-suffix.test\
// ===END PRIVATE DOMAINS===#' "$GOOD_LIST"

printf '<!DOCTYPE html><html><body>404</body></html>\n' > "$LISTS/html.dat"
expect_update_rejected html "$LISTS/html.dat" "lacks the MPL-2.0 header"

awk '/===BEGIN PRIVATE DOMAINS===/ {print; skip = 1; next} /===END PRIVATE DOMAINS===/ {skip = 0} !skip' \
    "$GOOD_LIST" > "$LISTS/empty-private.dat"
expect_update_rejected empty-private "$LISTS/empty-private.dat" "nearly empty"

grep -v "===END ICANN DOMAINS===" "$GOOD_LIST" > "$LISTS/no-icann-end.dat"
expect_update_rejected no-icann-end "$LISTS/no-icann-end.dat" "out of order"

{ cat "$GOOD_LIST"; printf 'bad\xff\xfe.example\n'; } > "$LISTS/bad-utf8.dat"
expect_update_rejected bad-utf8 "$LISTS/bad-utf8.dat" "not valid UTF-8"

# --- update: accepted download, then an interrupted update repaired by a rerun ---

dir="$(make_copy update)"
write_cef_header "$NEXT_VERSION" "$dir/.cef/include/cef_version.h"
PSL_DOWNLOAD_URL="file://$GOOD_LIST" "$dir/scripts/update-psl.sh" > "$dir/update.log"
grep -q "^chromium_version=$NEXT_VERSION$" "$dir/scripts/psl.lock"
grep -q "^sha256=$(shasum -a 256 "$GOOD_LIST" | awk '{print $1}')$" "$dir/scripts/psl.lock"
cmp -s "$GOOD_LIST" "$dir/Resources/PublicSuffix/effective_tld_names.dat"
"$dir/scripts/update-psl.sh" --check > /dev/null

# Simulate a stop after the lock was written but before the notice row was: rerunning repairs it.
dir="$(make_copy interrupted)"
write_cef_header "$NEXT_VERSION" "$dir/.cef/include/cef_version.h"
PSL_DOWNLOAD_URL="file://$GOOD_LIST" "$dir/scripts/update-psl.sh" > /dev/null
cp "$PROJECT_DIR/Notices/README.md" "$dir/Notices/README.md"
expect_check_failure "interrupted" "$dir" "Notices/README.md does not cite"
PSL_DOWNLOAD_URL="file://$GOOD_LIST" "$dir/scripts/update-psl.sh" > /dev/null
"$dir/scripts/update-psl.sh" --check > /dev/null

echo "Public Suffix List pin tests passed."
