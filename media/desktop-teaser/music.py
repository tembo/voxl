"""Makes the music of the quieter film from sine waves and noise: python3 music.py <out.wav>

100 beats a minute, four bars, which is the film's length. A bar starts with the second shot and
with the icon; see `shots` in src/glimpse.js.
"""
import sys
import wave

import numpy as np

RATE, BEAT, LENGTH = 48000, 0.6, 9.6
N, TAIL = int(RATE * LENGTH), RATE * 4
ICON = 12 * BEAT
rng = np.random.default_rng(7)
dry, wet, held = (np.zeros((N + TAIL, 2)) for _ in range(3))


def hz(name):
    steps = {"C": -9, "D": -7, "E": -5, "F#": -3, "G": -2, "A": 0, "B": 2}
    return 440 * 2 ** (steps[name[:-1]] / 12 + int(name[-1]) - 4)


def put(bus, at, sound, level, pan=0.0):
    i = round(at * RATE)
    sound = sound[:len(bus) - i]
    bus[i:i + len(sound)] += sound[:, None] * level * np.sqrt([(1 - pan) / 2, (1 + pan) / 2])


def times(seconds):
    return np.arange(int(seconds * RATE)) / RATE


def band(x, low, high):
    """Keeps a band of frequencies, with soft edges."""
    f = np.maximum(np.fft.rfftfreq(len(x), 1 / RATE), 1)
    return np.fft.irfft(np.fft.rfft(x) / np.sqrt((1 + (low / f) ** 4) * (1 + (f / high) ** 4)), len(x))


def strings(freq, seconds, rise, fall, bright):
    """Several bowed strings, each a little out of tune and moving a little on its own."""
    t = times(seconds)
    out = np.zeros(len(t))
    for cents in (-7, -3, 2, 6):
        drift = 0.0012 * np.sin(2 * np.pi * rng.uniform(3.8, 4.8) * t + rng.uniform(0, 6.28)) * np.minimum(t / 1.2, 1)
        phase = 2 * np.pi * np.cumsum(freq * 2 ** (cents / 1200) * (1 + drift)) / RATE + rng.uniform(0, 6.28)
        out += sum(np.sin(k * phase) / k * np.exp(-freq * k / bright) for k in range(1, 13))
    return out / 4 * np.sin(np.clip(t / rise, 0, 1) * np.clip((seconds - t) / fall, 0, 1) * np.pi / 2) ** 2


def piano(freq, seconds=3.5):
    """A low, felted piano note: overtones a little sharp, and gone before the root."""
    t = times(seconds)
    out = sum(np.sin(2 * np.pi * freq * k * np.sqrt(1 + 0.0004 * k * k) * t) * np.exp(-t * (0.9 + 0.8 * k)) / k ** 1.5 for k in range(1, 10))
    return out * np.minimum(t / 0.008, 1) * np.minimum((seconds - t) / 0.3, 1)


def pulse(freq, bright):
    """A short, damped stroke on a low string."""
    t = times(0.5)
    out = sum(np.sin(2 * np.pi * freq * k * t) / k * np.exp(-freq * k / bright) for k in range(1, 12))
    return out * np.exp(-t * 11) * np.minimum(t / 0.012, 1) * np.minimum((0.5 - t) / 0.1, 1)


def hit():
    """A deep drum, far away."""
    t = times(1.8)
    body = np.sin(2 * np.pi * (41.2 * t + 1.5 * (1 - np.exp(-t * 18)))) + 0.35 * np.sin(2 * np.pi * (82.4 * t + 1.5 * (1 - np.exp(-t * 18)))) * np.exp(-t * 4)
    skin = band(rng.standard_normal(len(t)) * np.exp(-t * 28), 60, 420)
    return (body * np.exp(-t * 3.2) + 1.2 * skin) * np.minimum(t / 0.005, 1) * np.minimum((1.8 - t) / 0.3, 1)


# E minor, low and slow. The top voice only ever goes down, until the icon, where it's an open
# fifth: neither major nor minor.
bars = [
    ("E2", ["E3", "B3"], "B3"),
    ("C2", ["E3", "G3", "B3"], "A3"),
    ("A1", ["E3", "A3", "C4"], "G3"),
    ("E2", ["E3", "B3", "E4"], "E3"),
]
for bar, (root, chord, top) in enumerate(bars):
    start, last = bar * 4 * BEAT, bar == 3
    long, rise, fall = (2.4, 0.12, 2.0) if last else (2.9, 1.1 if bar == 0 else 0.5, 0.6)
    for i, name in enumerate(chord):
        put(held, start, strings(hz(name), long, rise, fall, 500 + 250 * bar), 0.07 + 0.012 * bar, (i - 1) * 0.45)
    put(held, start, strings(hz(root), long, rise, fall, 420), 0.15)
    for bus, level in ((dry, 0.10), (wet, 0.10)):
        put(bus, start, piano(hz(top)), level, 0.12)
        put(bus, start, piano(hz(top) / 2), level * 0.8, -0.12)

# An even pulse under it, nearer with each bar. It stops just before the icon.
for n in range(4, 22):
    root = bars[n // 8][0]
    freq = hz(root) * (2 if root == "A1" else 1)
    put(dry, n * BEAT / 2, pulse(freq, 300 + 45 * n), (0.05 + 0.006 * n) * (1 if n % 2 == 0 else 0.72))

# One hit for each cut, a light one for the overview and the last for the icon.
for at, level in ((4 * BEAT, 0.17), (7 * BEAT, 0.14), (9 * BEAT, 0.10), (ICON, 0.24)):
    put(dry, at, hit(), level)
    put(wet, at, hit(), level * 0.5)
# What's under it all swells into the icon.
t = times(3 * BEAT)
swell = (t / t[-1]) ** 2.5 * np.minimum((t[-1] - t) / 0.03, 1)
put(wet, ICON - 3 * BEAT, band(rng.standard_normal(len(t)), 90, 700) * swell, 0.10)

room = times(3.5)
size = 2 ** int(np.ceil(np.log2(N + TAIL + len(room))))
mix = dry + held
for c in (0, 1):
    tail = band(rng.standard_normal(len(room)) * np.exp(-room * 1.9) * np.minimum(room / 0.015, 1), 140, 2400)
    tail /= np.sqrt(np.sum(tail ** 2))
    sent = wet[:, c] + 0.35 * dry[:, c] + 0.3 * held[:, c]
    mix[:, c] += 0.55 * np.fft.irfft(np.fft.rfft(sent, size) * np.fft.rfft(tail, size), size)[:N + TAIL]

mix = np.stack([band(mix[:, c], 30, 7000) for c in (0, 1)], 1)[:N]
mix *= (np.minimum(np.arange(N) / (0.02 * RATE), 1) * np.sin(np.clip((N - 1 - np.arange(N)) / (0.9 * RATE), 0, 1) * np.pi / 2) ** 2)[:, None]
mix *= 10 ** (-5 / 20) / np.abs(mix).max()
with wave.open(sys.argv[1], "wb") as out:
    out.setnchannels(2), out.setsampwidth(2), out.setframerate(RATE)
    out.writeframes((mix * 32767).round().astype("<i2").tobytes())
