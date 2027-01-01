# Everything on the recorded machines: three desktops, their apps and the tools to film them.
with import <nixpkgs> { };
let
  k = kdePackages;
  env = name: paths: buildEnv { inherit name paths; ignoreCollisions = true; pathsToLink = [ "/bin" "/share" "/lib" "/etc" "/libexec" ]; };
  # Mesa on the LLVM that Blender's shading library uses. Two LLVMs in one process crash it.
  mesa19 = (mesa.override { llvmPackages = llvmPackages_19; }).overrideAttrs (o: {
    outputs = [ "out" ]; postInstall = ""; postFixup = ""; separateDebugInfo = false; doCheck = false;
    buildInputs = o.buildInputs ++ [ libxml2 ];
    mesonAutoFeatures = "disabled";
    mesonFlags = [
      "--sysconfdir=/etc" "-Dplatforms=x11" "-Dgallium-drivers=llvmpipe,softpipe" "-Dvulkan-drivers=" "-Dglvnd=enabled"
      "-Dgbm=disabled" "-Dllvm=enabled" "-Degl=enabled" "-Dglx=dri" "-Dgles1=disabled" "-Dgles2=enabled" "-Dshared-glapi=enabled" "-Dvideo-codecs="
    ];
  });
in rec {
  base = env "rec-base" ([
    bubblewrap dbus xdotool wmctrl xvfb ffmpeg pipewire wireplumber coreutils gnugrep gnused gawk findutils procps util-linux less gcc git which ncurses
    bashInteractive glib.bin gobject-introspection graphene gtk4 atk gdk-pixbuf pango.out harfbuzz xrandr xrdb xprop shared-mime-info jetbrains-mono
    cacert cargo rustc btop (python3.withPackages (p: [ p.dbus-python p.pygobject3 p.numpy p.pillow p.xlib ]))
  ] ++ (with gst_all_1; [ gstreamer.out gstreamer.bin gst-plugins-base gst-plugins-good gst-plugins-ugly ]));
  gnome = env "rec-gnome" [
    gnome-shell mutter gnome-session gnome-settings-daemon gsettings-desktop-schemas adwaita-icon-theme adwaita-fonts glycin-loaders ptyxis nautilus
    gnome-text-editor loupe gnome-control-center gnome-calendar glib dconf dconf.lib
  ];
  kde = env "rec-kde" (with k; [
    plasma-workspace plasma-desktop kwin-x11 kwin breeze breeze-icons plasma-workspace-wallpapers konsole dolphin kate systemsettings plasma-integration
    kde-cli-tools kded kglobalacceld kactivitymanagerd qqc2-desktop-style milou kio-extras kdegraphics-thumbnailers plasma-pa plasma-nm noto-fonts
    hack-font layer-shell-qt libplasma kirigami qtdeclarative qtsvg kconfig kservice kdeplasma-addons kwindowsystem kdecoration frameworkintegration
    kimageformats qtimageformats powerdevil bluedevil kscreen sonnet
  ]);
  xfce = env "rec-xfce" [ xfce4-session xfce4-panel xfdesktop xfwm4 xfce4-settings thunar xfconf greybird elementary-xfce-icon-theme ];
  apps = env "rec-apps" [ vscodium firefox blender krita ];
  mesa = mesa19;
  driver = pkgs.mesa.out;
  fonts = writeText "fonts.conf" ''
    <?xml version="1.0"?><!DOCTYPE fontconfig SYSTEM "fonts.dtd"><fontconfig>
    <dir>${base}/share/fonts</dir><dir>${gnome}/share/fonts</dir><dir>${kde}/share/fonts</dir><cachedir>/home/dev/.cache/fontconfig</cachedir>
    <match target="font"><edit name="antialias"><bool>true</bool></edit><edit name="hinting"><bool>true</bool></edit><edit name="hintstyle"><const>hintslight</const></edit><edit name="rgba"><const>none</const></edit></match>
    <alias binding="strong"><family>sans</family><prefer><family>Adwaita Sans</family></prefer></alias>
    <alias binding="strong"><family>sans-serif</family><prefer><family>Adwaita Sans</family></prefer></alias>
    <alias binding="strong"><family>system-ui</family><prefer><family>Adwaita Sans</family></prefer></alias>
    <alias binding="strong"><family>monospace</family><prefer><family>JetBrains Mono</family></prefer></alias>
    </fontconfig>
  '';
}
