# In the box: a Plasma session on a virtual display, and then what the machine is recorded doing.
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
  dbus-daemon --config-file=$BUS --address=$DBUS_SYSTEM_BUS_ADDRESS --fork --nopidfile
  case $1 in atlas) n=5 ;; forge) n=6 ;; *) n=7 ;; esac
  Xvfb :$n -screen 0 2560x1600x24 -dpi 144 -nolisten tcp -noreset +extension RANDR +extension GLX & sleep 1
  export DISPLAY=:$n XDG_MENU_PREFIX=plasma- XDG_CURRENT_DESKTOP=KDE XDG_SESSION_TYPE=x11 KDE_FULL_SESSION=true KDE_SESSION_VERSION=6 DESKTOP_SESSION=plasmax11
  export QT_SCALE_FACTOR_ROUNDING_POLICY=PassThrough PLASMA_USE_QT_SCALING=1
  exec dbus-run-session --config-file=$BUS -- bash /rec/kde.sh "$1"
fi
case $1 in atlas) wall=Kite look=org.kde.breeze.desktop ;; forge) wall=Path look=org.kde.breezedark.desktop ;; *) wall=ColdRipple look=org.kde.breeze.desktop ;; esac
rm -rf ~/.config ~/.cache ~/.local; mkdir -p ~/.config
set_() { kwriteconfig6 --file "$1" --group "$2" --key "$3" "$4"; }
set_ kdeglobals KScreen ScaleFactor 1.5; set_ kcmfonts General forceFontDPI 144; set_ kscreenlockerrc Daemon Autolock false
set_ ksplashrc KSplash Theme None; set_ plasma-welcomerc General ShouldShow false; set_ kwinrc Compositing Enabled true
for e in blur contrast backgroundcontrast; do set_ kwinrc Plugins ${e}Enabled false; done
kbuildsycoca6; plasma-apply-lookandfeel -a $look
kwin_x11 --replace & sleep 2; kded6 & sleep 1; plasmashell & sleep 6
plasma-apply-wallpaperimage "$WALLS/$wall/contents/images/2560x1600.jpg"
# The pinned apps, and a tray without the icons for the sound and network a box doesn't have.
apps=applications:org.kde.dolphin.desktop,applications:org.kde.konsole.desktop,applications:org.kde.kate.desktop,applications:firefox.desktop
[ "$1" = atlas ] || apps=$apps,applications:blender.desktop
gdbus call --session --dest org.kde.plasmashell --object-path /PlasmaShell --method org.kde.PlasmaShell.evaluateScript \
  "for (const p of panels()) for (const w of p.widgets()) if (/icontasks|taskmanager/.test(w.type)) { w.currentConfigGroup=['General']; w.writeConfig('launchers','$apps'); w.reloadConfig(); }"
sleep 2; pkill plasmashell; sleep 1
sed -i -E '/^extraItems=/{s/,org\.kde\.plasma\.(volume|networkmanagement|notifications|battery|bluetooth|clipboard)//g;s/org\.kde\.plasma\.devicenotifier,//}' ~/.config/plasma-org.kde.plasma.desktop-appletsrc
plasmashell & sleep 5

window() { until wmctrl -l | grep "$1" | cut -d' ' -f1 | grep .; do sleep 1; done; }  # Waits for it to open.
case $1 in
  atlas)
    M=/rec/env-mesa; LD_LIBRARY_PATH=$M/lib LIBGL_DRIVERS_PATH=$M/lib/dri __EGL_VENDOR_LIBRARY_FILENAMES=$M/share/glvnd/egl_vendor.d/50_mesa.json \
      blender --window-geometry 90 130 2300 1270 --python /rec/island.py & sleep 14
    python3 /rec/atlas.py ;;
  forge)
    mkdir -p ~/.config/btop; echo 'custom_cpu_name = "x86_64"' > ~/.config/btop/btop.conf
    dolphin ~/Projects/voxl & konsole --workdir ~/Projects/voxl -e btop & sleep 4
    wmctrl -ir "$(window Dolphin)" -e 0,1420,640,1020,760; wmctrl -ir "$(window Konsole)" -e 0,110,90,1560,1080; wmctrl -ia "$(window Konsole)"
    sleep 12; python3 /rec/screen.py "$1" ;;
  beacon)
    mkdir -p ~/Pictures; cp -Lf "$WALLS/Mountain/contents/images/5120x2880.png" ~/Pictures/mountain.png; chmod u+w ~/Pictures/mountain.png
    krita --nosplash ~/Pictures/mountain.png & window Krita; sleep 8; wmctrl -ir "$(window Krita)" -e 0,170,90,2220,1330; sleep 3; python3 /rec/screen.py "$1" ;;
esac
