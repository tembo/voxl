#!/usr/bin/env bash
# take.sh voxl|novnc: films one side. The game starts 5 s before the film does.
cd /tmp/race; ./doom.sh; G=$(python3 -c 'import time;print(time.time()+5)')
if [ $1 = voxl ]; then env/bin/python3 session.py $G plan.json voxl; exit; fi
mkdir -p novnc
( sleep 1.5; exec timeout -s INT 16 ffmpeg -v error -y -f x11grab -framerate 60 -video_size 2080x1248 -draw_mouse 0 -i :30 -copyts -c:v libx264 -preset ultrafast -qp 4 -pix_fmt yuv444p novnc/take.mkv ) &
rec=$!
DISPLAY=:30 python3 - $G <<'P'
import json,subprocess,sys,time
g=float(sys.argv[1]); log=[]
for a,m in json.load(open('plan.json'))['switch']:
    time.sleep(max(0,g+a-time.time())); subprocess.run(['env/bin/xdotool','key','--clearmodifiers',f'ctrl+{m}']); log.append([time.time()-g,m])
json.dump({'start':g,'log':log},open('novnc/log.json','w'))
P
wait $rec; ffprobe -v error -show_entries format=start_time,duration -of csv novnc/take.mkv; cat novnc/log.json; cat /proc/loadavg
