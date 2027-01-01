// The quieter film: the same performance as in film.js, seen only from up close. Three held shots
// at one angle, in black and white, with little in focus. The last one comes flat and sharp as
// the icon. Every shot plays a stretch of film.js, so `u` is the time over there.
import * as film from './film.js';
const { at, lerp, part, smooth, swift } = film;

export const width = 1920, height = 1080, fps = 60, length = 9.6;
const tilt = { pitch: 46, yaw: -21 };

// `a` and `b` are the point of the window in the middle of the page and the zoom, at the start and
// the end, or `until` then: it never stops, so the last move takes over from it. `focus` is the
// point of the window that's sharp. The window fills the page as far as it can. The cuts, the
// overview and the icon are on the beats of music.py: 0.6 s each, four to a bar.
const shots = [
  // A command, typed and run.
  { t0: 0, t1: 2.4, from: 0.3, a: [404, 352, 3.15], b: [416, 350, 3.4], focus: [330, 342] },
  // Another tab, and with it another machine.
  { t0: 2.4, t1: 4.2, from: 3.1, a: [440, 124, 3.9], b: [448, 120, 4.2], focus: [372, 20] },
  // Its model turns, all machines show, and they go into the icon.
  { t0: 4.2, t1: length, from: 4.3, a: [500, 342, 3.35], b: [530, 262, 3.2], until: 2.45, focus: [520, 300], then: [520, 190] },
];
const shotAt = (t) => shots.find((s) => t < s.t1 - 1e-6) ?? shots.at(-1);
/** Not before the window is open, which this film doesn't show. */
const time = (t) => { const s = shotAt(t); return Math.max(s.from + t - s.t0, at.click + 0.41); };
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

/** Done once to the finished mean of a frame: what's above and below the focus gets softer,
 *  and the colour goes. It ends as the icon comes together, which has no colour either. */
export function develop(seen, t) {
  const s = shotAt(t), view = look(t), open = 1 - sharp(t), colour = part(time(t), at.stack + 0.85, at.stack + 1.05);
  if (colour === 1) return seen;
  const goes = s.then ? smooth(part(time(t), at.grid - 0.1, at.grid + 0.3)) : 0;
  const at2 = s.focus.map((v, i) => lerp(v, (s.then ?? s.focus)[i], goes));
  const [, line] = turn(angle(t), [width / 2 + (at2[0] - view.x) * view.zoom, height / 2 + (at2[1] - view.y) * view.zoom]);

  const grey = new Float32Array(width * height), across = new Float32Array(width * height), n = 3;
  for (let i = 0, o = 0; i < grey.length; i++, o += n) grey[i] = 0.2126 * seen[o] + 0.7152 * seen[o + 1] + 0.0722 * seen[o + 2];
  const rows = Array.from({ length: height }, (_, y) => {
    const away = Math.max(Math.abs(y - line) - 48, 0);
    const sigma = Math.min(away * 0.085, 36) * open, taps = [];
    if (sigma > 0.25) for (let k = -Math.ceil(3 * sigma); k <= 3 * sigma; k++) taps.push([k, Math.exp(-0.5 * (k / sigma) ** 2)]);
    else taps.push([0, 1]);
    const all = taps.reduce((a, [, w]) => a + w, 0);
    taps.forEach((v) => { v[1] /= all; });
    return taps;
  });
  const inside = (v, end) => (v < 0 ? 0 : v >= end ? end - 1 : v);
  const pad = 128, padded = new Float32Array(width + 2 * pad);
  for (let y = 0; y < height; y++) {
    const row = y * width, taps = rows[y];
    padded.fill(grey[row], 0, pad).fill(grey[row + width - 1], pad + width);
    padded.set(grey.subarray(row, row + width), pad);
    for (let i = 0; i < taps.length; i++) {
      const from = pad + taps[i][0], w = taps[i][1];
      for (let x = 0; x < width; x++) across[row + x] += w * padded[from + x];
    }
  }
  const out = new Float32Array(seen.length), down = new Float32Array(width);
  for (let y = 0; y < height; y++) {
    down.fill(0);
    for (const [d, w] of rows[y]) { const row = inside(y + d, height) * width; for (let x = 0; x < width; x++) down[x] += w * across[row + x]; }
    for (let x = 0, o = y * width * n; x < width; x++, o += n) for (let k = 0; k < n; k++) {
      // A little noise, the same in every frame, keeps the soft parts from showing bands.
      const noise = (grain[y * width + x] - 0.5) * open;
      out[o + k] = noise + lerp(down[x], seen[o + k], colour);
    }
  }
  return out;
}
