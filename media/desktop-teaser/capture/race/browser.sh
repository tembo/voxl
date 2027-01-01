#!/usr/bin/env bash
# a Chromium window with one noVNC tab per machine, on its own display :30
E=$(readlink -f /tmp/race/env); S=${SCALE:-1}
pkill -f 'user-data-dir=/tmp/race/browse[r]'; pkill -f '^Xvfb :3[0]'; sleep 0.5; rm -rf /tmp/race/browser
w=$((1040*S)) h=$((624*S))
setsid nohup $E/bin/Xvfb :30 -screen 0 ${w}x${h}x24 -nolisten tcp -noreset > /dev/null 2>&1 < /dev/null & sleep 1
urls=(); for n in 1 2 3 4 5 6; do urls+=("http://127.0.0.1:$((6920+n))/vnc.html"); done
DISPLAY=:30 setsid nohup $E/bin/chromium --no-sandbox --test-type --user-data-dir=/tmp/race/browser --no-first-run --no-default-browser-check --force-device-scale-factor=$S --window-position=0,0 --window-size=1040,624 --disable-gpu --remote-debugging-port=9333 "${urls[@]}" > browser.log 2>&1 < /dev/null &
