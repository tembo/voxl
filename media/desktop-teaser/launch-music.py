"""Makes the launch film's music from sine waves and noise: python3 launch-music.py <out.wav>

120 beats a minute. It starts with nothing but the typing. Every change of tab in src/launch.js is a
hit, on a half or a quarter of a beat; the beat comes in with the game, stops before full screen and
comes back with it, the overview holds its breath, and the icon lands on the last chord.
"""
import sys
import wave

import numpy as np

RATE, BEAT, LENGTH = 48000, 0.5, 29.25
N, TAIL = int(RATE * LENGTH), RATE * 4
DROP, GRID, ICON = 10, 24.78, 27.25
QUIET, FULL = 18.25, 19.5
# When the film changes tab, and the lines it types: start, letters, letters a second.
TABS = [2, 3.25, 4.5, 5.75, 6.25, 6.75, 7.25, 10, 12, 14.75, 16.5, 22, 22.5, 23, 23.5, 24]
TYPED = [(-0.45, 18, 20), (2.02, 10, 26), (3.27, 8, 26), (4.52, 9, 26), (7.27, 16, 24), (8.35, 12, 22), (10.02, 10, 24), (12.02, 13, 30),
         (14.77, 10, 30), (17.07, 12, 30), (18.27, 15, 24), (20.27, 18, 24)]
rng = np.random.default_rng(5)
dry, wet, held = (np.zeros((N + TAIL, 2)) for _ in range(3))
kicks = []


def hz(name):
    steps = {"C": -9, "D": -7, "E": -5, "F": -4, "G": -2, "A": 0, "B": 2}
    return 440 * 2 ** (steps[name[:-1]] / 12 + int(name[-1]) - 4)


def times(seconds):
    return np.arange(int(seconds * RATE)) / RATE


def put(bus, at, sound, level, pan=0.0):
    i = round(at * RATE)
    sound = sound[:len(bus) - i]
    bus[i:i + len(sound)] += sound[:, None] * level * np.sqrt([(1 - pan) / 2, (1 + pan) / 2])


def band(x, low, high):
    f = np.maximum(np.fft.rfftfreq(len(x), 1 / RATE), 1)
    return np.fft.irfft(np.fft.rfft(x) / np.sqrt((1 + (low / f) ** 4) * (1 + (f / high) ** 4)), len(x))


def fade(t, attack, release):
    return np.sin(np.clip(t / attack, 0, 1) * np.clip((t[-1] - t) / release, 0, 1) * np.pi / 2) ** 2


def saw(f, t, cutoff, resonance=0.0, cents=(-6, 5)):
    """Detuned saws through a low-pass whose cutoff may move."""
    cutoff, out = np.broadcast_to(cutoff, t.shape), np.zeros(len(t))
    for c in cents:
        g, phase = f * 2 ** (c / 1200), rng.uniform(0, 6.28)
        for k in range(1, max(2, int(min(cutoff.max() * 4, 11000) / g) + 1)):
            x = k * g / cutoff
            out += np.sin(k * (2 * np.pi * g * t + phase)) / k * (1 + resonance * np.exp(-((x - 1) / 0.25) ** 2)) / np.sqrt(1 + x ** 8)
    return out / len(cents)


def kick(at, level, low=47, punch=3.2, decay=8.0):
    t = times(0.6)
    body = np.tanh(1.5 * np.sin(2 * np.pi * (low * t + punch * (1 - np.exp(-t * 30)))) * np.exp(-t * decay))
    put(dry, at, body * fade(t, 0.002, 0.1), level)
    kicks.append(at)


def noise(seconds, decay, low, high, attack=0.001):
    t = times(seconds)
    return band(rng.standard_normal(len(t)) * np.exp(-t / decay), low, high) * fade(t, attack, 0.02)


