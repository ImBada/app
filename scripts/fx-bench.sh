#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/fx-bench.sh [--size 1080p|4k|both] [--pace 60|120|none] [--runs N]
                           [--frames N] [--warmup N] [--derived-data PATH] [--no-build]

Times every effect at its defaults on the GPU and prints Markdown tables.
Builds VJDeck (Release) for its Metal library unless --no-build, compiles the
app's FXChain, FXDefinition, FXPipelines and FXProcessor into a small bench
app, and renders an ffmpeg testsrc2 clip through each effect.

  --pace 60|120   commit at that rate without waiting, as a display link does
  --pace none     wait for each command buffer before the next (older method)
Defaults: --size both --pace 60 --runs 3 --frames 180 --warmup 30
EOF
}

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
derived_data="$repo_root/.build/DerivedData"
work="$repo_root/.build/fx-bench"
build=1
size=both
bench_args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --size|--pace|--runs|--frames|--warmup|--derived-data)
      [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 64; }
      case "$1" in
        --derived-data) derived_data="$2" ;;
        --size)
          [[ $2 == 1080p || $2 == 4k || $2 == both ]] || { usage >&2; exit 64; }
          size="$2"; bench_args+=("$1" "$2") ;;
        *) bench_args+=("$1" "$2") ;;
      esac
      shift 2 ;;
    --no-build) build=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
done
command -v ffmpeg >/dev/null || { echo "fx-bench: ffmpeg is needed for the input clip" >&2; exit 69; }

product="$derived_data/Build/Products/Release/VJDeck.app"
if [[ $build == 1 ]]; then
  echo "Building VJDeck (Release)..." >&2
  xcodebuild -project "$repo_root/VJDeck.xcodeproj" -scheme VJDeck -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" build -quiet >&2
fi
metallib="$product/Contents/Resources/default.metallib"
[[ -f "$metallib" ]] || { echo "fx-bench: no Release Metal library at $metallib" >&2; exit 66; }

app="$work/FXBench.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$metallib" "$app/Contents/Resources/default.metallib"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FXBench</string>
<key>CFBundleIdentifier</key><string>local.VJDeck.FXBench</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF
echo "Compiling the bench..." >&2
effects=()
while IFS= read -r file; do effects+=("$file"); done \
  < <(find "$repo_root/Sources/Rendering/Effects/Library" -name '*.swift' | sort)
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.4 \
  -import-objc-header "$repo_root/scripts/fx-bench/Bridging.h" \
  "$repo_root/Sources/Models/FXAutomation.swift" \
  "$repo_root/Sources/Models/FXBeatSnap.swift" \
  "$repo_root/Sources/Models/FXChain.swift" \
  "$repo_root/Sources/Models/FXDefinition.swift" \
  "$repo_root/Sources/Models/FXMapping.swift" \
  "$repo_root/Sources/Models/FXPattern.swift" \
  "$repo_root/Sources/Models/FXPresetFiles.swift" \
  "$repo_root/Sources/Models/FXPresets.swift" \
  "$repo_root/Sources/Models/FXWebPage.swift" \
  "$repo_root/Sources/Models/AudioBand.swift" \
  "$repo_root/Sources/Models/BeatGrid.swift" \
  "$repo_root/Sources/Models/MiniDeckNumbers.swift" \
  "$repo_root/Sources/Models/WaveformData.swift" \
  "$repo_root/Sources/Models/WaveformDetail.swift" \
  "$repo_root/Sources/Services/Audio/AudioBandFilter.swift" \
  "$repo_root/Sources/Services/Audio/FXAudioListener.swift" \
  "$repo_root/Sources/Services/Audio/LiveSoundLevels.swift" \
  "$repo_root/Sources/Services/Clock/BeatClock.swift" \
  "$repo_root/Sources/Services/Clock/TimecodeClock.swift" \
  "${effects[@]}" \
  "$repo_root/Sources/Rendering/Effects/FXDistanceField.swift" \
  "$repo_root/Sources/Rendering/Effects/FXFont.swift" \
  "$repo_root/Sources/Rendering/Effects/FXPagePictures.swift" \
  "$repo_root/Sources/Rendering/Effects/FXPipelines.swift" \
  "$repo_root/Sources/Rendering/Effects/FXProcessor.swift" \
  "$repo_root/Sources/Rendering/Effects/FXTextTexture.swift" \
  "$repo_root/Sources/Utilities/WebBrowserFeature.swift" \
  "$repo_root/Sources/WebBrowser/ViewModels/WebBrowserURLResolver.swift" \
  "$repo_root/scripts/fx-bench/main.swift" \
  -o "$app/Contents/MacOS/FXBench"

# Eight frames of ffmpeg's moving test pattern, 0.25 s apart. Natural-looking
# content keeps the GPU's lossless texture compression effective, as video does.
dimensions=()
[[ $size == 1080p || $size == both ]] && dimensions+=(1920x1080)
[[ $size == 4k || $size == both ]] && dimensions+=(3840x2160)
for dimension in "${dimensions[@]}"; do
  clip="$work/testsrc2-$dimension.bgra"
  if [[ ! -f "$clip" ]]; then
    ffmpeg -v error -f lavfi -i "testsrc2=size=$dimension:rate=4" -frames:v 8 \
      -pix_fmt bgra -f rawvideo "$clip.partial"
    mv "$clip.partial" "$clip"
  fi
done

"$app/Contents/MacOS/FXBench" --input "$work" ${bench_args[@]+"${bench_args[@]}"}
