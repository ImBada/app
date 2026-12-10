#!/bin/zsh
# Downloads the Blender open movie clips used in the site screenshots into <dir>.
# Usage: fetch-media.sh <dir>
#
# Sintel and Tears of Steel are 3-minute 1080p/720p cuts taken straight from
# download.blender.org (ffmpeg reads only the needed range). Charge only appears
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

cut_clip https://download.blender.org/durian/movies/Sintel.2010.1080p.mkv 150 "Sintel - Blender Open Movie.mp4"
cut_clip https://download.blender.org/demo/movies/ToS/tears_of_steel_720p.mov 60 "Tears of Steel - Blender Open Movie.mp4"

if [[ ! -s "Charge - Blender Open Movie.mp4" ]]; then
  # The app's bundled yt-dlp is newer than most system copies.
  ytdlp=/Applications/VJDeck.app/Contents/Resources/yt-dlp/yt-dlp_macos
  [[ -x $ytdlp ]] || ytdlp=yt-dlp
  "$ytdlp" --no-warnings --ffmpeg-location "$(dirname "$(command -v ffmpeg)")" -f 18 \
    --download-sections "*20-200" -o "Charge - Blender Open Movie.%(ext)s" \
    "https://www.youtube.com/watch?v=UXqq0ZvbOnk"
fi
ls -1 "$dir"
