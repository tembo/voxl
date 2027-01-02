#!/usr/bin/env bash
# apps.sh: opens what every machine has on screen. The film starts at the time in /tmp/tabs/start.
cd /tmp/tabs; E=$(readlink -f env); X=$E/libexec/xscreensaver
pkill -f '[t]ype.py'; pkill -f '[x]fce4-terminal'; pkill -f '[c]rispy-doom -iwad'; pkill -f '[x]screensaver/'; pkill -f '[T]hunar'; pkill -f '[t]hunar'; sleep 0.4
on() { n=$1; shift; ( cd /tmp/tabs/home/$n; . ./bus; export HOME=$PWD XDG_RUNTIME_DIR=$PWD/run DISPLAY=:6$n XDG_DATA_DIRS=$E/share XDG_CONFIG_DIRS=$E/etc/xdg PATH=$E/bin:$PATH NO_AT_BRIDGE=1 FONTCONFIG_FILE=/tmp/tabs/fonts.conf SDL_AUDIODRIVER=dummy SDL_VIDEODRIVER=x11; exec setsid nohup "$@" > app.log 2>&1 < /dev/null ) & }
term() { n=$1 size=$2 geo=$3; on $n xfce4-terminal --disable-server --hide-menubar --hide-scrollbar --hide-toolbar --title "$4" --font "JetBrains Mono Bold $size" --geometry $geo -x python3 /tmp/tabs/type.py /tmp/tabs/lines.json $n; }
term 1 92 10x4+72+440 home
term 2 92 10x2+72+110 work
term 3 92 10x2+72+560 server
term 4 92 10x1+72+90 arcade
term 5 92 10x2+72+1090 studio
term 6 92 10x1+72+1260 lab
on 4 crispy-doom -iwad $E/share/games/doom/freedoom1.wad -window -geometry 960x720 -nosound -playdemo demo1
on 5 $X/headroom --delay 8000 -geometry 1184x900
on 6 $X/flyingtoasters --delay 8000 -geometry 1184x1040
# The folder the dropped file goes to. It opens while another machine is in front.
TQ() { on 2 xfconf-query -c thunar -p /$1 -n -t $2 -s "$3"; sleep 0.05; }
TQ last-side-pane string THUNAR_SIDEPANE_TYPE_NONE; TQ last-side-pane string void; TQ last-location-bar string void; TQ last-menubar-visible bool false; TQ last-statusbar-visible bool false; TQ last-icon-view-zoom-level string THUNAR_ZOOM_LEVEL_400_PERCENT; TQ last-view string ThunarIconView; TQ last-toolbar-visible bool false
rm -f home/2/Downloads/*
( python3 - <<'P'
import time; time.sleep(max(0, float(open('/tmp/tabs/start').read()) + 5 - time.time()))
P
on 2 thunar /tmp/tabs/home/2/Downloads; sleep 1.5; DISPLAY=:62 $E/bin/wmctrl -r Downloads -e 0,72,620,700,560; DISPLAY=:62 $E/bin/wmctrl -a work ) > /dev/null 2>&1 &
sleep 1.6
at() { DISPLAY=:6$1 $E/bin/wmctrl -r "$2" -e 0,$3; }
at 4 Crispy 184,420,-1,-1; at 5 Headroom 72,90,1184,900; at 6 Toasters 72,90,1184,1040
for n in 1 2 3 4 5 6; do DISPLAY=:6$n $E/bin/xdotool mousemove 1327 1623; done
for n in 4 5 6; do DISPLAY=:6$n $E/bin/wmctrl -l | cut -c1-80; done
DISPLAY=:64 $E/bin/wmctrl -a arcade; DISPLAY=:65 $E/bin/wmctrl -a studio; DISPLAY=:66 $E/bin/wmctrl -a lab; true
