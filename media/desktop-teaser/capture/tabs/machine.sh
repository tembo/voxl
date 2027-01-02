#!/usr/bin/env bash
# machine.sh <n>: one desktop on display :6n, without anything open
n=$1; E=$(readlink -f /tmp/tabs/env); walls=(x Kay ScarletTree Canopee Volna Honeywave MilkyWay)
W=$(ls $E/share/wallpapers/${walls[n]}/contents/images/* | grep -E '[0-9]+x[0-9]+' | sort -t/ -k9 -V | tail -1)
export HOME=/tmp/tabs/home/$n XDG_RUNTIME_DIR=/tmp/tabs/home/$n/run DISPLAY=:6$n; mkdir -p $XDG_RUNTIME_DIR; chmod 700 $XDG_RUNTIME_DIR
export XDG_DATA_DIRS=$E/share XDG_CONFIG_DIRS=$E/etc/xdg PATH=$E/bin:$PATH NO_AT_BRIDGE=1 FONTCONFIG_FILE=/tmp/tabs/fonts.conf XCURSOR_SIZE=32 W n
unset DBUS_SESSION_BUS_ADDRESS WAYLAND_DISPLAY SESSION_MANAGER
Xvfb :6$n -screen 0 1328x1624x24 -dpi 96 -nolisten tcp -noreset & sleep 1
exec dbus-run-session --config-file=$E/share/dbus-1/session.conf -- bash -c '
printf "export DBUS_SESSION_BUS_ADDRESS=%q\n" "$DBUS_SESSION_BUS_ADDRESS" > ~/bus
q() { xfconf-query -c "$1" -p "$2" -n -t "$3" -s "$4"; }
q xsettings /Net/ThemeName string Greybird; q xsettings /Net/IconThemeName string elementary-xfce; q xsettings /Gtk/FontName string "Inter 15"; q xsettings /Xft/DPI int 120
q xfwm4 /general/theme string $([ $((n%2)) = 0 ] && echo Greybird-dark-xhdpi || echo Greybird-xhdpi); q xfwm4 /general/use_compositing bool true; q xfwm4 /general/title_font string "Inter Semi-Bold 15"; q xfwm4 /general/shadow_opacity int 60
q xfwm4 /general/placement_mode string mouse
xfsettingsd & sleep 1; xfwm4 & sleep 1; feh --no-fehbg --bg-fill "$W"; wait'
