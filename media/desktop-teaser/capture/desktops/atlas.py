"""The second machine: the pointer comes in and turns the model with the middle button."""
import subprocess, time
from screen import Xorg, W
from take import Take, hand
screen, take = Xorg(), Take('atlas')
enters, start, end = (925, -30), (1310, 890), (880, 925)  # In from the title bar, where the tab was clicked.
comes, grab, drop, length = 3, 27, 92, 110                # In frames.

# The same drag backwards first, so that the recording ends on the view the scene is set up with.
screen.move(*end)
time.sleep(0.3)
screen.button(True)
for i in range(1, 41):
    screen.move(*(a + (b - a) * i / 40 for a, b in zip(end, start)))
    time.sleep(0.05)
time.sleep(0.3)
screen.button(False)
screen.move(W - 5, 3)
time.sleep(1)
subprocess.run(['pkill', '-STOP', 'plasmashell'])  # Two seconds of film take minutes, and its clock would show it.

def where(f):
    if f < grab: return hand(enters, start, (f - comes) / (grab - comes - 2), 0.06)
    return hand(start, end, (f - grab) / (drop - grab - 2), 0.05)
for f in range(length):
    if f == grab: screen.move(*start); screen.button(True); time.sleep(0.1)
    views = []
    # While it turns, a frame is the mean of six views over half its time: a 180 degree shutter.
    for j in range(6 if grab <= f < drop - 1 else 1):
        x, y = where(f + j / 12)
        if y > 130: screen.move(x, y)
        views.append(screen.see())
    take.frame(views, [where(f), where(f + 0.5)])
    if f == drop: screen.button(False)
take.close({'grab': grab, 'drop': drop, 'end': length})
subprocess.run(['pkill', '-CONT', 'plasmashell'])
