"""The first machine: runs the tests in the terminal, and drags that window off the code."""
import os, random, signal, subprocess, threading, time
from screen import Gnome
from take import Take, hand
screen, take = Gnome(), Take('workshop')
random.seed(4)
scale = 2560 / 1536
# The pointer starts on the terminal's title bar: where the film clicks to open the window.
start, end = (768 * scale, 456 * scale), (1178 * scale, 362 * scale)
screen.move(*start)
time.sleep(0.3)
screen.button(True), screen.button(False)
time.sleep(0.3)
def type_(text):
    for c in text: screen.key(ord(c)); time.sleep(0.05)
type_('xx')  # The first keys can get lost.
for _ in range(4): screen.key(0xff08); time.sleep(0.05)
type_('clear'), screen.key(0xff0d)
time.sleep(1)

# In frames.
keys, f = {}, 24
for c in 'cargo test':
    keys[f] = c
    f += random.choice([4, 5, 5, 6, 7]) + (3 if c == ' ' else 0)
enter = f + 6
grab, drop, length = enter + 36, enter + 70, enter + 170

# A frame takes a few times longer than a 60th of a second, so the tests are held back as much.
done = False
def hold():
    while not done:
        ids = subprocess.run(['pgrep', '-f', 'target/debug/deps/voxl'], capture_output=True, text=True).stdout.split()
        for what, seconds in ((signal.SIGSTOP, 0.06), (signal.SIGCONT, 0.016)):
            for i in ids:
                try: os.kill(int(i), what)
                except OSError: pass
            time.sleep(seconds)
threading.Thread(target=hold, daemon=True).start()

def where(f): return start if f <= grab + 1 else hand(start, end, (f - grab - 1) / (drop - grab), 0.06)
for f in range(length):
    if f in keys: screen.key(ord(keys[f]))
    if f == enter: screen.key(0xff0d)
    if f == grab: screen.button(True)
    views = []
    # While it moves, a frame is the mean of six positions over half its time: a 180 degree shutter.
    for j in range(6 if grab < f < drop + 3 else 1):
        screen.move(*where(f + j / 12))
        views.append(screen.see())
    take.frame(views, [where(f), where(f + 0.5)])
    if f == drop + 4: screen.button(False)
done = True
take.close({'keys': list(keys), 'enter': enter, 'grab': grab, 'drop': drop, 'end': length})
