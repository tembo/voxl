#!/usr/bin/env bash
# machine.sh <n>: an Xfce desktop on display :2n, with its own look
n=$1; d=:$((20+n)); E=/tmp/race/env
names=(x workshop atlas forge orchard beacon tundra)
walls=(x Kay Canopee ScarletTree Volna Honeywave MilkyWay)
W=$(ls $E/share/wallpapers/${walls[n]}/contents/images/* | grep -E '[0-9]+x[0-9]+' | sort -t/ -k9 -V | tail -1)
export HOME=/tmp/race/home/$n XDG_RUNTIME_DIR=/tmp/race/home/$n/run; mkdir -p $XDG_RUNTIME_DIR; chmod 700 $XDG_RUNTIME_DIR
export XDG_DATA_DIRS=$E/share XDG_CONFIG_DIRS=$E/etc/xdg PATH=$E/bin:$PATH XDG_CURRENT_DESKTOP=XFCE NO_AT_BRIDGE=1
unset DBUS_SESSION_BUS_ADDRESS WAYLAND_DISPLAY SESSION_MANAGER
export DISPLAY=$d
Xvfb $d -screen 0 1920x1080x24 -dpi 96 -nolisten tcp -noreset & sleep 1
export W n
exec dbus-run-session --config-file=$(readlink -f $E/share/dbus-1/session.conf) -- bash -c '
q() { xfconf-query -c "$1" -p "$2" -n -t "$3" -s "$4"; }
q xsettings /Net/ThemeName string Greybird; q xsettings /Net/IconThemeName string elementary-xfce; q xsettings /Xft/DPI int 120
q xfwm4 /general/theme string $([ $((n%2)) = 0 ] && echo Greybird-dark || echo Greybird); q xfwm4 /general/use_compositing bool false
q xfce4-desktop /desktop-icons/style int 0
for m in monitorscreen monitor0 monitorVNC-0; do q xfce4-desktop /backdrop/screen0/$m/workspace0/last-image string "$W"; done
xfsettingsd & sleep 1; xfwm4 & xfce4-panel & xfdesktop & sleep 3
xfconf-query -c xfce4-panel -p /panels -n -a -t int -s 1; pkill -P $$ xfce4-panel; sleep 1; xfce4-panel & 
wait'
