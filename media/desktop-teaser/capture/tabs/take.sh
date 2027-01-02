#!/usr/bin/env bash
cd /tmp/tabs; E=$(readlink -f env); echo $(( $(date +%s) + 10 )) > start
pkill -x voxl; sleep 0.3
for n in 1 2 3 4 5 6; do DISPLAY=:6$n setsid nohup voxl --port=695$n --framerate=60 --crf=18 --audio-enabled=false --enable-basic-auth=false --files-root=/tmp/tabs/home/$n > voxl$n.log 2>&1 < /dev/null & done
./apps.sh > apps.log 2>&1; python3 hands.py &
env/bin/python3 session.py $(cat start) plan.json take; env/bin/python3 pack.py take; cat /proc/loadavg
