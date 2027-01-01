#!/usr/bin/env bash
# Renders the film to out/voxl-desktop-teaser.mp4. It has no sound.
set -euo pipefail
cd "$(dirname "$0")"
[ -n "${IN_NIX_SHELL:-}" ] || exec nix-shell --run ./render.sh
[ -d "${FOOTAGE:-footage}" ] || { echo "No footage. README.md says how to record it." >&2; exit 1; }

rm -rf out/film
node frames.mjs out/film
ffmpeg -v error -y -framerate 60 -i out/film/%05d.png \
  -vf "scale=out_color_matrix=bt709:out_range=tv:flags=accurate_rnd+full_chroma_int,format=yuv420p" \
  -c:v libx264 -preset slow -crf 13 -profile:v high -level 4.2 -g 120 -bf 2 \
  -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv \
  -movflags +faststart out/voxl-desktop-teaser.mp4
