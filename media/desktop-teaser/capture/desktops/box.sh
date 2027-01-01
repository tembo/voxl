#!/usr/bin/env bash
# box.sh <home> <hostname> <desktop> <command ...>: runs it as an invented user on an invented host.
cd "$(dirname "$0")"
home=$1 host=$2 desktop=$3; shift 3
B=$(readlink -f env-base) D=$(readlink -f env-$desktop) A=$(readlink -f env-apps)
mkdir -p homes/$home run/$home; rm -rf run/$home/*; chmod 700 run/$home
echo 'dev:x:1000:100:dev:/home/dev:/bin/bash' > passwd; echo 'users:x:100:' > group
exec $B/bin/bwrap --die-with-parent --unshare-uts --unshare-pid --unshare-ipc --hostname $host --dev-bind /dev /dev --proc /proc --tmpfs /tmp \
  --bind run/x11 /tmp/.X11-unix --ro-bind /nix /nix --ro-bind "$(readlink -f env-fonts)" /etc/fonts/fonts.conf \
  --ro-bind passwd /etc/passwd --ro-bind group /etc/group --ro-bind "$(readlink -f /etc/resolv.conf)" /etc/resolv.conf --ro-bind /sys /sys --ro-bind "$(readlink -f env-driver)" /run/opengl-driver \
  --bind run/$home /run/user/1000 --bind homes/$home /home/dev --bind repo /home/dev/Projects/voxl --bind . /rec \
  --symlink $B/bin/bash /bin/sh --symlink $B/bin/bash /bin/bash --symlink $B/bin/env /usr/bin/env --chdir /home/dev --clearenv \
  --setenv HOME /home/dev --setenv USER dev --setenv LOGNAME dev --setenv SHELL /bin/bash --setenv LANG C.UTF-8 --setenv TZ UTC \
  --setenv XDG_RUNTIME_DIR /run/user/1000 --setenv PATH $D/bin:$B/bin:$A/bin --setenv XDG_DATA_DIRS $D/share:$B/share:$A/share \
  --setenv XDG_CONFIG_DIRS $D/etc/xdg --setenv QT_PLUGIN_PATH $D/lib/qt-6/plugins --setenv QML2_IMPORT_PATH $D/lib/qt-6/qml \
  --setenv GST_PLUGIN_SYSTEM_PATH_1_0 $B/lib/gstreamer-1.0 --setenv GI_TYPELIB_PATH $B/lib/girepository-1.0:$D/lib/girepository-1.0 \
  --setenv SSL_CERT_FILE $B/etc/ssl/certs/ca-bundle.crt --setenv CARGO_HTTP_CAINFO $B/etc/ssl/certs/ca-bundle.crt --setenv LIBGL_ALWAYS_SOFTWARE 1 --setenv LP_NUM_THREADS 12 --setenv WALLS "$(readlink -f env-kde)/share/wallpapers" \
  --setenv DBUS_SYSTEM_BUS_ADDRESS unix:path=/tmp/sysbus --setenv BUS $B/share/dbus-1/session.conf "$@"
