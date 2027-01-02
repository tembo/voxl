. ~/.film-bus; export DISPLAY=:72 XDG_RUNTIME_DIR=/run/user/1000 LANG=C.UTF-8 NO_AT_BRIDGE=1 XDG_CURRENT_DESKTOP=LXDE
xdotool search --name '^Error$' windowkill 2>/dev/null
pkill -f type.py; pkill lxterminal; pkill thonny; pkill -f 'python3 /usr/bin/thonny'; pkill geany; rm -f ~/Downloads/*
wmctrl -lx | grep -i 'pcmanfm.*Downloads' | cut -d' ' -f1 | xargs -r -n1 wmctrl -i -c
mkdir -p ~/Projects ~/.config/lxterminal; cat > ~/Projects/blink.py <<'P'
from gpiozero import LED
from signal import pause

led = LED(17)
led.blink(on_time=0.5, off_time=0.5)

print("blinking")
pause()
P
sed 's/^fontname=.*/fontname=DejaVu Sans Mono Bold 76/; s/^hidescrollbar=.*/hidescrollbar=true/; s/^hidemenubar=.*/hidemenubar=true/; s/^cursorblinks=.*/cursorblinks=false/' /usr/share/lxterminal/lxterminal.conf > ~/.config/lxterminal/lxterminal.conf
setsid geany ~/Projects/blink.py > /dev/null 2>&1 & setsid pcmanfm ~/Downloads > /dev/null 2>&1 &
sleep 3; setsid lxterminal --no-remote --title="pi@raspberrypi: ~" --geometry=15x2 -e "python3 /share/type.py pi" > /dev/null 2>&1 & sleep 2
at() { wmctrl -r "$1" -b remove,maximized_vert,maximized_horz; wmctrl -r "$1" -e 0,$2; }
at Geany 110,80,900,600; at Downloads 930,110,660,440; at 'pi@rasp' 200,600,-1,-1; wmctrl -a Downloads; wmctrl -a 'pi@rasp'; xdotool mousemove 1679 1049; wmctrl -lG
