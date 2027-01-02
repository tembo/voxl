"""Types what a machine has to say, on the film's clock: type.py <machine>.
Each line is [seconds, text, characters a second] and replaces the one before, or adds to it with a +."""
import json, sys, time
start = float(open('/share/start').read()); w = sys.stdout.write
w("\033[97m"); w('\033[1m\033[2J\033[H'); sys.stdout.flush()
for at, text, speed in json.load(open('/share/lines.json'))[sys.argv[1]]:
    time.sleep(max(0, start + at - time.time()))
    if text[:1] == '+': text = text[1:]
    else: w('\033[2J\033[H')
    sys.stdout.flush(); t = time.time()
    for i, ch in enumerate(text):
        time.sleep(max(0, t + i / speed - time.time())); w('\r\n' if ch == '\n' else ch); sys.stdout.flush()
time.sleep(9999)
