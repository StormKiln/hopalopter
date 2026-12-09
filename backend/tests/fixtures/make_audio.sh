#!/usr/bin/env bash
# Regenerates the 1-second silent audio fixtures (committed; CI does not need ffmpeg).
# Requires ffmpeg with libmp3lame:  tests/fixtures/make_audio.sh
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)/content/legends/season-01"
mkdir -p "$dir"
src=(-f lavfi -i "anullsrc=r=22050:cl=mono" -t 1 -map_metadata -1)
ffmpeg -y -loglevel error "${src[@]}" -c:a aac -b:a 8k -movflags +faststart \
  "$dir/1 The Pumpkin of Magic Woods (Part I).m4a"
ffmpeg -y -loglevel error "${src[@]}" -c:a libmp3lame -b:a 16k -write_xing 0 \
  "$dir/6 Cookie KItten.mp3"
ls -l "$dir"
