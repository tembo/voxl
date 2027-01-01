// The quieter film: the same performance as in film.js, seen only from up close. Three held shots
// at one angle, with one thing in focus and in full colour. The last one comes flat and sharp as
// the icon. Every shot plays a stretch of film.js, so `u` is the time over there.
import * as film from './film.js';
import { cutRect, icon, smoothRect } from './icon.js';
const { app, at, between, lerp, part, pictures, places, shade, smooth, swift, tiles, unit } = film;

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
const clear = (t) => smooth(part(time(t), at.stack + 0.05, at.stack + 0.55));
const settled = (t) => swift(part(time(t), at.stack - 0.1, at.stack + 0.66));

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

// MARK: From the overview to the icon

// The machines in the overview already have the shape of the icon's front card, so that one only
// ever changes its size.
const card = places.front;
for (const r of tiles) {
  const w = r.h * card.w / card.h, k = w / card.w;
  Object.assign(r, { x: r.x + (r.w - w) / 2, w, top: card.top * k, bottom: card.bottom * k });
}

/** Where everything is from the stack on. The rest joins the front card in the first moments, each
 *  in its place and shape in the icon at the front card's size. Then it's one piece. */
function gathered(t) {
  const u = time(t), view = look(t), on = (long) => swift(part(u, at.stack, at.stack + long)), z = view.zoom;
  const onPage = (r) => ({ x: width / 2 + (r.x - view.x) * z, y: height / 2 + (r.y - view.y) * z, w: r.w * z, h: r.h * z, top: r.top * z, bottom: r.bottom * z });
  const front = between(onPage(tiles[1]), card, on(0.74)), k = front.w / card.w, joined = on(0.44);
  const join = (r, { x, y, w, h, top, bottom }, p = joined) => between(onPage(r),
    { x: front.x + (x - card.x) * k, y: front.y + (y - card.y) * k, w: w * k, h: h * k, top: top * k, bottom: bottom * k }, p);
  // The lower three are gone behind it first.
  const under = film.grown(card, -36), hidden = on(0.27);
  return {
    k, joined, tile: join({ x: 0, y: 0, w: app.w, h: app.h, top: app.radius, bottom: app.radius }, places.body),
    front, second: join(tiles[0], places.middle), third: join(tiles[2], places.back), 3: join(tiles[3], under, hidden), 4: join(tiles[4], under, hidden), 5: join(tiles[5], under, hidden),
  };
}

function drawGathered(c, t) {
  const u = time(t), { k, joined, tile, ...cards } = gathered(t), { front, second, third } = cards, since = (from, to) => smooth(part(u, at.stack + from, at.stack + to));
  const shape = smoothRect(tile), finish = since(0.05, 0.5), leaving = 1 - since(0, 0.12), line = 3 * unit * k;
  c.globalAlpha = 1 - since(-0.14, 0.06);
  c.drawImage(pictures.shadow, tile.x - 23 / app.w * tile.w, tile.y - 19 / app.h * tile.h, 1086 / app.w * tile.w, 734 / app.h * tile.h);
  c.globalAlpha = 1;
  /** What's between the cards: the window's black, and then the icon's own. */
  const fill = (path) => {
    c.fillStyle = '#000';
    c.fill(path);
    c.globalAlpha = finish;
    c.fillStyle = shade(c, tile, icon.tile);
    c.fill(path);
    c.globalAlpha = 1;
  };
  fill(shape);
  if (leaving > 0) {
    c.save();
    c.clip(shape);
    c.translate(tile.x, tile.y);
    c.scale(tile.w / app.w, tile.h / app.h);
    c.globalAlpha = leaving;
    c.drawImage(pictures['bar-atlas'], 0, 0, app.w, app.bar);
    film.drawNames(c, leaving);
    film.drawRing(c, u, leaving);
    c.restore();
  }
  c.globalAlpha = finish;
  c.strokeStyle = shade(c, tile, icon.rim);
  c.lineWidth = line;
  c.stroke(smoothRect(film.grown(tile, -line / 2)));
  c.globalAlpha = 1;

  // Every card has the icon's space around it, and those behind end where that of the next starts.
  const space = icon.space * unit * k, room = space * since(0, 0.12);
  const put = (i, r, end, color, plain) => {
    c.save();
    c.clip(shape);
    fill(smoothRect(film.grown(end ? { ...r, h: end - r.y, bottom: lerp(r.bottom, icon.cut * unit * k, joined) } : r, room)));
    c.restore();
    film.drawLayer(c, i, r, end ? cutRect(r, end, icon.cut * unit * k) : smoothRect(r), color, plain);
  };
  const end = (r, next) => lerp(r.y + r.h, next.y - space, joined);
  for (const i of [3, 5, 4]) if (u < at.stack + 0.27) film.drawLayer(c, i, cards[i], smoothRect(cards[i]), '#2a2a2a', 0);
  put(2, third, end(third, second), icon.back.fill, since(0.3, 0.7));
  put(0, second, end(second, front), icon.middle.fill, since(0.3, 0.7));
  put(1, front, null, shade(c, front, icon.lit), since(0.34, 0.76));
}

/** As marks() in film.js: where things are on the page, before it's turned. */
function flat(t) {
  if (time(t) < at.stack) return film.marks(time(t), look(t));
  const { k, joined, ...all } = gathered(t);
  return Object.fromEntries(Object.entries(all).map(([name, r]) => [name, [[r.x, r.y], [r.x + r.w, r.y], [r.x, r.y + r.h], [r.x + r.w, r.y + r.h]]]));
}

export const prepare = (t) => film.prepare(time(t));
export function marks(t) {
  const { pointer, ...points } = flat(t), m = angle(t);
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
  } else drawGathered(c, t);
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
  const points = flat(t), [[left, top], , , [right, bottom]] = points.front ?? points.screen;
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
