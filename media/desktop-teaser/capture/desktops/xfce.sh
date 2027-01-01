# In the box: an Xfce session on a virtual display, with the crate's own documentation in Firefox.
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
  dbus-daemon --config-file=$BUS --address=$DBUS_SYSTEM_BUS_ADDRESS --fork --nopidfile
  Xvfb :8 -screen 0 2560x1600x24 -dpi 96 -nolisten tcp -noreset +extension RANDR +extension GLX & sleep 1
  export DISPLAY=:8 XDG_CURRENT_DESKTOP=XFCE XDG_SESSION_TYPE=x11 DESKTOP_SESSION=xfce
  exec dbus-run-session --config-file=$BUS -- bash /rec/xfce.sh "$1"
fi
q() { xfconf-query -c "$1" -p "$2" -n -t "$3" -s "$4"; }
q xsettings /Net/ThemeName string Greybird; q xsettings /Net/IconThemeName string elementary-xfce; q xsettings /Xft/DPI int 144; q xsettings /Gtk/FontName string 'Noto Sans 10'
q xfwm4 /general/theme string Greybird-xhdpi; q xfwm4 /general/title_font string 'Noto Sans Bold 10'
q xfce4-panel /panels/panel-1/size uint 44; q xfce4-panel /panels/panel-1/icon-size uint 28; q xfce4-desktop /desktop-icons/style int 0
q xfce4-desktop /backdrop/screen0/monitorscreen/workspace0/last-image string "$WALLS/DarkestHour/contents/images/2560x1600.jpg"
xfsettingsd & sleep 1; xfwm4 & xfce4-panel & xfdesktop & sleep 4
xfconf-query -c xfce4-panel -p /panels -n -a -t int -s 1; pkill xfce4-panel; sleep 1; xfce4-panel &
mkdir -p ~/ff; cp /rec/firefox.js ~/ff/user.js
firefox --no-remote --profile ~/ff "file://$HOME/Projects/voxl/target/doc/src/voxl/video.rs.html" & sleep 16
python3 /rec/screen.py "$1"
