#!/bin/bash
set -euo pipefail

# The app runs from macOS 15.4, but some frameworks it uses arrive later and are
# used only behind `#available`. Linked strongly, they stop the app from launching
# on older systems, so each must be weak-linked. Fails when one is not.

usage() {
  echo 'Usage: scripts/check-weak-frameworks.sh APP_OR_BINARY'
}

[[ $# -eq 1 ]] || { usage >&2; exit 64; }
binaries=()
if [[ -d "$1" ]]; then
  # A Debug build keeps its code in a dylib beside the executable.
  for file in "$1"/Contents/MacOS/*; do
    [[ -f "$file" ]] && binaries+=("$file")
  done
else
  binaries=("$1")
fi
[[ ${#binaries[@]} -gt 0 && -f "${binaries[0]}" ]] || { echo "Error: no binary in $1" >&2; exit 1; }

# Newer than the deployment target (MACOSX_DEPLOYMENT_TARGET in project.yml).
frameworks=(MusicUnderstanding)

status=0
for framework in "${frameworks[@]}"; do
  linked=0
  for binary in "${binaries[@]}"; do
    # Each load command's kind comes before the dylib it names.
    kinds="$(otool -l "$binary" | awk -v path="/$framework.framework/" '
      $1 == "cmd" { kind = $2 }
      $1 == "name" && index($2, path) { print kind }
    ')"
    [[ -n "$kinds" ]] || continue
    linked=1
    if [[ "$kinds" == LC_LOAD_WEAK_DYLIB ]]; then
      echo "$framework: weak-linked by ${binary##*/}"
    else
      echo "Error: ${binary##*/} links $framework as $(tr '\n' ' ' <<<"$kinds")- add -weak_framework $framework to OTHER_LDFLAGS" >&2
      status=1
    fi
  done
  [[ $linked -eq 1 ]] || echo "$framework: not linked"
done
exit "$status"
