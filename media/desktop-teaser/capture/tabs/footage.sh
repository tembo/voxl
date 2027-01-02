#!/usr/bin/env bash
# footage.sh <take> <footage folder>: everything src/launch.js draws from. Run it in /tmp/tabs, with
# take/, take2/ and take3/ there, and Python with numpy, pillow and scipy.
set -euo pipefail
T=$1 F=$2; mkdir -p "$F"/{win,full,mac}
Z=$(python3 -c "z=float(open('$T/keys.log').readline().split()[1]); s=float(open('$T/rec.log').readline().split()[1]); print(z-s+2/60)")
RGB=scale=in_color_matrix=bt709:flags=accurate_rnd+full_chroma_int,format=rgb24
JPG=scale=in_color_matrix=bt709:out_color_matrix=bt601:out_range=pc:flags=accurate_rnd,format=yuvj444p
S="setpts=PTS-$Z/TB,fps=60:start_time=0,tpad=stop_mode=clone:stop_duration=3,trim=end_frame=886"
# The window alone, and the overview it ends on.
ffmpeg -v error -y -i "$T/film.mov" -filter_complex "$S,split[a][b];[a]crop=2086:1380:240:66,$JPG[a];[b]select=eq(n\,885),$RGB[b]" \
  -map "[a]" -q:v 2 "$F/win/%04d.jpg" -map "[b]" -frames:v 1 "$F/overview.png"
# What each machine shows in full screen.
python3 scene/pics.py take2 linux 0 "$F/full/linux" 13.9 560
python3 scene/pics.py take mac 3 "$F/full/mac" 20 1
python3 scene/pics.py take pi 3 "$F/full/pi" 20 1
# What was filmed again to hold longer: Windows' first line, and Linux's second.
python3 scene/pics.py take windows 1 first 2.5 75
python3 scene/pics.py take windows 4 later 13.5 147
python3 scene/longer.py first later "$F/full/hello"
# Windows in full screen, still with its first line.
python3 scene/pics.py take windows 4 game 13.55 170
mkdir -p "$F/full/windows"
ffmpeg -v error -y -i game/%04d.jpg -i "$F/full/hello/0100.jpg" -filter_complex "[1]crop=724:224:100:478[line];[0][line]overlay=100:478:format=yuv444" -pix_fmt yuvj444p -q:v 2 "$F/full/windows/%04d.jpg"
python3 scene/pics.py take3 linux 0 "$F/full/tabs" 0 165
# The Mac around it: the wallpaper, and the menu bar, icons and file cut out of the recording.
ffmpeg -v error -y -i "$T/desk.mov" -vf "$RGB" -frames:v 1 desk.png
for t in 0.5 9.15; do ffmpeg -v error -y -ss "$(python3 -c "print($Z+$t)")" -i "$T/film.mov" -vf "$RGB" -frames:v 1 g$t.png; done
python3 scene/paper.py wallpaper.png
python3 scene/assets.py "$F/mac/"; python3 scene/track.py "$T" "$Z" "$F/ghost.json"
