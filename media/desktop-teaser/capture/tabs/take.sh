#!/usr/bin/env bash
# take.sh: films Ubuntu and the Pi, both at once
cd /tmp/tabs; pkill -x voxl; echo $(( $(date +%s) + 15 )) > share/start
docker exec -u sam ub bash -lc 'bash /share/ubuntu-apps.sh' > ub.log 2>&1 &
docker exec -u pi pi bash -lc 'bash /share/pi-apps.sh' > pi.log 2>&1 &
for n in 1 2; do DISPLAY=:7$n setsid nohup voxl --port=697$n --framerate=60 --crf=18 --audio-enabled=false --enable-basic-auth=false --files-root=/tmp/tabs/share > voxl$n.log 2>&1 < /dev/null & done
docker exec -u pi pi python3 -c "
import time,shutil; time.sleep(max(0,float(open('/share/start').read())+10.12-time.time())); shutil.copy2('/share/cups.jpg','/home/pi/Downloads/cups.jpg')" &
sleep 9; S=$(cat share/start)
node r/session.mjs linux 6971 $S r/plan.json take & node r/session.mjs pi 6972 $S r/plan.json take &
for t in 0.9 5.9 10.8 13.2; do python3 -c "import time; time.sleep(max(0,$S+$t-time.time()))"; for d in 71 72; do ffmpeg -v error -y -f x11grab -video_size 1680x1050 -i :$d -frames:v 1 look-$t-$d.png & done; done
sleep 5; ls -la take
