#!/usr/bin/env bash
# Turns recordings (workshop.mkv, atlas.mkv and the stills, as PNG) into what the film reads.
#   footage.sh <folder with recordings> [footage folder]
set -euo pipefail
from=$1 to=${2:-$(dirname "$0")/../footage}
mkdir -p "$to"/{workshop,atlas}
for m in workshop atlas; do
  ffmpeg -v error -y -i "$from/$m.mkv" -start_number 0 -pix_fmt yuvj444p -q:v 1 "$to/$m/%04d.jpg" &
  cp "$from/$m.json" "$to/"
done
wait
cp "$from"/{forge,orchard,beacon,tundra,arrow-gnome,arrow-kde}.png "$to/"
