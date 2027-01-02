#!/usr/bin/env bash
# footage.sh <take> <footage folder>: the take as 60 frames a second, from the film's start
T=$1 F=$2 RGB=scale=in_color_matrix=bt709:flags=accurate_rnd+full_chroma_int,format=rgb24,setparams=color_primaries=unknown:color_trc=unknown; rm -rf "$F"; mkdir -p "$F"
Z=$(python3 -c "z=float(open('$T/keys.log').readline().split()[1]); s=float(open('$T/rec.log').readline().split()[1]); print(z-s+2/60)"); echo "from $Z"
ffmpeg -v error -y -i $T/film.mov -filter_complex "setpts=PTS-$Z/TB,fps=60:start_time=0,tpad=stop_mode=clone:stop_duration=3,trim=end_frame=886,split[a][b];[a]scale=1920:1080:flags=lanczos:in_color_matrix=bt709:out_color_matrix=bt601:out_range=pc,format=yuvj444p[a];[b]select=eq(n\,885),$RGB[b]" -map "[a]" -q:v 1 -qmin 1 "$F/%04d.jpg" -map "[b]" -frames:v 1 "$F/overview.png"
ffmpeg -v error -y -i $T/desk.mov -vf $RGB -frames:v 1 "$F/desk.png"; ls "$F" | wc -l
