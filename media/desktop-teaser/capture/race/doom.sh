#!/usr/bin/env bash
# doom.sh: the same Freedoom demo on all six machines at once
E=$(readlink -f /tmp/race/env)
pkill -f '[c]rispy-doom -iwad'; sleep 0.5
for n in 1 2 3 4 5 6; do
 h=/tmp/race/home/$n/doom; mkdir -p $h
 ( cd $h; HOME=$h SDL_AUDIODRIVER=dummy SDL_VIDEODRIVER=x11 DISPLAY=:$((20+n)) exec setsid nohup $E/bin/crispy-doom -iwad $E/share/games/doom/freedoom1.wad -window -geometry ${GEO:-1280x720} -nosound -playdemo ${DEMO:-demo1} > doom.log 2>&1 < /dev/null ) &
done
