// The quieter film: the same performance as in film.js, seen only from up close. Three held shots
// at one angle, in black and white, with little in focus. The last one comes flat and sharp as
// the icon. Every shot plays a stretch of film.js, so `u` is the time over there.
import * as film from './film.js';
const { at, lerp, part, smooth, swift } = film;

export const width = 1920, height = 1080, fps = 60, length = 9.6;
const tilt = { pitch: 46, yaw: -21 };
const ground = 242;

// `a` and `b` are the point of the window in the middle of the page and the zoom, at the start and
// the end, or `until` then: it never stops, so the last move takes over from it. `focus` is the point of the window that's sharp.
const shots = [
  // A command, typed and run.
  { t0: 0, t1: 2.4, from: 0.3, fadeIn: 0.9, a: [330, 362, 3.0], b: [346, 372, 3.24], focus: [330, 342] },
  // Another tab, and with it another machine.
  { t0: 2.4, t1: 4.2, from: 3.1, fadeIn: 0.35, a: [398, 42, 3.9], b: [408, 45, 4.2], focus: [372, 20], reach: [220, 640] },
  // Its model turns, all machines show, and they go into the icon.
  { t0: 4.2, t1: length, from: 4.2, fadeIn: 0.35, a: [500, 318, 3.2], b: [524, 226, 2.9], until: 2.55, focus: [520, 300], then: [520, 168] },
];
const shotAt = (t) => shots.find((s) => t < s.t1 - 1e-6) ?? shots.at(-1);
const time = (t) => { const s = shotAt(t); return s.from + t - s.t0; };
/** From the overview at an angle to the flat icon: 0 to 1, as the stack comes together. */
const sharp = (t) => smooth(part(time(t), at.stack + 0.2, at.stack + 0.8));
const settled = (t) => swift(part(time(t), at.stack - 0.1, at.stack + 0.74));

function look(t) {
  const s = shotAt(t), p = (t - s.t0) / (s.until ?? s.t1 - s.t0);
  const [x, y, zoom] = s.a.map((v, i) => lerp(v, s.b[i], p));
  return { x, y, zoom };
}
/** The page turned and tipped about its middle, without perspective. */
function angle(t) {
  const still = 1 - settled(t), yaw = tilt.yaw * still * Math.PI / 180, flat = Math.cos(tilt.pitch * still * Math.PI / 180);
  const m = [Math.cos(yaw), Math.sin(yaw) * flat, -Math.sin(yaw), Math.cos(yaw) * flat];
  // Without the line under it, the icon and its name sit a little lower.
  return [...m, width / 2 * (1 - m[0]) - height / 2 * m[2], height / 2 * (1 - m[3]) - width / 2 * m[1] + 26 * settled(t)];
}
const turn = ([a, b, c, d, e, f], [x, y]) => [a * x + c * y + e, b * x + d * y + f];

export const prepare = (t) => film.prepare(time(t));
export function marks(t) {
  const { pointer, ...points } = film.marks(time(t), look(t)), m = angle(t);
  return Object.fromEntries(Object.entries(points).map(([k, v]) => [k, v.map((p) => turn(m, p))]));
}
export const samples = (t, shutter) => film.moments(time(t), shutter, marks(t), marks(t + shutter));

export function draw(c, t) {
  const u = time(t), view = look(t);
  c.imageSmoothingQuality = 'high';
  c.fillStyle = film.paper;
  c.fillRect(0, 0, width, height);
  c.save();
  c.transform(...angle(t));
  if (u < at.stack) {
    c.translate(width / 2, height / 2);
    c.scale(view.zoom, view.zoom);
    c.translate(-view.x, -view.y);
    film.drawWindow(c, u);
  } else film.drawStack(c, u, view);
  film.drawName(c, u, false);
  c.restore();
}

// MARK: The lens

let seed = 1;
const grain = Float32Array.from({ length: width * height }, () => (seed = seed * 48271 % 2147483647) / 2147483647);

/** Done once to the finished mean of a frame: what's above and below the focus gets softer and
 *  sinks into the page, and the colour goes. It ends as the icon comes together, which has no colour either. */
export function develop(seen, t) {
  const s = shotAt(t), view = look(t), open = 1 - sharp(t), mist = 1 - smooth(part(time(t), at.stack - 0.1, at.stack + 0.35)), colour = part(time(t), at.stack + 0.85, at.stack + 1.05), up = smooth(part(t, s.t0 - 1 / fps, s.t0 + s.fadeIn));
  if (colour === 1) return seen;
  const goes = s.then ? smooth(part(time(t), at.grid - 0.1, at.grid + 0.3)) : 0;
  const at2 = s.focus.map((v, i) => lerp(v, (s.then ?? s.focus)[i], goes));
  const [middle, line] = turn(angle(t), [width / 2 + (at2[0] - view.x) * view.zoom, height / 2 + (at2[1] - view.y) * view.zoom]);

  const grey = new Float32Array(width * height), across = new Float32Array(width * height), n = 3;
  for (let i = 0, o = 0; i < grey.length; i++, o += n) grey[i] = 0.2126 * seen[o] + 0.7152 * seen[o + 1] + 0.0722 * seen[o + 2];
  const rows = Array.from({ length: height }, (_, y) => {
    const away = Math.max(Math.abs(y - line) - 48, 0), far = y < line;
    const sigma = Math.min(away * 0.075, 30) * open, taps = [];
    if (sigma > 0.25) for (let k = -Math.ceil(3 * sigma); k <= 3 * sigma; k++) taps.push([k, Math.exp(-0.5 * (k / sigma) ** 2)]);
    else taps.push([0, 1]);
    const all = taps.reduce((a, [, w]) => a + w, 0);
    taps.forEach((v) => { v[1] /= all; });
    const haze = (far ? 0.9 * smooth(part(away, 130, 520)) : 0.85 * smooth(part(away, 190, 600))) * mist;
    return { taps, keep: (1 - haze) * up };
  });
  const inside = (v, end) => (v < 0 ? 0 : v >= end ? end - 1 : v);
  const pad = 96, padded = new Float32Array(width + 2 * pad);
  for (let y = 0; y < height; y++) {
    const row = y * width, { taps } = rows[y];
    padded.fill(grey[row], 0, pad).fill(grey[row + width - 1], pad + width);
    padded.set(grey.subarray(row, row + width), pad);
    for (let i = 0; i < taps.length; i++) {
      const from = pad + taps[i][0], w = taps[i][1];
      for (let x = 0; x < width; x++) across[row + x] += w * padded[from + x];
    }
  }
  // And to the sides, where it only sinks.
  const beside = Float32Array.from({ length: width }, (_, x) => 1 - 0.8 * mist * smooth(part(Math.abs(x + 0.5 - middle), ...(s.reach ?? [380, 1150]))));
  const out = new Float32Array(seen.length), down = new Float32Array(width);
  for (let y = 0; y < height; y++) {
    down.fill(0);
    for (const [d, w] of rows[y].taps) { const row = inside(y + d, height) * width; for (let x = 0; x < width; x++) down[x] += w * across[row + x]; }
    for (let x = 0, o = y * width * n; x < width; x++, o += n) for (let k = 0; k < n; k++) {
      // A little noise, the same in every frame, keeps the soft parts from showing bands.
      const noise = (grain[y * width + x] - 0.5) * open * up;
      const v = noise + lerp(down[x], seen[o + k], colour);
      out[o + k] = lerp(ground, v, rows[y].keep * beside[x]);
    }
  }
  return out;
}
