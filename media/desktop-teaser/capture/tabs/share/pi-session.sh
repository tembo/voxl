echo "export DBUS_SESSION_BUS_ADDRESS='$DBUS_SESSION_BUS_ADDRESS'" > ~/.film-bus
mkdir -p ~/Desktop ~/Downloads ~/Documents ~/Pictures
bash -x /usr/bin/startx-rpd > ~/session.log 2>&1; sleep 9999
