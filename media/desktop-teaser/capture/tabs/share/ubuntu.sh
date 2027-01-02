#!/bin/bash
pkill -9 Xvfb; rm -f /tmp/x.log
# in the box, as root: a system bus, then the desktop as sam on :71
id ubuntu >/dev/null 2>&1 && userdel -r ubuntu; usermod -u 1000 sam; rm -rf /tmp/.X71* /home/sam/.cache
rm -rf /run/systemd; mkdir -p /run/dbus /run/user/1000; chown sam /run/user/1000; chmod 700 /run/user/1000; rm -f /tmp/.X71-lock /tmp/.X11-unix/X71; dbus-daemon --system --fork
su sam -c 'Xvfb :71 -screen 0 1680x1050x24 -dpi 96 -nolisten tcp -noreset +extension GLX > /tmp/x.log 2>&1' &
sleep 2
exec su - sam -c 'export DISPLAY=:71 XDG_RUNTIME_DIR=/run/user/1000 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=ubuntu:GNOME GNOME_SHELL_SESSION_MODE=ubuntu DESKTOP_SESSION=ubuntu XDG_DATA_DIRS=/usr/share/ubuntu:/usr/share/gnome:/usr/local/share:/usr/share LIBGL_ALWAYS_SOFTWARE=1 LANG=C.UTF-8 NO_AT_BRIDGE=1; exec dbus-run-session -- bash /share/ubuntu-session.sh'
