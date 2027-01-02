"""Types what a machine has to say, on the film's clock: type.py <lines.json> <machine>.
Each line is [seconds, text, characters a second]; a line replaces the one before."""
import json, sys, time
start = float(open('/tmp/tabs/start').read()); w = sys.stdout.write
bg, fg, lines = json.load(open(sys.argv[1]))[sys.argv[2]]
w(f'\033]11;{bg}\007\033]10;{fg}\007\033]12;{fg}\007\033[2J\033[H\033[1m'); sys.stdout.flush()
for at, text, speed in lines:
    time.sleep(max(0, start + at - time.time())); w('\033[2J\033[H'); sys.stdout.flush(); t = time.time()
    for i, ch in enumerate(text):
        time.sleep(max(0, t + i / speed - time.time())); w('\r\n' if ch == '\n' else ch); sys.stdout.flush()
time.sleep(99)