# The typing: a small dry switch for each letter, no two alike.
for start, letters, speed in TYPED:
    for k in range(letters):
        at = start + k / speed
        if at >= 0:
            loud = rng.uniform(0.6, 1) * (1 if (at < DROP and not 4.5 < at < 7.2) or QUIET <= at < FULL else 0.55)
            put(dry, at, noise(0.04, 0.005, rng.uniform(1300, 1900), 6500), 0.75 * loud, rng.uniform(-0.25, 0.25))
            t = times(0.05)
            put(dry, at, np.sin(2 * np.pi * rng.uniform(170, 210) * t) * np.exp(-t * 90) * fade(t, 0.001, 0.01), 0.3 * loud)


def chord(at, names, level, seconds, bright, decay):
    t = times(seconds)
    for i, name in enumerate(names):
        pan = (i - (len(names) - 1) / 2) * 0.35
        note = saw(hz(name), t, bright * np.exp(-t * decay) + 220, 0.25) * np.exp(-t * decay * 0.55) * fade(t, 0.002, 0.08)
        put(held, at, note, level, pan)
        put(wet, at, note, level * 0.8, -pan)


def hit(at, names, level=1.0, low=True):
    """A change of tab."""
    chord(at, names, 0.075 * level, 0.6, 3600, 7)
    put(dry, at, noise(0.12, 0.018, 1200, 9000), 0.16 * level)
    if low:
        kick(at, 0.5 * level, 44, 4, 6)


# A low note under the first line, and one that opens up before the game.
for start, end, name in [(0, 2, "A1"), (2, 3.25, "A1"), (3.25, 4.5, "F1"), (7.25, DROP, "E1"), (QUIET, FULL, "E1")]:
    t = times(end - start)
    put(held, start, saw(hz(name), t, 130 + 420 * (t / t[-1]) ** 3, 0.3) * fade(t, 0.01, 0.06), 0.08)

hit(2, ["A3", "C4", "E4"])
hit(3.25, ["A3", "C4", "F4"])
hit(4.5, ["B3", "D4", "G4"])
# The quick run back through them climbs.
for k, (at, names) in enumerate(zip(TABS[3:6], [["C4", "E4"], ["D4", "G4"], ["E4", "A4"]])):
    hit(at, names, 0.8 + 0.08 * k, low=k != 1)
hit(7.25, ["A3", "E4", "A4"], 1.1)
t = times(0.75)
for at in (DROP, FULL):
    put(wet, at - 0.75, band(rng.standard_normal(len(t)), 600, 7000) * (t / t[-1]) ** 3 * fade(t, 0.01, 0.01), 0.1)

# The beat, from the game to the overview, but for the second before full screen: a kick, a clap, hats, and a bass between the kicks.
roots = {10: "A1", 12: "F1", 14: "G1", 14.75: "A1", 16.5: "E1", 19.5: "A1", 22: "F1", 23: "G1", 24: "E1"}
for k in range(int((24.75 - DROP) / 0.125)):
    at, step = DROP + k * 0.125, k % 16
    if QUIET <= at < FULL:
        continue
    root = hz(roots[max(r for r in roots if r <= at)])
    if k % 4 == 0:
        kick(at, 0.52)
    else:
        t = times(0.13)
        up = 2 if step in (3, 11, 14) else 1
        peak = 900 + 900 * np.sin(2 * np.pi * k / 32) ** 2
        put(held, at, saw(root * up, t, peak * np.exp(-t * 16) + 150, 0.7) * np.exp(-t * 6) * fade(t, 0.003, 0.03), 0.2 if k % 4 == 2 else 0.14)
    if k % 8 == 4:
        put(dry, at, noise(0.25, 0.045, 1000, 6500), 0.14)
        put(wet, at, noise(0.25, 0.045, 1000, 6500), 0.12)
    put(dry, at, noise(0.08, 0.03 if k % 4 == 2 else 0.01, 7000, 13000), 0.09 if k % 4 == 2 else 0.035, 0.25)

hit(DROP, ["A3", "C4", "E4", "A4"], 1.2)
hit(12, ["A3", "C4", "F4"])
hit(14.75, ["A3", "C4", "E4"])
hit(16.5, ["B3", "D4", "G4"], low=False)
# Full screen, through the machines in it, and out again.
hit(FULL, ["A2", "A3", "C4", "E4", "A4"], 1.3)
for at, names in zip(TABS[-5:], [["A3", "C4", "F4"], ["C4", "E4", "A4"], ["B3", "D4", "G4"], ["D4", "G4", "B4"], ["A3", "E4", "A4"]]):
    hit(at, names, low=False)
