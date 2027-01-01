# In the box: a GNOME session without a display, and then what the machine is recorded doing.
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
  for p in gnome base; do for s in $(readlink -f /rec/env-$p)/share/gsettings-schemas/*; do XDG_DATA_DIRS=$XDG_DATA_DIRS:$s; done; done
  export XDG_DATA_DIRS XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_TYPE=wayland XDG_SESSION_CLASS=user XCURSOR_THEME=Adwaita XCURSOR_SIZE=24 GIO_EXTRA_MODULES=$(readlink -f /rec/env-gnome)/lib/gio/modules
  mkdir -p ~/.local/share/mime/packages; cp -Lf /rec/env-base/share/mime/packages/*.xml ~/.local/share/mime/packages/; chmod -R u+w ~/.local/share/mime; update-mime-database ~/.local/share/mime
  dbus-daemon --config-file=$BUS --address=$DBUS_SYSTEM_BUS_ADDRESS --fork --nopidfile
  exec dbus-run-session --config-file=$BUS -- bash /rec/gnome.sh "$1"
fi
export GTK_A11Y=none GSK_RENDERER=gl
case $1 in workshop) WALL=EveningGlow SCHEME=prefer-dark ;; *) WALL=FallenLeaf SCHEME=prefer-light ;; esac
i=org.gnome.desktop.interface b=org.gnome.desktop.background u=file://$WALLS/$WALL/contents/images/2560x1600.jpg
gsettings set $i clock-format 24h; gsettings set $i cursor-blink false; gsettings set $i monospace-font-name 'JetBrains Mono 11'; gsettings set $i color-scheme $SCHEME
gsettings set $i enable-hot-corners false; gsettings set org.gnome.desktop.session idle-delay 0; gsettings set org.gnome.shell welcome-dialog-last-shown-version 999
gsettings set org.gnome.desktop.wm.preferences button-layout ':minimize,maximize,close'
gsettings set org.gnome.mutter experimental-features "['scale-monitor-framebuffer']"
gsettings set $b picture-uri "$u"; gsettings set $b picture-uri-dark "$u"; gsettings set $b picture-options zoom
pipewire & sleep 0.5; wireplumber &
gnome-shell --headless --virtual-monitor 2560x1600@60 --no-x11 --unsafe-mode &
sleep 8; gdctl set --logical-monitor --primary --scale 1.6666666269302368 --monitor Meta-0

ev() { gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.gnome.Shell.Eval "$1"; }
# ev_place <class> <x> <y> <w> <h>: and brings it to the front
place() { ev "for (const w of global.get_window_actors().map(a => a.meta_window)) if (new RegExp('$1','i').test(w.get_wm_class()+'')) { w.unmaximize(); w.move_resize_frame(false,$2,$3,$4,$5); Main.activateWindow(w); }"; }
# GNOME starts in its overview, and can't leave it while that's still opening.
ready() {
  until ev 'if (Main.overview.visible) Main.overview.hide(); "" + Main.overview.visible' | grep -q '"false"'; do sleep 0.5; done
  ev "$(cat /rec/quiet.js)"; sleep 1.5
}
if [ "$1" = workshop ]; then
  mkdir -p ~/.config/VSCodium/User; cp /rec/editor.json ~/.config/VSCodium/User/settings.json
  rm -rf ~/.config/VSCodium/{Backups,User/workspaceStorage,User/globalStorage}
  # The real cargo without its wrapper, so that the terminal's title says "cargo test".
  cargo=$(grep -oE '/nix/store/[^"]*\.cargo-wrapped' "$(readlink -f "$(which cargo)")")
  cat > ~/.bashrc <<RC
. /rec/devenv; HISTFILE=/dev/null; export CARGO_TERM_COLOR=always
PS1='\[\e[1;34m\]\w\[\e[0m\] \[\e[1;32m\]❯\[\e[0m\] '; cd ~/Projects/voxl
cargo() { (exec -a cargo $cargo "\$@"); }
RC
  codium --ozone-platform=wayland --disable-gpu ~/Projects/voxl ~/Projects/voxl/src/encoder.rs ~/Projects/voxl/src/convert.rs & sleep 9
  ptyxis --standalone & sleep 4; ready
  for _ in 1 2; do place codium 40 62 1120 836; place ptyxis 330 434 720 452; sleep 1; done
  while [ $((10#$(date +%S))) -gt 12 ]; do sleep 0.5; done  # So that the clock doesn't tick.
  python3 /rec/workshop.py
else
  mkdir -p ~/Pictures; n() { cp -Lf "$(ls "$WALLS/$1"/contents/images/{2560x1600,3840x2160}.* 2>/dev/null | head -1)" ~/Pictures/"$2"; }
  n Autumn Autumn.jpg; n EveningGlow Boats.jpg; n BytheWater 'By the water.jpg'; n Canopee Canopy.png; n DarkestHour 'Darkest hour.jpg'
  n FallenLeaf 'Fallen leaf.jpg'; n Path 'Forest path.jpg'; n Kite Kite.jpg; n ColdRipple Pier.jpg; n summer_1am 'Summer night.jpg'; chmod u+w ~/Pictures/*
  nautilus -w ~/Pictures & sleep 5; loupe ~/Pictures/'Summer night.jpg' & sleep 4; ready
  for _ in 1 2; do place nautilus 60 70 900 620; place loupe 640 330 820 560; sleep 1.5; done
  python3 /rec/screen.py "$1"
fi
kill %1 %2 %3 2> /dev/null; exit 0
