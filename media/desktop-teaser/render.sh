#!/usr/bin/env bash
# Renders a film to out/.
#   render.sh            voxl-desktop-teaser.mp4, from src/film.js, without sound
#   render.sh glimpse    voxl-desktop-teaser-glimpse.mp4, from src/glimpse.js, with music.py
#   render.sh launch     voxl-desktop-launch.mp4, from src/launch.js, with launch-music.py
set -euo pipefail
cd "$(dirname "$0")"
[ -n "${IN_NIX_SHELL:-}" ] || exec nix-shell --run "./render.sh ${1:-}"
[ -d "${FOOTAGE:-footage}" ] || { echo "No footage. README.md says how to record it." >&2; exit 1; }

export FILM=${1:-film}
name=voxl-desktop-teaser${1:+-$1}
score=music.py level=4.2
[ "$FILM" != launch ] || { name=voxl-desktop-launch; score=launch-music.py level=5.1; }
rm -rf "out/$FILM"
node frames.mjs "out/$FILM"
music=()
if [ "$FILM" != film ]; then
  python3 "$score" out/music.wav
  music=(-i out/music.wav -c:a aac -b:a 256k)
fi
ffmpeg -v error -y -framerate 60 -i "out/$FILM/%05d.png" "${music[@]}" \
  -vf "scale=out_color_matrix=bt709:out_range=tv:flags=accurate_rnd+full_chroma_int,format=yuv420p" \
  -c:v libx264 -preset slow -crf 13 -profile:v high -level "$level" -g 120 -bf 2 \
  -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv \
  -movflags +faststart "out/$name.mp4"
