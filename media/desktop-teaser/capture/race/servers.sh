#!/usr/bin/env bash
E=$(readlink -f /tmp/race/env)
[ -d /tmp/race/web ] || { cp -rL $E/share/webapps/novnc /tmp/race/web; chmod -R u+w /tmp/race/web; echo '{"autoconnect":true,"resize":"scale","view_only":true,"reconnect":true}' > /tmp/race/web/defaults.json; }
names=(x workshop atlas forge orchard beacon tundra)
for n in 1 2 3 4 5 6; do
 DISPLAY=:$((20+n)) HOME=/tmp/race/home/$n setsid nohup voxl --port=$((6910+n)) --framerate=60 --audio-enabled=false --enable-clipboard=false --enable-basic-auth=false --read-only --file-transfers=none --files-root=/tmp/race/home/$n/doom > voxl$n.log 2>&1 < /dev/null &
 # noVNC as in bench/env/novnc.sh, only on this machine
 $E/bin/x11vnc -bg -display :$((20+n)) -forever -wait 50 -shared -viewonly -desktop ${names[n]} -localhost -rfbport $((5910+n)) -nopw -o vnc$n.log >/dev/null 2>&1
 setsid nohup $E/bin/websockify --web /tmp/race/web 127.0.0.1:$((6920+n)) 127.0.0.1:$((5910+n)) > ws$n.log 2>&1 < /dev/null &
done
