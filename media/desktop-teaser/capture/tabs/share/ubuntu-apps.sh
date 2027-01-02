. ~/.film-bus; export DISPLAY=:71 XDG_RUNTIME_DIR=/run/user/1000 XDG_CURRENT_DESKTOP=ubuntu:GNOME XDG_DATA_DIRS=/usr/share/ubuntu:/usr/share/gnome:/usr/local/share:/usr/share LANG=C.UTF-8 NO_AT_BRIDGE=1 LIBGL_ALWAYS_SOFTWARE=1
gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.gnome.Shell.Eval 'Main.messageTray.getSources().forEach(s => s.destroy()); Main.overview.hide(); Main.panel.statusArea.quickSettings?._unsafeMode?.hide?.()' 
pkill -f type.py; pkill gnome-terminal; pkill nautilus; pkill gnome-system-mo; sleep 0.5
P=$(gsettings get org.gnome.Terminal.ProfilesList default | tr -d "'"); K=org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:$P/
gsettings set $K use-system-font false; gsettings set $K font 'Ubuntu Mono Bold 82'; gsettings set $K scrollbar-policy never; gsettings set $K cursor-blink-mode off
gsettings set org.gnome.Terminal.Legacy.Settings default-show-menubar false
mkdir -p ~/{Desktop,Documents,Downloads,Music,Pictures,Projects,Videos}; touch ~/Projects/{README.md,server.py}; cp -n /usr/share/backgrounds/*.{png,jpg} ~/Pictures/ 2>/dev/null
setsid gnome-system-monitor -r > /dev/null 2>&1 & setsid nautilus -w ~ > /dev/null 2>&1 &
sleep 3; setsid gnome-terminal --hide-menubar --title "sam@ubuntu: ~" --geometry 20x2 -- python3 /share/type.py linux > /dev/null 2>&1; sleep 2
at() { wmctrl -r "$1" -b remove,maximized_vert,maximized_horz; wmctrl -r "$1" -e 0,$2; }
at Home 110,70,900,560; at 'System Monitor' 960,120,660,600; at 'sam@ubuntu' 230,590,-1,-1; wmctrl -a 'sam@ubuntu'; xdotool mousemove 1679 1049; wmctrl -lG
