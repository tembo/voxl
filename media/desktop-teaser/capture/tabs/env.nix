with import <nixpkgs> {};
buildEnv { name="tabs"; ignoreCollisions=true; pathsToLink=["/bin" "/share" "/lib" "/etc" "/libexec"];
 paths=[ feh xfce4-terminal thunar xfce4-settings xfconf xfwm4 tumbler greybird elementary-xfce-icon-theme jetbrains-mono inter noto-fonts dbus xvfb xdotool wmctrl crispy-doom freedoom xscreensaver kdePackages.plasma-workspace-wallpapers shared-mime-info (python3.withPackages (p:[p.numpy p.pillow p.websockets])) ]; }