for at in (10.75, 11.5, 12.75):  # off the beat, and quieter
    chord(at, ["A3", "C4", "E4"] if at < 12 else ["A3", "C4", "F4"], 0.035, 0.3, 1900, 11)
# The file lands at 13.47 and is there at 13.6, and the text is pasted at 16.84.
kick(13.47, 0.35, 70, 2, 14)
for at, name in [(13.47, "C5"), (13.595, "G5"), (16.84, "B4"), (16.91, "E5")]:
    t = times(0.7)
    note = np.sin(2 * np.pi * hz(name) * t + 1.2 * np.exp(-t * 20) * np.sin(4 * np.pi * hz(name) * t)) * np.exp(-t * 8) * fade(t, 0.002, 0.1)
    put(dry, at, note, 0.1)
    put(wet, at, note, 0.1)

# The overview: everything stops but one chord, and air that rises to the icon.
kick(GRID, 0.5, 44, 4, 5)
t = times(2.5)
for i, name in enumerate(["F2", "C3", "A3", "C4", "E4"]):
    put(held, GRID, saw(hz(name), t, 500 + 1300 * (t / 2) ** 2, 0.1) * fade(t, 0.01, 0.1), 0.055, (i - 2) * 0.3)
t = times(1.0)
put(wet, ICON - 1.0, band(rng.standard_normal(len(t)), 500, 6500) * (t / t[-1]) ** 3 * fade(t, 0.01, 0.02), 0.1)

kick(ICON, 0.6, 43, 4, 4)
t = times(2.0)
for i, name in enumerate(["A1", "A2", "E3", "B3", "C4", "E4"]):
    put(held, ICON, saw(hz(name), t, 2300 * np.exp(-t * 1.8) + 240, 0.1) * fade(t, 0.004, 1.7), 0.2 if i == 0 else 0.058, (i - 2.5) * 0.25)

# Everything but the drums makes way for the kick, and a room around it.
t, duck = np.arange(N + TAIL) / RATE, np.ones(N + TAIL)
for at in kicks:
    duck *= 1 - 0.55 * np.where(t >= at, np.exp(-np.maximum(t - at, 0) / 0.13), np.clip(1 + (t - at) / 0.008, 0, 1))
mix, r = dry + held * duck[:, None], times(2.2)
size = 2 ** int(np.ceil(np.log2(N + TAIL + len(r))))
for c in (0, 1):
    room = band(rng.standard_normal(len(r)) * np.exp(-r * 3.2) * np.minimum(r / 0.01, 1), 200, 5000)
    room /= np.sqrt((room ** 2).sum())
    mix[:, c] += np.fft.irfft(np.fft.rfft(wet[:, c] + 0.2 * held[:, c] * duck, size) * np.fft.rfft(room, size), size)[:N + TAIL]
mix = np.stack([band(mix[:N, c], 30, 14000) for c in (0, 1)], 1)
# Less of what a phone can't play.
mix -= 0.45 * np.stack([band(mix[:, c], 1, 120) for c in (0, 1)], 1)
middle = np.stack([band(mix[:, c], 120, 6000) for c in (0, 1)], 1)
mix = np.tanh(mix * 10 ** (-20.5 / 20) / np.sqrt((middle ** 2).mean()) * 1.2) / 1.2
n = np.arange(N)
mix *= (np.minimum(n / (0.004 * RATE), 1) * np.sin(np.clip((N - 1 - n) / RATE, 0, 1) * np.pi / 2) ** 2)[:, None]
mix *= min(1, 10 ** (-2 / 20) / abs(mix).max())
with wave.open(sys.argv[1], "wb") as out:
    out.setnchannels(2)
    out.setsampwidth(2)
    out.setframerate(RATE)
    out.writeframes((mix * 32767).round().astype("<i2").tobytes())
