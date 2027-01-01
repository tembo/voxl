"""Makes the launch film's music from sine waves and noise: python3 launch-music.py <out.wav>

120 beats a minute. Every key press in src/launch.js is on a beat or a half of one and has its own
note; the overview holds its breath, and the icon lands on the last chord.
"""
import sys
import wave

import numpy as np

RATE, BEAT, LENGTH = 48000, 0.5, 13.0
N, TAIL = int(RATE * LENGTH), RATE * 4
GRID, ICON = 9.0, 11.0
KEYS = [2, 3, 4, 5, 6, 7, 7.25, 7.5, 7.75, 8, 8.25]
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


# A low pulse in eighths and sixteenths, which opens up until the last key.
for k in range(int(8.5 / 0.125)):
    at, t = k * 0.125, times(0.19)
    if k % 8 in (1, 5):
        continue
    root = hz("A1") if at < 4 else hz("F1") if at < 6 else hz("G1") if at < 7 else hz("A1")
    peak = 220 + 1500 * (at / 8.5) ** 1.6
    put(held, at, saw(root * (2 if k % 8 == 6 else 1), t, peak * np.exp(-t * 13) + 130, 0.6) * np.exp(-t * 7) * fade(t, 0.003, 0.03), 0.17)

for b in range(0, 17):
    kick(b * BEAT, 0.4 if b % 2 == 0 else 0.3)
    put(dry, (b + 0.5) * BEAT, noise(0.1, 0.022, 7000, 12000), 0.06, 0.2)
    if b % 2:
        put(dry, b * BEAT, noise(0.25, 0.05, 900, 5500), 0.07)
        put(wet, b * BEAT, noise(0.25, 0.05, 900, 5500), 0.08)

# The keys: a switch going down, and a short note. The quick ones climb.
notes = ["E4", "A4", "C5", "B4", "D5", "A4", "B4", "C5", "D5", "E5", "G5"]
for at, name in zip(KEYS, notes):
    put(dry, at, noise(0.05, 0.006, 1500, 6000), 0.3)
    put(dry, at + 0.055, noise(0.04, 0.004, 2500, 8000), 0.1)
    t = times(0.5)
    note = saw(hz(name), t, 3200 * np.exp(-t * 9) + 300, 0.3) * np.exp(-t * 7) * fade(t, 0.002, 0.1)
    put(held, at, note, 0.085, 0.15)
    put(wet, at, note, 0.09, -0.3)

# The overview: everything stops but one chord, and air that rises to the icon.
t = times(2.05)
for i, name in enumerate(["A2", "E3", "A3", "C4", "E4"]):
    put(held, GRID, saw(hz(name), t, 420 + 900 * (t / 2) ** 2, 0.1) * fade(t, 0.02, 0.15), 0.05, (i - 2) * 0.3)
t = times(1.4)
put(wet, ICON - 1.4, band(rng.standard_normal(len(t)), 500, 5500) * (t / t[-1]) ** 3 * fade(t, 0.01, 0.02), 0.08)
kick(GRID, 0.4)

kick(ICON, 0.55, 43, 4, 4)
t = times(2.0)
for i, name in enumerate(["A1", "A2", "E3", "B3", "C4", "E4"]):
    put(held, ICON, saw(hz(name), t, 1900 * np.exp(-t * 1.6) + 240, 0.1) * fade(t, 0.006, 1.7), 0.2 if i == 0 else 0.055, (i - 2.5) * 0.25)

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
