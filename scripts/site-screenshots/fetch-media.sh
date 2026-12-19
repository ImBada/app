#!/bin/zsh
# Downloads the Blender open movie clips used in the site screenshots into <dir>.
# Usage: fetch-media.sh <dir>
#
# Sintel and Tears of Steel are 3-minute 1080p/720p cuts from download.blender.org
# (Sintel comes zipped, so it is downloaded whole first). Charge only appears
# as a playlist row, so a small 360p YouTube cut is enough.
# All three are CC BY (Blender Foundation / Blender Studio).
set -euo pipefail
dir=${1:?usage: fetch-media.sh <dir>}
mkdir -p "$dir"
cd "$dir"

cut_clip() { # <url> <start s> <out>
  [[ -s "$3" ]] && return
  ffmpeg -nostdin -v error -ss "$2" -t 180 -i "$1" -map 0:v:0 -map 0:a:0 \
    -c:v libx264 -preset fast -crf 18 -pix_fmt yuv420p -c:a aac -b:a 192k -ac 2 \
    -movflags +faststart "$3.part.mp4"
  mv "$3.part.mp4" "$3"
}

if [[ ! -s "Sintel - Blender Open Movie.mp4" ]]; then
  # download.blender.org now serves Sintel only zipped (1.1 GB), so fetch, unzip, cut, delete.
  curl -fL -C - -o Sintel.2010.1080p.mkv.zip https://download.blender.org/durian/movies/Sintel.2010.1080p.mkv.zip
  unzip -o -j Sintel.2010.1080p.mkv.zip '*Sintel.2010.1080p.mkv'
  cut_clip Sintel.2010.1080p.mkv 150 "Sintel - Blender Open Movie.mp4"
  rm -f Sintel.2010.1080p.mkv Sintel.2010.1080p.mkv.zip
fi
cut_clip https://download.blender.org/demo/movies/ToS/tears_of_steel_720p.mov 60 "Tears of Steel - Blender Open Movie.mp4"

if [[ ! -s "Charge - Blender Open Movie.mp4" ]]; then
  # The app's bundled yt-dlp is newer than most system copies. YouTube now hands out
  # only storyboards to the default clients, so use the app's own Deno runtime and
  # player client (WebBrowserWaveformService+YTDLP.swift).
  ytdlp=/Applications/VJDeck.app/Contents/Resources/yt-dlp/yt-dlp_macos
  deno=/Applications/VJDeck.app/Contents/Helpers/deno
  [[ -x $ytdlp ]] || ytdlp=yt-dlp
  "$ytdlp" --no-warnings --ffmpeg-location "$(dirname "$(command -v ffmpeg)")" \
    --js-runtimes "deno:$deno" --extractor-args 'youtube:player_client=visionos;skip=hls' \
    -f 'bv*[height<=360][vcodec^=avc1]+ba[ext=m4a]/b[height<=360]' --merge-output-format mp4 \
    --http-chunk-size 10M -o "charge-full.%(ext)s" \
    "https://www.youtube.com/watch?v=UXqq0ZvbOnk"
  # --download-sections hands the media URL to ffmpeg, which YouTube refuses (403), so
  # download the whole 360p film and cut it here.
  ffmpeg -nostdin -v error -ss 20 -t 180 -i charge-full.mp4 -c copy -movflags +faststart \
    "Charge - Blender Open Movie.part.mp4"
  mv "Charge - Blender Open Movie.part.mp4" "Charge - Blender Open Movie.mp4"
  rm -f charge-full.mp4
fi
ls -1 "$dir"
