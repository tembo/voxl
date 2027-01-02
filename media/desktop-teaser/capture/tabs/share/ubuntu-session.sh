echo "export DBUS_SESSION_BUS_ADDRESS='$DBUS_SESSION_BUS_ADDRESS'" > ~/.film-bus
g() { gsettings set "$@"; }
g org.gnome.desktop.session idle-delay 0; g org.gnome.desktop.interface enable-hot-corners false; g org.gnome.desktop.interface cursor-blink false
g org.gnome.shell welcome-dialog-last-shown-version 999; g org.gnome.desktop.screensaver lock-enabled false
g org.gnome.shell favorite-apps "['org.gnome.Nautilus.desktop','org.gnome.Terminal.desktop','org.gnome.TextEditor.desktop','org.gnome.SystemMonitor.desktop','org.gnome.Calendar.desktop']"
gnome-shell --x11 --unsafe-mode > ~/.shell.log 2>&1 &
sleep 6; /usr/libexec/gsd-xsettings > /dev/null 2>&1 &
wait %1; sleep 9999
