#!/bin/bash
pkill -9 Xvfb; rm -f /tmp/x.log
mkdir -p /run/dbus /run/user/1000; chown pi /run/user/1000; chmod 700 /run/user/1000; rm -f /tmp/.X72-lock /tmp/.X11-unix/X72; dbus-daemon --system --fork
which Xvfb >/dev/null || (apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq xvfb x11-xserver-utils >/dev/null 2>&1)
su pi -c 'Xvfb :72 -screen 0 1680x1050x24 -dpi 96 -nolisten tcp -noreset > /tmp/x.log 2>&1' &
sleep 2
exec su - pi -c 'export DISPLAY=:72 XDG_RUNTIME_DIR=/run/user/1000 XDG_SESSION_TYPE=x11 LIBGL_ALWAYS_SOFTWARE=1 LANG=C.UTF-8 NO_AT_BRIDGE=1; exec dbus-run-session -- bash /share/pi-session.sh'
