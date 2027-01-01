"""Makes the soundtrack from nothing but sine waves and noise: python3 sound.py <out.wav>

The times are those of `at` and `keys` in src/film.js and src/desktops.js.
"""
import sys
import wave

import numpy as np

RATE, LENGTH = 48000, 15.0
N = int(RATE * LENGTH)
rng = np.random.default_rng(7)
dry, wet = np.zeros((N + RATE * 4, 2)), np.zeros((N + RATE * 4, 2))


def note(name):
    steps = {"C": -9, "D": -7, "E": -5, "F#": -3, "G": -2, "A": 0, "B": 2}
    return 440 * 2 ** ((steps[name[:-1]] + 12 * (int(name[-1]) - 4)) / 12)


def put(at, sound, level, pan=0.0, room=0.4):
    i = int(at * RATE)
    stereo = sound[:, None] * level * np.array([np.sqrt((1 - pan) / 2), np.sqrt((1 + pan) / 2)])
    dry[i:i + len(sound)] += stereo * (1 - room)
    wet[i:i + len(sound)] += stereo * room


def band(x, low, high):
    """Keeps a band of frequencies, with soft edges."""
    f = np.maximum(np.fft.rfftfreq(len(x), 1 / RATE), 1)
    return np.fft.irfft(np.fft.rfft(x) / np.sqrt((1 + (low / f) ** 4) * (1 + (f / high) ** 4)), len(x))


def bell(freq, seconds=2.2, soft=0.006):
    t = np.arange(int(seconds * RATE)) / RATE
    partials = [(1, 1, 2.2), (2, 0.28, 3.6), (3.01, 0.1, 6), (4.02, 0.05, 9)]
    out = sum(a * np.sin(2 * np.pi * freq * k * t) * np.exp(-t * d) for k, a, d in partials)
    return out * np.minimum(t / soft, 1) * np.minimum((seconds - t) / 0.1, 1)


def pad(freq, seconds, rise, fall):
    t = np.arange(int(seconds * RATE)) / RATE
    out = np.zeros(len(t))
    for detune in (-0.0016, 0, 0.0019):
        p = rng.uniform(0, 6.28)
        for k, a in ((1, 1), (2, 0.22), (3, 0.07)):
            out += a * np.sin(2 * np.pi * freq * (1 + detune) * k * t + p * k)
    env = np.clip(t / rise, 0, 1) * np.clip((seconds - t) / fall, 0, 1)
    return out / 3 * np.sin(env * np.pi / 2) ** 2


def tick(low, high, decay, seconds=0.08):
    t = np.arange(int(seconds * RATE)) / RATE
    return band(rng.standard_normal(len(t)) * np.exp(-t / decay), low, high)


def thump(freq, decay):
    t = np.arange(int(0.3 * RATE)) / RATE
    return np.sin(2 * np.pi * freq * t + 3 * (1 - np.exp(-t * 60))) * np.exp(-t / decay) * np.minimum(t / 0.002, 1)


def air(seconds, peak, low, high):
    """A breath of filtered noise that is loudest at `peak`, from 0 to 1."""
    t = np.linspace(0, 1, int(seconds * RATE))
    env = np.where(t < peak, t / peak, (1 - t) / (1 - peak))
    return band(rng.standard_normal(len(t)), low, high) * np.sin(env * np.pi / 2) ** 2


def click(at, pan=0.0):
    put(at, tick(1200, 5200, 0.0035), 0.30, pan, 0.15)
    put(at, thump(150, 0.022), 0.11, pan, 0.1)
    put(at + 0.085, tick(1700, 6000, 0.0025), 0.13, pan, 0.15)


# The music: four chords that open up, rest, and come home with the icon.
for start, seconds, rise, fall, notes, level in [
    (1.0, 4.2, 1.0, 1.4, ["D3", "A3", "E4"], 0.050),
    (4.0, 4.6, 1.2, 1.3, ["B2", "F#3", "D4", "A4"], 0.046),
    (7.3, 4.2, 1.0, 1.3, ["G2", "D3", "B3", "F#4"], 0.050),
    (10.4, 1.9, 1.2, 0.7, ["A2", "E3", "B3", "E4"], 0.050),
    (11.9, 3.1, 0.35, 2.5, ["D2", "D3", "A3", "D4", "F#4"], 0.060),
]:
    for i, name in enumerate(notes):
        put(start, pad(note(name), seconds, rise, fall), level, (i / (len(notes) - 1) - 0.5) * 0.9, 0.5)
