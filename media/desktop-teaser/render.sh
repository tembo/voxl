#!/usr/bin/env bash
# Renders the film to out/: voxl-desktop-teaser.mp4, and the same without sound.
set -euo pipefail
cd "$(dirname "$0")"
[ -n "${MONO_FONT:-}" ] || exec nix-shell --run ./render.sh

rm -rf out/film
# Drawn at twice the size and scaled down, for smooth edges and slow moves without shimmer.
node frames.mjs out/film film 2 0 15 &
frames=$!
python3 sound.py out/sound.wav
wait $frames

ffmpeg -v error -y -framerate 60 -i out/film/%05d.png \
  -vf "scale=1920:1080:flags=area:out_color_matrix=bt709:out_range=tv,format=yuv420p" \
  -c:v libx264 -preset slow -crf 13 -profile:v high -level 4.2 -g 120 -bf 2 \
  -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv \
  -movflags +faststart out/voxl-desktop-teaser-silent.mp4
ffmpeg -v error -y -i out/voxl-desktop-teaser-silent.mp4 -i out/sound.wav \
  -map 0:v -map 1:a -c:v copy -c:a aac -b:a 256k -movflags +faststart out/voxl-desktop-teaser.mp4
