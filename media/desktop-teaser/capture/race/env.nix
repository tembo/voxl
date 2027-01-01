with import <nixpkgs> {};
buildEnv { name="race"; ignoreCollisions=true; pathsToLink=["/bin" "/share" "/lib" "/etc" "/libexec"];
 paths=[ crispy-doom freedoom x11vnc novnc python3Packages.websockify xfce4-session xfce4-panel xfdesktop xfwm4 xfce4-settings xfconf xfce4-terminal greybird elementary-xfce-icon-theme xvfb xdotool wmctrl dbus kdePackages.plasma-workspace-wallpapers chromium ffmpeg (python3.withPackages (p:[p.numpy p.pillow p.websockets p.av])) ]; }