# A slow pulse under it, once there are more machines.
for i, name in enumerate(["D3", "A3", "D3", "B3", "F#3", "D4", "G3", "D4", "B3"]):
    put(4.5 + i * 0.66, bell(note(name), 1.4, 0.012), 0.022, 0.35 * (-1) ** i, 0.55)

# 1.0 s: it opens from the click.
click(1.0)
put(1.0, air(1.2, 0.35, 250, 1500), 0.10, 0, 0.5)
for i, name in enumerate(["D4", "A4", "E5"]):
    put(1.12 + i * 0.09, bell(note(name), 2.4), 0.05, (i - 1) * 0.3, 0.55)

# Typing, as in `keys`: src/desktops.js.
noise = lambda n: (np.sin(n * 127.1 + 311.7) * 43758.5453) % 1
text = "waves --palette coral"
for i, letter in enumerate(text):
    at = 2.35 + (3.62 - 0.2 - 2.35) * (i + 0.35 * noise(i + 3)) / len(text)
    put(at, tick(900, 3200 + 900 * noise(i), 0.006), 0.26 if letter != " " else 0.18, -0.15, 0.12)
    put(at, thump(210 + 30 * noise(i + 7), 0.012), 0.08, -0.15, 0.1)
put(3.62, tick(700, 2600, 0.009), 0.30, -0.1, 0.15)
put(3.62, thump(165, 0.02), 0.09, -0.1, 0.1)
put(3.70, bell(note("F#5"), 1.8), 0.030, 0.25, 0.6)

# 4.5 to 5.75 s: picked up, carried to the left and put down.
put(4.46, thump(185, 0.02), 0.12, 0.25, 0.15)
put(4.5, air(1.3, 0.45, 200, 900), 0.06, 0.05, 0.4)
put(5.79, thump(120, 0.035), 0.15, -0.1, 0.25)

# 7.15 s: the other tab. 8.5 s: one screen becomes six.
click(7.15, -0.2)
put(8.5, air(0.9, 0.35, 300, 1900), 0.09, 0, 0.5)
for i, name in enumerate(["G4", "B4", "D5", "F#5", "A5", "B5"]):
    put(8.64 + i * 0.07, bell(note(name), 2.0), 0.034, -0.5 + i * 0.2, 0.6)

# 10.35 s: they come together, and land one on the other.
put(10.45, air(1.7, 0.62, 180, 1100), 0.13, 0, 0.45)
for at, name, level in [(11.55, "A4", 0.045), (11.79, "D5", 0.05), (12.05, "F#5", 0.06)]:
    put(at, bell(note(name), 2.8), level, 0, 0.55)
put(12.05, thump(73.4, 0.11), 0.10, 0, 0.25)

# A room made of fading noise, duller as it fades.
t = np.arange(int(2.2 * RATE)) / RATE
size = 2 ** int(np.ceil(np.log2(len(wet) + len(t))))
for side in range(2):
    room = band(rng.standard_normal(len(t)), 180, 4200) * np.exp(-t * 3.1) * np.minimum(t / 0.012, 1)
    room /= np.sqrt(np.sum(room ** 2))
    tail = np.fft.irfft(np.fft.rfft(wet[:, side], size) * np.fft.rfft(room, size), size)[:len(wet)]
    dry[:, side] += tail * 0.9 + wet[:, side] * 0.35

mix = dry[:N]
mix[-int(0.5 * RATE):] *= np.cos(np.linspace(0, np.pi / 2, int(0.5 * RATE)))[:, None] ** 2
mix *= 0.62 / np.max(np.abs(mix))
with wave.open(sys.argv[1], "wb") as f:
    f.setnchannels(2)
    f.setsampwidth(2)
    f.setframerate(RATE)
    f.writeframes((mix * 32767 + rng.uniform(-0.5, 0.5, mix.shape)).round().astype("<i2").tobytes())
