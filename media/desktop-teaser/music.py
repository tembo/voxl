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
dry, wet, echo, held = (np.zeros((N + TAIL, 2)) for _ in range(4))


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


def pluck(freq, bright):
    """A muted string: its overtones die sooner than its root. `bright` is from 0 to 1."""
    t = times(1.1)
    out = sum(np.sin(2 * np.pi * freq * k * t) * np.exp(-t * (4 + k * (7 - 3 * bright))) / k ** (2.1 - 0.8 * bright) for k in range(1, 9))
    return out * np.minimum(t / 0.004, 1) * np.minimum((1.1 - t) / 0.1, 1)


def pad(freq, seconds, rise, fall, bright):
    t = times(seconds)
    out = sum(np.sin(2 * np.pi * freq * (1 + d) * k * t + rng.uniform(0, 6.28)) * bright ** (k - 1) / k
              for d in (-0.0022, 0.0004, 0.0026) for k in range(1, 7))
    return out / 3 * np.sin(np.clip(t / rise, 0, 1) * np.clip((seconds - t) / fall, 0, 1) * np.pi / 2) ** 2


def kick():
    t = times(0.5)
    body = np.sin(2 * np.pi * (49 * t + 2.6 * (1 - np.exp(-t * 32))))
    return np.tanh(1.6 * body * np.exp(-t * 9)) * np.minimum(t / 0.003, 1) * np.minimum((0.5 - t) / 0.1, 1)


def brush(decay, low, high):
    t = times(0.25)
    return band(rng.standard_normal(len(t)) * np.exp(-t / decay) * np.minimum(t / 0.002, 1), low, high)


# E minor, and never quite settled: the last chord leaves out its third.
bars = [
    ("E2", ["G3", "B3", "F#4"], ["E4", "B4", "F#4", "G4", "D5", "B4"]),
    ("C2", ["G3", "B3", "E4"], ["E4", "B4", "G4", "D5", "E5", "B4"]),
    ("A2", ["G3", "C4", "E4"], ["E4", "C5", "G4", "B4", "E5", "G5"]),
    ("E2", ["B3", "E4", "F#4"], []),
]
for bar, (root, chord, tune) in enumerate(bars):
    start, last = bar * 4 * BEAT, bar == 3
    for i, name in enumerate(chord):
        rise = 0.05 if last else 0.9 if bar == 0 else 0.35
        put(held, start, pad(hz(name), 2.4 if last else 2.9, rise, 2.2 if last else 0.6, 0.3 + 0.1 * bar), 0.052, (i - 1) * 0.5)
    # The bass has overtones, so that it's there on a phone too.
    put(held, start, pad(hz(root), 2.4 if last else 2.5, 0.03 if last or bar else 0.5, 2.1 if last else 0.3, 0.5), 0.15)
    # The string, off the beat: sixteenths 0, 3, 6, 8, 11 and 14, opening up as it goes.
    for i, (name, step) in enumerate(zip(tune, (0, 3, 6, 8, 11, 14))):
        sound, pan = pluck(hz(name), 0.25 * bar + 0.04 * i), 0.35 * (-1) ** i
        level = (0.085, 0.11, 0.13)[bar] * (1 if step % 4 == 0 else 0.8)
        put(dry, start + step * BEAT / 4, sound, level, pan)
        put(echo, start + step * BEAT / 4, sound, level, -pan)

# The beat comes in with the second shot, and leaves the last moment before the icon empty.
beats = [4, 5, 6, 7, 8, 9, 10]
for b in beats + [12]:
    put(dry, b * BEAT, kick(), 0.24 if b != 12 else 0.3)
for b in np.arange(4, 11, 0.5):
    put(dry, b * BEAT, brush(0.018 if b % 1 else 0.008, 5000, 11000), 0.05 if b % 1 else 0.022, 0.2)
for b in (5, 7, 9):
    put(dry, b * BEAT, brush(0.035, 900, 3200), 0.07, -0.1)
    put(wet, b * BEAT, brush(0.035, 900, 3200), 0.07, -0.1)
# A breath that rises into the icon.
t = times(2 * BEAT)
put(wet, ICON - 2 * BEAT, band(rng.standard_normal(len(t)), 400, 2600) * (t / t[-1]) ** 3 * np.minimum((t[-1] - t) / 0.02, 1), 0.05)
for i, name in enumerate(["E4", "B4", "F#5"]):
    put(dry, ICON + 0.012 * i, pluck(hz(name), 0.6), 0.12, (i - 1) * 0.4)
    put(wet, ICON + 0.012 * i, pluck(hz(name), 0.6), 0.16, (i - 1) * 0.4)

# What's held gives way to each beat.
clock = np.arange(N + TAIL) / RATE
for b in beats:
    since = clock - b * BEAT
    held *= (1 - 0.5 * np.where(since >= 0, np.exp(-since / 0.13), np.clip(1 + since / 0.01, 0, 1)))[:, None]

# Echoes three sixteenths apart, each one darker and on the other side.
for n in range(1, 5):
    gap = round(n * 0.75 * BEAT * RATE)
    side = echo if n % 2 else echo[:, ::-1]
    for c in (0, 1):
        dry[gap:, c] += band(side[:-gap, c], 200, 3200 / n) * 0.42 ** n

room = times(2.6)
size = 2 ** int(np.ceil(np.log2(N + TAIL + len(room))))
mix = dry + held
for c in (0, 1):
    tail = band(rng.standard_normal(len(room)) * np.exp(-room * 2.6) * np.minimum(room / 0.015, 1), 180, 3800)
    tail /= np.sqrt(np.sum(tail ** 2))
    sent = wet[:, c] + 0.35 * dry[:, c] + 0.3 * held[:, c]
    mix[:, c] += 0.55 * np.fft.irfft(np.fft.rfft(sent, size) * np.fft.rfft(tail, size), size)[:N + TAIL]

mix = np.stack([band(mix[:, c], 32, 12000) for c in (0, 1)], 1)[:N]
mix *= (np.minimum(np.arange(N) / (0.02 * RATE), 1) * np.sin(np.clip((N - 1 - np.arange(N)) / (0.9 * RATE), 0, 1) * np.pi / 2) ** 2)[:, None]
mix *= 10 ** (-5 / 20) / np.abs(mix).max()
with wave.open(sys.argv[1], "wb") as out:
    out.setnchannels(2), out.setsampwidth(2), out.setframerate(RATE)
    out.writeframes((mix * 32767).round().astype("<i2").tobytes())
