// The quieter film: the same performance as in film.js, seen only from up close. Three held shots
// at one angle, with one thing in focus and in full colour. The last one comes flat and sharp as
// the icon. Every shot plays a stretch of film.js, so `u` is the time over there.
import * as film from './film.js';
const { at, lerp, part, smooth, swift } = film;

export const width = 1920, height = 1080, fps = 60, length = 9.6;
const tilt = { pitch: 46, yaw: -21 };

// `a` and `b` are the point of the window in the middle of the page and the zoom, at the start and
// the end, or `until` then: it never stops, so the last move takes over from it. `sharp` is
// the part of the window that's in focus. The window fills the page as far as it can. The cuts, the
// overview and the icon are on the beats of music.py: 0.6 s each, four to a bar.
const shots = [
  // A command, typed and run.
  { t0: 0, t1: 2.4, from: 0.3, a: [488, 346, 3.15], b: [496, 344, 3.4], sharp: { x: 236, y: 330, w: 330, h: 74 } },
  // Another tab, and with it another machine.
  { t0: 2.4, t1: 4.2, from: 3.1, a: [440, 124, 3.9], b: [448, 120, 4.2], sharp: { x: 304, y: 6, w: 147, h: 28 } },
  // Its model turns, all machines show, and they go into the icon.
  { t0: 4.2, t1: length, from: 4.3, a: [500, 342, 3.35], b: [530, 262, 3.2], until: 2.45, sharp: { x: 212, y: 262, w: 421, h: 258 } },
];
const shotAt = (t) => shots.find((s) => t < s.t1 - 1e-6) ?? shots.at(-1);
/** Not before the window is open, which this film doesn't show. */
const time = (t) => { const s = shotAt(t); return Math.max(s.from + t - s.t0, at.click + 0.41); };
/** From the overview at an angle to the flat icon: 0 to 1, as the stack comes together. */
const clear = (t) => smooth(part(time(t), at.stack + 0.2, at.stack + 0.8));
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

/** Where the focus is on the page, before it's turned. It's kept as a part of the front machine, and
 *  from the overview on it's all of it, so that it follows the machine into the icon. */
function focus(t) {
  const u = time(t), { screen } = film, { x, y, w, h } = shotAt(t).sharp;
  const points = film.marks(u, look(t)), [[left, top], , , [right, bottom]] = points.front ?? points.screen;
  const goes = smooth(part(u, at.grid, at.grid + 0.2));
  const across = (v, all) => lerp(left, right, lerp((v - screen.x) / screen.w, all, goes));
  const down = (v, all) => lerp(top, bottom, lerp((v - screen.y) / screen.h, all, goes));
  return [across(x, 0), down(y, 0), across(x + w, 1), down(y + h, 1)];
}

/** Blurs rows or columns in place: three running means, which together are close to a Gaussian. */
function soften(image, sigma, count, size, next, step) {
  // The width of a mean with this spread. Its ends count in part, so that any spread is possible.
  const half = (Math.sqrt(12 * sigma * sigma + 1) - 1) / 2, whole = Math.floor(half), rest = half - whole, all = 2 * half + 1;
  const pad = whole + 2, line = new Float64Array(size + 2 * pad);
  for (let i = 0; i < count; i++) for (let pass = 0; pass < 3; pass++) {
    const start = i * next;
    for (let k = 0; k < size; k++) line[pad + k] = image[start + k * step];
    line.fill(line[pad], 0, pad).fill(line[pad + size - 1], pad + size);
    let sum = 0;
    for (let k = -whole; k <= whole; k++) sum += line[pad + k];
    for (let k = 0; k < size; k++) {
      const c = pad + k;
      image[start + k * step] = (sum + rest * (line[c - whole - 1] + line[c + whole + 1])) / all;
      sum += line[c + whole + 1] - line[c - whole];
    }
  }
}

const most = 30, blurs = [0];
for (let b = 0.7; blurs.at(-1) < most; b *= 1.5) blurs.push(Math.min(b, most));

/** Done once to the finished mean of a frame: everything gets softer and paler the further it is
 *  from what's in focus, measured on the tilted window. It ends as the icon comes together. */
export function develop(seen, t) {
  const open = 1 - clear(t);
  if (open === 0) return seen;
  const count = width * height, n = 3;

  // How soft each pixel is, as a place between two of `blurs`.
  const [a, b, c, d, e, f] = angle(t), det = a * d - b * c, [left, top, right, bottom] = focus(t), soft = new Float32Array(count), colour = new Float32Array(count);
  let softest = 0;
  for (let y = 0, i = 0; y < height; y++) for (let x = 0; x < width; x++, i++) {
    const px = (d * (x + 0.5 - e) - c * (y + 0.5 - f)) / det, py = (a * (y + 0.5 - f) - b * (x + 0.5 - e)) / det;
    const away = Math.hypot(Math.max(left - px, px - right, 0), Math.max(top - py, py - bottom, 0));
    const blur = most * open * smooth(part(away, 0, 680));
    colour[i] = 1 - 0.45 * blur / most;
    let k = 0;
    while (k < blurs.length - 2 && blurs[k + 1] < blur) k++;
    soft[i] = k + (blur ** 2 - blurs[k] ** 2) / (blurs[k + 1] ** 2 - blurs[k] ** 2);
    if (soft[i] > softest) softest = soft[i];
  }
  const means = [0, 1, 2].map((channel) => {
    const image = new Float32Array(count), mean = new Float32Array(count);
    for (let i = 0, o = channel; i < count; i++, o += n) image[i] = seen[o];
    for (let k = 0; k < softest + 1 && k < blurs.length; k++) {
      if (k > 0) {
        const more = Math.sqrt((blurs[k] ** 2 - blurs[k - 1] ** 2) / 3);
        soften(image, more, height, width, width, 1);
        soften(image, more, width, height, 1, width);
      }
      for (let i = 0; i < count; i++) { const w = 1 - Math.abs(soft[i] - k); if (w > 0) mean[i] += w * image[i]; }
    }
    return mean;
  });
  const out = new Float32Array(seen.length);
  for (let i = 0, o = 0; i < count; i++) {
    const grey = 0.2126 * means[0][i] + 0.7152 * means[1][i] + 0.0722 * means[2][i];
    // A little noise, the same in every frame, keeps the soft parts from showing bands.
    const noise = (grain[i] - 0.5) * open;
    for (let k = 0; k < n; k++, o++) out[o] = noise + lerp(grey, means[k][i], colour[i]);
  }
  return out;
}
